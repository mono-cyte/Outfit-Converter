//! 单件装备的转换流程编排：识别源身体 → graft 输出身体 → 贴合 → 权重/法线/清理 → 滑块/zap 装配 → 写工程。
//!
//! 本文件不含任何体型字面量（3BA / UBE 等只出现在调用方的 Route 里）。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const log = foundation.log;
const sync = foundation.sync;
const knn = @import("nanoflann").KNN(f64, 3);

const bundle = @import("bundle.zig");
const clipping = @import("algos/clipping_pipeline.zig");
const field = @import("algos/field.zig");
const fitting = @import("algos/fitting.zig");
const geometry = @import("algos/geometry.zig");
const mesh_ops = @import("algos/mesh_ops.zig");
const slider_mod = @import("algos/slider.zig");
const weights = @import("algos/weights.zig");
const hosiery = @import("detectors/hosiery.zig");
const osd = @import("formats/osd.zig");
const osp = @import("formats/osp.zig");
const output = @import("output.zig");
const request = @import("request.zig");
const route = @import("route.zig");
const types = @import("types.zig");
const structural = @import("stages/structural.zig");
const geometry_stage = @import("stages/geometry_stage.zig");
const finalize = @import("stages/finalize.zig");
const zap = @import("stages/zap.zig");
const source_zap = @import("stages/source_zap.zig");

/// 最低点 z >= NECK_Z 视为头部件（跳过转换）。
const NECK_Z: f64 = 105.0;

pub const Error = error{
    SourceMissing,
    HeadPiece,
    /// 输出 Bundle 没有 role == .feet 的段。
    MissingFeetRole,
    /// 输出 Bundle 有多个 role == .feet 的段。
    DuplicateFeetRole,
    NoPartShapes,
    NoSourceShapes,
    /// 路线字段不完整（如 osd 缺 nif/osd、matcher 为空）。
    InvalidRoute,
};

const ConvertOptions = request.ConvertOptions;

/// 可复用的转换实例：init 时载入参考/输出两套 Bundle 并构建参考链，之后可反复 convert。
///
/// 所有权：`arena` 承载路线深拷贝、两套 Bundle 与参考链的全部内存，deinit 时一次性回收；
/// `allocator` 是 arena 的 backing，供 convert 的瞬态分配与嵌套 arena 使用。
/// 不可复制 / 必须就地构造：`field_reference` 与各段的 `osd_doc` 持有 `self.arena.allocator()`，
/// 按值返回会让这些 allocator 悬垂。
pub const Converter = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,

    route: route.Route,
    /// 参考侧：贴合、权重与参考滑块的数据来源。
    ref_bundle: bundle.LoadedBundle,
    /// 输出侧：graft / zap / OSP 身体形状的数据来源；与 ref 同源时复用同一份加载结果。
    out_bundle: bundle.LoadedBundle,
    /// 参考 Bundle 中 role == .feet 的下标；没有 feet 段时保持 0（统一身体参考）。
    ref_feet_index: usize,
    /// 参考脚：统一身体参考没有独立 feet 段时，用它给平底判定提供平脚基准。
    heel_reference_feet: ?bundle.LoadedSegment,
    field_reference: field.Reference,
    /// 组内稳定的参考骨骼/权重；只在 init 读取一次参考 NIF。
    weight_reference: weights.RefData,
    /// 与 weight_reference 行序一致的参考顶点位置；同时缓存组级只读 KNN 索引。
    weight_positions: []const []const [3]f64,
    weight_index: ?knn.Index,
    /// 组级只读身体表面与开放边界（避免每件装备重建 BVH / KD-tree / 空间哈希焊接）。
    anti_surface: geometry.Surface,
    visible_surface_owned: ?geometry.Surface,
    ref_open_boundary: mesh_ops.OpenBoundary,
    vis_open_boundary: ?mesh_ops.OpenBoundary,
    /// 跨装备共享的线程安全 `DeformedBody` LRU 缓存（上限 1 GB）。
    deformed_cache: clipping.DeformedBodyCache,
    /// 保护并发转换时对共享 `SliderGroups` XML 的读-改-写。
    group_mu: sync.Mutex,

    /// 就地构造（out-param）。`self` 必须由调用方提供稳定存储，不得按值返回本结构。
    pub fn init(self: *Converter, backing: std.mem.Allocator, io: std.Io, r: route.Route) !void {
        self.allocator = backing;
        self.io = io;
        self.arena = std.heap.ArenaAllocator.init(backing);
        self.ref_feet_index = 0;
        errdefer self.arena.deinit();

        const arena = self.arena.allocator();

        const owned = try bundle.dupeRoute(arena, r);
        try validateRoute(owned);

        const ref_bundle = try bundle.loadBundle(arena, io, owned.reference);

        // 参考骨骼、稠密权重与参考顶点 KNN 索引在同组各件之间完全不变，只在 init 构建一次。
        const weight_nifs = try arena.alloc([]const u8, ref_bundle.segments.len);
        const weight_positions = try arena.alloc([]const [3]f64, ref_bundle.segments.len);
        var weight_pts: std.ArrayList([3]f64) = .empty;
        for (ref_bundle.segments, 0..) |segment, i| {
            weight_nifs[i] = segment.nif;
            weight_positions[i] = segment.verts;
            try weight_pts.appendSlice(arena, segment.verts);
        }
        const weight_reference = try weights.buildRefData(arena, backing, weight_nifs, weight_positions);
        var weight_index: ?knn.Index = if (weight_pts.items.len > 0)
            try knn.Index.init(arena, weight_pts.items)
        else
            null;
        errdefer if (weight_index) |*wi| wi.deinit();

        const meshes = try arena.alloc(field.Mesh, ref_bundle.segments.len);
        for (ref_bundle.segments, meshes) |segment, *mesh| {
            mesh.* = .{ .verts = segment.verts, .tris = segment.tris };
        }
        var field_reference = try field.buildReference(
            arena,
            io,
            owned.reference.correspondence.?,
            meshes,
        );
        errdefer field_reference.deinit();

        // 输出 Bundle：未显式给出时回落 reference；指向同一套数据时复用 ref 的加载结果。
        const out_route = owned.output_bundle orelse owned.reference;
        const same_out = bundle.sameBundle(owned.reference, out_route);
        const out_bundle = if (same_out)
            ref_bundle
        else
            try bundle.loadBundle(arena, io, out_route);

        // 组级只读参考/可见身体表面与开放边界（BVH + 平滑法线仅构建一次）。
        var anti_surface = try buildBundleSurface(arena, ref_bundle.segments, true);
        errdefer anti_surface.deinit();
        var visible_surface_owned: ?geometry.Surface = if (same_out)
            null
        else
            try buildBundleSurface(arena, out_bundle.segments, false);
        errdefer if (visible_surface_owned) |*vs| vs.deinit();

        const ref_open_boundary = try mesh_ops.OpenBoundary.build(arena, anti_surface.verts, anti_surface.tris);
        const vis_open_boundary = if (visible_surface_owned) |*vs|
            try mesh_ops.OpenBoundary.build(arena, vs.verts, vs.tris)
        else
            null;

        const heel_reference_feet = if (owned.reference.heel) |heel_ref| try bundle.loadSegment(arena, io, .{
            .id = "heel_ref",
            .role = .feet,
            .partitions = &.{37},
            .nif = heel_ref.feet_nif,
            .osd = heel_ref.feet_osd,
            .heel_slider = heel_ref.heel_slider,
        }) else null;

        self.route = owned;
        self.ref_bundle = ref_bundle;
        self.out_bundle = out_bundle;
        self.ref_feet_index = bundle.indexOfRole(&ref_bundle, .feet) orelse 0;
        self.heel_reference_feet = heel_reference_feet;
        self.field_reference = field_reference;
        self.weight_reference = weight_reference;
        self.weight_positions = weight_positions;
        self.weight_index = weight_index;
        self.anti_surface = anti_surface;
        self.visible_surface_owned = visible_surface_owned;
        self.ref_open_boundary = ref_open_boundary;
        self.vis_open_boundary = vis_open_boundary;
        self.deformed_cache = clipping.DeformedBodyCache.init(backing, clipping.DeformedBodyCache.DEFAULT_MAX_BYTES);
        self.group_mu = .{};
    }

    pub fn deinit(self: *Converter) void {
        self.deformed_cache.deinit();
        if (self.weight_index) |*wi| wi.deinit();
        if (self.visible_surface_owned) |*vs| vs.deinit();
        self.anti_surface.deinit();
        self.field_reference.deinit();
        self.arena.deinit();
    }

    inline fn visibleSurface(self: *const Converter) *const geometry.Surface {
        if (self.visible_surface_owned) |*vs| return vs;
        return &self.anti_surface;
    }

    /// 把一件源装备贴合到目标体型，并写出 NIF / OSD / OSP / SliderGroups（默认自动使用全部 CPU 核心并行滑块）。
    pub fn convert(self: *Converter, opts: ConvertOptions) !void {
        return self.convertWithWorkers(opts, sync.cpuCount(), true);
    }

    /// 线程安全的单件转换入口：允许多个线程并发对同一 `*Converter` 转换不同装备；
    /// `slider_workers` 控制本装备内部滑块阶段的并发线程数（与外层装备并发互补避免超卖）；
    /// `use_deformed_cache` 在组内仅有单件装备时置 false，避免零命中缓存占用额外内存。
    pub fn convertWithWorkers(self: *Converter, opts: ConvertOptions, slider_workers: usize, use_deformed_cache: bool) !void {
        const allocator = self.allocator;
        const io = self.io;
        var arena_state = std.heap.ArenaAllocator.init(allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        if (opts.input.src_nif.len == 0) return Error.SourceMissing;
        log.info("convert", "start name={s} src={s}", .{ opts.output.identity.outfit_name, opts.input.src_nif });

        // 1. 读取源 NIF 到内存
        const src_buf = try std.Io.Dir.cwd().readFileAlloc(io, opts.input.src_nif, allocator, std.Io.Limit.limited(common.MAX_READ));
        defer allocator.free(src_buf);

        var paths = try output.Paths.plan(allocator, opts.output.identity, opts.output.bs_root);
        defer paths.deinit(allocator);
        try std.Io.Dir.cwd().createDirPath(io, paths.shape_dir);

        // 阶段 1：结构化（源身体识别 + 输出身体嫁接）
        var structural_res = try structural.run(.{ .route = &self.route, .output = &self.out_bundle }, arena, allocator, paths.nif_path, src_buf);
        defer structural_res.deinit(allocator);

        // 头部件判定
        if (try structural_res.nif.lowestPoint(allocator)) |lowest| {
            if (lowest >= NECK_Z) return Error.HeadPiece;
        }

        // 阶段 2：几何（位移场、anti-clip、脚 pose、鞋/袜清障）
        var geom_res = try geometry_stage.run(.{
            .reference = self.ref_bundle.segments,
            .output = self.out_bundle.segments,
            .anti_surface = &self.anti_surface,
            .visible_surface = self.visibleSurface(),
            .field_reference = &self.field_reference,
            .reference_feet = self.referenceFeet(),
            .output_feet = self.outputFeet(),
            .heel_slider = self.heelSliderName(),
        }, arena, allocator, opts.geometry, &structural_res);
        defer geom_res.deinit();

        // 阶段 3：最终化（权重、SMP 安全网、法线、删旧身体）
        const finalized_buf = try finalize.run(.{
            .io = io,
            .weight_reference = &self.weight_reference,
            .weight_positions = self.weight_positions,
            .weight_index = if (self.weight_index) |*wi| wi else null,
            .out_feet = self.outputFeet(),
        }, arena, allocator, paths.nif_path, &structural_res, &geom_res);
        defer allocator.free(finalized_buf);

        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = paths.nif_path, .data = finalized_buf });

        // 阶段 4：装配滑块、穿模修正、noHeel 与 zap，并写工程文件
        const project = try self.assembleProject(arena, opts, &paths, &structural_res, &geom_res, slider_workers, use_deformed_cache);
        try output.writeProject(arena, allocator, io, project, &self.group_mu);
    }

    /// 阶段 4：生成隐藏顶点 (zap)、采样滑块 + fix_clipping、追加 noHeel、迁移源装备 zap。
    fn assembleProject(
        self: *Converter,
        arena: std.mem.Allocator,
        opts: ConvertOptions,
        paths: *const output.Paths,
        structural_res: *const structural.Result,
        geom_res: *const geometry_stage.Result,
        slider_workers: usize,
        use_deformed_cache: bool,
    ) !output.Project {
        const allocator = self.allocator;
        const profile = self.route.output;

        // 1. 计算隐藏顶点 (HideBody zap)
        const hidden = try zap.computeHidden(arena, .{
            .conformed = geom_res.fitted.conformed,
            .body_names = structural_res.body_names,
            .embedded_e = geom_res.embedded.E,
            .embedded_tris = geom_res.embedded.E_tris,
            .use_out = structural_res.use_out,
            .posed_feet = if (geom_res.foot_result) |r| r.conformed else null,
            .metas = structural_res.metas,
            .renames = structural_res.renames,
            .zap_name = profile.zap_name,
            .out_bundle = &self.out_bundle,
            .field_reference = &self.field_reference,
        });

        var entries: std.ArrayList(osd.OutEntry) = .empty;
        try entries.appendSlice(arena, hidden.entries);

        // 2. 采样滑块位移（含逐滑块 fix_clipping）
        var foot_surface: ?geometry.Surface = null;
        defer if (foot_surface) |*s| s.deinit();
        const foot_body: ?slider_mod.Foot = if (geom_res.foot_result) |result| blk: {
            if (self.outputFeet()) |out_feet| {
                const parts = [_]geometry.SurfacePart{.{ .verts = result.conformed, .tris = out_feet.tris }};
                foot_surface = try geometry.buildSurface(arena, &parts);
                break :blk .{ .surface = &foot_surface.?, .segment = out_feet, .foot_z = geom_res.probe.foot_z };
            }
            break :blk null;
        } else null;

        var shape_tris: std.ArrayList(types.ShapeTris) = .empty;
        if (opts.geometry.fix_clipping > 0) {
            for (geom_res.equipment_shapes) |name| {
                if (types.metaLookupRenamed(structural_res.metas, structural_res.renames, name)) |meta| {
                    try shape_tris.append(arena, .{ .name = name, .tris = meta.tris });
                }
            }
        }

        const slider_data = try slider_mod.appendSliderEntries(arena, allocator, geom_res.scope, .{
            .names = geom_res.equipment_shapes,
            .conformed = geom_res.fitted.conformed,
            .anti = geom_res.surfaces.anti,
            .visible = geom_res.surfaces.visible,
            .classes = geom_res.fitted.classes,
            .foot = foot_body,
            .band = fitting.FOOT_REGION_BAND,
            .float_threshold = opts.geometry.float_threshold,
            .fix_clipping = opts.geometry.fix_clipping,
            .shape_tris = shape_tris.items,
            .masks = geom_res.fitted.masks,
            .foot_region_z = geom_res.probe.foot_z,
            .deformed_cache = if (use_deformed_cache) &self.deformed_cache else null,
            .pre_ref_ob = &self.ref_open_boundary,
            .pre_vis_ob = if (self.vis_open_boundary) |*vob| vob else null,
            .worker_count = slider_workers,
        }, geom_res.sliders, &entries);

        // 3. noHeel 滑块
        var all_sliders: std.ArrayList(osp.Slider) = .empty;
        try all_sliders.appendSlice(arena, geom_res.sliders);
        var all_rows: std.ArrayList([]const slider_mod.Row) = .empty;
        try all_rows.appendSlice(arena, slider_data.rows_for);

        if (geom_res.probe.flat) |f| {
            try hosiery.appendNoHeelRow(arena, allocator, .{
                .flat = f,
                .foot_z = geom_res.probe.foot_z,
                .min_gap = opts.geometry.min_gap,
                .equipment_shapes = geom_res.equipment_shapes,
                .metas = structural_res.metas,
                .renames = structural_res.renames,
                .records = geom_res.records,
                .feet = self.referenceFeet(),
                .conformed = geom_res.fitted.conformed,
                .foot_pose = geom_res.foot_result,
                .entries = &entries,
                .sliders = &all_sliders,
                .rows = &all_rows,
                .output_feet = self.outputFeet(),
            });
        }

        // 4. 源装备 zap 传递
        const source_zaps = try source_zap.compute(arena, self.io, .{
            .src_nif = opts.input.src_nif,
            .source_osp = opts.input.source_osp,
            .source_set = opts.input.source_set,
            .equipment_shapes = geom_res.equipment_shapes,
            .records = geom_res.records,
            .renames = structural_res.renames,
            .base_sliders = geom_res.sliders,
            .osd_name = paths.osd_name,
            .zap_name = profile.zap_name,
            .entries = &entries,
            .metas = structural_res.metas,
            .body_names = structural_res.body_names,
            .use_out = structural_res.use_out,
            .out_bundle = &self.out_bundle,
            .field_reference = &self.field_reference,
        });

        return .{
            .paths = paths,
            .identity = opts.output.identity,
            .output = profile,
            .out_segments = self.out_bundle.segments,
            .use_out = structural_res.use_out,
            .equipment_shapes = geom_res.equipment_shapes,
            .shape_count = geom_res.records.len,
            .entries = entries.items,
            .zap_rows = hidden.rows,
            .source_zaps = source_zaps,
            .sliders = all_sliders.items,
            .rows_for = all_rows.items,
            .group = opts.output.group,
            .group_file = opts.output.group_file,
            .report = .{
                .old_body = structural_res.drop_names,
                .hidden = hidden.descriptions,
                .hidden_verts = hidden.vert_count,
                .local_rows = slider_data.local_rows,
                .body_fit = geom_res.field_obj.body_fit_mean,
                .pushed = geom_res.fitted.pushed,
                .flat_height = if (geom_res.probe.flat) |f| f.height else null,
            },
        };
    }

    // ------------------------------------------------------------ 内部辅助

    /// 参考脚：显式 heel 参考脚优先，否则用 reference Bundle 的 feet 段。
    fn referenceFeet(self: *const Converter) *const bundle.LoadedSegment {
        if (self.heel_reference_feet) |*feet| return feet;
        return &self.ref_bundle.segments[self.ref_feet_index];
    }

    fn heelSliderName(self: *const Converter) ?[]const u8 {
        if (self.route.reference.heel) |heel_ref| return heel_ref.heel_slider;
        return self.route.reference.segments[self.ref_feet_index].heel_slider;
    }

    fn outputFeet(self: *const Converter) ?*const bundle.LoadedSegment {
        const index = bundle.indexOfRole(&self.out_bundle, .feet) orelse return null;
        return &self.out_bundle.segments[index];
    }
};

fn buildBundleSurface(
    arena: std.mem.Allocator,
    segments: []const bundle.LoadedSegment,
    with_knn: bool,
) !geometry.Surface {
    const parts = try arena.alloc(geometry.SurfacePart, segments.len);
    for (segments, 0..) |segment, i| {
        parts[i] = .{ .verts = segment.verts, .tris = segment.tris };
    }
    return if (with_knn) geometry.buildSurfaceWithKnn(arena, parts) else geometry.buildSurface(arena, parts);
}

fn validateRoute(r: route.Route) !void {
    try route.validateBundle(r.reference, r.output_bundle);
    const output_bundle = r.output_bundle orelse r.reference;
    var feet_count: usize = 0;
    for (output_bundle.segments) |segment| {
        if (segment.role == .feet) feet_count += 1;
    }
    if (feet_count == 0) return Error.MissingFeetRole;
    if (feet_count > 1) return Error.DuplicateFeetRole;
    if (r.matcher.needle.len == 0 or r.matcher.part_tokens.len == 0) return Error.InvalidRoute;
}

fn testBundle(segments: []const route.Segment, kind: route.BundleKind, correspondence: ?route.Correspondence) route.Bundle {
    return .{
        .id = "ref",
        .kind = kind,
        .segments = segments,
        .correspondence = correspondence,
    };
}

fn testRoute(reference: route.Bundle, output_bundle: ?route.Bundle) route.Route {
    return .{
        .reference = reference,
        .output_bundle = output_bundle,
        .matcher = .{ .needle = "body", .part_tokens = &.{"female"} },
        .source = .{
            .body_part_fallback_tokens = &.{},
            .etc_token = "",
            .feet_partition = 37,
        },
    };
}

test "pipeline.validateRoute: 路线校验拒绝用例" {
    const body_seg = route.Segment{ .id = "body", .role = .body, .partitions = &.{32}, .nif = "body.nif" };
    const feet_seg = route.Segment{ .id = "feet", .role = .feet, .partitions = &.{37}, .nif = "feet.nif" };
    const both_segs = [_]route.Segment{ body_seg, feet_seg };
    const correspondence = route.Correspondence{ .nif = "ref.nif", .osd = "ref.osd" };
    const valid_ref = testBundle(&both_segs, .renderable, correspondence);

    try validateRoute(testRoute(valid_ref, null));
    try std.testing.expectError(error.InvalidRoute, validateRoute(testRoute(testBundle(&.{}, .renderable, correspondence), null)));
    try std.testing.expectError(error.InvalidRoute, validateRoute(testRoute(testBundle(&both_segs, .renderable, null), null)));

    const empty_nif = [_]route.Segment{
        .{ .id = "body", .role = .body, .partitions = &.{32}, .nif = "" },
        feet_seg,
    };
    try std.testing.expectError(error.InvalidRoute, validateRoute(testRoute(testBundle(&empty_nif, .renderable, correspondence), null)));

    const empty_parts = [_]route.Segment{
        .{ .id = "body", .role = .body, .partitions = &.{}, .nif = "body.nif" },
        feet_seg,
    };
    try std.testing.expectError(error.InvalidRoute, validateRoute(testRoute(testBundle(&empty_parts, .renderable, correspondence), null)));

    const dup_shape = [_]route.Segment{
        .{ .id = "body", .role = .body, .partitions = &.{32}, .nif = "body.nif", .shape = "Body" },
        .{ .id = "feet", .role = .feet, .partitions = &.{37}, .nif = "feet.nif", .shape = "Body" },
    };
    try std.testing.expectError(error.BodyShapeNameCollision, validateRoute(testRoute(testBundle(&dup_shape, .renderable, correspondence), null)));

    const out_feet = [_]route.Segment{feet_seg};
    const out_ref_only = testBundle(&out_feet, .reference_only, null);
    try std.testing.expectError(error.OutputBundleNotRenderable, validateRoute(testRoute(valid_ref, out_ref_only)));

    const only_body = [_]route.Segment{body_seg};
    try std.testing.expectError(error.MissingFeetRole, validateRoute(testRoute(testBundle(&only_body, .renderable, correspondence), null)));

    const two_feet = [_]route.Segment{ body_seg, feet_seg, .{ .id = "feet2", .role = .feet, .partitions = &.{38}, .nif = "feet2.nif" } };
    try std.testing.expectError(error.DuplicateFeetRole, validateRoute(testRoute(testBundle(&two_feet, .renderable, correspondence), null)));

    var no_needle = testRoute(valid_ref, null);
    no_needle.matcher = .{ .needle = "", .part_tokens = &.{"female"} };
    try std.testing.expectError(error.InvalidRoute, validateRoute(no_needle));

    var no_tokens = testRoute(valid_ref, null);
    no_tokens.matcher = .{ .needle = "body", .part_tokens = &.{} };
    try std.testing.expectError(error.InvalidRoute, validateRoute(no_tokens));
}
