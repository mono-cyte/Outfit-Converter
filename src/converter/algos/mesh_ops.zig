//! 统一网格拓扑与接缝原语：CSR 边邻接、空间哈希接缝焊接、数据保真平滑核。
//! 全仓唯一权威实现，供 `clipping_fix`、`slider`、`shoe`、`geometry`、`foot` 共同复用。

const std = @import("std");
const vec = @import("foundation").vec;

/// 接缝焊接距离：作者模型以「边界重合」拼接多块壳体，重合顶点间距为 0；
/// 1e-3 远小于任何真实几何间距，只用于识别原始接缝。
pub const SEAM_WELD_EPS: f64 = 1e-3;

/// 三角形边的 CSR 邻接：offsets + neighbors。每个顶点的邻居按三角形扫描顺序排列
/// （共享边保留重复项），保证传播与平滑结果确定。
pub const EdgeAdjacency = struct {
    offsets: []u32,
    neighbors: []u32,

    pub fn build(allocator: std.mem.Allocator, n: usize, tris: []const [3]u32) !EdgeAdjacency {
        const offsets = try allocator.alloc(u32, n + 1);
        errdefer allocator.free(offsets);
        @memset(offsets, 0);
        for (tris) |t| {
            for (0..3) |k| {
                const a = t[k];
                if (a >= n) continue;
                const b = t[(k + 1) % 3];
                const c = t[(k + 2) % 3];
                if (b < n) offsets[a + 1] += 1;
                if (c < n) offsets[a + 1] += 1;
            }
        }
        for (1..n + 1) |i| offsets[i] += offsets[i - 1];

        const neighbors = try allocator.alloc(u32, offsets[n]);
        errdefer allocator.free(neighbors);
        const cursor = try allocator.alloc(u32, n);
        defer allocator.free(cursor);
        for (0..n) |i| cursor[i] = offsets[i];
        for (tris) |t| {
            for (0..3) |k| {
                const a = t[k];
                if (a >= n) continue;
                const b = t[(k + 1) % 3];
                const c = t[(k + 2) % 3];
                if (b < n) {
                    neighbors[cursor[a]] = b;
                    cursor[a] += 1;
                }
                if (c < n) {
                    neighbors[cursor[a]] = c;
                    cursor[a] += 1;
                }
            }
        }
        return .{ .offsets = offsets, .neighbors = neighbors };
    }

    pub fn deinit(self: *const EdgeAdjacency, allocator: std.mem.Allocator) void {
        allocator.free(self.offsets);
        allocator.free(self.neighbors);
    }
};

// ------------------------------------------------------------------ 空间哈希接缝焊接

const WeldCell = struct { x: i64, y: i64, z: i64 };

fn weldCell(p: [3]f64, eps: f64) ?WeldCell {
    var cell: [3]i64 = undefined;
    for (p, 0..) |coord, axis| {
        if (!std.math.isFinite(coord)) return null;
        const scaled = @floor(coord / eps);
        if (scaled <= @as(f64, @floatFromInt(std.math.minInt(i64) + 1)) or
            scaled >= @as(f64, @floatFromInt(std.math.maxInt(i64) - 1))) return null;
        cell[axis] = @intFromFloat(scaled);
    }
    return .{ .x = cell[0], .y = cell[1], .z = cell[2] };
}

const WeldCellContext = struct {
    pub fn hash(_: @This(), cell: WeldCell) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(std.mem.asBytes(&cell.x));
        h.update(std.mem.asBytes(&cell.y));
        h.update(std.mem.asBytes(&cell.z));
        return h.final();
    }
    pub fn eql(_: @This(), x: WeldCell, y: WeldCell) bool {
        return x.x == y.x and x.y == y.y and x.z == y.z;
    }
};

const WeldHeadMap = std.HashMap(WeldCell, u32, WeldCellContext, 80);
const NO_NEXT: u32 = std.math.maxInt(u32);

fn weldRoot(parent: []u32, start: u32) u32 {
    var index = start;
    while (parent[index] != index) {
        parent[index] = parent[parent[index]];
        index = parent[index];
    }
    return index;
}

fn weldUnion(parent: []u32, a: u32, b: u32) void {
    const ra = weldRoot(parent, a);
    const rb = weldRoot(parent, b);
    if (ra != rb) parent[rb] = ra;
}

/// 为 `verts` 中距离严格小于 `eps` 的重合顶点构建并查集代表下标（路径压缩后每个槽位直接存根节点）。
/// - `movable` 非空时，不可动顶点不参与合并（保持自身为根）。
/// 内部使用侵入式链表 `head + next`，消除每网格单元的独立堆分配。
/// 调用方负责释放返回的切片。
pub fn buildWeldGroups(
    allocator: std.mem.Allocator,
    verts: []const [3]f64,
    eps: f64,
    movable: ?[]const bool,
) ![]u32 {
    const n = verts.len;
    if (movable) |mv| if (mv.len < n) return error.MaskLengthMismatch;

    const parent = try allocator.alloc(u32, n);
    errdefer allocator.free(parent);
    for (parent, 0..) |*slot, i| slot.* = @intCast(i);
    if (n < 2 or !std.math.isFinite(eps) or eps <= 0) return parent;

    var active_count: usize = 0;
    if (movable) |mv| {
        for (mv[0..n]) |m| {
            if (m) active_count += 1;
        }
        if (active_count < 2) return parent;
    } else {
        active_count = n;
    }

    var heads = WeldHeadMap.init(allocator);
    defer heads.deinit();
    try heads.ensureTotalCapacity(@intCast(@min(active_count, std.math.maxInt(u32))));

    const next = try allocator.alloc(u32, n);
    defer allocator.free(next);
    const cells_of = try allocator.alloc(?WeldCell, n);
    defer allocator.free(cells_of);
    const eps2 = eps * eps;

    for (0..n) |i| {
        if (movable) |mv| if (!mv[i]) {
            cells_of[i] = null;
            next[i] = NO_NEXT;
            continue;
        };
        const cell = weldCell(verts[i], eps);
        cells_of[i] = cell;
        if (cell) |c| {
            const entry = try heads.getOrPut(c);
            if (entry.found_existing) {
                next[i] = entry.value_ptr.*;
                entry.value_ptr.* = @intCast(i);
            } else {
                next[i] = NO_NEXT;
                entry.value_ptr.* = @intCast(i);
            }
        } else {
            next[i] = NO_NEXT;
        }
    }

    for (0..n) |i| {
        const center = cells_of[i] orelse continue;
        for ([_]i64{ -1, 0, 1 }) |dx| for ([_]i64{ -1, 0, 1 }) |dy| for ([_]i64{ -1, 0, 1 }) |dz| {
            const candidate_cell = WeldCell{
                .x = center.x + dx,
                .y = center.y + dy,
                .z = center.z + dz,
            };
            var other = heads.get(candidate_cell) orelse continue;
            while (other != NO_NEXT) : (other = next[other]) {
                if (other <= i) continue;
                if (vec.distSq3(verts[i], verts[other]) >= eps2) continue;
                weldUnion(parent, @intCast(i), other);
            }
        };
    }

    for (0..n) |i| {
        parent[i] = weldRoot(parent, @intCast(i));
    }
    return parent;
}

/// 把 `disp` 中在 `verts` 里位置重合（< SEAM_WELD_EPS）的可动顶点位移取平均，
/// 避免同一接缝两侧位移不同产生裂缝。`movable` 为 null 表示全部可动；
/// 不可动顶点既不做源也不被改写。
pub fn weldSeams(
    allocator: std.mem.Allocator,
    verts: []const [3]f64,
    disp: [][3]f64,
    movable: ?[]const bool,
) !void {
    const n = @min(verts.len, disp.len);
    if (n < 2) return;

    // 快速路径：当 `movable` 仅覆盖少量活跃顶点时，压缩到紧凑活跃集避免全网分配。
    if (movable) |mv| {
        if (mv.len < n) return error.MaskLengthMismatch;
        var active_count: usize = 0;
        for (mv[0..n]) |m| if (m) {
            active_count += 1;
        };
        if (active_count < 2) return;
        if (active_count * 4 < n) {
            const active_idx = try allocator.alloc(u32, active_count);
            defer allocator.free(active_idx);
            const active_verts = try allocator.alloc([3]f64, active_count);
            defer allocator.free(active_verts);
            var k: usize = 0;
            for (0..n) |i| {
                if (!mv[i]) continue;
                active_idx[k] = @intCast(i);
                active_verts[k] = verts[i];
                k += 1;
            }
            const groups = try buildWeldGroups(allocator, active_verts, SEAM_WELD_EPS, null);
            defer allocator.free(groups);

            const sums = try allocator.alloc([3]f64, active_count);
            defer allocator.free(sums);
            const counts = try allocator.alloc(u32, active_count);
            defer allocator.free(counts);
            @memset(sums, .{ 0, 0, 0 });
            @memset(counts, 0);

            for (0..active_count) |ak| {
                const root = groups[ak];
                const d = disp[active_idx[ak]];
                sums[root][0] += d[0];
                sums[root][1] += d[1];
                sums[root][2] += d[2];
                counts[root] += 1;
            }
            for (0..active_count) |ak| {
                const root = groups[ak];
                const count = counts[root];
                if (count < 2) continue;
                const inv = 1.0 / @as(f64, @floatFromInt(count));
                disp[active_idx[ak]] = .{ sums[root][0] * inv, sums[root][1] * inv, sums[root][2] * inv };
            }
            return;
        }
    }

    const groups = try buildWeldGroups(
        allocator,
        verts[0..n],
        SEAM_WELD_EPS,
        if (movable) |mv| mv[0..n] else null,
    );
    defer allocator.free(groups);

    const sums = try allocator.alloc([3]f64, n);
    defer allocator.free(sums);
    const counts = try allocator.alloc(u32, n);
    defer allocator.free(counts);
    @memset(sums, .{ 0, 0, 0 });
    @memset(counts, 0);

    for (0..n) |i| {
        if (movable) |mv| if (!mv[i]) continue;
        const root = groups[i];
        sums[root][0] += disp[i][0];
        sums[root][1] += disp[i][1];
        sums[root][2] += disp[i][2];
        counts[root] += 1;
    }
    for (0..n) |i| {
        if (movable) |mv| if (!mv[i]) continue;
        const root = groups[i];
        const count = counts[root];
        if (count < 2) continue;
        const inv = 1.0 / @as(f64, @floatFromInt(count));
        disp[i] = .{ sums[root][0] * inv, sums[root][1] * inv, sums[root][2] * inv };
    }
}

// ------------------------------------------------------------------ 数据保真平滑核

pub const SmoothFieldOptions = struct {
    iters: usize = 6,
    data_weight: f64 = 4.0,
    /// 可选直接穿入顶点标记：开启 `direct_min_ratio > 0` 时保留至少该比例原幅值，防止平滑拉回体内。
    direct: ?[]const bool = null,
    direct_min_ratio: f64 = 0.0,
};

/// CSR 边邻接上的数据保真调和平滑：`delta_i ← (wd_i·orig_i + Σ_j delta_j) / (wd_i + deg_i)`。
/// `eligible`/`movable` 为 null 时视为全 true；孤立可动顶点保留原值，不可动与非活跃顶点作为零锚。
pub fn smoothField(
    allocator: std.mem.Allocator,
    adj: EdgeAdjacency,
    disp: [][3]f64,
    eligible: ?[]const bool,
    movable: ?[]const bool,
    weight: []const f64,
    opts: SmoothFieldOptions,
) !void {
    const n = disp.len;
    if (n == 0 or opts.iters == 0) return;
    const orig = try allocator.dupe([3]f64, disp);
    defer allocator.free(orig);
    const acc = try allocator.alloc([3]f64, n);
    defer allocator.free(acc);
    const cnt = try allocator.alloc(f64, n);
    defer allocator.free(cnt);
    const active_neighbors = try allocator.alloc(usize, n);
    defer allocator.free(active_neighbors);

    for (0..opts.iters) |_| {
        @memset(acc, .{ 0, 0, 0 });
        @memset(cnt, 0);
        @memset(active_neighbors, 0);
        for (0..n) |i| {
            if (eligible) |el| if (!el[i]) continue;
            if (movable) |mv| if (!mv[i]) continue;
            var at: usize = adj.offsets[i];
            const end: usize = adj.offsets[i + 1];
            while (at < end) : (at += 1) {
                const b = adj.neighbors[at];
                acc[i][0] += disp[b][0];
                acc[i][1] += disp[b][1];
                acc[i][2] += disp[b][2];
                cnt[i] += 1;
                if (movable == null or movable.?[b]) active_neighbors[i] += 1;
            }
        }
        for (0..n) |i| {
            if (eligible) |el| if (!el[i]) continue;
            if (movable) |mv| if (!mv[i]) continue;
            if (cnt[i] == 0 or active_neighbors[i] == 0) continue;
            const wd = opts.data_weight * weight[i];
            const den = wd + cnt[i];
            if (!std.math.isFinite(den) or den <= 0) continue;
            var blended = [3]f64{
                (wd * orig[i][0] + acc[i][0]) / den,
                (wd * orig[i][1] + acc[i][1]) / den,
                (wd * orig[i][2] + acc[i][2]) / den,
            };
            if (opts.direct) |dir| {
                if (dir[i] and opts.direct_min_ratio > 0) {
                    const orig_len = vec.len3(orig[i]);
                    const min_len = orig_len * opts.direct_min_ratio;
                    const cur_len = vec.len3(blended);
                    if (orig_len > 1e-4 and cur_len < min_len) {
                        blended = if (cur_len > 1e-9)
                            vec.mul3(blended, min_len / cur_len)
                        else
                            vec.mul3(orig[i], opts.direct_min_ratio);
                    }
                }
            }
            disp[i] = blended;
        }
    }
}

/// 对逐顶点三维位移做均匀拉普拉斯平滑：每轮 d = 0.5·d + 0.5·mean(邻点 d)。
pub fn smoothDisplacement(
    allocator: std.mem.Allocator,
    disp: [][3]f64,
    tris: []const [3]u32,
    iterations: usize,
) !void {
    const n = disp.len;
    if (n == 0 or tris.len == 0 or iterations == 0) return;

    const adj = try EdgeAdjacency.build(allocator, n, tris);
    defer adj.deinit(allocator);
    const acc = try allocator.alloc([3]f64, n);
    defer allocator.free(acc);

    for (0..iterations) |_| {
        @memset(acc, .{ 0, 0, 0 });
        for (0..n) |i| {
            const start: usize = adj.offsets[i];
            const end: usize = adj.offsets[i + 1];
            if (start == end) continue;
            var sum = [3]f64{ 0, 0, 0 };
            for (adj.neighbors[start..end]) |b| {
                sum[0] += disp[b][0];
                sum[1] += disp[b][1];
                sum[2] += disp[b][2];
            }
            const inv = 1.0 / @as(f64, @floatFromInt(end - start));
            acc[i] = .{
                0.5 * (disp[i][0] + sum[0] * inv),
                0.5 * (disp[i][1] + sum[1] * inv),
                0.5 * (disp[i][2] + sum[2] * inv),
            };
        }
        for (0..n) |i| {
            if (adj.offsets[i] != adj.offsets[i + 1]) disp[i] = acc[i];
        }
    }
}

// ------------------------------------------------------------------ 几何开放边界检测

/// 网格几何开放边界（如人体颈口/腕口/踝口），按 `SEAM_WELD_EPS` 焊接重合点以忽略 UV 接缝。
pub const OpenBoundary = struct {
    /// 每个三角形的开放边界边掩码：bit 0 = (t[0], t[1])，bit 1 = (t[1], t[2])，bit 2 = (t[2], t[0])。
    tri_edge_mask: []u8,
    /// 顶点（及其焊接重合点）是否位于任意几何开放边界边上。
    vert_on_boundary: []bool,

    const BOUNDARY_BARY_EPS: f64 = 1e-3;

    fn edgeKey(a: u32, b: u32) u64 {
        const lo: u64 = @min(a, b);
        const hi: u64 = @max(a, b);
        return (lo << 32) | hi;
    }

    pub fn build(allocator: std.mem.Allocator, verts: []const [3]f64, tris: []const [3]u32) !OpenBoundary {
        return buildWithEps(allocator, verts, tris, SEAM_WELD_EPS);
    }

    pub fn buildWithEps(allocator: std.mem.Allocator, verts: []const [3]f64, tris: []const [3]u32, eps: f64) !OpenBoundary {
        const tri_edge_mask = try allocator.alloc(u8, tris.len);
        errdefer allocator.free(tri_edge_mask);
        @memset(tri_edge_mask, 0);

        const vert_on_boundary = try allocator.alloc(bool, verts.len);
        errdefer allocator.free(vert_on_boundary);
        @memset(vert_on_boundary, false);

        if (verts.len == 0 or tris.len == 0) {
            return .{ .tri_edge_mask = tri_edge_mask, .vert_on_boundary = vert_on_boundary };
        }

        const canon = try buildWeldGroups(allocator, verts, eps, null);
        defer allocator.free(canon);

        var edge_counts = std.AutoHashMap(u64, u32).init(allocator);
        defer edge_counts.deinit();
        try edge_counts.ensureTotalCapacity(@intCast(@min(tris.len * 3, std.math.maxInt(u32))));

        for (tris) |t| {
            if (t[0] >= verts.len or t[1] >= verts.len or t[2] >= verts.len) continue;
            const c = [3]u32{ canon[t[0]], canon[t[1]], canon[t[2]] };
            const edges = [3][2]u32{ .{ c[0], c[1] }, .{ c[1], c[2] }, .{ c[2], c[0] } };
            for (edges) |e| {
                if (e[0] == e[1]) continue;
                const entry = try edge_counts.getOrPut(edgeKey(e[0], e[1]));
                if (entry.found_existing) entry.value_ptr.* += 1 else entry.value_ptr.* = 1;
            }
        }

        const canon_boundary = try allocator.alloc(bool, verts.len);
        defer allocator.free(canon_boundary);
        @memset(canon_boundary, false);

        for (tris, 0..) |t, ti| {
            if (t[0] >= verts.len or t[1] >= verts.len or t[2] >= verts.len) continue;
            const c = [3]u32{ canon[t[0]], canon[t[1]], canon[t[2]] };
            const edges = [3][2]u32{ .{ c[0], c[1] }, .{ c[1], c[2] }, .{ c[2], c[0] } };
            var mask: u8 = 0;
            for (edges, 0..) |e, ei| {
                if (e[0] == e[1]) continue;
                if (edge_counts.get(edgeKey(e[0], e[1])) == 1) {
                    mask |= @as(u8, 1) << @intCast(ei);
                    canon_boundary[e[0]] = true;
                    canon_boundary[e[1]] = true;
                }
            }
            tri_edge_mask[ti] = mask;
        }

        for (0..verts.len) |i| vert_on_boundary[i] = canon_boundary[canon[i]];
        return .{ .tri_edge_mask = tri_edge_mask, .vert_on_boundary = vert_on_boundary };
    }

    pub fn deinit(self: *const OpenBoundary, allocator: std.mem.Allocator) void {
        allocator.free(self.tri_edge_mask);
        allocator.free(self.vert_on_boundary);
    }

    /// 投影点 `(tri_index, bary)` 是否落在网格的几何开放边界边或开放边界顶点上。
    pub fn hitsBoundary(self: *const OpenBoundary, tri_index: usize, tri: [3]u32, bary: [3]f64) bool {
        if (tri_index >= self.tri_edge_mask.len) return false;
        const mask = self.tri_edge_mask[tri_index];
        if ((mask & 1) != 0 and bary[2] <= BOUNDARY_BARY_EPS) return true;
        if ((mask & 2) != 0 and bary[0] <= BOUNDARY_BARY_EPS) return true;
        if ((mask & 4) != 0 and bary[1] <= BOUNDARY_BARY_EPS) return true;
        inline for (0..3) |k| {
            if (bary[k] >= 1.0 - BOUNDARY_BARY_EPS and
                tri[k] < self.vert_on_boundary.len and
                self.vert_on_boundary[tri[k]])
            {
                return true;
            }
        }
        return false;
    }
};

// ------------------------------------------------------------------ Tests

test "mesh_ops.weldSeams: 合并容差内重合点、保留容差外点且保护不可动顶点" {
    const a = std.testing.allocator;
    const verts = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 0.0005, 0, 0 },
        .{ 0.02, 0, 0 },
        .{ 0, 0, 0 },
    };
    var disp = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 2, 0, 0 },
        .{ 7, 8, 9 },
        .{ 10, 0, 0 },
    };
    const movable = [_]bool{ true, true, true, false };
    try weldSeams(a, &verts, &disp, &movable);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), disp[0][0], 1e-9);
    try std.testing.expectApproxEqAbs(@as(f64, 1.0), disp[1][0], 1e-9);
    try std.testing.expectEqual([3]f64{ 7, 8, 9 }, disp[2]);
    try std.testing.expectEqual([3]f64{ 10, 0, 0 }, disp[3]);
}

test "mesh_ops.buildWeldGroups: 超过 K 个重合点与非有限坐标安全处理" {
    const a = std.testing.allocator;
    const verts = [_][3]f64{
        .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 },
        .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ std.math.nan(f64), 0, 0 },
    };
    const groups = try buildWeldGroups(a, &verts, 1e-3, null);
    defer a.free(groups);
    for (0..9) |i| try std.testing.expectEqual(groups[0], groups[i]);
    try std.testing.expectEqual(@as(u32, 9), groups[9]);
}

test "mesh_ops.OpenBoundary: 焊接 UV 接缝不误报，仅识别真实几何开放边界" {
    const a = std.testing.allocator;
    // 两个共边三角形，中线 (1,2) 与 (4,5) 是坐标重合的 UV 接缝；其余四条外边是真实开放边界。
    const verts = [_][3]f64{
        .{ 0, 0, 0 }, // 0
        .{ 1, 0, 0 }, // 1 (UV seam A)
        .{ 1, 1, 0 }, // 2 (UV seam B)
        .{ 2, 1, 0 }, // 3
        .{ 1, 0, 0 }, // 4 (duplicate of 1)
        .{ 1, 1, 0 }, // 5 (duplicate of 2)
    };
    const tris = [_][3]u32{
        .{ 0, 1, 2 },
        .{ 4, 3, 5 },
    };
    const ob = try OpenBoundary.build(a, &verts, &tris);
    defer ob.deinit(a);

    // 三角形 0 的边 (1,2)（bit 1）是焊接后的内部 UV 接缝，不是开放边界；边 (0,1)(bit 0) 与 (2,0)(bit 2) 是开放边界。
    try std.testing.expectEqual(@as(u8, 0b101), ob.tri_edge_mask[0]);
    // 落在 UV 接缝中点（bary = {0, 0.5, 0.5}）不算命中开放边界。
    try std.testing.expect(!ob.hitsBoundary(0, tris[0], .{ 0.0, 0.5, 0.5 }));
    // 落在三角形内部不算命中开放边界。
    try std.testing.expect(!ob.hitsBoundary(0, tris[0], .{ 0.3, 0.3, 0.4 }));
    // 落在真实开放边 (0,1) 中点（bary[2] == 0）命中开放边界。
    try std.testing.expect(ob.hitsBoundary(0, tris[0], .{ 0.5, 0.5, 0.0 }));
    // 落在开放边界顶点 0 上命中开放边界。
    try std.testing.expect(ob.hitsBoundary(0, tris[0], .{ 1.0, 0.0, 0.0 }));
}
