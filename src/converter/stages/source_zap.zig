//! 源装备 zap：保留仍指向输出装备形状的源 SliderSet Data 行，
//! 并把指向源内嵌身体的 zap 行迁移到嫁接进来的输出身体段。

const std = @import("std");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const text_mod = foundation.text;
const bundle = @import("../bundle.zig");
const field = @import("../algos/field.zig");
const osd = @import("../formats/osd.zig");
const osp = @import("../formats/osp.zig");
const types = @import("../types.zig");
const zap_stage = @import("zap.zig");

const knn = @import("nanoflann").KNN(f64, 3);

pub const Input = struct {
    src_nif: []const u8,
    source_osp: ?[]const u8,
    source_set: ?[]const u8,
    equipment_shapes: []const []const u8,
    records: []const types.Record,
    renames: []const types.Rename,
    base_sliders: []const osp.Slider,
    osd_name: []const u8,
    zap_name: []const u8,
    entries: *std.ArrayList(osd.OutEntry),
    /// 源 NIF 全部形状元信息；身体行的分区路由需要。
    metas: []const types.Meta,
    /// 源内嵌身体形状名（重命名后）。命中这些名字的 zap 行走身体迁移路径。
    body_names: []const []const u8,
    /// 本次实际嫁接的输出段索引（out_bundle.segments 下标）。
    use_out: []const usize,
    out_bundle: *const bundle.LoadedBundle,
    /// 反查映射：输出段顶点 → 源空间。
    field_reference: *const field.Reference,
    /// 反查可靠性阈值；源空间反查距离超过它的顶点不判隐藏。
    body_inverse_max: f64 = zap_stage.INVERSE_MAX,
};

/// 近似整形状 cull 的日志标注阈值（百分比）。反查保护阈值会保守保留少量未判顶点，
/// 与段顶点数精确相等不可达，按覆盖率近似；仅影响日志，不影响迁移结果。
const FULL_CULL_PERCENT: usize = 95;

/// 源身体 zap 有效位移容差（对标 nifly::EPSILON = 0.0001f / Vector3::IsZero(true)）。
/// Outfit Studio 在擦除、反选或 Conform zap 滑块后常在 OSD 中残留 (0,0,0) 记录，
/// 仅三分量中任一分量绝对值达到该阈值的顶点才视为有效隐藏顶点。
const ZAP_DELTA_EPS: f32 = 1e-4;

/// 保留源 SliderSet 中 target 仍指向输出装备形状的 zap 行，并把目标为源身体的
/// zap 行迁移到输出身体段；其余（Virtual / 已删除的额外件）跳过。
/// 只写 zap 数据：不动几何管线，也不改生成式 HideBody。
pub fn compute(
    arena: std.mem.Allocator,
    io: std.Io,
    in: Input,
) ![]const osp.OspSlider {
    const osp_path = in.source_osp orelse return &.{};
    if (osp_path.len == 0) return &.{};

    const zsliders = osp.readZapSliders(arena, io, osp_path, in.source_set orelse "") catch |err| {
        log.warn("zap", "failed to read source OSP {s}: {s}", .{ osp_path, @errorName(err) });
        return &.{};
    };
    if (zsliders.len == 0) return &.{};

    // 先看有没有可迁移的行（输出装备形状或源身体）；都没有时不必读大 OSD。
    var has_target = false;
    for (zsliders) |zs| {
        for (zs.rows) |row| {
            if (row.name.len == 0 or row.target.len == 0) continue;
            const target = types.renamed(in.renames, row.target);
            if (text_mod.containsName(in.equipment_shapes, target) or
                text_mod.containsName(in.body_names, target))
            {
                has_target = true;
                break;
            }
        }
        if (has_target) break;
    }
    if (!has_target) return &.{};

    var doc = loadSourceOsd(arena, io, in.src_nif, zsliders) orelse {
        log.warn("zap", "source OSD unavailable, skipping source outfit zaps: {s}", .{in.src_nif});
        return &.{};
    };
    defer doc.deinit();

    var zaps: std.ArrayList(osp.OspSlider) = .empty;
    var renames: std.ArrayList(types.Rename) = .empty;
    var row_count: usize = 0;
    var body_row_count: usize = 0;
    var skipped: usize = 0;

    var body_indices = std.StringHashMap(knn.Index).init(arena);
    defer {
        var it = body_indices.valueIterator();
        while (it.next()) |idx| idx.deinit();
        body_indices.deinit();
    }

    for (zsliders) |zs| {
        const base_name = osp.attrValue(zs.attrs, "name") orelse continue;
        var data_rows: std.ArrayList(osp.OspData) = .empty;
        for (zs.rows) |row| {
            if (row.name.len == 0 or row.target.len == 0) {
                skipped += 1;
                continue;
            }
            const target = types.renamed(in.renames, row.target);
            if (text_mod.containsName(in.body_names, target)) {
                // 源身体行：作者的 zap 隐藏区在源身体拓扑上，输出身体拓扑无关，
                // 必须按几何反查迁移（见 migrateBodyRow）。
                if (try migrateBodyRow(arena, in, row.name, target, &doc, &body_indices, &data_rows)) {
                    body_row_count += 1;
                } else {
                    skipped += 1;
                }
                continue;
            }
            if (try preserveEquipmentRow(arena, in, row.name, target, &doc, &data_rows)) {
                row_count += 1;
            } else {
                skipped += 1;
            }
        }

        if (data_rows.items.len == 0) {
            data_rows.deinit(arena);
            continue;
        }
        const final_name = try uniqueSliderName(arena, base_name, in.base_sliders, zaps.items);
        if (!std.mem.eql(u8, final_name, base_name)) {
            try renames.append(arena, .{ .from = base_name, .to = final_name });
        }
        try zaps.append(arena, .{
            .attrs = try attrsWithName(arena, zs.attrs, final_name),
            .rows = try data_rows.toOwnedSlice(arena),
        });
    }

    if (zaps.items.len > 0) {
        try cleanZaptoggles(arena, zaps.items, in.base_sliders, in.zap_name, renames.items);
        log.info("zap", "source zaps: {d} sliders, {d} rows, {d} body rows migrated, skipped {d}", .{
            zaps.items.len, row_count, body_row_count, skipped,
        });
    } else if (skipped > 0) {
        log.info("zap", "source zaps skipped: {d} rows (no migratable targets)", .{skipped});
    }

    return zaps.items;
}

/// 保留一条指向输出装备形状的源 zap 行：逐顶点复制 idx/diff 到输出 OSD。
fn preserveEquipmentRow(
    arena: std.mem.Allocator,
    in: Input,
    source_name: []const u8,
    target: []const u8,
    doc: *const osd.Document,
    data_rows: *std.ArrayList(osp.OspData),
) !bool {
    if (!text_mod.containsName(in.equipment_shapes, target)) return false;
    const record = findRecord(in.records, target) orelse return false;
    const entry = doc.find(source_name) orelse return false;
    if (!entryFits(entry, record.gpos.len)) {
        log.warn("zap", "{s}: source OSD entry {s} out of bounds, skipping", .{ target, source_name });
        return false;
    }

    const data_name = try uniqueDataName(arena, in.entries, source_name);
    const idx = try arena.alloc(u32, entry.idx.len);
    for (entry.idx, 0..) |v, i| idx[i] = v;
    const diff = try arena.alloc([3]f32, entry.delta.len);
    @memcpy(diff, entry.delta);
    try in.entries.append(arena, .{ .name = data_name, .idx = idx, .diff = diff });

    try data_rows.append(arena, .{
        .name = data_name,
        .target = target,
        .local = true,
        .text = try std.fmt.allocPrint(arena, "{s}\\{s}", .{ in.osd_name, data_name }),
    });
    return true;
}

/// 把一条源身体 zap 行迁移到所有分区命中且已嫁接的输出段，每段写一条数据行。
/// 源行可能覆盖多个部位（如整段身体同时含脚区），只迁到实际输出、且该源的
/// `meta.partitions` 覆盖其分区的段；未嫁段自然丢弃。
/// 滑块属性原样保留（默认值/开关语义随名字迁移），与生成式 HideBody 语义正交。
/// 返回是否至少迁移成功一段（全程 0 顶点视为迁移失败，交由调用方 skip）。
fn migrateBodyRow(
    arena: std.mem.Allocator,
    in: Input,
    source_name: []const u8,
    target: []const u8,
    doc: *const osd.Document,
    body_indices: *std.StringHashMap(knn.Index),
    data_rows: *std.ArrayList(osp.OspData),
) !bool {
    const record = findRecord(in.records, target) orelse return false;
    const entry = doc.find(source_name) orelse return false;
    if (!entryFits(entry, record.gpos.len)) {
        log.warn("zap", "{s}: source OSD entry {s} out of bounds, skipping", .{ target, source_name });
        return false;
    }
    // 空集合无可迁移；同时保证下方 KNN 不会拿到空点集。
    if (entry.idx.len == 0) return false;

    const meta = types.metaLookupRenamed(in.metas, in.renames, target);
    const partitions = if (meta) |m| m.partitions else &.{};
    if (partitions.len == 0) {
        log.warn("zap", "source body {s} has no partition data, cannot route zap row {s}", .{ target, source_name });
        return false;
    }

    // 作者 zap 的隐藏顶点集合：仅保留非零位移顶点（按 OSD 后写覆盖先写语义）。
    const hidden = try buildHiddenSet(arena, entry, record.gpos.len);
    if (hidden.active == 0) return false;

    const gop = try body_indices.getOrPut(target);
    if (!gop.found_existing) {
        gop.value_ptr.* = try knn.Index.init(arena, record.gpos);
    }
    const src_index = gop.value_ptr;

    var migrated = false;
    var routed = false;
    for (in.use_out) |si| {
        const seg = &in.out_bundle.segments[si];
        if (std.mem.indexOfScalar(u16, partitions, seg.partition) == null) continue;
        routed = true;

        const hide = try hiddenVertsOfSegment(arena, in.field_reference, src_index, hidden.mask, seg.verts, in.body_inverse_max);
        if (hide.len == 0) continue;

        const data_name = try uniqueDataName(arena, in.entries, source_name);
        const diff = try arena.alloc([3]f32, hide.len);
        @memset(diff, .{ 0, 1, 0 });
        try in.entries.append(arena, .{ .name = data_name, .idx = hide, .diff = diff });
        try data_rows.append(arena, .{
            .name = data_name,
            .target = seg.shape,
            .local = true,
            .text = try std.fmt.allocPrint(arena, "{s}\\{s}", .{ in.osd_name, data_name }),
        });
        log.info("zap", "body zap \"{s}\"/{s}: {s} {d}/{d} verts (src active={d}/{d}){s}", .{
            source_name,
            target,
            seg.shape,
            hide.len,
            seg.verts.len,
            hidden.active,
            entry.idx.len,
            if (hide.len * 100 >= seg.verts.len * FULL_CULL_PERCENT) " full-shape cull" else "",
        });
        migrated = true;
    }
    // 分区命中过却全程 0 顶点：反查场异常的信号，warn 留痕（宁缺勿错，行照常跳过）。
    if (routed and !migrated) {
        log.warn("zap", "body zap row {s} migrated 0 vertices, skipping", .{source_name});
    }
    return migrated;
}

const HiddenSet = struct {
    mask: []const bool,
    active: usize,
};

fn isActiveZapDelta(d: [3]f32) bool {
    return @abs(d[0]) >= ZAP_DELTA_EPS or
        @abs(d[1]) >= ZAP_DELTA_EPS or
        @abs(d[2]) >= ZAP_DELTA_EPS;
}

/// 从源 OSD 条目构造源身体隐藏顶点集合。
/// 遵循 OSD 后写覆盖先写语义：仅最终位移非零（!IsZero(true)）的顶点计为隐藏。
fn buildHiddenSet(
    arena: std.mem.Allocator,
    entry: *const osd.Entry,
    nverts: usize,
) !HiddenSet {
    const mask = try arena.alloc(bool, nverts);
    @memset(mask, false);
    for (entry.idx, entry.delta) |vi, d| {
        mask[vi] = isActiveZapDelta(d);
    }
    var active: usize = 0;
    for (mask) |h| {
        if (h) active += 1;
    }
    return .{ .mask = mask, .active = active };
}

/// 一个输出段的隐藏顶点集合：段顶点反查回源空间，取最近的源身体顶点，
/// 该顶点属于作者 zap 集合即隐藏。
/// 边界由源身体顶点采样决定，不引入额外半径参数：zap 的实际效果是含隐藏顶点的
/// 三角形消隐，半环以内的映射抖动不可见。
fn hiddenVertsOfSegment(
    arena: std.mem.Allocator,
    ref: *const field.Reference,
    index: *const knn.Index,
    hidden_set: []const bool,
    seg_verts: []const [3]f64,
    inverse_max: f64,
) ![]const u32 {
    if (seg_verts.len == 0) return &.{};

    var mapped = try ref.mapToSource(arena, seg_verts);
    defer mapped.deinit();
    var near = try index.search(arena, mapped.pos, 1);
    defer near.deinit();
    return collectHidden(arena, &near, mapped.dist, hidden_set, inverse_max);
}

/// 隐藏判定：反查距离在阈值内，且最近源身体顶点属于作者 zap 集合。
fn collectHidden(
    arena: std.mem.Allocator,
    near: *const knn.Neighbors,
    inverse_dist: []const f64,
    hidden_set: []const bool,
    inverse_max: f64,
) ![]const u32 {
    var keep: std.ArrayList(u32) = .empty;
    for (inverse_dist, 0..) |dist, i| {
        if (dist > inverse_max) continue;
        if (hidden_set[near.idxAt(i, 0)]) try keep.append(arena, @intCast(i));
    }
    return keep.items;
}

test "collectHidden: 只在反查可靠且命中作者集合时藏" {
    const near_idx = [_]usize{ 0, 5, 7, 9 };
    const dist = [_]f64{ 0.5, 1.2, 4.5, 0.9 };
    // 顶点 9 不在作者 zap 集合内；顶点 7 的反查距离超阈值（不可靠）。
    var hidden: [10]bool = @splat(false);
    hidden[0] = true;
    hidden[5] = true;
    hidden[7] = true;
    const near = knn.Neighbors{
        .allocator = std.testing.allocator,
        .k = 1,
        .query_count = dist.len,
        .dist = @constCast(&dist),
        .idx = @constCast(&near_idx),
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try collectHidden(arena_state.allocator(), &near, &dist, &hidden, 3.0);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, got);
}

test "collectHidden: 全量集合迁移为整段隐藏" {
    const near_idx = [_]usize{ 3, 1, 2 };
    const dist = [_]f64{ 0.1, 0.2, 0.3 };
    const hidden = [_]bool{ true, true, true, true };
    const near = knn.Neighbors{
        .allocator = std.testing.allocator,
        .k = 1,
        .query_count = dist.len,
        .dist = @constCast(&dist),
        .idx = @constCast(&near_idx),
    };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try collectHidden(arena_state.allocator(), &near, &dist, &hidden, 3.0);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, got);
}

test "buildHiddenSet: 过滤零与亚容差位移，保留有效隐藏顶点" {
    var idx = [_]u16{ 0, 1, 2, 3, 4, 5 };
    var delta = [_][3]f32{
        .{ 0, 0, 0 }, // 精确零（Outfit Studio 擦除残留）
        .{ 0, 5e-5, 0 }, // 低于 nifly EPSILON (1e-4)
        .{ 0, 1e-4, 0 }, // 恰达阈值
        .{ 0, 1, 0 }, // 标准 zap
        .{ -2e-4, 0, 0 }, // 负向非零分量
        .{ std.math.nan(f32), 0, 0 }, // 非有限值 fail-closed
    };
    const entry = osd.Entry{ .name = @constCast("HTop"), .idx = &idx, .delta = &delta };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try buildHiddenSet(arena_state.allocator(), &entry, 7);
    try std.testing.expectEqual(@as(usize, 3), got.active);
    try std.testing.expectEqualSlices(bool, &.{ false, false, true, true, true, false, false }, got.mask);
}

test "buildHiddenSet: 重复索引遵循后写覆盖先写且全零返回 0" {
    var idx = [_]u16{ 1, 2, 1, 3, 3 };
    var delta = [_][3]f32{
        .{ 0, 1, 0 }, // 顶点 1 先置藏
        .{ 0, 0, 0 }, // 顶点 2 零位移
        .{ 0, 0, 0 }, // 顶点 1 后清零 -> 最终不藏
        .{ 0, 0, 0 }, // 顶点 3 先零
        .{ 0, 1, 0 }, // 顶点 3 后置藏 -> 最终藏
    };
    const entry = osd.Entry{ .name = @constCast("Dup"), .idx = &idx, .delta = &delta };

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const got = try buildHiddenSet(arena_state.allocator(), &entry, 4);
    try std.testing.expectEqual(@as(usize, 1), got.active);
    try std.testing.expectEqualSlices(bool, &.{ false, false, false, true }, got.mask);

    var zero_idx = [_]u16{ 0, 1 };
    var zero_delta = [_][3]f32{ .{ 0, 0, 0 }, .{ 0, 1e-5, 0 } };
    const all_zero = osd.Entry{ .name = @constCast("Zero"), .idx = &zero_idx, .delta = &zero_delta };
    const empty_got = try buildHiddenSet(arena_state.allocator(), &all_zero, 2);
    try std.testing.expectEqual(@as(usize, 0), empty_got.active);
}

/// 源 OSD 默认与源 NIF 同目录同 stem；少数工程把 OSD 命名成别的文件，
/// 此时回退到 Data 文本里的 `<osd 文件名>\<entry>` 前缀。
fn loadSourceOsd(
    arena: std.mem.Allocator,
    io: std.Io,
    src_nif: []const u8,
    zsliders: []const osp.ZapSlider,
) ?osd.Document {
    const derived = sourceOsdPath(arena, src_nif) catch return null;
    if (osd.Document.init(arena, io, derived, 0) catch null) |doc| return doc;

    const dir = fpath.dirName(src_nif);
    for (zsliders) |zs| {
        for (zs.rows) |row| {
            const file = osdFileFromDataText(row.text) orelse continue;
            const path = fpath.pathJoin(arena, &.{ dir, file }) catch continue;
            if (osd.Document.init(arena, io, path, 0) catch null) |doc| return doc;
        }
    }
    return null;
}

fn sourceOsdPath(arena: std.mem.Allocator, src_nif: []const u8) ![]const u8 {
    if (src_nif.len > 4 and std.ascii.eqlIgnoreCase(src_nif[src_nif.len - 4 ..], ".nif")) {
        return std.fmt.allocPrint(arena, "{s}.osd", .{src_nif[0 .. src_nif.len - 4]});
    }
    return std.fmt.allocPrint(arena, "{s}.osd", .{src_nif});
}

/// 从 "foo.osd\entry" / "foo.osd/entry" 里取 OSD 文件名。
fn osdFileFromDataText(text: []const u8) ?[]const u8 {
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' or text[i] == '/') break;
    }
    if (i == 0 or i == text.len) return null;
    const file = text[0..i];
    if (file.len < 4 or !std.ascii.eqlIgnoreCase(file[file.len - 4 ..], ".osd")) return null;
    return file;
}

fn findRecord(records: []const types.Record, name: []const u8) ?*const types.Record {
    for (records) |*record| {
        if (std.mem.eql(u8, record.name, name)) return record;
    }
    return null;
}

/// 源 zap 的索引必须落在输出形状的顶点范围内；源 NIF 的装备拓扑未重建，正常应全部通过。
fn entryFits(entry: *const osd.Entry, nverts: usize) bool {
    if (entry.idx.len != entry.delta.len) return false;
    for (entry.idx) |vi| {
        if (vi >= nverts) return false;
    }
    return true;
}

/// OSD 条目名在输出工程内唯一；统一加 src_ 前缀，冲突再追加序号。
fn uniqueDataName(
    arena: std.mem.Allocator,
    entries: *const std.ArrayList(osd.OutEntry),
    source_name: []const u8,
) ![]const u8 {
    const trimmed = if (source_name.len > 180) source_name[0..180] else source_name;
    const base = try std.fmt.allocPrint(arena, "src_{s}", .{trimmed});
    if (!entryNameUsed(entries.items, base)) return base;
    var n: usize = 2;
    while (true) : (n += 1) {
        const candidate = try std.fmt.allocPrint(arena, "src_{s}_{d}", .{ trimmed, n });
        if (!entryNameUsed(entries.items, candidate)) return candidate;
    }
}

fn entryNameUsed(entries: []const osd.OutEntry, name: []const u8) bool {
    for (entries) |entry| {
        if (std.mem.eql(u8, entry.name, name)) return true;
    }
    return false;
}

/// 源 zap 名与 UBE 滑块或已保留 zap 重名时加后缀；迁移成功的身体 zap 同样参与去重。
fn uniqueSliderName(
    arena: std.mem.Allocator,
    base: []const u8,
    base_sliders: []const osp.Slider,
    preserved: []const osp.OspSlider,
) ![]const u8 {
    if (!sliderNameExists(base, base_sliders, preserved, "")) return base;
    var n: usize = 0;
    while (true) : (n += 1) {
        const candidate = if (n == 0)
            try std.fmt.allocPrint(arena, "{s} (src)", .{base})
        else
            try std.fmt.allocPrint(arena, "{s} (src {d})", .{ base, n + 1 });
        if (!sliderNameExists(candidate, base_sliders, preserved, "")) return candidate;
    }
}

/// 复制属性，只替换 name；其余 key/value 原样借用。
fn attrsWithName(
    arena: std.mem.Allocator,
    attrs: []const osp.Attr,
    name: []const u8,
) ![]const osp.Attr {
    const out = try arena.alloc(osp.Attr, attrs.len);
    for (attrs, 0..) |a, i| {
        out[i] = .{
            .key = a.key,
            .value = if (std.mem.eql(u8, a.key, "name")) name else a.value,
        };
    }
    return out;
}

/// 清理源 zaptoggles：只保留最终存在的滑块名；重名改名的引用跟随映射。
fn cleanZaptoggles(
    arena: std.mem.Allocator,
    zaps: []osp.OspSlider,
    base_sliders: []const osp.Slider,
    generated_name: []const u8,
    renames: []const types.Rename,
) !void {
    for (zaps) |*zap| {
        var attrs: std.ArrayList(osp.Attr) = .empty;
        for (zap.attrs) |a| {
            if (!std.mem.eql(u8, a.key, "zaptoggles")) {
                try attrs.append(arena, a);
                continue;
            }
            var value: std.ArrayList(u8) = .empty;
            var any = false;
            var it = std.mem.splitScalar(u8, a.value, ';');
            while (it.next()) |raw| {
                const token = std.mem.trim(u8, raw, " \t\r\n");
                if (token.len == 0) continue;
                const final = types.renamed(renames, token);
                if (!sliderNameExists(final, base_sliders, zaps, generated_name)) continue;
                if (any) try value.append(arena, ';');
                try value.appendSlice(arena, final);
                any = true;
            }
            if (any) {
                try value.append(arena, ';');
                try attrs.append(arena, .{
                    .key = a.key,
                    .value = try value.toOwnedSlice(arena),
                });
            }
        }
        zap.attrs = try attrs.toOwnedSlice(arena);
    }
}

fn sliderNameExists(
    name: []const u8,
    base_sliders: []const osp.Slider,
    zaps: []const osp.OspSlider,
    generated_name: []const u8,
) bool {
    if (generated_name.len > 0 and std.mem.eql(u8, name, generated_name)) return true;
    for (base_sliders) |slider| {
        if (std.mem.eql(u8, slider.name, name)) return true;
    }
    for (zaps) |zap| {
        if (osp.attrValue(zap.attrs, "name")) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
    }
    return false;
}
