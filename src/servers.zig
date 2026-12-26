//! The servers while `run` is active (spec section 7): the ports they use, the server helper
//! (`serve.zig`) that runs them, the ready check, and stopping them safely. Also `run.lock`,
//! which `setup` and the other commands that change the install take too.

const std = @import("std");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const ctl = @import("ctl.zig");
const game = @import("game.zig");
const layout_mod = @import("layout.zig");
const lock = @import("lock.zig");
const players = @import("players.zig");
const serve = @import("serve.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const system_mod = @import("system.zig");
const win = @import("win.zig");
const words = @import("words.zig");
const zon = @import("zon.zig");
const Events = @import("events.zig").Events;

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    system: system_mod.System,
    runner: builder.Runner,
    events: Events,
    program: system_mod.Program,
    /// The installed version, or null before the first setup.
    selection: ?catalog.Entry,
};

/// The ports the servers use, from their source's config files.
pub const Ports = struct {
    dispatch: u16 = 12401,
    login: u16 = 20100,
    game: u16 = 20501,
    control: u16 = 15810,
    /// The file server's port, for sources that have one.
    files: ?u16 = null,
};

/// The dispatch server's config file, relative to the server's source folder: the table's `files.config`, or for a
/// source whose `build.zig` names it, the default that file gives. Null when it can't be told.
pub fn dispatchConfig(allocator: std.mem.Allocator, io: std.Io, server_code: []const u8, files: sourcetable.RepoFiles) ?[]const u8 {
    switch (files.versions_from) {
        .config => return files.config,
        .build_default => {
            const path = std.fs.path.join(allocator, &.{ server_code, files.config }) catch return null;
            const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024 * 1024)) catch return null;
            return catalog.defaultConfig(text);
        },
    }
}

/// The ports for `selection`'s servers: from their config files, and the file server's from the table.
pub fn portsFor(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, selection: catalog.Entry) !Ports {
    const description = sourcetable.of(selection.source);
    const code = try layout.serverCode(allocator, io, selection);
    var found = ports(allocator, io, code, dispatchConfig(allocator, io, code, description.files));
    for (description.helper) |program| if (program.port) |port| {
        found.files = port;
        break;
    };
    return found;
}

/// Reads the ports from `dispatch_config` (see `dispatchConfig`; null keeps the usual dispatch port), `sdksv/config.zon`
/// and `gamesv/config.zon` in the server's source folder. Anything missing keeps the usual port.
pub fn ports(allocator: std.mem.Allocator, io: std.Io, source: []const u8, dispatch_config: ?[]const u8) Ports {
    const read = struct {
        fn port(a: std.mem.Allocator, i: std.Io, dir: []const u8, file: []const u8, field: []const u8, default: u16) u16 {
            const path = std.fs.path.join(a, &.{ dir, file }) catch return default;
            const text = std.Io.Dir.cwd().readFileAlloc(i, path, a, .limited(1024 * 1024)) catch return default;
            return portIn(a, text, field) orelse default;
        }
    };
    const usual: Ports = .{};
    return .{
        .dispatch = if (dispatch_config) |file| read.port(allocator, io, source, file, "listen_address", usual.dispatch) else usual.dispatch,
        .login = read.port(allocator, io, source, "sdksv/config.zon", "listen_address", usual.login),
        .game = read.port(allocator, io, source, "gamesv/config.zon", "game_bind_address", usual.game),
        .control = read.port(allocator, io, source, "gamesv/config.zon", "ctl_bind_address", usual.control),
    };
}

/// The port in an address such as `.listen_address = "127.0.0.1:12401"` in a config file.
pub fn portIn(allocator: std.mem.Allocator, config: []const u8, field: []const u8) ?u16 {
    var doc = zon.Document.parse(allocator, config) catch return null;
    defer doc.deinit(allocator);
    const address = doc.string(doc.field(.root, field) orelse return null) orelse return null;
    const colon = std.mem.lastIndexOfScalar(u8, address, ':') orelse return null;
    return std.fmt.parseInt(u16, address[colon + 1 ..], 10) catch null;
}

/// Explains each port another program already uses, naming it. `error.Reported` if any is.
pub fn checkPorts(ctx: Context, wanted: Ports) !void {
    var checks: [5]struct { win.Protocol, u16, []const u8 } = .{
        .{ .tcp, wanted.dispatch, "the dispatch server" },
        .{ .tcp, wanted.login, "the login server" },
        .{ .udp, wanted.game, "the game server" },
        .{ .udp, wanted.control, "the game server's control port" },
        .{ .tcp, wanted.files orelse 0, "the file server" },
    };
    const count: usize = if (wanted.files == null) 4 else 5;
    const running = try ctx.system.processes(ctx.allocator);
    var taken = false;
    for (checks[0..count]) |check| {
        const pid = try ctx.system.portUser(ctx.allocator, check[0], check[1]) orelse continue;
        const name = if (win.find(running, pid)) |process| process.name else "a program Windows doesn't name";
        ctx.events.say(.failure, "Port {d}, needed by {s}, is already in use by {s} (process {d}).", .{ check[1], check[2], name, pid });
        taken = true;
    }
    if (!taken) return;
    const programs = try sourcetable.serverProgramsText(ctx.allocator, if (ctx.selection) |selection| selection.source else .battlestats);
    ctx.events.say(.info, "Close that program, then run `ZZZPSTools run` again. If it's {s}, servers started some other way are still running.", .{programs});
    return error.Reported;
}

/// Starts the server helper, in a console window of its own or with none, and returns
/// its process ID. Its stop event is named after this program's process ID.
pub fn start(ctx: Context, window: win.Window, logs: bool) !u32 {
    return startFor(ctx, window, logs, null);
}

/// `start`, giving the helper the values it can't find for itself (Python, the prepared resources) when there are any.
pub fn startFor(ctx: Context, window: win.Window, logs: bool, values: ?serve.RunValues) !u32 {
    var name_buffer: [64]u8 = undefined;
    try ctx.system.createEvent(ctx.allocator, serve.stopEventName(&name_buffer, ctx.program.pid));
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.allocator, &.{ ctx.program.path, "serve", "--for", try std.fmt.allocPrint(ctx.allocator, "{d}", .{ctx.program.pid}) });
    if (logs) try argv.append(ctx.allocator, "--logs");
    if (values) |given| try argv.appendSlice(ctx.allocator, &.{ "--python", given.python, "--resources", given.resources });
    ctx.events.say(.info, "Starting the servers...", .{});
    return ctx.system.startHelper(ctx.allocator, argv.items, ctx.layout.root, window);
}

pub const ready_timeout_ms = 30_000;

/// Waits until the dispatch and login servers (and the file server, if there is one) take connections, then checks a second later
/// that the game server (which can't be asked over UDP) is still running. If a server stops,
/// says which and why, and returns `error.Reported`.
pub fn waitReady(ctx: Context, helper: u32, wanted: Ports, logs: bool) !void {
    const deadline = ctx.system.now() + ready_timeout_ms;
    while (ctx.system.now() < deadline) {
        // A stop asked of a front end ends the wait; the caller stops the servers.
        if (ctx.events.stopAsked()) return error.Interrupted;
        if (ctx.system.exitCode(helper)) |code| return explainEnding(ctx, serve.Ending.fromExitCode(code), logs);
        const files_ready = if (wanted.files) |port| ctx.system.accepts(port) else true;
        if (ctx.system.accepts(wanted.dispatch) and ctx.system.accepts(wanted.login) and files_ready) {
            ctx.system.sleep(1000);
            if (ctx.system.exitCode(helper)) |code| return explainEnding(ctx, serve.Ending.fromExitCode(code), logs);
            return;
        }
        ctx.system.sleep(250);
    }
    ctx.events.say(.failure, "The servers didn't get ready within {d} seconds.", .{ready_timeout_ms / 1000});
    try stop(ctx, helper, ctx.program.pid, false);
    return error.Reported;
}

/// Explains how the server helper ended on its own, and returns `error.Reported`.
pub fn explainEnding(ctx: Context, ending: serve.Ending, logs: bool) error{Reported} {
    switch (ending) {
        .stopped => ctx.events.say(.failure, "The servers stopped.", .{}),
        .missing => {
            const build = if (ctx.selection) |selection| layout_mod.buildFolder(ctx.allocator, selection) catch "" else "";
            const folder = ctx.layout.path(ctx.allocator, &.{ "builds", build, "server" }) catch ctx.layout.root;
            _ = game.explainAntivirusFor(ctx.allocator, ctx.events, folder, ctx.layout.root, if (ctx.selection) |selection| selection.source else null, if (ctx.selection) |selection| selection.client_version else "") catch {};
        },
        .closed => {
            ctx.events.say(.warning, "The servers were stopped from their own window, so changes since the last save may be lost.", .{});
            ctx.events.say(.info, "Next time, stop them with q in this window: changes are saved first.", .{});
        },
        .failed => |index| {
            // Only `run` starts the helper, and only for its active build.
            const program = sourcetable.of(ctx.selection.?.source).helper[index];
            ctx.events.say(.failure, "The {s} stopped with an error, so the other servers were stopped too.", .{program.title});
            if (logs) {
                const name = std.fmt.allocPrint(ctx.allocator, "{s}.log", .{sourcetable.logName(program)}) catch "";
                const path = ctx.layout.path(ctx.allocator, &.{ "server-logs", name }) catch "";
                const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .limited(16 * 1024 * 1024)) catch "";
                ctx.events.say(.info, "The end of its log ({s}):\n{s}", .{ path, builder.lastLines(text, 10) });
            } else {
                ctx.events.say(.info, "To see why, run `ZZZPSTools run --logs` and look at the end of its log in server-logs.", .{});
            }
        },
        .crashed => |code| {
            ctx.events.say(.failure, "The server helper stopped unexpectedly (code 0x{X}).", .{code});
            ctx.events.say(.info, "Run `ZZZPSTools run` again. If it keeps happening, report it with that code.", .{});
        },
    }
    return error.Reported;
}

/// Every account on the server, read from `data/`. UIDs start at `base_player_uid` from
/// the server's `gamesv/config.zon`.
pub fn accounts(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, selection: catalog.Entry) ![]players.Player {
    const source = try layout.serverCode(allocator, io, selection);
    const config_path = try std.fs.path.join(allocator, &.{ source, "gamesv", "config.zon" });
    const config = std.Io.Dir.cwd().readFileAlloc(io, config_path, allocator, .limited(1024 * 1024)) catch "";
    var data = std.Io.Dir.cwd().openDir(io, try layout.path(allocator, &.{"data"}), .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => |e| return e,
    };
    defer data.close(io);
    return players.list(allocator, io, data, players.baseUid(allocator, config));
}

pub fn ctlContext(ctx: Context, selection: catalog.Entry) ctl.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .runner = ctx.runner, .selection = selection };
}

/// Kicks every account off the game server, which saves each as it does. Accounts that
/// aren't logged in are unaffected. Whether every one was saved: a kick that worked, or a
/// player who wasn't logged in, counts; none to kick is true.
pub fn saveEveryone(ctx: Context) !bool {
    const selection = ctx.selection orelse return false;
    const list = accounts(ctx.allocator, ctx.io, ctx.layout, selection) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.say(.warning, "Can't read the list of accounts, so changes weren't saved before stopping.", .{});
        return false;
    };
    var all_saved = true;
    for (list) |player| {
        ctx.events.say(.info, "Saving changes for UID {d}{s}{s}: kicking it from the game server...", .{
            player.uid,
            if (player.username != null) " " else "",
            player.username orelse "",
        });
        switch (try ctl.kick(ctlContext(ctx, selection), player.uid)) {
            .ok => {},
            .no_server => {
                ctx.events.say(.warning, "The game server isn't answering, so changes since the last save may be lost.", .{});
                return false;
            },
            .failed => |text| {
                ctx.events.say(.warning, "Couldn't kick UID {d}:\n{s}", .{ player.uid, text });
                all_saved = false;
            },
            .not_logged_in => ctl.explain(ctx.events, .not_logged_in, player.uid),
            else => |outcome| {
                ctl.explain(ctx.events, outcome, player.uid);
                all_saved = false;
            },
        }
    }
    return all_saved;
}

pub const stop_timeout_ms = 10_000;

/// Saves everyone first when `save_first` (not needed when nobody could have played),
/// then signals the helper started by `run` process `owner_pid` to stop the servers, and
/// closes it if they haven't stopped within 10 seconds. Does nothing when the helper
/// has already ended.
pub fn stop(ctx: Context, helper: u32, owner_pid: u32, save_first: bool) !void {
    _ = try stopSaved(ctx, helper, owner_pid, save_first);
}

/// Stops the servers as `stop` does, and returns whether every player was saved first: false
/// when `save_first` is false, the helper had already ended, or a save failed.
pub fn stopSaved(ctx: Context, helper: u32, owner_pid: u32, save_first: bool) !bool {
    if (ctx.system.exitCode(helper) != null) return false;
    var saved = false;
    // A save that fails mustn't keep the servers running.
    if (save_first) {
        saved = saveEveryone(ctx) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            ctx.events.say(.warning, "Couldn't save changes before stopping.", .{});
            words.report(ctx.events, err);
            break :blk false;
        };
    }
    ctx.events.say(.info, "Stopping the servers...", .{});
    var name_buffer: [64]u8 = undefined;
    _ = ctx.system.signalEvent(ctx.allocator, serve.stopEventName(&name_buffer, owner_pid));
    const deadline = ctx.system.now() + stop_timeout_ms;
    while (ctx.system.exitCode(helper) == null) {
        if (ctx.system.now() >= deadline) {
            // Ending the helper ends the servers too: they're in its job.
            ctx.system.terminate(helper);
            ctx.events.say(.warning, "The servers didn't stop within {d} seconds, so they were closed.", .{stop_timeout_ms / 1000});
            return saved;
        }
        ctx.system.sleep(250);
    }
    ctx.events.say(.success, "The servers have stopped.", .{});
    return saved;
}

/// Takes `run.lock` for `command`. When servers an earlier `run` started are still running,
/// offers to save everyone and stop them first. `error.Reported` when another command holds it.
pub fn takeLock(ctx: Context, root: std.Io.Dir, command: lock.Command) !void {
    const mine: lock.Lock = .{ .command = command, .pid = ctx.program.pid, .program = std.fs.path.basename(ctx.program.path) };
    for (0..2) |_| {
        switch (try lock.acquire(ctx.allocator, ctx.io, root, mine, try ctx.system.processes(ctx.allocator))) {
            .acquired => {
                ctx.events.startFreshLog();
                return;
            },
            .busy => |holder| {
                switch (holder) {
                    .run => if (command == .run)
                        ctx.events.say(.failure, "`ZZZPSTools run` is already active in another window.", .{})
                    else
                        ctx.events.say(.failure, "The servers are running. Stop them first: press q in the window where `ZZZPSTools run` is active.", .{}),
                    .setup => ctx.events.say(.failure, "Setup is running in another window. Wait for it to finish, then try again.", .{}),
                    else => ctx.events.say(.failure, "`ZZZPSTools {s}` is running in another window. Wait for it to finish, then try again.", .{holder.typed()}),
                }
                return error.Reported;
            },
            .servers_left => |held| {
                ctx.events.say(.warning, "Servers started by an earlier `ZZZPSTools run` are still running.", .{});
                if (!try ctx.events.prompter.yesNo("Stop them now? Changes are saved first.", true)) return error.Aborted;
                try stop(ctx, held.helper.?, held.pid, true);
                try lock.remove(ctx.io, root);
            },
        }
    }
    return error.LockBusy;
}

/// `takeLock`, then state.zon read again into `current`. Taking the lock can take a while (servers
/// left running are asked about, saved and stopped first), and this command's own save would undo
/// what another ZZZPSTools saved meanwhile. When another build or game folder was set up meanwhile,
/// what this command has looked at doesn't hold any more: it's refused, and the lock let go.
pub fn takeLockFor(ctx: Context, root: std.Io.Dir, current: *state_mod.State, command: lock.Command) !void {
    try takeLock(ctx, root, command);
    errdefer lock.release(ctx.allocator, ctx.io, root, ctx.program.pid);
    const now = try state_mod.load(ctx.allocator, ctx.io, root);
    if (!sameInstall(current.*, now)) {
        ctx.events.say(.failure, "What's installed was changed in another ZZZPSTools window while this one waited, so nothing was done. Try again.", .{});
        return error.Reported;
    }
    current.* = now;
}

/// Whether both have the same build active for the same game folder (or none).
fn sameInstall(a: state_mod.State, b: state_mod.State) bool {
    return sameText(if (a.active) |build| build.folder else null, if (b.active) |build| build.folder else null) and
        sameText(if (a.game) |known| known.folder else null, if (b.game) |known| known.folder else null);
}

fn sameText(a: ?[]const u8, b: ?[]const u8) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?, b.?);
}

/// The `run` lock when servers started by `run` are running: its holder, or the server
/// helper it started (its window may have been closed). Null when there's no such lock.
pub fn runningFromLock(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, system: system_mod.System) !?lock.Lock {
    const held = lock.read(allocator, io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (held.command != .run) return null;
    const running = try system.processes(allocator);
    if (win.isRunning(running, held.pid, held.program)) return held;
    const helper = held.helper orelse return null;
    if (win.isRunning(running, helper, held.program)) return held;
    return null;
}

/// Whether a `run` (the window's Play, or the command) holds `run.lock` and is still open.
/// Unlike `runningFromLock`, servers left by a `run` that has ended don't count. Takes no lock.
pub fn runOpen(allocator: std.mem.Allocator, io: std.Io, root: std.Io.Dir, system: system_mod.System) !bool {
    const held = lock.read(allocator, io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return false,
    };
    return held.command == .run and win.isRunning(try system.processes(allocator), held.pid, held.program);
}

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

test "ports come from the servers' config files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    try std.testing.expectEqual(@as(?u16, 15810), portIn(allocator, ".{ .game_bind_address = \"127.0.0.1:20501\", .ctl_bind_address = \"127.0.0.1:15810\" }", "ctl_bind_address"));
    try std.testing.expectEqual(@as(?u16, 12401), portIn(allocator, @import("catalog.zig").sample_config, "listen_address"));
    try std.testing.expectEqual(@as(?u16, null), portIn(allocator, ".{ .listen_address = \"nowhere\" }", "listen_address"));

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "sdksv");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "sdksv/config.zon", .data = ".{ .listen_address = \"127.0.0.1:21000\" }" });
    const found = ports(allocator, std.testing.io, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path }), "dpsv/config.zon");
    try std.testing.expectEqual(Ports{ .login = 21000 }, found);
}

fn testContext(allocator: std.mem.Allocator, fake: *testing.FakeSystem, ctl_fake: *testing.FakeCtl, recorder: *Recorder, root: []const u8) Context {
    return .{
        .allocator = allocator,
        .io = std.testing.io,
        .layout = .{ .root = root },
        .system = fake.system(),
        .runner = ctl_fake.runner(),
        .events = recorder.events(),
        .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
        .selection = @import("state.zig").sample_entry,
    };
}

test "a port in use is explained, naming the program using it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{
        .others = &.{.{ .pid = 77, .name = "remielle-dpsv.exe" }},
        .ports = &.{.{ .protocol = .tcp, .port = 12401, .pid = 77 }},
    };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\ZZZPSTools");
    try std.testing.expectError(error.Reported, checkPorts(ctx, .{}));
    try std.testing.expect(recorder.saw("Port 12401, needed by the dispatch server, is already in use by remielle-dpsv.exe (process 77)."));
    try checkPorts(ctx, .{ .dispatch = 12402 });
}

test "a server that stops while starting is named, with the end of its log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(std.testing.io, "server-logs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server-logs/remielle-gamesv.log", .data = "info(remielle-gamesv): loading\nerror(remielle-gamesv): the address 127.0.0.1:20501 is already in use\n" });
    var fake: testing.FakeSystem = .{ .helper_ends = .{ .after = 300, .code = 12 } };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
    const helper = try start(ctx, .hidden, true);
    try std.testing.expectEqualStrings("--logs", fake.helper_argv[4]);
    try std.testing.expectError(error.Reported, waitReady(ctx, helper, .{}, true));
    try std.testing.expect(recorder.saw("The game server stopped with an error, so the other servers were stopped too."));
    try std.testing.expect(recorder.saw("error(remielle-gamesv): the address 127.0.0.1:20501 is already in use"));
}

test "a helper that stops unexpectedly says what to do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{};
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\ZZZPSTools");
    try std.testing.expectEqual(error.Reported, explainEnding(ctx, .{ .crashed = 1 }, false));
    try std.testing.expect(recorder.saw("The server helper stopped unexpectedly (code 0x1)."));
    try std.testing.expect(recorder.saw("Run `ZZZPSTools run` again. If it keeps happening, report it with that code."));
}

test "stopping saves every account first, then waits for the servers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "data");
    var data = try tmp.dir.openDir(io, "data", .{});
    try players.writeSample(io, data, &.{ 1, 2 }, &.{"tester"});
    data.close(io);
    var fake: testing.FakeSystem = .{};
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
    const helper = try start(ctx, .new_console, false);
    try waitReady(ctx, helper, .{}, false);
    try stop(ctx, helper, ctx.program.pid, true);
    try std.testing.expectEqual(@as(usize, 2), ctl_fake.commands.items.len);
    try std.testing.expectEqualStrings("kick-player 666", ctl_fake.commands.items[0]);
    try std.testing.expectEqualStrings("kick-player 667", ctl_fake.commands.items[1]);
    try std.testing.expect(recorder.saw("Saving changes for UID 666 tester: kicking it from the game server..."));
    try std.testing.expect(recorder.saw("The servers have stopped."));
    try std.testing.expectEqual(@as(usize, 0), fake.terminated);
}

test "the lock keeps every command that changes the install apart" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: testing.FakeSystem = .{ .others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }} };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\ZZZPSTools");

    try tmp.dir.writeFile(io, .{ .sub_path = lock.file_name, .data = ".{ .command = .import_save, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    try std.testing.expectError(error.Reported, takeLock(ctx, tmp.dir, .update));
    try std.testing.expectEqual(@as(usize, 0), recorder.fresh_starts);
    try std.testing.expect(recorder.saw("`ZZZPSTools import-save` is running in another window. Wait for it to finish, then try again."));

    try tmp.dir.writeFile(io, .{ .sub_path = lock.file_name, .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    try std.testing.expectError(error.Reported, takeLock(ctx, tmp.dir, .clean));
    try std.testing.expect(recorder.saw("The servers are running. Stop them first: press q in the window where `ZZZPSTools run` is active."));

    // Once that command has ended, its lock is replaced.
    fake.others = &.{};
    try takeLock(ctx, tmp.dir, .rollback);
    try std.testing.expectEqual(lock.Command.rollback, (try lock.read(allocator, io, tmp.dir)).command);
    try std.testing.expectEqual(@as(usize, 1), recorder.fresh_starts);
}

test "servers that don't stop within 10 seconds are closed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{ .ignores_stop = true };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\nowhere");
    const helper = try start(ctx, .hidden, false);
    try stop(ctx, helper, ctx.program.pid, true);
    try std.testing.expectEqual(@as(usize, 1), fake.terminated);
    try std.testing.expect(fake.clock >= stop_timeout_ms);
    try std.testing.expect(recorder.saw("The servers didn't stop within 10 seconds, so they were closed."));
}

test "stopping says whether everyone was saved first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "data");
    var data = try tmp.dir.openDir(io, "data", .{});
    try players.writeSample(io, data, &.{ 1, 2 }, &.{"tester"});
    data.close(io);

    // Everyone kicked.
    {
        var fake: testing.FakeSystem = .{};
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
        const helper = try start(ctx, .hidden, false);
        try std.testing.expect(try stopSaved(ctx, helper, ctx.program.pid, true));
        try std.testing.expectEqual(@as(usize, 2), ctl_fake.commands.items.len);
    }
    // A player who isn't logged in counts as saved.
    {
        var fake: testing.FakeSystem = .{};
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator, .refusal = "error: error: no_entry (0)" };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
        const helper = try start(ctx, .hidden, false);
        try std.testing.expect(try stopSaved(ctx, helper, ctx.program.pid, true));
    }
    // A kick that fails isn't saved.
    {
        var fake: testing.FakeSystem = .{};
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator, .refusal = "error: something else" };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
        const helper = try start(ctx, .hidden, false);
        try std.testing.expect(!try stopSaved(ctx, helper, ctx.program.pid, true));
        try std.testing.expect(recorder.saw("Couldn't kick UID 666:"));
    }
    // No game server to answer isn't saved.
    {
        var fake: testing.FakeSystem = .{};
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator, .refusal = "error: PortUnreachable" };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
        const helper = try start(ctx, .hidden, false);
        try std.testing.expect(!try stopSaved(ctx, helper, ctx.program.pid, true));
        try std.testing.expect(recorder.saw("The game server isn't answering, so changes since the last save may be lost."));
    }
    // Not asked to save: nobody is kicked.
    {
        var fake: testing.FakeSystem = .{};
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
        const helper = try start(ctx, .hidden, false);
        try std.testing.expect(!try stopSaved(ctx, helper, ctx.program.pid, false));
        try std.testing.expectEqual(@as(usize, 0), ctl_fake.commands.items.len);
    }
    // A helper that has already ended isn't saved from, and isn't signalled.
    {
        var fake: testing.FakeSystem = .{ .helper_ends = .{ .after = 100, .code = 0 } };
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
        const helper = try start(ctx, .hidden, false);
        fake.clock = 500;
        try std.testing.expect(!try stopSaved(ctx, helper, ctx.program.pid, true));
        try std.testing.expectEqual(@as(usize, 0), fake.signals);
        try std.testing.expectEqual(@as(usize, 0), ctl_fake.commands.items.len);
    }
}

test "with no accounts, stopping counts everyone as saved" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    var fake: testing.FakeSystem = .{};
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
    const helper = try start(ctx, .hidden, false);
    try std.testing.expect(try stopSaved(ctx, helper, ctx.program.pid, true));
    try std.testing.expectEqual(@as(usize, 0), ctl_fake.commands.items.len);
}

test "a stop asked while the servers start ends the wait at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{ .ready_after = 20_000 };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    recorder.stop_asked = true;
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\nowhere");
    const helper = try start(ctx, .hidden, false);
    // `start` says its own line; waiting says nothing more.
    const said = recorder.log.written().len;
    try std.testing.expectError(error.Interrupted, waitReady(ctx, helper, .{}, false));
    try std.testing.expect(fake.clock < 1000);
    try std.testing.expectEqual(said, recorder.log.written().len);
    try std.testing.expectEqual(@as(usize, 0), fake.signals);
}

test "Kaysanrooms' dispatch port comes from the config its build.zig names" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "server/dpsv");
    try tmp.dir.writeFile(io, .{ .sub_path = "server/build.zig", .data = try testing.kaysanBuildZig(a, "352") });
    try tmp.dir.writeFile(io, .{ .sub_path = "server/dpsv/config.352.zon", .data = ".{ .listen_address = \"127.0.0.1:12411\" }" });
    const server_dir = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "server" });
    try std.testing.expectEqualStrings("dpsv/config.352.zon", dispatchConfig(a, io, server_dir, sourcetable.of(.kaysanrooms).files).?);
    try std.testing.expectEqualStrings("dpsv/config.zon", dispatchConfig(a, io, server_dir, sourcetable.of(.battlestats).files).?);
    try std.testing.expectEqual(@as(u16, 12411), ports(a, io, server_dir, dispatchConfig(a, io, server_dir, sourcetable.of(.kaysanrooms).files)).dispatch);
    try std.testing.expectEqual(Ports{}, ports(a, io, server_dir, null));
    // A build.zig that can't be read, or names no config, gives none.
    try std.testing.expect(dispatchConfig(a, io, "nowhere-at-all", sourcetable.of(.kaysanrooms).files) == null);
}

test "the port hint names each server's own programs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{
        .others = &.{.{ .pid = 77, .name = "python.exe" }},
        .ports = &.{.{ .protocol = .tcp, .port = 12401, .pid = 77 }},
    };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var plain: Recorder = .init(allocator, &.{});
    var ctx = testContext(allocator, &fake, &ctl_fake, &plain, "C:\\ZZZPSTools");
    ctx.selection = testing.kaysanEntry(.battlestats);
    try std.testing.expectError(error.Reported, checkPorts(ctx, .{}));
    try std.testing.expect(plain.saw("If it's remielle-dpsv.exe, remielle-sdksv.exe or remielle-gamesv.exe, servers started some other way are still running."));
    var kaysan: Recorder = .init(allocator, &.{});
    ctx = testContext(allocator, &fake, &ctl_fake, &kaysan, "C:\\ZZZPSTools");
    ctx.selection = testing.kaysanEntry(.kaysanrooms);
    try std.testing.expectError(error.Reported, checkPorts(ctx, .{}));
    try std.testing.expect(kaysan.saw("If it's remielle-dpsv.exe, remielle-sdksv.exe, remielle-gamesv.exe or python.exe, servers started some other way are still running."));
}

test "port 18080 in use is explained, naming the program" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{
        .others = &.{.{ .pid = 77, .name = "python.exe" }},
        .ports = &.{.{ .protocol = .tcp, .port = 18080, .pid = 77 }},
    };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\ZZZPSTools");
    try std.testing.expectError(error.Reported, checkPorts(ctx, .{ .files = 18080 }));
    try std.testing.expect(recorder.saw("Port 18080, needed by the file server, is already in use by python.exe (process 77)."));
    try checkPorts(ctx, .{});
}

test "the servers aren't ready until the file server takes connections" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    {
        var fake: testing.FakeSystem = .{ .refuses = 18080 };
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\nowhere");
        const helper = try start(ctx, .hidden, false);
        try std.testing.expectError(error.Reported, waitReady(ctx, helper, .{ .files = 18080 }, false));
        try std.testing.expect(recorder.saw("The servers didn't get ready within 30 seconds."));
    }
    {
        var fake: testing.FakeSystem = .{ .refuses = 18080 };
        var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
        var recorder: Recorder = .init(allocator, &.{});
        const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\nowhere");
        const helper = try start(ctx, .hidden, false);
        try waitReady(ctx, helper, .{}, false);
    }
}

test "a file server that stops while starting is named, with the end of its own log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(std.testing.io, "server-logs");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "server-logs/file-server.log", .data = "Traceback (most recent call last):\nOSError: [WinError 10048] address in use\n" });
    var fake: testing.FakeSystem = .{ .helper_ends = .{ .after = 300, .code = 13 } };
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = testContext(allocator, &fake, &ctl_fake, &recorder, root);
    ctx.selection = testing.kaysanEntry(.kaysanrooms);
    try std.testing.expectError(error.Reported, waitReady(ctx, try start(ctx, .hidden, true), .{ .files = 18080 }, true));
    try std.testing.expect(recorder.saw("The file server stopped with an error, so the other servers were stopped too."));
    try std.testing.expect(recorder.saw("OSError: [WinError 10048] address in use"));
}

test "run's values reach the helper's command line, and without them it's as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: testing.FakeSystem = .{};
    var ctl_fake: testing.FakeCtl = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    const ctx = testContext(allocator, &fake, &ctl_fake, &recorder, "C:\\nowhere");
    _ = try startFor(ctx, .hidden, true, .{ .python = "C:\\P\\python.exe", .resources = "D:\\r" });
    try std.testing.expectEqual(@as(usize, 9), fake.helper_argv.len);
    try std.testing.expectEqualSlices(u8, "--logs", fake.helper_argv[4]);
    try std.testing.expectEqualStrings("--python", fake.helper_argv[5]);
    try std.testing.expectEqualStrings("C:\\P\\python.exe", fake.helper_argv[6]);
    try std.testing.expectEqualStrings("--resources", fake.helper_argv[7]);
    try std.testing.expectEqualStrings("D:\\r", fake.helper_argv[8]);
    _ = try start(ctx, .hidden, true);
    try std.testing.expectEqual(@as(usize, 5), fake.helper_argv.len);
}
