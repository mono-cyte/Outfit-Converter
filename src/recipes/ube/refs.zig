//! UBE 资产布局与默认路线片段：reference/output 的文件路径、默认 matcher/source/output。
//!
//! 这是「3BA → UBE」这一套资产布局的唯一真值，经 `ube` 模块以 `ube.refs` 再导出。
//! ref 根目录由调用方在 `Paths.init` 传入（Python 用 `"ref"`，CLI 用命令行参数），不依赖 CWD。
//!
//! 非 `<release>` 参考不再硬编码固定子目录或「目录名 == NIF 形状名 == OSD 名」假设，
//! 而是通过 `ref_catalog` 动态扫描 `<ref_root>\UBE Conversion references\CalienteTools\Bodyslide`
//! 下的 `RefTemplates\*.xml` 与全部 `.osp`（含用户自定义、新增、改名参考），从 OSP 元数据直接读取真实路径与形状名。

const std = @import("std");
const log = @import("foundation").log;
const ref_catalog = @import("ref_catalog");
const route = @import("converter").route;

/// 参考选择：字符串 `"<release>"` 显式选基线——reference = Release Body 三段、可渲染，
/// output 回落 reference，用于回归；其他字符串作为参考名在 `UBE Conversion references`
/// 中按 BodySlide 协议动态解析（支持 Template 显示名、SliderSet 名、OSP 文件名、DataFolder、Shape 名）。
pub const Reference = []const u8;

/// 基线哨兵值：Windows 文件名不允许 `<`/`>`，故不可能是真实 BodySlide 参考名。
pub const release: Reference = "<release>";

/// 是否为 release 基线。
pub fn isRelease(reference: Reference) bool {
    return std.mem.eql(u8, reference, release);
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

    /// 按 `reference` 解析全套参考路径：
    /// - `"<release>"`：直接拼出 Release Body/Feet/Hands 与对应关系路径（不扫描 Conversion references）。
    /// - 其他名称：动态扫描 `<ref_root>\UBE Conversion references\CalienteTools\Bodyslide` 并解析真实 NIF/OSD/OSP/Shape；
    ///   找不到有效参考或 NIF 缺失时返回 `error.InvalidReference`。
    pub fn init(backing: std.mem.Allocator, io: std.Io, reference: Reference, ref_root: []const u8) !Paths {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();

        const ube_shape_data = try std.fmt.allocPrint(a, "{s}\\UBE 2.0\\CalienteTools\\Bodyslide\\ShapeData", .{ref_root});
        const conversion_bs = try std.fmt.allocPrint(a, "{s}\\UBE Conversion references\\CalienteTools\\Bodyslide", .{ref_root});
        const conversion_shape_data = try std.fmt.allocPrint(a, "{s}\\ShapeData", .{conversion_bs});

        const body_nif = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Body\\UBE SE 2.0 Release Body.nif", .{ube_shape_data});
        const body_osd = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Body\\UBE SE 2.0 Release Body.osd", .{ube_shape_data});
        const feet_nif = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Feet\\UBE SE 2.0 Release Feet.nif", .{ube_shape_data});
        const feet_osd = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Feet\\UBE SE 2.0 Release Feet.osd", .{ube_shape_data});
        const hands_nif = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Hands\\UBE SE 2.0 Release Hands.nif", .{ube_shape_data});
        const hands_osd = try std.fmt.allocPrint(a, "{s}\\UBE SE 2.0 Release Hands\\UBE SE 2.0 Release Hands.osd", .{ube_shape_data});

        const conv_nif = try std.fmt.allocPrint(a, "{s}\\3BA to UBE 2.0\\3BA to UBE 2.0.nif", .{conversion_shape_data});
        const conv_osd = try std.fmt.allocPrint(a, "{s}\\3BA to UBE 2.0\\3BA to UBE 2.0.osd", .{conversion_shape_data});
        const t3_ref = try std.fmt.allocPrint(a, "{s}\\CBBE 3BA\\CalienteTools\\BodySlide\\ShapeData\\CBBE 3BA Reference\\CBBE 3BA Ref.nif", .{ref_root});

        var uni_name: []const u8 = release;
        var uni_seg = route.Segment{
            .id = "unified",
            .role = .body,
            .partitions = &.{ 32, 33, 37 },
            .nif = "",
        };

        if (!isRelease(reference)) {
            const resolved = try ref_catalog.resolve(a, io, conversion_bs, reference);
            uni_name = resolved.id;
            uni_seg = .{
                .id = "unified",
                .role = .body,
                .partitions = &.{ 32, 33, 37 },
                .nif = resolved.nif,
                .shape = resolved.shape,
                .osd = resolved.osd,
                .sliders_osp = resolved.osp,
                .sliders_set = resolved.slider_set,
                .data_folder = if (resolved.data_folder.len > 0) resolved.data_folder else null,
            };
        }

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
            .uni_segments = .{uni_seg},
        };
    }

    pub fn deinit(self: *Paths) void {
        self.arena.deinit();
    }
};

/// 诊断提示：当 `Paths.init` 返回 `error.InvalidReference` 时，列出在 `UBE Conversion references` 下实际扫描到的可用参考名。
pub fn logInvalidReferenceHint(allocator: std.mem.Allocator, io: std.Io, ref_root: []const u8, missing: Reference) void {
    const conversion_bs = std.fmt.allocPrint(allocator, "{s}\\UBE Conversion references\\CalienteTools\\Bodyslide", .{ref_root}) catch return;
    defer allocator.free(conversion_bs);

    var cat = ref_catalog.Catalog.scan(allocator, io, conversion_bs) catch return;
    defer cat.deinit();
    const names = cat.availableNames(allocator, io) catch return;
    defer {
        for (names) |n| allocator.free(n);
        allocator.free(names);
    }
    if (names.len == 0) {
        log.warn("ref", "reference '{s}' not found: no valid references discovered under {s}", .{ missing, conversion_bs });
        return;
    }

    var joined: std.ArrayList(u8) = .empty;
    defer joined.deinit(allocator);
    for (names, 0..) |n, i| {
        if (i > 0) joined.appendSlice(allocator, ", ") catch return;
        joined.appendSlice(allocator, n) catch return;
    }
    log.warn("ref", "reference '{s}' not found under {s}; discovered: {s}", .{ missing, conversion_bs, joined.items });
}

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
