//! 路径词法工具：全项目唯一的 splitPath / baseName / dirName / pathJoin 实现。
//! 只依赖 `std`。

const std = @import("std");

/// 从尾部向前找第一个 '\' 或 '/'，把路径拆成目录与文件名。
/// 返回的两个切片都借用 path，不分配内存。
pub fn splitPath(path: []const u8) struct { dir: []const u8, file: []const u8 } {
    var i = path.len;
    while (i > 0) : (i -= 1) {
        const c = path[i - 1];
        if (c == '\\' or c == '/') return .{ .dir = path[0 .. i - 1], .file = path[i..] };
    }
    return .{ .dir = "", .file = path };
}

/// 返回路径的文件名部分（不含目录）；等价于 `splitPath(path).file`。
/// 返回切片借用 path，不分配内存。
pub fn baseName(path: []const u8) []const u8 {
    return splitPath(path).file;
}

/// 返回路径的目录部分（不含文件名）；等价于 `splitPath(path).dir`。
/// 返回切片借用 path，不分配内存。
pub fn dirName(path: []const u8) []const u8 {
    return splitPath(path).dir;
}

/// 在输出根目录下拼接相对路径片段：root 为空或 "." 时只拼 parts（等价相对 CWD），
/// 否则 root 作前缀，后缀分隔符先去掉以免出现重复 '\\'。
pub fn pathJoinUnder(allocator: std.mem.Allocator, root: []const u8, parts: []const []const u8) ![]u8 {
    const prefix = std.mem.trimEnd(u8, root, "\\/");
    if (prefix.len == 0 or std.mem.eql(u8, prefix, ".")) return pathJoin(allocator, parts);

    const all = try allocator.alloc([]const u8, parts.len + 1);
    defer allocator.free(all);
    all[0] = prefix;
    @memcpy(all[1..], parts);
    return pathJoin(allocator, all);
}

/// 用 '\\' 依次拼接路径片段；当前结果已以 '\\' 结尾时不重复插入。
pub fn pathJoin(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts, 0..) |part, i| {
        if (i > 0 and out.items.len > 0 and out.items[out.items.len - 1] != '\\') {
            try out.append(allocator, '\\');
        }
        try out.appendSlice(allocator, part);
    }
    return out.toOwnedSlice(allocator);
}

test "foundation.path: splitPath / baseName / dirName / pathJoin" {
    const s = splitPath("CalienteTools\\BodySlide/ShapeData\\foo.nif");
    try std.testing.expectEqualStrings("CalienteTools\\BodySlide/ShapeData", s.dir);
    try std.testing.expectEqualStrings("foo.nif", s.file);
    try std.testing.expectEqualStrings("only.nif", baseName("only.nif"));
    try std.testing.expectEqualStrings("", dirName("only.nif"));

    const joined = try pathJoinUnder(std.testing.allocator, "out\\", &.{ "a", "b.nif" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("out\\a\\b.nif", joined);

    const rel = try pathJoinUnder(std.testing.allocator, ".", &.{ "a", "b.nif" });
    defer std.testing.allocator.free(rel);
    try std.testing.expectEqualStrings("a\\b.nif", rel);
}
