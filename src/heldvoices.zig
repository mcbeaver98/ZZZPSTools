//! Held voices (held-voices spec): on Kaysanrooms a client update makes the game clear most of its
//! voices and download them again. `<game>\held-voices\` holds a second name of each voice file, so
//! they can be put back between the clean-up and the game's file check. Nothing in the game's own
//! folder is ever replaced, written into or deleted: files are only added where there is none.

const std = @import("std");
const liveaudio = @import("liveaudio.zig");
const livecopy = @import("livecopy.zig");
const Events = @import("events.zig").Events;
const Job = @import("system.zig").Job;
const voiceimport = @import("voiceimport.zig");
const win = @import("win.zig");
const catalog = @import("catalog.zig");
const livesetup = @import("livesetup.zig");
const lock = @import("lock.zig");
const servers = @import("servers.zig");
const setup = @import("setup.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const textwords = @import("words.zig");
const Recorder = @import("events.zig").Recorder;

pub const words = struct {
    pub const put_back = "The game cleared {d} voice files after its update. ZZZPSTools put them back, so they aren't downloaded again.";
    pub const put_back_some = "The game cleared {d} voice files after its update. ZZZPSTools put {d} of them back; the game downloads the rest.";
    pub const came_back = "Put {d} voice files back from the last time on Kaysanrooms.";
    pub const kept_away = "Kaysanrooms' voices ({s}) are kept in the game folder for when you come back. `ZZZPSTools voices delete` removes them.";
    pub const delete_question = "Delete Kaysanrooms' held voices ({s})? The game downloads them again when you go back to Kaysanrooms.";
    pub const deleted = "Kaysanrooms' held voices are deleted.";
    pub const none = "There are no held voices to delete.";
};

/// The client's own lists, in the order the game joins their fingerprints.
const client_lists = [_][]const u8{ "res_version", "silence_version", "data_version", "audio_version" };
const record_file = "base_version_hash";
/// In the hold: what the game lacks was cleared by an update or another server, so it goes back.
/// Without this file, the player took it out in the game.
const waiting_file = "put-back.txt";

/// `<game>\held-voices`, with the paths of `Persistent\Audio\Windows`.
pub fn folder(allocator: std.mem.Allocator, p: liveaudio.Paths) ![]const u8 {
    return std.fs.path.join(allocator, &.{ p.game, "held-voices" });
}

fn gameFolder(allocator: std.mem.Allocator, p: liveaudio.Paths) ![]const u8 {
    return std.fs.path.join(allocator, &.{ p.persistent, "Windows" });
}

/// What the game writes in `Persistent\base_version_hash` for the client that's installed: the XXH64
/// of its four lists, in decimal. Null when one can't be read.
pub fn clientRecord(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) ?[]const u8 {
    var numbers: [client_lists.len]u64 = undefined;
    for (client_lists, &numbers) |name, *number| {
        const path = std.fs.path.join(allocator, &.{ p.data, "StreamingAssets", name }) catch return null;
        const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(64 * 1024 * 1024)) catch return null;
        defer allocator.free(text);
        number.* = std.hash.XxHash64.hash(0, text);
    }
    return std.fmt.allocPrint(allocator, "{d}_{d}_{d}_{d}", .{ numbers[0], numbers[1], numbers[2], numbers[3] }) catch null;
}

/// Whether the game has written `record` as its own.
pub fn hasRecord(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths, record: []const u8) bool {
    const path = std.fs.path.join(allocator, &.{ p.data, "Persistent", record_file }) catch return false;
    const text = std.Io.Dir.cwd().readFileAlloc(io, path, allocator, .limited(1024)) catch return false;
    return std.mem.eql(u8, std.mem.trim(u8, text, " \t\r\n"), record);
}

/// Whether the game will clear its voices at its next start: the client isn't the one it last ran.
pub fn clearsNext(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) bool {
    return !hasRecord(allocator, io, p, clientRecord(allocator, io, p) orelse return false);
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// The voice files (`.pck`) under `dir`, as paths relative to it.
fn voices(allocator: std.mem.Allocator, io: std.Io, dir: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    for (try liveaudio.filesUnder(allocator, io, dir)) |rel| {
        if (std.ascii.endsWithIgnoreCase(rel, ".pck")) try found.append(allocator, rel);
    }
    return found.items;
}

/// `Min\` files are copies: the game writes into them (`liveaudio.inPlace`).
fn isCopied(rel: []const u8) bool {
    return std.ascii.startsWithIgnoreCase(rel, "Min\\");
}

/// Whether the game's file `at` and the held one are the same: one file, or for a copy the same size
/// and time.
fn same(io: std.Io, rel: []const u8, at: []const u8, held: []const u8) bool {
    if (!isCopied(rel)) return liveaudio.sameFile(io, at, held);
    const cwd = std.Io.Dir.cwd();
    const first = cwd.statFile(io, at, .{}) catch return false;
    const second = cwd.statFile(io, held, .{}) catch return false;
    return first.size == second.size and first.mtime.nanoseconds == second.mtime.nanoseconds;
}

/// Puts the file at `from` at `to` as well, where there's none.
fn give(allocator: std.mem.Allocator, io: std.Io, rel: []const u8, from: []const u8, to: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(to).?);
    if (isCopied(rel)) return voiceimport.copyOne(allocator, io, .{ .from = from, .to = to, .size = 0 });
    try win.hardLink(allocator, from, to);
}

fn waitingPath(allocator: std.mem.Allocator, p: liveaudio.Paths) ![]const u8 {
    return std.fs.path.join(allocator, &.{ try folder(allocator, p), waiting_file });
}

/// Whether held files that the game lacks go back: an update or another server cleared them.
pub fn waiting(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) bool {
    return exists(io, waitingPath(allocator, p) catch return false);
}

/// Marks what's held to go back, from before anything can clear it until `follow`. A start that's cut
/// short is made up for at the next one that way.
pub fn wait(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) !void {
    if (!exists(io, try folder(allocator, p))) return;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try waitingPath(allocator, p), .data = "ZZZPSTools puts these voices back at the next start on Kaysanrooms.\r\n" });
}

/// Before the game starts, or before another server takes over: the hold has every voice file the game
/// has. While it's `waiting`, files are only added, because another server leaves its own under the
/// same names; otherwise it follows the game, so what the player took out there is let go too. Goes on
/// after a file that can't be held, and fails with that one's error at the end. On a drive that can't
/// hold hard links, nothing is held.
pub fn hold(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) !void {
    return holdWith(allocator, io, p, waiting(allocator, io, p), livecopy.canHardLink);
}

fn holdWith(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths, only_add: bool, can_link: *const fn (std.mem.Allocator, std.Io, []const u8) bool) !void {
    const cwd = std.Io.Dir.cwd();
    const from = try gameFolder(allocator, p);
    const to = try folder(allocator, p);
    const names = try voices(allocator, io, from);
    // A game with no voices isn't one to follow: everything held would go.
    if (names.len == 0) return;
    if (!can_link(allocator, io, to)) {
        // The check makes the folder; one with files in it stays.
        cwd.deleteDir(io, to) catch {};
        return;
    }
    var trouble: ?anyerror = null;
    for (names) |rel| {
        const at = try std.fs.path.join(allocator, &.{ from, rel });
        const held = try std.fs.path.join(allocator, &.{ to, rel });
        holdOne(allocator, io, rel, at, held, only_add) catch |err| {
            if (err == error.OutOfMemory) return err;
            trouble = err;
        };
    }
    if (!only_add) for (try voices(allocator, io, to)) |rel| {
        if (gone(io, try std.fs.path.join(allocator, &.{ from, rel }))) cwd.deleteFile(io, try std.fs.path.join(allocator, &.{ to, rel })) catch {};
    };
    if (trouble) |err| return err;
}

fn holdOne(allocator: std.mem.Allocator, io: std.Io, rel: []const u8, at: []const u8, held: []const u8, only_add: bool) !void {
    if (exists(io, held)) {
        if (only_add or same(io, rel, at, held)) return;
        try std.Io.Dir.cwd().deleteFile(io, held);
    }
    try give(allocator, io, rel, at, held);
}

/// Whether there's no file at `path`. One that can't be looked at is there.
fn gone(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch |err| return err == error.FileNotFound;
    return false;
}

/// `cleared`: held files the game didn't have. `back`: how many of them it has again.
pub const Back = struct { cleared: usize, back: usize };

/// Adds the held files the game lacks. One that can't be added is left for the game to download.
pub fn putBack(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) !Back {
    const from = try folder(allocator, p);
    const to = try gameFolder(allocator, p);
    var done: Back = .{ .cleared = 0, .back = 0 };
    for (try voices(allocator, io, from)) |rel| {
        const at = try std.fs.path.join(allocator, &.{ to, rel });
        if (exists(io, at)) continue;
        done.cleared += 1;
        give(allocator, io, rel, try std.fs.path.join(allocator, &.{ from, rel }), at) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            continue;
        };
        done.back += 1;
    }
    return done;
}

/// After the game's file check on Kaysanrooms: what the game has is right, so the hold gets the same
/// files, and nothing waits any more.
pub fn follow(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) !void {
    if ((try voices(allocator, io, try gameFolder(allocator, p))).len == 0) return;
    // Last: stopped before this, everything is still there and still goes back.
    defer std.Io.Dir.cwd().deleteFile(io, waitingPath(allocator, p) catch "") catch {};
    try holdWith(allocator, io, p, false, livecopy.canHardLink);
}

/// The held files' size, and how much of it only the hold has: links take no space while the game has
/// the file too, and `Min\`'s small copies don't count while the game has its own.
pub const Sizes = struct { all: u64, own: u64 };

pub fn sizes(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) !Sizes {
    const held = try folder(allocator, p);
    const game = try gameFolder(allocator, p);
    var total: Sizes = .{ .all = 0, .own = 0 };
    for (try voices(allocator, io, held)) |rel| {
        const path = try std.fs.path.join(allocator, &.{ held, rel });
        const at = try std.fs.path.join(allocator, &.{ game, rel });
        const size = (try std.Io.Dir.cwd().statFile(io, path, .{})).size;
        total.all += size;
        if (!(if (isCopied(rel)) exists(io, at) else liveaudio.sameFile(io, at, path))) total.own += size;
    }
    return total;
}

/// Lets go of everything held. The game's own files stay.
pub fn delete(allocator: std.mem.Allocator, io: std.Io, p: liveaudio.Paths) !void {
    try std.Io.Dir.cwd().deleteTree(io, try folder(allocator, p));
}

/// Setup and `rollback`, after another server took Kaysanrooms' place: the game deletes its voices there,
/// so what it has now is held and marked to go back, and it's said that they take their full space.
pub fn leave(ctx: setup.Context, before: ?catalog.Source, current: state_mod.State) error{OutOfMemory}!void {
    const left = before orelse return;
    if (sourcetable.of(left).voices != .import or livesetup.importsVoices(current)) return;
    const p = try betaPaths(ctx.allocator, current) orelse return;
    hold(ctx.allocator, ctx.io, p) catch |err| try cannot(ctx.events, "held", err);
    wait(ctx.allocator, ctx.io, p) catch |err| try cannot(ctx.events, "marked", err);
    const size = heldSize(ctx.allocator, ctx.io, current) orelse return;
    if (size.all == 0) return;
    var buffer: [32]u8 = undefined;
    ctx.events.say(.info, words.kept_away, .{textwords.size(&buffer, size.all)});
}

fn betaPaths(allocator: std.mem.Allocator, current: state_mod.State) error{OutOfMemory}!?liveaudio.Paths {
    const game = current.game orelse return null;
    if (!livesetup.isBeta(game.exe_name)) return null;
    return liveaudio.paths(allocator, game.folder, game.exe_name) catch error.OutOfMemory;
}

/// What's held in the game folder in use; null when there's no beta, or it can't be read.
pub fn heldSize(allocator: std.mem.Allocator, io: std.Io, current: state_mod.State) ?Sizes {
    const p = (betaPaths(allocator, current) catch return null) orelse return null;
    return sizes(allocator, io, p) catch null;
}

/// `ZZZPSTools voices delete` and Settings' Delete, on any server: asks, then lets go of what's held.
pub fn deleteCommand(ctx: setup.Context) !void {
    const io = ctx.io;
    const events = ctx.events;
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const size = heldSize(ctx.allocator, io, current) orelse Sizes{ .all = 0, .own = 0 };
    if (size.all == 0) {
        events.say(.failure, words.none, .{});
        return error.Reported;
    }
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .setup);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    var buffer: [32]u8 = undefined;
    const question = try std.fmt.allocPrint(ctx.allocator, words.delete_question, .{textwords.size(&buffer, size.all)});
    if (!try events.prompter.yesNo(question, false)) return;
    try delete(ctx.allocator, io, try liveaudio.paths(ctx.allocator, current.game.?.folder, current.game.?.exe_name));
    events.say(.success, words.deleted, .{});
}

/// Puts back what an update or another server cleared, and says so.
pub fn restore(allocator: std.mem.Allocator, io: std.Io, events: Events, p: liveaudio.Paths) error{OutOfMemory}!void {
    const done = putBack(allocator, io, p) catch |err| return cannot(events, "put back", err);
    if (done.back != 0) events.say(.info, words.came_back, .{done.back});
}

/// Before `run` launches the game: holds what it has, and puts back what was cleared since the last time.
/// True when the game will clear its voices as it starts, so a `Watch` has to put them back. Trouble
/// here never stops the game from starting: it downloads as it would have.
pub fn begin(allocator: std.mem.Allocator, io: std.Io, events: Events, p: liveaudio.Paths) error{OutOfMemory}!bool {
    const clears = clearsNext(allocator, io, p);
    // None at all is no language taken out in the game: something cleared them.
    const none = if (voices(allocator, io, gameFolder(allocator, p) catch return error.OutOfMemory)) |names| names.len == 0 else |_| false;
    const cleared = none or waiting(allocator, io, p);
    hold(allocator, io, p) catch |err| try cannot(events, "held", err);
    if (clears) {
        wait(allocator, io, p) catch |err| try cannot(events, "marked", err);
        return true;
    }
    if (cleared) try restore(allocator, io, events, p);
    return false;
}

fn cannot(events: Events, what: []const u8, err: anyerror) error{OutOfMemory}!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    events.note("The voices couldn't all be {s} ({s}).", .{ what, @errorName(err) });
}

/// While the game starts (held-voices spec): puts the voices back once it has cleared them, and after its
/// file check follows what it has, each one time. In between, a voice the game deletes was refused by
/// that check, so it's let go: the download needs the space. `System.repeat` calls it on a thread of its
/// own; it says nothing, `run` asks for its `news` and `trouble`.
pub const Watch = struct {
    io: std.Io,
    p: liveaudio.Paths,
    /// The game is about to clear its voices, and hasn't yet.
    clears: bool,
    /// Seconds since 1970, a little before the launch: what the game writes is from then or later.
    since_unix: i64,
    /// `look` is called on another thread than the other methods.
    lock: std.Io.Mutex = .init,
    scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    kept: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    back: ?Back = null,
    failed: ?anyerror = null,
    /// The held files the game had too, before its check; null until they're looked for.
    shared: ?[]const []const u8 = null,
    looks: u32 = 0,
    followed: bool = false,

    /// For `System.repeat`. The game's file check comes about 20 seconds after it clears them.
    pub const every_ms = 100;

    /// `p` must outlive the watch, which must stay where it is until its job has stopped.
    pub fn init(io: std.Io, p: liveaudio.Paths, clears: bool, since_unix: i64) Watch {
        return .{ .io = io, .p = p, .clears = clears, .since_unix = since_unix };
    }

    /// Only once its job has stopped.
    pub fn deinit(self: *Watch) void {
        self.scratch.deinit();
        self.kept.deinit();
    }

    pub fn job(self: *Watch) Job {
        return .{ .context = self, .call = call };
    }

    fn call(context: *anyopaque) void {
        const self: *Watch = @ptrCast(@alignCast(context));
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        self.look();
    }

    fn look(self: *Watch) void {
        if (self.followed) return;
        _ = self.scratch.reset(.retain_capacity);
        const a = self.scratch.allocator();
        if (self.clears) {
            // Only the file's time is looked at: opening it could get in the way of the game writing it.
            const file = liveaudio.checkFile(a, self.p, record_file) orelse return;
            if (!file.writtenSince(self.since_unix)) return;
            self.clears = false;
            self.back = putBack(a, self.io, self.p) catch |err| failed: {
                self.failed = err;
                break :failed null;
            };
        }
        if (liveaudio.checkDone(a, self.p, self.since_unix)) {
            self.followed = true;
            follow(a, self.io, self.p) catch |err| {
                self.failed = err;
            };
        } else self.letGo(a) catch |err| {
            self.failed = err;
        };
    }

    /// Once a second: lets go of the shared files that the game has deleted since.
    fn letGo(self: *Watch, a: std.mem.Allocator) !void {
        const game = try gameFolder(a, self.p);
        const held = try folder(a, self.p);
        const shared = self.shared orelse {
            var found: std.ArrayList([]const u8) = .empty;
            for (try voices(a, self.io, held)) |rel| {
                if (!liveaudio.sameFile(self.io, try std.fs.path.join(a, &.{ game, rel }), try std.fs.path.join(a, &.{ held, rel }))) continue;
                try found.append(self.kept.allocator(), try self.kept.allocator().dupe(u8, rel));
            }
            self.shared = found.items;
            return;
        };
        self.looks += 1;
        if (self.looks % (1000 / every_ms) != 0) return;
        for (shared) |rel| {
            if (gone(self.io, try std.fs.path.join(a, &.{ game, rel }))) std.Io.Dir.cwd().deleteFile(self.io, try std.fs.path.join(a, &.{ held, rel })) catch {};
        }
    }

    /// The last thing that went wrong since this was asked, for the log.
    pub fn trouble(self: *Watch) ?anyerror {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        defer self.failed = null;
        return self.failed;
    }

    /// What was put back since the last time this was asked, if anything had been cleared.
    pub fn news(self: *Watch) ?Back {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        const done = self.back orelse return null;
        self.back = null;
        return if (done.cleared == 0) null else done;
    }
};

// ---- tests ----

const Bench = struct {
    a: std.mem.Allocator,
    io: std.Io,
    p: liveaudio.Paths,
    /// The game's voices, `Persistent\Audio\Windows`.
    game: []const u8,
    held: []const u8,

    fn make(a: std.mem.Allocator, tmp: *const std.testing.TmpDir) !Bench {
        const io = std.testing.io;
        const p = try liveaudio.pretendBeta(a, io, try std.fs.path.join(a, &.{ try liveaudio.tmpPath(a, tmp), "beta" }));
        return .{ .a = a, .io = io, .p = p, .game = try std.fs.path.join(a, &.{ p.persistent, "Windows" }), .held = try folder(a, p) };
    }

    fn put(self: Bench, rel: []const u8, data: []const u8) !void {
        // A new file, as a download makes: writing into the one there would change the held name too.
        std.Io.Dir.cwd().deleteFile(self.io, try self.at(rel)) catch {};
        try liveaudio.writeAt(self.a, self.io, self.game, rel, data);
    }

    fn at(self: Bench, rel: []const u8) ![]const u8 {
        return std.fs.path.join(self.a, &.{ self.game, rel });
    }

    fn holds(self: Bench, rel: []const u8) !?[]const u8 {
        return liveaudio.readAt(self.a, self.io, self.held, rel) catch |err| switch (err) {
            error.FileNotFound => null,
            else => |e| e,
        };
    }

    fn linked(self: Bench, rel: []const u8) !bool {
        return liveaudio.sameFile(self.io, try self.at(rel), try std.fs.path.join(self.a, &.{ self.held, rel }));
    }
};

test "heldvoices: XXH64 as the game writes it" {
    try std.testing.expectEqual(@as(u64, 17241709254077376921), std.hash.XxHash64.hash(0, ""));
}

test "heldvoices: the client's record is the game's" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    try std.testing.expect(clientRecord(a, io, b.p) == null);
    for ([_][2][]const u8{ .{ "res_version", "res" }, .{ "silence_version", "silence" }, .{ "data_version", "data" }, .{ "audio_version", "audio" } }) |file| {
        try liveaudio.writeAt(a, io, b.p.data, try std.fmt.allocPrint(a, "StreamingAssets\\{s}", .{file[0]}), file[1]);
    }
    const hash = std.hash.XxHash64.hash;
    const record = try std.fmt.allocPrint(a, "{d}_{d}_{d}_{d}", .{ hash(0, "res"), hash(0, "silence"), hash(0, "data"), hash(0, "audio") });
    try std.testing.expectEqualStrings(record, clientRecord(a, io, b.p).?);
    // Never opened, then the same client, then another one.
    try std.testing.expect(clearsNext(a, io, b.p));
    try liveaudio.writeAt(a, io, b.p.data, "Persistent\\base_version_hash", try std.fmt.allocPrint(a, "{s}\r\n", .{record}));
    try std.testing.expect(!clearsNext(a, io, b.p));
    try liveaudio.writeAt(a, io, b.p.data, "Persistent\\base_version_hash", "1_2_3_4");
    try std.testing.expect(clearsNext(a, io, b.p));
    // A client whose lists can't be read: nothing is known, so nothing is expected.
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ b.p.data, "StreamingAssets\\data_version" }));
    try std.testing.expect(clientRecord(a, io, b.p) == null);
    try std.testing.expect(!clearsNext(a, io, b.p));
}

test "heldvoices: holds links, and copies of Min" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    // With no voices yet, no folder is made.
    try hold(a, io, b.p);
    try std.testing.expect(!exists(io, b.held));
    for ([_][]const u8{ "Full\\A.pck", "Full\\Jp\\B.pck", "Full\\Hotfix.pck", "Min\\Minimum.pck", "Full\\C.pck.tmp" }) |rel| try b.put(rel, rel);
    try hold(a, io, b.p);
    for ([_][]const u8{ "Full\\A.pck", "Full\\Jp\\B.pck", "Full\\Hotfix.pck" }) |rel| try std.testing.expect(try b.linked(rel));
    try std.testing.expectEqualStrings("Min\\Minimum.pck", (try b.holds("Min\\Minimum.pck")).?);
    try std.testing.expect(!try b.linked("Min\\Minimum.pck"));
    try std.testing.expect(try b.holds("Full\\C.pck.tmp") == null);
    // Links take no space of their own, and Min's small copy isn't worth showing.
    const size = try sizes(a, io, b.p);
    try std.testing.expectEqual(@as(u64, "Full\\A.pck".len + "Full\\Jp\\B.pck".len + "Full\\Hotfix.pck".len + "Min\\Minimum.pck".len), size.all);
    try std.testing.expectEqual(@as(u64, 0), size.own);
    // The game's copy gone, the held one is all there is.
    try std.Io.Dir.cwd().deleteFile(io, try b.at("Full\\A.pck"));
    try std.testing.expectEqual(@as(u64, "Full\\A.pck".len), (try sizes(a, io, b.p)).own);
}

test "heldvoices: puts back only what's gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    try std.testing.expectEqual(Back{ .cleared = 0, .back = 0 }, try putBack(a, io, b.p));
    for ([_][]const u8{ "Full\\A.pck", "Full\\B.pck", "Min\\Minimum.pck" }) |rel| try b.put(rel, rel);
    try hold(a, io, b.p);
    try std.Io.Dir.cwd().deleteFile(io, try b.at("Full\\A.pck"));
    try std.Io.Dir.cwd().deleteFile(io, try b.at("Min\\Minimum.pck"));
    try b.put("Full\\B.pck", "changed");
    try std.testing.expectEqual(Back{ .cleared = 2, .back = 2 }, try putBack(a, io, b.p));
    try std.testing.expect(try b.linked("Full\\A.pck"));
    try std.testing.expectEqualStrings("Min\\Minimum.pck", try liveaudio.readAt(a, io, b.game, "Min\\Minimum.pck"));
    try std.testing.expect(!try b.linked("Min\\Minimum.pck"));
    try std.testing.expectEqualStrings("changed", try liveaudio.readAt(a, io, b.game, "Full\\B.pck"));
}

test "heldvoices: another server's files don't replace held ones" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    try b.put("Full\\A.pck", "live's");
    try hold(a, io, b.p);
    try std.testing.expect(!waiting(a, io, b.p));
    try wait(a, io, b.p);
    try b.put("Full\\A.pck", "beta's");
    try b.put("Full\\D.pck", "put in by Setup");
    try hold(a, io, b.p);
    try std.testing.expectEqualStrings("live's", (try b.holds("Full\\A.pck")).?);
    try std.testing.expectEqualStrings("put in by Setup", (try b.holds("Full\\D.pck")).?);
    try std.testing.expect(waiting(a, io, b.p));
    // Once the game's file check on Kaysanrooms is done, what the game has is right.
    try follow(a, io, b.p);
    try std.testing.expectEqualStrings("beta's", (try b.holds("Full\\A.pck")).?);
    try std.testing.expect(!waiting(a, io, b.p));
}

test "heldvoices: without the mark, what the game lacks was taken out" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    for ([_][]const u8{ "Full\\A.pck", "Full\\En\\X.pck" }) |rel| try b.put(rel, rel);
    try hold(a, io, b.p);
    try std.Io.Dir.cwd().deleteFile(io, try b.at("Full\\En\\X.pck"));
    var recorder: Recorder = .init(a, &.{});
    try std.testing.expect(!try begin(a, io, recorder.events(), b.p));
    try std.testing.expect(try b.holds("Full\\En\\X.pck") == null);
    try std.testing.expect(try b.linked("Full\\A.pck"));
    // No voices at all is no language taken out: they all go back.
    try std.Io.Dir.cwd().deleteTree(io, b.game);
    try std.testing.expect(!try begin(a, io, recorder.events(), b.p));
    try std.testing.expect(try b.linked("Full\\A.pck"));
}

test "heldvoices: one file that can't be held doesn't stop the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    for ([_][]const u8{ "Full\\A.pck", "Full\\Jp\\C.pck", "Min\\Minimum.pck" }) |rel| try b.put(rel, rel);
    // A file where the folder Full\Jp of the hold is to be made.
    try liveaudio.writeAt(a, io, b.held, "Full\\Jp", "in the way");
    var recorder: Recorder = .init(a, &.{});
    _ = try begin(a, io, recorder.events(), b.p);
    try std.testing.expect(try b.linked("Full\\A.pck"));
    try std.testing.expect(try b.holds("Min\\Minimum.pck") != null);
    try std.testing.expect(recorder.noted("The voices couldn't all be held ("));
}

test "heldvoices: a file the game made meanwhile is never replaced" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    try b.put("Min\\Minimum.pck", "held one");
    try hold(a, io, b.p);
    try b.put("Min\\Minimum.pck", "the game's own");
    try std.testing.expectError(error.PathAlreadyExists, give(a, io, "Min\\Minimum.pck", try std.fs.path.join(a, &.{ b.held, "Min\\Minimum.pck" }), try b.at("Min\\Minimum.pck")));
    try std.testing.expectEqualStrings("the game's own", try liveaudio.readAt(a, io, b.game, "Min\\Minimum.pck"));
    try std.testing.expect(!exists(io, try b.at("Min\\Minimum.pck.zzzps-part")));
}

test "heldvoices: the watch follows nothing while a clean-up is still expected" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    const now: i64 = 1_800_000_000;
    const persistent = try std.fs.path.join(a, &.{ b.p.data, "Persistent" });
    try b.put("Full\\A.pck", "a");
    try hold(a, io, b.p);
    try std.Io.Dir.cwd().deleteFile(io, try b.at("Full\\A.pck"));
    try b.put("Full\\B.pck", "b");
    // The check looks done, but the game's new record hasn't been seen.
    for ([_]struct { []const u8, i64 }{ .{ "KDelResource", now }, .{ "res_category_launcher", now }, .{ "base_version_hash", now - 1000 } }) |file| {
        try liveaudio.writeAt(a, io, persistent, file[0], "x");
        try liveaudio.setModified(a, io, persistent, file[0], file[1]);
    }
    var watch: Watch = .init(io, b.p, true, now - 5);
    defer watch.deinit();
    watch.look();
    try std.testing.expectEqualStrings("a", (try b.holds("Full\\A.pck")).?);
    try liveaudio.setModified(a, io, persistent, "base_version_hash", now);
    watch.look();
    try std.testing.expectEqual(Back{ .cleared = 1, .back = 1 }, watch.news().?);
    try std.testing.expect(try b.linked("Full\\A.pck") and try b.linked("Full\\B.pck"));
}

test "heldvoices: follow keeps what the game has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    // The first login of all: nothing was held before.
    for ([_][]const u8{ "Full\\A.pck", "Full\\B.pck", "Min\\Minimum.pck" }) |rel| try b.put(rel, rel);
    try follow(a, io, b.p);
    try std.testing.expect(try b.linked("Full\\A.pck"));
    try b.put("Full\\A.pck", "newer");
    try b.put("Full\\E.pck", "new");
    try b.put("Min\\Minimum.pck", "newer minimum");
    try std.Io.Dir.cwd().deleteFile(io, try b.at("Full\\B.pck"));
    try wait(a, io, b.p);
    try follow(a, io, b.p);
    try std.testing.expectEqualStrings("newer", (try b.holds("Full\\A.pck")).?);
    try std.testing.expectEqualStrings("newer minimum", (try b.holds("Min\\Minimum.pck")).?);
    try std.testing.expect(try b.holds("Full\\B.pck") == null);
    try std.testing.expect(try b.linked("Full\\E.pck"));
    try std.testing.expect(!waiting(a, io, b.p));
    // A game with no voices at all isn't one to follow: that would throw everything away.
    try std.Io.Dir.cwd().deleteTree(io, b.game);
    try follow(a, io, b.p);
    try std.testing.expectEqualStrings("newer", (try b.holds("Full\\A.pck")).?);
}

fn noLinks(_: std.mem.Allocator, _: std.Io, _: []const u8) bool {
    return false;
}

test "heldvoices: without hard links nothing is held" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    try b.put("Full\\A.pck", "a");
    try b.put("Min\\Minimum.pck", "min");
    try holdWith(a, io, b.p, false, noLinks);
    try std.testing.expect(!exists(io, b.held));
}

test "heldvoices: delete leaves the game's files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const b = try Bench.make(a, &tmp);
    try b.put("Full\\A.pck", "a");
    try hold(a, io, b.p);
    try win.setReadOnly(a, try b.at("Full\\A.pck"), true);
    defer win.setReadOnly(a, b.at("Full\\A.pck") catch unreachable, false) catch {};
    try delete(a, io, b.p);
    try std.testing.expect(!exists(io, b.held));
    try std.testing.expectEqualStrings("a", try liveaudio.readAt(a, io, b.game, "Full\\A.pck"));
    // Nothing held: nothing to do.
    try delete(a, io, b.p);
}

/// Two voices of 5 and 7 bytes in the game at `folder_`, held.
pub fn pretendHeld(a: std.mem.Allocator, io: std.Io, folder_: []const u8) !liveaudio.Paths {
    const p = try liveaudio.paths(a, folder_, livesetup.beta_exe);
    const game = try gameFolder(a, p);
    try liveaudio.writeAt(a, io, game, "Full\\A.pck", "12345");
    try liveaudio.writeAt(a, io, game, "Full\\Jp\\B.pck", "1234567");
    try hold(a, io, p);
    return p;
}

test "voices delete works on any server and asks first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    // Battle-stats: `voices` alone is refused there, deleting isn't.
    _ = try world.installed();
    var nothing: Recorder = .init(a, &.{});
    try std.testing.expectError(error.Reported, voiceimport.command(world.context(&nothing), "delete"));
    try std.testing.expectEqualStrings("failure: " ++ words.none ++ "\n", nothing.log.written());

    const p = try pretendHeld(a, io, (try world.state()).game.?.folder);
    var no: Recorder = .init(a, &.{.{ .yes_no = false }});
    try voiceimport.command(world.context(&no), "delete");
    try std.testing.expect(no.asked("Delete Kaysanrooms' held voices (12 bytes)? The game downloads them again when you go back to Kaysanrooms. [no]"));
    try std.testing.expect(exists(io, try folder(a, p)));
    var yes: Recorder = .init(a, &.{.{ .yes_no = true }});
    try voiceimport.command(world.context(&yes), "delete");
    try std.testing.expect(yes.saw("success: " ++ words.deleted ++ "\n"));
    try std.testing.expect(!exists(io, try folder(a, p)));
    try std.testing.expect(exists(io, try std.fs.path.join(a, &.{ try gameFolder(a, p), "Full\\A.pck" })));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "voices delete is refused when another window changed the setup while it waited for the lock" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try setup.World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const p = try pretendHeld(a, io, (try world.state()).game.?.folder);
    // Changes state.zon as another ZZZPSTools would, when the lock looks at the programs running.
    const elsewhere = struct {
        fn change(context: *anyopaque) anyerror!void {
            const w: *setup.World = @ptrCast(@alignCast(context));
            var current = try w.state();
            current.active.?.folder = "another-build";
            var root = try std.Io.Dir.cwd().openDir(std.testing.io, w.root, .{});
            defer root.close(std.testing.io);
            try state_mod.save(std.testing.io, root, current);
        }
    };
    world.system.launched_at = 0;
    world.system.game_closes_after = 0;
    world.system.on_game_close = .{ .context = world, .call = elsewhere.change };
    var recorder: Recorder = .init(a, &.{.{ .yes_no = true }});
    try std.testing.expectError(error.Reported, deleteCommand(world.context(&recorder)));
    try std.testing.expect(recorder.saw("failure: What's installed was changed in another ZZZPSTools window while this one waited, so nothing was done. Try again."));
    try std.testing.expect(!recorder.asked("Delete Kaysanrooms' held voices"));
    try std.testing.expect(exists(io, try folder(a, p)));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}
