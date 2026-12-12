//! 错误路径资源清理测试：验证各模块在失败场景下正确释放资源。
//!
//! 测试策略：
//! - 使用 testing.allocator 自动检测泄漏
//! - 构造会触发错误的最小输入（空数据、截断数据、无效格式）
//! - 验证函数返回错误后，allocator 统计正常（无泄漏）

const std = @import("std");
const testing = std.testing;
const bvh = @import("algos/bvh.zig");
const geometry = @import("algos/geometry.zig");
const field = @import("algos/field.zig");
const osp = @import("formats/osp.zig");

// ============================================================
// geometry.zig 错误路径测试
// ============================================================

test "geometry.buildSurface: 最小输入（单点无三角）构建与释放" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const verts = try arena.alloc([3]f64, 1);
    verts[0] = .{ 0, 0, 0 };
    const parts = try arena.alloc(geometry.SurfacePart, 1);
    parts[0] = .{ .verts = verts, .tris = &.{} };

    var surface = try geometry.buildSurface(arena, parts);
    defer surface.deinit();

    try testing.expectEqual(@as(usize, 1), surface.verts.len);
    try testing.expectEqual(@as(usize, 0), surface.tris.len);
}

test "geometry.pushOut: 空点集不泄漏" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 构造最小表面
    const verts = try arena.alloc([3]f64, 3);
    verts[0] = .{ 0, 0, 0 };
    verts[1] = .{ 1, 0, 0 };
    verts[2] = .{ 0, 1, 0 };
    const tris = try arena.alloc([3]u32, 1);
    tris[0] = .{ 0, 1, 2 };
    const parts = try arena.alloc(geometry.SurfacePart, 1);
    parts[0] = .{ .verts = verts, .tris = tris };

    var surface = try geometry.buildSurface(arena, parts);
    defer surface.deinit();

    // 空点集推出
    const points: []const [3]f64 = &.{};
    const out = try geometry.pushOut(alloc, &surface, points, 0.1, null);
    defer alloc.free(out);

    try testing.expectEqual(@as(usize, 0), out.len);
}

test "bvh.build: 空三角形列表不泄漏" {
    const alloc = testing.allocator;
    const verts = [_][3]f32{.{ 0, 0, 0 }};
    var tree = try bvh.build(alloc, &verts, &.{});
    defer tree.deinit(alloc);

    try testing.expect(tree.view().isEmpty());
}

// ============================================================
// osp.zig 错误路径测试
// ============================================================

test "osp.Slider.deinit: 独立分配（非别名）正确释放" {
    const alloc = testing.allocator;

    const attrs = try alloc.alloc(osp.Attr, 1);
    attrs[0] = .{
        .key = try alloc.dupe(u8, "hidden"),
        .value = try alloc.dupe(u8, "false"),
    };

    var slider = osp.Slider{
        .name = try alloc.dupe(u8, "TestSlider"),
        .attrs = attrs,
        .data = try alloc.dupe(u8, "LocalData"),
    };

    // deinit 应该释放 name、attrs 及其内容、data
    slider.deinit(alloc);

    // allocator 检查会在 test 结束时自动验证无泄漏
}

test "osp.Slider.deinit: 解析产生的别名（name = attrs[i].value）不重复释放" {
    const alloc = testing.allocator;

    const attrs = try alloc.alloc(osp.Attr, 2);
    const name_str = try alloc.dupe(u8, "TestSlider");
    attrs[0] = .{
        .key = try alloc.dupe(u8, "name"),
        .value = name_str, // name 与 attrs[0].value 共享同一内存
    };
    attrs[1] = .{
        .key = try alloc.dupe(u8, "hidden"),
        .value = try alloc.dupe(u8, "false"),
    };

    var slider = osp.Slider{
        .name = name_str, // 别名：指向 attrs[0].value
        .attrs = attrs,
        .data = try alloc.dupe(u8, "LocalData"),
    };

    // deinit 检测到别名后只释放一次
    slider.deinit(alloc);

    // allocator 检查会在 test 结束时自动验证无泄漏（无双重释放）
}

test "osp.parseSlidersFromText: 首个 SliderSet 匹配时不释放返回值" {
    const alloc = testing.allocator;

    const text =
        \\<?xml version="1.0"?>
        \\<SliderSetInfo version="1">
        \\  <SliderSet name="Test">
        \\    <DataFolder>TestFolder</DataFolder>
        \\    <Slider name="Slider1">
        \\      <Data name="data1">path1</Data>
        \\    </Slider>
        \\  </SliderSet>
        \\</SliderSetInfo>
    ;

    const sliders = try osp.parseSlidersFromText(alloc, text, .{ .folder = "TestFolder" });
    defer {
        for (sliders) |sl| sl.deinit(alloc);
        alloc.free(sliders);
    }

    try testing.expectEqual(@as(usize, 1), sliders.len);
    try testing.expect(std.mem.eql(u8, sliders[0].name, "Slider1"));
}

test "osp.parseSlidersFromText: 后续 SliderSet 匹配时正确释放 first" {
    const alloc = testing.allocator;

    const text =
        \\<?xml version="1.0"?>
        \\<SliderSetInfo version="1">
        \\  <SliderSet name="First">
        \\    <DataFolder>OtherFolder</DataFolder>
        \\    <Slider name="SliderA">
        \\      <Data name="dataA">pathA</Data>
        \\    </Slider>
        \\  </SliderSet>
        \\  <SliderSet name="Matched">
        \\    <DataFolder>TargetFolder</DataFolder>
        \\    <Slider name="SliderB">
        \\      <Data name="dataB">pathB</Data>
        \\    </Slider>
        \\  </SliderSet>
        \\</SliderSetInfo>
    ;

    const sliders = try osp.parseSlidersFromText(alloc, text, .{ .folder = "TargetFolder" });
    defer {
        for (sliders) |sl| sl.deinit(alloc);
        alloc.free(sliders);
    }

    try testing.expectEqual(@as(usize, 1), sliders.len);
    try testing.expect(std.mem.eql(u8, sliders[0].name, "SliderB"));
}

test "osp.parseSlidersFromText: 无匹配时回退到 first" {
    const alloc = testing.allocator;

    const text =
        \\<?xml version="1.0"?>
        \\<SliderSetInfo version="1">
        \\  <SliderSet name="Only">
        \\    <DataFolder>SomeFolder</DataFolder>
        \\    <Slider name="SliderX">
        \\      <Data name="dataX">pathX</Data>
        \\    </Slider>
        \\  </SliderSet>
        \\</SliderSetInfo>
    ;

    const sliders = try osp.parseSlidersFromText(alloc, text, .{ .folder = "NonExistentFolder" });
    defer {
        for (sliders) |sl| sl.deinit(alloc);
        alloc.free(sliders);
    }

    try testing.expectEqual(@as(usize, 1), sliders.len);
    try testing.expect(std.mem.eql(u8, sliders[0].name, "SliderX"));
}

test "osp.parseSlidersFromText: 按 set_name 与 target_shape 精确选择多集合/多形状滑块" {
    const alloc = testing.allocator;

    const text =
        \\<?xml version="1.0"?>
        \\<SliderSetInfo version="1">
        \\  <SliderSet name="SetA">
        \\    <DataFolder>SharedFolder</DataFolder>
        \\    <Slider name="S1"><Data name="A_data" target="ShapeA">a.osd\A_data</Data></Slider>
        \\  </SliderSet>
        \\  <SliderSet name="SetB">
        \\    <DataFolder>SharedFolder</DataFolder>
        \\    <Slider name="S2">
        \\      <Data name="Other_data" target="OtherShape">b.osd\Other_data</Data>
        \\      <Data name="Target_data" target="ShapeB">b.osd\Target_data</Data>
        \\    </Slider>
        \\  </SliderSet>
        \\</SliderSetInfo>
    ;

    const sliders = try osp.parseSlidersFromText(alloc, text, .{
        .folder = "SharedFolder",
        .set_name = "SetB",
        .target_shape = "ShapeB",
    });
    defer {
        for (sliders) |sl| sl.deinit(alloc);
        alloc.free(sliders);
    }

    try testing.expectEqual(@as(usize, 1), sliders.len);
    try testing.expectEqualStrings("S2", sliders[0].name);
    try testing.expectEqualStrings("Target_data", sliders[0].data.?);
}

// ============================================================
// 多阶段分配场景
// ============================================================

test "geometry.buildSurface: 多段拼接后 deinit 正确" {
    const alloc = testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 构造两个段
    const verts1 = try arena.alloc([3]f64, 3);
    verts1[0] = .{ 0, 0, 0 };
    verts1[1] = .{ 1, 0, 0 };
    verts1[2] = .{ 0, 1, 0 };
    const tris1 = try arena.alloc([3]u32, 1);
    tris1[0] = .{ 0, 1, 2 };

    const verts2 = try arena.alloc([3]f64, 3);
    verts2[0] = .{ 2, 0, 0 };
    verts2[1] = .{ 3, 0, 0 };
    verts2[2] = .{ 2, 1, 0 };
    const tris2 = try arena.alloc([3]u32, 1);
    tris2[0] = .{ 0, 1, 2 };

    const parts = try arena.alloc(geometry.SurfacePart, 2);
    parts[0] = .{ .verts = verts1, .tris = tris1 };
    parts[1] = .{ .verts = verts2, .tris = tris2 };

    var surface = try geometry.buildSurface(arena, parts);
    defer surface.deinit();

    // 验证拼接正确
    try testing.expectEqual(@as(usize, 6), surface.verts.len);
    try testing.expectEqual(@as(usize, 2), surface.tris.len);
    // 第二段三角形索引应该偏移 3
    try testing.expectEqual(@as(u32, 3), surface.tris[1][0]);
    try testing.expectEqual(@as(u32, 4), surface.tris[1][1]);
    try testing.expectEqual(@as(u32, 5), surface.tris[1][2]);
}

// ============================================================
// 投影与插值错误路径
// ============================================================

test "field.interp: 空输入返回空结果不泄漏" {
    const alloc = testing.allocator;
    const verts: []const [3]f64 = &.{};
    const tris: []const [3]u32 = &.{};
    const tri_idx: []const u32 = &.{};
    const bary: []const [3]f64 = &.{};

    const result = try field.interp(alloc, verts, tris, tri_idx, bary);
    defer alloc.free(result);

    try testing.expectEqual(@as(usize, 0), result.len);
}
