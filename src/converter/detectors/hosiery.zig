//! 丝袜类（裤袜/长袜/袜套/紧身裤）的脚部归一化：把「作者按高跟姿态建模、但本身不带脚」的
//! 脚部拉回平脚参考，使裤袜与平脚 UBE 身体对齐。
//!
//! 判定是纯几何拟合：脚部低点是否低于平脚鞋底、在 h∈[0.25,2.0] 上拟合高跟姿态。
//! 它**不判断衣物类别**——「是否无脚高跟裤袜」由调用方在 `E_feet` 为空时无条件尝试；
//! 命中后只用于生成 `noHeel` 滑块，不再直接压平静息网格。
//!
//! 与 `foot.pose` 互补：pose 处理自带脚的高跟靴，本模块处理不带脚的裤袜。
//! 本模块只读输入、返回固定位移，不持有转换器状态。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const text = foundation.text;
const vec = foundation.vec;
const field = @import("../algos/field.zig");
const fitting = @import("../algos/fitting.zig");
const foot = @import("foot.zig");
const knn = @import("nanoflann").KNN(f64, 3);
const osd = @import("../formats/osd.zig");
const osp = @import("../formats/osp.zig");
const bundle = @import("../bundle.zig");
const slider_mod = @import("../algos/slider.zig");
const types = @import("../types.zig");

/// 探测点与参考脚（平脚或高跟）的最大距离：更远的点不属于脚部。
const NEAR_MAX = 4.0;
/// 至少要有这么多脚部探测点才做判定。
const MIN_POINTS = 30;
/// 脚底判定容差：探测点低于参考脚最低点超过该值才算「在鞋底以下」。
const SOLE_TOLERANCE = 0.3;
/// 低于鞋底的探测点占比下限：超过它才说明是按高跟姿态建模。
const BELOW_RATIO = 0.15;
/// 高跟姿态拟合的绝对误差上限。
const FIT_TOLERANCE = 1.2;
/// 相对平脚基线的改进要求（拟合误差必须小于平脚的该比例）。
const FIT_IMPROVEMENT = 0.6;
/// 平底脚探测只取 z 低于该值的点（裤袜/长袍的脚部区域）。
pub const FLAT_PROBE_Z: f64 = 8.0;

pub const Input = struct {
    /// 目标体型 feet 参考 NIF 的顶点/三角形。
    feet_verts: []const [3]f64,
    feet_tris: []const [3]u32,
    /// feet OSD 里的高跟位移；缺失表示无法判定。
    heel_diff: ?[]const [3]f64,
    /// 装备自身已映射到目标空间的脚部点（空表示装备没有源体型脚）。
    e_feet: []const [3]f64,
    /// 装备中带贴图、非 virtual/collision 的非身体形状 z<8 点（探测）。
    low_parts: []const [3]f64,
};

/// 判定结果：把 `points` 拉回平脚参考的固定位移。
pub const Flat = struct {
    points: []const [3]f64,
    disp: [][3]f64,
    height: f64,
};

/// 裤袜探测结果：`foot_z` 已并入裤袜采样点。
pub const Probe = struct {
    foot_z: f64,
    flat: ?Flat = null,
    heel_diff: ?[]const [3]f64 = null,
};

fn evalHeelHeight(
    allocator: std.mem.Allocator,
    feet_verts: []const [3]f64,
    diff: []const [3]f64,
    points: []const [3]f64,
    height: f64,
) !f64 {
    const vfit = try vec.addScaled(allocator, feet_verts, diff, height);
    defer allocator.free(vfit);
    var vfit_index = try knn.Index.init(allocator, vfit);
    defer vfit_index.deinit();
    var near = try vfit_index.search(allocator, points, 1);
    defer near.deinit();
    return near.meanFirstColumn();
}

/// 自动判定无脚高跟裤袜，并返回把它拉到平脚参考的位移（用于 noHeel 滑块）。
/// 源网格自带脚（走 foot.pose）、或拟合不够贴合时返回 null。
/// `arena` 用于返回数据（Flat.points/disp），`allocator` 用于临时分配。
pub fn detect(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: Input) !?Flat {
    if (in.e_feet.len != 0) return null;
    const diff = in.heel_diff orelse return null;
    if (in.low_parts.len == 0) return null;

    var feet_index = try knn.Index.init(allocator, in.feet_verts);
    defer feet_index.deinit();

    const sole = vec.minZ(in.feet_verts);
    var owned_points: ?[][3]f64 = null;
    defer if (owned_points) |p| arena.free(p);
    {
        var near_flat = try feet_index.search(allocator, in.low_parts, 1);
        defer near_flat.deinit();
        const heel_foot = try vec.addVecs(allocator, in.feet_verts, diff);
        defer allocator.free(heel_foot);
        var heel_index = try knn.Index.init(allocator, heel_foot);
        defer heel_index.deinit();
        var near_heel = try heel_index.search(allocator, in.low_parts, 1);
        defer near_heel.deinit();

        var keep: std.ArrayList([3]f64) = .empty;
        errdefer keep.deinit(arena);
        for (in.low_parts, 0..) |p, i| {
            if (@min(near_flat.distAt(i, 0), near_heel.distAt(i, 0)) < NEAR_MAX) try keep.append(arena, p);
        }
        owned_points = try keep.toOwnedSlice(arena);
    }
    const points: []const [3]f64 = owned_points.?;
    if (points.len < MIN_POINTS) return null;

    var below: usize = 0;
    for (points) |p| {
        if (p[2] < sole - SOLE_TOLERANCE) below += 1;
    }
    const is_below = @as(f64, @floatFromInt(below)) / @as(f64, @floatFromInt(points.len)) > BELOW_RATIO;
    if (!is_below) return null;

    var near_flat = try feet_index.search(allocator, points, 1);
    defer near_flat.deinit();
    const d_flat = near_flat.meanFirstColumn();

    var best_d = std.math.inf(f64);
    var best_h: f64 = 0;
    for (0..foot.HEEL_STEPS) |step| {
        const h = foot.heelHeight(step);
        const d = try evalHeelHeight(allocator, in.feet_verts, diff, points, h);
        if (d < best_d) {
            best_d = d;
            best_h = h;
        }
    }

    // 粗步长 0.125 附近做 0.01 细搜索，减少 pose 脚从裤袜里露出来。
    var fine = @max(foot.HEEL_MIN, best_h - 0.06);
    const fine_end = @min(foot.HEEL_MAX, best_h + 0.06);
    while (fine <= fine_end + 1e-9) : (fine += 0.01) {
        const d = try evalHeelHeight(allocator, in.feet_verts, diff, points, fine);
        if (d < best_d) {
            best_d = d;
            best_h = fine;
        }
    }

    // h=0（平脚参考）就是 d_flat；若高跟候选没有明显优于平脚，说明这件并不是按高跟建模，
    // 不生成 noHeel 滑块、直接返回 null。
    if (!(best_d < FIT_TOLERANCE and best_d < FIT_IMPROVEMENT * d_flat)) return null;

    const vfit = try vec.addScaled(allocator, in.feet_verts, diff, best_h);
    defer allocator.free(vfit);
    var proj = try field.project(allocator, points, vfit, in.feet_tris);
    defer proj.deinit();
    const delta = try vec.subVecs(allocator, in.feet_verts, vfit);
    defer allocator.free(delta);
    const disp = try field.interp(arena, delta, in.feet_tris, proj.tri, proj.bary);

    owned_points = null; // 所有权转交给返回的 Flat，defer 不再释放
    return .{
        .points = points,
        .disp = disp,
        .height = @round(best_h * 100.0) / 100.0,
    };
}

/// 执行丝袜探测的完整逻辑。
pub fn probe(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    metas: []const types.Meta,
    drop_names: []const []const u8,
    renames: []const types.Rename,
    records: []const types.Record,
    embedded: types.EmbeddedBody,
    feet: *const bundle.LoadedSegment,
    heel_diff: ?[]const [3]f64,
) !Probe {
    // 脚部区域上界 = 源脚 E_feet 的最高点（脚踝顶）。
    var foot_z: f64 = 0;
    if (embedded.E_feet.len > 0) {
        foot_z = embedded.E_feet[0][2];
        for (embedded.E_feet[1..]) |p| foot_z = @max(foot_z, p[2]);
    }

    var flat: ?Flat = null;
    if (embedded.E_feet.len == 0) {
        const low_parts = try collectProbePoints(arena, metas, drop_names, renames, records);
        flat = try detect(arena, allocator, .{
            .feet_verts = feet.verts,
            .feet_tris = feet.tris,
            .heel_diff = heel_diff,
            .e_feet = embedded.E_feet,
            .low_parts = low_parts,
        });
    }

    if (flat) |f| {
        for (f.points) |p| foot_z = @max(foot_z, p[2]);
        log.info("noheel", "no-foot hosiery detected: h={d:.2}, probe={d} points, foot_z={d:.2}", .{
            f.height, f.points.len, foot_z,
        });
    }
    return .{ .foot_z = foot_z, .flat = flat, .heel_diff = heel_diff };
}

pub const NoHeelRequest = struct {
    flat: Flat,
    foot_z: f64,
    min_gap: f64,
    equipment_shapes: []const []const u8,
    metas: []const types.Meta,
    renames: []const types.Rename,
    records: []const types.Record,
    feet: *const bundle.LoadedSegment,
    conformed: []const types.NamePoints,
    foot_pose: ?foot.Result,
    entries: *std.ArrayList(osd.OutEntry),
    sliders: *std.ArrayList(osp.Slider),
    rows: *std.ArrayList([]const slider_mod.Row),
    output_feet: ?*const bundle.LoadedSegment,
};

/// 追加 noHeel 滑块：静息保持高跟，拉满时把裤袜与脚一起带回平脚。
/// 路线已自带同名滑块时跳过，避免覆盖。
pub fn appendNoHeelRow(arena: std.mem.Allocator, allocator: std.mem.Allocator, in: NoHeelRequest) !void {
    if (bundle.sliderByName(in.sliders.items, "noHeel") != null) return;

    var shape_tris: std.ArrayList(types.ShapeTris) = .empty;
    for (in.equipment_shapes) |name| {
        const meta = types.metaLookupRenamed(in.metas, in.renames, name) orelse continue;
        if (meta.tris.len == 0) continue;
        try shape_tris.append(arena, .{ .name = name, .tris = meta.tris });
    }
    var rest_points: std.ArrayList(types.NamePoints) = .empty;
    for (in.records) |record| {
        try rest_points.append(arena, .{ .name = record.name, .points = record.gpos });
    }
    const out = (try slider_mod.appendNoHeel(arena, allocator, .{
        .points = in.flat.points,
        .disp = in.flat.disp,
        .rest = rest_points.items,
        .flat_foot_verts = in.feet.verts,
        .flat_foot_tris = in.feet.tris,
        .min_gap = in.min_gap,
        .foot_z = in.foot_z,
        .band = fitting.FOOT_REGION_BAND,
        .names = in.equipment_shapes,
        .conformed = in.conformed,
        .shape_tris = shape_tris.items,
        .foot_shape = if (in.output_feet) |out_feet| out_feet.shape else null,
        .foot_delta = if (in.foot_pose) |pose| pose.pose_delta else null,
        .entries = in.entries,
    })) orelse return;
    try in.sliders.append(arena, out.slider);
    try in.rows.append(arena, out.rows);
}

/// 收集用于丝袜判定的探测点。
pub fn collectProbePoints(
    arena: std.mem.Allocator,
    metas: []const types.Meta,
    drop_names: []const []const u8,
    renames: []const types.Rename,
    records: []const types.Record,
) ![]const [3]f64 {
    var points: std.ArrayList([3]f64) = .empty;
    for (records) |record| {
        if (text.containsName(drop_names, record.name)) continue;
        if (types.metaLookupRenamed(metas, renames, record.name)) |m| {
            if (m.is_virtual or m.is_collision) continue;
        }
        for (record.gpos) |p| {
            if (p[2] < FLAT_PROBE_Z) try points.append(arena, p);
        }
    }
    return points.items;
}
