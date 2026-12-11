//! Read-only summaries of BodySlide OSP slider sets for source discovery.
//! This module knows the XML protocol only; it does not depend on converter or recipes.

const std = @import("std");
const xml = @import("xml");

/// <SliderSet> 的只读摘要。所有字符串均由 allocator 分配。
pub const SliderSetSummary = struct {
    name: []const u8,
    data_folder: []const u8,
    source_file: []const u8,
    output_path: []const u8,
    output_file: []const u8,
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
                const target: ?*[]const u8 = if (std.mem.eql(u8, elem, "DataFolder"))
                    &data_folder
                else if (std.mem.eql(u8, elem, "SourceFile"))
                    &source_file
                else if (std.mem.eql(u8, elem, "OutputPath"))
                    &output_path
                else if (std.mem.eql(u8, elem, "OutputFile"))
                    &output_file
                else
                    null;
                if (target) |slot| {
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
                }
                if (depth > 0) depth -= 1;
            },
            else => {},
        }
    }

    return try sets.toOwnedSlice(allocator);
}

/// 读取元素属性并复制到 allocator；属性不存在返回 null。
fn attrAlloc(reader: *xml.Reader, allocator: std.mem.Allocator, key: []const u8) !?[]const u8 {
    const i = reader.attributeIndex(key) orelse return null;
    return try allocator.dupe(u8, try reader.attributeValue(i));
}
