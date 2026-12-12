//! 跨项目通用的文件系统工具。只依赖 `std`。

const std = @import("std");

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
