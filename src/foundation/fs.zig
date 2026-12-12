//! 跨项目通用的文件系统工具：存在性探测、目录遍历、输出路径安全校验与原子写盘。
//! 只依赖 `std` 与同层 `path.zig`。

const std = @import("std");
const fpath = @import("path.zig");

pub const Error = error{
    /// 输出路径包含 Windows/NTFS 不安全段（如尾随空格/点、非法字符、控制字符或保留设备名）。
    UnsafePathComponent,
};

/// 校验输出路径的每一级非根段是否满足 Win32/NTFS 安全约束，防止 Zig `NtCreateFile`
/// 在 Windows 上创建出 Explorer/BodySlide/MO2 无法打开或删除的畸形目录或文件。
pub fn validateOutputPath(path: []const u8) Error!void {
    if (path.len == 0) return Error.UnsafePathComponent;

    // 剥离 UNC 前缀 `\\server\share` 或绝对盘符前缀 `C:`
    var rest = path;
    if (rest.len >= 2 and (rest[0] == '\\' or rest[0] == '/') and (rest[1] == '\\' or rest[1] == '/')) {
        rest = std.mem.trimStart(u8, rest, "\\/");
        // 跳过 server 与 share 两段
        var skip: usize = 0;
        while (skip < 2) : (skip += 1) {
            const sep = std.mem.indexOfAny(u8, rest, "\\/") orelse return;
            rest = std.mem.trimStart(u8, rest[sep + 1 ..], "\\/");
        }
    } else if (rest.len >= 2 and std.ascii.isAlphabetic(rest[0]) and rest[1] == ':') {
        rest = rest[2..];
    }

    var it = std.mem.tokenizeAny(u8, rest, "\\/");
    while (it.next()) |seg| {
        if (std.mem.eql(u8, seg, ".") or std.mem.eql(u8, seg, "..")) continue;
        const last = seg[seg.len - 1];
        if (last == ' ' or last == '.' or last == '\t' or last == '\r' or last == '\n') {
            return Error.UnsafePathComponent;
        }
        for (seg) |c| {
            if (fpath.isForbiddenSegmentChar(c)) return Error.UnsafePathComponent;
        }
        if (fpath.isReservedWindowsName(seg)) return Error.UnsafePathComponent;
    }
}

/// 校验路径安全后递归创建目录（空路径或 `.` 为无操作）。
pub fn ensureDir(io: std.Io, dir_path: []const u8) !void {
    const trimmed = std.mem.trimEnd(u8, dir_path, "\\/");
    if (trimmed.len == 0 or std.mem.eql(u8, trimmed, ".")) return;
    try validateOutputPath(trimmed);
    try std.Io.Dir.cwd().createDirPath(io, trimmed);
}

/// 校验路径安全、确保父目录存在，并通过同目录 `.tmp` + `rename` 原子写出文件。
pub fn writeFileAtomic(allocator: std.mem.Allocator, io: std.Io, path: []const u8, data: []const u8) !void {
    try validateOutputPath(path);
    const parent = fpath.dirName(path);
    if (parent.len > 0) try ensureDir(io, parent);

    const tmp_path = try std.fmt.allocPrint(allocator, "{s}.tmp", .{path});
    defer allocator.free(tmp_path);
    defer std.Io.Dir.cwd().deleteFile(io, tmp_path) catch {};

    {
        var f = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }
    try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), path, io);
}

/// 文件是否存在（能打开即视为存在）。目录不存在或打不开返回 false。
pub fn fileExists(io: std.Io, path: []const u8) bool {
    var f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return false;
    f.close(io);
    return true;
}

/// 列举目录中扩展名匹配 suffix（大小写不敏感）的文件名，按字节序排序。
/// 目录不存在时返回空切片。返回的切片与字符串归调用者所有。
pub fn listDirFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    suffix: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit(allocator);
    }

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return try out.toOwnedSlice(allocator);
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind == .directory) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.name, suffix)) continue;
        try out.append(allocator, try allocator.dupe(u8, entry.name));
    }
    std.sort.heap([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return try out.toOwnedSlice(allocator);
}

/// 递归列举目录树中扩展名匹配 suffix（大小写不敏感）的相对路径，按字节序排序。
/// 目录不存在或打不开时返回空切片。返回的切片与字符串归调用者所有。
pub fn walkDirFiles(
    allocator: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    suffix: []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (out.items) |n| allocator.free(n);
        out.deinit(allocator);
    }

    var dir = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return try out.toOwnedSlice(allocator);
    defer dir.close(io);

    var walker = try dir.walk(allocator);
    defer walker.deinit();
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.ascii.endsWithIgnoreCase(entry.basename, suffix)) continue;
        try out.append(allocator, try allocator.dupe(u8, entry.path));
    }

    std.sort.heap([]const u8, out.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return try out.toOwnedSlice(allocator);
}

test "foundation.fs: validateOutputPath 放行正常路径并拒绝尾随空格/点/非法段" {
    try validateOutputPath("out\\[UBE] Mod\\CalienteTools\\BodySlide\\ShapeData\\[UBE] Armor\\body.nif");
    try validateOutputPath("E:\\Out\\..\\Safe\\file.osd");
    try validateOutputPath("\\\\server\\share\\out\\file.osp");

    try std.testing.expectError(Error.UnsafePathComponent, validateOutputPath(""));
    try std.testing.expectError(Error.UnsafePathComponent, validateOutputPath("out\\ShapeData\\[UBE] Hood \\hood.nif"));
    try std.testing.expectError(Error.UnsafePathComponent, validateOutputPath("out\\ShapeData\\[UBE] Hood "));
    try std.testing.expectError(Error.UnsafePathComponent, validateOutputPath("out\\ShapeData\\Armor.\\a.nif"));
    try std.testing.expectError(Error.UnsafePathComponent, validateOutputPath("out\\CON\\a.nif"));
    try std.testing.expectError(Error.UnsafePathComponent, validateOutputPath("out\\bad:name\\a.nif"));
}
