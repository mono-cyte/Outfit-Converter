const std = @import("std");
const foundation = @import("foundation");
const text = foundation.text;
const vec = foundation.vec;
const nifcore = @import("nifcore");
const bundle = @import("../bundle.zig");
const field = @import("../algos/field.zig");
const fitting = @import("../algos/fitting.zig");
const geometry = @import("../algos/geometry.zig");
const foot = @import("../detectors/foot.zig");
const hosiery = @import("../detectors/hosiery.zig");
const shoe = @import("../detectors/shoe.zig");
const osp = @import("../formats/osp.zig");
const request = @import("../request.zig");
const route = @import("../route.zig");
const slider_mod = @import("../algos/slider.zig");
const structural = @import("structural.zig");
const types = @import("../types.zig");

const bodytri = nifcore.bodytri;

/// Borrowed reference views; converter storage must outlive the result.
pub const Context = struct {
    reference: []const bundle.LoadedSegment,
    output: []const bundle.LoadedSegment,
    anti_surface: *const geometry.Surface,
    visible_surface: *const geometry.Surface,
    field_reference: *const field.Reference,
    reference_feet: *const bundle.LoadedSegment,
    output_feet: ?*const bundle.LoadedSegment,
    heel: ?route.HeelSpec = null,
};

/// Owns field/surface teardown; slices borrow the conversion arena and reference views.
pub const Result = struct {
    embedded: types.EmbeddedBody,
    probe: hosiery.Probe,
    scope: slider_mod.Scope,
    sliders: []const osp.Slider,
    fitted: fitting.Result,
    foot_result: ?foot.Result,
    foot_region_z: f64,
    clearance: shoe.Result,
    equipment_shapes: []const []const u8,
    records: []const types.Record,
    surfaces: fitting.Surfaces,
    field_obj: field.Field,

    pub fn deinit(self: *Result) void {
        self.field_obj.deinit();
        self.surfaces.deinit();
    }
};

pub fn run(
    ctx: Context,
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    opts: request.GeometryPolicy,
    structural_res: *structural.Result,
) !Result {
    // 借用 structural_res.nif：所有权仍归 structural.Result，本阶段不得 deinit。
    const nif = &structural_res.nif;
    const embedded = structural_res.embedded;
    const records = structural_res.records;

    const feet_segment = ctx.reference_feet;
    var graft_has_feet = false;
    for (structural_res.use_out) |idx| {
        if (ctx.output[idx].role == .feet) {
            graft_has_feet = true;
            break;
        }
    }
    const heel_basis = foot.loadHeelBasis(arena, feet_segment, ctx.heel);
    const heel_diff: ?[]const [3]f64 = if (heel_basis) |hb| hb.primary else null;
    const probe = try hosiery.probe(
        arena,
        allocator,
        structural_res.metas,
        structural_res.drop_names,
        structural_res.renames,
        records,
        embedded,
        feet_segment,
        heel_diff,
    );

    // 脚部只读摆姿前置：先确定输出脚最终位姿与左右独立 2D-XY 鞋体对齐变换，再构建位移场与贴合鞋面。
    const noheel = probe.flat != null;
    const foot_result = try foot.process(arena, allocator, .{
        .nif = nif,
        .all_shapes = structural_res.all_shapes,
        .out_feet = ctx.output_feet,
        .embedded = embedded,
        .heel = heel_basis,
        .graft_has_feet = graft_has_feet,
        .height_override = if (probe.flat) |f| f.height else null,
    });
    const shoe_align: ?types.ShoeAlign = if (!noheel and embedded.E_feet.len > 0) blk: {
        if (foot_result) |r| {
            if (!r.shoe_align.isIdentity()) break :blk r.shoe_align;
        }
        break :blk null;
    } else null;

    // 脚/小腿交界高度锚定到实际输出脚顶（而非源脚顶），消除源/输出脚踝高度差导致的碰撞盲区。
    const foot_region_z: f64 = if (!noheel) blk: {
        if (foot_result) |r| {
            if (r.conformed.len > 0) break :blk vec.maxZ(r.conformed);
        }
        break :blk probe.foot_z;
    } else probe.foot_z;

    var field_obj = try field.Field.initFromEmbedded(arena, ctx.field_reference, embedded, shoe_align);
    errdefer field_obj.deinit();

    var surfaces = try fitting.Surfaces.build(arena, ctx.anti_surface, ctx.visible_surface, embedded);
    errdefer surfaces.deinit();

    const scope = slider_mod.Scope{
        .reference = ctx.reference,
        .output = ctx.output,
        .use_out = structural_res.use_out,
    };
    const sliders = try slider_mod.collectSliders(arena, scope);

    const fitted = try fitting.fit(arena, allocator, .{
        .nif = nif,
        .records = records,
        .drop_names = structural_res.drop_names,
        .field_obj = &field_obj,
        .surfaces = &surfaces,
        .foot_region_z = foot_region_z,
        .shoe_align = shoe_align,
        .metas = structural_res.metas,
        .renames = structural_res.renames,
        .min_gap = opts.min_gap,
        .float_threshold = opts.float_threshold,
    });

    const clearance = if (foot_result) |result| try shoe.processFootClearance(arena, allocator, .{
        .nif = nif,
        .records = records,
        .drop_names = structural_res.drop_names,
        .metas = structural_res.metas,
        .renames = structural_res.renames,
        .masks = fitted.masks,
        .conformed = fitted.conformed,
        .foot = result.conformed,
        .foot_tris = if (ctx.output_feet) |out_feet| out_feet.tris else &.{},
        .src_foot = embedded.E_feet,
        .src_foot_tris = embedded.E_feet_tris,
        .min_gap = opts.min_gap,
    }, noheel, ctx.output_feet) else shoe.Result{};

    _ = try bodytri.neutralizeSource(allocator, nif);

    var equipment_shapes: std.ArrayList([]const u8) = .empty;
    for (records) |record| {
        if (!text.containsName(structural_res.drop_names, record.name)) try equipment_shapes.append(arena, record.name);
    }

    return .{
        .embedded = embedded,
        .probe = probe,
        .scope = scope,
        .sliders = sliders,
        .fitted = fitted,
        .foot_result = foot_result,
        .foot_region_z = foot_region_z,
        .clearance = clearance,
        .equipment_shapes = equipment_shapes.items,
        .records = records,
        .surfaces = surfaces,
        .field_obj = field_obj,
    };
}
