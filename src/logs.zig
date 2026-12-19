//! `ZZZPSTools logs [--site]`: the battle-logs folder (spec section 9.4). The l key in
//! `run` opens it the same way.

const std = @import("std");
const battlelogs = @import("battlelogs.zig");
const layout_mod = @import("layout.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const system_mod = @import("system.zig");
const Events = @import("events.zig").Events;

/// ZZZ Combat Analytics, which reads battle logs.
pub const site = "https://zzz.analytics.moe/";

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    system: system_mod.System,
    events: Events,
};

/// `logs` only takes `--site`. True when it was given, or null for anything else.
pub fn parseFlags(options: []const [:0]const u8) ?bool {
    var with_site = false;
    for (options) |option| {
        if (!std.mem.eql(u8, option, "--site")) return null;
        with_site = true;
    }
    return with_site;
}

pub fn run(ctx: Context, with_site: bool) !void {
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const current = try state_mod.load(ctx.allocator, ctx.io, root);
    const active = current.active orelse {
        ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
        return error.Reported;
    };
    if (!sourcetable.of(active.selection.source).battle_logs) {
        ctx.events.say(.info, "Upstream remielle doesn't write battle logs; Battle-stats does. To switch, run `ZZZPSTools setup`.", .{});
        return;
    }
    open(ctx.allocator, ctx.io, ctx.layout, ctx.system, ctx.events);
    if (with_site) {
        ctx.events.say(.info, "Opening ZZZ Combat Analytics ({s}) in your web browser.", .{site});
        ctx.system.openUrl(ctx.allocator, site);
    }
}

/// Opens the newest battle in File Explorer (spec section 3.9), the first that applies:
/// - a battle log loose in `data/logs` (not filed yet): `data/logs`, with the newest one selected;
/// - the newest battle folder: its session folder, with it selected;
/// - otherwise `data/logs`, with nothing selected.
pub fn open(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, system: system_mod.System, events: Events) void {
    const found = where(allocator, io, layout) catch return;
    const at = found orelse
        return events.say(.info, "No battle logs yet. They appear in data\\{s} when a battle ends during `ZZZPSTools run`.", .{battleName(allocator, io, layout)});
    system.openFolder(allocator, at.folder, at.select);
}

/// The name of the active server's battle folder under `data`: `logs` or `battlestats`.
fn battleName(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout) []const u8 {
    const path = activeRoot(allocator, io, layout) catch return "logs";
    return std.fs.path.basename(path);
}

/// The active server's battle folder, `data\logs` or `data\battlestats`. `data\logs` when
/// nothing is set up or state.zon can't be read: the folders are looked in then, and not found.
pub fn activeRoot(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout) ![]u8 {
    if (std.Io.Dir.cwd().openDir(io, layout.root, .{})) |opened| {
        var root = opened;
        defer root.close(io);
        if (state_mod.load(allocator, io, root)) |current| {
            if (current.active) |active| return layout.battleRoot(allocator, active.selection);
        } else |err| if (err == error.OutOfMemory) return err;
    } else |_| {}
    return layout.path(allocator, &.{ "data", "logs" });
}

/// Where `logs` opens File Explorer: the folder, and the item selected in it, if any.
pub const Where = struct { folder: []const u8, select: ?[]const u8 };

/// Where `logs` opens File Explorer (the same three cases as `open`); null when there's no data\logs.
pub fn where(allocator: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout) !?Where {
    const folder = try activeRoot(allocator, io, layout);
    var logs = std.Io.Dir.cwd().openDir(io, folder, .{ .iterate = true }) catch return null;
    defer logs.close(io);
    if (battlelogs.newest(allocator, io, logs) catch null) |name| {
        return .{ .folder = folder, .select = std.fs.path.join(allocator, &.{ folder, name }) catch null };
    }
    if (battlelogs.newestBattle(allocator, io, logs) catch null) |latest| found: {
        const session = std.fs.path.join(allocator, &.{ folder, latest.session }) catch break :found;
        const battle = std.fs.path.join(allocator, &.{ session, latest.battle }) catch break :found;
        return .{ .folder = session, .select = battle };
    }
    return .{ .folder = folder, .select = null };
}

const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;

test "logs opens the battle-logs folder with the newest log selected, and the site with --site" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try state_mod.save(io, tmp.dir, .{ .active = .{ .folder = "build", .selection = state_mod.sample_entry } });
    var fake: testing.FakeSystem = .{};
    var recorder: Recorder = .init(allocator, &.{});
    const ctx: Context = .{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .system = fake.system(), .events = recorder.events() };

    try run(ctx, false);
    try std.testing.expect(recorder.saw("No battle logs yet."));
    try std.testing.expectEqual(@as(usize, 0), fake.folders_opened);

    try tmp.dir.createDirPath(io, "data/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/logs/endbattle_1.pb", .data = "battle" });
    try run(ctx, true);
    try std.testing.expectEqual(@as(usize, 1), fake.folders_opened);
    try std.testing.expect(std.mem.endsWith(u8, fake.folder_opened, "data" ++ std.fs.path.sep_str ++ "logs"));
    try std.testing.expect(std.mem.endsWith(u8, fake.selected.?, "endbattle_1.pb"));
    try std.testing.expectEqualStrings(site, fake.url_opened.?);
    try std.testing.expectEqual(@as(?bool, true), parseFlags(&.{"--site"}));
    try std.testing.expectEqual(@as(?bool, false), parseFlags(&.{}));
    try std.testing.expect(parseFlags(&.{"--web"}) == null);
}

/// Test helper: writes `name` in `folder` (made if need be) of `dir`, modified at `seconds` since 1970.
fn writeAt(dir: std.Io.Dir, folder: []const u8, name: []const u8, seconds: i64) !void {
    const io = std.testing.io;
    try dir.createDirPath(io, folder);
    var made = try dir.openDir(io, folder, .{});
    defer made.close(io);
    try made.writeFile(io, .{ .sub_path = name, .data = "battle" });
    var written = try made.openFile(io, name, .{ .mode = .read_write });
    defer written.close(io);
    try written.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
}

test "logs selects the newest battle folder, by its report's time" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try state_mod.save(io, tmp.dir, .{ .active = .{ .folder = "build", .selection = state_mod.sample_entry } });
    var fake: testing.FakeSystem = .{};
    var recorder: Recorder = .init(allocator, &.{});
    const ctx: Context = .{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .system = fake.system(), .events = recorder.events() };

    // No battles at all: data\logs, with nothing selected.
    try tmp.dir.createDirPath(io, "data/logs");
    try run(ctx, false);
    try std.testing.expectEqual(@as(usize, 1), fake.folders_opened);
    try std.testing.expect(std.mem.endsWith(u8, fake.folder_opened, "data" ++ std.fs.path.sep_str ++ "logs"));
    try std.testing.expect(fake.selected == null);

    // An older UTC-named session folder sorts after the newer local-named one: the report's time decides.
    try writeAt(tmp.dir, "data/logs/2026-10-22_19-00-00/B01 53028 PHX-VEL-REM", "endbattle_1.pb", 1_000);
    try writeAt(tmp.dir, "data/logs/2026-10-22_16-10-00/B02 61007 ELL-ANB-NIC", "endbattle_2.pb", 2_000);
    // Newer, but not a battle log in a session folder: a folder that isn't a session, and a battle folder with no report.
    try writeAt(tmp.dir, "data/logs/notes/B03 ----", "endbattle_3.pb", 9_000);
    try writeAt(tmp.dir, "data/logs/2026-10-22_17-00-00/B04 ----", "endbattle_4_loadout.json", 9_000);
    try run(ctx, false);
    try std.testing.expectEqual(@as(usize, 2), fake.folders_opened);
    try std.testing.expect(std.mem.endsWith(u8, fake.folder_opened, "data" ++ std.fs.path.sep_str ++ "logs" ++ std.fs.path.sep_str ++ "2026-10-22_16-10-00"));
    try std.testing.expect(std.mem.endsWith(u8, fake.selected.?, "2026-10-22_16-10-00" ++ std.fs.path.sep_str ++ "B02 61007 ELL-ANB-NIC"));

    // A battle still loose in data\logs comes first.
    try tmp.dir.writeFile(io, .{ .sub_path = "data/logs/endbattle_3.pb", .data = "battle" });
    try run(ctx, false);
    try std.testing.expectEqual(@as(usize, 3), fake.folders_opened);
    try std.testing.expect(std.mem.endsWith(u8, fake.folder_opened, "data" ++ std.fs.path.sep_str ++ "logs"));
    try std.testing.expect(std.mem.endsWith(u8, fake.selected.?, "data" ++ std.fs.path.sep_str ++ "logs" ++ std.fs.path.sep_str ++ "endbattle_3.pb"));
}

test "on upstream remielle, logs says there are none instead" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var upstream = state_mod.sample_entry;
    upstream.source = .remielle;
    try state_mod.save(io, tmp.dir, .{ .active = .{ .folder = "build", .selection = upstream } });
    var fake: testing.FakeSystem = .{};
    var recorder: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path }) }, .system = fake.system(), .events = recorder.events() }, true);
    try std.testing.expect(recorder.saw("info: Upstream remielle doesn't write battle logs; Battle-stats does."));
    try std.testing.expectEqual(@as(usize, 0), fake.folders_opened);
    try std.testing.expect(fake.url_opened == null);
}

test "where names the folder and the item logs would open" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const layout: layout_mod.Layout = .{ .root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path }) };
    const sep = std.fs.path.sep_str;

    // No data\logs: nothing to open.
    try std.testing.expect((try where(allocator, io, layout)) == null);

    // No battles at all: data\logs, nothing selected.
    try tmp.dir.createDirPath(io, "data/logs");
    const empty = (try where(allocator, io, layout)).?;
    try std.testing.expect(std.mem.endsWith(u8, empty.folder, "data" ++ sep ++ "logs"));
    try std.testing.expect(empty.select == null);

    // The newest battle folder: its session folder, with it selected.
    try writeAt(tmp.dir, "data/logs/2026-10-22_19-00-00/B01 53028 PHX-VEL-REM", "endbattle_1.pb", 1_000);
    try writeAt(tmp.dir, "data/logs/2026-10-22_16-10-00/B02 61007 ELL-ANB-NIC", "endbattle_2.pb", 2_000);
    const filed = (try where(allocator, io, layout)).?;
    try std.testing.expect(std.mem.endsWith(u8, filed.folder, "data" ++ sep ++ "logs" ++ sep ++ "2026-10-22_16-10-00"));
    try std.testing.expect(std.mem.endsWith(u8, filed.select.?, "2026-10-22_16-10-00" ++ sep ++ "B02 61007 ELL-ANB-NIC"));

    // A battle still loose comes first.
    try tmp.dir.writeFile(io, .{ .sub_path = "data/logs/endbattle_3.pb", .data = "battle" });
    const loose = (try where(allocator, io, layout)).?;
    try std.testing.expect(std.mem.endsWith(u8, loose.folder, "data" ++ sep ++ "logs"));
    try std.testing.expect(std.mem.endsWith(u8, loose.select.?, "data" ++ sep ++ "logs" ++ sep ++ "endbattle_3.pb"));
}

test "logs opens data\\battlestats on Kaysanrooms, and data\\logs is left out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try state_mod.save(io, tmp.dir, .{ .active = .{ .folder = "build", .selection = testing.kaysanEntry(.kaysanrooms) } });
    var fake: testing.FakeSystem = .{};
    var recorder: Recorder = .init(allocator, &.{});
    const ctx: Context = .{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .system = fake.system(), .events = recorder.events() };

    try tmp.dir.createDirPath(io, "data/logs");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/logs/endbattle_9.pb", .data = "not this server's" });
    try run(ctx, false);
    try std.testing.expect(recorder.saw("No battle logs yet. They appear in data\\battlestats when a battle ends"));
    try std.testing.expect(!recorder.saw("doesn't write battle logs"));
    try std.testing.expectEqual(@as(usize, 0), fake.folders_opened);

    try tmp.dir.createDirPath(io, "data/battlestats");
    try tmp.dir.writeFile(io, .{ .sub_path = "data/battlestats/endbattle_1.pb", .data = "battle" });
    try run(ctx, false);
    try std.testing.expectEqual(@as(usize, 1), fake.folders_opened);
    try std.testing.expect(std.mem.endsWith(u8, fake.folder_opened, "data" ++ std.fs.path.sep_str ++ "battlestats"));
    try std.testing.expect(std.mem.endsWith(u8, fake.selected.?, "endbattle_1.pb"));
}
