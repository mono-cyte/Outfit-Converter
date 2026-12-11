//! nanoflann 的精确 KNN Zig 封装。
//!
//! Index 创建时复制点集，之后可重复查询。Index 是独占资源，不可复制；
//! 移动后不得再使用原值。Neighbors 由 Zig allocator 持有，生命周期独立于 Index。

const std = @import("std");
const c = @import("nanoflann_c");

pub fn KNN(comptime Scalar: type, comptime dimensions: usize) type {
    if (Scalar != f32 and Scalar != f64)
        @compileError("nanoflann KNN 仅支持 f32 和 f64");
    if (dimensions == 0) @compileError("KNN 维度必须大于零");

    return struct {
        pub const Point = [dimensions]Scalar;
        const scalar_tag = if (Scalar == f32) c.NFLZ_SCALAR_F32 else c.NFLZ_SCALAR_F64;

        pub const InitError = std.mem.Allocator.Error || error{
            EmptyPointSet,
            IndexCreationFailed,
        };

        pub const SearchError = std.mem.Allocator.Error || error{
            ZeroNeighbors,
            ResultSizeOverflow,
            BufferTooSmall,
            SearchFailed,
        };

        pub const Neighbors = struct {
            allocator: std.mem.Allocator,
            k: usize,
            query_count: usize,
            dist: []Scalar,
            idx: []usize,

            pub fn deinit(self: *Neighbors) void {
                self.allocator.free(self.dist);
                self.allocator.free(self.idx);
                self.* = undefined;
            }

            pub fn distAt(self: *const Neighbors, query: usize, i: usize) Scalar {
                return self.dist[query * self.k + i];
            }

            pub fn idxAt(self: *const Neighbors, query: usize, i: usize) usize {
                return self.idx[query * self.k + i];
            }

            /// 所有查询的最近邻距离均值；空查询返回零。
            pub fn meanFirstColumn(self: *const Neighbors) Scalar {
                if (self.query_count == 0) return 0;
                var sum: Scalar = 0;
                for (0..self.query_count) |i| sum += self.distAt(i, 0);
                return sum / @as(Scalar, @floatFromInt(self.query_count));
            }
        };

        pub const Index = struct {
            allocator: std.mem.Allocator,
            points: []Point,
            handle: *c.NflzIndex,

            /// 复制点集并建立精确 KD-tree。点集此后由 Index 持有。
            pub fn init(allocator: std.mem.Allocator, points: []const Point) InitError!Index {
                if (points.len == 0) return error.EmptyPointSet;

                const owned = try allocator.dupe(Point, points);
                errdefer allocator.free(owned);
                const handle = c.nflz_create(scalar_tag, owned.ptr, owned.len, dimensions) orelse
                    return error.IndexCreationFailed;
                return .{
                    .allocator = allocator,
                    .points = owned,
                    .handle = handle,
                };
            }

            pub fn deinit(self: *Index) void {
                c.nflz_destroy(self.handle);
                self.allocator.free(self.points);
                self.* = undefined;
            }

            /// 线程安全契约：`init` 完成后的 `*const Index` 是只读数据结构，
            /// 多个线程可并发调用 `search` / `searchInto`（各自写入独立结果缓冲）。
            /// 对整批查询点返回精确近邻，按距离、原始点下标升序排列。
            pub fn search(
                self: *const Index,
                allocator: std.mem.Allocator,
                queries: []const Point,
                k_requested: usize,
            ) SearchError!Neighbors {
                if (k_requested == 0) return error.ZeroNeighbors;
                const k = @min(k_requested, self.points.len);
                const total = std.math.mul(usize, queries.len, k) catch
                    return error.ResultSizeOverflow;

                const dist = try allocator.alloc(Scalar, total);
                errdefer allocator.free(dist);
                const idx = try allocator.alloc(usize, total);
                errdefer allocator.free(idx);

                _ = try self.searchInto(queries, k_requested, dist, idx);

                return .{
                    .allocator = allocator,
                    .k = k,
                    .query_count = queries.len,
                    .dist = dist,
                    .idx = idx,
                };
            }

            /// 零分配复用调用方缓冲执行批量近邻查询，返回实际每行近邻数 `k`（<= k_requested）。
            /// `out_dist` 与 `out_idx` 长度必须至少为 `queries.len * min(k_requested, self.points.len)`。
            pub fn searchInto(
                self: *const Index,
                queries: []const Point,
                k_requested: usize,
                out_dist: []Scalar,
                out_idx: []usize,
            ) SearchError!usize {
                if (k_requested == 0) return error.ZeroNeighbors;
                const k = @min(k_requested, self.points.len);
                const total = std.math.mul(usize, queries.len, k) catch
                    return error.ResultSizeOverflow;
                if (out_dist.len < total or out_idx.len < total) return error.BufferTooSmall;

                if (queries.len > 0) {
                    if (c.nflz_search(self.handle, queries.ptr, queries.len, k, out_idx.ptr, out_dist.ptr) != 0)
                        return error.SearchFailed;
                }

                for (0..queries.len) |qi| {
                    const row_start = qi * k;
                    const row_dist = out_dist[row_start..][0..k];
                    const row_idx = out_idx[row_start..][0..k];
                    sortRow(row_dist, row_idx);
                    for (row_dist) |*d| d.* = @sqrt(d.*);
                }
                return k;
            }
        };

        fn sortRow(dist: []Scalar, idx: []usize) void {
            for (1..dist.len) |i| {
                var j = i;
                while (j > 0 and lessPair(dist[j], idx[j], dist[j - 1], idx[j - 1])) : (j -= 1) {
                    std.mem.swap(Scalar, &dist[j], &dist[j - 1]);
                    std.mem.swap(usize, &idx[j], &idx[j - 1]);
                }
            }
        }

        fn lessPair(ad: Scalar, ai: usize, bd: Scalar, bi: usize) bool {
            return ad < bd or (ad == bd and ai < bi);
        }
    };
}

const OracleItem = struct {
    dist: f64,
    idx: usize,
};

fn oracleLess(_: void, a: OracleItem, b: OracleItem) bool {
    return a.dist < b.dist or (a.dist == b.dist and a.idx < b.idx);
}

fn expectExact(
    comptime Scalar: type,
    comptime dimensions: usize,
    points: []const [dimensions]Scalar,
    queries: []const [dimensions]Scalar,
    k_requested: usize,
) !void {
    const Tree = KNN(Scalar, dimensions);
    var index = try Tree.Index.init(std.testing.allocator, points);
    defer index.deinit();

    var actual = try index.search(std.testing.allocator, queries, k_requested);
    defer actual.deinit();

    const k = @min(k_requested, points.len);
    try std.testing.expectEqual(k, actual.k);
    try std.testing.expectEqual(queries.len, actual.query_count);
    try std.testing.expectEqual(queries.len * k, actual.idx.len);

    const work = try std.testing.allocator.alloc(OracleItem, points.len);
    defer std.testing.allocator.free(work);

    for (queries, 0..) |query, qi| {
        for (points, 0..) |point, pi| {
            var d2: Scalar = 0;
            inline for (0..dimensions) |axis| {
                const delta = query[axis] - point[axis];
                d2 += delta * delta;
            }
            work[pi] = .{ .dist = @floatCast(d2), .idx = pi };
        }
        std.mem.sort(OracleItem, work, {}, oracleLess);
        for (0..k) |j| {
            try std.testing.expectEqual(work[j].idx, actual.idxAt(qi, j));
            const expected: Scalar = @floatCast(@sqrt(work[j].dist));
            const tolerance: Scalar = if (Scalar == f32) 1e-5 else 1e-12;
            const difference = @abs(expected - actual.distAt(qi, j));
            try std.testing.expect(difference <= tolerance * @max(1, @abs(expected)));
        }
    }
}

test "f64 3D 批量精确查询与 k 裁剪" {
    const points = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 2, 0, 0 },
        .{ 0, 3, 0 },
        .{ 0, 0, 4 },
        .{ 8, 8, 8 },
    };
    const queries = [_][3]f64{
        .{ 1, 0, 0 },
        .{ 0, 2, 1 },
    };
    try expectExact(f64, 3, &points, &queries, 20);
}

test "f32 固定 3D 与运行时二维" {
    const points3 = [_][3]f32{
        .{ 0, 0, 0 },
        .{ 1, 2, 3 },
        .{ -3, 5, 2 },
        .{ 7, 1, -2 },
    };
    const queries3 = [_][3]f32{.{ 0.5, 1, 1 }};
    try expectExact(f32, 3, &points3, &queries3, 3);

    const points2 = [_][2]f32{
        .{ 0, 0 },
        .{ 4, 0 },
        .{ 1, 3 },
    };
    const queries2 = [_][2]f32{.{ 1, 1 }};
    try expectExact(f32, 2, &points2, &queries2, 3);
}

test "f64 运行时四维" {
    const points = [_][4]f64{
        .{ 0, 0, 0, 0 },
        .{ 1, 2, 3, 4 },
        .{ -1, 4, 2, 0 },
    };
    const queries = [_][4]f64{.{ 0, 1, 1, 1 }};
    try expectExact(f64, 4, &points, &queries, 3);
}

test "距离开方且索引可以复用" {
    const Tree = KNN(f64, 3);
    const points = [_][3]f64{.{ 0, 0, 0 }};
    const query = [_][3]f64{.{ 3, 4, 0 }};
    var index = try Tree.Index.init(std.testing.allocator, &points);
    defer index.deinit();

    var first = try index.search(std.testing.allocator, &query, 1);
    defer first.deinit();
    var second = try index.search(std.testing.allocator, &query, 1);
    defer second.deinit();
    try std.testing.expectEqual(@as(f64, 5), first.distAt(0, 0));
    try std.testing.expectEqual(first.idxAt(0, 0), second.idxAt(0, 0));
    try std.testing.expectEqual(first.distAt(0, 0), second.distAt(0, 0));
}

test "等距离与重复点按原始下标确定顺序" {
    const Tree = KNN(f64, 3);
    const points = [_][3]f64{
        .{ -1, 0, 0 },
        .{ 1, 0, 0 },
        .{ 0, 0, 0 },
        .{ -1, 0, 0 },
    };
    const query = [_][3]f64{.{ 0, 0, 0 }};
    var index = try Tree.Index.init(std.testing.allocator, &points);
    defer index.deinit();

    var single = try index.search(std.testing.allocator, &query, 1);
    defer single.deinit();
    try std.testing.expectEqualSlices(usize, &.{2}, single.idx);

    var truncated = try index.search(std.testing.allocator, &query, 3);
    defer truncated.deinit();
    try std.testing.expectEqualSlices(usize, &.{ 2, 0, 1 }, truncated.idx);

    var result = try index.search(std.testing.allocator, &query, 4);
    defer result.deinit();
    try std.testing.expectEqualSlices(usize, &.{ 2, 0, 1, 3 }, result.idx);
}

test "点集由索引拥有且结果生命周期独立" {
    const Tree = KNN(f64, 3);
    var points = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 4, 0, 0 },
    };
    const query = [_][3]f64{.{ 0, 0, 0 }};

    var result: Tree.Neighbors = undefined;
    {
        var index = try Tree.Index.init(std.testing.allocator, &points);
        defer index.deinit();
        points[0][0] = 100;
        result = try index.search(std.testing.allocator, &query, 1);
    }
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), result.idxAt(0, 0));
    try std.testing.expectEqual(@as(f64, 0), result.distAt(0, 0));
}

test "空点集零 k 与空查询" {
    const Tree = KNN(f64, 3);
    try std.testing.expectError(
        error.EmptyPointSet,
        Tree.Index.init(std.testing.allocator, &.{}),
    );

    const points = [_][3]f64{.{ 0, 0, 0 }};
    var index = try Tree.Index.init(std.testing.allocator, &points);
    defer index.deinit();
    try std.testing.expectError(
        error.ZeroNeighbors,
        index.search(std.testing.allocator, &points, 0),
    );

    const queries = [_][3]f64{};
    var result = try index.search(std.testing.allocator, &queries, 1);
    defer result.deinit();
    try std.testing.expectEqual(@as(usize, 0), result.query_count);
    try std.testing.expectEqual(@as(usize, 0), result.idx.len);
    try std.testing.expectEqual(@as(usize, 0), result.dist.len);
}
