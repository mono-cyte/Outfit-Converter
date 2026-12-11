//! Route-agnostic incremental build state store and SHA-256 fingerprint hasher.
//!
//! State file per route: `<out_dir>\.outfit-converter-<route_id>.json`
//! Keeping separate state files per route lets `outfit2ube` and `outfit23ba` share the same `out` directory safely.

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const re = foundation.regex;

const Sha256 = std.crypto.hash.sha2.Sha256;

/// Bump when engine output format changes to automatically invalidate stale caches.
pub const ENGINE_STATE_VERSION: u32 = 1;

pub const Fingerprint = [64]u8;

pub const StateStore = struct {
    allocator: std.mem.Allocator,
    route_id: []const u8,
    entries: std.StringHashMap(Fingerprint),

    pub fn init(allocator: std.mem.Allocator, route_id: []const u8) StateStore {
        return .{
            .allocator = allocator,
            .route_id = route_id,
            .entries = std.StringHashMap(Fingerprint).init(allocator),
        };
    }

    pub fn deinit(self: *StateStore) void {
        var it = self.entries.keyIterator();
        while (it.next()) |k| self.allocator.free(k.*);
        self.entries.deinit();
    }

    fn statePath(allocator: std.mem.Allocator, out_dir: []const u8, route_id: []const u8) ![]u8 {
        const fname = try std.fmt.allocPrint(allocator, ".outfit-converter-{s}.json", .{route_id});
        defer allocator.free(fname);
        return fpath.pathJoinUnder(allocator, out_dir, &.{fname});
    }

    /// Load persisted state; falls back to an empty store if missing, corrupted, or version-mismatched.
    pub fn load(allocator: std.mem.Allocator, io: std.Io, out_dir: []const u8, route_id: []const u8) !StateStore {
        var store = StateStore.init(allocator, route_id);
        errdefer store.deinit();

        const path = try statePath(allocator, out_dir, route_id);
        defer allocator.free(path);

        const raw = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, std.Io.Limit.limited(common.MAX_READ)) catch |err| switch (err) {
            error.FileNotFound => return store,
            else => {
                log.warn("state", "Failed to read state file {s} ({s}); starting fresh", .{ path, @errorName(err) });
                return store;
            },
        };
        defer allocator.free(raw);

        var parsed = std.json.parseFromSlice(std.json.Value, allocator, raw, .{}) catch |err| {
            log.warn("state", "Failed to parse state file {s} ({s}); resetting cache", .{ path, @errorName(err) });
            return store;
        };
        defer parsed.deinit();

        const root = switch (parsed.value) {
            .object => |obj| obj,
            else => return store,
        };
        const ver: i64 = switch (root.get("version") orelse return store) {
            .integer => |n| n,
            else => return store,
        };
        if (ver != ENGINE_STATE_VERSION) {
            log.info("state", "State file version changed ({d} -> {d}); reconverting all mods", .{ ver, ENGINE_STATE_VERSION });
            return store;
        }
        const mods_obj = switch (root.get("mods") orelse return store) {
            .object => |obj| obj,
            else => return store,
        };

        var it = mods_obj.iterator();
        while (it.next()) |kv| {
            const fp_str = switch (kv.value_ptr.*) {
                .string => |s| s,
                else => continue,
            };
            if (fp_str.len != 64) continue;
            var fp: Fingerprint = undefined;
            @memcpy(&fp, fp_str);
            try store.put(kv.key_ptr.*, fp);
        }
        return store;
    }

    pub fn put(self: *StateStore, mod_name: []const u8, fingerprint: Fingerprint) !void {
        if (self.entries.getPtr(mod_name)) |existing| {
            existing.* = fingerprint;
            return;
        }
        const key_copy = try self.allocator.dupe(u8, mod_name);
        errdefer self.allocator.free(key_copy);
        try self.entries.put(key_copy, fingerprint);
    }

    /// Up-to-date when stored fingerprint matches AND `<out_dir>\<out_prefix> <mod_name>` exists and is non-empty.
    pub fn isUpToDate(
        self: *const StateStore,
        io: std.Io,
        out_dir: []const u8,
        out_prefix: []const u8,
        mod_name: []const u8,
        fingerprint: Fingerprint,
    ) bool {
        const stored = self.entries.get(mod_name) orelse return false;
        if (!std.mem.eql(u8, &stored, &fingerprint)) return false;
        return outputDirNonEmpty(self.allocator, io, out_dir, out_prefix, mod_name);
    }

    /// Atomically write state via `.tmp` + rename.
    pub fn save(self: *const StateStore, io: std.Io, out_dir: []const u8) !void {
        if (out_dir.len > 0 and !std.mem.eql(u8, out_dir, ".")) {
            try std.Io.Dir.cwd().createDirPath(io, out_dir);
        }
        const final_path = try statePath(self.allocator, out_dir, self.route_id);
        defer self.allocator.free(final_path);
        const tmp_path = try std.fmt.allocPrint(self.allocator, "{s}.tmp", .{final_path});
        defer self.allocator.free(tmp_path);

        var keys: std.ArrayList([]const u8) = .empty;
        defer keys.deinit(self.allocator);
        var kit = self.entries.keyIterator();
        while (kit.next()) |k| try keys.append(self.allocator, k.*);
        std.sort.heap([]const u8, keys.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(self.allocator);
        const head = try std.fmt.allocPrint(self.allocator, "{{\n  \"version\": {d},\n  \"mods\": {{", .{ENGINE_STATE_VERSION});
        defer self.allocator.free(head);
        try buf.appendSlice(self.allocator, head);

        for (keys.items, 0..) |k, i| {
            const fp = self.entries.get(k).?;
            if (i > 0) try buf.append(self.allocator, ',');
            try buf.appendSlice(self.allocator, "\n    ");
            try appendJsonString(&buf, self.allocator, k);
            try buf.appendSlice(self.allocator, ": \"");
            try buf.appendSlice(self.allocator, &fp);
            try buf.append(self.allocator, '"');
        }
        if (keys.items.len > 0) try buf.appendSlice(self.allocator, "\n  ");
        try buf.appendSlice(self.allocator, "}\n}\n");

        {
            var f = try std.Io.Dir.cwd().createFile(io, tmp_path, .{});
            defer f.close(io);
            try f.writeStreamingAll(io, buf.items);
        }
        try std.Io.Dir.cwd().rename(tmp_path, std.Io.Dir.cwd(), final_path, io);
    }
};

/// Canonical SHA-256 fingerprint builder shared across routes.
pub const Hasher = struct {
    h: Sha256,

    pub fn init(route_id: []const u8, mod_name: []const u8) Hasher {
        var self = Hasher{ .h = Sha256.init(.{}) };
        self.writeU32(ENGINE_STATE_VERSION);
        self.writeStr("route");
        self.writeStr(route_id);
        self.writeStr("mod");
        self.writeStr(mod_name);
        return self;
    }

    pub fn finalHex(self: *Hasher) Fingerprint {
        var digest: [Sha256.digest_length]u8 = undefined;
        self.h.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }

    pub fn writeU32(self: *Hasher, v: u32) void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        self.h.update(&b);
    }

    pub fn writeU64(self: *Hasher, v: u64) void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        self.h.update(&b);
    }

    pub fn writeI96(self: *Hasher, v: i96) void {
        var b: [12]u8 = undefined;
        std.mem.writeInt(i96, &b, v, .little);
        self.h.update(&b);
    }

    pub fn writeBool(self: *Hasher, v: bool) void {
        self.h.update(&.{@intFromBool(v)});
    }

    pub fn writeStr(self: *Hasher, s: []const u8) void {
        self.writeU64(s.len);
        self.h.update(s);
    }

    pub fn writeOptStr(self: *Hasher, v: ?[]const u8) void {
        if (v) |s| {
            self.writeBool(true);
            self.writeStr(s);
        } else {
            self.writeBool(false);
        }
    }

    pub fn writeOptF64(self: *Hasher, v: ?f64) void {
        if (v) |x| {
            self.writeBool(true);
            const norm: f64 = if (x == 0.0) 0.0 else x;
            self.writeU64(@bitCast(norm));
        } else {
            self.writeBool(false);
        }
    }

    pub fn writeOptBool(self: *Hasher, v: ?bool) void {
        if (v) |b| {
            self.writeBool(true);
            self.writeBool(b);
        } else {
            self.writeBool(false);
        }
    }

    pub fn writeFileStat(self: *Hasher, io: std.Io, label: []const u8, path: []const u8) void {
        self.writeStr(label);
        const st = std.Io.Dir.cwd().statFile(io, path, .{}) catch {
            self.writeBool(false);
            return;
        };
        self.writeBool(true);
        self.writeU64(st.size);
        self.writeI96(st.mtime.nanoseconds);
    }

    /// Recursively hash all tracked mod asset files (`.nif`/`.osp`/`.osd`/`.esp`/`.esm`/`.esl`).
    pub fn writeModInputs(self: *Hasher, allocator: std.mem.Allocator, io: std.Io, mod_dir: []const u8) !void {
        self.writeStr("inputs");
        var dir = std.Io.Dir.cwd().openDir(io, mod_dir, .{ .iterate = true }) catch |err| {
            self.writeStr(@errorName(err));
            return;
        };
        defer dir.close(io);

        const FileSig = struct { rel_lower: []u8, size: u64, mtime_ns: i96 };
        var files: std.ArrayList(FileSig) = .empty;
        defer {
            for (files.items) |f| allocator.free(f.rel_lower);
            files.deinit(allocator);
        }

        var walker = try dir.walk(allocator);
        defer walker.deinit();
        while (try walker.next(io)) |entry| {
            if (entry.kind != .file) continue;
            if (!isTrackedModExt(entry.basename)) continue;
            const st = entry.dir.statFile(io, entry.basename, .{}) catch continue;

            const norm = try allocator.alloc(u8, entry.path.len);
            for (entry.path, 0..) |c, i| {
                norm[i] = if (c == '/') '\\' else std.ascii.toLower(c);
            }
            try files.append(allocator, .{ .rel_lower = norm, .size = st.size, .mtime_ns = st.mtime.nanoseconds });
        }

        std.sort.heap(FileSig, files.items, {}, struct {
            fn lessThan(_: void, a: FileSig, b: FileSig) bool {
                return std.mem.lessThan(u8, a.rel_lower, b.rel_lower);
            }
        }.lessThan);

        self.writeU64(files.items.len);
        for (files.items) |f| {
            self.writeStr(f.rel_lower);
            self.writeU64(f.size);
            self.writeI96(f.mtime_ns);
        }
    }
};

fn isTrackedModExt(name: []const u8) bool {
    return re.isMatchIgnoreCase("\\.(?:nif|osp|osd|esp|esm|esl)$", name) catch false;
}

fn outputDirNonEmpty(
    allocator: std.mem.Allocator,
    io: std.Io,
    out_dir: []const u8,
    out_prefix: []const u8,
    mod_name: []const u8,
) bool {
    const label = std.fmt.allocPrint(allocator, "{s} {s}", .{ out_prefix, mod_name }) catch return false;
    defer allocator.free(label);
    const full = fpath.pathJoinUnder(allocator, out_dir, &.{label}) catch return false;
    defer allocator.free(full);

    var dir = std.Io.Dir.cwd().openDir(io, full, .{ .iterate = true }) catch return false;
    defer dir.close(io);
    var it = dir.iterate();
    const first = it.next(io) catch return false;
    return first != null;
}

fn appendJsonString(buf: *std.ArrayList(u8), a: std.mem.Allocator, s: []const u8) !void {
    try buf.append(a, '"');
    for (s) |c| {
        switch (c) {
            '\\' => try buf.appendSlice(a, "\\\\"),
            '"' => try buf.appendSlice(a, "\\\""),
            '\n' => try buf.appendSlice(a, "\\n"),
            '\r' => try buf.appendSlice(a, "\\r"),
            '\t' => try buf.appendSlice(a, "\\t"),
            else => {
                if (c < 0x20) {
                    const esc = try std.fmt.allocPrint(a, "\\u{x:0>4}", .{c});
                    defer a.free(esc);
                    try buf.appendSlice(a, esc);
                } else {
                    try buf.append(a, c);
                }
            },
        }
    }
    try buf.append(a, '"');
}

// ------------------------------------------------------------------ Tests

test "state: route isolation and tracked extension filter" {
    var h1 = Hasher.init("ube", "ModA");
    var h2 = Hasher.init("3ba", "ModA");
    try std.testing.expect(!std.mem.eql(u8, &h1.finalHex(), &h2.finalHex()));

    try std.testing.expect(isTrackedModExt("armor.NIF"));
    try std.testing.expect(isTrackedModExt("set.osp"));
    try std.testing.expect(isTrackedModExt("morphs.osd"));
    try std.testing.expect(isTrackedModExt("mod.esp"));
    try std.testing.expect(isTrackedModExt("master.esm"));
    try std.testing.expect(isTrackedModExt("light.esl"));
    try std.testing.expect(!isTrackedModExt("readme.txt"));
    try std.testing.expect(!isTrackedModExt("texture.dds"));
}
