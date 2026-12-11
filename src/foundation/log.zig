//! 结构化日志：级别过滤 + 作用域，统一写 stderr（经 std.debug.print）。
//! 只依赖 `std`。
//!
//! 级别（由低到高）：debug < info < warn < err < none。
//! 阈值通过 `setLevel` 在运行时调整（默认 info）。转换当前是单线程批处理，
//! 阈值用模块级变量承载；若未来并行化，需改成调用方持有的 Logger 实例或原子变量。

const std = @import("std");
const sync = @import("sync.zig");

pub const Level = enum(u8) {
    debug = 0,
    info = 1,
    warn = 2,
    err = 3,
    none = 4,
};

var level = std.atomic.Value(u8).init(@backingInt(Level.info));
var emit_mu: sync.Mutex = .{};

pub fn setLevel(l: Level) void {
    level.store(@backingInt(l), .release);
}

pub fn getLevel() Level {
    return @fromBackingInt(@intCast(level.load(.acquire)));
}

fn tag(l: Level) []const u8 {
    return switch (l) {
        .debug => "DEBUG",
        .info => "INFO",
        .warn => "WARN",
        .err => "ERROR",
        .none => unreachable,
    };
}

fn emit(l: Level, comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    if (@backingInt(l) < level.load(.acquire)) return;
    emit_mu.lock();
    defer emit_mu.unlock();
    std.debug.print("[{s}:{s}] " ++ fmt ++ "\n", .{ tag(l), scope } ++ args);
}

pub fn debug(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    emit(.debug, scope, fmt, args);
}

pub fn info(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    emit(.info, scope, fmt, args);
}

pub fn warn(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    emit(.warn, scope, fmt, args);
}

pub fn err(comptime scope: []const u8, comptime fmt: []const u8, args: anytype) void {
    emit(.err, scope, fmt, args);
}

test "foundation.log: level get/set roundtrip" {
    const prev = getLevel();
    defer setLevel(prev);
    setLevel(.warn);
    try std.testing.expectEqual(Level.warn, getLevel());
}
