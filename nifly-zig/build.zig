const std = @import("std");

// nifly-zig: Zig wrapper (+ C ABI shim) around the vendored nifly C++ library.
// Usage from another package:
//   const nifly = b.dependency("nifly_zig", .{ .target = target, .optimize = optimize });
//   mod.addImport("nifly", nifly.module("nifly"));

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // C 头文件翻译：Zig 0.17 已移除 @cImport，改用 translate-c 生成的模块
    const nifly_c = b.addTranslateC(.{
        .root_source_file = b.path("cabi/nifly_c.h"),
        .target = target,
        .optimize = optimize,
    });
    nifly_c.addIncludePath(b.path("cabi"));

    // 对外模块：Zig 包装 + C ABI 垫片 + vendored C++ 源码
    const nifly = b.addModule("nifly", .{
        .root_source_file = b.path("nifly.zig"),
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
    });
    nifly.addImport("nifly_c", nifly_c.createModule());
    // external 必须在 include 之前：BasicTypes.hpp 用 "half.hpp" 引用它
    nifly.addIncludePath(b.path("nifly/external"));
    nifly.addIncludePath(b.path("nifly/include"));
    nifly.addCSourceFiles(.{
        .root = b.path("."),
        // nifly submodule pinned to commit 68bb80893a65b1f17393bb21c9ad803add2594d8 (GPL-3.0)
        .files = &.{
            "cabi/nifly_c.cpp",
            "nifly/src/Animation.cpp",
            "nifly/src/BasicTypes.cpp",
            "nifly/src/bhk.cpp",
            "nifly/src/ExtraData.cpp",
            "nifly/src/Factory.cpp",
            "nifly/src/Geometry.cpp",
            "nifly/src/NifFile.cpp",
            "nifly/src/NifUtil.cpp",
            "nifly/src/Nodes.cpp",
            "nifly/src/Objects.cpp",
            "nifly/src/Object3d.cpp",
            "nifly/src/Particles.cpp",
            "nifly/src/Shaders.cpp",
            "nifly/src/Skin.cpp",
        },
        .flags = &.{ "-std=c++17", "-ffp-contract=off", "-Wno-deprecated-literal-operator" },
    });

    // 子项目自测：zig build test（NIFLY_TEST_NIF 指向真实 NIF 时会跑冒烟用例）
    const tests = b.addTest(.{ .root_module = nifly });
    const run_tests = b.addRunArtifact(tests);
    // 冒烟用例读取环境变量，禁用结果缓存
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run nifly tests");
    test_step.dependOn(&run_tests.step);
}
