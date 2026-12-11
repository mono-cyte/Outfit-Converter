//! 隐藏顶点计算：根据作者裁剪与投影判定哪些输出身体顶点应被隐藏 (Zap)。
//!
//! 包含两种策略：
//! 1. 投影判定 (projectOldParts)：用于脚/手，将作者保留的旧部件投影到输出部件。
//! 2. 覆盖判定 (authorCutVertices)：用于其余部位，反查目标顶点到作者身体表面的距离。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const text = foundation.text;
const vec = foundation.vec;
const field = @import("../algos/field.zig");
const osd = @import("../formats/osd.zig");
const slider_mod = @import("../algos/slider.zig");
const bundle = @import("../bundle.zig");
const types = @import("../types.zig");

/// zap 表面判定(mm)：目标脚/手部件上距作者保留表面不超过该值的顶点视为「贴合作者表面」，
/// 隐藏掉，避免两套表面重叠闪烁。
pub const ZAP_SURFACE: f64 = 0.5;
/// 脚 pose 后的平滑近似允许比精确投影更大的贴合误差；用更宽的隐藏阈值，
/// 避免把「脚被鞋腔压进去」误判成「作者裁掉脚」。作者真裁掉的区域通常远超该值。
pub const POSED_FOOT_ZAP_SURFACE: f64 = 2.0;
/// 源空间作者身体表面距离阈值：目标身体顶点反查回源空间后，到作者身体表面的最近距离
/// 超过它即视为「作者裁掉了该处」，需要藏掉目标身体补上。
pub const COVERAGE_RADIUS: f64 = 1.5;
/// 反查可靠性阈值：目标身体顶点到 Rtb 的最近距离超过它，说明源参考在该处没有对应，保守不藏。
pub const INVERSE_MAX: f64 = 3.0;

pub const HiddenInput = struct {
    conformed: []const types.NamePoints,
    body_names: []const []const u8,
    embedded_e: []const [3]f64,
    embedded_tris: []const [3]u32,
    use_out: []const usize,
    posed_feet: ?[]const [3]f64,
    metas: []const types.Meta,
    renames: []const types.Rename,
    zap_name: []const u8,
    out_bundle: *const bundle.LoadedBundle,
    field_reference: *const field.Reference,
};

pub const Result = struct {
    entries: []const osd.OutEntry,
    rows: []const slider_mod.Row,
    descriptions: []const []const u8,
    vert_count: usize,
};

/// 计算每个输出段要隐藏哪些顶点（作者裁掉了该处身体、需要目标身体补齐的区域）。
/// 脚/手：把作者保留的旧部件投影到输出部件，距离超过 ZAP_SURFACE 的顶点藏掉；
/// 其余：目标身体顶点反查回源空间，到作者身体表面的距离超过 COVERAGE_RADIUS 才藏。
pub fn computeHidden(arena: std.mem.Allocator, in: HiddenInput) !Result {
    var entries: std.ArrayList(osd.OutEntry) = .empty;
    var rows: std.ArrayList(slider_mod.Row) = .empty;
    var descriptions: std.ArrayList([]const u8) = .empty;
    var vert_count: usize = 0;

    for (in.use_out) |index| {
        const part = in.out_bundle.segments[index];
        var old_parts: std.ArrayList([]const u8) = .empty;
        for (in.body_names) |body| {
            const meta = types.metaLookupRenamed(in.metas, in.renames, body);
            const partitions = if (meta) |m| m.partitions else &.{};
            const covers = std.mem.indexOfScalar(u16, partitions, part.partition) != null;
            if (covers and types.findPoints(in.conformed, body) != null) {
                try text.pushUnique(&old_parts, arena, body);
            }
        }

        const reference_points = if (in.posed_feet != null and part.role == .feet)
            in.posed_feet.?
        else
            part.verts;

        const hide = if ((part.role == .feet or part.role == .hands) and old_parts.items.len > 0)
            try projectOldParts(arena, old_parts.items, &in, reference_points, if (part.role == .feet and in.posed_feet != null) POSED_FOOT_ZAP_SURFACE else ZAP_SURFACE)
        else
            try authorCutVertices(arena, in.field_reference, in.embedded_e, in.embedded_tris, reference_points);

        vert_count += hide.len;
        try descriptions.append(arena, try std.fmt.allocPrint(arena, "{s}:{d}/{d}", .{ part.shape, hide.len, part.verts.len }));
        if (hide.len == 0) continue;

        // 诊断：被藏顶点的 z 范围，回归时一眼看出是否误藏（乳沟/胸下/会阴/小腿应为空）。
        var zmin = reference_points[hide[0]][2];
        var zmax = zmin;
        for (hide[1..]) |vi| {
            zmin = @min(zmin, reference_points[vi][2]);
            zmax = @max(zmax, reference_points[vi][2]);
        }
        log.info("zap", "{s}: hidden {d}/{d} z=[{d:.1},{d:.1}]", .{ part.shape, hide.len, part.verts.len, zmin, zmax });

        const data_name = try std.fmt.allocPrint(arena, "{s}{s}", .{ part.shape, in.zap_name });
        const diff = try arena.alloc([3]f32, hide.len);
        @memset(diff, .{ 0, 1, 0 });
        try entries.append(arena, .{ .name = data_name, .idx = hide, .diff = diff });
        try rows.append(arena, .{ .data = data_name, .target = part.shape, .ext = null });
    }

    return .{
        .entries = entries.items,
        .rows = rows.items,
        .descriptions = descriptions.items,
        .vert_count = vert_count,
    };
}

/// 脚/手：把旧的作者部件表面投影到输出部件上。只有**在作者表面外侧**且距离大于
/// `surface_threshold` 的输出顶点才藏掉；作者表面内侧的顶点（例如脚被鞋腔压进去的部分）
/// 已被作者身体覆盖，不能藏，否则会在输出身体上打出洞。
fn projectOldParts(
    arena: std.mem.Allocator,
    old_parts: []const []const u8,
    in: *const HiddenInput,
    reference_points: []const [3]f64,
    surface_threshold: f64,
) ![]const u32 {
    var vert_parts: std.ArrayList([]const [3]f64) = .empty;
    var tri_parts: std.ArrayList([]const [3]u32) = .empty;
    var offset: u32 = 0;
    for (old_parts) |body| {
        const points = types.findPoints(in.conformed, body).?;
        try vert_parts.append(arena, points);
        const meta = types.metaLookupRenamed(in.metas, in.renames, body);
        const tris = if (meta) |m| m.tris else &.{};
        const shifted = try arena.alloc([3]u32, tris.len);
        for (tris, 0..) |t, i| shifted[i] = .{ t[0] + offset, t[1] + offset, t[2] + offset };
        try tri_parts.append(arena, shifted);
        offset += @intCast(points.len);
    }

    const verts = try vec.concatPoints(arena, vert_parts.items);
    const tris = try vec.concatTris(arena, tri_parts.items);
    if (tris.len == 0) return &.{};
    var projection = try field.project(arena, reference_points, verts, tris);
    defer projection.deinit();
    const closest = try field.interp(arena, verts, tris, projection.tri, projection.bary);
    const normals = try arena.alloc([3]f64, tris.len);
    for (tris, 0..) |t, i| normals[i] = field.faceNormal(verts[t[0]], verts[t[1]], verts[t[2]]);

    var keep: std.ArrayList(u32) = .empty;
    for (projection.tri, projection.dist, closest, 0..) |tri, distance, q, i| {
        if (distance <= surface_threshold) continue;
        if (vec.dot3(vec.sub3(reference_points[i], q), normals[tri]) > 0) {
            try keep.append(arena, @intCast(i));
        }
    }
    return keep.items;
}

/// 其余部件：把目标身体顶点反查回源空间，量它到作者身体表面的最近距离。
/// 作者有皮肤处距离 ≈ 0–1 单位；只有作者真裁掉的区域（表面缺失）距离才大，才需要藏掉目标身体补上。
/// 反查不可靠（inverse 距离 > INVERSE_MAX）或作者身体没有三角形时，保守不藏。
fn authorCutVertices(
    arena: std.mem.Allocator,
    ref: *const field.Reference,
    author_verts: []const [3]f64,
    author_tris: []const [3]u32,
    target_points: []const [3]f64,
) ![]const u32 {
    var keep: std.ArrayList(u32) = .empty;
    if (author_verts.len == 0 or author_tris.len == 0) return keep.items;

    var mapped = try ref.mapToSource(arena, target_points);
    defer mapped.deinit();
    var proj = try field.project(arena, mapped.pos, author_verts, author_tris);
    defer proj.deinit();

    for (0..target_points.len) |i| {
        if (mapped.dist[i] > INVERSE_MAX) continue;
        if (proj.dist[i] > COVERAGE_RADIUS) try keep.append(arena, @intCast(i));
    }
    return keep.items;
}
