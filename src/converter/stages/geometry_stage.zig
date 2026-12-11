const std = @import("std");
const text = @import("foundation").text;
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
    heel_slider: ?[]const u8,
};

/// Owns field/surface teardown; slices borrow the conversion arena and reference views.
pub const Result = struct {
    embedded: types.EmbeddedBody,
    probe: hosiery.Probe,
    scope: slider_mod.Scope,
    sliders: []const osp.Slider,
    fitted: fitting.Result,
    foot_result: ?foot.Result,
    clearance: shoe.FootClearance,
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
    const heel_diff = foot.heelDisplacement(arena, feet_segment, ctx.heel_slider);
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

    var field_obj = try field.Field.initFromEmbedded(arena, ctx.field_reference, embedded);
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
        .foot_region_z = probe.foot_z,
        .metas = structural_res.metas,
        .renames = structural_res.renames,
        .min_gap = opts.min_gap,
        .float_threshold = opts.float_threshold,
    });

    const noheel = probe.flat != null;
    const foot_result = try foot.process(
        arena,
        allocator,
        nif,
        structural_res.all_shapes,
        ctx.output_feet,
        embedded,
        probe.heel_diff,
        graft_has_feet,
        if (probe.flat) |f| f.height else null,
    );

    const clearance = if (foot_result) |result| try shoe.processFootClearanceLayers(arena, allocator, .{
        .nif = nif,
        .records = records,
        .drop_names = structural_res.drop_names,
        .body_names = structural_res.body_names,
        .metas = structural_res.metas,
        .renames = structural_res.renames,
        .conformed = fitted.conformed,
        .foot = result.conformed,
        .foot_tris = if (ctx.output_feet) |out_feet| out_feet.tris else &.{},
        .correction = result.correction,
    }, noheel, ctx.output_feet) else shoe.FootClearance{};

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
        .clearance = clearance,
        .equipment_shapes = equipment_shapes.items,
        .records = records,
        .surfaces = surfaces,
        .field_obj = field_obj,
    };
}
