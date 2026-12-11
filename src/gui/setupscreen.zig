//! The Setup screen's engine side (gui-design spec 10): what's installed, read by a look, and its
//! three buttons as the window's tasks (Change setup, Verify, Clean). The page only draws what
//! `facts` gives it.

const std = @import("std");
const catalog = @import("../catalog.zig");
const gamefiles = @import("../gamefiles.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const menu = @import("menu.zig");
const worker = @import("worker.zig");

/// The tasks' titles, for the command table and each task's log heading.
pub const setup_title = "Setting up";
pub const verify_title = "Verifying the game's files";
pub const clean_title = "Cleaning leftover files";

/// What's installed, as the page words it.
const Installed = struct {
    /// "<Battle-stats or Upstream remielle> for <client version>".
    title: []const u8,
    /// "Server <first 12>, patch <first 12>".
    commits: []const u8,
    folder: []const u8,
};

/// The `setup.facts` look's reply: what's installed (or null), why the buttons are off (or
/// null), and where the servers run. A damaged state.zon reads as not set up, as the menu reads it.
pub fn facts(look: worker.Look, _: std.json.Value) ![]const u8 {
    const a = look.allocator;
    var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
    defer root.close(look.io);
    const current = state_mod.load(a, look.io, root) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => state_mod.State{},
    };
    return std.json.Stringify.valueAlloc(a, .{
        .installed = try installedPart(a, current),
        .busy = try menu.busyReason(a, look.servers, look.task_label),
        .servers = @tagName(look.servers),
        // Whether Change setup can switch the server: more than one offered (`catalog.offered`).
        .server_choice = catalog.offered.len > 1,
    }, .{});
}

fn installedPart(allocator: std.mem.Allocator, current: state_mod.State) !?Installed {
    const active = current.active orelse return null;
    const game = current.game orelse return null;
    const entry = active.selection;
    return .{
        .title = try installedTitle(allocator, entry),
        .commits = try std.fmt.allocPrint(allocator, "Server {s}, patch {s}", .{ short(entry.server.commit), short(entry.patch.commit) }),
        .folder = game.folder,
    };
}

/// The server's name as the window says it (no "(adds combat logs)").
pub fn sourceName(source: catalog.Source) []const u8 {
    return source.name();
}

/// "<Battle-stats or Upstream remielle> for <client version>".
pub fn installedTitle(allocator: std.mem.Allocator, entry: catalog.Entry) ![]const u8 {
    return std.fmt.allocPrint(allocator, "{s} for {s}", .{ sourceName(entry.source), entry.client_version });
}

fn short(commit: []const u8) []const u8 {
    return commit[0..@min(commit.len, 12)];
}

/// Set up now / Change setup: `setup.run`, as the command line runs it. The first launch uses it too.
pub fn setupTask(ctx: setup.Context, _: std.json.Value) !void {
    return setup.run(ctx);
}

/// Verify: Zift's verify on the game folder.
pub fn verifyTask(ctx: setup.Context, _: std.json.Value) !void {
    return gamefiles.run(ctx, .verify);
}

/// Clean: Zift's clean on the game folder, asking first.
pub fn cleanTask(ctx: setup.Context, _: std.json.Value) !void {
    return gamefiles.run(ctx, .clean);
}

const testing = @import("../testing.zig");
const settingsfile = @import("settingsfile.zig");
const Recorder = @import("../events.zig").Recorder;
const World = setup.World;
const changes_mod = @import("changes.zig");

fn lookAt(world: *World, running: menu.Servers, task_label: ?[]const u8) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = std.testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = running,
        .task_label = task_label,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("\n== expected to find ==\n{s}\n== in ==\n{s}\n==\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "Setup shows what's installed, and why its buttons are off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();

    // `server_choice`: whether Change setup can switch the server (more than one offered).
    const choice = if (catalog.offered.len > 1) "true" else "false";
    try std.testing.expectEqualStrings("{\"installed\":null,\"busy\":null,\"servers\":\"stopped\",\"server_choice\":" ++ choice ++ "}", try facts(lookAt(world, .stopped, null), .null));

    // A damaged state.zon reads as not set up.
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/state.zon", .data = "this is not a state file" });
    try expectContains(try facts(lookAt(world, .stopped, null), .null), "\"installed\":null");
    try world.tmp.dir.deleteFile(std.testing.io, "ZZZPSTools/state.zon");

    _ = try world.installed();
    const current = try world.state();
    const entry = current.active.?.selection;
    const want = try std.fmt.allocPrint(a, "\"installed\":{{\"title\":\"Battle-stats for CNBetaWin3.3.4\",\"commits\":\"Server {s}, patch {s}\",\"folder\":", .{ entry.server.commit[0..12], entry.patch.commit[0..12] });
    const got = try facts(lookAt(world, .stopped, null), .null);
    try expectContains(got, want);
    try expectContains(got, "\"busy\":null,\"servers\":\"stopped\",\"server_choice\":" ++ choice ++ "}");
    const folder = try std.json.Stringify.valueAlloc(a, current.game.?.folder, .{});
    try expectContains(got, folder);

    const here = try facts(lookAt(world, .here, null), .null);
    try expectContains(here, "\"busy\":\"The servers are running. Stop them on Play first.\",\"servers\":\"here\",\"server_choice\":" ++ choice ++ "}");
    const terminal = try facts(lookAt(world, .terminal, null), .null);
    try expectContains(terminal, "\"servers\":\"terminal\",\"server_choice\":" ++ choice ++ "}");
    try expectContains(try facts(lookAt(world, .stopped, "Setup"), .null), "\"busy\":\"Setup is running. Wait for it to finish first.\"");
}

test "Verify and Clean run as the command line's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(a);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(a, io, game_path);

    var verifying: Recorder = .init(a, &.{});
    try verifyTask(world.context(&verifying), .null);
    try std.testing.expect(verifying.saw("success: Every game file is there and matches the game's file list."));

    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk", .data = "left over" });
    var declined: Recorder = .init(a, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, cleanTask(world.context(&declined), .null));
    try std.testing.expect(world.exists("game/ZenlessZoneZeroBeta_Data/StreamingAssets/old.blk"));
}
