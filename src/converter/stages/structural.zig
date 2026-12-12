const std = @import("std");
const common = @import("common");
const foundation = @import("foundation");
const log = foundation.log;
const text = foundation.text;
const nifcore = @import("nifcore");
const nifly = @import("nifly");
const bundle = @import("../bundle.zig");
const graft = @import("graft.zig");
const route = @import("../route.zig");
const source = @import("source.zig");
const types = @import("../types.zig");

const SkyrimNIF = nifcore.skyrimnif;

/// Borrowed configuration; the converter and its bundles outlive this call.
pub const Context = struct {
    route: *const route.Route,
    output: *const bundle.LoadedBundle,
};

/// Owns buf and nif; remaining slices borrow the conversion arena or bundle data.
pub const Result = struct {
    buf: []u8,
    nif: SkyrimNIF,
    all_shapes: []const SkyrimNIF.ShapeInfo,
    metas: []const types.Meta,
    use_out: []const usize,
    drop_names: []const []const u8,
    body_names: []const []const u8,
    renames: []const types.Rename,
    embedded: types.EmbeddedBody,
    records: []const types.Record,

    pub fn deinit(self: *Result, allocator: std.mem.Allocator) void {
        self.nif.deinit();
        allocator.free(self.buf);
    }
};

pub fn run(
    ctx: Context,
    arena: std.mem.Allocator,
    allocator: std.mem.Allocator,
    nif_path: []const u8,
    src_buf: []u8,
) !Result {
    var file = try nifly.File.openBuffer(src_buf);
    defer file.deinit();

    const output_route = ctx.route.output_bundle orelse ctx.route.reference;
    const metas = try source.readMetasFrom(arena, allocator, &file);
    const selection = try source.selectBodyShapes(arena, ctx.route.matcher, ctx.route.source, output_route.segments, metas);
    const graft_ids = try route.resolveBody(arena, output_route, selection.signal);

    var use_out: std.ArrayList(usize) = .empty;
    for (graft_ids) |id| {
        const index = bundle.indexOfKey(ctx.output, id) orelse return error.InvalidRoute;
        try use_out.append(arena, index);
    }

    const graft_list = try std.mem.join(allocator, "|", graft_ids);
    defer allocator.free(graft_list);
    log.info("route", "reference={s} output={s} graft=[{s}]", .{
        ctx.route.reference.id,
        output_route.id,
        graft_list,
    });

    var renames: std.ArrayList(types.Rename) = .empty;
    for (use_out.items) |index| {
        const shape = ctx.output.segments[index].shape;
        if (types.metaLookup(metas, shape) == null) continue;
        try renames.append(arena, .{
            .from = shape,
            .to = try std.fmt.allocPrint(arena, "{s}{s}", .{ shape, common.OLD_BODY_SUFFIX }),
        });
    }

    const use_refs = try arena.alloc(graft.RefSource, use_out.items.len);
    for (use_out.items, 0..) |index, i| {
        const seg = ctx.output.segments[index];
        use_refs[i] = .{ .path = seg.nif, .bytes = seg.nif_bytes };
    }

    // 直接在内存中完成 graft，减少一次写盘并复用预加载参考 NIF 字节。
    try graft.graftRefsInto(allocator, &file, use_refs, renames.items);
    const buf = try file.saveBuffer(allocator);
    errdefer allocator.free(buf);

    const body_names = try source.fieldBodyNames(arena, metas, selection.shapes, ctx.route.source.etc_token, renames.items);
    var drop_names: std.ArrayList([]const u8) = .empty;
    try drop_names.appendSlice(arena, body_names);
    for (metas) |meta| {
        if (!ctx.route.source.extra_removal.matches(meta.name)) continue;
        try text.pushUnique(&drop_names, arena, types.renamed(renames.items, meta.name));
    }

    // 预加载 EmbeddedBody 顶点与形状记录，供 Geometry 阶段直接使用。
    var nif = try SkyrimNIF.initBorrowed(allocator, nif_path, buf);
    errdefer nif.deinit();

    const all_shapes = try nif.shapes(arena);

    var ref_names: std.ArrayList([]const u8) = .empty;
    for (use_out.items) |index| try text.pushUnique(&ref_names, arena, ctx.output.segments[index].shape);

    var records: std.ArrayList(types.Record) = .empty;
    for (all_shapes) |info| {
        const name = info.name orelse "";
        if (text.containsName(ref_names.items, name)) continue;
        const pos = try nif.positions(arena, &info);
        const skinned = info.shape.skin >= 0;
        const gpos = if (skinned) try arena.dupe([3]f64, pos) else try nif.to_global(arena, &info, pos);
        try records.append(arena, .{
            .info = info,
            .name = name,
            .pos = pos,
            .gpos = gpos,
            .skinned = skinned,
        });
    }

    const embedded = try source.splitEmbeddedBody(
        arena,
        records.items,
        body_names,
        metas,
        renames.items,
        output_route.segments,
        ctx.route.source.body_part_fallback_tokens,
    );

    return .{
        .buf = buf,
        .nif = nif,
        .all_shapes = all_shapes,
        .metas = metas,
        .use_out = use_out.items,
        .drop_names = drop_names.items,
        .body_names = body_names,
        .renames = renames.items,
        .embedded = embedded,
        .records = records.items,
    };
}
