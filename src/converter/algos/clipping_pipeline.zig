//! Per-slider clipping-fix state construction, BVH-refit DeformedBody cache, two-stage orchestration, and diagnostics.
//!
//! - Classifies each slider as intersection / ref-only / output-only (or skips uv/zap/no-morph).
//! - Builds compact `f32` deformed endpoint body surfaces via O(T) BVH refit (reusing base topology).
//! - Provides a thread-safe bounded-memory (1 GB default) LRU `DeformedBodyCache` shared across outfits.
//! - Holds per-outfit precomputed samples, garment CSR adjacency, rest AABBs, rest signed distances,
//!   active-sample masks, and open boundaries (read-only across concurrent sliders).

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const sync = foundation.sync;
const vec = foundation.vec;
const osp = @import("../formats/osp.zig");
const types = @import("../types.zig");
const bvh = @import("bvh.zig");
const clipping_fix = @import("clipping_fix.zig");
const field = @import("field.zig");
const geometry = @import("geometry.zig");
const mesh_ops = @import("mesh_ops.zig");

pub const SkipReason = enum { uv, zap, no_body_morph };
pub const Ownership = enum { intersection, ref_only, output_only };

pub const Classification = union(enum) {
    eligible: Ownership,
    skip: SkipReason,
};

fn attrIsTrue(slider: osp.Slider, key: []const u8) bool {
    const value = osp.attrValue(slider.attrs, key) orelse return false;
    return std.ascii.eqlIgnoreCase(value, "true");
}

pub fn isGeometrySlider(slider: osp.Slider) bool {
    return !attrIsTrue(slider, "uv") and !attrIsTrue(slider, "zap");
}

/// Classify one slider by non-zero body morph presence; never falls back silently across bodies.
pub fn classify(slider: osp.Slider, ref_has_morph: bool, output_has_morph: bool) Classification {
    if (attrIsTrue(slider, "uv")) return .{ .skip = .uv };
    if (attrIsTrue(slider, "zap")) return .{ .skip = .zap };
    if (ref_has_morph and output_has_morph) return .{ .eligible = .intersection };
    if (ref_has_morph) return .{ .eligible = .ref_only };
    if (output_has_morph) return .{ .eligible = .output_only };
    return .{ .skip = .no_body_morph };
}

/// 紧凑 `f32` 变形身体：复用基体的 BVH `Topology` 与 `tris`，通过 O(N) 逆序原地 Refit 刷新包围盒。
/// 30k 顶点 / 60k 面身体约占 ~1.9 MB，构建仅 ~0.5 ms。
pub const DeformedBody = struct {
    allocator: std.mem.Allocator,
    base_tris: []const [3]u32,
    base_topo: *const bvh.Topology,
    verts_f32: [][3]f32,
    normals_f32: [][3]f32,
    smooth_normals_f32: [][3]f32,
    aabbs: []bvh.BBox,
    /// 包含所有至少有一个顶点位移 >= LOCAL_MOTION_EPS 的活跃三角形的全部三个变形顶点（数学无损外包盒）。
    active_aabb: bvh.BBox,
    byte_size: usize,

    pub fn build(
        allocator: std.mem.Allocator,
        base: *const geometry.Surface,
        body_morph: []const [3]f64,
    ) !DeformedBody {
        if (base.verts.len != body_morph.len) return error.VertexCountMismatch;
        const nv = base.verts.len;
        const verts_f32 = try allocator.alloc([3]f32, nv);
        errdefer allocator.free(verts_f32);

        const vert_moved = try allocator.alloc(bool, nv);
        defer allocator.free(vert_moved);

        var any_moved = false;
        for (base.verts, body_morph, verts_f32, vert_moved) |rest, delta, *dst, *mv| {
            if (!vec.finite3(rest) or !vec.finite3(delta)) return error.NonFiniteMorph;
            const p = vec.add3(rest, delta);
            if (!vec.finite3(p)) return error.NonFiniteMorph;
            dst.* = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
            const moved = vec.len2(delta) >= clipping_fix.LOCAL_MOTION_EPS_SQ;
            mv.* = moved;
            if (moved) any_moved = true;
        }

        const norms = try geometry.computeFaceAndSmoothNormalsF32(allocator, verts_f32, base.tris);
        errdefer {
            allocator.free(norms.face);
            allocator.free(norms.smooth);
        }

        const aabbs = try allocator.alloc(bvh.BBox, base.bvh_tree.topo.nodes.len);
        errdefer allocator.free(aabbs);
        if (aabbs.len > 0) {
            bvh.refitInto(&base.bvh_tree.topo, verts_f32, base.tris, aabbs);
        }

        // 计算精确活跃三角形包围盒：任一顶点移动 >= LOCAL_MOTION_EPS 的三角形，其全部 3 个变形顶点并入 active_aabb。
        var active_aabb = bvh.BBox.empty;
        if (any_moved) {
            for (base.tris) |t| {
                if (t[0] >= nv or t[1] >= nv or t[2] >= nv) continue;
                if (vert_moved[t[0]] or vert_moved[t[1]] or vert_moved[t[2]]) {
                    active_aabb.includePoint(verts_f32[t[0]]);
                    active_aabb.includePoint(verts_f32[t[1]]);
                    active_aabb.includePoint(verts_f32[t[2]]);
                }
            }
        }

        const bytes = verts_f32.len * @sizeOf([3]f32) +
            norms.face.len * @sizeOf([3]f32) +
            norms.smooth.len * @sizeOf([3]f32) +
            aabbs.len * @sizeOf(bvh.BBox);

        return .{
            .allocator = allocator,
            .base_tris = base.tris,
            .base_topo = &base.bvh_tree.topo,
            .verts_f32 = verts_f32,
            .normals_f32 = norms.face,
            .smooth_normals_f32 = norms.smooth,
            .aabbs = aabbs,
            .active_aabb = active_aabb,
            .byte_size = bytes,
        };
    }

    pub inline fn view(self: *const DeformedBody) geometry.ClipBodyView {
        return .{
            .verts_f32 = self.verts_f32,
            .tris = self.base_tris,
            .normals_f32 = self.normals_f32,
            .smooth_normals_f32 = self.smooth_normals_f32,
            .bvh_tree = .{ .topo = self.base_topo, .aabbs = self.aabbs },
            .active_aabb = self.active_aabb,
        };
    }

    pub fn deinit(self: *DeformedBody) void {
        self.allocator.free(self.aabbs);
        self.allocator.free(self.smooth_normals_f32);
        self.allocator.free(self.normals_f32);
        self.allocator.free(self.verts_f32);
    }
};

// ------------------------------------------------------------------ 线程安全有界 DeformedBody 缓存

pub const BodyKind = enum(u8) { ref, vis };

/// 跨装备共享的线程安全 `DeformedBody` LRU 缓存（默认上限 1 GB）。
/// 缓存命中在锁内 O(1) 增加 `pins`；未命中在锁外 Refit 构建，互不阻塞；淘汰仅回收 `pins == 0` 条目。
pub const DeformedBodyCache = struct {
    pub const DEFAULT_MAX_BYTES: usize = 1024 * 1024 * 1024; // 1 GB

    const Key = struct {
        kind: BodyKind,
        name: []const u8,
    };

    const KeyContext = struct {
        pub fn hash(_: @This(), k: Key) u64 {
            var h = std.hash.Wyhash.init(@backingInt(k.kind));
            h.update(k.name);
            return h.final();
        }
        pub fn eql(_: @This(), a: Key, b: Key) bool {
            return a.kind == b.kind and std.mem.eql(u8, a.name, b.name);
        }
    };

    const Entry = struct {
        kind: BodyKind,
        name: []u8,
        body: DeformedBody,
        pins: usize = 0,
        last_used: u64 = 0,
    };

    pub const Handle = struct {
        cache: ?*DeformedBodyCache,
        entry: ?*Entry,
        owned: ?DeformedBody = null,

        pub inline fn body(self: *const Handle) *const DeformedBody {
            if (self.entry) |e| return &e.body;
            return &self.owned.?;
        }

        pub fn release(self: *Handle) void {
            if (self.cache) |c| {
                if (self.entry) |e| {
                    c.mu.lock();
                    e.pins -= 1;
                    c.mu.unlock();
                }
            } else if (self.owned) |*own| {
                own.deinit();
            }
            self.* = .{ .cache = null, .entry = null, .owned = null };
        }
    };

    allocator: std.mem.Allocator,
    max_bytes: usize,
    mu: sync.Mutex = .{},
    map: std.HashMap(Key, *Entry, KeyContext, 80),
    total_bytes: usize = 0,
    clock: u64 = 0,

    pub fn init(allocator: std.mem.Allocator, max_bytes: usize) DeformedBodyCache {
        return .{
            .allocator = allocator,
            .max_bytes = max_bytes,
            .map = std.HashMap(Key, *Entry, KeyContext, 80).init(allocator),
        };
    }

    pub fn deinit(self: *DeformedBodyCache) void {
        var it = self.map.valueIterator();
        while (it.next()) |ptr| {
            const entry = ptr.*;
            entry.body.deinit();
            self.allocator.free(entry.name);
            self.allocator.destroy(entry);
        }
        self.map.deinit();
        self.total_bytes = 0;
    }

    /// 获取（或锁外构建并插入）指定 `(kind, slider_name)` 的变形体；调用方用毕必须 `handle.release()`。
    pub fn acquire(
        self: *DeformedBodyCache,
        kind: BodyKind,
        slider_name: []const u8,
        base: *const geometry.Surface,
        body_morph: []const [3]f64,
    ) !Handle {
        // 1. 快路径：锁内命中
        self.mu.lock();
        if (self.map.get(.{ .kind = kind, .name = slider_name })) |entry| {
            entry.pins += 1;
            self.clock += 1;
            entry.last_used = self.clock;
            self.mu.unlock();
            return .{ .cache = self, .entry = entry };
        }
        self.mu.unlock();

        // 2. 慢路径：锁外并行构建
        var built = try DeformedBody.build(self.allocator, base, body_morph);
        errdefer built.deinit();

        const key_name = try self.allocator.dupe(u8, slider_name);
        errdefer self.allocator.free(key_name);
        const new_entry = try self.allocator.create(Entry);
        errdefer self.allocator.destroy(new_entry);
        new_entry.* = .{
            .kind = kind,
            .name = key_name,
            .body = built,
            .pins = 1,
            .last_used = 0,
        };

        self.mu.lock();
        if (self.map.get(.{ .kind = kind, .name = slider_name })) |existing| {
            // 另一线程已率先插入：复用已有条目，在锁外释放本次多余构建。
            existing.pins += 1;
            self.clock += 1;
            existing.last_used = self.clock;
            self.mu.unlock();
            new_entry.body.deinit();
            self.allocator.free(new_entry.name);
            self.allocator.destroy(new_entry);
            return .{ .cache = self, .entry = existing };
        }

        self.clock += 1;
        new_entry.last_used = self.clock;
        self.map.put(.{ .kind = kind, .name = new_entry.name }, new_entry) catch |err| {
            self.mu.unlock();
            new_entry.body.deinit();
            self.allocator.free(new_entry.name);
            self.allocator.destroy(new_entry);
            return err;
        };
        self.total_bytes += new_entry.body.byte_size;
        self.evictLocked();
        self.mu.unlock();
        return .{ .cache = self, .entry = new_entry };
    }

    /// 超出预算时逐一淘汰 `pins == 0` 中最久未使用的条目（调用时已持锁）。
    fn evictLocked(self: *DeformedBodyCache) void {
        while (self.total_bytes > self.max_bytes) {
            var victim: ?*Entry = null;
            var it = self.map.valueIterator();
            while (it.next()) |ptr| {
                const e = ptr.*;
                if (e.pins != 0) continue;
                if (victim == null or e.last_used < victim.?.last_used) {
                    victim = e;
                }
            }
            const ev = victim orelse break;
            _ = self.map.remove(.{ .kind = ev.kind, .name = ev.name });
            self.total_bytes -= ev.body.byte_size;
            ev.body.deinit();
            self.allocator.free(ev.name);
            self.allocator.destroy(ev);
        }
    }
};

/// Combines optional vertex-color alpha mask with foot-region preserve weight.
/// Returns `null` when every vertex is fully free (weight 1.0).
pub fn buildProtectionMask(
    allocator: std.mem.Allocator,
    base_verts: []const [3]f64,
    alpha_mask: ?[]const f64,
    foot_z: ?f64,
    foot_band: f64,
) !?[]f64 {
    if (alpha_mask) |m| if (m.len != base_verts.len) return error.MaskLengthMismatch;
    var needs_mask = alpha_mask != null;
    if (!needs_mask) {
        if (foot_z) |fz| {
            const threshold = fz + foot_band;
            for (base_verts) |p| {
                if (p[2] < threshold) {
                    needs_mask = true;
                    break;
                }
            }
        }
    }
    if (!needs_mask) return null;

    const weights = try allocator.alloc(f64, base_verts.len);
    for (base_verts, weights, 0..) |p, *dst, i| {
        const alpha = if (alpha_mask) |m|
            (if (std.math.isFinite(m[i])) std.math.clamp(m[i], 0, 1) else 0.0)
        else
            1.0;
        const foot_w = if (foot_z) |fz| geometry.footPreserveWeight(p[2], fz, foot_band) else 1.0;
        dst.* = alpha * foot_w;
    }
    return weights;
}

pub const BodyTarget = struct {
    body: *const DeformedBody,
    morph: []const [3]f64,
    rest_sample_sd: ?[]const f64 = null,
    active_sample_indices: ?[]const u32 = null,
    open_boundary: ?*const mesh_ops.OpenBoundary = null,
};

pub const ShapeSliderInput = struct {
    ownership: Ownership,
    strength: f64,
    garment_base: []const [3]f64,
    garment_tris: []const [3]u32,
    garment_morph: []const [3]f64,
    protection_mask: ?[]const f64 = null,
    precomputed_samples: ?[]const clipping_fix.Sample = null,
    precomputed_adj: ?*const mesh_ops.EdgeAdjacency = null,
    primary: BodyTarget,
    visible: ?BodyTarget = null,
};

pub const ShapeSliderResult = struct {
    allocator: std.mem.Allocator,
    primary_delta: [][3]f64,
    visible_delta: ?[][3]f64 = null,
    primary_stats: clipping_fix.FixClippingStats = .{},
    visible_stats: clipping_fix.FixClippingStats = .{},

    pub fn deinit(self: *@This()) void {
        if (self.visible_delta) |vd| self.allocator.free(vd);
        self.allocator.free(self.primary_delta);
    }

    pub fn hasChanges(self: @This()) bool {
        return self.primary_stats.affected_vertices > 0 or self.visible_stats.affected_vertices > 0;
    }
};

/// Runs Stage A (primary body fix) and, for intersection sliders with a distinct visible body,
/// Stage B (strictly local visible body residual compensation with ref regression guard).
pub fn correctShapeSlider(
    allocator: std.mem.Allocator,
    input: ShapeSliderInput,
) !ShapeSliderResult {
    if (input.garment_base.len != input.garment_morph.len) return error.VertexCountMismatch;
    if (input.protection_mask) |pm| if (pm.len != input.garment_base.len) return error.MaskLengthMismatch;

    const endpoint_verts = try allocator.alloc([3]f64, input.garment_base.len);
    defer allocator.free(endpoint_verts);
    for (input.garment_base, input.garment_morph, endpoint_verts) |base, morph, *dst| {
        if (!vec.finite3(base) or !vec.finite3(morph)) return error.NonFiniteMorph;
        dst.* = vec.add3(base, morph);
    }

    var primary_res = try clipping_fix.solvePrimary(
        allocator,
        .{ .verts = endpoint_verts, .tris = input.garment_tris },
        input.primary.body.view(),
        clipping_fix.FixClippingOptions.primary(input.strength),
        input.protection_mask,
        .{
            .precomputed_samples = input.precomputed_samples,
            .active_sample_indices = input.primary.active_sample_indices,
            .precomputed_adj = input.precomputed_adj,
            .rest_sample_sd = input.primary.rest_sample_sd,
            .garment_morph = input.garment_morph,
            .body_morph = input.primary.morph,
            .body_open_boundary = input.primary.open_boundary,
        },
    );
    errdefer primary_res.deinit();

    var visible_delta: ?[][3]f64 = null;
    var visible_stats = clipping_fix.FixClippingStats{};
    if (input.ownership == .intersection) {
        if (input.visible) |vis| {
            const after_primary = if (primary_res.stats.affected_vertices > 0)
                try vec.addVecs(allocator, endpoint_verts, primary_res.displacements)
            else
                null;
            defer if (after_primary) |ap| allocator.free(ap);
            const after_primary_morph = if (primary_res.stats.affected_vertices > 0)
                try vec.addVecs(allocator, input.garment_morph, primary_res.displacements)
            else
                null;
            defer if (after_primary_morph) |apm| allocator.free(apm);

            var vis_res = try clipping_fix.solveVisibleLocal(
                allocator,
                .{ .verts = after_primary orelse endpoint_verts, .tris = input.garment_tris },
                vis.body.view(),
                input.primary.body.view(),
                clipping_fix.FixClippingOptions.visibleLocal(input.strength),
                input.protection_mask,
                .{
                    .precomputed_samples = input.precomputed_samples,
                    .active_sample_indices = vis.active_sample_indices,
                    .precomputed_adj = input.precomputed_adj,
                    .rest_sample_sd = vis.rest_sample_sd,
                    .garment_morph = after_primary_morph orelse input.garment_morph,
                    .body_morph = vis.morph,
                    .body_open_boundary = vis.open_boundary,
                },
                input.primary.open_boundary,
            );
            visible_stats = vis_res.stats;
            if (vis_res.stats.affected_vertices > 0) {
                visible_delta = vis_res.displacements;
            } else {
                vis_res.deinit();
            }
        }
    }

    return .{
        .allocator = allocator,
        .primary_delta = primary_res.displacements,
        .visible_delta = visible_delta,
        .primary_stats = primary_res.stats,
        .visible_stats = visible_stats,
    };
}

/// Merges primary + optional visible correction deltas onto `source_morph` in one pass.
/// Zero mask weight is a hard hold; partial weights attenuate only the correction.
pub fn applyCorrectionToMorph(
    allocator: std.mem.Allocator,
    source_morph: []const [3]f64,
    result: *const ShapeSliderResult,
    protection_mask: ?[]const f64,
) ![][3]f64 {
    if (source_morph.len != result.primary_delta.len) return error.VertexCountMismatch;
    if (result.visible_delta) |vd| if (vd.len != source_morph.len) return error.VertexCountMismatch;
    if (protection_mask) |pm| if (pm.len != source_morph.len) return error.MaskLengthMismatch;

    const merged = try allocator.alloc([3]f64, source_morph.len);
    errdefer allocator.free(merged);
    for (source_morph, result.primary_delta, 0..) |base, pd, i| {
        const mask_value = if (protection_mask) |pm| pm[i] else 1.0;
        if (!std.math.isFinite(mask_value)) return error.NonFiniteMask;
        const weight = std.math.clamp(mask_value, 0, 1);
        const vd = if (result.visible_delta) |v| v[i] else [3]f64{ 0, 0, 0 };
        if (!vec.finite3(base) or !vec.finite3(pd) or !vec.finite3(vd)) return error.NonFiniteMorph;
        const delta = vec.add3(pd, vd);
        merged[i] = vec.add3(base, vec.mul3(delta, weight));
        if (!vec.finite3(merged[i])) return error.NonFiniteMorph;
    }
    return merged;
}

// ------------------------------------------------------------------ 整件装备预计算上下文（滑块并发期间只读）

pub const ShapePrepInput = struct {
    name: []const u8,
    points: []const [3]f64,
};

const ShapeClipPrep = struct {
    tris: []const [3]u32,
    adj: mesh_ops.EdgeAdjacency,
    rest_aabb: bvh.BBox,
    protection_mask: ?[]const f64,
    samples: []const clipping_fix.Sample,
    ref_rest_sample_sd: []const f64,
    ref_active_samples: []const u32,
    vis_rest_sample_sd: ?[]const f64,
    vis_active_samples: ?[]const u32,
};

fn buildActiveSampleIndices(allocator: std.mem.Allocator, rest_sd: []const f64) ![]const u32 {
    var count: usize = 0;
    for (rest_sd) |sd| {
        if (std.math.isFinite(sd) and sd >= clipping_fix.REST_EMBEDDED_THRESHOLD) count += 1;
    }
    const out = try allocator.alloc(u32, count);
    var k: usize = 0;
    for (rest_sd, 0..) |sd, i| {
        if (std.math.isFinite(sd) and sd >= clipping_fix.REST_EMBEDDED_THRESHOLD) {
            out[k] = @intCast(i);
            k += 1;
        }
    }
    return out;
}

pub const ShapeApplyOutcome = struct {
    morph: []const [3]f64,
    primary_stats: clipping_fix.FixClippingStats = .{},
    visible_stats: clipping_fix.FixClippingStats = .{},
};

pub const OutfitClipContext = struct {
    strength: f64,
    distinct_visible: bool,
    ref_open_boundary: *const mesh_ops.OpenBoundary,
    vis_open_boundary: ?*const mesh_ops.OpenBoundary,
    shapes: []const ShapeClipPrep,
    /// 全装备所有形状静息包围盒并集，用于滑块级 O(1) 粗剔除。
    outfit_rest_aabb: bvh.BBox,

    pub fn init(
        clip_alloc: std.mem.Allocator,
        strength: f64,
        distinct_visible: bool,
        anti: *const geometry.Surface,
        visible: *const geometry.Surface,
        pre_ref_ob: ?*const mesh_ops.OpenBoundary,
        pre_vis_ob: ?*const mesh_ops.OpenBoundary,
        shape_inputs: []const ShapePrepInput,
        shape_tris: []const types.ShapeTris,
        masks: []const types.NameMask,
        foot_region_z: ?f64,
        band: f64,
    ) !OutfitClipContext {
        const ref_ob_ptr: *const mesh_ops.OpenBoundary = if (pre_ref_ob) |p| p else blk: {
            const p = try clip_alloc.create(mesh_ops.OpenBoundary);
            p.* = try mesh_ops.OpenBoundary.build(clip_alloc, anti.verts, anti.tris);
            break :blk p;
        };
        const vis_ob_ptr: ?*const mesh_ops.OpenBoundary = if (!distinct_visible)
            null
        else if (pre_vis_ob) |p|
            p
        else blk: {
            const p = try clip_alloc.create(mesh_ops.OpenBoundary);
            p.* = try mesh_ops.OpenBoundary.build(clip_alloc, visible.verts, visible.tris);
            break :blk p;
        };

        const anti_view = anti.clipView();
        const vis_view = visible.clipView();
        const shapes = try clip_alloc.alloc(ShapeClipPrep, shape_inputs.len);
        var outfit_aabb = bvh.BBox.empty;

        for (shape_inputs, shapes) |shape, *dst| {
            const tris = types.findShapeTris(shape_tris, shape.name) orelse &.{};
            const protection = try buildProtectionMask(clip_alloc, shape.points, types.findMask(masks, shape.name), foot_region_z, band);
            const sample_set = try clipping_fix.generateSamples(clip_alloc, .{ .verts = shape.points, .tris = tris });
            const ref_rest_sample_sd = try clipping_fix.computeSampleSignedDistances(clip_alloc, sample_set.items, anti_view, ref_ob_ptr);
            const ref_active = try buildActiveSampleIndices(clip_alloc, ref_rest_sample_sd);
            const vis_rest_sample_sd = if (distinct_visible)
                try clipping_fix.computeSampleSignedDistances(clip_alloc, sample_set.items, vis_view, vis_ob_ptr)
            else
                null;
            const vis_active = if (vis_rest_sample_sd) |vsd|
                try buildActiveSampleIndices(clip_alloc, vsd)
            else
                null;
            const adj = if (tris.len > 0)
                try mesh_ops.EdgeAdjacency.build(clip_alloc, shape.points.len, tris)
            else
                mesh_ops.EdgeAdjacency{ .offsets = &.{}, .neighbors = &.{} };
            const shape_aabb = bvh.boundsOfPoints64(shape.points);
            if (tris.len > 0) outfit_aabb = bvh.BBox.merge(outfit_aabb, shape_aabb);

            dst.* = .{
                .tris = tris,
                .adj = adj,
                .rest_aabb = shape_aabb,
                .protection_mask = protection,
                .samples = sample_set.items,
                .ref_rest_sample_sd = ref_rest_sample_sd,
                .ref_active_samples = ref_active,
                .vis_rest_sample_sd = vis_rest_sample_sd,
                .vis_active_samples = vis_active,
            };
        }
        return .{
            .strength = strength,
            .distinct_visible = distinct_visible,
            .ref_open_boundary = ref_ob_ptr,
            .vis_open_boundary = vis_ob_ptr,
            .shapes = shapes,
            .outfit_rest_aabb = outfit_aabb,
        };
    }

    /// 线程安全只读入口：对单个形状执行 Stage A / Stage B 修正，先做形状级 O(1) AABB 与运动粗剔除。
    pub fn applyToShape(
        self: *const OutfitClipContext,
        transient: std.mem.Allocator,
        shape_idx: usize,
        ownership: Ownership,
        garment_base: []const [3]f64,
        garment_morph: []const [3]f64,
        primary_body: *const DeformedBody,
        primary_morph: []const [3]f64,
        visible_body: ?*const DeformedBody,
        visible_morph: ?[]const [3]f64,
    ) !ShapeApplyOutcome {
        const prep = &self.shapes[shape_idx];
        if (prep.tris.len == 0) return .{ .morph = garment_morph };

        const is_out_only = ownership == .output_only;
        const primary_active = if (is_out_only)
            (prep.vis_active_samples orelse prep.ref_active_samples)
        else
            prep.ref_active_samples;
        const visible_active = if (visible_body != null) prep.vis_active_samples else null;

        const has_primary_samples = primary_active.len > 0;
        const has_visible_samples = if (visible_active) |va| va.len > 0 else false;
        if (!has_primary_samples and !has_visible_samples) return .{ .morph = garment_morph };

        // 形状级无损粗剔除：若形状自身位移 < LOCAL_MOTION_EPS 且不与主/可见身体活跃 AABB 相交，直接跳过。
        const garm_max = field.maxAbs3(garment_morph);
        if (garm_max < clipping_fix.LOCAL_MOTION_EPS) {
            const margin: f32 = @floatCast(geometry.CLIP_BAND + 0.05 + garm_max);
            const hits_primary = has_primary_samples and
                !primary_body.active_aabb.isEmpty() and
                primary_body.active_aabb.expand(margin).overlaps(prep.rest_aabb);
            const hits_visible = if (visible_body) |vb|
                (has_visible_samples and !vb.active_aabb.isEmpty() and vb.active_aabb.expand(margin).overlaps(prep.rest_aabb))
            else
                false;
            if (!hits_primary and !hits_visible) return .{ .morph = garment_morph };
        }

        const primary_target = BodyTarget{
            .body = primary_body,
            .morph = primary_morph,
            .rest_sample_sd = if (is_out_only) (prep.vis_rest_sample_sd orelse prep.ref_rest_sample_sd) else prep.ref_rest_sample_sd,
            .active_sample_indices = primary_active,
            .open_boundary = if (is_out_only and self.vis_open_boundary != null)
                self.vis_open_boundary.?
            else
                self.ref_open_boundary,
        };
        const visible_target: ?BodyTarget = if (visible_body) |vb| .{
            .body = vb,
            .morph = visible_morph.?,
            .rest_sample_sd = prep.vis_rest_sample_sd,
            .active_sample_indices = visible_active,
            .open_boundary = self.vis_open_boundary,
        } else null;

        var fix_res = try correctShapeSlider(transient, .{
            .ownership = ownership,
            .strength = self.strength,
            .garment_base = garment_base,
            .garment_tris = prep.tris,
            .garment_morph = garment_morph,
            .protection_mask = prep.protection_mask,
            .precomputed_samples = prep.samples,
            .precomputed_adj = &prep.adj,
            .primary = primary_target,
            .visible = visible_target,
        });
        defer fix_res.deinit();

        const out_morph = if (fix_res.hasChanges())
            try applyCorrectionToMorph(transient, garment_morph, &fix_res, prep.protection_mask)
        else
            garment_morph;
        return .{
            .morph = out_morph,
            .primary_stats = fix_res.primary_stats,
            .visible_stats = fix_res.visible_stats,
        };
    }
};

/// Aggregated per-outfit statistics across all sliders and shapes.
pub const Summary = struct {
    sliders: usize = 0,
    non_geometry: usize = 0,
    eligible: usize = 0,
    intersection: usize = 0,
    ref_only: usize = 0,
    output_only: usize = 0,
    skipped_no_morph: usize = 0,
    primary_fixed_rows: usize = 0,
    visible_fixed_rows: usize = 0,
    primary_affected_verts: usize = 0,
    visible_affected_verts: usize = 0,
    primary_pen_before: usize = 0,
    visible_pen_before: usize = 0,
    ref_regression_rejected: usize = 0,
    unresolved_deep: usize = 0,
    max_primary_disp: f64 = 0,
    max_visible_disp: f64 = 0,

    pub fn record(self: *Summary, classification: Classification) void {
        self.sliders += 1;
        switch (classification) {
            .eligible => |ownership| {
                self.eligible += 1;
                switch (ownership) {
                    .intersection => self.intersection += 1,
                    .ref_only => self.ref_only += 1,
                    .output_only => self.output_only += 1,
                }
            },
            .skip => |reason| switch (reason) {
                .uv, .zap => self.non_geometry += 1,
                .no_body_morph => self.skipped_no_morph += 1,
            },
        }
    }

    pub fn recordStats(
        self: *Summary,
        ps: clipping_fix.FixClippingStats,
        vs: clipping_fix.FixClippingStats,
    ) void {
        if (ps.affected_vertices > 0) self.primary_fixed_rows += 1;
        if (vs.affected_vertices > 0) self.visible_fixed_rows += 1;
        self.primary_affected_verts += ps.affected_vertices;
        self.visible_affected_verts += vs.affected_vertices;
        self.primary_pen_before += ps.penetrating_before;
        self.visible_pen_before += vs.penetrating_before;
        self.ref_regression_rejected += vs.ref_regression_rejected;
        self.unresolved_deep += ps.unresolved_deep_samples + vs.unresolved_deep_samples;
        self.max_primary_disp = @max(self.max_primary_disp, ps.max_displacement);
        self.max_visible_disp = @max(self.max_visible_disp, vs.max_displacement);
    }

    pub fn merge(self: *Summary, other: Summary) void {
        self.sliders += other.sliders;
        self.non_geometry += other.non_geometry;
        self.eligible += other.eligible;
        self.intersection += other.intersection;
        self.ref_only += other.ref_only;
        self.output_only += other.output_only;
        self.skipped_no_morph += other.skipped_no_morph;
        self.primary_fixed_rows += other.primary_fixed_rows;
        self.visible_fixed_rows += other.visible_fixed_rows;
        self.primary_affected_verts += other.primary_affected_verts;
        self.visible_affected_verts += other.visible_affected_verts;
        self.primary_pen_before += other.primary_pen_before;
        self.visible_pen_before += other.visible_pen_before;
        self.ref_regression_rejected += other.ref_regression_rejected;
        self.unresolved_deep += other.unresolved_deep;
        self.max_primary_disp = @max(self.max_primary_disp, other.max_primary_disp);
        self.max_visible_disp = @max(self.max_visible_disp, other.max_visible_disp);
    }

    pub fn logLine(self: Summary, strength: f64) void {
        log.info(
            "clipping",
            "fix_clipping={d:.2}: {d}/{d} sliders eligible (inter {d}, ref {d}, out {d}; skip non-geom {d}, no-morph {d}) | " ++
                "primary rows {d} verts {d} pen {d} max {d:.3} | " ++
                "visible rows {d} verts {d} pen {d} max {d:.3} ref-rej {d} | deep {d}",
            .{
                strength,
                self.eligible,
                self.sliders,
                self.intersection,
                self.ref_only,
                self.output_only,
                self.non_geometry,
                self.skipped_no_morph,
                self.primary_fixed_rows,
                self.primary_affected_verts,
                self.primary_pen_before,
                self.max_primary_disp,
                self.visible_fixed_rows,
                self.visible_affected_verts,
                self.visible_pen_before,
                self.max_visible_disp,
                self.ref_regression_rejected,
                self.unresolved_deep,
            },
        );
    }
};

// ------------------------------------------------------------------ Tests

fn attrsFor(comptime pairs: []const [2][]const u8) [pairs.len]osp.Attr {
    var attrs: [pairs.len]osp.Attr = undefined;
    for (pairs, 0..) |pair, i| attrs[i] = .{ .key = pair[0], .value = pair[1] };
    return attrs;
}

test "per-slider classification covers ownership buckets and rejects uv/zap/no-morph" {
    const plain = attrsFor(&.{.{ "invert", "false" }});
    const s = osp.Slider{ .name = "Breasts", .attrs = @constCast(&plain), .data = "BodyBreasts" };
    try std.testing.expectEqual(Ownership.intersection, classify(s, true, true).eligible);
    try std.testing.expectEqual(Ownership.ref_only, classify(s, true, false).eligible);
    try std.testing.expectEqual(Ownership.output_only, classify(s, false, true).eligible);
    try std.testing.expectEqual(SkipReason.no_body_morph, classify(s, false, false).skip);

    const uv_attrs = attrsFor(&.{.{ "uv", "true" }});
    try std.testing.expectEqual(SkipReason.uv, classify(.{ .name = "UV", .attrs = @constCast(&uv_attrs), .data = "X" }, true, true).skip);
    const zap_attrs = attrsFor(&.{.{ "zap", "true" }});
    try std.testing.expectEqual(SkipReason.zap, classify(.{ .name = "Zap", .attrs = @constCast(&zap_attrs), .data = "X" }, true, true).skip);
}

test "two-stage correctShapeSlider fixes ref globally then compensates visible residual locally" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var ref_base = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer ref_base.deinit();
    const ref_morph = [_][3]f64{ .{ 0, 0, 0.5 }, .{ 0, 0, 0.5 }, .{ 0, 0, 0.5 } };
    var ref_def = try DeformedBody.build(allocator, &ref_base, &ref_morph);
    defer ref_def.deinit();

    var vis_base = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer vis_base.deinit();
    const vis_morph = [_][3]f64{ .{ 0, 0, 0.9 }, .{ 0, 0, 0.9 }, .{ 0, 0, 0.9 } };
    var vis_def = try DeformedBody.build(allocator, &vis_base, &vis_morph);
    defer vis_def.deinit();

    const g_base = [_][3]f64{ .{ 0, 0, 0.2 }, .{ 0.5, 0, 0.2 }, .{ 0, 0.5, 0.2 } };
    const g_tris = [_][3]u32{.{ 0, 1, 2 }};
    const g_morph = [_][3]f64{ .{ 0, 0, 0.2 }, .{ 0, 0, 0.2 }, .{ 0, 0, 0.2 } };
    var sample_set = try clipping_fix.generateSamples(allocator, .{ .verts = &g_base, .tris = &g_tris });
    defer sample_set.deinit();
    const rest_sample_sd = try clipping_fix.computeSampleSignedDistances(allocator, sample_set.items, ref_base.clipView(), null);
    defer allocator.free(rest_sample_sd);

    var res = try correctShapeSlider(allocator, .{
        .ownership = .intersection,
        .strength = 50,
        .garment_base = &g_base,
        .garment_tris = &g_tris,
        .garment_morph = &g_morph,
        .precomputed_samples = sample_set.items,
        .primary = .{ .body = &ref_def, .morph = &ref_morph, .rest_sample_sd = rest_sample_sd },
        .visible = .{ .body = &vis_def, .morph = &vis_morph, .rest_sample_sd = rest_sample_sd },
    });
    defer res.deinit();

    try std.testing.expectEqual(@as(usize, 3), res.primary_stats.affected_vertices);
    try std.testing.expect(res.visible_delta != null);
    try std.testing.expectEqual(@as(usize, 3), res.visible_stats.affected_vertices);
    try std.testing.expectEqual(@as(usize, 0), res.visible_stats.ref_regression_rejected);

    const corrected = try applyCorrectionToMorph(allocator, &g_morph, &res, null);
    defer allocator.free(corrected);
    for (g_base, corrected) |b, m| try std.testing.expect(b[2] + m[2] > 0.9);
}

test "DeformedBodyCache: 并发复用、LRU 有界淘汰且无泄漏" {
    const allocator = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();

    var base = try geometry.buildSurface(arena.allocator(), &.{.{
        .verts = &.{ .{ -2, -2, 0 }, .{ 4, -2, 0 }, .{ -2, 4, 0 } },
        .tris = &.{.{ 0, 1, 2 }},
    }});
    defer base.deinit();

    const morph_a = [_][3]f64{ .{ 0, 0, 0.5 }, .{ 0, 0, 0.5 }, .{ 0, 0, 0.5 } };
    const morph_b = [_][3]f64{ .{ 0, 0, 0.9 }, .{ 0, 0, 0.9 }, .{ 0, 0, 0.9 } };

    // 预算只够存 1 个条目，验证释放后 LRU 淘汰生效且不淘汰在用条目
    var probe = try DeformedBody.build(allocator, &base, &morph_a);
    const one_size = probe.byte_size;
    probe.deinit();

    var cache = DeformedBodyCache.init(allocator, one_size);
    defer cache.deinit();

    var h1 = try cache.acquire(.ref, "SliderA", &base, &morph_a);
    var h1_dup = try cache.acquire(.ref, "SliderA", &base, &morph_a);
    try std.testing.expectEqual(h1.body(), h1_dup.body());
    h1.release();
    h1_dup.release();

    var h2 = try cache.acquire(.ref, "SliderB", &base, &morph_b);
    try std.testing.expect(cache.total_bytes <= one_size);
    h2.release();
}

test "protection mask and single-pass morph merge enforce zero-mask hard hold" {
    const verts = [_][3]f64{ .{ 0, 0, 1.0 }, .{ 0, 0, 15.0 }, .{ 0, 0, 20.0 } };
    const alpha = [_]f64{ 1.0, 0.5, 0.0 };
    const mask = (try buildProtectionMask(std.testing.allocator, &verts, &alpha, 5.0, 4.0)).?;
    defer std.testing.allocator.free(mask);
    try std.testing.expectEqual(@as(f64, 0.0), mask[0]);
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), mask[1], 1e-12);
    try std.testing.expectEqual(@as(f64, 0.0), mask[2]);

    const src = [_][3]f64{ .{ 1, 2, 3 }, .{ -2, 0, 1 }, .{ 4, 4, 4 } };
    const pd = [_][3]f64{ .{ 1, 0, -1 }, .{ 2, 1, 0 }, .{ 2, 2, 2 } };
    const vd = [_][3]f64{ .{ 0, 1, 0 }, .{ 2, 1, -2 }, .{ 0, 0, 0 } };
    const res = ShapeSliderResult{
        .allocator = std.testing.allocator,
        .primary_delta = @constCast(&pd),
        .visible_delta = @constCast(&vd),
    };
    const merged = try applyCorrectionToMorph(std.testing.allocator, &src, &res, mask);
    defer std.testing.allocator.free(merged);
    try std.testing.expectEqual(src[0], merged[0]);
    try std.testing.expectEqual([3]f64{ 0, 1, 0 }, merged[1]);
    try std.testing.expectEqual(src[2], merged[2]);
    try std.testing.expectError(error.NonFiniteMask, applyCorrectionToMorph(std.testing.allocator, &src, &res, &.{ std.math.nan(f64), 1, 1 }));
}

test "diagnostic summary counts eligible and skipped sliders" {
    var summary = Summary{};
    const attrs = attrsFor(&.{.{ "invert", "false" }});
    summary.record(classify(.{ .name = "A", .attrs = @constCast(&attrs), .data = "D" }, true, true));
    summary.record(classify(.{ .name = "B", .attrs = @constCast(&attrs), .data = "D" }, true, false));
    summary.record(classify(.{ .name = "C", .attrs = @constCast(&attrs), .data = "D" }, false, true));
    const uv_attrs = attrsFor(&.{.{ "uv", "true" }});
    summary.record(classify(.{ .name = "UV", .attrs = @constCast(&uv_attrs), .data = "D" }, true, true));

    try std.testing.expectEqual(@as(usize, 3), summary.eligible);
    try std.testing.expectEqual(@as(usize, 1), summary.intersection);
    try std.testing.expectEqual(@as(usize, 1), summary.ref_only);
    try std.testing.expectEqual(@as(usize, 1), summary.output_only);
    try std.testing.expectEqual(@as(usize, 1), summary.non_geometry);
}
