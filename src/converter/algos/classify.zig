//! 浮空/贴附分类：在装配到参考 zero 体型之后（`gpos + field`）、任何 push/limitGap 之前算一次。
//!
//! 分类距离 `dist0` 与 `gap`（安全间隙）无关；`pipeline.fitShapes` 调用本模块，结果作为
//! `ShapeClass` 随 `slider.Geometry.classes` 传给滑块行生成，供悬空区域、法向跟随与 K=1 回退共用。

const std = @import("std");
const log = @import("foundation").log;
const geometry = @import("geometry.zig");
const field = @import("field.zig");
const knn = @import("nanoflann").KNN(f64, 3);

/// 一个装备形状的推挤前分类（所有切片由 arena 持有）。
pub const ShapeClass = struct {
    name: []const u8,
    /// 每顶点到参考身体的距离（`gpos + field`，推挤前）。
    dist0: []const f64,
    /// 悬空区域 K=1 回退用的最近参考顶点（同一推挤前投影）。
    nearest: knn.Neighbors,
    /// 悬空区域与附着前沿（`dist0 > float_threshold` 的连通分量）。
    hanging: geometry.Hanging,
};

/// 对装配到参考 zero 体型的顶点 `points` 做分类：投影距离、最近顶点、悬空区域。
/// `tris` 为空时，每个顶点各自成为孤立悬空区域。
pub fn build(
    arena: std.mem.Allocator,
    name: []const u8,
    points: []const [3]f64,
    tris: []const [3]u32,
    anti: *const geometry.Surface,
    float_threshold: f64,
) !ShapeClass {
    const projection = try anti.project(arena, points);
    return buildWithProjection(arena, name, points, tris, anti, float_threshold, &projection);
}

/// 从调用方已计算的同一批点投影构建分类；projection 必须与 points/anti 对应且由 arena 持有。
pub fn buildWithProjection(
    arena: std.mem.Allocator,
    name: []const u8,
    points: []const [3]f64,
    tris: []const [3]u32,
    anti: *const geometry.Surface,
    float_threshold: f64,
    projection: *const field.Projection,
) !ShapeClass {
    const nearest = if (anti.vert_index) |*idx|
        try idx.search(arena, points, 1)
    else blk: {
        var tmp_idx = try knn.Index.init(arena, anti.verts);
        defer tmp_idx.deinit();
        break :blk try tmp_idx.search(arena, points, 1);
    };
    const hanging = try geometry.buildHanging(arena, points.len, tris, projection.dist, float_threshold);
    return .{
        .name = name,
        .dist0 = projection.dist,
        .nearest = nearest,
        .hanging = hanging,
    };
}

/// 分类摘要日志（attached/floating 计数），用于验收与阈值校准。
pub fn logCounts(class: ShapeClass, nverts: usize) void {
    var floating: usize = 0;
    for (class.hanging.region_id) |rid| {
        if (rid != std.math.maxInt(u32)) floating += 1;
    }
    log.info("class", "{s}: attached {d}/{d}, floating {d}", .{ class.name, nverts - floating, nverts, floating });
}

/// 按形状名查找分类；形状数很小，线性扫描即可。
pub fn find(items: []const ShapeClass, name: []const u8) ?*const ShapeClass {
    for (items) |*item| {
        if (std.mem.eql(u8, item.name, name)) return item;
    }
    return null;
}

test "classify.build: 距离、最近点与悬空前沿使用同一投影" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verts = [_][3]f64{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    const surface_tris = [_][3]u32{.{ 0, 1, 2 }};
    var surface = try geometry.buildSurface(arena, &.{.{ .verts = &verts, .tris = &surface_tris }});
    defer surface.deinit();

    const points = [_][3]f64{ .{ 0.2, 0.2, 0 }, .{ 0.2, 0.2, 1 }, .{ 0.2, 0.2, 5 } };
    const tris = [_][3]u32{.{ 0, 1, 2 }};
    const class = try build(arena, "cloth", &points, &tris, &surface, 4.0);
    try std.testing.expectEqual(@as(usize, 3), class.dist0.len);
    try std.testing.expectApproxEqAbs(@as(f64, 0), class.dist0[0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1), class.dist0[1], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 5), class.dist0[2], 1e-9);
    try std.testing.expect(class.nearest.idxAt(2, 0) < verts.len);
    try std.testing.expectEqual(std.math.maxInt(u32), class.hanging.region_id[0]);
    try std.testing.expectEqual(std.math.maxInt(u32), class.hanging.region_id[1]);
    const region = class.hanging.region_id[2];
    try std.testing.expect(region != std.math.maxInt(u32));
    try std.testing.expectEqual(@as(usize, 2), class.hanging.fronts[region].len);

    const items = [_]ShapeClass{class};
    try std.testing.expect(find(&items, "cloth") == &items[0]);
    try std.testing.expect(find(&items, "missing") == null);
}

test "classify.build: 空形状网格产生空分类" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const verts = [_][3]f64{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    const tris = [_][3]u32{.{ 0, 1, 2 }};
    var surface = try geometry.buildSurface(arena, &.{.{ .verts = &verts, .tris = &tris }});
    defer surface.deinit();

    const class = try build(arena, "empty", &.{}, &.{}, &surface, 4.0);
    try std.testing.expectEqual(@as(usize, 0), class.dist0.len);
    try std.testing.expectEqual(@as(usize, 0), class.hanging.region_id.len);
    try std.testing.expectEqual(@as(usize, 0), class.hanging.fronts.len);
}
