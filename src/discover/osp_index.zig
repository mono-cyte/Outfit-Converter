//! OSP → OspRef：每个 <SliderSet> 生成一个引用，不合并变体。
//!
//! 只信任 OSP 自报的字段与源文件是否存在；不做业务排除、不命名。
//! OSP 摘要由独立 osp_read 协议模块解析，发现层不依赖转换器。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fs = foundation.fs;
const fpath = foundation.path;
const log = foundation.log;
const osp_read = @import("osp_read");
const mesh = @import("mesh_index.zig");

/// 扫描目录下全部 *.osp，按文件名排序后逐个解析。返回的引用归 `allocator` 所有。
pub fn scanDir(
    allocator: std.mem.Allocator,
    io: std.Io,
    slider_sets_dir: []const u8,
    shape_data_dir: []const u8,
) ![]const mesh.OspRef {
    const files = try fs.listDirFiles(allocator, io, slider_sets_dir, ".osp");
    defer {
        for (files) |f| allocator.free(f);
        allocator.free(files);
    }

    var refs: std.ArrayList(mesh.OspRef) = .empty;
    errdefer refs.deinit(allocator);
    for (files) |name| {
        const path = try fpath.pathJoin(allocator, &.{ slider_sets_dir, name });
        defer allocator.free(path);
        // 单个 .osp 通常几 KB~几 MB；上限与全项目一致，防畸形文件 OOM。
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(common.MAX_READ)) catch |err| {
            log.warn("osp", "skipping {s}: {s}", .{ name, @errorName(err) });
            continue;
        };
        defer allocator.free(text);
        const parsed = try parseText(allocator, io, name, text, shape_data_dir);
        // 每条引用保留完整 OSP 路径：转换层要按 SliderSet 读取源 zap。
        for (parsed) |*ref| ref.osp_path = try allocator.dupe(u8, path);
        try refs.appendSlice(allocator, parsed);
    }
    return try refs.toOwnedSlice(allocator);
}

/// 解析一段 OSP 文本，返回每个 <SliderSet> 的引用；不做 key 归并也不写入索引。
/// `allocator` 必须比返回引用的使用期更长；canonical_path 在此完成词法规范化。
pub fn parseText(
    allocator: std.mem.Allocator,
    io: std.Io,
    osp_label: []const u8,
    text: []const u8,
    shape_data_dir: []const u8,
) ![]mesh.OspRef {
    const sets = try osp_read.readSliderSets(allocator, text);
    var refs: std.ArrayList(mesh.OspRef) = .empty;
    errdefer refs.deinit(allocator);
    for (sets) |set| {
        if (set.data_folder.len == 0 or
            set.source_file.len == 0 or
            set.output_path.len == 0 or
            set.output_file.len == 0) continue;

        // key_path = OSP 自报 OutputPath\OutputFile；canonicalPath 剥 meshes\ 前缀、规范分隔符、去首尾分隔符，
        // 作为后续 identity + keyFinalize 的输入。
        const src_nif = try fpath.pathJoin(allocator, &.{
            shape_data_dir,
            set.data_folder,
            set.source_file,
        });
        const key_path = try fpath.pathJoin(allocator, &.{ set.output_path, set.output_file });
        const canonical_path = try mesh.canonicalPath(allocator, key_path);
        allocator.free(key_path);

        try refs.append(allocator, .{
            .osp_file = try allocator.dupe(u8, osp_label),
            .set_name = set.name,
            .data_folder = set.data_folder,
            .src_nif = src_nif,
            .output_path = set.output_path,
            .output_file = set.output_file,
            .output_flags = set.output_flags,
            .state = if (fileExists(io, src_nif)) .present else .missing,
            .canonical_path = canonical_path,
        });
    }
    return try refs.toOwnedSlice(allocator);
}

const fileExists = fs.fileExists;

test "osp_index.parseText: propagates OutputFileFlags verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const doc =
        \\<?xml version="1.0" encoding="UTF-8"?>
        \\<SliderSetInfo version="1">
        \\    <SliderSet name="Hairpin">
        \\        <DataFolder>Hairpin</DataFolder>
        \\        <SourceFile>hairpin.nif</SourceFile>
        \\        <OutputPath>meshes\Armor\Acc</OutputPath>
        \\        <OutputFile GenWeights="false" PreventMorphFile="true" KeepZappedShapes="true">hairpin_1</OutputFile>
        \\    </SliderSet>
        \\</SliderSetInfo>
    ;

    const refs = try parseText(a, std.testing.io, "acc.osp", doc, "__nonexistent__");
    try std.testing.expectEqual(@as(usize, 1), refs.len);
    try std.testing.expectEqual(common.OutputFileFlags{
        .gen_weights = false,
        .prevent_morph_file = true,
        .keep_zapped_shapes = true,
    }, refs[0].output_flags);
}
