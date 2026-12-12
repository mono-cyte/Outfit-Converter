//! 目标发现的数据模型与路径规范化。
//!
//! 本文件只依赖 std：负责把 OSP 与 ESP 的路径归一到同一关联 key、保存来源引用，
//! 来源选择在 plan.zig；输出身份与命名由 recipes 负责。
//!
//! 所有权：MeshIndex 持有一个 arena，Candidate / 引用 / 字符串全部由它分配；
//! 调用方只能通过 `MeshIndex.deinit()` 一次性释放，不得单独 free 内部切片。

const std = @import("std");
const common = @import("common");
const re = @import("foundation").regex;
const path_transform = @import("path_transform.zig");

pub const canonicalPath = path_transform.canonicalPath;

/// 单个来源引用的存在性状态。
pub const RefState = enum { present, missing };

/// 一个 OSP SliderSet（一个变体）的引用。字段均借用 MeshIndex arena。
pub const OspRef = struct {
    osp_file: []const u8,
    /// 源 OSP 的完整路径；空表示未知（仅手工构造的引用）。
    osp_path: []const u8 = "",
    set_name: []const u8,
    data_folder: []const u8,
    /// ShapeData\<DataFolder>\<SourceFile>。
    src_nif: []const u8,
    output_path: []const u8,
    output_file: []const u8,
    output_flags: common.OutputFileFlags = .{},
    state: RefState,
    /// 词法规范化后的 `OutputPath\OutputFile`，策略输入与过滤的唯一路径来源。
    canonical_path: []const u8,
};

/// 一条 ARMA 引用。字段均借用 MeshIndex arena。
pub const EspRef = struct {
    plugin: []const u8,
    form_id: u32,
    declared_nif: []const u8,
    /// 在 mod 根下解析出的实际源 NIF 路径（已含 mod_root，可直接打开）；null = 未找到 loose 文件。
    src_nif: ?[]const u8,
    /// 词法规范化后的 `declared_nif`，策略输入与过滤的唯一路径来源。
    canonical_path: []const u8,
    /// ARMA 女性体重滑块开关（优先来自 `DNAM[3] & 0x02`，缺 `DNAM` 时回落文件名 `_0`/`_1` 后缀）。
    gen_weights: bool = true,
    state: RefState,
};

/// 一个关联 key 的全部来源。
pub const Candidate = struct {
    key: []const u8,
    osp: []OspRef,
    esp: []EspRef,
};

/// 插入有序的关联索引。键为 keyFinalize 的结果，同一 key 只有一个 Candidate。
pub const MeshIndex = struct {
    arena: std.heap.ArenaAllocator,
    /// Zig 自带的插入有序 map：迭代顺序 = 插入顺序。
    /// 扫描前先对 .osp / .esp 文件名排序，因此跨机器稳定。
    map: std.StringArrayHashMapUnmanaged(Candidate),

    /// 构造空索引；arena 从 backing 分配。
    pub fn init(backing: std.mem.Allocator) MeshIndex {
        return .{
            .arena = std.heap.ArenaAllocator.init(backing),
            .map = .empty,
        };
    }

    /// 释放 arena 内的全部 Candidate、引用与字符串。调用后不得再使用本对象。
    pub fn deinit(self: *MeshIndex) void {
        self.map.deinit(self.arena.allocator());
        self.arena.deinit();
    }

    /// 追加一条 OSP 引用；key 首次出现时创建 Candidate。
    pub fn addOsp(self: *MeshIndex, key: []const u8, ref: OspRef) !void {
        const a = self.arena.allocator();
        if (self.map.getPtr(key)) |c| {
            c.osp = try appendRef(OspRef, a, c.osp, ref);
            return;
        }
        const k = try a.dupe(u8, key);
        const arr = try a.alloc(OspRef, 1);
        arr[0] = ref;
        try self.map.put(a, k, .{ .key = k, .osp = arr, .esp = &.{} });
    }

    /// 追加一条 ESP 引用；key 首次出现时创建 Candidate。
    pub fn addEsp(self: *MeshIndex, key: []const u8, ref: EspRef) !void {
        const a = self.arena.allocator();
        if (self.map.getPtr(key)) |c| {
            c.esp = try appendRef(EspRef, a, c.esp, ref);
            return;
        }
        const k = try a.dupe(u8, key);
        const arr = try a.alloc(EspRef, 1);
        arr[0] = ref;
        try self.map.put(a, k, .{ .key = k, .osp = &.{}, .esp = arr });
    }
};

/// 把 item 追加到 old 后面，新分配 old.len + 1 的切片。
/// OspRef / EspRef 追加共用这一个泛型实现。
fn appendRef(comptime T: type, a: std.mem.Allocator, old: []T, item: T) ![]T {
    const out = try a.alloc(T, old.len + 1);
    @memcpy(out[0..old.len], old);
    out[old.len] = item;
    return out;
}

// ------------------------------------------------------------------ 路径规范化

/// 关联 key 归一化：小写、去 `.nif`、去 `_0/_1` 权重后缀。
/// 词法一致性由 `PathFn` 契约（入参/返回均 canonical）保证，这里不再处理分隔符或 `meshes\`。
/// 返回新分配切片，归 `allocator` 所有。
pub fn keyFinalize(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const lower = try allocator.alloc(u8, path.len);
    errdefer allocator.free(lower);
    for (path, 0..) |c, i| lower[i] = std.ascii.toLower(c);

    const key = re.stripSuffix("(?:_[01])?\\.nif$|_[01]$", .sensitive, lower);
    const out = try allocator.dupe(u8, key);
    allocator.free(lower);
    return out;
}

// 目录列举统一走 `fs.listDirFiles`（跨项目通用子项目）。
