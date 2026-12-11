//! NIF 形状嫁接：复制装备 NIF、按需重命名原有形状，再把各参考 NIF 的第一个形状完整加入。
//! 与具体体型无关——参考 NIF 由调用方（路线）给出，可以是任意目标体型的基础部件。

const std = @import("std");
const text = @import("foundation").text;
const nifly = @import("nifly");
const types = @import("../types.zig");

pub const Error = error{
    ShapeNotFound,
    ShapeExists,
    NoShapes,
};

const identity_xf: nifly.Transform = .{
    .translation = .{ 0, 0, 0 },
    .rotation = .{ .{ 1, 0, 0 }, .{ 0, 1, 0 }, .{ 0, 0, 1 } },
    .scale = 1,
};

pub const RefSource = struct {
    path: []const u8,
    bytes: []const u8 = &.{},
};

/// 把每个 `refs` 的第一个形状原样加入到已打开的 `nif` 中（优先从预缓存字节内存打开，避免重复磁盘 I/O）。
/// 调用方负责 `nif` 的打开与保存。
pub fn graftRefsInto(
    allocator: std.mem.Allocator,
    nif: *nifly.File,
    refs: []const RefSource,
    rename: []const types.Rename,
) !void {
    for (rename) |r| {
        const sh = nif.shapeByName(r.from) orelse return Error.ShapeNotFound;
        try sh.rename(allocator, r.to);
    }

    for (refs) |src| {
        var ref = if (src.bytes.len > 0)
            try nifly.File.openBuffer(src.bytes)
        else
            try nifly.File.open(allocator, src.path);
        defer ref.deinit();
        try copyShape(allocator, &ref, nif);
    }
}

// 完整复制参考形状：几何、蒙皮、骨骼、权重、分区、着色器与纹理。
/// 把 `ref` 的第一个形状完整复制进 `dst`。
/// 前置条件：`dst` 必须在整个调用期间地址稳定——`createShapeFromData` 返回的新形状引用 `dst` 内部的
/// 形状数组，若 `dst` 被移动或重新分配，该引用会失效。
/// 参考没有形状返回 `NoShapes`；`dst` 已有同名形状返回 `ShapeExists`。
fn copyShape(allocator: std.mem.Allocator, ref: *nifly.File, dst: *nifly.File) !void {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const ref_shapes = try ref.shapes(allocator);
    defer allocator.free(ref_shapes);
    if (ref_shapes.len == 0) return Error.NoShapes;
    const b = ref_shapes[0];

    const shape_name = try b.name(arena);
    // 重名会让 nifly 里两个形状无法区分，直接拒绝。
    if (dst.shapeByName(shape_name) != null) return Error.ShapeExists;

    const verts = try b.verts(allocator);
    defer allocator.free(verts);
    const tris = try b.tris(allocator);
    defer allocator.free(tris);
    const uvs = try b.uvs(allocator);
    defer allocator.free(uvs);
    const normals = try b.normals(allocator);
    defer allocator.free(normals);

    // UV/法线只有数量与顶点完全一致才复制，否则留空让 nifly 生成默认值，避免属性错位。
    const uv_arg: ?[]const nifly.Vec2 = if (uvs.len == verts.len and verts.len > 0) uvs else null;
    const normal_arg: ?[]const nifly.Vec3 = if (normals.len == verts.len and verts.len > 0) normals else null;

    const new = try dst.createShapeFromData(allocator, shape_name, verts, tris, uv_arg, normal_arg);
    // 先建蒙皮容器再补骨骼：addBone/写权重都依赖形状已有蒙皮结构。
    new.createSkinning();
    if (b.globalToSkin()) |g2s| new.setGlobalToSkin(g2s);

    const root_name: []const u8 = blk: {
        const root = ref.root() catch null;
        if (root) |r| break :blk try r.name(arena);
        break :blk "";
    };

    const bone_names = try b.boneNames(arena);
    // 骨骼节点变换/父节点取自参考 NIF 的节点树；父节点是根节点时视为顶层，不记录。
    // 先把调色板全部建好，权重必须等调色板与分区都确定后再整体写入。
    // addBone 只追加骨骼，不会动已有骨骼的 boneTransform；若改成整表重建
    // （nifly 的 SetShapeBoneList 会清空并重建 NiSkinData::bones），
    // 除最后一根骨外的绑定矩阵都会变单位阵，游戏里表现为躯干被拉伸。
    for (bone_names) |bone| {
        var xf: nifly.Transform = identity_xf;
        var parent: ?[]const u8 = null;
        if (ref.nodeByName(bone)) |node| {
            xf = node.transform();
            if (node.parent()) |p| {
                const pn = try p.name(arena);
                if (pn.len > 0 and !std.mem.eql(u8, pn, root_name)) parent = pn;
            }
        }
        _ = try new.addBone(allocator, bone, xf, parent);
        if (b.skinToBone(allocator, bone)) |stb| new.setSkinToBone(allocator, bone, stb);
    }

    // 顺序有依赖：着色器先复制，纹理槽位才有效；分区最后写，依赖已建好的三角面。
    try new.copyShader(b);

    for (0..b.textureSlotCount()) |slot| {
        if (try b.texture(arena, slot)) |path| {
            if (path.len > 0) new.setTexture(allocator, slot, path);
        }
    }

    const parts = try b.partitions(allocator);
    defer allocator.free(parts);
    if (parts.len > 0) {
        const part_tris = try b.partitionTris(allocator);
        defer allocator.free(part_tris);
        new.setPartitions(parts, part_tris);
    }

    // 调色板与分区已确定：从参考 NIF 整体克隆权重，一次原子覆盖写入。
    // `weightsSet` 会同时重建 NiSkinData 与分区 vertexWeights/boneIndices；
    // 逐骨 setBoneWeights 只写 vertData，会丢掉分区里的权重。
    const groups = try b.boneWeights(arena);
    const cur_names = try new.boneNames(arena);
    var entries: std.ArrayList(nifly.ShapeWeight) = .empty;
    defer entries.deinit(allocator);
    for (groups) |g| {
        const pos = text.findBonePos(cur_names, g.bone) orelse continue;
        if (pos > std.math.maxInt(u8)) continue;
        for (g.pairs) |p| {
            if (p.weight <= 0) continue;
            try entries.append(allocator, .{ .vertex = p.vertex, .bone = @intCast(pos), .weight = p.weight });
        }
    }
    new.weightsSet(entries.items);
}
