//! UBE 纯配置模块：解析逐任务参数并按 reference 稳定分组。
//! 只依赖 std / common / recipe_plan / 本配方 `refs.zig`，不执行扫描或转换。

const std = @import("std");
const foundation = @import("foundation");
const log = foundation.log;
const re = foundation.regex;
const recipe_plan = @import("recipe_plan");
const refs = @import("refs.zig");

const Reference = refs.Reference;

/// 一组按 reference 分组的转换任务：组内一次 Converter.init + 多次 convert。
/// 参考是批级资源：`Converter.init` 在 arena 上加载参考链，与 convert 生命周期绑定，
/// 同一 reference 只加载一次（一组一次 init），换组时 deinit 后再 init。
pub const RefGroup = struct {
    reference: Reference,
    /// tasks 里的下标，保持任务列表顺序，保证日志/产物顺序可复现。
    task_indices: []const usize,
};

/// 一层配置（文件 / mod / 单件通用）：字段对应 config 的
/// `ref` / `gap` / `float_threshold` / `fix_clipping` / `skip`。
/// 全部可空：null 表示该层未设置，由下一层或内置默认决定。
pub const RefSpec = struct {
    reference: ?Reference = null,
    gap: ?f64 = null,
    /// 悬空判定距离（u）：装配到参考 zero 体型后，到参考表面距离大于它即视为悬空。
    float_threshold: ?f64 = null,
    /// 修正强度参数；正值按算法映射膨胀/影响距离，非正值关闭，null 表示本层未设置。
    fix_clipping: ?f64 = null,
    /// 单件跳过开关：true 表示不转换该装备（不触发该件的参考加载与写盘）。
    skip: ?bool = null,
};

/// 逐 outfit 的覆盖：key 只匹配 OSP 原始 SliderSet name（BS 里看到的名字，
/// 如 "DXFC CallMeYours Nonet Top 3BA"）。ESP 没有 SliderSet，不参与匹配。
pub const PerOutfit = struct {
    /// 在 convert 期间借用（随调用方存活），不复制。
    key: []const u8,
    spec: RefSpec,
};

/// 一次转换的三级配置：文件/全局级 default → mod 级 fallback → 单件级 per_outfit。
pub const ModuleConfig = struct {
    default: RefSpec = .{},
    fallback: RefSpec = .{},
    per_outfit: []const PerOutfit = &.{},
};

/// 解析后的逐任务参数（具体值，已按三级配置合并）。
pub const Resolved = struct {
    reference: Reference,
    min_gap: f64,
    float_threshold: f64,
    fix_clipping: f64,
    skip: bool = false,
};

/// 一条 per_outfit 配置对某个名字的匹配优先级；0 = 不匹配。
/// 优先级：精确全等(2) > 正则命中(1)。支持完整正则语法（含 `(?i)` 忽略大小写、`^`/`$` 锚点、`|` 分支等）。
fn matchRank(key: []const u8, outfit: []const u8) !u8 {
    if (key.len == 0) return 0;
    if (std.mem.eql(u8, key, outfit)) return 2;
    return if (try re.isMatch(key, outfit)) 1 else 0;
}

/// 任务的原始 SliderSet 名（OSP 的 `<SliderSet name>`）；ESP 来源为 null。
fn originalName(task: *const recipe_plan.WorkItem) ?[]const u8 {
    return task.source_set;
}

/// 解析每件任务的最终参数（参考 + gap），返回与 tasks 等长的数组（归 allocator，调用方 free）。
/// 优先级：单件 `config` → mod `tuning` → 文件 `default` → 内置默认（参考=调用方 `fallback`、gap=0.1）。
/// 无脚高跟裤袜的 noHeel 滑块由几何能力自动判定，不做配置标记。
/// 单件只匹配 OSP 原始 SliderSet name（如 "DXFC CallMeYours Nonet Top 3BA"）；ESP 没有，直接走 next 级。
/// 匹配优先级：精确全等(2) > 正则命中(1)；同级多条命中取最后一条。
pub fn resolveSpecs(allocator: std.mem.Allocator, tasks: []const recipe_plan.WorkItem, config: ModuleConfig, fallback_ref: Reference) ![]const Resolved {
    const specs = try allocator.alloc(Resolved, tasks.len);
    for (tasks, specs) |*task, *r| {
        var single = RefSpec{};
        var best_rank: u8 = 0;
        const name = originalName(task);
        if (name) |n| {
            for (config.per_outfit) |po| {
                const rank = try matchRank(po.key, n);
                // 同级命中取最后一条：用 >= 让后出现的同优先级条目覆盖。
                if (rank > 0 and rank >= best_rank) {
                    best_rank = rank;
                    single = po.spec;
                }
            }
        }
        const reference = single.reference orelse config.fallback.reference orelse config.default.reference orelse fallback_ref;
        const float_threshold = single.float_threshold orelse config.fallback.float_threshold orelse config.default.float_threshold orelse 4.0;
        const fix_clipping = single.fix_clipping orelse config.fallback.fix_clipping orelse config.default.fix_clipping orelse 0.0;
        const skip = single.skip orelse config.fallback.skip orelse config.default.skip orelse false;
        // 参数在 app 层 fail-fast：非法值应让整个转换失败，而不是逐件 skip。
        if (!skip) {
            if (!(float_threshold >= 0.5 and float_threshold <= 20.0)) return error.InvalidGeometryParams;
            if (!std.math.isFinite(fix_clipping)) return error.InvalidGeometryParams;
        }
        r.* = .{
            .reference = reference,
            .min_gap = single.gap orelse config.fallback.gap orelse config.default.gap orelse 0.1,
            .float_threshold = float_threshold,
            .fix_clipping = fix_clipping,
            .skip = skip,
        };
        if (skip) {
            log.info("ref", "outfit={s} SKIPPED (override)", .{name orelse task.identity.outfit_name});
        } else if (best_rank > 0) {
            log.info("ref", "outfit={s} reference={s} (config rank {d})", .{ name.?, reference, best_rank });
        } else {
            log.info("ref", "outfit={s} reference={s} (fallback)", .{ task.identity.outfit_name, reference });
        }
    }
    return specs;
}

/// 按 reference 首次出现顺序把任务下标分组；组内保持任务列表顺序；`skip=true` 的任务不入组。
/// 分组顺序稳定，保证日志与产物顺序可复现。
pub fn groupByRef(allocator: std.mem.Allocator, tasks: []const recipe_plan.WorkItem, specs: []const Resolved) ![]const RefGroup {
    std.debug.assert(specs.len == tasks.len);

    // 第一遍：按首次出现顺序收集不同的 reference（跳过 skip 任务）。
    var distinct: std.ArrayList(Reference) = .empty;
    defer distinct.deinit(allocator);
    for (specs) |s| {
        if (s.skip) continue;
        var seen = false;
        for (distinct.items) |d| {
            if (std.mem.eql(u8, d, s.reference)) {
                seen = true;
                break;
            }
        }
        if (!seen) try distinct.append(allocator, s.reference);
    }

    // 第二遍：每个 reference 收集命中的任务下标。
    var groups: std.ArrayList(RefGroup) = .empty;
    defer groups.deinit(allocator);
    for (distinct.items) |reference| {
        var idxs: std.ArrayList(usize) = .empty;
        defer idxs.deinit(allocator);
        for (specs, 0..) |s, i| {
            if (!s.skip and std.mem.eql(u8, s.reference, reference)) try idxs.append(allocator, i);
        }
        try groups.append(allocator, .{ .reference = reference, .task_indices = try idxs.toOwnedSlice(allocator) });
    }
    return try groups.toOwnedSlice(allocator);
}

fn testConversionTask(source_set: ?[]const u8, outfit_name: []const u8) recipe_plan.WorkItem {
    return .{
        .src_nif = "unused.nif",
        .identity = .{ .outfit_name = outfit_name, .data_folder = outfit_name, .base = "unused" },
        .group = &.{},
        .source_set = source_set,
        .origin = if (source_set != null) "osp:a.osp" else "esp:a.esp:1",
    };
}

test "matchRank: 精确全等优先于正则匹配，支持正则语法与大小写修饰" {
    try std.testing.expectEqual(@as(u8, 2), try matchRank("Top", "Top"));
    try std.testing.expectEqual(@as(u8, 1), try matchRank("^Top", "Top Long"));
    try std.testing.expectEqual(@as(u8, 1), try matchRank("op Lo", "Top Long"));
    try std.testing.expectEqual(@as(u8, 1), try matchRank("^T.*g$", "Top Long"));
    try std.testing.expectEqual(@as(u8, 0), try matchRank("top", "Top"));
    try std.testing.expectEqual(@as(u8, 1), try matchRank("(?i)top", "Top"));
    try std.testing.expectEqual(@as(u8, 0), try matchRank("", "Top"));
    try std.testing.expectEqual(@as(u8, 0), try matchRank("Skirt", "Top"));
}

test "resolveSpecs & groupByRef: skip=true 正则过滤任务且不触发分组" {
    const tasks = [_]recipe_plan.WorkItem{
        testConversionTask("Keep Top", "keep"),
        testConversionTask("Debug Straps", "debug"),
    };
    const per_outfit = [_]PerOutfit{
        .{ .key = "Straps", .spec = .{ .skip = true } },
    };
    const specs = try resolveSpecs(std.testing.allocator, &tasks, .{ .per_outfit = &per_outfit }, refs.release);
    defer std.testing.allocator.free(specs);
    try std.testing.expect(!specs[0].skip);
    try std.testing.expect(specs[1].skip);

    const groups = try groupByRef(std.testing.allocator, &tasks, specs);
    defer {
        for (groups) |g| std.testing.allocator.free(g.task_indices);
        std.testing.allocator.free(groups);
    }
    try std.testing.expectEqual(@as(usize, 1), groups.len);
    try std.testing.expectEqualSlices(usize, &.{0}, groups[0].task_indices);
}

test "resolveSpecs: 单件正则/精确匹配覆盖三级配置且 ESP 不参与匹配" {
    const tasks = [_]recipe_plan.WorkItem{
        testConversionTask("My Outfit Long", "renamed-long"),
        testConversionTask("Exact", "renamed-exact"),
        testConversionTask(null, "esp-name"),
    };
    const per_outfit = [_]PerOutfit{
        .{ .key = "^My.*", .spec = .{ .gap = 1.0 } },
        .{ .key = "Outfit", .spec = .{ .gap = 2.0 } },
        .{ .key = "^My Outfit", .spec = .{ .gap = 3.0 } },
        .{ .key = "Exact", .spec = .{ .reference = "UBE SE 2.0 Uni_String", .gap = 4.0 } },
        .{ .key = "Exa.*", .spec = .{ .reference = "UBE SE 2.0 Uni_String", .gap = 9.0 } },
        .{ .key = "Exact", .spec = .{ .reference = "UBE SE 2.0 Uni_String", .gap = 4.5 } },
    };
    const config = ModuleConfig{
        .default = .{ .reference = refs.release, .gap = 0.2, .float_threshold = 5.0, .fix_clipping = 10 },
        .fallback = .{ .reference = "UBE SE 2.0 Uni_All", .gap = 0.3, .float_threshold = 6.0, .fix_clipping = 20 },
        .per_outfit = &per_outfit,
    };

    const specs = try resolveSpecs(std.testing.allocator, &tasks, config, "UBE 2.0 Uni_everything");
    defer std.testing.allocator.free(specs);
    try std.testing.expectEqual(@as(usize, tasks.len), specs.len);
    try std.testing.expectEqualStrings("UBE SE 2.0 Uni_All", specs[0].reference);
    try std.testing.expectEqual(@as(f64, 3.0), specs[0].min_gap);
    try std.testing.expectEqual(@as(f64, 6.0), specs[0].float_threshold);
    try std.testing.expectEqual(@as(f64, 20.0), specs[0].fix_clipping);
    try std.testing.expectEqualStrings("UBE SE 2.0 Uni_String", specs[1].reference);
    try std.testing.expectEqual(@as(f64, 4.5), specs[1].min_gap);
    try std.testing.expectEqualStrings("UBE SE 2.0 Uni_All", specs[2].reference);
    try std.testing.expectEqual(@as(f64, 0.3), specs[2].min_gap);
}

test "resolveSpecs: fix_clipping 覆盖优先级 per_outfit > fallback > default > 0.0" {
    // 逐层验证 fix_clipping 合并优先级，避免单一 config 中 fallback 遮蔽 default：
    //   1) per_outfit 命中 → 覆盖 fallback/default；
    //   2) fallback 命中 → 覆盖 default；
    //   3) 仅 default 命中 → 覆盖内置 0.0；
    //   4) 三层均未设置 → 0.0。
    const task_override = [_]recipe_plan.WorkItem{testConversionTask("Override", "override")};
    const task_fallback = [_]recipe_plan.WorkItem{testConversionTask("NoMatch", "fallback")};
    const task_default = [_]recipe_plan.WorkItem{testConversionTask("NoMatch", "default")};
    const task_zero = [_]recipe_plan.WorkItem{testConversionTask(null, "zero")};
    const per_outfit = [_]PerOutfit{.{ .key = "Override", .spec = .{ .fix_clipping = 55 } }};

    // 1) per_outfit > fallback > default
    {
        const specs = try resolveSpecs(std.testing.allocator, &task_override, .{
            .default = .{ .fix_clipping = 30 },
            .fallback = .{ .fix_clipping = 40 },
            .per_outfit = &per_outfit,
        }, refs.release);
        defer std.testing.allocator.free(specs);
        try std.testing.expectEqual(@as(f64, 55.0), specs[0].fix_clipping);
    }
    // 2) fallback > default
    {
        const specs = try resolveSpecs(std.testing.allocator, &task_fallback, .{
            .default = .{ .fix_clipping = 30 },
            .fallback = .{ .fix_clipping = 40 },
        }, refs.release);
        defer std.testing.allocator.free(specs);
        try std.testing.expectEqual(@as(f64, 40.0), specs[0].fix_clipping);
    }
    // 3) default > 0.0
    {
        const specs = try resolveSpecs(std.testing.allocator, &task_default, .{
            .default = .{ .fix_clipping = 30 },
        }, refs.release);
        defer std.testing.allocator.free(specs);
        try std.testing.expectEqual(@as(f64, 30.0), specs[0].fix_clipping);
    }
    // 4) 三层均未设置 → 0.0
    {
        const specs = try resolveSpecs(std.testing.allocator, &task_zero, .{}, refs.release);
        defer std.testing.allocator.free(specs);
        try std.testing.expectEqual(@as(f64, 0.0), specs[0].fix_clipping);
    }
}

test "resolveSpecs: 非有限 fix_clipping 被拒绝，有限值不限范围" {
    const tasks = [_]recipe_plan.WorkItem{testConversionTask(null, "A")};
    const invalid = [_]RefSpec{
        .{ .float_threshold = 0.4 },
        .{ .float_threshold = 20.1 },
        .{ .float_threshold = std.math.nan(f64) },
        .{ .fix_clipping = std.math.nan(f64) },
        .{ .fix_clipping = std.math.inf(f64) },
    };
    for (invalid) |spec| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try std.testing.expectError(
            error.InvalidGeometryParams,
            resolveSpecs(arena.allocator(), &tasks, .{ .fallback = spec }, refs.release),
        );
    }

    for ([_]f64{ -25, 150 }) |value| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const specs = try resolveSpecs(arena.allocator(), &tasks, .{ .fallback = .{ .fix_clipping = value } }, refs.release);
        try std.testing.expectEqual(value, specs[0].fix_clipping);
    }
}

test "groupByRef: 按首次出现分组且组内下标稳定" {
    const tasks = [_]recipe_plan.WorkItem{
        testConversionTask(null, "A"),
        testConversionTask(null, "B"),
        testConversionTask(null, "C"),
        testConversionTask(null, "D"),
    };
    const specs = [_]Resolved{ .{ .reference = refs.release, .min_gap = 0.1, .float_threshold = 4, .fix_clipping = 0 }, .{ .reference = "UBE SE 2.0 Uni_All", .min_gap = 0.1, .float_threshold = 4, .fix_clipping = 0 }, .{ .reference = refs.release, .min_gap = 0.1, .float_threshold = 4, .fix_clipping = 0 }, .{ .reference = "UBE SE 2.0 Uni_String", .min_gap = 0.1, .float_threshold = 4, .fix_clipping = 0 } };
    const groups = try groupByRef(std.testing.allocator, &tasks, &specs);
    defer {
        for (groups) |group| std.testing.allocator.free(group.task_indices);
        std.testing.allocator.free(groups);
    }

    try std.testing.expectEqual(@as(usize, 3), groups.len);
    try std.testing.expectEqualStrings(refs.release, groups[0].reference);
    try std.testing.expectEqualSlices(usize, &.{ 0, 2 }, groups[0].task_indices);
    try std.testing.expectEqualStrings("UBE SE 2.0 Uni_All", groups[1].reference);
    try std.testing.expectEqualSlices(usize, &.{1}, groups[1].task_indices);
    try std.testing.expectEqualStrings("UBE SE 2.0 Uni_String", groups[2].reference);
    try std.testing.expectEqualSlices(usize, &.{3}, groups[2].task_indices);
}
