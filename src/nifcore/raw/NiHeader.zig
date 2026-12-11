//! nif.xml: NiHeader —— NIF 文件头（文件中的第 0 块）。
//!
//! 文件字段顺序：
//!   Version              u32（Skyrim SE 为 0x14020007）
//!   Endian Type          u8
//!   User Version         u32
//!   Num Blocks           u32
//!   BS Version           u32（Skyrim SE 为 100）
//!   Author               ExportString
//!   Process Script       ExportString
//!   Export Script        ExportString
//!   Num Block Types      u16
//!   Block Types          SizedString[num_block_types]
//!   Block Type Index     BlockTypeIndex[num_blocks]
//!   Block Size           u32[num_blocks]
//!   Num Strings          u32
//!   Max String Length    u32
//!   Strings              SizedString[num_strings]
//!   Num Groups           u32
//!   Groups               u32[num_groups]
//!
//! 变长字段的数量由前置计数字段决定，故以切片表示。
//! 各块起始偏移不在文件里，而是按 Block Size 累加得到，属于派生数据，不放进本类型。
//!

const This = @This();
const std = @import("std");

const ExportString = @import("ExportString.zig");
const SizedString = @import("SizedString.zig");
const BlockTypeIndex = @import("BlockTypeIndex.zig").BlockTypeIndex;

version: u32, // Skyrim SE: 0x14020007
endian_type: u8,
user_version: u32,
num_blocks: u32,
bs_version: u32, // Skyrim SE: 100
author: ExportString,
process_script: ExportString,
export_script: ExportString,
num_block_types: u16,
block_types: []const SizedString,
block_type_index: []const BlockTypeIndex,
block_sizes: []const u32,
num_strings: u32,
max_string_length: u32,
strings: []const []const u8,
num_groups: u32,
groups: []const u32,

pub fn init(allocator: std.mem.Allocator, r: *std.Io.Reader) !This {
    // var r: std.Io.Reader = .fixed(buf);
    // _ = r.takeDelimiterInclusive('\n') catch return error.NifHeaderInvalid;

    var header: This = undefined;
    try readInto(r, &header.version);
    if (header.version != 0x14020007) return error.NifVersionUnsupported;
    try readInto(r, &header.endian_type);
    try readInto(r, &header.user_version);
    try readInto(r, &header.num_blocks);
    if (header.num_blocks > std.math.maxInt(u16)) return error.NifHeaderInvalid;
    try readInto(r, &header.bs_version);
    if (header.bs_version != 100) return error.NotSkyrimSE;

    try readInto(r, &header.author.length);
    header.author.content = try r.take(header.author.length);
    try readInto(r, &header.process_script.length);
    header.process_script.content = try r.take(header.process_script.length);
    try readInto(r, &header.export_script.length);
    header.export_script.content = try r.take(header.export_script.length);

    try readInto(r, &header.num_block_types);

    // 字段声明为 []const T，先用可变局部切片填充，再赋值给 const 字段，
    // 否则 for (... ) |*t| 捕获的是 *const T，无法写入。
    // 所有数组保持为局部变量，在函数成功返回前统一赋值，确保错误路径完整清理。
    const block_types = try allocator.alloc(SizedString, header.num_block_types);
    errdefer allocator.free(block_types);
    for (block_types) |*t| {
        try readInto(r, &t.length);
        t.content = try r.take(t.length);
    }

    const block_type_index = try allocator.alloc(BlockTypeIndex, header.num_blocks);
    errdefer allocator.free(block_type_index);
    for (block_type_index) |*bt| {
        bt.* = @bitCast(try r.takeInt(u16, .little));
        if (bt.block_type >= block_types.len) return error.NifHeaderBlockTypeIndexInvalid;
    }

    const block_sizes = try allocator.alloc(u32, header.num_blocks);
    errdefer allocator.free(block_sizes);
    for (block_sizes) |*s| try readInto(r, s);

    try readInto(r, &header.num_strings);
    try readInto(r, &header.max_string_length);
    const strings = try allocator.alloc([]const u8, header.num_strings);
    errdefer allocator.free(strings);
    for (strings) |*s| s.* = try r.take(try r.takeInt(u32, .little));

    try readInto(r, &header.num_groups);
    const groups = try allocator.alloc(u32, header.num_groups);
    errdefer allocator.free(groups);
    for (groups) |*g| try readInto(r, g);

    // 所有资源成功创建，统一转移所有权到 header
    header.block_types = block_types;
    header.block_type_index = block_type_index;
    header.block_sizes = block_sizes;
    header.strings = strings;
    header.groups = groups;

    return header;
}

pub fn deinit(self: *This, allocator: std.mem.Allocator) void {
    allocator.free(self.block_types);
    allocator.free(self.block_type_index);
    allocator.free(self.block_sizes);
    allocator.free(self.strings);
    allocator.free(self.groups);
}

fn readInto(r: *std.Io.Reader, pd: anytype) !void {
    const P: type = @TypeOf(pd);
    comptime if (@typeInfo(P) != .pointer)
        @compileError("pd ( Pointer Destination ) must be a pointer");
    const C = @typeInfo(P).pointer.child;
    comptime if (@typeInfo(C) != .int and @typeInfo(C) != .float)
        @compileError("readInto only supports integer/float fields, got " ++ @typeName(C));
    const bytes = try r.take(@sizeOf(C));
    pd.* = std.mem.bytesToValue(C, bytes[0..@sizeOf(C)]);
}
