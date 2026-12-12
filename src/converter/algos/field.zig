//! 位移场体型对应与网格最近点投影。
//!
//! 参考链（每个路线构建一次）：
//!   R      = correspondence NIF 源参考网格
//!   R + S  = 目标基础体表（S 为 correspondence OSD 位移）
//!   Rtb[i] = 参考顶点 i 投影到目标基础体表后的落点
//!   extra_pts / extra_pts_target = 补齐作者裁切区域的可选额外采样点

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const vec = foundation.vec;
const nifly = @import("nifly");
const knn = @import("nanoflann").KNN(f64, 3);
const bvh = @import("bvh.zig");
const osd = @import("../formats/osd.zig");
const route = @import("../route.zig");
const source = @import("../types.zig");

pub const Error = error{
    NoShapes,
    NoOsdEntries,
    ReferenceMismatch,
};

// ------------------------------------------------------------------ 对应关系

/// 一块网格的数值形式：顶点为 f64 xyz，三角形为顶点下标。
/// verts/tris 均由调用方持有。
pub const Mesh = struct {
    verts: [][3]f64,
    tris: [][3]u32,
};

/// 释放 loadMesh 返回的两块数组。
fn freeMesh(allocator: std.mem.Allocator, mesh: Mesh) void {
    allocator.free(mesh.verts);
    allocator.free(mesh.tris);
}

/// 读取 NIF 第一个形状的顶点与三角形，转换为 f64 几何数组。
/// 只用第一个形状（参考与目标部件都按单形状文件处理）。
pub fn loadMesh(allocator: std.mem.Allocator, path: []const u8) !Mesh {
    var file = try nifly.File.open(allocator, path);
    defer file.deinit();

    const shapes = try file.shapes(allocator);
    defer allocator.free(shapes);
    if (shapes.len == 0) return Error.NoShapes;

    const verts32 = try shapes[0].verts(allocator);
    defer allocator.free(verts32);
    const tris16 = try shapes[0].tris(allocator);
    defer allocator.free(tris16);

    const verts = try allocator.alloc([3]f64, verts32.len);
    errdefer allocator.free(verts);
    for (verts32, 0..) |v, i| verts[i] = .{ v[0], v[1], v[2] };

    const tris = try allocator.alloc([3]u32, tris16.len);
    errdefer allocator.free(tris);
    for (tris16, 0..) |t, i| tris[i] = .{ t[0], t[1], t[2] };

    return .{ .verts = verts, .tris = tris };
}

// ------------------------------------------------------------------ closest point on a triangle mesh

const Vec3f64 = @Vector(3, f64);

/// 反距离插值核 `1 / (d² + 1e-4)`，全仓 IDW 共用。
pub fn idwWeight(dist: f64) f64 {
    return 1.0 / (dist * dist + 1e-4);
}

/// 三角形单位面法线：normalize(cross(b−a, c−a))，方向与三角形绕序（右手系）一致。
/// 退化三角形（|cross| < 1e-12）返回零向量；调用方据此跳过（法向场跟随的退化/翻转防护）。
pub fn faceNormal(a: [3]f64, b: [3]f64, c: [3]f64) [3]f64 {
    const n = vec.cross3(vec.sub3(b, a), vec.sub3(c, a));
    const l2 = vec.len2(n);
    if (l2 < 1e-24) return .{ 0, 0, 0 };
    return vec.mul3(n, 1.0 / @sqrt(l2));
}

pub fn faceNormalF32(a: [3]f32, b: [3]f32, c: [3]f32) [3]f32 {
    const ux = b[0] - a[0];
    const uy = b[1] - a[1];
    const uz = b[2] - a[2];
    const vx = c[0] - a[0];
    const vy = c[1] - a[1];
    const vz = c[2] - a[2];
    const nx = uy * vz - uz * vy;
    const ny = uz * vx - ux * vz;
    const nz = ux * vy - uy * vx;
    const l2 = nx * nx + ny * ny + nz * nz;
    if (!std.math.isFinite(l2) or l2 < 1e-20) return .{ 0, 0, 0 };
    const inv = 1.0 / @sqrt(l2);
    return .{ nx * inv, ny * inv, nz * inv };
}

/// project 的结果，三者按查询点下标一一对应：
/// tri 为最近三角形索引，bary 为该三角形上的重心坐标，dist 为点到网格的距离。
/// 内存由调用方通过 deinit 释放。
pub const Projection = struct {
    allocator: std.mem.Allocator,
    tri: []u32,
    bary: [][3]f64,
    dist: []f64,

    pub fn deinit(self: *Projection) void {
        self.allocator.free(self.tri);
        self.allocator.free(self.bary);
        self.allocator.free(self.dist);
        self.* = undefined;
    }
};

/// 为每个输入点寻找网格上最近的位置（基于精确 Triangle BVH）。
/// 返回的 Projection 由调用方 deinit。
pub fn project(
    allocator: std.mem.Allocator,
    points: []const [3]f64,
    verts: []const [3]f64,
    tris: []const [3]u32,
) !Projection {
    if (points.len == 0) {
        return .{
            .allocator = allocator,
            .tri = try allocator.alloc(u32, 0),
            .bary = try allocator.alloc([3]f64, 0),
            .dist = try allocator.alloc(f64, 0),
        };
    }
    const verts_f32 = try bvh.toF32Slice(allocator, verts);
    defer allocator.free(verts_f32);
    var tree = try bvh.build(allocator, verts_f32, tris);
    defer tree.deinit(allocator);
    return projectWithBvh(allocator, tree.view(), points, verts_f32, tris);
}

/// 使用调用方持有的 BVH 视图执行批量精确投影（零额外建树开销）。
pub fn projectWithBvh(
    allocator: std.mem.Allocator,
    tree: bvh.Tree,
    points: []const [3]f64,
    verts_f32: []const [3]f32,
    tris: []const [3]u32,
) !Projection {
    const tri_out = try allocator.alloc(u32, points.len);
    errdefer allocator.free(tri_out);
    const bary_out = try allocator.alloc([3]f64, points.len);
    errdefer allocator.free(bary_out);
    const dist_out = try allocator.alloc(f64, points.len);
    errdefer allocator.free(dist_out);

    for (points, 0..) |p, qi| {
        const hit = tree.closestPoint(verts_f32, tris, p);
        tri_out[qi] = hit.tri;
        bary_out[qi] = hit.bary;
        dist_out[qi] = hit.dist;
    }

    return .{
        .allocator = allocator,
        .tri = tri_out,
        .bary = bary_out,
        .dist = dist_out,
    };
}

/// 带法线约束的最近面投影：优先在朝向一致（三角形法线 · 点法线 > 0）的候选三角形里取最近点，
/// 避免脚底/脚背、左右侧面互相折叠；无对齐候选时退回全局最近。
pub fn projectAligned(
    allocator: std.mem.Allocator,
    points: []const [3]f64,
    point_norms: []const [3]f64,
    verts: []const [3]f64,
    tris: []const [3]u32,
) !Projection {
    const verts_f32 = try bvh.toF32Slice(allocator, verts);
    defer allocator.free(verts_f32);
    var tree = try bvh.build(allocator, verts_f32, tris);
    defer tree.deinit(allocator);

    const face_norms = try allocator.alloc([3]f32, tris.len);
    defer allocator.free(face_norms);
    for (tris, 0..) |t, i| {
        face_norms[i] = if (t[0] < verts_f32.len and t[1] < verts_f32.len and t[2] < verts_f32.len)
            faceNormalF32(verts_f32[t[0]], verts_f32[t[1]], verts_f32[t[2]])
        else
            .{ 0, 0, 0 };
    }

    const tri_out = try allocator.alloc(u32, points.len);
    errdefer allocator.free(tri_out);
    const bary_out = try allocator.alloc([3]f64, points.len);
    errdefer allocator.free(bary_out);
    const dist_out = try allocator.alloc(f64, points.len);
    errdefer allocator.free(dist_out);

    const view = tree.view();
    for (points, 0..) |p, qi| {
        const hit = view.closestPointAligned(verts_f32, tris, face_norms, p, point_norms[qi]);
        tri_out[qi] = hit.tri;
        bary_out[qi] = hit.bary;
        dist_out[qi] = hit.dist;
    }

    return .{
        .allocator = allocator,
        .tri = tri_out,
        .bary = bary_out,
        .dist = dist_out,
    };
}

/// 按 project 给出的重心坐标，在 values（逐顶点属性或位移）上做线性插值，
/// 得到每个查询点对应的值。返回数组由调用方释放。
pub fn interp(
    allocator: std.mem.Allocator,
    values: []const [3]f64,
    tris: []const [3]u32,
    tri: []const u32,
    bary: []const [3]f64,
) ![][3]f64 {
    const out = try allocator.alloc([3]f64, tri.len);
    errdefer allocator.free(out);
    for (tri, bary, 0..) |ti, bc_arr, i| {
        const bc: Vec3f64 = bc_arr;
        const t = tris[ti];
        const res = @as(Vec3f64, values[t[0]]) * @as(Vec3f64, @splat(bc[0])) +
            @as(Vec3f64, values[t[1]]) * @as(Vec3f64, @splat(bc[1])) +
            @as(Vec3f64, values[t[2]]) * @as(Vec3f64, @splat(bc[2]));
        out[i] = .{ res[0], res[1], res[2] };
    }
    return out;
}

// ------------------------------------------------------------------ reference cache

/// 只构建一次的参考链缓存：
/// R/RF 为 correspondence 参考网格，Rtb 为参考顶点在目标基础体表上的落点，
/// extra_pts / extra_pts_target 为可选的额外补点及其目标落点。不落磁盘。
pub const Reference = struct {
    allocator: std.mem.Allocator,
    R: [][3]f64,
    R_f32: [][3]f32,
    RF: [][3]u32,
    rf_bvh: bvh.OwnedTree,
    Rtb: [][3]f64,
    /// 对 Rtb 的 KNN：把目标身体顶点反查回源参考 R（mapToSource 用）。
    Rtb_index: knn.Index,
    /// 可选额外补点：为空切片时表示未启用（Correspondence.extra == null）。
    extra_pts: [][3]f64,
    /// extra_pts 各点在目标体表上的落点（由 Rtb 插值）。
    extra_pts_target: [][3]f64,
    /// 与 extra_pts 一一对应：true 表示该点在脚踝以下，不允许作为补点。
    extra_pts_exclude: []bool,

    pub fn deinit(self: *Reference) void {
        self.rf_bvh.deinit(self.allocator);
        self.Rtb_index.deinit();
        self.allocator.free(self.R);
        self.allocator.free(self.R_f32);
        self.allocator.free(self.RF);
        self.allocator.free(self.Rtb);
        self.allocator.free(self.extra_pts);
        self.allocator.free(self.extra_pts_target);
        self.allocator.free(self.extra_pts_exclude);
        self.* = undefined;
    }

    /// 反查结果：每个目标空间点对应的源参考位置与反查距离。
    /// pos 为 R 上最近顶点，dist 为 |p − Rtb[idx]|（反查可靠性度量）。
    pub const SourceMap = struct {
        allocator: std.mem.Allocator,
        pos: [][3]f64,
        dist: []f64,

        pub fn deinit(self: *SourceMap) void {
            self.allocator.free(self.pos);
            self.allocator.free(self.dist);
            self.* = undefined;
        }
    };

    /// 把一批目标空间点反查回源参考网格：取 Rtb 最近顶点，返回其源位置 R[idx] 与反查距离。
    /// 返回的 SourceMap 由调用方 deinit。用于把输出身体顶点映射回作者身体坐标系。
    pub fn mapToSource(self: *const Reference, allocator: std.mem.Allocator, points: []const [3]f64) !SourceMap {
        var near = try self.Rtb_index.search(allocator, points, 1);
        defer near.deinit();

        const pos = try allocator.alloc([3]f64, points.len);
        errdefer allocator.free(pos);
        const dist = try allocator.alloc(f64, points.len);
        errdefer allocator.free(dist);
        for (0..points.len) |i| {
            const idx = near.idxAt(i, 0);
            pos[i] = self.R[idx];
            dist[i] = near.distAt(i, 0);
        }
        return .{ .allocator = allocator, .pos = pos, .dist = dist };
    }
};

/// 参考链与位移场构建的引擎常量。
const REF_MEAN_TOLERANCE: f64 = 0.5;
const EXTRA_KEEP_RADIUS: f64 = 1.5;
const EXTRA_EXCLUDE_BELOW_Z: f64 = 16.0;

/// 构建位移场参考链。
///
/// 步骤：
/// 1. 读 correspondence NIF R 与第一条 OSD 滑块，得到目标基础体表 R+S；
/// 2. 把已加载的目标部件网格 `meshes` 拼成一张网格 U/UF，将 R+S 投影上去并按重心坐标插值，得到 Rtb；
/// 3. 若 extra_nif 存在，读额外补点网格，投影到 R 上，只保留距离 ≤ EXTRA_KEEP_RADIUS 的点（被裁掉区域），
///    再从 Rtb 插值出这些点的目标落点；extra_nif 为 null 时两者都是空切片；
/// 4. 若 R+S 到 U 的平均距离 > REF_MEAN_TOLERANCE，说明参考文件不匹配，直接报错。
pub fn buildReference(
    allocator: std.mem.Allocator,
    io: std.Io,
    c: route.Correspondence,
    meshes: []const Mesh,
) !Reference {
    if (c.nif.len == 0 or c.osd.len == 0) return error.InvalidRoute;
    const R = try loadMesh(allocator, c.nif);
    errdefer freeMesh(allocator, R);
    const R_f32 = try bvh.toF32Slice(allocator, R.verts);
    errdefer allocator.free(R_f32);
    var rf_bvh = try bvh.build(allocator, R_f32, R.tris);
    errdefer rf_bvh.deinit(allocator);

    var osd_doc = try osd.Document.init(allocator, io, c.osd, R.verts.len);
    defer osd_doc.deinit();
    if (osd_doc.entries.len == 0) return Error.NoOsdEntries;
    const slider = try osd_doc.dense(&osd_doc.entries[0], allocator);
    defer allocator.free(slider);

    const v_parts = try allocator.alloc([]const [3]f64, meshes.len);
    defer allocator.free(v_parts);
    var UF_list: std.ArrayList([3]u32) = .empty;
    defer UF_list.deinit(allocator);
    var offset: u32 = 0;
    for (meshes, 0..) |m, i| {
        v_parts[i] = m.verts;
        for (m.tris) |t| try UF_list.append(allocator, .{ t[0] + offset, t[1] + offset, t[2] + offset });
        offset += @intCast(m.verts.len);
    }
    const U = try vec.concatPoints(allocator, v_parts);
    defer allocator.free(U);
    const UF = UF_list.items;

    const R_plus = try vec.addVecs(allocator, R.verts, slider);
    defer allocator.free(R_plus);

    var proj = try project(allocator, R_plus, U, UF);
    defer proj.deinit();
    var max_d: f64 = 0;
    for (proj.dist) |d| max_d = @max(max_d, d);
    const mean = vec.meanF64(proj.dist);
    log.info("ref", "R+S->U mean {d:.3} / max {d:.3} (tolerance {d:.3})", .{ mean, max_d, REF_MEAN_TOLERANCE });
    if (mean > REF_MEAN_TOLERANCE) return Error.ReferenceMismatch;

    const Rtb = try interp(allocator, U, UF, proj.tri, proj.bary);
    errdefer allocator.free(Rtb);
    var Rtb_index = try knn.Index.init(allocator, Rtb);
    errdefer Rtb_index.deinit();

    const t3 = try buildExtraPoints(allocator, rf_bvh.view(), R_f32, c.extra_nif, R, Rtb, EXTRA_KEEP_RADIUS);
    errdefer {
        allocator.free(t3.extra_pts);
        allocator.free(t3.extra_pts_target);
    }

    const t3_exclude = try allocator.alloc(bool, t3.extra_pts.len);
    errdefer allocator.free(t3_exclude);
    for (t3.extra_pts, t3_exclude) |p, *flag| flag.* = p[2] < EXTRA_EXCLUDE_BELOW_Z;

    return .{
        .allocator = allocator,
        .R = R.verts,
        .R_f32 = R_f32,
        .RF = R.tris,
        .rf_bvh = rf_bvh,
        .Rtb = Rtb,
        .Rtb_index = Rtb_index,
        .extra_pts = t3.extra_pts,
        .extra_pts_target = t3.extra_pts_target,
        .extra_pts_exclude = t3_exclude,
    };
}

const ExtraPair = struct { extra_pts: [][3]f64, extra_pts_target: [][3]f64 };

/// 构建额外补点及其在 Rtb 上的落点；extra_nif 为 null 时返回两个空切片。
fn buildExtraPoints(
    allocator: std.mem.Allocator,
    rf_bvh: bvh.Tree,
    r_f32: []const [3]f32,
    extra_nif: ?[]const u8,
    R: Mesh,
    Rtb: []const [3]f64,
    keep_radius: f64,
) !ExtraPair {
    const path = extra_nif orelse {
        const empty = try allocator.alloc([3]f64, 0);
        errdefer allocator.free(empty);
        return .{ .extra_pts = empty, .extra_pts_target = try allocator.alloc([3]f64, 0) };
    };

    const T3m = try loadMesh(allocator, path);
    defer freeMesh(allocator, T3m);

    var tproj = try projectWithBvh(allocator, rf_bvh, T3m.verts, r_f32, R.tris);
    defer tproj.deinit();

    var keep: usize = 0;
    for (tproj.dist) |d| {
        if (d <= keep_radius) keep += 1;
    }
    const T3 = try allocator.alloc([3]f64, keep);
    errdefer allocator.free(T3);
    const keep_tri = try allocator.alloc(u32, keep);
    defer allocator.free(keep_tri);
    const keep_bary = try allocator.alloc([3]f64, keep);
    defer allocator.free(keep_bary);
    var k: usize = 0;
    for (tproj.dist, 0..) |d, i| {
        if (d <= keep_radius) {
            T3[k] = T3m.verts[i];
            keep_tri[k] = tproj.tri[i];
            keep_bary[k] = tproj.bary[i];
            k += 1;
        }
    }
    const T3tb = try interp(allocator, Rtb, R.tris, keep_tri, keep_bary);
    errdefer allocator.free(T3tb);

    return .{ .extra_pts = T3, .extra_pts_target = T3tb };
}

// ------------------------------------------------------------------ per-outfit field

const Fixed = struct {
    points: []const [3]f64,
    disp: []const [3]f64,
};

const InitOptions = struct {
    extra_radius: f64 = 1.5,
    max_body_dev: f64 = 5.0,
    fixed: ?Fixed = null,
    extra_pts_exclude: ?[]const bool = null,
};

/// 单件装备的位移场：points 为采样点，disp 为对应目标体型位移。
pub const Field = struct {
    allocator: std.mem.Allocator,
    points: [][3]f64,
    disp: [][3]f64,
    /// 与 points 一一对应：true = 固定约束点（源脚钉零），供 `applySplit` 拆成 body / foot 正交通道。
    fixed: []bool,
    index: ?knn.Index,
    /// 身体点到参考的平均投影距离（诊断用，无身体点时为 0）。
    body_fit_mean: f64,

    pub fn deinit(self: *Field) void {
        if (self.index) |*index| index.deinit();
        self.allocator.free(self.points);
        self.allocator.free(self.disp);
        self.allocator.free(self.fixed);
        self.* = undefined;
    }

    fn init(
        allocator: std.mem.Allocator,
        ref: *const Reference,
        body_points: []const [3]f64,
        options: InitOptions,
    ) !Field {
        var pts: std.ArrayList([3]f64) = .empty;
        defer pts.deinit(allocator);
        var disp: std.ArrayList([3]f64) = .empty;
        defer disp.deinit(allocator);

        if (options.fixed) |fixed| {
            if (fixed.points.len > 0) {
                try pts.appendSlice(allocator, fixed.points);
                try disp.appendSlice(allocator, fixed.disp);
            }
        }

        const all_body = if (options.fixed) |fixed|
            try vec.concatPoints(allocator, &.{ body_points, fixed.points })
        else
            try allocator.dupe([3]f64, body_points);
        defer allocator.free(all_body);

        var body_fit_mean: f64 = 0;
        if (body_points.len > 0) {
            var proj = try projectWithBvh(allocator, ref.rf_bvh.view(), body_points, ref.R_f32, ref.RF);
            defer proj.deinit();
            body_fit_mean = vec.meanF64(proj.dist);

            var good: usize = 0;
            for (proj.dist) |d| {
                if (d <= options.max_body_dev) good += 1;
            }
            const good_tri = try allocator.alloc(u32, good);
            defer allocator.free(good_tri);
            const good_bary = try allocator.alloc([3]f64, good);
            defer allocator.free(good_bary);
            var gi: usize = 0;
            for (proj.dist, 0..) |d, i| {
                if (d <= options.max_body_dev) {
                    good_tri[gi] = proj.tri[i];
                    good_bary[gi] = proj.bary[i];
                    gi += 1;
                }
            }
            const mapped = try interp(allocator, ref.Rtb, ref.RF, good_tri, good_bary);
            defer allocator.free(mapped);

            gi = 0;
            for (proj.dist, 0..) |d, i| {
                if (d <= options.max_body_dev) {
                    try pts.append(allocator, body_points[i]);
                    try disp.append(allocator, vec.sub3(mapped[gi], body_points[i]));
                    gi += 1;
                }
            }
        }

        const keep = try allocator.alloc(bool, ref.extra_pts.len);
        defer allocator.free(keep);
        if (all_body.len > 0) {
            var body_index = try knn.Index.init(allocator, all_body);
            defer body_index.deinit();
            var near = try body_index.search(allocator, ref.extra_pts, 1);
            defer near.deinit();
            for (keep, 0..) |*flag, i| flag.* = near.distAt(i, 0) > options.extra_radius;
        } else {
            @memset(keep, true);
        }
        if (options.extra_pts_exclude) |exclude| {
            for (keep, exclude) |*flag, ex| flag.* = flag.* and !ex;
        }

        for (keep, 0..) |flag, i| {
            if (!flag) continue;
            try pts.append(allocator, ref.extra_pts[i]);
            try disp.append(allocator, vec.sub3(ref.extra_pts_target[i], ref.extra_pts[i]));
        }

        const owned_pts = try pts.toOwnedSlice(allocator);
        errdefer allocator.free(owned_pts);
        const owned_disp = try disp.toOwnedSlice(allocator);
        errdefer allocator.free(owned_disp);
        const owned_fixed = try allocator.alloc(bool, owned_pts.len);
        errdefer allocator.free(owned_fixed);
        @memset(owned_fixed, false);
        const fixed_count = if (options.fixed) |f| f.points.len else 0;
        @memset(owned_fixed[0..@min(fixed_count, owned_fixed.len)], true);
        var index: ?knn.Index = null;
        if (owned_pts.len > 0) index = try knn.Index.init(allocator, owned_pts);

        return .{
            .allocator = allocator,
            .points = owned_pts,
            .disp = owned_disp,
            .fixed = owned_fixed,
            .index = index,
            .body_fit_mean = body_fit_mean,
        };
    }

    /// 从装备内嵌身体构建位移场，并应用鞋部约束：
    /// 有 `shoe_align` 时把源脚映射为 2D-XY 对齐位移（让鞋刚体/微放大贴合摆姿后的输出脚），
    /// 否则钉死为零位移保持作者原位。
    pub fn initFromEmbedded(
        arena: std.mem.Allocator,
        ref: *const Reference,
        embedded: source.EmbeddedBody,
        shoe_align: ?source.ShoeAlign,
    ) !Field {
        if (embedded.E_feet.len > 0) {
            const foot_disp = try arena.alloc([3]f64, embedded.E_feet.len);
            if (shoe_align) |align_xf| {
                for (embedded.E_feet, foot_disp) |p, *dst| dst.* = align_xf.delta(p);
            } else {
                @memset(foot_disp, .{ 0, 0, 0 });
            }
            return init(arena, ref, embedded.E_rest, .{
                .fixed = .{ .points = embedded.E_feet, .disp = foot_disp },
                .extra_pts_exclude = ref.extra_pts_exclude,
            });
        }
        return init(arena, ref, embedded.E, .{});
    }

    /// 通道拆分的位移结果：`body + foot` 严格等于旧 `apply` 的总位移。
    pub const Split = struct {
        /// 身体对应场通道（含额外补点）：来自非固定采样点的反距离权重平均。
        body: [][3]f64,
        /// 脚域通道：来自固定采样点（源脚钉零 / 裤袜压平）的平均。
        foot: [][3]f64,
    };

    /// 对任意装备顶点按最近 k 个采样点的反距离权重（1/(d²+1e-4)）求平均位移，
    /// 并按采样点是否固定（`Field.Fixed`，脚/裤袜专用）拆成 body / foot 两条通道。
    /// 两条通道共用同一个权重分母，因此 `body[i] + foot[i]` 与未拆分时的
    /// 总位移逐字节一致；无固定点的场 foot 全零。
    /// 返回数组由调用方释放（`body` 与 `foot` 各 free 一次）。
    pub fn applySplit(
        self: *const Field,
        allocator: std.mem.Allocator,
        points: []const [3]f64,
        k: usize,
    ) !Split {
        const body = try allocator.alloc([3]f64, points.len);
        errdefer allocator.free(body);
        const foot = try allocator.alloc([3]f64, points.len);
        errdefer allocator.free(foot);
        if (self.points.len == 0) {
            @memset(body, .{ 0, 0, 0 });
            @memset(foot, .{ 0, 0, 0 });
            return .{ .body = body, .foot = foot };
        }

        const index = if (self.index) |*value| value else unreachable;
        var near = try index.search(allocator, points, k);
        defer near.deinit();

        for (points, 0..) |_, qi| {
            var sum_w: f64 = 0;
            var acc_body = Vec3f64{ 0, 0, 0 };
            var acc_foot = Vec3f64{ 0, 0, 0 };
            for (0..near.k) |j| {
                const w = idwWeight(near.distAt(qi, j));
                sum_w += w;
                const src: Vec3f64 = self.disp[near.idxAt(qi, j)];
                if (self.fixed[near.idxAt(qi, j)]) {
                    acc_foot += src * @as(Vec3f64, @splat(w));
                } else {
                    acc_body += src * @as(Vec3f64, @splat(w));
                }
            }
            const final_body = acc_body / @as(Vec3f64, @splat(sum_w));
            const final_foot = acc_foot / @as(Vec3f64, @splat(sum_w));
            body[qi] = .{ final_body[0], final_body[1], final_body[2] };
            foot[qi] = .{ final_foot[0], final_foot[1], final_foot[2] };
        }

        return .{ .body = body, .foot = foot };
    }
};

/// 对任意查询点按最近 k 个源点的反距离权重（1/(d²+1e-4)）插值三维值。
/// 用于把裤袜脚部低点上的 flat 位移转移到整件装备（noHeel 滑块）。
/// 返回数组由调用方释放。
pub fn idw(
    allocator: std.mem.Allocator,
    src_points: []const [3]f64,
    src_values: []const [3]f64,
    queries: []const [3]f64,
    k: usize,
) ![][3]f64 {
    if (src_points.len == 0) {
        const out = try allocator.alloc([3]f64, queries.len);
        @memset(out, .{ 0, 0, 0 });
        return out;
    }
    var index = try knn.Index.init(allocator, src_points);
    defer index.deinit();
    return idwWithIndex(allocator, &index, src_values, queries, k);
}

/// 使用调用方提供的索引执行 IDW 插值。
fn idwWithIndex(
    allocator: std.mem.Allocator,
    index: *const knn.Index,
    src_values: []const [3]f64,
    queries: []const [3]f64,
    k: usize,
) ![][3]f64 {
    const out = try allocator.alloc([3]f64, queries.len);
    errdefer allocator.free(out);
    if (queries.len == 0) return out;

    const kk = @min(k, index.points.len);
    var near = try index.search(allocator, queries, kk);
    defer near.deinit();

    for (queries, 0..) |_, qi| {
        var sum_w: f64 = 0;
        var acc = Vec3f64{ 0, 0, 0 };
        for (0..near.k) |j| {
            const w = idwWeight(near.distAt(qi, j));
            sum_w += w;
            const src: Vec3f64 = src_values[near.idxAt(qi, j)];
            acc += src * @as(Vec3f64, @splat(w));
        }
        const final_acc = acc / @as(Vec3f64, @splat(sum_w));
        out[qi] = .{ final_acc[0], final_acc[1], final_acc[2] };
    }
    return out;
}

/// 位移场的最大分量绝对值（判断该滑块在任一段上是否有位移）。
pub fn maxAbs3(values: []const [3]f64) f64 {
    var maximum: f64 = 0;
    for (values) |v| {
        maximum = @max(maximum, @max(@abs(v[0]), @max(@abs(v[1]), @abs(v[2]))));
    }
    return maximum;
}

test "closestBary: 内部、顶点和三条边的投影坐标" {
    const a = [3]f32{ 0, 0, 0 };
    const b = [3]f32{ 1, 0, 0 };
    const c = [3]f32{ 0, 1, 0 };
    const Case = struct { point: [3]f64, expected: [3]f64 };
    const cases = [_]Case{
        .{ .point = .{ 0.2, 0.3, 2 }, .expected = .{ 0.5, 0.2, 0.3 } },
        .{ .point = .{ 0, 0, 0 }, .expected = .{ 1, 0, 0 } },
        .{ .point = .{ 1, 0, 0 }, .expected = .{ 0, 1, 0 } },
        .{ .point = .{ 0, 1, 0 }, .expected = .{ 0, 0, 1 } },
        .{ .point = .{ 0.5, 0, 0 }, .expected = .{ 0.5, 0.5, 0 } },
        .{ .point = .{ 0.5, 0.5, 0 }, .expected = .{ 0, 0.5, 0.5 } },
        .{ .point = .{ 0, 0.5, 0 }, .expected = .{ 0.5, 0, 0.5 } },
    };
    for (cases) |case| {
        const actual = bvh.closestBaryAndDistSq(case.point, a, b, c).bary;
        for (case.expected, actual) |expected, value| {
            try std.testing.expectApproxEqAbs(expected, value, 1e-12);
        }
    }
}

test "closestBary/faceNormal: 退化三角形保持有限且法线为零" {
    const collapsed = bvh.closestBaryAndDistSq(.{ 1, 2, 3 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }, .{ 0, 0, 0 }).bary;
    try std.testing.expectEqual([3]f64{ 1, 0, 0 }, collapsed);

    const collinear = bvh.closestBaryAndDistSq(.{ 0.5, 1, 0 }, .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }).bary;
    var sum: f64 = 0;
    for (collinear) |value| {
        try std.testing.expect(std.math.isFinite(value));
        sum += value;
    }
    try std.testing.expectApproxEqAbs(@as(f64, 1), sum, 1e-9);
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, faceNormal(.{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 2, 0, 0 }));
    try std.testing.expectEqual([3]f64{ 0, 0, 1 }, faceNormal(.{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 }));
}

test "project: tri、bary、dist 对应内部、边和外部顶点" {
    const verts = [_][3]f64{
        .{ 0, 0, 0 },
        .{ 1, 0, 0 },
        .{ 1, 1, 0 },
        .{ 0, 1, 0 },
    };
    const tris = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    const points = [_][3]f64{
        .{ 0.2, 0.1, 1 },
        .{ 0.8, 0.9, 2 },
        .{ 0.5, -2, 0 },
        .{ 2, 0, 1 },
    };
    var projection = try project(std.testing.allocator, &points, &verts, &tris);
    defer projection.deinit();

    try std.testing.expectEqual(@as(usize, points.len), projection.tri.len);
    try std.testing.expectEqual(@as(usize, points.len), projection.bary.len);
    try std.testing.expectEqual(@as(usize, points.len), projection.dist.len);
    try std.testing.expectEqual(@as(u32, 0), projection.tri[0]);
    try std.testing.expectEqual(@as(u32, 1), projection.tri[1]);
    try std.testing.expectEqual(@as(u32, 0), projection.tri[2]);
    try std.testing.expectEqual(@as(u32, 0), projection.tri[3]);
    const expected_bary = [_][3]f64{
        .{ 0.8, 0.1, 0.1 },
        .{ 0.1, 0.8, 0.1 },
        .{ 0.5, 0.5, 0 },
        .{ 0, 1, 0 },
    };
    const expected_dist = [_]f64{ 1, 2, 2, @sqrt(2.0) };
    for (expected_bary, projection.bary) |expected, actual| {
        for (expected, actual) |e, value| try std.testing.expectApproxEqAbs(e, value, 1e-9);
    }
    for (expected_dist, projection.dist) |expected, actual| {
        try std.testing.expectApproxEqAbs(expected, actual, 1e-9);
    }
}

test "project: 复用 BVH 与一次性 project 结果逐值一致" {
    const verts = [_][3]f64{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 1, 1, 0 }, .{ 0, 1, 0 } };
    const tris = [_][3]u32{ .{ 0, 1, 2 }, .{ 0, 2, 3 } };
    const points = [_][3]f64{ .{ 0.2, 0.1, 1 }, .{ 0.8, 0.9, 2 }, .{ 0.5, -2, 0 }, .{ 2, 0, 1 } };

    const verts_f32 = try bvh.toF32Slice(std.testing.allocator, &verts);
    defer std.testing.allocator.free(verts_f32);
    var tree = try bvh.build(std.testing.allocator, verts_f32, &tris);
    defer tree.deinit(std.testing.allocator);
    var expected = try project(std.testing.allocator, &points, &verts, &tris);
    defer expected.deinit();
    var actual = try projectWithBvh(std.testing.allocator, tree.view(), &points, verts_f32, &tris);
    defer actual.deinit();

    try std.testing.expectEqualSlices(u32, expected.tri, actual.tri);
    try std.testing.expectEqualSlices(f64, expected.dist, actual.dist);
    for (expected.bary, actual.bary) |e, a| try std.testing.expectEqual(e, a);
}

test "field: 空查询与空采样返回等长零值" {
    const verts = [_][3]f64{ .{ 0, 0, 0 }, .{ 1, 0, 0 }, .{ 0, 1, 0 } };
    const tris = [_][3]u32{.{ 0, 1, 2 }};
    var projection = try project(std.testing.allocator, &.{}, &verts, &tris);
    defer projection.deinit();
    try std.testing.expectEqual(@as(usize, 0), projection.tri.len);
    try std.testing.expectEqual(@as(usize, 0), projection.bary.len);
    try std.testing.expectEqual(@as(usize, 0), projection.dist.len);

    const queries = [_][3]f64{.{ 1, 2, 3 }};
    const zero = try idw(std.testing.allocator, &.{}, &.{}, &queries, 8);
    defer std.testing.allocator.free(zero);
    try std.testing.expectEqual([3]f64{ 0, 0, 0 }, zero[0]);

    const interpolated = try interp(std.testing.allocator, &verts, &tris, &.{}, &.{});
    defer std.testing.allocator.free(interpolated);
    try std.testing.expectEqual(@as(usize, 0), interpolated.len);
}
