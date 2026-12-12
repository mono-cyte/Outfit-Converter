//! 路线的加载与深拷贝：把 `route.Segment/Bundle` 的纯数据描述变成可用的几何与滑块数据。
//!
//! 所有 `Loaded*` 字段都由调用方传入的 arena 持有，随 arena 一次性回收，不单独释放。
//! `dupe*` 系列把调用方栈上的路径字符串复制进 arena，使 Converter 的生命周期不再依赖调用方。

const std = @import("std");
const common = @import("common");
const fpath = @import("foundation").path;
const nifly = @import("nifly");
const osd = @import("formats/osd.zig");
const osp = @import("formats/osp.zig");
const route = @import("route.zig");

/// 已载入的一段身体表面（body / feet / hands）。
/// `verts/tris` 是首形状几何；`osd_doc` 持有该段的滑块位移；`sliders` 来自对应 SliderSet。
pub const LoadedSegment = struct {
    key: []const u8,
    role: route.Role,
    partition: u16,
    nif: []const u8,
    /// 预读的原始 NIF 字节（arena 持有），供 `graft` 直接内存打开，避免每件装备重复磁盘 I/O。
    nif_bytes: []const u8 = &.{},
    folder: []const u8,
    shape: []const u8,
    verts: [][3]f64,
    tris: [][3]u32,
    osd_doc: osd.Document,
    sliders: []const osp.Slider,
    /// 滑块名 → sliders 下标哈希表（O(1) 查找；字面量构造未建表时退回线性扫描）。
    slider_index: std.StringHashMapUnmanaged(usize) = .empty,

    pub fn findSlider(self: *const LoadedSegment, name: []const u8) ?*const osp.Slider {
        if (self.slider_index.count() > 0) {
            const idx = self.slider_index.get(name) orelse return null;
            return &self.sliders[idx];
        }
        return sliderByName(self.sliders, name);
    }
};

/// 已载入的一套 Bundle：`segments` 与 `route.Bundle.segments` 一一对应。
pub const LoadedBundle = struct {
    segments: []LoadedSegment,
};

/// 载入一个身体部件。
///
/// `spec.shape` 为空时取 NIF 首个形状；`spec.data_folder` 为空时取 `basename(dirname(nif))`；
/// `spec.sliders_osp` 为空时探测 `<nif目录>/../../SliderSets/<folder>.osp`，找不到就当作没有滑块。
/// NIF 没有任何形状时返回 `Error.NoPartShapes`。
pub fn loadSegment(arena: std.mem.Allocator, io: std.Io, spec: route.Segment) !LoadedSegment {
    const folder = spec.data_folder orelse fpath.baseName(fpath.dirName(spec.nif));

    const nif_bytes = try std.Io.Dir.cwd().readFileAlloc(io, spec.nif, arena, std.Io.Limit.limited(common.MAX_READ));
    var file = try nifly.File.openBuffer(nif_bytes);
    defer file.deinit();
    const shapes = try file.shapes(arena);
    defer arena.free(shapes);
    if (shapes.len == 0) return error.NoPartShapes;

    const shape = if (spec.shape) |name|
        file.shapeByName(name) orelse return error.NoPartShapes
    else
        shapes[0];
    const shape_name: []const u8 = if (spec.shape) |name| name else try shape.name(arena);

    const raw_verts = try shape.verts(arena);
    defer arena.free(raw_verts);
    const verts = try arena.alloc([3]f64, raw_verts.len);
    for (raw_verts, 0..) |v, i| verts[i] = .{ v[0], v[1], v[2] };
    const raw_tris = try shape.tris(arena);
    defer arena.free(raw_tris);
    const tris = try arena.alloc([3]u32, raw_tris.len);
    for (raw_tris, 0..) |t, i| tris[i] = .{ t[0], t[1], t[2] };

    const osp_leaf = try std.fmt.allocPrint(arena, "{s}.osp", .{folder});
    const default_osp: ?[]u8 = if (spec.sliders_osp == null)
        try fpath.pathJoin(arena, &.{ fpath.dirName(spec.nif), "..", "..", "SliderSets", osp_leaf })
    else
        null;
    const sliders = try osp.readSliders(arena, io, spec.sliders_osp orelse default_osp.?, .{
        .folder = folder,
        .set_name = spec.sliders_set,
        .target_shape = shape_name,
    });

    const osd_doc = if (spec.osd) |path|
        try osd.Document.init(arena, io, path, verts.len)
    else
        osd.Document.initEmpty(arena);

    var slider_index: std.StringHashMapUnmanaged(usize) = .empty;
    try slider_index.ensureTotalCapacity(arena, @intCast(sliders.len));
    for (sliders, 0..) |sl, si| {
        const gop = slider_index.getOrPutAssumeCapacity(sl.name);
        if (!gop.found_existing) gop.value_ptr.* = si;
    }

    return .{
        .key = spec.id,
        .role = spec.role,
        .partition = spec.partitions[0],
        .nif = spec.nif,
        .nif_bytes = nif_bytes,
        .folder = folder,
        .shape = shape_name,
        .verts = verts,
        .tris = tris,
        .osd_doc = osd_doc,
        .sliders = sliders,
        .slider_index = slider_index,
    };
}

/// 载入一个 Bundle 的全部段。
pub fn loadBundle(arena: std.mem.Allocator, io: std.Io, bundle: route.Bundle) !LoadedBundle {
    const segments = try arena.alloc(LoadedSegment, bundle.segments.len);
    for (bundle.segments, segments) |spec, *slot| slot.* = try loadSegment(arena, io, spec);
    return .{ .segments = segments };
}

/// 两个 Bundle 是否指向同一套数据：id 相同且每段 (nif, shape) 全等。
/// 只比 id 不够——同名不同数据的 Bundle 不能被误复用。
pub fn sameBundle(a: route.Bundle, b: route.Bundle) bool {
    if (!std.mem.eql(u8, a.id, b.id)) return false;
    if (a.segments.len != b.segments.len) return false;
    for (a.segments, b.segments) |sa, sb| {
        if (!std.mem.eql(u8, sa.nif, sb.nif)) return false;
        const a_shape: []const u8 = sa.shape orelse "";
        const b_shape: []const u8 = sb.shape orelse "";
        if (!std.mem.eql(u8, a_shape, b_shape)) return false;
        const a_set: []const u8 = sa.sliders_set orelse "";
        const b_set: []const u8 = sb.sliders_set orelse "";
        if (!std.mem.eql(u8, a_set, b_set)) return false;
    }
    return true;
}

/// 按段 id 查找下标；找不到返回 null。
pub fn indexOfKey(bundle: *const LoadedBundle, key: []const u8) ?usize {
    for (bundle.segments, 0..) |segment, i| {
        if (std.mem.eql(u8, segment.key, key)) return i;
    }
    return null;
}

/// 按角色查找第一个段；找不到返回 null。
pub fn indexOfRole(bundle: *const LoadedBundle, role: route.Role) ?usize {
    return indexOfRoleSlice(bundle.segments, role);
}

/// 按角色在切片中查找第一个段；找不到返回 null。
pub fn indexOfRoleSlice(segments: []const LoadedSegment, role: route.Role) ?usize {
    for (segments, 0..) |segment, i| {
        if (segment.role == role) return i;
    }
    return null;
}

/// 按名称查找滑块定义；返回借用 `sliders` 的指针，找不到返回 null。
pub fn sliderByName(sliders: []const osp.Slider, name: []const u8) ?*const osp.Slider {
    for (sliders) |*slider| {
        if (std.mem.eql(u8, slider.name, name)) return slider;
    }
    return null;
}

/// 把 Route 的全部字符串与嵌套切片复制进 arena。
/// 改 `route.Bundle` / `route.Segment` 字段时必须同步 dupeBundle / dupeSegment，
/// 否则新字段会保留调用方栈上的悬垂指针。
pub fn dupeRoute(arena: std.mem.Allocator, r: route.Route) !route.Route {
    var out = r;

    out.reference = try dupeBundle(arena, r.reference);
    out.output_bundle = if (r.output_bundle) |b| try dupeBundle(arena, b) else null;

    out.matcher.needle = try arena.dupe(u8, r.matcher.needle);
    out.matcher.part_tokens = try dupeStrList(arena, r.matcher.part_tokens);

    out.source.body_part_fallback_tokens = try dupeStrList(arena, r.source.body_part_fallback_tokens);
    out.source.etc_token = try arena.dupe(u8, r.source.etc_token);
    out.source.extra_removal.shape_names = try dupeStrList(arena, r.source.extra_removal.shape_names);

    out.output.zap_name = try arena.dupe(u8, r.output.zap_name);
    out.output.output_path_root = try arena.dupe(u8, r.output.output_path_root);
    out.output.slider_groups = try dupeStrList(arena, r.output.slider_groups);
    return out;
}

/// 深拷贝一个 Bundle（含 correspondence / heel）。
pub fn dupeBundle(arena: std.mem.Allocator, b: route.Bundle) !route.Bundle {
    var out = b;
    out.id = try arena.dupe(u8, b.id);

    const segments = try arena.alloc(route.Segment, b.segments.len);
    for (b.segments, segments) |src, *dst| dst.* = try dupeSegment(arena, src);
    out.segments = segments;

    if (b.correspondence) |c| out.correspondence = .{
        .nif = try arena.dupe(u8, c.nif),
        .osd = try arena.dupe(u8, c.osd),
        .extra_nif = if (c.extra_nif) |p| try arena.dupe(u8, p) else null,
    };

    if (b.heel) |h| out.heel = .{
        .feet_nif = try arena.dupe(u8, h.feet_nif),
        .feet_osd = if (h.feet_osd) |s| try arena.dupe(u8, s) else null,
        .heel = try dupeHeelSpec(arena, h.heel),
    };
    return out;
}

/// 深拷贝一个 Segment。
pub fn dupeSegment(arena: std.mem.Allocator, s: route.Segment) !route.Segment {
    var out = s;
    out.id = try arena.dupe(u8, s.id);
    out.partitions = try arena.dupe(u16, s.partitions);
    out.nif = try arena.dupe(u8, s.nif);
    if (s.shape) |v| out.shape = try arena.dupe(u8, v);
    if (s.osd) |v| out.osd = try arena.dupe(u8, v);
    if (s.sliders_osp) |v| out.sliders_osp = try arena.dupe(u8, v);
    if (s.sliders_set) |v| out.sliders_set = try arena.dupe(u8, v);
    if (s.data_folder) |v| out.data_folder = try arena.dupe(u8, v);
    out.heel = try dupeHeelSpec(arena, s.heel);
    return out;
}

fn dupeHeelSpec(arena: std.mem.Allocator, spec: ?route.HeelSpec) !?route.HeelSpec {
    const s = spec orelse return null;
    return .{
        .primary = try arena.dupe(u8, s.primary),
        .adjust = if (s.adjust) |a| try arena.dupe(u8, a) else null,
    };
}

/// 深拷贝字符串列表：外层切片与每个字符串都由 arena 分配。
pub fn dupeStrList(arena: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try arena.alloc([]const u8, items.len);
    for (items, out) |src, *dst| dst.* = try arena.dupe(u8, src);
    return out;
}
