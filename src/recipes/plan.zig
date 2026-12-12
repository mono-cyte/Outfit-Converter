//! Recipe output identities, collision handling and conversion work items.

const std = @import("std");
const foundation = @import("foundation");
const fpath = foundation.path;
const text = foundation.text;
const converter = @import("converter");
const discover = @import("discover");
const mesh = discover.mesh_index;
pub const naming = @import("naming.zig");

pub const OutputTarget = struct { bs_root: []const u8, group: []const []const u8 };
pub const WorkOptions = struct {
    osp: naming.OspNaming = naming.defaultOsp,
    esp: naming.EspNaming = naming.defaultEsp,
    output: OutputTarget,
};
/// Source project propagation is a recipe decision: BA3 consumes only the NIF.
pub const InputSourcePolicy = enum { nif_only, bodyslide_project };
pub const RequestTarget = struct { bs_root: []const u8, group_file: []const u8 };
pub const RequestPolicy = struct {
    source: InputSourcePolicy,
    geometry: @FieldType(converter.ConvertOptions, "geometry") = .{},
};

pub const WorkItem = struct {
    /// 源 NIF 的完整路径（已含 mod 根，可直接打开）。归 WorkList.arena 所有。
    src_nif: []const u8,
    /// 输出身份（名字/目录/输出路径），逐件最终值（已去重）。
    identity: naming.OutputIdentity,
    /// 有序分组名；首个名字是 SliderGroups 文件名。
    group: []const []const u8,
    /// 源 OSP 完整路径；null = ESP 来源或没有源工程。
    source_osp: ?[]const u8 = null,
    /// 源 SliderSet 名；用于从 OSP 的多个 set 中精确选择及逐件 config 匹配。
    source_set: ?[]const u8 = null,
    /// 诊断用来源标记：osp:<file>:<set> 或 esp:<plugin>:<formid>。
    origin: []const u8,

    /// Borrow this item's metadata; keep source-project handling explicit at each recipe.
    pub fn toRequest(self: WorkItem, target: RequestTarget, policy: RequestPolicy) converter.ConvertOptions {
        return .{
            .input = .{
                .src_nif = self.src_nif,
                .source_osp = if (policy.source == .bodyslide_project) self.source_osp else null,
                .source_set = if (policy.source == .bodyslide_project) self.source_set else null,
            },
            .output = .{
                .identity = self.identity,
                .bs_root = target.bs_root,
                .group = self.group,
                .group_file = target.group_file,
            },
            .geometry = policy.geometry,
        };
    }
};

pub const WorkList = struct {
    arena: std.heap.ArenaAllocator,
    tasks: []const WorkItem,

    /// 释放任务列表与全部字符串；调用后不得再使用本对象。
    pub fn deinit(self: *WorkList) void {
        self.arena.deinit();
    }
};

/// WorkList owns copied source fields and all output strings.
/// Naming callbacks allocate output identities in WorkList.arena.
pub fn planWork(backing: std.mem.Allocator, sources: []const discover.SourceRecord, opts: WorkOptions) !WorkList {
    var result = WorkList{ .arena = std.heap.ArenaAllocator.init(backing), .tasks = &.{} };
    errdefer result.deinit();
    const a = result.arena.allocator();
    var b = Builder{ .a = a };
    for (sources) |source| {
        const id = switch (source.ref) {
            .osp => |r| try opts.osp(a, &r),
            .esp => |r| try opts.esp(a, &r),
        };
        try b.push(opts, id, source.src_nif, source.source_osp, source.source_set, source.origin);
    }
    result.tasks = try b.tasks.toOwnedSlice(a);
    return result;
}

const Builder = struct {
    a: std.mem.Allocator,
    tasks: std.ArrayList(WorkItem) = .empty,
    /// 已占用的清洗后工程文件名键（`toLowerAscii(sanitizeAsciiSegment(outfit_name))`），
    /// 统一保护 `<SliderSet name>`、`.osp`、`.nif` 与 `.osd` 不冲突，不再拆分 DataFolder 或篡改游戏内 `base`。
    outfit_used: std.StringHashMapUnmanaged(void) = .empty,

    fn push(
        self: *Builder,
        opts: WorkOptions,
        id: naming.OutputIdentity,
        src_nif: []const u8,
        source_osp: ?[]const u8,
        source_set: ?[]const u8,
        origin: []const u8,
    ) !void {
        const a = self.a;

        const trimmed_outfit = std.mem.trim(u8, id.outfit_name, " \t\r\n");
        const base_outfit = if (trimmed_outfit.len > 0) trimmed_outfit else "_";

        // 保持作者原有的 DataFolder 归组（仅做 Windows 安全段清洗），不拆目录、不重复拼接前缀。
        const folder: []const u8 = try fpath.sanitizeSegment(a, id.data_folder);

        // 工程名冲突时递增 _2 / _3（同时唯一化 .osp 与 ShapeData 内的 .nif/.osd，不改动游戏内 base）。
        var outfit_name: []const u8 = try a.dupe(u8, base_outfit);
        const first_key = try safeKeyLower(a, outfit_name);
        if (self.outfit_used.contains(first_key)) {
            var n: u32 = 2;
            while (true) : (n += 1) {
                const candidate = try std.fmt.allocPrint(a, "{s}_{d}", .{ base_outfit, n });
                const ckey = try safeKeyLower(a, candidate);
                if (!self.outfit_used.contains(ckey)) {
                    outfit_name = candidate;
                    try self.outfit_used.put(a, ckey, {});
                    break;
                }
            }
        } else {
            try self.outfit_used.put(a, first_key, {});
        }

        try self.tasks.append(a, .{
            .src_nif = try a.dupe(u8, src_nif),
            .identity = .{
                .outfit_name = outfit_name,
                .data_folder = folder,
                .base = id.base,
                .flags = id.flags,
            },
            .group = try dupeStrList(a, opts.output.group),
            .source_osp = if (source_osp) |p| try a.dupe(u8, p) else null,
            .source_set = if (source_set) |s| try a.dupe(u8, s) else null,
            .origin = try a.dupe(u8, origin),
        });
    }
};

fn dupeStrList(allocator: std.mem.Allocator, items: []const []const u8) ![]const []const u8 {
    const out = try allocator.alloc([]const u8, items.len);
    errdefer allocator.free(out);
    var filled: usize = 0;
    errdefer for (out[0..filled]) |s| allocator.free(s);
    for (items, 0..) |s, i| {
        out[i] = try allocator.dupe(u8, s);
        filled += 1;
    }
    return out;
}

/// 工程名对应的大小写不敏感安全文件键（与 `osp.safe` 规则同源）。
fn safeKeyLower(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const safe_name = try fpath.sanitizeAsciiSegment(allocator, name);
    defer allocator.free(safe_name);
    return text.toLowerAscii(allocator, safe_name);
}

test "toRequest preserves UBE and BA3 request projections and defaults" {
    const target = RequestTarget{ .bs_root = "target/BodySlide", .group_file = "Target Group" };
    const task = WorkItem{
        .src_nif = "mod/source.nif",
        .identity = .{ .outfit_name = "Outfit", .data_folder = "Data", .base = "Armor/Outfit" },
        .group = &.{ "Primary", "Secondary" },
        .source_osp = "mod/source.osp",
        .source_set = "Selected Set",
        .origin = "osp:source.osp:Selected Set",
    };
    const ba3_expected = converter.ConvertOptions{
        .input = .{ .src_nif = task.src_nif },
        .output = .{
            .identity = task.identity,
            .bs_root = target.bs_root,
            .group = task.group,
            .group_file = target.group_file,
        },
    };
    try std.testing.expectEqualDeep(ba3_expected, task.toRequest(target, .{ .source = .nif_only }));

    var ube_expected = ba3_expected;
    ube_expected.input.source_osp = task.source_osp;
    ube_expected.input.source_set = task.source_set;
    ube_expected.geometry = .{ .min_gap = 0.23, .float_threshold = 6.5 };
    try std.testing.expectEqualDeep(ube_expected, task.toRequest(target, .{
        .source = .bodyslide_project,
        .geometry = .{ .min_gap = 0.23, .float_threshold = 6.5 },
    }));

    var defaults_expected = ba3_expected;
    defaults_expected.input = ube_expected.input;
    try std.testing.expectEqualDeep(defaults_expected, task.toRequest(target, .{ .source = .bodyslide_project }));

    var no_project = task;
    no_project.source_osp = null;
    no_project.source_set = null;
    try std.testing.expectEqualDeep(ba3_expected, no_project.toRequest(target, .{ .source = .bodyslide_project }));
}

test "planWork: shared DataFolder variants stay in one folder and preserve base" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    for ([_][]const u8{ "Blades armor", "Blades armor (Gold)" }, [_][]const u8{ "Blades armor", "Blades armor" }) |set, folder| {
        try index.addOsp(set, .{
            .osp_file = "Blades.osp",
            .set_name = set,
            .data_folder = folder,
            .src_nif = "source.nif",
            .output_path = "meshes/Armor",
            .output_file = "bladesarmorf",
            .canonical_path = "Armor\\bladesarmorf",
            .state = .present,
        });
    }
    var sources = try discover.planSources(std.testing.allocator, &index, .{ .mode = .osp_only });
    defer sources.deinit();
    var list = try planWork(std.testing.allocator, sources.sources, .{
        .output = .{ .bs_root = "out", .group = &.{} },
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 2), list.tasks.len);
    try std.testing.expectEqualStrings("Blades armor", list.tasks[0].identity.outfit_name);
    try std.testing.expectEqualStrings("Blades armor", list.tasks[0].identity.data_folder);
    try std.testing.expectEqualStrings("Blades armor (Gold)", list.tasks[1].identity.outfit_name);
    try std.testing.expectEqualStrings("Blades armor", list.tasks[1].identity.data_folder);
    for (list.tasks) |task| try std.testing.expectEqualStrings("Armor\\bladesarmorf", task.identity.base);
}

test "planWork: strips trailing spaces/dots from DataFolder and outfit_name while preserving verbatim source_set" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    for ([_][]const u8{ "DH 3BA Necromancer Robe", "DH 3BA Necromancer Hood " }) |set| {
        try index.addOsp(set, .{
            .osp_file = "DH 3BA Necromancer Robe.osp",
            .set_name = set,
            .data_folder = "DH 3BA Necromancer Robe ",
            .src_nif = "source.nif",
            .output_path = "meshes/Armor",
            .output_file = "Armor.nif",
            .canonical_path = "Armor\\Armor.nif",
            .state = .present,
        });
    }
    var sources = try discover.planSources(std.testing.allocator, &index, .{ .mode = .osp_only });
    defer sources.deinit();
    var list = try planWork(std.testing.allocator, sources.sources, .{
        .output = .{ .bs_root = "out", .group = &.{} },
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 2), list.tasks.len);
    try std.testing.expectEqualStrings("DH 3BA Necromancer Robe", list.tasks[0].identity.data_folder);
    try std.testing.expectEqualStrings("DH 3BA Necromancer Hood", list.tasks[1].identity.outfit_name);
    try std.testing.expectEqualStrings("DH 3BA Necromancer Robe", list.tasks[1].identity.data_folder);
    // 源 SliderSet 名保留原样，保证源 OSP zap / override 查找不失配
    try std.testing.expectEqualStrings("DH 3BA Necromancer Hood ", list.tasks[1].source_set.?);
}

test "planWork: duplicate outfit names (including sanitized collisions) get _2 and _3 without mutating base" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    for ([_][]const u8{ "Same:Outfit", "same*outfit", "Same_Outfit", "Other" }) |set| {
        try index.addOsp("same-key", .{
            .osp_file = "duplicates.osp",
            .set_name = set,
            .data_folder = "Shared",
            .src_nif = "source.nif",
            .output_path = "meshes/Armor",
            .output_file = "Armor.nif",
            .canonical_path = "Armor\\Armor.nif",
            .state = .present,
        });
    }
    var sources = try discover.planSources(std.testing.allocator, &index, .{ .mode = .osp_only });
    defer sources.deinit();
    var list = try planWork(std.testing.allocator, sources.sources, .{
        .output = .{ .bs_root = "out", .group = &.{} },
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 4), list.tasks.len);
    const outfits = [_][]const u8{ "Same:Outfit", "same*outfit_2", "Same_Outfit_3", "Other" };
    for (list.tasks, outfits) |task, outfit| {
        try std.testing.expectEqualStrings(outfit, task.identity.outfit_name);
        try std.testing.expectEqualStrings("Shared", task.identity.data_folder);
        try std.testing.expectEqualStrings("Armor\\Armor.nif", task.identity.base);
    }
}

test "planWork owns source metadata and output group after sources destruction" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    const a = index.arena.allocator();
    try index.addOsp("key", .{ .osp_file = "a.osp", .osp_path = try a.dupe(u8, "mod/a.osp"), .set_name = try a.dupe(u8, "Set"), .data_folder = "Data", .src_nif = try a.dupe(u8, "B.nif"), .output_path = "", .output_file = "B.nif", .canonical_path = "B.nif", .state = .present });
    try index.addEsp("key", .{ .plugin = "a", .form_id = 1, .declared_nif = "B.nif", .src_nif = "B.nif", .canonical_path = "B.nif", .state = .present });
    var sources = try discover.planSources(std.testing.allocator, &index, .{});
    var alive = true;
    defer if (alive) sources.deinit();
    const group = try sources.arena.allocator().dupe(u8, "Group");
    var list = try planWork(std.testing.allocator, sources.sources, .{ .output = .{ .bs_root = "out", .group = &.{group} } });
    defer list.deinit();
    sources.deinit();
    alive = false;
    const task = list.tasks[0];
    try std.testing.expectEqualStrings("B.nif", task.src_nif);
    try std.testing.expectEqualStrings("mod/a.osp", task.source_osp.?);
    try std.testing.expectEqualStrings("Set", task.source_set.?);
    try std.testing.expectEqualStrings("osp:a.osp:Set", task.origin);
    try std.testing.expectEqualStrings("Set", task.identity.outfit_name);
    try std.testing.expectEqualStrings("Data", task.identity.data_folder);
    try std.testing.expectEqualStrings("B.nif", task.identity.base);
    try std.testing.expectEqualStrings("Group", task.group[0]);
}

test "planWork preserves OutputFileFlags across OSP and ESP items" {
    var index = mesh.MeshIndex.init(std.testing.allocator);
    defer index.deinit();
    try index.addOsp("hairpin", .{
        .osp_file = "acc.osp",
        .set_name = "Hairpin",
        .data_folder = "Acc",
        .src_nif = "hairpin.nif",
        .output_path = "meshes\\Armor\\Acc",
        .output_file = "hairpin",
        .output_flags = .{ .gen_weights = false, .prevent_morph_file = true, .keep_zapped_shapes = true },
        .canonical_path = "Armor\\Acc\\hairpin",
        .state = .present,
    });
    try index.addEsp("esp-ribbon", .{
        .plugin = "Acc.esp",
        .form_id = 1,
        .declared_nif = "meshes\\Armor\\Acc\\ribbon.nif",
        .src_nif = "mod\\meshes\\Armor\\Acc\\ribbon.nif",
        .canonical_path = "Armor\\Acc\\ribbon.nif",
        .gen_weights = false,
        .state = .present,
    });
    var sources = try discover.planSources(std.testing.allocator, &index, .{});
    defer sources.deinit();
    var list = try planWork(std.testing.allocator, sources.sources, .{
        .output = .{ .bs_root = "out", .group = &.{} },
    });
    defer list.deinit();

    try std.testing.expectEqual(@as(usize, 2), list.tasks.len);
    try std.testing.expect(!list.tasks[0].identity.flags.gen_weights);
    try std.testing.expect(list.tasks[0].identity.flags.prevent_morph_file);
    try std.testing.expect(list.tasks[0].identity.flags.keep_zapped_shapes);
    try std.testing.expect(!list.tasks[1].identity.flags.gen_weights);
    try std.testing.expect(!list.tasks[1].identity.flags.prevent_morph_file);
    try std.testing.expect(!list.tasks[1].identity.flags.keep_zapped_shapes);
}

test {
    _ = naming;
}
