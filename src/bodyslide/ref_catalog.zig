//! BodySlide 参考资产动态目录（纯 BodySlide XML 协议，零体型硬编码）。
//!
//! 扫描 BodySlide 根目录（如 `UBE Conversion references\CalienteTools\Bodyslide`）下的：
//!   1. `RefTemplates\*.xml`（Outfit Studio `<RefTemplates><Template ...>` 注册表）
//!   2. `RefTemplates\**\*.osp` 与 `SliderSets\**\*.osp`（全部 `<SliderSet>` 定义）
//!
//! 从 OSP 自身读取真实的 `<DataFolder>`、`<SourceFile>`（NIF）、`<Shape target>` 与
//! `<Slider><Data>`（OSD），彻底消除「目录名 == 文件名 == 形状名 == 子目录路径」硬编码假设。
//! 用户可自由新增、改名或重组参考模板目录。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fs = foundation.fs;
const fpath = foundation.path;
const xml = @import("xml");

pub const Error = error{
    InvalidReference,
};

/// `RefTemplates\*.xml` 中的一条 `<Template>` 记录。
pub const TemplateEntry = struct {
    /// 显示名（元素文本，已去首尾空白，如 `"11 UBE 2.0 Uni_smoothed_details"`）。
    name: []const u8,
    /// 相对 BodySlide 根目录的 OSP 路径（`sourcefile` 属性）。
    source_file: []const u8,
    /// 目标 `<SliderSet name>`（`set` 属性；可为空）。
    set_name: []const u8,
    /// 目标 NIF 形状名（`shape` 属性；可为空）。
    shape: ?[]const u8,
};

/// 从 `<Slider><Data>` 提取的去重 OSD 引用。
pub const OsdRef = struct {
    target: ?[]const u8,
    rel_path: []const u8,
    local: bool,
};

/// 单个 `.osp` 中一条 `<SliderSet>` 的参考元数据。
pub const ParsedSliderSet = struct {
    name: []const u8,
    data_folder: []const u8,
    source_file: []const u8,
    shapes: []const []const u8,
    osd_refs: []const OsdRef,
};

/// 目录扫描得到的 `.osp` `<SliderSet>` 条目。
pub const SetEntry = struct {
    /// 相对 `bs_root` 的路径（用于与 `<Template sourcefile>` 对齐）。
    osp_rel: []const u8,
    /// 完整磁盘路径。
    osp_path: []const u8,
    /// `.osp` 文件名去扩展名。
    osp_stem: []const u8,
    set: ParsedSliderSet,
};

/// 解析完成的单条 BodySlide 参考资产路径与元数据（字符串归调用方 allocator 所有）。
pub const ResolvedRef = struct {
    /// 命中的逻辑名称（用作 `route.Bundle.id`）。
    id: []const u8,
    /// 完整 NIF 路径（已确认磁盘存在）。
    nif: []const u8,
    /// 完整 OSD 路径（由 OSP `<Data>` 解析或同目录回落；无 OSD 时为 null）。
    osd: ?[]const u8,
    /// 完整 OSP 路径（供 `bundle.loadSegment` 读取滑块定义）。
    osp: []const u8,
    /// 目标 `<SliderSet name>`（供多 SliderSet OSP 精确选择）。
    slider_set: ?[]const u8,
    /// NIF 中的目标形状名（来自 `<Template shape>` 或 `<Shape target>`；空时由 `loadSegment` 取首形状）。
    shape: ?[]const u8,
    /// OSP `<DataFolder>`。
    data_folder: []const u8,
};

/// BodySlide 参考目录快照：`arena` 持有全部扫描字符串，`deinit()` 一次性回收。
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    bs_root: []const u8,
    templates: []const TemplateEntry,
    sets: []const SetEntry,

    /// 扫描 `bs_root` 下的 `RefTemplates\*.xml`、`RefTemplates\**\*.osp`、`SliderSets\**\*.osp`
    /// 以及模板额外指向的 `.osp`。目录不存在时返回空 Catalog。
    pub fn scan(backing: std.mem.Allocator, io: std.Io, bs_root: []const u8) !Catalog {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();

        const root_copy = try a.dupe(u8, bs_root);
        var templates: std.ArrayList(TemplateEntry) = .empty;
        var sets: std.ArrayList(SetEntry) = .empty;
        var scanned_osp_rels: std.ArrayList([]const u8) = .empty;

        // 1. 扫描 RefTemplates\*.xml
        const ref_templates_dir = try fpath.pathJoin(a, &.{ root_copy, "RefTemplates" });
        const xml_files = try fs.listDirFiles(a, io, ref_templates_dir, ".xml");
        for (xml_files) |fname| {
            const full = try fpath.pathJoin(a, &.{ ref_templates_dir, fname });
            const buf = std.Io.Dir.cwd().readFileAlloc(io, full, a, std.Io.Limit.limited(common.MAX_READ)) catch continue;
            const parsed = try parseRefTemplates(a, buf);
            try templates.appendSlice(a, parsed);
        }

        // 2. 递归扫描 RefTemplates\**\*.osp 与 SliderSets\**\*.osp
        for ([_][]const u8{ "RefTemplates", "SliderSets" }) |sub| {
            const sub_dir = try fpath.pathJoin(a, &.{ root_copy, sub });
            const osp_files = try fs.walkDirFiles(a, io, sub_dir, ".osp");
            for (osp_files) |rel_in_sub| {
                const osp_rel = try fpath.pathJoin(a, &.{ sub, rel_in_sub });
                try appendOspFile(a, io, root_copy, osp_rel, &scanned_osp_rels, &sets);
            }
        }

        // 3. 补扫模板 <Template sourcefile> 指向但不在上述两目录内的 .osp
        for (templates.items) |tmpl| {
            if (!hasScannedRel(scanned_osp_rels.items, tmpl.source_file)) {
                try appendOspFile(a, io, root_copy, tmpl.source_file, &scanned_osp_rels, &sets);
            }
        }

        return .{
            .arena = arena,
            .bs_root = root_copy,
            .templates = try templates.toOwnedSlice(a),
            .sets = try sets.toOwnedSlice(a),
        };
    }

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
    }

    /// 按 5 级确定性优先级解析 `query`，结果字符串分配在调用方 `allocator` 中。
    /// 每级内先精确匹配、再 ASCII 大小写不敏感匹配，且仅接受 NIF 存在于磁盘的候选。
    pub fn resolve(self: *const Catalog, allocator: std.mem.Allocator, io: std.Io, query: []const u8) !ResolvedRef {
        const Ctx = struct {
            io: std.Io,
            pub fn exists(ctx: @This(), p: []const u8) bool {
                return fs.fileExists(ctx.io, p);
            }
        };
        return self.resolveWith(allocator, query, Ctx{ .io = io });
    }

    /// 供诊断日志使用：列举本目录下 NIF 存在的全部可用 SliderSet 名称（去重排序）。
    pub fn availableNames(self: *const Catalog, allocator: std.mem.Allocator, io: std.Io) ![]const []const u8 {
        var names: std.ArrayList([]const u8) = .empty;
        errdefer {
            for (names.items) |n| allocator.free(n);
            names.deinit(allocator);
        }
        var tmp = std.heap.ArenaAllocator.init(allocator);
        defer tmp.deinit();
        const ta = tmp.allocator();

        for (self.sets) |entry| {
            const label = if (entry.set.name.len > 0) entry.set.name else entry.osp_stem;
            if (label.len == 0) continue;
            const nif = try buildNifPath(ta, self.bs_root, entry.set);
            if (!fs.fileExists(io, nif)) continue;
            var dup = false;
            for (names.items) |existing| {
                if (std.mem.eql(u8, existing, label)) {
                    dup = true;
                    break;
                }
            }
            if (!dup) try names.append(allocator, try allocator.dupe(u8, label));
        }

        std.sort.heap([]const u8, names.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);
        return try names.toOwnedSlice(allocator);
    }

    /// 可注入文件存在性谓词的纯核心解析函数（便于纯内存单元测试）。
    pub fn resolveWith(
        self: *const Catalog,
        allocator: std.mem.Allocator,
        query: []const u8,
        fs_ctx: anytype,
    ) !ResolvedRef {
        const trimmed = std.mem.trim(u8, query, " \t\r\n");
        if (trimmed.len == 0) return Error.InvalidReference;

        // Tier 1: RefTemplates\*.xml 的 <Template> 显示名
        for ([_]bool{ true, false }) |exact| {
            for (self.templates) |tmpl| {
                if (!nameMatches(tmpl.name, trimmed, exact)) continue;
                if (self.findTemplateSet(tmpl)) |entry| {
                    if (try self.materialize(allocator, entry, tmpl.name, tmpl.shape, fs_ctx)) |res| return res;
                }
            }
        }

        // Tier 2: <SliderSet name>
        for ([_]bool{ true, false }) |exact| {
            for (self.sets) |entry| {
                if (entry.set.name.len == 0 or !nameMatches(entry.set.name, trimmed, exact)) continue;
                if (try self.materialize(allocator, entry, entry.set.name, null, fs_ctx)) |res| return res;
            }
        }

        // Tier 3: .osp 文件名 stem
        for ([_]bool{ true, false }) |exact| {
            for (self.sets) |entry| {
                if (entry.osp_stem.len == 0 or !nameMatches(entry.osp_stem, trimmed, exact)) continue;
                const id = if (entry.set.name.len > 0) entry.set.name else entry.osp_stem;
                if (try self.materialize(allocator, entry, id, null, fs_ctx)) |res| return res;
            }
        }

        // Tier 4: <DataFolder>
        for ([_]bool{ true, false }) |exact| {
            for (self.sets) |entry| {
                if (entry.set.data_folder.len == 0 or !nameMatches(entry.set.data_folder, trimmed, exact)) continue;
                const id = if (entry.set.name.len > 0) entry.set.name else entry.set.data_folder;
                if (try self.materialize(allocator, entry, id, null, fs_ctx)) |res| return res;
            }
        }

        // Tier 5: <Shape target>
        for ([_]bool{ true, false }) |exact| {
            for (self.sets) |entry| {
                for (entry.set.shapes) |sh| {
                    if (!nameMatches(sh, trimmed, exact)) continue;
                    const id = if (entry.set.name.len > 0) entry.set.name else sh;
                    if (try self.materialize(allocator, entry, id, sh, fs_ctx)) |res| return res;
                }
            }
        }

        return Error.InvalidReference;
    }

    fn findTemplateSet(self: *const Catalog, tmpl: TemplateEntry) ?SetEntry {
        // 先找 sourcefile + set 名精确/忽略大小写匹配
        if (tmpl.set_name.len > 0) {
            for ([_]bool{ true, false }) |exact| {
                for (self.sets) |entry| {
                    if (!relPathEql(entry.osp_rel, tmpl.source_file)) continue;
                    if (nameMatches(entry.set.name, tmpl.set_name, exact)) return entry;
                }
            }
        }
        // 未指定 set 或 set 不匹配时，退回该 sourcefile 内的首个 SliderSet
        for (self.sets) |entry| {
            if (relPathEql(entry.osp_rel, tmpl.source_file)) return entry;
        }
        return null;
    }

    fn materialize(
        self: *const Catalog,
        allocator: std.mem.Allocator,
        entry: SetEntry,
        id: []const u8,
        override_shape: ?[]const u8,
        fs_ctx: anytype,
    ) !?ResolvedRef {
        const nif = try buildNifPath(allocator, self.bs_root, entry.set);
        if (!fs_ctx.exists(nif)) {
            allocator.free(nif);
            return null;
        }
        errdefer allocator.free(nif);

        const shape_slice: ?[]const u8 = override_shape orelse if (entry.set.shapes.len > 0) entry.set.shapes[0] else null;
        const osd = try buildOsdPath(allocator, self.bs_root, entry.set, shape_slice, fs_ctx);
        errdefer if (osd) |p| allocator.free(p);

        const id_copy = try allocator.dupe(u8, id);
        errdefer allocator.free(id_copy);
        const osp_copy = try allocator.dupe(u8, entry.osp_path);
        errdefer allocator.free(osp_copy);
        const set_copy: ?[]const u8 = if (entry.set.name.len > 0) try allocator.dupe(u8, entry.set.name) else null;
        errdefer if (set_copy) |s| allocator.free(s);
        const shape_copy: ?[]const u8 = if (shape_slice) |s| try allocator.dupe(u8, s) else null;
        errdefer if (shape_copy) |s| allocator.free(s);
        const folder_copy = try allocator.dupe(u8, entry.set.data_folder);

        return .{
            .id = id_copy,
            .nif = nif,
            .osd = osd,
            .osp = osp_copy,
            .slider_set = set_copy,
            .shape = shape_copy,
            .data_folder = folder_copy,
        };
    }
};

/// 一步扫描并解析 `query`（单次查询便捷入口；返回字符串由 `allocator` 持有）。
pub fn resolve(allocator: std.mem.Allocator, io: std.Io, bs_root: []const u8, query: []const u8) !ResolvedRef {
    var cat = try Catalog.scan(allocator, io, bs_root);
    defer cat.deinit();
    return cat.resolve(allocator, io, query);
}

// ------------------------------------------------------------------ 扫描辅助

fn appendOspFile(
    a: std.mem.Allocator,
    io: std.Io,
    bs_root: []const u8,
    osp_rel: []const u8,
    scanned: *std.ArrayList([]const u8),
    sets: *std.ArrayList(SetEntry),
) !void {
    if (hasScannedRel(scanned.items, osp_rel)) return;
    try scanned.append(a, osp_rel);

    const osp_path = try fpath.pathJoin(a, &.{ bs_root, osp_rel });
    const buf = std.Io.Dir.cwd().readFileAlloc(io, osp_path, a, std.Io.Limit.limited(common.MAX_READ)) catch return;
    const parsed = try parseRefSliderSets(a, buf);
    const stem = stripExt(fpath.baseName(osp_rel), ".osp");
    for (parsed) |s| {
        try sets.append(a, .{
            .osp_rel = osp_rel,
            .osp_path = osp_path,
            .osp_stem = stem,
            .set = s,
        });
    }
}

fn hasScannedRel(list: []const []const u8, rel: []const u8) bool {
    for (list) |existing| {
        if (relPathEql(existing, rel)) return true;
    }
    return false;
}

fn buildNifPath(allocator: std.mem.Allocator, bs_root: []const u8, set: ParsedSliderSet) ![]u8 {
    if (set.data_folder.len > 0) {
        return fpath.pathJoin(allocator, &.{ bs_root, "ShapeData", set.data_folder, set.source_file });
    }
    return fpath.pathJoin(allocator, &.{ bs_root, "ShapeData", set.source_file });
}

fn buildOsdPath(
    allocator: std.mem.Allocator,
    bs_root: []const u8,
    set: ParsedSliderSet,
    target_shape: ?[]const u8,
    fs_ctx: anytype,
) !?[]u8 {
    if (pickOsdRef(set.osd_refs, target_shape)) |ref| {
        if (ref.local and set.data_folder.len > 0) {
            return try fpath.pathJoin(allocator, &.{ bs_root, "ShapeData", set.data_folder, ref.rel_path });
        }
        return try fpath.pathJoin(allocator, &.{ bs_root, "ShapeData", ref.rel_path });
    }
    // OSP 未声明任何 .osd 时，按同目录 <nif_stem>.osd 探测，仅存在时采用。
    const nif_stem = stripExt(fpath.baseName(set.source_file), ".nif");
    if (nif_stem.len == 0) return null;
    const osd_name = try std.fmt.allocPrint(allocator, "{s}.osd", .{nif_stem});
    defer allocator.free(osd_name);
    const candidate = if (set.data_folder.len > 0)
        try fpath.pathJoin(allocator, &.{ bs_root, "ShapeData", set.data_folder, osd_name })
    else
        try fpath.pathJoin(allocator, &.{ bs_root, "ShapeData", osd_name });
    if (fs_ctx.exists(candidate)) return candidate;
    allocator.free(candidate);
    return null;
}

fn pickOsdRef(osd_refs: []const OsdRef, target_shape: ?[]const u8) ?OsdRef {
    if (osd_refs.len == 0) return null;
    if (target_shape) |sh| {
        for ([_]bool{ true, false }) |exact| {
            for (osd_refs) |r| {
                const t = r.target orelse continue;
                if (nameMatches(t, sh, exact)) return r;
            }
        }
    }
    return osd_refs[0];
}

// ------------------------------------------------------------------ 纯内存 XML 解析

/// 解析 `RefTemplates\*.xml` 中的全部 `<Template>` 条目。
pub fn parseRefTemplates(allocator: std.mem.Allocator, text: []const u8) ![]TemplateEntry {
    var sr: xml.Reader.Static = .init(allocator, text, .{ .namespace_aware = false });
    defer sr.deinit();
    const reader = &sr.interface;

    var out: std.ArrayList(TemplateEntry) = .empty;
    errdefer out.deinit(allocator);

    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof => break,
            .element_start => {
                if (!std.mem.eql(u8, reader.elementName(), "Template")) continue;
                const source_file = try attrTrimmedAlloc(reader, allocator, "sourcefile");
                const set_name = try attrTrimmedAlloc(reader, allocator, "set");
                const shape_raw = try attrTrimmedAlloc(reader, allocator, "shape");
                const raw_text = reader.readElementText() catch |err| switch (err) {
                    error.MalformedXml, error.ReadFailed => break,
                    else => |e| return e,
                };
                const name = std.mem.trim(u8, raw_text, " \t\r\n");
                if (name.len > 0 and source_file.len > 0) {
                    try out.append(allocator, .{
                        .name = try allocator.dupe(u8, name),
                        .source_file = source_file,
                        .set_name = set_name,
                        .shape = if (shape_raw.len > 0) shape_raw else null,
                    });
                } else {
                    if (source_file.len > 0) allocator.free(source_file);
                    if (set_name.len > 0) allocator.free(set_name);
                    if (shape_raw.len > 0) allocator.free(shape_raw);
                }
            },
            else => {},
        }
    }
    return try out.toOwnedSlice(allocator);
}

/// 解析单个 `.osp` 文本中的全部 `<SliderSet>` 参考元数据（不要求 `<OutputPath>`/`<OutputFile>`）。
pub fn parseRefSliderSets(allocator: std.mem.Allocator, text: []const u8) ![]ParsedSliderSet {
    var sr: xml.Reader.Static = .init(allocator, text, .{ .namespace_aware = false });
    defer sr.deinit();
    const reader = &sr.interface;

    var sets: std.ArrayList(ParsedSliderSet) = .empty;
    errdefer sets.deinit(allocator);

    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof => break,
            .element_start => {
                if (!std.mem.eql(u8, reader.elementName(), "SliderSet")) continue;
                if (try parseOneSliderSet(allocator, reader)) |s| {
                    try sets.append(allocator, s);
                }
            },
            else => {},
        }
    }
    return try sets.toOwnedSlice(allocator);
}

fn parseOneSliderSet(allocator: std.mem.Allocator, reader: *xml.Reader) !?ParsedSliderSet {
    const name = try attrTrimmedAlloc(reader, allocator, "name");
    var data_folder: []const u8 = "";
    var source_file: []const u8 = "";
    var shapes: std.ArrayList([]const u8) = .empty;
    var osd_refs: std.ArrayList(OsdRef) = .empty;

    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof, .element_end => break,
            .element_start => {
                const elem = reader.elementName();
                if (std.mem.eql(u8, elem, "DataFolder")) {
                    const txt = reader.readElementText() catch break;
                    data_folder = try allocator.dupe(u8, std.mem.trim(u8, txt, " \t\r\n"));
                } else if (std.mem.eql(u8, elem, "SourceFile")) {
                    const txt = reader.readElementText() catch break;
                    source_file = try allocator.dupe(u8, std.mem.trim(u8, txt, " \t\r\n"));
                } else if (std.mem.eql(u8, elem, "Shape")) {
                    const target_attr = try attrTrimmedAlloc(reader, allocator, "target");
                    const txt = reader.readElementText() catch break;
                    const trimmed_txt = std.mem.trim(u8, txt, " \t\r\n");
                    const shape_name = if (target_attr.len > 0)
                        target_attr
                    else if (trimmed_txt.len > 0)
                        try allocator.dupe(u8, trimmed_txt)
                    else
                        "";
                    if (shape_name.len > 0) try shapes.append(allocator, shape_name);
                } else if (std.mem.eql(u8, elem, "Slider")) {
                    try parseSliderOsdRefs(allocator, reader, &osd_refs);
                } else {
                    reader.skipElement() catch {};
                }
            },
            else => {},
        }
    }

    if (source_file.len == 0) return null;
    return .{
        .name = name,
        .data_folder = data_folder,
        .source_file = source_file,
        .shapes = try shapes.toOwnedSlice(allocator),
        .osd_refs = try osd_refs.toOwnedSlice(allocator),
    };
}

fn parseSliderOsdRefs(allocator: std.mem.Allocator, reader: *xml.Reader, out: *std.ArrayList(OsdRef)) !void {
    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => return,
            else => |e| return e,
        };
        switch (node) {
            .eof, .element_end => return,
            .element_start => {
                if (!std.mem.eql(u8, reader.elementName(), "Data")) {
                    reader.skipElement() catch {};
                    continue;
                }
                const target_raw = if (reader.attributeIndex("target")) |i|
                    std.mem.trim(u8, try reader.attributeValue(i), " \t\r\n")
                else
                    "";
                const local = if (reader.attributeIndex("local")) |i|
                    std.ascii.eqlIgnoreCase(std.mem.trim(u8, try reader.attributeValue(i), " \t\r\n"), "true")
                else
                    false;
                // target_raw 借用 reader 缓冲，必须在 readElementText 之前保存/比较；先拷贝短栈缓冲避免悬垂。
                var target_buf: [256]u8 = undefined;
                const target_len = @min(target_raw.len, target_buf.len);
                @memcpy(target_buf[0..target_len], target_raw[0..target_len]);
                const target_tmp = target_buf[0..target_len];

                const txt = reader.readElementText() catch return;
                const trimmed = std.mem.trim(u8, txt, " \t\r\n");
                const osd_part = fpath.splitPath(trimmed).dir;
                if (osd_part.len == 0 or !std.ascii.endsWithIgnoreCase(osd_part, ".osd")) continue;

                // 同 (target, osd_part, local) 去重，避免 200 条滑块重复分配
                var dup = false;
                for (out.items) |existing| {
                    if (existing.local != local) continue;
                    const same_target = if (existing.target) |et|
                        std.mem.eql(u8, et, target_tmp)
                    else
                        target_tmp.len == 0;
                    if (same_target and relPathEql(existing.rel_path, osd_part)) {
                        dup = true;
                        break;
                    }
                }
                if (dup) continue;

                try out.append(allocator, .{
                    .target = if (target_tmp.len > 0) try allocator.dupe(u8, target_tmp) else null,
                    .rel_path = try allocator.dupe(u8, osd_part),
                    .local = local,
                });
            },
            else => {},
        }
    }
}

fn attrTrimmedAlloc(reader: *xml.Reader, allocator: std.mem.Allocator, key: []const u8) ![]const u8 {
    const i = reader.attributeIndex(key) orelse return "";
    const raw = try reader.attributeValue(i);
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return "";
    return try allocator.dupe(u8, trimmed);
}

fn nameMatches(a: []const u8, b: []const u8, exact: bool) bool {
    return if (exact) std.mem.eql(u8, a, b) else std.ascii.eqlIgnoreCase(a, b);
}

fn relPathEql(a: []const u8, b: []const u8) bool {
    const ta = std.mem.trim(u8, a, "\\/");
    const tb = std.mem.trim(u8, b, "\\/");
    if (ta.len != tb.len) return false;
    for (ta, tb) |ca, cb| {
        const na = if (ca == '/') '\\' else std.ascii.toLower(ca);
        const nb = if (cb == '/') '\\' else std.ascii.toLower(cb);
        if (na != nb) return false;
    }
    return true;
}

fn stripExt(name: []const u8, ext: []const u8) []const u8 {
    if (name.len > ext.len and std.ascii.endsWithIgnoreCase(name, ext)) {
        return name[0 .. name.len - ext.len];
    }
    return name;
}

// ------------------------------------------------------------------ 纯内存单元测试

test "ref_catalog: 解析 Uni_everything（形状名 != 目录名）与 5 级名称查找" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const tmpl_xml =
        \\<RefTemplates>
        \\    <Template sourcefile="RefTemplates\CustomDir\UBE 2.0 Uni_everything.osp" set="UBE 2.0 Uni_everything" shape="UBE_Uni_everything">11 UBE 2.0 Uni_smoothed_details</Template>
        \\    <Template sourcefile="RefTemplates\CustomDir\Missing.osp" set="Missing" shape="Missing">Missing Ref</Template>
        \\</RefTemplates>
    ;
    const osp_xml =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<SliderSetInfo version="1">
        \\    <SliderSet name="UBE 2.0 Uni_everything">
        \\        <DataFolder>MyCustomFolder</DataFolder>
        \\        <SourceFile>custom_mesh.nif</SourceFile>
        \\        <Shape target="UBE_Uni_everything">UBE_Uni_everything</Shape>
        \\        <Slider name="BiggerBody_ForOutfits">
        \\            <Data name="UBE_Uni_everythingBiggerBody_ForOutfits" target="UBE_Uni_everything" local="true">custom_morphs.osd\UBE_Uni_everythingBiggerBody_ForOutfits</Data>
        \\        </Slider>
        \\        <Slider name="SecondSlider">
        \\            <Data name="UBE_Uni_everythingSecond" target="UBE_Uni_everything" local="true">custom_morphs.osd\UBE_Uni_everythingSecond</Data>
        \\        </Slider>
        \\    </SliderSet>
        \\</SliderSetInfo>
    ;

    const templates = try parseRefTemplates(a, tmpl_xml);
    const parsed_sets = try parseRefSliderSets(a, osp_xml);
    try std.testing.expectEqual(@as(usize, 2), templates.len);
    try std.testing.expectEqual(@as(usize, 1), parsed_sets.len);
    // 同目标同 OSD 的多条滑块应去重为 1 条 OsdRef
    try std.testing.expectEqual(@as(usize, 1), parsed_sets[0].osd_refs.len);

    const sets = [_]SetEntry{ .{
        .osp_rel = "RefTemplates\\CustomDir\\renamed_file.osp",
        .osp_path = "bs\\RefTemplates\\CustomDir\\renamed_file.osp",
        .osp_stem = "renamed_file",
        .set = parsed_sets[0],
    }, .{
        .osp_rel = "RefTemplates\\CustomDir\\UBE 2.0 Uni_everything.osp",
        .osp_path = "bs\\RefTemplates\\CustomDir\\UBE 2.0 Uni_everything.osp",
        .osp_stem = "UBE 2.0 Uni_everything",
        .set = parsed_sets[0],
    } };

    const cat = Catalog{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .bs_root = "bs",
        .templates = templates,
        .sets = &sets,
    };

    const FakeFs = struct {
        pub fn exists(_: @This(), p: []const u8) bool {
            return std.mem.eql(u8, p, "bs\\ShapeData\\MyCustomFolder\\custom_mesh.nif");
        }
    };

    // Tier 1: RefTemplate 显示名（大小写不敏感）
    const r1 = try cat.resolveWith(a, "11 ube 2.0 uni_smoothed_details", FakeFs{});
    try std.testing.expectEqualStrings("bs\\ShapeData\\MyCustomFolder\\custom_mesh.nif", r1.nif);
    try std.testing.expectEqualStrings("bs\\ShapeData\\MyCustomFolder\\custom_morphs.osd", r1.osd.?);
    try std.testing.expectEqualStrings("UBE_Uni_everything", r1.shape.?);
    try std.testing.expectEqualStrings("UBE 2.0 Uni_everything", r1.slider_set.?);

    // Tier 2: <SliderSet name>
    const r2 = try cat.resolveWith(a, "UBE 2.0 Uni_everything", FakeFs{});
    try std.testing.expectEqualStrings("UBE_Uni_everything", r2.shape.?);
    try std.testing.expectEqualStrings("bs\\ShapeData\\MyCustomFolder\\custom_mesh.nif", r2.nif);

    // Tier 3: 重命名后的 .osp 文件名 stem
    const r3 = try cat.resolveWith(a, "renamed_file", FakeFs{});
    try std.testing.expectEqualStrings("bs\\RefTemplates\\CustomDir\\renamed_file.osp", r3.osp);
    try std.testing.expectEqualStrings("UBE_Uni_everything", r3.shape.?);

    // Tier 4: <DataFolder>
    const r4 = try cat.resolveWith(a, "MyCustomFolder", FakeFs{});
    try std.testing.expectEqualStrings("bs\\ShapeData\\MyCustomFolder\\custom_mesh.nif", r4.nif);

    // Tier 5: <Shape target>
    const r5 = try cat.resolveWith(a, "UBE_Uni_everything", FakeFs{});
    try std.testing.expectEqualStrings("UBE_Uni_everything", r5.shape.?);

    // 缺失 NIF / 未知名称返回 InvalidReference
    try std.testing.expectError(Error.InvalidReference, cat.resolveWith(a, "Missing Ref", FakeFs{}));
    try std.testing.expectError(Error.InvalidReference, cat.resolveWith(a, "NoSuchRef", FakeFs{}));
}

test "ref_catalog: 单 OSP 多 SliderSet 与非本地 OSD 路径解析" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const osp_xml =
        \\<SliderSetInfo version="1">
        \\    <SliderSet name="SetA">
        \\        <DataFolder>SharedFolder</DataFolder>
        \\        <SourceFile>body_a.nif</SourceFile>
        \\        <Shape target="ShapeA">ShapeA</Shape>
        \\        <Slider name="S1"><Data name="D1" target="ShapeA">ExtDir\ext.osd\D1</Data></Slider>
        \\    </SliderSet>
        \\    <SliderSet name="SetB">
        \\        <DataFolder>SharedFolder</DataFolder>
        \\        <SourceFile>body_b.nif</SourceFile>
        \\        <Shape target="ShapeB">ShapeB</Shape>
        \\    </SliderSet>
        \\</SliderSetInfo>
    ;
    const parsed = try parseRefSliderSets(a, osp_xml);
    try std.testing.expectEqual(@as(usize, 2), parsed.len);

    const sets = [_]SetEntry{
        .{ .osp_rel = "RefTemplates\\multi.osp", .osp_path = "bs\\RefTemplates\\multi.osp", .osp_stem = "multi", .set = parsed[0] },
        .{ .osp_rel = "RefTemplates\\multi.osp", .osp_path = "bs\\RefTemplates\\multi.osp", .osp_stem = "multi", .set = parsed[1] },
    };
    const cat = Catalog{
        .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
        .bs_root = "bs",
        .templates = &.{},
        .sets = &sets,
    };
    const FakeFs = struct {
        pub fn exists(_: @This(), p: []const u8) bool {
            return std.mem.eql(u8, p, "bs\\ShapeData\\SharedFolder\\body_a.nif") or
                std.mem.eql(u8, p, "bs\\ShapeData\\SharedFolder\\body_b.nif") or
                std.mem.eql(u8, p, "bs\\ShapeData\\SharedFolder\\body_b.osd");
        }
    };

    const ra = try cat.resolveWith(a, "SetA", FakeFs{});
    try std.testing.expectEqualStrings("bs\\ShapeData\\ExtDir\\ext.osd", ra.osd.?);
    try std.testing.expectEqualStrings("ShapeA", ra.shape.?);
    try std.testing.expectEqualStrings("SetA", ra.slider_set.?);

    // SetB 无 <Slider> 声明，回落同目录 <nif_stem>.osd
    const rb = try cat.resolveWith(a, "SetB", FakeFs{});
    try std.testing.expectEqualStrings("bs\\ShapeData\\SharedFolder\\body_b.osd", rb.osd.?);
    try std.testing.expectEqualStrings("ShapeB", rb.shape.?);
    try std.testing.expectEqualStrings("SetB", rb.slider_set.?);
}
