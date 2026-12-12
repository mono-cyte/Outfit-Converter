//! Read-only summaries of BodySlide OSP slider sets for source discovery.
//! This module knows the XML protocol only; it does not depend on converter or recipes.

const std = @import("std");
const common = @import("common");
const xml = @import("xml");

/// <SliderSet> 的只读摘要。所有字符串均由 allocator 分配。
pub const SliderSetSummary = struct {
    name: []const u8,
    data_folder: []const u8,
    source_file: []const u8,
    output_path: []const u8,
    output_file: []const u8,
    output_flags: common.OutputFileFlags = .{},
};

/// 读取 OSP 文本中的全部 <SliderSet>。
/// 缺 OutputPath 或 OutputFile 的集合会被丢弃（多为纯身体预设）。
/// 畸形 XML 不报错：读到错误即停止，返回已解析的部分。
/// 返回的所有内存归 allocator；发现层通常传入 arena。
pub fn readSliderSets(allocator: std.mem.Allocator, text: []const u8) ![]SliderSetSummary {
    var sr: xml.Reader.Static = .init(allocator, text, .{ .namespace_aware = false });
    defer sr.deinit();
    const reader = &sr.interface;

    var sets: std.ArrayList(SliderSetSummary) = .empty;
    errdefer sets.deinit(allocator);

    var in_set = false;
    var set_depth: usize = 0;
    var depth: usize = 0;

    var name: []const u8 = "";
    var data_folder: []const u8 = "";
    var source_file: []const u8 = "";
    var output_path: []const u8 = "";
    var output_file: []const u8 = "";
    var output_flags: common.OutputFileFlags = .{};

    while (true) {
        const node = reader.read() catch |err| switch (err) {
            error.MalformedXml, error.ReadFailed => break,
            else => |e| return e,
        };
        switch (node) {
            .eof => break,
            .element_start => {
                depth += 1;
                const elem = reader.elementName();
                if (!in_set) {
                    if (std.mem.eql(u8, elem, "SliderSet")) {
                        in_set = true;
                        set_depth = depth;
                        name = (try attrAlloc(reader, allocator, "name")) orelse "";
                    }
                    continue;
                }
                if (depth != set_depth + 1) continue;
                const is_output_file = std.mem.eql(u8, elem, "OutputFile");
                const target: ?*[]const u8 = if (std.mem.eql(u8, elem, "DataFolder"))
                    &data_folder
                else if (std.mem.eql(u8, elem, "SourceFile"))
                    &source_file
                else if (std.mem.eql(u8, elem, "OutputPath"))
                    &output_path
                else if (is_output_file)
                    &output_file
                else
                    null;
                if (target) |slot| {
                    // 属性必须在 readElementText 推进 reader 之前读取。
                    if (is_output_file) {
                        output_flags = readOutputFileFlags(reader);
                    }
                    const raw = reader.readElementText() catch |err| switch (err) {
                        error.MalformedXml, error.ReadFailed => break,
                        else => |e| return e,
                    };
                    const val = try allocator.dupe(u8, raw);
                    if (slot.*.len > 0) allocator.free(slot.*);
                    slot.* = val;
                    depth -= 1;
                }
            },
            .element_end => {
                const elem = reader.elementName();
                if (in_set and depth == set_depth and std.mem.eql(u8, elem, "SliderSet")) {
                    if (output_path.len > 0 and output_file.len > 0) {
                        try sets.append(allocator, .{
                            .name = name,
                            .data_folder = data_folder,
                            .source_file = source_file,
                            .output_path = output_path,
                            .output_file = output_file,
                            .output_flags = output_flags,
                        });
                    } else {
                        for ([_][]const u8{ name, data_folder, source_file, output_path, output_file }) |s| {
                            if (s.len > 0) allocator.free(s);
                        }
                    }
                    in_set = false;
                    name = "";
                    data_folder = "";
                    source_file = "";
                    output_path = "";
                    output_file = "";
                    output_flags = .{};
                }
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
    }

    return try sets.toOwnedSlice(allocator);
}

/// 读取 `<OutputFile>` 属性；缺省属性按 BodySlide 协议默认值填充。
fn readOutputFileFlags(reader: *xml.Reader) common.OutputFileFlags {
    const defaults: common.OutputFileFlags = .{};
    return .{
        .gen_weights = parseBoolAttr(reader, "GenWeights", defaults.gen_weights),
        .prevent_morph_file = parseBoolAttr(reader, "PreventMorphFile", defaults.prevent_morph_file),
        .keep_zapped_shapes = parseBoolAttr(reader, "KeepZappedShapes", defaults.keep_zapped_shapes),
    };
}

/// 读取布尔 XML 属性；不区分大小写识别 true/false/1/0，缺失或无法识别时返回 default_val。
fn parseBoolAttr(reader: *xml.Reader, key: []const u8, default_val: bool) bool {
    const i = reader.attributeIndex(key) orelse return default_val;
    const raw = reader.attributeValue(i) catch return default_val;
    const val = std.mem.trim(u8, raw, " \t\r\n");
    if (std.ascii.eqlIgnoreCase(val, "true") or std.mem.eql(u8, val, "1")) return true;
    if (std.ascii.eqlIgnoreCase(val, "false") or std.mem.eql(u8, val, "0")) return false;
    return default_val;
}

/// 读取元素属性并复制到 allocator；属性不存在返回 null。
fn attrAlloc(reader: *xml.Reader, allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    const i = reader.attributeIndex(key) orelse return null;
    return try allocator.dupe(u8, try reader.attributeValue(i));
}

test "readSliderSets: parses OutputFile flags and resets between sets" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const doc =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<SliderSetInfo version="1">
        \\    <SliderSet name="SingleHairpin">
        \\        <DataFolder>Hairpin</DataFolder>
        \\        <SourceFile>hairpin.nif</SourceFile>
        \\        <OutputPath>meshes\Armor\Test</OutputPath>
        \\        <OutputFile GenWeights="false" PreventMorphFile="TRUE" KeepZappedShapes="1">hairpin_1</OutputFile>
        \\    </SliderSet>
        \\    <SliderSet name="DefaultArmor">
        \\        <DataFolder>Armor</DataFolder>
        \\        <SourceFile>armor.nif</SourceFile>
        \\        <OutputPath>meshes\Armor\Test</OutputPath>
        \\        <OutputFile>cuirass</OutputFile>
        \\    </SliderSet>
        \\</SliderSetInfo>
    ;

    const sets = try readSliderSets(a, doc);
    try std.testing.expectEqual(@as(usize, 2), sets.len);

    try std.testing.expectEqualStrings("SingleHairpin", sets[0].name);
    try std.testing.expectEqualStrings("hairpin_1", sets[0].output_file);
    try std.testing.expectEqual(common.OutputFileFlags{
        .gen_weights = false,
        .prevent_morph_file = true,
        .keep_zapped_shapes = true,
    }, sets[0].output_flags);

    try std.testing.expectEqualStrings("DefaultArmor", sets[1].name);
    try std.testing.expectEqualStrings("cuirass", sets[1].output_file);
    try std.testing.expectEqual(common.OutputFileFlags{
        .gen_weights = true,
        .prevent_morph_file = false,
        .keep_zapped_shapes = false,
    }, sets[1].output_flags);
}
