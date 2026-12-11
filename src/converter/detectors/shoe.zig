//! 高跟靴的鞋侧拟合：脚只做 HiHeelz pose，鞋面按「真穿模」局部外推。
//!
//! 判据：
//!   - 鞋面的开放边界（脚趾/鞋底、靴筒口）附近露出脚 = 设计意图，不算穿模；
//!   - 只有脚穿出**连续封闭鞋面**（顶点到开放边界的距离 > OPENING_BAND）才推鞋。
//!
//! 流程：
//!   1. 选离脚最近、包住脚的鞋面（BDOR 是 `ShoesStockings`）；
//!   2. 在该鞋面上检测 true penetration / opening exposure；
//!   3. 所有近脚鞋层共享同一位移场外推（只推内衬会让内衬穿出外层靴壳）；
//!   4. 鞋面拓扑平滑 + 原始低处 z 钉住，保持鞋底接触面和外形曲线；
//!   5. 用剩余 signed 深度做少量残差闭合。
//!
//! 本模块不修改脚，只读取 `foot.pose` 的输出；也不持有跨转换状态。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const re = foundation.regex;
const text = foundation.text;
const vec = foundation.vec;
const bundle = @import("../bundle.zig");
const field = @import("../algos/field.zig");
const foot = @import("foot.zig");
const geometry = @import("../algos/geometry.zig");
const mesh_ops = @import("../algos/mesh_ops.zig");
const types = @import("../types.zig");
const knn = @import("nanoflann").KNN(f64, 3);
const nifcore = @import("nifcore");
const nifly = @import("nifly");
const SkyrimNIF = nifcore.skyrimnif;

/// 真穿模判定的开放边界带（u）：该带内的身体露出是设计开口。
const OPENING_BAND: f64 = 0.5;

/// 推挤沿脚法线的均匀外扩（u）。绝对尺寸不重要；0.5 是 BDOR 的甜点。
const INFLATE: f64 = 0.5;
/// 残差闭合每一轮沿法线的步长（u）。
const RESIDUAL_STEP: f64 = 0.15;
/// 推挤场从脚到鞋面的衰减：内半径内全量，外半径外归零。
const FADE_INNER: f64 = 2.5;
const FADE_OUTER: f64 = 5.0;
/// 第一轮/残差轮的鞋面拉普拉斯平滑次数。
const SMOOTH_ITERS: usize = 16;
const RESIDUAL_SMOOTH_ITERS: usize = 8;
/// 地面接触带：原 z ≤ z0+BAND 的顶点 z 完全钉住，到 FADE 处平滑恢复。
const CONTACT_BAND: f64 = 0.8;
const CONTACT_FADE: f64 = 2.5;
/// IDW 近邻数。
const K: usize = 8;
/// 选包脚鞋面的上限：中位距离超过它认为没有合适的鞋面。
const MAX_MEDIAN_DIST: f64 = 3.0;
/// 包脚鞋面的最少顶点数。
const MIN_SHAPE_VERTS: usize = 100;
/// 判定“鞋面外”的 signed 距离容差（u）。
const OUTSIDE_EPS: f64 = 0.02;
/// 产生非零位移的最小幅度（u）；低于它不记入 moved。
const MOVED_EPS: f64 = 1e-3;
/// 袜脚 clearance：脚区 mask 距离、最小顶点数、median 上限、目标间隙/最大外推。
const SOCK_MASK_DIST: f64 = 2.0;
const SOCK_MIN_VERTS: usize = 200;
const SOCK_MAX_MEDIAN: f64 = 0.8;
/// 直接复用身体 anti-clip 的目标间隙，以及轻量平滑次数。
const SOCK_MIN_GAP: f64 = 0.15;
const SOCK_SMOOTH_ITERS_SIMPLE: usize = 8;
/// 鞋底/袜底信号：形状最低点比脚最低点低超过它，按鞋处理，不做袜脚外扩。
const SOCK_SOLE_TOLERANCE: f64 = 0.2;

/// 鞋侧拟合输入。
pub const Input = struct {
    nif: *SkyrimNIF,
    records: []const types.Record,
    drop_names: []const []const u8,
    body_names: []const []const u8,
    metas: []const types.Meta,
    renames: []const types.Rename,
    /// 当前（fitShapes 后）装备全局点集；会被原地更新。
    conformed: []types.NamePoints,
    /// 脚 HiHeelz pose 后的全局顶点。
    foot: []const [3]f64,
    foot_tris: []const [3]u32,
    /// 脚的单侧修正（`foot.Result.correction`），取反后转移到鞋。
    correction: []const [3]f64,
};

/// 鞋侧拟合结果。
pub const Result = struct {
    /// 实际发生位移的鞋层名称（arena 持有）。
    moved: []const []const u8,
    /// 是否选到了包脚面（即使 true penetration 为 0）。用于区分“没有鞋”和“有鞋但无需推”。
    selected: bool = false,
};

fn emptyResult() Result {
    return .{ .moved = &.{}, .selected = false };
}

fn selectedNoMove() Result {
    return .{ .moved = &.{}, .selected = true };
}

/// 检测并推挤鞋面，消除脚穿出连续鞋面的部分。
pub fn pushFootClearance(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: Input) !Result {
    if (!hasUsableFoot(in)) return emptyResult();

    const foot_normals = try geometry.smoothNormals(allocator, in.foot, in.foot_tris);
    defer allocator.free(foot_normals);

    var state = try detectCombinedPenetration(allocator, in);
    const true_before = state.true_count;
    log.info("shoe", "combined: true penetration {d}/{d}, opening {d}, shapes {d}", .{
        true_before, in.foot.len, state.opening_count, state.shape_count,
    });
    if (true_before == 0) {
        state.deinit();
        return selectedNoMove();
    }

    const z0 = groundZ(in) orelse {
        state.deinit();
        return emptyResult();
    };

    var moved_names: std.ArrayList([]const u8) = .empty;
    var max_disp = try runPass(arena, allocator, in, &state, .push, SMOOTH_ITERS, z0, foot_normals, &moved_names);

    // 残差轮：推挤后仍有真穿模时，按剩余 signed 深度补。
    var round: usize = 0;
    while (round < 2) : (round += 1) {
        state.deinit();
        state = try detectCombinedPenetration(allocator, in);
        if (state.true_count == 0) break;
        max_disp = @max(max_disp, try runPass(arena, allocator, in, &state, .residual, RESIDUAL_SMOOTH_ITERS, z0, foot_normals, &moved_names));
    }

    state.deinit();
    state = try detectCombinedPenetration(allocator, in);
    log.info("shoe", "after push true {d}, opening {d}, max disp {d:.2}", .{
        state.true_count, state.opening_count, max_disp,
    });
    const moved = moved_names.items;
    state.deinit();
    return .{ .moved = moved, .selected = true };
}

/// 袜脚 clearance：无鞋面选中的内嵌脚袜子，直接复用身体 anti-clip 把袜子推出输出脚。
/// 与 `pushFootClearance` 同级、在 pose 之后。
pub fn pushSockClearance(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: Input) !Result {
    if (!hasUsableFoot(in)) return emptyResult();
    const z0 = groundZ(in) orelse return emptyResult();
    const foot_min_z = blk: {
        var m = std.math.inf(f64);
        for (in.foot) |p| m = @min(m, p[2]);
        break :blk m;
    };
    const parts = [_]geometry.SurfacePart{
        .{ .verts = in.foot, .tris = in.foot_tris },
    };
    var foot_surface = try geometry.buildSurface(arena, &parts);
    defer foot_surface.deinit();

    var moved_names: std.ArrayList([]const u8) = .empty;

    for (in.records, in.conformed) |record, *item| {
        if (text.containsName(in.drop_names, record.name)) continue;
        if (item.points.len < SOCK_MIN_VERTS) continue;
        const meta = types.metaLookupRenamed(in.metas, in.renames, record.name) orelse continue;
        if (meta.tris.len == 0) continue;

        const shape_min_z = vec.minZ(item.points);
        if (shape_min_z < foot_min_z - SOCK_SOLE_TOLERANCE) continue;

        var projection = try foot_surface.project(allocator, item.points);
        defer projection.deinit();
        const n = item.points.len;
        const masked_dist = try allocator.alloc(f64, n);
        defer allocator.free(masked_dist);
        var masked_count: usize = 0;
        for (projection.dist) |d| {
            if (d < SOCK_MASK_DIST) {
                masked_dist[masked_count] = d;
                masked_count += 1;
            }
        }
        if (masked_count < SOCK_MIN_VERTS) continue;
        std.mem.sort(f64, masked_dist[0..masked_count], {}, std.sort.asc(f64));
        const median = masked_dist[masked_count / 2];
        if (median > SOCK_MAX_MEDIAN) continue;

        // 直接复用身体 anti-clip：把脚当成目标表面，把陷在脚里/间隙不足的袜子顶点推出去。
        const delta = try geometry.pushOut(allocator, &foot_surface, item.points, SOCK_MIN_GAP, null);
        defer allocator.free(delta);
        try mesh_ops.smoothDisplacement(allocator, delta, meta.tris, SOCK_SMOOTH_ITERS_SIMPLE);

        // 袜子没有鞋底：只把“会低于地面”的 z 分量夹回地面，保留脚跟的横向外推。
        for (0..n) |i| {
            if (delta[i][2] == 0) continue;
            const new_z = item.points[i][2] + delta[i][2];
            if (new_z < z0) delta[i][2] = z0 - item.points[i][2];
        }
        const disp = maxLength(delta);
        if (disp <= MOVED_EPS) continue;

        try applyShapeDelta(allocator, in.nif, record, item, delta);
        try text.pushUnique(&moved_names, arena, record.name);
        log.info("sock", "{s}: pushOut max {d:.2}, moved verts {d}/{d}, median {d:.2}", .{
            record.name, disp, countMoved(delta), n, median,
        });
    }

    if (moved_names.items.len == 0) return emptyResult();
    return .{ .moved = moved_names.items, .selected = true };
}

/// 鞋面/袜脚 clearance 结果：选中鞋面时不再做袜脚外扩，二者互斥。
pub const FootClearance = struct {
    shoe: ?Result = null,
    sock: ?Result = null,
};

/// 执行完整的脚部间隙处理（鞋面优先，未选中时才做袜脚外扩）。
pub fn processFootClearanceLayers(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    in: Input,
    noheel: bool,
    out_feet: ?*const bundle.LoadedSegment,
) !FootClearance {
    if (noheel or out_feet == null) return .{};

    const shoe_result = try pushFootClearance(arena, allocator, in);
    // 选到鞋面就不做袜脚外扩：鞋侧场已经覆盖近脚层；长袜/裤袜不会被鞋面选中。
    if (shoe_result.selected) return .{ .shoe = shoe_result };
    return .{ .shoe = shoe_result, .sock = try pushSockClearance(arena, allocator, in) };
}

fn countMoved(delta: []const [3]f64) usize {
    var c: usize = 0;
    for (delta) |d| {
        if (@abs(d[0]) + @abs(d[1]) + @abs(d[2]) > MOVED_EPS) c += 1;
    }
    return c;
}

fn hasUsableFoot(in: Input) bool {
    return in.foot.len != 0 and in.foot_tris.len != 0 and in.correction.len == in.foot.len;
}

/// 装备当前最低 z（只用于非旧身体形状）；没有可用形状时返回 null。
fn groundZ(in: Input) ?f64 {
    var z0 = std.math.inf(f64);
    for (in.records, in.conformed) |record, item| {
        if (text.containsName(in.drop_names, record.name)) continue;
        for (item.points) |p| z0 = @min(z0, p[2]);
    }
    return if (std.math.isFinite(z0)) z0 else null;
}

const PassKind = enum { push, residual };

/// 对全部近脚鞋层施加同一位移场；返回本 pass 的最大位移。
fn runPass(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    in: Input,
    state: *const Detect,
    kind: PassKind,
    smooth_iters: usize,
    z0: f64,
    foot_normals: []const [3]f64,
    moved_names: *std.ArrayList([]const u8),
) !f64 {
    var max_disp: f64 = 0;
    for (in.records, in.conformed) |record, *item| {
        if (text.containsName(in.drop_names, record.name)) continue;
        if (item.points.len == 0) continue;
        const meta = types.metaLookupRenamed(in.metas, in.renames, record.name) orelse continue;
        if (meta.tris.len == 0) continue;

        const original_z = try allocator.alloc(f64, item.points.len);
        defer allocator.free(original_z);
        for (item.points, 0..) |p, i| original_z[i] = p[2];

        var mask: ?[]f64 = try in.nif.alphas(allocator, &record.info);
        if (mask) |m| {
            var any_active = false;
            for (m) |val| {
                if (val > 0.01) {
                    any_active = true;
                    break;
                }
            }
            if (!any_active) {
                allocator.free(m);
                mask = null;
            } else {
                try geometry.spreadMask(allocator, m, meta.tris, 3);
            }
        }
        defer if (mask) |m| allocator.free(m);

        const delta = try allocator.alloc([3]f64, item.points.len);
        defer allocator.free(delta);
        @memset(delta, .{ 0, 0, 0 });

        try buildShoeField(
            allocator,
            delta,
            item.points,
            in.foot,
            if (kind == .push) in.correction else null,
            foot_normals,
            state.true_mask,
            mask,
            if (kind == .push) INFLATE else RESIDUAL_STEP,
        );
        try mesh_ops.smoothDisplacement(allocator, delta, meta.tris, smooth_iters);
        pinContact(delta, original_z, z0);
        try applyShapeDelta(allocator, in.nif, record, item, delta);

        const disp = maxLength(delta);
        if (disp > MOVED_EPS) {
            try text.pushUnique(moved_names, arena, record.name);
            max_disp = @max(max_disp, disp);
        }
    }
    return max_disp;
}

const WELD_EPS: f64 = 1e-4;

const Detect = struct {
    /// 只标记 true penetration；opening exposure 为 false。
    true_mask: []bool,
    true_count: usize,
    opening_count: usize,
    shape_count: usize,
    allocator: std.mem.Allocator,

    fn deinit(self: *Detect) void {
        self.allocator.free(self.true_mask);
        self.* = undefined;
    }
};

/// 聚合 NIF 中所有相关的鞋层形状共同生成穿模掩码。
fn detectCombinedPenetration(allocator: std.mem.Allocator, in: Input) !Detect {
    const true_mask = try allocator.alloc(bool, in.foot.len);
    @memset(true_mask, false);
    var true_count: usize = 0;
    var total_opening: usize = 0;
    var shape_count: usize = 0;

    var foot_index = try knn.Index.init(allocator, in.foot);
    defer foot_index.deinit();

    for (in.records, in.conformed) |record, item| {
        if (text.containsName(in.drop_names, record.name)) continue;
        if (text.containsName(in.body_names, record.name)) continue;

        if (item.points.len < MIN_SHAPE_VERTS) continue;

        const meta = types.metaLookupRenamed(in.metas, in.renames, record.name) orelse continue;
        if (meta.tris.len == 0) continue;

        // 启发式：计算中位距离，排除离参考身体极近（< 0.1）的内嵌身体层。
        var near = try foot_index.search(allocator, item.points, 1);
        defer near.deinit();
        const dists = try allocator.alloc(f64, item.points.len);
        defer allocator.free(dists);
        for (0..item.points.len) |i| dists[i] = near.distAt(i, 0);
        std.mem.sort(f64, dists, {}, std.sort.asc(f64));
        const median = dists[dists.len / 2];

        // 如果名字包含 feet/body 且中位距离极小，认为是参考身体。
        if (isBodyName(record.name) and median < 0.1) continue;
        // 如果离脚太远，也不是我们要拟合的鞋面。
        if (median > MAX_MEDIAN_DIST) continue;

        var state = try detectPenetration(allocator, in.foot, item.points, meta.tris);
        defer state.deinit();

        for (state.true_mask, 0..) |m, i| {
            if (m and !true_mask[i]) {
                true_mask[i] = true;
                true_count += 1;
            }
        }
        total_opening += state.opening_count;
        shape_count += 1;
    }

    return .{
        .true_mask = true_mask,
        .true_count = true_count,
        .opening_count = total_opening,
        .shape_count = shape_count,
        .allocator = allocator,
    };
}

/// 把脚顶点投影到鞋面，算 signed 距离和到开放边界的距离，分类 true/opening。
fn detectPenetration(
    allocator: std.mem.Allocator,
    foot_points: []const [3]f64,
    shoe_points: []const [3]f64,
    shoe_tris: []const [3]u32,
) !Detect {
    var projection = try field.project(allocator, foot_points, shoe_points, shoe_tris);
    defer projection.deinit();
    const closest = try field.interp(allocator, shoe_points, shoe_tris, projection.tri, projection.bary);
    defer allocator.free(closest);

    const signed = try allocator.alloc(f64, foot_points.len);
    defer allocator.free(signed);
    for (foot_points, closest, projection.tri, 0..) |p, q, tri, i| {
        const n = field.faceNormal(
            shoe_points[shoe_tris[tri][0]],
            shoe_points[shoe_tris[tri][1]],
            shoe_points[shoe_tris[tri][2]],
        );
        signed[i] = vec.dot3(vec.sub3(p, q), n);
    }

    const ob = try mesh_ops.OpenBoundary.buildWithEps(allocator, shoe_points, shoe_tris, WELD_EPS);
    defer ob.deinit(allocator);
    var boundary_points: std.ArrayList([3]f64) = .empty;
    defer boundary_points.deinit(allocator);
    for (shoe_points, ob.vert_on_boundary) |p, is_b| {
        if (is_b) try boundary_points.append(allocator, p);
    }
    const boundary_dist = try allocator.alloc(f64, foot_points.len);
    defer allocator.free(boundary_dist);
    @memset(boundary_dist, std.math.inf(f64));
    if (boundary_points.items.len != 0) {
        var boundary_index_tree = try knn.Index.init(allocator, boundary_points.items);
        defer boundary_index_tree.deinit();
        var near = try boundary_index_tree.search(allocator, closest, 1);
        defer near.deinit();
        for (0..closest.len) |i| boundary_dist[i] = near.distAt(i, 0);
    }

    const true_mask = try allocator.alloc(bool, foot_points.len);
    errdefer allocator.free(true_mask);
    var true_count: usize = 0;
    var opening_count: usize = 0;
    for (signed, boundary_dist, true_mask) |s, bd, *flag| {
        const outside = s > OUTSIDE_EPS;
        flag.* = outside and bd > OPENING_BAND;
        if (flag.*) {
            true_count += 1;
        } else if (outside) {
            opening_count += 1;
        }
    }
    return .{
        .true_mask = true_mask,
        .true_count = true_count,
        .opening_count = opening_count,
        .shape_count = 1,
        .allocator = allocator,
    };
}

/// 鞋面外推位移场：从 true penetration 脚顶点 IDW 采样法线（及首轮可选的脚单侧修正）。
fn buildShoeField(
    allocator: std.mem.Allocator,
    delta: [][3]f64,
    shoe: []const [3]f64,
    foot_points: []const [3]f64,
    foot_correction: ?[]const [3]f64,
    foot_normals: []const [3]f64,
    true_mask: []const bool,
    shoe_mask: ?[]const f64,
    inflate: f64,
) !void {
    var sources: std.ArrayList([3]f64) = .empty;
    defer sources.deinit(allocator);
    var corrections: std.ArrayList([3]f64) = .empty;
    defer corrections.deinit(allocator);
    var normals: std.ArrayList([3]f64) = .empty;
    defer normals.deinit(allocator);
    for (foot_points, foot_normals, true_mask, 0..) |p, normal, is_true, idx| {
        if (!is_true) continue;
        try sources.append(allocator, p);
        try normals.append(allocator, normal);
        if (foot_correction) |fc| try corrections.append(allocator, fc[idx]);
    }
    if (sources.items.len == 0) return;

    var index = try knn.Index.init(allocator, sources.items);
    defer index.deinit();
    var near = try index.search(allocator, shoe, K);
    defer near.deinit();

    for (shoe, 0..) |_, i| {
        const d0 = near.distAt(i, 0);
        if (d0 >= FADE_OUTER) continue;

        var sum_w: f64 = 0;
        var sampled_correction = [3]f64{ 0, 0, 0 };
        var sampled_normal = [3]f64{ 0, 0, 0 };
        for (0..near.k) |j| {
            const w = field.idwWeight(near.distAt(i, j));
            const si = near.idxAt(i, j);
            sum_w += w;
            sampled_normal = vec.add3(sampled_normal, vec.mul3(normals.items[si], w));
            if (foot_correction != null) {
                sampled_correction = vec.add3(sampled_correction, vec.mul3(corrections.items[si], w));
            }
        }
        if (sum_w <= 0) continue;

        const normal = vec.normalizeOr(sampled_normal, sampled_normal);
        const fade = fadeWeight(d0, FADE_INNER, FADE_OUTER);
        const m = if (shoe_mask) |arr| arr[i] else 1.0;
        const base = if (foot_correction != null)
            vec.sub3(vec.mul3(normal, inflate), vec.mul3(sampled_correction, 1.0 / sum_w))
        else
            vec.mul3(normal, inflate);
        delta[i] = vec.mul3(base, fade * m);
    }
}

fn fadeWeight(dist: f64, inner: f64, outer: f64) f64 {
    if (dist <= inner) return 1.0;
    if (dist >= outer) return 0.0;
    return smoothstep(1.0 - (dist - inner) / (outer - inner));
}

/// 地面接触带：原 z 越低，z 位移越小；低处完全钉住。
fn pinContact(delta: [][3]f64, original_z: []const f64, z0: f64) void {
    for (delta, original_z) |*d, z| {
        const t = std.math.clamp((z - (z0 + CONTACT_BAND)) / (CONTACT_FADE - CONTACT_BAND), 0.0, 1.0);
        d[2] *= smoothstep(t);
    }
}

fn smoothstep(t: f64) f64 {
    return t * t * (3.0 - 2.0 * t);
}

fn applyShapeDelta(
    allocator: std.mem.Allocator,
    nif: *SkyrimNIF,
    record: types.Record,
    points: *types.NamePoints,
    delta: []const [3]f64,
) !void {
    const local = try nif.positions(allocator, &record.info);
    defer allocator.free(local);
    const local_delta = if (record.skinned) delta else try nif.to_local_delta(allocator, &record.info, delta);
    defer if (!record.skinned) allocator.free(local_delta);

    const new_local = try vec.addVecs(allocator, local, local_delta);
    defer allocator.free(new_local);
    try nif.set_positions(&record.info, new_local);
    for (points.points, delta) |*p, d| p.* = vec.add3(p.*, d);
}

fn maxLength(values: []const [3]f64) f64 {
    var maximum: f64 = 0;
    for (values) |v| maximum = @max(maximum, vec.len3(v));
    return maximum;
}

fn isBodyName(name: []const u8) bool {
    return re.isMatchIgnoreCase("feet|body", name) catch false;
}

/// 在已打开的 `file` 中重算并设置被移动形状的法线。返回是否发生了任何修改。
pub fn recalcMovedNormalsInto(
    allocator: std.mem.Allocator,
    file: *nifly.File,
    moved: []const []const u8,
    metas: []const types.Meta,
    renames: []const types.Rename,
    conformed: []const types.NamePoints,
) !bool {
    if (moved.len == 0) return false;
    var changed = false;
    for (moved) |name| {
        const points = types.findPoints(conformed, name) orelse continue;
        const meta = types.metaLookupRenamed(metas, renames, name) orelse continue;
        if (meta.tris.len == 0) continue;
        if (try foot.recalcShapeNormalsInto(allocator, file, name, points, meta.tris)) changed = true;
    }
    return changed;
}
