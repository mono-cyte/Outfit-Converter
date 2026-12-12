//! 纯命名：把来源引用变成输出身份（common.OutputIdentity）。
//!
//! 本文件不感知 SourcePlan、不做业务排除、不访问文件系统；
//! 输出 base 始终相对 meshes，不含 `meshes\` 与路线输出根。
//! 只提供默认实现（defaultOsp / defaultEsp）；调用者要自定义命名，写一个
//! `fn(ref) OutputIdentity`（内部先取默认再改字段，如 renameProject / renameObject）。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const re = foundation.regex;
const mesh = @import("discover").mesh_index;

pub const OutputIdentity = common.OutputIdentity;

/// OSP 命名函数：`f(allocator, OspRef) -> OutputIdentity`。
pub const OspNaming = *const fn (allocator: std.mem.Allocator, r: *const mesh.OspRef) anyerror!OutputIdentity;
/// ESP 命名函数：`f(allocator, EspRef) -> OutputIdentity`。
pub const EspNaming = *const fn (allocator: std.mem.Allocator, r: *const mesh.EspRef) anyerror!OutputIdentity;

// ------------------------------------------------------------------ 默认

/// 默认 OSP 命名：outfit = set_name；data_folder = DataFolder；
/// base = canonical OutputPath + "\" + OutputFile；原样保留源 OSP 的 `<OutputFile>` 属性。
pub fn defaultOsp(allocator: std.mem.Allocator, r: *const mesh.OspRef) !OutputIdentity {
    const outfit = try allocator.dupe(u8, r.set_name);
    const folder = try allocator.dupe(u8, r.data_folder);

    const canonical = try mesh.canonicalPath(allocator, r.output_path);
    const file = try allocator.dupe(u8, r.output_file);
    const base = if (canonical.len == 0)
        file
    else
        try std.fmt.allocPrint(allocator, "{s}\\{s}", .{ canonical, file });

    return .{
        .outfit_name = outfit,
        .data_folder = folder,
        .base = base,
        .flags = r.output_flags,
    };
}

/// 默认 ESP 命名：outfit = dir_and_stem 派生名；data_folder = outfit；
/// 双体重时剥去 `.nif` 及尾部 `_0`/`_1`（BodySlide 自动追加 `_0.nif`/`_1.nif`）；
/// 单体重时仅剥 `.nif`（保留可能作为编号的 `_1`）并写出 `GenWeights="false"`。
pub fn defaultEsp(allocator: std.mem.Allocator, r: *const mesh.EspRef) !OutputIdentity {
    const suffix_pat = if (r.gen_weights) "(?:_[01])?\\.nif$" else "\\.nif$";
    const stem = re.stripSuffix(suffix_pat, .ignore_case, r.canonical_path);

    const base = try allocator.dupe(u8, stem);
    const outfit = try joinDashes(allocator, stem);
    return .{
        .outfit_name = outfit,
        .data_folder = outfit,
        .base = base,
        .flags = .{ .gen_weights = r.gen_weights },
    };
}

/// 把路径分隔符（`\` 或 `/`）替换为 " - "，用于 dir_and_stem 形式的 outfit 名。
/// 例如 `meshes\outfits\foo.nif` → `meshes - outfits - foo.nif`。
fn joinDashes(allocator: std.mem.Allocator, path: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    for (path) |c| {
        if (c == '\\' or c == '/') {
            try out.appendSlice(allocator, " - ");
        } else {
            try out.append(allocator, c);
        }
    }
    return out.toOwnedSlice(allocator);
}

test "defaultOsp preserves OutputFileFlags verbatim" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const ref = mesh.OspRef{
        .osp_file = "acc.osp",
        .set_name = "Hairpin",
        .data_folder = "Hairpin",
        .src_nif = "hairpin.nif",
        .output_path = "meshes\\Armor\\Acc",
        .output_file = "hairpin_1",
        .output_flags = .{ .gen_weights = false, .prevent_morph_file = true, .keep_zapped_shapes = true },
        .state = .present,
        .canonical_path = "Armor\\Acc\\hairpin_1",
    };
    const id = try defaultOsp(a, &ref);
    try std.testing.expectEqualStrings("Armor\\Acc\\hairpin_1", id.base);
    try std.testing.expectEqual(ref.output_flags, id.flags);
}

test "defaultEsp strips _0/_1 only when gen_weights is true" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    const dual = mesh.EspRef{
        .plugin = "Mod.esp",
        .form_id = 1,
        .declared_nif = "meshes\\Armor\\Dress\\dress_1.nif",
        .src_nif = "mod\\meshes\\Armor\\Dress\\dress_1.nif",
        .canonical_path = "Armor\\Dress\\dress_1.nif",
        .gen_weights = true,
        .state = .present,
    };
    const dual_id = try defaultEsp(a, &dual);
    try std.testing.expectEqualStrings("Armor\\Dress\\dress", dual_id.base);
    try std.testing.expectEqualStrings("Armor - Dress - dress", dual_id.outfit_name);
    try std.testing.expectEqual(common.OutputFileFlags{ .gen_weights = true }, dual_id.flags);

    const single_numbered = mesh.EspRef{
        .plugin = "Mod.esp",
        .form_id = 2,
        .declared_nif = "meshes\\Armor\\Acc\\hairpin_1.nif",
        .src_nif = "mod\\meshes\\Armor\\Acc\\hairpin_1.nif",
        .canonical_path = "Armor\\Acc\\hairpin_1.nif",
        .gen_weights = false,
        .state = .present,
    };
    const single_id = try defaultEsp(a, &single_numbered);
    try std.testing.expectEqualStrings("Armor\\Acc\\hairpin_1", single_id.base);
    try std.testing.expectEqualStrings("Armor - Acc - hairpin_1", single_id.outfit_name);
    try std.testing.expectEqual(common.OutputFileFlags{ .gen_weights = false }, single_id.flags);

    const single_plain = mesh.EspRef{
        .plugin = "Mod.esp",
        .form_id = 3,
        .declared_nif = "meshes\\Armor\\Acc\\ribbon.nif",
        .src_nif = "mod\\meshes\\Armor\\Acc\\ribbon.nif",
        .canonical_path = "Armor\\Acc\\ribbon.nif",
        .gen_weights = false,
        .state = .present,
    };
    const plain_id = try defaultEsp(a, &single_plain);
    try std.testing.expectEqualStrings("Armor\\Acc\\ribbon", plain_id.base);
    try std.testing.expectEqual(common.OutputFileFlags{ .gen_weights = false }, plain_id.flags);
}
