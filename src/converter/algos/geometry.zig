//! 装备表面与目标身体表面之间的纯几何操作。
//!
//! 按用途分为：
//!   - 表面构建：把若干段拼成带面法线与 KNN 索引的 `Surface`；
//!   - anti-clip 推出：把陷入目标表面/间隙不足的装备顶点沿表面法线推出去；
//!   - 间隙上限：把转换额外撑开的**法向**间隙收回（法向触发 + 只沿法线收 + 单点上限 + 标量平滑）；
//!   - 法向场跟随：贴附顶点按锚三角形法线变化旋转位移（凹折痕用）；
//!   - 悬空区域跟随：远离身体的布料统一跟随其附着前沿；
//!   - 平滑法线：脚 pose / 鞋面推挤后重算法线。
//!
//! 本模块不持有转换器状态。内存由调用方传入的 allocator（瞬态）或 arena（随转换回收）管理，
//! 每个返回值是否拥有内存都在函数注释里写明。

const std = @import("std");
const bvh = @import("bvh.zig");
const field = @import("field.zig");
const mesh_ops = @import("mesh_ops.zig");
const knn = @import("nanoflann").KNN(f64, 3);
const vec = @import("foundation").vec;

const EdgeAdjacency = mesh_ops.EdgeAdjacency;

/// anti-clip 与滑块插值共用的近邻数。
pub const KNN_K: usize = 8;
/// anti-clip 检测带(mm)：有符号距离大于 −CLIP_BAND 的顶点才参与推出，
/// 完全陷穿的顶点不硬拉出表面。
pub const CLIP_BAND: f64 = 1.5;
/// 悬空判定阈值默认值（u）：装配到参考 zero 体型后，顶点到参考表面距离大于它即视为悬空。
/// 实际值由配置 `float_threshold` 传入（三级配置，缺省用本值）。
pub const DEFAULT_FLOAT_THRESHOLD: f64 = 4.0;
/// 法向场跟随附着带宽（u，固定常量）：dist ≥ 它的顶点只平移、不旋转。
/// 带宽不随配置变化。
pub const DEFAULT_ATTACH_BAND: f64 = 2.0;
const LIMIT_GAP_ATTACH_THRESHOLD: f64 = 4.0;
const GAP_TOLERANCE: f64 = 0.2;
const MAX_INWARD_PULL: f64 = 1.5;
const LIMIT_GAP_ITERS: usize = 3;
const AIRBORNE_OFFSET_LO: f64 = 0.10;
const AIRBORNE_OFFSET_HI: f64 = 0.45;
const AIRBORNE_SMOOTH_ITERS: usize = 40;
const AIRBORNE_DATA_WEIGHT: f64 = 16.0;
const AIRBORNE_DIST0_LO: f64 = 2.0;
const AIRBORNE_DIST0_HI: f64 = 4.0;
const BRIDGE_DEDUCT_EPS: f64 = 0.05;
/// anti-clip 推挤场的数据保真调和平滑参数（消除三角形边界硬法线尖刺，保留宽基底间隙场）。
pub const PUSH_SMOOTH_ITERS: usize = 40;
pub const PUSH_DATA_WEIGHT: f64 = 0.6;

/// 投影连线是否大致沿法线（避免凹角切向最近点误判内外）。
pub fn isClearProjection(dot: f64, dist: f64) bool {
    return @abs(dot) >= 0.6 * dist or dist < 0.02;
}

/// 碰撞评估用的紧凑只读身体视图（`f32` 顶点/法线 + BVH），供静态 `Surface` 与变形体 `DeformedBody` 共用。
pub const ClipBodyView = struct {
    verts_f32: []const [3]f32,
    tris: []const [3]u32,
    normals_f32: []const [3]f32,
    smooth_normals_f32: []const [3]f32,
    bvh_tree: bvh.Tree,
    /// 可选：该滑块实际发生显著位移的身体顶点包围盒（空表示全表面无活跃区域）。
    active_aabb: ?bvh.BBox = null,

    pub inline fn closestPoint(self: ClipBodyView, p: [3]f64) bvh.Hit {
        return self.bvh_tree.closestPoint(self.verts_f32, self.tris, p);
    }
};

/// anti-clip 表面（构建后不可变）：目标身体的顶点/三角形/面法线/平滑法线与精确 Triangle BVH。
///
/// 所有权：
///   - `vert_index`（仅静态参考 anti 启用）持有 C++ KD-tree，由 `deinit()` 释放；
///   - 其余切片与 `bvh_tree` 均由构建时传入的 arena 持有，随 arena 回收。
pub const Surface = struct {
    verts: [][3]f64,
    verts_f32: [][3]f32,
    tris: [][3]u32,
    normals: [][3]f64,
    normals_f32: [][3]f32,
    smooth_normals_f32: [][3]f32,
    bvh_tree: bvh.OwnedTree,
    vert_index: ?knn.Index = null,

    pub fn deinit(self: *Surface) void {
        if (self.vert_index) |*idx| idx.deinit();
        self.vert_index = null;
    }

    /// 把 points 投影到本表面（精确 Triangle BVH 最近面 + 重心坐标）。
    /// 返回的 Projection 由调用方 deinit。
    pub fn project(
        self: *const Surface,
        allocator: std.mem.Allocator,
        points: []const [3]f64,
    ) !field.Projection {
        return field.projectWithBvh(allocator, self.bvh_tree.view(), points, self.verts_f32, self.tris);
    }

    /// 单点栈上零分配最近面查询。
    pub inline fn closestPoint(self: *const Surface, p: [3]f64) bvh.Hit {
        return self.bvh_tree.view().closestPoint(self.verts_f32, self.tris, p);
    }

    /// 生成供 clipping 评估使用的紧凑只读视图。
    pub inline fn clipView(self: *const Surface) ClipBodyView {
        return .{
            .verts_f32 = self.verts_f32,
            .tris = self.tris,
            .normals_f32 = self.normals_f32,
            .smooth_normals_f32 = self.smooth_normals_f32,
            .bvh_tree = self.bvh_tree.view(),
        };
    }
};

/// 单遍计算每面单位法线与逐顶点平滑法线（f32），供 `Surface` 与 `DeformedBody` 共用。
pub fn computeFaceAndSmoothNormalsF32(
    allocator: std.mem.Allocator,
    verts: []const [3]f32,
    tris: []const [3]u32,
) !struct { face: [][3]f32, smooth: [][3]f32 } {
    const face = try allocator.alloc([3]f32, tris.len);
    errdefer allocator.free(face);
    const smooth = try allocator.alloc([3]f32, verts.len);
    errdefer allocator.free(smooth);
    @memset(smooth, .{ 0, 0, 0 });

    for (tris, 0..) |t, i| {
        if (t[0] >= verts.len or t[1] >= verts.len or t[2] >= verts.len) {
            face[i] = .{ 0, 0, 0 };
            continue;
        }
        const a = verts[t[0]];
        const b = verts[t[1]];
        const c = verts[t[2]];
        const ux = b[0] - a[0];
        const uy = b[1] - a[1];
        const uz = b[2] - a[2];
        const vx = c[0] - a[0];
        const vy = c[1] - a[1];
        const vz = c[2] - a[2];
        const nx = uy * vz - uz * vy;
        const ny = uz * vx - ux * vz;
        const nz = ux * vy - uy * vx;
        const l2 = nx * nx + ny * ny + nz * nz;
        const len = @sqrt(l2);
        const inv = 1.0 / (len + 1e-12);
        const fn32 = [3]f32{ nx * inv, ny * inv, nz * inv };
        face[i] = fn32;
        if (l2 >= 1e-20) {
            const un = 1.0 / len;
            const unit = [3]f32{ nx * un, ny * un, nz * un };
            inline for (0..3) |k| {
                smooth[t[k]][0] += unit[0];
                smooth[t[k]][1] += unit[1];
                smooth[t[k]][2] += unit[2];
            }
        }
    }

    for (smooth) |*n| {
        const l2 = n[0] * n[0] + n[1] * n[1] + n[2] * n[2];
        if (!std.math.isFinite(l2) or l2 <= 1e-20) {
            n.* = .{ 0, 0, 1 };
        } else {
            const inv = 1.0 / @sqrt(l2);
            n.* = .{ n[0] * inv, n[1] * inv, n[2] * inv };
        }
    }
    return .{ .face = face, .smooth = smooth };
}

/// 一段待拼接的表面。三角形索引相对本段顶点，拼接时统一平移。
pub const SurfacePart = struct {
    verts: []const [3]f64,
    tris: []const [3]u32,
};

/// 把若干段拼成一张 anti-clip 表面：顶点/三角形拼接 + 单遍面/平滑法线 + 精确 Triangle BVH。
pub fn buildSurface(arena: std.mem.Allocator, parts: []const SurfacePart) !Surface {
    return buildSurfaceOpts(arena, parts, false);
}

/// 同 `buildSurface`，但额外建立顶点 KNN 索引（仅供组级静态参考 `anti` 给 `classify` 悬空回退使用）。
pub fn buildSurfaceWithKnn(arena: std.mem.Allocator, parts: []const SurfacePart) !Surface {
    return buildSurfaceOpts(arena, parts, true);
}

fn buildSurfaceOpts(arena: std.mem.Allocator, parts: []const SurfacePart, with_knn: bool) !Surface {
    var vert_parts: std.ArrayList([]const [3]f64) = .empty;
    var tri_parts: std.ArrayList([]const [3]u32) = .empty;
    var offset: u32 = 0;
    for (parts) |part| {
        try vert_parts.append(arena, part.verts);
        const shifted = try arena.alloc([3]u32, part.tris.len);
        for (part.tris, 0..) |t, i| {
            shifted[i] = .{ t[0] + offset, t[1] + offset, t[2] + offset };
        }
        try tri_parts.append(arena, shifted);
        offset += @intCast(part.verts.len);
    }

    const verts = try vec.concatPoints(arena, vert_parts.items);
    const verts_f32 = try bvh.toF32Slice(arena, verts);
    const tris = try vec.concatTris(arena, tri_parts.items);
    const norms = try computeFaceAndSmoothNormalsF32(arena, verts_f32, tris);
    const normals = try arena.alloc([3]f64, tris.len);
    for (norms.face, normals) |n32, *dst| dst.* = .{ n32[0], n32[1], n32[2] };

    const bvh_tree = try bvh.build(arena, verts_f32, tris);
    const vert_index: ?knn.Index = if (with_knn and verts.len > 0)
        try knn.Index.init(arena, verts)
    else
        null;

    return .{
        .verts = verts,
        .verts_f32 = verts_f32,
        .tris = tris,
        .normals = normals,
        .normals_f32 = norms.face,
        .smooth_normals_f32 = norms.smooth,
        .bvh_tree = bvh_tree,
        .vert_index = vert_index,
    };
}

/// anti-clip：把陷入目标表面、或间隙不足的装备顶点沿表面法线推出。
///
/// 只处理有符号距离落在 (-CLIP_BAND, min_gap) 且投影方向明确的顶点；
/// 推出量取 K 近邻平均，避免单个顶点突兀外凸。返回与 points 等长的位移
/// （全零表示不动），由调用方 free。min_gap 是目标间隙（路线 `body.min_gap`）。
/// `mask` 为可选的顶点掩码（0=完全保护，1=正常推出）；为 null 时视为全 1。
pub fn pushOut(
    allocator: std.mem.Allocator,
    surface: *const Surface,
    points: []const [3]f64,
    min_gap: f64,
    mask: ?[]const f64,
) ![][3]f64 {
    const out = try allocator.alloc([3]f64, points.len);
    errdefer allocator.free(out);
    @memset(out, .{ 0, 0, 0 });
    if (points.len == 0 or surface.verts.len == 0 or surface.tris.len == 0) return out;

    var proj = try surface.project(allocator, points);
    defer proj.deinit();
    return pushOutProjected(allocator, surface, points, min_gap, &proj, mask, out);
}

/// 使用调用方已计算的同一批点投影执行 anti-clip；projection 必须与 points/surface 对应。
pub fn pushOutWithProjection(
    allocator: std.mem.Allocator,
    surface: *const Surface,
    points: []const [3]f64,
    min_gap: f64,
    projection: *const field.Projection,
    mask: ?[]const f64,
) ![][3]f64 {
    const out = try allocator.alloc([3]f64, points.len);
    errdefer allocator.free(out);
    @memset(out, .{ 0, 0, 0 });
    if (points.len == 0 or surface.verts.len == 0 or surface.tris.len == 0) return out;
    return pushOutProjected(allocator, surface, points, min_gap, projection, mask, out);
}

fn pushOutProjected(
    allocator: std.mem.Allocator,
    surface: *const Surface,
    points: []const [3]f64,
    min_gap: f64,
    projection: *const field.Projection,
    mask: ?[]const f64,
    out: [][3]f64,
) ![][3]f64 {
    const closest = try field.interp(allocator, surface.verts, surface.tris, projection.tri, projection.bary);
    defer allocator.free(closest);

    const need = try allocator.alloc(f64, points.len);
    defer allocator.free(need);
    const signed = try allocator.alloc(f64, points.len);
    defer allocator.free(signed);

    var any = false;
    for (points, 0..) |p, i| {
        const n = surface.normals[projection.tri[i]];
        const dot = vec.dot3(vec.sub3(p, closest[i]), n);
        const dist = projection.dist[i];
        const sd = if (dot > 0) dist else if (dot < 0) -dist else 0;
        signed[i] = sd;
        need[i] = if (sd < min_gap and sd > -CLIP_BAND and isClearProjection(dot, dist)) min_gap - sd else 0;
        if (need[i] != 0) any = true;
    }
    if (!any) return out;

    var point_index = try knn.Index.init(allocator, points);
    defer point_index.deinit();
    var near = try point_index.search(allocator, points, @min(KNN_K, points.len));
    defer near.deinit();

    const push = try allocator.alloc(f64, points.len);
    defer allocator.free(push);
    for (0..points.len) |i| {
        var sum: f64 = 0;
        for (0..near.k) |j| sum += need[near.idxAt(i, j)];
        push[i] = @max(need[i], sum / @as(f64, @floatFromInt(near.k)));
        if (signed[i] <= -CLIP_BAND) push[i] = 0;
    }

    for (out, 0..) |*dst, i| {
        const n = surface.normals[projection.tri[i]];
        const m = if (mask) |arr| arr[i] else 1.0;
        dst.* = vec.mul3(n, push[i] * m);
    }
    return out;
}

const EdgeGate = enum {
    none,
    both_eligible,
};

/// 按三角形边把邻接顶点的标量值累加进 `acc`，并统计每顶点的邻点数 `cnt`。
fn accumulateEdgesScalar(
    acc: []f64,
    cnt: []f64,
    values: []const f64,
    tris: []const [3]u32,
    gate: EdgeGate,
    eligible: ?[]const bool,
) void {
    std.debug.assert(gate == .none or eligible != null);
    for (tris) |t| {
        for (0..3) |k| {
            const a = t[k];
            const b = t[(k + 1) % 3];
            const c = t[(k + 2) % 3];
            if (a >= acc.len) continue;
            if (gate != .none and !eligible.?[a]) continue;
            if (b < acc.len and (gate != .both_eligible or eligible.?[b])) {
                acc[a] += values[b];
                cnt[a] += 1;
            }
            if (c < acc.len and (gate != .both_eligible or eligible.?[c])) {
                acc[a] += values[c];
                cnt[a] += 1;
            }
        }
    }
}

/// 把掩码向相邻顶点扩散（羽化），防止保护区边缘出现突兀的几何断层。
/// 对掩码值做邻域加权平均。
pub fn spreadMask(
    allocator: std.mem.Allocator,
    mask: []f64,
    tris: []const [3]u32,
    iterations: usize,
) !void {
    const n = mask.len;
    if (n == 0 or tris.len == 0 or iterations == 0) return;

    const acc = try allocator.alloc(f64, n);
    defer allocator.free(acc);
    const cnt = try allocator.alloc(f64, n);
    defer allocator.free(cnt);

    for (0..iterations) |_| {
        @memset(acc, 0);
        @memset(cnt, 0);
        accumulateEdgesScalar(acc, cnt, mask, tris, .none, null);
        for (0..n) |i| {
            if (cnt[i] == 0) continue;
            mask[i] = (2.0 * mask[i] + acc[i]) / (2.0 + cnt[i]);
        }
    }
}

/// 贴合后间隙上限（策略 A）：把转换额外撑开的**法向间隙**收回到作者原始法向间隙 + GAP_TOLERANCE。
///
/// 只处理「贴合/半贴合」顶点（到作者身体源空间欧氏距离 < `LIMIT_GAP_ATTACH_THRESHOLD`）；
/// 悬空件不动。该门槛与配置 `float_threshold`（分类）独立，不随分类阈值变化。
/// 触发按法向间隙 dot（而非欧氏距离）：欧氏距离在顶点位于斜面上方时会混入切向分量，
/// 用欧氏距离触发会把顶点往最近点整体拖拽（领环接缝端点曾被拖 3.5 mm 并越中线）。
///
/// 收量在**参考身体**（field 的贴合目标，如 Uni）上度量：`dot_ref − (dot_s + 容差)`；
/// 作者间隙 `dot_s` 与目标间隙 `dot_ref` 属于同一个对应链，不能拿可见输出身体（如 Release）
/// 的间隙来比——两个 UBE 身体本身有差，会把“身体差”误收成“转换多撑”。
/// 可见身体只做**硬下限**：收完若会进入可见身体（signed < min_gap），该顶点不收；下限只减不增。
/// 修正沿参考身体法线向内收，量 ≤ `MAX_INWARD_PULL`；随后对「超出量」标量做
/// `LIMIT_GAP_ITERS` 次按边拉普拉斯平滑（只在贴附且未被下限否决的顶点间传播），
/// 平滑后再用可见身体复检一次。
///
/// 参数：
///   - src_points / fitted_points：作者（源空间）与贴合后（目标空间）的装备顶点，一一对应；
///   - tris：装备三角形（顶点下标），只用于平滑；为空则跳过平滑；
///   - author：作者身体表面（源空间）；
///   - reference：参考身体表面（目标空间，field 的贴合目标，软上限在此度量）；
///   - visible：可见输出身体表面（目标空间，硬下限）；
///   - min_gap：静息安全间隙（u）。
/// 返回与 fitted_points 等长的修正位移（加到贴合后顶点上），由调用方 free。
pub fn limitGap(
    allocator: std.mem.Allocator,
    src_points: []const [3]f64,
    fitted_points: []const [3]f64,
    tris: []const [3]u32,
    author: *const Surface,
    reference: *const Surface,
    visible: *const Surface,
    min_gap: f64,
) ![][3]f64 {
    const out = try allocator.alloc([3]f64, fitted_points.len);
    errdefer allocator.free(out);
    @memset(out, .{ 0, 0, 0 });
    if (fitted_points.len == 0) return out;
    if (author.verts.len == 0 or author.tris.len == 0) return out;
    if (reference.verts.len == 0 or reference.tris.len == 0) return out;
    if (visible.verts.len == 0 or visible.tris.len == 0) return out;

    var src_proj = try author.project(allocator, src_points);
    defer src_proj.deinit();
    var ref_proj = try reference.project(allocator, fitted_points);
    defer ref_proj.deinit();
    const src_closest = try field.interp(allocator, author.verts, author.tris, src_proj.tri, src_proj.bary);
    defer allocator.free(src_closest);
    const ref_closest = try field.interp(allocator, reference.verts, reference.tris, ref_proj.tri, ref_proj.bary);
    defer allocator.free(ref_closest);

    const excess = try allocator.alloc(f64, fitted_points.len);
    defer allocator.free(excess);
    @memset(excess, 0);
    const normals = try allocator.alloc([3]f64, fitted_points.len);
    defer allocator.free(normals);
    const attached = try allocator.alloc(bool, fitted_points.len);
    defer allocator.free(attached);
    @memset(attached, false);

    // 第一轮：对参考身体量“转换额外撑开的间隙”。
    for (0..fitted_points.len) |i| {
        const g_s = src_proj.dist[i];
        if (!(g_s < LIMIT_GAP_ATTACH_THRESHOLD)) continue;
        attached[i] = true;
        const g_r = ref_proj.dist[i];
        const n_ref = reference.normals[ref_proj.tri[i]];
        const n_s = author.normals[src_proj.tri[i]];
        normals[i] = n_ref;

        const dot_s = vec.dot3(vec.sub3(src_points[i], src_closest[i]), n_s);
        const dot_ref = vec.dot3(vec.sub3(fitted_points[i], ref_closest[i]), n_ref);
        // 顶点在参考身体内侧交给 pushOut；投影方向不可靠（最近点落在凹角切向）时不收。
        if (dot_ref <= 0 or dot_ref < 0.6 * g_r) continue;
        const cap = dot_s + GAP_TOLERANCE;
        if (dot_ref <= cap) continue;
        excess[i] = @min(dot_ref - cap, MAX_INWARD_PULL);
    }

    // 硬下限：仅把 excess > 0 的点投影到可见身体复检（零临时切片分配）。
    rejectVisiblePenetrations(fitted_points, normals, visible, min_gap, excess, attached);
    try smoothExcess(allocator, excess, attached, tris, LIMIT_GAP_ITERS);
    // 平滑可能把收量扩散到邻点；用平滑后的位置再对可见身体复检一次，仍会穿的清零。
    rejectVisiblePenetrations(fitted_points, normals, visible, min_gap, excess, null);

    for (0..fitted_points.len) |i| {
        if (excess[i] <= 0) continue;
        out[i] = vec.mul3(normals[i], -excess[i]);
    }
    return out;
}

fn rejectVisiblePenetrations(
    fitted_points: []const [3]f64,
    normals: []const [3]f64,
    visible: *const Surface,
    min_gap: f64,
    excess: []f64,
    attached: ?[]bool,
) void {
    for (fitted_points, normals, 0..) |p, n, i| {
        const e = excess[i];
        if (e <= 0) continue;
        const prov = vec.sub3(p, vec.mul3(n, e));
        const hit = visible.closestPoint(prov);
        const t = visible.tris[hit.tri];
        const bc = hit.bary;
        const v0 = visible.verts[t[0]];
        const v1 = visible.verts[t[1]];
        const v2 = visible.verts[t[2]];
        const q = [3]f64{
            v0[0] * bc[0] + v1[0] * bc[1] + v2[0] * bc[2],
            v0[1] * bc[0] + v1[1] * bc[1] + v2[1] * bc[2],
            v0[2] * bc[0] + v1[2] * bc[1] + v2[2] * bc[2],
        };
        const dot_vis = vec.dot3(vec.sub3(prov, q), visible.normals[hit.tri]);
        if (dot_vis < min_gap) {
            excess[i] = 0;
            if (attached) |att| att[i] = false;
        }
    }
}

/// 对「向内收超出量」标量做按边拉普拉斯平滑：每顶点取「自环权重 2 + 各相邻顶点权重 1」的加权平均，
/// 抑制逐顶点投影带来的波浪。只在与作者身体贴附（eligible）的顶点间传播，悬空顶点保持 0、
/// 也不污染邻点。原地修改 values。
fn smoothExcess(
    allocator: std.mem.Allocator,
    values: []f64,
    eligible: []const bool,
    tris: []const [3]u32,
    iterations: usize,
) !void {
    const n = values.len;
    if (n == 0 or tris.len == 0 or iterations == 0) return;

    const acc = try allocator.alloc(f64, n);
    defer allocator.free(acc);
    const cnt = try allocator.alloc(f64, n);
    defer allocator.free(cnt);

    for (0..iterations) |_| {
        @memset(acc, 0);
        @memset(cnt, 0);
        accumulateEdgesScalar(acc, cnt, values, tris, .both_eligible, eligible);
        for (0..n) |i| {
            if (!eligible[i] or cnt[i] == 0) continue;
            values[i] = (2.0 * values[i] + acc[i]) / (2.0 + cnt[i]);
        }
    }
}

/// 点到表面沿法线的带符号距离，符号口径与 `pushOut` 一致：
/// 投影连线大致沿法线（|dot| ≥ 0.6·dist）才按 dot 定符号；凹角切向最近点方向不可靠，
/// 保守地记为 0（视为接触，不参与架空低通）。返回数组由调用方 free。
pub fn signedOffsets(
    allocator: std.mem.Allocator,
    surface: *const Surface,
    points: []const [3]f64,
) ![]f64 {
    const out = try allocator.alloc(f64, points.len);
    @memset(out, 0);
    if (points.len == 0 or surface.verts.len == 0 or surface.tris.len == 0) return out;

    var proj = try surface.project(allocator, points);
    defer proj.deinit();
    const closest = try field.interp(allocator, surface.verts, surface.tris, proj.tri, proj.bary);
    defer allocator.free(closest);

    for (points, 0..) |p, i| {
        const n = surface.normals[proj.tri[i]];
        const dot = vec.dot3(vec.sub3(p, closest[i]), n);
        const dist = proj.dist[i];
        if (!isClearProjection(dot, dist)) continue;
        out[i] = if (dot > 0) dist else if (dot < 0) -dist else 0;
    }
    return out;
}

/// 按相邻面法线取平均（不按面积加权）计算每顶点平滑法线，结果归一化。
/// 没有相邻面的顶点回退为 +Z，避免零法线导致着色异常。返回数组由调用方 free。
pub fn smoothNormals(
    allocator: std.mem.Allocator,
    verts: []const [3]f64,
    tris: []const [3]u32,
) ![][3]f64 {
    const out = try allocator.alloc([3]f64, verts.len);
    @memset(out, .{ 0, 0, 0 });
    for (tris) |t| {
        const n = field.faceNormal(verts[t[0]], verts[t[1]], verts[t[2]]);
        for (t) |vi| out[vi] = vec.add3(out[vi], n);
    }
    for (out) |*n| n.* = vec.normalizeOr(n.*, .{ 0, 0, 1 });
    return out;
}

/// 脚部区域保持权重：z ≤ foot_z 返回 0（保持作者原样），z ≥ foot_z + band 返回 1（照常推出），
/// 中间用 smoothstep 过渡，避免脚踝处出现硬折。
pub fn footPreserveWeight(z: f64, foot_z: f64, band: f64) f64 {
    if (z <= foot_z) return 0;
    if (band <= 0 or z >= foot_z + band) return 1;
    const t = (z - foot_z) / band;
    return t * t * (3.0 - 2.0 * t);
}

/// 每个装备形状的悬空结构，与滑块无关、每形状只算一次。
pub const Hanging = struct {
    /// 每顶点的悬空区域 id；maxInt(u32) 表示该顶点贴附在身体上。
    region_id: []u32,
    /// 每个区域的附着前沿顶点（允许重复，仅用于求平均）。
    fronts: [][]u32,
};

/// 预计算悬空区域与附着前沿。
/// 悬空区域 = 悬空顶点沿三角形边连通的极大集合；
/// 附着前沿 = 与该区域有边相邻的非悬空顶点。返回数组由 arena 持有。
pub fn buildHanging(
    arena: std.mem.Allocator,
    nverts: usize,
    tris: []const [3]u32,
    dist: []const f64,
    float_threshold: f64,
) !Hanging {
    const is_floating = try arena.alloc(bool, nverts);
    for (dist, 0..) |d, i| is_floating[i] = d > float_threshold;

    const parent = try arena.alloc(u32, nverts);
    const rank = try arena.alloc(u32, nverts);
    for (0..nverts) |i| {
        parent[i] = @intCast(i);
        rank[i] = 0;
    }
    for (tris) |t| {
        if (is_floating[t[0]] and is_floating[t[1]]) unionByRank(parent, rank, t[0], t[1]);
        if (is_floating[t[1]] and is_floating[t[2]]) unionByRank(parent, rank, t[1], t[2]);
        if (is_floating[t[2]] and is_floating[t[0]]) unionByRank(parent, rank, t[2], t[0]);
    }

    const no_region = std.math.maxInt(u32);
    const root_to_region = try arena.alloc(u32, nverts);
    @memset(root_to_region, no_region);
    const region_id = try arena.alloc(u32, nverts);
    @memset(region_id, no_region);
    var region_count: usize = 0;
    for (is_floating, 0..) |floating, i| {
        if (!floating) continue;
        const root = findRoot(parent, @intCast(i));
        if (root_to_region[root] == no_region) {
            root_to_region[root] = @intCast(region_count);
            region_count += 1;
        }
        region_id[i] = root_to_region[root];
    }

    // 两遍统计：先数前沿顶点数，再按精确长度填充。
    const front_count = try arena.alloc(usize, region_count);
    @memset(front_count, 0);
    for (tris) |t| {
        for (0..3) |vi| {
            if (!is_floating[t[vi]]) continue;
            const r = region_id[t[vi]];
            for (0..3) |ui| {
                if (!is_floating[t[ui]]) front_count[r] += 1;
            }
        }
    }
    const fronts = try arena.alloc([]u32, region_count);
    for (0..region_count) |r| fronts[r] = try arena.alloc(u32, front_count[r]);
    const cursor = try arena.alloc(usize, region_count);
    @memset(cursor, 0);
    for (tris) |t| {
        for (0..3) |vi| {
            if (!is_floating[t[vi]]) continue;
            const r = region_id[t[vi]];
            for (0..3) |ui| {
                const u = t[ui];
                if (is_floating[u]) continue;
                fronts[r][cursor[r]] = u;
                cursor[r] += 1;
            }
        }
    }

    return .{ .region_id = region_id, .fronts = fronts };
}

/// 悬空区域的刚体跟随：同一区域统一用附着前沿的平均位移；
/// 没有附着前沿的孤立悬空件退回 K=1 最近身体顶点。贴附顶点保持插值结果。
pub fn applyHanging(
    allocator: std.mem.Allocator,
    diff: [][3]f64,
    D: []const [3]f64,
    hanging: *const Hanging,
    near1: *const knn.Neighbors,
) !void {
    const region_count = hanging.fronts.len;
    if (region_count == 0) return;

    const front_disp = try allocator.alloc([3]f64, region_count);
    defer allocator.free(front_disp);
    for (hanging.fronts, 0..) |front, r| {
        var acc = [3]f64{ 0, 0, 0 };
        for (front) |v| {
            acc[0] += diff[v][0];
            acc[1] += diff[v][1];
            acc[2] += diff[v][2];
        }
        if (front.len == 0) {
            front_disp[r] = .{ 0, 0, 0 };
        } else {
            const inv = 1.0 / @as(f64, @floatFromInt(front.len));
            front_disp[r] = .{ acc[0] * inv, acc[1] * inv, acc[2] * inv };
        }
    }

    for (diff, hanging.region_id, 0..) |*dv, rid, i| {
        if (rid == std.math.maxInt(u32)) continue;
        dv.* = if (hanging.fronts[rid].len == 0) D[near1.idxAt(i, 0)] else front_disp[rid];
    }
}

/// 扣除架空装备在参考体桥接凹陷区（如 3BA 凹乳沟 → Uni_All 平桥面、臀沟等）被二次叠加的
/// 填平位移，使 0% 静息态相对参考体满足保号调和：
///   - 紧贴源凹沟的布料（g_s ≤ min_gap）：扣除量为 0，完整保留抬平至参考体的位移；
///   - 已架空跨沟的胸甲平台（g_s > min_gap）：扣除不超过桥高、实际外推量、源架空余量与
///     参考体安全间隙四者之最小值的法向分量，消除中线鼓包且绝不拉穿参考体，同时保留作者原始凸脊；
///   - 参考体与可见身体重合（如 ref == <release>）或非桥接区域：精确零改动。
pub fn deductBridgeFill(
    allocator: std.mem.Allocator,
    body_disp: [][3]f64,
    points: []const [3]f64,
    g_s: []const f64,
    anti: *const Surface,
    visible: *const Surface,
    min_gap: f64,
) !void {
    if (points.len == 0 or body_disp.len != points.len or g_s.len != points.len) return;
    if (anti.verts.len == 0 or anti.tris.len == 0) return;
    if (visible.verts.len == 0 or visible.tris.len == 0) return;
    if (surfacesCoincide(anti, visible)) return;

    const raw_pos = try vec.addVecs(allocator, points, body_disp);
    defer allocator.free(raw_pos);

    var anti_proj = try anti.project(allocator, raw_pos);
    defer anti_proj.deinit();
    const q_anti = try field.interp(allocator, anti.verts, anti.tris, anti_proj.tri, anti_proj.bary);
    defer allocator.free(q_anti);

    var vis_proj = try visible.project(allocator, q_anti);
    defer vis_proj.deinit();
    const q_vis = try field.interp(allocator, visible.verts, visible.tris, vis_proj.tri, vis_proj.bary);
    defer allocator.free(q_vis);

    const anti_vnorms = anti.smooth_normals_f32;

    const safe_gap = @max(0.0, min_gap);
    for (0..points.len) |i| {
        const avail = g_s[i] - safe_gap;
        if (!(avail > 0)) continue;

        const dot_v = vec.dot3(vec.sub3(q_anti[i], q_vis[i]), visible.normals[vis_proj.tri[i]]);
        const dist_v = vis_proj.dist[i];
        if (!isClearProjection(dot_v, dist_v) or dot_v <= BRIDGE_DEDUCT_EPS) continue;
        const bridge = dist_v - BRIDGE_DEDUCT_EPS;

        const ti = anti_proj.tri[i];
        const nf = anti.normals[ti];
        const dot_a = vec.dot3(vec.sub3(raw_pos[i], q_anti[i]), nf);
        if (dot_a <= safe_gap or dot_a < 0.6 * anti_proj.dist[i]) continue;
        const raw_clearance = dot_a - safe_gap;

        const t = anti.tris[ti];
        const bc = anti_proj.bary[i];
        const raw_dir = [3]f64{
            @as(f64, anti_vnorms[t[0]][0]) * bc[0] + @as(f64, anti_vnorms[t[1]][0]) * bc[1] + @as(f64, anti_vnorms[t[2]][0]) * bc[2],
            @as(f64, anti_vnorms[t[0]][1]) * bc[0] + @as(f64, anti_vnorms[t[1]][1]) * bc[1] + @as(f64, anti_vnorms[t[2]][1]) * bc[2],
            @as(f64, anti_vnorms[t[0]][2]) * bc[0] + @as(f64, anti_vnorms[t[1]][2]) * bc[1] + @as(f64, anti_vnorms[t[2]][2]) * bc[2],
        };
        var n_dir = vec.normalizeOr(raw_dir, nf);
        if (vec.dot3(n_dir, nf) <= 0) n_dir = nf;

        const disp_out = vec.dot3(body_disp[i], n_dir);
        if (!(disp_out > 0)) continue;

        const deduct = @min(@min(bridge, disp_out), @min(avail, raw_clearance));
        if (!(deduct > 0)) continue;
        body_disp[i] = vec.sub3(body_disp[i], vec.mul3(n_dir, deduct));
    }
}

fn surfacesCoincide(a: *const Surface, b: *const Surface) bool {
    if (a == b) return true;
    if (a.verts.len != b.verts.len or a.tris.len != b.tris.len) return false;
    if (a.verts.len == 0) return true;
    for ([_]usize{ 0, a.verts.len / 2, a.verts.len - 1 }) |idx| {
        if (vec.distSq3(a.verts[idx], b.verts[idx]) > 1e-12) return false;
    }
    return true;
}

/// 应用架空位移低通平滑：识别架空区域并滤掉逐点位移场中的高频分量（如印在甲面上的乳沟脊）。
/// 若调用方已预建 `precomputed_adj` 则直接复用，避免重复构图。
pub fn applyAirborneSmoothing(
    allocator: std.mem.Allocator,
    body_disp: [][3]f64,
    points: []const [3]f64,
    tris: []const [3]u32,
    g_s: []const f64,
    anti: *const Surface,
    precomputed_adj: ?*const EdgeAdjacency,
) !void {
    if (points.len == 0 or tris.len == 0) return;

    var dist0_raw: []f64 = &.{};
    defer if (dist0_raw.len > 0) allocator.free(dist0_raw);
    if (anti.tris.len > 0) {
        const raw_pos = try vec.addVecs(allocator, points, body_disp);
        defer allocator.free(raw_pos);
        var raw_proj = try anti.project(allocator, raw_pos);
        defer raw_proj.deinit();
        dist0_raw = try allocator.dupe(f64, raw_proj.dist);
    }

    // 数据保真权重：接触点 (w_air=0) 权重 1，架空点 (w_air=1) 权重 0。
    const keep_weight = try allocator.alloc(f64, points.len);
    defer allocator.free(keep_weight);
    for (g_s, 0..) |g, i| {
        const t = (g - AIRBORNE_OFFSET_LO) / (AIRBORNE_OFFSET_HI - AIRBORNE_OFFSET_LO);
        var w_air = std.math.clamp(t, 0.0, 1.0);
        if (dist0_raw.len > 0) {
            const dt = (dist0_raw[i] - AIRBORNE_DIST0_LO) / (AIRBORNE_DIST0_HI - AIRBORNE_DIST0_LO);
            w_air *= 1.0 - std.math.clamp(dt, 0.0, 1.0);
        }
        keep_weight[i] = 1.0 - w_air;
    }

    var owned_adj: ?EdgeAdjacency = null;
    defer if (owned_adj) |*a| a.deinit(allocator);
    const adj = if (precomputed_adj) |p| p.* else blk: {
        owned_adj = try EdgeAdjacency.build(allocator, points.len, tris);
        break :blk owned_adj.?;
    };
    try mesh_ops.smoothField(allocator, adj, body_disp, null, null, keep_weight, .{
        .iters = AIRBORNE_SMOOTH_ITERS,
        .data_weight = AIRBORNE_DATA_WEIGHT,
    });
}

/// 法向场跟随：滑块位移后把贴体顶点沿身体表面法向的转动分量对齐（D 全零时 no-op）。
pub fn followSurfaceNormals(
    surface: *const Surface,
    diff: [][3]f64,
    gap: []const f64,
    dist: []const f64,
    tri: []const u32,
    D: []const [3]f64,
) void {
    for (diff, 0..) |*dv, i| {
        const w = 1.0 - dist[i] / DEFAULT_ATTACH_BAND;
        if (w <= 0) continue;

        const t = surface.tris[tri[i]];
        const n = surface.normals[tri[i]];
        const moved = field.faceNormal(
            vec.add3(surface.verts[t[0]], D[t[0]]),
            vec.add3(surface.verts[t[1]], D[t[1]]),
            vec.add3(surface.verts[t[2]], D[t[2]]),
        );
        if (vec.dot3(moved, n) <= 0) continue;

        dv.* = vec.add3(dv.*, vec.mul3(vec.sub3(moved, n), w * gap[i]));
    }
}

/// union-find 路径压缩查找，返回 x 所属集合的根。
fn findRoot(parent: []u32, x: u32) u32 {
    var root = x;
    while (parent[root] != root) root = parent[root];
    var cur = x;
    while (parent[cur] != cur) {
        const next = parent[cur];
        parent[cur] = root;
        cur = next;
    }
    return root;
}

/// union-find 按秩合并。
fn unionByRank(parent: []u32, rank: []u32, a: u32, b: u32) void {
    const ra = findRoot(parent, a);
    const rb = findRoot(parent, b);
    if (ra == rb) return;
    if (rank[ra] < rank[rb]) {
        parent[ra] = rb;
    } else if (rank[ra] > rank[rb]) {
        parent[rb] = ra;
    } else {
        parent[rb] = ra;
        rank[ra] += 1;
    }
}

const testing = std.testing;

test "mesh_ops.smoothField: 高位移向邻域扩散，生产参数消除 push 孤立尖刺" {
    const alloc = testing.allocator;
    {
        var delta = [_][3]f64{ .{ 0, 0, 0 }, .{ 0, 4.0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 } };
        const tris = [_][3]u32{ .{ 0, 1, 2 }, .{ 1, 2, 3 } };
        const active = [_]bool{ true, true, true, true };
        const w = [_]f64{ 1.0, 1.0, 1.0, 1.0 };
        const adj = try EdgeAdjacency.build(alloc, delta.len, &tris);
        defer adj.deinit(alloc);
        try mesh_ops.smoothField(alloc, adj, &delta, &active, null, &w, .{ .iters = 16, .data_weight = 4.0 });
        try testing.expect(delta[1][1] < 4.0 - 1e-6);
        try testing.expect(delta[0][1] > 1e-6);
        try testing.expect(delta[2][1] > 1e-6);
        try testing.expect(delta[1][1] > delta[0][1]);
    }
    {
        const n: usize = 9;
        var delta = try alloc.alloc([3]f64, n);
        defer alloc.free(delta);
        for (delta) |*d| d.* = .{ 0, 1.0, 0 };
        delta[n / 2][1] = 2.5;
        var tris = try alloc.alloc([3]u32, n - 2);
        defer alloc.free(tris);
        for (0..n - 2) |i| tris[i] = .{ @intCast(i), @intCast(i + 1), @intCast(i + 2) };
        const active = try alloc.alloc(bool, n);
        defer alloc.free(active);
        const w = try alloc.alloc(f64, n);
        defer alloc.free(w);
        @memset(active, true);
        @memset(w, 1.0);
        const adj = try EdgeAdjacency.build(alloc, n, tris);
        defer adj.deinit(alloc);
        try mesh_ops.smoothField(alloc, adj, delta, active, null, w, .{ .iters = PUSH_SMOOTH_ITERS, .data_weight = PUSH_DATA_WEIGHT });

        var acc = try alloc.alloc([2]f64, n);
        defer alloc.free(acc);
        @memset(acc, .{ 0, 0 });
        for (tris) |t| {
            for (0..3) |k| {
                const a = t[k];
                const b = t[(k + 1) % 3];
                acc[a][0] += delta[b][1];
                acc[a][1] += 1;
                acc[b][0] += delta[a][1];
                acc[b][1] += 1;
            }
        }
        var max_dev: f64 = 0;
        var min_y: f64 = std.math.inf(f64);
        for (delta, 0..) |d, i| {
            min_y = @min(min_y, d[1]);
            if (acc[i][1] == 0) continue;
            max_dev = @max(max_dev, @abs(d[1] - acc[i][0] / acc[i][1]));
        }
        try testing.expect(max_dev < 1.0);
        try testing.expect(delta[n / 2][1] < 2.0);
        try testing.expect(min_y > 0.8);
    }
}

test "buildHanging: 阈值严格大于、区域连通和空网格" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tris = [_][3]u32{.{ 0, 1, 2 }};
    const dist = [_]f64{ 4, 5, 5, 1 };
    const hanging = try buildHanging(arena, 4, &tris, &dist, 4.0);
    const no_region = std.math.maxInt(u32);
    try testing.expectEqual(no_region, hanging.region_id[0]);
    try testing.expectEqual(no_region, hanging.region_id[3]);
    try testing.expect(hanging.region_id[1] != no_region);
    try testing.expectEqual(hanging.region_id[1], hanging.region_id[2]);
    try testing.expectEqual(@as(usize, 1), hanging.fronts.len);
    try testing.expectEqualSlices(u32, &.{ 0, 0 }, hanging.fronts[hanging.region_id[1]]);

    const empty = try buildHanging(arena, 0, &.{}, &.{}, 4.0);
    try testing.expectEqual(@as(usize, 0), empty.region_id.len);
    try testing.expectEqual(@as(usize, 0), empty.fronts.len);
}

test "geometry 原语: 按边邻接累加计数" {
    const tris = [_][3]u32{ .{ 0, 1, 2 }, .{ 2, 1, 3 } };
    const values = [_]f64{ 10, 20, 30, 40 };
    var acc = [_]f64{ 0, 0, 0, 0 };
    var cnt = [_]f64{ 0, 0, 0, 0 };
    accumulateEdgesScalar(&acc, &cnt, &values, &tris, .none, null);
    try std.testing.expectEqualSlices(f64, &.{ 50, 110, 90, 50 }, &acc);
    try std.testing.expectEqualSlices(f64, &.{ 2, 4, 4, 2 }, &cnt);

    const oob = [_][3]u32{.{ 0, 1, 99 }};
    @memset(&acc, 0);
    @memset(&cnt, 0);
    accumulateEdgesScalar(&acc, &cnt, &values, &oob, .none, null);
    try std.testing.expectEqualSlices(f64, &.{ 20, 10, 0, 0 }, &acc);
    try std.testing.expectEqualSlices(f64, &.{ 1, 1, 0, 0 }, &cnt);

    const active = [_]bool{ false, true, true, true };
    @memset(&acc, 0);
    @memset(&cnt, 0);
    accumulateEdgesScalar(&acc, &cnt, &values, &tris, .both_eligible, &active);
    try std.testing.expectEqualSlices(f64, &.{ 0, 100, 80, 50 }, &acc);
    try std.testing.expectEqualSlices(f64, &.{ 0, 3, 3, 2 }, &cnt);
}

test "deductBridgeFill: 架空胸甲扣除桥接二次叠加、贴身布料与无桥参考体不受影响" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 三个平行平面（法向均为 +Y）：author/visible 在 y = 0，anti 在 y = 1.2（桥高 = 1.2）
    const vis_verts = [_][3]f64{
        .{ -5, 0, 0 }, .{ 5, 0, 0 }, .{ 5, 0, 10 }, .{ -5, 0, 10 },
    };
    const anti_verts = [_][3]f64{
        .{ -5, 1.2, 0 }, .{ 5, 1.2, 0 }, .{ 5, 1.2, 10 }, .{ -5, 1.2, 10 },
    };
    const quad_tris_pos_y = [_][3]u32{ .{ 0, 2, 1 }, .{ 0, 3, 2 } };

    var author = try buildSurface(arena, &.{.{ .verts = &vis_verts, .tris = &quad_tris_pos_y }});
    defer author.deinit();
    var visible = try buildSurface(arena, &.{.{ .verts = &vis_verts, .tris = &quad_tris_pos_y }});
    defer visible.deinit();
    var anti = try buildSurface(arena, &.{.{ .verts = &anti_verts, .tris = &quad_tris_pos_y }});
    defer anti.deinit();

    const pts = [_][3]f64{
        .{ 0, 0.05, 5 },
        .{ 0, 2.0, 5 },
        .{ 0, 0.6, 5 },
        .{ 0, 3.0, 5 },
        .{ 0, 2.0, 5 },
    };
    var disp = [_][3]f64{
        .{ 0, 1.2, 0 },
        .{ 0, 1.2, 0 },
        .{ 0, 1.2, 0 },
        .{ 0, 1.2, 0 },
        .{ 0, 0.4, 0 },
    };

    const g_s = try signedOffsets(std.testing.allocator, &author, &pts);
    defer std.testing.allocator.free(g_s);
    try deductBridgeFill(std.testing.allocator, &disp, &pts, g_s, &anti, &visible, 0.1);

    try std.testing.expectApproxEqAbs(@as(f64, 1.2), disp[0][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, BRIDGE_DEDUCT_EPS), disp[1][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.7), disp[2][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, BRIDGE_DEDUCT_EPS), disp[3][1], 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0.0), disp[4][1], 1e-6);

    var same_disp = [_][3]f64{.{ 0, 1.2, 0 }};
    const same_pts = [_][3]f64{.{ 0, 2.0, 5 }};
    const same_g = try signedOffsets(std.testing.allocator, &author, &same_pts);
    defer std.testing.allocator.free(same_g);
    try deductBridgeFill(std.testing.allocator, &same_disp, &same_pts, same_g, &visible, &visible, 0.1);
    try std.testing.expectApproxEqAbs(@as(f64, 1.2), same_disp[0][1], 1e-12);
}
