//! 骨骼权重复制：把目标体型参考（身体/脚/手）的骨骼权重按最近顶点反距离插值到装备形状上，
//! 近距离（<= NEAR）完全使用参考权重，远距离（> FAR）保留作者权重，中间线性混合；
//! 参考没有的自定义骨整列保留，最后按 Skyrim SE 的四骨上限剪枝并归一化。
const std = @import("std");
const text = @import("foundation").text;
const field = @import("field.zig");
const geometry = @import("geometry.zig");
const nifly = @import("nifly");
const knn = @import("nanoflann").KNN(f64, 3);

const NEAR: f64 = 2.0;
const FAR: f64 = 8.0;
const K: usize = geometry.KNN_K;
const MAXB: usize = 4;

pub const Error = error{
    NoRefs,
    UposMismatch,
    NoShapes,
};

pub const identity_xf: nifly.Transform = .{
    .translation = .{ 0, 0, 0 },
    .rotation = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    .scale = 1,
};

// ------------------------------------------------------------------ 纯函数

/// 判断全局到蒙皮变换是否近似只有平移（无旋转/缩放，容差 1e-4）。
fn isPlain(xf: nifly.Transform) bool {
    if (@abs(@as(f64, xf.scale) - 1.0) >= 1e-4) return false;
    for (0..3) |r| {
        for (0..3) |c| {
            const v: f64 = xf.rotation[r][c];
            const expect: f64 = if (r == c) 1.0 else 0.0;
            if (@abs(v - expect) > 1e-4 + 1e-5 * @abs(expect)) return false;
        }
    }
    return true;
}

/// 目标形状蒙皮空间为 global + t 时，将参考 skin-to-bone 的平移修正为 `T - scale·R·t`。
fn shiftStb(xf: nifly.Transform, t: [3]f64) nifly.Transform {
    var out = xf;
    const scale: f64 = xf.scale;
    for (0..3) |i| {
        var acc: f64 = 0;
        for (0..3) |j| acc += @as(f64, xf.rotation[i][j]) * t[j];
        out.translation[i] = @floatCast(@as(f64, xf.translation[i]) - scale * acc);
    }
    return out;
}

fn readRootName(arena: std.mem.Allocator, file: *nifly.File) ![]const u8 {
    const root = file.root() catch return "";
    return try root.name(arena);
}

const NodeMeta = struct {
    xf: ?nifly.Transform = null,
    parent: ?[]const u8 = null,
};

fn readNodeMeta(arena: std.mem.Allocator, file: *nifly.File, root_name: []const u8, bone_name: []const u8) !NodeMeta {
    const node = file.nodeByName(bone_name) orelse return .{};
    var parent: ?[]const u8 = null;
    if (node.parent()) |p| {
        const pn = try p.name(arena);
        if (pn.len > 0 and !std.mem.eql(u8, pn, root_name)) parent = pn;
    }
    return .{ .xf = node.transform(), .parent = parent };
}

fn findGroupPairs(groups: []const nifly.BoneWeights, name: []const u8) ?[]const nifly.VertexWeight {
    for (groups) |g| {
        if (std.mem.eql(u8, g.bone, name)) return g.pairs;
    }
    return null;
}

// ------------------------------------------------------------------ 参考数据

pub const RefData = struct {
    bones: []const []const u8,
    stb: []const ?nifly.Transform,
    node_xf: []const ?nifly.Transform,
    node_parent: []const ?[]const u8,
    uw: []f64, // 行 = 参考顶点，列 = bones

    fn boneIndex(self: RefData, name: []const u8) ?usize {
        return text.indexOfName(self.bones, name);
    }
};

/// 打开全部参考 NIF，建立统一的去重骨骼列与稠密权重矩阵（结果归 `arena`）。
pub fn buildRefData(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    ref_nifs: []const []const u8,
    upos: []const []const [3]f64,
) !RefData {
    if (ref_nifs.len == 0) return Error.NoRefs;
    if (upos.len != ref_nifs.len) return Error.UposMismatch;

    const files = try allocator.alloc(nifly.File, ref_nifs.len);
    var opened: usize = 0;
    defer {
        for (files[0..opened]) |*f| f.deinit();
        allocator.free(files);
    }
    for (ref_nifs, 0..) |path, i| {
        files[i] = try nifly.File.open(allocator, path);
        opened += 1;
    }

    var bones: std.ArrayList([]const u8) = .empty;
    var stbs: std.ArrayList(?nifly.Transform) = .empty;
    var node_xfs: std.ArrayList(?nifly.Transform) = .empty;
    var node_parents: std.ArrayList(?[]const u8) = .empty;
    var row_starts: std.ArrayList(usize) = .empty;
    var row_counts: std.ArrayList(usize) = .empty;

    var total_rows: usize = 0;
    for (files, 0..) |*f, fi| {
        const shapes = try f.shapes(allocator);
        defer allocator.free(shapes);
        if (shapes.len == 0) return Error.NoShapes;
        const s = shapes[0];

        const rows = @max(@as(usize, s.vertexCount()), upos[fi].len);
        try row_starts.append(arena, total_rows);
        try row_counts.append(arena, rows);
        total_rows += rows;

        const root_name = try readRootName(arena, f);
        for (try s.boneNames(arena)) |bn| {
            if (text.containsName(bones.items, bn)) continue;
            const meta = try readNodeMeta(arena, f, root_name, bn);
            try bones.append(arena, try arena.dupe(u8, bn));
            try stbs.append(arena, s.skinToBone(allocator, bn));
            try node_xfs.append(arena, meta.xf);
            try node_parents.append(arena, meta.parent);
        }
    }

    const nb = bones.items.len;
    const uw = try arena.alloc(f64, total_rows * nb);
    @memset(uw, 0);
    for (files, 0..) |*f, fi| {
        const shapes = try f.shapes(allocator);
        defer allocator.free(shapes);
        const base = row_starts.items[fi];
        const rows = row_counts.items[fi];
        for (try shapes[0].boneWeights(arena)) |g| {
            const c = text.indexOfName(bones.items, g.bone) orelse continue;
            for (g.pairs) |p| {
                const vi: usize = p.vertex;
                if (vi < rows) uw[(base + vi) * nb + c] += @as(f64, p.weight);
            }
        }
    }

    return .{
        .bones = try bones.toOwnedSlice(arena),
        .stb = try stbs.toOwnedSlice(arena),
        .node_xf = try node_xfs.toOwnedSlice(arena),
        .node_parent = try node_parents.toOwnedSlice(arena),
        .uw = uw,
    };
}

// ------------------------------------------------------------------ 目标旧数据与写回

const OldBone = struct {
    name: []const u8,
    pairs: []const nifly.VertexWeight,
    stb: ?nifly.Transform,
    node_xf: ?nifly.Transform,
    node_parent: ?[]const u8,
};

const OldTarget = struct {
    name: []const u8,
    bones: []const OldBone,
    g2s: nifly.Transform,
};

fn findOldTarget(targets: []const OldTarget, name: []const u8) ?*const OldTarget {
    for (targets) |*t| {
        if (std.mem.eql(u8, t.name, name)) return t;
    }
    return null;
}

fn captureOldTargets(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    nif: *nifly.File,
    targets: []const []const u8,
    ref: *const RefData,
) ![]const OldTarget {
    var out: std.ArrayList(OldTarget) = .empty;
    const root_name = try readRootName(arena, nif);

    for (targets) |tname| {
        const shape = nif.shapeByName(tname) orelse continue;
        const names = try shape.boneNames(arena);
        if (names.len == 0) continue;
        const g2s = shape.globalToSkin() orelse continue;
        if (!isPlain(g2s)) continue;

        var uniq: std.ArrayList([]const u8) = .empty;
        for (names) |bn| try text.pushUnique(&uniq, arena, bn);

        // 读不到蒙皮数据且参考也没有的骨头无法写回：保留作者权重。
        var stbs: std.ArrayList(?nifly.Transform) = .empty;
        var lost = false;
        for (uniq.items) |bn| {
            const stb = shape.skinToBone(allocator, bn);
            try stbs.append(arena, stb);
            if (stb == null and ref.boneIndex(bn) == null) lost = true;
        }
        if (lost) continue;

        const groups = try shape.boneWeights(arena);
        var obs: std.ArrayList(OldBone) = .empty;
        for (uniq.items, 0..) |bn, bi| {
            const src_pairs = findGroupPairs(groups, bn) orelse &.{};
            const meta = try readNodeMeta(arena, nif, root_name, bn);
            try obs.append(arena, .{
                .name = bn,
                .pairs = try arena.dupe(nifly.VertexWeight, src_pairs),
                .stb = stbs.items[bi],
                .node_xf = meta.xf,
                .node_parent = meta.parent,
            });
        }
        try out.append(arena, .{
            .name = try arena.dupe(u8, tname),
            .bones = try obs.toOwnedSlice(arena),
            .g2s = g2s,
        });
    }
    return out.items;
}

const BlendedShape = struct {
    all_bones: []const []const u8,
    nmat: []const f64,
    used: []const bool,
};

fn blendShapeWeights(
    sa: std.mem.Allocator,
    verts: []const nifly.Vec3,
    ot: *const OldTarget,
    ref: *const RefData,
    u_index: *const knn.Index,
    t: [3]f64,
    smp: bool,
) !BlendedShape {
    const nv = verts.len;
    var allb: std.ArrayList([]const u8) = .empty;
    for (ot.bones) |ob| try allb.append(sa, ob.name);
    for (ref.bones) |rb| try text.pushUnique(&allb, sa, rb);
    const w = allb.items.len;

    const o = try sa.alloc(f64, nv * w);
    @memset(o, 0);
    for (ot.bones, 0..) |ob, c| {
        for (ob.pairs) |p| {
            const vi: usize = p.vertex;
            if (vi < nv) o[vi * w + c] += @as(f64, p.weight);
        }
    }

    const p_pos = try sa.alloc([3]f64, nv);
    for (verts, 0..) |v, i| p_pos[i] = .{
        @as(f64, v[0]) - t[0],
        @as(f64, v[1]) - t[1],
        @as(f64, v[2]) - t[2],
    };

    var near = try u_index.search(sa, p_pos, K);
    defer near.deinit();

    const nmat = try sa.alloc(f64, nv * w);
    const crow = try sa.alloc(f64, w);
    const wbuf = try sa.alloc(f64, near.k);

    // 自定义骨 = 作者有而参考没有的骨骼：整列原样保留，不参与参考混合。
    const custom_cols = try sa.alloc(usize, ot.bones.len);
    const is_custom = try sa.alloc(bool, w);
    @memset(is_custom, false);
    var ncustom: usize = 0;
    for (ot.bones, 0..) |ob, c| {
        if (ref.boneIndex(ob.name) != null) continue;
        custom_cols[ncustom] = c;
        is_custom[c] = true;
        ncustom += 1;
    }

    const ref_cols = try sa.alloc(usize, ref.bones.len);
    for (ref.bones, 0..) |rb, ri| ref_cols[ri] = text.indexOfName(allb.items, rb).?;

    for (0..nv) |q| {
        @memset(crow, 0);
        var sumw: f64 = 0;
        for (0..near.k) |j| {
            const v = field.idwWeight(near.distAt(q, j));
            wbuf[j] = v;
            sumw += v;
        }
        for (0..near.k) |j| wbuf[j] /= sumw;
        for (0..near.k) |j| {
            const ui: usize = near.idxAt(q, j);
            const wj = wbuf[j];
            for (ref_cols, 0..) |c, ri| {
                crow[c] += ref.uw[ui * ref.bones.len + ri] * wj;
            }
        }

        var alpha = std.math.clamp((FAR - near.distAt(q, 0)) / (FAR - NEAR), 0.0, 1.0);
        if (smp) {
            // 作者没用过的骨头不能出现（HDT-SMP 会把它当成自由刚体）。
            for (ot.bones.len..w) |c| crow[c] = 0;
            const left = rowSum(crow);
            if (left > 0.05) {
                for (crow) |*v| v.* /= left;
            } else {
                alpha = 0;
            }
        }

        var keep: f64 = 0;
        for (custom_cols[0..ncustom]) |c| keep += o[q * w + c];
        keep = std.math.clamp(keep, 0.0, 1.0);

        const nrow = nmat[q * w ..][0..w];
        const orow = o[q * w ..][0..w];
        for (0..w) |c| {
            const body = if (is_custom[c]) 0.0 else orow[c];
            nrow[c] = alpha * crow[c] * (1.0 - keep) + (1.0 - alpha) * body;
        }
        for (custom_cols[0..ncustom]) |c| nrow[c] = orow[c];

        // 每顶点最多四骨（Skyrim SE 限制），O(w) 定长 Top-4 剪枝（等权偏小列号），1e-3 以下清零后归一化。
        if (w > MAXB) {
            var top_idx: [MAXB]usize = @splat(0);
            var top_val: [MAXB]f64 = @splat(-std.math.inf(f64));
            for (0..w) |c| {
                const v = nrow[c];
                if (v > top_val[MAXB - 1]) {
                    var pos: usize = MAXB - 1;
                    while (pos > 0 and v > top_val[pos - 1]) : (pos -= 1) {
                        top_val[pos] = top_val[pos - 1];
                        top_idx[pos] = top_idx[pos - 1];
                    }
                    top_val[pos] = v;
                    top_idx[pos] = c;
                }
            }
            @memset(nrow, 0);
            for (0..MAXB) |k| {
                if (top_val[k] > 0) nrow[top_idx[k]] = top_val[k];
            }
        }
        for (nrow) |*v| {
            if (v.* < 1e-3) v.* = 0;
        }
        const tot = rowSum(nrow);
        if (tot <= 0) {
            @memcpy(nrow, orow);
        } else {
            for (nrow) |*v| v.* /= tot;
        }
    }

    const used = try sa.alloc(bool, w);
    @memset(used, false);
    for (0..nv) |q| {
        for (nmat[q * w ..][0..w], 0..) |v, c| {
            if (v != 0) used[c] = true;
        }
    }

    return .{ .all_bones = allb.items, .nmat = nmat, .used = used };
}

fn writeShapeWeights(
    sa: std.mem.Allocator,
    allocator: std.mem.Allocator,
    shape: nifly.Shape,
    nv: usize,
    ot: *const OldTarget,
    ref: *const RefData,
    t: [3]f64,
    blended: BlendedShape,
) !void {
    const t_any = t[0] != 0 or t[1] != 0 or t[2] != 0;
    const w = blended.all_bones.len;

    const chk_names = try shape.boneNames(sa);
    for (ot.bones) |ob| {
        if (text.findBonePos(chk_names, ob.name) != null) continue;
        _ = try shape.addBone(allocator, ob.name, ob.node_xf orelse identity_xf, ob.node_parent);
    }
    for (blended.all_bones[ot.bones.len..], ot.bones.len..) |b, c| {
        if (!blended.used[c] or text.findBonePos(chk_names, b) != null) continue;
        const ri = ref.boneIndex(b) orelse continue;
        _ = try shape.addBone(allocator, b, ref.node_xf[ri] orelse identity_xf, ref.node_parent[ri]);
    }

    const final_names = try shape.boneNames(sa);

    for (ot.bones) |ob| {
        var xf: ?nifly.Transform = ob.stb;
        if (xf == null) {
            if (ref.boneIndex(ob.name)) |ri| {
                if (ref.stb[ri]) |sv| xf = if (t_any) shiftStb(sv, t) else sv;
            }
        }
        if (xf) |x| shape.setSkinToBone(allocator, ob.name, x);
    }
    for (blended.all_bones[ot.bones.len..], ot.bones.len..) |b, c| {
        if (!blended.used[c]) continue;
        if (ref.boneIndex(b)) |ri| {
            if (ref.stb[ri]) |sv| {
                shape.setSkinToBone(allocator, b, if (t_any) shiftStb(sv, t) else sv);
            }
        }
    }

    // 预映射列号 → 调色板槽位，避免在 O(nv × w) 循环内重复线性查找骨骼名。
    const col_to_bone = try sa.alloc(?u8, w);
    for (blended.all_bones, 0..) |b, c| {
        const pos = text.findBonePos(final_names, b);
        col_to_bone[c] = if (pos != null and pos.? <= std.math.maxInt(u8)) @intCast(pos.?) else null;
    }

    var entries: std.ArrayList(nifly.ShapeWeight) = .empty;
    for (0..nv) |q| {
        for (0..w) |c| {
            const v = blended.nmat[q * w + c];
            if (v == 0) continue;
            const bone = col_to_bone[c] orelse continue;
            try entries.append(sa, .{ .vertex = @intCast(q), .bone = bone, .weight = @floatCast(v) });
        }
    }
    shape.weightsSet(entries.items);
}

// ------------------------------------------------------------------ 入口

/// 在已打开的 `nif` 中重写 `targets` 形状的骨骼权重。
/// `upos` 顺序与长度必须与构建 `ref` 时一致；`pre_u_index` 非空时直接复用组级预建参考 KD-tree；
/// `smp=true` 时禁止引入作者未用过的骨骼。
pub fn copyWeightsInto(
    allocator: std.mem.Allocator,
    nif: *nifly.File,
    targets: []const []const u8,
    ref: *const RefData,
    upos: []const []const [3]f64,
    pre_u_index: ?*const knn.Index,
    smp: bool,
) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var owned_index: ?knn.Index = null;
    defer if (owned_index) |*idx| idx.deinit();
    const u_index: *const knn.Index = if (pre_u_index) |idx| idx else blk: {
        var u_list: std.ArrayList([3]f64) = .empty;
        for (upos) |u| try u_list.appendSlice(arena, u);
        owned_index = try knn.Index.init(arena, u_list.items);
        break :blk &owned_index.?;
    };

    const old_targets = try captureOldTargets(arena, allocator, nif, targets, ref);

    for (targets) |tname| {
        const ot = findOldTarget(old_targets, tname) orelse continue;
        const shape = nif.shapeByName(tname) orelse continue;

        // 每形状嵌套独立 arena，避免稠密矩阵峰值跨形状累加。
        var sa_state = std.heap.ArenaAllocator.init(allocator);
        defer sa_state.deinit();
        const sa = sa_state.allocator();

        const t = [3]f64{ ot.g2s.translation[0], ot.g2s.translation[1], ot.g2s.translation[2] };
        const verts = try shape.verts(sa);
        const blended = try blendShapeWeights(sa, verts, ot, ref, u_index, t, smp);
        try writeShapeWeights(sa, allocator, shape, verts.len, ot, ref, t, blended);
    }
}

fn rowSum(row: []const f64) f64 {
    var acc: f64 = 0;
    for (row) |v| acc += v;
    return acc;
}

/// 降序比较；权重相等时按列号升序，保证剪枝结果稳定、可复现。
fn sortWeightsDesc(weights: []const f64, a: u32, b: u32) bool {
    const wa = weights[a];
    const wb = weights[b];
    if (wa == wb) return a < b;
    return wa > wb;
}

test "weights 变换: isPlain 容差与 shiftStb 平移公式" {
    var xf = identity_xf;
    xf.translation = .{ 10, -20, 30 };
    try std.testing.expect(isPlain(xf));
    xf.scale = 1.00005;
    try std.testing.expect(isPlain(xf));
    xf.scale = 1.0002;
    try std.testing.expect(!isPlain(xf));
    xf.scale = 1;
    xf.rotation[0][1] = 0.2;
    try std.testing.expect(!isPlain(xf));

    var plain = identity_xf;
    plain.translation = .{ 1, 2, 3 };
    plain.scale = 2;
    const shifted = shiftStb(plain, .{ 0.5, 1, 2 });
    try std.testing.expectApproxEqAbs(@as(f64, 0), @as(f64, shifted.translation[0]), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, 0), @as(f64, shifted.translation[1]), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f64, -1), @as(f64, shifted.translation[2]), 1e-6);
    try std.testing.expectEqual(@as(f32, 1), plain.translation[0]);
    try std.testing.expectEqual(@as(f32, 2), plain.scale);
}

test "weights 数值辅助: 求和与稳定降序" {
    try std.testing.expectEqual(@as(f64, 0), rowSum(&.{}));
    try std.testing.expectApproxEqAbs(@as(f64, 1.5), rowSum(&.{ 0.25, 0.5, 0.75 }), 1e-12);

    const weights = [_]f64{ 0.5, 0.5, 0.25 };
    try std.testing.expect(sortWeightsDesc(&weights, 0, 1));
    try std.testing.expect(!sortWeightsDesc(&weights, 1, 0));
    try std.testing.expect(sortWeightsDesc(&weights, 0, 2));
    try std.testing.expect(!sortWeightsDesc(&weights, 2, 1));
}
