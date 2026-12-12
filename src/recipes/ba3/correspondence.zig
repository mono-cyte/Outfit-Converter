//! CBBE → 3BA 对应关系 OSD 的懒生成与写盘缓存（无身形 3BA 路线专用）。
//!
//! R = src_body（CBBE Body），把 R 每个顶点投影到 tgt_body（3BA Body）表面得 q，
//! delta = q − R，写成单条稠密 OSD。R+delta 落在 3BA 表面上，buildReference 的均值偏差必过。

const std = @import("std");
const log = @import("foundation").log;
const converter_mod = @import("converter");

/// 确保 `CBBE → 3BA` 对应关系 OSD 存在：已存在则跳过，否则用 field.project 生成并写盘缓存。
pub fn ensureCbbe23baOsd(
    allocator: std.mem.Allocator,
    io: std.Io,
    cache_path: []const u8,
    src_body: []const u8,
    tgt_body: []const u8,
) !void {
    // 已存在 → 跳过（cache_path 位于已存在的 ref 根下，无需建目录）。
    if (std.Io.Dir.cwd().openFile(io, cache_path, .{})) |f| {
        f.close(io);
        return;
    } else |_| {}

    const r = try converter_mod.field.loadMesh(allocator, src_body);
    defer {
        allocator.free(r.verts);
        allocator.free(r.tris);
    }
    const t = try converter_mod.field.loadMesh(allocator, tgt_body);
    defer {
        allocator.free(t.verts);
        allocator.free(t.tris);
    }
    if (r.verts.len > std.math.maxInt(u16)) return converter_mod.osd.Error.TooManyVertices;

    var proj = try converter_mod.field.project(allocator, r.verts, t.verts, t.tris);
    defer proj.deinit();
    const q = try converter_mod.field.interp(allocator, t.verts, t.tris, proj.tri, proj.bary);
    defer allocator.free(q);

    const idx = try allocator.alloc(u32, r.verts.len);
    defer allocator.free(idx);
    const diff = try allocator.alloc([3]f32, r.verts.len);
    defer allocator.free(diff);
    for (r.verts, q, 0..) |v, qv, i| {
        idx[i] = @intCast(i);
        diff[i] = .{
            @floatCast(qv[0] - v[0]),
            @floatCast(qv[1] - v[1]),
            @floatCast(qv[2] - v[2]),
        };
    }

    const entries = [_]converter_mod.osd.OutEntry{
        .{ .name = "CBBE to 3BA", .idx = idx, .diff = diff },
    };
    try converter_mod.osd.write(allocator, io, cache_path, &entries);
    log.info("osd", "generated CBBE->3BA correspondence cache: {s} ({d} verts)", .{ cache_path, r.verts.len });
}
