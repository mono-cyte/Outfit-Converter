//! 输出格式化与写盘：Paths/Project/Report、OSD → OSP → SliderGroups 写出与生成式 zap 命名。
//!
//! 本模块只负责纯数据格式化与工程写盘，不依赖几何阶段或转换算法（Stage 4 编排位于 `pipeline.zig`）。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const sync = foundation.sync;
const bundle = @import("bundle.zig");
const osd = @import("formats/osd.zig");
const osp = @import("formats/osp.zig");
const route = @import("route.zig");
const slider_mod = @import("algos/slider.zig");

/// 单件装备的输出路径。plan 只计算路径，不执行文件系统操作。
/// 所有字段由 `allocator` 分配，`deinit` 一次性释放。
pub const Paths = struct {
    bs_root: []const u8,
    name: []const u8,
    data_folder: []const u8,
    fname: []const u8,
    base: []const u8,
    shape_dir: []const u8,
    nif_path: []const u8,
    osd_path: []const u8,
    osd_name: []const u8,

    pub fn plan(allocator: std.mem.Allocator, identity: common.OutputIdentity, bs_root: []const u8) !Paths {
        const owned_root = try allocator.dupe(u8, std.mem.trimEnd(u8, std.mem.trim(u8, bs_root, " \t\r\n"), "\\/"));
        errdefer allocator.free(owned_root);

        const trimmed_name = std.mem.trim(u8, identity.outfit_name, " \t\r\n");
        const name = try allocator.dupe(u8, if (trimmed_name.len > 0) trimmed_name else "_");
        errdefer allocator.free(name);

        const data_folder = try fpath.sanitizeSegment(allocator, identity.data_folder);
        errdefer allocator.free(data_folder);

        // base 是相对 meshes 的游戏内路径；统一成反斜杠形式。
        const base = try allocator.dupe(u8, std.mem.trim(u8, identity.base, " \t\r\n"));
        errdefer allocator.free(base);
        for (base) |*c| {
            if (c.* == '/') c.* = '\\';
        }

        // ShapeData 内的工程 NIF/OSD 文件名取自 outfit_name（与原 BodySlide 工程约定一致），
        // 使共用同一 DataFolder 的多变体可自然共存于单目录内，同时完全不干扰游戏内 <OutputFile>（base）。
        const fname = try osp.safe(allocator, name);
        errdefer allocator.free(fname);
        const shape_dir = try fpath.pathJoin(allocator, &.{ owned_root, "ShapeData", data_folder });
        errdefer allocator.free(shape_dir);

        const nif_path = try std.fmt.allocPrint(allocator, "{s}\\{s}.nif", .{ shape_dir, fname });
        errdefer allocator.free(nif_path);
        const osd_name = try std.fmt.allocPrint(allocator, "{s}.osd", .{fname});
        errdefer allocator.free(osd_name);
        const osd_path = try std.fmt.allocPrint(allocator, "{s}\\{s}", .{ shape_dir, osd_name });

        return .{
            .bs_root = owned_root,
            .name = name,
            .data_folder = data_folder,
            .fname = fname,
            .base = base,
            .shape_dir = shape_dir,
            .nif_path = nif_path,
            .osd_path = osd_path,
            .osd_name = osd_name,
        };
    }

    pub fn deinit(self: *const Paths, allocator: std.mem.Allocator) void {
        allocator.free(self.bs_root);
        allocator.free(self.name);
        allocator.free(self.data_folder);
        allocator.free(self.fname);
        allocator.free(self.base);
        allocator.free(self.shape_dir);
        allocator.free(self.nif_path);
        allocator.free(self.osd_path);
        allocator.free(self.osd_name);
    }
};

/// 最终写盘需要的全部数据。字段都是只读借用，内存由调用方持有。
pub const Project = struct {
    paths: *const Paths,
    identity: common.OutputIdentity,
    output: route.OutputProfile,
    out_segments: []const bundle.LoadedSegment,
    use_out: []const usize,
    /// OSP 里列出的装备自身形状（不含被删除的旧身体）。
    equipment_shapes: []const []const u8,
    /// 工程 NIF 里的形状总数（只用于日志）。
    shape_count: usize,
    entries: []const osd.OutEntry,
    /// 生成的 HideBody 行。
    zap_rows: []const slider_mod.Row,
    /// 源 OSP 保留的装备 zap（已转成带 zap 属性的 OspSlider）。
    source_zaps: []const osp.OspSlider,
    sliders: []const osp.Slider,
    rows_for: []const []const slider_mod.Row,
    group: []const []const u8,
    group_file: []const u8,
    report: Report,
};

/// 报告行需要的统计量。
pub const Report = struct {
    old_body: []const []const u8,
    hidden: []const []const u8,
    hidden_verts: usize,
    local_rows: usize,
    body_fit: f64,
    pushed: usize,
    flat_height: ?f64,
};

/// 写 OSD → OSP → SliderGroups，并打印这一件装备的汇总。
/// `group_mu` 非空时保护共享 `SliderGroups` 文件的读-改-写，支持多件装备并发转换。
pub fn writeProject(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    io: std.Io,
    project: Project,
    group_mu: ?*sync.Mutex,
) !void {
    const paths = project.paths;
    const output = project.output;

    // OSD 与 NIF 同目录同名，OSP 里的 SourceFile / DataFolder 与它们对应。
    try osd.write(allocator, io, paths.osd_path, project.entries);

    // Keep model allocation after OSD: assembly errors must leave the OSD on disk.
    const set = try buildSliderSet(arena, project);

    logReport(allocator, paths.name, &project);

    // .osp 与 SliderGroups 都写到 BodySlide 根目录。
    const osp_path = try osp.writeOspDoc(allocator, io, paths.bs_root, paths.name, set);
    defer allocator.free(osp_path);

    // 调用方分组按给定顺序；路线保底分组只补缺。writeGroup 会读回现有成员再追加，因此多次转换可累积。
    const groups = try route.mergeGroups(arena, project.group, output.slider_groups);
    if (group_mu) |mu| mu.lock();
    defer if (group_mu) |mu| mu.unlock();
    try osp.writeGroup(allocator, io, paths.bs_root, project.group_file, groups, &.{paths.name});
}

/// Build the in-memory OSP slider set without performing filesystem I/O.
/// Allocations belong to arena; other fields borrow project data until encoding finishes.
pub fn buildSliderSet(arena: std.mem.Allocator, project: Project) !osp.OspSliderSet {
    const paths = project.paths;
    const output = project.output;

    const mesh_dir = fpath.dirName(paths.base);
    // mesh_dir 为空时不再拼出末尾反斜杠。
    const output_path = if (mesh_dir.len == 0)
        try arena.dupe(u8, output.output_path_root)
    else
        try std.fmt.allocPrint(arena, "{s}\\{s}", .{ output.output_path_root, mesh_dir });

    // 形状：先目标基础部件（带 DataFolder + 平滑角，滑块数据来自部件自己的 OSP），
    // 再装备自身形状（数据内联在本工程的 OSD 里）。旧身体已物理删除，不出现。
    var shapes = try arena.alloc(osp.OspShape, project.use_out.len + project.equipment_shapes.len);
    var shape_index: usize = 0;
    for (project.use_out) |index| {
        const segment = project.out_segments[index];
        shapes[shape_index] = .{
            .target = segment.shape,
            .text = segment.shape,
            .data_folder = segment.folder,
            .smooth_angle = "120",
        };
        shape_index += 1;
    }
    for (project.equipment_shapes) |name| {
        shapes[shape_index] = .{ .target = name, .text = name };
        shape_index += 1;
    }

    // 每个 Slider 原样回写属性（保持顺序）；没有数据行的滑块由 Writer 跳过。
    var sliders_out = try arena.alloc(osp.OspSlider, project.sliders.len);
    for (project.sliders, 0..) |slider, i| {
        const rows = project.rows_for[i];
        const data_rows = try arena.alloc(osp.OspData, rows.len);
        for (rows, 0..) |row, j| {
            const local = row.ext == null;
            // 内联行写 "<工程>.osd\<数据名>"；引用行写 "<部件目录>.osd\<数据名>"。
            const text = try std.fmt.allocPrint(arena, "{s}\\{s}", .{
                if (local) paths.osd_name else row.ext.?,
                row.data,
            });
            data_rows[j] = .{
                .name = row.data,
                .target = row.target,
                .local = local,
                .text = text,
            };
        }
        sliders_out[i] = .{ .attrs = slider.attrs, .rows = data_rows };
    }

    // zap 统一作为带 zap="true" 的普通 Slider 写出：源装备 zap 原样在前，
    // 生成式 HideBody 追加在后（重名时为生成项让路）。
    var zap_sliders: std.ArrayList(osp.OspSlider) = .empty;
    try zap_sliders.appendSlice(arena, project.source_zaps);
    if (project.zap_rows.len > 0) {
        const zap_name = try generatedZapName(arena, project.source_zaps, project.sliders, output.zap_name);
        const zap_data = try arena.alloc(osp.OspData, project.zap_rows.len);
        for (project.zap_rows, 0..) |row, i| {
            zap_data[i] = .{
                .name = row.data,
                .target = row.target,
                .local = true,
                .text = try std.fmt.allocPrint(arena, "{s}\\{s}", .{ paths.osd_name, row.data }),
            };
        }
        try zap_sliders.append(arena, .{
            .attrs = try generatedZapAttrs(arena, zap_name),
            .rows = zap_data,
        });
    }

    return .{
        .name = paths.name,
        .data_folder = paths.data_folder,
        .source_file = paths.fname,
        .output_path = output_path,
        .output_file = fpath.baseName(paths.base),
        .output_flags = project.identity.flags,
        .shapes = shapes,
        .sliders = sliders_out,
        .zaps = zap_sliders.items,
    };
}

/// 生成 HideBody 的属性：保持旧 OSP 的固定顺序与值。
fn generatedZapAttrs(arena: std.mem.Allocator, name: []const u8) ![]const osp.Attr {
    const attrs = try arena.alloc(osp.Attr, 6);
    attrs[0] = .{ .key = "name", .value = name };
    attrs[1] = .{ .key = "invert", .value = "false" };
    attrs[2] = .{ .key = "small", .value = "100" };
    attrs[3] = .{ .key = "big", .value = "100" };
    attrs[4] = .{ .key = "zap", .value = "true" };
    attrs[5] = .{ .key = "hidden", .value = "true" };
    return attrs;
}

/// 生成式 HideBody 与源装备 zap / 基础滑块重名时让路；源名字优先。
fn generatedZapName(
    arena: std.mem.Allocator,
    source_zaps: []const osp.OspSlider,
    base_sliders: []const osp.Slider,
    base: []const u8,
) ![]const u8 {
    if (!sliderNameTaken(source_zaps, base_sliders, base)) return base;
    var n: usize = 0;
    while (true) : (n += 1) {
        const candidate = if (n == 0)
            try std.fmt.allocPrint(arena, "{s} (UBE)", .{base})
        else
            try std.fmt.allocPrint(arena, "{s} (UBE {d})", .{ base, n + 1 });
        if (!sliderNameTaken(source_zaps, base_sliders, candidate)) return candidate;
    }
}

fn sliderNameTaken(
    source_zaps: []const osp.OspSlider,
    base_sliders: []const osp.Slider,
    name: []const u8,
) bool {
    if (name.len == 0) return false;
    for (source_zaps) |s_zap| {
        if (osp.attrValue(s_zap.attrs, "name")) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
    }
    for (base_sliders) |slider| {
        if (std.mem.eql(u8, slider.name, name)) return true;
    }
    return false;
}

fn keysText(allocator: std.mem.Allocator, parts: []const bundle.LoadedSegment, indices: []const usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (indices, 0..) |idx, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, parts[idx].key);
    }
    return out.toOwnedSlice(allocator);
}

fn logReport(allocator: std.mem.Allocator, name: []const u8, project: *const Project) void {
    const report = project.report;
    const body = std.mem.join(allocator, ", ", report.old_body) catch return;
    defer allocator.free(body);
    const hidden = std.mem.join(allocator, ", ", report.hidden) catch return;
    defer allocator.free(hidden);
    const parts = keysText(allocator, project.out_segments, project.use_out) catch return;
    defer allocator.free(parts);

    var suffix_buf: [64]u8 = undefined;
    const flat_suffix: []const u8 = if (report.flat_height) |height|
        std.fmt.bufPrint(&suffix_buf, ", NOHEEL SLIDER (heel {d:.2})", .{height}) catch ""
    else
        "";

    log.info(
        "convert",
        "== {s}: shapes {d} (old body {{{s}}}), parts [{s}], hidden {{{s}}} ({d} verts), slider data {d}, body fit {d:.3}, pushed out {d}{s}",
        .{
            name,
            project.shape_count,
            body,
            parts,
            hidden,
            report.hidden_verts,
            report.local_rows,
            report.body_fit,
            report.pushed,
            flat_suffix,
        },
    );
}

test "buildSliderSet: pure assembly preserves shapes, attributes, rows and source zap order" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const identity: common.OutputIdentity = .{ .outfit_name = "Test & Outfit", .data_folder = "Data", .base = "armor/file:name" };
    const paths = try Paths.plan(arena, identity, "__nonexistent_output_root__");
    const segments = [_]bundle.LoadedSegment{
        .{ .key = "body", .role = .body, .partition = 32, .nif = "unused", .folder = "BodyData", .shape = "Body", .verts = &.{}, .tris = &.{}, .osd_doc = .{ .allocator = arena, .entries = &.{}, .nverts = 0 }, .sliders = &.{} },
        .{ .key = "feet", .role = .feet, .partition = 37, .nif = "unused", .folder = "FeetData", .shape = "Feet", .verts = &.{}, .tris = &.{}, .osd_doc = .{ .allocator = arena, .entries = &.{}, .nverts = 0 }, .sliders = &.{} },
    };
    const attrs = [_]osp.Attr{ .{ .key = "small", .value = "25" }, .{ .key = "name", .value = "Size & Fit" }, .{ .key = "invert", .value = "true" } };
    const source_attrs = [_]osp.Attr{ .{ .key = "zap", .value = "true" }, .{ .key = "name", .value = "HideBody" } };
    const source_rows = [_]osp.OspData{.{ .name = "SourceZap", .target = "Coat", .local = true, .text = "Test _ Outfit.osd\\SourceZap" }};
    var project: Project = .{
        .paths = &paths,
        .identity = identity,
        .output = .{ .output_path_root = "Target", .zap_name = "HideBody" },
        .out_segments = &segments,
        .use_out = &.{ 1, 0 },
        .equipment_shapes = &.{ "Coat", "Belt" },
        .shape_count = 4,
        .entries = &.{},
        .zap_rows = &.{.{ .data = "GeneratedZap", .target = "Body", .ext = null }},
        .source_zaps = &.{.{ .attrs = &source_attrs, .rows = &source_rows }},
        .sliders = &.{ .{ .name = "Size & Fit", .attrs = try arena.dupe(osp.Attr, &attrs), .data = null }, .{ .name = "Empty", .attrs = try arena.dupe(osp.Attr, &.{.{ .key = "name", .value = "Empty" }}), .data = null } },
        .rows_for = &.{ &.{ .{ .data = "Local", .target = "Coat", .ext = null }, .{ .data = "External", .target = "Feet", .ext = "FeetData.osd" } }, &.{} },
        .group = &.{},
        .group_file = "Groups",
        .report = .{ .old_body = &.{}, .hidden = &.{}, .hidden_verts = 0, .local_rows = 0, .body_fit = 0, .pushed = 0, .flat_height = null },
    };
    const actual = try buildSliderSet(arena, project);
    const expected: osp.OspSliderSet = .{
        .name = "Test & Outfit",
        .data_folder = "Data",
        .source_file = "Test _ Outfit",
        .output_path = "Target\\armor",
        .output_file = "file:name",
        .shapes = &.{
            .{ .target = "Feet", .text = "Feet", .data_folder = "FeetData", .smooth_angle = "120" },
            .{ .target = "Body", .text = "Body", .data_folder = "BodyData", .smooth_angle = "120" },
            .{ .target = "Coat", .text = "Coat" },
            .{ .target = "Belt", .text = "Belt" },
        },
        .sliders = &.{.{ .attrs = &attrs, .rows = &.{
            .{ .name = "Local", .target = "Coat", .local = true, .text = "Test _ Outfit.osd\\Local" },
            .{ .name = "External", .target = "Feet", .local = false, .text = "FeetData.osd\\External" },
        } }},
        .zaps = &.{
            .{ .attrs = &source_attrs, .rows = &source_rows },
            .{ .attrs = &.{
                .{ .key = "name", .value = "HideBody (UBE)" },
                .{ .key = "invert", .value = "false" },
                .{ .key = "small", .value = "100" },
                .{ .key = "big", .value = "100" },
                .{ .key = "zap", .value = "true" },
                .{ .key = "hidden", .value = "true" },
            }, .rows = &.{.{ .name = "GeneratedZap", .target = "Body", .local = true, .text = "Test _ Outfit.osd\\GeneratedZap" }} },
        },
    };
    try std.testing.expectEqualStrings(try osp.buildOspDoc(arena, expected), try osp.buildOspDoc(arena, actual));
    try std.testing.expectEqual(@as(usize, 2), actual.sliders.len);
    try std.testing.expectEqual(@as(usize, 0), actual.sliders[1].rows.len);
    for (attrs, actual.sliders[0].attrs) |expected_attr, actual_attr| {
        try std.testing.expectEqualStrings(expected_attr.key, actual_attr.key);
        try std.testing.expectEqualStrings(expected_attr.value, actual_attr.value);
    }
    try std.testing.expect(!actual.sliders[0].rows[1].local);

    var flat_paths = paths;
    flat_paths.base = "file:name";
    project.paths = &flat_paths;
    project.zap_rows = &.{};
    const flat = try buildSliderSet(arena, project);
    try std.testing.expectEqualStrings("Target", flat.output_path);
    try std.testing.expectEqual(@as(usize, 1), flat.zaps.len);
    for (source_attrs, flat.zaps[0].attrs) |expected_attr, actual_attr| {
        try std.testing.expectEqualStrings(expected_attr.key, actual_attr.key);
        try std.testing.expectEqualStrings(expected_attr.value, actual_attr.value);
    }

    project.identity.flags = .{
        .gen_weights = false,
        .prevent_morph_file = true,
        .keep_zapped_shapes = true,
    };
    const custom_flags = try buildSliderSet(arena, project);
    try std.testing.expectEqual(project.identity.flags, custom_flags.output_flags);
}

test "generatedZapName: 源 zap 与 UBE 滑块重名时稳定递增" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const zap_attrs = [_]osp.Attr{.{ .key = "name", .value = "HideBody" }};
    const source_zaps = [_]osp.OspSlider{.{ .attrs = &zap_attrs, .rows = &.{} }};
    const base_sliders = [_]osp.Slider{.{ .name = "HideBody (UBE)", .attrs = &.{}, .data = null }};

    const name = try generatedZapName(arena, &source_zaps, &base_sliders, "HideBody");
    try std.testing.expectEqualStrings("HideBody (UBE 2)", name);
    try std.testing.expectEqualStrings("HideBody", try generatedZapName(arena, &.{}, &.{}, "HideBody"));

    const attrs = try generatedZapAttrs(arena, name);
    try std.testing.expectEqual(@as(usize, 6), attrs.len);
    try std.testing.expectEqualStrings(name, osp.attrValue(attrs, "name").?);
    try std.testing.expectEqualStrings("true", osp.attrValue(attrs, "zap").?);
    try std.testing.expectEqualStrings("true", osp.attrValue(attrs, "hidden").?);
    try std.testing.expectEqualStrings("100", osp.attrValue(attrs, "small").?);
}

test "Paths.plan: no IO dependency and exact normalized output paths" {
    const a = std.testing.allocator;
    const paths = try Paths.plan(a, .{ .outfit_name = "Test Outfit ", .data_folder = "Data . ", .base = "armor/file:name " }, "__nonexistent_output_root__\\");
    defer paths.deinit(a);
    try std.testing.expectEqualStrings("__nonexistent_output_root__", paths.bs_root);
    try std.testing.expectEqualStrings("Test Outfit", paths.name);
    try std.testing.expectEqualStrings("Data", paths.data_folder);
    try std.testing.expectEqualStrings("Test Outfit", paths.fname);
    try std.testing.expectEqualStrings("armor\\file:name", paths.base);
    try std.testing.expectEqualStrings("__nonexistent_output_root__\\ShapeData\\Data", paths.shape_dir);
    try std.testing.expectEqualStrings("__nonexistent_output_root__\\ShapeData\\Data\\Test Outfit.nif", paths.nif_path);
    try std.testing.expectEqualStrings("__nonexistent_output_root__\\ShapeData\\Data\\Test Outfit.osd", paths.osd_path);
    try std.testing.expectEqualStrings("Test Outfit.osd", paths.osd_name);
}
