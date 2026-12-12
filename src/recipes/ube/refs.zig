//! UBE 资产布局与默认路线片段：reference/output 的文件路径、默认 matcher/source/output。
//!
//! 这是「3BA → UBE」这一套资产布局的唯一真值，经 `ube` 模块以 `ube.refs` 再导出。
//! ref 根目录由调用方在 `Paths.init` 传入（Python 用 `"ref"`，CLI 用命令行参数），不依赖 CWD。

const std = @import("std");
const route = @import("converter").route;

/// 参考选择：字符串 `"<release>"` 显式选基线——reference = Release Body 三段、可渲染，
/// output 回落 reference，用于回归；其他字符串原样作为 Uni 变体在 ShapeData 下的精确目录名
/// （== NIF 形状名 == OSD/DataFolder 名）。
pub const Reference = []const u8;

/// 基线哨兵值：Windows 文件名不允许 `<`/`>`，故不可能是真实 Uni 目录名。
pub const release: Reference = "<release>";

/// 是否为 release 基线。
pub fn isRelease(reference: Reference) bool {
    return std.mem.eql(u8, reference, release);
}

/// 校验 Uni 参考的 `.nif` 在 `ref_root` 下存在；基线哨兵无操作。
pub fn validateReference(io: std.Io, allocator: std.mem.Allocator, ref_root: []const u8, reference: Reference) !void {
    if (isRelease(reference)) return;
    const nif = try std.fmt.allocPrint(allocator, "{s}\\UBE Conversion references\\CalienteTools\\Bodyslide\\ShapeData\\{s}\\{s}.nif", .{ ref_root, reference, reference });
    defer allocator.free(nif);
    var f = std.Io.Dir.cwd().openFile(io, nif, .{}) catch return error.InvalidReference;
    f.close(io);
}

/// 一次转换用到的全部参考资产路径 + 由这些路径拼出的路由段。
/// `init` 内部用 arena 持有字符串；`deinit` 一次性释放。
/// 段数组是本结构体的字段，Route 里的切片引用在本结构体存活期间始终有效。
pub const Paths = struct {
    arena: std.heap.ArenaAllocator,
    uni_name: []const u8,
    feet_nif: []const u8,
    feet_osd: []const u8,
    conv_nif: []const u8,
    conv_osd: []const u8,
    t3_ref: []const u8,
    release_segments: [3]route.Segment,
    uni_segments: [1]route.Segment,

    pub fn init(backing: std.mem.Allocator, io: std.Io, reference: Reference, ref_root: []const u8) !Paths {
        try validateReference(io, backing, ref_root, reference);
        return initUnchecked(backing, reference, ref_root);
    }

    /// 仅按布局拼出全部参考资产路径，不校验文件存在性（供增量状态指纹等只读元数据场景复用唯一真值）。
    pub fn initUnchecked(backing: std.mem.Allocator, reference: Reference, ref_root: []const u8) !Paths {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();

        const ube_shape_data = try std.fmt.allocPrint(a, "{s}\\UBE 2.0\\CalienteTools\\Bodyslide\\ShapeData", .{ref_root});
        const conversion_shape_data = try std.fmt.allocPrint(a, "{s}\\UBE Conversion references\\CalienteTools\\Bodyslide\\ShapeData", .{ref_root});
        const conversion_sliders = try std.fmt.allocPrint(a, "{s}\\UBE Conversion references\\CalienteTools\\Bodyslide\\RefTemplates\\UBE 2.0 TBD and 3BA conversion sliders", .{ref_root});

        const uni_name = if (isRelease(reference)) "UBE SE 2.0 Uni_String" else reference;
        const body_nif = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Body\\UBE SE 2.0 Release Body.nif", .{ube_shape_data});
        const body_osd = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Body\\UBE SE 2.0 Release Body.osd", .{ube_shape_data});
        const feet_nif = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Feet\\UBE SE 2.0 Release Feet.nif", .{ube_shape_data});
        const feet_osd = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Feet\\UBE SE 2.0 Release Feet.osd", .{ube_shape_data});
        const hands_nif = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Hands\\UBE SE 2.0 Release Hands.nif", .{ube_shape_data});
        const hands_osd = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Hands\\UBE SE 2.0 Release Hands.osd", .{ube_shape_data});

        const uni_nif = try std.fmt.allocPrint(a, "{s}\\{s}\\{s}.nif", .{ conversion_shape_data, uni_name, uni_name });
        const uni_osd = try std.fmt.allocPrint(a, "{s}\\{s}\\{s}.osd", .{ conversion_shape_data, uni_name, uni_name });
        const uni_osp = try std.fmt.allocPrint(a, "{s}\\{s}.osp", .{ conversion_sliders, uni_name });

        const conv_nif = try std.fmt.allocPrint(a, "{s}\\3BA to UBE 2.0\\3BA to UBE 2.0.nif", .{conversion_shape_data});
        const conv_osd = try std.fmt.allocPrint(a, "{s}\\3BA to UBE 2.0\\3BA to UBE 2.0.osd", .{conversion_shape_data});
        const t3_ref = try std.fmt.allocPrint(a, "{s}\\CBBE 3BA\\CalienteTools\\BodySlide\\ShapeData\\CBBE 3BA Reference\\CBBE 3BA Ref.nif", .{ref_root});

        return .{
            .arena = arena,
            .uni_name = uni_name,
            .feet_nif = feet_nif,
            .feet_osd = feet_osd,
            .conv_nif = conv_nif,
            .conv_osd = conv_osd,
            .t3_ref = t3_ref,
            .release_segments = .{
                .{ .id = "body", .role = .body, .partitions = &.{32}, .nif = body_nif, .shape = "BaseShape", .osd = body_osd, .data_folder = "UBE SE 2.0 Release Body" },
                .{
                    .id = "feet",
                    .role = .feet,
                    .partitions = &.{37},
                    .nif = feet_nif,
                    .shape = "Feet",
                    .osd = feet_osd,
                    .data_folder = "UBE SE 2.0 Release Feet",
                    .heel = .{ .primary = "HiHeelz_CBBE", .adjust = "HiHeelz_CBBE_to_UBE" },
                },
                .{ .id = "hands", .role = .hands, .partitions = &.{33}, .nif = hands_nif, .shape = "Hands", .osd = hands_osd, .data_folder = "UBE SE 2.0 Release Hands" },
            },
            .uni_segments = .{
                .{
                    .id = "unified",
                    .role = .body,
                    .partitions = &.{ 32, 33, 37 },
                    .nif = uni_nif,
                    .shape = uni_name,
                    .osd = uni_osd,
                    .sliders_osp = uni_osp,
                    .data_folder = uni_name,
                },
            },
        };
    }

    pub fn deinit(self: *Paths) void {
        self.arena.deinit();
    }
};

/// 3BA→UBE 路线工厂：按 reference 类型组装 reference / output 两套 Bundle。
/// 纯借用构造：不分配；切片引用 `paths` 的字段，`paths` 必须比 Route 活得久。
pub fn buildRoute(reference: Reference, paths: *const Paths) route.Route {
    const is_release = isRelease(reference);
    const corr = route.Correspondence{
        .nif = paths.conv_nif,
        .osd = paths.conv_osd,
        .extra_nif = paths.t3_ref,
    };

    const release_bundle = route.Bundle{
        .id = "ube_release",
        .kind = .renderable,
        .segments = &paths.release_segments,
        .correspondence = corr,
    };
    const uni_bundle = route.Bundle{
        .id = paths.uni_name,
        .kind = .reference_only,
        .segments = &paths.uni_segments,
        .correspondence = corr,
        .heel = .{
            .feet_nif = paths.feet_nif,
            .feet_osd = paths.feet_osd,
            .heel = .{ .primary = "HiHeelz_CBBE", .adjust = "HiHeelz_CBBE_to_UBE" },
        },
    };

    return .{
        .reference = if (is_release) release_bundle else uni_bundle,
        .output_bundle = if (is_release) null else release_bundle,
        .matcher = .{
            .needle = "actors/character/female/female",
            .part_tokens = &.{ "body", "hands", "feet" },
        },
        .source = .{
            .body_part_fallback_tokens = &.{"femalebody"},
            .etc_token = "etc",
            .extra_removal = .{ .shape_names = &.{ "3BA_Vagina", "3BA_Anus" } },
        },
        .output = .{
            .zap_name = "HideBody",
            .output_path_root = "meshes\\!UBE",
            .slider_groups = &.{ "UBE", "UBE Female" },
        },
    };
}
