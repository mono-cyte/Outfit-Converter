//! `nifcore`（SkyrimNIF + bodytri）独立子库回归测试根。

const std = @import("std");
const nifcore = @import("nifcore.zig");

const SkyrimNIF = nifcore.skyrimnif;

test "SkyrimNIF: initBorrowed 与 initOwned 拒绝截断/非法头部且零泄漏" {
    const allocator = std.testing.allocator;

    // 1. 空缓冲 / 非法魔数：借用模式失败不释放外部缓冲、零泄漏。
    var bad_buf = [_]u8{ 'N', 'O', 'T', '_', 'N', 'I', 'F', 0 };
    try std.testing.expectError(error.NifHeaderInvalid, SkyrimNIF.initBorrowed(allocator, "bad.nif", &bad_buf));

    // 2. 合法头魔数但截断：返回 EndOfStream，零泄漏。
    var trunc_buf = "Gamebryo File Format, Version 20.2.0.7\n".*;
    try std.testing.expectError(error.EndOfStream, SkyrimNIF.initBorrowed(allocator, "trunc.nif", &trunc_buf));

    // 3. BufferStorage.slice 返回原切片。
    const owned = try allocator.dupe(u8, &bad_buf);
    defer allocator.free(owned);
    const s = SkyrimNIF.BufferStorage{ .owned = owned };
    try std.testing.expectEqual(owned.ptr, s.slice().ptr);
}

test "SkyrimNIF: 最小合法空 NIF 头可由 initBorrowed 与 initOwned 正常打开与释放" {
    const allocator = std.testing.allocator;

    // 构造一个 0 blocks、0 block types、0 strings 的最小 Skyrim SE (20.2.0.7, user=12, bs=100) NIF 头。
    var bytes: std.ArrayList(u8) = .empty;
    defer bytes.deinit(allocator);
    try bytes.appendSlice(allocator, "Gamebryo File Format, Version 20.2.0.7\n");
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 0x14020007))); // version
    try bytes.append(allocator, 1); // little-endian
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 12))); // user version
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 0))); // num blocks
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 100))); // user version 2 (SSE)
    try bytes.append(allocator, 0); // author (ExportString len=0)
    try bytes.append(allocator, 0); // process script (len=0)
    try bytes.append(allocator, 0); // export script (len=0)
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u16, 0))); // num block types
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 0))); // num strings
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 0))); // max string length
    try bytes.appendSlice(allocator, &std.mem.toBytes(@as(u32, 0))); // num groups

    // initBorrowed：deinit 不释放调用方缓冲。
    {
        var borrowed = try SkyrimNIF.initBorrowed(allocator, "empty.nif", bytes.items);
        defer borrowed.deinit();
        try std.testing.expectEqual(@as(usize, 0), borrowed.header.block_offsets.len);
        const shapes = try borrowed.shapes(allocator);
        defer allocator.free(shapes);
        try std.testing.expectEqual(@as(usize, 0), shapes.len);
        try std.testing.expectEqual(@as(?f64, null), try borrowed.lowestPoint(allocator));
    }

    // initOwned：接管堆缓冲并在 deinit 时释放（std.testing.allocator 校验零泄漏）。
    {
        const heap_copy = try allocator.dupe(u8, bytes.items);
        var owned = try SkyrimNIF.initOwned(allocator, "empty.nif", heap_copy);
        defer owned.deinit();
        try std.testing.expectEqual(@as(usize, 0), owned.header.block_offsets.len);
    }
}
