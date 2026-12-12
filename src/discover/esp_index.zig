//! ESP/ESM → EspRef：只读取本地 ARMA（默认仅被可穿戴 ARMO 引用者）与女性模型 MOD3。
//!
//! 不做 ESP 写回、不 repoint、不解析 MOD2；关联 key 与输出命名都在上层处理。
//! 所有返回字符串归调用方 allocator（发现层传入 MeshIndex arena）。

const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const fs = foundation.fs;
const fpath = foundation.path;
const log = foundation.log;
const re = foundation.regex;
const mesh = @import("mesh_index.zig");
const flate = std.compress.flate;

/// ESP 扫描范围：默认只收被可穿戴 ARMO 引用的 ARMA；all_armor_addons 收所有 ARMA MOD3 记录。
pub const EspScope = enum { armor, all_armor_addons };

/// ESP record header flags bit 18：标记记录已 zlib 压缩。
const LOCAL_FLAG_COMPRESSED: u32 = 0x00040000;
/// ARMO record flags bit 2：标记为"不可玩"（NPC-only），默认跳过。
const ARMO_NON_PLAYABLE: u32 = 0x4;
/// ARMA `DNAM` 字节 2/3 的体重滑块标志位（Skyrim SE/LE：`0x02` = Enabled，`0x00` = Disabled）。
const ARMA_WEIGHT_SLIDER_ENABLED: u8 = 0x02;

/// 头部件槽位；slots 非空且全部命中时整条跳过。
const head_slots = [_]u16{ 30, 31, 41, 42, 43, 130, 131, 141, 142, 143 };

/// 读取插件文件并解析。文件读不到时返回空切片。
pub fn scanPlugin(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod_root: []const u8,
    plugin_name: []const u8,
    plugin_path: []const u8,
    scope: EspScope,
) ![]const mesh.EspRef {
    // 合法 Skyrim ESP 最大约 100 MB；上限与全项目一致，防畸形/恶意文件 OOM。
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, plugin_path, allocator, std.Io.Limit.limited(common.MAX_READ)) catch |err| {
        log.warn("esp", "skipping plugin {s}: {s}", .{ plugin_name, @errorName(err) });
        return &.{};
    };
    return parsePlugin(allocator, io, mod_root, plugin_name, bytes, scope);
}

/// 解析内存中的插件字节。供测试直接喂合成缓冲。
pub fn parsePlugin(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod_root: []const u8,
    plugin_name: []const u8,
    bytes: []const u8,
    scope: EspScope,
) ![]const mesh.EspRef {
    if (bytes.len < 24 or !std.mem.eql(u8, bytes[0..4], "TES4")) return &.{};

    var p = Parser{ .allocator = allocator, .bytes = bytes };
    const tes4_size: usize = readIntAt(u32, bytes, 4);
    if (24 + tes4_size > bytes.len) return &.{};
    const tes4_flags = readIntAt(u32, bytes, 8);
    const tes4_data = p.payload(bytes[24 .. 24 + tes4_size], tes4_flags) catch return &.{};
    p.countMasters(tes4_data);
    p.walk(24 + tes4_size, bytes.len) catch {};

    var refs: std.ArrayList(mesh.EspRef) = .empty;
    errdefer refs.deinit(allocator);

    for (p.armas.items) |arma| {
        if (scope == .armor and !p.isReferenced(arma.form_id)) continue;
        if (isHeadOnly(arma.slots)) continue;

        const canonical_path = try mesh.canonicalPath(allocator, arma.declared_nif);
        // resolveLoose 返回 mod 根相对路径（loose 查找用）；这里补上 mod_root，
        // 与 OspRef.src_nif 一样给出可直接打开的完整路径。
        const resolved = try resolveLoose(allocator, io, mod_root, arma.declared_nif);
        const src_nif = if (resolved) |rel|
            try fpath.pathJoin(allocator, &.{ mod_root, rel })
        else
            null;
        try refs.append(allocator, .{
            .plugin = try allocator.dupe(u8, plugin_name),
            .form_id = arma.form_id,
            .declared_nif = arma.declared_nif,
            .src_nif = src_nif,
            .canonical_path = canonical_path,
            .gen_weights = arma.gen_weights,
            .state = if (src_nif != null) .present else .missing,
        });
    }
    return try refs.toOwnedSlice(allocator);
}

// ------------------------------------------------------------------ 解析器

/// ARMA 记录的中间摘要：从 Plugin Parser 里收集完子记录后产出。
/// 最终会被转换成 mesh.EspRef。
const ArmaRec = struct {
    form_id: u32,
    slots: ?[]const u16,
    declared_nif: []const u8,
    gen_weights: bool,
};

/// 单遍插件解析器：walk 顶层组→handleRecord 每个顶层记录→armas 列表收集完成后，
/// 由 parsePlugin 外层统一转成 mesh.EspRef。
const Parser = struct {
    allocator: std.mem.Allocator,
    bytes: []const u8,
    masters: usize = 0,
    armas: std.ArrayList(ArmaRec) = .empty,
    referenced_full: std.AutoHashMapUnmanaged(u32, void) = .empty,
    referenced_low: std.AutoHashMapUnmanaged(u32, void) = .empty,

    fn countMasters(self: *Parser, data: []const u8) void {
        var it = SubIter{ .data = data };
        while (it.next()) |sub| {
            if (std.mem.eql(u8, sub.sig, "MAST")) self.masters += 1;
        }
    }

    fn isReferenced(self: *Parser, form_id: u32) bool {
        if (self.referenced_full.contains(form_id)) return true;
        return self.referenced_low.contains(form_id & 0xFFFFFF);
    }

    /// 记录头 24 字节；GRUP 的 size 含组头，递归只在 [start,end) 内进行。
    fn walk(self: *Parser, start: usize, end: usize) !void {
        return self.walkDepth(start, end, 0);
    }

    /// GRUP 递归的深度守卫：合法 ESP 嵌套 2~4 层，超过上限视为畸形文件并停止下钻。
    fn walkDepth(self: *Parser, start: usize, end: usize, depth: usize) !void {
        const max_grup_depth: usize = 32;
        var pos = start;
        const limit = @min(end, self.bytes.len);
        while (pos + 24 <= limit) {
            const sig = self.bytes[pos .. pos + 4];
            const size: usize = readIntAt(u32, self.bytes, pos + 4);
            const flags = readIntAt(u32, self.bytes, pos + 8);
            const form_id = readIntAt(u32, self.bytes, pos + 12);

            if (std.mem.eql(u8, sig, "GRUP")) {
                if (size < 24) break;
                const gend = pos + size;
                if (gend > limit) break;
                if (depth < max_grup_depth) try self.walkDepth(pos + 24, gend, depth + 1);
                pos = gend;
                continue;
            }

            const dend = pos + 24 + size;
            if (dend > limit) break;
            const raw = self.bytes[pos + 24 .. dend];
            self.handleRecord(sig, flags, form_id, raw) catch |err| {
                log.debug("esp", "failed to parse record {s}: {s}", .{ sig, @errorName(err) });
            };
            pos = dend;
        }
    }

    /// 处理一个顶层记录：本插件高位过滤 → payload 解压 → ARMA 收集 / ARMO 引用登记。
    fn handleRecord(self: *Parser, sig: []const u8, flags: u32, form_id: u32, raw: []const u8) !void {
        // 只处理本插件记录：高位为插件在加载顺序中的下标。
        if ((form_id >> 24) < self.masters) return;
        const data = try self.payload(raw, flags);

        if (std.mem.eql(u8, sig, "ARMA")) {
            try self.addArma(data, form_id);
        } else if (std.mem.eql(u8, sig, "ARMO")) {
            if ((flags & ARMO_NON_PLAYABLE) != 0) return;
            try self.addArmoRefs(data);
        }
    }

    /// 从 ARMO 的 MODL 子记录里提取全部 ARMA formid，登记到 referenced_full / referenced_low。
    /// 这些引用用来在 armor 模式下判断 ARMA 是否被实际装备使用（非孤立 addon）。
    fn addArmoRefs(self: *Parser, data: []const u8) !void {
        var it = SubIter{ .data = data };
        while (it.next()) |sub| {
            if (!std.mem.eql(u8, sub.sig, "MODL") or sub.data.len < 4) continue;
            const ref = readIntAt(u32, sub.data, 0);
            const high = ref >> 24;
            if (high >= self.masters) {
                try self.referenced_full.put(self.allocator, ref, {});
            } else if (high == 0) {
                // 部分工具只写低 24 位；仅在确实是本地引用时兜底。
                try self.referenced_low.put(self.allocator, ref & 0xFFFFFF, {});
            }
        }
    }

    /// 收集一条 ARMA 的 BOD2|BODT 槽位 / DNAM 女性体重开关 / MOD3（仅女性模型）；无 MOD3 或空路径则跳过。
    fn addArma(self: *Parser, data: []const u8, form_id: u32) !void {
        var bod2: ?u32 = null;
        var bodt: ?u32 = null;
        var dnam_female_weight: ?bool = null;
        var mod3: ?[]const u8 = null;

        var it = SubIter{ .data = data };
        while (it.next()) |sub| {
            if (std.mem.eql(u8, sub.sig, "BOD2")) {
                if (sub.data.len >= 4) bod2 = readIntAt(u32, sub.data, 0);
            } else if (std.mem.eql(u8, sub.sig, "BODT")) {
                if (sub.data.len >= 4) bodt = readIntAt(u32, sub.data, 0);
            } else if (std.mem.eql(u8, sub.sig, "DNAM")) {
                if (sub.data.len >= 4) dnam_female_weight = (sub.data[3] & ARMA_WEIGHT_SLIDER_ENABLED) != 0;
            } else if (std.mem.eql(u8, sub.sig, "MOD3")) {
                mod3 = try dupeZ(self.allocator, sub.data);
            }
        }

        const nif = mod3 orelse return; // 只读 MOD3；无女性模型则跳过
        if (nif.len == 0) return;

        var slots: ?[]const u16 = null;
        if (bod2) |f| {
            slots = try slotsFromFlags(self.allocator, f);
        } else if (bodt) |f| {
            slots = try slotsFromFlags(self.allocator, f);
        }

        try self.armas.append(self.allocator, .{
            .form_id = form_id,
            .slots = slots,
            .declared_nif = nif,
            .gen_weights = dnam_female_weight orelse hasWeightSuffix(nif),
        });
    }

    /// 压缩记录：前 4 字节为解压后长度，其后为 zlib 流；长度不符视为损坏。
    /// 解压按声明的长度设上限，读到多余字节即判损坏，避免解压炸弹。
    fn payload(self: *Parser, raw: []const u8, flags: u32) ![]const u8 {
        if ((flags & LOCAL_FLAG_COMPRESSED) == 0) return raw;
        if (raw.len < 4) return error.BadData;
        const expected: usize = readIntAt(u32, raw, 0);
        if (expected > common.MAX_READ) return error.BadData;
        var reader: std.Io.Reader = .fixed(raw[4..]);
        var window: [flate.max_window_len]u8 = undefined;
        var d = flate.Decompress.init(&reader, .zlib, &window);
        const buf = try self.allocator.alloc(u8, expected);
        errdefer self.allocator.free(buf);
        d.reader.readSliceAll(buf) catch return error.BadData;
        // 声明长度之后还有数据 → 流比声明长，按损坏处理（同时挡住解压炸弹）。
        var extra: [1]u8 = undefined;
        if ((d.reader.readSliceShort(&extra) catch 0) != 0) return error.BadData;
        return buf;
    }
};

/// 从运行时偏移读取小端整数（避免切片到数组指针的编译期长度限制）。
fn readIntAt(comptime T: type, data: []const u8, off: usize) T {
    var buf: [@sizeOf(T)]u8 = undefined;
    @memcpy(&buf, data[off..][0..@sizeOf(T)]);
    return std.mem.readInt(T, &buf, .little);
}

const Sub = struct { sig: []const u8, data: []const u8 };

/// 子记录迭代：处理 XXXX 扩展长度；越界即结束。
const SubIter = struct {
    data: []const u8,
    pos: usize = 0,
    big_len: ?u32 = null,

    fn next(self: *SubIter) ?Sub {
        while (self.pos + 6 <= self.data.len) {
            const sig = self.data[self.pos .. self.pos + 4];
            const size: usize = readIntAt(u16, self.data, self.pos + 4);
            self.pos += 6;

            if (std.mem.eql(u8, sig, "XXXX")) {
                if (size == 0) {
                    if (self.pos + 4 > self.data.len) return null;
                    self.big_len = readIntAt(u32, self.data, self.pos);
                    self.pos += 4;
                } else {
                    if (self.pos + size > self.data.len) return null;
                    if (size >= 4) {
                        self.big_len = readIntAt(u32, self.data, self.pos);
                    }
                    self.pos += size;
                }
                continue;
            }

            var real = size;
            if (self.big_len) |n| {
                real = n;
                self.big_len = null;
            }
            if (self.pos + real > self.data.len) return null;
            const payload = self.data[self.pos .. self.pos + real];
            self.pos += real;
            return .{ .sig = sig, .data = payload };
        }
        return null;
    }
};

/// 把 BOD2/BODT 的 32-bit flags 转成装备槽位列表：bit 0 → 槽 30，bit 1 → 槽 31，…，bit 31 → 槽 61。
/// 返回新分配切片（allocator 所有）；flags 为 0 时返回空集。
fn slotsFromFlags(allocator: std.mem.Allocator, flags: u32) ![]const u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(allocator);
    var i: u5 = 0;
    while (true) : (i += 1) {
        if ((flags & (@as(u32, 1) << i)) != 0) try list.append(allocator, 30 + @as(u16, i));
        if (i == 31) break;
    }
    return try list.toOwnedSlice(allocator);
}

/// 判断槽位是否全部落在 head_slots 列表内；是则整条 ARMA 为头部件，跳过 BodySlide 转换。
fn isHeadOnly(slots: ?[]const u16) bool {
    const s = slots orelse return false;
    if (s.len == 0) return false;
    for (s) |slot| {
        var hit = false;
        for (head_slots) |h| {
            if (slot == h) {
                hit = true;
                break;
            }
        }
        if (!hit) return false;
    }
    return true;
}

/// 把以 `\0` 结尾的 ESP 字符串子记录数据截成带长度的切片（不含终止字节）。
fn dupeZ(allocator: std.mem.Allocator, data: []const u8) ![]const u8 {
    const end = std.mem.indexOfScalar(u8, data, 0) orelse data.len;
    return allocator.dupe(u8, data[0..end]);
}

// ------------------------------------------------------------------ loose 解析

/// 规范化 ESP MOD3 路径：转 `\`、去首尾分隔符、统一带 `meshes\` 前缀，便于在 mod 根下查找。
fn normalizeNifPath(allocator: std.mem.Allocator, declared: []const u8) ![]u8 {
    const rel = try mesh.canonicalPath(allocator, declared);
    defer allocator.free(rel);
    return std.fmt.allocPrint(allocator, "meshes\\{s}", .{rel});
}

/// 在 mod 根下解析 loose 文件：先直接打开，失败后逐段大小写不敏感遍历。
fn resolveLoose(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod_root: []const u8,
    declared: []const u8,
) !?[]const u8 {
    if (declared.len == 0) return null;
    const rel = try normalizeNifPath(allocator, declared);
    const full = try std.fmt.allocPrint(allocator, "{s}\\{s}", .{ mod_root, rel });
    if (fileExists(io, full)) return rel;
    return resolveCaseInsensitive(allocator, io, mod_root, rel);
}

/// loose 解析失败后逐段大小写不敏感 fallback：
/// 每段打开父目录、iterate 匹配同名字段（entry.name），拼出实际磁盘路径。
/// 任一段缺失即返回 null。
fn resolveCaseInsensitive(
    allocator: std.mem.Allocator,
    io: std.Io,
    mod_root: []const u8,
    rel: []const u8,
) !?[]const u8 {
    var current: std.ArrayList(u8) = .empty;
    errdefer current.deinit(allocator);
    try current.appendSlice(allocator, mod_root);

    var result: std.ArrayList(u8) = .empty;
    errdefer result.deinit(allocator);

    var parts = std.mem.splitScalar(u8, rel, '\\');
    while (parts.next()) |seg| {
        if (seg.len == 0) continue;

        var dir = std.Io.Dir.cwd().openDir(io, current.items, .{ .iterate = true }) catch return null;
        defer dir.close(io);

        // 逐段 iterate 当前目录，用 eqlIgnoreCase 匹配声明段——
        // Windows 虽然大小写不敏感，但实际磁盘名字可能和 ESP 里写的不一致。
        var found: ?[]const u8 = null;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (std.ascii.eqlIgnoreCase(entry.name, seg)) {
                found = entry.name;
                break;
            }
        }
        const name = found orelse return null;

        try current.append(allocator, '\\');
        try current.appendSlice(allocator, name);
        if (result.items.len > 0) try result.append(allocator, '\\');
        try result.appendSlice(allocator, name);
    }
    return try result.toOwnedSlice(allocator);
}

const fileExists = fs.fileExists;

/// 缺少 `DNAM` 子记录时的兜底判定：文件名是否带 `_0.nif` / `_1.nif` 体重后缀。
fn hasWeightSuffix(path: []const u8) bool {
    return re.isMatchIgnoreCase("_[01]\\.nif$", fpath.baseName(path)) catch false;
}

fn appendTestSub(buf: *std.ArrayList(u8), a: std.mem.Allocator, sig: *const [4]u8, payload: []const u8) !void {
    try buf.appendSlice(a, sig);
    var sz: [2]u8 = undefined;
    std.mem.writeInt(u16, &sz, @intCast(payload.len), .little);
    try buf.appendSlice(a, &sz);
    try buf.appendSlice(a, payload);
}

fn appendTestRec(buf: *std.ArrayList(u8), a: std.mem.Allocator, sig: *const [4]u8, form_id: u32, payload: []const u8) !void {
    try buf.appendSlice(a, sig);
    var hdr: [20]u8 = @splat(0);
    std.mem.writeInt(u32, hdr[0..4], @intCast(payload.len), .little);
    std.mem.writeInt(u32, hdr[8..12], form_id, .little);
    try buf.appendSlice(a, &hdr);
    try buf.appendSlice(a, payload);
}

test "esp_index.parsePlugin: reads ARMA DNAM female weight flag and falls back to suffix" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();

    var esp: std.ArrayList(u8) = .empty;
    try appendTestRec(&esp, a, "TES4", 0, &.{});

    const Case = struct {
        form_id: u32,
        dnam_female: ?u8,
        mod3: []const u8,
        expected_gen_weights: bool,
    };
    const cases = [_]Case{
        // DNAM[3] = 0x00 -> single-weight even if filename ends with _1.nif (respects author/engine)
        .{ .form_id = 1, .dnam_female = 0x00, .mod3 = "Armor\\Acc\\hairpin.nif\x00", .expected_gen_weights = false },
        .{ .form_id = 2, .dnam_female = 0x00, .mod3 = "Armor\\Acc\\hairpin_1.nif\x00", .expected_gen_weights = false },
        // DNAM[3] = 0x02 -> dual-weight
        .{ .form_id = 3, .dnam_female = 0x02, .mod3 = "Armor\\Dress\\dress_1.nif\x00", .expected_gen_weights = true },
        // Missing DNAM -> falls back to _0/_1 suffix
        .{ .form_id = 4, .dnam_female = null, .mod3 = "Armor\\Legacy\\legacy_1.nif\x00", .expected_gen_weights = true },
        .{ .form_id = 5, .dnam_female = null, .mod3 = "Armor\\Legacy\\static.nif\x00", .expected_gen_weights = false },
    };

    for (cases) |c| {
        var arma_sub: std.ArrayList(u8) = .empty;
        // BOD2 slot 32 (body, bit 2 = 0x4) so it is not skipped as head-only.
        var bod2: [8]u8 = @splat(0);
        std.mem.writeInt(u32, bod2[0..4], 0x4, .little);
        try appendTestSub(&arma_sub, a, "BOD2", &bod2);
        if (c.dnam_female) |f| {
            var dnam: [12]u8 = @splat(0);
            dnam[2] = 0x02; // male enabled: must not affect female weight flag
            dnam[3] = f;
            try appendTestSub(&arma_sub, a, "DNAM", &dnam);
        }
        try appendTestSub(&arma_sub, a, "MOD3", c.mod3);
        try appendTestRec(&esp, a, "ARMA", c.form_id, arma_sub.items);
    }

    const refs = try parsePlugin(a, std.testing.io, "__nonexistent__", "Test.esp", esp.items, .all_armor_addons);
    try std.testing.expectEqual(cases.len, refs.len);
    for (cases, refs) |c, r| {
        try std.testing.expectEqual(c.expected_gen_weights, r.gen_weights);
    }
}
