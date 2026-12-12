//! 诊断工具：验证某个 reference 变体能否成功 `Converter.init`（不跑完整 convert）。
//!
//! 只做 init：打印 buildReference 的 R+S→U 均值/最大值，以及最终成功/失败。
//! `Converter.init` 里的参考链校验超差会直接 `ReferenceMismatch`；换参考前先跑一遍，
//! 失败时按打印的 mean 调整对应 Bundle 的 `reference_params.mean_tolerance`。
//!
//! 用法（项目根目录下，需要 ref/）：
//!   zig build smoke                                   # 默认 release 基线
//!   zig build smoke -Dvariant="UBE SE 2.0 Uni_All"    # 指定 Conversion references 下的任意参考名

const std = @import("std");
const converter = @import("converter");
const ube = @import("ube");
const ube_refs = ube.refs;
const build_options = @import("build_options");

pub fn main() !void {
    const allocator = std.heap.smp_allocator;
    // variant：Conversion references 下的参考名（Template 显示名 / SliderSet 名 / OSP 文件名 / DataFolder / Shape 名），
    // 或 "<release>" 选基线；为空也用基线。解析由 Paths.init 经 ref_catalog 动态完成，失败返回 InvalidReference。
    const reference: ube_refs.Reference = if (build_options.variant.len == 0) ube_refs.release else build_options.variant;

    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();
    const io = threaded.io();

    var paths = try ube_refs.Paths.init(allocator, io, reference, "ref");
    defer paths.deinit();

    const r = ube_refs.buildRoute(reference, &paths);

    std.debug.print(">>> smoke: reference={s}\n", .{reference});
    var conv: converter.Converter = undefined;
    conv.init(allocator, io, r) catch |err| {
        std.debug.print(">>> INIT FAILED: {s}\n", .{@errorName(err)});
        std.process.exit(1);
    };
    std.debug.print(">>> INIT OK: reference={s}, output={s}\n", .{
        conv.route.reference.id,
        (conv.route.output_bundle orelse conv.route.reference).id,
    });
    conv.deinit();
}
