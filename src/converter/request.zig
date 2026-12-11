//! Per-conversion request values shared by the public facade and pipeline stages.

const std = @import("std");
const common = @import("common");
const geometry = @import("algos/geometry.zig");

pub const GeometryPolicy = struct {
    min_gap: f64 = 0.1,
    float_threshold: f64 = geometry.DEFAULT_FLOAT_THRESHOLD,
    /// Finite strength parameter; positive values enable per-slider clipping-fix.
    fix_clipping: f64 = 0.0,
};

/// Per-conversion caller configuration.
pub const ConvertOptions = struct {
    input: Input,
    output: Output,
    geometry: GeometryPolicy = .{},

    pub const Input = struct {
        src_nif: []const u8,
        source_osp: ?[]const u8 = null,
        source_set: ?[]const u8 = null,
    };

    pub const Output = struct {
        identity: common.OutputIdentity,
        bs_root: []const u8,
        group: []const []const u8 = &.{},
        group_file: []const u8,
    };
};

test "GeometryPolicy defaults match expected baseline" {
    const defaults = GeometryPolicy{};
    try std.testing.expectEqual(@as(f64, 0.1), defaults.min_gap);
    try std.testing.expectEqual(geometry.DEFAULT_FLOAT_THRESHOLD, defaults.float_threshold);
    try std.testing.expectEqual(@as(f64, 0.0), defaults.fix_clipping);
    try std.testing.expectEqual(@as(f64, 25.0), (GeometryPolicy{ .fix_clipping = 25.0 }).fix_clipping);
}
