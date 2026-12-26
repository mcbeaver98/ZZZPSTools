//! Live audio's questions (live-audio spec 3.1, 3.2, 3.7): setup's question and finding the
//! live game, turning it on (taking over the LiveAudio script's folder, or moving the copy to
//! a new game folder), and `settle`, which every command that changes the game calls first.

const std = @import("std");
const layout_mod = @import("layout.zig");
const lock = @import("lock.zig");
const servers = @import("servers.zig");
const win = @import("win.zig");
const System = @import("system.zig").System;
const liveaudio = @import("liveaudio.zig");
const livecopy = @import("livecopy.zig");
const setup = @import("setup.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const voiceimport = @import("voiceimport.zig");
const words = @import("words.zig");
const Events = @import("events.zig").Events;

/// Only the CN Beta gets live audio.
pub const beta_exe = "ZenlessZoneZeroBeta.exe";

pub fn isBeta(exe_name: []const u8) bool {
    return std.ascii.eqlIgnoreCase(exe_name, beta_exe);
}

/// What the player chose: the live game to copy from.
pub const Wanted = struct { live_folder: []const u8 };

/// Asks about live audio for the beta `game` (live-audio spec 3.1): with `first_question`, the
/// line and "Use the live game's voices and sounds?" (preselected: whether it's on); then
/// the live game, found or typed, and its audio's size. Null: no live audio. Other clients
/// are never asked, nor is a server that imports the live game's voices instead (`source`).
pub fn ask(ctx: setup.Context, current: state_mod.State, game: state_mod.Game, source: sourcetable.Source, first_question: bool) !?Wanted {
    if (!isBeta(game.exe_name)) return null;
    if (sourcetable.of(source).voices == .import) return null;
    const events = ctx.events;
    if (first_question) {
        events.say(.info, "Live audio: the beta can play with the voices and sound effects of the live game installed on this PC. Its audio (about 14 GB) is copied once into the game folder. The newest agents of the beta's own version stay silent with it.", .{});
        const on = if (current.live_audio) |live| live.on else false;
        if (!try events.prompter.yesNo("Use the live game's voices and sounds?", on)) return null;
    }

    const chosen = try pickLive(ctx, current) orelse {
        events.say(.info, "Live audio stays off.", .{});
        return null;
    };

    var size_buffer: [32]u8 = undefined;
    const size = words.size(&size_buffer, try livecopy.audioSize(ctx.allocator, ctx.io, chosen));
    if (try ctx.free_space(ctx.io, game.folder)) |free| {
        var free_buffer: [32]u8 = undefined;
        events.say(.info, "The live game's audio is {s}; the game's drive has {s} free.", .{ size, words.size(&free_buffer, free) });
    } else events.say(.info, "The live game's audio is {s}.", .{size});
    return .{ .live_folder = chosen };
}

/// The live game to use: the one used before (`current.live_audio`) first, then the ones found
/// on this PC; one found is asked about, several are chosen from, and none (or "Another
/// folder...") asks for the folder. Null when the player gives no folder.
pub fn pickLive(ctx: setup.Context, current: state_mod.State) !?[]const u8 {
    const events = ctx.events;
    var candidates: std.ArrayList([]const u8) = .empty;
    // The live game used before comes first.
    if (current.live_audio) |live| if (live.live_folder.len != 0 and livecopy.isLive(ctx.io, live.live_folder)) try candidates.append(ctx.allocator, live.live_folder);
    for (try livecopy.find(ctx.allocator, ctx.io, ctx.system)) |folder| {
        const seen = for (candidates.items) |known| {
            if (std.ascii.eqlIgnoreCase(known, folder)) break true;
        } else false;
        if (!seen) try candidates.append(ctx.allocator, folder);
    }
    var chosen: ?[]const u8 = null;
    if (candidates.items.len == 1) {
        const label = try std.fmt.allocPrint(ctx.allocator, "Use the live game in {s}?", .{candidates.items[0]});
        if (try events.prompter.yesNo(label, true)) chosen = candidates.items[0];
    } else if (candidates.items.len > 1) {
        const choices = try std.mem.concat(ctx.allocator, []const u8, &.{ candidates.items, &.{"Another folder..."} });
        const index = try events.prompter.choose("Which live game?", choices, 0);
        if (index < candidates.items.len) chosen = candidates.items[index];
    }
    while (chosen == null) {
        // The default is what makes Enter work: without one, the question is asked again.
        const typed = std.mem.trim(u8, try events.prompter.path("Live game folder (the one with ZenlessZoneZero.exe), or Enter to skip", "skip", setup.folder_hint), " \t\"");
        if (typed.len == 0 or std.ascii.eqlIgnoreCase(typed, "skip")) return null;
        const folder = try livecopy.cleanFolder(ctx.allocator, try layout_mod.cleanPath(ctx.allocator, ctx.io, typed));
        if (!livecopy.isLive(ctx.io, folder)) {
            events.say(.warning, "{s} has no ZenlessZoneZero_Data\\StreamingAssets\\Audio, so it isn't the live game.", .{folder});
            continue;
        }
        chosen = folder;
    }
    return chosen;
}

/// Room kept free on the game's drive besides the copy.
const spare: u64 = 2 * 1024 * 1024 * 1024;

/// Turns live audio on for `game` with the live game `wanted` (live-audio spec 3.1, 3.2), after
/// setup's builds: takes over the LiveAudio script's copy in the game folder, or moves the
/// copy along from the game folder used before, then copies what's missing and remembers it
/// in `state.zon`. A reason it can't is said and leaves live audio off; only Ctrl+C fails.
pub fn turnOn(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State, game: state_mod.Game, wanted: Wanted) !void {
    const a = ctx.allocator;
    const io = ctx.io;
    const events = ctx.events;
    const p = try liveaudio.paths(a, game.folder, game.exe_name);
    const off: state_mod.LiveAudio = .{ .on = false, .live_folder = wanted.live_folder, .game_folder = game.folder };

    const before: ?state_mod.LiveAudio = current.live_audio;
    const ours = if (before) |live| std.ascii.eqlIgnoreCase(live.game_folder, game.folder) else false;
    var left_behind: ?[]const u8 = null;
    var deletable = false;
    if (before) |live| if (!ours and live.game_folder.len != 0 and !exists(io, p.live_sa)) {
        left_behind = try bringCopy(a, io, live.game_folder, game, p, ctx.system);
        if (left_behind) |folder| {
            // Until that game has all its own audio back, some of it may be only in there.
            const old = try liveaudio.paths(a, folder, game.exe_name);
            deletable = try ownAudioBack(a, io, old);
            if (deletable) liveaudio.dropStore(io, old) catch {};
        }
    };
    if (!ours and left_behind == null and exists(io, p.live_sa)) {
        // The LiveAudio script's copy (or one moved here just now, which is ours already).
        if (before == null or !std.ascii.eqlIgnoreCase(before.?.game_folder, game.folder)) if (try liveaudio.sessionOpen(a, io, p)) {
            if (win.anyNamed(try ctx.system.processes(a), game.exe_name)) {
                events.say(.warning, "The game is still running with the LiveAudio script's live audio in. Close it first.", .{});
                return keepOff(ctx, root, current, off);
            }
            const back = try liveaudio.putBack(a, io, p);
            if (back.failed.len != 0) {
                events.say(.warning, "The LiveAudio script left its live audio in the game folder and it can't be put back. Run the script's RESTORE beta audio.cmd once, then run setup again.", .{});
                return keepOff(ctx, root, current, off);
            }
        };
    }
    if (before == null and exists(io, p.live_sa)) {
        events.say(.info, "The LiveAudio script's copy of the live audio is in the game folder; ZZZPSTools uses it as it is.", .{});
        events.say(.info, "From now on, start the game with `ZZZPSTools run` only; don't use the script's START, SETUP or RESTORE any more.", .{});
    }
    if (std.fs.path.dirname(game.folder)) |parent| {
        const above = try std.fs.path.join(a, &.{ parent, "live-audio" });
        if (exists(io, try std.fs.path.join(a, &.{ above, "live" }))) events.say(.info, "The LiveAudio script's copy in {s} isn't used. It can be deleted once you don't use the script any more.", .{above});
    }

    if (try livecopy.liveRunning(ctx.system, a)) {
        events.say(.warning, "The live game is running. Close it first: its audio is only copied while it's closed.", .{});
        return keepOff(ctx, root, current, off);
    }
    if (!livecopy.canHardLink(a, io, p.store)) {
        events.say(.warning, "The game's drive can't hold hard links, which live audio needs (NTFS drives can).", .{});
        return keepOff(ctx, root, current, off);
    }
    const missing = try livecopy.copyNeeded(a, io, wanted.live_folder, p);
    if (missing != 0) if (try ctx.free_space(io, game.folder)) |free| if (free < missing + spare) {
        var size_buffer: [32]u8 = undefined;
        events.say(.warning, "Live audio needs {s} free on the game's drive.", .{words.size(&size_buffer, missing + spare)});
        return keepOff(ctx, root, current, off);
    };
    // What state.zon knows is about the copy in the game folder used before. Cut short, this one mustn't
    // pass for a whole one by that. With nothing missing, as after a move, nothing can be cut short.
    if (before != null and !ours and missing != 0) {
        current.live_audio = off;
        try state_mod.save(io, root, current.*);
    }
    livecopy.mirror(a, io, events, wanted.live_folder, p) catch |err| switch (err) {
        error.Interrupted, error.OutOfMemory => |e| return e,
        else => {
            events.say(.warning, "The live game's audio couldn't be copied.", .{});
            words.report(events, err);
            return keepOff(ctx, root, current, off);
        },
    };
    if (left_behind) |old| if (deletable) {
        var size_buffer: [32]u8 = undefined;
        events.say(.info, "The old live audio copy ({s}) is left in {s}\\live-audio. It can be deleted.", .{ words.size(&size_buffer, try livecopy.audioSize(a, io, wanted.live_folder)), old });
    };
    current.live_audio = .{
        .on = true,
        .live_folder = wanted.live_folder,
        .game_folder = game.folder,
        .live_print = try livecopy.livePrint(a, io, wanted.live_folder),
    };
    try state_mod.save(io, root, current.*);
    events.say(.success, "Live audio is on. It goes in each time you `run`.", .{});
}

fn keepOff(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State, off: state_mod.LiveAudio) !void {
    ctx.events.say(.info, "Live audio stays off. Turn it on later with `ZZZPSTools live-audio on`.", .{});
    current.live_audio = off;
    try state_mod.save(ctx.io, root, current.*);
}

/// How long `turnOn` waits for a program that holds the copy, such as antivirus looking at it:
/// what isn't moved is copied again.
const patience_ms = 4000;

/// Moves the copy in `old_folder\live-audio` into `game`'s folder, which has none (`p`): one
/// rename, so all of it or nothing. A session there is put back first, and its store is dropped.
/// Returns null when it was moved or there's none, and `old_folder` when it stays there: on
/// another drive, something else is in this folder's `live-audio`, or a program holds it. Then
/// nothing was changed, except that a session may have been put back. The old folder's game
/// mustn't be running. With `patient`, a copy that a program holds is waited for a little.
pub fn bringCopy(allocator: std.mem.Allocator, io: std.Io, old_folder: []const u8, game: state_mod.Game, p: liveaudio.Paths, patient: ?System) !?[]const u8 {
    const old = try liveaudio.paths(allocator, old_folder, game.exe_name);
    if (!exists(io, old.live_sa)) return null;
    if (!sameDrive(old_folder, game.folder)) return old_folder;
    if ((try countFiles(allocator, io, old.live_sa) orelse return old_folder) == 0) return null;
    // Deleting the copy leaves empty folders, which are in the way of the rename.
    if ((try countFiles(allocator, io, p.store) orelse return old_folder) != 0) return old_folder;
    // While the copy is still beside it: that's how live's files in the game are known.
    if (!try ownAudioBack(allocator, io, old)) return old_folder;
    std.Io.Dir.cwd().deleteTree(io, p.store) catch return old_folder;
    var waited: u32 = 0;
    while (true) {
        break win.moveFile(allocator, old.store, p.store) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            error.AccessDenied, error.FileBusy => {
                const system = patient orelse return old_folder;
                if (waited == patience_ms) return old_folder;
                system.sleep(100);
                waited += 100;
                continue;
            },
            else => return old_folder,
        };
    }
    // The old folder's store, which came along; what can't be removed goes when `run` makes this one's.
    liveaudio.dropStore(io, p) catch {};
    return null;
}

/// How many files are under `folder`; null when it can't be looked into.
fn countFiles(allocator: std.mem.Allocator, io: std.Io, folder: []const u8) error{OutOfMemory}!?usize {
    const files = liveaudio.filesUnder(allocator, io, folder) catch |err| return if (err == error.OutOfMemory) error.OutOfMemory else null;
    return files.len;
}

/// Puts back what a session left in the game of `old`. False when not all of it could be.
fn ownAudioBack(allocator: std.mem.Allocator, io: std.Io, old: liveaudio.Paths) !bool {
    return !try liveaudio.sessionOpen(allocator, io, old) or (try liveaudio.putBack(allocator, io, old)).failed.len == 0;
}

fn sameDrive(a: []const u8, b: []const u8) bool {
    return std.ascii.eqlIgnoreCase(std.fs.path.diskDesignatorWindows(a), std.fs.path.diskDesignatorWindows(b));
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// Whether the active server gets its voices by importing the live game's files (Kaysanrooms)
/// and the game is the beta: live audio's swap isn't used then.
pub fn importsVoices(current: state_mod.State) bool {
    const active = current.active orelse return false;
    const game = current.game orelse return false;
    return isBeta(game.exe_name) and sourcetable.of(active.selection.source).voices == .import;
}

/// Whether live audio is on and used. A server that imports voices never uses it, whatever a
/// rollback from another server left in `state.zon`.
pub fn isOn(current: state_mod.State) bool {
    const live = current.live_audio orelse return false;
    return live.on and !importsVoices(current);
}

/// `ZZZPSTools live-audio [on|off]` (live-audio spec 3.7): with nothing after it, says whether
/// live audio is on and asks; `on` finds the live game and copies its audio; `off` puts the
/// beta's audio back and offers to delete the copy.
pub fn command(ctx: setup.Context, arg: ?[]const u8) !void {
    const io = ctx.io;
    const events = ctx.events;
    const What = enum { ask, on, off };
    const what: What = if (arg) |given| std.meta.stringToEnum(What, given) orelse .ask else .ask;
    if (arg != null and what == .ask) {
        events.say(.failure, "`live-audio` takes on or off, or nothing to be asked.", .{});
        return error.Reported;
    }
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const game = current.game orelse {
        events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
        return error.Reported;
    };
    if (!isBeta(game.exe_name)) {
        events.say(.failure, "Live audio is only for the CN Beta.", .{});
        return error.Reported;
    }
    if (importsVoices(current)) {
        events.say(.failure, voiceimport.words.elsewhere, .{});
        return error.Reported;
    }
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .setup);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    // A session the LiveAudio script left in the game folder is taken over by turning live
    // audio on; one in the folder above only the script can put back.
    if (current.live_audio != null or what == .off) {
        try settle(ctx.allocator, io, events, ctx.system, current);
    } else if (try liveaudio.scriptSessionAbove(ctx.allocator, io, try liveaudio.paths(ctx.allocator, game.folder, game.exe_name))) return refuseScriptAbove(events);

    const was_on = if (current.live_audio) |live| live.on else false;
    // With no active install, live audio stays allowed.
    const source: sourcetable.Source = if (current.active) |active| active.selection.source else .battlestats;
    switch (what) {
        .on => if (try ask(ctx, current, game, source, false)) |wanted| try turnOn(ctx, root, &current, game, wanted),
        .off => try turnOff(ctx, root, &current, game),
        .ask => {
            if (current.live_audio) |live| {
                if (live.on) events.say(.info, "Live audio: on (live game {s})", .{live.live_folder}) else events.say(.info, "Live audio: off", .{});
            } else events.say(.info, "Live audio: off", .{});
            if (try ask(ctx, current, game, source, true)) |wanted| {
                try turnOn(ctx, root, &current, game, wanted);
            } else if (was_on) try turnOff(ctx, root, &current, game);
        },
    }
}

/// Turns live audio off (the beta's audio is already back: `settle`), and offers to delete the copy.
fn turnOff(ctx: setup.Context, root: std.Io.Dir, current: *state_mod.State, game: state_mod.Game) !void {
    const a = ctx.allocator;
    const io = ctx.io;
    if (current.live_audio) |*live| {
        live.on = false;
        try state_mod.save(io, root, current.*);
    }
    ctx.events.say(.info, "Live audio is off.", .{});
    const size = try copySize(a, io, game);
    if (size == 0) return;
    const label = try std.fmt.allocPrint(a, "Delete the live audio copy ({s}) too?", .{try copyLabel(a, io, game, size)});
    if (!try ctx.events.prompter.yesNo(label, false)) return;
    try removeCopy(a, io, game);
}

/// The copy of the live game's audio in `game`'s folder.
fn copyFolder(allocator: std.mem.Allocator, game: state_mod.Game) ![]const u8 {
    const p = try liveaudio.paths(allocator, game.folder, game.exe_name);
    return std.fs.path.join(allocator, &.{ p.store, "live" });
}

/// The size of the live audio copy in `game`'s folder; 0 when there's none.
pub fn copySize(allocator: std.mem.Allocator, io: std.Io, game: state_mod.Game) !u64 {
    const copy = try copyFolder(allocator, game);
    var size: u64 = 0;
    for (try liveaudio.filesUnder(allocator, io, copy)) |rel| size += (try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ copy, rel }), .{})).size;
    return size;
}

/// How much of the copy is also in the beta's own voice folder as the same file (the hard links
/// a voices import makes, at `Persistent\Audio\Windows\<path under the copy's StreamingAssets or
/// Persistent>`). Deleting the copy frees none of that.
pub fn sharedSize(allocator: std.mem.Allocator, io: std.Io, game: state_mod.Game) !u64 {
    const copy = try copyFolder(allocator, game);
    const p = try liveaudio.paths(allocator, game.folder, game.exe_name);
    var shared: u64 = 0;
    for (try liveaudio.filesUnder(allocator, io, copy)) |rel| {
        const cut = std.mem.indexOfScalar(u8, rel, '\\') orelse continue;
        const tree = rel[0..cut];
        if (!std.ascii.eqlIgnoreCase(tree, "StreamingAssets") and !std.ascii.eqlIgnoreCase(tree, "Persistent")) continue;
        const from = try std.fs.path.join(allocator, &.{ copy, rel });
        const to = try std.fs.path.join(allocator, &.{ p.persistent, rel[cut + 1 ..] });
        if (liveaudio.sameFile(io, from, to)) shared += (try std.Io.Dir.cwd().statFile(io, from, .{})).size;
    }
    return shared;
}

/// "6.8 KB" or, when some of it is linked into the beta, "6.8 KB, frees 3.9 KB".
fn copyLabel(allocator: std.mem.Allocator, io: std.Io, game: state_mod.Game, total: u64) ![]const u8 {
    var total_buffer: [32]u8 = undefined;
    const shared = try sharedSize(allocator, io, game);
    if (shared == 0) return allocator.dupe(u8, words.size(&total_buffer, total));
    var freed_buffer: [32]u8 = undefined;
    if (total -| shared == 0) return std.fmt.allocPrint(allocator, "{s}, frees nothing", .{words.size(&total_buffer, total)});
    return std.fmt.allocPrint(allocator, "{s}, frees {s}", .{ words.size(&total_buffer, total), words.size(&freed_buffer, total -| shared) });
}

/// Deletes the live audio copy in `game`'s folder, and the beta's store with it (the next `run`
/// with live audio on makes it again). The beta's own audio must be back in place: `settle`.
fn removeCopy(allocator: std.mem.Allocator, io: std.Io, game: state_mod.Game) !void {
    try std.Io.Dir.cwd().deleteTree(io, try copyFolder(allocator, game));
    try liveaudio.dropStore(io, try liveaudio.paths(allocator, game.folder, game.exe_name));
}

/// Settings' Delete the copy (gui-design spec 10): with live audio off, asks, then deletes the
/// live audio copy. Live audio still knows the live game, so turning it on again copies it again.
/// Only the window gets here, so its refusals are in the window's words.
pub fn deleteCopy(ctx: setup.Context) !void {
    const io = ctx.io;
    const events = ctx.events;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const game = current.game orelse {
        events.say(.failure, "ZZZPSTools isn't set up yet.", .{});
        return error.Reported;
    };
    const size = if (isBeta(game.exe_name)) try copySize(ctx.allocator, io, game) else 0;
    if (size == 0) {
        events.say(.failure, "There's no live audio copy to delete.", .{});
        return error.Reported;
    }
    if (isOn(current)) {
        events.say(.failure, "Live audio is on, so its copy is in use. Turn live audio off first.", .{});
        return error.Reported;
    }
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .setup);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    // Live audio a closed `run` left in the game goes back first: the copy is what's swapped in,
    // and the store holds the beta's own files meanwhile.
    try settle(ctx.allocator, io, events, ctx.system, current);
    const label = try std.fmt.allocPrint(ctx.allocator, "Delete the live audio copy ({s})? Turning live audio on again copies it again.", .{try copyLabel(ctx.allocator, io, game, size)});
    if (!try events.prompter.yesNo(label, false)) return;
    try removeCopy(ctx.allocator, io, game);
    events.say(.success, "The live audio copy is deleted.", .{});
}

/// Before an update (live-audio spec 3.6): the beta's store holds second names for the game's
/// own audio files, which an update would take for files shared with another folder. It holds
/// nothing the game doesn't, and the next `run` makes it again.
pub fn dropStore(allocator: std.mem.Allocator, io: std.Io, current: state_mod.State) !void {
    if (current.live_audio == null) return;
    const game = current.game orelse return;
    if (!isBeta(game.exe_name)) return;
    try liveaudio.dropStore(io, try liveaudio.paths(allocator, game.folder, game.exe_name));
}

/// Before a command changes the game (live-audio spec 3.7): live audio left in the game is
/// put back. A session the LiveAudio script left while ZZZPSTools' live audio isn't set up is
/// refused, writing nothing. `error.Reported` when the game can't be made the beta's.
pub fn settle(allocator: std.mem.Allocator, io: std.Io, events: Events, system: System, current: state_mod.State) !void {
    const game = current.game orelse return;
    if (!isBeta(game.exe_name)) return;
    const p = try liveaudio.paths(allocator, game.folder, game.exe_name);
    // The script's own folder above the beta: only the script can put that back.
    if (try liveaudio.scriptSessionAbove(allocator, io, p)) return refuseScriptAbove(events);
    if (!try liveaudio.sessionOpen(allocator, io, p)) return;
    if (current.live_audio == null) {
        events.say(.failure, "The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first (or turn on live audio in ZZZPSTools with `ZZZPSTools live-audio on`).", .{});
        return error.Reported;
    }
    // Never under the running game: it holds some of these files.
    if (win.anyNamed(try system.processes(allocator), game.exe_name)) {
        events.say(.failure, "The game is still running with live audio in. Close it, then run the command again.", .{});
        return error.Reported;
    }
    const back = try liveaudio.putBack(allocator, io, p);
    if (back.failed.len != 0) {
        if (back.failed.len == 1) {
            events.say(.failure, "The beta's own audio couldn't be put back (1 file). Close the game (and check antivirus software isn't holding the file), then run the command again.", .{});
        } else events.say(.failure, "The beta's own audio couldn't be put back ({d} files). Close the game (and check antivirus software isn't holding the files), then run the command again.", .{back.failed.len});
        return error.Reported;
    }
    sayMismatched(allocator, events, back.mismatched);
}

fn refuseScriptAbove(events: Events) error{Reported} {
    events.say(.failure, "The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first.", .{});
    return error.Reported;
}

/// After a put-back: the beta's files that don't match its lists (the game downloads those).
pub fn sayMismatched(allocator: std.mem.Allocator, events: Events, bad: []const []const u8) void {
    if (bad.len == 0) return;
    const first = std.mem.join(allocator, ", ", bad[0..@min(bad.len, 3)]) catch return;
    events.say(.warning, "Some of the beta's own audio files don't match its file list ({s}); the game downloads them itself at the login screen.", .{first});
}

const Recorder = @import("events.zig").Recorder;
const testing = @import("testing.zig");

test "a script session refuses when live audio isn't set up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const game = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "game" });
    const p = try liveaudio.paths(a, game, beta_exe);
    try std.Io.Dir.cwd().createDirPath(io, p.store);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p.session, .data = "Windows\\Full\\En\\SoundBank_En_0.pck\r\n" });
    var recorder: Recorder = .init(a, &.{});
    const current: state_mod.State = .{ .game = .{ .folder = game, .exe_name = beta_exe } };

    var fake: testing.FakeSystem = .{};
    try std.testing.expectError(error.Reported, settle(a, io, recorder.events(), fake.system(), current));
    try std.testing.expect(recorder.saw("failure: The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first (or turn on live audio in ZZZPSTools with `ZZZPSTools live-audio on`)."));
    try std.testing.expectEqualStrings("Windows\\Full\\En\\SoundBank_En_0.pck\r\n", try std.Io.Dir.cwd().readFileAlloc(io, p.session, a, .unlimited));

    // Without a session there's nothing to do; another client is never looked at.
    try std.Io.Dir.cwd().deleteFile(io, p.session);
    try settle(a, io, recorder.events(), fake.system(), current);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p.session, .data = "" });
    try settle(a, io, recorder.events(), fake.system(), .{ .game = .{ .folder = game, .exe_name = "ZenlessZoneZero.exe" } });
}

test "a script session in the folder above is refused even with live audio set up" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game = try std.fs.path.join(a, &.{ root, "game" });
    const p = try liveaudio.paths(a, game, beta_exe);
    const rel = "Windows\\Full\\SoundBank_SFX_0.pck";
    const above = try std.fs.path.join(a, &.{ root, "live-audio", "live", "StreamingAssets", rel });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(above).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = above, .data = "live sfx" });
    const at = try std.fs.path.join(a, &.{ p.streaming, rel });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(at).?);
    try win.hardLink(a, above, at);
    var fake: testing.FakeSystem = .{};
    var recorder: Recorder = .init(a, &.{});
    const current: state_mod.State = .{ .game = .{ .folder = game, .exe_name = beta_exe }, .live_audio = .{ .on = true, .game_folder = game } };

    try std.testing.expectError(error.Reported, settle(a, io, recorder.events(), fake.system(), current));
    try std.testing.expect(recorder.saw("failure: The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first.\n"));
}

test "live-audio off from the command line still asks and deletes as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const game = (try world.state()).game.?;
    _ = try testing.writeLiveCopy(a, io, game.folder);
    try world.liveAudioOn(game.folder);
    try std.testing.expectEqual(@as(u64, 20), try copySize(a, io, game));

    // No: live audio is off, and the copy stays.
    var kept: Recorder = .init(a, &.{.{ .yes_no = false }});
    try command(world.context(&kept), "off");
    try std.testing.expect(kept.finished());
    try std.testing.expect(kept.saw("info: Live audio is off.\n"));
    try std.testing.expectEqualStrings("Delete the live audio copy (20 bytes) too? [no]\n", kept.questions.written());
    try std.testing.expect(!(try world.state()).live_audio.?.on);
    try std.testing.expectEqual(@as(u64, 20), try copySize(a, io, game));
    try std.testing.expect(world.exists("game/live-audio/beta/Windows/Full/SoundBank_SFX_0.pck"));

    // Yes: the copy and the beta's store go, and nothing more is said.
    var deleted: Recorder = .init(a, &.{.{ .yes_no = true }});
    try command(world.context(&deleted), "off");
    try std.testing.expect(deleted.finished());
    try std.testing.expectEqualStrings("Delete the live audio copy (20 bytes) too? [no]\n", deleted.questions.written());
    try std.testing.expectEqualStrings("info: Live audio is off.\n", deleted.log.written());
    try std.testing.expect(!world.exists("game/live-audio/live"));
    try std.testing.expect(!world.exists("game/live-audio/beta"));
    try std.testing.expectEqual(@as(u64, 0), try copySize(a, io, game));

    // With no copy left, nothing is asked.
    var none: Recorder = .init(a, &.{});
    try command(world.context(&none), "off");
    try std.testing.expectEqualStrings("", none.questions.written());
}

/// A copy of 1000 + 2000 + 4000 bytes; the first `linked` files are hard-linked into the beta's
/// own voice folder, where a voices import puts them.
fn writeSizedCopy(a: std.mem.Allocator, io: std.Io, game: state_mod.Game, linked: usize) !void {
    const p = try liveaudio.paths(a, game.folder, game.exe_name);
    const files = [_]struct { folder: []const u8, rel: []const u8, size: usize }{
        .{ .folder = p.live_sa, .rel = "Windows\\Full\\A.pck", .size = 1000 },
        .{ .folder = p.live_sa, .rel = "Windows\\Full\\B.pck", .size = 2000 },
        .{ .folder = p.live_pers, .rel = "Windows\\Full\\En\\C.pck", .size = 4000 },
    };
    for (files, 0..) |file, i| {
        const data = try a.alloc(u8, file.size);
        @memset(data, 'x');
        try liveaudio.writeAt(a, io, file.folder, file.rel, data);
        if (i >= linked) continue;
        const to = try std.fs.path.join(a, &.{ p.persistent, file.rel });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(to).?);
        try win.hardLink(a, try std.fs.path.join(a, &.{ file.folder, file.rel }), to);
    }
}

fn askDeleteCopy(a: std.mem.Allocator, world: *setup.World, io: std.Io) ![]const u8 {
    var current = try world.state();
    current.live_audio = .{ .on = false, .live_folder = try world.at("Live"), .game_folder = current.game.?.folder };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    var recorder: Recorder = .init(a, &.{.{ .yes_no = false }});
    try deleteCopy(world.context(&recorder));
    return a.dupe(u8, recorder.questions.written());
}

test "Delete the copy names what it frees after a linked import" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const game = (try world.state()).game.?;
    try writeSizedCopy(a, io, game, 2);
    try std.testing.expectEqual(@as(u64, 7000), try copySize(a, io, game));
    try std.testing.expectEqual(@as(u64, 3000), try sharedSize(a, io, game));
    try std.testing.expectEqualStrings("Delete the live audio copy (7 KB, frees 4 KB)? Turning live audio on again copies it again. [no]\n", try askDeleteCopy(a, world, io));
}

test "Delete the copy with nothing linked, or everything linked, reads naturally" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const none = try setup.World.init(a);
    defer none.deinit();
    _ = try none.installed();
    try writeSizedCopy(a, io, (try none.state()).game.?, 0);
    try std.testing.expectEqualStrings("Delete the live audio copy (7 KB)? Turning live audio on again copies it again. [no]\n", try askDeleteCopy(a, none, io));

    const all = try setup.World.init(a);
    defer all.deinit();
    _ = try all.installed();
    const game = (try all.state()).game.?;
    try writeSizedCopy(a, io, game, 3);
    try std.testing.expectEqual(@as(u64, 7000), try sharedSize(a, io, game));
    try std.testing.expectEqualStrings("Delete the live audio copy (7 KB, frees nothing)? Turning live audio on again copies it again. [no]\n", try askDeleteCopy(a, all, io));
}

test "turning live audio off asks what the copy frees when some of it is linked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const game = (try world.state()).game.?;
    try writeSizedCopy(a, io, game, 2);
    try world.liveAudioOn(game.folder);
    var recorder: Recorder = .init(a, &.{.{ .yes_no = false }});
    try command(world.context(&recorder), "off");
    try std.testing.expectEqualStrings("Delete the live audio copy (7 KB, frees 4 KB) too? [no]\n", recorder.questions.written());
}

test "settle doesn't touch the game while it runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const game = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "game" });
    const p = try testing.leaveLiveAudioIn(a, io, game);
    var fake: testing.FakeSystem = .{ .others = &.{.{ .pid = 41, .name = "ZenlessZoneZeroBeta.exe" }} };
    var recorder: Recorder = .init(a, &.{});
    const current: state_mod.State = .{ .game = .{ .folder = game, .exe_name = beta_exe }, .live_audio = .{ .on = true, .game_folder = game } };

    try std.testing.expectError(error.Reported, settle(a, io, recorder.events(), fake.system(), current));
    try std.testing.expect(recorder.saw("failure: The game is still running with live audio in. Close it, then run the command again."));
    try std.testing.expectEqualStrings("live sfx", try testing.liveAudioSfx(a, io, p));

    fake.others = &.{};
    try settle(a, io, recorder.events(), fake.system(), current);
    try std.testing.expectEqualStrings("beta sfx", try testing.liveAudioSfx(a, io, p));
}

test "a copy with live audio still in its game is moved once that game's own audio is back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const old = try testing.leaveLiveAudioIn(a, io, try std.fs.path.join(a, &.{ base, "before" }));
    try liveaudio.writeAt(a, io, old.game, "pkg_version", "");

    // On another drive nothing is touched, and the copy stays the old folder's.
    const far: state_mod.Game = .{ .folder = "B:\\game", .exe_name = beta_exe };
    try std.testing.expectEqualStrings(old.game, (try bringCopy(a, io, old.game, far, try liveaudio.paths(a, far.folder, beta_exe), null)).?);
    try std.testing.expectEqualStrings("live sfx", try testing.liveAudioSfx(a, io, old));
    try std.testing.expect(exists(io, old.session));
    try std.testing.expect(exists(io, old.beta));

    const game: state_mod.Game = .{ .folder = try std.fs.path.join(a, &.{ base, "game" }), .exe_name = beta_exe };
    const p = try liveaudio.paths(a, game.folder, beta_exe);
    try std.Io.Dir.cwd().createDirPath(io, game.folder);
    try std.testing.expect(try bringCopy(a, io, old.game, game, p, null) == null);
    try std.testing.expectEqualStrings("beta sfx", try testing.liveAudioSfx(a, io, old));
    try std.testing.expect(!exists(io, old.store));
    try std.testing.expectEqualStrings("live sfx", try liveaudio.readAt(a, io, p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck"));
    try std.testing.expect(!exists(io, p.beta));
    try std.testing.expect(!exists(io, p.session));
}

test "a copy left on another drive can be deleted: turning live audio on takes it out of that game first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    const live = try world.at("Live");
    try liveaudio.writeAt(a, io, live, "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck", "live sfx");
    const old = try testing.leaveLiveAudioIn(a, io, try world.at("before"));
    try liveaudio.writeAt(a, io, old.game, "pkg_version", "");
    // A full path has a drive and the old folder's has none, so they count as two drives.
    const game: state_mod.Game = .{ .folder = try layout_mod.cleanPath(a, io, try world.at("game")), .exe_name = beta_exe };
    try std.Io.Dir.cwd().createDirPath(io, game.folder);
    var current: state_mod.State = .{ .game = game, .live_audio = .{ .live_folder = live, .game_folder = old.game } };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);

    var recorder: Recorder = .init(a, &.{});
    try turnOn(world.context(&recorder), root, &current, game, .{ .live_folder = live });
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(a, "info: The old live audio copy (8 bytes) is left in {s}\\live-audio. It can be deleted.\n", .{old.game})));
    try std.testing.expect(recorder.saw("success: Live audio is on."));
    try std.testing.expectEqualStrings("beta sfx", try testing.liveAudioSfx(a, io, old));
    try std.testing.expect(!exists(io, old.beta));
    try std.testing.expect(!exists(io, old.session));
    try std.testing.expect(exists(io, old.live_sa));
    try std.testing.expect(world.exists("game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck"));
}

/// A program that holds a file of the copy and lets go of it after some of `turnOn`'s waits.
const Holder = struct {
    held: ?std.os.windows.HANDLE,
    waits: u32 = 0,
    lets_go_at: ?u32,

    fn slept(context: *anyopaque) void {
        const self: *Holder = @ptrCast(@alignCast(context));
        self.waits += 1;
        if (self.lets_go_at == self.waits) self.letGo();
    }

    fn letGo(self: *Holder) void {
        if (self.held) |held| testing.release(held);
        self.held = null;
    }
};

test "turning live audio on waits a little for a copy that another program holds" {
    for ([_]?u32{ 3, null }) |lets_go_at| {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const io = std.testing.io;
        const world = try setup.World.init(a);
        defer world.deinit();
        const live = try world.at("Live");
        try liveaudio.writeAt(a, io, live, "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck", "live sfx");
        const old = try testing.writeLiveCopy(a, io, try world.at("before"));
        const game: state_mod.Game = .{ .folder = try world.at("game"), .exe_name = beta_exe };
        try std.Io.Dir.cwd().createDirPath(io, game.folder);
        var current: state_mod.State = .{ .game = game, .live_audio = .{ .live_folder = live, .game_folder = old.game } };
        var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
        defer root.close(io);
        var holder: Holder = .{
            .held = try testing.holdOpen(a, try std.fs.path.join(a, &.{ old.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" })),
            .lets_go_at = lets_go_at,
        };
        defer holder.letGo();
        world.system.on_sleep = .{ .context = &holder, .call = Holder.slept };

        var recorder: Recorder = .init(a, &.{});
        try turnOn(world.context(&recorder), root, &current, game, .{ .live_folder = live });
        try std.testing.expect(recorder.saw("success: Live audio is on."));
        // Held for good, it's left there after four seconds and the audio copied again.
        try std.testing.expectEqual(lets_go_at orelse 40, holder.waits);
        try std.testing.expectEqual(lets_go_at == null, exists(io, old.live_sa));
        try std.testing.expectEqual(lets_go_at == null, recorder.saw("is left in"));
    }
}

test "a copy that holds the only beta files of its game isn't said to be deletable" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    const live = try world.at("Live");
    try liveaudio.writeAt(a, io, live, "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck", "live sfx");
    const old = try testing.leaveLiveAudioIn(a, io, try world.at("before"));
    // A full path has a drive and the old folder's has none, so they count as two drives.
    const game: state_mod.Game = .{ .folder = try layout_mod.cleanPath(a, io, try world.at("game")), .exe_name = beta_exe };
    try std.Io.Dir.cwd().createDirPath(io, game.folder);
    var current: state_mod.State = .{ .game = game, .live_audio = .{ .live_folder = live, .game_folder = old.game } };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    const held = try testing.holdOpen(a, try std.fs.path.join(a, &.{ old.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" }));
    defer testing.release(held);

    var recorder: Recorder = .init(a, &.{});
    try turnOn(world.context(&recorder), root, &current, game, .{ .live_folder = live });
    try std.testing.expect(recorder.saw("success: Live audio is on."));
    try std.testing.expect(!recorder.saw("It can be deleted."));
    try std.testing.expectEqualStrings("beta sfx", try liveaudio.readAt(a, io, old.beta, "Windows\\Full\\SoundBank_SFX_0.pck"));
}

test "a live-audio that can't be looked into leaves the copy where it is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const old = try testing.writeLiveCopy(a, io, try std.fs.path.join(a, &.{ base, "before" }));
    const game: state_mod.Game = .{ .folder = try std.fs.path.join(a, &.{ base, "game" }), .exe_name = beta_exe };
    const p = try liveaudio.paths(a, game.folder, beta_exe);
    // A file of that name.
    try liveaudio.writeAt(a, io, game.folder, "live-audio", "mine");

    try std.testing.expectEqualStrings(old.game, (try bringCopy(a, io, old.game, game, p, null)).?);
    try std.testing.expect(exists(io, old.live_sa));
    try std.testing.expectEqualStrings("mine", try liveaudio.readAt(a, io, game.folder, "live-audio"));
}

test "live audio isn't asked on Kaysanrooms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try setup.World.init(a);
    defer world.deinit();
    const game: state_mod.Game = .{ .folder = try world.at("game"), .exe_name = beta_exe };

    var silent: Recorder = .init(a, &.{});
    try std.testing.expectEqual(@as(?Wanted, null), try ask(world.context(&silent), .{}, game, .kaysanrooms, true));
    try std.testing.expectEqualStrings("", silent.questions.written());
    try std.testing.expectEqualStrings("", silent.log.written());

    // Without voices it asks as before.
    var asked: Recorder = .init(a, &.{.{ .yes_no = false }});
    try std.testing.expectEqual(@as(?Wanted, null), try ask(world.context(&asked), .{}, game, .kaysanrooms_no_voices, true));
    try std.testing.expect(asked.finished());
    try std.testing.expect(std.mem.indexOf(u8, asked.questions.written(), "Use the live game's voices and sounds?") != null);
}

test "live-audio on Kaysanrooms says the other way" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    var current = try world.state();
    current.active.?.selection = testing.kaysanEntry(.kaysanrooms);
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    const before = try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ world.root, "state.zon" }), a, .unlimited);

    for ([_]?[]const u8{ null, "on" }) |arg| {
        var recorder: Recorder = .init(a, &.{});
        try std.testing.expectError(error.Reported, command(world.context(&recorder), arg));
        try std.testing.expectEqualStrings("failure: " ++ voiceimport.words.elsewhere ++ "\n", recorder.log.written());
        try std.testing.expectEqualStrings("", recorder.questions.written());
        try std.testing.expectEqualStrings(before, try std.Io.Dir.cwd().readFileAlloc(io, try std.fs.path.join(a, &.{ world.root, "state.zon" }), a, .unlimited));
    }
}

test "Delete the copy works on files the game made read-only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const game = (try world.state()).game.?;
    try writeSizedCopy(a, io, game, 2);
    const p = try liveaudio.paths(a, game.folder, game.exe_name);
    const linked = try std.fs.path.join(a, &.{ p.persistent, "Windows\\Full\\A.pck" });
    try win.setReadOnly(a, linked, true);
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try deleteCopy(world.context(&recorder));
    try std.testing.expect(recorder.saw("success: The live audio copy is deleted.\n"));
    try std.testing.expectEqual(@as(u64, 0), try copySize(a, io, game));
    // The voices put into the beta stay.
    try std.testing.expect(exists(io, linked));
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ p.persistent, "Windows\\Full\\B.pck" })));
}

test "a leftover live-audio on doesn't hold the copy on Kaysanrooms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const game = (try world.state()).game.?;
    _ = try testing.writeLiveCopy(a, io, game.folder);
    try world.liveAudioOn(game.folder);
    var current = try world.state();
    current.active.?.selection.source = .kaysanrooms;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    // Live audio is never used there, and `live-audio off` is refused, so its copy isn't in use.
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try deleteCopy(world.context(&recorder));
    try std.testing.expect(!recorder.saw("Live audio is on"));
    try std.testing.expectEqual(@as(u64, 0), try copySize(a, io, game));
}
