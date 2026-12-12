//! Ordered source selection, independent of output naming and conversion routes.
const std = @import("std");
const foundation = @import("foundation");
const fpath = foundation.path;
const re = foundation.regex;
const mesh = @import("mesh_index.zig");
pub const Mode = enum { osp_only, esp_only, mixed };
pub const Filters = struct {
    exclude_path_prefixes: []const []const u8 = &.{},
};
pub const PlanOptions = struct {
    mode: Mode = .mixed,
    filters: Filters = .{},
};
/// All reference fields, paths and origin are owned by SourceList.arena.
pub const SourceRecord = struct {
    /// Association identity after ScanOptions.identity and keyFinalize.
    key: []const u8,
    ref: union(enum) { osp: mesh.OspRef, esp: mesh.EspRef },
    src_nif: []const u8,
    source_osp: ?[]const u8 = null,
    source_set: ?[]const u8 = null,
    origin: []const u8,
};
pub const SourceList = struct {
    arena: std.heap.ArenaAllocator,
    sources: []const SourceRecord,
    pub fn deinit(self: *SourceList) void {
        self.arena.deinit();
    }
};
/// Select all eligible OSP variants first, then one ESP fallback per uncovered key.
/// The result is independent of the index lifetime.
pub fn planSources(backing: std.mem.Allocator, index: *const mesh.MeshIndex, opts: PlanOptions) !SourceList {
    var result = SourceList{ .arena = std.heap.ArenaAllocator.init(backing), .sources = &.{} };
    errdefer result.deinit();
    const a = result.arena.allocator();
    const prefixes = try a.alloc([]const u8, opts.filters.exclude_path_prefixes.len);
    for (opts.filters.exclude_path_prefixes, 0..) |p, i| prefixes[i] = try normalizePrefix(a, p);
    var sources: std.ArrayList(SourceRecord) = .empty;
    var covered: std.StringHashMapUnmanaged(void) = .empty;
    if (opts.mode != .esp_only) {
        for (index.map.keys(), index.map.values()) |key, cand| {
            var produced = false;
            for (cand.osp) |r| {
                if (!ospEligible(&r, prefixes)) continue;
                const ref = try cloneOsp(a, r);
                try sources.append(a, .{
                    .key = try a.dupe(u8, key),
                    .ref = .{ .osp = ref },
                    .src_nif = ref.src_nif,
                    .source_osp = if (ref.osp_path.len > 0) ref.osp_path else null,
                    .source_set = ref.set_name,
                    .origin = try std.fmt.allocPrint(a, "osp:{s}:{s}", .{ ref.osp_file, ref.set_name }),
                });
                produced = true;
            }
            if (produced) try covered.put(a, key, {});
        }
    }
    if (opts.mode != .osp_only) {
        for (index.map.keys(), index.map.values()) |key, cand| {
            if (covered.contains(key)) continue;
            const selected = selectEsp(cand, prefixes) orelse continue;
            const ref = try cloneEsp(a, selected);
            try sources.append(a, .{
                .key = try a.dupe(u8, key),
                .ref = .{ .esp = ref },
                .src_nif = ref.src_nif.?,
                .origin = try std.fmt.allocPrint(a, "esp:{s}:{x}", .{ ref.plugin, ref.form_id }),
            });
        }
    }
    result.sources = try sources.toOwnedSlice(a);
    return result;
}
fn cloneOsp(a: std.mem.Allocator, r: mesh.OspRef) !mesh.OspRef {
    return .{
        .osp_file = try a.dupe(u8, r.osp_file),
        .osp_path = try a.dupe(u8, r.osp_path),
        .set_name = try a.dupe(u8, r.set_name),
        .data_folder = try a.dupe(u8, r.data_folder),
        .src_nif = try a.dupe(u8, r.src_nif),
        .output_path = try a.dupe(u8, r.output_path),
        .output_file = try a.dupe(u8, r.output_file),
        .output_flags = r.output_flags,
        .canonical_path = try a.dupe(u8, r.canonical_path),
        .state = r.state,
    };
}
fn cloneEsp(a: std.mem.Allocator, r: mesh.EspRef) !mesh.EspRef {
    return .{
        .plugin = try a.dupe(u8, r.plugin),
        .form_id = r.form_id,
        .declared_nif = try a.dupe(u8, r.declared_nif),
        .src_nif = if (r.src_nif) |s| try a.dupe(u8, s) else null,
        .canonical_path = try a.dupe(u8, r.canonical_path),
        .gen_weights = r.gen_weights,
        .state = r.state,
    };
}
/// 判断一个 OSP 引用是否可进入任务：state=present 且 canonical_path 不被前缀排除。
fn ospEligible(r: *const mesh.OspRef, prefixes: []const []const u8) bool {
    if (r.state != .present) return false;
    return !pathFiltered(r.canonical_path, prefixes);
}

/// 判断一个 ESP 引用是否可进入任务：state=present、能定位到 loose 文件，且路径不被前缀排除。
fn espEligible(r: *const mesh.EspRef, prefixes: []const []const u8) bool {
    if (r.state != .present or r.src_nif == null) return false;
    return !pathFiltered(r.canonical_path, prefixes);
}

/// canonical_path 与配置前缀的完整路径比较：相等或下一字符为 `\` 才算命中，
/// 避免 `!UBE` 误伤 `!UBEBackup`；大小写不敏感。
fn pathFiltered(path: []const u8, prefixes: []const []const u8) bool {
    for (prefixes) |p| {
        if (p.len == 0) continue;
        if (path.len == p.len) {
            if (std.ascii.eqlIgnoreCase(path, p)) return true;
        } else if (path.len > p.len and
            std.ascii.eqlIgnoreCase(path[0..p.len], p) and
            path[p.len] == '\\')
        {
            return true;
        }
    }
    return false;
}

/// 从 Candidate.esp 里挑一条最优引用：先过 espEligible，再按 weightRank 取最低。
/// 无合格引用返回 null（runEsp 会跳过该 key）。
fn selectEsp(cand: mesh.Candidate, prefixes: []const []const u8) ?mesh.EspRef {
    var best: ?mesh.EspRef = null;
    // rank 范围 0-2，255 作为哨兵保证首次命中一定胜出。
    var best_rank: u8 = 255;
    for (cand.esp) |r| {
        if (!espEligible(&r, prefixes)) continue;
        const rank = weightRank(r.declared_nif);
        // 低 rank 优先：_1 胜出无后缀胜出 _0。
        if (rank < best_rank) {
            best = r;
            best_rank = rank;
        }
    }
    return best;
}

/// `_1` 优先、无后缀次之、`_0` 最后。
fn weightRank(path: []const u8) u8 {
    const name = fpath.baseName(path);
    if (re.isMatchIgnoreCase("_1(?:\\.nif)?$", name) catch false) return 0;
    if (re.isMatchIgnoreCase("_0(?:\\.nif)?$", name) catch false) return 2;
    return 1;
}

// ------------------------------------------------------------------ 小工具

/// 配置里的排除前缀先做 canonicalPath 再小写，使其与 `canonical_path` 同形：
/// 配置 `meshes\!UBE`、`!UBE\` 或 `/!UBE/` 都能命中已剥 `meshes\` 的引用。
fn normalizePrefix(allocator: std.mem.Allocator, p: []const u8) ![]u8 {
    const out = try mesh.canonicalPath(allocator, p);
    for (out) |*c| c.* = std.ascii.toLower(c.*);
    return out;
}

test "plan 路径契约: 权重优先级、段边界与前缀规范化" {
    try std.testing.expectEqual(@as(u8, 0), weightRank("meshes\\armor\\A_1.NIF"));
    try std.testing.expectEqual(@as(u8, 1), weightRank("meshes/armor/A.nif"));
    try std.testing.expectEqual(@as(u8, 2), weightRank("A_0.nif"));
    try std.testing.expectEqual(@as(u8, 1), weightRank("A_2.nif"));

    try std.testing.expect(pathFiltered("!UBE", &.{"!ube"}));
    try std.testing.expect(pathFiltered("!UBE\\Armor\\A.nif", &.{"!ube"}));
    try std.testing.expect(!pathFiltered("!UBEBackup\\A.nif", &.{"!ube"}));
    const prefix = try normalizePrefix(std.testing.allocator, "/meshes/!UBE/");
    defer std.testing.allocator.free(prefix);
    try std.testing.expectEqualStrings("!ube", prefix);
}

test "planSources: mixed 下 OSP 优先、ESP 补缺且 _1 权重胜出" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    try index.addOsp("shared", .{
        .osp_file = "shared.osp",
        .osp_path = "mod\\shared.osp",
        .set_name = "Shared OSP",
        .data_folder = "SharedData",
        .src_nif = "mod\\ShapeData\\Shared\\Shared_0.nif",
        .output_path = "meshes\\Armor",
        .output_file = "Shared_0.nif",
        .state = .present,
        .canonical_path = "armor\\shared_0.nif",
    });
    try index.addOsp("filtered", .{
        .osp_file = "filtered.osp",
        .set_name = "Filtered",
        .data_folder = "FilteredData",
        .src_nif = "filtered.nif",
        .output_path = "meshes\\!UBE",
        .output_file = "Filtered_0.nif",
        .state = .present,
        .canonical_path = "!UBE\\filtered_0.nif",
    });
    try index.addEsp("shared", .{
        .plugin = "Test.esp",
        .form_id = 1,
        .declared_nif = "meshes\\Armor\\Shared_0.nif",
        .src_nif = "mod\\meshes\\Armor\\Shared_0.nif",
        .canonical_path = "armor\\shared_0.nif",
        .state = .present,
    });
    try index.addEsp("solo", .{
        .plugin = "Test.esp",
        .form_id = 2,
        .declared_nif = "meshes\\Armor\\Solo_0.nif",
        .src_nif = "mod\\meshes\\Armor\\Solo_0.nif",
        .canonical_path = "armor\\solo_0.nif",
        .state = .present,
    });
    try index.addEsp("solo", .{
        .plugin = "Test.esp",
        .form_id = 3,
        .declared_nif = "meshes\\Armor\\Solo_1.nif",
        .src_nif = "mod\\meshes\\Armor\\Solo_1.nif",
        .canonical_path = "armor\\solo_1.nif",
        .state = .present,
    });

    var list = try planSources(std.testing.allocator, &index, .{
        .mode = .mixed,
        .filters = .{ .exclude_path_prefixes = &.{"meshes/!UBE/"} },
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 2), list.sources.len);
    const shared = list.sources[0];
    try std.testing.expectEqualStrings("Shared OSP", shared.source_set.?);
    try std.testing.expectEqualStrings("mod\\shared.osp", shared.source_osp.?);

    const solo = list.sources[1];
    try std.testing.expectEqualStrings("mod\\meshes\\Armor\\Solo_1.nif", solo.src_nif);
    try std.testing.expect(solo.source_osp == null);
    try std.testing.expect(solo.source_set == null);
    try std.testing.expectEqualStrings("esp:Test.esp:3", solo.origin);
}

test "planSources: multiple eligible OSP sets keep reference order and cover ESP" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    for ([_][]const u8{ "Z First", "A Second", "M Third" }) |set| {
        try index.addOsp("shared", .{
            .osp_file = "variants.osp",
            .osp_path = "mod\\variants.osp",
            .set_name = set,
            .data_folder = set,
            .src_nif = set,
            .output_path = "Armor",
            .output_file = "Armor.nif",
            .canonical_path = "Armor\\Armor.nif",
            .state = .present,
        });
    }
    try index.addEsp("shared", .{
        .plugin = "Fallback.esp",
        .form_id = 1,
        .declared_nif = "Armor\\Armor.nif",
        .src_nif = "esp-source.nif",
        .canonical_path = "Armor\\Armor.nif",
        .state = .present,
    });
    var list = try planSources(std.testing.allocator, &index, .{
        .mode = .mixed,
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 3), list.sources.len);
    for (list.sources, [_][]const u8{ "Z First", "A Second", "M Third" }) |task, set| {
        try std.testing.expectEqualStrings(set, task.source_set.?);
        try std.testing.expectEqualStrings(set, task.src_nif);
        try std.testing.expectEqualStrings("mod\\variants.osp", task.source_osp.?);
    }
}

test "planSources: filtered and missing OSP references leave ESP fallback eligible" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    for ([_][]const u8{ "filtered", "missing" }, [_]mesh.RefState{ .present, .missing }) |key, state| {
        try index.addOsp(key, .{
            .osp_file = "ineligible.osp",
            .set_name = "Ineligible OSP",
            .data_folder = "Ineligible",
            .src_nif = "osp-source.nif",
            .output_path = if (state == .present) "Excluded" else "Armor",
            .output_file = "Armor.nif",
            .canonical_path = if (state == .present) "Excluded\\Armor.nif" else "Armor\\Armor.nif",
            .state = state,
        });
        try index.addEsp(key, .{
            .plugin = "Fallback.esp",
            .form_id = 0x42,
            .declared_nif = "Armor\\Fallback_1.nif",
            .src_nif = key,
            .canonical_path = "Armor\\Fallback_1.nif",
            .state = .present,
        });
    }
    var list = try planSources(std.testing.allocator, &index, .{
        .mode = .mixed,
        .filters = .{ .exclude_path_prefixes = &.{"meshes/Excluded/"} },
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 2), list.sources.len);
    for ([_][]const u8{ "filtered", "missing" }) |source| {
        const task = blk: {
            var found: ?SourceRecord = null;
            for (list.sources) |candidate| {
                if (std.mem.eql(u8, candidate.src_nif, source)) {
                    found = candidate;
                    break;
                }
            }
            break :blk found orelse return error.TestUnexpectedResult;
        };
        try std.testing.expectEqualStrings(source, task.src_nif);
        try std.testing.expectEqualStrings("esp:Fallback.esp:42", task.origin);
        try std.testing.expect(task.source_osp == null);
        try std.testing.expect(task.source_set == null);
    }
}
test "planSources owns references after index destruction and preserves ESP first tie" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    var alive = true;
    defer if (alive) index.deinit();
    const a = index.arena.allocator();
    for ([_][]const u8{ "first", "second" }) |name| {
        try index.addEsp("key", .{
            .plugin = try a.dupe(u8, name),
            .form_id = 7,
            .declared_nif = try a.dupe(u8, "A_1.nif"),
            .src_nif = try a.dupe(u8, name),
            .canonical_path = try a.dupe(u8, "A_1.nif"),
            .state = .present,
        });
    }
    var list = try planSources(std.testing.allocator, &index, .{ .mode = .esp_only });
    defer list.deinit();
    index.deinit();
    alive = false;
    const source = list.sources[0];
    try std.testing.expectEqualStrings("key", source.key);
    try std.testing.expectEqualStrings("first", source.src_nif);
    try std.testing.expectEqualStrings("first", source.ref.esp.plugin);
    try std.testing.expectEqualStrings("A_1.nif", source.ref.esp.declared_nif);
    try std.testing.expectEqualStrings("A_1.nif", source.ref.esp.canonical_path);
    try std.testing.expectEqualStrings("esp:first:7", source.origin);
}
test "planSources orders OSP before ESP fallback" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    try index.addEsp("esp-first", .{ .plugin = "a", .form_id = 1, .declared_nif = "A.nif", .src_nif = "A.nif", .canonical_path = "A.nif", .gen_weights = false, .state = .present });
    try index.addOsp("osp-second", .{
        .osp_file = "a.osp",
        .set_name = "Set",
        .data_folder = "Data",
        .src_nif = "B.nif",
        .output_path = "",
        .output_file = "B.nif",
        .output_flags = .{ .gen_weights = false, .prevent_morph_file = true, .keep_zapped_shapes = true },
        .canonical_path = "B.nif",
        .state = .present,
    });
    try index.addEsp("osp-second", .{ .plugin = "a", .form_id = 2, .declared_nif = "B.nif", .src_nif = "B.nif", .canonical_path = "B.nif", .gen_weights = true, .state = .present });
    var list = try planSources(std.testing.allocator, &index, .{});
    defer list.deinit();
    try std.testing.expectEqualStrings("osp-second", list.sources[0].key);
    try std.testing.expectEqualStrings("esp-first", list.sources[1].key);
    try std.testing.expect(!list.sources[0].ref.osp.output_flags.gen_weights);
    try std.testing.expect(list.sources[0].ref.osp.output_flags.prevent_morph_file);
    try std.testing.expect(list.sources[0].ref.osp.output_flags.keep_zapped_shapes);
    try std.testing.expect(!list.sources[1].ref.esp.gen_weights);
}
