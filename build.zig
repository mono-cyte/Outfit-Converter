const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // 子项目依赖：NIF 读写（nifly）与最近邻（nanoflann）。
    const nifly_zig = b.dependency("nifly_zig", .{ .target = target, .optimize = optimize });
    const nanoflann_zig = b.dependency("nanoflann_zig", .{ .target = target, .optimize = optimize });
    // 外部 XML / TOML / CLI / Regex 依赖。
    const xml_dep = b.dependency("xml", .{ .target = target, .optimize = optimize });
    const toml_dep = b.dependency("toml", .{ .target = target, .optimize = optimize });
    const clap_dep = b.dependency("clap", .{ .target = target, .optimize = optimize });
    const regex_dep = b.dependency("regex", .{ .target = target, .optimize = optimize });

    // 纯基础层：零业务概念，只依赖 std 与通用正则引擎（fs / vec / text / path / log / sync / regex）。
    const foundation_imports = [_]std.Build.Module.Import{
        .{ .name = "regex", .module = regex_dep.module("regex") },
    };
    const foundation_mod = b.addModule("foundation", .{
        .root_source_file = b.path("src/foundation/foundation.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &foundation_imports,
    });
    // 中立共享协议模块：仅含 discover / recipes / converter 共享领域契约（不含体型字面量）。
    const common_mod = b.addModule("common", .{
        .root_source_file = b.path("src/common/common.zig"),
        .target = target,
        .optimize = optimize,
    });

    // NIF 原地读写：SkyrimNIF 与 bodytri（纯 Zig，不依赖 nifly）。
    const nifcore_mod = b.addModule("nifcore", .{
        .root_source_file = b.path("src/nifcore/nifcore.zig"),
        .target = target,
        .optimize = optimize,
    });

    const osp_read_mod = b.createModule(.{
        .root_source_file = b.path("src/bodyslide/osp_read.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "xml", .module = xml_dep.module("xml") },
            .{ .name = "common", .module = common_mod },
        },
    });
    const ref_catalog_imports = [_]std.Build.Module.Import{
        .{ .name = "xml", .module = xml_dep.module("xml") },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
    };
    const ref_catalog_mod = b.createModule(.{
        .root_source_file = b.path("src/bodyslide/ref_catalog.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &ref_catalog_imports,
    });

    // converter 及其测试根共享的 import：新增依赖只改这一处。
    const core_imports = [_]std.Build.Module.Import{
        .{ .name = "osp_read", .module = osp_read_mod },
        .{ .name = "nifcore", .module = nifcore_mod },
        .{ .name = "nifly", .module = nifly_zig.module("nifly") },
        .{ .name = "nanoflann", .module = nanoflann_zig.module("nanoflann") },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
        .{ .name = "xml", .module = xml_dep.module("xml") },
    };
    const converter_mod = b.createModule(.{
        .root_source_file = b.path("src/converter/converter.zig"),
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
        .imports = &core_imports,
    });
    // discover 及其测试根只依赖中立读取与基础层。
    const discover_imports = [_]std.Build.Module.Import{
        .{ .name = "osp_read", .module = osp_read_mod },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
    };
    const discover_mod = b.createModule(.{
        .root_source_file = b.path("src/discover/discover.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &discover_imports,
    });

    const recipe_plan_imports = [_]std.Build.Module.Import{
        .{ .name = "converter", .module = converter_mod },
        .{ .name = "discover", .module = discover_mod },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
    };
    const recipe_plan_mod = b.createModule(.{
        .root_source_file = b.path("src/recipes/plan.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &recipe_plan_imports,
    });

    const recipe_imports = [_]std.Build.Module.Import{
        .{ .name = "recipe_plan", .module = recipe_plan_mod },
        .{ .name = "converter", .module = converter_mod },
        .{ .name = "discover", .module = discover_mod },
        .{ .name = "ref_catalog", .module = ref_catalog_mod },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
    };
    const ba3_mod = b.createModule(.{
        .root_source_file = b.path("src/recipes/ba3/model.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &recipe_imports,
    });
    const ube_mod = b.createModule(.{
        .root_source_file = b.path("src/recipes/ube/model.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &recipe_imports,
    });

    // 两个 Python 扩展（ZyPy）：按路线独立编译，互不依赖。
    addPythonExtension(b, .{
        .name = "Outfit3baToUBE",
        .root_source = "app/bindings/3ba2ube.zig",
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ube", .module = ube_mod },
            .{ .name = "foundation", .module = foundation_mod },
        },
    });
    addPythonExtension(b, .{
        .name = "OutfitTo3ba",
        .root_source = "app/bindings/outfit23ba.zig",
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ba3", .module = ba3_mod },
        },
    });

    // 诊断工具：只跑 Converter.init，验证某个 reference 变体能否通过参考链校验。
    {
        const variant = b.option([]const u8, "variant", "reference variant: exact Uni dir name or <release>; omit for release baseline") orelse "";
        const opts = b.addOptions();
        opts.addOption([]const u8, "variant", variant);
        const smoke_mod = b.createModule(.{
            .root_source_file = b.path("tools/uni_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .link_libcpp = true,
            .imports = &.{
                .{ .name = "converter", .module = converter_mod },
                .{ .name = "ube", .module = ube_mod },
            },
        });
        smoke_mod.addOptions("build_options", opts);
        const smoke = b.addExecutable(.{ .name = "uni-smoke", .root_module = smoke_mod });
        b.step("smoke", "验证 reference 变体的 Converter.init（打印 buildReference 的 mean/max）").dependOn(&b.addRunArtifact(smoke).step);
    }

    const ube_cli_imports = [_]std.Build.Module.Import{
        .{ .name = "ube", .module = ube_mod },
        .{ .name = "discover", .module = discover_mod },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
        .{ .name = "toml", .module = toml_dep.module("toml") },
        .{ .name = "clap", .module = clap_dep.module("clap") },
    };
    const ba3_cli_imports = [_]std.Build.Module.Import{
        .{ .name = "ba3", .module = ba3_mod },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
        .{ .name = "toml", .module = toml_dep.module("toml") },
        .{ .name = "clap", .module = clap_dep.module("clap") },
    };
    const app_test_imports = [_]std.Build.Module.Import{
        .{ .name = "ube", .module = ube_mod },
        .{ .name = "ba3", .module = ba3_mod },
        .{ .name = "discover", .module = discover_mod },
        .{ .name = "common", .module = common_mod },
        .{ .name = "foundation", .module = foundation_mod },
        .{ .name = "toml", .module = toml_dep.module("toml") },
        .{ .name = "clap", .module = clap_dep.module("clap") },
    };
    addInstalledExe(b, target, optimize, "outfit2ube", "app/main_ube.zig", &ube_cli_imports);
    addInstalledExe(b, target, optimize, "outfit23ba", "app/main_ba3.zig", &ba3_cli_imports);
    addInstalledExe(b, target, optimize, "nif-dump", "tools/nif_dump.zig", &.{
        .{ .name = "nifcore", .module = nifcore_mod },
        .{ .name = "nifly", .module = nifly_zig.module("nifly") },
    });
    addInstalledExe(b, target, optimize, "nif-diff", "tools/nif_diff.zig", &.{
        .{ .name = "nifly", .module = nifly_zig.module("nifly") },
    });

    // 纯内存回归测试：显式测试根覆盖 foundation / nifcore / bodyslide / converter / discover / recipes / app。
    const test_step = b.step("test", "运行全仓纯内存回归测试");
    addTestRoot(b, test_step, target, optimize, "src/foundation/tests.zig", &foundation_imports, false);
    addTestRoot(b, test_step, target, optimize, "src/nifcore/tests.zig", &.{}, false);
    addTestRoot(b, test_step, target, optimize, "src/bodyslide/tests.zig", &ref_catalog_imports, false);
    addTestRoot(b, test_step, target, optimize, "src/converter/tests.zig", &core_imports, true);
    addTestRoot(b, test_step, target, optimize, "src/discover/tests.zig", &discover_imports, false);
    addTestRoot(b, test_step, target, optimize, "src/recipes/plan.zig", &recipe_plan_imports, true);
    addTestRoot(b, test_step, target, optimize, "app/tests.zig", &app_test_imports, true);
    addTestRoot(b, test_step, target, optimize, "src/recipes/ube/model.zig", &recipe_imports, true);
    addTestRoot(b, test_step, target, optimize, "src/recipes/ba3/model.zig", &recipe_imports, true);

    // 格式化检查与统一验收门禁（zig build fmt-check / zig build check）。
    const fmt_check = b.addFmt(.{
        .paths = &.{ b.path("src"), b.path("app"), b.path("tools"), b.path("build.zig") },
        .check = true,
    });
    const fmt_step = b.step("fmt-check", "检查 Zig 源码格式规范");
    fmt_step.dependOn(&fmt_check.step);

    const check_step = b.step("check", "执行格式检查与全量回归测试");
    check_step.dependOn(fmt_step);
    check_step.dependOn(test_step);
}

fn addInstalledExe(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    name: []const u8,
    root: []const u8,
    imports: []const std.Build.Module.Import,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
        .imports = imports,
    });
    b.installArtifact(b.addExecutable(.{ .name = name, .root_module = mod }));
}

/// 注册一个测试根：创建模块、添加测试、挂到 test step。
fn addTestRoot(
    b: *std.Build,
    step: *std.Build.Step,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    root: []const u8,
    imports: []const std.Build.Module.Import,
    link_libcpp: bool,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path(root),
        .target = target,
        .optimize = optimize,
        .link_libcpp = link_libcpp,
        .imports = imports,
    });
    const tests = b.addTest(.{ .root_module = mod });
    step.dependOn(&b.addRunArtifact(tests).step);
}

const PythonExtension = struct {
    name: []const u8,
    root_source: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: []const std.Build.Module.Import,
};

/// 注册一个 ZyPy 扩展：产物是 `zig-out/python/<name>.pyd` + `<name>.pyi`。
/// abi3 = "3.13" 表示产物兼容 Python 3.13+（本机 Python 3.14 可直接加载）。
fn addPythonExtension(b: *std.Build, options: PythonExtension) void {
    const zypy = @import("zypy");
    const extension = zypy.addExtension(b, .{
        .name = options.name,
        .root_source_file = b.path(options.root_source),
        .target = options.target,
        .optimize = options.optimize,
        .abi3 = "3.13",
    });
    const root = extension.root_module;
    root.link_libcpp = true;
    for (options.imports) |item| root.addImport(item.name, item.module);
}
