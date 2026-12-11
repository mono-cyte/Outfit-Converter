//! 基于 `zig-regex` 的统一正则表达式工具层（线程安全编译缓存 + 零泄漏匹配接口）。
//!
//! 设计要点：
//!   - 内部缓存使用线程安全的 `std.heap.smp_allocator` 编译并持有只读 `*Regex`，
//!     同一 `(mode, pattern)` 整个进程生命周期只编译一次；后续并发 `isMatch`/`findSpan` 完全无锁。
//!   - `findSpan` / `findGroup1` 返回的区间/切片直接借用 `input`，并在返回前释放内部 `Match` 元数据，
//!     调用方无需手工 `deinit`。
//!   - `validate` 使用调用方 allocator 编译后立刻 `deinit`，用于配置加载期 fail-fast 语法校验。

const std = @import("std");
const zregex = @import("regex");
const sync = @import("sync.zig");

pub const Regex = zregex.Regex;
pub const Match = zregex.Match;
pub const CompileFlags = zregex.common.CompileFlags;

pub const Mode = enum(u8) {
    sensitive = 0,
    ignore_case = 1,
    bytes_ignore_case = 2,
};

pub const Span = struct {
    start: usize,
    end: usize,
};

fn flagsFor(mode: Mode) CompileFlags {
    return switch (mode) {
        .sensitive => .{},
        .ignore_case => .{ .case_insensitive = true },
        .bytes_ignore_case => .{ .case_insensitive = true, .bytes = true },
    };
}

/// 校验正则语法是否合法（编译后立即释放，零残留）。
pub fn validate(allocator: std.mem.Allocator, pattern: []const u8) !void {
    return validateWithMode(allocator, pattern, .sensitive);
}

/// 按指定模式校验正则语法是否合法。
pub fn validateWithMode(allocator: std.mem.Allocator, pattern: []const u8, mode: Mode) !void {
    if (pattern.len == 0) return error.EmptyPattern;
    var re = try Regex.compileWithFlags(allocator, pattern, flagsFor(mode));
    re.deinit();
}

/// 把字面量转义为等价正则表达式（转义全部正则元字符）。
pub fn escape(allocator: std.mem.Allocator, literal: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, literal.len + 8);
    for (literal) |c| {
        switch (c) {
            '\\', '.', '+', '*', '?', '^', '$', '(', ')', '[', ']', '{', '}', '|' => {
                try out.append(allocator, '\\');
                try out.append(allocator, c);
            },
            else => try out.append(allocator, c),
        }
    }
    return out.toOwnedSlice(allocator);
}

// ------------------------------------------------------------------ 进程级线程安全编译缓存

const CacheKey = struct {
    mode: Mode,
    pattern: []const u8,
};

const CacheContext = struct {
    pub fn hash(_: CacheContext, k: CacheKey) u64 {
        var h = std.hash.Wyhash.init(@backingInt(k.mode));
        h.update(k.pattern);
        return h.final();
    }

    pub fn eql(_: CacheContext, a: CacheKey, b: CacheKey) bool {
        return a.mode == b.mode and std.mem.eql(u8, a.pattern, b.pattern);
    }
};

var cache_mu: sync.Mutex = .{};
var cache_map: std.HashMapUnmanaged(CacheKey, *Regex, CacheContext, std.hash_map.default_max_load_percentage) = .empty;
const cache_alloc = std.heap.smp_allocator;

/// 获取（或首次编译并缓存）指定 `(mode, pattern)` 的只读 `*const Regex`。
pub fn cached(pattern: []const u8, mode: Mode) !*const Regex {
    cache_mu.lock();
    defer cache_mu.unlock();

    const lookup = CacheKey{ .mode = mode, .pattern = pattern };
    if (cache_map.get(lookup)) |re| return re;

    const key_pat = try cache_alloc.dupe(u8, pattern);
    errdefer cache_alloc.free(key_pat);

    const re_ptr = try cache_alloc.create(Regex);
    errdefer cache_alloc.destroy(re_ptr);

    re_ptr.* = try Regex.compileWithFlags(cache_alloc, key_pat, flagsFor(mode));
    errdefer re_ptr.deinit();

    try cache_map.put(cache_alloc, .{ .mode = mode, .pattern = key_pat }, re_ptr);
    return re_ptr;
}

/// 区分大小写的正则命中判断。
pub fn isMatch(pattern: []const u8, input: []const u8) !bool {
    const re = try cached(pattern, .sensitive);
    return re.isMatch(input);
}

/// 不区分 ASCII 大小写的正则命中判断。
pub fn isMatchIgnoreCase(pattern: []const u8, input: []const u8) !bool {
    const re = try cached(pattern, .ignore_case);
    return re.isMatch(input);
}

/// 查找首个匹配区间（零泄漏：自动释放内部 Match 临时元数据）。
pub fn findSpan(pattern: []const u8, mode: Mode, input: []const u8) !?Span {
    const re = try cached(pattern, mode);
    if (try re.find(input)) |m_const| {
        var m = m_const;
        defer m.deinit(cache_alloc);
        return .{ .start = m.start, .end = m.end };
    }
    return null;
}

/// 查找首个匹配的第 1 个捕获组（直接返回 `input` 内的借用切片）。
pub fn findGroup1(pattern: []const u8, mode: Mode, input: []const u8) !?[]const u8 {
    const re = try cached(pattern, mode);
    if (try re.find(input)) |m_const| {
        var m = m_const;
        defer m.deinit(cache_alloc);
        if (m.captures.len > 0) return m.captures[0];
        return m.slice;
    }
    return null;
}

/// 若 `pattern` 命中结尾（`end == input.len`），剥去该后缀返回 `input[0..start]`；否则原样返回。
pub fn stripSuffix(pattern: []const u8, mode: Mode, input: []const u8) []const u8 {
    const span = (findSpan(pattern, mode, input) catch return input) orelse return input;
    if (span.end == input.len) return input[0..span.start];
    return input;
}

/// 若 `pattern` 命中开头（`start == 0`），剥去该前缀返回 `input[end..]`；否则原样返回。
pub fn stripPrefix(pattern: []const u8, mode: Mode, input: []const u8) []const u8 {
    const span = (findSpan(pattern, mode, input) catch return input) orelse return input;
    if (span.start == 0) return input[span.end..];
    return input;
}

// ------------------------------------------------------------------ 测试

test "foundation.regex: 匹配、忽略大小写、捕获、前后缀剥离与转义" {
    try validate(std.testing.allocator, "^DH.*Wolf$");
    try std.testing.expectError(error.EmptyPattern, validate(std.testing.allocator, ""));
    try std.testing.expect(try isMatch("Straps(Top|Bra)", "DXFC StrapsTop 3BA"));
    try std.testing.expect(!try isMatch("strapstop", "DXFC StrapsTop 3BA"));
    try std.testing.expect(try isMatchIgnoreCase("strapstop", "DXFC StrapsTop 3BA"));

    try std.testing.expectEqualStrings("Armor", stripSuffix(" \\((?:CBBE|UBE|3BA|BHUNP|TBD|UNP)\\)$", .sensitive, "Armor (3BA)"));
    try std.testing.expectEqualStrings("Armor", stripSuffix("(?i)\\.nif$", .ignore_case, "Armor.NIF"));
    try std.testing.expectEqualStrings("armor\\foo.nif", stripPrefix("^!ube\\\\", .ignore_case, "!UBE\\armor\\foo.nif"));

    const g1 = (try findGroup1("^\\s*(.*?)(?::\\d+)?\\s*$", .sensitive, "  Body:12 \t")).?;
    try std.testing.expectEqualStrings("Body", g1);

    const esc = try escape(std.testing.allocator, "Foo (3BA) [v1.0]");
    defer std.testing.allocator.free(esc);
    try std.testing.expectEqualStrings("Foo \\(3BA\\) \\[v1\\.0\\]", esc);
    try std.testing.expect(try isMatch(esc, "Foo (3BA) [v1.0]"));
    try std.testing.expect(!try isMatch(esc, "Foo 3BA v10"));
}
