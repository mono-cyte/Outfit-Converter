//! 无身形装备 → 3BA 的资产布局：参考路径、Route 组装与输出身份派生（纯数据，不执行转换）。
//!
//! 目标是 3BA：
//!   - 目标部件：3BA body（SE 3BBB Body Amazing）+ CBBE hands/feet（3BA 包本身不带，取自 CBBE 基础包）。
//!   - 对应关系 R = CBBE Body；CBBE→3BA 的形变 OSD 首次运行时由 `correspondence.zig` 懒生成并缓存到 `<ref_root>\CBBE to 3BA.osd`。
//!   - 无内嵌身体的纯铠甲走 correspondence.extra_nif 兜底，仍能贴合 + 获得滑块。

const std = @import("std");
const converter_mod = @import("converter");
const discover = @import("discover");
const re = @import("foundation").regex;
const recipe_plan = @import("recipe_plan");

const route = converter_mod.route;

// ------------------------------------------------------------------ 资产布局

/// 一次转换用到的全部参考资产路径 + 由这些路径拼出的三段参考。
/// `init` 内部用 arena 持有字符串；`deinit` 一次性释放。
/// 段数组是本结构体的字段，Route 里的切片在本结构体存活期间始终有效。
pub const Paths = struct {
    arena: std.heap.ArenaAllocator,
    cbbe_body_nif: []const u8,
    conv_osd: []const u8,
    body_nif: []const u8,
    segments: [3]route.Segment,

    /// 参考路径全部从 ref_root 拼出（CBBE 与 CBBE 3BA 两个资产包都必须存在）。
    pub fn init(backing: std.mem.Allocator, ref_root: []const u8) !Paths {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();

        const cbbe_shape = try std.fmt.allocPrint(a, "{s}\\CBBE\\CalienteTools\\BodySlide\\ShapeData\\CBBE", .{ref_root});
        const c3ba_shape = try std.fmt.allocPrint(a, "{s}\\CBBE 3BA\\CalienteTools\\BodySlide\\ShapeData\\SE 3BBB Amazing", .{ref_root});
        const body_nif = try std.fmt.allocPrint(a, "{s}\\SE 3BBB Body Amazing.nif", .{c3ba_shape});
        const body_osd = try std.fmt.allocPrint(a, "{s}\\SE 3BBB Body Amazing.osd", .{c3ba_shape});
        const hands_nif = try std.fmt.allocPrint(a, "{s}\\CBBE Hands.nif", .{cbbe_shape});
        const hands_osd = try std.fmt.allocPrint(a, "{s}\\CBBE Hands.osd", .{cbbe_shape});
        const feet_nif = try std.fmt.allocPrint(a, "{s}\\CBBE Feet.nif", .{cbbe_shape});
        const feet_osd = try std.fmt.allocPrint(a, "{s}\\CBBE Feet.osd", .{cbbe_shape});
        const cbbe_body_nif = try std.fmt.allocPrint(a, "{s}\\CBBE Body.nif", .{cbbe_shape});
        const conv_osd = try std.fmt.allocPrint(a, "{s}\\CBBE to 3BA.osd", .{ref_root});

        return .{
            .arena = arena,
            .cbbe_body_nif = cbbe_body_nif,
            .conv_osd = conv_osd,
            .body_nif = body_nif,
            .segments = .{
                .{ .id = "body", .role = .body, .partitions = &.{32}, .nif = body_nif, .osd = body_osd },
                .{ .id = "feet", .role = .feet, .partitions = &.{37}, .nif = feet_nif, .osd = feet_osd },
                .{ .id = "hands", .role = .hands, .partitions = &.{33}, .nif = hands_nif, .osd = hands_osd },
            },
        };
    }

    pub fn deinit(self: *Paths) void {
        self.arena.deinit();
    }
};

/// 无身形装备 → 3BA 路线：一次填完 Route 的全部数据。
/// 纯借用构造：不分配；切片引用 `paths` 的字段，`paths` 必须比 Route 活得久。
pub fn buildRoute(paths: *const Paths) route.Route {
    return .{
        .reference = .{
            .id = "cbb_3ba",
            .kind = .renderable,
            .segments = &paths.segments,
            .correspondence = .{
                .nif = paths.cbbe_body_nif,
                .osd = paths.conv_osd,
                .extra_nif = paths.cbbe_body_nif,
            },
        },
        .output_bundle = null,
        .matcher = .{
            .needle = "actors/character/female/female",
            .part_tokens = &.{ "body", "hands", "feet" },
        },
        .source = .{
            .body_part_fallback_tokens = &.{"femalebody"},
            .etc_token = "etc",
        },
        .output = .{
            .zap_name = "HideBody",
            .output_path_root = "meshes\\",
            .slider_groups = &.{"CBBE"},
        },
    };
}

// ------------------------------------------------------------------ 命名（调用者定义）

/// 剥掉尾部的 " (CBBE)" / " (UBE)" / " (3BA)" / " (BHUNP)" / " (TBD)" / " (UNP)" 后缀。
fn stripBodySuffix(s: []const u8) []const u8 {
    return re.stripSuffix(" \\((?:CBBE|UBE|3BA|BHUNP|TBD|UNP)\\)$", .sensitive, s);
}

/// 把 outfit / 目录名改为 "{s} (3BA)"（先剥掉首尾空白与已存在的体型后缀）。
fn renameTo3ba(allocator: std.mem.Allocator, s: []const u8) ![]u8 {
    const trimmed = std.mem.trim(u8, s, " \t\r\n");
    const stripped = std.mem.trimEnd(u8, stripBodySuffix(trimmed), " \t\r\n");
    return std.fmt.allocPrint(allocator, "{s} (3BA)", .{stripped});
}

/// OSP 命名：先取默认身份，再改 outfit 名 / 目录名（base 无 `!` 前缀，保持原样）。
pub fn myOsp(allocator: std.mem.Allocator, r: *const discover.OspRef) !recipe_plan.naming.OutputIdentity {
    var id = try recipe_plan.naming.defaultOsp(allocator, r);
    id.outfit_name = try renameTo3ba(allocator, id.outfit_name);
    id.data_folder = try renameTo3ba(allocator, id.data_folder);
    return id;
}

/// ESP 命名：先取默认身份，再改 outfit 名（目录名 = outfit 名）。
pub fn myEsp(allocator: std.mem.Allocator, r: *const discover.EspRef) !recipe_plan.naming.OutputIdentity {
    var id = try recipe_plan.naming.defaultEsp(allocator, r);
    id.outfit_name = try renameTo3ba(allocator, id.outfit_name);
    id.data_folder = id.outfit_name;
    return id;
}
