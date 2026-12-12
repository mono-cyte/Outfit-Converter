//! 滑块/OSD 行生成：从已贴合几何采样位移并按需执行逐滑块 clipping-fix，绝不修改基础 NIF。
//!
//! 装备行以 reference（指定参考）为位移基准；foot 段在脚区改采样 pose 脚表面。
//! 仅 output 有的滑块采样可见 output 身体的线性位移场。
//! 启用 `fix_clipping > 0` 时，逐滑块修正增量直接合并进对应 OSD morph 行。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const sync = foundation.sync;
const vec = foundation.vec;
const bundle = @import("../bundle.zig");
const classify = @import("classify.zig");
const field = @import("field.zig");
const geometry = @import("geometry.zig");
const mesh_ops = @import("mesh_ops.zig");
const clipping = @import("clipping_pipeline.zig");
const osd = @import("../formats/osd.zig");
const osp = @import("../formats/osp.zig");
const types = @import("../types.zig");

/// OSP 中的一行数据：`data` 是 OSD 条目名，`target` 是目标形状名；
/// `ext` 为 null 表示数据内联在本工程 OSD，否则是部件 OSD 的相对文件名。
pub const Row = struct {
    data: []const u8,
    target: []const u8,
    ext: ?[]const u8,
};

/// 生成装备行需要读的两套 Bundle。`use_out` 是被 graft 的输出段下标（其自带行外链部件 OSD）。
pub const Scope = struct {
    reference: []const bundle.LoadedSegment,
    output: []const bundle.LoadedSegment,
    use_out: []const usize,
};

/// 脚区采样面：pose 后的脚几何 + 该脚段自己的 OSD（与 graft Feet 的形变同源）。
pub const Foot = struct {
    surface: *const geometry.Surface,
    segment: *const bundle.LoadedSegment,
    foot_z: f64,
};

/// 装备形状的贴合后几何与采样基准。
pub const Geometry = struct {
    names: []const []const u8,
    conformed: []const types.NamePoints,
    anti: *const geometry.Surface,
    visible: *const geometry.Surface,
    classes: []const classify.ShapeClass,
    foot: ?Foot = null,
    band: f64 = 4.0,
    float_threshold: f64 = geometry.DEFAULT_FLOAT_THRESHOLD,
    fix_clipping: f64 = 0,
    shape_tris: []const types.ShapeTris = &.{},
    masks: []const types.NameMask = &.{},
    foot_region_z: ?f64 = null,
    /// 可选：组级共享的变形体缓存、预建开放边界与并发工作线程数。
    deformed_cache: ?*clipping.DeformedBodyCache = null,
    pre_ref_ob: ?*const mesh_ops.OpenBoundary = null,
    pre_vis_ob: ?*const mesh_ops.OpenBoundary = null,
    worker_count: usize = 1,
};

pub const SliderOutput = struct {
    rows_for: []const []const Row,
    local_rows: usize,
};

fn sameSegments(a: []const bundle.LoadedSegment, b: []const bundle.LoadedSegment) bool {
    if (a.len != b.len) return false;
    for (a, b) |sa, sb| {
        if (sa.verts.ptr != sb.verts.ptr or sa.verts.len != sb.verts.len) return false;
        if (sa.tris.ptr != sb.tris.ptr or sa.tris.len != sb.tris.len) return false;
        if (sa.osd_doc.entries.ptr != sb.osd_doc.entries.ptr or sa.osd_doc.entries.len != sb.osd_doc.entries.len) return false;
    }
    return true;
}

/// 滑块全集：reference 段 ∪ 被选中的 output 段。名称首次出现即锁定，属性取自最先定义它的段。
pub fn collectSliders(arena: std.mem.Allocator, scope: Scope) ![]osp.Slider {
    var sliders: std.ArrayList(osp.Slider) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (scope.reference) |segment| {
        for (segment.sliders) |slider| {
            const gop = try seen.getOrPut(arena, slider.name);
            if (!gop.found_existing) try sliders.append(arena, slider);
        }
    }
    for (scope.use_out) |index| {
        for (scope.output[index].sliders) |slider| {
            const gop = try seen.getOrPut(arena, slider.name);
            if (!gop.found_existing) try sliders.append(arena, slider);
        }
    }
    return sliders.items;
}

const ShapeProjection = struct {
    name: []const u8,
    points: []const [3]f64,
    projection: field.Projection,
    foot_projection: ?field.Projection = null,
    visible_projection: ?field.Projection = null,
    class: *const classify.ShapeClass,
    gap: []const f64,
};

const FootField = struct {
    foot: Foot,
    field: []const [3]f64,
};

const PerSliderResult = struct {
    pool: ?std.heap.ArenaAllocator = null,
    rows: []const Row = &.{},
    entries: []const osd.OutEntry = &.{},
    summary: clipping.Summary = .{},

    fn deinit(self: *PerSliderResult) void {
        if (self.pool) |*p| p.deinit();
        self.pool = null;
    }
};

fn acquireBody(
    allocator: std.mem.Allocator,
    cache: ?*clipping.DeformedBodyCache,
    kind: clipping.BodyKind,
    slider_name: []const u8,
    base: *const geometry.Surface,
    body_morph: []const [3]f64,
) !clipping.DeformedBodyCache.Handle {
    if (cache) |c| return c.acquire(kind, slider_name, base, body_morph);
    return .{
        .cache = null,
        .entry = null,
        .owned = try clipping.DeformedBody.build(allocator, base, body_morph),
    };
}

/// 生成每个滑块的装备数据行，并把内联数据追加到 `entries`。
/// 支持 `geom.worker_count > 1` 并发计算，完成后按滑块原序确定性归并。
pub fn appendSliderEntries(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    scope: Scope,
    geom: Geometry,
    sliders: []const osp.Slider,
    entries: *std.ArrayList(osd.OutEntry),
) !SliderOutput {
    var projections: std.ArrayList(ShapeProjection) = .empty;
    for (geom.names) |name| {
        const points = types.findPoints(geom.conformed, name) orelse continue;
        const class = classify.find(geom.classes, name) orelse {
            log.warn("slider", "{s}: missing pre-push classification, shape skipped", .{name});
            continue;
        };
        const projection = try geom.anti.project(arena, points);

        const gap = try arena.alloc(f64, points.len);
        for (points, projection.tri, 0..) |p, tri, i| {
            const anchor = geom.anti.verts[geom.anti.tris[tri][0]];
            gap[i] = vec.dot3(vec.sub3(p, anchor), geom.anti.normals[tri]);
        }
        logDistances(name, class.dist0, geom.float_threshold);

        const foot_projection = if (geom.foot) |foot| try foot.surface.project(arena, points) else null;
        const visible_projection = if (geom.visible.tris.len > 0) try geom.visible.project(arena, points) else null;

        try projections.append(arena, .{
            .name = name,
            .points = points,
            .projection = projection,
            .foot_projection = foot_projection,
            .visible_projection = visible_projection,
            .class = class,
            .gap = gap,
        });
    }

    const clip_enabled = std.math.isFinite(geom.fix_clipping) and geom.fix_clipping > 0;
    var clip_arena = std.heap.ArenaAllocator.init(allocator);
    defer clip_arena.deinit();
    const clip_ctx: ?clipping.OutfitClipContext = if (clip_enabled) blk: {
        const ca = clip_arena.allocator();
        const prep_inputs = try ca.alloc(clipping.ShapePrepInput, projections.items.len);
        for (projections.items, prep_inputs) |p, *dst| dst.* = .{ .name = p.name, .points = p.points };
        const distinct_visible = !sameSegments(scope.reference, scope.output) and geom.visible.tris.len > 0;
        break :blk try clipping.OutfitClipContext.init(
            ca,
            geom.fix_clipping,
            distinct_visible,
            geom.anti,
            geom.visible,
            geom.pre_ref_ob,
            geom.pre_vis_ob,
            prep_inputs,
            geom.shape_tris,
            geom.masks,
            geom.foot_region_z,
            geom.band,
        );
    } else null;

    // 预生成外部部件 OSD 文件名（避免在并行循环中重复格式化）。
    const ext_osds = try arena.alloc([]const u8, scope.use_out.len);
    for (scope.use_out, ext_osds) |index, *dst| {
        dst.* = try std.fmt.allocPrint(arena, "{s}.osd", .{scope.output[index].folder});
    }

    const per_slider = try allocator.alloc(PerSliderResult, sliders.len);
    for (per_slider) |*slot| slot.* = .{};
    defer {
        for (per_slider) |*slot| slot.deinit();
        allocator.free(per_slider);
    }

    const WorkerCtx = struct {
        allocator: std.mem.Allocator,
        scope: Scope,
        geom: Geometry,
        projections: []const ShapeProjection,
        sliders: []const osp.Slider,
        ext_osds: []const []const u8,
        clip_ctx: ?*const clipping.OutfitClipContext,
        results: []PerSliderResult,
    };
    const worker_ctx = WorkerCtx{
        .allocator = allocator,
        .scope = scope,
        .geom = geom,
        .projections = projections.items,
        .sliders = sliders,
        .ext_osds = ext_osds,
        .clip_ctx = if (clip_ctx) |*c| c else null,
        .results = per_slider,
    };

    try sync.parallelFor(sliders.len, geom.worker_count, worker_ctx, struct {
        fn run(ctx: WorkerCtx, idx: usize) !void {
            const slider = ctx.sliders[idx];
            // 瞬态分配每滑块一建、迭代结束即真正释放；输出切片单独存于 slot.pool 待归并。
            var tmp = std.heap.ArenaAllocator.init(ctx.allocator);
            defer tmp.deinit();
            const transient = tmp.allocator();

            var out_pool = std.heap.ArenaAllocator.init(ctx.allocator);
            errdefer out_pool.deinit();
            const out_alloc = out_pool.allocator();

            var rows: std.ArrayList(Row) = .empty;
            var local_entries: std.ArrayList(osd.OutEntry) = .empty;
            var summary = clipping.Summary{};

            for (ctx.scope.use_out, ctx.ext_osds) |seg_idx, ext_osd| {
                const segment = &ctx.scope.output[seg_idx];
                const own = segment.findSlider(slider.name) orelse continue;
                const data = own.data orelse continue;
                try rows.append(out_alloc, .{
                    .data = data,
                    .target = segment.shape,
                    .ext = ext_osd,
                });
            }

            if (clipping.isGeometrySlider(slider)) {
                try appendSliderRows(
                    out_alloc,
                    transient,
                    ctx.allocator,
                    ctx.scope,
                    ctx.geom,
                    ctx.projections,
                    slider,
                    ctx.clip_ctx,
                    &local_entries,
                    &rows,
                    &summary,
                );
            } else if (ctx.clip_ctx != null) {
                summary.record(clipping.classify(slider, false, false));
            }

            ctx.results[idx] = .{
                .pool = out_pool,
                .rows = rows.items,
                .entries = local_entries.items,
                .summary = summary,
            };
        }
    }.run);

    // 按原始滑块顺序确定性归并 entries / rows_for / summary（确保多线程输出逐字节一致）。
    var rows_for: std.ArrayList([]const Row) = .empty;
    try rows_for.ensureTotalCapacity(arena, sliders.len);
    var local_rows: usize = 0;
    var total_summary = clipping.Summary{};

    for (per_slider) |*slot| {
        defer slot.deinit();
        total_summary.merge(slot.summary);

        // 先把内联 OSD 条目拷进主 arena，同时记录 name 指针（供本地 row 复用）。
        const out_rows = try arena.alloc(Row, slot.rows.len);
        var entry_cursor: usize = 0;
        for (slot.rows, out_rows) |row, *dst| {
            if (row.ext == null) {
                local_rows += 1;
                const e = slot.entries[entry_cursor];
                entry_cursor += 1;
                const name_copy = try arena.dupe(u8, e.name);
                try entries.append(arena, .{
                    .name = name_copy,
                    .idx = try arena.dupe(u32, e.idx),
                    .diff = try arena.dupe([3]f32, e.diff),
                });
                dst.* = .{ .data = name_copy, .target = row.target, .ext = null };
            } else {
                dst.* = row;
            }
        }
        rows_for.appendAssumeCapacity(out_rows);
    }

    if (clip_ctx) |c| total_summary.logLine(c.strength);
    return .{ .rows_for = rows_for.items, .local_rows = local_rows };
}

fn appendSliderRows(
    out_alloc: std.mem.Allocator,
    transient: std.mem.Allocator,
    backing: std.mem.Allocator,
    scope: Scope,
    geom: Geometry,
    projections: []const ShapeProjection,
    slider: osp.Slider,
    clip_ctx: ?*const clipping.OutfitClipContext,
    entries: *std.ArrayList(osd.OutEntry),
    rows: *std.ArrayList(Row),
    summary: *clipping.Summary,
) !void {
    const D_ref = try denseField(transient, scope.reference, slider.name);
    if (field.maxAbs3(D_ref) == 0) {
        try appendVisibleFallbackRows(out_alloc, transient, backing, scope, geom, projections, slider, clip_ctx, entries, rows, summary);
        return;
    }

    var ref_handle: ?clipping.DeformedBodyCache.Handle = null;
    defer if (ref_handle) |*h| h.release();
    var vis_handle: ?clipping.DeformedBodyCache.Handle = null;
    defer if (vis_handle) |*h| h.release();
    var D_out: ?[][3]f64 = null;
    var ownership: ?clipping.Ownership = null;

    if (clip_ctx) |ctx| {
        const out_has_morph = if (ctx.distinct_visible) blk: {
            const d_out = try denseField(transient, scope.output, slider.name);
            if (field.maxAbs3(d_out) > 0) {
                D_out = d_out;
                break :blk true;
            }
            break :blk false;
        } else false;

        const cls = clipping.classify(slider, true, out_has_morph);
        summary.record(cls);
        if (cls == .eligible) {
            ownership = cls.eligible;
            ref_handle = try acquireBody(backing, geom.deformed_cache, .ref, slider.name, geom.anti, D_ref);
            if (ownership.? == .intersection) {
                if (D_out) |d_out| {
                    vis_handle = try acquireBody(backing, geom.deformed_cache, .vis, slider.name, geom.visible, d_out);
                }
            }
        }
    }

    const foot = try buildFootField(transient, geom.foot, slider.name);

    for (projections, 0..) |shape, shape_idx| {
        const diff = try field.interp(transient, D_ref, geom.anti.tris, shape.projection.tri, shape.projection.bary);
        geometry.followSurfaceNormals(geom.anti, diff, shape.gap, shape.class.dist0, shape.projection.tri, D_ref);
        try geometry.applyHanging(transient, diff, D_ref, &shape.class.hanging, &shape.class.nearest);
        try blendFootField(transient, foot, shape, geom.band, diff);

        const final_diff = if (clip_ctx != null and ref_handle != null) blk: {
            const outcome = try clip_ctx.?.applyToShape(
                transient,
                shape_idx,
                ownership.?,
                shape.points,
                diff,
                ref_handle.?.body(),
                D_ref,
                if (vis_handle) |*vh| vh.body() else null,
                D_out,
            );
            summary.recordStats(outcome.primary_stats, outcome.visible_stats);
            break :blk outcome.morph;
        } else diff;

        try emitRows(out_alloc, transient, shape.name, slider.name, final_diff, entries, rows);
    }
}

/// 仅 output 有定义的滑块：按装备到可见身体的静息投影插值位移；启用 `fix_clipping > 0` 时以 output 为碰撞面修正。
fn appendVisibleFallbackRows(
    out_alloc: std.mem.Allocator,
    transient: std.mem.Allocator,
    backing: std.mem.Allocator,
    scope: Scope,
    geom: Geometry,
    projections: []const ShapeProjection,
    slider: osp.Slider,
    clip_ctx: ?*const clipping.OutfitClipContext,
    entries: *std.ArrayList(osd.OutEntry),
    rows: *std.ArrayList(Row),
    summary: *clipping.Summary,
) !void {
    const D = try denseField(transient, scope.output, slider.name);
    if (field.maxAbs3(D) == 0 or geom.visible.tris.len == 0) {
        if (clip_ctx != null) summary.record(clipping.classify(slider, false, false));
        return;
    }

    var vis_handle: ?clipping.DeformedBodyCache.Handle = null;
    defer if (vis_handle) |*h| h.release();
    if (clip_ctx != null) {
        const cls = clipping.classify(slider, false, true);
        summary.record(cls);
        if (cls == .eligible) {
            vis_handle = try acquireBody(backing, geom.deformed_cache, .vis, slider.name, geom.visible, D);
        }
    }

    const foot = try buildFootField(transient, geom.foot, slider.name);

    for (projections, 0..) |shape, shape_idx| {
        const projection = shape.visible_projection orelse continue;
        const diff = try field.interp(transient, D, geom.visible.tris, projection.tri, projection.bary);
        try blendFootField(transient, foot, shape, geom.band, diff);
        const final_diff = if (clip_ctx != null and vis_handle != null) blk: {
            const outcome = try clip_ctx.?.applyToShape(
                transient,
                shape_idx,
                .output_only,
                shape.points,
                diff,
                vis_handle.?.body(),
                D,
                null,
                null,
            );
            summary.recordStats(outcome.primary_stats, outcome.visible_stats);
            break :blk outcome.morph;
        } else diff;
        try emitRows(out_alloc, transient, shape.name, slider.name, final_diff, entries, rows);
    }
}

fn buildFootField(transient: std.mem.Allocator, foot_opt: ?Foot, slider_name: []const u8) !?FootField {
    const f = foot_opt orelse return null;
    const df = try transient.alloc([3]f64, f.segment.verts.len);
    fillSegmentDisplacement(f.segment, slider_name, df);
    return if (field.maxAbs3(df) > 0) .{ .foot = f, .field = df } else null;
}

/// 脚区混入 pose 脚场：z≤foot_z 全用脚场，z≥foot_z+band 全用参考场。
fn blendFootField(
    transient: std.mem.Allocator,
    foot: ?FootField,
    shape: ShapeProjection,
    band: f64,
    diff: [][3]f64,
) !void {
    const ff = foot orelse return;
    const fproj = shape.foot_projection orelse return;
    const foot_diff = try field.interp(transient, ff.field, ff.foot.surface.tris, fproj.tri, fproj.bary);
    for (diff, foot_diff, shape.points) |*d, fd, p| {
        const w = 1.0 - geometry.footPreserveWeight(p[2], ff.foot.foot_z, band);
        if (w <= 0) continue;
        d.* = vec.add3(vec.mul3(d.*, 1.0 - w), vec.mul3(fd, w));
    }
}

fn denseField(allocator: std.mem.Allocator, segments: []const bundle.LoadedSegment, slider_name: []const u8) ![][3]f64 {
    var total: usize = 0;
    for (segments) |segment| total += segment.verts.len;
    const D = try allocator.alloc([3]f64, total);
    var offset: usize = 0;
    for (segments) |segment| {
        fillSegmentDisplacement(&segment, slider_name, D[offset .. offset + segment.verts.len]);
        offset += segment.verts.len;
    }
    return D;
}

const SparseMorph = struct {
    allocator: std.mem.Allocator,
    indices: []u32,
    values: [][3]f32,

    fn deinit(self: *@This()) void {
        self.allocator.free(self.indices);
        self.allocator.free(self.values);
    }
};

/// 稠密位移稀疏编码：过滤低于 `point_threshold` 的噪声项；整行最大幅度 <= `row_threshold` 返回空；
/// 强制检查 OSD 的 u16 顶点下标与条目数上限。
fn sparsify(
    allocator: std.mem.Allocator,
    dense: []const [3]f64,
    point_threshold: f64,
    row_threshold: f64,
) !SparseMorph {
    if (!std.math.isFinite(point_threshold) or point_threshold < 0 or !std.math.isFinite(row_threshold) or row_threshold < 0) {
        return error.InvalidThreshold;
    }
    var count: usize = 0;
    var max_abs: f64 = 0;
    for (dense) |v| {
        if (!vec.finite3(v)) return error.NonFiniteMorph;
        const mag = @max(@abs(v[0]), @max(@abs(v[1]), @abs(v[2])));
        max_abs = @max(max_abs, mag);
        if (mag > point_threshold) count += 1;
    }
    if (count == 0 or max_abs <= row_threshold) {
        return .{
            .allocator = allocator,
            .indices = try allocator.alloc(u32, 0),
            .values = try allocator.alloc([3]f32, 0),
        };
    }
    if (count > std.math.maxInt(u16)) return error.TooManyVertices;

    const indices = try allocator.alloc(u32, count);
    errdefer allocator.free(indices);
    const values = try allocator.alloc([3]f32, count);
    errdefer allocator.free(values);
    var out_index: usize = 0;
    for (dense, 0..) |v, i| {
        const mag = @max(@abs(v[0]), @max(@abs(v[1]), @abs(v[2])));
        if (mag <= point_threshold) continue;
        if (i > std.math.maxInt(u16)) return error.IndexOutOfBounds;
        const f = [3]f32{ @floatCast(v[0]), @floatCast(v[1]), @floatCast(v[2]) };
        if (!std.math.isFinite(f[0]) or !std.math.isFinite(f[1]) or !std.math.isFinite(f[2])) return error.NonFiniteMorph;
        indices[out_index] = @intCast(i);
        values[out_index] = f;
        out_index += 1;
    }
    return .{ .allocator = allocator, .indices = indices, .values = values };
}

fn emitRows(
    out_alloc: std.mem.Allocator,
    transient: std.mem.Allocator,
    shape_name: []const u8,
    slider_name: []const u8,
    diff: []const [3]f64,
    entries: *std.ArrayList(osd.OutEntry),
    rows: *std.ArrayList(Row),
) !void {
    var sparse = try sparsify(transient, diff, 1e-5, 1e-3);
    defer sparse.deinit();
    if (sparse.indices.len == 0) return;
    const data_name = try std.fmt.allocPrint(out_alloc, "{s}{s}", .{ shape_name, slider_name });
    try entries.append(out_alloc, .{
        .name = data_name,
        .idx = try out_alloc.dupe(u32, sparse.indices),
        .diff = try out_alloc.dupe([3]f32, sparse.values),
    });
    try rows.append(out_alloc, .{ .data = data_name, .target = shape_name, .ext = null });
}

// ------------------------------------------------------------------ noHeel

pub const NoHeelInput = struct {
    points: []const [3]f64,
    disp: []const [3]f64,
    rest: []const types.NamePoints = &.{},
    flat_foot_verts: []const [3]f64 = &.{},
    flat_foot_tris: []const [3]u32 = &.{},
    min_gap: f64 = 0.0,
    foot_z: f64,
    band: f64,
    names: []const []const u8,
    conformed: []const types.NamePoints,
    shape_tris: []const types.ShapeTris,
    foot_shape: ?[]const u8,
    foot_delta: ?[]const [3]f64,
    entries: *std.ArrayList(osd.OutEntry),
};

pub const NoHeelOutput = struct {
    slider: osp.Slider,
    rows: []const Row,
};

/// 生成 noHeel 滑块：静息高跟，滑块 100 回到平脚。
pub fn appendNoHeel(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    in: NoHeelInput,
) !?NoHeelOutput {
    if (in.points.len == 0 or in.disp.len != in.points.len) return null;

    var tmp = std.heap.ArenaAllocator.init(allocator);
    defer tmp.deinit();
    const transient = tmp.allocator();

    var flat_surface: ?geometry.Surface = null;
    if (in.flat_foot_verts.len > 0 and in.flat_foot_tris.len > 0) {
        flat_surface = try geometry.buildSurface(transient, &.{.{
            .verts = in.flat_foot_verts,
            .tris = in.flat_foot_tris,
        }});
    }
    defer if (flat_surface) |*surface| surface.deinit();

    var rows: std.ArrayList(Row) = .empty;
    for (in.names) |name| {
        const points = types.findPoints(in.conformed, name) orelse continue;
        const raw = try field.idw(transient, in.points, in.disp, points, geometry.KNN_K);
        if (types.findShapeTris(in.shape_tris, name)) |tris| {
            try mesh_ops.smoothDisplacement(transient, raw, tris, 8);
        }
        for (raw, points) |*d, p| {
            d.* = vec.mul3(d.*, 1.0 - geometry.footPreserveWeight(p[2], in.foot_z, in.band));
        }
        const rest_points = types.findPoints(in.rest, name) orelse points;
        try mesh_ops.weldSeams(transient, rest_points, raw, null);
        if (flat_surface) |*surface| {
            try pushOutDeformed(transient, surface, points, raw, in.min_gap, rest_points);
            if (types.findShapeTris(in.shape_tris, name)) |tris| {
                try mesh_ops.smoothDisplacement(transient, raw, tris, 2);
            }
            try mesh_ops.weldSeams(transient, rest_points, raw, null);
            try pushOutDeformed(transient, surface, points, raw, in.min_gap, rest_points);
        }
        try emitRows(arena, transient, name, "noHeel", raw, in.entries, &rows);
    }

    if (in.foot_shape) |shape| {
        if (in.foot_delta) |delta| {
            const neg = try transient.alloc([3]f64, delta.len);
            for (delta, neg) |d, *n| n.* = vec.mul3(d, -1.0);
            try emitRows(arena, transient, shape, "noHeel", neg, in.entries, &rows);
        }
    }

    if (rows.items.len == 0) return null;

    const attrs = try arena.alloc(osp.Attr, 4);
    attrs[0] = .{ .key = "name", .value = "noHeel" };
    attrs[1] = .{ .key = "invert", .value = "false" };
    attrs[2] = .{ .key = "small", .value = "0" };
    attrs[3] = .{ .key = "big", .value = "0" };
    return .{
        .slider = .{ .name = "noHeel", .attrs = attrs, .data = null },
        .rows = try arena.dupe(Row, rows.items),
    };
}

fn pushOutDeformed(
    allocator: std.mem.Allocator,
    surface: *const geometry.Surface,
    base: []const [3]f64,
    raw: [][3]f64,
    min_gap: f64,
    rest_points: []const [3]f64,
) !void {
    const deformed = try vec.addVecs(allocator, base, raw);
    const push = try geometry.pushOut(allocator, surface, deformed, min_gap, null);
    for (raw, push) |*d, delta| d.* = vec.add3(d.*, delta);
    try mesh_ops.weldSeams(allocator, rest_points, raw, null);
}

fn fillSegmentDisplacement(segment: *const bundle.LoadedSegment, slider_name: []const u8, chunk: [][3]f64) void {
    const own = segment.findSlider(slider_name);
    const data_name = if (own) |slider| slider.data else null;
    if (data_name) |dn| {
        if (segment.osd_doc.find(dn)) |entry| {
            segment.osd_doc.denseInto(entry, chunk);
            return;
        }
    }
    @memset(chunk, .{ 0, 0, 0 });
}

fn logDistances(name: []const u8, distances: []const f64, float_threshold: f64) void {
    var minimum = std.math.inf(f64);
    var maximum: f64 = 0;
    var attached: usize = 0;
    var floating: usize = 0;
    for (distances) |d| {
        minimum = @min(minimum, d);
        maximum = @max(maximum, d);
        if (d < geometry.DEFAULT_ATTACH_BAND) {
            attached += 1;
        } else if (d > float_threshold) {
            floating += 1;
        }
    }
    log.debug("field", "{s}: dist min {d:.3} / mean {d:.3} / max {d:.3} | attach(<{d:.1}) {d} | float(>{d:.1}) {d} | {d} verts", .{
        name, minimum, vec.meanF64(distances), maximum, geometry.DEFAULT_ATTACH_BAND, attached, float_threshold, floating, distances.len,
    });
}

// ------------------------------------------------------------------ Tests

test "slider: 几何滑块识别、接缝焊接与稀疏编码边界" {
    const plain = osp.Slider{ .name = "Plain", .attrs = &.{}, .data = null };
    try std.testing.expect(clipping.isGeometrySlider(plain));
    var uv_attrs = [_]osp.Attr{.{ .key = "uv", .value = "true" }};
    try std.testing.expect(!clipping.isGeometrySlider(.{ .name = "UV", .attrs = &uv_attrs, .data = null }));
    var zap_attrs = [_]osp.Attr{.{ .key = "zap", .value = "TRUE" }};
    try std.testing.expect(!clipping.isGeometrySlider(.{ .name = "Zap", .attrs = &zap_attrs, .data = null }));
    try std.testing.expectEqual(@as(f64, 3), field.maxAbs3(&.{ .{ -1, 2, -3 }, .{ 0.5, 0, 0 } }));

    const rest = [_][3]f64{ .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 5, 0, 0 } };
    var disp = [_][3]f64{ .{ 0, 0, 0 }, .{ 1, 2, 3 }, .{ 4, 5, 6 } };
    try mesh_ops.weldSeams(std.testing.allocator, &rest, &disp, null);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), disp[0][0], 1e-9);
    try std.testing.expectApproxEqAbs(disp[0][2], disp[1][2], 1e-12);
    try std.testing.expectApproxEqAbs(@as(f64, 4), disp[2][0], 1e-12);

    // 稀疏编码阈值、u16 上限与非有限拒绝
    const allocator = std.testing.allocator;
    const dense = [_][3]f64{ .{ 0, 0, 0 }, .{ 0.00002, 0, 0 }, .{ 0, 0.002, 0 } };
    var sparse = try sparsify(allocator, &dense, 1e-5, 1e-3);
    defer sparse.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 1, 2 }, sparse.indices);
    try std.testing.expectEqual([3]f32{ 0, 0.002, 0 }, sparse.values[1]);

    const sub_row = try allocator.alloc([3]f64, 65_536);
    defer allocator.free(sub_row);
    @memset(sub_row, .{ 0.0005, 0, 0 });
    var empty = try sparsify(allocator, sub_row, 1e-5, 1e-3);
    defer empty.deinit();
    try std.testing.expectEqual(@as(usize, 0), empty.indices.len);

    @memset(sub_row, .{ 1, 0, 0 });
    try std.testing.expectError(error.TooManyVertices, sparsify(allocator, sub_row, 0, 0));
    try std.testing.expectError(error.InvalidThreshold, sparsify(allocator, &.{.{ 0, 0, 0 }}, std.math.nan(f64), 1e-3));
    try std.testing.expectError(error.NonFiniteMorph, sparsify(allocator, &.{.{ std.math.inf(f64), 0, 0 }}, 1e-5, 1e-3));
    try std.testing.expectError(error.NonFiniteMorph, sparsify(allocator, &.{.{ std.math.floatMax(f64), 0, 0 }}, 1e-5, 1e-3));
}

test "appendSliderEntries: fix_clipping=0 旁路，正值逐滑块合并修正且保留 mask=0 与单行不重复" {
    const allocator = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ref_verts = [_][3]f64{
        .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ 4, 4, 0 }, .{ -2, 4, 0 }, .{ 1, 1, 0 },
    };
    const ref_tris = [_][3]u32{
        .{ 0, 1, 4 }, .{ 1, 2, 4 }, .{ 2, 3, 4 }, .{ 3, 0, 4 },
    };
    const out_verts = ref_verts;
    const out_tris = ref_tris;

    var ref_osd_entries = [_]osd.Entry{
        .{ .name = @constCast("RefInter"), .idx = @constCast(&[_]u16{4}), .delta = @constCast(&[_][3]f32{.{ 0, 0, 0.6 }}) },
    };
    var out_osd_entries = [_]osd.Entry{
        .{ .name = @constCast("OutInter"), .idx = @constCast(&[_]u16{4}), .delta = @constCast(&[_][3]f32{.{ 0, 0, 1.5 }}) },
        .{ .name = @constCast("OutOnlyData"), .idx = @constCast(&[_]u16{4}), .delta = @constCast(&[_][3]f32{.{ 0, 0, 0.7 }}) },
    };

    var attrs_inter = [_]osp.Attr{ .{ .key = "name", .value = "Inter" }, .{ .key = "invert", .value = "false" }, .{ .key = "small", .value = "0" }, .{ .key = "big", .value = "0" } };
    var attrs_out = [_]osp.Attr{ .{ .key = "name", .value = "OutOnly" }, .{ .key = "invert", .value = "false" }, .{ .key = "small", .value = "0" }, .{ .key = "big", .value = "0" } };

    const ref_sliders = [_]osp.Slider{.{ .name = "Inter", .attrs = &attrs_inter, .data = "RefInter" }};
    const out_sliders = [_]osp.Slider{
        .{ .name = "Inter", .attrs = &attrs_inter, .data = "OutInter" },
        .{ .name = "OutOnly", .attrs = &attrs_out, .data = "OutOnlyData" },
    };

    const ref_seg = [_]bundle.LoadedSegment{.{
        .key = "body",
        .role = .body,
        .partition = 32,
        .nif = "ref.nif",
        .folder = "RefBody",
        .shape = "RefBody",
        .verts = @constCast(&ref_verts),
        .tris = @constCast(&ref_tris),
        .osd_doc = .{ .allocator = arena, .entries = &ref_osd_entries, .nverts = ref_verts.len },
        .sliders = &ref_sliders,
    }};
    const out_seg = [_]bundle.LoadedSegment{.{
        .key = "body",
        .role = .body,
        .partition = 32,
        .nif = "out.nif",
        .folder = "OutBody",
        .shape = "OutBody",
        .verts = @constCast(&out_verts),
        .tris = @constCast(&out_tris),
        .osd_doc = .{ .allocator = arena, .entries = &out_osd_entries, .nverts = out_verts.len },
        .sliders = &out_sliders,
    }};

    var anti = try geometry.buildSurface(arena, &.{.{ .verts = &ref_verts, .tris = &ref_tris }});
    defer anti.deinit();
    var visible = try geometry.buildSurface(arena, &.{.{ .verts = &out_verts, .tris = &out_tris }});
    defer visible.deinit();

    var g_verts = [_][3]f64{ .{ -1.5, -1.5, 0.2 }, .{ 3.5, -1.5, 0.2 }, .{ 0.5, 3.5, 0.2 } };
    const g_tris = [_][3]u32{.{ 0, 1, 2 }};
    const g_class = try classify.build(arena, "Top", &g_verts, &g_tris, &anti, 4.0);
    const conformed = [_]types.NamePoints{.{ .name = "Top", .points = &g_verts }};
    const classes = [_]classify.ShapeClass{g_class};
    const names = [_][]const u8{"Top"};
    const shape_tris = [_]types.ShapeTris{.{ .name = "Top", .tris = &g_tris }};
    const mask_weights = [_]f64{ 0.0, 1.0, 1.0 };
    const masks = [_]types.NameMask{.{ .name = "Top", .weights = &mask_weights }};

    const scope = Scope{ .reference = &ref_seg, .output = &out_seg, .use_out = &.{0} };
    const sliders = try collectSliders(arena, scope);

    var entries_off: std.ArrayList(osd.OutEntry) = .empty;
    const out_off = try appendSliderEntries(arena, allocator, scope, .{
        .names = &names,
        .conformed = &conformed,
        .anti = &anti,
        .visible = &visible,
        .classes = &classes,
        .shape_tris = &shape_tris,
        .masks = &masks,
        .fix_clipping = 0,
    }, sliders, &entries_off);

    var entries_on: std.ArrayList(osd.OutEntry) = .empty;
    const out_on = try appendSliderEntries(arena, allocator, scope, .{
        .names = &names,
        .conformed = &conformed,
        .anti = &anti,
        .visible = &visible,
        .classes = &classes,
        .shape_tris = &shape_tris,
        .masks = &masks,
        .fix_clipping = 50,
    }, sliders, &entries_on);

    try std.testing.expectEqual(sliders.len, out_off.rows_for.len);
    try std.testing.expectEqual(sliders.len, out_on.rows_for.len);
    try std.testing.expectEqual(@as(usize, 2), out_on.local_rows);

    const lookupZ = struct {
        fn get(list: []const osd.OutEntry, entry_name: []const u8, vert_idx: u32) f32 {
            for (list) |e| {
                if (!std.mem.eql(u8, e.name, entry_name)) continue;
                for (e.idx, e.diff) |idx, dv| {
                    if (idx == vert_idx) return dv[2];
                }
            }
            return 0;
        }
    }.get;

    try std.testing.expectApproxEqAbs(lookupZ(entries_off.items, "TopInter", 0), lookupZ(entries_on.items, "TopInter", 0), 1e-6);
    try std.testing.expectApproxEqAbs(lookupZ(entries_off.items, "TopOutOnly", 0), lookupZ(entries_on.items, "TopOutOnly", 0), 1e-6);
    try std.testing.expect(lookupZ(entries_on.items, "TopInter", 1) > lookupZ(entries_off.items, "TopInter", 1) + 0.1);
    try std.testing.expect(lookupZ(entries_on.items, "TopOutOnly", 1) > lookupZ(entries_off.items, "TopOutOnly", 1) + 0.1);

    // 多线程并发 + 共享缓存结果与单线程逐项精确一致
    var cache = clipping.DeformedBodyCache.init(allocator, clipping.DeformedBodyCache.DEFAULT_MAX_BYTES);
    defer cache.deinit();
    var entries_par: std.ArrayList(osd.OutEntry) = .empty;
    const out_par = try appendSliderEntries(arena, allocator, scope, .{
        .names = &names,
        .conformed = &conformed,
        .anti = &anti,
        .visible = &visible,
        .classes = &classes,
        .shape_tris = &shape_tris,
        .masks = &masks,
        .fix_clipping = 50,
        .deformed_cache = &cache,
        .worker_count = 4,
    }, sliders, &entries_par);
    try std.testing.expectEqual(out_on.local_rows, out_par.local_rows);
    try std.testing.expectEqual(entries_on.items.len, entries_par.items.len);
    for (entries_on.items, entries_par.items) |a_e, b_e| {
        try std.testing.expectEqualStrings(a_e.name, b_e.name);
        try std.testing.expectEqualSlices(u32, a_e.idx, b_e.idx);
        try std.testing.expectEqualSlices([3]f32, a_e.diff, b_e.diff);
    }
}
