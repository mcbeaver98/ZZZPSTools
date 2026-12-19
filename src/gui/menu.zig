//! The window's menu: one row per screen, the rules for which rows show and which are
//! off, and the facts the footer and the menu are drawn from. The page only draws what
//! `json` gives it.

const std = @import("std");
const layout_mod = @import("../layout.zig");
const lock = @import("../lock.zig");
const servers = @import("../servers.zig");
const sourcetable = @import("../sourcetable.zig");
const state_mod = @import("../state.zig");
const system_mod = @import("../system.zig");
const testing = @import("../testing.zig");
const win = @import("../win.zig");
const Layout = layout_mod.Layout;
const System = system_mod.System;

pub const Group = enum { top, change, manage, foot };

/// What a screen needs before it works.
pub const Needs = enum { always, servers, battle_logs };

/// One row per screen. Adding a screen is its page file plus one row here.
pub const Screen = struct { id: []const u8, label: []const u8, group: Group, needs: Needs = .always, script: ?[]const u8 = null };

pub const screens = [_]Screen{
    .{ .id = "play", .label = "Play", .group = .top, .script = "screens/play.js" },
    .{ .id = "battles", .label = "Battles", .group = .top, .needs = .battle_logs, .script = "screens/battles.js" },
    .{ .id = "character", .label = "Character", .group = .change, .needs = .servers, .script = "screens/character.js" },
    .{ .id = "wengine", .label = "W-Engine", .group = .change, .needs = .servers, .script = "screens/wengine.js" },
    .{ .id = "drivedisc", .label = "Drive disc", .group = .change, .needs = .servers, .script = "screens/drivedisc.js" },
    .{ .id = "discset", .label = "Discset", .group = .change, .needs = .servers, .script = "screens/discset.js" },
    .{ .id = "rotations", .label = "Shiyu Defense / Deadly Assault", .group = .change, .needs = .servers, .script = "screens/rotations.js" },
    .{ .id = "update", .label = "Update", .group = .manage, .script = "screens/update.js" },
    .{ .id = "setup", .label = "Setup", .group = .manage, .script = "screens/setup.js" },
    .{ .id = "saves", .label = "Saves", .group = .manage, .script = "screens/saves.js" },
    .{ .id = "settings", .label = "Settings", .group = .foot, .script = "screens/settings.js" },
};

pub const Servers = enum { stopped, here, terminal };

pub const Facts = struct {
    set_up: bool = false,
    upstream: bool = false,
    servers: Servers = .stopped,
    game_running: bool = false,
    /// state.zon couldn't be read; it counts as not set up.
    damaged: bool = false,
    /// A change is being sent on the Change lane (App fills it in; `gather` doesn't know).
    sending: bool = false,
};

/// What the page draws for one row.
pub const Entry = struct {
    id: []const u8,
    label: []const u8,
    group: Group,
    script: ?[]const u8,
    off: bool,
    hint: ?[]const u8,
    /// The gradient dot after the label: Update's, when there's news.
    dot: bool = false,
};

/// The update reminder in the Activity strip, and the dot on Update (`checks.notice`).
pub const Notice = struct { reminder: ?[]const u8 = null, dot: bool = false };

pub const servers_hint = "Start the servers to change this.";

/// Why a screen's buttons are off, or null when they can be used: the servers running (they
/// outlast a task), or a task running (`task_label` is its label).
pub fn busyReason(allocator: std.mem.Allocator, running: Servers, task_label: ?[]const u8) !?[]const u8 {
    return switch (running) {
        .terminal => "The servers are running. Stop them in the command-line window they were started from first.",
        .here => "The servers are running. Stop them on Play first.",
        .stopped => if (task_label) |label| try std.fmt.allocPrint(allocator, "{s} is running. Wait for it to finish first.", .{label}) else null,
    };
}

/// The rows to show, in order. Battles is left out on Upstream remielle, and the screens
/// that change a running game are off until the servers run.
pub fn entries(allocator: std.mem.Allocator, facts: Facts) ![]Entry {
    var list: std.ArrayList(Entry) = .empty;
    for (screens) |screen| {
        if (screen.needs == .battle_logs and facts.upstream) continue;
        const off = screen.needs == .servers and facts.servers == .stopped;
        try list.append(allocator, .{
            .id = screen.id,
            .label = screen.label,
            .group = screen.group,
            .script = screen.script,
            .off = off,
            .hint = if (off) servers_hint else null,
        });
    }
    return list.items;
}

/// Reads the facts from `state.zon`, `run.lock` and the running programs. A damaged
/// `state.zon` reads as not set up. `own_pid` is this program's process ID.
pub fn gather(allocator: std.mem.Allocator, io: std.Io, layout: Layout, system: System, own_pid: u32) !Facts {
    var facts: Facts = .{};
    var root = try std.Io.Dir.cwd().openDir(io, layout.root, .{});
    defer root.close(io);
    var exe_name: ?[]const u8 = null;
    if (state_mod.load(allocator, io, root)) |current| {
        if (current.active) |active| {
            facts.set_up = true;
            facts.upstream = !sourcetable.of(active.selection.source).battle_logs;
        }
        if (current.game) |game| exe_name = game.exe_name;
    } else |err| switch (err) {
        error.OutOfMemory => return err,
        else => facts.damaged = true,
    }
    if (try servers.runningFromLock(allocator, io, root, system)) |held| {
        facts.servers = if (held.pid == own_pid) .here else .terminal;
    }
    if (exe_name) |name| facts.game_running = win.anyNamed(try system.processes(allocator), name);
    return facts;
}

/// The `facts` event's data: the menu rows and the footer's words. `task_footer` is the
/// running task's line, or null. `notice` puts the dot on Update and the reminder in the
/// Activity strip.
pub fn json(allocator: std.mem.Allocator, facts: Facts, task_footer: ?[]const u8, notice: Notice) ![]const u8 {
    const rows = try entries(allocator, facts);
    for (rows) |*row| row.dot = notice.dot and std.mem.eql(u8, row.id, "update");
    return std.json.Stringify.valueAlloc(allocator, .{
        .menu = rows,
        .sending = facts.sending,
        .servers = if (facts.servers == .stopped) "Servers stopped" else "Servers running",
        .game = if (facts.game_running) "Game running" else "Game not running",
        .task = task_footer,
        .set_up = facts.set_up,
        .upstream = facts.upstream,
        .servers_state = facts.servers,
        .game_running = facts.game_running,
        .reminder = if (notice.reminder) |text| Reminder{ .text = text } else null,
    }, .{});
}

/// The reminder as the page draws it: its words, and a button to the screen it's about.
const Reminder = struct { text: []const u8, button: []const u8 = "Go to Update", screen: []const u8 = "update" };

fn ids(allocator: std.mem.Allocator, facts: Facts) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (try entries(allocator, facts)) |entry| try list.append(allocator, entry.id);
    return list.items;
}

fn hasId(list: []const []const u8, id: []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, item, id)) return true;
    return false;
}

test "Upstream remielle has no Battles entry" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(!hasId(try ids(a, .{ .set_up = true, .upstream = true }), "battles"));
    try std.testing.expect(hasId(try ids(a, .{ .set_up = true }), "battles"));
    try std.testing.expect(hasId(try ids(a, .{}), "battles"));
}

test "the Change screens are off until the servers run, with hover text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (try entries(a, .{ .set_up = true })) |entry| {
        const changes = entry.group == .change;
        try std.testing.expectEqual(changes, entry.off);
        if (changes) {
            try std.testing.expectEqualStrings("Start the servers to change this.", entry.hint.?);
        } else {
            try std.testing.expect(entry.hint == null);
        }
    }
}

test "servers started from a command-line window turn the Change screens on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Servers{ .here, .terminal }) |running| {
        for (try entries(arena.allocator(), .{ .set_up = true, .servers = running })) |entry| {
            try std.testing.expect(!entry.off);
            try std.testing.expect(entry.hint == null);
        }
    }
}

test "the menu keeps the spec's order and groups" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try entries(arena.allocator(), .{ .set_up = true });
    const order = [_][]const u8{ "play", "battles", "character", "wengine", "drivedisc", "discset", "rotations", "update", "setup", "saves", "settings" };
    try std.testing.expectEqual(order.len, list.len);
    for (order, list) |id, entry| try std.testing.expectEqualStrings(id, entry.id);
    try std.testing.expectEqual(Group.top, list[0].group);
    try std.testing.expectEqual(Group.change, list[2].group);
    try std.testing.expectEqual(Group.manage, list[7].group);
    try std.testing.expectEqual(Group.foot, list[10].group);
    try std.testing.expectEqualStrings("screens/settings.js", list[10].script.?);
    try std.testing.expectEqualStrings("screens/update.js", list[7].script.?);
    try std.testing.expectEqualStrings("screens/battles.js", list[1].script.?);
    try std.testing.expectEqualStrings("screens/play.js", list[0].script.?);
    try std.testing.expectEqualStrings("screens/character.js", list[2].script.?);
    try std.testing.expectEqualStrings("screens/wengine.js", list[3].script.?);
    try std.testing.expectEqualStrings("screens/drivedisc.js", list[4].script.?);
    try std.testing.expectEqualStrings("screens/discset.js", list[5].script.?);
    try std.testing.expectEqualStrings("screens/rotations.js", list[6].script.?);
}

fn pretendRoot(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]const u8 {
    return std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
}

test "the facts come from state.zon, run.lock and the running programs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try pretendRoot(a, &tmp);
    try state_mod.save(io, tmp.dir, .{
        .game = .{ .folder = "D:\\Pretend", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "x", .selection = state_mod.sample_entry },
    });
    var fake: testing.FakeSystem = .{ .others = &.{
        .{ .pid = 900, .name = "ZZZPSTools.exe" },
        .{ .pid = 1234, .name = "ZenlessZoneZeroBeta.exe" },
    } };

    // No lock: the servers are stopped.
    var facts = try gather(a, io, .{ .root = root }, fake.system(), 900);
    try std.testing.expect(facts.set_up);
    try std.testing.expect(!facts.upstream);
    try std.testing.expect(!facts.damaged);
    try std.testing.expectEqual(Servers.stopped, facts.servers);
    try std.testing.expect(facts.game_running);

    try tmp.dir.writeFile(io, .{ .sub_path = lock.file_name, .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    facts = try gather(a, io, .{ .root = root }, fake.system(), 5);
    try std.testing.expectEqual(Servers.terminal, facts.servers);
    facts = try gather(a, io, .{ .root = root }, fake.system(), 900);
    try std.testing.expectEqual(Servers.here, facts.servers);

    // The game isn't running, and Upstream is noticed.
    fake.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    var upstream = state_mod.sample_entry;
    upstream.source = .remielle;
    try state_mod.save(io, tmp.dir, .{
        .game = .{ .folder = "D:\\Pretend", .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "x", .selection = upstream },
    });
    facts = try gather(a, io, .{ .root = root }, fake.system(), 900);
    try std.testing.expect(facts.upstream);
    try std.testing.expect(!facts.game_running);
}

test "a damaged state.zon reads as not set up, and nothing stops" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = state_mod.file_name, .data = "this is not a state file" });
    const root = try pretendRoot(a, &tmp);
    var fake: testing.FakeSystem = .{};
    const facts = try gather(a, io, .{ .root = root }, fake.system(), 900);
    try std.testing.expect(!facts.set_up);
    try std.testing.expect(facts.damaged);
    try std.testing.expectEqual(Servers.stopped, facts.servers);
    try std.testing.expect(!facts.game_running);

    // Nothing installed at all is not damage.
    var empty = std.testing.tmpDir(.{});
    defer empty.cleanup();
    const none = try pretendRoot(a, &empty);
    const fresh = try gather(a, io, .{ .root = none }, fake.system(), 900);
    try std.testing.expect(!fresh.set_up and !fresh.damaged);
}

test "the facts event is the JSON the page draws" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try json(a, .{ .set_up = true, .upstream = true, .servers = .terminal, .game_running = true }, "Settings running \u{b7} 37%", .{});
    const want = "{\"menu\":[" ++
        "{\"id\":\"play\",\"label\":\"Play\",\"group\":\"top\",\"script\":\"screens/play.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"character\",\"label\":\"Character\",\"group\":\"change\",\"script\":\"screens/character.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"wengine\",\"label\":\"W-Engine\",\"group\":\"change\",\"script\":\"screens/wengine.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"drivedisc\",\"label\":\"Drive disc\",\"group\":\"change\",\"script\":\"screens/drivedisc.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"discset\",\"label\":\"Discset\",\"group\":\"change\",\"script\":\"screens/discset.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"rotations\",\"label\":\"Shiyu Defense / Deadly Assault\",\"group\":\"change\",\"script\":\"screens/rotations.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"update\",\"label\":\"Update\",\"group\":\"manage\",\"script\":\"screens/update.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"setup\",\"label\":\"Setup\",\"group\":\"manage\",\"script\":\"screens/setup.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"saves\",\"label\":\"Saves\",\"group\":\"manage\",\"script\":\"screens/saves.js\",\"off\":false,\"hint\":null,\"dot\":false}," ++
        "{\"id\":\"settings\",\"label\":\"Settings\",\"group\":\"foot\",\"script\":\"screens/settings.js\",\"off\":false,\"hint\":null,\"dot\":false}" ++
        "],\"sending\":false,\"servers\":\"Servers running\",\"game\":\"Game running\",\"task\":\"Settings running \u{b7} 37%\",\"set_up\":true,\"upstream\":true,\"servers_state\":\"terminal\",\"game_running\":true,\"reminder\":null}";
    try std.testing.expectEqualStrings(want, got);

    const idle = try json(a, .{}, null, .{});
    try std.testing.expect(std.mem.indexOf(u8, idle, "\"servers\":\"Servers stopped\",\"game\":\"Game not running\",\"task\":null,\"set_up\":false,\"upstream\":false,\"servers_state\":\"stopped\",\"game_running\":false,\"reminder\":null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, idle, "\"hint\":\"Start the servers to change this.\",\"dot\":false") != null);
}

test "the update reminder and the dot on Update reach the facts event" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try json(a, .{ .set_up = true }, null, .{ .reminder = "An update is available.", .dot = true });
    // Only Update has the dot.
    try std.testing.expect(std.mem.indexOf(u8, got, "{\"id\":\"update\",\"label\":\"Update\",\"group\":\"manage\",\"script\":\"screens/update.js\",\"off\":false,\"hint\":null,\"dot\":true}") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "\"dot\":true"));
    try std.testing.expect(std.mem.endsWith(u8, got, ",\"reminder\":{\"text\":\"An update is available.\",\"button\":\"Go to Update\",\"screen\":\"update\"}}"));
    // The dot without the reminder, once it's closed.
    const closed = try json(a, .{ .set_up = true }, null, .{ .dot = true });
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, closed, "\"dot\":true"));
    try std.testing.expect(std.mem.endsWith(u8, closed, ",\"reminder\":null}"));
}

test "the reason buttons are off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try busyReason(a, .stopped, null)) == null);
    try std.testing.expectEqualStrings("The servers are running. Stop them on Play first.", (try busyReason(a, .here, null)).?);
    try std.testing.expectEqualStrings("The servers are running. Stop them in the command-line window they were started from first.", (try busyReason(a, .terminal, "Setup")).?);
    try std.testing.expectEqualStrings("Verify is running. Wait for it to finish first.", (try busyReason(a, .stopped, "Verify")).?);
    // The servers outlast a task, so they're the reason given.
    try std.testing.expectEqualStrings("The servers are running. Stop them on Play first.", (try busyReason(a, .here, "Update")).?);
}
