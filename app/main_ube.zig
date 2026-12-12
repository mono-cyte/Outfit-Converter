//! `outfit2ube` CLI entry point: 3BA/CBBE -> UBE outfit converter.
//!
//! Pure UBE workspace schema (`converter.toml` + optional `recipes/<ModName>.toml`):
//!   - `[paths]`: `ref`, `mods`, `out`, `recipes`, `include`, `exclude`
//!   - `[defaults]` & `[presets.<name>]`: `ref`, `gap`, `float_threshold`, `fix_clipping`
//!   - `recipes/<ModName>.toml`: `enabled`, `preset`, `ref`/`gap`/`float_threshold`/`fix_clipping`,
//!     optional local `[presets.<name>]`, and `[[override]]` (`match`, `preset`, params, `skip`)

const std = @import("std");
const clap = @import("clap");
const toml = @import("toml");
const discover = @import("discover");
const foundation = @import("foundation");
const fpath = foundation.path;
const log = foundation.log;
const re = foundation.regex;
const text = foundation.text;
const ube = @import("ube");

const cli = @import("cli.zig");
const workspace = @import("workspace.zig");
const state = @import("state.zig");

pub fn main(init: std.process.Init) !void {
    return cli.runMain(UbeRoute, init);
}

pub const UbeRoute = struct {
    pub const exe_name = "outfit2ube";
    pub const route_id = "ube";
    pub const out_prefix = "[UBE]";
    pub const description = "3BA/CBBE -> UBE outfit converter";
    pub const Session = ube.Session;

    pub const run_params = clap.parseParamsComptime(
        \\-h, --help                  Display help for run and exit.
        \\-c, --config <str>          Workspace config path (default: converter.toml).
        \\    --ref <str>             Override [paths].ref (relative to CWD).
        \\    --mods <str>            Override [paths].mods (relative to CWD).
        \\    --out <str>             Override [paths].out (relative to CWD).
        \\    --ref-name <str>        Override reference variant (e.g. "UBE SE 2.0 Uni_All" or "<release>").
        \\    --gap <f64>             Override min_gap.
        \\    --float-threshold <f64> Override float_threshold (0.5..20.0).
        \\    --fix-clipping <f64>    Override fix_clipping strength (<=0 disables).
        \\-f, --force                 Ignore incremental state cache and reconvert all selected mods.
        \\-p, --plan                  Dry-run: print execution plan without converting.
        \\<str>...                    Optional case-insensitive regex mod filters (omit to convert all).
        \\
    );

    pub const CliOverrides = struct {
        paths: workspace.PathOverrides = .{},
        ref_name: ?[]const u8 = null,
        gap: ?f64 = null,
        float_threshold: ?f64 = null,
        fix_clipping: ?f64 = null,
    };

    pub const EffectiveParams = struct {
        reference: []const u8,
        gap: f64,
        float_threshold: f64,
        fix_clipping: f64,
    };

    pub const ModPlan = struct {
        name: []const u8,
        mod_dir: []const u8,
        recipe_path: ?[]const u8,
        enabled: bool,
        options: ube.Options,
        effective_default: EffectiveParams,
        override_count: usize,
        skip_override_count: usize,
    };

    pub const Workspace = struct {
        arena: std.heap.ArenaAllocator,
        paths: workspace.ResolvedPaths,
        mods: []const ModPlan,
        orphan_recipes: []const []const u8,

        pub fn deinit(self: *Workspace) void {
            self.arena.deinit();
        }
    };

    pub fn cliOverridesFromArgs(args: anytype) CliOverrides {
        return .{
            .paths = .{
                .ref_root = args.ref,
                .mods_root = args.mods,
                .out_dir = args.out,
            },
            .ref_name = args.@"ref-name",
            .gap = args.gap,
            .float_threshold = args.@"float-threshold",
            .fix_clipping = args.@"fix-clipping",
        };
    }

    pub fn pathOnlyOverrides(paths: workspace.PathOverrides) CliOverrides {
        return .{ .paths = paths };
    }

    pub fn loadWorkspace(
        backing: std.mem.Allocator,
        io: std.Io,
        config_path: []const u8,
        overrides: CliOverrides,
    ) !Workspace {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();

        try validateNumericSpec("CLI", .{
            .gap = overrides.gap,
            .float_threshold = overrides.float_threshold,
            .fix_clipping = overrides.fix_clipping,
        });

        var ws_parser = toml.Parser(RawWorkspace).init(a);
        ws_parser.options.disallow_unknown_fields = true;
        const raw_ws = (ws_parser.parseFile(io, config_path) catch |err| {
            workspace.reportTomlError(config_path, err, ws_parser.error_info);
            return err;
        }).value;

        const paths = try workspace.resolvePaths(a, config_path, raw_ws.paths, overrides.paths);
        const presets = try validatePresets(a, config_path, raw_ws.presets);
        const default_spec = try resolveLayerSpec(
            config_path,
            "[defaults]",
            presets,
            raw_ws.defaults.preset,
            .{
                .reference = raw_ws.defaults.ref,
                .gap = raw_ws.defaults.gap,
                .float_threshold = raw_ws.defaults.float_threshold,
                .fix_clipping = raw_ws.defaults.fix_clipping,
            },
        );

        const mod_names = try workspace.discoverModDirs(a, io, paths.mods_root, raw_ws.paths.include, raw_ws.paths.exclude);
        var recipes = try workspace.RecipeIndex.init(a, io, paths.recipes_dir);

        var mods: std.ArrayList(ModPlan) = .empty;
        for (mod_names) |mod_name| {
            const recipe_path = try recipes.matchForMod(a, mod_name);
            var raw_recipe = RawRecipe{};
            if (recipe_path) |full_recipe| {
                var rp = toml.Parser(RawRecipe).init(a);
                rp.options.disallow_unknown_fields = true;
                raw_recipe = (rp.parseFile(io, full_recipe) catch |err| {
                    workspace.reportTomlError(full_recipe, err, rp.error_info);
                    return err;
                }).value;
            }
            const mod_dir = try fpath.pathJoin(a, &.{ paths.mods_root, mod_name });
            try mods.append(a, try buildModPlan(a, mod_name, mod_dir, recipe_path, raw_recipe, presets, default_spec, overrides, paths.ref_root, paths.out_dir));
        }

        return .{
            .arena = arena,
            .paths = paths,
            .mods = try mods.toOwnedSlice(a),
            .orphan_recipes = try recipes.collectOrphans(a),
        };
    }

    pub fn computeFingerprint(
        allocator: std.mem.Allocator,
        io: std.Io,
        mod: *const ModPlan,
        ref_root: []const u8,
    ) !state.Fingerprint {
        var h = state.Hasher.init(route_id, mod.name);
        hashOptions(&h, mod.options);
        try h.writeModInputs(allocator, io, mod.mod_dir);
        try hashRefAssets(allocator, io, &h, mod, ref_root);
        return h.finalHex();
    }

    pub fn convertMod(gpa: std.mem.Allocator, io: std.Io, mod: *const ModPlan, session: *Session) !void {
        _ = try ube.convertWithSession(gpa, io, mod.mod_dir, mod.options, session);
    }

    pub fn writeRecipeScaffold(
        allocator: std.mem.Allocator,
        io: std.Io,
        ws: *const Workspace,
        mod: *const ModPlan,
        force: bool,
    ) ![]u8 {
        const out_path = try workspace.prepareRecipePath(allocator, io, ws.paths.recipes_dir, mod.name, force);
        errdefer allocator.free(out_path);

        var index = try discover.scan(allocator, io, .{ .mod_root = mod.mod_dir, .identity = ube.stripUbe });
        defer index.deinit();
        var sources = try discover.planSources(allocator, &index, .{
            .mode = .mixed,
            .filters = .{ .exclude_path_prefixes = &.{ "actors\\character\\female", "!UBE" } },
        });
        defer sources.deinit();

        var osp_sets: std.ArrayList([]const u8) = .empty;
        defer osp_sets.deinit(allocator);
        var seen = std.StringHashMap(void).init(allocator);
        defer seen.deinit();
        var esp_only: usize = 0;

        for (sources.sources) |src| {
            if (src.source_set) |set_name| {
                if (!seen.contains(set_name)) {
                    try seen.put(set_name, {});
                    try osp_sets.append(allocator, set_name);
                }
            } else {
                esp_only += 1;
            }
        }

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);

        try workspace.appendFmt(&buf, allocator, "# UBE recipe for: {s}\n", .{mod.name});
        try buf.appendSlice(allocator, "# Uncomment fields to override; unset fields inherit [defaults] from converter.toml.\n\n");
        try buf.appendSlice(allocator, "# enabled = true\n");
        try buf.appendSlice(allocator, "# preset = \"\"\n");
        try workspace.appendFmt(&buf, allocator, "# ref = \"{s}\"\n", .{mod.effective_default.reference});
        try workspace.appendFmt(&buf, allocator, "# gap = {d}\n", .{mod.effective_default.gap});
        try workspace.appendFmt(&buf, allocator, "# float_threshold = {d}\n", .{mod.effective_default.float_threshold});
        try workspace.appendFmt(&buf, allocator, "# fix_clipping = {d}\n\n", .{mod.effective_default.fix_clipping});

        if (osp_sets.items.len > 0) {
            try workspace.appendFmt(&buf, allocator, "# Found {d} OSP SliderSet(s) ([[override]].match accepts exact names or regex):\n", .{osp_sets.items.len});
            if (esp_only > 0) {
                try workspace.appendFmt(&buf, allocator, "# ({d} ESP-only fallback item(s) not matched by per-outfit overrides)\n", .{esp_only});
            }
            for (osp_sets.items) |set_name| {
                const escaped = try re.escape(allocator, set_name);
                defer allocator.free(escaped);
                const anchored = try std.fmt.allocPrint(allocator, "^{s}$", .{escaped});
                defer allocator.free(anchored);
                try buf.appendSlice(allocator, "\n# [[override]]\n# match = ");
                try workspace.appendTomlString(&buf, allocator, anchored);
                try buf.appendSlice(allocator, "\n# ref = \"<release>\"\n# gap = 0.1\n# fix_clipping = 0\n# skip = false\n");
            }
        } else {
            try workspace.appendFmt(&buf, allocator, "# No OSP SliderSets found (ESP-only fallback items: {d}).\n", .{esp_only});
        }

        var f = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, buf.items);
        return out_path;
    }

    pub fn printTableHeader(out: *std.Io.Writer) !void {
        const rule: [99]u8 = @splat('-');
        try out.print("{s:<11} {s:<34} {s:<10} {s:<22} {s:<5} {s:<5} {s}\n", .{
            "STATUS", "MOD", "RECIPE", "REF", "GAP", "FIX", "OVERRIDES",
        });
        try out.print("{s}\n", .{&rule});
    }

    pub fn printTableRow(out: *std.Io.Writer, status_str: []const u8, m: *const ModPlan) !void {
        const recipe_tag: []const u8 = if (m.recipe_path != null) "custom" else "default";
        try out.print("{s:<11} {s:<34} {s:<10} {s:<22} {d:<5.2} {d:<5.0} {d}", .{
            status_str,
            m.name,
            recipe_tag,
            m.effective_default.reference,
            m.effective_default.gap,
            m.effective_default.fix_clipping,
            m.override_count,
        });
        if (m.skip_override_count > 0) try out.print(" ({d} skip)", .{m.skip_override_count});
        try out.writeByte('\n');
    }

    // ------------------------------------------------------------------ TOML Schema

    const RawPreset = struct {
        ref: ?[]const u8 = null,
        gap: ?f64 = null,
        float_threshold: ?f64 = null,
        fix_clipping: ?f64 = null,
    };

    const RawDefaults = struct {
        preset: ?[]const u8 = null,
        ref: ?[]const u8 = null,
        gap: ?f64 = null,
        float_threshold: ?f64 = null,
        fix_clipping: ?f64 = null,
    };

    const RawWorkspace = struct {
        paths: workspace.RawPaths = .{},
        defaults: RawDefaults = .{},
        presets: ?toml.HashMap(RawPreset) = null,
    };

    const RawOverride = struct {
        matches: []const []const u8,
        preset: ?[]const u8 = null,
        ref: ?[]const u8 = null,
        gap: ?f64 = null,
        float_threshold: ?f64 = null,
        fix_clipping: ?f64 = null,
        skip: ?bool = null,

        pub fn tomlIntoStruct(ctx: anytype, tab: *toml.Table) !RawOverride {
            const match_entry = tab.fetchRemove("match") orelse {
                try ctx.field_path.append(ctx.alloc, "match");
                return error.MissingRequiredField;
            };
            defer ctx.alloc.free(match_entry.key);

            const matches: []const []const u8 = switch (match_entry.value) {
                .string => |s| blk: {
                    if (s.len == 0) {
                        try ctx.field_path.append(ctx.alloc, "match");
                        return error.InvalidConfig;
                    }
                    const arr = try ctx.alloc.alloc([]const u8, 1);
                    arr[0] = s;
                    break :blk arr;
                },
                .array => |ar| blk: {
                    if (ar.items.len == 0) {
                        try ctx.field_path.append(ctx.alloc, "match");
                        return error.InvalidConfig;
                    }
                    const arr = try ctx.alloc.alloc([]const u8, ar.items.len);
                    for (ar.items, 0..) |item, i| {
                        switch (item) {
                            .string => |s| {
                                if (s.len == 0) {
                                    try ctx.field_path.append(ctx.alloc, "match");
                                    return error.InvalidConfig;
                                }
                                arr[i] = s;
                            },
                            else => {
                                try ctx.field_path.append(ctx.alloc, "match");
                                return error.InvalidValueType;
                            },
                        }
                    }
                    ar.deinit(ctx.alloc);
                    ctx.alloc.destroy(ar);
                    break :blk arr;
                },
                else => {
                    try ctx.field_path.append(ctx.alloc, "match");
                    return error.InvalidValueType;
                },
            };

            var out = RawOverride{ .matches = matches };
            if (tab.fetchRemove("preset")) |e| {
                defer ctx.alloc.free(e.key);
                out.preset = try takeString(ctx, "preset", e.value);
            }
            if (tab.fetchRemove("ref")) |e| {
                defer ctx.alloc.free(e.key);
                out.ref = try takeString(ctx, "ref", e.value);
            }
            if (tab.fetchRemove("gap")) |e| {
                defer ctx.alloc.free(e.key);
                out.gap = try takeFloat(ctx, "gap", e.value);
            }
            if (tab.fetchRemove("float_threshold")) |e| {
                defer ctx.alloc.free(e.key);
                out.float_threshold = try takeFloat(ctx, "float_threshold", e.value);
            }
            if (tab.fetchRemove("fix_clipping")) |e| {
                defer ctx.alloc.free(e.key);
                out.fix_clipping = try takeFloat(ctx, "fix_clipping", e.value);
            }
            if (tab.fetchRemove("skip")) |e| {
                defer ctx.alloc.free(e.key);
                out.skip = switch (e.value) {
                    .boolean => |b| b,
                    else => {
                        try ctx.field_path.append(ctx.alloc, "skip");
                        return error.InvalidValueType;
                    },
                };
            }

            if (ctx.disallow_unknown_fields and tab.count() > 0) {
                var it = tab.iterator();
                while (it.next()) |entry| try ctx.unknown_fields.append(ctx.alloc, entry.key_ptr.*);
                return error.UnknownField;
            }
            var it = tab.iterator();
            while (it.next()) |entry| {
                ctx.alloc.free(entry.key_ptr.*);
                entry.value_ptr.deinit(ctx.alloc);
            }
            tab.deinit();
            return out;
        }

        fn takeString(ctx: anytype, field: []const u8, val: toml.Value) ![]const u8 {
            return switch (val) {
                .string => |s| s,
                else => {
                    try ctx.field_path.append(ctx.alloc, field);
                    return error.InvalidValueType;
                },
            };
        }

        fn takeFloat(ctx: anytype, field: []const u8, val: toml.Value) !f64 {
            return switch (val) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                else => {
                    try ctx.field_path.append(ctx.alloc, field);
                    return error.InvalidValueType;
                },
            };
        }
    };

    const RawRecipe = struct {
        enabled: bool = true,
        preset: ?[]const u8 = null,
        ref: ?[]const u8 = null,
        gap: ?f64 = null,
        float_threshold: ?f64 = null,
        fix_clipping: ?f64 = null,
        presets: ?toml.HashMap(RawPreset) = null,
        override: []const RawOverride = &.{},
    };

    // ------------------------------------------------------------------ Helpers

    const PresetMap = std.StringHashMap(ube.RefSpec);

    fn insertRawPresets(a: std.mem.Allocator, map: *PresetMap, file_path: []const u8, raw_presets: ?toml.HashMap(RawPreset)) !void {
        const rp = raw_presets orelse return;
        var it = rp.map.iterator();
        while (it.next()) |entry| {
            const name = entry.key_ptr.*;
            const v = entry.value_ptr.*;
            const spec = ube.RefSpec{
                .reference = v.ref,
                .gap = v.gap,
                .float_threshold = v.float_threshold,
                .fix_clipping = v.fix_clipping,
            };
            const ctx_label = try std.fmt.allocPrint(a, "{s} [presets.{s}]", .{ file_path, name });
            try validateNumericSpec(ctx_label, spec);
            try map.put(name, spec);
        }
    }

    fn validatePresets(a: std.mem.Allocator, config_path: []const u8, raw_presets: ?toml.HashMap(RawPreset)) !PresetMap {
        var map = PresetMap.init(a);
        try insertRawPresets(a, &map, config_path, raw_presets);
        return map;
    }

    fn mergePresets(a: std.mem.Allocator, file_path: []const u8, global_presets: PresetMap, local_raw: ?toml.HashMap(RawPreset)) !PresetMap {
        if (local_raw == null) return global_presets;
        var merged = PresetMap.init(a);
        var git = global_presets.iterator();
        while (git.next()) |e| try merged.put(e.key_ptr.*, e.value_ptr.*);
        try insertRawPresets(a, &merged, file_path, local_raw);
        return merged;
    }

    fn validateNumericSpec(context: []const u8, spec: ube.RefSpec) !void {
        if (spec.gap) |g| {
            if (!std.math.isFinite(g)) {
                log.err("config", "{s}: gap must be a finite number", .{context});
                return error.InvalidConfig;
            }
        }
        if (spec.float_threshold) |ft| {
            if (!(ft >= 0.5 and ft <= 20.0)) {
                log.err("config", "{s}: float_threshold={d} out of range [0.5, 20.0]", .{ context, ft });
                return error.InvalidConfig;
            }
        }
        if (spec.fix_clipping) |fc| {
            if (!std.math.isFinite(fc)) {
                log.err("config", "{s}: fix_clipping must be a finite number", .{context});
                return error.InvalidConfig;
            }
        }
    }

    fn mergeSpec(base: ube.RefSpec, top: ube.RefSpec) ube.RefSpec {
        return .{
            .reference = top.reference orelse base.reference,
            .gap = top.gap orelse base.gap,
            .float_threshold = top.float_threshold orelse base.float_threshold,
            .fix_clipping = top.fix_clipping orelse base.fix_clipping,
            .skip = top.skip orelse base.skip,
        };
    }

    fn resolveLayerSpec(
        file_path: []const u8,
        section: []const u8,
        presets: PresetMap,
        preset_name: ?[]const u8,
        direct: ube.RefSpec,
    ) !ube.RefSpec {
        var base = ube.RefSpec{};
        if (preset_name) |pname| {
            base = presets.get(pname) orelse {
                log.err("config", "{s} ({s}): undefined preset \"{s}\"", .{ file_path, section, pname });
                return error.UnknownPreset;
            };
        }
        const merged = mergeSpec(base, direct);
        try validateNumericSpec(file_path, merged);
        return merged;
    }

    fn buildModPlan(
        a: std.mem.Allocator,
        mod_name: []const u8,
        mod_dir: []const u8,
        recipe_path: ?[]const u8,
        raw: RawRecipe,
        presets: PresetMap,
        default_spec: ube.RefSpec,
        overrides: CliOverrides,
        ref_root: []const u8,
        out_dir: []const u8,
    ) !ModPlan {
        const src_label = recipe_path orelse mod_name;
        const cli_spec = ube.RefSpec{
            .reference = overrides.ref_name,
            .gap = overrides.gap,
            .float_threshold = overrides.float_threshold,
            .fix_clipping = overrides.fix_clipping,
        };

        const effective_presets = try mergePresets(a, src_label, presets, raw.presets);
        const recipe_spec = try resolveLayerSpec(src_label, "recipe", effective_presets, raw.preset, .{
            .reference = raw.ref,
            .gap = raw.gap,
            .float_threshold = raw.float_threshold,
            .fix_clipping = raw.fix_clipping,
        });

        var per_outfit: std.ArrayList(ube.PerOutfit) = .empty;
        var skip_count: usize = 0;
        for (raw.override, 0..) |ov, idx| {
            const sec = try std.fmt.allocPrint(a, "override[{d}]", .{idx});
            const ov_base = try resolveLayerSpec(src_label, sec, effective_presets, ov.preset, .{
                .reference = ov.ref,
                .gap = ov.gap,
                .float_threshold = ov.float_threshold,
                .fix_clipping = ov.fix_clipping,
                .skip = ov.skip,
            });
            const ov_final = mergeSpec(ov_base, cli_spec);
            if (ov_final.skip == true) skip_count += ov.matches.len;
            for (ov.matches) |m| {
                re.validate(a, m) catch |err| {
                    log.err("config", "{s} ({s}.match): invalid regex \"{s}\" ({s})", .{ src_label, sec, m, @errorName(err) });
                    return error.InvalidRegex;
                };
                try per_outfit.append(a, .{ .key = m, .spec = ov_final });
            }
        }

        const final_default = mergeSpec(default_spec, cli_spec);
        const final_tuning = mergeSpec(recipe_spec, cli_spec);
        const eff = mergeSpec(final_default, final_tuning);
        const per_outfit_slice = try per_outfit.toOwnedSlice(a);

        return .{
            .name = mod_name,
            .mod_dir = mod_dir,
            .recipe_path = recipe_path,
            .enabled = raw.enabled,
            .options = .{
                .fallback = ube.release,
                .ref_root = ref_root,
                .out_dir = out_dir,
                .default = final_default,
                .tuning = final_tuning,
                .per_outfit = per_outfit_slice,
            },
            .effective_default = .{
                .reference = eff.reference orelse ube.release,
                .gap = eff.gap orelse 0.1,
                .float_threshold = eff.float_threshold orelse 4.0,
                .fix_clipping = eff.fix_clipping orelse 0.0,
            },
            .override_count = per_outfit_slice.len,
            .skip_override_count = skip_count,
        };
    }

    fn hashSpec(h: *state.Hasher, s: ube.RefSpec) void {
        h.writeOptStr(s.reference);
        h.writeOptF64(s.gap);
        h.writeOptF64(s.float_threshold);
        h.writeOptF64(s.fix_clipping);
        h.writeOptBool(s.skip);
    }

    fn hashOptions(h: *state.Hasher, o: ube.Options) void {
        h.writeStr(o.fallback);
        hashSpec(h, o.default);
        hashSpec(h, o.tuning);
        h.writeU64(o.per_outfit.len);
        for (o.per_outfit) |po| {
            h.writeStr(po.key);
            hashSpec(h, po.spec);
        }
    }

    fn hashRefAssets(allocator: std.mem.Allocator, io: std.Io, h: *state.Hasher, mod: *const ModPlan, ref_root: []const u8) !void {
        h.writeStr("refs");
        var refs_list: std.ArrayList([]const u8) = .empty;
        defer refs_list.deinit(allocator);
        try text.pushUnique(&refs_list, allocator, mod.effective_default.reference);
        try text.pushUnique(&refs_list, allocator, mod.options.fallback);
        for (mod.options.per_outfit) |po| {
            if (po.spec.skip == true) continue;
            if (po.spec.reference) |r| try text.pushUnique(&refs_list, allocator, r);
        }
        std.sort.heap([]const u8, refs_list.items, {}, struct {
            fn lessThan(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.lessThan(u8, a, b);
            }
        }.lessThan);

        var base_paths = try ube.refs.Paths.init(allocator, io, ube.release, ref_root);
        defer base_paths.deinit();
        for (base_paths.release_segments) |seg| {
            h.writeFileStat(io, seg.id, seg.nif);
            if (seg.osd) |osd| h.writeFileStat(io, seg.id, osd);
        }
        h.writeFileStat(io, "conv_nif", base_paths.conv_nif);
        h.writeFileStat(io, "conv_osd", base_paths.conv_osd);
        h.writeFileStat(io, "t3_ref", base_paths.t3_ref);

        for (refs_list.items) |ref_name| {
            if (ube.refs.isRelease(ref_name)) continue;
            var uni_paths = ube.refs.Paths.init(allocator, io, ref_name, ref_root) catch |err| switch (err) {
                error.InvalidReference => {
                    h.writeStr("uni_unresolved");
                    h.writeStr(ref_name);
                    continue;
                },
                else => return err,
            };
            defer uni_paths.deinit();
            const seg = uni_paths.uni_segments[0];
            h.writeFileStat(io, "uni_nif", seg.nif);
            if (seg.osd) |osd| h.writeFileStat(io, "uni_osd", osd);
            if (seg.sliders_osp) |osp| h.writeFileStat(io, "uni_osp", osp);
            h.writeOptStr(seg.shape);
            h.writeOptStr(seg.sliders_set);
        }
    }
};

// ------------------------------------------------------------------ Tests

test "ube cli: presets (global + local), overrides, CLI priority, and config fingerprint" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const ws_toml =
        \\[paths]
        \\ref = "../ref"
        \\mods = "mods"
        \\out = "out"
        \\exclude = ["backup"]
        \\
        \\[defaults]
        \\preset = "base"
        \\fix_clipping = 50
        \\
        \\[presets.base]
        \\ref = "UBE SE 2.0 Uni_All"
        \\gap = 0.2
        \\float_threshold = 4.5
        \\
        \\[presets.straps]
        \\ref = "<release>"
        \\gap = 0.1
        \\fix_clipping = 0
        \\
    ;
    var ws_p = toml.Parser(UbeRoute.RawWorkspace).init(a);
    ws_p.options.disallow_unknown_fields = true;
    const raw_ws = (try ws_p.parseString(ws_toml)).value;

    const presets = try UbeRoute.validatePresets(a, "converter.toml", raw_ws.presets);
    const def = try UbeRoute.resolveLayerSpec("converter.toml", "[defaults]", presets, raw_ws.defaults.preset, .{
        .reference = raw_ws.defaults.ref,
        .gap = raw_ws.defaults.gap,
        .float_threshold = raw_ws.defaults.float_threshold,
        .fix_clipping = raw_ws.defaults.fix_clipping,
    });

    const recipe_toml =
        \\preset = "local_armor"
        \\
        \\[presets.local_armor]
        \\gap = 0.6
        \\
        \\[presets.straps]
        \\ref = "<release>"
        \\gap = 0.3
        \\fix_clipping = 0
        \\
        \\[[override]]
        \\match = "Straps.*"
        \\preset = "straps"
        \\
        \\[[override]]
        \\match = ["Top A", "Top B"]
        \\skip = true
        \\
    ;
    var rp = toml.Parser(UbeRoute.RawRecipe).init(a);
    rp.options.disallow_unknown_fields = true;
    const raw_r = (try rp.parseString(recipe_toml)).value;

    const plan = try UbeRoute.buildModPlan(a, "MyMod", "mods\\MyMod", "recipes\\MyMod.toml", raw_r, presets, def, .{ .fix_clipping = 25 }, "ref", "out");
    try std.testing.expectEqual(@as(f64, 0.6), plan.effective_default.gap);
    try std.testing.expectEqual(@as(f64, 25.0), plan.effective_default.fix_clipping);
    try std.testing.expectEqual(@as(usize, 3), plan.override_count);
    try std.testing.expectEqual(@as(usize, 2), plan.skip_override_count);
    try std.testing.expectEqual(@as(f64, 0.3), plan.options.per_outfit[0].spec.gap.?);

    var h1 = state.Hasher.init("ube", "MyMod");
    UbeRoute.hashOptions(&h1, plan.options);
    var h2 = state.Hasher.init("ube", "MyMod");
    var alt_opts = plan.options;
    alt_opts.default.fix_clipping = 0;
    UbeRoute.hashOptions(&h2, alt_opts);
    try std.testing.expect(!std.mem.eql(u8, &h1.finalHex(), &h2.finalHex()));
}

test "ube cli: rejects unknown fields (including removed direction), bad preset, and invalid regex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    {
        var p = toml.Parser(UbeRoute.RawWorkspace).init(a);
        p.options.disallow_unknown_fields = true;
        try std.testing.expectError(error.UnknownField, p.parseString("typo = 1\n"));
    }
    {
        var p = toml.Parser(UbeRoute.RawRecipe).init(a);
        p.options.disallow_unknown_fields = true;
        try std.testing.expectError(error.UnknownField, p.parseString("direction = \"ba3\"\n"));
    }
    {
        var p = toml.Parser(UbeRoute.RawRecipe).init(a);
        p.options.disallow_unknown_fields = true;
        try std.testing.expectError(error.UnknownField, p.parseString("[[override]]\nmatch = \"A\"\nfoo = 1\n"));
    }
    {
        const empty_presets = UbeRoute.PresetMap.init(a);
        try std.testing.expectError(error.UnknownPreset, UbeRoute.resolveLayerSpec("recipes\\X.toml", "recipe", empty_presets, "missing", .{}));
    }
    {
        var p = toml.Parser(UbeRoute.RawRecipe).init(a);
        p.options.disallow_unknown_fields = true;
        const raw = (try p.parseString("[[override]]\nmatch = \"[unclosed\"\nskip = true\n")).value;
        const empty_presets = UbeRoute.PresetMap.init(a);
        try std.testing.expectError(error.InvalidRegex, UbeRoute.buildModPlan(a, "M", "mods\\M", "recipes\\M.toml", raw, empty_presets, .{}, .{}, "ref", "out"));
    }
}
