const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const nanoflann_c = b.addTranslateC(.{
        .root_source_file = b.path("cabi/nanoflann_c.h"),
        .target = target,
        .optimize = optimize,
    });
    nanoflann_c.addIncludePath(b.path("cabi"));

    const nanoflann = b.addModule("nanoflann", .{
        .root_source_file = b.path("nanoflann.zig"),
        .target = target,
        .optimize = optimize,
        .link_libcpp = true,
    });
    nanoflann.addImport("nanoflann_c", nanoflann_c.createModule());
    nanoflann.addIncludePath(b.path("nanoflann/include"));
    nanoflann.addCSourceFiles(.{
        .root = b.path("."),
        .files = &.{"cabi/nanoflann_c.cpp"},
        .flags = &.{ "-std=c++17", "-ffp-contract=off", "-DNANOFLANN_FIRST_MATCH" },
    });

    const tests = b.addTest(.{ .root_module = nanoflann });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run nanoflann Zig wrapper tests");
    test_step.dependOn(&run_tests.step);
}
