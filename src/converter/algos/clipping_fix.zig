//! Geometry-only clipping correction solver (Stage A primary fix + Stage B local visible compensation).
const std = @import("std");
const vec = @import("foundation").vec;
const bvh = @import("bvh.zig");
const geometry = @import("geometry.zig");
const mesh_ops = @import("mesh_ops.zig");

const EdgeAdjacency = mesh_ops.EdgeAdjacency;

/// BodySlide percentage scale divisor: UI strength 0..100+ maps to 0.0..1.0+.
pub const STRENGTH_SCALE_DIVISOR: f64 = 100.0;
const SEAM_SMOOTH_ITERS: usize = 6;
const SEAM_SMOOTH_DATA_WEIGHT: f64 = 4.0;
const MAX_SAMPLES: usize = 100_000;
const MAX_EDGE_LENGTH: f64 = 4.0;
const MAX_EDGE_SEGMENTS: usize = 8;

/// 局部运动去噪门槛（u）：高于 UBE OSD 导出量化抖动（~0.0004 u），远小于真实体型滑块运动。
pub const LOCAL_MOTION_EPS: f64 = 5e-3;
pub const LOCAL_MOTION_EPS_SQ: f64 = LOCAL_MOTION_EPS * LOCAL_MOTION_EPS;
/// 静息内嵌门槛（u）：静息态已低于此值的样本视为作者刻意内折收口或大面片弦切，跳过不推。
pub const REST_EMBEDDED_THRESHOLD: f64 = -0.02;
/// 因果穿入加深门槛（u）：单滑块必须使该样本相对静息态至少加深这么多才触发外推。
pub const MIN_CAUSAL_PEN_DELTA: f64 = 5e-3;

pub const Sample = struct {
    position: [3]f64,
    tri: u32,
    bary: [3]f64,
};

pub const SampleSet = struct {
    allocator: std.mem.Allocator,
    items: []Sample,
    truncated: usize = 0,

    pub fn deinit(s: *@This()) void {
        s.allocator.free(s.items);
    }
};

pub const FixClippingOptions = struct {
    /// Target outward inflation distance (u); <= 0 disables solving.
    inflation: f64 = 0,
    ring_count: usize = 2,
    ring_decay: f64 = 0.85,
    smooth_iters: usize = SEAM_SMOOTH_ITERS,
    max_displacement: f64 = 10.0,

    /// Stage A (primary ref / owner body fix) options derived from BodySlide percentage strength.
    pub fn primary(strength: f64) @This() {
        if (!std.math.isFinite(strength) or strength <= 0) return .{};
        const s = strength / STRENGTH_SCALE_DIVISOR;
        const extra_rings: usize = @intFromFloat(@min(4.0, @floor(s * 2.0)));
        return .{
            .inflation = 0.05 + s * 0.25,
            .ring_count = 2 + extra_rings,
            .ring_decay = 0.85,
            .smooth_iters = SEAM_SMOOTH_ITERS,
            .max_displacement = 10.0,
        };
    }

    /// Stage B (output visible body local residual compensation) options:
    /// strictly local neighborhood, faster decay, light smoothing, bounded inflation and displacement.
    pub fn visibleLocal(strength: f64) @This() {
        if (!std.math.isFinite(strength) or strength <= 0) return .{};
        const s = strength / STRENGTH_SCALE_DIVISOR;
        return .{
            .inflation = @min(0.20, 0.03 + s * 0.12),
            .ring_count = 1,
            .ring_decay = 0.5,
            .smooth_iters = 2,
            .max_displacement = @min(1.5, 0.25 + s * 0.75),
        };
    }
};

pub const MeshView = struct {
    verts: []const [3]f64,
    tris: []const [3]u32,
};

/// Optional per-slider context supplied by orchestration to enforce causal rest-state / open-boundary
/// guards and reuse base samples, garment adjacency, and active-sample masks.
pub const SolveContext = struct {
    precomputed_samples: ?[]const Sample = null,
    /// 可选：已按静息门槛预筛的样本下标子集（跳过静息不清晰 / `< -0.02` 的样本）。
    active_sample_indices: ?[]const u32 = null,
    /// 可选：预计算的装备边邻接 CSR，避免每滑块重建。
    precomputed_adj: ?*const EdgeAdjacency = null,
    rest_sample_sd: ?[]const f64 = null,
    garment_morph: ?[]const [3]f64 = null,
    body_morph: ?[]const [3]f64 = null,
    body_open_boundary: ?*const mesh_ops.OpenBoundary = null,
};

pub const FixClippingStats = struct {
    penetrating_before: usize = 0,
    unresolved_deep_samples: usize = 0,
    ref_regression_rejected: usize = 0,
    affected_vertices: usize = 0,
    max_displacement: f64 = 0,
};

pub const FixClippingResult = struct {
    allocator: std.mem.Allocator,
    displacements: [][3]f64,
    stats: FixClippingStats,

    pub fn deinit(r: *@This()) void {
        r.allocator.free(r.displacements);
    }
};

// ------------------------------------------------------------------ 采样

fn validTriangle(verts: []const [3]f64, t: [3]u32) bool {
    if (t[0] >= verts.len or t[1] >= verts.len or t[2] >= verts.len) return false;
    if (t[0] == t[1] or t[1] == t[2] or t[0] == t[2]) return false;
    const p = verts[t[0]];
    const q = verts[t[1]];
    const r = verts[t[2]];
    if (!vec.finite3(p) or !vec.finite3(q) or !vec.finite3(r)) return false;
    const area2_sq = vec.len2(vec.cross3(vec.sub3(q, p), vec.sub3(r, p)));
    return std.math.isFinite(area2_sq) and area2_sq > 1e-24;
}

fn appendSample(l: *std.ArrayList(Sample), a: std.mem.Allocator, s: Sample, cap: usize, tr: *usize) !void {
    if (l.items.len < cap) try l.append(a, s) else tr.* += 1;
}

/// 在 O(V + T) 时间内确定性生成空间均匀覆盖的样本集合：
/// 1) 预算受限时按全有效面范围分层抽样质心；
/// 2) 去重顶点样本；
/// 3) 超过 `MAX_EDGE_LENGTH` 的长边细分样本。
pub fn generateSamples(a: std.mem.Allocator, m: MeshView) !SampleSet {
    return generateSamplesWithCap(a, m.verts, m.tris, MAX_SAMPLES);
}

fn generateSamplesWithCap(
    a: std.mem.Allocator,
    verts: []const [3]f64,
    tris: []const [3]u32,
    max_samples: usize,
) !SampleSet {
    var l: std.ArrayList(Sample) = .empty;
    errdefer l.deinit(a);
    if (tris.len == 0 or max_samples == 0) {
        return .{ .allocator = a, .items = try l.toOwnedSlice(a), .truncated = 0 };
    }

    const valid = try a.alloc(bool, tris.len);
    defer a.free(valid);
    var valid_faces: usize = 0;
    for (tris, valid) |t, *ok| {
        ok.* = validTriangle(verts, t);
        if (ok.*) valid_faces += 1;
    }
    if (valid_faces == 0) {
        return .{ .allocator = a, .items = try l.toOwnedSlice(a), .truncated = 0 };
    }

    const budget = @min(max_samples, valid_faces);
    var tr: usize = if (valid_faces > max_samples) (valid_faces - budget) * 4 else 0;

    // 1. 分层抽样面质心
    const rank_step = valid_faces / budget;
    const rank_remainder = valid_faces % budget;
    var next_rank: usize = 0;
    var rank_rem_acc: usize = 0;
    var emitted_centroids: usize = 0;
    var valid_idx: usize = 0;
    const third: f64 = 1.0 / 3.0;

    for (tris, valid, 0..) |t, ok, ti| {
        if (!ok) continue;
        if (emitted_centroids < budget and valid_idx == next_rank) {
            try appendSample(&l, a, .{
                .position = vec.mul3(vec.add3(vec.add3(verts[t[0]], verts[t[1]]), verts[t[2]]), third),
                .tri = @intCast(ti),
                .bary = .{ third, third, third },
            }, max_samples, &tr);
            emitted_centroids += 1;
            next_rank += rank_step;
            rank_rem_acc += rank_remainder;
            if (rank_rem_acc >= budget) {
                next_rank += 1;
                rank_rem_acc -= budget;
            }
        }
        valid_idx += 1;
    }

    // 2. 去重顶点样本
    const seen_vert = try a.alloc(bool, verts.len);
    defer a.free(seen_vert);
    @memset(seen_vert, false);
    const unit_barys = [3][3]f64{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } };
    for (tris, valid, 0..) |t, ok, ti| {
        if (!ok) continue;
        for (t, 0..) |vi, corner| {
            if (seen_vert[vi]) continue;
            seen_vert[vi] = true;
            try appendSample(&l, a, .{
                .position = verts[vi],
                .tri = @intCast(ti),
                .bary = unit_barys[corner],
            }, max_samples, &tr);
        }
    }

    // 3. 长边细分样本
    for (tris, valid, 0..) |t, ok, ti| {
        if (!ok) continue;
        const p = verts[t[0]];
        const q = verts[t[1]];
        const r = verts[t[2]];
        const edges = [_]struct { a: [3]f64, b: [3]f64, ba: usize, bb: usize }{
            .{ .a = p, .b = q, .ba = 0, .bb = 1 },
            .{ .a = q, .b = r, .ba = 1, .bb = 2 },
            .{ .a = r, .b = p, .ba = 2, .bb = 0 },
        };
        for (edges) |e| {
            const len = vec.dist3(e.a, e.b);
            if (!std.math.isFinite(len) or len <= MAX_EDGE_LENGTH) continue;
            const raw_segs = @ceil(len / MAX_EDGE_LENGTH);
            const n = if (!std.math.isFinite(raw_segs) or raw_segs >= @as(f64, @floatFromInt(MAX_EDGE_SEGMENTS)))
                MAX_EDGE_SEGMENTS
            else
                @max(@as(usize, 2), @as(usize, @intFromFloat(raw_segs)));
            for (1..n) |j| {
                const x = @as(f64, @floatFromInt(j)) / @as(f64, @floatFromInt(n));
                var bary = [3]f64{ 0, 0, 0 };
                bary[e.ba] = 1 - x;
                bary[e.bb] = x;
                try appendSample(&l, a, .{
                    .position = vec.add3(vec.mul3(e.a, 1 - x), vec.mul3(e.b, x)),
                    .tri = @intCast(ti),
                    .bary = bary,
                }, max_samples, &tr);
            }
        }
    }

    return .{ .allocator = a, .items = try l.toOwnedSlice(a), .truncated = tr };
}

pub fn interpTri3(vals: []const [3]f64, t: [3]u32, bary: [3]f64) [3]f64 {
    return vec.add3(
        vec.add3(vec.mul3(vals[t[0]], bary[0]), vec.mul3(vals[t[1]], bary[1])),
        vec.mul3(vals[t[2]], bary[2]),
    );
}

inline fn interpTri3F32(vals: []const [3]f32, t: [3]u32, bary: [3]f64) [3]f64 {
    const a = vals[t[0]];
    const b = vals[t[1]];
    const c = vals[t[2]];
    return .{
        @as(f64, a[0]) * bary[0] + @as(f64, b[0]) * bary[1] + @as(f64, c[0]) * bary[2],
        @as(f64, a[1]) * bary[0] + @as(f64, b[1]) * bary[1] + @as(f64, c[1]) * bary[2],
        @as(f64, a[2]) * bary[0] + @as(f64, b[2]) * bary[1] + @as(f64, c[2]) * bary[2],
    };
}

// ------------------------------------------------------------------ 有向距离与投影评估

pub const BodyHit = struct {
    tri: [3]u32,
    normal: [3]f64,
    sd: f64,
    dist: f64,
};

inline fn smoothNormalAtF32(sn: []const [3]f32, t: [3]u32, bary: [3]f64, face_n: [3]f32) [3]f64 {
    const fn64 = [3]f64{ face_n[0], face_n[1], face_n[2] };
    if (t[0] >= sn.len or t[1] >= sn.len or t[2] >= sn.len) return fn64;
    return vec.normalizeOr(interpTri3F32(sn, t, bary), fn64);
}

/// 统一的身体投影评估（供静息态、滑块端点与 ref 回归门共用）：
/// 过滤非有限、开放边界与不清晰切向投影，全部 fail-closed 返回 null。
pub inline fn evalBodyHit(
    p: [3]f64,
    hit: bvh.Hit,
    body: geometry.ClipBodyView,
    open_boundary: ?*const mesh_ops.OpenBoundary,
) ?BodyHit {
    if (!vec.finite3(p) or !std.math.isFinite(hit.dist) or hit.tri >= body.tris.len) return null;
    const t = body.tris[hit.tri];
    if (open_boundary) |ob| if (ob.hitsBoundary(hit.tri, t, hit.bary)) return null;
    const n = smoothNormalAtF32(body.smooth_normals_f32, t, hit.bary, body.normals_f32[hit.tri]);
    const q = interpTri3F32(body.verts_f32, t, hit.bary);
    const sd = vec.dot3(vec.sub3(p, q), n);
    if (!std.math.isFinite(sd) or !vec.finite3(n)) return null;
    if (!geometry.isClearProjection(sd, hit.dist)) return null;
    return .{ .tri = t, .normal = n, .sd = sd, .dist = hit.dist };
}

/// Computes exact per-sample signed distances of rest `samples` against rest `body` (F0 vs R0 / O0).
/// Unclear or open-boundary rest projections stay `+inf` so per-slider passes fail-closed.
pub fn computeSampleSignedDistances(
    allocator: std.mem.Allocator,
    samples: []const Sample,
    body: geometry.ClipBodyView,
    open_boundary: ?*const mesh_ops.OpenBoundary,
) ![]f64 {
    const out = try allocator.alloc(f64, samples.len);
    errdefer allocator.free(out);
    @memset(out, std.math.inf(f64));
    if (samples.len == 0 or body.verts_f32.len == 0 or body.tris.len == 0 or body.bvh_tree.isEmpty()) return out;

    for (samples, 0..) |s, i| {
        const hit = body.closestPoint(s.position);
        const bh = evalBodyHit(s.position, hit, body, open_boundary) orelse continue;
        out[i] = bh.sd;
    }
    return out;
}

// ------------------------------------------------------------------ 求解器

/// Stage A (primary ref / owner body) clipping solver.
pub fn solvePrimary(
    a: std.mem.Allocator,
    m: MeshView,
    body: geometry.ClipBodyView,
    opt: FixClippingOptions,
    mask: ?[]const f64,
    ctx: SolveContext,
) !FixClippingResult {
    const out = try a.alloc([3]f64, m.verts.len);
    errdefer a.free(out);
    @memset(out, .{ 0, 0, 0 });
    var res = FixClippingResult{ .allocator = a, .displacements = out, .stats = .{} };
    if (mask) |weights| if (weights.len != m.verts.len) return error.MaskLengthMismatch;
    if (ctx.garment_morph) |gm| if (gm.len != m.verts.len) return error.VertexCountMismatch;
    if (ctx.body_morph) |bm| if (bm.len != body.verts_f32.len) return error.VertexCountMismatch;
    if (!std.math.isFinite(opt.inflation) or opt.inflation <= 0 or m.verts.len == 0 or m.tris.len == 0 or body.verts_f32.len == 0 or body.tris.len == 0 or body.bvh_tree.isEmpty()) {
        return res;
    }

    var owned_samples: ?SampleSet = null;
    defer if (owned_samples) |*ss| ss.deinit();
    const samples: []const Sample = if (ctx.precomputed_samples) |ps| ps else blk: {
        const ss = try generateSamples(a, m);
        owned_samples = ss;
        break :blk ss.items;
    };
    if (ctx.rest_sample_sd) |rsd| if (rsd.len != samples.len) return error.SampleCountMismatch;
    if (samples.len == 0) return res;

    const direct = try a.alloc(bool, m.verts.len);
    defer a.free(direct);
    if (!evaluateAndScatter(m, body, opt, ctx, samples, mask, direct, &res)) {
        return res;
    }

    const mw = try a.alloc(f64, m.verts.len);
    defer a.free(mw);
    const movable = try a.alloc(bool, m.verts.len);
    defer a.free(movable);
    for (mw, movable, 0..) |*w, *mv, i| {
        const v = if (mask) |z| (if (std.math.isFinite(z[i])) std.math.clamp(z[i], 0, 1) else 0) else 1;
        w.* = v;
        mv.* = v > 0;
    }

    try propagateAndSmooth(a, m, opt, ctx.precomputed_adj, mw, direct, movable, &res);
    clampAndCount(&res, opt.max_displacement);
    return res;
}

/// Stage B (output visible body local residual compensation) with per-vertex ref regression guard.
pub fn solveVisibleLocal(
    a: std.mem.Allocator,
    m: MeshView,
    visible_body: geometry.ClipBodyView,
    ref_body: geometry.ClipBodyView,
    opt: FixClippingOptions,
    mask: ?[]const f64,
    visible_ctx: SolveContext,
    ref_open_boundary: ?*const mesh_ops.OpenBoundary,
) !FixClippingResult {
    var res = try solvePrimary(a, m, visible_body, opt, mask, visible_ctx);
    errdefer res.deinit();
    if (res.stats.affected_vertices == 0 or ref_body.verts_f32.len == 0 or ref_body.tris.len == 0 or ref_body.bvh_tree.isEmpty()) return res;

    try enforceRefRegressionGuard(a, m, ref_body, ref_open_boundary, mask, &res);
    return res;
}

fn evaluateAndScatter(
    m: MeshView,
    body: geometry.ClipBodyView,
    o: FixClippingOptions,
    ctx: SolveContext,
    samples: []const Sample,
    mask: ?[]const f64,
    direct: []bool,
    res: *FixClippingResult,
) bool {
    const out = res.displacements;
    @memset(direct, false);

    // 若提供了滑块活跃身体区域 AABB，外扩 CLIP_BAND + 安全裕度后可用于无损前置剪枝。
    const expanded_active_aabb: ?bvh.BBox = if (body.active_aabb) |box|
        box.expand(@floatCast(geometry.CLIP_BAND + 0.05))
    else
        null;

    var penetrating_before: usize = 0;
    var any_direct = false;

    const total = if (ctx.active_sample_indices) |idxs| idxs.len else samples.len;
    for (0..total) |slot| {
        const i: usize = if (ctx.active_sample_indices) |idxs| idxs[slot] else slot;
        const s = samples[i];
        if (s.tri >= m.tris.len) continue;

        // 1. 先检查静息门槛（fail-closed），在 BVH 投影前直接裁掉必然跳过的样本。
        var cached_rest_sd: f64 = 0;
        if (ctx.rest_sample_sd) |rsd| {
            const rest_sd = rsd[i];
            if (!std.math.isFinite(rest_sd) or rest_sd < REST_EMBEDDED_THRESHOLD) continue;
            cached_rest_sd = rest_sd;
        }

        const gt = m.tris[s.tri];
        if (gt[0] >= m.verts.len or gt[1] >= m.verts.len or gt[2] >= m.verts.len) continue;
        const p = interpTri3(m.verts, gt, s.bary);
        if (!vec.finite3(p)) continue;

        // 2. 样本级无损活跃区域门控：服装局部未动且样本落于身体活跃三角包围盒外时，必然满足 LOCAL_MOTION_EPS 跳过。
        var garm_moved = true;
        if (ctx.body_morph != null and ctx.garment_morph != null) {
            const garm_d = interpTri3(ctx.garment_morph.?, gt, s.bary);
            garm_moved = vec.len2(garm_d) >= LOCAL_MOTION_EPS_SQ;
            if (!garm_moved) {
                if (expanded_active_aabb) |box| {
                    if (box.isEmpty() or !box.containsPoint64(p)) continue;
                }
            }
        }

        // 3. 栈上零分配 BVH 最近面查询 + 投影评估
        const bvh_hit = body.closestPoint(p);
        const hit = evalBodyHit(p, bvh_hit, body, ctx.body_open_boundary) orelse continue;

        const garment_n = vec.cross3(vec.sub3(m.verts[gt[1]], m.verts[gt[0]]), vec.sub3(m.verts[gt[2]], m.verts[gt[0]]));
        const gn_len = vec.len3(garment_n);
        if (!std.math.isFinite(gn_len) or gn_len <= 1e-12) continue;
        const winding_dot = vec.dot3(garment_n, hit.normal) / gn_len;
        if (!std.math.isFinite(winding_dot) or winding_dot < -0.25) continue;

        const signed_dist = if (hit.sd > 0) hit.dist else if (hit.sd < 0) -hit.dist else 0;
        if (signed_dist < 0) penetrating_before += 1;
        if (signed_dist <= -geometry.CLIP_BAND) {
            res.stats.unresolved_deep_samples += 1;
            continue;
        }
        if (hit.sd > 0.0) continue;

        if (!garm_moved) {
            if (ctx.body_morph) |bm| {
                const body_d = interpTri3(bm, hit.tri, bvh_hit.bary);
                if (vec.len2(body_d) < LOCAL_MOTION_EPS_SQ) continue;
            }
        }

        const amount: f64 = if (ctx.rest_sample_sd != null) blk: {
            const pen_delta = cached_rest_sd - hit.sd;
            if (!std.math.isFinite(pen_delta) or pen_delta <= MIN_CAUSAL_PEN_DELTA) continue;
            // 因果约束：恢复量与外推裕度均受本滑块自身加深量约束，防止 Preset 叠加膨胀。
            break :blk @min(-hit.sd, pen_delta) + @min(o.inflation, pen_delta);
        } else o.inflation - hit.sd;
        if (!std.math.isFinite(amount) or amount <= 0) continue;

        const raw_delta = vec.mul3(hit.normal, @min(amount, o.max_displacement));
        for (gt, s.bary) |vertex, bary| {
            if (vertex >= out.len or bary <= 0) continue;
            const mv_w: f64 = if (mask) |z|
                (if (std.math.isFinite(z[vertex])) std.math.clamp(z[vertex], 0, 1) else 0)
            else
                1.0;
            if (mv_w <= 0) continue;
            const cand = vec.mul3(raw_delta, mv_w);
            if (vec.len2(cand) > vec.len2(out[vertex])) out[vertex] = cand;
            direct[vertex] = true;
            any_direct = true;
        }
    }
    res.stats.penetrating_before = penetrating_before;
    return any_direct;
}

fn propagateAndSmooth(
    a: std.mem.Allocator,
    m: MeshView,
    o: FixClippingOptions,
    precomputed_adj: ?*const EdgeAdjacency,
    mw: []const f64,
    direct: []const bool,
    movable: []const bool,
    res: *FixClippingResult,
) !void {
    const out = res.displacements;
    var owned_adj: ?EdgeAdjacency = null;
    defer if (owned_adj) |*adj_val| adj_val.deinit(a);
    const adj = if (precomputed_adj) |p| p.* else blk: {
        owned_adj = try EdgeAdjacency.build(a, out.len, m.tris);
        break :blk owned_adj.?;
    };
    const active = try a.alloc(bool, out.len);
    defer a.free(active);
    try ringPropagate(a, adj, out, direct, active, mw, o.ring_count, o.ring_decay);
    for (out, movable) |*v, is_movable| if (!is_movable) {
        v.* = .{ 0, 0, 0 };
    };
    try mesh_ops.smoothField(a, adj, out, active, movable, mw, .{
        .iters = o.smooth_iters,
        .data_weight = SEAM_SMOOTH_DATA_WEIGHT,
        .direct = direct,
        .direct_min_ratio = 0.85,
    });
    const weld_movable = try a.alloc(bool, out.len);
    defer a.free(weld_movable);
    for (weld_movable, movable, active) |*wm, mv, act| wm.* = mv and act;
    try mesh_ops.weldSeams(a, m.verts, out, weld_movable);
}

fn ringPropagate(
    a: std.mem.Allocator,
    adj: EdgeAdjacency,
    out: [][3]f64,
    direct: []const bool,
    active: []bool,
    mw: []const f64,
    ring_count: usize,
    ring_decay: f64,
) !void {
    @memset(active, false);
    if (out.len == 0) return;
    var frontier: std.ArrayList(u32) = .empty;
    defer frontier.deinit(a);
    for (direct, 0..) |is_direct, vi| {
        if (is_direct) {
            active[vi] = true;
            try frontier.append(a, @intCast(vi));
        }
    }
    if (ring_count == 0 or ring_decay <= 0 or frontier.items.len == 0) return;

    const queued = try a.alloc(bool, out.len);
    defer a.free(queued);
    @memset(queued, false);
    var candidates: std.ArrayList(u32) = .empty;
    defer candidates.deinit(a);
    const next_values = try a.alloc([3]f64, out.len);
    defer a.free(next_values);

    for (0..ring_count) |ring| {
        candidates.clearRetainingCapacity();
        for (frontier.items) |vi| {
            for (adj.neighbors[adj.offsets[vi]..adj.offsets[vi + 1]]) |neighbor| {
                if (active[neighbor] or queued[neighbor] or mw[neighbor] <= 0) continue;
                queued[neighbor] = true;
                try candidates.append(a, neighbor);
            }
        }
        if (candidates.items.len == 0) break;
        const decay = std.math.pow(f64, ring_decay, @as(f64, @floatFromInt(ring + 1)));
        for (candidates.items) |vi| {
            var sum = [3]f64{ 0, 0, 0 };
            var count: usize = 0;
            for (adj.neighbors[adj.offsets[vi]..adj.offsets[vi + 1]]) |neighbor| {
                if (active[neighbor]) {
                    sum = vec.add3(sum, out[neighbor]);
                    count += 1;
                }
            }
            if (count == 0) continue;
            next_values[vi] = vec.mul3(sum, (decay * mw[vi]) / @as(f64, @floatFromInt(count)));
        }
        frontier.clearRetainingCapacity();
        for (candidates.items) |vi| {
            queued[vi] = false;
            out[vi] = next_values[vi];
            active[vi] = true;
            try frontier.append(a, vi);
        }
    }
}

fn enforceRefRegressionGuard(
    a: std.mem.Allocator,
    m: MeshView,
    ref_body: geometry.ClipBodyView,
    ref_open_boundary: ?*const mesh_ops.OpenBoundary,
    mask: ?[]const f64,
    res: *FixClippingResult,
) !void {
    var rejected: usize = 0;
    for (res.displacements, 0..) |dv, vi| {
        if (dv[0] == 0 and dv[1] == 0 and dv[2] == 0) continue;
        const p_before = m.verts[vi];
        const p_after = vec.add3(p_before, dv);
        const hit_after = evalBodyHit(p_after, ref_body.closestPoint(p_after), ref_body, ref_open_boundary) orelse continue;
        const limit = if (evalBodyHit(p_before, ref_body.closestPoint(p_before), ref_body, ref_open_boundary)) |hb|
            @min(0.0, hb.sd)
        else
            0.0;
        if (hit_after.sd < limit - 1e-4) {
            res.displacements[vi] = .{ 0, 0, 0 };
            rejected += 1;
        }
    }
    if (rejected == 0) return;
    res.stats.ref_regression_rejected = rejected;

    const movable = try a.alloc(bool, m.verts.len);
    defer a.free(movable);
    for (movable, 0..) |*mv, i| {
        const mw = if (mask) |z| (if (std.math.isFinite(z[i])) std.math.clamp(z[i], 0, 1) else 0) else 1;
        mv.* = mw > 0 and (res.displacements[i][0] != 0 or res.displacements[i][1] != 0 or res.displacements[i][2] != 0);
    }
    try mesh_ops.weldSeams(a, m.verts, res.displacements, movable);
    clampAndCount(res, std.math.inf(f64));
}

fn clampDisplacement(value: *[3]f64, limit: f64) void {
    const magnitude = vec.len3(value.*);
    if (!std.math.isFinite(magnitude)) {
        value.* = .{ 0, 0, 0 };
    } else if (magnitude > limit) {
        value.* = vec.mul3(value.*, limit / magnitude);
    }
}

fn clampAndCount(res: *FixClippingResult, max_displacement: f64) void {
    res.stats.affected_vertices = 0;
    res.stats.max_displacement = 0;
    for (res.displacements) |*v| {
        clampDisplacement(v, max_displacement);
        if (v[0] != 0 or v[1] != 0 or v[2] != 0) res.stats.affected_vertices += 1;
        res.stats.max_displacement = @max(res.stats.max_displacement, vec.len3(v.*));
    }
}

// ------------------------------------------------------------------ Tests

test "strength uses BodySlide 0..100+ percentage scale without upper clamp" {
    try std.testing.expectEqual(@as(f64, 0), FixClippingOptions.primary(-25).inflation);
    try std.testing.expectEqual(@as(f64, 0), FixClippingOptions.primary(0).inflation);
    try std.testing.expectApproxEqAbs(@as(f64, 0.175), FixClippingOptions.primary(50).inflation, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.300), FixClippingOptions.primary(100).inflation, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 0.425), FixClippingOptions.primary(150).inflation, 1e-12);
}

test "visibleLocal options are monotonic and strictly bounded for huge strengths" {
    const low = FixClippingOptions.visibleLocal(10);
    const mid = FixClippingOptions.visibleLocal(50);
    const huge = FixClippingOptions.visibleLocal(5000);
    try std.testing.expect(mid.inflation > low.inflation);
    try std.testing.expect(mid.max_displacement > low.max_displacement);
    try std.testing.expectApproxEqAbs(@as(f64, 0.20), huge.inflation, 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 1.50), huge.max_displacement, 1e-12);
    try std.testing.expectEqual(@as(usize, 1), huge.ring_count);
}

test "sample generation skips nonfinite/degenerate tris and stratifies under cap" {
    const bad: MeshView = .{
        .verts = &.{
            .{ 0, 0, 0 }, .{ std.math.inf(f64), 0, 0 }, .{ 0, 1, 0 },
            .{ 1, 0, 0 }, .{ 2, 0, 0 },                 .{ 3, 0, 0 },
        },
        .tris = &.{ .{ 0, 1, 2 }, .{ 3, 4, 5 } },
    };
    var empty = try generateSamplesWithCap(std.testing.allocator, bad.verts, bad.tris, 8);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.items.len);

    var verts: [30][3]f64 = undefined;
    var tris: [10][3]u32 = undefined;
    for (0..10) |i| {
        const base: u32 = @intCast(i * 3);
        const x = @as(f64, @floatFromInt(i * 10));
        verts[i * 3] = .{ x, 0, 0 };
        verts[i * 3 + 1] = .{ x + 1, 0, 0 };
        verts[i * 3 + 2] = .{ x, 1, 0 };
        tris[i] = .{ base, base + 1, base + 2 };
    }
    var samples = try generateSamplesWithCap(std.testing.allocator, &verts, &tris, 5);
    defer samples.deinit();
    try std.testing.expectEqual(@as(usize, 5), samples.items.len);
    try std.testing.expect(samples.items[0].position[0] < 20);
    try std.testing.expect(samples.items[4].position[0] > 70);
    try std.testing.expect(samples.truncated > 0);
}

test "clipping solve scatters mask in garment index space and skips clear garments" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer body.deinit();

    const contact: MeshView = .{
        .verts = &.{ .{ 0.25, 0.25, 0 }, .{ 0.75, 0.25, 0 }, .{ 0.25, 0.75, 0 } },
        .tris = &.{.{ 2, 0, 1 }},
    };
    var solved = try solvePrimary(allocator, contact, body.clipView(), .{ .inflation = 0.30, .ring_count = 0, .smooth_iters = 0 }, &.{ 0, 0.5, 1 }, .{});
    defer solved.deinit();
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, solved.displacements[0]);
    try std.testing.expectEqual(@as(usize, 2), solved.stats.affected_vertices);
    try std.testing.expectApproxEqAbs(@as(f64, 0.15), solved.displacements[1][2], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 0.30), solved.displacements[2][2], 1e-9);

    const clear: MeshView = .{
        .verts = &.{ .{ 0, 0, 0.05 }, .{ 1, 0, 0.05 }, .{ 0, 1, 0.05 } },
        .tris = &.{.{ 0, 1, 2 }},
    };
    var no_push = try solvePrimary(allocator, clear, body.clipView(), FixClippingOptions.primary(100), null, .{});
    defer no_push.deinit();
    try std.testing.expectEqual(@as(usize, 0), no_push.stats.affected_vertices);
}

test "rest-state, local-motion and fail-closed guards protect untouched contacts" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer body.deinit();
    const garment: MeshView = .{
        .verts = &.{ .{ 0, 0, -0.2 }, .{ 1, 0, -0.2 }, .{ 0, 1, -0.2 } },
        .tris = &.{.{ 0, 1, 2 }},
    };
    const zero_g = [_][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    const jitter_b = [_][3]f64{ .{ 0, 0, 0.0004 }, .{ 0, 0, 0.0004 }, .{ 0, 0, 0.0004 } };
    var jitter_only = try solvePrimary(allocator, garment, body.clipView(), FixClippingOptions.primary(50), null, .{
        .garment_morph = &zero_g,
        .body_morph = &jitter_b,
    });
    defer jitter_only.deinit();
    try std.testing.expectEqual(@as(usize, 0), jitter_only.stats.affected_vertices);

    var sample_set = try generateSamples(allocator, garment);
    defer sample_set.deinit();
    const moved_b = [_][3]f64{ .{ 0, 0, 0.5 }, .{ 0, 0, 0.5 }, .{ 0, 0, 0.5 } };

    // 静息内嵌 (< -0.02) 与不清晰 (+inf) 均 fail-closed 跳过
    for ([_]f64{ -0.2, std.math.inf(f64) }) |rest_val| {
        const rest_sd = try allocator.alloc(f64, sample_set.items.len);
        defer allocator.free(rest_sd);
        @memset(rest_sd, rest_val);
        var skipped = try solvePrimary(allocator, garment, body.clipView(), FixClippingOptions.primary(50), null, .{
            .precomputed_samples = sample_set.items,
            .rest_sample_sd = rest_sd,
            .garment_morph = &zero_g,
            .body_morph = &moved_b,
        });
        defer skipped.deinit();
        try std.testing.expectEqual(@as(usize, 0), skipped.stats.affected_vertices);
    }

    const rest_clean = try allocator.alloc(f64, sample_set.items.len);
    defer allocator.free(rest_clean);
    @memset(rest_clean, 0.1);
    var fixed = try solvePrimary(allocator, garment, body.clipView(), FixClippingOptions.primary(50), null, .{
        .precomputed_samples = sample_set.items,
        .rest_sample_sd = rest_clean,
        .garment_morph = &zero_g,
        .body_morph = &moved_b,
    });
    defer fixed.deinit();
    try std.testing.expectEqual(@as(usize, 3), fixed.stats.affected_vertices);
    try std.testing.expectApproxEqAbs(@as(f64, 0.375), fixed.displacements[0][2], 1e-6);
}

test "causal push bound scales inflation by pen_delta and skips rest-embedded long-edge chords" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var flat_body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer flat_body.deinit();
    const graze_garment: MeshView = .{
        .verts = &.{ .{ 0, 0, -0.006 }, .{ 0.5, 0, -0.006 }, .{ 0, 0.5, -0.006 } },
        .tris = &.{.{ 0, 1, 2 }},
    };
    var graze_samples = try generateSamples(allocator, graze_garment);
    defer graze_samples.deinit();
    const graze_rest = try allocator.alloc(f64, graze_samples.items.len);
    defer allocator.free(graze_rest);
    @memset(graze_rest, 0.004);
    const small_body_morph = [_][3]f64{ .{ 0, 0, 0.01 }, .{ 0, 0, 0.01 }, .{ 0, 0, 0.01 } };
    const zero_g = [_][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
    var grazed = try solvePrimary(allocator, graze_garment, flat_body.clipView(), .{
        .inflation = 0.175,
        .ring_count = 0,
        .smooth_iters = 0,
    }, null, .{
        .precomputed_samples = graze_samples.items,
        .rest_sample_sd = graze_rest,
        .garment_morph = &zero_g,
        .body_morph = &small_body_morph,
    });
    defer grazed.deinit();
    try std.testing.expectEqual(@as(usize, 3), grazed.stats.affected_vertices);
    try std.testing.expectApproxEqAbs(@as(f64, 0.016), grazed.displacements[0][2], 1e-6);

    // 长边跨凸脊毛片场景：顶点静息在身体外，但长边中点静息已切入脊内（< -0.02），必须跳过。
    var ridge_body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{
            .{ -3, -2, 0 }, .{ 0, -2, 1.0 }, .{ 3, -2, 0 },
            .{ -3, 2, 0 },  .{ 0, 2, 1.0 },  .{ 3, 2, 0 },
        },
        .tris = &.{
            .{ 0, 1, 4 }, .{ 0, 4, 3 },
            .{ 1, 2, 5 }, .{ 1, 5, 4 },
        },
    }});
    defer ridge_body.deinit();
    const fur_card: MeshView = .{
        .verts = &.{ .{ -2.5, -1, 0.5 }, .{ 2.5, -1, 0.5 }, .{ 0, 1, 1.2 } },
        .tris = &.{.{ 0, 1, 2 }},
    };
    var fur_samples = try generateSamples(allocator, fur_card);
    defer fur_samples.deinit();
    const fur_rest_sd = try computeSampleSignedDistances(allocator, fur_samples.items, ridge_body.clipView(), null);
    defer allocator.free(fur_rest_sd);
    const body_shift = [_][3]f64{
        .{ 0, 0, 0.05 }, .{ 0, 0, 0.05 }, .{ 0, 0, 0.05 },
        .{ 0, 0, 0.05 }, .{ 0, 0, 0.05 }, .{ 0, 0, 0.05 },
    };
    var fur_res = try solvePrimary(allocator, fur_card, ridge_body.clipView(), FixClippingOptions.primary(50), null, .{
        .precomputed_samples = fur_samples.items,
        .rest_sample_sd = fur_rest_sd,
        .garment_morph = &zero_g,
        .body_morph = &body_shift,
    });
    defer fur_res.deinit();
    try std.testing.expectEqual(@as(usize, 0), fur_res.stats.affected_vertices);
}

test "open boundary guard skips garment projections landing on open body rim" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer body.deinit();
    const ob = try mesh_ops.OpenBoundary.build(allocator, body.verts, body.tris);
    defer ob.deinit(allocator);

    const rim_garment: MeshView = .{
        .verts = &.{ .{ 0, -2, -0.1 }, .{ 1, -2, -0.1 }, .{ 0.5, -2.5, -0.1 } },
        .tris = &.{.{ 0, 1, 2 }},
    };
    var res = try solvePrimary(allocator, rim_garment, body.clipView(), FixClippingOptions.primary(50), null, .{
        .body_open_boundary = &ob,
    });
    defer res.deinit();
    try std.testing.expectEqual(@as(usize, 0), res.stats.affected_vertices);
}

test "solveVisibleLocal keeps far vertices strictly zero and rejects ref regression" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var vis_body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer vis_body.deinit();
    var ref_body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, -0.05 }, .{ -2, 4, -0.05 }, .{ 4, -2, -0.05 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer ref_body.deinit();

    const garment: MeshView = .{
        .verts = &.{
            .{ 0, 0, -0.1 }, .{ 0.5, 0, -0.1 }, .{ 0, 0.5, -0.1 },
            .{ 10, 0, 5 },   .{ 11, 0, 5 },     .{ 10, 1, 5 },
        },
        .tris = &.{ .{ 0, 1, 2 }, .{ 3, 4, 5 } },
    };
    var solved = try solveVisibleLocal(allocator, garment, vis_body.clipView(), ref_body.clipView(), FixClippingOptions.visibleLocal(50), null, .{}, null);
    defer solved.deinit();

    for (3..6) |i| try std.testing.expectEqual([3]f64{ 0, 0, 0 }, solved.displacements[i]);
    try std.testing.expectEqual(@as(usize, 3), solved.stats.ref_regression_rejected);
    try std.testing.expectEqual(@as(usize, 0), solved.stats.affected_vertices);
}

test "solvePrimary: 深穿、反向绕序、切向最近点、mask=0 与长度校验回归" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    var body = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer body.deinit();

    var deep = try solvePrimary(allocator, .{
        .verts = &.{ .{ 0.5, 0.5, -3 }, .{ 0.75, 0.5, -3 }, .{ 0.5, 0.75, -3 } },
        .tris = &.{.{ 0, 1, 2 }},
    }, body.clipView(), FixClippingOptions.primary(100), null, .{});
    defer deep.deinit();
    try std.testing.expectEqual(@as(usize, 0), deep.stats.affected_vertices);
    try std.testing.expect(deep.stats.unresolved_deep_samples > 0);

    var rev = try solvePrimary(allocator, .{
        .verts = &.{ .{ 0.5, 0.5, 0 }, .{ 0.75, 0.5, 0 }, .{ 0.5, 0.75, 0 } },
        .tris = &.{.{ 0, 2, 1 }},
    }, body.clipView(), .{ .inflation = 0.30, .ring_count = 0 }, null, .{});
    defer rev.deinit();
    try std.testing.expectEqual(@as(usize, 0), rev.stats.affected_vertices);

    var tang = try solvePrimary(allocator, .{
        .verts = &.{ .{ 8, 0, 0 }, .{ 10, 0, 0 }, .{ 8, 2, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }, body.clipView(), FixClippingOptions.primary(100), null, .{});
    defer tang.deinit();
    try std.testing.expectEqual(@as(usize, 0), tang.stats.affected_vertices);

    var masked = try solvePrimary(allocator, .{
        .verts = &.{ .{ 0, 0, 0 }, .{ 0.5, 0, 0 }, .{ 0, 0.5, 0 }, .{ 0, 0, 0 } },
        .tris = &.{ .{ 0, 1, 2 }, .{ 3, 2, 1 } },
    }, body.clipView(), .{ .inflation = 0.10, .ring_count = 3 }, &.{ 1, 1, 1, 0 }, .{});
    defer masked.deinit();
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, masked.displacements[3]);

    try std.testing.expectError(error.MaskLengthMismatch, solvePrimary(allocator, .{
        .verts = &.{.{ 0, 0, 1 }},
        .tris = &.{.{ 0, 0, 0 }},
    }, body.clipView(), FixClippingOptions.primary(10), &.{}, .{}));
}

test "final displacement clamp enforces vector norm and clears nonfinite values" {
    var overshoot = [3]f64{ 3, 4, 0 };
    clampDisplacement(&overshoot, 2);
    try std.testing.expectApproxEqAbs(@as(f64, 2), vec.len3(overshoot), 1e-12);

    var invalid = [3]f64{ std.math.inf(f64), 0, 0 };
    clampDisplacement(&invalid, 2);
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, invalid);
}
