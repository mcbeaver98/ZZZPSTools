//! Voices from the live game on Kaysanrooms (Part 6): the game downloads about 25 GB of
//! voices at its login screen, so the live game's matching files are put into the beta's
//! `Persistent\Audio\Windows` first. Only files the beta lacks are added; nothing is ever
//! replaced or deleted, and `Hotfix.pck`/`Patch.pck` (the game rewrites them) are never put in.

const std = @import("std");
const zift = @import("zift");
const liveaudio = @import("liveaudio.zig");
const livecopy = @import("livecopy.zig");
const win = @import("win.zig");
const Events = @import("events.zig").Events;
const Recorder = @import("events.zig").Recorder;
const sourcetable = @import("sourcetable.zig");
const livesetup = @import("livesetup.zig");
const lock = @import("lock.zig");
const servers = @import("servers.zig");
const setup = @import("setup.zig");
const state_mod = @import("state.zig");
const textwords = @import("words.zig");

/// Where the live voices come from: the kept copy `<game>\live-audio\live`, or the live game's folder.
pub const Source = union(enum) { copy: []const u8, live: []const u8 };

pub const Item = struct { from: []const u8, to: []const u8, size: u64 };

pub const Done = struct { files: usize, bytes: u64, linked: bool };

const part_suffix = ".zzzps-part";
/// Space to leave free on the game's drive when files have to be copied.
const spare: u64 = 2 * 1024 * 1024 * 1024;

pub const words = struct {
    pub const voices_note = "Voices: Kaysanrooms downloads the game's voices (about 25 GB) at the login screen.";
    pub const offer_line = "The live game on this PC has {s} of them, which can be put in first so only the rest is downloaded.";
    pub const question = "Put in the live game's voices first?";
    pub const done = "Put in {d} voice files ({s}) from the live game. The game downloads the rest at the login screen.";
    pub const done_linked = " They're links, so they take no extra space.";
    pub const nothing = "The live game's voices are already in.";
    pub const beta_running = "The game is running. Close it first: voices are only put in while it's closed.";
    pub const live_running = "The live game is running. Close it first: its voices are only read while it's closed.";
    pub const no_space = "The game's drive has {s} free, but the live game's voices need {s} and 2 GB to spare. Nothing was put in.";
    pub const elsewhere = "Kaysanrooms gets its voices another way: the live game's voice files are put in by Setup, and the game downloads the rest at the login screen. Live audio isn't used with it.";
};

/// The two source trees (each holds `Full\...`), Persistent last so it wins.
fn trees(allocator: std.mem.Allocator, source: Source) ![2][]const u8 {
    return switch (source) {
        .live => |folder| .{
            try std.fs.path.join(allocator, &.{ folder, "ZenlessZoneZero_Data", "StreamingAssets", "Audio", "Windows" }),
            try std.fs.path.join(allocator, &.{ folder, "ZenlessZoneZero_Data", "Persistent", "Audio", "Windows" }),
        },
        // The kept copy mirrors `Audio\` (see `livecopy.pairs`).
        .copy => |folder| .{
            try std.fs.path.join(allocator, &.{ folder, "StreamingAssets", "Windows" }),
            try std.fs.path.join(allocator, &.{ folder, "Persistent", "Windows" }),
        },
    };
}

fn isRewritten(rel: []const u8) bool {
    const name = std.fs.path.basename(rel);
    return std.ascii.eqlIgnoreCase(name, "Hotfix.pck") or std.ascii.eqlIgnoreCase(name, "Patch.pck");
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn lessItem(_: void, a: Item, b: Item) bool {
    return std.mem.lessThan(u8, a.to, b.to);
}

/// The files to put in: the source's voice files the beta lacks, without Hotfix/Patch,
/// a `Persistent` file winning over the `StreamingAssets` one at the same path.
pub fn pending(allocator: std.mem.Allocator, io: std.Io, source: Source, p: liveaudio.Paths) ![]Item {
    const cwd = std.Io.Dir.cwd();
    const target = try std.fs.path.join(allocator, &.{ p.persistent, "Windows" });
    var items: std.ArrayList(Item) = .empty;
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    for (try trees(allocator, source)) |tree| {
        for (try liveaudio.filesUnder(allocator, io, tree)) |rel| {
            if (isRewritten(rel)) continue;
            const to = try std.fs.path.join(allocator, &.{ target, rel });
            if (exists(io, to)) continue;
            const from = try std.fs.path.join(allocator, &.{ tree, rel });
            const size = (try cwd.statFile(io, from, .{})).size;
            const key = try std.ascii.allocLowerString(allocator, rel);
            if (at.get(key)) |index| {
                items.items[index] = .{ .from = from, .to = to, .size = size };
            } else {
                try at.put(allocator, key, items.items.len);
                try items.append(allocator, .{ .from = from, .to = to, .size = size });
            }
        }
    }
    std.mem.sort(Item, items.items, {}, lessItem);
    return items.items;
}

fn realLink(io: std.Io, from: []const u8, to: []const u8) anyerror!void {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    try win.hardLink(arena.allocator(), from, to);
}

/// Puts the items in. A `.copy` source is hard-linked file by file when it can be; a `.live`
/// source is always copied (the live game's own files are never linked). `error.NoSpace`
/// before anything is put in when copying is needed and `free` is known and the bytes to put
/// plus 2 GiB don't fit.
pub fn put(allocator: std.mem.Allocator, io: std.Io, events: Events, source: Source, items: []const Item, free: ?u64) !Done {
    return putWith(allocator, io, events, items, free, source == .copy, realLink);
}

/// The topmost folder of `dir`'s path that doesn't exist yet, or null when `dir` does.
fn firstMissing(io: std.Io, dir: []const u8) ?[]const u8 {
    var missing: ?[]const u8 = null;
    var at: []const u8 = dir;
    while (!exists(io, at)) {
        missing = at;
        at = std.fs.path.dirname(at) orelse break;
    }
    return missing;
}

/// Whether the target is under the beta's `Windows\Min\` (see `liveaudio.inPlace`).
fn isInPlace(to: []const u8) bool {
    const at = std.ascii.findIgnoreCase(to, "\\Windows\\Min\\") orelse return false;
    return liveaudio.inPlace(to[at + 1 ..]);
}

pub fn putWith(
    allocator: std.mem.Allocator,
    io: std.Io,
    events: Events,
    all: []const Item,
    free: ?u64,
    may_link: bool,
    link: *const fn (io: std.Io, from: []const u8, to: []const u8) anyerror!void,
) !Done {
    const cwd = std.Io.Dir.cwd();
    // Never replace: only what isn't there.
    var todo: std.ArrayList(Item) = .empty;
    var total: u64 = 0;
    for (all) |item| {
        if (exists(io, item.to)) continue;
        try todo.append(allocator, item);
        total += item.size;
    }
    const items = todo.items;
    var done: Done = .{ .files = 0, .bytes = 0, .linked = true };
    if (items.len == 0) {
        done.linked = false;
        return done;
    }
    defer events.progressDone();
    // `Windows\Min\` files are copied, never linked: the game writes them in place (`liveaudio.inPlace`).
    var min_bytes: u64 = 0;
    var trial: ?usize = null;
    for (items, 0..) |item, i| {
        if (may_link and !isInPlace(item.to)) {
            if (trial == null) trial = i;
        } else min_bytes += item.size;
    }
    var copying = !may_link or trial == null;
    var first_linked = false;
    if (may_link) {
        if (zift.stopRequested()) return error.Interrupted;
        if (free) |space| if (min_bytes > 0 and min_bytes +| spare > space) return error.NoSpace;
        var made: ?[]const u8 = null;
        if (trial) |t| {
            const dir = std.fs.path.dirname(items[t].to).?;
            made = firstMissing(io, dir);
            try cwd.createDirPath(io, dir);
            if (link(io, items[t].from, items[t].to)) |_| {
                first_linked = true;
            } else |_| {
                copying = true;
            }
        }
        if (copying) {
            if (free) |space| if (total +| spare > space) {
                if (made) |folder| cwd.deleteTree(io, folder) catch {};
                return error.NoSpace;
            };
        }
    } else if (free) |space| if (total +| spare > space) return error.NoSpace;
    for (items, 0..) |item, i| {
        if (first_linked and i == trial.?) {
            done.files += 1;
            done.bytes += item.size;
            events.progress("Putting in voices", done.bytes, total);
            continue;
        }
        if (zift.stopRequested()) return error.Interrupted;
        try cwd.createDirPath(io, std.fs.path.dirname(item.to).?);
        if (copying or isInPlace(item.to)) {
            try copyOne(allocator, io, item);
            done.linked = false;
        } else link(io, item.from, item.to) catch {
            try copyOne(allocator, io, item);
            done.linked = false;
        };
        done.files += 1;
        done.bytes += item.size;
        events.progress("Putting in voices", done.bytes, total);
    }
    return done;
}

fn copyOne(allocator: std.mem.Allocator, io: std.Io, item: Item) !void {
    const cwd = std.Io.Dir.cwd();
    const part = try std.fmt.allocPrint(allocator, "{s}{s}", .{ item.to, part_suffix });
    defer allocator.free(part);
    const mtime = (try cwd.statFile(io, item.from, .{})).mtime;
    errdefer cwd.deleteFile(io, part) catch {};
    try liveaudio.copyInPlace(io, item.from, part);
    {
        var copy = try cwd.openFile(io, part, .{ .mode = .read_write });
        defer copy.close(io);
        try copy.setTimestamps(io, .{ .modify_timestamp = .{ .new = mtime } });
    }
    try std.Io.Dir.rename(cwd, part, cwd, item.to, io);
}

/// The kept copy when it has files, else the live game's folder when it's a live game, else null.
pub fn sourceFor(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths, live_folder: ?[]const u8) ?Source {
    const kept = std.fs.path.join(allocator, &.{ p.store, "live" }) catch return null;
    for ([_][]const u8{ p.live_sa, p.live_pers }) |tree| {
        const files = liveaudio.filesUnder(allocator, io, tree) catch continue;
        if (files.len != 0) return .{ .copy = kept };
    }
    if (live_folder) |folder| if (livecopy.isLive(io, folder)) return .{ .live = folder };
    return null;
}

/// A file error while putting voices in isn't worth failing Setup over: the install is finished
/// and the files already put in stay. Only Stop and running out of memory go on up.
fn couldntPut(events: Events, err: anyerror) !void {
    switch (err) {
        error.Interrupted, error.OutOfMemory => |e| return e,
        else => {
            events.say(.warning, "The live game's voices couldn't all be put in.", .{});
            textwords.report(events, err);
        },
    }
}

/// Says what Kaysanrooms does about voices and, with a live game to take them from, offers to
/// put them in before the first login (Part 6). With `asked`, the live game is found or chosen
/// and the player is asked; without it (`voices yes`) the live game used before or the first one
/// found is used and nothing is asked. Refusals (a game running) and too little room are warnings:
/// nothing is changed and the caller carries on. A file error while putting in is a warning too (the
/// files already put in stay). Only Stop (`error.Interrupted`) and running out of memory fail.
pub fn offer(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State, game: state_mod.Game, asked: bool) !void {
    _ = root;
    const a = ctx.allocator;
    const io = ctx.io;
    const events = ctx.events;
    events.say(.info, words.voices_note, .{});
    const p = try liveaudio.paths(a, game.folder, game.exe_name);

    const known: ?[]const u8 = if (current.live_audio) |live| (if (live.live_folder.len != 0) live.live_folder else null) else null;
    var source = sourceFor(a, io, p, known);
    if (source == null) {
        const found = try livecopy.find(a, io, ctx.system);
        if (asked) {
            // Nothing found: no folder is asked for, since most players have no live game.
            if (found.len != 0) if (try livesetup.pickLive(ctx, current.*)) |folder| {
                source = sourceFor(a, io, p, folder);
            };
        } else if (found.len != 0) source = sourceFor(a, io, p, found[0]);
    }
    const from = source orelse return;

    const items = pending(a, io, from, p) catch |err| return couldntPut(events, err);
    if (items.len == 0) {
        events.say(.info, words.nothing, .{});
        return;
    }
    var total: u64 = 0;
    for (items) |item| total += item.size;
    var size_buffer: [32]u8 = undefined;
    events.say(.info, words.offer_line, .{textwords.size(&size_buffer, total)});
    if (asked and !try events.prompter.yesNo(words.question, true)) return;

    if (win.anyNamed(try ctx.system.processes(a), game.exe_name)) {
        events.say(.warning, words.beta_running, .{});
        return;
    }
    if (from == .live and try livecopy.liveRunning(ctx.system, a)) {
        events.say(.warning, words.live_running, .{});
        return;
    }
    const free = ctx.free_space(io, game.folder) catch null;
    const done = put(a, io, events, from, items, free) catch |err| switch (err) {
        error.NoSpace => {
            var free_buffer: [32]u8 = undefined;
            events.say(.warning, words.no_space, .{ textwords.size(&free_buffer, free orelse 0), textwords.size(&size_buffer, total) });
            return;
        },
        else => |e| return couldntPut(events, e),
    };
    const done_size = textwords.size(&size_buffer, done.bytes);
    if (done.linked) {
        events.say(.success, words.done ++ words.done_linked, .{ done.files, done_size });
    } else events.say(.success, words.done, .{ done.files, done_size });
}

/// A `live_audio.on` left from before Part 6 can't be cleared any other way on Kaysanrooms
/// (`live-audio off` is refused there), and `settle` has just put the beta's own audio back.
pub fn clearLeftoverOn(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State) !void {
    if (current.live_audio) |*kept| if (kept.on) {
        kept.on = false;
        try state_mod.save(ctx.io, root, current.*);
    };
}

/// `ZZZPSTools voices [yes]`: puts the live game's voices into the beta (Kaysanrooms only). With
/// nothing after it, asks first; `yes` doesn't ask.
pub fn command(ctx: setup.Context, arg: ?[]const u8) !void {
    const events = ctx.events;
    if (arg) |given| if (!std.mem.eql(u8, given, "yes")) {
        events.say(.failure, "`voices` takes yes, or nothing to be asked.", .{});
        return error.Reported;
    };
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    var current = try state_mod.load(ctx.allocator, ctx.io, root);
    const game = current.game orelse {
        events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
        return error.Reported;
    };
    if (!livesetup.importsVoices(current)) {
        events.say(.failure, "Only Kaysanrooms puts in the live game's voices; other servers use live audio (`ZZZPSTools live-audio`).", .{});
        return error.Reported;
    }
    try servers.takeLock(setup.lockContext(ctx, current), root, .setup);
    defer lock.release(ctx.allocator, ctx.io, root, ctx.program.pid);
    if (current.live_audio != null) try livesetup.settle(ctx.allocator, ctx.io, events, ctx.system, current);
    try clearLeftoverOn(ctx, root, &current);
    try offer(ctx, root, &current, game, arg == null);
}

// ---- tests ----

fn failLink(io: std.Io, from: []const u8, to: []const u8) anyerror!void {
    _ = io;
    _ = from;
    _ = to;
    return error.NotSameDevice;
}

const live_sa_rel = "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows";
const live_pers_rel = "ZenlessZoneZero_Data\\Persistent\\Audio\\Windows";

const Bench = struct {
    p: liveaudio.Paths,
    live: []const u8,
    sa: []const u8,
    pers: []const u8,

    fn make(a: std.mem.Allocator, io: std.Io, tmp: *const std.testing.TmpDir) !Bench {
        const root = try liveaudio.tmpPath(a, tmp);
        const live = try std.fs.path.join(a, &.{ root, "live" });
        return .{
            .p = try liveaudio.pretendBeta(a, io, try std.fs.path.join(a, &.{ root, "beta" })),
            .live = live,
            .sa = try std.fs.path.join(a, &.{ live, live_sa_rel }),
            .pers = try std.fs.path.join(a, &.{ live, live_pers_rel }),
        };
    }
};

test "voiceimport: lists live files the beta lacks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\SFX_1.pck", "12345");
    try liveaudio.writeAt(a, io, b.sa, "Full\\Jp\\10100.pck", "1234567");
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    var seen_sfx = false;
    var seen_jp = false;
    for (items) |item| {
        if (std.mem.endsWith(u8, item.to, "Persistent\\Audio\\Windows\\Full\\SFX_1.pck")) {
            seen_sfx = true;
            try std.testing.expectEqual(@as(u64, 5), item.size);
        }
        if (std.mem.endsWith(u8, item.to, "Persistent\\Audio\\Windows\\Full\\Jp\\10100.pck")) {
            seen_jp = true;
            try std.testing.expectEqual(@as(u64, 7), item.size);
        }
    }
    try std.testing.expect(seen_sfx and seen_jp);
}

test "voiceimport: keeps the beta's own" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\Jp\\10100.pck", "1234567");
    try liveaudio.writeAt(a, io, b.sa, "Full\\SFX_1.pck", "12345");
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    try liveaudio.writeAt(a, io, own, "Full\\Jp\\10100.pck", "own");
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    var rec = Recorder.init(a, &.{});
    _ = try put(a, io, rec.events(), .{ .live = b.live }, items, null);
    try std.testing.expectEqualStrings("own", try liveaudio.readAt(a, io, own, "Full\\Jp\\10100.pck"));
}

test "voiceimport: never Hotfix or Patch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\Hotfix.pck", "x");
    try liveaudio.writeAt(a, io, b.sa, "Full\\Patch.pck", "x");
    try liveaudio.writeAt(a, io, b.pers, "Full\\Jp\\Hotfix.pck", "x");
    try std.testing.expectEqual(@as(usize, 0), (try pending(a, io, .{ .live = b.live }, b.p)).len);
}

test "voiceimport: Persistent wins over StreamingAssets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\Jp\\10100.pck", "old");
    try liveaudio.writeAt(a, io, b.pers, "Full\\Jp\\10100.pck", "new");
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expect(std.mem.indexOf(u8, items[0].from, "\\Persistent\\") != null);
    try std.testing.expectEqualStrings("new", try liveaudio.readAt(a, io, "", items[0].from));
}

test "voiceimport: makes the folders" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\Jp\\10100.pck", "voice");
    var rec = Recorder.init(a, &.{});
    const done = try put(a, io, rec.events(), .{ .live = b.live }, try pending(a, io, .{ .live = b.live }, b.p), null);
    try std.testing.expectEqual(@as(usize, 1), done.files);
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    try std.testing.expectEqualStrings("voice", try liveaudio.readAt(a, io, own, "Full\\Jp\\10100.pck"));
}

test "voiceimport: copies when links fail" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\Jp\\10100.pck", "voice");
    {
        var file = try std.Io.Dir.cwd().openFile(io, try std.fs.path.join(a, &.{ b.sa, "Full\\Jp\\10100.pck" }), .{ .mode = .read_write });
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s) } });
    }
    var rec = Recorder.init(a, &.{});
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    const done = try putWith(a, io, rec.events(), items, null, true, failLink);
    try std.testing.expect(!done.linked);
    try std.testing.expectEqual(@as(usize, 1), done.files);
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    try std.testing.expectEqualStrings("voice", try liveaudio.readAt(a, io, own, "Full\\Jp\\10100.pck"));
    const cwd = std.Io.Dir.cwd();
    const from_time = (try cwd.statFile(io, items[0].from, .{})).mtime.nanoseconds;
    try std.testing.expectEqual(from_time, (try cwd.statFile(io, items[0].to, .{})).mtime.nanoseconds);
    for (try liveaudio.filesUnder(a, io, own)) |rel| try std.testing.expect(!std.mem.endsWith(u8, rel, part_suffix));
}

test "voiceimport: no space" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\Jp\\10100.pck", "voice");
    var rec = Recorder.init(a, &.{});
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    try std.testing.expectError(error.NoSpace, putWith(a, io, rec.events(), items, 1, true, failLink));
    try std.testing.expect(!exists(io, items[0].to));
    // Nothing made, folders included.
    try std.testing.expect(!exists(io, try std.fs.path.join(a, &.{ b.p.persistent, "Windows" })));
}

test "voiceimport: stop leaves no part file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\A.pck", "aaaa");
    try liveaudio.writeAt(a, io, b.sa, "Full\\B.pck", "bbbb");
    var rec = Recorder.init(a, &.{});
    rec.stop_after_bytes = 1;
    defer zift.clearStop();
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    try std.testing.expectError(error.Interrupted, putWith(a, io, rec.events(), items, null, true, failLink));
    try std.testing.expect(exists(io, items[0].to));
    try std.testing.expect(!exists(io, items[1].to));
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    for (try liveaudio.filesUnder(a, io, own)) |rel| try std.testing.expect(!std.mem.endsWith(u8, rel, part_suffix));
}

test "voiceimport: the copy comes first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\A.pck", "a");
    try std.testing.expect(sourceFor(a, io, b.p, b.live).? == .live);
    try std.testing.expect(sourceFor(a, io, b.p, null) == null);
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "a");
    try std.testing.expect(sourceFor(a, io, b.p, b.live).? == .copy);
}

test "voiceimport: imported voices aren't patch files" {
    for (std.enums.values(sourcetable.Source)) |source| {
        for (sourcetable.of(source).layouts) |layout| for (layout.game_files) |file| {
            var parts = std.mem.splitAny(u8, file, "\\/");
            while (parts.next()) |part| try std.testing.expect(!std.ascii.eqlIgnoreCase(part, "Persistent"));
        };
    }
}

fn okLink(io: std.Io, from: []const u8, to: []const u8) anyerror!void {
    _ = io;
    _ = from;
    _ = to;
    return error.LinkMustNotBeCalled;
}

test "voiceimport: the live game's files are copied, never linked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\A.pck", "aaaa");
    var rec = Recorder.init(a, &.{});
    const items = try pending(a, io, .{ .live = b.live }, b.p);
    const done = try putWith(a, io, rec.events(), items, null, false, okLink);
    try std.testing.expect(!done.linked);
    try std.testing.expectEqualStrings("aaaa", try liveaudio.readAt(a, io, try std.fs.path.join(a, &.{ b.p.persistent, "Windows" }), "Full\\A.pck"));
}

test "voiceimport: never replaces" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.sa, "Full\\A.pck", "aaaa");
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    try liveaudio.writeAt(a, io, own, "Full\\A.pck", "own");
    var rec = Recorder.init(a, &.{});
    const items = [_]Item{.{ .from = try std.fs.path.join(a, &.{ b.sa, "Full\\A.pck" }), .to = try std.fs.path.join(a, &.{ own, "Full\\A.pck" }), .size = 4 }};
    const done = try putWith(a, io, rec.events(), &items, null, false, failLink);
    try std.testing.expectEqual(@as(usize, 0), done.files);
    try std.testing.expectEqualStrings("own", try liveaudio.readAt(a, io, own, "Full\\A.pck"));
}

test "voiceimport: pending from the kept copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "aa");
    try liveaudio.writeAt(a, io, b.p.live_pers, "Windows\\Full\\Jp\\B.pck", "bbb");
    const kept = try std.fs.path.join(a, &.{ b.p.store, "live" });
    const items = try pending(a, io, .{ .copy = kept }, b.p);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    try std.testing.expect(std.mem.endsWith(u8, items[0].to, "Persistent\\Audio\\Windows\\Full\\A.pck"));
    try std.testing.expect(std.mem.endsWith(u8, items[1].to, "Persistent\\Audio\\Windows\\Full\\Jp\\B.pck"));
    var rec = Recorder.init(a, &.{});
    const done = try put(a, io, rec.events(), .{ .copy = kept }, items, null);
    try std.testing.expect(done.linked);
}

var min_linked = false;

fn watchLink(io: std.Io, from: []const u8, to: []const u8) anyerror!void {
    if (std.ascii.findIgnoreCase(from, "\\Min\\") != null) min_linked = true;
    return realLink(io, from, to);
}

test "voiceimport: Min files are copied, never linked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Min\\Minimum.pck", "minimum");
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "aa");
    const kept = try std.fs.path.join(a, &.{ b.p.store, "live" });
    const items = try pending(a, io, .{ .copy = kept }, b.p);
    try std.testing.expectEqual(@as(usize, 2), items.len);
    min_linked = false;
    var rec = Recorder.init(a, &.{});
    const done = try putWith(a, io, rec.events(), items, null, true, watchLink);
    try std.testing.expect(!min_linked);
    try std.testing.expectEqual(@as(usize, 2), done.files);
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    try std.testing.expectEqualStrings("minimum", try liveaudio.readAt(a, io, own, "Min\\Minimum.pck"));
    try std.testing.expectEqualStrings("aa", try liveaudio.readAt(a, io, own, "Full\\A.pck"));
    // Copied (own file), so not the same file as the kept copy's.
    try std.testing.expect(!liveaudio.sameFile(io, items[1].from, items[1].to));
    try std.testing.expect(liveaudio.sameFile(io, items[0].from, items[0].to));
    // Only Min files: nothing to link, all copied, and the space check counts them.
    var tmp2 = std.testing.tmpDir(.{});
    defer tmp2.cleanup();
    const c = try Bench.make(a, io, &tmp2);
    try liveaudio.writeAt(a, io, c.p.live_sa, "Windows\\Min\\Minimum.pck", "minimum");
    const kept2 = try std.fs.path.join(a, &.{ c.p.store, "live" });
    const only = try pending(a, io, .{ .copy = kept2 }, c.p);
    try std.testing.expectError(error.NoSpace, putWith(a, io, rec.events(), only, 1, true, watchLink));
    try std.testing.expect(!exists(io, only[0].to));
    _ = try putWith(a, io, rec.events(), only, null, true, watchLink);
    try std.testing.expect(!min_linked);
    try std.testing.expect(exists(io, only[0].to));
}
