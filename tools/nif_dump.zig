//! 诊断工具：把一个 NIF 的全部 BSTriShape 顶点/三角形导出为二进制 + 文本元数据，
//! 供 Python 侧（numpy/scipy）做几何验证（贴合距离、穿模、decal 相对偏移等）。
//!
//! 顶点坐标按与 pipeline 相同的约定输出：蒙皮形状直接用顶点数据（已是全局空间），
//! 非蒙皮形状先 to_global。三角形从 nifly 取（蒙皮形状的三角形只存在于 NiSkinPartition，
//! raw BSTriShape 里 num_triangles = 0，不能直接用）。输出文件：
//!   <out>.<i>.pos  f64 小端 [nverts][3]
//!   <out>.<i>.tri  u32 小端 [ntris][3]
//!   <out>.meta.txt 每行一个形状：name \t skinned \t nverts \t ntris \t posFile \t triFile
//!   <out>.bones.txt 每个形状的骨骼列表与逐骨骼权重汇总（总权重/最大权重/加权质心）
//!
//! 用法（项目根目录）：
//!   zig build
//!   zig-out\bin\nif-dump.exe <nif路径> <输出前缀>

const std = @import("std");
const nifcore = @import("nifcore");
const nifly = @import("nifly");

const SkyrimNIF = nifcore.skyrimnif;

pub fn main(init: std.process.Init) !void {
    const allocator = init.gpa;
    const io = init.io;

    var args_it = try std.process.Args.Iterator.initAllocator(init.minimal.args, allocator);
    defer args_it.deinit();
    _ = args_it.next();
    const nif_path = args_it.next() orelse {
        std.debug.print("usage: nif-dump <nif> <out_prefix>\n", .{});
        std.process.exit(2);
    };
    const out_prefix = args_it.next() orelse {
        std.debug.print("usage: nif-dump <nif> <out_prefix>\n", .{});
        std.process.exit(2);
    };

    var nif = try SkyrimNIF.init(allocator, io, nif_path);
    defer nif.deinit();

    // nifly 侧：按形状名取三角形（含 NiSkinPartition）。
    var file = try nifly.File.open(allocator, nif_path);
    defer file.deinit();

    const shapes = try nif.shapes(allocator);
    defer allocator.free(shapes);

    var meta: std.ArrayList(u8) = .empty;
    defer meta.deinit(allocator);

    for (shapes, 0..) |*info, index| {
        const name = info.name orelse "";
        const local = try nif.positions(allocator, info);
        defer allocator.free(local);
        if (local.len == 0) continue;
        const skinned = info.shape.skin >= 0;
        const points = if (skinned) local else try nif.to_global(allocator, info, local);
        defer if (!skinned) allocator.free(points);

        // 三角形：优先 nifly 同名形状（名称经 NIF 字符串表，两种解析结果一致）。
        var tri_u16: []const nifly.Tri = &.{};
        var owned_tris: ?[]nifly.Tri = null;
        var uvs: []const nifly.Vec2 = &.{};
        var owned_uvs: ?[]nifly.Vec2 = null;
        if (name.len > 0) {
            if (file.shapeByName(name)) |shape| {
                const raw = try shape.tris(allocator);
                owned_tris = raw;
                tri_u16 = raw;
                const raw_uvs = try shape.uvs(allocator);
                owned_uvs = raw_uvs;
                uvs = raw_uvs;
            }
        }
        defer if (owned_tris) |raw| allocator.free(raw);
        defer if (owned_uvs) |raw| allocator.free(raw);

        const pos_path = try std.fmt.allocPrint(allocator, "{s}.{d}.pos", .{ out_prefix, index });
        defer allocator.free(pos_path);
        const tri_path = try std.fmt.allocPrint(allocator, "{s}.{d}.tri", .{ out_prefix, index });
        defer allocator.free(tri_path);
        const uv_path = try std.fmt.allocPrint(allocator, "{s}.{d}.uv", .{ out_prefix, index });
        defer allocator.free(uv_path);

        const pos_bytes = try allocator.alloc(u8, points.len * 24);
        defer allocator.free(pos_bytes);
        for (points, 0..) |p, i| {
            for (0..3) |axis| {
                std.mem.writeInt(u64, pos_bytes[i * 24 + axis * 8 ..][0..8], @bitCast(p[axis]), .little);
            }
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = pos_path, .data = pos_bytes });

        const tri_bytes = try allocator.alloc(u8, tri_u16.len * 12);
        defer allocator.free(tri_bytes);
        for (tri_u16, 0..) |t, i| {
            for (0..3) |k| {
                std.mem.writeInt(u32, tri_bytes[(i * 3 + k) * 4 ..][0..4], t[k], .little);
            }
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = tri_path, .data = tri_bytes });

        // UV：f32 小端 [nverts][2]；缺口补 0，长度固定为 points.len。
        const uv_bytes = try allocator.alloc(u8, points.len * 8);
        defer allocator.free(uv_bytes);
        @memset(uv_bytes, 0);
        for (uvs[0..@min(uvs.len, points.len)], 0..) |uv, i| {
            for (0..2) |axis| {
                std.mem.writeInt(u32, uv_bytes[i * 8 + axis * 4 ..][0..4], @bitCast(uv[axis]), .little);
            }
        }
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = uv_path, .data = uv_bytes });

        const line = try std.fmt.allocPrint(allocator, "{s}\t{d}\t{d}\t{d}\t{s}.{d}.pos\t{s}.{d}.tri\t{s}.{d}.uv\n", .{
            name,
            @intFromBool(skinned),
            points.len,
            tri_u16.len,
            out_prefix,
            index,
            out_prefix,
            index,
            out_prefix,
            index,
        });
        defer allocator.free(line);
        try meta.appendSlice(allocator, line);

        std.debug.print("{s}: {s} verts {d} tris {d} skinned {}\n", .{
            nif_path,
            name,
            points.len,
            tri_u16.len,
            skinned,
        });
    }

    const meta_path = try std.fmt.allocPrint(allocator, "{s}.meta.txt", .{out_prefix});
    defer allocator.free(meta_path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = meta_path, .data = meta.items });

    try writeBoneSummary(allocator, io, &file, out_prefix);
}

/// 输出逐形状的骨骼调色板与权重汇总：每个骨骼的总权重、最大权重、加权质心，
/// 以及每个顶点的有效影响数分布。用于核对脚/鞋是否绑定到同一组足部骨骼。
fn writeBoneSummary(allocator: std.mem.Allocator, io: std.Io, file: *nifly.File, out_prefix: []const u8) !void {
    const shapes = try file.shapes(allocator);
    defer allocator.free(shapes);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(allocator);

    for (shapes) |shape| {
        const name = try shape.name(allocator);
        defer allocator.free(name);
        const verts = try shape.verts(allocator);
        defer allocator.free(verts);
        const bones = try shape.boneNames(allocator);
        defer {
            for (bones) |bone| allocator.free(bone);
            allocator.free(bones);
        }

        var weights = try shape.weightsGetPartition(allocator);
        defer allocator.free(weights);
        if (weights.len == 0) {
            allocator.free(weights);
            weights = try shape.weightsGet(allocator);
        }

        var total = try allocator.alloc(f64, @max(bones.len, 1));
        defer allocator.free(total);
        var maximum = try allocator.alloc(f64, @max(bones.len, 1));
        defer allocator.free(maximum);
        var count = try allocator.alloc(usize, @max(bones.len, 1));
        defer allocator.free(count);
        var centroid = try allocator.alloc([3]f64, @max(bones.len, 1));
        defer allocator.free(centroid);
        @memset(total, 0);
        @memset(maximum, 0);
        @memset(count, 0);
        @memset(centroid, .{ 0, 0, 0 });

        const influences = try allocator.alloc(u8, verts.len);
        defer allocator.free(influences);
        @memset(influences, 0);
        const weight_sum = try allocator.alloc(f64, verts.len);
        defer allocator.free(weight_sum);
        @memset(weight_sum, 0);

        for (weights) |entry| {
            if (entry.bone >= bones.len or entry.vertex >= verts.len) continue;
            const b = entry.bone;
            const w: f64 = entry.weight;
            total[b] += w;
            maximum[b] = @max(maximum[b], w);
            count[b] += 1;
            influences[entry.vertex] += 1;
            weight_sum[entry.vertex] += w;
            const p = verts[entry.vertex];
            centroid[b][0] += p[0] * w;
            centroid[b][1] += p[1] * w;
            centroid[b][2] += p[2] * w;
        }

        var max_infl: u8 = 0;
        var unweighted: usize = 0;
        var min_sum: f64 = std.math.inf(f64);
        var max_sum: f64 = 0;
        for (influences, weight_sum) |n, sum| {
            max_infl = @max(max_infl, n);
            if (n == 0) unweighted += 1;
            if (n != 0) {
                min_sum = @min(min_sum, sum);
                max_sum = @max(max_sum, sum);
            }
        }
        if (!std.math.isFinite(min_sum)) min_sum = 0;

        const header = try std.fmt.allocPrint(allocator, "SHAPE\t{s}\t{d}\t{d}\t{d}\t{d}\t{d}\t{d:.3}\t{d:.3}\n", .{
            name, verts.len, bones.len, weights.len, max_infl, unweighted, min_sum, max_sum,
        });
        defer allocator.free(header);
        try buf.appendSlice(allocator, header);

        for (bones, 0..) |bone, i| {
            if (count[i] == 0) continue;
            const line = try std.fmt.allocPrint(allocator, "BONE\t{d}\t{s}\t{d:.2}\t{d:.3}\t{d}\t{d:.2}\t{d:.2}\t{d:.2}\n", .{
                i,
                bone,
                total[i],
                maximum[i],
                count[i],
                if (total[i] > 0) centroid[i][0] / total[i] else 0,
                if (total[i] > 0) centroid[i][1] / total[i] else 0,
                if (total[i] > 0) centroid[i][2] / total[i] else 0,
            });
            defer allocator.free(line);
            try buf.appendSlice(allocator, line);
        }
    }

    const path = try std.fmt.allocPrint(allocator, "{s}.bones.txt", .{out_prefix});
    defer allocator.free(path);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = buf.items });
}
