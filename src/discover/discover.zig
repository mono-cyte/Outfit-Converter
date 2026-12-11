//! 目标发现公共入口：扫描 mod 目录并生成有序来源记录。
//!
//! 依赖中立 OSP reader；命名、输出与转换路线由配方决定。
//! 发现层不硬编码任何 UBE 业务排除；排除项由调用者通过 Filter 与身份策略提供。

const std = @import("std");
const foundation = @import("foundation");
const fs = foundation.fs;
const path = foundation.path;

pub const mesh_index = @import("mesh_index.zig");
pub const osp_index = @import("osp_index.zig");
pub const esp_index = @import("esp_index.zig");
pub const plan = @import("plan.zig");
pub const path_transform = @import("path_transform.zig");

// 数据模型
pub const MeshIndex = mesh_index.MeshIndex;
pub const Candidate = mesh_index.Candidate;
pub const OspRef = mesh_index.OspRef;
pub const EspRef = mesh_index.EspRef;
pub const RefState = mesh_index.RefState;
pub const EspScope = esp_index.EspScope;

// 路径变换
pub const PathFn = path_transform.PathFn;
pub const identityPath = path_transform.identityPath;
pub const canonicalPath = path_transform.canonicalPath;

// 选择层
pub const Mode = plan.Mode;
pub const Filters = plan.Filters;
pub const PlanOptions = plan.PlanOptions;
pub const SourceRecord = plan.SourceRecord;
pub const SourceList = plan.SourceList;
pub const planSources = plan.planSources;

/// scan 的入参：mod 根、插件白名单、路径身份函数、扫描范围。
pub const ScanOptions = struct {
    /// mod 根目录；所有相对路径基于此解析。
    mod_root: []const u8,
    /// null = 扫描 mod 根下全部 *.esp / *.esm；否则只扫列出的插件（含扩展名）。
    plugins: ?[]const []const u8 = null,
    /// 关联 key 的身份函数：输入 canonical 完整文件路径（OSP 的 OutputPath\OutputFile、ESP 的 declared_nif）；
    /// 默认 identityPath 返回原路径。自定义函数在这里改写路径分段、前缀等，影响 key finalize 之前的形态。
    identity: PathFn = identityPath,
    /// 默认只收 ARMO 引用的 ARMA（armor）；all_armor_addons 为宽松发现，收所有 ARMA MOD3 记录。
    esp_scope: EspScope = .armor,
};

/// 扫描一个 mod 目录的散装 OSP 与插件。返回的 MeshIndex 需由调用方 deinit。
pub fn scan(allocator: std.mem.Allocator, io: std.Io, opts: ScanOptions) !MeshIndex {
    var index = MeshIndex.init(allocator);
    errdefer index.deinit();

    const bs_root = try path.pathJoin(allocator, &.{ opts.mod_root, "CalienteTools", "BodySlide" });
    defer allocator.free(bs_root);
    const slider_sets = try path.pathJoin(allocator, &.{ bs_root, "SliderSets" });
    defer allocator.free(slider_sets);
    const shape_data = try path.pathJoin(allocator, &.{ bs_root, "ShapeData" });
    defer allocator.free(shape_data);

    const arena = index.arena.allocator();
    // OSP 扫描：遍历 SliderSets 下全部 .osp，每个 SliderSet 生成一条 OspRef。
    const osp_refs = try osp_index.scanDir(arena, io, slider_sets, shape_data);
    for (osp_refs) |r| {
        // 先用 identity（默认 identityPath）改写 canonical_path，再 keyFinalize 做小写/去后缀收尾。
        const transformed = try opts.identity(arena, r.canonical_path);
        const key = try mesh_index.keyFinalize(arena, transformed);
        if (key.len == 0) continue;
        try index.addOsp(key, r);
    }

    if (opts.plugins) |plugins| {
        for (plugins) |name| try scanPlugin(allocator, io, &index, opts, name);
    } else {
        const names = try listPlugins(allocator, io, opts.mod_root);
        defer {
            for (names) |n| allocator.free(n);
            allocator.free(names);
        }
        for (names) |name| try scanPlugin(allocator, io, &index, opts, name);
    }

    return index;
}

/// 列举 mod 根下全部 *.esp / *.esm，合并后按字节序排序。
fn listPlugins(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod_root: []const u8,
) ![]const []const u8 {
    const esp = try fs.listDirFiles(allocator, io, mod_root, ".esp");
    defer allocator.free(esp);
    const esm = try fs.listDirFiles(allocator, io, mod_root, ".esm");
    defer allocator.free(esm);

    const out = allocator.alloc([]const u8, esp.len + esm.len) catch |err| {
        for (esp) |n| allocator.free(n);
        for (esm) |n| allocator.free(n);
        return err;
    };
    @memcpy(out[0..esp.len], esp);
    @memcpy(out[esp.len..], esm);

    std.sort.heap([]const u8, out, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lessThan);
    return out;
}

/// 解析单个插件并把引用写入索引。解析结果直接分配在索引 arena 中。
fn scanPlugin(
    allocator: std.mem.Allocator,
    io: std.Io,
    index: *MeshIndex,
    opts: ScanOptions,
    name: []const u8,
) !void {
    const plugin_path = try std.fmt.allocPrint(allocator, "{s}\\{s}", .{ opts.mod_root, name });
    defer allocator.free(plugin_path);

    const arena = index.arena.allocator();
    const refs = try esp_index.scanPlugin(
        arena,
        io,
        opts.mod_root,
        name,
        plugin_path,
        opts.esp_scope,
    );
    // 和 OSP 扫描同样的身份变换流程：identity → keyFinalize → addEsp。
    for (refs) |r| {
        const transformed = try opts.identity(arena, r.canonical_path);
        const key = try mesh_index.keyFinalize(arena, transformed);
        if (key.len == 0) continue;
        try index.addEsp(key, r);
    }
}
