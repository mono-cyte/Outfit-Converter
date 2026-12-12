//! 无身形支持装备 → 3BA 转换模型：输入一个 mod 目录，扫描其 OSP/ESP 并转换全部装备。
//!
//! group / label / group_file 都由 mod 目录名动态派生为 "[3BA] <mod名>"，
//! 产物写到 `<out_dir>\[3BA] <mod名>`（out_dir 缺省为 CWD）。
//! 参考路径与 Route 在 `refs.zig`；CBBE→3BA 对应关系 OSD 的懒生成在 `correspondence.zig`。
//! 本文件只负责编排，供 `outfit23ba` CLI 与 `OutfitTo3ba` Python 扩展直接调用；只依赖 converter / discover / common。

const std = @import("std");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const sync = foundation.sync;
const converter_mod = @import("converter");
const discover = @import("discover");
const recipe_plan = @import("recipe_plan");
pub const refs = @import("refs.zig");
const correspondence = @import("correspondence.zig");

/// 模型入口参数：参考资产根目录（含 CBBE / CBBE 3BA 等）、输出根目录。
pub const Options = struct {
    ref_root: []const u8 = "ref",
    /// 产物根目录：产物写到 `<out_dir>\[3BA] <mod名>`；"." 表示 CWD。
    out_dir: []const u8 = ".",
};

// ------------------------------------------------------------------ 核心

/// 跨 Mod 批处理共享的 `→3BA` 转换器会话（只初始化一次 CBBE→3BA 参考链）。
pub const Session = struct {
    const Cached = struct {
        paths: refs.Paths,
        converter: converter_mod.Converter,
    };

    allocator: std.mem.Allocator,
    io: std.Io,
    ref_root: []const u8,
    multi_mod: bool,
    cached: ?*Cached = null,

    pub fn init(allocator: std.mem.Allocator, io: std.Io, ref_root: []const u8, multi_mod: bool) Session {
        return .{ .allocator = allocator, .io = io, .ref_root = ref_root, .multi_mod = multi_mod };
    }

    pub fn deinit(self: *Session) void {
        if (self.cached) |c| {
            c.converter.deinit();
            c.paths.deinit();
            self.allocator.destroy(c);
            self.cached = null;
        }
    }

    pub fn getOrInit(self: *Session) !*converter_mod.Converter {
        if (self.cached) |c| return &c.converter;
        const c = try self.allocator.create(Cached);
        errdefer self.allocator.destroy(c);
        c.paths = try refs.Paths.init(self.allocator, self.ref_root);
        errdefer c.paths.deinit();
        try correspondence.ensureCbbe23baOsd(self.allocator, self.io, c.paths.conv_osd, c.paths.cbbe_body_nif, c.paths.body_nif);
        try c.converter.init(self.allocator, self.io, refs.buildRoute(&c.paths));
        errdefer c.converter.deinit();
        self.cached = c;
        return &c.converter;
    }
};

/// 扫描 mod_dir，按 →3BA 路线转换全部装备，产物写到 `<out_dir>\[3BA] <mod名>`。
/// out_dir 是产物根目录（"." = CWD），label 仍由 mod 目录名派生。
pub fn convert(allocator: std.mem.Allocator, io: std.Io, mod_dir: []const u8, options: Options) !void {
    return convertWithSession(allocator, io, mod_dir, options, null);
}

pub fn convertWithSession(allocator: std.mem.Allocator, io: std.Io, mod_dir: []const u8, options: Options, session: ?*Session) !void {
    // label 同时用作 group 名、输出目录名、group 文件名；清洗目录段以防 mod_dir 尾部带斜杠或空格。
    const mod_seg = try fpath.sanitizeSegment(allocator, fpath.baseName(mod_dir));
    defer allocator.free(mod_seg);
    const label = try std.fmt.allocPrint(allocator, "[3BA] {s}", .{mod_seg});
    defer allocator.free(label);
    const group: []const []const u8 = &.{label};

    const bs_root = try fpath.pathJoinUnder(allocator, options.out_dir, &.{ label, "CalienteTools", "BodySlide" });
    defer allocator.free(bs_root);

    var local_paths: ?refs.Paths = null;
    defer if (local_paths) |*p| p.deinit();
    var local_conv: converter_mod.Converter = undefined;
    var has_local = false;
    defer if (has_local) local_conv.deinit();

    const converter: *converter_mod.Converter = if (session) |s|
        try s.getOrInit()
    else blk: {
        local_paths = try refs.Paths.init(allocator, options.ref_root);
        try correspondence.ensureCbbe23baOsd(allocator, io, local_paths.?.conv_osd, local_paths.?.cbbe_body_nif, local_paths.?.body_nif);
        try local_conv.init(allocator, io, refs.buildRoute(&local_paths.?));
        has_local = true;
        break :blk &local_conv;
    };

    // 扫描 → 规划（OSP 优先，ESP 补缺）。
    var index = try discover.scan(allocator, io, .{ .mod_root = mod_dir });
    defer index.deinit();

    var sources = try discover.planSources(allocator, &index, .{
        .mode = .mixed,
        .filters = .{ .exclude_path_prefixes = &.{"actors\\character\\female"} },
    });
    defer sources.deinit();
    var tasks = try recipe_plan.planWork(allocator, sources.sources, .{
        .osp = refs.myOsp,
        .esp = refs.myEsp,
        .output = .{ .bs_root = bs_root, .group = group },
    });
    defer tasks.deinit();
    log.info("discover", "planned {d} conversion task(s)", .{tasks.tasks.len});

    // 自适应并发转换；头部件跳过。
    const cpus = sync.cpuCount();
    const outfit_workers = @min(tasks.tasks.len, cpus);
    const slider_workers = @max(@as(usize, 1), cpus / @max(@as(usize, 1), outfit_workers));
    const use_cache = (if (session) |s| s.multi_mod else false) or tasks.tasks.len > 1;

    var converted = std.atomic.Value(usize).init(0);
    var skipped = std.atomic.Value(usize).init(0);

    const BatchCtx = struct {
        converter: *converter_mod.Converter,
        tasks: []const recipe_plan.WorkItem,
        bs_root: []const u8,
        label: []const u8,
        slider_workers: usize,
        use_cache: bool,
        converted: *std.atomic.Value(usize),
        skipped: *std.atomic.Value(usize),
    };
    const batch_ctx = BatchCtx{
        .converter = converter,
        .tasks = tasks.tasks,
        .bs_root = bs_root,
        .label = label,
        .slider_workers = slider_workers,
        .use_cache = use_cache,
        .converted = &converted,
        .skipped = &skipped,
    };

    try sync.parallelFor(tasks.tasks.len, outfit_workers, batch_ctx, struct {
        fn work(ctx: BatchCtx, slot: usize) !void {
            const task = ctx.tasks[slot];
            const request = task.toRequest(.{ .bs_root = ctx.bs_root, .group_file = ctx.label }, .{
                .source = .nif_only,
            });
            ctx.converter.convertWithWorkers(request, ctx.slider_workers, ctx.use_cache) catch |err| switch (err) {
                converter_mod.Error.HeadPiece => {
                    _ = ctx.skipped.fetchAdd(1, .monotonic);
                    return;
                },
                // 第三方 mod 里偶有本工程解析器读不了的网格（如异常 NIF）；单件失败不应中断整批转换。
                else => |e| {
                    log.warn("convert", "skipping {s}: {s}", .{ task.src_nif, @errorName(e) });
                    _ = ctx.skipped.fetchAdd(1, .monotonic);
                    return;
                },
            };
            _ = ctx.converted.fetchAdd(1, .monotonic);
        }
    }.work);

    log.info("convert", "->3BA done: {d} converted, {d} skipped, output at {s}", .{
        converted.load(.acquire),
        skipped.load(.acquire),
        bs_root,
    });
}

test {
    _ = @import("refs.zig");
    _ = @import("correspondence.zig");
}
