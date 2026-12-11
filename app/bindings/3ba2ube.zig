//! 3BA→UBE Python 绑定（薄适配层）：把 Python 参数解析成 `ube.Options`，走 `ube.convert`。
//!
//! 产物是 Python 扩展 `zig-out/python/Outfit3baToUBE.pyd`：
//!   import Outfit3baToUBE
//!   Outfit3baToUBE.convert(r"E:\path\to\mod", default_config={"ref": "UBE SE 2.0 Uni_String", "gap": 0.5})
//!
//! 转换模型在 `src/recipes/ube/model.zig`；本文件只负责参数翻译、生命周期与结果统计。

const std = @import("std");
const log = @import("foundation").log;
const ube = @import("ube");
const py = @import("zypy");

/// 一层配置 dict → `RefSpec`（`ref`/`gap`/`float_threshold`/`fix_clipping`）。
fn specFromDict(dict: py.Dict) !ube.RefSpec {
    const reference: ?[]const u8 = blk: {
        if (try dict.get(py.Object, "ref")) |obj| {
            defer obj.deinit();
            if (obj.isNone()) break :blk null;
        }
        break :blk if (try dict.get(py.Str, "ref")) |v| try v.utf8() else null;
    };
    const gap: ?f64 = try dict.get(f64, "gap");
    const float_threshold: ?f64 = try dict.get(f64, "float_threshold");
    const fix_clipping: ?f64 = try dict.get(f64, "fix_clipping");
    return .{ .reference = reference, .gap = gap, .float_threshold = float_threshold, .fix_clipping = fix_clipping };
}

/// Python 入口：Python 只能传路径与配置，allocator / io 在这里创建。
///
/// `default_config` 是 mod 级配置对象：`{"ref": ..., "gap": ..., "float_threshold": ..., "fix_clipping": ...}`，
/// 字段均可省略（None = 未设置，回落内置默认）。
/// `configs` 是单件级覆盖列表：`[{"outfit" | "outfits", "ref"/"gap"/"float_threshold"/"fix_clipping"}, ...]`。
/// `ref_root` / `out_dir` 与 CLI 同名参数一致。
/// 返回 `{"converted": <int>, "skipped": <int>}`。
fn convert(
    mod_dir: py.Str,
    default_config: ?py.Dict,
    configs: ?py.Sequence(py.Dict),
    ref_root: py.Str,
    out_dir: py.Str,
) !ube.Stats {
    const dir = try mod_dir.utf8();
    const ref_dir = try ref_root.utf8();
    const out_path = try out_dir.utf8();

    const mod = if (default_config) |dict| try specFromDict(dict) else ube.RefSpec{};
    const fallback = mod.reference orelse ube.release;

    var threaded: std.Io.Threaded = .init(std.heap.page_allocator, .{});
    defer threaded.deinit();

    var per_outfits: std.ArrayList(ube.PerOutfit) = .empty;
    defer per_outfits.deinit(std.heap.page_allocator);
    if (configs) |seq| {
        for (0..seq.len()) |i| {
            const dict = try seq.get(i);
            const spec = try specFromDict(dict);
            const outfit = try dict.get(py.Str, "outfit");
            const outfits = try dict.get(py.Sequence(py.Str), "outfits");
            if (outfit != null and outfits != null) return error.InvalidConf;
            if (outfit) |name| {
                try per_outfits.append(std.heap.page_allocator, .{ .key = try name.utf8(), .spec = spec });
            } else if (outfits) |names| {
                for (0..names.len()) |j| {
                    const name = try names.get(j);
                    try per_outfits.append(std.heap.page_allocator, .{ .key = try name.utf8(), .spec = spec });
                }
            } else {
                return error.InvalidConf;
            }
        }
    }

    const options = ube.Options{
        .fallback = fallback,
        .per_outfit = per_outfits.items,
        .ref_root = ref_dir,
        .out_dir = out_path,
        .tuning = mod,
    };
    return ube.convert(std.heap.smp_allocator, threaded.io(), dir, options) catch |e| {
        log.err("py", "convert FAIL: {s}", .{@errorName(e)});
        return e;
    };
}

pub const module = py.module(.{
    .doc = "3BA→UBE Converter 的绑定。",
    .functions = .{
        .convert = py.function(convert, .{
            .doc = "扫描并转换 mod 目录，产物写到 <out_dir>\\[UBE] <mod名>（out_dir 缺省 \".\" = CWD），" ++
                "返回 {\"converted\": n, \"skipped\": m}。" ++
                "default_config 可选：mod 级配置对象 {\"ref\": \"<release>\" 或精确目录名（如 \"UBE SE 2.0 Uni_All\"），省略回落 release, \"gap\": <float>, " ++
                "\"float_threshold\": <float>, \"fix_clipping\": <有限 float，默认 0>}，字段可省略。" ++
                "configs 可选：单件级覆盖 [{\"outfit\": <OSP 原始 SliderSet name> 或 \"outfits\": [name, ...], " ++
                "\"ref\"/\"gap\"/\"float_threshold\"/\"fix_clipping\": ...}, ...]；单件级优先于 default_config。" ++
                "ref_root 可选：参考资产根目录（缺省 \"ref\"）；out_dir 可选：产物根目录（缺省 \".\" = CWD）。",
            .params = &.{ "mod_dir", "default_config", "configs", "ref_root", "out_dir" },
            .defaults = .{ .ref_root = "ref", .out_dir = "." },
        }),
    },
});

comptime {
    py.exportModule(module);
}
