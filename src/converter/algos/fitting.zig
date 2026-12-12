//! 装备贴合：位移场、anti-clip 与间隙上限。

const std = @import("std");
const nifcore = @import("nifcore");
const foundation = @import("foundation");
const log = foundation.log;
const vec = foundation.vec;
const text = foundation.text;

const bundle = @import("../bundle.zig");
const classify = @import("classify.zig");
const field = @import("field.zig");
const geometry = @import("geometry.zig");
const mesh_ops = @import("mesh_ops.zig");
const types = @import("../types.zig");

const SkyrimNIF = nifcore.skyrimnif;

/// 脚部区域保持带(mm)：z 低于输出脚踝顶的装备顶点不做 anti-clip 推出，
/// 到脚踝顶之上 FOOT_REGION_BAND 内 smoothstep 过渡。
pub const FOOT_REGION_BAND: f64 = 2.0;

pub const Result = struct {
    /// 装备在 fit 后的全局点集；鞋侧拟合会原地更新，故为可变切片。
    conformed: []types.NamePoints,
    /// 每个装备形状的推挤前分类（arena 持有，按 name 查找）。
    classes: []const classify.ShapeClass,
    /// 每个带有效顶点颜色掩码的装备形状保护权重（arena 持有，供 per-slider clipping-fix 复用）。
    masks: []const types.NameMask = &.{},
    pushed: usize,
};

pub const Params = struct {
    nif: *SkyrimNIF,
    records: []const types.Record,
    drop_names: []const []const u8,
    field_obj: *const field.Field,
    surfaces: *const Surfaces,
    foot_region_z: f64,
    shoe_align: ?types.ShoeAlign = null,
    metas: []const types.Meta,
    renames: []const types.Rename,
    min_gap: f64,
    float_threshold: f64,
};

const FitRecord = struct {
    record: *const types.Record,
    displacement: [][3]f64,
    mask: ?[]f64,
    tris: []const [3]u32,
    adj: ?mesh_ops.EdgeAdjacency = null,
};

const Context = struct {
    allocator: std.mem.Allocator,
    arena: std.mem.Allocator,
    params: Params,
    records: std.ArrayList(FitRecord) = .empty,
    classes: std.ArrayList(classify.ShapeClass) = .empty,
    pushed: usize = 0,

    fn deinit(self: *Context) void {
        for (self.records.items) |p| {
            self.allocator.free(p.displacement);
            if (p.mask) |m| self.allocator.free(m);
            if (p.adj) |*adj| adj.deinit(self.allocator);
        }
        self.records.deinit(self.allocator);
    }
};

/// 身体表面集：`anti` / `visible` 借用自 `Converter` 组级预建表面，每件装备只按需构建 `author`。
pub const Surfaces = struct {
    anti: *const geometry.Surface,
    visible: *const geometry.Surface,
    author: ?geometry.Surface = null,

    pub fn deinit(self: *Surfaces) void {
        if (self.author) |*author| author.deinit();
    }

    pub fn build(
        arena: std.mem.Allocator,
        anti: *const geometry.Surface,
        visible: *const geometry.Surface,
        embedded: types.EmbeddedBody,
    ) !Surfaces {
        var surfaces = Surfaces{
            .anti = anti,
            .visible = visible,
        };
        if (embedded.E.len > 0 and embedded.E_tris.len > 0) {
            const parts = [_]geometry.SurfacePart{.{ .verts = embedded.E, .tris = embedded.E_tris }};
            surfaces.author = try geometry.buildSurface(arena, &parts);
        }
        return surfaces;
    }
};

/// 对每个装备形状：位移场 + anti-clip + 间隙上限，然后写回 NIF，并记录贴合后的点集。
pub fn fit(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    params: Params,
) !Result {
    var ctx = Context{ .allocator = allocator, .arena = arena, .params = params };
    defer ctx.deinit();

    try processField(&ctx);
    try processAntiClip(&ctx);

    var conformed: std.ArrayList(types.NamePoints) = .empty;
    var masks: std.ArrayList(types.NameMask) = .empty;
    for (ctx.records.items) |*p| {
        try conformed.append(arena, .{
            .name = p.record.name,
            .points = try vec.addVecs(arena, p.record.gpos, p.displacement),
        });
        if (!text.containsName(params.drop_names, p.record.name)) {
            if (p.mask) |m| {
                try masks.append(arena, .{
                    .name = p.record.name,
                    .weights = try arena.dupe(f64, m),
                });
            }
        }

        // 非蒙皮形状的位移要先经 to_local_delta 换算到自己的局部空间；蒙皮形状直接用全局位移。
        var local_delta: []const [3]f64 = p.displacement;
        var owned: ?[][3]f64 = null;
        if (!p.record.skinned) {
            owned = try params.nif.to_local_delta(allocator, &p.record.info, p.displacement);
            local_delta = owned.?;
        }
        defer if (owned) |o| allocator.free(o);

        const new_pos = try vec.addVecs(allocator, p.record.pos, local_delta);
        defer allocator.free(new_pos);
        if (new_pos.len > 0) try params.nif.set_positions(&p.record.info, new_pos);
    }

    return .{ .conformed = conformed.items, .classes = ctx.classes.items, .masks = masks.items, .pushed = ctx.pushed };
}

/// 阶段 1：位移场应用、桥接填平去重与架空平滑。
fn processField(ctx: *Context) !void {
    const params = ctx.params;
    const anti = params.surfaces.anti;
    const visible = params.surfaces.visible;
    const author: ?*const geometry.Surface = if (params.surfaces.author) |*s| s else null;

    for (params.records) |*record| {
        const split = try params.field_obj.applySplit(ctx.allocator, record.gpos, geometry.KNN_K);
        defer ctx.allocator.free(split.body);
        defer ctx.allocator.free(split.foot);

        const dropped = text.containsName(params.drop_names, record.name);
        const meta = types.metaLookupRenamed(params.metas, params.renames, record.name);
        const tris: []const [3]u32 = if (meta) |m| m.tris else &.{};
        var adj: ?mesh_ops.EdgeAdjacency = if (!dropped and tris.len > 0)
            try mesh_ops.EdgeAdjacency.build(ctx.allocator, record.gpos.len, tris)
        else
            null;
        errdefer if (adj) |*a| a.deinit(ctx.allocator);

        if (!dropped and tris.len > 0) {
            if (author) |author_surf| {
                const g_s = try geometry.signedOffsets(ctx.allocator, author_surf, record.gpos);
                defer ctx.allocator.free(g_s);
                try geometry.deductBridgeFill(ctx.allocator, split.body, record.gpos, g_s, anti, visible, params.min_gap);
                try geometry.applyAirborneSmoothing(ctx.allocator, split.body, record.gpos, tris, g_s, anti, if (adj) |*a| a else null);
            }
        }

        const displacement = try vec.addVecs(ctx.allocator, split.body, split.foot);
        errdefer ctx.allocator.free(displacement);

        // 脚区（z <= foot_region_z）严格施加 2D-XY 对齐变换，避免鞋跟底块/尖头受 IDW 外推倾斜，
        // 并在脚踝过渡带 [foot_z, foot_z + FOOT_REGION_BAND] 内平滑过渡回小腿位移场。
        if (params.shoe_align) |align_xf| {
            for (record.gpos, displacement) |p, *d| {
                const w_foot = 1.0 - geometry.footPreserveWeight(p[2], params.foot_region_z, FOOT_REGION_BAND);
                if (w_foot <= 0) continue;
                const exact = align_xf.delta(p);
                d.* = vec.add3(vec.mul3(d.*, 1.0 - w_foot), vec.mul3(exact, w_foot));
            }
        }

        var mask: ?[]f64 = try params.nif.alphas(ctx.allocator, &record.info);
        if (mask) |m| {
            var any_active = false;
            for (m) |val| {
                if (val > 0.01) {
                    any_active = true;
                    break;
                }
            }
            if (!any_active) {
                ctx.allocator.free(m);
                mask = null;
            } else if (tris.len > 0) {
                try geometry.spreadMask(ctx.allocator, m, tris, 3);
            }
        }

        try ctx.records.append(ctx.allocator, .{
            .record = record,
            .displacement = displacement,
            .mask = mask,
            .tris = tris,
            .adj = adj,
        });
    }
}

/// 阶段 2：Anti-clip (`pushOut`) 与间隙上限 (`limitGap`)。
fn processAntiClip(ctx: *Context) !void {
    const params = ctx.params;
    const anti = params.surfaces.anti;
    const visible = params.surfaces.visible;
    const author: ?*const geometry.Surface = if (params.surfaces.author) |*s| s else null;

    for (ctx.records.items) |*p| {
        const record = p.record;
        if (text.containsName(params.drop_names, record.name)) continue;

        const pre = try vec.addVecs(ctx.allocator, record.gpos, p.displacement);
        defer ctx.allocator.free(pre);

        if (record.gpos.len > 0 and anti.tris.len > 0) {
            const projection = try anti.project(ctx.arena, pre);
            const cls = try classify.buildWithProjection(ctx.arena, record.name, pre, p.tris, anti, params.float_threshold, &projection);
            try ctx.classes.append(ctx.arena, cls);
            classify.logCounts(cls, record.gpos.len);

            const push = try geometry.pushOutWithProjection(ctx.allocator, anti, pre, params.min_gap, &projection, p.mask);
            defer ctx.allocator.free(push);

            for (push, pre) |*delta, point| {
                delta.* = vec.mul3(delta.*, geometry.footPreserveWeight(point[2], params.foot_region_z, FOOT_REGION_BAND));
            }

            if (p.tris.len > 0) {
                const p_active = try ctx.allocator.alloc(bool, push.len);
                defer ctx.allocator.free(p_active);
                const p_w = try ctx.allocator.alloc(f64, push.len);
                defer ctx.allocator.free(p_w);
                for (push, 0..) |d, i| {
                    const active = d[0] != 0 or d[1] != 0 or d[2] != 0;
                    p_active[i] = active;
                    p_w[i] = if (active) 1.0 else 0.0;
                }
                const adj = p.adj orelse try mesh_ops.EdgeAdjacency.build(ctx.allocator, push.len, p.tris);
                defer if (p.adj == null) adj.deinit(ctx.allocator);
                try mesh_ops.smoothField(ctx.allocator, adj, push, p_active, null, p_w, .{
                    .iters = geometry.PUSH_SMOOTH_ITERS,
                    .data_weight = geometry.PUSH_DATA_WEIGHT,
                });
            }

            for (p.displacement, push) |*d, delta| {
                if (@abs(delta[0]) + @abs(delta[1]) + @abs(delta[2]) > 0) ctx.pushed += 1;
                d.* = vec.add3(d.*, delta);
            }
        }

        if (author) |a| {
            const fitted_pts = try vec.addVecs(ctx.allocator, record.gpos, p.displacement);
            defer ctx.allocator.free(fitted_pts);
            const gap = try geometry.limitGap(ctx.allocator, record.gpos, fitted_pts, p.tris, a, anti, visible, params.min_gap);
            defer ctx.allocator.free(gap);
            var gapped: usize = 0;
            var max_pull: f64 = 0;
            for (gap, fitted_pts, p.displacement) |*delta, point, *d| {
                delta.* = vec.mul3(delta.*, geometry.footPreserveWeight(point[2], params.foot_region_z, FOOT_REGION_BAND));
                const mag = vec.len3(delta.*);
                if (mag > 0) gapped += 1;
                max_pull = @max(max_pull, mag);
                d.* = vec.add3(d.*, delta.*);
            }
            if (gapped > 0) log.info("gap", "{s}: pulled {d}/{d} max {d:.2}", .{ record.name, gapped, record.gpos.len, max_pull });
        }
    }
}
