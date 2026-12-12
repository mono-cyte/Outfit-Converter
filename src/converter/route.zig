//! 转换路线（Route）描述：源体型到目标体型的纯数据 + 两个纯数据算法（对应关系/身体识别）。
//!
//! 本模块依赖 `std` 与 `foundation.regex`，供 field.zig / pipeline.zig 单向导入。
//! 路线的一切「可变」都是数据字段（对应关系文件、身体贴图正则、目标部件、输出约定），
//! 算法只有一份；换体型 = 换数据，不换算法。工厂由调用方定义（如 src/recipes/ube/refs.zig 的 buildRoute）。

const std = @import("std");
const re = @import("foundation").regex;

/// 目标体型的部件角色。引擎按角色（而不是 key 字符串）选择 zap 策略与脚部基准。
pub const Role = enum { body, feet, hands };

/// 高跟姿态拟合所用的官方脚部滑块声明（纯数据，无体型硬编码）。
pub const HeelSpec = struct {
    /// 平脚→高跟主滑块名。
    primary: []const u8,
    /// 可选官方高跟修正滑块名（如 UBE `HiHeelz_CBBE_to_UBE`）。
    adjust: ?[]const u8 = null,
};

/// 一段可独立寻址的身体表面：一个 NIF/形状 + 它覆盖的分区 + 自己的 OSD/OSP/高跟声明。
/// partitions 可以多个：统一身体（Uni_*）一段覆盖 32/33/37；拆分的 Release Body 每段一个。
pub const Segment = struct {
    id: []const u8,
    role: Role,
    /// 该段覆盖的 BSDismember 分区号（可多个）。
    partitions: []const u16,
    nif: []const u8,
    /// 首形状名；null = NIF 的第一个形状。
    shape: ?[]const u8 = null,
    /// 该段的顶点变形 OSD；为 null 时不读取位移（滑块仍按 OSP 输出）。
    osd: ?[]const u8 = null,
    /// 显式 SliderSet 定义文件覆盖路径；null 时尝试
    /// <nif目录>/../../SliderSets/<nif目录名>.osp，找不到则没有滑块。
    sliders_osp: ?[]const u8 = null,
    /// 显式目标 `<SliderSet name>`（单 OSP 含多 SliderSet 时精确选中）；null 时按 `data_folder` 匹配。
    sliders_set: ?[]const u8 = null,
    /// OSP 的 DataFolder / OSD 目录名；null = basename(dirname(nif))。
    data_folder: ?[]const u8 = null,
    /// 仅 feet/heel 语义：OSD 中高跟位移对应的官方滑块声明。
    heel: ?HeelSpec = null,
};

/// 高跟参考：当 reference 是统一身体、没有独立 feet 段时，用它提供平脚基准。
/// 只描述「参考脚是谁」；鞋与脚如何贴合是引擎的脚 pose / 鞋侧推挤逻辑。
pub const HeelRef = struct {
    feet_nif: []const u8,
    feet_osd: ?[]const u8 = null,
    heel: ?HeelSpec = null,
};

/// 对应关系（纯数据）：R = 源参考 NIF，R + OSD[0] 得到目标基准面；extra_nif 为可选补点网格。
/// 算法在 field.buildReference；换体型 = 换这里的文件。
pub const Correspondence = struct {
    nif: []const u8,
    osd: []const u8,
    /// 可选额外采样点 NIF：为位移场 KNN 覆盖补全被裁掉的身体区域。
    extra_nif: ?[]const u8 = null,
};

/// 源身体识别（纯数据）：在漫反射贴图中查找 needle，命中后按 part_tokens 顺序检查其后紧跟的部位名。
pub const BodyMatcher = struct {
    needle: []const u8,
    part_tokens: []const []const u8,
};

/// 把路径字面量片段写入正则缓冲：转义正则元字符，并把 `/` 与 `\` 统一写成 `[/\\]`。
fn appendPathRegex(buf: []u8, pos: *usize, literal: []const u8) bool {
    for (literal) |c| {
        const piece: []const u8 = switch (c) {
            '/', '\\' => "[/\\\\]",
            '.' => "\\.",
            '+' => "\\+",
            '*' => "\\*",
            '?' => "\\?",
            '^' => "\\^",
            '$' => "\\$",
            '(' => "\\(",
            ')' => "\\)",
            '[' => "\\[",
            ']' => "\\]",
            '{' => "\\{",
            '}' => "\\}",
            '|' => "\\|",
            else => &.{c},
        };
        if (pos.* + piece.len > buf.len) return false;
        @memcpy(buf[pos.* .. pos.* + piece.len], piece);
        pos.* += piece.len;
    }
    return true;
}

fn appendRaw(buf: []u8, pos: *usize, s: []const u8) bool {
    if (pos.* + s.len > buf.len) return false;
    @memcpy(buf[pos.* .. pos.* + s.len], s);
    pos.* += s.len;
    return true;
}

/// 贴图是否命中身体：`\` 与 `/` 等价、忽略 ASCII 大小写；由正则统一匹配 `needle(?:tok1|tok2|...)`。
pub fn matchesBody(matcher: BodyMatcher, texture: []const u8) bool {
    if (matcher.needle.len == 0 or matcher.part_tokens.len == 0) return false;
    var pat_buf: [512]u8 = undefined;
    var pos: usize = 0;
    if (!appendPathRegex(&pat_buf, &pos, matcher.needle)) return false;
    if (!appendRaw(&pat_buf, &pos, "(?:")) return false;
    var any = false;
    for (matcher.part_tokens) |tok| {
        if (tok.len == 0) continue;
        if (any and !appendRaw(&pat_buf, &pos, "|")) return false;
        if (!appendPathRegex(&pat_buf, &pos, tok)) return false;
        any = true;
    }
    if (!any or !appendRaw(&pat_buf, &pos, ")")) return false;
    return re.isMatchIgnoreCase(pat_buf[0..pos], texture) catch false;
}

/// 文本中是否出现任一 token（`\` 与 `/` 等价、忽略 ASCII 大小写）。
pub fn containsAnyToken(haystack_lower: []const u8, tokens: []const []const u8) bool {
    var pat_buf: [512]u8 = undefined;
    var pos: usize = 0;
    var any = false;
    for (tokens) |tok| {
        if (tok.len == 0) continue;
        if (any and !appendRaw(&pat_buf, &pos, "|")) return false;
        if (!appendPathRegex(&pat_buf, &pos, tok)) return false;
        any = true;
    }
    if (!any) return false;
    return re.isMatchIgnoreCase(pat_buf[0..pos], haystack_lower) catch false;
}

/// 形状名归一化：去首尾空白 + 用正则去尾部 ":<digits>"（NIF 重复名后缀）。
fn normalizeShapeName(s: []const u8) []const u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    return re.stripSuffix(":\\d+$", .sensitive, trimmed);
}

/// 形状名精确匹配：ASCII 大小写不敏感 + 去首尾空白 + 去尾部 ":N"（NIF 重复名后缀）。
pub fn shapeNameEquals(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(normalizeShapeName(a), normalizeShapeName(b));
}

/// 额外移除：源身体之外、需在转换时一并物理删除的附加形状（如 3BA 的 Vagina/Anus）。
pub const ExtraRemoval = struct {
    /// 待删除的形状名（精确匹配；大小写/首尾空白归一化、去尾部 ":N" 后全等）。
    shape_names: []const []const u8 = &.{},

    pub fn matches(self: ExtraRemoval, shape_name: []const u8) bool {
        for (self.shape_names) |n| {
            if (shapeNameEquals(shape_name, n)) return true;
        }
        return false;
    }
};

pub const SourceBody = struct {
    /// 无已知分区时，role == .body 的额外贴图 fallback token；可为空列表。
    body_part_fallback_tokens: []const []const u8,
    /// 含此 token 的身体贴图被视为作者额外部件（如假肢），不参与位移场统计。
    etc_token: []const u8,
    /// 额外移除任务：源身体之外的附加形状（如 3BA 的 Vagina/Anus），按形状名精确匹配后删除。
    extra_removal: ExtraRemoval = .{},
};

/// 资产类别：专用参考模型 vs 可渲染资产。
pub const BundleKind = enum {
    /// 专用参考模型（Uni_*、对应关系、heel/碰撞等）：可以无贴图；只做 reference，不可作 output。
    reference_only,
    /// 可渲染资产（Release Body/Feet/Hands 等）：有贴图，可作 output；若带 correspondence 也可作 reference。
    renderable,
};

/// 一套互相配合的身体数据（聚合根）。作为 reference 时必须给 correspondence。
pub const Bundle = struct {
    id: []const u8,
    kind: BundleKind = .renderable,
    segments: []const Segment,
    correspondence: ?Correspondence = null,
    heel: ?HeelRef = null,
};

/// 源装备内嵌身体的事实（由 selectBodyShapes 产出）：
/// present = 是否存在非 etc 的源身体；covered = 覆盖的 BSDismember 分区；
/// roles = 贴图命中的部位（body/hands/feet），用于「没有分区数据」时的兜底。
pub const SourceSignal = struct {
    present: bool,
    covered: []const u16 = &.{},
    roles: []const Role = &.{},
};

/// route 数据校验错误集（与 pipeline.Error 分开，本模块是 std 叶子）。
pub const Error = error{
    InvalidRoute,
    OutputBundleNotRenderable,
    BodyShapeNameCollision,
};

/// 校验 Bundle 的硬性要求：
/// - reference 必须有 correspondence、非空 segments、每段 nif/partitions 非空、同 Bundle 内显式形状名不重复；
/// - output（或 output=null 回落 reference）必须是 .renderable。
pub fn validateBundle(reference: Bundle, output: ?Bundle) Error!void {
    if (reference.segments.len == 0) return Error.InvalidRoute;
    if (reference.correspondence == null) return Error.InvalidRoute;
    for (reference.segments) |seg| {
        if (seg.nif.len == 0) return Error.InvalidRoute;
        if (seg.partitions.len == 0) return Error.InvalidRoute;
    }
    for (reference.segments, 0..) |a, i| {
        const an = a.shape orelse continue;
        for (reference.segments[i + 1 ..]) |b| {
            const bn = b.shape orelse continue;
            if (shapeNameEquals(an, bn)) return Error.BodyShapeNameCollision;
        }
    }

    const out = output orelse reference;
    if (out.kind != .renderable) return Error.OutputBundleNotRenderable;
}

/// 根据源身体信号解析本次要 graft 的 output bundle 段 id（按 bundle 内顺序）。
/// 规则：无源身体不 graft；有分区时按源覆盖分区匹配；无分区数据时按部位 token 兜底（未知则全选）。
pub fn resolveBody(
    arena: std.mem.Allocator,
    output: Bundle,
    src: SourceSignal,
) ![]const []const u8 {
    if (!src.present) return &.{};

    var graft: std.ArrayList([]const u8) = .empty;
    defer graft.deinit(arena);

    for (output.segments) |seg| {
        var hit = intersects(seg.partitions, src.covered);
        if (!hit and src.covered.len == 0) {
            hit = (src.roles.len == 0) or containsRole(seg.role, src.roles);
        }
        if (hit) try graft.append(arena, seg.id);
    }
    return try graft.toOwnedSlice(arena);
}

fn intersects(a: []const u16, b: []const u16) bool {
    for (a) |x| {
        for (b) |y| {
            if (x == y) return true;
        }
    }
    return false;
}

fn containsRole(role: Role, roles: []const Role) bool {
    for (roles) |r| {
        if (r == role) return true;
    }
    return false;
}

/// 路线默认输出约定（zap / 输出根 / 分组）。
pub const OutputProfile = struct {
    zap_name: []const u8 = "",
    /// 按 "{root}\\{mesh_dir}" 拼接进 OSP 的 OutputPath。
    output_path_root: []const u8 = "",
    /// 保底 SliderGroups 分组：调用方分组中缺少时按顺序追加（如 UBE / UBE Female）。
    slider_groups: []const []const u8 = &.{},
};

/// 生成最终分组列表：调用方给出的顺序原样保留，路线保底分组只补缺（同名已存在则跳过）。
/// 返回新分配的外层切片（不复制组名字符串），调用方负责 free。
pub fn mergeGroups(
    allocator: std.mem.Allocator,
    groups: []const []const u8,
    fallback: []const []const u8,
) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    defer out.deinit(allocator);
    try out.appendSlice(allocator, groups);
    for (fallback) |f| {
        var exists = false;
        for (out.items) |g| {
            if (std.mem.eql(u8, g, f)) {
                exists = true;
                break;
            }
        }
        if (!exists) try out.append(allocator, f);
    }
    return try out.toOwnedSlice(allocator);
}

/// 路线的纯数据部分：全部可变点都是数据字段。填这些字段的工厂由调用方提供（如 src/recipes/ube/refs.zig）。
pub const Route = struct {
    reference: Bundle,
    output_bundle: ?Bundle = null,
    matcher: BodyMatcher,
    source: SourceBody,
    output: OutputProfile = .{},
};

test "route 名称与贴图匹配: 分隔符、大小写和重复名后缀" {
    const matcher = BodyMatcher{ .needle = "textures\\body", .part_tokens = &.{ "female", "hands" } };
    try std.testing.expect(matchesBody(matcher, "Textures/BODYFemale_d.dds"));
    try std.testing.expect(matchesBody(matcher, "textures/bodymale textures/BODYHands.dds"));
    try std.testing.expect(!matchesBody(matcher, "textures/bodymale.dds"));
    try std.testing.expect(!matchesBody(.{ .needle = "", .part_tokens = &.{"female"} }, "female"));
    try std.testing.expect(containsAnyToken("textures\\body", &.{"textures/BODY"}));
    try std.testing.expect(!containsAnyToken("abc", &.{ "", "long-token" }));

    try std.testing.expect(shapeNameEquals(" Body:12 \t", "body"));
    try std.testing.expect(shapeNameEquals("Body", " BODY "));
    try std.testing.expect(!shapeNameEquals("Body:abc", "Body"));
    try std.testing.expect(!shapeNameEquals("Body", "Body2"));
}

test "resolveBody: 源存在性、分区匹配与角色兜底" {
    const segments = [_]Segment{
        .{ .id = "Body", .role = .body, .partitions = &.{32}, .nif = "body.nif" },
        .{ .id = "Feet", .role = .feet, .partitions = &.{37}, .nif = "feet.nif" },
        .{ .id = "Hands", .role = .hands, .partitions = &.{33}, .nif = "hands.nif" },
    };
    const output = Bundle{ .id = "out", .segments = &segments };
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const absent = try resolveBody(arena, output, .{ .present = false, .covered = &.{32} });
    try std.testing.expectEqual(@as(usize, 0), absent.len);

    const by_part = try resolveBody(arena, output, .{ .present = true, .covered = &.{37} });
    try std.testing.expectEqualSlices([]const u8, &.{"Feet"}, by_part);

    const miss = try resolveBody(arena, output, .{ .present = true, .covered = &.{99} });
    try std.testing.expectEqual(@as(usize, 0), miss.len);

    const by_role = try resolveBody(arena, output, .{ .present = true, .roles = &.{.hands} });
    try std.testing.expectEqualSlices([]const u8, &.{"Hands"}, by_role);

    const fallback_all = try resolveBody(arena, output, .{ .present = true });
    try std.testing.expectEqualSlices([]const u8, &.{ "Body", "Feet", "Hands" }, fallback_all);
}

test "mergeGroups: 保留调用方顺序并按需补缺" {
    const groups = try mergeGroups(std.testing.allocator, &.{ "A", "B" }, &.{ "B", "C", "A", "D" });
    defer std.testing.allocator.free(groups);
    try std.testing.expectEqual(@as(usize, 4), groups.len);
    for (groups, [_][]const u8{ "A", "B", "C", "D" }) |actual, expected| {
        try std.testing.expectEqualStrings(expected, actual);
    }
}
