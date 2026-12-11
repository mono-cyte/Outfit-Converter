//! 纯命名：把来源引用变成输出身份（common.OutputIdentity）。
//!
//! 本文件不感知 SourcePlan、不做业务排除、不访问文件系统；
//! 输出 base 始终相对 meshes，不含 `meshes\` 与路线输出根。
//! 只提供默认实现（defaultOsp / defaultEsp）；调用者要自定义命名，写一个
//! `fn(ref) OutputIdentity`（内部先取默认再改字段，如 renameProject / renameObject）。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fpath = foundation.path;
const re = foundation.regex;
const mesh = @import("discover").mesh_index;

pub const OutputIdentity = common.OutputIdentity;

/// OSP 命名函数：`f(allocator, OspRef) -> OutputIdentity`。
pub const OspNaming = *const fn (allocator: std.mem.Allocator, r: *const mesh.OspRef) anyerror!OutputIdentity;
/// ESP 命名函数：`f(allocator, EspRef) -> OutputIdentity`。
pub const EspNaming = *const fn (allocator: std.mem.Allocator, r: *const mesh.EspRef) anyerror!OutputIdentity;

// ------------------------------------------------------------------ 默认

/// 默认 OSP 命名：outfit = set_name；data_folder = DataFolder；
/// base = canonical OutputPath + "\" + OutputFile。
pub fn defaultOsp(allocator: std.mem.Allocator, r: *const mesh.OspRef) !OutputIdentity {
    const outfit = try allocator.dupe(u8, r.set_name);
    const folder = try allocator.dupe(u8, r.data_folder);

    const canonical = try mesh.canonicalPath(allocator, r.output_path);
    const file = try allocator.dupe(u8, r.output_file);
    const base = if (canonical.len == 0)
        file
    else
        try std.fmt.allocPrint(allocator, "{s}\\{s}", .{ canonical, file });

    return .{ .outfit_name = outfit, .data_folder = folder, .base = base };
}

/// 默认 ESP 命名：outfit = dir_and_stem 派生名；data_folder = outfit；
/// base = canonical_path 去掉 `.nif`。
pub fn defaultEsp(allocator: std.mem.Allocator, r: *const mesh.EspRef) !OutputIdentity {
    const stem = re.stripSuffix("\\.nif$", .ignore_case, r.canonical_path);

    const split = fpath.splitPath(stem);
    const file = try allocator.dupe(u8, split.file);
    const base = if (split.dir.len == 0)
        file
    else
        try std.fmt.allocPrint(allocator, "{s}\\{s}", .{ split.dir, file });

    const outfit = try joinDashes(allocator, stem);
    return .{ .outfit_name = outfit, .data_folder = outfit, .base = base };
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
