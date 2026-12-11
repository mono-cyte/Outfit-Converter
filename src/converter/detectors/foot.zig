//! 脚部处理：高跟脚只摆 HiHeelz pose（无脚高跟裤袜的 noHeel 滑块见 `hosiery.zig`）。
//!
//! - `pose`：装备**自带**脚（E_feet，如高跟靴）。把 graft 进来的输出脚按最佳
//!   「平脚→高跟」morph 摆成作者姿态；不把整只脚投影到作者脚。脚踝处衰减回输出身体。
//!   同时返回「作者脚单侧修正」场，供 `shoe.pushFootClearance` 推鞋使用。
//! - `poseHeight`：无脚裤袜按 `hosiery.detect` 拟合出的 h 摆输出脚，静息与裤袜高跟一致；
//!   返回的 `pose_delta` 取反后就是 noHeel 滑块在 Feet 形状上的位移。
//! - `heelDisplacement` 提供 feet OSD 的高跟位移；`pose`、`poseHeight` 与 `hosiery.detect` 共用。
//!
//! 两条路径共用同一组高跟姿态候选（`heelHeight`）：在 h∈[0.25, 2.0] 上取 15 个值，
//! 用「到参考脚的平均距离」挑最贴合的 h。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const bundle = @import("../bundle.zig");
const bvh = @import("../algos/bvh.zig");
const field = @import("../algos/field.zig");
const geometry = @import("../algos/geometry.zig");
const mesh_ops = @import("../algos/mesh_ops.zig");
const types = @import("../types.zig");
const knn = @import("nanoflann").KNN(f64, 3);
const nifly = @import("nifly");
const nifcore = @import("nifcore");
const vec = foundation.vec;
const SkyrimNIF = nifcore.skyrimnif;

/// 高跟姿态拟合的候选 h 范围与步数。两处拟合（平底判定 / 脚 pose）共用。
pub const HEEL_MIN: f64 = 0.25;
pub const HEEL_MAX: f64 = 2.0;
pub const HEEL_STEPS: usize = 15;

/// 第 step 个候选混合系数；step ∈ [0, HEEL_STEPS)。
pub fn heelHeight(step: usize) f64 {
    return HEEL_MIN + @as(f64, @floatFromInt(step)) * ((HEEL_MAX - HEEL_MIN) / @as(f64, @floatFromInt(HEEL_STEPS - 1)));
}

// ------------------------------------------------------------------ 高跟脚 pose

/// 脚踝锚点取输出脚顶部该比例的 z 高度（脚踝环）。
const ANKLE_TOP_RATIO = 0.05;
/// 脚踝衰减的过渡带 = 脚高度 × 该比例。
const ANKLE_FALLOFF_RATIO = 0.30;
/// 单侧修正只把「作者脚以外的顶点」向作者脚表面收：顶点在作者脚内侧时保持输出脚原形。
/// 逐顶点最近点投影会把脚趾缝/足弓的同侧顶点拉到对侧，导致细长三角形和尖刺；
/// 单侧 + 平滑把修正限制在真正突出的部分，保留脚趾细节。
const CORRECTION_INSET: f64 = 0.1;
/// 单侧修正的平滑过渡带（u）：s 从 0 到该值，修正权重 smoothstep 到 1。
const CORRECTION_MASK_BAND: f64 = 0.15;
/// 单侧修正场的拉普拉斯平滑迭代次数；用于抹平投影的逐点锯齿。
const CORRECTION_SMOOTH_ITERS: usize = 32;

pub const PoseInput = struct {
    nif: *SkyrimNIF,
    all_shapes: []const SkyrimNIF.ShapeInfo,
    out_feet: *const bundle.LoadedSegment,
    e_feet: []const [3]f64,
    e_feet_tris: []const [3]u32,
    /// 平脚→高跟位移；为 null 时跳过 pose，直接返回原脚（只作兜底）。
    heel_diff: ?[]const [3]f64,
};

/// 脚部处理结果：脚只做 HiHeelz pose，单侧修正 `correction` 交给鞋面。
pub const Result = struct {
    /// pose 后的全局顶点（arena 持有）。
    conformed: [][3]f64,
    /// 每个脚顶点的单侧修正（已乘脚踝衰减），供鞋侧位移场使用。
    correction: [][3]f64,
    /// 纯高跟 pose 分量（已乘脚踝衰减）；noHeel 滑块取反使用。
    pose_delta: [][3]f64,
};

const HeelPose = struct {
    height: f64,
    mean_dist: f64,
};

/// 把输出脚按最佳 HiHeelz 姿态摆好并写回 `nif`，同时返回单侧修正场供鞋面使用。
/// 没有源脚/三角形/输出脚形状时返回 null。
pub fn pose(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: PoseInput) !?Result {
    if (in.e_feet.len == 0 or in.e_feet_tris.len == 0) return null;

    const foot_name = in.out_feet.shape;
    const foot_info = findFootShape(in.all_shapes, foot_name) orelse return null;
    const pos = try in.nif.positions(allocator, &foot_info);
    defer allocator.free(pos);
    if (pos.len == 0) return null;

    const heel = try chooseHeelPose(allocator, pos, in.e_feet, in.e_feet_tris, in.heel_diff);
    if (heel) |best| {
        log.info("footPose", "foot {s}: heel pose h={d:.2}, mean dist {d:.3}", .{ foot_name, best.height, best.mean_dist });
    }

    var posed: ?[][3]f64 = null;
    defer if (posed) |buffer| allocator.free(buffer);
    if (heel) |best| {
        posed = try vec.addScaled(allocator, pos, in.heel_diff.?, best.height);
    }
    const source_pos = posed orelse pos;

    const correction = try buildCorrection(allocator, source_pos, in.e_feet, in.e_feet_tris, in.out_feet.tris);
    defer allocator.free(correction.disp);
    const ankle_weight = try ankleWeights(allocator, pos);
    defer allocator.free(ankle_weight);

    const new_pos = try arena.alloc([3]f64, pos.len);
    const result_correction = try arena.alloc([3]f64, pos.len);
    const result_pose_delta = try arena.alloc([3]f64, pos.len);
    var max_pose: f64 = 0;
    var max_correction: f64 = 0;
    for (pos, source_pos, correction.disp, ankle_weight, 0..) |p, posed_p, displacement, weight, i| {
        result_pose_delta[i] = .{
            weight * (posed_p[0] - p[0]),
            weight * (posed_p[1] - p[1]),
            weight * (posed_p[2] - p[2]),
        };
        new_pos[i] = .{
            p[0] + result_pose_delta[i][0],
            p[1] + result_pose_delta[i][1],
            p[2] + result_pose_delta[i][2],
        };
        result_correction[i] = .{ weight * displacement[0], weight * displacement[1], weight * displacement[2] };
        max_pose = @max(max_pose, vec.len3(result_pose_delta[i]));
        max_correction = @max(max_correction, vec.len3(result_correction[i]));
    }

    try in.nif.set_positions(&foot_info, new_pos);
    log.info("footPose", "foot {s}: {d} verts, {d} correction verts, pose max {d:.3}, correction max {d:.3}", .{
        foot_name, pos.len, correction.moved, max_pose, max_correction,
    });
    return .{
        .conformed = new_pos,
        .correction = result_correction,
        .pose_delta = result_pose_delta,
    };
}

/// 无脚裤袜路径：按给定 h 把输出脚摆到高跟姿态，不做作者脚修正、不推鞋。
/// 返回的 `pose_delta` 是实际施加的位移；noHeel 滑块取反即可回到平脚。
pub fn poseHeight(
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
    const zero_correction = try arena.alloc([3]f64, pos.len);
    var max_pose: f64 = 0;
    for (pos, ankle_weight, 0..) |p, weight, i| {
        pose_delta[i] = .{
            weight * height * heel_diff[i][0],
            weight * height * heel_diff[i][1],
            weight * height * heel_diff[i][2],
        };
        new_pos[i] = .{ p[0] + pose_delta[i][0], p[1] + pose_delta[i][1], p[2] + pose_delta[i][2] };
        zero_correction[i] = .{ 0, 0, 0 };
        max_pose = @max(max_pose, vec.len3(pose_delta[i]));
    }

    try nif.set_positions(&foot_info, new_pos);
    log.info("footPose", "no-foot hosiery foot {s}: pose h={d:.2}, {d} verts, max {d:.3}", .{
        foot_name, height, pos.len, max_pose,
    });
    return .{
        .conformed = new_pos,
        .correction = zero_correction,
        .pose_delta = pose_delta,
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

/// 在 HEEL_STEPS 个候选高度里选到参考脚平均距离最小的一个。
fn chooseHeelPose(
    allocator: std.mem.Allocator,
    pos: []const [3]f64,
    e_feet: []const [3]f64,
    e_feet_tris: []const [3]u32,
    heel_diff: ?[]const [3]f64,
) !?HeelPose {
    const diff = heel_diff orelse return null;
    if (diff.len != pos.len) return null;

    var best = HeelPose{ .height = 1.0, .mean_dist = std.math.inf(f64) };
    const e_feet_f32 = try bvh.toF32Slice(allocator, e_feet);
    defer allocator.free(e_feet_f32);
    var tree = try bvh.build(allocator, e_feet_f32, e_feet_tris);
    defer tree.deinit(allocator);
    const view = tree.view();

    var step: usize = 0;
    while (step < HEEL_STEPS) : (step += 1) {
        const height = heelHeight(step);
        var sum_dist: f64 = 0;
        for (pos, diff) |p, d| {
            const cand = [3]f64{ p[0] + height * d[0], p[1] + height * d[1], p[2] + height * d[2] };
            sum_dist += view.closestPoint(e_feet_f32, e_feet_tris, cand).dist;
        }
        const mean_dist = if (pos.len == 0) 0 else sum_dist / @as(f64, @floatFromInt(pos.len));
        if (mean_dist < best.mean_dist) {
            best = .{ .height = height, .mean_dist = mean_dist };
        }
    }

    // 额外评估“不 pose”（h=0）：平脚作者脚应当选它。原 15 个候选保持不变，
    // 避免改网格导致真正的高跟 outfit 重选高度、需要全量重基线。
    {
        var sum_dist: f64 = 0;
        for (pos) |p| sum_dist += view.closestPoint(e_feet_f32, e_feet_tris, p).dist;
        const zero_dist = if (pos.len == 0) 0 else sum_dist / @as(f64, @floatFromInt(pos.len));
        if (zero_dist < best.mean_dist) best = .{ .height = 0.0, .mean_dist = zero_dist };
    }
    return best;
}

const Correction = struct {
    disp: [][3]f64,
    /// 实际有非零修正的顶点数（mask > 1e-6）。
    moved: usize,
};

/// 作者脚单侧修正场：只把突出到作者脚外的顶点向表面收，并预留 INSET 间隙。
fn buildCorrection(
    allocator: std.mem.Allocator,
    source_pos: []const [3]f64,
    e_feet: []const [3]f64,
    e_feet_tris: []const [3]u32,
    foot_tris: []const [3]u32,
) !Correction {
    const source_normals = try geometry.smoothNormals(allocator, source_pos, foot_tris);
    defer allocator.free(source_normals);

    var projection = try field.projectAligned(allocator, source_pos, source_normals, e_feet, e_feet_tris);
    defer projection.deinit();
    const target = try field.interp(allocator, e_feet, e_feet_tris, projection.tri, projection.bary);
    defer allocator.free(target);

    const target_normals = try allocator.alloc([3]f64, e_feet_tris.len);
    defer allocator.free(target_normals);
    for (e_feet_tris, 0..) |tri, i| {
        target_normals[i] = field.faceNormal(e_feet[tri[0]], e_feet[tri[1]], e_feet[tri[2]]);
    }

    const disp = try allocator.alloc([3]f64, source_pos.len);
    errdefer allocator.free(disp);
    @memset(disp, .{ 0, 0, 0 });
    var moved: usize = 0;
    for (source_pos, target, projection.tri, 0..) |p, tgt, tri, i| {
        const n = target_normals[tri];
        const s = (p[0] - tgt[0]) * n[0] + (p[1] - tgt[1]) * n[1] + (p[2] - tgt[2]) * n[2];
        if (s <= 0) continue;
        const t = @min(s / CORRECTION_MASK_BAND, 1.0);
        const mask = t * t * (3.0 - 2.0 * t);
        disp[i] = .{
            (tgt[0] - n[0] * CORRECTION_INSET - p[0]) * mask,
            (tgt[1] - n[1] * CORRECTION_INSET - p[1]) * mask,
            (tgt[2] - n[2] * CORRECTION_INSET - p[2]) * mask,
        };
        if (mask > 1e-6) moved += 1;
    }
    try mesh_ops.smoothDisplacement(allocator, disp, foot_tris, CORRECTION_SMOOTH_ITERS);
    return .{ .disp = disp, .moved = moved };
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

/// 执行脚部 Pose 处理的完整逻辑。
pub fn process(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    nif: *SkyrimNIF,
    all_shapes: []const SkyrimNIF.ShapeInfo,
    out_feet: ?*const bundle.LoadedSegment,
    embedded: types.EmbeddedBody,
    heel_diff: ?[]const [3]f64,
    graft_has_feet: bool,
    height_override: ?f64,
) !?Result {
    if (!graft_has_feet) return null;
    const target_feet = out_feet orelse return null;

    if (height_override) |height| {
        const diff = heel_diff orelse return null;
        return poseHeight(arena, allocator, nif, all_shapes, target_feet, diff, height);
    }

    return pose(arena, allocator, .{
        .nif = nif,
        .all_shapes = all_shapes,
        .out_feet = target_feet,
        .e_feet = embedded.E_feet,
        .e_feet_tris = embedded.E_feet_tris,
        .heel_diff = heel_diff,
    });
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

/// 参考脚在该高跟滑块下的位移；没有滑块/OSD 条目时返回 null。
pub fn heelDisplacement(
    arena: std.mem.Allocator,
    feet: *const bundle.LoadedSegment,
    slider_name: ?[]const u8,
) ?[]const [3]f64 {
    const name = slider_name orelse return null;
    const slider = bundle.sliderByName(feet.sliders, name) orelse return null;
    const data = slider.data orelse return null;
    const entry = feet.osd_doc.find(data) orelse return null;
    return feet.osd_doc.dense(entry, arena) catch return null;
}
