//! Voices from the live game on Kaysanrooms (Part 6): the game downloads about 25 GB of
//! voices at its login screen, so the live game's matching files are put into the beta's
//! `Persistent\Audio\Windows` first. Only files the beta lacks are added; nothing is ever
//! replaced or deleted, and `Hotfix.pck`/`Patch.pck` (the game rewrites them) are never put in.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const liveaudio = @import("liveaudio.zig");
const livecopy = @import("livecopy.zig");
const heldvoices = @import("heldvoices.zig");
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

/// Where the live voices can come from: live audio's kept copy `<game>\live-audio\live` and the live
/// game's folder. The live game says which files there are; the copy's are taken where it has the
/// same ones, since they can be linked.
pub const Sources = struct {
    copy: ?[]const u8 = null,
    live: ?[]const u8 = null,
    /// The live version the server's voices are of (`wantedVersion`); null when it can't be told.
    wanted: ?[]const u8 = null,
};

/// `link`: a file of the kept copy, which may be hard-linked. The live game's own files never are.
pub const Item = struct { from: []const u8, to: []const u8, size: u64, link: bool = false };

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
    pub const live_older = "The live game on this PC is older than the voices Kaysanrooms uses, so its files wouldn't fit. Nothing was put in: update the live game first, open it once, and put its voices in then.";
    pub const live_newer = "The live game on this PC is newer than the voices Kaysanrooms uses, so its files wouldn't fit. Nothing was put in, and the game downloads them at the login screen.";
    pub const none_given = "No live game to take voices from, so nothing was put in.";
    pub const none_found = "No live game was found on this PC. Run `ZZZPSTools voices` to give its folder.";
    pub const beta_running = "The game is running. Close it first: voices are only put in while it's closed.";
    pub const live_running = "The live game is running. Close it first: its voices are only read while it's closed.";
    pub const no_space = "The game's drive has {s} free, but the live game's voices need {s} and 2 GB to spare. Nothing was put in.";
    pub const elsewhere = "Kaysanrooms gets its voices another way: the live game's voice files are put in by Setup, and the game downloads the rest at the login screen. Live audio isn't used with it.";
};

const Tree = enum { streaming, persistent };

/// The live game's voices in `folder`, and the kept copy's of the same (it mirrors `Audio\`, see
/// `livecopy.pairs`). Each holds `Full\...`.
fn liveTree(allocator: std.mem.Allocator, folder: []const u8, tree: Tree) ![]const u8 {
    return std.fs.path.join(allocator, &.{ folder, "ZenlessZoneZero_Data", folderName(tree), "Audio", "Windows" });
}

fn copyTree(allocator: std.mem.Allocator, folder: []const u8, tree: Tree) ![]const u8 {
    return std.fs.path.join(allocator, &.{ folder, folderName(tree), "Windows" });
}

fn folderName(tree: Tree) []const u8 {
    return if (tree == .streaming) "StreamingAssets" else "Persistent";
}

/// The version (`20542020`) of the live game's files in `tree`: its package's in `StreamingAssets`,
/// and in `Persistent` the one it was last opened with. Null when the game doesn't say.
fn treeVersion(allocator: std.mem.Allocator, io: std.Io, live: []const u8, tree: Tree) ?[]const u8 {
    const name = if (tree == .streaming) "audio_revision" else "base_revision";
    const path = std.fs.path.join(allocator, &.{ live, "ZenlessZoneZero_Data", folderName(tree), name }) catch return null;
    return versionNumber(std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024)) catch return null);
}

/// The number a revision (`20542020_ad7e38a145`) starts with, or null.
fn versionNumber(text: []const u8) ?[]const u8 {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const number = trimmed[0 .. std.mem.indexOfScalar(u8, trimmed, '_') orelse trimmed.len];
    _ = std.fmt.parseInt(u64, number, 10) catch return null;
    return number;
}

fn treeFits(allocator: std.mem.Allocator, io: std.Io, live: []const u8, tree: Tree, wanted: ?[]const u8) bool {
    const want = wanted orelse return true;
    return std.mem.eql(u8, treeVersion(allocator, io, live, tree) orelse return true, want);
}

/// Whether the live game has files of the version the server's voices are of. The game throws out
/// files of another version and downloads its own.
pub const LiveVersion = enum { fits, older, newer };

pub fn liveVersion(allocator: std.mem.Allocator, io: std.Io, live: []const u8, wanted: ?[]const u8) LiveVersion {
    if (treeFits(allocator, io, live, .streaming, wanted) or treeFits(allocator, io, live, .persistent, wanted)) return .fits;
    const has = std.fmt.parseInt(u64, treeVersion(allocator, io, live, .streaming).?, 10) catch return .fits;
    const want = std.fmt.parseInt(u64, wanted.?, 10) catch return .fits;
    return if (has < want) .older else .newer;
}

/// The live version `selection`'s voices are of, from the voice list in its source; null when it
/// can't be read.
fn wantedVersion(ctx: setup.Context, selection: catalog.Entry) ?[]const u8 {
    const a = ctx.allocator;
    const pattern = sourcetable.of(selection.source).voice_list orelse return null;
    const source = ctx.layout.serverSource(a, ctx.io, selection) catch return null;
    const path = sourcetable.fill(a, pattern, .{ .version = selection.client_version, .source = source }) catch return null;
    const text = std.Io.Dir.cwd().readFileAlloc(ctx.io, path, a, .limited(1024 * 1024)) catch return null;
    const List = struct { audio: struct { base_revision: []const u8 } };
    const list = std.json.parseFromSliceLeaky(List, a, text, .{ .ignore_unknown_fields = true }) catch return null;
    return versionNumber(list.audio.base_revision);
}

/// Whether the file is one to put in: a `.pck` file (a copy cut off by a crash leaves its
/// `.zzzps-part`, and a download under way its `.tmp`), but not one the game rewrites.
fn isVoice(rel: []const u8) bool {
    const name = std.fs.path.basename(rel);
    if (!std.ascii.endsWithIgnoreCase(name, ".pck")) return false;
    return !std.ascii.eqlIgnoreCase(name, "Hotfix.pck") and !std.ascii.eqlIgnoreCase(name, "Patch.pck");
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

fn lessItem(_: void, a: Item, b: Item) bool {
    return std.mem.lessThan(u8, a.to, b.to);
}

/// Whether the files at `a` and `b` have the same size and time, as the kept copy's do while the live
/// game's haven't changed.
fn unchanged(io: std.Io, a: []const u8, b: []const u8) bool {
    const cwd = std.Io.Dir.cwd();
    const first = cwd.statFile(io, a, .{}) catch return false;
    const second = cwd.statFile(io, b, .{}) catch return false;
    return first.size == second.size and first.mtime.nanoseconds == second.mtime.nanoseconds;
}

/// The files to put in: the voice files the beta lacks, without Hotfix/Patch, a `Persistent` file
/// winning over the `StreamingAssets` one at the same path. With the live game there, its files of the
/// server's version, each taken from the kept copy when that has the same one; then what only the
/// copy has, unless it's a copy of a live file of another version.
pub fn pending(allocator: std.mem.Allocator, io: std.Io, sources: Sources, p: liveaudio.Paths) ![]Item {
    const cwd = std.Io.Dir.cwd();
    const target = try std.fs.path.join(allocator, &.{ p.persistent, "Windows" });
    var items: std.ArrayList(Item) = .empty;
    var at: std.StringHashMapUnmanaged(usize) = .empty;
    if (sources.live) |live| for (std.enums.values(Tree)) |tree| {
        if (!treeFits(allocator, io, live, tree, sources.wanted)) continue;
        const folder = try liveTree(allocator, live, tree);
        const kept: ?[]const u8 = if (sources.copy) |copy| try copyTree(allocator, copy, tree) else null;
        for (try liveaudio.filesUnder(allocator, io, folder)) |rel| {
            const to = try std.fs.path.join(allocator, &.{ target, rel });
            if (!isVoice(rel) or exists(io, to)) continue;
            const from = try std.fs.path.join(allocator, &.{ folder, rel });
            var item: Item = .{ .from = from, .to = to, .size = (try cwd.statFile(io, from, .{})).size };
            if (kept) |copy| {
                const same = try std.fs.path.join(allocator, &.{ copy, rel });
                if (unchanged(io, same, from)) {
                    item.from = same;
                    item.link = true;
                }
            }
            const key = try std.ascii.allocLowerString(allocator, rel);
            if (at.get(key)) |index| {
                items.items[index] = item;
            } else {
                try at.put(allocator, key, items.items.len);
                try items.append(allocator, item);
            }
        }
    };
    const from_live = items.items.len;
    if (sources.copy) |copy| for (std.enums.values(Tree)) |tree| {
        const folder = try copyTree(allocator, copy, tree);
        for (try liveaudio.filesUnder(allocator, io, folder)) |rel| {
            const to = try std.fs.path.join(allocator, &.{ target, rel });
            if (!isVoice(rel) or exists(io, to)) continue;
            const key = try std.ascii.allocLowerString(allocator, rel);
            const known = at.get(key);
            if (known) |index| if (index < from_live) continue;
            const from = try std.fs.path.join(allocator, &.{ folder, rel });
            // Left out above, so it's of another version, and so is a copy of it.
            if (sources.live) |live| if (unchanged(io, from, try std.fs.path.join(allocator, &.{ try liveTree(allocator, live, tree), rel }))) continue;
            const item: Item = .{ .from = from, .to = to, .size = (try cwd.statFile(io, from, .{})).size, .link = true };
            if (known) |index| {
                items.items[index] = item;
            } else {
                try at.put(allocator, key, items.items.len);
                try items.append(allocator, item);
            }
        }
    };
    std.mem.sort(Item, items.items, {}, lessItem);
    return items.items;
}

fn realLink(io: std.Io, from: []const u8, to: []const u8) anyerror!void {
    _ = io;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    try win.hardLink(arena.allocator(), from, to);
}

/// Puts the items in: the kept copy's (`Item.link`) hard-linked when they can be, the live game's
/// copied (its own files are never linked). `error.NoSpace` before anything is put in when `free` is
/// known and the bytes to copy plus 2 GiB don't fit.
pub fn put(allocator: std.mem.Allocator, io: std.Io, events: Events, items: []const Item, free: ?u64) !Done {
    return putWith(allocator, io, events, items, free, true, realLink);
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

/// `Windows\Min\` files are copied, never linked: the game writes them in place (`liveaudio.inPlace`).
fn linkable(item: Item) bool {
    return item.link and !isInPlace(item.to);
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
    var copy_bytes: u64 = 0;
    var trial: ?usize = null;
    for (items, 0..) |item, i| {
        if (may_link and linkable(item)) {
            if (trial == null) trial = i;
        } else copy_bytes += item.size;
    }
    if (zift.stopRequested()) return error.Interrupted;
    if (free) |space| if (copy_bytes > 0 and copy_bytes +| spare > space) return error.NoSpace;
    var copying = trial == null;
    var first_linked = false;
    if (trial) |t| {
        const dir = std.fs.path.dirname(items[t].to).?;
        const made = firstMissing(io, dir);
        try cwd.createDirPath(io, dir);
        if (link(io, items[t].from, items[t].to)) |_| {
            first_linked = true;
        } else |_| {
            copying = true;
            if (free) |space| if (total +| spare > space) {
                if (made) |folder| cwd.deleteTree(io, folder) catch {};
                return error.NoSpace;
            };
        }
    }
    for (items, 0..) |item, i| {
        if (first_linked and i == trial.?) {
            done.files += 1;
            done.bytes += item.size;
            events.progress("Putting in voices", done.bytes, total);
            continue;
        }
        if (zift.stopRequested()) return error.Interrupted;
        try cwd.createDirPath(io, std.fs.path.dirname(item.to).?);
        if (copying or !linkable(item)) {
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

/// Copies `item.from` to `item.to`, where there's no file, with its time. A stop leaves no part of it.
pub fn copyOne(allocator: std.mem.Allocator, io: std.Io, item: Item) !void {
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
    // Unlike a rename, this refuses when the game has made the file meanwhile.
    try win.moveFile(allocator, part, item.to);
}

/// The kept copy when it has files, and `live_folder` when it's a live game; null with neither.
pub fn sourcesFor(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths, live_folder: ?[]const u8) ?Sources {
    var sources: Sources = .{};
    for ([_][]const u8{ p.live_sa, p.live_pers }) |tree| {
        const files = liveaudio.filesUnder(allocator, io, tree) catch continue;
        if (files.len != 0) sources.copy = std.fs.path.join(allocator, &.{ p.store, "live" }) catch return null;
    }
    if (live_folder) |folder| if (livecopy.isLive(io, folder)) {
        sources.live = folder;
    };
    return if (sources.copy == null and sources.live == null) null else sources;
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

/// Who offers, which decides what's asked.
pub const How = enum {
    /// Setup and `rollback`: with no live game found nothing is asked, since most players have none.
    setup,
    /// `voices` and Settings' button, which the player came to for this: with none found, its folder
    /// is asked for.
    asked,
    /// `voices yes`: nothing is asked; the live game used before or the first one found is used.
    yes,
};

/// Says what Kaysanrooms does about voices and, with a live game to take them from, offers to
/// put them in before the first login (Part 6). Refusals (a game running) and too little room are
/// warnings: nothing is changed and the caller carries on. A file error while putting in is a warning
/// too (the files already put in stay). Only Stop (`error.Interrupted`), running out of memory and
/// `voices yes` with no live game fail.
pub fn offer(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State, game: state_mod.Game, how: How) !void {
    _ = root;
    const a = ctx.allocator;
    const io = ctx.io;
    const events = ctx.events;
    events.say(.info, words.voices_note, .{});
    const p = try liveaudio.paths(a, game.folder, game.exe_name);
    // Voices held since the last time here are the server's own, and cost nothing to put back.
    try restoreHeld(ctx, p, game);

    var from = sourcesFor(a, io, p, knownFolder(current.*)) orelse found: {
        const found = try livecopy.find(a, io, ctx.system);
        const folder: ?[]const u8 = switch (how) {
            .setup => if (found.len != 0) try livesetup.pickLive(ctx, current.*) else return,
            .asked => try livesetup.pickLive(ctx, current.*),
            .yes => if (found.len != 0) found[0] else {
                events.say(.failure, words.none_found, .{});
                return error.Reported;
            },
        };
        break :found sourcesFor(a, io, p, folder) orelse {
            events.say(.info, words.none_given, .{});
            return;
        };
    };

    if (current.active) |active| from.wanted = wantedVersion(ctx, active.selection);
    const items = pending(a, io, from, p) catch |err| return couldntPut(events, err);
    if (items.len == 0) {
        const version: LiveVersion = if (from.live) |live| liveVersion(a, io, live, from.wanted) else .fits;
        events.say(.info, "{s}", .{switch (version) {
            .fits => words.nothing,
            .older => words.live_older,
            .newer => words.live_newer,
        }});
        return;
    }
    var total: u64 = 0;
    for (items) |item| total += item.size;
    var size_buffer: [32]u8 = undefined;
    events.say(.info, words.offer_line, .{textwords.size(&size_buffer, total)});
    if (how != .yes and !try events.prompter.yesNo(words.question, true)) return;

    if (win.anyNamed(try ctx.system.processes(a), game.exe_name)) {
        events.say(.warning, words.beta_running, .{});
        return;
    }
    const reads_live = for (items) |item| {
        if (!item.link) break true;
    } else false;
    if (reads_live and try livecopy.liveRunning(ctx.system, a)) {
        events.say(.warning, words.live_running, .{});
        return;
    }
    const free = ctx.free_space(io, game.folder) catch null;
    const done = put(a, io, events, items, free) catch |err| switch (err) {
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

fn restoreHeld(ctx: setup.Context, p: liveaudio.Paths, game: state_mod.Game) !void {
    if (!heldvoices.waiting(ctx.allocator, ctx.io, p)) return;
    if (win.anyNamed(try ctx.system.processes(ctx.allocator), game.exe_name)) return;
    try heldvoices.restore(ctx.allocator, ctx.io, ctx.events, p);
}

/// The live game used before, if any.
fn knownFolder(current: state_mod.State) ?[]const u8 {
    const live = current.live_audio orelse return null;
    return if (live.live_folder.len != 0) live.live_folder else null;
}

/// After `rollback` to a build that imports voices: live audio on the other server takes out the
/// voices linked from its kept copy when it puts the beta's audio back, and the next login would
/// download them. Offers them again when the copy has some the beta lacks; otherwise says nothing.
pub fn offerAgain(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State, game: state_mod.Game) !void {
    if (!livesetup.importsVoices(current.*)) return;
    const p = try liveaudio.paths(ctx.allocator, game.folder, game.exe_name);
    try restoreHeld(ctx, p, game);
    const source = sourcesFor(ctx.allocator, ctx.io, p, null) orelse return;
    const items = pending(ctx.allocator, ctx.io, source, p) catch |err| return couldntPut(ctx.events, err);
    if (items.len != 0) try offer(ctx, root, current, game, .setup);
}

/// A `live_audio.on` left from before Part 6 can't be cleared any other way on Kaysanrooms
/// (`live-audio off` is refused there), and `settle` has just put the beta's own audio back.
pub fn clearLeftoverOn(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State) !void {
    if (current.live_audio) |*kept| if (kept.on) {
        kept.on = false;
        try state_mod.save(ctx.io, root, current.*);
    };
}

/// `ZZZPSTools voices [yes|delete]`: puts the live game's voices into the beta (Kaysanrooms only). With
/// nothing after it, asks first; `yes` doesn't ask. `delete` lets go of held voices, on any server.
pub fn command(ctx: setup.Context, arg: ?[]const u8) !void {
    const events = ctx.events;
    if (arg) |given| if (std.mem.eql(u8, given, "delete")) return heldvoices.deleteCommand(ctx);
    if (arg) |given| if (!std.mem.eql(u8, given, "yes")) {
        events.say(.failure, "`voices` takes yes or delete, or nothing to be asked.", .{});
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
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .setup);
    defer lock.release(ctx.allocator, ctx.io, root, ctx.program.pid);
    if (current.live_audio != null) try livesetup.settle(ctx.allocator, ctx.io, events, ctx.system, current);
    try clearLeftoverOn(ctx, root, &current);
    try offer(ctx, root, &current, game, if (arg == null) .asked else .yes);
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
    _ = try put(a, io, rec.events(), items, null);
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
    const done = try put(a, io, rec.events(), try pending(a, io, .{ .live = b.live }, b.p), null);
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
    try std.testing.expect(sourcesFor(a, io, b.p, b.live).?.copy == null);
    try std.testing.expect(sourcesFor(a, io, b.p, null) == null);
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "a");
    try std.testing.expect(sourcesFor(a, io, b.p, b.live).?.copy != null);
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
    const done = try put(a, io, rec.events(), items, null);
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

test "voiceimport: a half-copied file is never put in" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    // What a live audio copy that was cut off by a crash leaves, and a download under way.
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "aa");
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\B.pck.zzzps-part", "b");
    try liveaudio.writeAt(a, io, b.p.live_pers, "Windows\\Full\\Jp\\C.pck.tmp", "c");
    const items = try pending(a, io, .{ .copy = try std.fs.path.join(a, &.{ b.p.store, "live" }) }, b.p);
    try std.testing.expectEqual(@as(usize, 1), items.len);
    try std.testing.expect(std.mem.endsWith(u8, items[0].to, "\\Full\\A.pck"));
}

test "voiceimport: live audio's put-back takes out a link the game made read-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    try liveaudio.writeAt(a, io, b.p.live_pers, "Windows\\Full\\Jp\\A.pck", "aa");
    const kept = try std.fs.path.join(a, &.{ b.p.store, "live" });
    var rec = Recorder.init(a, &.{});
    const items = try pending(a, io, .{ .copy = kept }, b.p);
    _ = try put(a, io, rec.events(), items, null);
    try win.setReadOnly(a, items[0].to, true);
    // Another server, with live audio on.
    try liveaudio.makeStore(a, io, b.p);
    _ = try liveaudio.swapIn(a, io, b.p);
    const back = try liveaudio.putBack(a, io, b.p);
    try std.testing.expectEqual(@as(usize, 0), back.failed.len);
    try std.testing.expect(!try liveaudio.sessionOpen(a, io, b.p));
    // Back on Kaysanrooms it goes in again.
    const again = try pending(a, io, .{ .copy = kept }, b.p);
    try std.testing.expectEqual(@as(usize, 1), again.len);
    try std.testing.expect((try put(a, io, rec.events(), again, null)).linked);
}

/// Gives the file at `path` the time of the one at `like`, as a copy has it.
fn sameTime(io: std.Io, path: []const u8, like: []const u8) !void {
    const cwd = std.Io.Dir.cwd();
    const mtime = (try cwd.statFile(io, like, .{})).mtime;
    var file = try cwd.openFile(io, path, .{ .mode = .read_write });
    defer file.close(io);
    try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = mtime } });
}

test "voiceimport: what the kept copy lacks or has older comes from the live game" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    const kept = try std.fs.path.join(a, &.{ b.p.store, "live" });
    // The live game has four files. The copy, stopped part-way and made before an update, has one as
    // it is now, one older, and one of a language the live game doesn't have any more.
    try liveaudio.writeAt(a, io, b.sa, "Full\\A.pck", "same");
    try liveaudio.writeAt(a, io, b.sa, "Full\\B.pck", "newer");
    try liveaudio.writeAt(a, io, b.pers, "Full\\Jp\\C.pck", "missing in the copy");
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "same");
    try sameTime(io, try std.fs.path.join(a, &.{ b.p.live_sa, "Windows\\Full\\A.pck" }), try std.fs.path.join(a, &.{ b.sa, "Full\\A.pck" }));
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\B.pck", "old");
    try liveaudio.writeAt(a, io, b.p.live_pers, "Windows\\Full\\En\\D.pck", "only in the copy");
    const items = try pending(a, io, .{ .copy = kept, .live = b.live }, b.p);
    try std.testing.expectEqual(@as(usize, 4), items.len);
    var rec = Recorder.init(a, &.{});
    const done = try put(a, io, rec.events(), items, null);
    try std.testing.expectEqual(@as(usize, 4), done.files);
    // Some were copied, so it isn't said that they take no space.
    try std.testing.expect(!done.linked);
    const own = try std.fs.path.join(a, &.{ b.p.persistent, "Windows" });
    try std.testing.expectEqualStrings("newer", try liveaudio.readAt(a, io, own, "Full\\B.pck"));
    try std.testing.expectEqualStrings("missing in the copy", try liveaudio.readAt(a, io, own, "Full\\Jp\\C.pck"));
    try std.testing.expectEqualStrings("only in the copy", try liveaudio.readAt(a, io, own, "Full\\En\\D.pck"));
    // The copy's file is linked, the live game's never is.
    try std.testing.expect(liveaudio.sameFile(io, try std.fs.path.join(a, &.{ own, "Full\\A.pck" }), try std.fs.path.join(a, &.{ b.p.live_sa, "Windows\\Full\\A.pck" })));
    try std.testing.expect(!liveaudio.sameFile(io, try std.fs.path.join(a, &.{ own, "Full\\B.pck" }), try std.fs.path.join(a, &.{ b.sa, "Full\\B.pck" })));
}

test "voiceimport: only the live game's files of the version the server uses are taken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, io, &tmp);
    const data = try std.fs.path.join(a, &.{ b.live, "ZenlessZoneZero_Data" });
    try liveaudio.writeAt(a, io, b.sa, "Full\\A.pck", "sfx");
    try liveaudio.writeAt(a, io, b.pers, "Full\\Jp\\C.pck", "voice");
    // Without its version files nothing is known, so everything counts.
    try std.testing.expectEqual(LiveVersion.fits, liveVersion(a, io, b.live, "20542020"));
    try std.testing.expectEqual(@as(usize, 2), (try pending(a, io, .{ .live = b.live, .wanted = "20542020" }, b.p)).len);
    // The same version in both folders.
    try liveaudio.writeAt(a, io, data, "StreamingAssets\\audio_revision", "20542020");
    try liveaudio.writeAt(a, io, data, "Persistent\\base_revision", "20542020_ad7e38a145");
    try std.testing.expectEqual(LiveVersion.fits, liveVersion(a, io, b.live, "20542020"));
    try std.testing.expectEqual(@as(usize, 2), (try pending(a, io, .{ .live = b.live, .wanted = "20542020" }, b.p)).len);
    // Updated by its launcher and not opened since: the downloaded voices are still the older ones.
    try liveaudio.writeAt(a, io, data, "StreamingAssets\\audio_revision", "21900000");
    try std.testing.expectEqual(LiveVersion.fits, liveVersion(a, io, b.live, "20542020"));
    const older = try pending(a, io, .{ .live = b.live, .wanted = "20542020" }, b.p);
    try std.testing.expectEqual(@as(usize, 1), older.len);
    try std.testing.expect(std.mem.endsWith(u8, older[0].to, "\\Jp\\C.pck"));
    // All of it newer, then all of it older, than the server's voices.
    try liveaudio.writeAt(a, io, data, "Persistent\\base_revision", "21900000_0123456789");
    try std.testing.expectEqual(LiveVersion.newer, liveVersion(a, io, b.live, "20542020"));
    try std.testing.expectEqual(@as(usize, 0), (try pending(a, io, .{ .live = b.live, .wanted = "20542020" }, b.p)).len);
    try std.testing.expectEqual(LiveVersion.older, liveVersion(a, io, b.live, "22000000"));
    // A copy made from that newer game is no better; one made before it was updated is.
    const kept = try std.fs.path.join(a, &.{ b.p.store, "live" });
    try liveaudio.writeAt(a, io, b.p.live_sa, "Windows\\Full\\A.pck", "sfx");
    try sameTime(io, try std.fs.path.join(a, &.{ b.p.live_sa, "Windows\\Full\\A.pck" }), try std.fs.path.join(a, &.{ b.sa, "Full\\A.pck" }));
    try liveaudio.writeAt(a, io, b.p.live_pers, "Windows\\Full\\Jp\\C.pck", "voice before the update");
    const kept_only = try pending(a, io, .{ .copy = kept, .live = b.live, .wanted = "20542020" }, b.p);
    try std.testing.expectEqual(@as(usize, 1), kept_only.len);
    try std.testing.expect(kept_only[0].link and std.mem.endsWith(u8, kept_only[0].to, "\\Jp\\C.pck"));
}
