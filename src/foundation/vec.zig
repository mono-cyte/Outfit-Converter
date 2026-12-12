//! 跨项目通用的 3D f64 点集/向量与数组小工具。只依赖 `std`。

const std = @import("std");

/// 三维点积。
pub fn dot3(a: [3]f64, b: [3]f64) f64 {
    return a[0] * b[0] + a[1] * b[1] + a[2] * b[2];
}

/// 逐分量相加 `a + b`。
pub fn add3(a: [3]f64, b: [3]f64) [3]f64 {
    return .{ a[0] + b[0], a[1] + b[1], a[2] + b[2] };
}

/// 逐分量相减 `a - b`（Zig 的数组不支持 `-` 运算符）。
pub fn sub3(a: [3]f64, b: [3]f64) [3]f64 {
    return .{ a[0] - b[0], a[1] - b[1], a[2] - b[2] };
}

/// 标量数乘 `a * s`。
pub fn mul3(a: [3]f64, s: f64) [3]f64 {
    return .{ a[0] * s, a[1] * s, a[2] * s };
}

/// 三维叉积（右手系）。
pub fn cross3(a: [3]f64, b: [3]f64) [3]f64 {
    return .{
        a[1] * b[2] - a[2] * b[1],
        a[2] * b[0] - a[0] * b[2],
        a[0] * b[1] - a[1] * b[0],
    };
}

/// 三维向量欧氏长度的平方。
pub fn len2(a: [3]f64) f64 {
    return a[0] * a[0] + a[1] * a[1] + a[2] * a[2];
}

/// 返回三维向量的欧几里得长度。
pub fn len3(a: [3]f64) f64 {
    return @sqrt(len2(a));
}

/// 两个三维点之间的欧几里得距离平方。
pub fn distSq3(a: [3]f64, b: [3]f64) f64 {
    const dx = a[0] - b[0];
    const dy = a[1] - b[1];
    const dz = a[2] - b[2];
    return dx * dx + dy * dy + dz * dz;
}

/// 返回两个三维点之间的欧几里得距离。
pub fn dist3(a: [3]f64, b: [3]f64) f64 {
    return @sqrt(distSq3(a, b));
}

/// 判断三维向量三个分量是否全部有限。
pub fn finite3(p: [3]f64) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]);
}

/// 归一化三维向量；近零或非有限时返回 `fallback`。
pub fn normalizeOr(a: [3]f64, fallback: [3]f64) [3]f64 {
    const l = len3(a);
    if (!std.math.isFinite(l) or l <= 1e-12) return fallback;
    return .{ a[0] / l, a[1] / l, a[2] / l };
}

/// 逐元素相加 `a + b`，结果长度取 `a.len`（`b` 必须不短于 `a`）。
/// 返回新分配数组，调用方负责 free。
pub fn addVecs(allocator: std.mem.Allocator, a: []const [3]f64, b: []const [3]f64) ![][3]f64 {
    const out = try allocator.alloc([3]f64, a.len);
    for (a, b, 0..) |p, q, i| out[i] = .{ p[0] + q[0], p[1] + q[1], p[2] + q[2] };
    return out;
}

/// `a + scale * b`。返回新分配数组，调用方负责 free。
pub fn addScaled(allocator: std.mem.Allocator, a: []const [3]f64, b: []const [3]f64, scale: f64) ![][3]f64 {
    const out = try allocator.alloc([3]f64, a.len);
    for (a, b, 0..) |p, q, i| out[i] = .{
        p[0] + scale * q[0],
        p[1] + scale * q[1],
        p[2] + scale * q[2],
    };
    return out;
}

/// 逐元素相减 `a - b`。返回新分配数组，调用方负责 free。
pub fn subVecs(allocator: std.mem.Allocator, a: []const [3]f64, b: []const [3]f64) ![][3]f64 {
    const out = try allocator.alloc([3]f64, a.len);
    for (a, b, 0..) |p, q, i| out[i] = .{ p[0] - q[0], p[1] - q[1], p[2] - q[2] };
    return out;
}

/// 点集的最小 z 值。前置条件：`points` 非空。
pub fn minZ(points: []const [3]f64) f64 {
    var m = points[0][2];
    for (points[1..]) |p| m = @min(m, p[2]);
    return m;
}

/// 点集的最大 z 值。前置条件：`points` 非空。
pub fn maxZ(points: []const [3]f64) f64 {
    var m = points[0][2];
    for (points[1..]) |p| m = @max(m, p[2]);
    return m;
}

/// f64 切片的均值；空切片返回 0。
pub fn meanF64(values: []const f64) f64 {
    if (values.len == 0) return 0;
    var sum: f64 = 0;
    for (values) |v| sum += v;
    return sum / @as(f64, @floatFromInt(values.len));
}

/// 把多段点集首尾拼成一个连续数组（各段仍归调用方所有）。
/// 返回新分配数组，调用方负责 free；parts 为空时返回长度为 0 的数组。
pub fn concatPoints(allocator: std.mem.Allocator, parts: []const []const [3]f64) ![][3]f64 {
    var total: usize = 0;
    for (parts) |p| total += p.len;
    const out = try allocator.alloc([3]f64, total);
    var at: usize = 0;
    for (parts) |p| {
        @memcpy(out[at .. at + p.len], p);
        at += p.len;
    }
    return out;
}

/// 拼接多段三角形索引；调用方需先把各段索引按对应顶点数平移。
/// 返回新分配数组，调用方负责 free。
pub fn concatTris(allocator: std.mem.Allocator, parts: []const []const [3]u32) ![][3]u32 {
    var total: usize = 0;
    for (parts) |p| total += p.len;
    const out = try allocator.alloc([3]u32, total);
    var at: usize = 0;
    for (parts) |p| {
        @memcpy(out[at .. at + p.len], p);
        at += p.len;
    }
    return out;
}

test "foundation.vec: 3D arithmetic, norm and finiteness" {
    try std.testing.expectEqual([3]f64{ 4, 6, 8 }, add3(.{ 1, 2, 3 }, .{ 3, 4, 5 }));
    try std.testing.expectEqual([3]f64{ 2, 4, 6 }, mul3(.{ 1, 2, 3 }, 2));
    try std.testing.expectEqual(@as(f64, 25), len2(.{ 3, 4, 0 }));
    try std.testing.expectApproxEqAbs(@as(f64, 5), dist3(.{ 0, 0, 0 }, .{ 3, 4, 0 }), 1e-12);
    try std.testing.expect(finite3(.{ 1, -2, 0 }));
    try std.testing.expect(!finite3(.{ 1, std.math.nan(f64), 0 }));
    try std.testing.expectEqual([3]f64{ 0, 0, 1 }, normalizeOr(.{ 0, 0, 0 }, .{ 0, 0, 1 }));
    try std.testing.expectEqual([3]f64{ 0.6, 0.8, 0 }, normalizeOr(.{ 3, 4, 0 }, .{ 0, 0, 1 }));
}
