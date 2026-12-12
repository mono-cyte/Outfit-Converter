//! 脚部处理：脚只做官方高跟 morph（保持脚趾/指甲精密细节完全不变形），
//! 并求解「源脚 E_feet → 摆姿输出脚」的左右独立 2D-XY 鞋体对齐变换。
//!
//! - `pose`：装备自带脚（`E_feet`）时，在官方高跟滑块（主滑块 + 可选官方修正滑块）上挑选最贴合姿态，
//!   脚踝处衰减回输出身体，并返回 `shoe_align` 供鞋面刚体/微放大对齐包裹脚。
//! - `poseHeight`：无脚高跟裤袜按 `hosiery.detect` 拟合出的 h 摆输出脚，返回 `pose_delta` 供 `noHeel` 取反。
//! - `loadHeelBasis` 从 feet OSD 加载官方高跟位移基准；本模块与 `hosiery.detect` 共用 `heelHeight`。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const vec = foundation.vec;
const bundle = @import("../bundle.zig");
const bvh = @import("../algos/bvh.zig");
const geometry = @import("../algos/geometry.zig");
const route = @import("../route.zig");
const types = @import("../types.zig");
const knn = @import("nanoflann").KNN(f64, 3);
const nifly = @import("nifly");
const nifcore = @import("nifcore");
const SkyrimNIF = nifcore.skyrimnif;

/// 高跟姿态拟合的候选 h 范围与步数。两处拟合（平底判定 / 脚 pose）共用。
pub const HEEL_MIN: f64 = 0.25;
pub const HEEL_MAX: f64 = 2.0;
pub const HEEL_STEPS: usize = 15;

/// 第 step 个候选混合系数；step ∈ [0, HEEL_STEPS)。
pub fn heelHeight(step: usize) f64 {
    return HEEL_MIN + @as(f64, @floatFromInt(step)) * ((HEEL_MAX - HEEL_MIN) / @as(f64, @floatFromInt(HEEL_STEPS - 1)));
}

/// 脚踝锚点取输出脚顶部该比例的 z 高度（脚踝环）。
const ANKLE_TOP_RATIO: f64 = 0.05;
/// 脚踝衰减的过渡带 = 脚高度 × 该比例。
const ANKLE_FALLOFF_RATIO: f64 = 0.30;

/// 2D-XY 鞋体对齐参数：仅绕 Z 轴旋转 + XY 平移 + 单向微小放大（Δz 恒为 0，保鞋底贴地、鞋跟垂直）。
const ALIGN_MIN_SIDE_VERTS: usize = 30;
const ALIGN_ANKLE_CUT_RATIO: f64 = 0.20;
const ALIGN_ICP_ITERS: usize = 12;
const ALIGN_MAX_YAW_RAD: f64 = 12.0 * std.math.pi / 180.0;
const ALIGN_MAX_SCALE: f64 = 1.08;
const ALIGN_MAX_TRANS: f64 = 3.0;
/// 仅当主高跟系数不低于该值时才尝试叠加官方高跟修正滑块（平脚/低跟保持纯平脚形态）。
const HEEL_ADJUST_MIN_H: f64 = 0.5;
const HEEL_ADJUST_CANDIDATES = [_]f64{ 0.5, 1.0 };

pub const SideTransform = types.SideTransform;
pub const ShoeAlign = types.ShoeAlign;

/// 已从 feet OSD 展开的官方高跟位移基准。
pub const HeelBasis = struct {
    primary: []const [3]f64,
    adjust: ?[]const [3]f64 = null,
};

/// 脚部处理统一入参。
pub const ProcessInput = struct {
    nif: *SkyrimNIF,
    all_shapes: []const SkyrimNIF.ShapeInfo,
    out_feet: ?*const bundle.LoadedSegment,
    embedded: types.EmbeddedBody,
    heel: ?HeelBasis = null,
    graft_has_feet: bool,
    height_override: ?f64 = null,
};

/// 脚部处理结果：脚只做官方高跟 morph，左右 2D-XY 对齐变换交给鞋面。
pub const Result = struct {
    /// pose 后的全局顶点（arena 持有）。
    conformed: [][3]f64,
    /// 纯高跟 pose 分量（已乘脚踝衰减）；noHeel 滑块取反使用。
    pose_delta: [][3]f64,
    /// 源脚到摆姿输出脚的左右独立 2D-XY 对齐变换（用于让鞋体整体对齐脚）。
    shoe_align: ShoeAlign = .identity,
};

const HeelPose = struct {
    height: f64,
    adjust: f64,
    mean_dist: f64,
};

/// 执行脚部 Pose 处理（自带脚高跟与无脚裤袜统一入口）。
pub fn process(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: ProcessInput) !?Result {
    if (!in.graft_has_feet) return null;
    const target_feet = in.out_feet orelse return null;

    if (in.height_override) |height| {
        const basis = in.heel orelse return null;
        return poseHeight(arena, allocator, in.nif, in.all_shapes, target_feet, basis.primary, height);
    }

    return pose(arena, allocator, in.nif, in.all_shapes, target_feet, in.embedded.E_feet, in.embedded.E_feet_tris, in.heel);
}

/// 把输出脚按最佳官方高跟 morph 摆好并写回 `nif`，同时返回左右独立 2D-XY 鞋体对齐变换。
fn pose(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    nif: *SkyrimNIF,
    all_shapes: []const SkyrimNIF.ShapeInfo,
    out_feet: *const bundle.LoadedSegment,
    e_feet: []const [3]f64,
    e_feet_tris: []const [3]u32,
    heel_basis: ?HeelBasis,
) !?Result {
    if (e_feet.len == 0 or e_feet_tris.len == 0) return null;

    const foot_name = out_feet.shape;
    const foot_info = findFootShape(all_shapes, foot_name) orelse return null;
    const pos = try nif.positions(allocator, &foot_info);
    defer allocator.free(pos);
    if (pos.len == 0) return null;

    const heel = try chooseHeelPose(allocator, pos, e_feet, e_feet_tris, heel_basis);
    if (heel) |best| {
        log.info("footPose", "foot {s}: heel pose h={d:.2}, adjust={d:.2}, mean dist {d:.3}", .{
            foot_name, best.height, best.adjust, best.mean_dist,
        });
    }

    var posed: ?[][3]f64 = null;
    defer if (posed) |buffer| allocator.free(buffer);
    if (heel) |best| {
        const basis = heel_basis.?;
        const buf = try vec.addScaled(allocator, pos, basis.primary, best.height);
        if (best.adjust != 0) {
            if (basis.adjust) |adj_diff| {
                for (buf, adj_diff) |*p, d| {
                    p[0] += best.adjust * d[0];
                    p[1] += best.adjust * d[1];
                    p[2] += best.adjust * d[2];
                }
            }
        }
        posed = buf;
    }
    const source_pos = posed orelse pos;

    const ankle_weight = try ankleWeights(allocator, pos);
    defer allocator.free(ankle_weight);

    const new_pos = try arena.alloc([3]f64, pos.len);
    const result_pose_delta = try arena.alloc([3]f64, pos.len);
    var max_pose: f64 = 0;
    for (pos, source_pos, ankle_weight, 0..) |p, posed_p, weight, i| {
        result_pose_delta[i] = .{
            weight * (posed_p[0] - p[0]),
            weight * (posed_p[1] - p[1]),
            weight * (posed_p[2] - p[2]),
        };
        new_pos[i] = vec.add3(p, result_pose_delta[i]);
        max_pose = @max(max_pose, vec.len3(result_pose_delta[i]));
    }

    const shoe_align = try fitShoeAlignment(allocator, e_feet, new_pos);
    try nif.set_positions(&foot_info, new_pos);
    log.info("footPose", "foot {s}: {d} verts, pose max {d:.3}", .{ foot_name, pos.len, max_pose });
    if (!shoe_align.isIdentity()) {
        const rad_to_deg = 180.0 / std.math.pi;
        log.info("footPose", "shoe align L(yaw={d:.2}deg, s={d:.3}, t=({d:.2},{d:.2})) R(yaw={d:.2}deg, s={d:.3}, t=({d:.2},{d:.2}))", .{
            shoe_align.left.yaw_rad * rad_to_deg,
            shoe_align.left.scale,
            shoe_align.left.tx,
            shoe_align.left.ty,
            -shoe_align.right.yaw_rad * rad_to_deg,
            shoe_align.right.scale,
            shoe_align.right.tx,
            shoe_align.right.ty,
        });
    }
    return .{
        .conformed = new_pos,
        .pose_delta = result_pose_delta,
        .shoe_align = shoe_align,
    };
}

/// 无脚裤袜路径：按给定 h 把输出脚摆到高跟姿态，返回实际施加的位移（noHeel 滑块取反用）。
fn poseHeight(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    nif: *SkyrimNIF,
    all_shapes: []const SkyrimNIF.ShapeInfo,
    out_feet: *const bundle.LoadedSegment,
    heel_diff: []const [3]f64,
    height: f64,
) !?Result {
    if (heel_diff.len == 0) return null;

    const foot_name = out_feet.shape;
    const foot_info = findFootShape(all_shapes, foot_name) orelse return null;
    const pos = try nif.positions(allocator, &foot_info);
    defer allocator.free(pos);
    if (pos.len == 0 or heel_diff.len != pos.len) return null;

    const ankle_weight = try ankleWeights(allocator, pos);
    defer allocator.free(ankle_weight);

    const new_pos = try arena.alloc([3]f64, pos.len);
    const pose_delta = try arena.alloc([3]f64, pos.len);
    var max_pose: f64 = 0;
    for (pos, ankle_weight, 0..) |p, weight, i| {
        pose_delta[i] = vec.mul3(heel_diff[i], weight * height);
        new_pos[i] = vec.add3(p, pose_delta[i]);
        max_pose = @max(max_pose, vec.len3(pose_delta[i]));
    }

    try nif.set_positions(&foot_info, new_pos);
    log.info("footPose", "no-foot hosiery foot {s}: pose h={d:.2}, {d} verts, max {d:.3}", .{
        foot_name, height, pos.len, max_pose,
    });
    return .{
        .conformed = new_pos,
        .pose_delta = pose_delta,
        .shoe_align = .identity,
    };
}

fn findFootShape(shapes: []const SkyrimNIF.ShapeInfo, name: []const u8) ?SkyrimNIF.ShapeInfo {
    for (shapes) |shape| {
        if (shape.name) |shape_name| {
            if (std.mem.eql(u8, shape_name, name)) return shape;
        }
    }
    return null;
}

/// 在 HEEL_STEPS 个候选高度（及可选官方高跟修正滑块）里选到参考脚平均距离最小的组合。
fn chooseHeelPose(
    allocator: std.mem.Allocator,
    pos: []const [3]f64,
    e_feet: []const [3]f64,
    e_feet_tris: []const [3]u32,
    heel_basis: ?HeelBasis,
) !?HeelPose {
    const basis = heel_basis orelse return null;
    if (basis.primary.len != pos.len) return null;
    const adj_diff: ?[]const [3]f64 = if (basis.adjust) |ad| (if (ad.len == pos.len) ad else null) else null;

    var best = HeelPose{ .height = 1.0, .adjust = 0.0, .mean_dist = std.math.inf(f64) };
    const e_feet_f32 = try bvh.toF32Slice(allocator, e_feet);
    defer allocator.free(e_feet_f32);
    var tree = try bvh.build(allocator, e_feet_f32, e_feet_tris);
    defer tree.deinit(allocator);
    const view = tree.view();

    var step: usize = 0;
    while (step < HEEL_STEPS) : (step += 1) {
        const height = heelHeight(step);
        const d0 = evalHeelCandidate(view, e_feet_f32, e_feet_tris, pos, basis.primary, null, height, 0.0);
        if (d0 < best.mean_dist) best = .{ .height = height, .adjust = 0.0, .mean_dist = d0 };

        if (adj_diff) |ad| {
            if (height >= HEEL_ADJUST_MIN_H) {
                for (HEEL_ADJUST_CANDIDATES) |k| {
                    const dk = evalHeelCandidate(view, e_feet_f32, e_feet_tris, pos, basis.primary, ad, height, k);
                    if (dk < best.mean_dist) best = .{ .height = height, .adjust = k, .mean_dist = dk };
                }
            }
        }
    }

    // 额外评估“不 pose”（h=0, adjust=0）：平脚作者脚应当选它。
    const zero_dist = evalHeelCandidate(view, e_feet_f32, e_feet_tris, pos, basis.primary, null, 0.0, 0.0);
    if (zero_dist < best.mean_dist) best = .{ .height = 0.0, .adjust = 0.0, .mean_dist = zero_dist };
    return best;
}

fn evalHeelCandidate(
    view: bvh.Tree,
    e_feet_f32: []const [3]f32,
    e_feet_tris: []const [3]u32,
    pos: []const [3]f64,
    diff: []const [3]f64,
    adj_diff: ?[]const [3]f64,
    height: f64,
    adjust: f64,
) f64 {
    if (pos.len == 0) return 0;
    var sum_dist: f64 = 0;
    for (pos, diff, 0..) |p, d, i| {
        var cand = [3]f64{ p[0] + height * d[0], p[1] + height * d[1], p[2] + height * d[2] };
        if (adj_diff) |ad| {
            cand[0] += adjust * ad[i][0];
            cand[1] += adjust * ad[i][1];
            cand[2] += adjust * ad[i][2];
        }
        sum_dist += view.closestPoint(e_feet_f32, e_feet_tris, cand).dist;
    }
    return sum_dist / @as(f64, @floatFromInt(pos.len));
}

// ------------------------------------------------------------------ 左右独立 2D-XY 鞋体对齐

/// 按左右脚各自独立求解 `src_feet → dst_feet` 的有界 2D-XY 相似变换（yaw + tx + ty + scale∈[1,1.08]，Δz=0）。
pub fn fitShoeAlignment(
    allocator: std.mem.Allocator,
    src_feet: []const [3]f64,
    dst_feet: []const [3]f64,
) !ShoeAlign {
    return .{
        .left = try fitSideAlignment(allocator, src_feet, dst_feet, true),
        .right = try fitSideAlignment(allocator, src_feet, dst_feet, false),
    };
}

fn collectLowerSide(allocator: std.mem.Allocator, pts: []const [3]f64, is_left: bool) ![][3]f64 {
    var z_min = std.math.inf(f64);
    var z_max = -std.math.inf(f64);
    var count: usize = 0;
    for (pts) |p| {
        if ((p[0] >= 0) != is_left) continue;
        z_min = @min(z_min, p[2]);
        z_max = @max(z_max, p[2]);
        count += 1;
    }
    if (count < ALIGN_MIN_SIDE_VERTS) return try allocator.alloc([3]f64, 0);

    // 排除顶部脚踝环（易受源/目标脚踝裁剪高度差干扰），保留足跟与前掌主体。
    const z_cut = z_max - (z_max - z_min) * ALIGN_ANKLE_CUT_RATIO;
    var out: std.ArrayList([3]f64) = .empty;
    errdefer out.deinit(allocator);
    for (pts) |p| {
        if ((p[0] >= 0) == is_left and p[2] <= z_cut) try out.append(allocator, p);
    }
    if (out.items.len < ALIGN_MIN_SIDE_VERTS) {
        out.clearRetainingCapacity();
        for (pts) |p| {
            if ((p[0] >= 0) == is_left) try out.append(allocator, p);
        }
    }
    return out.toOwnedSlice(allocator);
}

const ProcrustesAccum = struct {
    dot_c: f64 = 0,
    dot_s: f64 = 0,
    denom: f64 = 0,

    fn add(self: *ProcrustesAccum, a: [3]f64, b: [3]f64, ma: [2]f64, mb: [2]f64) void {
        const ax = a[0] - ma[0];
        const ay = a[1] - ma[1];
        const bx = b[0] - mb[0];
        const by = b[1] - mb[1];
        self.dot_c += ax * bx + ay * by;
        self.dot_s += ay * bx - ax * by;
        self.denom += ax * ax + ay * ay;
    }
};

fn solveProcrustesXY(
    pivot: [2]f64,
    src: []const [3]f64,
    dst: []const [3]f64,
    fwd: anytype,
    rev: anytype,
) SideTransform {
    const inv_n = 1.0 / @as(f64, @floatFromInt(src.len + dst.len));
    var ma = [2]f64{ 0, 0 };
    var mb = [2]f64{ 0, 0 };
    for (src, 0..) |a, i| {
        const b = dst[fwd.idxAt(i, 0)];
        ma[0] += a[0];
        ma[1] += a[1];
        mb[0] += b[0];
        mb[1] += b[1];
    }
    for (dst, 0..) |b, j| {
        const a = src[rev.idxAt(j, 0)];
        ma[0] += a[0];
        ma[1] += a[1];
        mb[0] += b[0];
        mb[1] += b[1];
    }
    ma = .{ ma[0] * inv_n, ma[1] * inv_n };
    mb = .{ mb[0] * inv_n, mb[1] * inv_n };

    var acc = ProcrustesAccum{};
    for (src, 0..) |a, i| acc.add(a, dst[fwd.idxAt(i, 0)], ma, mb);
    for (dst, 0..) |b, j| acc.add(src[rev.idxAt(j, 0)], b, ma, mb);

    const yaw = std.math.clamp(std.math.atan2(acc.dot_s, acc.dot_c), -ALIGN_MAX_YAW_RAD, ALIGN_MAX_YAW_RAD);
    const raw_scale = if (acc.denom > 1e-9) std.math.hypot(acc.dot_c, acc.dot_s) / acc.denom else 1.0;
    const scale = std.math.clamp(raw_scale, 1.0, ALIGN_MAX_SCALE);

    const c = @cos(yaw) * scale;
    const s = @sin(yaw) * scale;
    const dpx = ma[0] - pivot[0];
    const dpy = ma[1] - pivot[1];
    var tx = mb[0] - (pivot[0] + c * dpx + s * dpy);
    var ty = mb[1] - (pivot[1] - s * dpx + c * dpy);
    const tlen = std.math.hypot(tx, ty);
    if (tlen > ALIGN_MAX_TRANS) {
        const k = ALIGN_MAX_TRANS / tlen;
        tx *= k;
        ty *= k;
    }

    return .{ .pivot = pivot, .yaw_rad = yaw, .scale = scale, .tx = tx, .ty = ty };
}

fn fitSideAlignment(
    allocator: std.mem.Allocator,
    src_feet: []const [3]f64,
    dst_feet: []const [3]f64,
    is_left: bool,
) !SideTransform {
    const src = try collectLowerSide(allocator, src_feet, is_left);
    defer allocator.free(src);
    const dst = try collectLowerSide(allocator, dst_feet, is_left);
    defer allocator.free(dst);
    if (src.len < ALIGN_MIN_SIDE_VERTS or dst.len < ALIGN_MIN_SIDE_VERTS) return .identity;

    var px: f64 = 0;
    var py: f64 = 0;
    for (src) |p| {
        px += p[0];
        py += p[1];
    }
    const pivot = [2]f64{
        px / @as(f64, @floatFromInt(src.len)),
        py / @as(f64, @floatFromInt(src.len)),
    };

    var dst_index = try knn.Index.init(allocator, dst);
    defer dst_index.deinit();

    const cur = try allocator.dupe([3]f64, src);
    defer allocator.free(cur);

    var cur_xf = SideTransform{ .pivot = pivot };
    var best_xf = cur_xf;
    var best_err = std.math.inf(f64);

    // 单遍 ICP：每轮只做一次双向最近邻评估，严格单调收敛、零重复建树。
    for (0..ALIGN_ICP_ITERS + 1) |iter| {
        var fwd = try dst_index.search(allocator, cur, 1);
        defer fwd.deinit();
        var cur_index = try knn.Index.init(allocator, cur);
        defer cur_index.deinit();
        var rev = try cur_index.search(allocator, dst, 1);
        defer rev.deinit();

        const chamfer = 0.5 * (fwd.meanFirstColumn() + rev.meanFirstColumn());
        if (chamfer + 1e-5 < best_err) {
            best_err = chamfer;
            best_xf = cur_xf;
        } else if (iter > 0) {
            break;
        }
        if (iter == ALIGN_ICP_ITERS) break;

        cur_xf = solveProcrustesXY(pivot, src, dst, &fwd, &rev);
        for (src, cur) |p, *dst_p| dst_p.* = cur_xf.apply(p);
    }

    return best_xf;
}

/// 脚踝权重：整只脚（含脚背）为 1，到脚踝环处 smoothstep 衰减到 0。
fn ankleWeights(allocator: std.mem.Allocator, pos: []const [3]f64) ![]f64 {
    const z_min = vec.minZ(pos);
    var z_max = pos[0][2];
    for (pos[1..]) |p| z_max = @max(z_max, p[2]);
    const span = z_max - z_min;

    var anchors: std.ArrayList([3]f64) = .empty;
    defer anchors.deinit(allocator);
    const ankle_z = z_max - span * ANKLE_TOP_RATIO;
    for (pos) |p| {
        if (p[2] >= ankle_z) try anchors.append(allocator, p);
    }
    if (anchors.items.len == 0) {
        for (pos) |p| try anchors.append(allocator, p);
    }

    var anchor_index = try knn.Index.init(allocator, anchors.items);
    defer anchor_index.deinit();
    var nearest = try anchor_index.search(allocator, pos, 1);
    defer nearest.deinit();

    const band = span * ANKLE_FALLOFF_RATIO;
    const weights = try allocator.alloc(f64, pos.len);
    errdefer allocator.free(weights);
    for (0..pos.len) |i| {
        const t = if (band > 1e-9) std.math.clamp(nearest.distAt(i, 0) / band, 0.0, 1.0) else 1.0;
        weights[i] = t * t * (3.0 - 2.0 * t);
    }
    return weights;
}

/// 在已打开的 `nif` 中按顶点与三角形重算并设置单个形状的平滑法线；形状不存在时返回 false。
pub fn recalcShapeNormalsInto(
    allocator: std.mem.Allocator,
    nif: *nifly.File,
    shape_name: []const u8,
    points: []const [3]f64,
    tris: []const [3]u32,
) !bool {
    const shape = nif.shapeByName(shape_name) orelse return false;
    const normals = try geometry.smoothNormals(allocator, points, tris);
    defer allocator.free(normals);

    const normals32 = try allocator.alloc(nifly.Vec3, normals.len);
    defer allocator.free(normals32);
    for (normals, 0..) |n, i| normals32[i] = .{ @floatCast(n[0]), @floatCast(n[1]), @floatCast(n[2]) };
    shape.setNormals(normals32);
    return true;
}

/// 在已打开的 `nif` 中重算并设置输出脚法线。调用方负责 `nif` 的打开与保存。
pub fn recalcPosedNormalsInto(
    allocator: std.mem.Allocator,
    nif: *nifly.File,
    out_feet: *const bundle.LoadedSegment,
    posed_pos: []const [3]f64,
) !void {
    if (!try recalcShapeNormalsInto(allocator, nif, out_feet.shape, posed_pos, out_feet.tris)) {
        log.warn("footPose", "foot shape {s} not found for normal recalc", .{out_feet.shape});
    }
}

fn sliderDisplacement(arena: std.mem.Allocator, feet: *const bundle.LoadedSegment, slider_name: []const u8) ?[]const [3]f64 {
    const slider = bundle.sliderByName(feet.sliders, slider_name) orelse return null;
    const data = slider.data orelse return null;
    const entry = feet.osd_doc.find(data) orelse return null;
    return feet.osd_doc.dense(entry, arena) catch return null;
}

/// 按路线 `HeelSpec` 加载参考脚的官方高跟位移基准；缺少主滑块时返回 null。
pub fn loadHeelBasis(
    arena: std.mem.Allocator,
    feet: *const bundle.LoadedSegment,
    spec: ?route.HeelSpec,
) ?HeelBasis {
    const s = spec orelse return null;
    const primary = sliderDisplacement(arena, feet, s.primary) orelse return null;
    const adjust = if (s.adjust) |name| sliderDisplacement(arena, feet, name) else null;
    return .{ .primary = primary, .adjust = adjust };
}

test "foot.fitShoeAlignment: 恢复偏航+平移且严格单向缩放(绝不缩小)" {
    const alloc = std.testing.allocator;
    var src: [128][3]f64 = undefined;
    var idx: usize = 0;
    for ([_]f64{ 1.0, -1.0 }) |side| {
        for (0..4) |ix| {
            for (0..4) |iy| {
                for (0..4) |iz| {
                    src[idx] = .{
                        side * (12.0 + @as(f64, @floatFromInt(ix)) * 1.5),
                        -8.0 + @as(f64, @floatFromInt(iy)) * 3.5,
                        -6.0 + @as(f64, @floatFromInt(iz)) * 3.0,
                    };
                    idx += 1;
                }
            }
        }
    }

    const id = try fitShoeAlignment(alloc, &src, &src);
    try std.testing.expect(id.isIdentity());

    const left_gt = SideTransform{
        .pivot = .{ 14.25, -2.75 },
        .yaw_rad = 5.0 * std.math.pi / 180.0,
        .scale = 1.04,
        .tx = 0.7,
        .ty = -0.3,
    };
    const right_gt = SideTransform{
        .pivot = .{ -14.25, -2.75 },
        .yaw_rad = -4.0 * std.math.pi / 180.0,
        .scale = 0.90,
        .tx = -0.5,
        .ty = 0.2,
    };
    var dst: [128][3]f64 = undefined;
    for (src, &dst) |p, *q| {
        q.* = if (p[0] >= 0) left_gt.apply(p) else right_gt.apply(p);
    }

    const fit = try fitShoeAlignment(alloc, &src, &dst);
    try std.testing.expectApproxEqAbs(left_gt.yaw_rad, fit.left.yaw_rad, 0.01);
    try std.testing.expectApproxEqAbs(left_gt.scale, fit.left.scale, 0.01);
    try std.testing.expectApproxEqAbs(left_gt.tx, fit.left.tx, 0.05);
    try std.testing.expectApproxEqAbs(left_gt.ty, fit.left.ty, 0.05);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), fit.right.scale, 1e-9);
    try std.testing.expectApproxEqAbs(right_gt.yaw_rad, fit.right.yaw_rad, 0.02);
    try std.testing.expectEqual(@as(f64, 0.0), fit.left.delta(src[0])[2]);
    try std.testing.expectEqual(@as(f64, 0.0), fit.right.delta(src[64])[2]);
}
