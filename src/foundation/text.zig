//! 跨项目通用的名称/字符串切片精确查找工具。只依赖 `std`。
//! 模糊/模式匹配统一由 `foundation.regex` 负责。

const std = @import("std");

/// 判断 name 是否已出现在 names 中（区分大小写的精确比较）。不分配内存。
pub fn containsName(names: []const []const u8, name: []const u8) bool {
    return indexOfName(names, name) != null;
}

/// 在名称切片中按完全相同（大小写敏感）查找，返回下标；未命中返回 null。
pub fn indexOfName(names: []const []const u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) return i;
    }
    return null;
}

/// 在骨骼调色板（`[:0]u8` 名字表）中查找位置；未找到返回 null。
pub fn findBonePos(names: []const [:0]u8, name: []const u8) ?usize {
    for (names, 0..) |n, i| {
        if (std.mem.eql(u8, n, name)) return i;
    }
    return null;
}

/// 去重追加：name 不在 list 中时才插入，保持首次出现顺序。
pub fn pushUnique(list: *std.ArrayList([]const u8), allocator: std.mem.Allocator, name: []const u8) !void {
    if (!containsName(list.items, name)) try list.append(allocator, name);
}

/// ASCII 小写化；非 ASCII 字节原样保留。返回 allocator 分配的切片。
pub fn toLowerAscii(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const out = try allocator.alloc(u8, s.len);
    for (s, 0..) |c, i| out[i] = std.ascii.toLower(c);
    return out;
}
