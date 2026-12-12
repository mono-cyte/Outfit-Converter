//! Route-agnostic TOML workspace path resolution, mod directory discovery, regex filtering, and error formatting.

const std = @import("std");
const toml = @import("toml");
const foundation = @import("foundation");
const ffs = foundation.fs;
const fpath = foundation.path;
const log = foundation.log;
const re = foundation.regex;
const text = foundation.text;

pub const RawPaths = struct {
    ref: []const u8 = "ref",
    mods: []const u8 = "mods",
    out: []const u8 = "out",
    recipes: []const u8 = "recipes",
    include: []const []const u8 = &.{},
    exclude: []const []const u8 = &.{},
};

pub const PathOverrides = struct {
    ref_root: ?[]const u8 = null,
    mods_root: ?[]const u8 = null,
    out_dir: ?[]const u8 = null,
};

pub const ResolvedPaths = struct {
    config_path: []const u8,
    ref_root: []const u8,
    mods_root: []const u8,
    out_dir: []const u8,
    recipes_dir: []const u8,
};

pub fn resolvePaths(
    a: std.mem.Allocator,
    config_path: []const u8,
    raw: RawPaths,
    overrides: PathOverrides,
) !ResolvedPaths {
    try validateRegexList(a, config_path, "[paths].include", raw.include);
    try validateRegexList(a, config_path, "[paths].exclude", raw.exclude);
    const config_dir = fpath.dirName(config_path);
    return .{
        .config_path = try a.dupe(u8, config_path),
        .ref_root = if (overrides.ref_root) |p| try a.dupe(u8, trimPath(p)) else try resolveFromConfigDir(a, config_dir, raw.ref),
        .mods_root = if (overrides.mods_root) |p| try a.dupe(u8, trimPath(p)) else try resolveFromConfigDir(a, config_dir, raw.mods),
        .out_dir = if (overrides.out_dir) |p| try a.dupe(u8, trimPath(p)) else try resolveFromConfigDir(a, config_dir, raw.out),
        .recipes_dir = try resolveFromConfigDir(a, config_dir, raw.recipes),
    };
}

pub fn validateRegexList(a: std.mem.Allocator, config_path: []const u8, field: []const u8, patterns: []const []const u8) !void {
    for (patterns) |pat| {
        re.validateWithMode(a, pat, .ignore_case) catch |err| {
            log.err("config", "{s} ({s}): invalid regex \"{s}\" ({s})", .{ config_path, field, pat, @errorName(err) });
            return error.InvalidRegex;
        };
    }
}

pub fn discoverModDirs(
    a: std.mem.Allocator,
    io: std.Io,
    mods_root: []const u8,
    includes: []const []const u8,
    excludes: []const []const u8,
) ![]const []const u8 {
    var dir = std.Io.Dir.cwd().openDir(io, mods_root, .{ .iterate = true }) catch |err| {
        log.err("workspace", "Cannot open mods directory \"{s}\": {s}", .{ mods_root, @errorName(err) });
        return err;
    };
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        if (!isSelectedDir(entry.name, includes, excludes)) continue;
        try names.append(a, try a.dupe(u8, entry.name));
    }

    std.sort.heap([]const u8, names.items, {}, struct {
        fn lessThan(_: void, lhs: []const u8, rhs: []const u8) bool {
            const ord = std.ascii.orderIgnoreCase(lhs, rhs);
            if (ord != .eq) return ord == .lt;
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.lessThan);

    return names.toOwnedSlice(a);
}

fn matchesAnyIgnoreCase(name: []const u8, patterns: []const []const u8) bool {
    for (patterns) |pat| {
        if (re.isMatchIgnoreCase(pat, name) catch false) return true;
    }
    return false;
}

pub fn isSelectedDir(name: []const u8, includes: []const []const u8, excludes: []const []const u8) bool {
    if (name.len == 0) return false;
    if (re.isMatchIgnoreCase("^(?:\\.|\\[(?:ube|3ba)\\] )", name) catch false) return false;
    if (includes.len > 0 and !matchesAnyIgnoreCase(name, includes)) return false;
    return !matchesAnyIgnoreCase(name, excludes);
}

/// Case-insensitive recipe lookup + orphan recipe detector over `recipes/*.toml`.
pub const RecipeIndex = struct {
    recipes_dir: []const u8,
    files: []const []const u8,
    by_stem: std.StringHashMap([]const u8),
    used: std.StringHashMap(void),

    pub fn init(a: std.mem.Allocator, io: std.Io, recipes_dir: []const u8) !RecipeIndex {
        const files = try ffs.listDirFiles(a, io, recipes_dir, ".toml");
        var by_stem = std.StringHashMap([]const u8).init(a);
        for (files) |fname| {
            const stem = fname[0 .. fname.len - ".toml".len];
            try by_stem.put(try text.toLowerAscii(a, stem), fname);
        }
        return .{
            .recipes_dir = recipes_dir,
            .files = files,
            .by_stem = by_stem,
            .used = std.StringHashMap(void).init(a),
        };
    }

    pub fn matchForMod(self: *RecipeIndex, a: std.mem.Allocator, mod_name: []const u8) !?[]u8 {
        const lower = try text.toLowerAscii(a, mod_name);
        const fname = self.by_stem.get(lower) orelse return null;
        try self.used.put(lower, {});
        return try fpath.pathJoin(a, &.{ self.recipes_dir, fname });
    }

    pub fn collectOrphans(self: *const RecipeIndex, a: std.mem.Allocator) ![]const []const u8 {
        var orphans: std.ArrayList([]const u8) = .empty;
        for (self.files) |fname| {
            const stem = fname[0 .. fname.len - ".toml".len];
            if (!self.used.contains(try text.toLowerAscii(a, stem))) {
                try orphans.append(a, fname);
            }
        }
        return orphans.toOwnedSlice(a);
    }
};

/// Select mods matching any case-insensitive regex filter (or all mods if `filters` is empty).
/// Fails fast on invalid regex or zero-match filter.
pub fn selectMods(
    allocator: std.mem.Allocator,
    all_mods: anytype,
    filters: []const []const u8,
) ![]const usize {
    if (filters.len == 0) {
        const all = try allocator.alloc(usize, all_mods.len);
        for (all, 0..) |*slot, i| slot.* = i;
        return all;
    }

    const picked = try allocator.alloc(bool, all_mods.len);
    defer allocator.free(picked);
    @memset(picked, false);

    for (filters) |filter| {
        re.validateWithMode(allocator, filter, .ignore_case) catch |err| {
            log.err("workspace", "Invalid filter regex \"{s}\": {s}", .{ filter, @errorName(err) });
            return error.InvalidRegex;
        };
        var matched_any = false;
        for (all_mods, 0..) |m, idx| {
            if (try re.isMatchIgnoreCase(filter, m.name)) {
                picked[idx] = true;
                matched_any = true;
            }
        }
        if (!matched_any) {
            log.err("workspace", "Filter regex \"{s}\" matched no mods", .{filter});
            return error.ModNotFound;
        }
    }

    var out: std.ArrayList(usize) = .empty;
    errdefer out.deinit(allocator);
    for (picked, 0..) |ok, idx| {
        if (ok) try out.append(allocator, idx);
    }
    return out.toOwnedSlice(allocator);
}

pub fn prepareRecipePath(
    allocator: std.mem.Allocator,
    io: std.Io,
    recipes_dir: []const u8,
    mod_name: []const u8,
    force: bool,
) ![]u8 {
    try ffs.ensureDir(io, recipes_dir);
    const safe_mod = try fpath.sanitizeSegment(allocator, mod_name);
    defer allocator.free(safe_mod);
    const filename = try std.fmt.allocPrint(allocator, "{s}.toml", .{safe_mod});
    defer allocator.free(filename);
    const out_path = try fpath.pathJoin(allocator, &.{ recipes_dir, filename });
    errdefer allocator.free(out_path);

    if (!force and ffs.fileExists(io, out_path)) {
        log.err("init", "Recipe already exists: {s} (use --force to overwrite)", .{out_path});
        return error.RecipeAlreadyExists;
    }
    return out_path;
}

fn trimPath(p: []const u8) []const u8 {
    return std.mem.trim(u8, p, " \t\r\n");
}

pub fn resolveFromConfigDir(a: std.mem.Allocator, config_dir: []const u8, rel_or_abs: []const u8) ![]u8 {
    const clean = trimPath(rel_or_abs);
    if (config_dir.len == 0 or std.fs.path.isAbsolute(clean)) {
        return a.dupe(u8, clean);
    }
    return fpath.pathJoin(a, &.{ config_dir, clean });
}

pub fn appendFmt(buf: *std.ArrayList(u8), a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) !void {
    const s = try std.fmt.allocPrint(a, fmt, args);
    defer a.free(s);
    try buf.appendSlice(a, s);
}

pub fn appendTomlString(buf: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    try buf.append(a, '"');
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(a, "\\\\"),
            '"' => try buf.appendSlice(a, "\\\""),
            '\n' => try buf.appendSlice(a, "\\n"),
            '\r' => try buf.appendSlice(a, "\\r"),
            '\t' => try buf.appendSlice(a, "\\t"),
            else => try buf.append(a, c),
        }
    }
    try buf.append(a, '"');
}

pub fn reportTomlError(path: []const u8, err: anyerror, info: ?toml.ErrorInfo) void {
    if (info) |ei| {
        switch (ei) {
            .parse => |pos| {
                log.err("config", "{s}:{d}:{d}: TOML syntax error ({s})", .{ path, pos.line, pos.pos, @errorName(err) });
                return;
            },
            .unknown_fields => |uf| {
                var pbuf: [256]u8 = undefined;
                const pstr = joinSegments(&pbuf, uf.path, ".");
                var kbuf: [256]u8 = undefined;
                const kstr = joinSegments(&kbuf, uf.keys, ", ");
                if (pstr.len > 0) {
                    log.err("config", "{s}: unknown field(s) in [{s}]: {s}", .{ path, pstr, kstr });
                } else {
                    log.err("config", "{s}: unknown top-level field(s): {s}", .{ path, kstr });
                }
                return;
            },
            .struct_mapping => |fp| {
                var pbuf: [256]u8 = undefined;
                const pstr = joinSegments(&pbuf, fp, ".");
                log.err("config", "{s}: invalid field \"{s}\" ({s})", .{ path, pstr, @errorName(err) });
                return;
            },
        }
    }
    log.err("config", "Failed to read {s}: {s}", .{ path, @errorName(err) });
}

fn joinSegments(buf: []u8, items: []const []const u8, sep: []const u8) []const u8 {
    var pos: usize = 0;
    for (items, 0..) |seg, i| {
        if (i > 0) {
            if (pos + sep.len > buf.len) break;
            @memcpy(buf[pos .. pos + sep.len], sep);
            pos += sep.len;
        }
        const n = @min(seg.len, buf.len - pos);
        @memcpy(buf[pos .. pos + n], seg[0..n]);
        pos += n;
        if (pos == buf.len) break;
    }
    return buf[0..pos];
}

// ------------------------------------------------------------------ Tests

test "workspace: directory include/exclude and selectMods regex filtering" {
    try std.testing.expect(!isSelectedDir(".git", &.{}, &.{}));
    try std.testing.expect(!isSelectedDir("[UBE] DH Wolf", &.{}, &.{}));
    try std.testing.expect(!isSelectedDir("[3ba] Legacy", &.{}, &.{}));
    try std.testing.expect(!isSelectedDir("Old Backup", &.{}, &.{"backup$"}));
    try std.testing.expect(isSelectedDir("DH 3BA Wolf armor", &.{}, &.{"backup$"}));

    try std.testing.expect(isSelectedDir("DH 3BA Wolf armor", &.{"^dh 3ba"}, &.{"iron"}));
    try std.testing.expect(!isSelectedDir("DH 3BA Iron armor", &.{"^dh 3ba"}, &.{"iron"}));
    try std.testing.expect(!isSelectedDir("SkyUI", &.{"^dh 3ba"}, &.{}));
    try std.testing.expect(!isSelectedDir("[UBE] DH 3BA Wolf", &.{"dh 3ba"}, &.{}));

    const Stub = struct { name: []const u8 };
    const mods = [_]Stub{ .{ .name = "DH 3BA Iron armor" }, .{ .name = "DH 3BA Wolf armor" } };

    const both = try selectMods(std.testing.allocator, &mods, &.{"wolf|iron"});
    defer std.testing.allocator.free(both);
    try std.testing.expectEqualSlices(usize, &.{ 0, 1 }, both);

    const one = try selectMods(std.testing.allocator, &mods, &.{"^dh.*wolf"});
    defer std.testing.allocator.free(one);
    try std.testing.expectEqualSlices(usize, &.{1}, one);

    try std.testing.expectError(error.InvalidRegex, selectMods(std.testing.allocator, &mods, &.{"[bad"}));
    try std.testing.expectError(error.ModNotFound, selectMods(std.testing.allocator, &mods, &.{"nonexistent"}));
}
