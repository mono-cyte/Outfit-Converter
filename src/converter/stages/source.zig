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

/// 脚部几何识别 Z 边界（Skyrim 坐标系）：脚底/高跟脚尖必低于 `FEET_MIN_Z_CEIL`，
/// 脚踝切口必不高于 `FEET_MAX_Z`（躯干/小腿 BaseShape 止于脚踝 z≈11.4，不会误命中）。
const FEET_MIN_Z_CEIL: f64 = 8.0;
const FEET_MAX_Z: f64 = 16.0;

/// 单个源身体形状解析出的目标部位角色集合。
pub const BodyRoles = struct {
    body: bool = false,
    feet: bool = false,
    hands: bool = false,

    pub fn has(self: BodyRoles, role: route.Role) bool {
        return switch (role) {
            .body => self.body,
            .feet => self.feet,
            .hands => self.hands,
        };
    }
};

fn hasAnyPartition(a: []const u16, b: []const u16) bool {
    for (a) |p| {
        if (std.mem.indexOfScalar(u16, b, p) != null) return true;
    }
    return false;
}

/// 几何严格落在脚部高度带内（同时兜底 NiSkinInstance 无分区与错标分区 32）。
fn isGeomFeet(meta: types.Meta) bool {
    return std.math.isFinite(meta.min_z) and std.math.isFinite(meta.max_z) and
        meta.min_z < FEET_MIN_Z_CEIL and meta.max_z <= FEET_MAX_Z;
}

/// 源身体形状角色分类的唯一真值（供选段、拆点与 zap 共享）：
///   1. 几何严格在脚部带（min_z < 8 && max_z <= 16）→ 纯 feet（纠偏无分区与错标分区 32）；
///   2. 存在 BSDismember 分区 → 按目标输出段 `segments` 的分区声明映射角色；
///   3. 无分区（NiSkinInstance）→ 按贴图 token（hand / feet / body+fallback）回落。
pub fn classifyBodyMeta(
    meta: types.Meta,
    segments: []const route.Segment,
    body_fallback_tokens: []const []const u8,
) BodyRoles {
    if (isGeomFeet(meta)) return .{ .feet = true };

    var out = BodyRoles{};
    if (meta.partitions.len > 0) {
        for (segments) |seg| {
            if (!hasAnyPartition(meta.partitions, seg.partitions)) continue;
            switch (seg.role) {
                .body => out.body = true,
                .feet => out.feet = true,
                .hands => out.hands = true,
            }
        }
        return out;
    }

    const tex = meta.diffuse_lower;
    if (std.mem.indexOf(u8, tex, "hand") != null) out.hands = true;
    if (std.mem.indexOf(u8, tex, "feet") != null) out.feet = true;
    if (!out.feet and !out.hands and
        (std.mem.indexOf(u8, tex, "body") != null or route.containsAnyToken(tex, body_fallback_tokens)))
    {
        out.body = true;
    }
    return out;
}

/// 判定源身体形状是否覆盖目标输出段（供 zap.computeHidden 复用与 selectBodyShapes 完全一致的口径）。
pub fn metaCoversSegment(meta: types.Meta, role: route.Role, partition: u16) bool {
    const seg = [1]route.Segment{.{
        .id = "",
        .role = role,
        .partitions = &.{partition},
        .nif = "",
    }};
    return classifyBodyMeta(meta, &seg, &.{}).has(role);
}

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
        const verts = try shape.verts(allocator);
        defer allocator.free(verts);
        var min_z: f64 = std.math.nan(f64);
        var max_z: f64 = std.math.nan(f64);
        if (verts.len > 0) {
            min_z = verts[0][2];
            max_z = verts[0][2];
            for (verts[1..]) |v| {
                const z: f64 = v[2];
                min_z = @min(min_z, z);
                max_z = @max(max_z, z);
            }
        }
        try metas.append(arena, .{
            .name = name,
            .diffuse = diffuse,
            .diffuse_lower = try text.toLowerAscii(arena, diffuse),
            .partitions = part_ids,
            .tris = tris,
            .is_virtual = isVirtualShapeName(name),
            .is_collision = re.isMatchIgnoreCase("collision|bhk", name) catch false,
            .min_z = min_z,
            .max_z = max_z,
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
/// 不驱动输出选段。分区与角色统一由 `classifyBodyMeta` 推导，消除散落特判。
pub fn selectBodyShapes(
    arena: std.mem.Allocator,
    matcher: route.BodyMatcher,
    source: route.SourceBody,
    output_segments: []const route.Segment,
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
    var seen = BodyRoles{};

    for (metas) |meta| {
        if (!route.matchesBody(matcher, meta.diffuse)) continue;
        // etc_token 为空表示禁用「额外部件」规则。
        if (etc_lower.len > 0 and std.mem.indexOf(u8, meta.diffuse_lower, etc_lower) != null) continue;

        present = true;
        const classified = classifyBodyMeta(meta, output_segments, source.body_part_fallback_tokens);
        // 有显式分区且非“几何纠偏脚”时保留源分区；否则按分类角色反填对应输出段分区，
        // 统一兼容纯 NiSkinInstance、错标分区脚以及“有分区身体 + 无分区脚/手”混合 NIF。
        if (meta.partitions.len > 0 and !isGeomFeet(meta)) {
            for (meta.partitions) |p| {
                if (std.mem.indexOfScalar(u16, covered.items, p) == null) try covered.append(arena, p);
            }
        } else {
            for (output_segments) |seg| {
                if (!classified.has(seg.role)) continue;
                for (seg.partitions) |p| {
                    if (std.mem.indexOfScalar(u16, covered.items, p) == null) try covered.append(arena, p);
                }
            }
        }
        inline for (.{ route.Role.body, route.Role.feet, route.Role.hands }) |role| {
            const flag_ptr = switch (role) {
                .body => &seen.body,
                .feet => &seen.feet,
                .hands => &seen.hands,
            };
            if (classified.has(role) and !flag_ptr.*) {
                flag_ptr.* = true;
                try roles.append(arena, role);
            }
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
/// 从记录中挑出身体形状并按 `classifyBodyMeta` 拆分。`body_names` 是重命名后的名字。
pub fn splitEmbeddedBody(
    arena: std.mem.Allocator,
    records: []const types.Record,
    body_names: []const []const u8,
    metas: []const types.Meta,
    renames: []const types.Rename,
    output_segments: []const route.Segment,
    body_fallback_tokens: []const []const u8,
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

        const is_feet = if (meta) |m| classifyBodyMeta(m.*, output_segments, body_fallback_tokens).feet else false;
        if (!is_feet) {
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

test "source.classifyBodyMeta & selectBodyShapes: 统一部位分类（无分区/错标分区/手脚混合）" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var empty_parts = [_]u16{};
    var part32 = [_]u16{32};
    var part37 = [_]u16{37};
    var empty_tris = [_][3]u32{};
    const out_segs = [_]route.Segment{
        .{ .id = "body", .role = .body, .partitions = &.{32}, .nif = "body.nif" },
        .{ .id = "feet", .role = .feet, .partitions = &.{37}, .nif = "feet.nif" },
        .{ .id = "hands", .role = .hands, .partitions = &.{33}, .nif = "hands.nif" },
    };

    const ni_feet = types.Meta{
        .name = "Feet",
        .diffuse = "textures\\actors\\character\\female\\femalebody_1.dds",
        .diffuse_lower = "textures\\actors\\character\\female\\femalebody_1.dds",
        .partitions = &empty_parts,
        .tris = &empty_tris,
        .is_virtual = false,
        .is_collision = false,
        .min_z = -7.48,
        .max_z = 12.07,
    };
    const ni_hands = types.Meta{
        .name = "Hands",
        .diffuse = "textures\\actors\\character\\female\\femalehands_1.dds",
        .diffuse_lower = "textures\\actors\\character\\female\\femalehands_1.dds",
        .partitions = &empty_parts,
        .tris = &empty_tris,
        .is_virtual = false,
        .is_collision = false,
        .min_z = 55.0,
        .max_z = 75.0,
    };
    const mislabeled_feet = types.Meta{
        .name = "Feet",
        .diffuse = "textures\\actors\\character\\female\\femalebody_1.dds",
        .diffuse_lower = "textures\\actors\\character\\female\\femalebody_1.dds",
        .partitions = &part32,
        .tris = &empty_tris,
        .is_virtual = false,
        .is_collision = false,
        .min_z = -6.58,
        .max_z = 12.07,
    };
    const ankle_body_strip = types.Meta{
        .name = "BaseShape",
        .diffuse = "textures\\actors\\character\\female\\femalebody_1.dds",
        .diffuse_lower = "textures\\actors\\character\\female\\femalebody_1.dds",
        .partitions = &empty_parts,
        .tris = &empty_tris,
        .is_virtual = false,
        .is_collision = false,
        .min_z = 11.4,
        .max_z = 15.5,
    };
    const full_body = types.Meta{
        .name = "3BA",
        .diffuse = "textures\\actors\\character\\female\\femalebody_1.dds",
        .diffuse_lower = "textures\\actors\\character\\female\\femalebody_1.dds",
        .partitions = &part32,
        .tris = &empty_tris,
        .is_virtual = false,
        .is_collision = false,
        .min_z = 12.0,
        .max_z = 114.5,
    };
    const explicit_feet = types.Meta{
        .name = "Feet",
        .diffuse = "textures\\actors\\character\\female\\femalebody_1.dds",
        .diffuse_lower = "textures\\actors\\character\\female\\femalebody_1.dds",
        .partitions = &part37,
        .tris = &empty_tris,
        .is_virtual = false,
        .is_collision = false,
        .min_z = -7.5,
        .max_z = 12.1,
    };

    try std.testing.expect(classifyBodyMeta(ni_feet, &out_segs, &.{"femalebody"}).feet);
    try std.testing.expect(classifyBodyMeta(mislabeled_feet, &out_segs, &.{"femalebody"}).feet);
    try std.testing.expect(classifyBodyMeta(explicit_feet, &out_segs, &.{"femalebody"}).feet);
    try std.testing.expect(classifyBodyMeta(ni_hands, &out_segs, &.{"femalebody"}).hands);
    try std.testing.expect(!classifyBodyMeta(ankle_body_strip, &out_segs, &.{"femalebody"}).feet);
    try std.testing.expect(classifyBodyMeta(ankle_body_strip, &out_segs, &.{"femalebody"}).body);
    try std.testing.expect(!classifyBodyMeta(full_body, &out_segs, &.{"femalebody"}).feet);
    try std.testing.expect(metaCoversSegment(ni_feet, .feet, 37));
    try std.testing.expect(metaCoversSegment(ni_hands, .hands, 33));
    try std.testing.expect(!metaCoversSegment(ankle_body_strip, .feet, 37));

    const matcher = route.BodyMatcher{
        .needle = "actors/character/female/female",
        .part_tokens = &.{ "body", "hands", "feet" },
    };
    const src_cfg = route.SourceBody{
        .body_part_fallback_tokens = &.{"femalebody"},
        .etc_token = "etc",
    };

    // 1) 纯 NiSkinInstance 高跟鞋（Coco / Sephia）：只命中 feet 分区 37，绝不误判为 body
    const sel_ni = try selectBodyShapes(arena, matcher, src_cfg, &out_segs, &.{ni_feet});
    try std.testing.expect(sel_ni.signal.present);
    try std.testing.expectEqualSlices(u16, &.{37}, sel_ni.signal.covered);
    try std.testing.expectEqualSlices(route.Role, &.{.feet}, sel_ni.signal.roles);

    // 2) 错标分区 32 的纯脚形状：纠偏为分区 37，不泄露 32
    const sel_mis = try selectBodyShapes(arena, matcher, src_cfg, &out_segs, &.{mislabeled_feet});
    try std.testing.expectEqualSlices(u16, &.{37}, sel_mis.signal.covered);
    try std.testing.expectEqualSlices(route.Role, &.{.feet}, sel_mis.signal.roles);

    // 3) 混合 NIF（有分区 32 身体 + 无分区脚 + 无分区手）：统一覆全 32/37/33
    const sel_mix = try selectBodyShapes(arena, matcher, src_cfg, &out_segs, &.{ full_body, ni_feet, ni_hands });
    try std.testing.expectEqualSlices(u16, &.{ 32, 37, 33 }, sel_mix.signal.covered);
}
