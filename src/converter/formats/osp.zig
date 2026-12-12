//! BodySlide XML（OSP / SliderGroups）工具：名称清洗、标签解析、OSP 合并写入与分组文件。
//! 从 project.zig 拆出，避免主流程文件继续膨胀；本模块不依赖其它业务模块。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fs = foundation.fs;
const fpath = foundation.path;
const xml = @import("xml");
const osp_read = @import("osp_read");

pub const Attr = struct { key: []const u8, value: []const u8 };

// ------------------------------------------------------------------ OSP 输出结构
// 由 pipeline.zig 组装，osp.zig 用外部 XML 库（Writer）生成最终 OSP 文本。
// 字段顺序即写入顺序，保持与 BodySlide 兼容。

pub const OspShape = struct {
    target: []const u8,
    text: []const u8, // 元素文本（通常等于 target）
    data_folder: ?[]const u8 = null,
    smooth_angle: ?[]const u8 = null,
};

pub const OspData = struct {
    name: []const u8,
    target: []const u8,
    local: bool, // true => 写 local="true"
    text: []const u8, // 元素文本："{osd_name}\\{data}" 或 "{ext}\\{data}"
};

pub const OspSlider = struct {
    attrs: []const Attr, // 原样回写，保持顺序（含 name）
    rows: []const OspData,
};

pub const OspSliderSet = struct {
    name: []const u8,
    data_folder: []const u8,
    source_file: []const u8, // 不含 .nif
    output_path: []const u8,
    output_file: []const u8,
    output_flags: common.OutputFileFlags = .{},
    shapes: []const OspShape,
    sliders: []const OspSlider,
    /// 源 OSP 保留的装备 zap + 生成的 HideBody；每个都是带 zap="true" 的普通 Slider。
    zaps: []const OspSlider = &.{},
};

// ------------------------------------------------------------------ 路径/名称

/// 对应 BodySlide 文件名清洗，直接复用 `foundation.path.sanitizeAsciiSegment` 唯一实现。
pub fn safe(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    return fpath.sanitizeAsciiSegment(allocator, s);
}

/// 按 key 查找属性值（区分大小写），找不到返回 null。
pub fn attrValue(attrs: []const Attr, key: []const u8) ?[]const u8 {
    for (attrs) |a| if (std.mem.eql(u8, a.key, key)) return a.value;
    return null;
}

// ------------------------------------------------------------------ OSP / 分组

/// 写 <bs_dir>/SliderGroups/<group_file>.xml：读回现有成员，追加 new_members，去重排序后写出。
/// <Group> 按 groups 给定顺序逐个写出（不排序组）；文件名由调用者显式给出。
pub fn writeGroup(
    allocator: std.mem.Allocator,
    io: std.Io,
    bs_dir: []const u8,
    group_file: []const u8,
    groups: []const []const u8,
    new_members: []const []const u8,
) !void {
    const safe_group = try fpath.sanitizeSegment(allocator, group_file);
    defer allocator.free(safe_group);
    const file = try std.fmt.allocPrint(allocator, "{s}.xml", .{safe_group});
    defer allocator.free(file);
    const path = try fpath.pathJoin(allocator, &.{ bs_dir, "SliderGroups", file });
    defer allocator.free(path);

    const existing = try readGroupMembers(allocator, io, path);
    defer {
        for (existing) |m| allocator.free(m);
        allocator.free(existing);
    }

    var all: std.ArrayList([]const u8) = .empty;
    defer all.deinit(allocator);
    for (existing) |m| try appendMember(&all, allocator, m);
    for (new_members) |m| try appendMember(&all, allocator, m);
    std.sort.heap([]const u8, all.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);

    var bytes: std.Io.Writer.Allocating = .init(allocator);
    defer bytes.deinit();
    var writer: xml.Writer = .init(allocator, &bytes.writer, .{ .indent = "    ", .namespace_aware = false });
    defer writer.deinit();
    try writer.xmlDeclaration("UTF-8", null);
    try writer.elementStart("SliderGroups");
    for (groups) |g| try writeGroupElement(&writer, g, all.items);
    try writer.elementEnd();
    try writer.eof();

    try fs.writeFileAtomic(allocator, io, path, bytes.written());
}

/// 读取现有 <groups[0]>.xml 的全部 <Member name>；文件不存在或畸形时返回空列表。
/// 返回切片与字符串归 allocator。
fn readGroupMembers(allocator: std.mem.Allocator, io: std.Io, path: []const u8) ![]const []const u8 {
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(common.MAX_READ)) catch return &.{};
    defer allocator.free(text);
    var names: std.ArrayList([]const u8) = .empty;
    errdefer names.deinit(allocator);
    var sr: xml.Reader.Static = .init(allocator, text, .{});
    defer sr.deinit();
    const reader = &sr.interface;
    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof => break,
            .element_start => if (std.mem.eql(u8, reader.elementName(), "Member")) {
                if (reader.attributeIndex("name")) |i| {
                    try names.append(allocator, try reader.attributeValueAlloc(allocator, i));
                }
            },
            else => {},
        }
    }
    return try names.toOwnedSlice(allocator);
}

/// 追加到列表（已存在则跳过）。
fn appendMember(list: *std.ArrayList([]const u8), allocator: std.mem.Allocator, name: []const u8) !void {
    for (list.items) |x| {
        if (std.mem.eql(u8, x, name)) return;
    }
    try list.append(allocator, name);
}

/// 写一个 <Group name=...> 及其全部成员。
fn writeGroupElement(writer: *xml.Writer, name: []const u8, members: []const []const u8) !void {
    try writer.elementStart("Group");
    try writer.attribute("name", name);
    for (members) |m| {
        try writer.elementStart("Member");
        try writer.attribute("name", m);
        try writer.elementEndEmpty();
    }
    try writer.elementEnd();
}

// ------------------------------------------------------------------ OSP 文档生成（外部 XML 库 Writer）

/// 把单个 SliderSet 写入 writer（调用方负责外层 SliderSetInfo）。字段顺序与 BodySlide 一致。
fn writeSliderSet(writer: *xml.Writer, set: OspSliderSet) !void {
    try writer.elementStart("SliderSet");
    try writer.attribute("name", set.name);

    try writer.elementStart("DataFolder");
    try writer.text(set.data_folder);
    try writer.elementEnd();

    try writer.elementStart("SourceFile");
    try writer.text(set.source_file);
    try writer.text(".nif");
    try writer.elementEnd();

    try writer.elementStart("OutputPath");
    try writer.text(set.output_path);
    try writer.elementEnd();

    try writer.elementStart("OutputFile");
    try writer.attribute("GenWeights", boolStr(set.output_flags.gen_weights));
    try writer.attribute("PreventMorphFile", boolStr(set.output_flags.prevent_morph_file));
    try writer.attribute("KeepZappedShapes", boolStr(set.output_flags.keep_zapped_shapes));
    try writer.text(set.output_file);
    try writer.elementEnd();

    for (set.shapes) |sh| {
        try writer.elementStart("Shape");
        try writer.attribute("target", sh.target);
        if (sh.data_folder) |df| try writer.attribute("DataFolder", df);
        if (sh.smooth_angle) |sa| try writer.attribute("SmoothSeamNormalsAngle", sa);
        try writer.text(sh.text);
        try writer.elementEnd();
    }

    for (set.sliders) |sl| try writeOspSlider(writer, sl);
    for (set.zaps) |z| try writeOspSlider(writer, z);

    try writer.elementEnd();
}

fn boolStr(v: bool) []const u8 {
    return if (v) "true" else "false";
}

/// 写一个普通 Slider 或 zap Slider；属性原样写出（zap 与普通滑块共用同一结构）。
fn writeOspSlider(writer: *xml.Writer, slider: OspSlider) !void {
    if (slider.rows.len == 0) return;
    try writer.elementStart("Slider");
    for (slider.attrs) |a| try writer.attribute(a.key, a.value);
    for (slider.rows) |row| {
        try writer.elementStart("Data");
        try writer.attribute("name", row.name);
        try writer.attribute("target", row.target);
        if (row.local) try writer.attribute("local", "true");
        try writer.text(row.text);
        try writer.elementEnd();
    }
    try writer.elementEnd();
}

/// 生成单个 SliderSet 的完整 OSP 文本（一个 OSP 只含一个 SliderSet）。
pub fn buildOspDoc(allocator: std.mem.Allocator, set: OspSliderSet) ![]u8 {
    var bytes: std.Io.Writer.Allocating = .init(allocator);
    defer bytes.deinit();
    var writer: xml.Writer = .init(allocator, &bytes.writer, .{ .indent = "    ", .namespace_aware = false });
    defer writer.deinit();
    try writer.xmlDeclaration("UTF-8", null);
    try writer.elementStart("SliderSetInfo");
    try writer.attribute("version", "1");
    try writeSliderSet(&writer, set);
    try writer.elementEnd();
    try writer.eof();
    return try allocator.dupe(u8, bytes.written());
}

/// 写单个 SliderSet 到 <bs_dir>/SliderSets/<filename>.osp（已存在则覆盖）。返回实际路径。
pub fn writeOspDoc(
    allocator: std.mem.Allocator,
    io: std.Io,
    bs_dir: []const u8,
    filename: []const u8,
    set: OspSliderSet,
) ![]u8 {
    const trimmed_ext = if (filename.len >= 4 and std.ascii.eqlIgnoreCase(filename[filename.len - 4 ..], ".osp"))
        filename[0 .. filename.len - 4]
    else
        filename;
    const safe_name = try safe(allocator, trimmed_ext);
    defer allocator.free(safe_name);
    const final_name = try std.fmt.allocPrint(allocator, "{s}.osp", .{safe_name});
    defer allocator.free(final_name);

    const path = try fpath.pathJoin(allocator, &.{ bs_dir, "SliderSets", final_name });
    errdefer allocator.free(path);

    const text = try buildOspDoc(allocator, set);
    defer allocator.free(text);

    try fs.writeFileAtomic(allocator, io, path, text);
    return path;
}

// ------------------------------------------------------------------ 完整 Slider+Data 读取（转换器用）

/// 一个 <Slider> 的完整定义：属性（保持顺序）+ 首个 <Data name>。
pub const Slider = struct {
    name: []const u8,
    attrs: []Attr,
    data: ?[]const u8,

    pub fn deinit(self: Slider, allocator: std.mem.Allocator) void {
        // 检查 name 是否是 attrs 中某个 value 的别名（readSliderEntry 中 slider_name = val）
        var name_is_alias = false;
        for (self.attrs) |attr| {
            if (attr.value.ptr == self.name.ptr and attr.value.len == self.name.len) {
                name_is_alias = true;
                break;
            }
        }
        if (!name_is_alias) {
            allocator.free(self.name);
        }
        for (self.attrs) |attr| {
            allocator.free(attr.key);
            allocator.free(attr.value);
        }
        allocator.free(self.attrs);
        if (self.data) |d| allocator.free(d);
    }
};

/// 源 OSP 的一个 <Data> 行；zap 保留需要全部行，而不是当前身体滑块只关心的首行。
pub const ZapRow = struct {
    name: []const u8,
    target: []const u8,
    text: []const u8,
};

/// 源 OSP 的一个 <Slider zap="true">；attrs 原样保留（含 name/zap/hidden/zaptoggles）。
pub const ZapSlider = struct {
    attrs: []Attr,
    rows: []const ZapRow,
};

/// `readSliders` 的选择条件：优先按 `set_name` 选 `<SliderSet>`，回落 `folder`（`<DataFolder>`），再回落首个；
/// `<Slider>` 内优先选 `target == target_shape` 的 `<Data>` 行，回落首个 `<Data>`。
pub const SliderQuery = struct {
    folder: []const u8,
    set_name: ?[]const u8 = null,
    target_shape: ?[]const u8 = null,
};

/// 读取一个部件的 SliderSet .osp：按 `query` 匹配目标 `<SliderSet>` 并读出全部 `<Slider>` 及对应 `<Data name>`。
/// 文件不存在或没有 `<SliderSet>` 时返回空切片。返回内存归 allocator。
pub fn readSliders(allocator: std.mem.Allocator, io: std.Io, path: []const u8, query: SliderQuery) ![]const Slider {
    const buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(common.MAX_READ)) catch return &.{};
    defer allocator.free(buf); // 返回的 []Slider 已独立 dupe，不依赖 buf
    return parseSlidersFromText(allocator, buf, query);
}

/// 同上，但直接接受 OSP 文本（便于单元测试）。用外部 XML 库流式解析。
pub fn parseSlidersFromText(allocator: std.mem.Allocator, text: []const u8, query: SliderQuery) ![]const Slider {
    var sr: xml.Reader.Static = .init(allocator, text, .{ .namespace_aware = false });
    defer sr.deinit();
    const reader = &sr.interface;

    var chosen: ?[]const Slider = null;
    var folder_match: ?[]const Slider = null;
    var first: ?[]const Slider = null;
    errdefer {
        if (chosen) |c| freeSliderList(allocator, c);
        if (folder_match) |fm| {
            if (chosen == null or fm.ptr != chosen.?.ptr) freeSliderList(allocator, fm);
        }
        if (first) |f| {
            const alias_c = chosen != null and f.ptr == chosen.?.ptr;
            const alias_fm = folder_match != null and f.ptr == folder_match.?.ptr;
            if (!alias_c and !alias_fm) freeSliderList(allocator, f);
        }
    }

    while (true) {
        const node = reader.read() catch break;
        switch (node) {
            .eof => break,
            .element_start => if (std.mem.eql(u8, reader.elementName(), "SliderSet")) {
                const set_attr = if (reader.attributeIndex("name")) |i|
                    reader.attributeValue(i) catch ""
                else
                    "";
                const set_matched = if (query.set_name) |want|
                    want.len > 0 and std.ascii.eqlIgnoreCase(std.mem.trim(u8, set_attr, " \t\r\n"), want)
                else
                    false;

                const parsed = try parseSliderSetContent(allocator, reader, query.folder, query.target_shape);
                const keep_as_chosen = set_matched or (query.set_name == null and parsed.folder_matched);
                const keep_as_folder = !keep_as_chosen and parsed.folder_matched and folder_match == null;
                const keep_as_first = first == null;

                if (keep_as_first) first = parsed.items;
                if (keep_as_folder) folder_match = parsed.items;
                if (keep_as_chosen) {
                    chosen = parsed.items;
                    break;
                }
                if (!keep_as_first and !keep_as_folder) {
                    freeSliderList(allocator, parsed.items);
                }
            },
            else => {},
        }
    }

    const result = chosen orelse folder_match orelse first orelse return &.{};
    if (folder_match) |fm| {
        if (fm.ptr != result.ptr) freeSliderList(allocator, fm);
    }
    if (first) |f| {
        const alias_fm = folder_match != null and f.ptr == folder_match.?.ptr;
        if (f.ptr != result.ptr and !alias_fm) freeSliderList(allocator, f);
    }
    return result;
}

fn freeSliderList(allocator: std.mem.Allocator, list: []const Slider) void {
    for (list) |slider| slider.deinit(allocator);
    allocator.free(list);
}

const ParsedSet = struct { items: []const Slider, folder_matched: bool };

/// reader 位于 <SliderSet> 的 element_start；读到其结束，收集 DataFolder 匹配与滑块。
fn parseSliderSetContent(
    allocator: std.mem.Allocator,
    reader: *xml.Reader,
    folder: []const u8,
    target_shape: ?[]const u8,
) !ParsedSet {
    var folder_matched = false;
    var list: std.ArrayList(Slider) = .empty;
    errdefer {
        for (list.items) |sl| sl.deinit(allocator);
        list.deinit(allocator);
    }
    while (true) {
        const node = reader.read() catch break;
        switch (node) {
            .element_end => return .{ .items = try list.toOwnedSlice(allocator), .folder_matched = folder_matched },
            .element_start => {
                const name = reader.elementName();
                if (std.mem.eql(u8, name, "DataFolder")) {
                    if (reader.readElementText()) |txt| {
                        if (std.mem.eql(u8, std.mem.trim(u8, txt, " \t\r\n"), folder)) folder_matched = true;
                    } else |_| {}
                } else if (std.mem.eql(u8, name, "Slider")) {
                    if (try readSliderEntry(allocator, reader, target_shape)) |sl| try list.append(allocator, sl);
                } else {
                    reader.skipElement() catch {};
                }
            },
            else => {},
        }
    }
    return .{ .items = try list.toOwnedSlice(allocator), .folder_matched = folder_matched };
}

/// reader 位于 <Slider> 的 element_start；收集属性（保持顺序）与目标形状的 `<Data name>`（无匹配回落首个），读到结束。
/// 没有 name 属性时返回 null（无 name 的 <Slider> 不收集）。
fn readSliderEntry(allocator: std.mem.Allocator, reader: *xml.Reader, target_shape: ?[]const u8) !?Slider {
    const attrs = try readAttrs(allocator, reader);
    errdefer freeAttrs(allocator, attrs);
    const slider_name = attrValue(attrs, "name");
    var first_data: ?[]const u8 = null;
    errdefer if (first_data) |dn| allocator.free(dn);
    var matched_data: ?[]const u8 = null;
    errdefer if (matched_data) |dn| allocator.free(dn);

    while (true) {
        const node = try reader.read();
        switch (node) {
            .element_end => {
                if (slider_name) |name| {
                    const chosen_data = if (matched_data) |md| blk: {
                        if (first_data) |fd| allocator.free(fd);
                        break :blk md;
                    } else first_data;
                    return Slider{ .name = name, .attrs = attrs, .data = chosen_data };
                }
                if (matched_data) |md| allocator.free(md);
                if (first_data) |fd| allocator.free(fd);
                freeAttrs(allocator, attrs);
                return null;
            },
            .element_start => {
                if (std.mem.eql(u8, reader.elementName(), "Data")) {
                    if (reader.attributeIndex("name")) |di| {
                        const target_match = if (target_shape) |want| blk: {
                            if (matched_data != null) break :blk false;
                            const ti = reader.attributeIndex("target") orelse break :blk false;
                            const tv = reader.attributeValue(ti) catch break :blk false;
                            break :blk std.ascii.eqlIgnoreCase(std.mem.trim(u8, tv, " \t\r\n"), want);
                        } else false;
                        if (target_match) {
                            matched_data = try reader.attributeValueAlloc(allocator, di);
                        } else if (first_data == null) {
                            first_data = try reader.attributeValueAlloc(allocator, di);
                        }
                    }
                }
                reader.skipElement() catch {};
            },
            else => {},
        }
    }
}

// ------------------------------------------------------------------ 源工程 zap 读取（保留原装备 zap）

/// 读取一个源 SliderSet 的全部 zap 滑块与全部 Data 行。
/// 按 SliderSet name 精确选择（set_name 为空时取第一个），文件不存在/畸形返回空切片。
/// 与 `readSliders` 的区别：保留所有 Data 行、target/local/text，以及滑块的全部属性。
pub fn readZapSliders(
    allocator: std.mem.Allocator,
    io: std.Io,
    path: []const u8,
    set_name: []const u8,
) ![]const ZapSlider {
    const buf = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(common.MAX_READ)) catch return &.{};
    defer allocator.free(buf);
    return parseZapSlidersFromText(allocator, buf, set_name);
}

/// 从 OSP 文本读取 zap 滑块；外层按 <SliderSet name> 选择。
fn parseZapSlidersFromText(allocator: std.mem.Allocator, text: []const u8, set_name: []const u8) ![]const ZapSlider {
    var sr: xml.Reader.Static = .init(allocator, text, .{ .namespace_aware = false });
    defer sr.deinit();
    const reader = &sr.interface;

    var sliders: std.ArrayList(ZapSlider) = .empty;
    errdefer sliders.deinit(allocator);

    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof => break,
            .element_start => {
                if (!std.mem.eql(u8, reader.elementName(), "SliderSet")) continue;
                const name = if (reader.attributeIndex("name")) |i| try reader.attributeValue(i) else "";
                if (set_name.len > 0 and !std.mem.eql(u8, set_name, name)) {
                    reader.skipElement() catch {};
                    continue;
                }
                try parseZapSetContent(allocator, reader, &sliders);
                break;
            },
            else => {},
        }
    }
    return try sliders.toOwnedSlice(allocator);
}

/// reader 位于选中的 <SliderSet> 开始；收集其中 zap="true" 的 Slider。
fn parseZapSetContent(
    allocator: std.mem.Allocator,
    reader: *xml.Reader,
    out: *std.ArrayList(ZapSlider),
) !void {
    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => return,
            else => |e| return e,
        };
        switch (node) {
            .element_end => return,
            .element_start => {
                if (std.mem.eql(u8, reader.elementName(), "Slider")) {
                    try readZapSlider(allocator, reader, out);
                } else {
                    reader.skipElement() catch {};
                }
            },
            else => {},
        }
    }
}

/// reader 位于 <Slider> 开始；只有 zap="true" 且带 name 的滑块才进入 out。
fn readZapSlider(
    allocator: std.mem.Allocator,
    reader: *xml.Reader,
    out: *std.ArrayList(ZapSlider),
) !void {
    const attrs = try readAttrs(allocator, reader);
    errdefer freeAttrs(allocator, attrs);

    var name: []const u8 = "";
    var is_zap = false;
    for (attrs) |a| {
        if (std.mem.eql(u8, a.key, "name")) name = a.value;
        if (std.mem.eql(u8, a.key, "zap") and std.mem.eql(u8, a.value, "true")) is_zap = true;
    }

    // 非 zap 或无 name：只消费内容，不保留行。
    if (!is_zap or name.len == 0) {
        reader.skipElement() catch {};
        freeAttrs(allocator, attrs);
        return;
    }

    var rows: std.ArrayList(ZapRow) = .empty;
    errdefer rows.deinit(allocator);
    while (true) {
        const node = try reader.read();
        switch (node) {
            .element_end => break,
            .element_start => {
                if (std.mem.eql(u8, reader.elementName(), "Data")) {
                    try rows.append(allocator, try readZapRow(allocator, reader));
                } else {
                    reader.skipElement() catch {};
                }
            },
            else => {},
        }
    }

    try out.append(allocator, .{
        .attrs = attrs,
        .rows = try rows.toOwnedSlice(allocator),
    });
}

/// reader 位于 <Data> 开始；读取 name/target 与元素文本，读到结束。
fn readZapRow(allocator: std.mem.Allocator, reader: *xml.Reader) !ZapRow {
    var name: []const u8 = "";
    var target: []const u8 = "";
    const n = reader.attributeCount();
    for (0..n) |i| {
        const key = reader.attributeName(i);
        if (std.mem.eql(u8, key, "name")) {
            name = try reader.attributeValueAlloc(allocator, i);
        } else if (std.mem.eql(u8, key, "target")) {
            target = try reader.attributeValueAlloc(allocator, i);
        }
    }
    const text = try allocator.dupe(u8, try reader.readElementText());
    return .{ .name = name, .target = target, .text = text };
}

/// 读取当前元素的全部属性（key/value 均复制），保持顺序。
pub fn readAttrs(allocator: std.mem.Allocator, reader: *xml.Reader) ![]Attr {
    const n = reader.attributeCount();
    const attrs = try allocator.alloc(Attr, n);
    var filled: usize = 0;
    errdefer {
        for (attrs[0..filled]) |a| {
            allocator.free(a.key);
            allocator.free(a.value);
        }
        allocator.free(attrs);
    }
    for (0..n) |i| {
        const key = try allocator.dupe(u8, reader.attributeName(i));
        const val = reader.attributeValueAlloc(allocator, i) catch |e| {
            allocator.free(key);
            return e;
        };
        attrs[i] = .{ .key = key, .value = val };
        filled += 1;
    }
    return attrs;
}

/// 释放 readAttrs 的结果。
fn freeAttrs(allocator: std.mem.Allocator, attrs: []Attr) void {
    for (attrs) |a| {
        allocator.free(a.key);
        allocator.free(a.value);
    }
    allocator.free(attrs);
}

test "OSP 名称工具: safe 与属性查找" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try std.testing.expectEqualStrings("A_B_C [D](1)._", try safe(arena, "A/B:C [D](1).*"));
    try std.testing.expectEqualStrings("[UBE] Hood", try safe(arena, "  [UBE] Hood . "));
    try std.testing.expectEqualStrings("CON_", try safe(arena, "CON"));
    try std.testing.expectEqualStrings("_", try safe(arena, " ... "));
    const attrs = [_]Attr{ .{ .key = "name", .value = "A" }, .{ .key = "zap", .value = "true" } };
    try std.testing.expectEqualStrings("A", attrValue(&attrs, "name").?);
    try std.testing.expect(attrValue(&attrs, "Name") == null);
}

test "buildOspDoc/readSliderSets: 纯内存往返并保留 XML 特殊字符" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const shapes = [_]OspShape{.{ .target = "Body", .text = "Body" }};
    const slider_attrs = [_]Attr{.{ .key = "name", .value = "Grow" }};
    const rows = [_]OspData{.{ .name = "Grow", .target = "Body", .local = true, .text = "outfit.osd\\Grow" }};
    const sliders = [_]OspSlider{.{ .attrs = &slider_attrs, .rows = &rows }};
    const set = OspSliderSet{
        .name = "A&B <Outfit>",
        .data_folder = "Folder",
        .source_file = "source",
        .output_path = "meshes\\outfits",
        .output_file = "out1",
        .shapes = &shapes,
        .sliders = &sliders,
    };

    const text = try buildOspDoc(arena, set);
    try std.testing.expect(std.mem.indexOf(u8, text, "&amp;") != null);
    try std.testing.expect(std.mem.indexOf(u8, text, "GenWeights=\"true\"") != null);
    const summaries = try osp_read.readSliderSets(arena, text);
    try std.testing.expectEqual(@as(usize, 1), summaries.len);
    try std.testing.expectEqualStrings("A&B <Outfit>", summaries[0].name);
    try std.testing.expectEqualStrings("Folder", summaries[0].data_folder);
    try std.testing.expectEqualStrings("source.nif", summaries[0].source_file);
    try std.testing.expectEqualStrings("meshes\\outfits", summaries[0].output_path);
    try std.testing.expectEqualStrings("out1", summaries[0].output_file);
    try std.testing.expectEqual(common.OutputFileFlags{}, summaries[0].output_flags);

    var custom_set = set;
    custom_set.output_flags = .{
        .gen_weights = false,
        .prevent_morph_file = true,
        .keep_zapped_shapes = true,
    };
    const custom_text = try buildOspDoc(arena, custom_set);
    try std.testing.expect(std.mem.indexOf(u8, custom_text, "GenWeights=\"false\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, custom_text, "PreventMorphFile=\"true\"") != null);
    try std.testing.expect(std.mem.indexOf(u8, custom_text, "KeepZappedShapes=\"true\"") != null);
    const custom_summaries = try osp_read.readSliderSets(arena, custom_text);
    try std.testing.expectEqual(@as(usize, 1), custom_summaries.len);
    try std.testing.expectEqual(custom_set.output_flags, custom_summaries[0].output_flags);
}
