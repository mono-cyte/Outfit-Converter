//! Converter 内部共享纯值类型与只读查找 helper。
//! 位于 algos / detectors / stages 之下，用于彻底切断 algos/detectors 对 stages 的反向导入。

const std = @import("std");
const nifcore = @import("nifcore");

const SkyrimNIF = nifcore.skyrimnif;

/// 形状重命名项（graft 阶段为避免与目标身体重名所做的临时改名）。
pub const Rename = struct {
    from: []const u8,
    to: []const u8,
};

/// 源 NIF 中一个形状的元信息。所有字段由 arena 分配，生命周期覆盖整个 convert() 调用。
pub const Meta = struct {
    name: []const u8,
    /// 漫反射贴图路径；身体识别与 etc_token 过滤都用它。
    diffuse: []const u8,
    /// `diffuse` 的 ASCII 小写副本，读取时生成一次，避免每次识别都重新分配。
    diffuse_lower: []const u8,
    /// BSDismember 分区号。
    partitions: []u16,
    /// 形状三角形；悬空区域连通性与逐滑块穿模修正需要。
    tris: [][3]u32,
    /// 虚拟形状标识：如 BodySlide 的参考身体，不参与几何碰撞探测。
    is_virtual: bool,
    /// 物理碰撞标识：名字含 Collision 或为 bhk 代理，不参与丝袜判定。
    is_collision: bool,
    /// 形状顶点的 Z 坐标范围（空形状为 NaN），用于无分区或错标分区时的脚部几何识别。
    min_z: f64 = std.math.nan(f64),
    max_z: f64 = std.math.nan(f64),
};

/// 工程 NIF 中一个待贴合形状的运行期记录。
/// `pos` 是局部坐标（写回用），`gpos` 是全局坐标（位移场/anti-clip 用），
/// `skinned` 决定位移是否需要 to_local_delta 换算。
pub const Record = struct {
    info: SkyrimNIF.ShapeInfo,
    name: []const u8,
    pos: [][3]f64,
    gpos: [][3]f64,
    skinned: bool,
};

/// 贴合后的形状点集：按形状名查找，用于隐藏判定、滑块采样与 anti-clip 表面构建。
pub const NamePoints = struct {
    name: []const u8,
    points: [][3]f64,
};

/// 形状名 → 保护权重（0=完全保护，1=正常修正）。
pub const NameMask = struct {
    name: []const u8,
    weights: []const f64,
};

/// 形状名 → 三角形拓扑。
pub const ShapeTris = struct {
    name: []const u8,
    tris: []const [3]u32,
};

/// 源装备内嵌身体的全局顶点与三角形，按脚部分区拆分。
pub const EmbeddedBody = struct {
    E: [][3]f64,
    E_feet: [][3]f64,
    E_rest: [][3]f64,
    E_feet_tris: [][3]u32,
    E_tris: [][3]u32,
};

/// 单只鞋（左或右）在 XY 平面上的有界相似变换（Δz 恒为 0，保鞋底贴地、鞋跟垂直）。
pub const SideTransform = struct {
    pivot: [2]f64 = .{ 0, 0 },
    yaw_rad: f64 = 0,
    scale: f64 = 1.0,
    tx: f64 = 0,
    ty: f64 = 0,

    pub const identity: SideTransform = .{};

    pub fn apply(self: SideTransform, p: [3]f64) [3]f64 {
        const c = @cos(self.yaw_rad) * self.scale;
        const s = @sin(self.yaw_rad) * self.scale;
        const dx = p[0] - self.pivot[0];
        const dy = p[1] - self.pivot[1];
        return .{
            self.pivot[0] + c * dx + s * dy + self.tx,
            self.pivot[1] - s * dx + c * dy + self.ty,
            p[2],
        };
    }

    pub fn delta(self: SideTransform, p: [3]f64) [3]f64 {
        const q = self.apply(p);
        return .{ q[0] - p[0], q[1] - p[1], 0 };
    }

    pub fn isIdentity(self: SideTransform) bool {
        return @abs(self.yaw_rad) < 1e-6 and @abs(self.scale - 1.0) < 1e-6 and
            @abs(self.tx) < 1e-6 and @abs(self.ty) < 1e-6;
    }
};

/// 左右鞋独立的 2D-XY 对齐变换：将源脚 `E_feet` 对齐至摆姿后的输出脚。
pub const ShoeAlign = struct {
    left: SideTransform = .identity,
    right: SideTransform = .identity,

    pub const identity: ShoeAlign = .{};

    pub fn apply(self: ShoeAlign, p: [3]f64) [3]f64 {
        return if (p[0] >= 0) self.left.apply(p) else self.right.apply(p);
    }

    pub fn delta(self: ShoeAlign, p: [3]f64) [3]f64 {
        return if (p[0] >= 0) self.left.delta(p) else self.right.delta(p);
    }

    pub fn isIdentity(self: ShoeAlign) bool {
        return self.left.isIdentity() and self.right.isIdentity();
    }
};

/// 按形状名查找贴合后的点集；返回借用切片，找不到返回 null。
pub fn findPoints(items: []const NamePoints, name: []const u8) ?[]const [3]f64 {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return item.points;
    }
    return null;
}

/// 按形状名查找保护掩码权重；找不到返回 null。
pub fn findMask(items: []const NameMask, name: []const u8) ?[]const f64 {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return item.weights;
    }
    return null;
}

/// 按形状名查找三角形切片；找不到返回 null。
pub fn findShapeTris(items: []const ShapeTris, name: []const u8) ?[]const [3]u32 {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return item.tris;
    }
    return null;
}

/// 返回形状被重命名后的名字；未命中重命名时原样返回。返回值借用入参内存。
pub fn renamed(renames: []const Rename, name: []const u8) []const u8 {
    for (renames) |r| {
        if (std.mem.eql(u8, r.from, name)) return r.to;
    }
    return name;
}

/// 倒序扫描：同名时后出现的覆盖先出现的（与 Python dict 一致）。
fn metaLookupBy(
    metas: []const Meta,
    renames: ?[]const Rename,
    name: []const u8,
) ?*const Meta {
    var i = metas.len;
    while (i > 0) : (i -= 1) {
        const meta_name = if (renames) |rs| renamed(rs, metas[i - 1].name) else metas[i - 1].name;
        if (std.mem.eql(u8, meta_name, name)) return &metas[i - 1];
    }
    return null;
}

/// 按形状名查找源 NIF 的元信息。
pub fn metaLookup(metas: []const Meta, name: []const u8) ?*const Meta {
    return metaLookupBy(metas, null, name);
}

/// 先应用重命名再查元信息：旧身体形状改名后仍需回查贴图/分区/三角形。
pub fn metaLookupRenamed(metas: []const Meta, renames: []const Rename, name: []const u8) ?*const Meta {
    return metaLookupBy(metas, renames, name);
}

test "types.metaLookupRenamed: 重名倒序与重命名查找" {
    var empty_parts = [_]u16{};
    var empty_tris = [_][3]u32{};
    const metas = [_]Meta{
        .{ .name = "Body", .diffuse = "first", .diffuse_lower = "first", .partitions = &empty_parts, .tris = &empty_tris, .is_virtual = false, .is_collision = false },
        .{ .name = "Body", .diffuse = "second", .diffuse_lower = "second", .partitions = &empty_parts, .tris = &empty_tris, .is_virtual = false, .is_collision = false },
        .{ .name = "OldBody", .diffuse = "old", .diffuse_lower = "old", .partitions = &empty_parts, .tris = &empty_tris, .is_virtual = false, .is_collision = false },
    };
    const renames = [_]Rename{.{ .from = "OldBody", .to = "NewBody" }};
    try std.testing.expectEqualStrings("second", metaLookup(&metas, "Body").?.diffuse);
    try std.testing.expectEqualStrings("old", metaLookupRenamed(&metas, &renames, "NewBody").?.diffuse);
    try std.testing.expect(metaLookupRenamed(&metas, &renames, "OldBody") == null);
}
