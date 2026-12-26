//! ZZZPSTools: installs, updates and runs a Zenless Zone Zero private server.

const std = @import("std");
const zift = @import("zift");
const build_options = @import("build_options");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const Console = @import("console.zig").Console;
const gamefiles = @import("gamefiles.zig");
const gui = @import("gui.zig");
const livesetup = @import("livesetup.zig");
const voiceimport = @import("voiceimport.zig");
const importsave = @import("importsave.zig");
const Layout = @import("layout.zig").Layout;
const log_mod = @import("log.zig");
const logs = @import("logs.zig");
const menus = @import("menus.zig");
const net = @import("net.zig");
const rollback = @import("rollback.zig");
const run = @import("run.zig");
const serve = @import("serve.zig");
const setup = @import("setup.zig");
const status = @import("status.zig");
const selfupdate = @import("selfupdate.zig");
const system_mod = @import("system.zig");
const update = @import("update.zig");
const win = @import("win.zig");
const words = @import("words.zig");
const crash = @import("gui/crash.zig");

/// A panic in the window is logged and explained (gui/crash.zig); then Zig's own handler runs,
/// so the command line's panic stays as it was.
pub const panic = std.debug.FullPanic(panicked);

fn panicked(msg: []const u8, first_trace_addr: ?usize) noreturn {
    crash.onPanic(msg);
    std.debug.defaultPanic(msg, first_trace_addr);
}

pub const version = build_options.version;

/// `setup`'s help line: it names a source switch only while Setup offers more than one server.
const setup_help = if (catalog.offered.len > 1)
    "  setup    Install the server and patch, or switch source or version"
else
    "  setup    Install the server and patch, or switch version";

/// What `run` says about an option it doesn't know.
const run_refusal = "`run` only takes --console or --no-console, --logs or --no-logs, --summary or --no-summary, and --logger or --no-logger.";

const usage =
    \\ZZZPSTools {s}: installs and runs a Zenless Zone Zero private server.
    \\
    \\Usage: ZZZPSTools <command>
    \\
    \\
++ setup_help ++
    \\
    \\  run      Start the servers and the game; they stop safely when the game closes
    \\  ctl      Change characters, W-Engines, discs and Shiyu Defense / Deadly Assault
    \\           while the servers run
    \\  update   Get newer server and patch versions, or a newer game version
    \\           (update <file>... updates the game with a .ziff, or with hdiff packages;
    \\           update --commit <id> installs that server commit)
    \\  update-tool
    \\           Update ZZZPSTools itself to the newest release
    \\  rollback Switch back to the build before the last update
    \\  import-save <file>
    \\           Use a save file (USD_<number>.bin) as a player's save
    \\  logs     Open the battle-logs folder (logs --site also opens ZZZ Combat Analytics)
    \\  clean    Remove leftover files from the game's StreamingAssets folder
    \\  verify   Check every game file is there and undamaged
    \\  status   Show what's installed, available updates, the game and its players
    \\  live-audio [on|off]
    \\           Play the beta with the live game's voices and sounds, or stop
    \\  voices [yes|delete]
    \\           Kaysanrooms only: put the live game's voices into the beta, or delete held ones
    \\  gui      Open the ZZZPSTools window
    \\  help     Show this text
    \\
    \\run asks whether to show the server console and to save server logs. To answer
    \\in advance, add --console or --no-console, and --logs or --no-logs.
    \\
    \\On battle-stats, run shows a summary after each battle. Press b while run is
    \\active, or add --summary or --no-summary, to turn the summaries on or off.
    \\Your choice is remembered.
    \\
    \\If you have your own combat logger (battle-stats only), run --logger turns it on
    \\and run --no-logger turns it off.
    \\
;

pub const Command = enum { setup, status, run, ctl, update, rollback, @"import-save", logs, clean, verify, @"live-audio", voices, @"update-tool", gui, help, serve };

/// A command and the options typed after it.
pub const Invocation = struct {
    command: Command,
    options: []const [:0]const u8 = &.{},
};

extern "kernel32" fn GetConsoleProcessList(list: [*]u32, count: u32) callconv(.winapi) u32;

/// How many programs share this console: 1 when ZZZPSTools opened it itself.
fn consoleProcesses() u32 {
    var ids: [4]u32 = undefined;
    return GetConsoleProcessList(&ids, ids.len);
}

/// What the window needs. Its tasks get the network, the programs it starts and Windows
/// itself as a command gets them, without the console. They live in the arena, so they
/// outlive the window.
fn windowContext(init: std.process.Init, opened: gui.Opened) !gui.Context {
    const arena = init.arena.allocator();
    const io = init.io;
    const http = try arena.create(net.Http);
    http.* = .init(init.gpa, io);
    http.client.initDefaultProxies(arena, init.environ_map) catch {};
    const processes = try arena.create(builder.Processes);
    processes.* = .{};
    const real = try arena.create(system_mod.Real);
    real.* = .{ .io = io };
    var version_buffer: [32]u8 = undefined;
    return .{
        .allocator = arena,
        .io = io,
        .layout = .{ .root = try std.process.executableDirPathAlloc(io, arena) },
        .version = version,
        .windows = try arena.dupe(u8, log_mod.windowsVersion(&version_buffer)),
        .opened = opened,
        .runtime_folder = init.environ_map.get("WEBVIEW2_BROWSER_EXECUTABLE_FOLDER"),
        .net = http.net(),
        .runner = processes.runner(),
        .system = real.system(),
        .program = try system_mod.Program.current(io, arena),
    };
}

/// Opens the window and runs it until it closes. When its context can't be made there's no
/// console to say so, so the "couldn't open" box does.
fn openWindow(init: std.process.Init, opened: gui.Opened) u8 {
    const ctx = windowContext(init, opened) catch return gui.failBox(init.arena.allocator(), gui.e_fail);
    return gui.run(ctx);
}

/// The command in `args` (program name first), or null when it isn't one. Only some
/// commands take options; each checks its own.
pub fn parseCommand(args: []const [:0]const u8) ?Invocation {
    if (args.len < 2) return .{ .command = .help };
    const name = args[1];
    if (std.mem.eql(u8, name, "--help") or std.mem.eql(u8, name, "-h") or std.mem.eql(u8, name, "/?")) return .{ .command = .help };
    const command = std.meta.stringToEnum(Command, name) orelse return null;
    const options = args[2..];
    const takes_options = switch (command) {
        .run, .serve, .update, .@"import-save", .logs, .@"live-audio", .voices => true,
        else => false,
    };
    if (options.len != 0 and !takes_options) return null;
    if ((command == .@"live-audio" or command == .voices) and options.len > 1) return null;
    return .{ .command = command, .options = options };
}

/// Look-only commands add to the log; the ones that take run.lock start it fresh (spec 4.2).
pub fn logMode(command: Command) log_mod.Mode {
    return switch (command) {
        .status, .ctl, .logs => .add,
        else => .fresh_at_lock,
    };
}

/// The log's last line for `command`: done, cancelled, Ctrl+C or which error.
/// `error.Unfinished` stands for ending early, before an outcome was known.
pub fn endLine(arena: std.mem.Allocator, command: Command, err: ?anyerror) ![]const u8 {
    const name = @tagName(command);
    const e = err orelse return std.fmt.allocPrint(arena, "{s} ended: done (exit code 0)", .{name});
    return switch (e) {
        error.Interrupted => std.fmt.allocPrint(arena, "{s} ended: stopped by Ctrl+C (exit code 1)", .{name}),
        error.Aborted => std.fmt.allocPrint(arena, "{s} ended: cancelled (exit code 1)", .{name}),
        error.Unfinished => std.fmt.allocPrint(arena, "{s} ended: stopped (exit code 1)", .{name}),
        else => std.fmt.allocPrint(arena, "{s} ended: stopped with an error ({s}) (exit code 1)", .{ name, @errorName(e) }),
    };
}

/// `ZZZPSTools update-tool`: the window reopens on the new version; a terminal's command ends,
/// so the next one uses it.
fn updateTool(ctx: setup.Context) !void {
    if (try selfupdate.run(ctx, version) != null) ctx.events.say(.info, "Run your command again to use it.", .{});
}

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    // A double-click, or `gui`, opens the window. Decided before any console set-up, since
    // the window has no console.
    {
        const args = try init.minimal.args.toSlice(arena);
        // What an update of ZZZPSTools left: the old program and documents, once nothing runs
        // them. Not for the server helper, which starts with the servers.
        const helper = args.len >= 2 and std.mem.eql(u8, args[1], "serve");
        if (!helper) if (std.process.executablePathAlloc(io, arena)) |own| selfupdate.tidy(arena, io, own) else |_| {};
        const relaunched = init.environ_map.get(gui.relaunched_variable);
        const opened = gui.openedFor(args, relaunched);
        switch (gui.startMode(args, consoleProcesses(), relaunched != null)) {
            .window => return openWindow(init, opened),
            .relaunch => {
                // A console was made for the start (older Windows for a double-click, or the
                // terminal `gui` was typed in): a fresh copy without one opens the window, and
                // this one ends, taking its own console with it.
                if (opened == .gui_command) {
                    var stdout_buffer: [128]u8 = undefined;
                    var stdout_writer = std.Io.File.stdout().writer(io, &stdout_buffer);
                    stdout_writer.interface.writeAll("Opening the ZZZPSTools window.\n") catch {};
                    stdout_writer.interface.flush() catch {};
                }
                const exe = std.process.executablePathAlloc(io, arena) catch return openWindow(init, opened);
                win.startWithoutConsole(arena, exe, gui.relaunched_variable, gui.relaunchValue(opened)) catch return openWindow(init, opened);
                return 0;
            },
            .cli_new_console => win.newConsole(),
            .cli => {},
        }
    }
    const stdout_file = std.Io.File.stdout();
    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = stdout_file.writer(io, &stdout_buffer);
    const out = &stdout_writer.interface;
    const encoding = zift.ConsoleEncoding.init(stdout_file, std.Io.File.stderr()) catch zift.ConsoleEncoding{};
    defer encoding.deinit();
    const no_color = if (init.environ_map.get("NO_COLOR")) |value| value.len != 0 else false;
    zift.initConsole(io, stdout_file, out, no_color);
    var console: Console = .init(arena, io, stdout_file, out, no_color);
    // However the command ends, before the console's encoding is put back.
    defer console.finish();
    var events = console.events();

    const args = try init.minimal.args.toSlice(arena);
    const invocation = parseCommand(args) orelse {
        events.say(.failure, "That isn't a ZZZPSTools command. Run `ZZZPSTools help` to see them.", .{});
        return 1;
    };
    const command = invocation.command;
    if (command == .help) {
        try out.print(usage, .{version});
        try out.flush();
        return 0;
    }

    // Ctrl+C sets Zift's stop flag instead of ending ZZZPSTools. In the server helper's
    // window that means Ctrl+C reaches the servers but not the helper.
    zift.installInterruptHandler() catch {};
    if (command == .serve) {
        const flags = serve.parseFlags(invocation.options) orelse return 1;
        const layout: Layout = .{ .root = try std.process.executableDirPathAlloc(io, arena) };
        return serve.main(arena, io, layout, flags) catch |err| {
            // The helper's console shows why it stopped (and server-logs, when saved, are the servers' own).
            var buffer: [256]u8 = undefined;
            var writer = std.Io.File.stdout().writer(io, &buffer);
            writer.interface.print("The server helper stopped: {s}.\n", .{@errorName(err)}) catch {};
            writer.interface.flush() catch {};
            return serve.Ending.exitCode(.{ .crashed = 1 });
        };
    }
    var http: net.Http = .init(init.gpa, io);
    defer http.deinit();
    http.client.initDefaultProxies(arena, init.environ_map) catch {};
    const layout: Layout = .{ .root = try std.process.executableDirPathAlloc(io, arena) };
    // The log (spec section 4): look-only commands add to it; the others start it fresh
    // when they take run.lock (servers.takeLock -> events.startFreshLog).
    const log_dir: ?std.Io.Dir = std.Io.Dir.cwd().openDir(io, layout.root, .{}) catch null;
    defer if (log_dir) |dir| dir.close(io);
    var log: ?log_mod.Log = if (log_dir) |dir| log_mod.Log.open(arena, io, dir, logMode(command), log_mod.Clock.windows) else null;
    var ending: []const u8 = try endLine(arena, command, error.Unfinished);
    defer if (log) |*opened| {
        console.settleLog();
        opened.finish(ending);
    };
    if (log) |*opened| {
        var version_buffer: [32]u8 = undefined;
        // What was typed. `args` holds `[:0]const u8`, which `std.mem.join` doesn't take.
        var typed: std.Io.Writer.Allocating = .init(arena);
        typed.writer.writeAll("ZZZPSTools") catch {};
        for (args[1..]) |arg| typed.writer.print(" {s}", .{arg}) catch {};
        opened.heading(@tagName(command), typed.written(), version, log_mod.windowsVersion(&version_buffer), layout.root);
        console.log = opened;
        events = console.events();
        // Zift draws live progress and colour only on writers it knows (its `initStream`), and
        // Zift's text now goes through the copy to the log.
        zift.initConsole(io, stdout_file, &console.zift_tee.writer, no_color);
    }
    var network = http.net();
    network.notes = events;
    // Ctrl+C ends a stalled download at once, and stops retries.
    network.stopped = zift.stopRequested;
    // The command's record of the local git copies: each is updated at most once in it.
    var copies: net.Copies = .{ .root = layout.root, .allocator = arena, .events = events };
    network.copies = &copies;
    var proxy_buffer: [512]u8 = undefined;
    if (http.client.https_proxy) |proxy| events.note("{s}", .{net.describeProxy(&proxy_buffer, "https", proxy.*)});
    if (http.client.http_proxy) |proxy| events.note("{s}", .{net.describeProxy(&proxy_buffer, "http", proxy.*)});
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var processes: builder.Processes = .{};
    var windows: system_mod.Real = .{ .io = io };
    const program = try system_mod.Program.current(io, arena);

    const install: setup.Context = .{ .allocator = arena, .io = io, .layout = layout, .net = network, .runner = processes.runner(), .events = events, .system = windows.system(), .program = program, .now = now };

    const result = switch (command) {
        .setup => setup.run(install),
        .update => update.runWith(install, try update.parseArgs(arena, invocation.options) orelse {
            events.say(.failure, "`update --commit` needs a commit id after it, for example `ZZZPSTools update --commit 9fe4af0447`.", .{});
            return 1;
        }),
        .rollback => rollback.run(install),
        .@"import-save" => if (invocation.options.len == 1) importsave.run(install, invocation.options[0]) else {
            events.say(.failure, "`import-save` needs one file: the save to import, for example `ZZZPSTools import-save USD_666.bin`.", .{});
            return 1;
        },
        .logs => logs.run(.{ .allocator = arena, .io = io, .layout = layout, .system = windows.system(), .events = events }, logs.parseFlags(invocation.options) orelse {
            events.say(.failure, "`logs` only takes --site.", .{});
            return 1;
        }),
        .clean => gamefiles.run(install, .clean),
        .@"live-audio" => livesetup.command(install, if (invocation.options.len == 1) invocation.options[0] else null),
        .voices => voiceimport.command(install, if (invocation.options.len == 1) invocation.options[0] else null),
        .verify => gamefiles.run(install, .verify),
        .@"update-tool" => updateTool(install),
        .status => status.run(.{ .allocator = arena, .io = io, .layout = layout, .net = network, .system = windows.system(), .events = events, .now = now, .version = version }),
        .run => run.run(.{
            .allocator = arena,
            .io = io,
            .layout = layout,
            .system = windows.system(),
            .runner = processes.runner(),
            .net = network,
            .events = events,
            .program = program,
            .flags = run.parseFlags(invocation.options) orelse {
                events.say(.failure, run_refusal, .{});
                return 1;
            },
        }),
        .ctl => menus.command(.{ .allocator = arena, .io = io, .layout = layout, .runner = processes.runner(), .net = network, .events = events, .system = windows.system() }),
        .gui, .help, .serve => unreachable,
    };
    result catch |err| {
        if (err == error.Interrupted) events.say(.warning, "Stopped by Ctrl+C.", .{}) else words.explain(events, err, network.lastFailure());
        if (err != error.Interrupted and err != error.Aborted) {
            if (log) |*opened| if (opened.working) events.say(.info, "The details are in ZZZPSTools.log. Send that file when asking for help.", .{});
        }
        ending = try endLine(arena, command, err);
        return 1;
    };
    ending = try endLine(arena, command, null);
    return 0;
}

test "run's help, and what it says about an option it doesn't know, name every option it takes" {
    for ([_][:0]const u8{ "--console", "--no-console", "--logs", "--no-logs", "--summary", "--no-summary", "--logger", "--no-logger" }) |option| {
        try std.testing.expect(run.parseFlags(&.{option}) != null);
        try std.testing.expect(std.mem.indexOf(u8, usage, option) != null);
        try std.testing.expect(std.mem.indexOf(u8, run_refusal, option) != null);
    }
    try std.testing.expect(run.parseFlags(&.{"--fast"}) == null);
}

test "setup's help offers switching source only while Setup offers more than one server" {
    const both = std.mem.indexOf(u8, usage, "  setup    Install the server and patch, or switch source or version\n") != null;
    const one = std.mem.indexOf(u8, usage, "  setup    Install the server and patch, or switch version\n") != null;
    try std.testing.expect(if (catalog.offered.len > 1) both and !one else one and !both);
}

test "help lists update-tool" {
    try std.testing.expect(std.mem.indexOf(u8, usage, "  update-tool\n           Update ZZZPSTools itself to the newest release\n") != null);
}

test "commands are recognised, and anything else is refused" {
    try std.testing.expectEqual(Command.help, parseCommand(&.{"ZZZPSTools.exe"}).?.command);
    try std.testing.expectEqual(Command.setup, parseCommand(&.{ "ZZZPSTools.exe", "setup" }).?.command);
    try std.testing.expectEqual(Command.status, parseCommand(&.{ "ZZZPSTools.exe", "status" }).?.command);
    try std.testing.expectEqual(Command.ctl, parseCommand(&.{ "ZZZPSTools.exe", "ctl" }).?.command);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "ctl", "--fast" }) == null);
    try std.testing.expectEqual(Command.help, parseCommand(&.{ "ZZZPSTools.exe", "--help" }).?.command);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "serve-all" }) == null);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "setup", "extra" }) == null);
    try std.testing.expectEqual(Command.rollback, parseCommand(&.{ "ZZZPSTools.exe", "rollback" }).?.command);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "rollback", "now" }) == null);
    try std.testing.expectEqual(Command.@"update-tool", parseCommand(&.{ "ZZZPSTools.exe", "update-tool" }).?.command);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "update-tool", "now" }) == null);
    try std.testing.expectEqual(Command.update, parseCommand(&.{ "ZZZPSTools.exe", "update" }).?.command);
    try std.testing.expectEqualStrings("D:\\zzz.ziff", parseCommand(&.{ "ZZZPSTools.exe", "update", "D:\\zzz.ziff" }).?.options[0]);
    const packages = parseCommand(&.{ "ZZZPSTools.exe", "update", "a", "b" }).?;
    try std.testing.expectEqual(Command.update, packages.command);
    try std.testing.expectEqual(@as(usize, 2), packages.options.len);
    try std.testing.expectEqual(Command.@"import-save", parseCommand(&.{ "ZZZPSTools.exe", "import-save", "USD_666.bin" }).?.command);
    try std.testing.expectEqualStrings("--site", parseCommand(&.{ "ZZZPSTools.exe", "logs", "--site" }).?.options[0]);
    try std.testing.expectEqual(Command.verify, parseCommand(&.{ "ZZZPSTools.exe", "verify" }).?.command);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "clean", "-c" }) == null);
    const helper = parseCommand(&.{ "ZZZPSTools.exe", "serve", "--for", "5" }).?;
    try std.testing.expectEqual(Command.serve, helper.command);
    try std.testing.expectEqualStrings("5", helper.options[1]);
    const with_options = parseCommand(&.{ "ZZZPSTools.exe", "run", "--no-console" }).?;
    try std.testing.expectEqual(Command.run, with_options.command);
    try std.testing.expectEqualStrings("--no-console", with_options.options[0]);
}

test "live-audio takes on or off, and the usage says so" {
    const on = parseCommand(&.{ "ZZZPSTools.exe", "live-audio", "on" }).?;
    try std.testing.expectEqual(Command.@"live-audio", on.command);
    try std.testing.expectEqualStrings("on", on.options[0]);
    try std.testing.expectEqual(@as(usize, 0), parseCommand(&.{ "ZZZPSTools.exe", "live-audio" }).?.options.len);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "live-audio", "on", "off" }) == null);
    try std.testing.expectEqual(log_mod.Mode.fresh_at_lock, logMode(.@"live-audio"));
    try std.testing.expect(std.mem.indexOf(u8, usage, "  live-audio [on|off]\n           Play the beta with the live game's voices and sounds, or stop\n") != null);
}

test "update takes any number of files, and the usage says so" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const none = (try update.parseArgs(arena.allocator(), &.{})).?;
    try std.testing.expectEqual(@as(usize, 0), none.files.len);
    try std.testing.expect(none.commit == null);
    const parsed = (try update.parseArgs(arena.allocator(), &.{ "D:\\a_hdiff.tar.zst", "D:\\b_hdiff.zip", "c.ziff" })).?;
    const files = parsed.files;
    try std.testing.expectEqual(@as(usize, 3), files.len);
    try std.testing.expectEqualStrings("D:\\a_hdiff.tar.zst", files[0]);
    try std.testing.expectEqualStrings("c.ziff", files[2]);
    try std.testing.expect(std.mem.indexOf(u8, usage, "(update <file>... updates the game with a .ziff, or with hdiff packages;") != null);
}

test "update --commit takes an id, and the files after it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    for ([_][]const [:0]const u8{ &.{ "--commit", "a333000", "x.ziff" }, &.{ "x.ziff", "--commit", "a333000" } }) |options| {
        const parsed = (try update.parseArgs(allocator, options)).?;
        try std.testing.expectEqualStrings("a333000", parsed.commit.?);
        try std.testing.expectEqual(@as(usize, 1), parsed.files.len);
        try std.testing.expectEqualStrings("x.ziff", parsed.files[0]);
    }
    // No id after it, or it twice.
    try std.testing.expect(try update.parseArgs(allocator, &.{"--commit"}) == null);
    try std.testing.expect(try update.parseArgs(allocator, &.{ "--commit", "a", "--commit", "b" }) == null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "update --commit <id> installs that server commit") != null);
}

test "gui is a command, and the usage says so" {
    try std.testing.expectEqual(Command.gui, parseCommand(&.{ "ZZZPSTools.exe", "gui" }).?.command);
    try std.testing.expectEqual(@as(usize, 0), parseCommand(&.{ "ZZZPSTools.exe", "gui" }).?.options.len);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "gui", "now" }) == null);
    try std.testing.expect(std.mem.indexOf(u8, usage, "  voices [yes|delete]\n           Kaysanrooms only: put the live game's voices into the beta, or delete held ones\n  gui      Open the ZZZPSTools window\n  help     Show this text\n") != null);
}

test "voices takes yes, delete or nothing, and the usage says so" {
    const asks = parseCommand(&.{ "ZZZPSTools.exe", "voices" }).?;
    try std.testing.expectEqual(Command.voices, asks.command);
    try std.testing.expectEqual(@as(usize, 0), asks.options.len);
    try std.testing.expectEqualStrings("yes", parseCommand(&.{ "ZZZPSTools.exe", "voices", "yes" }).?.options[0]);
    try std.testing.expectEqualStrings("delete", parseCommand(&.{ "ZZZPSTools.exe", "voices", "delete" }).?.options[0]);
    try std.testing.expect(parseCommand(&.{ "ZZZPSTools.exe", "voices", "yes", "no" }) == null);
    try std.testing.expectEqual(log_mod.Mode.fresh_at_lock, logMode(.voices));
}

test {
    _ = @import("events.zig");
    _ = @import("exedetails.zig");
    // With it, zig_git.zig's own tests (Zig's), on the data in src/git/testdata.
    _ = @import("git.zig");
    _ = @import("logger.zig");
    _ = @import("loggersetup.zig");
    _ = @import("steps.zig");
    _ = @import("zon.zig");
    _ = @import("catalog.zig");
    _ = @import("state.zig");
    _ = @import("swap.zig");
    _ = @import("layout.zig");
    _ = @import("net.zig");
    _ = @import("mirror.zig");
    _ = @import("testing.zig");
    _ = @import("log.zig");
    _ = @import("hosts.zig");
    _ = @import("sourcetable.zig");
    _ = @import("prebuilt.zig");
    _ = @import("clientpin.zig");
    _ = @import("toolchain.zig");
    _ = @import("node.zig");
    _ = @import("builder.zig");
    _ = @import("game.zig");
    _ = @import("players.zig");
    _ = @import("words.zig");
    _ = @import("console.zig");
    _ = @import("setup.zig");
    _ = @import("status.zig");
    _ = @import("selfupdate.zig");
    _ = @import("win.zig");
    _ = @import("lock.zig");
    _ = @import("serve.zig");
    _ = @import("system.zig");
    _ = @import("ctl.zig");
    _ = @import("python.zig");
    _ = @import("prestart.zig");
    _ = @import("servers.zig");
    _ = @import("battlelogs.zig");
    _ = @import("launch.zig");
    _ = @import("run.zig");
    _ = @import("names.zig");
    _ = @import("items.zig");
    _ = @import("marks.zig");
    _ = @import("gameinfo.zig");
    _ = @import("loadout.zig");
    _ = @import("combatlog.zig");
    _ = @import("battles.zig");
    _ = @import("battlelist.zig");
    _ = @import("nanoka.zig");
    _ = @import("gamecheck.zig");
    _ = @import("gachabase.zig");
    _ = @import("endgame.zig");
    _ = @import("picture.zig");
    _ = @import("rotations.zig");
    _ = @import("protobuf.zig");
    _ = @import("savefile.zig");
    _ = @import("battlereport.zig");
    _ = @import("pick.zig");
    _ = @import("session.zig");
    _ = @import("discstats.zig");
    _ = @import("sheet.zig");
    _ = @import("puton.zig");
    _ = @import("discs.zig");
    _ = @import("menus.zig");
    _ = @import("update.zig");
    _ = @import("rollback.zig");
    _ = @import("importsave.zig");
    _ = @import("logs.zig");
    _ = @import("gamefiles.zig");
    _ = @import("commits.zig");
    _ = @import("older.zig");
    _ = @import("liveaudio.zig");
    _ = @import("voiceimport.zig");
    _ = @import("heldvoices.zig");
    _ = @import("livecopy.zig");
    _ = @import("livesetup.zig");
    _ = @import("livewatch.zig");
    _ = @import("unlock.zig");
    _ = @import("potential.zig");
    _ = @import("webview.zig");
    _ = @import("gui.zig");
    _ = @import("window.zig");
    _ = @import("gui/settingsfile.zig");
    _ = @import("gui/activity.zig");
    _ = @import("gui/wording.zig");
    _ = @import("gui/taskstate.zig");
    _ = @import("gui/worker.zig");
    _ = @import("gui/menu.zig");
    _ = @import("gui/files.zig");
    _ = @import("gui/settingsscreen.zig");
    _ = @import("gui/setupscreen.zig");
    _ = @import("gui/savesscreen.zig");
    _ = @import("gui/battlecard.zig");
    _ = @import("gui/battlesscreen.zig");
    _ = @import("gui/playscreen.zig");
    _ = @import("gui/changeparts.zig");
    _ = @import("gui/characterscreen.zig");
    _ = @import("gui/characteractions.zig");
    _ = @import("gui/wenginescreen.zig");
    _ = @import("gui/discscreen.zig");
    _ = @import("gui/discform.zig");
    _ = @import("gui/rollrules.zig");
    _ = @import("gui/loadoutform.zig");
    _ = @import("gui/loadoutscreen.zig");
    _ = @import("gui/loadoutactions.zig");
    _ = @import("gui/rotationcard.zig");
    _ = @import("gui/rotationsscreen.zig");
    _ = @import("gui/updatescreen.zig");
    _ = @import("gui/checks.zig");
    _ = @import("gui/changes.zig");
    _ = @import("gui/startcheck.zig");
    _ = @import("gui/welcome.zig");
    _ = @import("gui/commands.zig");
    _ = @import("gui/app.zig");
    _ = @import("gui/crash.zig");
}

test "look-only commands add to the log, the others start it fresh; the end line says how it ended" {
    try std.testing.expectEqual(log_mod.Mode.add, logMode(.status));
    try std.testing.expectEqual(log_mod.Mode.add, logMode(.ctl));
    try std.testing.expectEqual(log_mod.Mode.add, logMode(.logs));
    try std.testing.expectEqual(log_mod.Mode.fresh_at_lock, logMode(.setup));
    try std.testing.expectEqual(log_mod.Mode.fresh_at_lock, logMode(.run));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("setup ended: done (exit code 0)", try endLine(a, .setup, null));
    try std.testing.expectEqualStrings("setup ended: stopped with an error (SiteBlocked) (exit code 1)", try endLine(a, .setup, error.SiteBlocked));
    try std.testing.expectEqualStrings("run ended: stopped by Ctrl+C (exit code 1)", try endLine(a, .run, error.Interrupted));
    try std.testing.expectEqualStrings("update ended: cancelled (exit code 1)", try endLine(a, .update, error.Aborted));
    try std.testing.expectEqualStrings("update ended: stopped (exit code 1)", try endLine(a, .update, error.Unfinished));
}
