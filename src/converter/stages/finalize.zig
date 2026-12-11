//! 阶段 3（最终化）：权重复制 + SMP 安全网 + 脚/鞋法线重算 + 删除旧身体形状。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const text = foundation.text;
const nifly = @import("nifly");
const knn = @import("nanoflann").KNN(f64, 3);
const bundle = @import("../bundle.zig");
const structural = @import("structural.zig");
const geometry_stage = @import("geometry_stage.zig");
const smp = @import("smp.zig");
const weights = @import("../algos/weights.zig");
const foot = @import("../detectors/foot.zig");
const shoe = @import("../detectors/shoe.zig");

/// References are borrowed only for the synchronous finalize call.
pub const Context = struct {
    io: std.Io,
    weight_reference: *const weights.RefData,
    weight_positions: []const []const [3]f64,
    weight_index: ?*const knn.Index = null,
    out_feet: ?*const bundle.LoadedSegment,
};

/// Returns allocator-owned NIF bytes; the caller frees them.
pub fn run(
    refs: Context,
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    nif_path: []const u8,
    structural_res: *const structural.Result,
    geom_res: *const geometry_stage.Result,
) ![]u8 {
    // 在开始 Finalize 前复制一份 NIF 字节，供 SMP 安全网失败时回滚。
    const before = try allocator.dupe(u8, structural_res.buf);
    defer allocator.free(before);

    var file = try nifly.File.openBuffer(structural_res.buf);
    defer file.deinit();

    // 1. 权重复制 + SMP 安全网（引入新的未约束刚体骨骼时回滚至权重写入前）
    const smp_flag = smp.hasSmp(before);
    try weights.copyWeightsInto(
        allocator,
        &file,
        geom_res.equipment_shapes,
        refs.weight_reference,
        refs.weight_positions,
        refs.weight_index,
        smp_flag,
    );
    if (smp_flag) {
        var ref_shapes: std.ArrayList([]const u8) = .empty;
        for (geom_res.scope.use_out) |idx| {
            try text.pushUnique(&ref_shapes, arena, geom_res.scope.output[idx].shape);
        }
        if (try smp.checkSafety(arena, refs.io, nif_path, before, ref_shapes.items, &file)) {
            log.warn("smp", "new falling bones detected, weights reverted", .{});
            return allocator.dupe(u8, before);
        }
    }

    // 2. 重算脚 pose 与鞋/袜清障移动后的法线
    if (geom_res.foot_result) |result| {
        if (refs.out_feet) |out_feet| {
            try foot.recalcPosedNormalsInto(allocator, &file, out_feet, result.conformed);
        }
    }
    if (geom_res.clearance.shoe) |res| {
        _ = try shoe.recalcMovedNormalsInto(allocator, &file, res.moved, structural_res.metas, structural_res.renames, geom_res.fitted.conformed);
    }
    if (geom_res.clearance.sock) |res| {
        _ = try shoe.recalcMovedNormalsInto(allocator, &file, res.moved, structural_res.metas, structural_res.renames, geom_res.fitted.conformed);
    }

    // 3. 删除源旧身体与额外移除形状
    for (structural_res.drop_names) |name| {
        _ = file.deleteShape(name);
    }

    return file.saveBuffer(allocator);
}
