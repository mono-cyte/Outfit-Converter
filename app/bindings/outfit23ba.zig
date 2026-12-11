//! 无身形服装 → 3BA Python 绑定（薄适配层）：直接调用 `ba3.convert`。
//!
//! 产物是 Python 扩展 `zig-out/python/OutfitTo3ba.pyd`：
//!   import OutfitTo3ba
//!   OutfitTo3ba.convert(r"E:\path\to\mod", ref_root=r"E:\Outfit Converter\ref", out_dir=r"E:\out")
//!
//! 转换模型在 `src/recipes/ba3/model.zig`；本文件只负责参数翻译与生命周期。

const std = @import("std");
const ba3 = @import("ba3");
const py = @import("zypy");

/// Python 入口：Python 只能传路径，allocator / io 在这里创建。
/// ref_root 是参考资产根目录（与 CLI 的 <ref_root> 同义，缺省 "ref"）。
/// out_dir 是产物根目录（与 CLI 的 <out_dir> 同义，缺省 "." = CWD）。
fn convert(mod_dir: py.Str, ref_root: py.Str, out_dir: py.Str) !void {
    const dir = try mod_dir.utf8();
    const ref_dir = try ref_root.utf8();
    const out_path = try out_dir.utf8();

    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();

    // ref 根目录与产物根目录由调用方传入（缺省 "ref" / "."），与 CLI 参数一致。
    try ba3.convert(std.heap.smp_allocator, threaded.io(), dir, .{ .ref_root = ref_dir, .out_dir = out_path });
}

// ZyPy 约定：根文件必须导出名为 `module` 的模块定义（stub 生成也依赖它）。
pub const module = py.module(.{
    .doc = "无身形支持装备 → 3BA Converter 的绑定。",
    .functions = .{
        .convert = py.function(convert, .{
            .doc = "扫描并转换 mod 目录为 3BA BodySlide 工程，产物写到 <out_dir>\\[3BA] <mod名>（out_dir 缺省 \".\" = CWD）。" ++
                "ref_root 可选：参考资产根目录（缺省 \"ref\"）；" ++
                "out_dir 可选：产物根目录（缺省 \".\" = CWD）。",
            .params = &.{ "mod_dir", "ref_root", "out_dir" },
            .defaults = .{ .ref_root = "ref", .out_dir = "." },
        }),
    },
});

comptime {
    // ZyPy 扩展入口：导出 PyInit_OutfitTo3ba。
    py.exportModule(module);
}
