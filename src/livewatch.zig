//! Live audio through a kick (live-audio-kick spec): the watch that swaps it in after the game's
//! file check, puts the beta's back as soon as the game lets go of its audio or begins another
//! check at its title screen, and swaps it in again after that check. While the player is in the
//! game, it also looks for a voice language added there, or switched to there with the game's own
//! voices put over live's. `System.repeat` calls it on a thread of
//! its own. It says nothing: `run` reads its news.

const std = @import("std");
const liveaudio = @import("liveaudio.zig");
const testing = @import("testing.zig");
const win = @import("win.zig");
const RunState = @import("events.zig").RunState;
const System = @import("system.zig").System;
const Job = @import("system.zig").Job;

/// What the watch did, for `run` to say. Oldest first; good until `deinit`.
pub const News = union(enum) {
    /// Live audio went in. `stayed`: the files that stayed the beta's, as `swapIn` gives them.
    /// `again`: it had been in before. `ms`: since the watch began, or since it was taken out.
    in: struct { stayed: []const []const u8, again: bool, ms: i64 },
    /// It couldn't go in, and won't this session.
    not_in: anyerror,
    /// The player logged in after the check, before it could go in.
    early,
    /// The beta's is back for the game's next check, `ms` after the game was seen to let go of its
    /// audio or to begin that check. `mismatched`: as `putBack` gives it.
    out: struct { ms: i64, mismatched: []const []const u8 },
    /// 5 s after that was seen, these still couldn't be put back (or one line with the reason,
    /// when putting back couldn't be done at all).
    left: []const []const u8,
    /// The player added this voice language in the game while live audio was in (its name, at most
    /// `RunState.Language.max` letters and digits). The rest of its files come with the next check.
    language: []const u8,
    /// The player switched to this voice language in the game while live audio was in, and the game
    /// put its own voices of it over live's (its name, as `language`'s). They're silent until a kick
    /// puts live's back.
    replaced: []const u8,
};

/// The bank the game is asked about, when the live copy has it.
const sfx_bank = "Windows\\Full\\SoundBank_SFX_0.pck";

/// The game's list of its voice languages, in `Persistent`: one to a line, such as `Cn`.
const languages_file = "audio_lang";

const language_names = [_]struct { in_list: []const u8, shown: []const u8 }{
    .{ .in_list = "Cn", .shown = "Chinese" },
    .{ .in_list = "En", .shown = "English" },
    .{ .in_list = "Jp", .shown = "Japanese" },
    .{ .in_list = "Kr", .shown = "Korean" },
};

/// The name shown for a line of the list. Null when it doesn't look like a language.
fn languageName(line: []const u8) ?[]const u8 {
    for (language_names) |one| if (std.mem.eql(u8, line, one.in_list)) return one.shown;
    if (line.len > RunState.Language.max) return null;
    for (line) |letter| if (!std.ascii.isAlphanumeric(letter)) return null;
    return line;
}

const State = enum {
    /// Out, and the player isn't in the game: it goes in after the check.
    out,
    /// Out, and the player is in the game: it waits for them to leave.
    held,
    /// In, at the title screen.
    title,
    /// In, and the player is in the game.
    playing,
    /// The game let go of its audio, or is checking again: the beta's is going back.
    taking,
    /// It doesn't go in any more this session.
    off,
};

/// `job`'s call comes on another thread than the other methods: `lock` covers everything.
pub const Watch = struct {
    io: std.Io,
    system: System,
    p: liveaudio.Paths,
    exe_name: []const u8,
    lock: std.Io.Mutex = .init,
    /// What one call allocates.
    scratch: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    /// What lasts until `deinit`: the news with its texts, `bank`, `programs` and `languages`.
    kept: std.heap.ArenaAllocator = .init(std.heap.page_allocator),
    state: State = .out,
    news: std.ArrayList(News) = .empty,
    /// How many of the news `next` has given.
    given: usize = 0,
    /// Live's files are in the game, or some may be.
    open: bool = false,
    /// It has been in.
    was_in: bool = false,
    /// Seconds since 1970: a check that counts is from then or later.
    since_unix: i64,
    /// When the check was first seen done. This and the times below are `System.now`'s.
    check_seen: ?i64 = null,
    /// When the watch began, or live audio was last taken out.
    out_since: i64,
    /// When the game was last seen to have let go of its audio (its check comes next), or to have
    /// begun another check at the title screen. Null before either.
    check_due: ?i64 = null,
    /// The first file of a check and the one it deletes, as last seen while live audio is in.
    first_file: ?liveaudio.CheckFile = null,
    deleted_file: ?liveaudio.CheckFile = null,
    /// `v` put it in during a check, and that check isn't done yet.
    mid_check: bool = false,
    /// When `playing` looks next.
    next_look: i64 = 0,
    /// The voice languages that were there when live audio went in, or when their list could first be
    /// read after that, and those told since. Null before that.
    languages: ?std.ArrayList([]const u8) = null,
    /// The list as last seen while live audio is in, and when it was first seen changed, until it's
    /// read.
    languages_at: ?liveaudio.CheckFile = null,
    languages_changed: ?i64 = null,
    /// The path under `Audio\` of the file the game is asked about, once it's worked out.
    bank: ?[]const u8 = null,
    /// The programs seen with that file open, by process ID, and whether each is the game.
    programs: std.AutoHashMapUnmanaged(u32, bool) = .empty,

    /// For `System.repeat`.
    pub const every_ms = 100;
    /// How long after the check it goes in (live-audio spec 3.3).
    const after_check_ms = 3000;
    const playing_look_ms = 200;
    /// How long the list of voice languages must stay as it is before it's read. Its time is in
    /// whole seconds, so it can't be less.
    const languages_settle_ms = 1000;
    /// How long files the game still holds are tried again.
    const put_back_ms = 5000;
    /// How long after `check_due` `v` waits for the check to begin.
    const check_wait_ms = 60_000;

    /// `since_unix`: a little before the launch, so the first check is newer. `p` and `exe_name`
    /// must outlive the watch.
    pub fn init(io: std.Io, system: System, p: liveaudio.Paths, exe_name: []const u8, since_unix: i64) Watch {
        return .{ .io = io, .system = system, .p = p, .exe_name = exe_name, .since_unix = since_unix, .out_since = system.now() };
    }

    /// Only once its job has stopped.
    pub fn deinit(self: *Watch) void {
        self.scratch.deinit();
        self.kept.deinit();
    }

    /// For `System.repeat`, every `every_ms`. The watch must stay where it is until it's stopped.
    pub fn job(self: *Watch) Job {
        return .{ .context = self, .call = call };
    }

    fn call(context: *anyopaque) void {
        const self: *Watch = @ptrCast(@alignCast(context));
        self.begin();
        defer self.lock.unlock(self.io);
        self.look() catch {};
    }

    /// `v`: swaps now, unless the game has its audio open, or a check is still to come or under way
    /// (live's files wouldn't pass it). What it did is in the news.
    pub fn putIn(self: *Watch) enum { done, game_has_it, check_first, nothing_to_do } {
        self.begin();
        defer self.lock.unlock(self.io);
        switch (self.state) {
            .out => {
                if (self.gameHasAudio() == true) return .game_has_it;
                if (self.checkToCome()) return .check_first;
                self.swap() catch {};
                return .done;
            },
            // The player was last seen in the game, so "don't know" is no reason to go on.
            .held => return if (self.gameHasAudio() == false) .check_first else .game_has_it,
            .taking => return if (self.checkToCome()) .check_first else .nothing_to_do,
            .title, .playing, .off => return .nothing_to_do,
        }
    }

    /// Whether the game is about to check its files, or is checking them. That can take minutes,
    /// when it downloads something. A start's own first check doesn't count.
    fn checkToCome(self: *Watch) bool {
        // Missing again after a check: that's the next one.
        if (self.check_seen != null) return self.deletedNow();
        const due = self.check_due orelse return false;
        return self.system.now() - due < check_wait_ms or self.deletedNow();
    }

    /// Whether the file is missing that's only missing during a check.
    fn deletedNow(self: *Watch) bool {
        const file = self.checkFile(liveaudio.check_deleted_file) orelse return false;
        return file == .missing;
    }

    fn checkFile(self: *Watch, name: []const u8) ?liveaudio.CheckFile {
        return liveaudio.checkFile(self.scratch.allocator(), self.p, name);
    }

    /// `a` while it's out: it stays out for the rest of the session.
    pub fn cancel(self: *Watch) void {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        switch (self.state) {
            .out, .held => self.state = .off,
            .title, .playing, .taking, .off => {},
        }
    }

    /// Whether live's files are in the game, or some may be.
    pub fn isOpen(self: *Watch) bool {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        return self.open;
    }

    /// The oldest news not given yet.
    pub fn next(self: *Watch) ?News {
        self.lock.lockUncancelable(self.io);
        defer self.lock.unlock(self.io);
        if (self.given == self.news.items.len) return null;
        defer self.given += 1;
        return self.news.items[self.given];
    }

    /// Takes the lock, for something that allocates.
    fn begin(self: *Watch) void {
        self.lock.lockUncancelable(self.io);
        _ = self.scratch.reset(.retain_capacity);
    }

    /// One call of the job. The only error is running out of memory: the next call does it again.
    fn look(self: *Watch) !void {
        switch (self.state) {
            .out => {
                if (self.gameHasAudio() == true) {
                    if (self.check_seen != null) try self.tell(.early);
                    self.state = .held;
                    return;
                }
                // Another check, before it could go in after the last one.
                if (self.check_seen != null and self.deletedNow()) return self.expectCheck(self.system.unixNow());
                self.lookForCheck();
                if (self.check_seen) |seen| if (self.system.now() - seen >= after_check_ms) try self.swap();
            },
            .held => if (self.gameHasAudio() == false) try self.expectCheck(self.system.unixNow()),
            .title => {
                // First, because the game soon compares its files.
                if (self.checksAgain()) |since_unix| return self.expectCheck(since_unix);
                if (self.gameHasAudio() == true) self.state = .playing;
            },
            .playing => {
                const now = self.system.now();
                if (now < self.next_look) return;
                self.next_look = now + playing_look_ms;
                if (self.gameHasAudio() == false) return self.expectCheck(self.system.unixNow());
                try self.lookForLanguage(now);
            },
            .taking => {
                self.lookForCheck();
                try self.takeOut();
            },
            .off => {},
        }
    }

    /// Notes when the check is first seen done.
    fn lookForCheck(self: *Watch) void {
        if (self.check_seen == null and liveaudio.checkDone(self.scratch.allocator(), self.p, self.since_unix)) self.check_seen = self.system.now();
    }

    /// At the title screen: when the game began another check, or null when it hasn't since the last
    /// look.
    fn checksAgain(self: *Watch) ?i64 {
        const first_before = self.first_file;
        const deleted_before = self.deleted_file;
        self.rememberFiles();
        if (self.mid_check) {
            self.lookForCheck();
            self.mid_check = self.check_seen == null;
            return null;
        }
        // The file's own time, because after a slow look or swap the check may be over already.
        if (first_before) |before| if (!std.meta.eql(before, self.first_file.?)) switch (self.first_file.?) {
            .written => |at| return at,
            .missing => {},
        };
        const deleted = if (deleted_before) |before| before == .written and self.deleted_file.? == .missing else false;
        return if (deleted) self.system.unixNow() else null;
    }

    /// Where Windows can't say, what was seen before stays.
    fn rememberFiles(self: *Watch) void {
        self.first_file = self.checkFile(liveaudio.check_first_file) orelse self.first_file;
        self.deleted_file = self.checkFile(liveaudio.check_deleted_file) orelse self.deleted_file;
    }

    /// Tells each voice language added since live audio went in, once its list isn't being written
    /// any more. When none was added or removed, the list was written again after a switch in the game: then
    /// tells whether the game put its own voices over live's.
    fn lookForLanguage(self: *Watch, now: i64) !void {
        const at = self.checkFile(languages_file) orelse return;
        if (self.languages_at == null or !std.meta.eql(self.languages_at.?, at)) {
            self.languages_at = at;
            self.languages_changed = now;
            return;
        }
        const changed = self.languages_changed orelse return;
        if (now - changed < languages_settle_ms) return;
        if (self.readLanguages()) |listed| {
            if (self.languages) |*known| {
                var added = false;
                for (listed) |line| if (!isListed(known.items, line)) {
                    try known.ensureUnusedCapacity(self.kept.allocator(), 1);
                    const copy = try self.kept.allocator().dupe(u8, line);
                    if (languageName(copy)) |name| try self.tell(.{ .language = name });
                    known.appendAssumeCapacity(copy);
                    added = true;
                };
                // A language that left the list was deleted in the game: nothing was put over live's.
                var removed = false;
                var at_index: usize = 0;
                while (at_index < known.items.len) {
                    if (isListed(listed, known.items[at_index])) {
                        at_index += 1;
                    } else {
                        _ = known.orderedRemove(at_index);
                        removed = true;
                    }
                }
                if (!added and !removed) try self.lookForReplaced();
            } else try self.rememberLanguages(listed);
        } else |err| {
            if (err == error.OutOfMemory) return err;
            // Tried again later: the next one added would be taken for one that was there.
            if (self.languages == null) {
                self.languages_changed = now;
                return;
            }
        }
        self.languages_changed = null;
    }

    /// Tells the voice language whose files the game put over live's, when it did. When that can't
    /// be found out, nothing is told.
    fn lookForReplaced(self: *Watch) !void {
        const found = liveaudio.replacedLanguage(self.scratch.allocator(), self.io, self.p) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return,
        };
        const folder = found orelse return;
        if (languageName(try self.kept.allocator().dupe(u8, folder))) |name| try self.tell(.{ .replaced = name });
    }

    fn rememberLanguages(self: *Watch, listed: []const []const u8) !void {
        var known: std.ArrayList([]const u8) = .empty;
        try known.appendSlice(self.kept.allocator(), try self.keep(listed));
        self.languages = known;
    }

    fn isListed(languages: []const []const u8, line: []const u8) bool {
        for (languages) |one| if (std.mem.eql(u8, one, line)) return true;
        return false;
    }

    /// The lines of the game's list of voice languages. It always has one, so an empty list is one
    /// being written.
    fn readLanguages(self: *Watch) ![]const []const u8 {
        const a = self.scratch.allocator();
        const buffer = try a.alloc(u8, 64);
        const text = try win.readSmall(a, self.io, try std.fs.path.join(a, &.{ self.p.data, "Persistent", languages_file }), buffer);
        var listed: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| try listed.append(a, line);
        return if (listed.items.len == 0) error.Empty else listed.items;
    }

    /// Whether a check that hasn't been seen done seems to be under way, by the files remembered.
    fn inCheck(self: *const Watch) bool {
        if (self.check_seen != null) return false;
        if (self.deleted_file) |file| if (file == .missing) return true;
        return if (self.first_file) |file| file.writtenSince(self.since_unix) else false;
    }

    /// The game is about to check its files, or has begun. Only a check from `since_unix` on counts,
    /// and what's live's goes back (after `held`, what an earlier put-back left).
    fn expectCheck(self: *Watch, since_unix: i64) !void {
        self.check_due = self.system.now();
        self.since_unix = since_unix;
        self.check_seen = null;
        self.state = if (self.open) .taking else .out;
        if (self.open) try self.takeOut();
    }

    /// Swaps live audio in.
    fn swap(self: *Watch) !void {
        const a = self.scratch.allocator();
        // Before the swap, so a check begun during it is seen.
        self.first_file = null;
        self.deleted_file = null;
        self.rememberFiles();
        self.mid_check = self.inCheck();
        self.languages = null;
        self.languages_changed = null;
        self.languages_at = self.checkFile(languages_file);
        if (self.readLanguages()) |listed| try self.rememberLanguages(listed) else |_| {
            // `playing` reads it then, also when it hasn't changed.
            self.languages_at = null;
        }
        const stayed = liveaudio.swapIn(a, self.io, self.p) catch |err| {
            // It may have stopped half-way. When that can't be found out either, some may be in.
            self.open = liveaudio.sessionOpen(a, self.io, self.p) catch true;
            try self.tell(.{ .not_in = err });
            self.state = .off;
            return;
        };
        self.open = true;
        try self.tell(.{ .in = .{ .stayed = try self.keep(stayed), .again = self.was_in, .ms = self.system.now() - self.out_since } });
        self.was_in = true;
        self.state = .title;
    }

    /// Puts the beta's audio back, as far as the game lets it. The next call tries the rest again.
    fn takeOut(self: *Watch) !void {
        const a = self.scratch.allocator();
        // When it failed as a whole, the reason stands for the files.
        const back: liveaudio.PutBack = liveaudio.putBack(a, self.io, self.p) catch |err|
            .{ .failed = try a.dupe([]const u8, &.{@errorName(err)}), .mismatched = &.{} };
        const now = self.system.now();
        const ms = now - self.check_due.?;
        if (back.failed.len == 0) {
            try self.tell(.{ .out = .{ .ms = ms, .mismatched = try self.keep(back.mismatched) } });
            self.open = false;
        } else {
            if (ms < put_back_ms) return;
            try self.tell(.{ .left = try self.keep(back.failed) });
        }
        self.out_since = now;
        self.state = .out;
    }

    fn tell(self: *Watch, one: News) !void {
        try self.news.append(self.kept.allocator(), one);
    }

    /// A copy of `names` that's good until `deinit`.
    fn keep(self: *Watch, names: []const []const u8) ![]const []const u8 {
        const copy = try self.kept.allocator().alloc([]const u8, names.len);
        for (names, copy) |name, *one| one.* = try self.kept.allocator().dupe(u8, name);
        return copy;
    }

    /// Whether the game has its audio open, or null when Windows can't say. At the title screen
    /// it doesn't (only `Min\`); while playing it has every other bank open.
    fn gameHasAudio(self: *Watch) ?bool {
        const a = self.scratch.allocator();
        const file = (self.fileToLookAt() catch return null) orelse return null;
        const users = self.system.fileUsers(a, file) catch return null;
        var strangers = false;
        for (users) |id| {
            const is_game = self.programs.get(id) orelse {
                strangers = true;
                continue;
            };
            if (is_game) return true;
        }
        if (!strangers) return false;
        const running = self.system.processes(a) catch return null;
        var found = false;
        for (users) |id| {
            // One that isn't there has ended since.
            const program = win.find(running, id) orelse continue;
            const is_game = std.ascii.eqlIgnoreCase(program.name, self.exe_name);
            // Not remembered, it's looked up again.
            self.programs.put(self.kept.allocator(), id, is_game) catch {};
            if (is_game) found = true;
        }
        return found;
    }

    /// Where the game reads `bank` from now: `Persistent` when it's there. Null when the live copy
    /// has only `Min\` files. The file itself is never opened for this: that could get in the
    /// game's way.
    fn fileToLookAt(self: *Watch) !?[]const u8 {
        const a = self.scratch.allocator();
        if (self.bank == null) self.bank = try self.pickBank();
        const bank = self.bank orelse return null;
        const persistent = try std.fs.path.join(a, &.{ self.p.persistent, bank });
        std.Io.Dir.cwd().access(self.io, persistent, .{}) catch |err| switch (err) {
            error.FileNotFound => return try std.fs.path.join(a, &.{ self.p.streaming, bank }),
            else => |e| return e,
        };
        return persistent;
    }

    /// The live copy's first sound-effects bank, or else its first file that isn't under `Min\`.
    fn pickBank(self: *Watch) !?[]const u8 {
        const a = self.scratch.allocator();
        if (std.Io.Dir.cwd().access(self.io, try std.fs.path.join(a, &.{ self.p.live_sa, sfx_bank }), .{})) |_| return sfx_bank else |_| {}
        for (try liveaudio.filesUnder(a, self.io, self.p.live_sa)) |rel| {
            if (!liveaudio.inPlace(rel)) return try self.kept.allocator().dupe(u8, rel);
        }
        return null;
    }
};

/// A pretend beta and live copy, a fake system whose game was launched at 0, and the watch,
/// called every `every_ms` of the fake clock. `init` it where it stays.
const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    p: liveaudio.Paths,
    fake: testing.FakeSystem,
    watch: Watch,
    held: ?std.os.windows.HANDLE,

    const io = std.testing.io;

    fn init(self: *World) !void {
        self.arena = .init(std.testing.allocator);
        errdefer self.arena.deinit();
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.held = null;
        const a = self.arena.allocator();
        self.p = try liveaudio.pretendBeta(a, io, try liveaudio.tmpPath(a, &self.tmp));
        try liveaudio.pretendLive(a, io, self.p);
        try liveaudio.makeStore(a, io, self.p);
        self.fake = .{ .game_closes_after = null };
        const system = self.fake.system();
        _ = try system.runAsAdmin(a, "remielle.exe", self.p.game);
        self.watch = .init(io, system, self.p, "ZenlessZoneZeroBeta.exe", system.unixNow());
        try system.repeat(self.watch.job(), Watch.every_ms);
    }

    fn deinit(self: *World) void {
        self.fake.system().stopRepeat();
        self.watch.deinit();
        if (self.held) |handle| testing.release(handle);
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// Moves the clock to `ms`. The watch's call at `ms` is done then.
    fn until(self: *World, ms: i64) void {
        self.fake.system().sleep(@intCast(ms - self.fake.clock));
    }

    fn from(context: *anyopaque) *World {
        return @ptrCast(@alignCast(context));
    }

    /// The files `names` in `Persistent`, written `ago` seconds ago.
    fn write(self: *World, names: []const []const u8, ago: i64) !void {
        const a = self.arena.allocator();
        const folder = try std.fs.path.join(a, &.{ self.p.data, "Persistent" });
        for (names) |name| {
            try liveaudio.writeAt(a, io, folder, name, "checked");
            try liveaudio.setModified(a, io, folder, name, self.fake.system().unixNow() - ago);
        }
    }

    /// The files of a check long before the launch.
    fn checkedBefore(self: *World) !void {
        try self.write(&.{ "base_version_hash", "KDelResource", "res_category_launcher" }, 24 * 60 * 60);
    }

    /// A moment: the game's check rewrites its two files, the last it does.
    fn check(context: *anyopaque) anyerror!void {
        try from(context).write(&.{ "KDelResource", "res_category_launcher" }, 0);
    }

    /// A moment: a check with every voice language installed, so the game has no list to write.
    fn checkWithoutList(context: *anyopaque) anyerror!void {
        try from(context).write(&.{"KDelResource"}, 0);
    }

    /// A moment: the first the game does in a check.
    fn checkBegins(context: *anyopaque) anyerror!void {
        try from(context).write(&.{"base_version_hash"}, 0);
    }

    /// A moment: the second, before it compares its files.
    fn checkDeletes(context: *anyopaque) anyerror!void {
        const self = from(context);
        try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(self.arena.allocator(), &.{ self.p.data, "Persistent", "KDelResource" }));
    }

    /// Live audio goes in at 11 s, and the player is in the game from 15 s to 60 s. The game's list
    /// of voice languages holds `languages` from the start.
    fn play(self: *World, languages: []const u8) !void {
        self.fake.audio_open = &.{.{ .from = 15_000, .to = 60_000 }};
        self.fake.moments = try self.arena.allocator().dupe(testing.FakeSystem.Moment, &.{.{ .at = 8_000, .context = self, .call = check }});
        try self.list(languages);
        self.until(16_000);
        _ = try self.expectNews(&.{.in});
    }

    /// The game's list of voice languages, written now.
    fn list(self: *World, text: []const u8) !void {
        const a = self.arena.allocator();
        const folder = try std.fs.path.join(a, &.{ self.p.data, "Persistent" });
        try liveaudio.writeAt(a, io, folder, "audio_lang", text);
        try liveaudio.setModified(a, io, folder, "audio_lang", self.fake.system().unixNow());
    }

    /// The news since the last time are these languages, in this order.
    fn expectLanguages(self: *World, names: []const []const u8) !void {
        const tags = try self.arena.allocator().alloc(std.meta.Tag(News), names.len);
        @memset(tags, .language);
        for (try self.expectNews(tags), names) |one, name| try std.testing.expectEqualStrings(name, one.language);
    }

    /// What the game does to live's English voices after English was picked in the game, as its
    /// download begins: deletes them, and with `own`, its own are there by the time it's done.
    fn gameReplacesEnglish(self: *World, own: bool) !void {
        const a = self.arena.allocator();
        try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(a, &.{ self.p.persistent, liveaudio.en_bank }));
        if (own) try liveaudio.writeAt(a, io, self.p.persistent, liveaudio.en_bank, "the game's english voices");
    }

    /// The news since the last time is that the game put its own `name` voices over live's.
    fn expectReplaced(self: *World, name: []const u8) !void {
        try std.testing.expectEqualStrings(name, (try self.expectNews(&.{.replaced}))[0].replaced);
    }

    /// A moment: the beta's sound-effects bank is held as the game holds it.
    fn hold(context: *anyopaque) anyerror!void {
        const self = from(context);
        const a = self.arena.allocator();
        self.held = try testing.holdLikeGame(a, try std.fs.path.join(a, &.{ self.p.streaming, sfx_bank }));
    }

    /// A moment: and let go of.
    fn letGo(context: *anyopaque) anyerror!void {
        const self = from(context);
        testing.release(self.held.?);
        self.held = null;
    }

    /// The news since the last time, which must be these, in this order.
    fn expectNews(self: *World, expected: []const std.meta.Tag(News)) ![]const News {
        const a = self.arena.allocator();
        var news: std.ArrayList(News) = .empty;
        var tags: std.ArrayList(std.meta.Tag(News)) = .empty;
        while (self.watch.next()) |one| {
            try news.append(a, one);
            try tags.append(a, one);
        }
        try std.testing.expectEqualSlices(std.meta.Tag(News), expected, tags.items);
        return news.items;
    }

    /// `file`, under the game's data folder, is the one last asked about.
    fn expectLookedAt(self: *World, file: []const u8) !void {
        try std.testing.expectEqualStrings(try std.fs.path.join(self.arena.allocator(), &.{ self.p.data, file }), self.fake.looked_at);
    }

    /// The game's audio is the beta's, byte for byte, with nothing of live's left.
    fn expectBeta(self: *World) !void {
        try liveaudio.expectUntouched(self.arena.allocator(), io, self.p);
        try std.testing.expect(!self.watch.isOpen());
    }

    /// The game's audio is live's, all of it.
    fn expectLive(self: *World) !void {
        const a = self.arena.allocator();
        try std.testing.expectEqualStrings(liveaudio.live_sfx, try liveaudio.readAt(a, io, self.p.streaming, sfx_bank));
        try std.testing.expectEqualStrings(liveaudio.live_min, try liveaudio.readAt(a, io, self.p.streaming, liveaudio.min_bank));
        try std.testing.expectEqualStrings("live placeholder", try liveaudio.readAt(a, io, self.p.streaming, liveaudio.live_only));
        try std.testing.expectEqualStrings("live english voices", try liveaudio.readAt(a, io, self.p.persistent, liveaudio.en_bank));
        try std.testing.expect(self.watch.isOpen());
    }
};

test "a kick takes live audio out before the check, and it's back after it" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 50_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
    };
    world.until(10_900);
    try world.expectBeta();
    world.until(11_000);
    try world.expectLive();
    world.until(29_900);
    try world.expectLive();
    world.until(31_700);
    try world.expectBeta();
    world.until(38_000);
    try world.expectLive();

    const news = try world.expectNews(&.{ .in, .out, .in });
    try std.testing.expect(!news[0].in.again);
    try std.testing.expectEqual(@as(i64, 11_000), news[0].in.ms);
    try std.testing.expectEqual(@as(usize, 0), news[0].in.stayed.len);
    try std.testing.expect(news[1].out.ms <= 300);
    try std.testing.expectEqual(@as(usize, 0), news[1].out.mismatched.len);
    try std.testing.expect(news[2].in.again);
    // In at 34_800, out at 30_000 to 30_300.
    try std.testing.expect(news[2].in.ms >= 4_500 and news[2].in.ms <= 4_800);

    // The next kick, or the game closing.
    world.until(50_300);
    try world.expectBeta();
    _ = try world.expectNews(&.{.out});
}

test "a check with no res_category_launcher (every voice language installed) puts it back" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 50_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.checkWithoutList },
        .{ .at = 31_800, .context = &world, .call = World.checkWithoutList },
    };
    world.until(11_000);
    try world.expectLive();
    world.until(31_700);
    try world.expectBeta();
    world.until(38_000);
    try world.expectLive();
    _ = try world.expectNews(&.{ .in, .out, .in });
}

test "three kicks in a row, each with its own check" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 40_000, .to = 50_000 }, .{ .from = 60_000, .to = 70_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
        .{ .at = 51_800, .context = &world, .call = World.check },
        .{ .at = 71_800, .context = &world, .call = World.check },
    };
    for ([_]i64{ 31_700, 51_700, 71_700 }) |before_check| {
        world.until(before_check);
        try world.expectBeta();
        world.until(before_check + 4_000);
        try world.expectLive();
    }
    const news = try world.expectNews(&.{ .in, .out, .in, .out, .in, .out, .in });
    for (news, 0..) |one, i| if (one == .in) try std.testing.expectEqual(i != 0, one.in.again);

    const a = world.arena.allocator();
    try std.testing.expectEqual(@as(usize, 0), (try liveaudio.putBack(a, World.io, world.p)).failed.len);
    try liveaudio.expectUntouched(a, World.io, world.p);
}

test "only the game counts" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.others = &.{ .{ .pid = 999, .name = "MsMpEng.exe" }, .{ .pid = 998, .name = "SearchIndexer.exe" } };
    world.fake.other_users = &.{999};
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(12_000);
    try world.expectLive();
    // One more opens it at the title screen: that's no login.
    world.fake.other_users = &.{ 999, 998 };
    world.until(16_000);
    try world.expectLive();
    // All three are known by now, so the list of programs isn't needed again.
    world.fake.processes_fail = true;
    world.until(29_900);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
    world.until(30_300);
    try world.expectBeta();
    _ = try world.expectNews(&.{.out});
}

test "the file the game reads is the one looked at" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const io = World.io;
    world.until(100);
    try world.expectLookedAt("StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck");
    // The game keeps its own in Persistent, and reads that one.
    try liveaudio.writeAt(a, io, world.p.persistent, sfx_bank, "beta sound effects, newer");
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.until(11_100);
    try world.expectLookedAt("Persistent\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck");
    world.until(30_400);
    try world.expectLookedAt("Persistent\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck");
    _ = try world.expectNews(&.{ .in, .out });
    try std.testing.expectEqualStrings("beta sound effects, newer", try liveaudio.readAt(a, io, world.p.persistent, sfx_bank));
}

test "without that bank in the live copy, another one outside Min is looked at" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const live_bank = try std.fs.path.join(a, &.{ world.p.live_sa, sfx_bank });
    try std.Io.Dir.cwd().deleteFile(World.io, live_bank);
    try liveaudio.writeAt(a, World.io, world.p.live_sa, "Windows\\Full\\SoundBank_SFX_7.pck", "live sound effects, part 7");
    world.until(100);
    try world.expectLookedAt("StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_7.pck");
}

test "no check, no swap" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    // The files this check writes are there after the kick too, and don't count.
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(30 * 60 * 1000);
    try world.expectBeta();
    _ = try world.expectNews(&.{ .in, .out });
}

test "files let go of late are still put back" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 30_000, .context = &world, .call = World.hold },
        .{ .at = 30_500, .context = &world, .call = World.letGo },
    };
    world.until(30_400);
    const a = world.arena.allocator();
    // What could go back is back already.
    try std.testing.expectEqualStrings(liveaudio.live_sfx, try liveaudio.readAt(a, World.io, world.p.streaming, sfx_bank));
    try std.testing.expectEqualStrings("beta english voices", try liveaudio.readAt(a, World.io, world.p.persistent, liveaudio.en_bank));
    try std.testing.expect(world.watch.isOpen());
    _ = try world.expectNews(&.{.in});
    world.until(30_500);
    try world.expectBeta();
    world.until(40_000);
    const news = try world.expectNews(&.{.out});
    try std.testing.expect(news[0].out.ms >= 200 and news[0].out.ms <= 500);
}

test "a file that can't be put back in time is named" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 45_000, .to = 50_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 30_000, .context = &world, .call = World.hold },
        .{ .at = 37_000, .context = &world, .call = World.letGo },
        .{ .at = 40_000, .context = &world, .call = World.check },
    };
    world.until(34_900);
    _ = try world.expectNews(&.{.in});
    world.until(39_900);
    try std.testing.expect(world.watch.isOpen());
    const left = try world.expectNews(&.{.left});
    world.until(42_900);
    try std.testing.expect(world.watch.isOpen());
    world.until(43_000);
    try world.expectLive();
    const in = try world.expectNews(&.{.in});
    try std.testing.expect(in[0].in.again);
    world.until(50_300);
    try world.expectBeta();
    _ = try world.expectNews(&.{.out});
    // The name is still good, long after the call that found it.
    try std.testing.expectEqual(@as(usize, 1), left[0].left.len);
    try std.testing.expectEqualStrings("StreamingAssets\\" ++ sfx_bank, left[0].left[0]);
}

test "a check during the put-back counts, and it goes in 3 s after it" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 30_000, .context = &world, .call = World.hold },
        .{ .at = 31_800, .context = &world, .call = World.check },
        .{ .at = 34_000, .context = &world, .call = World.letGo },
    };
    world.until(31_700);
    try std.testing.expectEqual(.check_first, world.watch.putIn());
    world.until(33_900);
    try std.testing.expectEqual(.nothing_to_do, world.watch.putIn());
    try std.testing.expect(world.watch.isOpen());
    world.until(34_700);
    try world.expectBeta();
    _ = try world.expectNews(&.{ .in, .out });
    world.until(34_900);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
}

test "a check during a put-back that leaves a file counts too" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 30_000, .context = &world, .call = World.hold },
        .{ .at = 31_800, .context = &world, .call = World.check },
    };
    world.until(34_900);
    _ = try world.expectNews(&.{.in});
    // Over at 35 s, which is 3 s after the check already.
    world.until(35_400);
    try world.expectLive();
    _ = try world.expectNews(&.{ .left, .in });
}

test "what was left goes back at the next kick, after an early login too" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 36_000, .to = 45_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 30_000, .context = &world, .call = World.hold },
        .{ .at = 35_500, .context = &world, .call = World.check },
        .{ .at = 46_800, .context = &world, .call = World.check },
        .{ .at = 48_000, .context = &world, .call = World.letGo },
    };
    world.until(44_900);
    try std.testing.expect(world.watch.isOpen());
    _ = try world.expectNews(&.{ .in, .left, .early });
    // It has 5 s of its own again.
    world.until(48_000);
    try world.expectBeta();
    const out = try world.expectNews(&.{.out});
    try std.testing.expectEqual(@as(i64, 3_000), out[0].out.ms);
    world.until(49_700);
    try world.expectBeta();
    world.until(49_900);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
}

test "a put-back that fails as a whole ends after 5 s too" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const cwd = std.Io.Dir.cwd();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(20_000);
    // The session can't be read.
    try cwd.deleteFile(World.io, world.p.session);
    try cwd.createDirPath(World.io, world.p.session);
    world.until(34_900);
    _ = try world.expectNews(&.{.in});
    world.until(60_000);
    const news = try world.expectNews(&.{.left});
    try std.testing.expectEqual(@as(usize, 1), news[0].left.len);
    try std.testing.expect(world.watch.isOpen());
}

test "a file that stays the beta's is named" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 10_000, .context = &world, .call = World.hold },
        .{ .at = 12_000, .context = &world, .call = World.letGo },
    };
    world.until(40_000);
    try world.expectBeta();
    const news = try world.expectNews(&.{ .in, .out });
    try std.testing.expectEqual(@as(usize, 1), news[0].in.stayed.len);
    try std.testing.expect(std.mem.startsWith(u8, news[0].in.stayed[0], "StreamingAssets\\" ++ sfx_bank ++ ": "));
}

test "logging in before it's back leaves the beta's audio alone" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 9_000, .to = 20_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 21_800, .context = &world, .call = World.check },
    };
    world.until(19_900);
    try world.expectBeta();
    _ = try world.expectNews(&.{.early});
    world.until(24_700);
    try world.expectBeta();
    world.until(24_900);
    try world.expectLive();
    const news = try world.expectNews(&.{.in});
    try std.testing.expect(!news[0].in.again);
}

test "logging in before the check was seen says nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 6_000, .to = 7_000 }};
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(10_900);
    try world.expectBeta();
    _ = try world.expectNews(&.{});
    world.until(11_000);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
}

test "v swaps at once, but not under the game" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    // The game opens its audio between two calls of the watch, so the first `v` is there first.
    world.fake.audio_open = &.{.{ .from = 6_050, .to = 20_000 }};
    for ([_]i64{ 6_070, 10_000 }) |ms| {
        world.until(ms);
        try std.testing.expectEqual(.game_has_it, world.watch.putIn());
        try world.expectBeta();
    }
    _ = try world.expectNews(&.{});
}

test "v before the first login doesn't wait for the check, or for Windows to say" {
    for ([_]bool{ false, true }) |fails| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        world.fake.file_users_fail = fails;
        world.until(6_000);
        try std.testing.expectEqual(.done, world.watch.putIn());
        try world.expectLive();
        _ = try world.expectNews(&.{.in});
        try std.testing.expectEqual(.nothing_to_do, world.watch.putIn());
        world.until(60_000);
        try world.expectLive();
        _ = try world.expectNews(&.{});
    }
}

test "v while the player was last seen in the game needs a clear no" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 6_000, .to = 20_050 }};
    world.until(7_000);
    world.fake.file_users_fail = true;
    try std.testing.expectEqual(.game_has_it, world.watch.putIn());
    world.fake.file_users_fail = false;
    // Another program has it, and which one isn't known.
    world.until(20_070);
    world.fake.other_users = &.{999};
    world.fake.processes_fail = true;
    try std.testing.expectEqual(.game_has_it, world.watch.putIn());
    try world.expectBeta();
    _ = try world.expectNews(&.{});
}

test "v between a kick and its check changes nothing, and after the check it swaps" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
    };
    for ([_]i64{ 30_300, 31_700 }) |ms| {
        world.until(ms);
        try std.testing.expectEqual(.check_first, world.watch.putIn());
        try world.expectBeta();
    }
    _ = try world.expectNews(&.{ .in, .out });
    world.until(32_500);
    try std.testing.expectEqual(.done, world.watch.putIn());
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
}

test "v swaps 60 s after a kick that no check followed" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(89_900);
    try std.testing.expectEqual(.check_first, world.watch.putIn());
    try world.expectBeta();
    world.until(90_300);
    try std.testing.expectEqual(.done, world.watch.putIn());
    try world.expectLive();
    _ = try world.expectNews(&.{ .in, .out, .in });
}

test "v after an early login and a kick waits for the check too" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 9_000, .to = 20_050 }};
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    // Before the watch has seen the game let go, and after.
    for ([_]i64{ 20_070, 20_300 }) |ms| {
        world.until(ms);
        try std.testing.expectEqual(.check_first, world.watch.putIn());
        try world.expectBeta();
    }
    _ = try world.expectNews(&.{.early});
}

test "a check begun at the title screen takes live audio out, and it's back after it" {
    // Either sign does on its own.
    for ([_]*const fn (*anyopaque) anyerror!void{ World.checkBegins, World.checkDeletes }) |sign| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        try world.checkedBefore();
        world.fake.moments = &.{
            .{ .at = 5_000, .context = &world, .call = World.checkBegins },
            .{ .at = 8_000, .context = &world, .call = World.check },
            .{ .at = 20_050, .context = &world, .call = sign },
            .{ .at = 21_800, .context = &world, .call = World.check },
            // And the next one, for another language.
            .{ .at = 40_050, .context = &world, .call = sign },
            .{ .at = 41_800, .context = &world, .call = World.check },
        };
        world.until(20_000);
        try world.expectLive();
        _ = try world.expectNews(&.{.in});
        for ([_]i64{ 20_100, 40_100 }) |next_look| {
            world.until(next_look);
            try world.expectBeta();
            world.until(next_look + 4_600);
            try world.expectBeta();
            world.until(next_look + 4_800);
            try world.expectLive();
            const news = try world.expectNews(&.{ .out, .in });
            try std.testing.expectEqual(@as(i64, 0), news[0].out.ms);
            try std.testing.expect(news[1].in.again);
        }
        world.until(10 * 60_000);
        try world.expectLive();
        _ = try world.expectNews(&.{});
    }
}

test "a check that's over before its first sign is seen counts" {
    // While it goes in, and at the title screen.
    for ([_]i64{ 11_000, 20_000 }) |last_look| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        try world.checkedBefore();
        world.fake.moments = &.{
            .{ .at = 5_000, .context = &world, .call = World.checkBegins },
            .{ .at = 8_000, .context = &world, .call = World.check },
            .{ .at = last_look + 50, .context = &world, .call = World.checkBegins },
            .{ .at = last_look + 1_250, .context = &world, .call = World.checkDeletes },
            .{ .at = last_look + 1_850, .context = &world, .call = World.check },
        };
        world.until(last_look);
        try world.expectLive();
        // That look takes 4 s.
        world.fake.job_next = last_look + 4_000;
        world.until(last_look + 4_000);
        try world.expectBeta();
        _ = try world.expectNews(&.{ .in, .out });
        world.until(last_look + 7_000);
        try world.expectBeta();
        world.until(last_look + 7_100);
        try world.expectLive();
        _ = try world.expectNews(&.{.in});
        world.until(60_000);
        try world.expectLive();
        _ = try world.expectNews(&.{});
    }
}

test "a check begun just before live audio goes in is seen by the file it deletes" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.moments = &.{
        .{ .at = 5_000, .context = &world, .call = World.checkBegins },
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 10_950, .context = &world, .call = World.checkBegins },
        .{ .at = 11_050, .context = &world, .call = World.checkDeletes },
        .{ .at = 11_650, .context = &world, .call = World.check },
    };
    world.until(11_000);
    try world.expectLive();
    world.until(11_100);
    try world.expectBeta();
    world.until(14_600);
    try world.expectBeta();
    world.until(14_700);
    try world.expectLive();
    _ = try world.expectNews(&.{ .in, .out, .in });
}

test "live audio and v wait for a download of several minutes" {
    // In a check at the title screen before the first login, and in one after a kick.
    for ([_][]const testing.FakeSystem.Span{ &.{}, &.{.{ .from = 15_000, .to = 19_500 }} }) |audio_open| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        try world.checkedBefore();
        world.fake.audio_open = audio_open;
        world.fake.moments = &.{
            .{ .at = 5_000, .context = &world, .call = World.checkBegins },
            .{ .at = 8_000, .context = &world, .call = World.check },
            .{ .at = 20_000, .context = &world, .call = World.checkBegins },
            .{ .at = 21_200, .context = &world, .call = World.checkDeletes },
            .{ .at = 320_000, .context = &world, .call = World.check },
        };
        world.until(20_100);
        _ = try world.expectNews(&.{ .in, .out });
        for ([_]i64{ 22_000, 110_000, 319_000 }) |ms| {
            world.until(ms);
            try std.testing.expectEqual(.check_first, world.watch.putIn());
            try world.expectBeta();
        }
        world.until(322_900);
        try world.expectBeta();
        _ = try world.expectNews(&.{});
        world.until(323_000);
        try world.expectLive();
        _ = try world.expectNews(&.{.in});
    }
}

test "nothing happens at the title screen while the check's files stay as they are" {
    // Both there, one never there, and neither (`v` put it in).
    for ([_][]const []const u8{ &.{ "base_version_hash", "KDelResource", "res_category_launcher" }, &.{ "KDelResource", "res_category_launcher" }, &.{} }) |names| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        try world.write(names, 0);
        world.until(3_200);
        if (names.len == 0) try std.testing.expectEqual(.done, world.watch.putIn());
        try world.expectLive();
        world.until(10 * 60_000);
        try world.expectLive();
        _ = try world.expectNews(&.{.in});
    }
}

test "the check's files changing while playing means nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 18_000, .context = &world, .call = World.checkBegins },
        .{ .at = 19_000, .context = &world, .call = World.checkDeletes },
        .{ .at = 31_800, .context = &world, .call = World.check },
    };
    world.until(29_900);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
    world.until(60_000);
    try world.expectLive();
    _ = try world.expectNews(&.{ .out, .in });
}

test "v during a check isn't undone by that check, only by the next" {
    // The first start ever, with none of the files there yet, and a later one.
    for ([_]bool{ true, false }) |first| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        if (!first) try world.checkedBefore();
        world.fake.moments = &.{
            .{ .at = 5_000, .context = &world, .call = World.checkBegins },
            .{ .at = 6_200, .context = &world, .call = if (first) World.checkBegins else World.checkDeletes },
            .{ .at = 6_800, .context = &world, .call = World.check },
            .{ .at = 20_000, .context = &world, .call = World.checkBegins },
            .{ .at = 21_800, .context = &world, .call = World.check },
        };
        world.until(if (first) 4_000 else 5_500);
        try std.testing.expectEqual(.done, world.watch.putIn());
        world.until(19_900);
        try world.expectLive();
        _ = try world.expectNews(&.{.in});
        world.until(20_000);
        try world.expectBeta();
        world.until(30_000);
        try world.expectLive();
        _ = try world.expectNews(&.{ .out, .in });
    }
}

test "v before a check has begun is undone for it" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.moments = &.{
        .{ .at = 5_000, .context = &world, .call = World.checkBegins },
        .{ .at = 6_800, .context = &world, .call = World.check },
    };
    world.until(4_000);
    try std.testing.expectEqual(.done, world.watch.putIn());
    try world.expectLive();
    world.until(9_700);
    try world.expectBeta();
    world.until(9_800);
    try world.expectLive();
    _ = try world.expectNews(&.{ .in, .out, .in });
}

test "another check before it could go in after the last one is waited for too" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 9_500, .context = &world, .call = World.checkBegins },
        .{ .at = 10_720, .context = &world, .call = World.checkDeletes },
        .{ .at = 100_000, .context = &world, .call = World.check },
    };
    // Before the watch has seen it, and long after.
    for ([_]i64{ 10_750, 99_000 }) |ms| {
        world.until(ms);
        try std.testing.expectEqual(.check_first, world.watch.putIn());
        try world.expectBeta();
    }
    world.until(102_900);
    try world.expectBeta();
    world.until(103_000);
    try world.expectLive();
    const news = try world.expectNews(&.{.in});
    try std.testing.expect(!news[0].in.again);
}

test "a moment in which Windows can't say how the check's files are changes nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 20_000, .context = &world, .call = World.checkBegins },
    };
    const data = world.watch.p.data;
    // No path can have these in it.
    const bad = "<>";
    // While it goes in, and at the title screen.
    world.until(9_000);
    world.watch.p.data = bad;
    world.until(12_000);
    try world.expectLive();
    world.watch.p.data = data;
    world.until(15_000);
    world.watch.p.data = bad;
    world.until(20_500);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
    // What happened in the meantime is seen then.
    world.watch.p.data = data;
    world.until(20_600);
    try world.expectBeta();
    _ = try world.expectNews(&.{.out});
}

test "cancelled, it stays out" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(1_000);
    world.watch.cancel();
    world.until(60_000);
    try std.testing.expectEqual(.nothing_to_do, world.watch.putIn());
    try world.expectBeta();
    _ = try world.expectNews(&.{});
}

test "cancelling while it's in changes nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
    };
    world.until(16_000);
    world.watch.cancel();
    world.until(38_000);
    try world.expectLive();
    _ = try world.expectNews(&.{ .in, .out, .in });
}

test "cancelled with a file of live's left, some may still be in" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 30_000, .context = &world, .call = World.hold },
    };
    world.until(36_000);
    _ = try world.expectNews(&.{ .in, .left });
    world.watch.cancel();
    try std.testing.expect(world.watch.isOpen());
    try std.testing.expectEqual(.nothing_to_do, world.watch.putIn());
}

test "when Windows can't say who has the file, live audio still goes in and nothing is taken out" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.file_users_fail = true;
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 30_000 }};
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
    };
    world.until(60_000);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
}

test "a moment in which Windows can't say changes nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 6_000, .to = 13_000 }, .{ .from = 18_000, .to = 30_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 14_000, .context = &world, .call = World.check },
    };
    // Logged in before the check: nothing goes in under the player.
    world.until(6_500);
    world.fake.file_users_fail = true;
    world.until(12_000);
    try world.expectBeta();
    world.fake.file_users_fail = false;
    world.until(17_000);
    try world.expectLive();
    // The same while playing.
    world.until(20_000);
    world.fake.file_users_fail = true;
    world.until(21_000);
    world.fake.file_users_fail = false;
    // The game lets go while another program has the file, and which one isn't known yet.
    world.until(29_900);
    world.fake.other_users = &.{999};
    world.fake.processes_fail = true;
    world.until(31_000);
    try world.expectLive();
    _ = try world.expectNews(&.{.in});
    world.fake.others = &.{.{ .pid = 999, .name = "MsMpEng.exe" }};
    world.fake.processes_fail = false;
    world.until(31_300);
    try world.expectBeta();
    _ = try world.expectNews(&.{.out});
}

test "a swap that fails isn't tried again" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    try cwd.deleteTree(World.io, world.p.store);
    try cwd.writeFile(World.io, .{ .sub_path = world.p.store, .data = "not a folder" });
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(60_000);
    _ = try world.expectNews(&.{.not_in});
    try std.testing.expect(!world.watch.isOpen());
    try std.testing.expectEqual(.nothing_to_do, world.watch.putIn());
    _ = try world.expectNews(&.{});
    try std.testing.expectEqualStrings("beta sound effects", try liveaudio.readAt(a, World.io, world.p.streaming, sfx_bank));
}

test "a swap that fails with some of live's files in the game says so" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const cwd = std.Io.Dir.cwd();
    // As a swap stopped half-way leaves it: the bank is live's, and the rest can't be read.
    const at = try std.fs.path.join(a, &.{ world.p.streaming, sfx_bank });
    try cwd.deleteFile(World.io, at);
    try win.hardLink(a, try std.fs.path.join(a, &.{ world.p.live_sa, sfx_bank }), at);
    try cwd.deleteTree(World.io, world.p.live_pers);
    try cwd.writeFile(World.io, .{ .sub_path = world.p.live_pers, .data = "not a folder" });
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(60_000);
    _ = try world.expectNews(&.{.not_in});
    try std.testing.expect(world.watch.isOpen());
}

test "a voice language added while playing is told once" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.play("Cn\r\n");
    world.until(20_050);
    try world.list("Cn\r\nEn\r\n");
    world.until(21_000);
    try world.expectLanguages(&.{});
    world.until(21_600);
    try world.expectLanguages(&.{"English"});
    // The same ones written again, and one of them picked again, with the lines ended otherwise.
    for ([_][]const u8{ "Cn\r\nEn\r\n", "\nEn\n\nCn" }, [_]i64{ 25_050, 30_050 }) |text, at| {
        world.until(at);
        try world.list(text);
        world.until(at + 4_000);
        try world.expectLanguages(&.{});
    }
    // Two at once, and one of them known.
    world.until(40_050);
    try world.list("Cn\nEn\nJp\nKr\n");
    world.until(50_000);
    try world.expectLanguages(&.{ "Japanese", "Korean" });
    try world.expectLive();
}

test "a voice language is named, and an odd name isn't told" {
    const cases = [_]struct { in_list: []const u8, shown: ?[]const u8 }{
        .{ .in_list = "Cn", .shown = "Chinese" },
        .{ .in_list = "En", .shown = "English" },
        .{ .in_list = "Jp", .shown = "Japanese" },
        .{ .in_list = "Kr", .shown = "Korean" },
        .{ .in_list = "Fr", .shown = "Fr" },
        .{ .in_list = "Abcdef12", .shown = "Abcdef12" },
        .{ .in_list = "Abcdef123", .shown = null },
        .{ .in_list = "<b>", .shown = null },
        .{ .in_list = "F r", .shown = null },
        .{ .in_list = "\xc3\xa9", .shown = null },
        .{ .in_list = "a\x00", .shown = null },
    };
    for (cases) |case| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        try world.play("Xx\n");
        world.until(20_050);
        try world.list(try std.fmt.allocPrint(world.arena.allocator(), "Xx\n{s}\n", .{case.in_list}));
        world.until(30_000);
        try world.expectLanguages(if (case.shown) |name| &.{name} else &.{});
    }
}

test "the list of voice languages is read once it's no longer being written" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.play("Cn\n");
    // Two of them within a second have the same time.
    for ([_]i64{ 20_050, 20_950, 21_050, 22_050, 22_950 }, [_][]const u8{ "Cn\nE", "Cn\nJ", "Cn\nK", "Cn\nE", "Cn\nEn\n" }) |at, text| {
        world.until(at);
        try std.testing.expectEqualStrings("", if (world.watch.next()) |_| "told too early" else "");
        try world.list(text);
    }
    world.until(30_000);
    try world.expectLanguages(&.{"English"});
}

test "without a list of voice languages to compare with, nothing is told" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{.{ .from = 15_000, .to = 60_000 }};
    world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
    world.until(20_050);
    _ = try world.expectNews(&.{.in});
    try world.list("Cn\nEn\n");
    world.until(25_050);
    try world.expectLanguages(&.{});
    // From then on there is one.
    try world.list("Cn\nEn\nJp\n");
    world.until(30_000);
    try world.expectLanguages(&.{"Japanese"});
}

test "a list of voice languages that's empty as live audio goes in isn't one to compare with" {
    // Filled within the same second, at the title screen, and only while playing.
    for ([_]i64{ 11_350, 12_050, 20_050 }) |filled_at| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        world.fake.audio_open = &.{.{ .from = 15_000, .to = 60_000 }};
        world.fake.moments = &.{.{ .at = 8_200, .context = &world, .call = World.check }};
        world.until(11_150);
        try world.list("");
        world.until(filled_at);
        try world.list("Cn\nEn\n");
        world.until(25_050);
        _ = try world.expectNews(&.{.in});
        try world.list("Cn\nEn\nJp\n");
        world.until(30_000);
        try world.expectLanguages(&.{"Japanese"});
    }
}

test "a list of voice languages that can't be read as live audio goes in is read while playing" {
    // Let go of before the login, and a while after it.
    for ([_]i64{ 13_000, 18_050 }) |let_go_at| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        world.fake.audio_open = &.{.{ .from = 15_000, .to = 60_000 }};
        world.fake.moments = &.{.{ .at = 8_000, .context = &world, .call = World.check }};
        try world.list("Cn\n");
        world.until(10_950);
        {
            const held = try testing.holdOpen(world.arena.allocator(), try std.fs.path.join(world.arena.allocator(), &.{ world.p.data, "Persistent", "audio_lang" }));
            defer testing.release(held);
            world.until(let_go_at);
        }
        world.until(20_050);
        _ = try world.expectNews(&.{.in});
        try world.list("Cn\nEn\n");
        world.until(25_000);
        try world.expectLanguages(&.{"English"});
    }
}

test "a voice language picked at the title screen isn't told" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.audio_open = &.{.{ .from = 40_000, .to = 60_000 }};
    world.fake.moments = &.{
        .{ .at = 5_000, .context = &world, .call = World.checkBegins },
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 20_050, .context = &world, .call = World.checkBegins },
        .{ .at = 21_250, .context = &world, .call = World.checkDeletes },
        .{ .at = 30_000, .context = &world, .call = World.check },
    };
    try world.list("Cn\n");
    world.until(20_000);
    try world.expectLive();
    try world.list("Cn\nEn\n");
    world.until(45_050);
    try world.expectLive();
    _ = try world.expectNews(&.{ .in, .out, .in });
    // It's one of those there now.
    try world.list("Cn\nEn\nJp\n");
    world.until(50_000);
    try world.expectLanguages(&.{"Japanese"});
}

test "a list of voice languages that can't be read tells nothing" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    const path = try std.fs.path.join(a, &.{ world.p.data, "Persistent", "audio_lang" });
    try world.play("Cn\n");
    // Another program has it for itself.
    world.until(20_050);
    try world.list("Cn\nEn\n");
    const held = try testing.holdOpen(a, path);
    world.until(23_000);
    testing.release(held);
    world.until(25_050);
    try world.expectLanguages(&.{});
    // Too long to be it.
    try world.list("Cn\nEn\n" ++ &@as([100]u8, @splat('\n')));
    world.until(30_050);
    try world.expectLanguages(&.{});
    // Gone, and there again as it was.
    try std.Io.Dir.cwd().deleteFile(World.io, path);
    world.until(35_050);
    try world.list("Cn\n");
    world.until(40_050);
    try world.expectLanguages(&.{});
    // What was missed meanwhile is told once it can be read.
    try world.list("Cn\nEn\n");
    world.until(45_000);
    try world.expectLanguages(&.{"English"});
}

test "a game that lets others read its list of voice languages isn't in the way" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    try world.play("Cn\n");
    world.until(20_050);
    try world.list("Cn\nEn\n");
    const held = try testing.holdLikeGame(a, try std.fs.path.join(a, &.{ world.p.data, "Persistent", "audio_lang" }));
    defer testing.release(held);
    world.until(25_000);
    try world.expectLanguages(&.{"English"});
}

test "a voice language that comes while live audio is out isn't told" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 32_500, .to = 45_000 }, .{ .from = 60_000, .to = 90_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
        .{ .at = 46_800, .context = &world, .call = World.check },
    };
    try world.list("Cn\n");
    // At the title screen, and in the game after logging in too early.
    world.until(31_000);
    try world.list("Cn\nEn\n");
    world.until(40_050);
    try world.list("Cn\nEn\nJp\n");
    world.until(70_050);
    _ = try world.expectNews(&.{ .in, .out, .early, .in });
    try world.list("Cn\nEn\nJp\nKr\n");
    world.until(80_000);
    try world.expectLanguages(&.{"Korean"});
}

test "voices the game put over live's after a switch in the game are told once" {
    // Live's files deleted, or the game's own there already, when the game writes its list again.
    for ([_]bool{ false, true }) |own| {
        var world: World = undefined;
        try world.init();
        defer world.deinit();
        try world.play("Cn\nEn\n");
        // A switch to a language whose files are all still live's.
        world.until(20_050);
        try world.list("Cn\nEn\n");
        world.until(25_000);
        _ = try world.expectNews(&.{});
        // A switch that makes the game download its own: the list comes about a minute later.
        try world.gameReplacesEnglish(own);
        world.until(27_050);
        _ = try world.expectNews(&.{});
        try world.list("Cn\nEn\n");
        world.until(30_000);
        try world.expectReplaced("English");
        world.until(45_000);
        _ = try world.expectNews(&.{});
    }
}

test "a voice language removed in the game isn't a switch" {
    // The game deletes the voices of a pack the player deletes, and writes its list without it.
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.play("Cn\nEn\n");
    world.until(25_000);
    try world.gameReplacesEnglish(false);
    try world.list("Cn\n");
    world.until(30_000);
    _ = try world.expectNews(&.{});
    world.until(45_000);
    _ = try world.expectNews(&.{});
}

test "a voice language added while live's files are gone is told as added only" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.play("Cn\n");
    world.until(20_050);
    try world.gameReplacesEnglish(false);
    try world.list("Cn\nEn\n");
    world.until(25_000);
    try world.expectLanguages(&.{"English"});
    world.until(35_000);
    _ = try world.expectNews(&.{});
}

test "a list of voice languages that can't be read tells nothing about voices put over live's" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    const a = world.arena.allocator();
    try world.play("Cn\nEn\n");
    world.until(20_050);
    try world.gameReplacesEnglish(false);
    try world.list("Cn\nEn\n");
    const held = try testing.holdOpen(a, try std.fs.path.join(a, &.{ world.p.data, "Persistent", "audio_lang" }));
    world.until(23_000);
    testing.release(held);
    world.until(26_000);
    _ = try world.expectNews(&.{});
}

test "voices switched at the title screen aren't told: the check after it puts live's back" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    try world.checkedBefore();
    world.fake.audio_open = &.{.{ .from = 40_000, .to = 60_000 }};
    world.fake.moments = &.{
        .{ .at = 5_000, .context = &world, .call = World.checkBegins },
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 20_100, .context = &world, .call = World.checkBegins },
        .{ .at = 21_250, .context = &world, .call = World.checkDeletes },
        .{ .at = 30_000, .context = &world, .call = World.check },
    };
    try world.list("Cn\nEn\n");
    world.until(20_050);
    try world.gameReplacesEnglish(false);
    try world.list("Cn\nEn\n");
    world.until(39_950);
    _ = try world.expectNews(&.{ .in, .out, .in });
    // In the game, with live's files all back.
    world.until(50_000);
    _ = try world.expectNews(&.{});
    try world.expectLive();
}

test "voices put over live's while live audio is out aren't told" {
    var world: World = undefined;
    try world.init();
    defer world.deinit();
    world.fake.audio_open = &.{ .{ .from = 15_000, .to = 30_000 }, .{ .from = 32_500, .to = 45_000 }, .{ .from = 60_000, .to = 90_000 } };
    world.fake.moments = &.{
        .{ .at = 8_000, .context = &world, .call = World.check },
        .{ .at = 31_800, .context = &world, .call = World.check },
        .{ .at = 46_800, .context = &world, .call = World.check },
    };
    try world.list("Cn\nEn\n");
    // In the game after logging in too early: the beta's own English voices are in.
    world.until(40_050);
    try world.list("Cn\nEn\n");
    world.until(70_050);
    _ = try world.expectNews(&.{ .in, .out, .early, .in });
    // And once it's in again, it's told.
    try world.gameReplacesEnglish(false);
    try world.list("Cn\nEn\n");
    world.until(80_000);
    try world.expectReplaced("English");
}
