//! 源装备 NIF 的形状信息与身体识别。
//!
//! 三件事：
//!   - `readMetasFrom`：从已打开的 nifly.File 读源 NIF 每个形状的贴图/分区/三角形（判定身体、悬空连通性都要用）；
//!   - `selectBodyShapes`：按路线的贴图规则找出源身体，并汇总 present/covered/roles；
//!   - `splitEmbeddedBody`：把源身体的点集按脚部分区拆成 E / E_feet / E_rest。
//!
//! 所有返回数据由传入的 arena 持有，随转换结束回收。

const std = @import("std");
const foundation = @import("foundation");
const re = foundation.regex;
const text = foundation.text;
const vec = foundation.vec;
const nifly = @import("nifly");
const route = @import("../route.zig");
const types = @import("../types.zig");

/// 判定形状名是否表示虚拟/参考身体。
///
/// 旧规则用 "ref" 子串，会误命中 Refresh / Refraction 等正常形状；这里收紧为：
///   - 含 "virtual"；
///   - 以 "ref" 结尾；
///   - 被非字母数字包围的独立 "ref" 记号（body_ref / body-ref / body:ref / ref body）。
fn isVirtualShapeName(name: []const u8) bool {
    return re.isMatchIgnoreCase("virtual|ref$|(?:^|[^a-z0-9])ref(?:$|[^a-z0-9])", name) catch false;
}

/// 从已打开的 `src` 中读取形状元信息。
pub fn readMetasFrom(
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    src: *nifly.File,
) ![]types.Meta {
    const shapes = try src.shapes(allocator);
    defer allocator.free(shapes);
    if (shapes.len == 0) return error.NoSourceShapes;

    var metas: std.ArrayList(types.Meta) = .empty;
    for (shapes) |shape| {
        const name = try shape.name(arena);
        const diffuse = (try shape.texture(arena, 0)) orelse "";
        const parts = try shape.partitions(arena);
        const part_ids = try arena.alloc(u16, parts.len);
        for (parts, 0..) |p, i| part_ids[i] = p.part_id;
        const raw_tris = try shape.tris(arena);
        const tris = try arena.alloc([3]u32, raw_tris.len);
        for (raw_tris, 0..) |t, i| tris[i] = .{ t[0], t[1], t[2] };
        try metas.append(arena, .{
            .name = name,
            .diffuse = diffuse,
            .diffuse_lower = try text.toLowerAscii(arena, diffuse),
            .partitions = part_ids,
            .tris = tris,
            .is_virtual = isVirtualShapeName(name),
            .is_collision = re.isMatchIgnoreCase("collision|bhk", name) catch false,
        });
    }
    return metas.items;
}

/// 身体识别结果：命中的形状名 + 汇总后的源身体事实。
pub const BodySelection = struct {
    shapes: []const []const u8,
    signal: route.SourceSignal,
};

/// 按路线声明的贴图规则识别源身体形状，产出 `SourceSignal`。
/// present/covered/roles 只统计**非 etc** 的源身体形状：作者额外塞入的部件（如假肢）
/// 不驱动输出选段。
pub fn selectBodyShapes(
    arena: std.mem.Allocator,
    matcher: route.BodyMatcher,
    source: route.SourceBody,
    metas: []const types.Meta,
) !BodySelection {
    var shapes: std.ArrayList([]const u8) = .empty;
    for (metas) |meta| {
        if (route.matchesBody(matcher, meta.diffuse)) try shapes.append(arena, meta.name);
    }

    const etc_lower = try text.toLowerAscii(arena, source.etc_token);
    var covered: std.ArrayList(u16) = .empty;
    var roles: std.ArrayList(route.Role) = .empty;
    var present = false;
    var seen_body = false;
    var seen_feet = false;
    var seen_hands = false;

    for (metas) |meta| {
        if (!route.matchesBody(matcher, meta.diffuse)) continue;
        const texture = meta.diffuse_lower;
        // etc_token 为空表示禁用「额外部件」规则。
        if (etc_lower.len > 0 and std.mem.indexOf(u8, texture, etc_lower) != null) continue;

        present = true;
        for (meta.partitions) |p| {
            if (std.mem.indexOfScalar(u16, covered.items, p) == null) try covered.append(arena, p);
        }
        if (!seen_body and (std.mem.indexOf(u8, texture, "body") != null or
            route.containsAnyToken(texture, source.body_part_fallback_tokens)))
        {
            seen_body = true;
            try roles.append(arena, .body);
        }
        if (!seen_feet and std.mem.indexOf(u8, texture, "feet") != null) {
            seen_feet = true;
            try roles.append(arena, .feet);
        }
        if (!seen_hands and std.mem.indexOf(u8, texture, "hand") != null) {
            seen_hands = true;
            try roles.append(arena, .hands);
        }
    }

    return .{
        .shapes = shapes.items,
        .signal = .{
            .present = present,
            .covered = covered.items,
            .roles = roles.items,
        },
    };
}

/// 参与位移场统计的身体形状名：排除 etc 部件，并换成重命名后的名字（去重、保留首次顺序）。
pub fn fieldBodyNames(
    arena: std.mem.Allocator,
    metas: []const types.Meta,
    bodies: []const []const u8,
    etc_token: []const u8,
    renames: []const types.Rename,
) ![]const []const u8 {
    const etc_lower = try text.toLowerAscii(arena, etc_token);
    var names: std.ArrayList([]const u8) = .empty;
    for (bodies) |body| {
        if (etc_lower.len > 0) {
            const meta = types.metaLookup(metas, body) orelse continue;
            if (std.mem.indexOf(u8, meta.diffuse_lower, etc_lower) != null) continue;
        }
        try text.pushUnique(&names, arena, types.renamed(renames, body));
    }
    return names.items;
}

/// 把内嵌源身体拆分为全量 `E`、脚部 `E_feet` 与其余部位 `E_rest`。
/// 从记录中挑出身体形状并按脚部分区拆分。`body_names` 是重命名后的名字。
pub fn splitEmbeddedBody(
    arena: std.mem.Allocator,
    records: []const types.Record,
    body_names: []const []const u8,
    metas: []const types.Meta,
    renames: []const types.Rename,
    feet_partition: u16,
) !types.EmbeddedBody {
    var all_parts: std.ArrayList([]const [3]f64) = .empty;
    var feet_parts: std.ArrayList([]const [3]f64) = .empty;
    var rest_parts: std.ArrayList([]const [3]f64) = .empty;
    var all_tri_parts: std.ArrayList([]const [3]u32) = .empty;
    var feet_tri_parts: std.ArrayList([]const [3]u32) = .empty;
    var all_offset: u32 = 0;
    var feet_offset: u32 = 0;

    for (records) |record| {
        if (!text.containsName(body_names, record.name)) continue;
        const meta = types.metaLookupRenamed(metas, renames, record.name);
        try all_parts.append(arena, record.gpos);
        // 全身三角形：record.gpos 与 meta.tris 顶点序一致，按 running offset 平移。
        const all_tris = if (meta) |m| m.tris else &.{};
        const all_shifted = try arena.alloc([3]u32, all_tris.len);
        for (all_tris, 0..) |t, i| all_shifted[i] = .{ t[0] + all_offset, t[1] + all_offset, t[2] + all_offset };
        try all_tri_parts.append(arena, all_shifted);
        all_offset += @intCast(record.gpos.len);

        const partitions = if (meta) |m| m.partitions else &.{};
        if (std.mem.indexOfScalar(u16, partitions, feet_partition) == null) {
            try rest_parts.append(arena, record.gpos);
            continue;
        }
        try feet_parts.append(arena, record.gpos);
        const tris = if (meta) |m| m.tris else &.{};
        const shifted = try arena.alloc([3]u32, tris.len);
        for (tris, 0..) |t, i| shifted[i] = .{ t[0] + feet_offset, t[1] + feet_offset, t[2] + feet_offset };
        try feet_tri_parts.append(arena, shifted);
        feet_offset += @intCast(record.gpos.len);
    }

    return .{
        .E = try vec.concatPoints(arena, all_parts.items),
        .E_feet = try vec.concatPoints(arena, feet_parts.items),
        .E_rest = try vec.concatPoints(arena, rest_parts.items),
        .E_feet_tris = try vec.concatTris(arena, feet_tri_parts.items),
        .E_tris = try vec.concatTris(arena, all_tri_parts.items),
    };
}

test "source.isVirtualShapeName: ref 子串误命中回归" {
    try std.testing.expect(isVirtualShapeName("BodyRef")); // 后缀
    try std.testing.expect(isVirtualShapeName("Body_Ref_01")); // 分隔符包围的记号
    try std.testing.expect(isVirtualShapeName("Ref Body")); // 分隔符包围的记号
    try std.testing.expect(!isVirtualShapeName("Refresh")); // 子串误命中
    try std.testing.expect(!isVirtualShapeName("Refraction")); // 子串误命中
    try std.testing.expect(!isVirtualShapeName("Shelf"));
    try std.testing.expect(isVirtualShapeName("UBE Virtual Body")); // virtual 关键字
}
