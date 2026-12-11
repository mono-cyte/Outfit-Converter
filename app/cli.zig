//! Route-agnostic subcommand CLI driver (`run` / `list` / `init`).
//!
//! Each conversion route binary (`outfit2ube.exe`, `outfit23ba.exe`, ...) supplies a small `Route`
//! type with its own TOML schema, CLI flags, session, fingerprint callback, and table row formatter.

const std = @import("std");
const clap = @import("clap");
const foundation = @import("foundation");
const log = foundation.log;

const workspace = @import("workspace.zig");
const state = @import("state.zig");

const SubCommand = enum { run, list, init };

const main_parsers = .{
    .command = clap.parsers.enumeration(SubCommand),
};

const main_params = clap.parseParamsComptime(
    \\-h, --help  Display help and exit.
    \\<command>   Subcommand: run | list | init
    \\
);

const list_params = clap.parseParamsComptime(
    \\-h, --help          Display help for list and exit.
    \\-c, --config <str>  Workspace config path (default: converter.toml).
    \\    --ref <str>     Override [paths].ref (relative to CWD).
    \\    --mods <str>    Override [paths].mods (relative to CWD).
    \\    --out <str>     Override [paths].out (relative to CWD).
    \\
);

const init_params = clap.parseParamsComptime(
    \\-h, --help          Display help for init and exit.
    \\-c, --config <str>  Workspace config path (default: converter.toml).
    \\    --mods <str>    Override [paths].mods (relative to CWD).
    \\-f, --force         Overwrite existing recipes/<ModName>.toml.
    \\<str>               Target mod name or unique regex filter.
    \\
);

pub const ModAction = enum { convert, up_to_date, disabled };

pub const PlannedItem = struct {
    mod_index: usize,
    action: ModAction,
    fingerprint: state.Fingerprint,
};

const PlanSummary = struct {
    items: []PlannedItem,
    n_convert: usize = 0,
    n_up_to_date: usize = 0,
    n_disabled: usize = 0,
};

pub fn runMain(comptime Route: type, init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;

    var iter = try init.minimal.args.iterateAllocator(gpa);
    defer iter.deinit();
    _ = iter.next();

    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &main_params, main_parsers, &iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
        .terminating_positional = 0,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch {};
        printMainHelp(Route, io);
        std.process.exit(2);
    };
    defer res.deinit();

    if (res.args.help != 0) {
        printMainHelp(Route, io);
        return;
    }

    const cmd = res.positionals[0] orelse {
        printMainHelp(Route, io);
        std.process.exit(2);
    };

    const exit_code: u8 = switch (cmd) {
        .run => cmdRun(Route, gpa, io, &iter) catch |err| failExit(err),
        .list => cmdList(Route, gpa, io, &iter) catch |err| failExit(err),
        .init => cmdInit(Route, gpa, io, &iter) catch |err| failExit(err),
    };
    if (exit_code != 0) std.process.exit(exit_code);
}

fn buildPlan(
    comptime Route: type,
    gpa: std.mem.Allocator,
    io: std.Io,
    ws: *const Route.Workspace,
    store: *const state.StateStore,
    selected: []const usize,
    force: bool,
) !PlanSummary {
    const items = try gpa.alloc(PlannedItem, selected.len);
    errdefer gpa.free(items);

    var summary = PlanSummary{ .items = items };
    for (selected, 0..) |mod_idx, i| {
        const mod = &ws.mods[mod_idx];
        if (!mod.enabled) {
            items[i] = .{ .mod_index = mod_idx, .action = .disabled, .fingerprint = @splat('0') };
            summary.n_disabled += 1;
            continue;
        }
        const fp = try Route.computeFingerprint(gpa, io, mod, ws.paths.ref_root);
        if (!force and store.isUpToDate(io, ws.paths.out_dir, Route.out_prefix, mod.name, fp)) {
            items[i] = .{ .mod_index = mod_idx, .action = .up_to_date, .fingerprint = fp };
            summary.n_up_to_date += 1;
        } else {
            items[i] = .{ .mod_index = mod_idx, .action = .convert, .fingerprint = fp };
            summary.n_convert += 1;
        }
    }
    return summary;
}

fn cmdRun(comptime Route: type, gpa: std.mem.Allocator, io: std.Io, iter: *std.process.Args.Iterator) !u8 {
    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &Route.run_params, clap.parsers.default, iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch {};
        return 2;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        try printSubHelp(io, Route.exe_name ++ " run [options] [filter...]", &Route.run_params);
        return 0;
    }

    const config_path = res.args.config orelse "converter.toml";
    var ws = try Route.loadWorkspace(gpa, io, config_path, Route.cliOverridesFromArgs(res.args));
    defer ws.deinit();
    warnOrphans(ws.orphan_recipes);

    const selected = try workspace.selectMods(gpa, ws.mods, res.positionals[0]);
    defer gpa.free(selected);

    if (selected.len == 0) {
        log.info("run", "No convertible mods found under {s}", .{ws.paths.mods_root});
        return 0;
    }

    var store = try state.StateStore.load(gpa, io, ws.paths.out_dir, Route.route_id);
    defer store.deinit();

    const plan = try buildPlan(Route, gpa, io, &ws, &store, selected, res.args.force != 0);
    defer gpa.free(plan.items);

    if (res.args.plan != 0) {
        try printPlanTable(Route, io, &ws, &plan);
        return 0;
    }

    if (plan.n_convert == 0) {
        log.info("run", "All selected mods are up-to-date (skipped={d}, disabled={d})", .{ plan.n_up_to_date, plan.n_disabled });
        return 0;
    }

    var session = Route.Session.init(gpa, io, ws.paths.ref_root, plan.n_convert > 1);
    defer session.deinit();

    var converted: usize = 0;
    var failed: usize = 0;

    for (plan.items) |item| {
        const mod = &ws.mods[item.mod_index];
        switch (item.action) {
            .disabled => {
                log.info("run", "Skipping disabled mod: {s}", .{mod.name});
                continue;
            },
            .up_to_date => {
                log.info("run", "Skipping up-to-date mod: {s}", .{mod.name});
                continue;
            },
            .convert => {},
        }

        log.info("run", "Converting [{d}/{d}] mod={s}", .{ converted + failed + 1, plan.n_convert, mod.name });
        Route.convertMod(gpa, io, mod, &session) catch |e| {
            log.err("run", "Mod {s} failed: {s}", .{ mod.name, @errorName(e) });
            failed += 1;
            continue;
        };

        converted += 1;
        store.put(mod.name, item.fingerprint) catch |e| {
            log.warn("state", "Failed to update state record for {s}: {s}", .{ mod.name, @errorName(e) });
            continue;
        };
        store.save(io, ws.paths.out_dir) catch |e| {
            log.warn("state", "Failed to save state file: {s}", .{@errorName(e)});
        };
    }

    if (failed > 0) {
        log.err("run", "Finished: converted={d}, up-to-date={d}, disabled={d}, failed={d}", .{ converted, plan.n_up_to_date, plan.n_disabled, failed });
        return 1;
    }
    log.info("run", "Done: converted={d}, up-to-date={d}, disabled={d}", .{ converted, plan.n_up_to_date, plan.n_disabled });
    return 0;
}

fn cmdList(comptime Route: type, gpa: std.mem.Allocator, io: std.Io, iter: *std.process.Args.Iterator) !u8 {
    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &list_params, clap.parsers.default, iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch {};
        return 2;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        try printSubHelp(io, Route.exe_name ++ " list [options]", &list_params);
        return 0;
    }

    const config_path = res.args.config orelse "converter.toml";
    var ws = try Route.loadWorkspace(gpa, io, config_path, Route.pathOnlyOverrides(.{
        .ref_root = res.args.ref,
        .mods_root = res.args.mods,
        .out_dir = res.args.out,
    }));
    defer ws.deinit();

    var store = try state.StateStore.load(gpa, io, ws.paths.out_dir, Route.route_id);
    defer store.deinit();

    const all_indices = try workspace.selectMods(gpa, ws.mods, &.{});
    defer gpa.free(all_indices);
    const plan = try buildPlan(Route, gpa, io, &ws, &store, all_indices, false);
    defer gpa.free(plan.items);

    try printPlanTable(Route, io, &ws, &plan);
    warnOrphans(ws.orphan_recipes);
    return 0;
}

fn cmdInit(comptime Route: type, gpa: std.mem.Allocator, io: std.Io, iter: *std.process.Args.Iterator) !u8 {
    var diag = clap.Diagnostic{};
    var res = clap.parseEx(clap.Help, &init_params, clap.parsers.default, iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
    }) catch |err| {
        diag.reportToFile(io, .stderr(), err) catch {};
        return 2;
    };
    defer res.deinit();

    if (res.args.help != 0) {
        try printSubHelp(io, Route.exe_name ++ " init [options] <mod>", &init_params);
        return 0;
    }

    const query = res.positionals[0] orelse {
        log.err("init", "Missing target mod name or regex filter", .{});
        try printSubHelp(io, Route.exe_name ++ " init [options] <mod>", &init_params);
        return 2;
    };

    const config_path = res.args.config orelse "converter.toml";
    var ws = try Route.loadWorkspace(gpa, io, config_path, Route.pathOnlyOverrides(.{
        .mods_root = res.args.mods,
    }));
    defer ws.deinit();

    const matched = try workspace.selectMods(gpa, ws.mods, &.{query});
    defer gpa.free(matched);

    if (matched.len != 1) {
        log.err("init", "Filter \"{s}\" matched {d} mods; please provide a more specific pattern:", .{ query, matched.len });
        for (matched) |idx| {
            log.err("init", "  - {s}", .{ws.mods[idx].name});
        }
        return 2;
    }

    const out_path = try Route.writeRecipeScaffold(gpa, io, &ws, &ws.mods[matched[0]], res.args.force != 0);
    defer gpa.free(out_path);
    log.info("init", "Created recipe template: {s}", .{out_path});
    return 0;
}

fn warnOrphans(orphans: []const []const u8) void {
    for (orphans) |fname| {
        log.warn("workspace", "Orphan recipe recipes\\{s}: no matching directory under mods", .{fname});
    }
}

fn printPlanTable(comptime Route: type, io: std.Io, ws: *const Route.Workspace, plan: *const PlanSummary) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writer(io, &buf);
    const out = &w.interface;

    try out.print("Config : {s}\n", .{ws.paths.config_path});
    try out.print("Mods   : {s}\n", .{ws.paths.mods_root});
    try out.print("Ref    : {s}\n", .{ws.paths.ref_root});
    try out.print("Out    : {s}\n\n", .{ws.paths.out_dir});

    try Route.printTableHeader(out);
    for (plan.items) |item| {
        const status_str = switch (item.action) {
            .convert => "CONVERT",
            .up_to_date => "UP-TO-DATE",
            .disabled => "DISABLED",
        };
        try Route.printTableRow(out, status_str, &ws.mods[item.mod_index]);
    }
    try out.print("\nTotal {d} mods: convert={d}, up-to-date={d}, disabled={d}\n", .{
        plan.items.len,
        plan.n_convert,
        plan.n_up_to_date,
        plan.n_disabled,
    });
    try out.flush();
}

fn printMainHelp(comptime Route: type, io: std.Io) void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    const out = &w.interface;
    out.print(
        \\{s} ({s})
        \\Usage: {s} <command> [options]
        \\
        \\Commands:
        \\  run   [options] [filter...]   Incrementally convert mods (shared reference cache across mods)
        \\  list  [options]               List all discovered mods, recipe sources, and incremental status
        \\  init  [options] <mod>         Generate a recipes/<ModName>.toml template for a mod
        \\
        \\Run `{s} <command> --help` for command-specific options.
        \\
    , .{ Route.exe_name, Route.description, Route.exe_name, Route.exe_name }) catch {};
    out.flush() catch {};
}

fn printSubHelp(io: std.Io, usage_line: []const u8, params: []const clap.Param(clap.Help)) !void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stderr().writer(io, &buf);
    const out = &w.interface;
    try out.print("Usage: {s}\n\nOptions:\n", .{usage_line});
    try out.flush();
    try clap.helpToFile(io, .stderr(), clap.Help, params, .{});
}

fn failExit(err: anyerror) u8 {
    log.err("cli", "Aborted: {s}", .{@errorName(err)});
    return 1;
}
