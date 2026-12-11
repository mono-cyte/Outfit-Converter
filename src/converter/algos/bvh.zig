//! 纯 Zig `f32` 三角形 BVH（AABBTree）：
//! - 拓扑与包围盒分离：`Topology` 随网格拓扑构建一次；顶点形变后 O(N) 逆序原地 `refitInto`（~0.2 ms/60k 面）。
//! - 遍历阶段使用 `@Vector(4, f32)` SIMD 盒距剪枝（固定栈零堆分配）；叶子精确重心投影保留 Ericson 分支序并在寄存器内用 `f64` 求积，兼顾带宽与狭长面数值稳定。

const std = @import("std");
const foundation = @import("foundation");
const vec = foundation.vec;

pub const Vec4f = @Vector(4, f32);
const Vec3f64 = @Vector(3, f64);

const MAX_LEAF_TRIS: u32 = 8;
const SAH_BINS: usize = 8;
const LEAF_BIT: u32 = 0x8000_0000;
const TRAVERSAL_STACK_CAP: usize = 64;

/// 32 字节对齐的 SIMD 包围盒（lane 3 恒为 0）。
pub const BBox = struct {
    min: Vec4f,
    max: Vec4f,

    pub const empty: BBox = .{
        .min = .{ std.math.inf(f32), std.math.inf(f32), std.math.inf(f32), 0 },
        .max = .{ -std.math.inf(f32), -std.math.inf(f32), -std.math.inf(f32), 0 },
    };

    pub inline fn fromPoint(p: [3]f32) BBox {
        const v: Vec4f = .{ p[0], p[1], p[2], 0 };
        return .{ .min = v, .max = v };
    }

    pub inline fn fromPoint64(p: [3]f64) BBox {
        return fromPoint(.{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) });
    }

    pub inline fn includePoint(self: *BBox, p: [3]f32) void {
        const v: Vec4f = .{ p[0], p[1], p[2], 0 };
        self.min = @min(self.min, v);
        self.max = @max(self.max, v);
    }

    pub inline fn includePoint64(self: *BBox, p: [3]f64) void {
        self.includePoint(.{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) });
    }

    pub inline fn merge(a: BBox, b: BBox) BBox {
        return .{
            .min = @min(a.min, b.min),
            .max = @max(a.max, b.max),
        };
    }

    pub inline fn isEmpty(self: BBox) bool {
        return self.min[0] > self.max[0] or self.min[1] > self.max[1] or self.min[2] > self.max[2];
    }

    pub inline fn expand(self: BBox, margin: f32) BBox {
        if (self.isEmpty()) return self;
        const m: Vec4f = .{ margin, margin, margin, 0 };
        return .{ .min = self.min - m, .max = self.max + m };
    }

    pub inline fn overlaps(a: BBox, b: BBox) bool {
        return a.min[0] <= b.max[0] and a.max[0] >= b.min[0] and
            a.min[1] <= b.max[1] and a.max[1] >= b.min[1] and
            a.min[2] <= b.max[2] and a.max[2] >= b.min[2];
    }

    pub inline fn containsPoint(self: BBox, p: [3]f32) bool {
        return p[0] >= self.min[0] and p[0] <= self.max[0] and
            p[1] >= self.min[1] and p[1] <= self.max[1] and
            p[2] >= self.min[2] and p[2] <= self.max[2];
    }

    pub inline fn containsPoint64(self: BBox, p: [3]f64) bool {
        return self.containsPoint(.{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) });
    }

    pub inline fn halfArea(self: BBox) f32 {
        if (self.isEmpty()) return 0;
        const e = self.max - self.min;
        return e[0] * e[1] + e[1] * e[2] + e[2] * e[0];
    }

    /// 点到 AABB 的平方距离（SIMD 4 向量指令；点在盒内返回 0）。
    pub inline fn pointDistSq(self: BBox, p: Vec4f) f32 {
        const zero: Vec4f = @splat(0);
        const d = @max(@max(self.min - p, p - self.max), zero);
        return d[0] * d[0] + d[1] * d[1] + d[2] * d[2];
    }
};

/// 8 字节紧凑节点：
/// - 叶子（`b & LEAF_BIT != 0`）：覆盖 `tri_order[a .. a + (b & ~LEAF_BIT)]`
/// - 内部节点：左右子节点下标分别为 `a` 与 `b`（建树保证 `parent < left < right`）
pub const NodeTopo = struct {
    a: u32,
    b: u32,

    pub inline fn makeLeaf(first: u32, count: u32) NodeTopo {
        return .{ .a = first, .b = LEAF_BIT | count };
    }

    pub inline fn makeInternal(left: u32, right: u32) NodeTopo {
        return .{ .a = left, .b = right };
    }

    pub inline fn isLeaf(self: NodeTopo) bool {
        return (self.b & LEAF_BIT) != 0;
    }

    pub inline fn leafFirst(self: NodeTopo) u32 {
        return self.a;
    }

    pub inline fn leafCount(self: NodeTopo) u32 {
        return self.b & ~LEAF_BIT;
    }

    pub inline fn leftChild(self: NodeTopo) u32 {
        return self.a;
    }

    pub inline fn rightChild(self: NodeTopo) u32 {
        return self.b;
    }
};

/// 仅与拓扑相关的不可变 BVH 骨架；同一身体网格的所有滑块变形体共用同一份 `Topology`。
pub const Topology = struct {
    nodes: []NodeTopo,
    tri_order: []u32,

    pub const empty: Topology = .{ .nodes = &.{}, .tri_order = &.{} };

    pub fn deinit(self: *const Topology, allocator: std.mem.Allocator) void {
        if (self.nodes.len > 0) allocator.free(self.nodes);
        if (self.tri_order.len > 0) allocator.free(self.tri_order);
    }
};

/// 完整拥有的静态 BVH（骨架 + 包围盒），用于静态 `Surface` 与单次 `field.project`。
pub const OwnedTree = struct {
    topo: Topology,
    aabbs: []BBox,

    pub const empty: OwnedTree = .{ .topo = Topology.empty, .aabbs = &.{} };

    pub fn view(self: *const OwnedTree) Tree {
        return .{ .topo = &self.topo, .aabbs = self.aabbs };
    }

    pub fn deinit(self: *OwnedTree, allocator: std.mem.Allocator) void {
        self.topo.deinit(allocator);
        if (self.aabbs.len > 0) allocator.free(self.aabbs);
        self.* = empty;
    }
};

/// 轻量只读 BVH 视图：可指向静态 `OwnedTree` 或变形体 refit 后的独立 `aabbs`。
pub const Tree = struct {
    topo: *const Topology,
    aabbs: []const BBox,

    pub inline fn isEmpty(self: Tree) bool {
        return self.topo.nodes.len == 0 or self.aabbs.len == 0;
    }

    /// 精确最近面查询。无有效三角形时返回 `dist = +inf`。
    pub fn closestPoint(
        self: Tree,
        verts: []const [3]f32,
        tris: []const [3]u32,
        p: [3]f64,
    ) Hit {
        return self.closestPointCore(false, verts, tris, undefined, p, undefined);
    }

    /// 法向对齐最近面查询（优先 `dot(face_normal, p_norm) > 0`，无对齐候选时回退全局最近）。
    pub fn closestPointAligned(
        self: Tree,
        verts: []const [3]f32,
        tris: []const [3]u32,
        face_normals: []const [3]f32,
        p: [3]f64,
        p_norm: [3]f64,
    ) Hit {
        return self.closestPointCore(true, verts, tris, face_normals, p, p_norm);
    }

    fn closestPointCore(
        self: Tree,
        comptime aligned: bool,
        verts: []const [3]f32,
        tris: []const [3]u32,
        face_normals: if (aligned) []const [3]f32 else void,
        p: [3]f64,
        p_norm: if (aligned) [3]f64 else void,
    ) Hit {
        if (self.isEmpty() or !vec.finite3(p)) {
            return .{ .tri = 0, .bary = .{ 1, 0, 0 }, .dist = std.math.inf(f64) };
        }

        const pf: Vec4f = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]), 0 };
        var best_d2: f64 = std.math.inf(f64);
        var best_tri: u32 = 0;
        var best_bary: [3]f64 = .{ 1, 0, 0 };

        var aligned_d2: f64 = std.math.inf(f64);
        var aligned_tri: u32 = 0;
        var aligned_bary: [3]f64 = .{ 1, 0, 0 };

        const nodes = self.topo.nodes;
        const tri_order = self.topo.tri_order;
        const aabbs = self.aabbs;

        var stack_idx: [TRAVERSAL_STACK_CAP]u32 = undefined;
        var stack_d2: [TRAVERSAL_STACK_CAP]f32 = undefined;
        var sp: usize = 0;

        stack_idx[0] = 0;
        stack_d2[0] = aabbs[0].pointDistSq(pf);
        sp = 1;

        while (sp > 0) {
            sp -= 1;
            const node_idx = stack_idx[sp];
            const node_d2 = stack_d2[sp];

            // f32 AABB 相对 f64 精确距离留保守裕度，避免舍入误剪枝。
            const prune_limit: f64 = if (aligned) aligned_d2 else best_d2;
            if (std.math.isFinite(prune_limit) and @as(f64, node_d2) > prune_limit * (1.0 + 1e-5) + 1e-7) {
                continue;
            }

            const node = nodes[node_idx];
            if (node.isLeaf()) {
                const start = node.leafFirst();
                const end = start + node.leafCount();
                for (tri_order[start..end]) |ti| {
                    const t = tris[ti];
                    const res = closestBaryAndDistSq(p, verts[t[0]], verts[t[1]], verts[t[2]]);
                    if (res.d2 < best_d2) {
                        best_d2 = res.d2;
                        best_tri = ti;
                        best_bary = res.bary;
                    }
                    if (aligned) {
                        const fn32 = face_normals[ti];
                        const dot = @as(f64, fn32[0]) * p_norm[0] +
                            @as(f64, fn32[1]) * p_norm[1] +
                            @as(f64, fn32[2]) * p_norm[2];
                        if (dot > 0.0 and res.d2 < aligned_d2) {
                            aligned_d2 = res.d2;
                            aligned_tri = ti;
                            aligned_bary = res.bary;
                        }
                    }
                }
            } else {
                const l = node.leftChild();
                const r = node.rightChild();
                const dl = aabbs[l].pointDistSq(pf);
                const dr = aabbs[r].pointDistSq(pf);
                const limit: f64 = if (aligned) aligned_d2 else best_d2;
                const thresh: f64 = if (std.math.isFinite(limit)) limit * (1.0 + 1e-5) + 1e-7 else std.math.inf(f64);

                const visit_l = @as(f64, dl) <= thresh;
                const visit_r = @as(f64, dr) <= thresh;
                if (visit_l and visit_r) {
                    // 先压更远子节点，保证更近子节点先弹出以快速收敛上界。
                    if (dl < dr) {
                        stack_idx[sp] = r;
                        stack_d2[sp] = dr;
                        sp += 1;
                        stack_idx[sp] = l;
                        stack_d2[sp] = dl;
                        sp += 1;
                    } else {
                        stack_idx[sp] = l;
                        stack_d2[sp] = dl;
                        sp += 1;
                        stack_idx[sp] = r;
                        stack_d2[sp] = dr;
                        sp += 1;
                    }
                } else if (visit_l) {
                    stack_idx[sp] = l;
                    stack_d2[sp] = dl;
                    sp += 1;
                } else if (visit_r) {
                    stack_idx[sp] = r;
                    stack_d2[sp] = dr;
                    sp += 1;
                }
            }
        }

        if (aligned and std.math.isFinite(aligned_d2)) {
            return .{ .tri = aligned_tri, .bary = aligned_bary, .dist = @sqrt(aligned_d2) };
        }
        return .{ .tri = best_tri, .bary = best_bary, .dist = @sqrt(best_d2) };
    }
};

pub const Hit = struct {
    tri: u32,
    bary: [3]f64,
    dist: f64,
};

// ------------------------------------------------------------------ 建树与 O(N) 原地 Refit

const TriBuildInfo = struct {
    box: BBox,
    centroid: [3]f32,
};

inline fn triBox(verts: []const [3]f32, t: [3]u32) BBox {
    const a = verts[t[0]];
    const b = verts[t[1]];
    const c = verts[t[2]];
    const va: Vec4f = .{ a[0], a[1], a[2], 0 };
    const vb: Vec4f = .{ b[0], b[1], b[2], 0 };
    const vc: Vec4f = .{ c[0], c[1], c[2], 0 };
    return .{
        .min = @min(@min(va, vb), vc),
        .max = @max(@max(va, vb), vc),
    };
}

inline fn finite3f32(p: [3]f32) bool {
    return std.math.isFinite(p[0]) and std.math.isFinite(p[1]) and std.math.isFinite(p[2]);
}

/// 从 `f32` 顶点与三角形构建完整 BVH（过滤越界与非有限三角形）。
pub fn build(
    allocator: std.mem.Allocator,
    verts: []const [3]f32,
    tris: []const [3]u32,
) !OwnedTree {
    if (verts.len == 0 or tris.len == 0) return OwnedTree.empty;

    var tri_order: std.ArrayList(u32) = .empty;
    errdefer tri_order.deinit(allocator);
    try tri_order.ensureTotalCapacity(allocator, tris.len);

    const infos = try allocator.alloc(TriBuildInfo, tris.len);
    defer allocator.free(infos);

    for (tris, 0..) |t, ti| {
        if (t[0] >= verts.len or t[1] >= verts.len or t[2] >= verts.len) continue;
        if (!finite3f32(verts[t[0]]) or !finite3f32(verts[t[1]]) or !finite3f32(verts[t[2]])) continue;
        const box = triBox(verts, t);
        const half: Vec4f = @splat(0.5);
        const c = (box.min + box.max) * half;
        infos[ti] = .{ .box = box, .centroid = .{ c[0], c[1], c[2] } };
        tri_order.appendAssumeCapacity(@intCast(ti));
    }

    if (tri_order.items.len == 0) {
        tri_order.deinit(allocator);
        return OwnedTree.empty;
    }

    const order = try tri_order.toOwnedSlice(allocator);
    errdefer allocator.free(order);

    var nodes: std.ArrayList(NodeTopo) = .empty;
    errdefer nodes.deinit(allocator);
    var aabbs: std.ArrayList(BBox) = .empty;
    errdefer aabbs.deinit(allocator);
    const est_nodes = @max(@as(usize, 1), (order.len / 2) + 16);
    try nodes.ensureTotalCapacity(allocator, est_nodes);
    try aabbs.ensureTotalCapacity(allocator, est_nodes);

    var builder = Builder{
        .allocator = allocator,
        .infos = infos,
        .order = order,
        .nodes = &nodes,
        .aabbs = &aabbs,
    };
    _ = try builder.buildNode(0, @intCast(order.len), 0);

    const owned_nodes = try nodes.toOwnedSlice(allocator);
    errdefer allocator.free(owned_nodes);
    const owned_aabbs = try aabbs.toOwnedSlice(allocator);
    errdefer allocator.free(owned_aabbs);

    return .{
        .topo = .{ .nodes = owned_nodes, .tri_order = order },
        .aabbs = owned_aabbs,
    };
}

/// 复用既有 `Topology`，对形变后的 `verts` 执行单遍 O(N) 逆序原地 Refit。
/// 前置条件：`aabbs.len == topo.nodes.len`；建树保证了父下标 < 子下标，故逆序必然先更新子节点。
pub fn refitInto(
    topo: *const Topology,
    verts: []const [3]f32,
    tris: []const [3]u32,
    aabbs: []BBox,
) void {
    std.debug.assert(aabbs.len == topo.nodes.len);
    const nodes = topo.nodes;
    const tri_order = topo.tri_order;

    var i = nodes.len;
    while (i > 0) {
        i -= 1;
        const node = nodes[i];
        if (node.isLeaf()) {
            const start = node.leafFirst();
            const end = start + node.leafCount();
            var box = BBox.empty;
            for (tri_order[start..end]) |ti| {
                box = BBox.merge(box, triBox(verts, tris[ti]));
            }
            aabbs[i] = box;
        } else {
            aabbs[i] = BBox.merge(aabbs[node.leftChild()], aabbs[node.rightChild()]);
        }
    }
}

const Builder = struct {
    allocator: std.mem.Allocator,
    infos: []const TriBuildInfo,
    order: []u32,
    nodes: *std.ArrayList(NodeTopo),
    aabbs: *std.ArrayList(BBox),

    fn buildNode(self: *Builder, first: u32, count: u32, depth: usize) !u32 {
        const node_idx: u32 = @intCast(self.nodes.items.len);
        try self.nodes.append(self.allocator, NodeTopo.makeLeaf(first, count));
        try self.aabbs.append(self.allocator, BBox.empty);

        var bounds = BBox.empty;
        var centroid_bounds = BBox.empty;
        for (self.order[first .. first + count]) |ti| {
            const info = self.infos[ti];
            bounds = BBox.merge(bounds, info.box);
            centroid_bounds.includePoint(info.centroid);
        }
        self.aabbs.items[node_idx] = bounds;

        // 叶子判定：达到叶容量上限或达到遍历栈安全深度上限（留 2 层余量）。
        if (count <= MAX_LEAF_TRIS or depth >= TRAVERSAL_STACK_CAP - 4) {
            return node_idx;
        }

        const split_mid = self.partitionSah(first, count, centroid_bounds, bounds);
        const left_count = split_mid - first;
        if (left_count == 0 or left_count == count) {
            return node_idx;
        }

        const left_idx = try self.buildNode(first, left_count, depth + 1);
        const right_idx = try self.buildNode(split_mid, count - left_count, depth + 1);
        self.nodes.items[node_idx] = NodeTopo.makeInternal(left_idx, right_idx);
        return node_idx;
    }

    fn partitionSah(self: *Builder, first: u32, count: u32, cbounds: BBox, bounds: BBox) u32 {
        const ext: [4]f32 = cbounds.max - cbounds.min;
        // 挑选质心跨度最大的轴；若所有质心重合则对半切分。
        var best_axis: usize = 0;
        if (ext[1] > ext[best_axis]) best_axis = 1;
        if (ext[2] > ext[best_axis]) best_axis = 2;

        const axis_len = ext[best_axis];
        if (!std.math.isFinite(axis_len) or axis_len <= 1e-6) {
            return first + count / 2;
        }

        const Bin = struct { box: BBox = BBox.empty, count: u32 = 0 };
        var bins: [SAH_BINS]Bin = @splat(Bin{});

        const min_arr: [4]f32 = cbounds.min;
        const min_c = min_arr[best_axis];
        const scale: f32 = @as(f32, @floatFromInt(SAH_BINS)) / axis_len;
        for (self.order[first .. first + count]) |ti| {
            const info = self.infos[ti];
            const raw = (info.centroid[best_axis] - min_c) * scale;
            const bi: usize = @min(SAH_BINS - 1, @as(usize, @intFromFloat(@max(0.0, raw))));
            bins[bi].box = BBox.merge(bins[bi].box, info.box);
            bins[bi].count += 1;
        }

        var left_area: [SAH_BINS - 1]f32 = undefined;
        var left_cnt: [SAH_BINS - 1]u32 = undefined;
        var lbox = BBox.empty;
        var lcnt: u32 = 0;
        for (0..SAH_BINS - 1) |i| {
            lbox = BBox.merge(lbox, bins[i].box);
            lcnt += bins[i].count;
            left_area[i] = lbox.halfArea();
            left_cnt[i] = lcnt;
        }

        var rbox = BBox.empty;
        var rcnt: u32 = 0;
        var best_cost: f32 = std.math.inf(f32);
        var best_split: usize = 0;
        var found = false;
        var i: usize = SAH_BINS - 1;
        while (i > 0) {
            i -= 1;
            rbox = BBox.merge(rbox, bins[i + 1].box);
            rcnt += bins[i + 1].count;
            if (left_cnt[i] == 0 or rcnt == 0) continue;
            const cost = @as(f32, @floatFromInt(left_cnt[i])) * left_area[i] +
                @as(f32, @floatFromInt(rcnt)) * rbox.halfArea();
            if (cost < best_cost) {
                best_cost = cost;
                best_split = i + 1;
                found = true;
            }
        }

        _ = bounds;
        if (!found) return first + count / 2;

        // 原地分区：bin < best_split 放左半区。
        var lo: usize = first;
        var hi: usize = first + count;
        while (lo < hi) {
            const ti = self.order[lo];
            const raw = (self.infos[ti].centroid[best_axis] - min_c) * scale;
            const bi: usize = @min(SAH_BINS - 1, @as(usize, @intFromFloat(@max(0.0, raw))));
            if (bi < best_split) {
                lo += 1;
            } else {
                hi -= 1;
                std.mem.swap(u32, &self.order[lo], &self.order[hi]);
            }
        }
        const mid: u32 = @intCast(lo);
        if (mid == first or mid == first + count) return first + count / 2;
        return mid;
    }
};

// ------------------------------------------------------------------ 精确点到三角形最近点

const TriHit = struct {
    bary: [3]f64,
    d2: f64,
};

/// 计算点 `p` 到三角形 `a,b,c` 最近点的重心坐标与平方距离。
/// 保留 Ericson《Real-Time Collision Detection》分支判定序；寄存器内以 `f64` 求积，避免狭长面精度丢失。
pub inline fn closestBaryAndDistSq(p_arr: [3]f64, a32: [3]f32, b32: [3]f32, c32: [3]f32) TriHit {
    const p: Vec3f64 = p_arr;
    const a: Vec3f64 = .{ a32[0], a32[1], a32[2] };
    const b: Vec3f64 = .{ b32[0], b32[1], b32[2] };
    const c: Vec3f64 = .{ c32[0], c32[1], c32[2] };

    const ab = b - a;
    const ac = c - a;
    const ap = p - a;
    const bp = p - b;
    const cp = p - c;

    const d1 = @reduce(.Add, ab * ap);
    const d2 = @reduce(.Add, ac * ap);
    const d3 = @reduce(.Add, ab * bp);
    const d4 = @reduce(.Add, ac * bp);
    const d5 = @reduce(.Add, ab * cp);
    const d6 = @reduce(.Add, ac * cp);

    const va = d3 * d6 - d5 * d4;
    const vb = d5 * d2 - d1 * d6;
    const vc = d1 * d4 - d3 * d2;
    const den_raw = va + vb + vc;
    const den = if (@abs(den_raw) < 1e-12) 1e-12 else den_raw;
    const v = vb / den;
    const w = vc / den;
    var bc = Vec3f64{ 1 - v - w, v, w };

    const e = (d4 - d3) + (d5 - d6);
    if (va <= 0 and d4 - d3 >= 0 and d5 - d6 >= 0) { // edge BC
        const t = if (@abs(e) < 1e-12) 0 else (d4 - d3) / e;
        bc = .{ 0, 1 - t, t };
    }
    if (vb <= 0 and d2 >= 0 and d6 <= 0) { // edge AC
        const t = if (@abs(d2 - d6) < 1e-12) 0 else d2 / (d2 - d6);
        bc = .{ 1 - t, 0, t };
    }
    if (d6 >= 0 and d5 <= d6) bc = .{ 0, 0, 1 }; // vertex C
    if (vc <= 0 and d1 >= 0 and d3 <= 0) { // edge AB
        const t = if (@abs(d1 - d3) < 1e-12) 0 else d1 / (d1 - d3);
        bc = .{ 1 - t, t, 0 };
    }
    if (d3 >= 0 and d4 <= d3) bc = .{ 0, 1, 0 }; // vertex B
    if (d1 <= 0 and d2 <= 0) bc = .{ 1, 0, 0 }; // vertex A

    const q = a * @as(Vec3f64, @splat(bc[0])) +
        b * @as(Vec3f64, @splat(bc[1])) +
        c * @as(Vec3f64, @splat(bc[2]));
    const diff = q - p;
    return .{
        .bary = .{ bc[0], bc[1], bc[2] },
        .d2 = @reduce(.Add, diff * diff),
    };
}

// ------------------------------------------------------------------ 辅助：f64 切片转 f32 与 AABB 统计

pub fn toF32Slice(allocator: std.mem.Allocator, src: []const [3]f64) ![][3]f32 {
    const out = try allocator.alloc([3]f32, src.len);
    for (src, out) |p, *dst| {
        dst.* = .{ @floatCast(p[0]), @floatCast(p[1]), @floatCast(p[2]) };
    }
    return out;
}

pub fn boundsOfPoints64(points: []const [3]f64) BBox {
    var box = BBox.empty;
    for (points) |p| {
        if (vec.finite3(p)) box.includePoint64(p);
    }
    return box;
}

// ------------------------------------------------------------------ Tests

test "bvh: 随机网格 + 狭长三角形精确匹配暴力 Oracle" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5EED_BEEF);
    const rng = prng.random();

    const nv: usize = 200;
    const nt: usize = 350;
    const verts = try a.alloc([3]f32, nv);
    defer a.free(verts);
    for (verts) |*v| {
        v.* = .{
            rng.float(f32) * 40.0 - 20.0,
            rng.float(f32) * 40.0 - 20.0,
            rng.float(f32) * 100.0,
        };
    }
    // 刻意插入一个极长三角形（顶点远、面内部近，验证不会出现顶点 KD-tree 的漏检问题）
    verts[0] = .{ -100, -100, 50 };
    verts[1] = .{ 100, -100, 50 };
    verts[2] = .{ 0, 100, 50 };

    const tris = try a.alloc([3]u32, nt);
    defer a.free(tris);
    tris[0] = .{ 0, 1, 2 };
    for (tris[1..]) |*t| {
        t.* = .{
            rng.intRangeLessThan(u32, 3, nv),
            rng.intRangeLessThan(u32, 3, nv),
            rng.intRangeLessThan(u32, 3, nv),
        };
    }

    var tree = try build(a, verts, tris);
    defer tree.deinit(a);

    // 验证长三角形内部查询：点 (0, 0, 50.01) 距长三角形仅 0.01，但离三个顶点都 > 100。
    const long_hit = tree.view().closestPoint(verts, tris, .{ 0, 0, 50.01 });
    try std.testing.expectEqual(@as(u32, 0), long_hit.tri);
    try std.testing.expectApproxEqAbs(@as(f64, 0.01), long_hit.dist, 1e-5);

    // 100 个随机查询与暴力 Oracle 逐个核对
    for (0..100) |_| {
        const q = [3]f64{
            rng.float(f64) * 50.0 - 25.0,
            rng.float(f64) * 50.0 - 25.0,
            rng.float(f64) * 110.0 - 5.0,
        };
        const got = tree.view().closestPoint(verts, tris, q);
        var oracle_d2 = std.math.inf(f64);
        for (tris) |t| {
            const h = closestBaryAndDistSq(q, verts[t[0]], verts[t[1]], verts[t[2]]);
            if (h.d2 < oracle_d2) oracle_d2 = h.d2;
        }
        try std.testing.expectApproxEqAbs(@sqrt(oracle_d2), got.dist, 1e-6);
    }
}

test "bvh: refitInto 形变后与重新 build 结果精确一致" {
    const a = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x1234_5678);
    const rng = prng.random();

    const nv: usize = 120;
    const nt: usize = 200;
    const rest = try a.alloc([3]f32, nv);
    defer a.free(rest);
    const deformed = try a.alloc([3]f32, nv);
    defer a.free(deformed);
    for (rest, deformed) |*r, *d| {
        r.* = .{ rng.float(f32) * 20.0, rng.float(f32) * 20.0, rng.float(f32) * 20.0 };
        d.* = .{
            r[0] + (rng.float(f32) - 0.5) * 6.0,
            r[1] + (rng.float(f32) - 0.5) * 6.0,
            r[2] + (rng.float(f32) - 0.5) * 6.0,
        };
    }
    const tris = try a.alloc([3]u32, nt);
    defer a.free(tris);
    for (tris) |*t| {
        t.* = .{
            rng.intRangeLessThan(u32, 0, nv),
            rng.intRangeLessThan(u32, 0, nv),
            rng.intRangeLessThan(u32, 0, nv),
        };
    }

    var base = try build(a, rest, tris);
    defer base.deinit(a);
    const refit_aabbs = try a.alloc(BBox, base.topo.nodes.len);
    defer a.free(refit_aabbs);
    refitInto(&base.topo, deformed, tris, refit_aabbs);
    const refit_view = Tree{ .topo = &base.topo, .aabbs = refit_aabbs };

    var fresh = try build(a, deformed, tris);
    defer fresh.deinit(a);

    for (0..80) |_| {
        const q = [3]f64{ rng.float(f64) * 24.0 - 2.0, rng.float(f64) * 24.0 - 2.0, rng.float(f64) * 24.0 - 2.0 };
        const h_refit = refit_view.closestPoint(deformed, tris, q);
        const h_fresh = fresh.view().closestPoint(deformed, tris, q);
        try std.testing.expectApproxEqAbs(h_fresh.dist, h_refit.dist, 1e-6);
    }
}

test "bvh: closestPointAligned 优先选择法向对齐面并处理空网格" {
    const a = std.testing.allocator;
    // 两片平行三角形：tri 0 在 z=0 法向 -Z，tri 1 在 z=1 法向 +Z
    const verts = [_][3]f32{
        .{ 0, 0, 0 }, .{ 0, 2, 0 }, .{ 2, 0, 0 }, // -Z normal
        .{ 0, 0, 1 }, .{ 2, 0, 1 }, .{ 0, 2, 1 }, // +Z normal
    };
    const tris = [_][3]u32{ .{ 0, 1, 2 }, .{ 3, 4, 5 } };
    const normals = [_][3]f32{ .{ 0, 0, -1 }, .{ 0, 0, 1 } };

    var tree = try build(a, &verts, &tris);
    defer tree.deinit(a);

    // 点 (0.5, 0.5, 0.2) 离 tri 0 更近 (0.2)，但法向 +Z 应命中 tri 1 (0.8)
    const hit = tree.view().closestPointAligned(&verts, &tris, &normals, .{ 0.5, 0.5, 0.2 }, .{ 0, 0, 1 });
    try std.testing.expectEqual(@as(u32, 1), hit.tri);
    try std.testing.expectApproxEqAbs(@as(f64, 0.8), hit.dist, 1e-5);

    var empty_tree = try build(a, &.{}, &.{});
    defer empty_tree.deinit(a);
    try std.testing.expect(std.math.isInf(empty_tree.view().closestPoint(&.{}, &.{}, .{ 0, 0, 0 }).dist));
}
