//! What runs before a server's helper starts, for the servers whose table entry has a prepare
//! step (Kaysanrooms): Python, the check of the game's files, the profile checks and the
//! starter save.

const std = @import("std");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const events_mod = @import("events.zig");
const game_mod = @import("game.zig");
const layout_mod = @import("layout.zig");
const net = @import("net.zig");
const python_mod = @import("python.zig");
const serve = @import("serve.zig");
const sourcetable = @import("sourcetable.zig");
const system_mod = @import("system.zig");
const words = @import("words.zig");
const testing = @import("testing.zig");
const Recorder = events_mod.Recorder;

pub const Context = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    system: system_mod.System,
    /// Runs Python and the profile checks.
    runner: builder.Runner,
    events: events_mod.Events,
};

/// What the check of the game's files (the prepare step) prints, as one JSON line.
pub const Prepared = struct {
    /// The resource list it wrote, absolute or relative to `data\`.
    path: []const u8,
    /// The list's SHA-256, as hex.
    sha256: []const u8,
    /// The client version it found.
    version: []const u8,
    /// Empty when it gives none: the 3.5.1 commits' script prints only the other four.
    audio_revision: []const u8 = "",
    resource_revision: []const u8,
};

/// The first line of `output` (stdout then stderr) that starts with `{`, read as `Prepared`.
/// Null when there's none, or it isn't a JSON object with the four strings it needs.
pub fn parsePrepared(allocator: std.mem.Allocator, output: []const u8) ?Prepared {
    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (!std.mem.startsWith(u8, line, "{")) continue;
        return std.json.parseFromSliceLeaky(Prepared, allocator, line, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch null;
    }
    return null;
}

/// The first of `prepare`'s script, the files it needs and the file that says whether the
/// checks run that isn't in `source_dir`, as the table names it for `version` (relative, for the
/// words). Null when all are there.
pub fn missingFile(allocator: std.mem.Allocator, io: std.Io, source_dir: []const u8, prepare: sourcetable.Prepare, version: []const u8) !?[]const u8 {
    const values: sourcetable.Values = .{ .version = version };
    const when: []const []const u8 = if (prepare.checks_when) |w| &.{w.file} else &.{};
    const lists = [_][]const []const u8{ &.{prepare.script}, prepare.needs, when };
    for (lists) |list| for (list) |pattern| {
        const relative = try sourcetable.fill(allocator, pattern, values);
        if (!try exists(io, try std.fs.path.join(allocator, &.{ source_dir, relative }))) return relative;
    };
    return null;
}

fn exists(io: std.Io, path: []const u8) !bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return true;
}

/// Whether `path` is `folder` or inside it: the same up to a separator, whatever the case.
/// Both are absolute and clean (`layout.cleanPath`).
fn isInside(path: []const u8, folder: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, folder, "\\/");
    if (path.len < trimmed.len or !std.ascii.eqlIgnoreCase(path[0..trimmed.len], trimmed)) return false;
    return path.len == trimmed.len or path[trimmed.len] == '\\' or path[trimmed.len] == '/';
}

/// Whether `prepare`'s checks run for the commit in `source_dir` (`checks_when`), for `version`.
fn checksRun(allocator: std.mem.Allocator, io: std.Io, source_dir: []const u8, prepare: sourcetable.Prepare, version: []const u8) !bool {
    const when = prepare.checks_when orelse return true;
    const path = try std.fs.path.join(allocator, &.{ source_dir, try sourcetable.fill(allocator, when.file, .{ .version = version }) });
    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(16 * 1024 * 1024));
    return std.mem.indexOf(u8, text, when.text) != null;
}

/// Whether `check` needs a value the check of the game's files didn't give.
fn lacksValue(check: sourcetable.Program, prepared: Prepared) bool {
    if (prepared.audio_revision.len > 0) return false;
    for (check.args) |arg| if (std.mem.indexOf(u8, arg, "{audio_revision}") != null) return true;
    return false;
}

/// Runs what `selection`'s server needs before its helper starts, and returns the values the
/// helper needs from it. Null, with nothing run, for a server without a prepare step. In order:
/// the data folder must be outside the game folder; Python 3 is found; the commit must have the
/// files the step needs; the check of the game's files runs in `data\` and what it says is
/// checked; each profile check runs from `<build_folder>\server`, when the commit's own start
/// runs them and the check has the values it needs; the starter save is put in
/// `data\` only when there's no save there. Each failure is explained (`error.Reported`) and
/// leaves nothing running. `build_folder` is the build's folder, `builds\<folder>`.
pub fn run(ctx: Context, selection: catalog.Entry, build_folder: []const u8, game_folder: []const u8) !?serve.RunValues {
    const prepare = sourcetable.of(selection.source).prepare orelse return null;
    const a = ctx.allocator;
    const io = ctx.io;
    const cwd = std.Io.Dir.cwd();
    const name = selection.source.name();

    const data = try layout_mod.cleanPath(a, io, try ctx.layout.path(a, &.{"data"}));
    const source = try layout_mod.cleanPath(a, io, try ctx.layout.serverSource(a, io, selection));
    const game = try layout_mod.cleanPath(a, io, game_folder);

    if (isInside(data, game)) {
        ctx.events.say(.failure, "The ZZZPSTools folder is inside the game folder ({s}), and {s} needs its data folder outside it, so nothing was started.", .{ game, name });
        ctx.events.say(.info, "Move the ZZZPSTools folder out of the game folder, then run `ZZZPSTools run` again.", .{});
        return error.Reported;
    }

    const python = (try python_mod.find(a, io, ctx.system, ctx.runner, ctx.layout.root)) orelse
        return python_mod.refuseMissingForRun(ctx.events, selection.source);

    if (try missingFile(a, io, source, prepare, selection.client_version)) |file| {
        ctx.events.say(.failure, "This {s} commit has no {s}, which it needs to start its servers, so nothing was started.", .{ name, file });
        ctx.events.say(.info, "Run Setup and pick another commit under Version > \"An older commit...\", or update to the newest.", .{});
        return error.Reported;
    }

    // The check of the game's files: `<python> -B <script> <args>`, in data\.
    try cwd.createDirPath(io, data);
    var values: sourcetable.Values = .{ .version = selection.client_version, .source = source, .game = game, .data = data };
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(a, &.{ python, "-B", try std.fs.path.join(a, &.{ source, try sourcetable.fill(a, prepare.script, values) }) });
    for (prepare.args) |arg| try argv.append(a, try sourcetable.fill(a, arg, values));
    const ran = ctx.runner.runFn(ctx.runner.context, a, io, argv.items, data) catch |err| {
        ctx.events.say(.failure, "The check of the game's files for {s} failed, so nothing was started.", .{name});
        words.report(ctx.events, err);
        return error.Reported;
    };
    if (!ran.ok) {
        ctx.events.say(.failure, "The check of the game's files for {s} failed, so nothing was started.", .{name});
        ctx.events.say(.info, "The end of what it printed:\n{s}", .{builder.lastLines(ran.output, 10)});
        return error.Reported;
    }
    const prepared = parsePrepared(a, ran.output) orelse {
        ctx.events.say(.failure, "The check of the game's files for {s} didn't say what it found, so nothing was started.", .{name});
        ctx.events.say(.info, "The end of what it printed:\n{s}", .{builder.lastLines(ran.output, 10)});
        return error.Reported;
    };
    if (!std.mem.eql(u8, catalog.numberPart(prepared.version), catalog.numberPart(selection.client_version))) {
        ctx.events.say(.failure, "The check of the game's files for {s} found {s}, but the installed server is for {s}, so nothing was started.", .{ name, prepared.version, selection.client_version });
        return error.Reported;
    }
    const resources = try std.fs.path.resolveAlloc(a, &.{ data, prepared.path });
    const matches = if (net.sha256File(io, resources)) |digest|
        std.ascii.eqlIgnoreCase(&digest, prepared.sha256)
    else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (!matches) {
        ctx.events.say(.failure, "The resource list the check for {s} wrote ({s}) isn't the one it described, so nothing was started.", .{ name, resources });
        ctx.events.say(.info, "Run `ZZZPSTools run` again. If it keeps happening, report it.", .{});
        return error.Reported;
    }

    // The profile checks, each from the build's server folder, in data\. An older commit's own
    // start runs none (its servers don't know them), and one without an audio revision can't
    // run the check that needs it.
    values.resources = resources;
    values.resource_revision = prepared.resource_revision;
    values.audio_revision = prepared.audio_revision;
    const server_folder = try std.fs.path.join(a, &.{ build_folder, "server" });
    const checks: []const sourcetable.Program = if (try checksRun(a, io, source, prepare, selection.client_version)) prepare.checks else &.{};
    if (checks.len < prepare.checks.len) ctx.events.note("This {s} commit's start runs no profile checks, so none were run.", .{name});
    for (checks) |check| {
        if (lacksValue(check, prepared)) {
            ctx.events.note("The check of the game's files gave no audio revision, so the profile check of the {s} was left out.", .{check.title});
            continue;
        }
        const check_argv = try serve.argvFor(a, check, values, server_folder, null);
        const checked = ctx.runner.runFn(ctx.runner.context, a, io, check_argv, data) catch |err| {
            if (serve.blockedOrMissing(err)) return game_mod.explainAntivirus(ctx.events, server_folder, ctx.layout.root, check.exe);
            ctx.events.say(.failure, "The profile check of the {s} ({s}) couldn't be run, so nothing was started.", .{ check.title, check.exe });
            words.report(ctx.events, err);
            return error.Reported;
        };
        if (!checked.ok) {
            ctx.events.say(.failure, "The {s} ({s}) says it doesn't fit this game version, so nothing was started.", .{ check.title, check.exe });
            ctx.events.say(.info, "The end of what it printed:\n{s}", .{builder.lastLines(checked.output, 10)});
            ctx.events.say(.info, "Run Setup again to rebuild this version, or pick another commit.", .{});
            return error.Reported;
        }
    }

    // The starter save, only when there's no save yet.
    const save_name = std.fs.path.basename(prepare.starter_save);
    const storage = try std.fs.path.join(a, &.{ data, "Persistent", "LocalStorage" });
    const save = try std.fs.path.join(a, &.{ storage, save_name });
    if (!try exists(io, save)) {
        const starter = try std.fs.path.join(a, &.{ source, prepare.starter_save });
        if (!try exists(io, starter)) {
            ctx.events.say(.failure, "This {s} commit has no starter save ({s}), and data\\Persistent\\LocalStorage has none, so nothing was started.", .{ name, prepare.starter_save });
            return error.Reported;
        }
        try cwd.createDirPath(io, storage);
        try cwd.copyFile(starter, cwd, save, io, .{});
        ctx.events.say(.info, "Put the starter save from this {s} commit in data\\Persistent\\LocalStorage\\{s}, since there was no save there yet.", .{ name, save_name });
    }

    return .{ .python = python, .resources = resources };
}

/// A pretend run of `run`: a ZZZPSTools folder with a Kaysanrooms source, its build's three
/// server programs and the resource list the check of the game's files is said to write, a game
/// folder, Python on PATH, and the fake runner answering the check.
const Fixture = struct {
    a: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    game: []const u8,
    data: []const u8,
    build: []const u8,
    source: []const u8,
    manifest: []const u8,
    sha256: []const u8,
    entry: catalog.Entry,
    system: testing.FakeSystem,
    fake: testing.FakeCtl,
    recorder: Recorder,

    const Options = struct {
        entry: catalog.Entry = testing.kaysanEntry(.kaysanrooms),
        /// Puts the ZZZPSTools folder inside the game folder.
        inside_game: bool = false,
    };

    fn init(a: std.mem.Allocator, options: Options) !*Fixture {
        const io = std.testing.io;
        const cwd = std.Io.Dir.cwd();
        const f = try a.create(Fixture);
        f.a = a;
        f.tmp = std.testing.tmpDir(.{});
        f.entry = options.entry;
        const base = try layout_mod.cleanPath(a, io, try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &f.tmp.sub_path }));
        f.game = try std.fs.path.join(a, &.{ base, "game" });
        f.root = try std.fs.path.join(a, &.{ if (options.inside_game) f.game else base, "ZZZPSTools" });
        f.data = try std.fs.path.join(a, &.{ f.root, "data" });
        const layout: layout_mod.Layout = .{ .root = f.root };
        f.source = try layout.serverSource(a, io, f.entry);
        f.build = try layout.path(a, &.{ "builds", try layout_mod.buildFolder(a, f.entry) });

        const version = f.entry.client_version;
        const game_assembly = testing.game_assembly_352;
        try testing.writeKaysanSource(a, io, f.source, version, game_assembly, f.entry.source == .kaysanrooms);
        var server = try cwd.createDirPathOpen(io, try std.fs.path.join(a, &.{ f.build, "server" }), .{});
        defer server.close(io);
        for ([_][]const u8{ "remielle-dpsv.exe", "remielle-sdksv.exe", "remielle-gamesv.exe" }) |exe| try server.writeFile(io, .{ .sub_path = exe, .data = exe });
        try testing.writeKaysanGame(a, io, f.game, version, game_assembly);

        const digits = try sourcetable.named(a, "{digits}", version);
        f.manifest = try std.fs.path.join(a, &.{ f.data, try std.fmt.allocPrint(a, "resource-hotfix-{s}", .{digits}), "res_version" });
        try cwd.createDirPath(io, std.fs.path.dirname(f.manifest).?);
        try cwd.writeFile(io, .{ .sub_path = f.manifest, .data = "pretend resource list" });
        f.sha256 = try a.dupe(u8, &try net.sha256File(io, f.manifest));

        f.system = .{ .path_programs = &.{"C:\\Python312\\python.exe"} };
        f.fake = .{ .allocator = a, .prepared = .{ .ok = true, .output = try preparedOutput(a, .{
            .path = f.manifest,
            .sha256 = f.sha256,
            .version = version,
            .audio_revision = "20949743",
            .resource_revision = "21262118",
        }) } };
        f.recorder = .init(a, &.{});
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
    }

    fn context(f: *Fixture) Context {
        return .{ .allocator = f.a, .io = std.testing.io, .layout = .{ .root = f.root }, .system = f.system.system(), .runner = f.fake.runner(), .events = f.recorder.events() };
    }

    fn go(f: *Fixture) !?serve.RunValues {
        return run(f.context(), f.entry, f.build, f.game);
    }

    /// `path` inside the ZZZPSTools folder.
    fn at(f: *Fixture, path: []const u8) ![]const u8 {
        return std.fs.path.join(f.a, &.{ f.root, path });
    }

    fn read(f: *Fixture, path: []const u8) ![]u8 {
        return std.Io.Dir.cwd().readFileAlloc(std.testing.io, try f.at(path), f.a, .limited(1024 * 1024));
    }

    fn exists(f: *Fixture, path: []const u8) bool {
        _ = std.Io.Dir.cwd().statFile(std.testing.io, f.at(path) catch return false, .{}) catch return false;
        return true;
    }

    /// Deletes the file at `path`.
    fn remove(_: *Fixture, path: []const u8) !void {
        try std.Io.Dir.cwd().deleteFile(std.testing.io, path);
    }
};

/// What the check of the game's files prints: its one JSON line.
fn preparedOutput(a: std.mem.Allocator, prepared: Prepared) ![]u8 {
    return std.fmt.allocPrint(a, "{s}\n", .{try std.json.Stringify.valueAlloc(a, prepared, .{})});
}

fn has(argv: []const []const u8, text: []const u8) bool {
    for (argv) |arg| if (std.mem.eql(u8, arg, text)) return true;
    return false;
}

test "Kaysanrooms is prepared: Python, the check of the game's files, both profile checks, then the starter save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();

    const values = (try f.go()).?;
    try std.testing.expectEqualStrings("C:\\Python312\\python.exe", values.python);
    try std.testing.expectEqualStrings(f.manifest, values.resources);

    try std.testing.expectEqual(@as(usize, 4), f.fake.others.items.len);
    const source = f.source;
    const expected = [_][]const u8{
        "C:\\Python312\\python.exe",                                       "-B",
        try std.fs.path.join(a, &.{ source, "scripts\\client352_assets.py" }), "--client",
        f.game,                                                            "--cdn-config",
        try std.fs.path.join(a, &.{ source, "scripts\\audio_cdn_352.json" }), "--hotfix-config",
        try std.fs.path.join(a, &.{ source, "scripts\\resource_hotfix_352.json" }), "--output",
        try std.fs.path.join(a, &.{ f.data, "resource-hotfix-352" }),      "--prepare",
    };
    const prep = f.fake.others.items[1];
    try std.testing.expectEqual(expected.len, prep.len);
    for (expected, prep) |want, got| try std.testing.expectEqualStrings(want, got);
    try std.testing.expect(!has(prep, "-I") and !has(prep, "-P") and !has(prep, "-E"));
    try std.testing.expectEqualStrings(f.data, f.fake.others_cwd.items[1]);

    const game_check = f.fake.others.items[2];
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.build, "server", "remielle-gamesv.exe" }), game_check[0]);
    try std.testing.expectEqualStrings("--check-profile", game_check[1]);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", game_check[2]);
    try std.testing.expectEqual(@as(usize, 3), game_check.len);
    const dispatch_check = f.fake.others.items[3];
    try std.testing.expect(std.mem.endsWith(u8, dispatch_check[0], "\\server\\remielle-dpsv.exe"));
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", dispatch_check[2]);
    try std.testing.expectEqualStrings("21262118", dispatch_check[3]);
    try std.testing.expectEqualStrings("20949743", dispatch_check[4]);
    try std.testing.expectEqualStrings(f.data, f.fake.others_cwd.items[2]);
    try std.testing.expectEqualStrings(f.data, f.fake.others_cwd.items[3]);
    // ctl commands are counted apart.
    try std.testing.expectEqual(@as(usize, 0), f.fake.commands.items.len);

    try std.testing.expectEqualStrings("pretend starter save", try f.read("data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expect(f.recorder.saw("info: Put the starter save from this Kaysanrooms commit in data\\Persistent\\LocalStorage\\USD_666.bin, since there was no save there yet.\n"));
    // The author's scripts are run where they are, never copied or changed.
    try std.testing.expect(!f.exists("data/client352_assets.py"));
}

test "Kaysanrooms (no voices) is prepared without voice downloads" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{ .entry = testing.kaysanEntry(.kaysanrooms_no_voices) });
    defer f.deinit();
    try std.testing.expect(std.mem.endsWith(u8, f.source, "kaysanrooms-main-" ++ testing.kaysan_main_commit[0..12]));

    const values = (try f.go()).?;
    try std.testing.expectEqualStrings(f.manifest, values.resources);
    const prep = f.fake.others.items[1];
    try std.testing.expect(has(prep, "--prepare"));
    try std.testing.expect(has(prep, "--hotfix-config"));
    try std.testing.expect(!has(prep, "--cdn-config"));
    for (prep) |arg| try std.testing.expect(std.mem.indexOf(u8, arg, "audio_cdn") == null);
    try std.testing.expectEqual(@as(usize, 4), f.fake.others.items.len);
    try std.testing.expect(f.recorder.saw("Put the starter save from this Kaysanrooms (no voices) commit in "));
    try std.testing.expect(!f.recorder.saw("'s starter save") and !f.recorder.saw("' starter save"));
}

/// What an older commit's check of the game's files prints (3.5.1, e.g. d812d44 and 6ddf1ac):
/// four fields, with no audio revision.
fn preparedOutputWithoutAudio(a: std.mem.Allocator, path: []const u8, sha256: []const u8, version: []const u8) ![]u8 {
    const Four = struct { path: []const u8, sha256: []const u8, version: []const u8, resource_revision: []const u8 };
    return std.fmt.allocPrint(a, "{s}\n", .{try std.json.Stringify.valueAlloc(a, Four{ .path = path, .sha256 = sha256, .version = version, .resource_revision = "21085242" }, .{})});
}

test "an older 3.5.1 commit is prepared as its own start does: 351 names, four fields, no profile checks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The 3.5.1 commits' `scripts/Start-Services.ps1`: it prepares and starts, and runs no profile check.
    const start_services_351 =
        "$effectiveJson = & $Python -B (Join-Path $PSScriptRoot 'client351_assets.py') --client $ClientPath --hotfix-config $hotfixConfig --output $effectiveDir --prepare\r\n" ++
        "Start-OwnedService 'dispatch' (Join-Path $bin 'remielle-dpsv.exe') @('-r', ('\"' + $manifest + '\"')) 12401 $false\r\n";
    for ([_]catalog.Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        var entry = testing.kaysanEntry(source);
        entry.client_version = "CNBetaWin3.5.1";
        entry.server.commit = testing.kaysan_351_commit;
        entry.patch.commit = testing.kaysan_351_commit;
        const f = try Fixture.init(a, .{ .entry = entry });
        defer f.deinit();
        try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = try std.fs.path.join(a, &.{ f.source, "scripts", "Start-Services.ps1" }), .data = start_services_351 });
        f.fake.prepared.output = try preparedOutputWithoutAudio(a, f.manifest, f.sha256, "CNBetaWin3.5.1");

        const values = (try f.go()).?;
        try std.testing.expect(std.mem.endsWith(u8, values.resources, "\\resource-hotfix-351\\res_version"));
        const prep = f.fake.others.items[1];
        try std.testing.expect(std.mem.endsWith(u8, prep[2], "\\scripts\\client351_assets.py"));
        for (prep) |arg| try std.testing.expect(std.mem.indexOf(u8, arg, "352") == null);
        try std.testing.expect(has(prep, try std.fs.path.join(a, &.{ f.data, "resource-hotfix-351" })));
        // Python's own check and the check of the game's files; no --check-profile.
        try std.testing.expectEqual(@as(usize, 2), f.fake.others.items.len);
        try std.testing.expect(f.recorder.noted("start runs no profile checks, so none were run."));
        try std.testing.expectEqualStrings("pretend starter save", try f.read("data/Persistent/LocalStorage/USD_666.bin"));
    }
}

test "a commit whose start runs the profile checks, with no audio revision, runs only the game server's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    f.fake.prepared.output = try preparedOutputWithoutAudio(a, f.manifest, f.sha256, "CNBetaWin3.5.2");

    _ = (try f.go()).?;
    try std.testing.expectEqual(@as(usize, 3), f.fake.others.items.len);
    try std.testing.expect(std.mem.endsWith(u8, f.fake.others.items[2][0], "\\server\\remielle-gamesv.exe"));
    try std.testing.expectEqualStrings("--check-profile", f.fake.others.items[2][1]);
    try std.testing.expect(f.recorder.noted("gave no audio revision, so the profile check of the dispatch server was left out."));
}

test "a commit with no Start-Services.ps1 is refused by name, since its checks can't be told" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    try f.remove(try std.fs.path.join(a, &.{ f.source, "scripts", "Start-Services.ps1" }));

    try std.testing.expectError(error.Reported, f.go());
    try std.testing.expect(f.recorder.saw("failure: This Kaysanrooms commit has no scripts\\Start-Services.ps1, which it needs to start its servers, so nothing was started.\n"));
    try std.testing.expectEqual(@as(usize, 1), f.fake.others.items.len);
}

test "a save already there is never replaced by the starter save" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    const io = std.testing.io;
    try std.Io.Dir.cwd().createDirPath(io, try f.at("data/Persistent/LocalStorage"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try f.at("data/Persistent/LocalStorage/USD_666.bin"), .data = "player's save" });

    _ = (try f.go()).?;
    try std.testing.expectEqualStrings("player's save", try f.read("data/Persistent/LocalStorage/USD_666.bin"));
    try std.testing.expect(!f.recorder.saw("starter save"));
}

test "without Python 3 nothing runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    f.fake.python = null;

    try std.testing.expectError(error.Reported, f.go());
    try std.testing.expect(f.recorder.saw("failure: Kaysanrooms needs Python 3 to run, and it isn't installed on this PC (the Microsoft Store's python shortcut doesn't count), so nothing was started.\n"));
    try std.testing.expect(f.recorder.saw("info: Install Python 3 from https://www.python.org/downloads/ and tick \"Add python.exe to PATH\" in its installer, then run `ZZZPSTools run` again.\n"));
    try std.testing.expectEqual(@as(usize, 1), f.fake.others.items.len);
    try std.testing.expect(!has(f.fake.others.items[0], "--prepare"));
    try std.testing.expect(!f.exists("data/Persistent"));

    // No Python on PATH at all runs nothing.
    const none = try Fixture.init(a, .{});
    defer none.deinit();
    none.system.path_programs = &.{};
    try std.testing.expectError(error.Reported, none.go());
    try std.testing.expectEqual(@as(usize, 0), none.fake.others.items.len);
    try std.testing.expect(none.recorder.saw("Kaysanrooms needs Python 3 to run"));
}

test "a ZZZPSTools folder inside the game folder is refused before anything runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{ .inside_game = true });
    defer f.deinit();

    try std.testing.expectError(error.Reported, f.go());
    const said = try std.fmt.allocPrint(a, "failure: The ZZZPSTools folder is inside the game folder ({s}), and Kaysanrooms needs its data folder outside it, so nothing was started.\n", .{f.game});
    try std.testing.expect(f.recorder.saw(said));
    try std.testing.expect(f.recorder.saw("info: Move the ZZZPSTools folder out of the game folder, then run `ZZZPSTools run` again.\n"));
    try std.testing.expectEqual(@as(usize, 0), f.fake.others.items.len);
    try std.testing.expect(!f.exists("data/Persistent"));
}

test "a folder is inside another only at a separator, whatever the case" {
    try std.testing.expect(isInside("D:\\Games\\ZZZ\\ZZZPSTools\\data", "d:\\games\\zzz"));
    try std.testing.expect(isInside("D:\\Games\\ZZZ", "D:\\Games\\ZZZ"));
    try std.testing.expect(isInside("D:\\ZZZPSTools\\data", "D:\\"));
    try std.testing.expect(!isInside("D:\\Games\\ZZZ Tools\\data", "D:\\Games\\ZZZ"));
    try std.testing.expect(!isInside("D:\\Games\\ZZZTools\\data", "D:\\Games\\ZZZ"));
    try std.testing.expect(!isInside("C:\\ZZZPSTools\\data", "D:\\Games\\ZZZ"));
}

test "a commit missing a file the run needs is refused by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    try f.remove(try std.fs.path.join(a, &.{ f.source, "scripts", "resource_hotfix_352.json" }));

    try std.testing.expectError(error.Reported, f.go());
    try std.testing.expect(f.recorder.saw("failure: This Kaysanrooms commit has no scripts\\resource_hotfix_352.json, which it needs to start its servers, so nothing was started.\n"));
    try std.testing.expect(f.recorder.saw("info: Run Setup and pick another commit under Version > \"An older commit...\", or update to the newest.\n"));
    // Only Python's own check ran.
    try std.testing.expectEqual(@as(usize, 1), f.fake.others.items.len);

    // The first missing file is named as the table fills it, a 3.5.1 commit's with 351.
    const prepare = sourcetable.of(.kaysanrooms).prepare.?;
    try std.testing.expectEqualStrings("scripts\\resource_hotfix_352.json", (try missingFile(a, std.testing.io, f.source, prepare, "CNBetaWin3.5.2")).?);
    try std.testing.expectEqualStrings("scripts\\client351_assets.py", (try missingFile(a, std.testing.io, f.source, prepare, "CNBetaWin3.5.1")).?);
    // Kaysanrooms (no voices) doesn't need the voice list.
    try f.remove(try std.fs.path.join(a, &.{ f.source, "scripts", "audio_cdn_352.json" }));
    try std.testing.expectEqualStrings("scripts\\resource_hotfix_352.json", (try missingFile(a, std.testing.io, f.source, sourcetable.of(.kaysanrooms_no_voices).prepare.?, "CNBetaWin3.5.2")).?);
}

test "a check of the game's files that fails stops with its last lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    f.fake.prepared = .{ .ok = false, .output = "Traceback (most recent call last):\nValueError: base descriptor mismatch\n" };

    try std.testing.expectError(error.Reported, f.go());
    try std.testing.expect(f.recorder.saw("failure: The check of the game's files for Kaysanrooms failed, so nothing was started.\n"));
    try std.testing.expect(f.recorder.saw("info: The end of what it printed:\nTraceback (most recent call last):\nValueError: base descriptor mismatch\n"));
    try std.testing.expectEqual(@as(usize, 2), f.fake.others.items.len);
    try std.testing.expect(!f.exists("data/Persistent"));
}

test "what the check of the game's files says is checked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const line = "{\"path\":\"C:\\\\Z\\\\data\\\\resource-hotfix-352\\\\res_version\",\"sha256\":\"ab\",\"version\":\"CNBetaWin3.5.2\",\"audio_revision\":\"20949743\",\"resource_revision\":\"21262118\"}";
    const parsed = parsePrepared(a, line ++ "\r\nWARNING: x\n").?;
    try std.testing.expectEqualStrings("C:\\Z\\data\\resource-hotfix-352\\res_version", parsed.path);
    try std.testing.expectEqualStrings("ab", parsed.sha256);
    try std.testing.expectEqualStrings("CNBetaWin3.5.2", parsed.version);
    try std.testing.expectEqualStrings("20949743", parsed.audio_revision);
    try std.testing.expectEqualStrings("21262118", parsed.resource_revision);
    try std.testing.expect(parsePrepared(a, "Checking the client...\n" ++ line ++ "\n") != null);
    // An older commit's four fields: no audio revision.
    const older = parsePrepared(a, "{\"path\":\"x\",\"sha256\":\"ab\",\"version\":\"CNBetaWin3.5.1\",\"resource_revision\":\"21085242\"}\n").?;
    try std.testing.expectEqualStrings("", older.audio_revision);
    try std.testing.expectEqualStrings("21085242", older.resource_revision);
    try std.testing.expect(parsePrepared(a, "{\"path\":\"x\",\"version\":\"CNBetaWin3.5.2\",\"audio_revision\":\"1\",\"resource_revision\":\"2\"}\n") == null);
    try std.testing.expect(parsePrepared(a, "") == null);
    try std.testing.expect(parsePrepared(a, "{not json\n" ++ line ++ "\n") == null);

    {
        const f = try Fixture.init(a, .{});
        defer f.deinit();
        f.fake.prepared.output = "done\n";
        try std.testing.expectError(error.Reported, f.go());
        try std.testing.expect(f.recorder.saw("failure: The check of the game's files for Kaysanrooms didn't say what it found, so nothing was started.\n"));
        try std.testing.expect(f.recorder.saw("info: The end of what it printed:\ndone\n"));
        try std.testing.expectEqual(@as(usize, 2), f.fake.others.items.len);
    }
    {
        const f = try Fixture.init(a, .{});
        defer f.deinit();
        f.fake.prepared.output = try preparedOutput(a, .{ .path = f.manifest, .sha256 = f.sha256, .version = "CNBetaWin3.5.1", .audio_revision = "1", .resource_revision = "2" });
        try std.testing.expectError(error.Reported, f.go());
        try std.testing.expect(f.recorder.saw("failure: The check of the game's files for Kaysanrooms found CNBetaWin3.5.1, but the installed server is for CNBetaWin3.5.2, so nothing was started.\n"));
        try std.testing.expectEqual(@as(usize, 2), f.fake.others.items.len);
    }
    {
        const f = try Fixture.init(a, .{});
        defer f.deinit();
        f.fake.prepared.output = try preparedOutput(a, .{ .path = f.manifest, .sha256 = "0000000000000000000000000000000000000000000000000000000000000000", .version = "CNBetaWin3.5.2", .audio_revision = "1", .resource_revision = "2" });
        try std.testing.expectError(error.Reported, f.go());
        try std.testing.expect(f.recorder.saw(try std.fmt.allocPrint(a, "failure: The resource list the check for Kaysanrooms wrote ({s}) isn't the one it described, so nothing was started.\n", .{f.manifest})));
        try std.testing.expect(f.recorder.saw("info: Run `ZZZPSTools run` again. If it keeps happening, report it.\n"));
        try std.testing.expectEqual(@as(usize, 2), f.fake.others.items.len);
        try std.testing.expect(!f.exists("data/Persistent"));
    }
    {
        // A list that isn't there is not the one described either.
        const f = try Fixture.init(a, .{});
        defer f.deinit();
        try f.remove(f.manifest);
        try std.testing.expectError(error.Reported, f.go());
        try std.testing.expect(f.recorder.saw("isn't the one it described"));
    }
    {
        // A relative path is found in data\, and the SHA-256 may be upper-case.
        const f = try Fixture.init(a, .{});
        defer f.deinit();
        f.fake.prepared.output = try preparedOutput(a, .{ .path = "resource-hotfix-352\\res_version", .sha256 = try std.ascii.allocUpperString(a, f.sha256), .version = "CNBetaWin3.5.2", .audio_revision = "1", .resource_revision = "2" });
        const values = (try f.go()).?;
        try std.testing.expectEqualStrings(f.manifest, values.resources);
    }
}

test "a profile check that fails stops before the save and the servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    f.fake.check_fails = "remielle-dpsv.exe";

    try std.testing.expectError(error.Reported, f.go());
    try std.testing.expect(f.recorder.saw("failure: The dispatch server (remielle-dpsv.exe) says it doesn't fit this game version, so nothing was started.\n"));
    try std.testing.expect(f.recorder.saw("info: The end of what it printed:\n"));
    try std.testing.expect(f.recorder.saw("info: Run Setup again to rebuild this version, or pick another commit.\n"));
    try std.testing.expectEqual(@as(usize, 4), f.fake.others.items.len);
    try std.testing.expect(!f.exists("data/Persistent"));
    try std.testing.expect(!f.recorder.saw("starter save"));
}

test "a profile check program that's gone is explained as antivirus" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    try f.remove(try std.fs.path.join(a, &.{ f.build, "server", "remielle-gamesv.exe" }));

    try std.testing.expectError(error.Reported, f.go());
    const said = try std.fmt.allocPrint(a, "failure: remielle-gamesv.exe disappeared from {s}. Antivirus software", .{try std.fs.path.join(a, &.{ f.build, "server" })});
    try std.testing.expect(f.recorder.saw(said));
    try std.testing.expectEqual(@as(usize, 3), f.fake.others.items.len);
    try std.testing.expect(!f.exists("data/Persistent"));
}

test "a profile check program antivirus blocks is explained as antivirus; another error is reported" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]anyerror{ error.AccessDenied, error.InvalidExe, error.Unexpected }) |err| {
        const f = try Fixture.init(a, .{});
        defer f.deinit();
        f.fake.check_error = .{ .exe = "remielle-gamesv.exe", .err = err };
        try std.testing.expectError(error.Reported, f.go());
        const said = try std.fmt.allocPrint(a, "failure: remielle-gamesv.exe disappeared from {s}. Antivirus software", .{try std.fs.path.join(a, &.{ f.build, "server" })});
        try std.testing.expect(f.recorder.saw(said));
        try std.testing.expect(f.recorder.saw("Add exclusions for the ZZZPSTools folder"));
        try std.testing.expectEqual(@as(usize, 3), f.fake.others.items.len);
        try std.testing.expect(!f.exists("data/Persistent"));
    }
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    f.fake.check_error = .{ .exe = "remielle-dpsv.exe", .err = error.SystemResources };
    try std.testing.expectError(error.Reported, f.go());
    try std.testing.expect(f.recorder.saw("failure: The profile check of the dispatch server (remielle-dpsv.exe) couldn't be run, so nothing was started.\n"));
    try std.testing.expect(f.recorder.noted("error behind that message: SystemResources"));
    try std.testing.expect(!f.recorder.saw("Antivirus"));
    try std.testing.expectEqual(@as(usize, 4), f.fake.others.items.len);
    try std.testing.expect(!f.exists("data/Persistent"));
}

test "a server without a prepare step runs nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const f = try Fixture.init(a, .{});
    defer f.deinit();
    try std.testing.expect((try run(f.context(), @import("state.zig").sample_entry, f.build, f.game)) == null);
    for ([_]catalog.Source{ .battlestats, .remielle }) |source| {
        var entry = testing.kaysanEntry(.kaysanrooms);
        entry.source = source;
        try std.testing.expect((try run(f.context(), entry, f.build, f.game)) == null);
    }
    try std.testing.expectEqual(@as(usize, 0), f.fake.others.items.len);
    try std.testing.expectEqualStrings("", f.recorder.log.written());
}
