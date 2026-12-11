//! raw NIF 二进制视图与原地 patch 层：positions 局部/全局换算、包围球重算、BODYTRI 定位。
//! 只依赖 raw/*；与 nifly C++ 高层包装并存，职责边界见 nifcore.zig。
//! 下方结构体的字段顺序即 NIF 二进制布局（little-endian，无对齐填充）。

const std = @import("std");
const nif = @import("raw/NIF.zig");

/// NIF 主缓冲所有权：显式区分「句柄独占（deinit 释放）」与「借用外部缓冲（deinit 不释放）」。
pub const BufferStorage = union(enum) {
    owned: []u8,
    borrowed: []u8,

    pub fn slice(self: BufferStorage) []u8 {
        return switch (self) {
            .owned, .borrowed => |b| b,
        };
    }
};

/// NIF 文件运行时句柄。打开后整块文件位于 `buf`，后续所有读写都是原地改这个切片。
/// - allocator：分配头部派生表（block_offsets 等）和 shapes/positions 结果的分配器。
/// - path：打开时的路径（借用），仅用于 save() 的默认落点。
/// - buf：整块 NIF 文件的可写缓冲区切片（与 `storage.slice()` 一致）。
/// - header：解析后的头部派生视图，持有块类型、偏移、字符串表。
/// - storage：显式记录 `buf` 为独占还是借用，替代脆弱的布尔标志。
allocator: std.mem.Allocator,
path: []const u8,
buf: []u8,
header: NiHeaderEx,
storage: BufferStorage,

pub const This = @This();

/// 顶点数据副本的定位描述。
/// 一个 BSTriShape 的顶点数据可能同时存在于两处：BSTriShape 块内（内嵌副本）
/// 和 NiSkinPartition 中（蒙皮分区副本）。两者的顶点位置坐标必须保持一致，
/// 所以需要同时定位，供 set_positions 同步回写。
/// - offset：该副本首个顶点坐标在 buf 中的字节偏移（XYZ 的 X 字段起点）。
/// - vertex_size：单个顶点记录（含 UV、法线等所有属性）的步长，单位字节。
/// - full_precision：位置分量的位宽。Skyrim SE 恒为 true（f32）；f16 兼容分支保留。
pub const VertexCopy = struct {
    offset: usize,
    vertex_size: usize,
    full_precision: bool,
};

/// 打开并解析一个 Skyrim NIF 文件。
///
/// 所有权：调用方持有返回的句柄，必须在用完后调用 `deinit`。
/// 打开成功后文件整块读入 `buf`（由 allocator 分配），文件本身会被立即关闭。
/// - allocator：分配缓冲区、block_offsets、block_types_by_block 等派生表。
/// - io：std.Io 实例（std.testing.expect 或 std.testing.fake）。
/// - path：文件路径（借用，不复制）。
/// 返回：初始化好的 NIF 句柄；错误含义——
///   - error.NifHeaderInvalid：不是合法的 NIF 头部版本。
///   - error.NifTruncated：文件截断，块数据越出 buf。
///   - error.OutOfMemory：allocator 分配失败。
pub fn init(allocator: std.mem.Allocator, io: std.Io, path: []const u8) !This {
    const file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);

    var rbuf: [4096]u8 = undefined;
    var r = file.reader(io, &rbuf);

    const buf = try r.interface.allocRemaining(allocator, .limited(512 * 1024 * 1024));
    errdefer allocator.free(buf);

    return try initOwned(allocator, path, buf);
}

/// 从已有的内存缓冲区初始化 NIF 句柄并接管其所有权（deinit 时释放 `buf`）。
pub fn initOwned(allocator: std.mem.Allocator, path: []const u8, buf: []u8) !This {
    const header = try NiHeaderEx.init(allocator, buf);
    return .{
        .allocator = allocator,
        .path = path,
        .buf = buf,
        .header = header,
        .storage = .{ .owned = buf },
    };
}

/// 借用外部可写内存缓冲区初始化 NIF 句柄（deinit 只释放头部派生表，不释放 `buf`）。
pub fn initBorrowed(allocator: std.mem.Allocator, path: []const u8, buf: []u8) !This {
    const header = try NiHeaderEx.init(allocator, buf);
    return .{
        .allocator = allocator,
        .path = path,
        .buf = buf,
        .header = header,
        .storage = .{ .borrowed = buf },
    };
}

/// 释放 NIF 句柄持有的所有资源。
/// 顺序：仅当 `storage` 为 `.owned` 时释放主缓冲区，再释放头部派生表（header.deinit）。
pub fn deinit(self: *This) void {
    const alloc = self.allocator;
    switch (self.storage) {
        .owned => |b| alloc.free(b),
        .borrowed => {},
    }
    self.header.deinit(alloc);
}

const NiHeaderEx = struct {
    niheader: nif.NiHeader,
    block_types_by_block: []const []const u8,
    block_offsets: []u32, // 派生值，不在文件里

    // 解析 NIF 20.2.0.7 头部、块类型、字符串表和块偏移。
    pub fn init(allocator: std.mem.Allocator, buf: []const u8) !NiHeaderEx {
        var r: std.Io.Reader = .fixed(buf);
        _ = r.takeDelimiterInclusive('\n') catch return error.NifHeaderInvalid;

        var niheader = try nif.NiHeader.init(allocator, &r);
        errdefer niheader.deinit(allocator);

        // 按块下标展开类型名，等价于 Python 的 types[i & 0x7FFF] for i in idx。
        // BlockTypeIndex.block_type 已保留低 15 位，并在 NiHeader.init 中校验。
        const block_types_by_block = try allocator.alloc([]const u8, niheader.num_blocks);
        errdefer allocator.free(block_types_by_block);
        for (niheader.block_type_index, block_types_by_block) |type_index, *type_str| {
            type_str.* = niheader.block_types[type_index.block_type].content;
        }

        // Block Offset 不是文件字段：从块数据起点按 Block Size 依次累加
        const block_offsets = try allocator.alloc(u32, niheader.num_blocks);
        errdefer allocator.free(block_offsets);
        var p = r.seek;
        for (niheader.block_sizes, block_offsets) |size, *ofs| {
            ofs.* = @intCast(p);
            p += size;
        }
        if (p > buf.len) return error.NifTruncated;

        return .{
            .niheader = niheader,
            .block_types_by_block = block_types_by_block,
            .block_offsets = block_offsets,
        };
    }

    // 释放头部各表；字符串/类型名的 content 指向文件缓冲区，不随本函数释放。
    pub fn deinit(self: *NiHeaderEx, allocator: std.mem.Allocator) void {
        self.niheader.deinit(allocator);
        allocator.free(self.block_types_by_block);
        allocator.free(self.block_offsets);
    }

    /// 蒙皮分区中顶点数据副本的定位描述。
    /// 当 BSTriShape 存在蒙皮时，顶点数据同时存于 BSTriShape 块内和 NiSkinPartition 中，
    /// 两者坐标必须一致；此结构体用于定位后者。
    /// - offset：分区顶点数据在 buf 中的起始字节偏移。
    /// - vertex_size：分区内单个顶点记录的步长。
    /// - full_precision：位置分量位宽。Skyrim SE 恒为 true。
    /// - vertex_count：分区顶点总数（由 data_size / vertex_size 计算）。
    pub const NiSkinPartitionDesc = struct {
        offset: usize,
        vertex_size: usize,
        full_precision: bool,
        vertex_count: u32,
    };

    /// 从蒙皮实例块定位其 NiSkinPartition 中的顶点数据副本。
    ///
    /// 先校验块下标与块类型：畸形 NIF 只返回 null，不会越界读取。
    /// 路径：读 skin 块 → 读 partition 引用 → 读 NiSkinPartition 头。
    ///
    /// 所有权：返回值不分配内存（仅返回 buf 中的偏移）。
    /// - buf：整个 NIF 缓冲区。
    /// - block_index_skin：蒙皮实例块的下标。
    /// 返回：分区描述；null 表示该块不是蒙皮实例、或其分区为空、或分区类型不匹配。
    /// 错误：error.NifTruncated（take 越界），error.VertexCountMismatch（BSTriShape 顶点数与分区不一致）。
    pub fn skin_partition_descriptor(self: *const NiHeaderEx, buf: []const u8, block_index_skin: usize) !?NiSkinPartitionDesc {
        if (block_index_skin >= self.block_types_by_block.len) return null;
        const bt = self.block_types_by_block[block_index_skin];
        if (!std.mem.eql(u8, bt, "NiSkinInstance") and
            !std.mem.eql(u8, bt, "BSDismemberSkinInstance")) return null;

        var r: std.Io.Reader = .fixed(buf);
        r.seek = self.block_offsets[block_index_skin];

        _ = try r.take(4); // NiSkinData 引用
        const part_block_index: i32 = try r.takeInt(i32, .little);

        if (part_block_index < 0) return null;
        const part_index: usize = @intCast(part_block_index);
        // 畸形 NIF 的行为不可信：先做边界校验，再按类型过滤。
        if (part_index >= self.block_types_by_block.len) return null;
        if (!std.mem.eql(u8, self.block_types_by_block[part_index], "NiSkinPartition")) return null;

        r.seek = self.block_offsets[part_index];
        _ = try r.takeInt(u32, .little); // 分区数量（本函数只用汇总的顶点数据）
        const data_size: u32 = try r.takeInt(u32, .little);
        const vertex_size: u32 = try r.takeInt(u32, .little);
        // 读掉 BSVertexDesc 以推进到顶点数据起点；SSE 的位置字段恒为 f32，无需再解析位域。
        _ = try r.takeInt(u64, .little);
        if (data_size == 0 or vertex_size == 0) return null;

        return .{
            .offset = r.seek,
            .vertex_size = vertex_size,
            .full_precision = true,
            .vertex_count = data_size / vertex_size,
        };
    }
};

const BSTriShape = nif.BSTriShape;

/// 解析到的 BSTriShape 形状信息。
/// 将 BSTriShape 块的二进制内容连同顶点副本定位、变换信息打包。
/// - shape：原始 BSTriShape 内容（bytesToValue + bytesAsSlice 得到的结构体，内部切片指向 buf）。
/// - block_index：该块在 header.block_types_by_block 中的下标。
/// - name：形状名字（字符串表引用的切片，指向 buf）；null 表示形状无名字。
/// - copies：顶点坐标副本的定位数组（最多两份）；ncopies 记录有效份数。
/// - bound_offset：包围球字段在 buf 中的字节偏移，供 set_positions 回写。
/// - xf：形状的局部变换（translation + rotation + scale）及其在 buf 中的偏移。
pub const ShapeInfo = struct {
    shape: BSTriShape,
    block_index: usize,
    name: ?[]const u8,
    copies: [2]VertexCopy,
    ncopies: usize,
    bound_offset: usize,
    xf: TransformInfo,
    // num_vertices: u32, // 解析后的有效顶点数

    /// 形状的局部变换矩阵信息。
    /// - transform：NiTransform 结构体（translation + rotation + scale）。
    /// - ofs：该变换在 buf 中的起始字节偏移，供上层就地改写。
    pub const TransformInfo = struct {
        transform: nif.NiTransform,
        ofs: usize,
    };
};

/// 从 buf 中解析指定 BSTriShape 块。
///
/// 读取路径（严格按照 NIF 二进制布局顺序）：
///   NiObjectNET → NiAVObject → BSTriShape 头部 → 内嵌顶点数据 → 三角形索引 → 可选的蒙皮分区副本。
///
/// 缓冲区假设：block_index 必须是 BSTriShape 块（由调用者的循环保证），且 buf 已通过
/// header.block_offsets + header.block_sizes 联合保证不越界。
///
/// - block_index：块下标（不是文件偏移）。
/// 返回：ShapeInfo（成功）或 null（该块无有效顶点副本）。
/// 错误：error.VertexCountMismatch（BSTriShape 与 NiSkinPartition 顶点数不一致）。
// 字段读取顺序以 nif.BSTriShape（NiObjectNET → NiAVObject → BSTriShape）为根本依据。
fn parse_shape(self: *const This, block_index: usize) !?ShapeInfo {
    var r: std.Io.Reader = .fixed(self.buf);
    r.seek = self.header.block_offsets[block_index];

    var shape: BSTriShape = undefined;

    // -- NiObjectNET：Name / Extra Data List / Controller --
    shape.object.net.name = try r.takeInt(nif.StringRef, .little);
    const num_extra_data: u32 = try r.takeInt(u32, .little);
    const extra_bytes = try r.take(@as(usize, num_extra_data) * @sizeOf(nif.Ref));
    shape.object.net.extra_data = std.mem.bytesAsSlice(nif.Ref, extra_bytes);
    shape.object.net.controller = try r.takeInt(nif.Ref, .little);

    // -- NiAVObject：Flags / Transform / Collision Object --
    shape.object.flags = try r.takeInt(u32, .little);
    const xf_offset: usize = r.seek;
    shape.object.transform.translation = @bitCast((try r.takeArray(12)).*);
    shape.object.transform.rotation = @bitCast((try r.takeArray(36)).*);
    shape.object.transform.scale = @bitCast(try r.takeInt(u32, .little));
    shape.object.collision_object = try r.takeInt(nif.Ref, .little);

    // -- BSTriShape：Bounding Sphere / Skin / Shader / Alpha / Vertex Desc / 计数 --
    const bound_offset: usize = r.seek;
    shape.bound = std.mem.bytesToValue(nif.BoundingSphere, try r.takeArray(16));
    shape.skin = try r.takeInt(nif.Ref, .little);
    shape.shader_property = try r.takeInt(nif.Ref, .little);
    shape.alpha_property = try r.takeInt(nif.Ref, .little);
    shape.vertex_desc = @bitCast(try r.takeInt(u64, .little));
    shape.num_triangles = try r.takeInt(u16, .little);

    shape.num_vertices = try r.takeInt(u16, .little);
    shape.data_size = try r.takeInt(u32, .little);

    // 内嵌顶点数据：data_size 字节，紧随其后（data_size == 0 时不存在）。
    const vertex_ofs: usize = r.seek;
    if (shape.data_size > 0) {
        shape.vertex_data = try r.take(@intCast(shape.data_size));
    } else {
        shape.vertex_data = &.{};
    }

    // 三角形索引：num_triangles × 3 个 u16，位于顶点数据之后。
    const tri_count: usize = @as(usize, shape.num_triangles) * 3;
    if (tri_count > 0) {
        const tri_bytes = try r.take(tri_count * @sizeOf(u16));
        shape.triangles = std.mem.bytesAsSlice(u16, tri_bytes);
    } else {
        shape.triangles = &.{};
    }

    // 顶点数据副本: BSTriShape 内嵌的一份，加上 NiSkinPartition 中的一份，汇总顶点数量
    var copies: [2]VertexCopy = undefined;

    var ncopies: usize = 0;
    if (shape.data_size > 0) {
        copies[ncopies] = .{
            .offset = vertex_ofs,
            .vertex_size = shape.vertex_desc.vertex_data_stride(),
            .full_precision = true,
        };
        ncopies += 1;
    }
    if (shape.skin >= 0) {
        if (try self.header.skin_partition_descriptor(self.buf, @intCast(shape.skin))) |partition| {
            copies[ncopies] = .{
                .offset = partition.offset,
                .vertex_size = partition.vertex_size,
                .full_precision = partition.full_precision,
            };
            ncopies += 1;

            if (shape.num_vertices == 0) {
                // 某些蒙皮 SSE 形状的顶点数只保存在分区中。
                shape.num_vertices = @intCast(partition.vertex_count); // 信任实际不会超过 u16

            } else if (@as(u32, shape.num_vertices) != partition.vertex_count) {
                return error.VertexCountMismatch;
            }
        }
    }
    if (ncopies == 0) return null;

    const name_i = shape.object.net.name;
    const strings = self.header.niheader.strings;
    const name: ?[]const u8 = if (name_i >= 0 and @as(usize, @intCast(name_i)) < strings.len)
        strings[@intCast(name_i)]
    else
        null;

    return .{
        .shape = shape,
        .block_index = block_index,
        .bound_offset = bound_offset,
        .ncopies = ncopies,
        .copies = copies,
        .name = name,
        .xf = .{
            .transform = shape.object.transform,
            .ofs = xf_offset,
        },
    };
}

/// 遍历全部 BSTriShape 块并返回可访问的形状列表。
///
/// 所有权：返回的切片由调用者 free；其中每个 ShapeInfo 内部的切片（shape.vertex_data、
/// shape.triangles、name 等）都指向 self.buf，不能比本句柄活得更久。
///
/// 缓冲区假设：header.block_types_by_block 和 header.block_offsets 已在 init 阶段校验，
/// 此处只读，不修改任何内容。
/// - allocator：分配返回切片的数组项（不复制 buf 内容）。
/// 返回：BSTriShape 的 ShapeInfo 列表（文件内的 BSTriShape 数量即为返回长度）。
/// 错误：error.VertexCountMismatch、error.OutOfMemory。
pub fn shapes(self: *const This, allocator: std.mem.Allocator) ![]ShapeInfo {
    var list: std.ArrayList(ShapeInfo) = .empty;
    errdefer list.deinit(allocator);
    for (self.header.block_types_by_block, 0..) |block_type, bi| {
        if (!std.mem.eql(u8, block_type, "BSTriShape")) continue;
        if (try self.parse_shape(bi)) |shape| try list.append(allocator, shape);
    }
    return list.toOwnedSlice(allocator);
}

/// 从首个顶点数据副本读取形状局部空间坐标，统一转换为 f64。
///
/// 缓冲区假设：shape.copies[0].offset + num_vertices * vertex_size 不越过 buf 末尾
/// （由 parse_shape 阶段的 block_sizes 校验保证）。
///
/// 所有权：返回的 [][3]f64 切片由 allocator 分配，调用者 free。
/// - shape：形状信息（只读，不修改）。
/// 返回：shape.num_vertices 个 f64 精度的 [x, y, z] 坐标。
pub fn positions(self: *const This, allocator: std.mem.Allocator, shape: *const ShapeInfo) ![][3]f64 {
    const result = try allocator.alloc([3]f64, shape.shape.num_vertices);
    const copy = shape.copies[0];
    for (result, 0..) |*point, i| point.* = readPosition(copy, self.buf, i);
    return result;
}

/// 读取形状的顶点 Alpha 通道（顶点颜色），映射到 0.0-1.0 f64。
/// 没有顶点颜色时返回 null。
pub fn alphas(self: *const This, allocator: std.mem.Allocator, shape: *const ShapeInfo) !?[]f64 {
    const desc = shape.shape.vertex_desc;
    // VF_COLORS 标志位通常为 1 << 1 (2)。
    if (desc.vertex_attributes & 2 == 0) return null;
    if (desc.color_offset == 0) return null;

    const result = try allocator.alloc(f64, shape.shape.num_vertices);
    const copy = shape.copies[0];
    const color_ofs = @as(usize, desc.color_offset) * 4;
    for (result, 0..) |*a, i| {
        const v_ofs = copy.offset + i * copy.vertex_size + color_ofs;
        // RGBA，A 是第 4 个字节。
        const alpha_byte = self.buf[v_ofs + 3];
        a.* = @as(f64, @floatFromInt(alpha_byte)) / 255.0;
    }
    return result;
}

/// 回写所有顶点数据副本，并按 Python 相同算法重算形状包围球。
///
/// 原地修改 self.buf。步骤：
///   1. 遍历 shape.copies[0..ncopies]，对每份副本的每个顶点调用 writePosition。
///   2. 对 pos 全体做 min/max 得到包围盒 → 中心 = (lo+hi)/2 → 半径 = 所有点到中心的最大距离。
///   3. 将 center[3]f32 + radius f32 原地写入 shape.bound_offset + 0..16。
///
/// 缓冲区假设：writePosition / writeFloat 写入的偏移均由 parse_shape 阶段的 block_sizes 保证在 buf 内。
///
/// - shape：形状信息（只读），其 copies 数组和 bound_offset 决定写入位置。
/// - pos：新坐标数组；长度必须等于 shape.shape.num_vertices。
/// 错误：error.PositionCountMismatch（长度不匹配），error.EmptyPositions（无顶点）。
pub fn set_positions(self: *This, shape: *const ShapeInfo, pos: []const [3]f64) !void {
    if (pos.len != shape.shape.num_vertices) return error.PositionCountMismatch;
    if (pos.len == 0) return error.EmptyPositions;

    // 先同步所有顶点副本，因为某些蒙皮形状的顶点同时存在于 BSTriShape 和 NiSkinPartition。
    for (shape.copies[0..shape.ncopies]) |copy| {
        for (pos, 0..) |point, i| writePosition(copy, self.buf, i, point);
    }

    // 包围球重算：先用一次遍历求出轴对齐包围盒（AABB），中心 = (lo+hi)/2。
    // 这种两阶段算法（AABB center → 精确 radius）与 nifly/Python 的结果一致。
    var lo = pos[0];
    var hi = pos[0];
    for (pos[1..]) |point| {
        for (0..3) |axis| {
            lo[axis] = @min(lo[axis], point[axis]);
            hi[axis] = @max(hi[axis], point[axis]);
        }
    }

    // AABB 的中心作为包围球中心——Skyrim 使用此简化模型。
    var center: [3]f64 = undefined;
    for (0..3) |axis| center[axis] = (lo[axis] + hi[axis]) / 2.0;

    // 半径必须精确扫描每个点到 center 的欧几里得距离的最大值。
    // AABB 对角点不一定就是离中心最远的点（非均匀分布会有偏差）。
    var radius: f64 = 0;
    for (pos) |point| {
        var squared_length: f64 = 0;
        for (0..3) |axis| {
            const delta = point[axis] - center[axis];
            squared_length += delta * delta;
        }
        radius = @max(radius, @sqrt(squared_length));
    }

    // 调 writeFloat 原地写入包围球（center 3×f32 + radius 1×f32 = 16 字节）。
    // bound_offset 是 parse_shape 时记录的 BSTriShape 块内 bound 字段起始位置。
    for (0..3) |axis| writeFloat(f32, self.buf, shape.bound_offset + axis * 4, @floatCast(center[axis]));
    writeFloat(f32, self.buf, shape.bound_offset + 12, @floatCast(radius));
}

/// 将形状的局部空间坐标变换到世界空间。
///
/// 公式：global = local × (rotation.T × scale) + translation。
/// rotation 在 NIF 中存储为列主序的 [3][3]f32，转置后乘以 scale 得到变换矩阵。
///
/// 所有权：返回的切片由 allocator 分配，调用者 free。
/// - shape：只读，使用其 xf.transform 中的 rotation/scale/translation。
/// - local：局部坐标数组（与 positions() 的输出语义一致）。
pub fn to_global(_: *const This, allocator: std.mem.Allocator, shape: *const ShapeInfo, local: []const [3]f64) ![][3]f64 {
    const transform = shape.xf.transform;
    const result = try multiplyPoints(allocator, local, transformMatrix(transform));
    for (result) |*point| {
        for (0..3) |axis| point[axis] += transform.translation[axis];
    }
    return result;
}

/// 将世界空间中的增量向量变换回局部空间。
///
/// 公式：local_delta = global_delta × inverse(rotation.T × scale)。
/// 与 to_global 配对使用：to_global(local) = global，to_local_delta 是其线性部分的逆，
/// 所以只适用于"世界空间的平移量"而非绝对坐标（translation 项不进入）。
///
/// 所有权：返回的切片由 allocator 分配，调用者 free。
/// 错误：error.SingularTransform（变换矩阵不可逆，scale 为 0）。
pub fn to_local_delta(_: *const This, allocator: std.mem.Allocator, shape: *const ShapeInfo, delta: []const [3]f64) ![][3]f64 {
    const inverse = try inverse3(transformMatrix(shape.xf.transform));
    return multiplyPoints(allocator, delta, inverse);
}

/// 将整个就地修改后的 NIF 缓冲区写入指定路径。
/// 已存在的同名文件会被覆盖；路径相对于 cwd 解析。
/// - io：std.Io 实例。
/// - path：目标文件路径（借用，不复制）。
pub fn save(self: *const This, io: std.Io, path: []const u8) !void {
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = self.buf });
}

/// 求 NIF 所有形状的最低 z；非蒙皮形状先转全局坐标。
/// 没有形状时返回 null。
pub fn lowestPoint(self: *const This, allocator: std.mem.Allocator) !?f64 {
    const shapes_list = try self.shapes(allocator);
    defer allocator.free(shapes_list);

    var lowest: ?f64 = null;
    for (shapes_list) |shape| {
        const local = try self.positions(allocator, &shape);
        defer allocator.free(local);
        if (local.len == 0) continue;

        const z = if (shape.shape.skin >= 0) skinned: {
            var min_z: ?f64 = null;
            for (local) |p| min_z = if (min_z) |m| @min(m, p[2]) else p[2];
            break :skinned min_z.?;
        } else global: {
            const points = try self.to_global(allocator, &shape, local);
            defer allocator.free(points);
            var min_z: ?f64 = null;
            for (points) |p| min_z = if (min_z) |m| @min(m, p[2]) else p[2];
            break :global min_z.?;
        };
        lowest = if (lowest) |value| @min(value, z) else z;
    }
    return lowest;
}

// 纯计算函数：从字节缓冲区中按顶点索引取出局部空间坐标，不读写任何外部状态。
//
// 数学方法：
// 1. 寻址为仿射映射 offset(i) = base + i * vertex_size。
//    vertex_size 是单个顶点记录（含 UV、法线、切线等属性）的步长，因此第 i 个顶点的
//    XYZ 起点是等差数列 base + i * vertex_size，再按轴线性加偏移 axis * width。
// 2. 每个分量按小端 IEEE-754 读取：full_precision 为真时取 f32（4 字节），否则取 f16（2 字节），
//    两种都是二进制浮点，尾数/指数位宽不同。
// 3. 结果统一提升为 f64。f16/f32 -> f64 是精确的指数-尾数扩展（f64 的指数宽 11 位、
//    尾数宽 52 位，均能无损容纳），故该步不引入舍入误差，返回的是规范化后的同一实数。
fn readPosition(copy: VertexCopy, buf: []const u8, index: usize) [3]f64 {
    const offset = copy.offset + index * copy.vertex_size;
    var point: [3]f64 = undefined;
    for (0..3) |axis| {
        // 每轴偏移：紧凑 f32 为 4 字节，半精度 f16 为 2 字节。
        if (copy.full_precision) {
            point[axis] = readFloat(f32, buf, offset + axis * 4);
        } else {
            point[axis] = readFloat(f16, buf, offset + axis * 2);
        }
    }
    return point;
}

/// 将 f64 精度的顶点坐标按 copy.full_precision 回写到 buf。
/// 与 readPosition 对称。f64 → f32 / f16 的降位由 Zig 的 @floatCast 完成（最近邻舍入）。
/// - copy：定位信息，不修改。
/// - buf：整个 NIF 缓冲区（此函数只写顶点坐标区域）。
/// - index：顶点下标。
/// - point：要写入的 [x, y, z]。
/// 缓冲区假设：copy.offset + index * vertex_size + axis * width 在 buf 内。
fn writePosition(copy: VertexCopy, buf: []u8, index: usize, point: [3]f64) void {
    const offset = copy.offset + index * copy.vertex_size;
    for (0..3) |axis| {
        if (copy.full_precision) {
            writeFloat(f32, buf, offset + axis * 4, @floatCast(point[axis]));
        } else {
            writeFloat(f16, buf, offset + axis * 2, @floatCast(point[axis]));
        }
    }
}

/// 从 buf[offset..offset+sizeOf(T)] 按小端 IEEE-754 读取一个 f16 或 f32。
/// 仅支持 f16 / f32（comptime 校验），不分配内存。
/// - T：f16 或 f32（comptime）。
/// - buf：整个 NIF 缓冲区。
/// - offset：字节偏移。
/// 缓冲区假设：offset + sizeOf(T) ≤ buf.len。
fn readFloat(comptime T: type, buf: []const u8, offset: usize) T {
    const U: type = switch (@bitSizeOf(T)) {
        16 => u16,
        32 => u32,
        else => @compileError("only f16/f32 are supported"),
    };
    return @bitCast(std.mem.readInt(U, buf[offset..][0..@sizeOf(T)], .little));
}

/// 将一个 f16 或 f32 按小端 IEEE-754 写入 buf[offset..offset+sizeOf(T)]。
/// 仅支持 f16 / f32（comptime 校验），不分配内存。
/// - T：f16 或 f32（comptime）。
/// - buf：整个 NIF 缓冲区。
/// - offset：字节偏移。
/// - value：要写入的浮点数。
/// 缓冲区假设：offset + sizeOf(T) ≤ buf.len。
fn writeFloat(comptime T: type, buf: []u8, offset: usize, value: T) void {
    const U: type = switch (@bitSizeOf(T)) {
        16 => u16,
        32 => u32,
        else => @compileError("only f16/f32 are supported"),
    };
    std.mem.writeInt(U, buf[offset..][0..@sizeOf(T)], @bitCast(value), .little);
}

/// 将 NiTransform 的 rotation + scale 组合成一个 3×3 f64 变换矩阵。
/// NIF 中 rotation 存储为列主序 [3][3]f32；此处转置为行主序，然后乘以 scale，
/// 得到的矩阵可直接用于点向量的左乘（column-major convention 兼容）。
fn transformMatrix(transform: nif.NiTransform) [3][3]f64 {
    const scale: f64 = transform.scale;
    var matrix: [3][3]f64 = undefined;
    for (0..3) |row| {
        for (0..3) |column| {
            matrix[row][column] = @as(f64, transform.rotation[column][row]) * scale;
        }
    }
    return matrix;
}

/// 用 3×3 矩阵批量左乘点向量。
/// - points：输入点数组（不修改）。
/// - matrix：3×3 变换矩阵（行主序）。
/// 返回：新点数组，由 allocator 分配，调用者 free。
fn multiplyPoints(allocator: std.mem.Allocator, points: []const [3]f64, matrix: [3][3]f64) ![][3]f64 {
    const result = try allocator.alloc([3]f64, points.len);
    for (points, result) |point, *out| {
        for (0..3) |column| {
            out[column] = 0;
            for (0..3) |k| out[column] += point[k] * matrix[k][column];
        }
    }
    return result;
}

/// 求一个 3×3 矩阵的逆。
/// 使用伴随矩阵法（adjugate / determinant）：M⁻¹ = adj(M) / det(M)。
/// 正确处理行/列排列，无需外部库。
/// 错误：error.SingularTransform（det ≈ 0，矩阵不可逆，例如 scale 为 0）。
fn inverse3(m: [3][3]f64) ![3][3]f64 {
    const determinant =
        m[0][0] * (m[1][1] * m[2][2] - m[1][2] * m[2][1]) -
        m[0][1] * (m[1][0] * m[2][2] - m[1][2] * m[2][0]) +
        m[0][2] * (m[1][0] * m[2][1] - m[1][1] * m[2][0]);
    if (determinant == 0) return error.SingularTransform;

    const d = 1.0 / determinant;
    return .{
        .{
            (m[1][1] * m[2][2] - m[1][2] * m[2][1]) * d,
            (m[0][2] * m[2][1] - m[0][1] * m[2][2]) * d,
            (m[0][1] * m[1][2] - m[0][2] * m[1][1]) * d,
        },
        .{
            (m[1][2] * m[2][0] - m[1][0] * m[2][2]) * d,
            (m[0][0] * m[2][2] - m[0][2] * m[2][0]) * d,
            (m[0][2] * m[1][0] - m[0][0] * m[1][2]) * d,
        },
        .{
            (m[1][0] * m[2][1] - m[1][1] * m[2][0]) * d,
            (m[0][1] * m[2][0] - m[0][0] * m[2][1]) * d,
            (m[0][0] * m[1][1] - m[0][1] * m[1][0]) * d,
        },
    };
}
