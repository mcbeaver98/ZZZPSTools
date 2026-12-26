//! The window's front end. It knows WebView2 only through `webview.zig`; nothing here
//! declares WebView2's interfaces. What the page may load and where links go is in
//! `gui/files.zig`; what the window knows, with no Windows code, is `gui/app.zig`. The rules
//! come first (where a start goes, the boxes' wording, the log's sections, where the window
//! opens); `run` at the end wires them and `App` to the window, WebView2 and the shell.

const std = @import("std");
const builder = @import("builder.zig");
const Layout = @import("layout.zig").Layout;
const log_mod = @import("log.zig");
const net_mod = @import("net.zig");
const system_mod = @import("system.zig");
const webview = @import("webview.zig");
const window = @import("window.zig");
const win = @import("win.zig");
const app_mod = @import("gui/app.zig");
const crash = @import("gui/crash.zig");
const files = @import("gui/files.zig");
const settingsfile = @import("gui/settingsfile.zig");
const worker = @import("gui/worker.zig");
const selfupdate = @import("selfupdate.zig");
const App = app_mod.App;

// ---- The boxes' wording ----

pub const missing_heading = "ZZZPSTools needs Microsoft's WebView2 Runtime for its window";

pub const missing_text = "It comes with Windows 11 and most Windows 10 PCs, but it isn't on this one. Download it gets the installer from Microsoft. Install it, then open ZZZPSTools again.\n\n" ++
    "Until then, everything works from a terminal: right-click an empty space in this folder, pick \"Open in Terminal\", and type .\\ZZZPSTools help";

/// Microsoft's link to its small installer, `MicrosoftEdgeWebview2Setup.exe`.
pub const download_url = "https://go.microsoft.com/fwlink/p/?LinkId=2124703";

pub fn failedText(allocator: std.mem.Allocator, code: u32) ![]const u8 {
    return std.fmt.allocPrint(allocator, "Something unexpected went wrong, so the window couldn't open. If it keeps happening, report it with this code: 0x{X:0>8}\n\n" ++
        "Everything still works from a terminal: right-click an empty space in this folder, pick \"Open in Terminal\", and type .\\ZZZPSTools help", .{code});
}

test "the boxes say what's wrong and what still works" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("ZZZPSTools needs Microsoft's WebView2 Runtime for its window", missing_heading);
    try std.testing.expect(std.mem.indexOf(u8, missing_text, "type .\\ZZZPSTools help") != null);
    try std.testing.expect(std.mem.startsWith(u8, try failedText(arena.allocator(), 0x80070005), "Something unexpected went wrong, so the window couldn't open. If it keeps happening, report it with this code: 0x80070005\n\n"));
}

// ---- Where a start goes ----

/// Set in a fresh copy started without a console (older Windows), so it never starts
/// another.
pub const relaunched_variable = "ZZZPSTOOLS_WINDOW";

pub const StartMode = enum { cli, cli_new_console, window, relaunch };

/// What `relaunched_variable` holds when the window was asked for with `gui` (a copy started
/// for a double-click holds "1").
const relaunched_for_gui = "gui";

/// The value the fresh copy's `relaunched_variable` gets, so the copy knows how it was opened.
pub fn relaunchValue(opened: Opened) []const u8 {
    return switch (opened) {
        .double_click => "1",
        .gui_command => relaunched_for_gui,
    };
}

/// How the window was opened: with `gui` typed, or by a fresh copy started for `gui`
/// (`relaunched` is that copy's `relaunched_variable`); a double-click otherwise.
pub fn openedFor(args: []const [:0]const u8, relaunched: ?[]const u8) Opened {
    if (args.len == 2 and std.mem.eql(u8, args[1], "gui")) return .gui_command;
    if (relaunched) |value| if (std.mem.eql(u8, value, relaunched_for_gui)) return .gui_command;
    return .double_click;
}

/// Where a start goes. `args` includes the program's own name; `console_processes` is how
/// many programs share this console, 0 with none.
pub fn startMode(args: []const [:0]const u8, console_processes: u32, relaunched: bool) StartMode {
    // `gui` and nothing after it: the window, from a terminal too. A fresh copy without a
    // console opens it there, so the terminal is free again.
    if (args.len == 2 and std.mem.eql(u8, args[1], "gui")) {
        return if (console_processes == 0 or relaunched) .window else .relaunch;
    }
    // Any other command runs as it always has. A shortcut with a command gets no console
    // under `consoleAllocationPolicy`, so it's given one.
    if (args.len >= 2) return if (console_processes == 0) .cli_new_console else .cli;
    if (relaunched) return .window;
    return switch (console_processes) {
        0 => .window, // double-clicked, Windows 11 24H2 or later
        1 => .relaunch, // double-clicked, older Windows: a console made just for it
        else => .cli, // typed in a terminal: the usage
    };
}

test "where a start goes" {
    const bare: []const [:0]const u8 = &.{"x"};
    try std.testing.expectEqual(StartMode.cli, startMode(bare, 2, false)); // typed in a terminal: the usage
    try std.testing.expectEqual(StartMode.cli, startMode(&.{ "x", "status" }, 3, false));
    try std.testing.expectEqual(StartMode.window, startMode(bare, 0, false)); // double-clicked, Windows 11 24H2 or later
    try std.testing.expectEqual(StartMode.relaunch, startMode(bare, 1, false)); // double-clicked, older Windows
    try std.testing.expectEqual(StartMode.window, startMode(bare, 1, true)); // the fresh copy never starts another
    try std.testing.expectEqual(StartMode.window, startMode(bare, 0, true));
    try std.testing.expectEqual(StartMode.cli_new_console, startMode(&.{ "x", "status" }, 0, false)); // a shortcut with a command
    try std.testing.expectEqual(StartMode.cli_new_console, startMode(&.{ "x", "a", "b" }, 0, true));
    try std.testing.expectEqual(StartMode.cli, startMode(&.{ "x", "status" }, 1, false)); // a command in a console of its own
    try std.testing.expectEqual(StartMode.cli, startMode(&.{ "x", "run", "--logs", "a" }, 1, true)); // a program the window starts, which inherited the variable
    // `gui`: the window, with a fresh copy from a terminal so the terminal is free again.
    const gui_only: []const [:0]const u8 = &.{ "x", "gui" };
    try std.testing.expectEqual(StartMode.relaunch, startMode(gui_only, 2, false));
    try std.testing.expectEqual(StartMode.window, startMode(gui_only, 0, false));
    try std.testing.expectEqual(StartMode.relaunch, startMode(gui_only, 1, false));
    try std.testing.expectEqual(StartMode.window, startMode(gui_only, 2, true));
    // Any word after it makes it a refused command, as with any other command.
    try std.testing.expectEqual(StartMode.cli, startMode(&.{ "x", "gui", "now" }, 2, false));
    try std.testing.expectEqual(StartMode.cli_new_console, startMode(&.{ "x", "gui", "now" }, 0, false));
}

test "the window's log knows whether gui or a double-click opened it, also through a relaunch" {
    const bare: []const [:0]const u8 = &.{"x"};
    const gui_only: []const [:0]const u8 = &.{ "x", "gui" };
    try std.testing.expectEqual(Opened.double_click, openedFor(bare, null));
    try std.testing.expectEqual(Opened.gui_command, openedFor(gui_only, null));
    // The fresh copy has no words after its name; the variable says how it began.
    try std.testing.expectEqual(Opened.double_click, openedFor(bare, relaunchValue(.double_click)));
    try std.testing.expectEqual(Opened.gui_command, openedFor(bare, relaunchValue(.gui_command)));
}

// ---- When WebView2 stops ----

pub const Recovery = enum { reload, close, ignore };

/// What the window does when a part of WebView2 stops (`kind` is WebView2's own number,
/// `COREWEBVIEW2_PROCESS_FAILED_KIND`). The page's renderer gone (1) or not answering (2): load
/// the page again. The browser part gone (0): WebView2 is gone, so the window has to close. The
/// others are helpers WebView2 starts again by itself.
pub fn recovery(kind: u32) Recovery {
    return switch (kind) {
        1, 2 => .reload,
        0 => .close,
        else => .ignore,
    };
}

/// The box when WebView2's browser part stopped.
pub const browser_stopped_text = "The window's browser part stopped unexpectedly, so ZZZPSTools has to close. Open it again to carry on.";

test "the page reloads when its renderer goes, and the window closes when its browser part does" {
    try std.testing.expectEqual(Recovery.reload, recovery(1)); // the page's renderer stopped
    try std.testing.expectEqual(Recovery.reload, recovery(2)); // the page stopped answering
    try std.testing.expectEqual(Recovery.close, recovery(0)); // the browser part: WebView2 is gone
    // Helpers WebView2 starts again by itself.
    for ([_]u32{ 3, 4, 5, 6, 7, 99 }) |kind| try std.testing.expectEqual(Recovery.ignore, recovery(kind));
    try std.testing.expect(std.mem.startsWith(u8, browser_stopped_text, "The window's browser part stopped unexpectedly, so ZZZPSTools has to close."));
}

// ---- The window's sections of ZZZPSTools.log ----

/// How the window was opened, for the `Command:` line of its log sections.
pub const Opened = enum {
    double_click,
    gui_command,

    fn typed(self: Opened) []const u8 {
        return switch (self) {
            .double_click => "ZZZPSTools (window)",
            .gui_command => "ZZZPSTools gui",
        };
    }
};

/// What the window's log sections say about it.
pub const LogFacts = struct {
    clock: log_mod.Clock,
    version: []const u8,
    windows: []const u8,
    /// The folder holding ZZZPSTools.exe.
    folder: []const u8,
    opened: Opened,
};

/// The window's own short section as it opens, added to `ZZZPSTools.log` in `root` as a
/// look-only command's is: how it was opened and which WebView2 it uses.
pub fn logOpened(io: std.Io, root: std.Io.Dir, facts: LogFacts, runtime: []const u8) void {
    var out = section(io, root, facts);
    var buffer: [256]u8 = undefined;
    const known = if (runtime.len == 0) null else std.fmt.bufPrint(&buffer, "WebView2 Runtime {s}", .{runtime}) catch null;
    out.line("detail", known orelse "WebView2 Runtime, version unknown");
    out.finish("window opened");
}

/// The window's section when WebView2's browser part stopped, so the window had to close.
pub fn logBrowserStopped(io: std.Io, root: std.Io.Dir, facts: LogFacts) void {
    var out = section(io, root, facts);
    out.line("failure", "The window's browser part (WebView2) stopped unexpectedly.");
    out.finish("window ended: its browser part stopped");
}

/// A `window` section's heading, in a log opened to add to the current one.
fn section(io: std.Io, root: std.Io.Dir, facts: LogFacts) log_mod.Log {
    // Adding never keeps lines back, so the log never allocates.
    var out: log_mod.Log = .open(.failing, io, root, .add, facts.clock);
    out.heading("window", facts.opened.typed(), facts.version, facts.windows, facts.folder);
    return out;
}

fn fixedNow(_: ?*anyopaque) log_mod.Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 11, .day = 12, .hour = 9, .minute = 30, .second = 5 },
        .utc = .{ .year = 2026, .month = 11, .day = 12, .hour = 14, .minute = 30, .second = 5 },
    };
}

const test_facts: LogFacts = .{ .clock = .{ .nowFn = fixedNow }, .version = "0.1.0", .windows = "10.0.26200", .folder = "C:\\ZZZPSTools", .opened = .double_click };

fn readLog(tmp: std.testing.TmpDir) ![]u8 {
    return tmp.dir.readFileAlloc(std.testing.io, log_mod.file_name, std.testing.allocator, .limited(1 << 20));
}

test "the window's log section says how it was opened and which WebView2 it uses" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = log_mod.file_name, .data = "earlier\n" });
    logOpened(io, tmp.dir, test_facts, "142.0.3595.53");
    var from_terminal = test_facts;
    from_terminal.opened = .gui_command;
    logOpened(io, tmp.dir, from_terminal, "142.0.3595.53");
    const text = try readLog(tmp);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings("earlier\n" ++
        "=== window · 2026-11-12 09:30:05 (14:30:05 UTC) ===\n" ++
        "ZZZPSTools 0.1.0 · Windows 10.0.26200 · folder C:\\ZZZPSTools\n" ++
        "Command: ZZZPSTools (window)\n" ++
        "09:30:05 [detail]   WebView2 Runtime 142.0.3595.53\n" ++
        "=== window opened ===\n\n" ++
        "=== window · 2026-11-12 09:30:05 (14:30:05 UTC) ===\n" ++
        "ZZZPSTools 0.1.0 · Windows 10.0.26200 · folder C:\\ZZZPSTools\n" ++
        "Command: ZZZPSTools gui\n" ++
        "09:30:05 [detail]   WebView2 Runtime 142.0.3595.53\n" ++
        "=== window opened ===\n\n", text);
}

test "when WebView2's browser part stops, the log says why the window ended" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    logBrowserStopped(io, tmp.dir, test_facts);
    const text = try readLog(tmp);
    defer std.testing.allocator.free(text);
    try std.testing.expectEqualStrings(
        "=== window · 2026-11-12 09:30:05 (14:30:05 UTC) ===\n" ++
            "ZZZPSTools 0.1.0 · Windows 10.0.26200 · folder C:\\ZZZPSTools\n" ++
            "Command: ZZZPSTools (window)\n" ++
            "09:30:05 [failure]  The window's browser part (WebView2) stopped unexpectedly.\n" ++
            "=== window ended: its browser part stopped ===\n\n",
        text,
    );
}

// ---- Where the window opens, and how it looks ----

/// The colour behind the page, 0xRRGGBB, until it draws: the page's own background.
pub fn background(dark: bool) u32 {
    return if (dark) 0x17171b else 0xf6f6f8;
}

pub const Placed = struct { rect: window.Rect, maximized: bool = false };

/// Where the window opens. Where it was (`remembered`), moved onto the screen it overlaps
/// most (`works`: every screen's work area); when that screen is gone, at its remembered size
/// where a first window goes (`first`); when even that can't be, where a first window goes.
/// Maximised again if it was.
pub fn placementFor(remembered: ?settingsfile.Placement, works: []const window.Rect, first: window.Rect) Placed {
    const kept = remembered orelse return .{ .rect = first };
    const where: window.Rect = .{ .x = kept.x, .y = kept.y, .width = kept.width, .height = kept.height };
    const sized: window.Rect = .{ .x = first.x, .y = first.y, .width = kept.width, .height = kept.height };
    const rect = window.fit(where, works) orelse window.fit(sized, works) orelse first;
    return .{ .rect = rect, .maximized = kept.maximized };
}

test "a remembered window opens where it was, or at its size on a screen that exists" {
    const first: window.Rect = .{ .x = 320, .y = 90, .width = 1280, .height = 860 };
    const screens = [_]window.Rect{.{ .x = 0, .y = 0, .width = 1920, .height = 1040 }};
    // Nothing remembered: where a first window goes.
    try std.testing.expectEqual(Placed{ .rect = first }, placementFor(null, &screens, first));
    // On a screen that exists: where it was, maximised again.
    try std.testing.expectEqual(
        Placed{ .rect = .{ .x = 100, .y = 80, .width = 1000, .height = 700 }, .maximized = true },
        placementFor(.{ .x = 100, .y = 80, .width = 1000, .height = 700, .maximized = true }, &screens, first),
    );
    // Its screen is gone: its remembered size, where a first window goes.
    try std.testing.expectEqual(
        Placed{ .rect = .{ .x = 320, .y = 90, .width = 1000, .height = 700 }, .maximized = true },
        placementFor(.{ .x = -2500, .y = 80, .width = 1000, .height = 700, .maximized = true }, &screens, first),
    );
    // Bigger than the screen left: as big as that screen.
    try std.testing.expectEqual(
        Placed{ .rect = .{ .x = 0, .y = 0, .width = 1920, .height = 1040 } },
        placementFor(.{ .x = 3000, .y = 0, .width = 2560, .height = 1400 }, &screens, first),
    );
    // Nothing that could be a window, or no screen found: where a first window goes.
    try std.testing.expectEqual(Placed{ .rect = first }, placementFor(.{ .x = 3000, .y = 0, .width = 0, .height = 700 }, &screens, first));
    try std.testing.expectEqual(Placed{ .rect = first, .maximized = true }, placementFor(.{ .x = 100, .y = 80, .width = 1000, .height = 700, .maximized = true }, &.{}, first));
}

test "the window's background is the page's, dark or light" {
    try std.testing.expectEqual(@as(u32, 0x17171b), background(true));
    try std.testing.expectEqual(@as(u32, 0xf6f6f8), background(false));
}

// ---- Opening a file ----

pub const Opener = enum { usual, notepad };

/// How the window opens a file: with its usual program, except a file with no extension
/// (LICENSE), which opens in Notepad, since Windows would ask which program to use.
pub fn opener(path: []const u8) Opener {
    return if (std.fs.path.extension(path).len == 0) .notepad else .usual;
}

test "LICENSE opens in Notepad, and ZZZPSTools.log with its usual program" {
    try std.testing.expectEqual(Opener.notepad, opener("D:\\Spiele\\ZZZ Tools.v2\\LICENSE"));
    try std.testing.expectEqual(Opener.usual, opener("D:\\Spiele\\ZZZ Tools.v2\\ZZZPSTools.log"));
}

// ---- The window ----

pub const Context = struct {
    /// The program's arena, for what lasts until the window has closed. Only the window's
    /// thread uses it.
    allocator: std.mem.Allocator,
    io: std.Io,
    /// The ZZZPSTools folder, holding ZZZPSTools.exe.
    layout: Layout,
    version: []const u8,
    /// Windows' version, for the log's headings.
    windows: []const u8,
    /// How the window was opened, for the log's `Command:` line.
    opened: Opened,
    /// `WEBVIEW2_BROWSER_EXECUTABLE_FOLDER`, if set.
    runtime_folder: ?[]const u8,
    /// What every task works with, made as the command line makes it for a command.
    net: net_mod.Net,
    runner: builder.Runner,
    system: system_mod.System,
    program: system_mod.Program,
};

pub const e_fail: u32 = 0x80004005;
const e_outofmemory: u32 = 0x8007000E;

/// How often a running task's time words move; the facts behind the menu and the footer are read
/// again every second tick.
const tick_ms = 1000;

/// Opens the window and runs it until it's closed: 0 then, and 0 when this folder's window
/// was open already (it's brought to the front instead). 1 when it couldn't open or had to
/// close, after a box saying why.
pub fn run(ctx: Context) u8 {
    // First, before any thread starts: a crash from here on is logged and explained.
    crash.prepare(ctx.io, ctx.layout.root, ctx.version);
    // Nothing the window starts should think it's a fresh copy.
    win.clearVariable(ctx.allocator, relaunched_variable);
    var instance = claim(ctx) orelse return 0;
    const ending = show(ctx, &instance);
    // Let go before any box, so the window can be opened again while one shows. Once the window
    // has been open, `show` has let go already.
    instance.release();
    return ending.box(ctx.allocator);
}

/// One window per folder: the name this copy holds while its window is open, and the hash
/// its window is marked with.
const Instance = struct {
    hash: u64,
    /// Null when the name couldn't be made (the window opens anyway), or once it's let go.
    held: ?std.os.windows.HANDLE,

    /// Lets go of the name; again does nothing.
    fn release(self: *Instance) void {
        if (self.held) |handle| win.close(handle);
        self.held = null;
    }
};

/// Takes this folder's name. Null when another copy holds it: its window is brought to the
/// front, once it's there (that copy may still be opening it), looking every 100 ms for up to
/// 2 seconds.
fn claim(ctx: Context) ?Instance {
    const folder = win.finalPath(ctx.allocator, ctx.layout.root) catch ctx.layout.root;
    const hash = window.instanceHash(folder);
    const name = window.instanceName(ctx.allocator, folder) catch return .{ .hash = hash, .held = null };
    const named = win.namedMutex(ctx.allocator, name) catch return .{ .hash = hash, .held = null };
    if (!named.already) return .{ .hash = hash, .held = named.handle };
    win.close(named.handle);
    for (0..20) |_| {
        if (window.findOpen(hash)) |other| {
            window.bringToFront(other);
            return null;
        }
        ctx.io.sleep(.fromMilliseconds(100), .awake) catch {};
    }
    return null;
}

/// How the window ended, and so which box comes after it.
const Ending = union(enum) {
    /// Closed as asked: no box.
    closed,
    /// No WebView2 Runtime that works: the box offering Microsoft's download.
    missing,
    /// Something failed: the box with its code.
    failed: u32,
    /// WebView2's browser part stopped, so the window had to close.
    browser_stopped,

    /// Shows this ending's box, if it has one; what `run` returns.
    fn box(self: Ending, allocator: std.mem.Allocator) u8 {
        switch (self) {
            .closed => return 0,
            .missing => return missingBox(allocator),
            .failed => |code| return failBox(allocator, code),
            .browser_stopped => {
                window.failed(browser_stopped_text);
                return 1;
            },
        }
    }
};

/// Everything from WebView2's checks until the window has closed. The instance's hash marks the
/// window, so a second copy finds it, and its name is let go as soon as the window has gone.
fn show(ctx: Context, instance: *Instance) Ending {
    const hash = instance.hash;
    win.initOle() catch return .{ .failed = e_fail };
    const found = webview.findRuntime(ctx.allocator, ctx.runtime_folder) catch return .{ .failed = e_outofmemory };
    const runtime = found orelse return .missing;
    // A folder named by WEBVIEW2_BROWSER_EXECUTABLE_FOLDER, or a runtime since removed:
    // the box comes before anything is made or shown.
    if (!webview.present(runtime)) return .missing;
    const data_folder = std.fs.path.join(ctx.allocator, &.{ ctx.layout.root, "webview" }) catch return .{ .failed = e_outofmemory };
    if (folderProblem(ctx.io, data_folder)) |code| return .{ .failed = code };

    // Everything below points at `shown`, so it stays here until the window has closed.
    var shown: Shown = .{ .ctx = ctx, .host = .{ .allocator = Shown.gpa, .page = undefined } };
    shown.host.page = .{ .context = &shown, .serve = Shown.serve, .allow = Shown.allow, .message = Shown.message, .ready = Shown.ready, .failed = Shown.failed, .process_failed = Shown.processFailed };
    shown.outbox = .init(Shown.gpa, ctx.io, .{ .context = &shown, .call = Shown.outboxWake });
    defer shown.outbox.deinit();
    // Before the window is made, so settings.zon is read once, its theme and place are the
    // window's from the first frame, and no window message ever finds App half made.
    shown.app = App.init(Shown.gpa, base(ctx), &shown.outbox, win.appsUseDark()) catch return .{ .failed = e_outofmemory };
    // Once the window has closed: a task still running is stopped and waited for.
    defer shown.app.deinit();

    window.endFirst();
    const dark = shown.app.theme().dark;
    const works: []const window.Rect = window.workAreas(ctx.allocator) catch &.{};
    const placed = placementFor(shown.app.settings.window, works, window.startPlacement());
    shown.win.create("ZZZPSTools", placed.rect, true, .{ .maximized = placed.maximized, .dark = dark, .background = background(dark) }, shown.handler()) catch
        return .{ .failed = fromWin32(shown.win.last_error) };
    shown.awake.store(true, .release);
    // Anything posted before `awake` was set found no wake to send; this one reaches it.
    shown.win.wake();
    shown.win.mark(hash);
    // Kept until WebView2 is ready, so it never shows white first.
    _ = shown.host.setBackground(background(dark));
    shown.host.start(runtime, shown.win.hwnd, data_folder, files.origin ++ "/") catch |err| {
        shown.win.close();
        // Takes the quit message the close left, which would otherwise end the box at once.
        window.loop();
        return switch (err) {
            error.RuntimeMissing => .missing,
            error.StartFailed => .{ .failed = shown.host.code },
            error.OutOfMemory => .{ .failed = e_outofmemory },
        };
    };
    shown.win.startTimer(tick_ms);
    window.loop();
    // The window has gone, so the next double-click opens one, whatever is still to wait for
    // here; a task still stopping holds run.lock meanwhile, as a command in a terminal would.
    instance.release();
    // WebView2 failed after starting, or its browser part stopped: the window has closed,
    // and the box says so.
    const ending: Ending = if (shown.failure) |code| .{ .failed = code } else if (shown.browser_stopped) .browser_stopped else .closed;
    // WebView2's failure closes the window with no close box, so a task may still run: it stops
    // as Stop stops it, rather than being cut off when the program ends.
    shown.app.stopAndWait();
    // A change still being sent gets a minute: its first command can build rmctl, up to 12 go one by
    // one, and a kick waits for the save. No longer, since rmctl could hang.
    _ = shown.app.finishChange(60_000);
    // Update ZZZPSTools closed the window: the new program opens it, as a double-click does. This
    // folder's name was let go above, so the new window can take it.
    if (shown.app.reopen) reopen(ctx);
    // An update check still waiting on a slow site gets 10 seconds, then the program ends anyway,
    // after the ending's box: only reads or an atomic save are left, or a change that ran out of
    // time, which edits a save only by swapping in a whole one after a backup.
    if (!shown.app.idle(10_000)) std.process.exit(ending.box(ctx.allocator));
    return ending;
}

/// Starts the program file this window was opened from, which now holds the new version, with
/// no console and no arguments, as a double-click's fresh copy starts. When it can't start,
/// antivirus software has likely blocked or taken it: a program that's gone is replaced by the
/// one the update kept, and a box says what happened, naming the program as it's called.
fn reopen(ctx: Context) void {
    win.startWithoutConsole(ctx.allocator, ctx.program.path, relaunched_variable, relaunchValue(.double_click)) catch {
        const found = selfupdate.afterFailedStart(ctx.allocator, ctx.io, ctx.program.path);
        const text = selfupdate.failedStartText(ctx.allocator, ctx.program.path, found) catch
            "ZZZPSTools was updated, but couldn't reopen. Open it again from its folder.";
        window.failed(text);
    };
}

/// What every task's context is made from.
fn base(ctx: Context) worker.Base {
    return .{
        .io = ctx.io,
        .layout = ctx.layout,
        .net = ctx.net,
        .runner = ctx.runner,
        .system = ctx.system,
        .program = ctx.program,
        .clock = log_mod.Clock.windows,
        .version = ctx.version,
        .windows = ctx.windows,
        .now = unixNow,
    };
}

fn unixNow(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .real).toSeconds();
}

/// Opens the file at `path` the way `opener` says.
fn openFile(allocator: std.mem.Allocator, path: []const u8) !void {
    return switch (opener(path)) {
        .usual => win.openFile(allocator, path),
        .notepad => win.openInNotepad(allocator, path),
    };
}

/// The "something went wrong" box with `code`; 1, for `run` to return.
pub fn failBox(allocator: std.mem.Allocator, code: u32) u8 {
    window.failed(failedText(allocator, code) catch "Something unexpected went wrong, so the window couldn't open.");
    return 1;
}

/// The "WebView2 is missing" box, opening Microsoft's download if asked; 1.
fn missingBox(allocator: std.mem.Allocator) u8 {
    if (window.missingRuntime(missing_heading, missing_text) == .download) win.openUrl(allocator, download_url) catch {};
    return 1;
}

/// Makes the folder at `path` and checks a file can be written in it. Null when it's
/// usable, or else a code for the box: WebView2 shows a confusing box of its own for a
/// folder it can't use, so it's never given one. The standard library doesn't keep
/// Windows' own error, so the code is access denied or a general one.
fn folderProblem(io: std.Io, path: []const u8) ?u32 {
    const code = struct {
        fn of(err: anyerror) u32 {
            return switch (err) {
                error.AccessDenied, error.PermissionDenied => 0x80070005,
                else => e_fail,
            };
        }
    }.of;
    var dir = std.Io.Dir.cwd().createDirPathOpen(io, path, .{}) catch |err| return code(err);
    defer dir.close(io);
    const probe = "write-check.tmp";
    dir.writeFile(io, .{ .sub_path = probe, .data = "" }) catch |err| return code(err);
    dir.deleteFile(io, probe) catch |err| return code(err);
    return null;
}

/// A Windows error code in the form the box shows (an HRESULT, as WebView2 gives).
fn fromWin32(code: u32) u32 {
    if (code == 0) return e_fail;
    return 0x80070000 | (code & 0xFFFF);
}

/// The window, WebView2 in it, and what the window knows (`App`). It must not move while
/// the window is open: the window, WebView2 and the outbox call back into it.
const Shown = struct {
    ctx: Context,
    host: webview.Host,
    win: window.Window = undefined,
    /// Where App's replies and events wait for the window's thread to send them.
    outbox: worker.Outbox = undefined,
    app: App = undefined,
    /// Whether the outbox's wake reaches the window: from when it's made until it's gone.
    /// Read on any thread.
    awake: std.atomic.Value(bool) = .init(false),
    /// A Browse… picker is open: it runs the window's messages, so a second Browse job must not
    /// open another over it.
    picking: bool = false,
    /// The window is going or gone: nothing more runs in it.
    closed: bool = false,
    /// WebView2's code once it has failed; the window then closes and `run` shows the box.
    failure: ?u32 = null,
    /// WebView2's browser part stopped: the window closes once a running task has stopped,
    /// and `run` shows the box.
    browser_stopped: bool = false,
    /// The log has the browser part's section, and closing has begun.
    browser_handled: bool = false,

    /// For what outlives a callback and what other threads use: the host's, App's and the
    /// outbox's memory.
    const gpa = std.heap.smp_allocator;

    fn get(context: *anyopaque) *Shown {
        return @ptrCast(@alignCast(context));
    }

    fn handler(self: *Shown) window.Handler {
        return .{
            .context = self,
            .resized = resized,
            .wake = wake,
            .closing = closing,
            .close_requested = closeRequested,
            .moved = moved,
            .minimized = minimized,
            .theme_changed = themeChanged,
            .focused = focused,
            .tick = tick,
            .ending = ending,
            .ended = ended,
        };
    }

    // ---- WebView2's callbacks. Nothing is closed in them: that waits for `wake`. ----

    fn serve(context: *anyopaque, scratch: std.mem.Allocator, uri: []const u8) webview.Served {
        const self = get(context);
        return switch (files.route(uri)) {
            .page => |file| .{ .bytes = .{ .data = file.bytes, .mime = file.mime } },
            .picture => |name| .{ .file = .{
                .path = files.picturePath(scratch, self.ctx.layout.root, name) catch return .refused,
                .mime = files.mimeFor(name),
            } },
            .refused => .refused,
        };
    }

    fn allow(context: *anyopaque, _: std.mem.Allocator, uri: []const u8) bool {
        const self = get(context);
        switch (files.navigation(uri)) {
            .allow => return true,
            .browser => {
                // Opened in the usual browser by `wake`.
                self.app.queue(.{ .open_url = uri }) catch {};
                return false;
            },
            .refuse => return false,
        }
    }

    /// A message from the page, for App: its reply and any events go through the outbox.
    fn message(context: *anyopaque, scratch: std.mem.Allocator, text: []const u8, dropped: []const []const u8) void {
        get(context).app.handle(scratch, text, dropped);
    }

    /// WebView2 is up: the window's log section; then the page shows, unless the window
    /// started minimised, and gets the keyboard.
    fn ready(context: *anyopaque, runtime_version: []const u8) void {
        const self = get(context);
        self.writeLog(.{ .opened = runtime_version });
        _ = self.host.show(!self.win.isMinimized());
        _ = self.host.focus();
    }

    fn failed(context: *anyopaque, code: u32) void {
        const self = get(context);
        if (self.failure == null) self.failure = code;
        self.win.wake();
    }

    /// WebView2's own crash event: the page loads again, or the window closes.
    fn processFailed(context: *anyopaque, kind: u32) void {
        const self = get(context);
        switch (recovery(kind)) {
            .reload => self.app.queue(.reload) catch {},
            .close => {
                self.browser_stopped = true;
                self.win.wake();
            },
            .ignore => {},
        }
    }

    // ---- The window's own messages ----

    fn resized(context: *anyopaque, width: i32, height: i32) void {
        get(context).host.resize(width, height);
    }

    fn closing(context: *anyopaque) void {
        const self = get(context);
        self.closed = true;
        self.awake.store(false, .release);
        self.host.close();
    }

    /// The X, Alt+F4 or the taskbar's Close: closes at once with no task; during one, App has
    /// the page ask first.
    fn closeRequested(context: *anyopaque) void {
        const self = get(context);
        if (self.closed) return;
        if (self.app.closeRequested() == .close) self.closeNow();
    }

    fn moved(context: *anyopaque) void {
        _ = get(context).host.moved();
    }

    /// Hidden while minimised, the page does less work.
    fn minimized(context: *anyopaque, now: bool) void {
        _ = get(context).host.show(!now);
    }

    fn themeChanged(context: *anyopaque) void {
        get(context).app.windowsThemeChanged(win.appsUseDark());
    }

    fn focused(context: *anyopaque) void {
        _ = get(context).host.focus();
    }

    /// Every `tick_ms`: the facts, sent when they changed.
    fn tick(context: *anyopaque) void {
        const self = get(context);
        if (self.closed) return;
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        self.app.tick(scratch.allocator());
    }

    /// How long Windows is held up at most. A few seconds in, it shows what it waits for, and the
    /// person can go on without waiting.
    const end_wait_ms = 30_000;

    /// Windows is about to sign out or shut down, which doesn't close the window the usual
    /// way: where it is is remembered now, and a running task stops.
    fn ending(context: *anyopaque) ?[]const u8 {
        const self = get(context);
        if (self.closed) return null;
        self.rememberPlace();
        return self.app.ending();
    }

    /// Windows ends the program right after this, so a run still saving and stopping its servers
    /// would lose what was played since the last save.
    fn ended(context: *anyopaque) void {
        const self = get(context);
        if (self.closed) return;
        _ = self.app.waitForEnd(end_wait_ms);
    }

    /// The outbox's wake, on any thread, sometimes with the worker's lock held: it only
    /// posts a message, so `wake` runs on the window's thread.
    fn outboxWake(context: *anyopaque) void {
        const self = get(context);
        if (self.awake.load(.acquire)) self.win.wake();
    }

    /// After the current message, on the window's thread and never inside a WebView2
    /// callback: what App posted goes to the page, then the window's jobs run.
    fn wake(context: *anyopaque) void {
        const self = get(context);
        if (self.closed) return;
        if (self.failure != null) return self.closeWindow();
        if (self.browser_stopped and !self.browser_handled) {
            self.browser_handled = true;
            self.writeLog(.browser_stopped);
            // A running task stops the way Stop stops it; the `close` job comes when it has
            // ended, at once with none, and no box is shown (there's no page to show it).
            self.app.closeWhenStopped();
        }
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        // Without memory for them now, nothing is sent: what the outbox still holds goes out with
        // the next wake, which the next thing posted brings (a task snapshot that failed to build
        // stays owed too).
        const posted = self.outbox.take(a) catch &.{};
        for (posted) |text| self.host.post(text);
        const jobs = self.app.takeJobs(a) catch return;
        for (jobs) |job| {
            // A job may run messages itself (a shell call), so this can run again inside it
            // and may have closed the window.
            if (self.closed) return;
            self.runJob(a, job);
        }
    }

    fn runJob(self: *Shown, scratch: std.mem.Allocator, job: app_mod.Job) void {
        switch (job) {
            .open_file => |path| openFile(scratch, path) catch |err| self.postError(scratch, err),
            .open_folder => |path| win.openFolder(scratch, path, null) catch |err| self.postError(scratch, err),
            .show => |shown| win.openFolder(scratch, shown.folder, shown.item) catch |err| self.postError(scratch, err),
            .drag => |folder| self.dragOut(scratch, folder),
            .open_url => |url| win.openUrl(scratch, url) catch |err| self.postError(scratch, err),
            .copy => |text| win.copyText(scratch, self.win.hwnd, text) catch |err| self.postError(scratch, err),
            .theme => |dark| {
                self.win.setTheme(dark, background(dark));
                _ = self.host.setBackground(background(dark));
            },
            .flash => if (!self.win.isForeground()) self.win.flash(),
            .browse => |browse| self.pickFor(scratch, browse),
            .reload => _ = self.host.reload(),
            .close => self.closeNow(),
        }
    }

    /// Browse…: Windows' picker over the window. It runs the window's messages while it is open,
    /// so the task may end, or the question may be answered, meanwhile; `App.browsed` says
    /// nothing then. A cancel says nothing either. A question that has gone since Browse… was
    /// pressed opens no picker, a Browse… pressed while a picker is open does nothing, and a
    /// window that closed meanwhile does nothing more.
    fn pickFor(self: *Shown, scratch: std.mem.Allocator, job: app_mod.Browse) void {
        if (self.picking) return;
        _ = self.app.shared.worker.pathHint(job.question) catch return;
        self.picking = true;
        defer self.picking = false;
        const picked = win.pickPath(scratch, self.win.hwnd, job.folder, .{ .name = job.filter.name, .pattern = job.filter.pattern }) catch |err| {
            if (self.closed) return;
            return self.postError(scratch, err);
        };
        if (self.closed) return;
        if (picked) |path| self.app.browsed(job.question, path);
    }

    /// Dragging a battle's folder out: Windows' drag loop runs the window's messages, so this comes
    /// from the jobs and never from inside a WebView2 callback. The page always gets `dropped`, so
    /// it lets go of the press, and `error` first when the drag failed.
    fn dragOut(self: *Shown, scratch: std.mem.Allocator, folder: []const u8) void {
        const as: []const u8 = if (win.dragOut(scratch, self.win.hwnd, folder)) |dropped| switch (dropped) {
            .copied => "copy",
            .linked => "shortcut",
            .nothing => "nothing",
        } else |err| failed: {
            if (self.closed) return;
            self.postError(scratch, err);
            break :failed "nothing";
        };
        if (self.closed) return;
        const text = std.json.Stringify.valueAlloc(scratch, .{ .event = "dropped", .data = .{ .as = as } }, .{}) catch return;
        self.host.post(text);
    }

    /// A job that failed: the page's `error` event, in the program's own words.
    fn postError(self: *Shown, scratch: std.mem.Allocator, err: anyerror) void {
        const text = std.json.Stringify.valueAlloc(scratch, .{ .event = "error", .data = .{ .text = app_mod.failureText(scratch, err, null) } }, .{}) catch return;
        self.host.post(text);
    }

    /// Remembers where the window is, then closes WebView2 and the window.
    fn closeNow(self: *Shown) void {
        if (self.closed) return;
        self.rememberPlace();
        self.closeWindow();
    }

    fn closeWindow(self: *Shown) void {
        self.closed = true;
        self.host.close();
        self.win.close();
    }

    /// Where the window is, saved to settings.zon for next time; maximised also when it was
    /// minimised from maximised.
    fn rememberPlace(self: *Shown) void {
        const at = self.win.normalRect();
        self.app.remember(.{ .x = at.x, .y = at.y, .width = at.width, .height = at.height, .maximized = self.win.restoresMaximized() });
    }

    const Section = union(enum) { opened: []const u8, browser_stopped };

    /// Writes one of the window's sections to ZZZPSTools.log.
    fn writeLog(self: *Shown, what: Section) void {
        const io = self.ctx.io;
        var root = std.Io.Dir.cwd().openDir(io, self.ctx.layout.root, .{}) catch return;
        defer root.close(io);
        const facts: LogFacts = .{
            .clock = log_mod.Clock.windows,
            .version = self.ctx.version,
            .windows = self.ctx.windows,
            .folder = self.ctx.layout.root,
            .opened = self.ctx.opened,
        };
        switch (what) {
            .opened => |runtime| logOpened(io, root, facts, runtime),
            .browser_stopped => logBrowserStopped(io, root, facts),
        }
    }
};

test "WebView2 only gets a folder it can write to; otherwise the box gets a code" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "Tools ü", .default_dir);
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "Tools ü" });

    // Made, and left empty; already there is fine too.
    const data_folder = try std.fs.path.join(a, &.{ root, "webview" });
    try std.testing.expectEqual(@as(?u32, null), folderProblem(io, data_folder));
    try std.testing.expectEqual(@as(?u32, null), folderProblem(io, data_folder));
    var made = try tmp.dir.openDir(io, "Tools ü\\webview", .{ .iterate = true });
    defer made.close(io);
    var inside = made.iterate();
    try std.testing.expect(try inside.next(io) == null);

    // A file where the folder should be: a general code, and WebView2 is never asked.
    try tmp.dir.writeFile(io, .{ .sub_path = "Tools ü\\taken", .data = "" });
    try std.testing.expectEqual(@as(?u32, 0x80004005), folderProblem(io, try std.fs.path.join(a, &.{ root, "taken" })));
    // Windows' own errors keep their number in the box's form.
    try std.testing.expectEqual(@as(u32, 0x80070005), fromWin32(5));
    try std.testing.expectEqual(@as(u32, 0x80004005), fromWin32(0));
}

test {
    // No test opens the window; this compiles `run` and what it wires in every test run.
    std.testing.refAllDecls(@This());
}
