//! 转换库测试聚合根。
//! 新增含 test 块的源文件必须登记到下面的列表；漏登记会让测试静默缺失。

comptime {
    _ = @import("types.zig");
    _ = @import("algos/bvh.zig");
    _ = @import("algos/mesh_ops.zig");
    _ = @import("algos/geometry.zig");
    _ = @import("algos/field.zig");
    _ = @import("algos/classify.zig");
    _ = @import("algos/clipping_fix.zig");
    _ = @import("algos/clipping_pipeline.zig");
    _ = @import("route.zig");
    _ = @import("request.zig");
    _ = @import("output.zig");
    _ = @import("formats/osp.zig");
    _ = @import("formats/osd.zig");
    _ = @import("algos/weights.zig");
    _ = @import("algos/slider.zig");
    _ = @import("detectors/foot.zig");
    _ = @import("detectors/shoe.zig");
    _ = @import("stages/source.zig");
    _ = @import("stages/source_zap.zig");
    _ = @import("pipeline.zig");
    _ = @import("stages/smp.zig");
    _ = @import("error_path_tests.zig");
}
