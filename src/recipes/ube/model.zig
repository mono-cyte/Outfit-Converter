//! 3BA→UBE 转换模型：输入一个 mod 目录，扫描其 OSP/ESP 并转换全部装备；
//! 产物写到 `<out_dir>\[UBE] <mod名>`（out_dir 缺省为 CWD）。
//!
//! label / group_file 都由 mod 目录名派生为 "[UBE] <mod名>"，输出根由 `Options.out_dir` 决定。
//! 参考按组加载：每件任务的参数由 `resolveSpecs`（单件 config → mod tuning → 文件 default）解析，
//! `groupByRef` 按 reference 分组，每组一次 `Converter.init` + 组内多次 `convert`。
//!
//! 本文件是独立转换模型，供 `outfit2ube` CLI 与 `Outfit3baToUBE` Python 扩展直接调用；只依赖 converter / discover / common
//! 与本配方内的 `refs.zig`（资产布局）与 `config.zig`（参数解析），不依赖 Python 绑定或其他转换模型。

const std = @import("std");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const re = foundation.regex;
const sync = foundation.sync;
const converter_mod = @import("converter");
const discover = @import("discover");
const recipe_plan = @import("recipe_plan");
pub const refs = @import("refs.zig");
const config = @import("config.zig");

// ------------------------------------------------------------------ 对外参数类型

/// 对外暴露的 reference 参数值（字符串）。`release` 为基线，其余为 Uni 变体精确目录名。
pub const Reference = refs.Reference;
pub const release = refs.release;
pub const RefSpec = config.RefSpec;
pub const PerOutfit = config.PerOutfit;
pub const ModuleConfig = config.ModuleConfig;
pub const Resolved = config.Resolved;

// ------------------------------------------------------------------ 命名（调用者定义）

/// 把 outfit / 目录名改为 "[UBE] <原名>"，同时剥掉首尾空白与尾部的 " (3BA)" 后缀。
/// 返回新分配字符串，调用方负责 free。
fn renameUbe(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    const stripped = std.mem.trimEnd(u8, re.stripSuffix(" \\(3BA\\)$", .sensitive, trimmed), " \t\r\n");
    return std.fmt.allocPrint(allocator, "[UBE] {s}", .{stripped});
}

/// 剥 "!UBE\" 前缀（关联 key 与 base 路径）；不匹配时原样返回借用切片。
/// 签名适配 discover 的 PathFn，allocator 仅为接口一致。
pub fn stripUbe(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    _ = allocator;
    return re.stripPrefix("^!ube\\\\", .ignore_case, path);
}

/// OSP 命名：先取默认身份，再改 outfit 名 / 目录名 / base 路径。
fn myOsp(allocator: std.mem.Allocator, r: *const discover.OspRef) !recipe_plan.naming.OutputIdentity {
    var id = try recipe_plan.naming.defaultOsp(allocator, r);
    id.outfit_name = try renameUbe(allocator, id.outfit_name);
    id.data_folder = try renameUbe(allocator, id.data_folder);
    id.base = try stripUbe(allocator, id.base);
    return id;
}

/// ESP 命名：先取默认身份，再改 outfit 名（目录名 = outfit 名）与 base 路径。
fn myEsp(allocator: std.mem.Allocator, r: *const discover.EspRef) !recipe_plan.naming.OutputIdentity {
    var id = try recipe_plan.naming.defaultEsp(allocator, r);
    id.outfit_name = try renameUbe(allocator, id.outfit_name);
    id.data_folder = id.outfit_name;
    id.base = try stripUbe(allocator, id.base);
    return id;
}

// ------------------------------------------------------------------ 核心

/// 一组按 reference 分组的转换任务：组内一次 Converter.init + 多次 convert。
/// 参考是批级资源：`Converter.init` 在 arena 上加载参考链，与 convert 生命周期绑定，
/// 同一 reference 只加载一次（一组一次 init），换组时 deinit 后再 init。
const RefGroup = config.RefGroup;
const resolveSpecs = config.resolveSpecs;
const groupByRef = config.groupByRef;

/// 一次转换的结果统计（供调用方/绑定返回）。
pub const Stats = struct { converted: u64 = 0, skipped: u64 = 0 };

/// 模型入口参数（Python/CLI 共用）。
pub const Options = struct {
    /// 参考兜底：未在任何层级指定 ref 时用 release 基线。
    fallback: Reference = refs.release,
    per_outfit: []const PerOutfit = &.{},
    ref_root: []const u8 = "ref",
    /// 产物根目录：产物写到 `<out_dir>\[UBE] <mod名>`；"." 表示 CWD。
    out_dir: []const u8 = ".",
    /// 文件/全局级配置（工作区 `[defaults]`；Python 通常留空）。
    default: RefSpec = .{},
    /// mod 级配置（对应 config 的 `ref`/`gap`）。
    tuning: RefSpec = .{},
};

/// 跨 Mod 批处理共享的 `Converter` 池（按 reference 复用已加载参考链与 1 GB `DeformedBodyCache`）。
/// 单个 `Converter` 必须地址稳定，因此每个条目独立堆分配。
pub const Session = struct {
    const Cached = struct {
        key: []u8,
        paths: refs.Paths,
        converter: converter_mod.Converter,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    ref_root: []const u8,
    multi_mod: bool,
    entries: std.StringHashMap(*Cached),

    pub fn init(allocator: std.mem.Allocator, io: std.Io, ref_root: []const u8, multi_mod: bool) Session {
        return .{
            .allocator = allocator,
            .io = io,
            .ref_root = ref_root,
            .multi_mod = multi_mod,
            .entries = std.StringHashMap(*Cached).init(allocator),
        };
    }

    pub fn deinit(self: *Session) void {
        var it = self.entries.valueIterator();
        while (it.next()) |ptr| {
            const c = ptr.*;
            c.converter.deinit();
            c.paths.deinit();
            self.allocator.free(c.key);
            self.allocator.destroy(c);
        }
        self.entries.deinit();
    }

    pub fn getOrInit(self: *Session, reference: Reference) !*converter_mod.Converter {
        if (self.entries.get(reference)) |cached| return &cached.converter;

        const key = try self.allocator.dupe(u8, reference);
        errdefer self.allocator.free(key);

        const cached = try self.allocator.create(Cached);
        errdefer self.allocator.destroy(cached);

        cached.key = key;
        cached.paths = refs.Paths.init(self.allocator, self.io, reference, self.ref_root) catch |err| {
            if (err == error.InvalidReference) refs.logInvalidReferenceHint(self.allocator, self.io, self.ref_root, reference);
            return err;
        };
        errdefer cached.paths.deinit();

        try cached.converter.init(self.allocator, self.io, refs.buildRoute(reference, &cached.paths));
        errdefer cached.converter.deinit();

        try self.entries.put(key, cached);
        return &cached.converter;
    }
};

/// 以指定 reference 跑一组任务：支持复用 `Session` 中的 `Converter` 或按组临时构造，返回组统计。
fn runWithReference(
    allocator: std.mem.Allocator,
    io: std.Io,
    reference: Reference,
    task_indices: []const usize,
    tasks: []const recipe_plan.WorkItem,
    specs: []const Resolved,
    bs_root: []const u8,
    label: []const u8,
    ref_root: []const u8,
    session: ?*Session,
) !Stats {
    var local_paths: ?refs.Paths = null;
    defer if (local_paths) |*p| p.deinit();
    var local_conv: converter_mod.Converter = undefined;
    var has_local = false;
    defer if (has_local) local_conv.deinit();

    const converter: *converter_mod.Converter = if (session) |s|
        try s.getOrInit(reference)
    else blk: {
        local_paths = refs.Paths.init(allocator, io, reference, ref_root) catch |err| {
            if (err == error.InvalidReference) refs.logInvalidReferenceHint(allocator, io, ref_root, reference);
            return err;
        };
        try local_conv.init(allocator, io, refs.buildRoute(reference, &local_paths.?));
        has_local = true;
        break :blk &local_conv;
    };

    // 自适应两级并发：多件装组并发跑装备，剩余核心分配给单件内的滑块并发，避免嵌套超卖。
    const cpus = sync.cpuCount();
    const outfit_workers = @min(task_indices.len, cpus);
    const slider_workers = @max(@as(usize, 1), cpus / @max(@as(usize, 1), outfit_workers));
    const use_cache = (if (session) |s| s.multi_mod else false) or task_indices.len > 1;

    var converted = std.atomic.Value(u64).init(0);
    var skipped = std.atomic.Value(u64).init(0);

    const BatchCtx = struct {
        converter: *converter_mod.Converter,
        task_indices: []const usize,
        tasks: []const recipe_plan.WorkItem,
        specs: []const Resolved,
        bs_root: []const u8,
        label: []const u8,
        slider_workers: usize,
        use_cache: bool,
        converted: *std.atomic.Value(u64),
        skipped: *std.atomic.Value(u64),
    };
    const batch_ctx = BatchCtx{
        .converter = converter,
        .task_indices = task_indices,
        .tasks = tasks,
        .specs = specs,
        .bs_root = bs_root,
        .label = label,
        .slider_workers = slider_workers,
        .use_cache = use_cache,
        .converted = &converted,
        .skipped = &skipped,
    };

    try sync.parallelFor(task_indices.len, outfit_workers, batch_ctx, struct {
        fn work(ctx: BatchCtx, slot: usize) !void {
            const index = ctx.task_indices[slot];
            const task = ctx.tasks[index];
            const resolved = ctx.specs[index];
            const request = task.toRequest(.{ .bs_root = ctx.bs_root, .group_file = ctx.label }, .{
                .source = .bodyslide_project,
                .geometry = .{
                    .min_gap = resolved.min_gap,
                    .float_threshold = resolved.float_threshold,
                    .fix_clipping = resolved.fix_clipping,
                },
            });
            ctx.converter.convertWithWorkers(request, ctx.slider_workers, ctx.use_cache) catch |err| switch (err) {
                converter_mod.Error.HeadPiece => {
                    _ = ctx.skipped.fetchAdd(1, .monotonic);
                    return;
                },
                else => |e| {
                    log.warn("convert", "skipping {s}: {s}", .{ task.src_nif, @errorName(e) });
                    _ = ctx.skipped.fetchAdd(1, .monotonic);
                    return;
                },
            };
            _ = ctx.converted.fetchAdd(1, .monotonic);
        }
    }.work);

    return .{
        .converted = converted.load(.acquire),
        .skipped = skipped.load(.acquire),
    };
}

/// 处理一组 reference：init 抛 ReferenceMismatch 且组参考不是 fallback 时，整组降级到 fallback 重跑并 warn。
fn runGroup(
    allocator: std.mem.Allocator,
    io: std.Io,
    group: RefGroup,
    tasks: []const recipe_plan.WorkItem,
    specs: []const Resolved,
    bs_root: []const u8,
    label: []const u8,
    fallback: Reference,
    ref_root: []const u8,
    session: ?*Session,
) !Stats {
    if (std.mem.eql(u8, group.reference, fallback)) {
        return runWithReference(allocator, io, group.reference, group.task_indices, tasks, specs, bs_root, label, ref_root, session);
    }
    return runWithReference(allocator, io, group.reference, group.task_indices, tasks, specs, bs_root, label, ref_root, session) catch |err| switch (err) {
        error.ReferenceMismatch => {
            const outfits = try joinOutfits(allocator, tasks, group.task_indices);
            defer allocator.free(outfits);
            log.warn("ref", "group reference={s} mismatch, falling back to {s}: {s}", .{ group.reference, fallback, outfits });
            return runWithReference(allocator, io, fallback, group.task_indices, tasks, specs, bs_root, label, ref_root, session);
        },
        else => |e| return e,
    };
}

/// 把一组任务的 outfit_name 用 ", " 连接，仅用于 warn 日志。返回新分配字符串，调用方 free。
fn joinOutfits(allocator: std.mem.Allocator, tasks: []const recipe_plan.WorkItem, indices: []const usize) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (indices, 0..) |index, i| {
        if (i > 0) try out.appendSlice(allocator, ", ");
        try out.appendSlice(allocator, tasks[index].identity.outfit_name);
    }
    return out.toOwnedSlice(allocator);
}

/// 扫描 mod_dir，按 3BA→UBE 路线转换全部装备，产物写到 `<out_dir>\[UBE] <mod名>`。
/// label 由 mod 目录名派生为 "[UBE] <mod名>"；out_dir 为产物根目录（"." = CWD）。
/// options.fallback 决定贴合/权重/参考滑块用哪套资产；per_outfit 可逐 outfit 覆盖；输出身体固定为 Release。
/// options.ref_root 是参考资产根目录（含 UBE 2.0 / UBE Conversion references / CBBE 3BA 等）。
/// options.out_dir 是产物根目录：产物写到 `<out_dir>\[UBE] <mod名>\CalienteTools\BodySlide`。
pub fn convert(allocator: std.mem.Allocator, io: std.Io, mod_dir: []const u8, options: Options) !Stats {
    return convertWithSession(allocator, io, mod_dir, options, null);
}

/// 支持跨 Mod 共享 `Session`（复用已加载的 `Converter` 与 `DeformedBodyCache`）的转换入口。
pub fn convertWithSession(allocator: std.mem.Allocator, io: std.Io, mod_dir: []const u8, options: Options, session: ?*Session) !Stats {
    // 三级配置：文件级 default → mod 级 tuning → 单件 config；options.fallback 是参考的最后兜底。
    const module_config = ModuleConfig{
        .default = options.default,
        .fallback = options.tuning,
        .per_outfit = options.per_outfit,
    };

    // label 同时用作 group 名、输出目录名、group 文件名；清洗目录段以防 mod_dir 尾部带斜杠或空格。
    const mod_seg = try fpath.sanitizeSegment(allocator, fpath.baseName(mod_dir));
    defer allocator.free(mod_seg);
    const label = try std.fmt.allocPrint(allocator, "[UBE] {s}", .{mod_seg});
    defer allocator.free(label);
    const group: []const []const u8 = &.{label};
    const bs_root = try fpath.pathJoinUnder(allocator, options.out_dir, &.{ label, "CalienteTools", "BodySlide" });
    defer allocator.free(bs_root);

    // 扫描 → 规划（OSP 优先，ESP 补缺）。
    var index = try discover.scan(allocator, io, .{ .mod_root = mod_dir, .identity = stripUbe });
    defer index.deinit();

    var sources = try discover.planSources(allocator, &index, .{
        .mode = .mixed,
        .filters = .{ .exclude_path_prefixes = &.{ "actors\\character\\female", "!UBE" } },
    });
    defer sources.deinit();
    var tasks = try recipe_plan.planWork(allocator, sources.sources, .{
        .osp = myOsp,
        .esp = myEsp,
        .output = .{ .bs_root = bs_root, .group = group },
    });
    defer tasks.deinit();
    log.info("discover", "planned {d} conversion task(s)", .{tasks.tasks.len});

    // 解析每件任务的参数 → 按参考分组 → 每组复用或构建 Converter 执行转换。
    const specs = try resolveSpecs(allocator, tasks.tasks, module_config, options.fallback);
    defer allocator.free(specs);
    const groups = try groupByRef(allocator, tasks.tasks, specs);
    defer {
        for (groups) |g| allocator.free(g.task_indices);
        allocator.free(groups);
    }

    var total = Stats{};
    for (specs) |s| {
        if (s.skip) total.skipped += 1;
    }
    for (groups) |g| {
        const stats = try runGroup(allocator, io, g, tasks.tasks, specs, bs_root, label, options.fallback, options.ref_root, session);
        total.converted += stats.converted;
        total.skipped += stats.skipped;
    }

    log.info("convert", "3BA->UBE done: {d} converted, {d} skipped, output at {s}", .{ total.converted, total.skipped, bs_root });
    return total;
}

test {
    _ = @import("refs.zig");
    _ = @import("config.zig");
}
