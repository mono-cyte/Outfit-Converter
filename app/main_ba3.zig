//! `outfit23ba` CLI entry point: Outfit -> CBBE 3BA converter.
//!
//! Minimal 3BA workspace schema (`converter.toml` + optional `recipes/<ModName>.toml`):
//!   - `[paths]`: `ref`, `mods`, `out`, `recipes`, `include`, `exclude`
//!   - `recipes/<ModName>.toml`: `enabled = true|false`

const std = @import("std");
const clap = @import("clap");
const toml = @import("toml");
const foundation = @import("foundation");
const fpath = foundation.path;
const ba3 = @import("ba3");

const cli = @import("cli.zig");
const workspace = @import("workspace.zig");
const state = @import("state.zig");

pub fn main(init: std.process.Init) !void {
    return cli.runMain(Ba3Route, init);
}

pub const Ba3Route = struct {
    pub const exe_name = "outfit23ba";
    pub const route_id = "3ba";
    pub const out_prefix = "[3BA]";
    pub const description = "Outfit -> CBBE 3BA converter";
    pub const Session = ba3.Session;

    pub const run_params = clap.parseParamsComptime(
        \\-h, --help          Display help for run and exit.
        \\-c, --config <str>  Workspace config path (default: converter.toml).
        \\    --ref <str>     Override [paths].ref (relative to CWD).
        \\    --mods <str>    Override [paths].mods (relative to CWD).
        \\    --out <str>     Override [paths].out (relative to CWD).
        \\-f, --force         Ignore incremental state cache and reconvert all selected mods.
        \\-p, --plan          Dry-run: print execution plan without converting.
        \\<str>...            Optional case-insensitive regex mod filters (omit to convert all).
        \\
    );

    pub const CliOverrides = workspace.PathOverrides;

    pub const ModPlan = struct {
        name: []const u8,
        mod_dir: []const u8,
        recipe_path: ?[]const u8,
        enabled: bool,
        options: ba3.Options,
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

    const RawWorkspace = struct {
        paths: workspace.RawPaths = .{},
    };

    const RawRecipe = struct {
        enabled: bool = true,
    };

    pub fn cliOverridesFromArgs(args: anytype) CliOverrides {
        return .{
            .ref_root = args.ref,
            .mods_root = args.mods,
            .out_dir = args.out,
        };
    }

    pub fn pathOnlyOverrides(paths: workspace.PathOverrides) CliOverrides {
        return paths;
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

        var ws_parser = toml.Parser(RawWorkspace).init(a);
        ws_parser.options.disallow_unknown_fields = true;
        const raw_ws = (ws_parser.parseFile(io, config_path) catch |err| {
            workspace.reportTomlError(config_path, err, ws_parser.error_info);
            return err;
        }).value;

        const paths = try workspace.resolvePaths(a, config_path, raw_ws.paths, overrides);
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
            try mods.append(a, .{
                .name = mod_name,
                .mod_dir = try fpath.pathJoin(a, &.{ paths.mods_root, mod_name }),
                .recipe_path = recipe_path,
                .enabled = raw_recipe.enabled,
                .options = .{ .ref_root = paths.ref_root, .out_dir = paths.out_dir },
            });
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
        try h.writeModInputs(allocator, io, mod.mod_dir);
        h.writeStr("refs");
        var paths = try ba3.refs.Paths.init(allocator, ref_root);
        defer paths.deinit();
        for (paths.segments) |seg| {
            h.writeFileStat(io, seg.id, seg.nif);
            if (seg.osd) |osd| {
                if (osd.len > 0) h.writeFileStat(io, seg.id, osd);
            }
        }
        h.writeFileStat(io, "cbbe_body", paths.cbbe_body_nif);
        return h.finalHex();
    }

    pub fn convertMod(gpa: std.mem.Allocator, io: std.Io, mod: *const ModPlan, session: *Session) !void {
        try ba3.convertWithSession(gpa, io, mod.mod_dir, mod.options, session);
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

        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(allocator);
        try workspace.appendFmt(&buf, allocator, "# 3BA recipe for: {s}\n", .{mod.name});
        try buf.appendSlice(allocator, "# Set enabled = false to skip this mod.\n\n# enabled = true\n");

        var f = try std.Io.Dir.cwd().createFile(io, out_path, .{});
        defer f.close(io);
        try f.writeStreamingAll(io, buf.items);
        return out_path;
    }

    pub fn printTableHeader(out: *std.Io.Writer) !void {
        const rule: [62]u8 = @splat('-');
        try out.print("{s:<11} {s:<38} {s}\n", .{ "STATUS", "MOD", "RECIPE" });
        try out.print("{s}\n", .{&rule});
    }

    pub fn printTableRow(out: *std.Io.Writer, status_str: []const u8, m: *const ModPlan) !void {
        const recipe_tag: []const u8 = if (m.recipe_path != null) "custom" else "default";
        try out.print("{s:<11} {s:<38} {s}\n", .{ status_str, m.name, recipe_tag });
    }
};

// ------------------------------------------------------------------ Tests

test "ba3 cli: accepts minimal schema and rejects UBE-only or unknown fields" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    {
        var p = toml.Parser(Ba3Route.RawWorkspace).init(a);
        p.options.disallow_unknown_fields = true;
        const ws = (try p.parseString("[paths]\nmods = \"mods\"\n")).value;
        try std.testing.expectEqualStrings("mods", ws.paths.mods);
    }
    {
        var p = toml.Parser(Ba3Route.RawRecipe).init(a);
        p.options.disallow_unknown_fields = true;
        const r = (try p.parseString("enabled = false\n")).value;
        try std.testing.expect(!r.enabled);
    }
    {
        var p = toml.Parser(Ba3Route.RawRecipe).init(a);
        p.options.disallow_unknown_fields = true;
        try std.testing.expectError(error.UnknownField, p.parseString("gap = 0.5\n"));
        try std.testing.expectError(error.UnknownField, p.parseString("direction = \"ba3\"\n"));
    }
}
