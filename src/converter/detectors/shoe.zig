//! 统一的脚部清障（`Shoe → Foot`）：脚保持官方高跟 morph 只读，鞋/靴/袜统一按自身表面采样
//! 投影到摆姿输出脚，沿脚外法线局部外推到 `min_gap` 并带动外层装饰/重合贴花联动。
//!
//! 关键不变量：
//!   - `Shoe → Foot` 方向 + 三角形绕向门控（`winding_dot >= -0.25`）天然免疫鞋垫/内衬误检，
//!     无需开放边界启发式或回滚补丁；
//!   - 复用 `clipping_fix.generateSamples` 覆盖顶点、面质心与长边细分，捕捉低模面片弦切穿模；
//!   - 源脚因果保护（`src_sd < SRC_REST_GUARD`）跳过作者原本深埋脚内的锚点，防止鞋面膨胀；
//!   - 共享局部外推场（IDW + smoothstep）+ 数据保真调和平滑 + 接缝焊接 + 地面接触带 z 钉住，
//!     保证多层饰件与重合贴花同步平滑位移、鞋底稳固接地。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const text = foundation.text;
const vec = foundation.vec;
const bundle = @import("../bundle.zig");
const bvh = @import("../algos/bvh.zig");
const clipping_fix = @import("../algos/clipping_fix.zig");
const field = @import("../algos/field.zig");
const foot = @import("foot.zig");
const geometry = @import("../algos/geometry.zig");
const mesh_ops = @import("../algos/mesh_ops.zig");
const types = @import("../types.zig");
const knn = @import("nanoflann").KNN(f64, 3);
const nifcore = @import("nifcore");
const nifly = @import("nifly");
const SkyrimNIF = nifcore.skyrimnif;

/// 最大穿模检测距离（u）；超出视为悬空/非包脚区域。
const MAX_PEN_DIST: f64 = 1.5;
/// 源脚因果保护门槛（u）：源静息态相对源脚 `E_feet` 已深埋低于该值的采样视为作者内衬/底锚，跳过直推。
const SRC_REST_GUARD: f64 = -0.15;
/// 三角形外法线与脚外法线点积下限：低于该值视为反向内衬或鞋垫顶面，跳过直推。
const MIN_WINDING_DOT: f64 = -0.25;
/// 单轮最大外推步长（u）与最多轮数。
const MAX_PUSH_STEP: f64 = 0.80;
const MAX_PUSH_ROUNDS: usize = 2;
/// 跨层/邻域共享外推场衰减半径（u）：内半径内全量跟随，外半径外归零。
const LAYER_INNER: f64 = 0.3;
const LAYER_OUTER: f64 = 1.2;
const IDW_K: usize = 8;
/// 数据保真调和平滑参数（直接穿入顶点保留至少 90% 幅值，防止平滑拉回脚内）。
const SMOOTH_ITERS: usize = 8;
const SMOOTH_DATA_WEIGHT: f64 = 3.0;
const SMOOTH_DIRECT_MIN_RATIO: f64 = 0.90;
const SMOOTH_CARRY_WEIGHT: f64 = 0.25;
/// 地面接触带：有鞋底的形状原 z ≤ z0+BAND 时 z 完全钉住，到 FADE 处平滑恢复。
const CONTACT_BAND: f64 = 0.8;
const CONTACT_FADE: f64 = 2.5;
/// 鞋底判定容差（u）：形状最低点低于脚最低点超过它视为带鞋底鞋靴，否则按袜类仅夹紧 z ≥ z0。
const SOLE_TOLERANCE: f64 = 0.2;
/// 产生非零位移的最小幅度（u）；低于它不写回 NIF、不记入 moved。
const MOVED_EPS: f64 = 1e-3;

/// 脚部清障统一输入（鞋靴与袜类共用同一求解器）。
pub const Input = struct {
    nif: *SkyrimNIF,
    records: []const types.Record,
    drop_names: []const []const u8,
    metas: []const types.Meta,
    renames: []const types.Rename,
    /// `fitting.fit` 已读取并扩散过的顶点色保护掩码。
    masks: []const types.NameMask = &.{},
    /// 当前（fitShapes 后）装备全局点集；会被原地更新。
    conformed: []types.NamePoints,
    /// 输出脚官方高跟 pose 后的全局顶点与三角形。
    foot: []const [3]f64,
    foot_tris: []const [3]u32,
    /// 可选：源内嵌脚 `E_feet`（用于因果静息保护，跳过作者原本深埋脚内的锚点）。
    src_foot: []const [3]f64 = &.{},
    src_foot_tris: []const [3]u32 = &.{},
    /// 目标安全净距（直接复用用户配置的 `min_gap`）。
    min_gap: f64 = 0.1,
};

/// 脚部清障结果。
pub const Result = struct {
    /// 实际发生位移的装备形状名称（arena 持有）。
    moved: []const []const u8 = &.{},
};

/// 供 `geometry_stage` 调用的统一入口（平底无脚裤袜或无输出脚时跳过）。
pub fn processFootClearance(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    in: Input,
    noheel: bool,
    out_feet: ?*const bundle.LoadedSegment,
) !Result {
    if (noheel or out_feet == null) return .{};
    return pushFootClearance(arena, allocator, in);
}

/// 对所有接近输出脚的非丢弃装备形状执行统一 `Shoe → Foot` 清障并写回 NIF。
pub fn pushFootClearance(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: Input) !Result {
    if (in.foot.len == 0 or in.foot_tris.len == 0) return .{};
    const z0 = groundZ(in) orelse return .{};

    var shapes: std.ArrayList(ShapeView) = .empty;
    defer shapes.deinit(allocator);
    var rec_indices: std.ArrayList(usize) = .empty;
    defer rec_indices.deinit(allocator);

    for (in.records, in.conformed, 0..) |record, *item, ri| {
        if (text.containsName(in.drop_names, record.name)) continue;
        if (item.points.len == 0) continue;
        const meta = types.metaLookupRenamed(in.metas, in.renames, record.name) orelse continue;
        if (meta.tris.len == 0) continue;
        try shapes.append(allocator, .{
            .points = item.points,
            .src_points = record.gpos,
            .tris = meta.tris,
            .mask = types.findMask(in.masks, record.name),
        });
        try rec_indices.append(allocator, ri);
    }
    if (shapes.items.len == 0) return .{};

    var solved = try solveClearance(allocator, .{
        .shapes = shapes.items,
        .foot = in.foot,
        .foot_tris = in.foot_tris,
        .src_foot = in.src_foot,
        .src_foot_tris = in.src_foot_tris,
        .min_gap = in.min_gap,
        .z0 = z0,
    });
    defer solved.deinit(allocator);

    var moved_names: std.ArrayList([]const u8) = .empty;
    for (rec_indices.items, solved.per_shape) |ri, delta_opt| {
        const delta = delta_opt orelse continue;
        try writeShapeDeltaToNif(allocator, in.nif, in.records[ri], delta);
        try text.pushUnique(&moved_names, arena, in.records[ri].name);
    }

    if (solved.samples_pushed > 0 or moved_names.items.len > 0) {
        log.info("shoe", "clearance: samples {d}, moved shapes {d}, max disp {d:.2}", .{
            solved.samples_pushed, moved_names.items.len, solved.max_disp,
        });
    }
    return .{ .moved = moved_names.items };
}

// ------------------------------------------------------------------ 纯几何核心求解器

const ShapeView = struct {
    points: [][3]f64,
    src_points: []const [3]f64,
    tris: []const [3]u32,
    mask: ?[]const f64 = null,
};

const SolveInput = struct {
    shapes: []ShapeView,
    foot: []const [3]f64,
    foot_tris: []const [3]u32,
    src_foot: []const [3]f64 = &.{},
    src_foot_tris: []const [3]u32 = &.{},
    min_gap: f64,
    z0: f64,
};

const SolveResult = struct {
    per_shape: []?[][3]f64,
    samples_pushed: usize = 0,
    max_disp: f64 = 0,

    fn deinit(self: *SolveResult, allocator: std.mem.Allocator) void {
        for (self.per_shape) |opt| {
            if (opt) |buf| allocator.free(buf);
        }
        allocator.free(self.per_shape);
        self.* = undefined;
    }
};

const Candidate = struct {
    shape_idx: usize,
    samples: clipping_fix.SampleSet,
    adj: mesh_ops.EdgeAdjacency,
    src_buried: ?[]bool,
    original_z: []f64,
    movable: ?[]bool,
    has_sole: bool,
};

fn solveClearance(allocator: std.mem.Allocator, in: SolveInput) !SolveResult {
    const per_shape = try allocator.alloc(?[][3]f64, in.shapes.len);
    @memset(per_shape, null);
    errdefer {
        for (per_shape) |opt| {
            if (opt) |buf| allocator.free(buf);
        }
        allocator.free(per_shape);
    }

    if (in.shapes.len == 0 or in.foot.len == 0 or in.foot_tris.len == 0) {
        return .{ .per_shape = per_shape };
    }

    var scratch_state = std.heap.ArenaAllocator.init(allocator);
    defer scratch_state.deinit();
    const scratch = scratch_state.allocator();

    const target_gap = if (std.math.isFinite(in.min_gap) and in.min_gap > 0) in.min_gap else 0.0;
    const foot_min_z = vec.minZ(in.foot);

    var foot_surface = try geometry.buildSurface(scratch, &.{.{ .verts = in.foot, .tris = in.foot_tris }});
    defer foot_surface.deinit();
    const foot_view = foot_surface.clipView();
    const foot_ob = try mesh_ops.OpenBoundary.build(scratch, in.foot, in.foot_tris);

    const foot_raw_box = bboxOfPoints(in.foot);
    const foot_pen_box = foot_raw_box.expand(@floatCast(MAX_PEN_DIST + 0.25));
    const foot_near_box = foot_raw_box.expand(@floatCast(MAX_PEN_DIST + LAYER_OUTER + 0.25));

    var src_surface: ?geometry.Surface = null;
    defer if (src_surface) |*s| s.deinit();
    var src_ob: ?mesh_ops.OpenBoundary = null;
    if (in.src_foot.len > 0 and in.src_foot_tris.len > 0) {
        src_surface = try geometry.buildSurface(scratch, &.{.{ .verts = in.src_foot, .tris = in.src_foot_tris }});
        src_ob = try mesh_ops.OpenBoundary.build(scratch, in.src_foot, in.src_foot_tris);
    }
    const src_view: ?geometry.ClipBodyView = if (src_surface) |*s| s.clipView() else null;
    const src_ob_ptr: ?*const mesh_ops.OpenBoundary = if (src_ob) |*ob| ob else null;

    var candidates: std.ArrayList(Candidate) = .empty;
    for (in.shapes, 0..) |shape, si| {
        if (shape.points.len == 0 or shape.tris.len == 0) continue;
        if (!bboxOfPoints(shape.points).overlaps(foot_near_box)) continue;

        const samples = try clipping_fix.generateSamples(scratch, .{ .verts = shape.points, .tris = shape.tris });
        const adj = try mesh_ops.EdgeAdjacency.build(scratch, shape.points.len, shape.tris);
        const original_z = try scratch.alloc(f64, shape.points.len);
        for (shape.points, original_z) |p, *dst| dst.* = p[2];

        const movable: ?[]bool = if (shape.mask) |m| blk: {
            const mv = try scratch.alloc(bool, shape.points.len);
            for (0..shape.points.len) |i| {
                mv[i] = i < m.len and std.math.isFinite(m[i]) and m[i] > 0.01;
            }
            break :blk mv;
        } else null;

        const src_buried: ?[]bool = if (src_view != null and shape.src_points.len == shape.points.len) blk: {
            const sv = src_view.?;
            const buried = try scratch.alloc(bool, samples.items.len);
            for (samples.items, buried) |s, *dst| {
                dst.* = false;
                if (s.tri >= shape.tris.len) continue;
                const gt = shape.tris[s.tri];
                if (gt[0] >= shape.src_points.len or gt[1] >= shape.src_points.len or gt[2] >= shape.src_points.len) continue;
                const sp = clipping_fix.interpTri3(shape.src_points, gt, s.bary);
                const hit = sv.closestPoint(sp);
                if (hit.dist > MAX_PEN_DIST) continue;
                const bh = clipping_fix.evalBodyHit(sp, hit, sv, src_ob_ptr) orelse continue;
                dst.* = bh.sd < SRC_REST_GUARD;
            }
            break :blk buried;
        } else null;

        try candidates.append(scratch, .{
            .shape_idx = si,
            .samples = samples,
            .adj = adj,
            .src_buried = src_buried,
            .original_z = original_z,
            .movable = movable,
            .has_sole = vec.minZ(shape.points) < foot_min_z - SOLE_TOLERANCE,
        });
    }
    if (candidates.items.len == 0) return .{ .per_shape = per_shape };

    var total_samples_pushed: usize = 0;

    for (0..MAX_PUSH_ROUNDS) |_| {
        var round_arena_state = std.heap.ArenaAllocator.init(allocator);
        defer round_arena_state.deinit();
        const round_alloc = round_arena_state.allocator();

        var sources_pos: std.ArrayList([3]f64) = .empty;
        var sources_vec: std.ArrayList([3]f64) = .empty;
        const own_deltas = try round_alloc.alloc([][3]f64, candidates.items.len);
        const directs = try round_alloc.alloc([]bool, candidates.items.len);

        for (candidates.items, 0..) |cand, ci| {
            const shape = in.shapes[cand.shape_idx];
            const n = shape.points.len;
            const delta = try round_alloc.alloc([3]f64, n);
            @memset(delta, .{ 0, 0, 0 });
            const direct = try round_alloc.alloc(bool, n);
            @memset(direct, false);
            own_deltas[ci] = delta;
            directs[ci] = direct;

            for (cand.samples.items, 0..) |s, si| {
                if (cand.src_buried) |buried| if (buried[si]) continue;
                if (s.tri >= shape.tris.len) continue;
                const gt = shape.tris[s.tri];
                if (gt[0] >= n or gt[1] >= n or gt[2] >= n) continue;

                const p = clipping_fix.interpTri3(shape.points, gt, s.bary);
                if (!foot_pen_box.containsPoint64(p)) continue;

                const bvh_hit = foot_view.closestPoint(p);
                if (bvh_hit.dist > MAX_PEN_DIST) continue;
                const bh = clipping_fix.evalBodyHit(p, bvh_hit, foot_view, &foot_ob) orelse continue;

                const garment_n = vec.cross3(
                    vec.sub3(shape.points[gt[1]], shape.points[gt[0]]),
                    vec.sub3(shape.points[gt[2]], shape.points[gt[0]]),
                );
                const gn_len = vec.len3(garment_n);
                if (!std.math.isFinite(gn_len) or gn_len <= 1e-12) continue;
                const winding_dot = vec.dot3(garment_n, bh.normal) / gn_len;
                if (!std.math.isFinite(winding_dot) or winding_dot < MIN_WINDING_DOT) continue;

                if (bh.sd >= target_gap or bh.sd <= -MAX_PEN_DIST) continue;

                const amount = @min(target_gap - bh.sd, MAX_PUSH_STEP);
                if (!std.math.isFinite(amount) or amount <= 0) continue;

                const raw_delta = vec.mul3(bh.normal, amount);
                var sample_mask_sum: f64 = 0;
                for (gt, s.bary) |v, bary| {
                    if (bary <= 0) continue;
                    const mw = maskWeight(shape.mask, v);
                    sample_mask_sum += bary * mw;
                    if (mw <= 0) continue;
                    const cand_delta = vec.mul3(raw_delta, mw);
                    if (vec.len2(cand_delta) > vec.len2(delta[v])) delta[v] = cand_delta;
                    direct[v] = true;
                }
                if (sample_mask_sum > 0.01) {
                    try sources_pos.append(round_alloc, p);
                    try sources_vec.append(round_alloc, vec.mul3(raw_delta, @min(sample_mask_sum, 1.0)));
                    total_samples_pushed += 1;
                }
            }
        }

        if (sources_pos.items.len == 0) break;

        var src_index = try knn.Index.init(allocator, sources_pos.items);
        defer src_index.deinit();

        var round_max_disp: f64 = 0;
        for (candidates.items, 0..) |cand, ci| {
            const shape = &in.shapes[cand.shape_idx];
            const delta = own_deltas[ci];
            const direct = directs[ci];

            var any_active = try carryFromSources(
                allocator,
                shape.points,
                shape.mask,
                direct,
                delta,
                &src_index,
                sources_vec.items,
            );
            if (!any_active) {
                for (direct) |d| {
                    if (d) {
                        any_active = true;
                        break;
                    }
                }
            }
            if (!any_active) continue;

            const weights = try round_alloc.alloc(f64, shape.points.len);
            for (direct, weights) |is_direct, *w| w.* = if (is_direct) 1.0 else SMOOTH_CARRY_WEIGHT;

            try mesh_ops.smoothField(allocator, cand.adj, delta, null, cand.movable, weights, .{
                .iters = SMOOTH_ITERS,
                .data_weight = SMOOTH_DATA_WEIGHT,
                .direct = direct,
                .direct_min_ratio = SMOOTH_DIRECT_MIN_RATIO,
            });
            try mesh_ops.weldSeams(allocator, shape.points, delta, cand.movable);

            if (cand.has_sole) {
                pinContact(delta, cand.original_z, in.z0);
            } else {
                clampGroundZ(delta, shape.points, in.z0);
            }

            const disp = maxLength(delta);
            if (disp <= MOVED_EPS) continue;
            round_max_disp = @max(round_max_disp, disp);

            const acc = if (per_shape[cand.shape_idx]) |existing| existing else blk: {
                const buf = try allocator.alloc([3]f64, shape.points.len);
                @memset(buf, .{ 0, 0, 0 });
                per_shape[cand.shape_idx] = buf;
                break :blk buf;
            };
            for (shape.points, delta, acc) |*p, d, *a| {
                p.* = vec.add3(p.*, d);
                a.* = vec.add3(a.*, d);
            }
        }
        if (round_max_disp <= MOVED_EPS) break;
    }

    var total_max_disp: f64 = 0;
    for (per_shape) |*opt| {
        const buf = opt.* orelse continue;
        const disp = maxLength(buf);
        if (disp <= MOVED_EPS) {
            allocator.free(buf);
            opt.* = null;
        } else {
            total_max_disp = @max(total_max_disp, disp);
        }
    }

    return .{
        .per_shape = per_shape,
        .samples_pushed = total_samples_pushed,
        .max_disp = total_max_disp,
    };
}

/// 用共享外推源场带动非直接穿入顶点（同层平滑过渡 + 外层饰件/扣件联动）。
fn carryFromSources(
    allocator: std.mem.Allocator,
    points: []const [3]f64,
    mask: ?[]const f64,
    direct: []const bool,
    delta: [][3]f64,
    src_index: *const knn.Index,
    sources_vec: []const [3]f64,
) !bool {
    const kk = @min(IDW_K, src_index.points.len);
    if (kk == 0) return false;

    var near = try src_index.search(allocator, points, kk);
    defer near.deinit();

    var any = false;
    for (points, 0..) |_, i| {
        if (direct[i]) continue;
        const mw = maskWeight(mask, i);
        if (mw <= 0) continue;
        const d0 = near.distAt(i, 0);
        if (d0 >= LAYER_OUTER) continue;

        var sum_w: f64 = 0;
        var sum_v = [3]f64{ 0, 0, 0 };
        for (0..near.k) |j| {
            const dist = near.distAt(i, j);
            if (dist >= LAYER_OUTER) continue;
            const w = field.idwWeight(dist);
            const sv = sources_vec[near.idxAt(i, j)];
            sum_w += w;
            sum_v = vec.add3(sum_v, vec.mul3(sv, w));
        }
        if (sum_w <= 0) continue;

        const fade = fadeWeight(d0, LAYER_INNER, LAYER_OUTER);
        delta[i] = vec.mul3(sum_v, (fade * mw) / sum_w);
        any = true;
    }
    return any;
}

// ------------------------------------------------------------------ 辅助原语

fn bboxOfPoints(points: []const [3]f64) bvh.BBox {
    var box = bvh.BBox.empty;
    for (points) |p| {
        if (vec.finite3(p)) box.includePoint64(p);
    }
    return box;
}

fn maskWeight(mask: ?[]const f64, i: usize) f64 {
    const m = mask orelse return 1.0;
    if (i >= m.len or !std.math.isFinite(m[i])) return 0.0;
    return std.math.clamp(m[i], 0.0, 1.0);
}

fn groundZ(in: Input) ?f64 {
    var z0 = std.math.inf(f64);
    for (in.records, in.conformed) |record, item| {
        if (text.containsName(in.drop_names, record.name)) continue;
        for (item.points) |p| z0 = @min(z0, p[2]);
    }
    return if (std.math.isFinite(z0)) z0 else null;
}

fn fadeWeight(dist: f64, inner: f64, outer: f64) f64 {
    if (dist <= inner) return 1.0;
    if (dist >= outer) return 0.0;
    return smoothstep(1.0 - (dist - inner) / (outer - inner));
}

/// 地面接触带：原 z 越低，z 位移越小；低处完全钉住以保鞋底接地。
fn pinContact(delta: [][3]f64, original_z: []const f64, z0: f64) void {
    for (delta, original_z) |*d, z| {
        const t = std.math.clamp((z - (z0 + CONTACT_BAND)) / (CONTACT_FADE - CONTACT_BAND), 0.0, 1.0);
        d[2] *= smoothstep(t);
    }
}

/// 无鞋底袜类仅限制不沉入地面 z0 以下。
fn clampGroundZ(delta: [][3]f64, points: []const [3]f64, z0: f64) void {
    for (delta, points) |*d, p| {
        if (d[2] == 0) continue;
        if (p[2] + d[2] < z0) d[2] = z0 - p[2];
    }
}

fn smoothstep(t: f64) f64 {
    return t * t * (3.0 - 2.0 * t);
}

fn writeShapeDeltaToNif(
    allocator: std.mem.Allocator,
    nif: *SkyrimNIF,
    record: types.Record,
    delta: []const [3]f64,
) !void {
    const local = try nif.positions(allocator, &record.info);
    defer allocator.free(local);
    const local_delta = if (record.skinned) delta else try nif.to_local_delta(allocator, &record.info, delta);
    defer if (!record.skinned) allocator.free(local_delta);

    const new_local = try vec.addVecs(allocator, local, local_delta);
    defer allocator.free(new_local);
    try nif.set_positions(&record.info, new_local);
}

fn maxLength(values: []const [3]f64) f64 {
    var maximum: f64 = 0;
    for (values) |v| maximum = @max(maximum, vec.len3(v));
    return maximum;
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

// ------------------------------------------------------------------ 单元测试

fn buildBoxMesh(
    allocator: std.mem.Allocator,
    x0: f64,
    x1: f64,
    y0: f64,
    y1: f64,
    z0: f64,
    z1: f64,
    open_top: bool,
) !struct { verts: [][3]f64, tris: [][3]u32 } {
    const verts = try allocator.dupe([3]f64, &.{
        .{ x0, y0, z0 }, .{ x1, y0, z0 }, .{ x1, y1, z0 }, .{ x0, y1, z0 },
        .{ x0, y0, z1 }, .{ x1, y0, z1 }, .{ x1, y1, z1 }, .{ x0, y1, z1 },
    });
    errdefer allocator.free(verts);
    var tris_list: std.ArrayList([3]u32) = .empty;
    errdefer tris_list.deinit(allocator);
    // 外法线朝外：底面 (-Z)、前面 (-Y)、后面 (+Y)、左面 (-X)、右面 (+X)
    try tris_list.appendSlice(allocator, &.{
        .{ 0, 2, 1 }, .{ 0, 3, 2 }, // bottom -Z
        .{ 0, 1, 5 }, .{ 0, 5, 4 }, // front -Y
        .{ 2, 3, 7 }, .{ 2, 7, 6 }, // back +Y
        .{ 3, 0, 4 }, .{ 3, 4, 7 }, // left -X
        .{ 1, 2, 6 }, .{ 1, 6, 5 }, // right +X
    });
    if (!open_top) {
        try tris_list.appendSlice(allocator, &.{
            .{ 4, 5, 6 }, .{ 4, 6, 7 }, // top +Z
        });
    }
    return .{ .verts = verts, .tris = try tris_list.toOwnedSlice(allocator) };
}

test "shoe.solveClearance: 鞋垫不误触发、穿入鞋面推至 min_gap、外层饰件联动、源埋入点跳过" {
    const a = std.testing.allocator;

    // 封闭脚块 X∈[10,14], Y∈[-2,2], Z∈[1,5]（脚顶 Z=5 法线 +Z，脚底 Z=1 法线 -Z）
    const foot_mesh = try buildBoxMesh(a, 10, 14, -2, 2, 1, 5, false);
    defer a.free(foot_mesh.verts);
    defer a.free(foot_mesh.tris);

    // 1. 鞋垫（Z=0.8，法线 +Z 朝上对着脚底 -Z，且稍高于脚底或贴近脚底）：绕向相反不应被推出
    var insole = [_][3]f64{
        .{ 10.5, -1.5, 1.05 }, .{ 13.5, -1.5, 1.05 },
        .{ 13.5, 1.5, 1.05 },  .{ 10.5, 1.5, 1.05 },
    };
    const quad_pos_z = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };

    // 2. 穿入脚顶的鞋面 panel（Z=4.90，陷入脚顶 0.10u，法线 +Z 与脚顶同向）+ 重合贴花 + 外层饰件（Z=5.35）
    var panel = [_][3]f64{
        .{ 11.0, -1.0, 4.90 }, .{ 13.0, -1.0, 4.90 },
        .{ 13.0, 1.0, 4.90 },  .{ 11.0, 1.0, 4.90 },
    };
    const panel_src = [_][3]f64{
        .{ 11.0, -1.0, 5.10 }, .{ 13.0, -1.0, 5.10 },
        .{ 13.0, 1.0, 5.10 },  .{ 11.0, 1.0, 5.10 },
    };
    var decal = panel;
    var trim = [_][3]f64{
        .{ 11.2, -0.8, 5.35 }, .{ 12.8, -0.8, 5.35 },
        .{ 12.8, 0.8, 5.35 },  .{ 11.2, 0.8, 5.35 },
    };

    // 3. 源静息已深埋脚内的锚点（X=10.35 位于左壁 X=10 内侧 0.35u < -0.15），且远离 panel 避免被层间联动波及
    var buried = [_][3]f64{
        .{ 10.35, -0.2, 2.8 }, .{ 10.35, 0.2, 2.8 },
        .{ 10.35, 0.2, 3.2 },  .{ 10.35, -0.2, 3.2 },
    };
    const buried_src = buried;
    const quad_neg_x = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 } };

    var shapes = [_]ShapeView{
        .{ .points = &insole, .src_points = &insole, .tris = &quad_pos_z },
        .{ .points = &panel, .src_points = &panel_src, .tris = &quad_pos_z },
        .{ .points = &decal, .src_points = &panel_src, .tris = &quad_pos_z },
        .{ .points = &trim, .src_points = &trim, .tris = &quad_pos_z },
        .{ .points = &buried, .src_points = &buried_src, .tris = &quad_neg_x },
    };

    var res = try solveClearance(a, .{
        .shapes = &shapes,
        .foot = foot_mesh.verts,
        .foot_tris = foot_mesh.tris,
        .src_foot = foot_mesh.verts,
        .src_foot_tris = foot_mesh.tris,
        .min_gap = 0.10,
        .z0 = 0.0,
    });
    defer res.deinit(a);

    // 鞋垫不应产生任何位移
    try std.testing.expect(res.per_shape[0] == null);
    // panel 与重合 decal 必须同步推到 Z ≈ 5.10（脚顶 5.0 + min_gap 0.10）
    try std.testing.expect(res.per_shape[1] != null);
    try std.testing.expect(res.per_shape[2] != null);
    for (panel, decal) |p, d| {
        try std.testing.expect(p[2] >= 5.08);
        try std.testing.expectApproxEqAbs(p[2], d[2], 1e-9);
    }
    // 外层饰件 trim 随 panel 局部外推场向上联动
    try std.testing.expect(res.per_shape[3] != null);
    for (trim) |t| try std.testing.expect(t[2] > 5.45);
    // 源埋入锚点被因果保护跳过，且距离 panel > LAYER_OUTER，不移动
    try std.testing.expect(res.per_shape[4] == null);
}

test "shoe.solveClearance: 开放脚踝口不误推踝上小腿顶点" {
    const a = std.testing.allocator;

    // 顶部开放的脚块（Z=11.4 处为开放踝口）
    const open_foot = try buildBoxMesh(a, 10, 14, -2, 2, 1, 11.4, true);
    defer a.free(open_foot.verts);
    defer a.free(open_foot.tris);

    // 位于踝口上方 Z=11.6 的靴筒，投影落在开放边界边上，应被 foot_ob 跳过
    var cuff = [_][3]f64{
        .{ 10.0, -2.0, 11.6 }, .{ 14.0, -2.0, 11.6 },
        .{ 14.0, -2.0, 12.2 }, .{ 10.0, -2.0, 12.2 },
    };
    const quad = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    var shapes = [_]ShapeView{
        .{ .points = &cuff, .src_points = &cuff, .tris = &quad },
    };

    var res = try solveClearance(a, .{
        .shapes = &shapes,
        .foot = open_foot.verts,
        .foot_tris = open_foot.tris,
        .min_gap = 0.10,
        .z0 = 0.0,
    });
    defer res.deinit(a);

    try std.testing.expect(res.per_shape[0] == null);
}
