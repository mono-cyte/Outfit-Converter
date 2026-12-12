//! 路径词法与 Windows 安全段名工具：全项目唯一的 splitPath / baseName / dirName / pathJoin / sanitizeSegment 实现。
//! 只依赖 `std`。

const std = @import("std");

/// 从尾部向前找第一个 '\' 或 '/'，把路径拆成目录与文件名（先忽略尾部冗余分隔符）。
/// 返回的两个切片都借用 path，不分配内存。
pub fn splitPath(path: []const u8) struct { dir: []const u8, file: []const u8 } {
    const trimmed = std.mem.trimEnd(u8, path, "\\/");
    var i = trimmed.len;
    while (i > 0) : (i -= 1) {
        const c = trimmed[i - 1];
        if (c == '\\' or c == '/') return .{ .dir = trimmed[0 .. i - 1], .file = trimmed[i..] };
    }
    return .{ .dir = "", .file = trimmed };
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
    const prefix = std.mem.trimEnd(u8, std.mem.trim(u8, root, " \t\r\n"), "\\/");
    if (prefix.len == 0 or std.mem.eql(u8, prefix, ".")) return pathJoin(allocator, parts);

    const all = try allocator.alloc([]const u8, parts.len + 1);
    defer allocator.free(all);
    all[0] = prefix;
    @memcpy(all[1..], parts);
    return pathJoin(allocator, all);
}

/// 用 '\\' 依次拼接路径片段；自动跳过空片段并避免重复分隔符（兼容 '/' 与 '\\'）。
pub fn pathJoin(allocator: std.mem.Allocator, parts: []const []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (parts) |raw| {
        const part = if (out.items.len > 0) std.mem.trimStart(u8, raw, "\\/") else raw;
        if (part.len == 0) continue;
        if (out.items.len > 0) {
            const last = out.items[out.items.len - 1];
            if (last != '\\' and last != '/') {
                try out.append(allocator, '\\');
            }
        }
        try out.appendSlice(allocator, part);
    }
    return out.toOwnedSlice(allocator);
}

/// 判断单个路径段是否为 Windows 保留设备名（CON/PRN/AUX/NUL/COM1..9/LPT1..9，忽略大小写与扩展名）。
pub fn isReservedWindowsName(seg: []const u8) bool {
    const dot = std.mem.indexOfScalar(u8, seg, '.') orelse seg.len;
    const stem = std.mem.trimEnd(u8, seg[0..dot], " ");
    if (stem.len == 3) {
        return std.ascii.eqlIgnoreCase(stem, "CON") or
            std.ascii.eqlIgnoreCase(stem, "PRN") or
            std.ascii.eqlIgnoreCase(stem, "AUX") or
            std.ascii.eqlIgnoreCase(stem, "NUL");
    }
    if (stem.len == 4) {
        const d = stem[3];
        if (d < '1' or d > '9') return false;
        return std.ascii.eqlIgnoreCase(stem[0..3], "COM") or
            std.ascii.eqlIgnoreCase(stem[0..3], "LPT");
    }
    return false;
}

/// 字符是否被 Windows NTFS/Win32 禁止出现在单个路径段中。
pub fn isForbiddenSegmentChar(c: u8) bool {
    return c < 0x20 or c == 0x7F or switch (c) {
        '<', '>', ':', '"', '/', '\\', '|', '?', '*' => true,
        else => false,
    };
}

/// 对已完成字符替换的段名执行统一收尾：
/// 1. 剥离首尾空白与尾部全部 `.` / 空格（防止 Zig `NtCreateFile` 创建 Win32 无法打开/删除的尾随空格或点目录）；
/// 2. 空串或 `.`/`..` 回落为 `"_"`；
/// 3. Windows 保留设备名（如 `CON`、`NUL.osp`）在主名后补 `_`（如 `CON_`、`NUL_.osp`）。
pub fn finalizeSegment(allocator: std.mem.Allocator, filtered: []const u8) ![]u8 {
    const lead_trimmed = std.mem.trimStart(u8, filtered, " \t\r\n");
    const trimmed = std.mem.trimEnd(u8, lead_trimmed, " \t\r\n.");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) {
        return allocator.dupe(u8, "_");
    }
    if (isReservedWindowsName(trimmed)) {
        const dot = std.mem.indexOfScalar(u8, trimmed, '.') orelse trimmed.len;
        var out = try allocator.alloc(u8, trimmed.len + 1);
        @memcpy(out[0..dot], trimmed[0..dot]);
        out[dot] = '_';
        @memcpy(out[dot + 1 ..], trimmed[dot..]);
        return out;
    }
    return allocator.dupe(u8, trimmed);
}

/// 把任意字符串清洗为合法且 Win32 安全的单个目录/文件名段（保留常规标点与 UTF-8，替换非法字符为 `_`）。
pub fn sanitizeSegment(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const tmp = try allocator.alloc(u8, raw.len);
    defer allocator.free(tmp);
    for (raw, 0..) |c, i| {
        tmp[i] = if (isForbiddenSegmentChar(c)) '_' else c;
    }
    return finalizeSegment(allocator, tmp);
}

/// BodySlide 文件名白名单清洗：仅保留 ASCII 字母数字、空格、`_`、`-`、`[]()` 与 `.`，其余替换 `_`，
/// 再经 `finalizeSegment` 剥离尾随空格/点与 Windows 保留名（供 `.nif`/`.osd`/`.osp` 与去重键共用）。
pub fn sanitizeAsciiSegment(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    const tmp = try allocator.alloc(u8, raw.len);
    defer allocator.free(tmp);
    for (raw, 0..) |c, i| {
        tmp[i] = switch (c) {
            'A'...'Z', 'a'...'z', '0'...'9', ' ', '_', '-', '[', ']', '(', ')', '.' => c,
            else => '_',
        };
    }
    return finalizeSegment(allocator, tmp);
}

/// 逐段清洗相对路径（支持 `/` 与 `\`，统一以 `\` 拼接），保证每一级目录与文件名均无尾随空格/点或非法字符。
pub fn sanitizeRelPath(allocator: std.mem.Allocator, rel: []const u8) ![]u8 {
    var segs: std.ArrayList([]u8) = .empty;
    defer {
        for (segs.items) |s| allocator.free(s);
        segs.deinit(allocator);
    }
    var it = std.mem.tokenizeAny(u8, rel, "\\/");
    while (it.next()) |tok| {
        const trimmed = std.mem.trim(u8, tok, " \t\r\n");
        if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".") or std.mem.eql(u8, trimmed, "..")) continue;
        try segs.append(allocator, try sanitizeSegment(allocator, trimmed));
    }
    if (segs.items.len == 0) return allocator.dupe(u8, "");
    return pathJoin(allocator, segs.items);
}

test "foundation.path: splitPath / baseName / dirName / pathJoin" {
    const s = splitPath("CalienteTools\\BodySlide/ShapeData\\foo.nif");
    try std.testing.expectEqualStrings("CalienteTools\\BodySlide/ShapeData", s.dir);
    try std.testing.expectEqualStrings("foo.nif", s.file);
    try std.testing.expectEqualStrings("only.nif", baseName("only.nif"));
    try std.testing.expectEqualStrings("", dirName("only.nif"));
    // 尾部冗余分隔符不影响 baseName / dirName
    try std.testing.expectEqualStrings("MyMod", baseName("E:\\mods\\MyMod\\"));
    try std.testing.expectEqualStrings("E:\\mods", dirName("E:\\mods\\MyMod/"));

    const joined = try pathJoinUnder(std.testing.allocator, "out\\", &.{ "a", "b.nif" });
    defer std.testing.allocator.free(joined);
    try std.testing.expectEqualStrings("out\\a\\b.nif", joined);

    const mixed = try pathJoin(std.testing.allocator, &.{ "E:/mods/", "/Sangria", "a.nif" });
    defer std.testing.allocator.free(mixed);
    try std.testing.expectEqualStrings("E:/mods/Sangria\\a.nif", mixed);

    const rel = try pathJoinUnder(std.testing.allocator, ".", &.{ "a", "b.nif" });
    defer std.testing.allocator.free(rel);
    try std.testing.expectEqualStrings("a\\b.nif", rel);
}

test "foundation.path: sanitizeSegment 剥离尾随空格与点、拦截保留名与非法字符" {
    const a = std.testing.allocator;
    const cases = [_]struct { in: []const u8, want: []const u8 }{
        .{ .in = "[UBE] DH 3BA Necromancer Hood ", .want = "[UBE] DH 3BA Necromancer Hood" },
        .{ .in = "  Armor v1. .  ", .want = "Armor v1" },
        .{ .in = "A:B/C*D?E<F>G|H\"", .want = "A_B_C_D_E_F_G_H_" },
        .{ .in = "Savior's Hide +1 ", .want = "Savior's Hide +1" },
        .{ .in = "CON", .want = "CON_" },
        .{ .in = "nul.osp", .want = "nul_.osp" },
        .{ .in = "COM1", .want = "COM1_" },
        .{ .in = "   ...  ", .want = "_" },
        .{ .in = "..", .want = "_" },
        .{ .in = "", .want = "_" },
    };
    for (cases) |c| {
        const got = try sanitizeSegment(a, c.in);
        defer a.free(got);
        try std.testing.expectEqualStrings(c.want, got);
    }

    const rp = try sanitizeRelPath(a, "armor / Iron ./ Hood . /piece .");
    defer a.free(rp);
    try std.testing.expectEqualStrings("armor\\Iron\\Hood\\piece", rp);
}
