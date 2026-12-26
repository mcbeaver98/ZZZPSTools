//! The names-and-pictures check: zzz.nanoka.cc's manifest and lists read into `gameinfo.json`, and the one
//! line that says how it went; for the window, then the rotation details and pictures it doesn't have yet,
//! one request at a time. Never fails: what goes wrong is said and noted, and what was got is kept.

const std = @import("std");
const zift = @import("zift");
const net_mod = @import("net.zig");
const events_mod = @import("events.zig");
const gameinfo = @import("gameinfo.zig");
const nanoka = @import("nanoka.zig");
const gachabase = @import("gachabase.zig");
const endgame = @import("endgame.zig");
const picture = @import("picture.zig");
const items = @import("items.zig");
const names_mod = @import("names.zig");
const swap = @import("swap.zig");
const rotations_mod = @import("rotations.zig");
const Events = events_mod.Events;

pub const Pictures = struct {
    /// Each picture's memory comes from a scratch arena on it, given back after the picture.
    gpa: std.mem.Allocator,
    shrink: *const fn (std.mem.Allocator, []const u8, gameinfo.Ext) error{OutOfMemory}!picture.Shrunk = picture.shrink,
    /// The window's start check's own Stop. A task's Stop (zift's flag) is read too. Stopped by this one,
    /// the check says no Stopped line: the start check carries on after the task, in the same launch.
    stop: ?*const std.atomic.Value(bool) = null,
    /// How long one picture is waited for; tests shorten it.
    picture_ms: i64 = picture_limit_ms,
};

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    net: net_mod.Net,
    events: Events,
    /// The ZZZPSTools folder: gameinfo.json and images\ are kept there.
    root: []const u8,
    /// The active build's server source folder (what it lists is looked at for pictures); null skips the pictures.
    source: ?[]const u8,
    now: i64,
    /// Null: nanoka's lists only (setup and an update, in the command line and the window alike). Set
    /// (the window's background check): rotation details and pictures too.
    pictures: ?Pictures = null,
};

/// `always` for setup's and an update's lists; `when_missing` for the window's background check (at its
/// opening, and after a Setup or Update in it): the lists only when none are kept with the rotations'
/// dates and since details keep their version, and of the pictures part's lines only that it's getting them, once one has come, and "Got …"
/// (the rest are noted).
pub const Lists = enum { always, when_missing };

pub const Outcome = struct {
    lists: enum { read, kept, @"unreachable", unreadable, unsaved },
    got_pictures: u32 = 0,
    got_rotations: u32 = 0,
    /// Every site it was asked of said it has none (a 404, no og:image, not a picture).
    not_found: u32 = 0,
    /// A site it would be asked of was out of reach, the check stopped, or it couldn't be saved.
    left: u32 = 0,
    stopped: bool = false,
};

pub const list_limit_ms = 20_000;
pub const list_max = 8 * 1024 * 1024;
/// A rotation's details and a gachabase page.
pub const page_limit_ms = 15_000;
pub const picture_limit_ms = 30_000;
pub const details_max = 2 * 1024 * 1024;
pub const picture_max = 8 * 1024 * 1024;

const lines = struct {
    const read = "Names and game details updated from " ++ nanoka.site ++ ".";
    const unreachable_ = "Couldn't reach " ++ nanoka.site ++ " for the newest names, so the ones ZZZPSTools already has are used.";
    const unreadable = nanoka.site ++ "'s lists have changed in a way ZZZPSTools can't read yet, so the names it already has are used.";
    const unsaved = "The newest names from " ++ nanoka.site ++ " couldn't be saved, so the ones ZZZPSTools already has are used.";
    const progress = "Getting rotations and pictures";
    const background = "Getting rotations and pictures in the background...";
    const nothing_missing = "The window has every picture and rotation already.";
    const stopped = "Stopped getting pictures; the rest are looked for again when the window next opens.";
    const pictures_unsaved = "Couldn't save pictures in the images folder, so they're looked for again when the window next opens.";
};

/// A 404, a web page and a list in another shape mean the site answered but not with what's wanted;
/// any other network error means it's out of reach.
fn unreadableError(err: anyerror) bool {
    return err == error.NotFound or err == error.GotWebPage or err == error.SiteChanged;
}

/// A name that isn't final in the new list keeps the final one it had.
fn keepNames(new: anytype, old: anytype) void {
    for (new.map.keys(), new.map.values()) |key, *value| {
        if (value.name != null) continue;
        if (old.map.get(key)) |before| value.name = before.name;
    }
}

fn keepFinalNames(info: *gameinfo.Info, before: gameinfo.Info, list: nanoka.List) void {
    switch (list) {
        .noun => {},
        .character => keepNames(info.agents, before.agents),
        .weapon => keepNames(info.w_engines, before.w_engines),
        .equipment => keepNames(info.disc_sets, before.disc_sets),
        .bangboo => keepNames(info.bangboos, before.bangboos),
        .boss, .shiyu => keepNames(info.rotations, before.rotations),
    }
}

/// The whole check, as the window's background check runs it when the window opens: the lists, then the
/// rotations and pictures. nanoka out of reach for the lists isn't asked again for them.
pub fn run(ctx: Context, lists: Lists) Outcome {
    const read = listsPart(ctx, lists) orelse return .{ .lists = .kept };
    var outcome: Outcome = .{ .lists = read };
    picturesPart(ctx, lists, read == .@"unreachable", &outcome);
    return outcome;
}

/// The lists part alone, with its one line: what setup and an update run before the new-characters
/// question, so that it has the newest names. The window gets the rest in the background afterwards.
pub fn runLists(ctx: Context, lists: Lists) Outcome {
    return .{ .lists = listsPart(ctx, lists) orelse .kept };
}

/// The rotations-and-pictures part alone, from `gameinfo.json` as it's kept: what the window's
/// background check runs after a Setup or Update in it, which read the lists itself, so they aren't
/// read (and their line said) again. Without `pictures` it does nothing and says nothing.
pub fn runPictures(ctx: Context, lists: Lists) Outcome {
    var outcome: Outcome = .{ .lists = .kept };
    picturesPart(ctx, lists, false, &outcome);
    return outcome;
}

/// The check's requests are noted with its events, unless they're noted elsewhere already.
fn noting(ctx: Context) net_mod.Net {
    var net = ctx.net;
    if (net.notes == null) net.notes = ctx.events;
    return net;
}

/// nanoka's lists read, saved and said; null (noted) when the memory ran out, which ends the check quietly.
fn listsPart(ctx: Context, lists: Lists) ?ListsRead {
    const root: ?std.Io.Dir = std.Io.Dir.cwd().openDir(ctx.io, ctx.root, .{}) catch null;
    defer if (root) |dir| dir.close(ctx.io);
    var info: gameinfo.Info = if (root) |dir| gameinfo.load(ctx.allocator, ctx.io, dir) catch |err| {
        noteError(ctx, "kept names", err);
        return null;
    } else .{};
    const read = readLists(ctx, noting(ctx), root, &info, lists) catch return null;
    say(ctx, read);
    return read;
}

/// The window's part, added to `outcome`: what the build lists that the window doesn't have yet, from
/// `gameinfo.json` as the lists part (or an earlier check) saved it. `nanoka_down`: not asked this time.
fn picturesPart(ctx: Context, lists: Lists, nanoka_down: bool, outcome: *Outcome) void {
    const pictures = ctx.pictures orelse return;
    const source = ctx.source orelse return;
    const root: ?std.Io.Dir = std.Io.Dir.cwd().openDir(ctx.io, ctx.root, .{}) catch null;
    defer if (root) |dir| dir.close(ctx.io);
    var info: gameinfo.Info = if (root) |dir| gameinfo.load(ctx.allocator, ctx.io, dir) catch |err| return noteError(ctx, "kept names", err) else .{};
    var missing: Missing = .{ .ctx = ctx, .net = noting(ctx), .pictures = pictures, .root = root, .info = &info, .lists = lists, .scratch = .init(pictures.gpa) };
    defer missing.scratch.deinit();
    missing.down.set(.nanoka, nanoka_down);
    missing.getAll(source) catch |err| ctx.events.note("names and pictures: what the build lists: {s}", .{@errorName(err)});
    missing.sayHow();
    missing.addTo(outcome);
}

const ListsRead = @FieldType(Outcome, "lists");

/// nanoka's manifest and lists, read into `info` and saved; how it went is said by `say`. Lists that
/// couldn't be read keep what was kept for them. error.OutOfMemory (noted) ends the check quietly.
fn readLists(ctx: Context, net: net_mod.Net, root: ?std.Io.Dir, info: *gameinfo.Info, lists: Lists) error{OutOfMemory}!ListsRead {
    if (lists == .when_missing and info.version.len > 0 and info.dated and info.versioned) return .kept;
    const before = info.*;

    const how: net_mod.Fetch = .{ .limit_ms = list_limit_ms, .max_bytes = list_max };
    var cause: enum { none, unreadable, unreachable_ } = .none;
    const version = latestVersion(ctx, net, how) catch |err| {
        if (err == error.OutOfMemory) return noteOutOfMemory(ctx, "manifest");
        ctx.events.note("names and pictures: manifest: {s}", .{@errorName(err)});
        return if (unreadableError(err)) .unreadable else .@"unreachable";
    };

    var any_read = false;
    for (std.enums.values(nanoka.List)) |list| {
        const bytes = fetchList(ctx, net, how, version, list) catch |err| {
            if (err == error.OutOfMemory) return noteOutOfMemory(ctx, @tagName(list));
            ctx.events.note("names and pictures: {t}: {s}", .{ list, @errorName(err) });
            if (!unreadableError(err)) {
                cause = .unreachable_;
                break;
            }
            cause = if (cause == .none) .unreadable else cause;
            continue;
        };
        nanoka.readList(ctx.allocator, info, list, bytes) catch |err| {
            if (err == error.OutOfMemory) return noteOutOfMemory(ctx, @tagName(list));
            ctx.events.note("names and pictures: {t}: {s}", .{ list, @errorName(err) });
            cause = if (cause == .none) .unreadable else cause;
            continue;
        };
        keepFinalNames(info, before, list);
        any_read = true;
    }

    if (any_read) {
        info.version = version;
        // Cut short, the rotations' lists (the last two) may not have come: they're read again.
        if (cause != .unreachable_) {
            info.dated = true;
            info.versioned = true;
        }
        info.read_at = ctx.now;
        if (!saveInfo(ctx, ctx.allocator, root, info.*)) return .unsaved;
    }
    return switch (cause) {
        .unreachable_ => .@"unreachable",
        .unreadable => .unreadable,
        .none => .read,
    };
}

/// `gameinfo.json` written whole; false (noted) when it couldn't be.
fn saveInfo(ctx: Context, allocator: std.mem.Allocator, root: ?std.Io.Dir, info: gameinfo.Info) bool {
    const dir = root orelse {
        ctx.events.note("names and pictures: save: the folder couldn't be opened", .{});
        return false;
    };
    gameinfo.save(allocator, ctx.io, dir, info) catch |err| {
        ctx.events.note("names and pictures: save: {s}", .{@errorName(err)});
        return false;
    };
    return true;
}

fn latestVersion(ctx: Context, net: net_mod.Net, how: net_mod.Fetch) ![]const u8 {
    const bytes = try net.fetch(ctx.allocator, ctx.io, nanoka.manifest_url, how);
    return nanoka.latest(ctx.allocator, bytes);
}

fn fetchList(ctx: Context, net: net_mod.Net, how: net_mod.Fetch, version: []const u8, list: nanoka.List) ![]u8 {
    const url = try nanoka.listUrl(ctx.allocator, version, list);
    return net.fetch(ctx.allocator, ctx.io, url, how);
}

/// The memory ran out: noted, nothing said, and what's kept stays.
fn noteError(ctx: Context, what: []const u8, err: anyerror) void {
    ctx.events.note("names and pictures: {s}: {s}", .{ what, @errorName(err) });
}

fn noteOutOfMemory(ctx: Context, what: []const u8) error{OutOfMemory} {
    ctx.events.note("names and pictures: {s}: OutOfMemory", .{what});
    return error.OutOfMemory;
}

/// The one line.
fn say(ctx: Context, read: ListsRead) void {
    switch (read) {
        .read => ctx.events.say(.info, "{s}", .{lines.read}),
        .@"unreachable" => ctx.events.say(.info, "{s}", .{lines.unreachable_}),
        .unreadable => ctx.events.say(.info, "{s}", .{lines.unreadable}),
        .unsaved => ctx.events.say(.info, "{s}", .{lines.unsaved}),
        .kept => {},
    }
}

// The window's part: what the build lists that the window doesn't have yet.

const Site = enum { nanoka, gachabase, endgame };

fn siteName(site: Site) []const u8 {
    return switch (site) {
        .nanoka => nanoka.site,
        .gachabase => gachabase.site,
        .endgame => endgame.site,
    };
}

/// "15 pictures and 2 rotations", "1 picture", "2 rotations": a part with none is left out.
const Parts = struct {
    pictures: u64 = 0,
    rotations: u64 = 0,

    fn any(self: Parts) bool {
        return self.pictures + self.rotations > 0;
    }

    /// "is" for one picture or one rotation, else "are".
    fn verb(self: Parts) []const u8 {
        return if (self.pictures + self.rotations == 1) "is" else "are";
    }

    pub fn format(self: Parts, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (self.pictures > 0) try w.print("{d} picture{s}", .{ self.pictures, if (self.pictures == 1) "" else "s" });
        if (self.pictures > 0 and self.rotations > 0) try w.writeAll(" and ");
        if (self.rotations > 0) try w.print("{d} rotation{s}", .{ self.rotations, if (self.rotations == 1) "" else "s" });
    }
};

/// Whether `rotation` was over for good at `now`: the game's own end, not a test's, and a day past it,
/// since its servers' clocks are hours apart.
fn over(rotation: gameinfo.Rotation, now: i64) bool {
    const end = rotation.end orelse return false;
    if (!rotation.live) return false;
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(now - std.time.epoch.secs_per_day, 0)) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    var buffer: [32]u8 = undefined;
    const text = std.fmt.bufPrint(&buffer, "{d:0>4}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}:{d:0>2}", .{
        day.year, month.month.numeric(), month.day_index + 1, time.getHoursIntoDay(), time.getMinutesIntoHour(), time.getSecondsIntoMinute(),
    }) catch return false;
    return std.mem.order(u8, text, end) == .gt;
}

/// A rotation the window lists.
const Matched = struct { key: []const u8, id: u32, kind: gameinfo.RotationKind };

/// A picture the window doesn't have yet.
const Wanted = struct {
    kind: gameinfo.Kind,
    /// The ID, the enemy's picture name, or the attribute.
    key: []const u8,
    /// Its file's name without the type ("agent-1011"), for the log.
    label: []const u8,
    /// The ID of gachabase's page: agents, W-Engines, disc sets and Bangboos.
    page: ?u32 = null,
    /// nanoka's picture name, when there's one to ask for.
    nanoka_picture: ?[]const u8 = null,
};

const Wants = struct {
    list: std.ArrayList(Wanted) = .empty,
    seen: std.StringHashMapUnmanaged(void) = .empty,
};

/// What one request brought, and how getting a rotation or a picture from one site went: `none` when the
/// site answered but hasn't it (`error.NotFound` for a 404, a web page where a file was wanted; for `Asked` also a page in
/// another shape, no og:image, not a picture); `down` when the site is out of reach, now or since an
/// earlier request, or a picture didn't come in time; `stopped` when a Stop was asked.
const Answer = union(enum) { body: []u8, none: anyerror, down, stopped };
/// A rotation's details or a gachabase page, or a picture.
const Request = enum { page, picture };
const Asked = enum { got, none, down, stopped };
/// How one picture went. `left`: a site it would be asked of was out of reach.
const Found = union(enum) { got, not_found, left: Site, stopped };

/// The rotation details and pictures the window doesn't have yet, got one request at a time.
const Missing = struct {
    ctx: Context,
    net: net_mod.Net,
    pictures: Pictures,
    root: ?std.Io.Dir,
    info: *gameinfo.Info,
    /// `when_missing` (the window's background check) says nothing unless something comes, and then only
    /// that it's getting them (`arrived`) and what was got (`tell`).
    lists: Lists,
    /// Each rotation's and each picture's bytes, given back after each: never the check's arena.
    scratch: std.heap.ArenaAllocator,
    /// A site that was out of reach isn't asked again this time.
    down: std.EnumArray(Site, bool) = .initFill(false),
    /// What each site being out of reach left, for its line.
    left_pictures: std.EnumArray(Site, u32) = .initFill(0),
    left_rotations: std.EnumArray(Site, u32) = .initFill(0),
    got_pictures: u32 = 0,
    got_rotations: u32 = 0,
    not_found: u32 = 0,
    left: u32 = 0,
    stopped: bool = false,
    /// Stopped by `Pictures.stop` (the start check's pause), not only by a task's Stop.
    paused: bool = false,
    /// `images` couldn't be made, or a picture couldn't be written.
    unsaved: bool = false,
    /// Progress was shown.
    shown: bool = false,
    /// The background check has said it's getting them (`arrived`).
    announced: bool = false,
    done: u64 = 0,
    total: u64 = 0,

    /// The rotations, endgame.moe's texts for them, then the pictures. Says "Looking for…" once the pictures are counted: the
    /// bosses' come from the rotations' details. While the rotations come, the progress counts them and
    /// the pictures known to be missing already, so it never moves back. With nothing missing, it says
    /// so with `always`, and nothing in the background.
    fn getAll(self: *Missing, source: []const u8) !void {
        const a = self.ctx.allocator;
        const build = try items.load(a, self.ctx.io, source, try names_mod.parse(a, names_mod.built_in));
        const matched = try self.listedRotations(build.zones);
        var unread: std.ArrayList(Matched) = .empty;
        for (matched) |rotation| {
            if (!self.isRead(rotation.key)) try unread.append(a, rotation);
        }
        // Every picture but the bosses only the new details name.
        const known = try self.wantedPictures(build, matched);
        self.countTo(unread.items.len + known.len);
        self.getRotations(unread.items);
        if (self.stopped) return;
        try self.getTexts();
        if (self.stopped) return;

        const wanted = try self.wantedPictures(build, matched);
        const looking: Parts = .{ .pictures = wanted.len, .rotations = unread.items.len };
        if (!looking.any()) {
            if (self.lists == .always) self.ctx.events.say(.info, "{s}", .{lines.nothing_missing});
            return;
        }
        self.tell("Looking for {f} the window doesn't have yet...", .{looking});
        self.countTo(unread.items.len + wanted.len);
        self.getPictures(wanted);
    }

    /// A rotation's details or a picture has come (a picture once it's written to `images\`; a
    /// rotation's details as they're read, before they're saved with the others): the background check
    /// says, the first time, that it's getting them. Pictures no site has yet, asked for at every
    /// launch, never get it said.
    fn arrived(self: *Missing) void {
        if (self.lists != .when_missing or self.announced) return;
        self.announced = true;
        self.ctx.events.say(.info, "{s}", .{lines.background});
    }

    /// A line with `always`. In the background it's only noted, so that each launch doesn't say a line
    /// about pictures no site has yet: only that it's getting them (`arrived`), and what was got, are
    /// said there.
    fn tell(self: *Missing, comptime format: []const u8, args: anytype) void {
        switch (self.lists) {
            .always => self.ctx.events.say(.info, format, args),
            .when_missing => self.ctx.events.note(format, args),
        }
    }

    /// Whether a rotation's details are kept and nothing newer is expected: they're from the lists' version,
    /// or it had ended when they were read.
    fn isRead(self: *Missing, key: []const u8) bool {
        const details = self.info.details.map.get(key) orelse return false;
        return details.settled or std.mem.eql(u8, details.version, self.info.version);
    }

    /// The rotations the list shows: those the build's zones are (zone `z` is the rotation `z`, or `z / 10`,
    /// the kept lists list), then the others they list. None when the build's table couldn't be read.
    fn listedRotations(self: *Missing, zones: []const items.Zone) ![]const Matched {
        const a = self.ctx.allocator;
        var found: std.ArrayList(Matched) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        for (zones) |zone| {
            for ([_]u32{ zone.id, zone.id / 10 }) |id| {
                const key = try std.fmt.allocPrint(a, "{d}", .{id});
                const rotation = self.info.rotations.map.get(key) orelse continue;
                if (!(try seen.getOrPut(a, key)).found_existing) try found.append(a, .{ .key = key, .id = id, .kind = rotation.kind });
                break;
            }
        }
        if (zones.len == 0) return &.{};
        for (self.info.rotations.map.keys(), self.info.rotations.map.values()) |key, rotation| {
            const id = std.fmt.parseInt(u32, key, 10) catch continue;
            if (rotations_mod.leftOut(id) or (try seen.getOrPut(a, key)).found_existing) continue;
            try found.append(a, .{ .key = key, .id = id, .kind = rotation.kind });
        }
        return found.items;
    }

    /// endgame.moe's texts for the rotations still in testing: once a day, or when nanoka's lists are of
    /// another version than last time, it's asked which version it has, then for those whose kept texts are
    /// of another. Only noted: the player is told of nothing here.
    fn getTexts(self: *Missing) error{OutOfMemory}!void {
        const a = self.ctx.allocator;
        const before = self.info.texts;
        const since = self.ctx.now - before.asked_at;
        if (since >= 0 and since < endgame.ask_every_s and std.mem.eql(u8, before.nanoka, self.info.version)) return;

        var texts: gameinfo.Texts = .{ .asked_at = self.ctx.now, .nanoka = self.info.version };
        for (self.info.rotations.map.keys(), self.info.rotations.map.values()) |key, rotation| {
            if (rotation.testing()) try texts.rotations.map.put(a, key, before.rotations.map.get(key) orelse .{});
        }
        if (texts.rotations.map.count() == 0) return;
        if (try self.textsVersion()) |version| {
            for (texts.rotations.map.keys(), texts.rotations.map.values()) |key, *kept| {
                if (std.mem.eql(u8, kept.version, version)) continue;
                kept.* = try self.textsFor(key, version) orelse continue;
            }
        }
        // The rest are asked for when the check carries on.
        if (self.stopped) texts.asked_at = 0;
        self.saveTexts(texts);
    }

    /// The version endgame.moe has now; null (noted) when it can't be told.
    fn textsVersion(self: *Missing) error{OutOfMemory}!?[]const u8 {
        defer _ = self.scratch.reset(.free_all);
        const scratch = self.scratch.allocator();
        const label = "buff texts";
        const how: net_mod.Fetch = .{ .limit_ms = page_limit_ms, .max_bytes = endgame.answer_max };
        const bytes = switch (try self.ask(scratch, .endgame, label, endgame.version_url, how, .page)) {
            .body => |body| body,
            .none, .down, .stopped => return null,
        };
        const version = endgame.readVersion(scratch, bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.noteFailure(label, .endgame, err);
            return null;
        };
        return try self.ctx.allocator.dupe(u8, version);
    }

    /// endgame.moe's texts for the rotation `key`, none when it has none for it; null (noted) when it didn't say.
    fn textsFor(self: *Missing, key: []const u8, version: []const u8) error{OutOfMemory}!?gameinfo.RotationTexts {
        const rotation = self.info.rotations.map.get(key) orelse return null;
        const id = std.fmt.parseInt(u32, key, 10) catch return null;
        defer _ = self.scratch.reset(.free_all);
        const scratch = self.scratch.allocator();
        const label = try std.fmt.allocPrint(scratch, "buff texts of {s}", .{key});
        const url = try endgame.textsUrl(scratch, rotation.kind, id, version);
        const how: net_mod.Fetch = .{ .limit_ms = page_limit_ms, .max_bytes = endgame.answer_max };
        const bytes = switch (try self.ask(scratch, .endgame, label, url, how, .page)) {
            .body => |body| body,
            .none => |err| return if (err == error.NotFound) .{ .version = version } else null,
            .down, .stopped => return null,
        };
        const buffs = endgame.readTexts(scratch, bytes, version, self.info.terms) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.noteFailure(label, .endgame, err);
            return null;
        };
        return .{ .version = version, .buffs = try self.copied([]const gameinfo.Buff, scratch, buffs) };
    }

    /// `texts` into `gameinfo.json` as it's kept now, as `saveDetails` does with the details.
    fn saveTexts(self: *Missing, texts: gameinfo.Texts) void {
        const dir = self.root orelse return;
        var info = gameinfo.load(self.ctx.allocator, self.ctx.io, dir) catch |err| return noteError(self.ctx, "save", err);
        info.texts = texts;
        if (saveInfo(self.ctx, self.pictures.gpa, dir, info)) self.info.* = info;
    }

    /// Progress through `total` from here on; none is shown while there's nothing to get. The total only
    /// grows.
    fn countTo(self: *Missing, total: u64) void {
        if (total == 0) return;
        self.total = @max(self.total, total);
        self.shown = true;
        self.ctx.events.count(lines.progress, self.done, self.total);
    }

    /// One more done, never past the total.
    fn step(self: *Missing) void {
        self.done = @min(self.done + 1, self.total);
        self.ctx.events.count(lines.progress, self.done, self.total);
    }

    /// Each rotation's details from nanoka, then saved with `gameinfo.json` (`saveDetails`). A page that's
    /// missing or unreadable is looked for again next time.
    fn getRotations(self: *Missing, rotations: []const Matched) void {
        var fetched: u32 = 0;
        for (rotations, 0..) |rotation, i| {
            const asked = self.getRotation(rotation) catch |err| {
                self.ctx.events.note("names and pictures: rotation {s}: {s}", .{ rotation.key, @errorName(err) });
                self.left += @intCast(rotations.len - i);
                break;
            };
            switch (asked) {
                .got => {
                    fetched += 1;
                    self.arrived();
                },
                .none => {},
                .down => {
                    self.left += 1;
                    self.left_rotations.getPtr(.nanoka).* += 1;
                },
                .stopped => {
                    self.left += @intCast(rotations.len - i);
                    break;
                },
            }
            self.step();
        }
        if (fetched == 0) return;
        if (self.saveDetails(rotations)) self.got_rotations = fetched else self.left += fetched;
    }

    /// `gameinfo.json` as it's kept now, with the details just got for `rotations` laid over it, so that
    /// lists a task saved meanwhile stay; what's saved is the check's from then on. False (noted) when it
    /// couldn't be saved: the details are still used for the pictures.
    fn saveDetails(self: *Missing, rotations: []const Matched) bool {
        const a = self.ctx.allocator;
        const dir = self.root orelse return saveInfo(self.ctx, self.pictures.gpa, null, self.info.*);
        var kept = gameinfo.load(a, self.ctx.io, dir) catch |err| {
            noteError(self.ctx, "save", err);
            return false;
        };
        for (rotations) |rotation| {
            const details = self.info.details.map.get(rotation.key) orelse continue;
            kept.details.map.put(a, rotation.key, details) catch |err| {
                noteError(self.ctx, "save", err);
                return false;
            };
        }
        if (!saveInfo(self.ctx, self.pictures.gpa, self.root, kept)) return false;
        self.info.* = kept;
        return true;
    }

    fn getRotation(self: *Missing, rotation: Matched) error{OutOfMemory}!Asked {
        defer _ = self.scratch.reset(.free_all);
        const scratch = self.scratch.allocator();
        const label = try std.fmt.allocPrint(scratch, "rotation {s}", .{rotation.key});
        const url = try nanoka.detailsUrl(scratch, self.info.version, rotation.kind, rotation.id);
        const bytes = switch (try self.ask(scratch, .nanoka, label, url, .{ .limit_ms = page_limit_ms, .max_bytes = details_max }, .page)) {
            .body => |body| body,
            .none => return .none,
            .down => return .down,
            .stopped => return .stopped,
        };
        var details = self.readDetails(scratch, rotation, bytes) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.noteFailure(label, .nanoka, err);
            return .none;
        };
        details.version = self.info.version;
        details.settled = if (self.info.rotations.map.get(rotation.key)) |listed| over(listed, self.ctx.now) else false;
        try self.info.details.map.put(self.ctx.allocator, rotation.key, details);
        return .got;
    }

    /// The rotation's page read, then copied into the check's arena: the page, and what was read from it,
    /// are in the scratch arena.
    fn readDetails(self: *Missing, scratch: std.mem.Allocator, rotation: Matched, bytes: []const u8) !gameinfo.Details {
        return self.copied(gameinfo.Details, scratch, try nanoka.readDetails(scratch, rotation.kind, rotation.id, bytes, self.info.terms));
    }

    /// `value`, whose parts are in the scratch arena, copied into the check's.
    fn copied(self: *Missing, comptime T: type, scratch: std.mem.Allocator, value: T) error{OutOfMemory}!T {
        const text = try std.json.Stringify.valueAlloc(scratch, value, .{});
        return std.json.parseFromSliceLeaky(T, self.ctx.allocator, text, .{ .allocate = .alloc_always }) catch |err| switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            // It was just written from a `T`.
            else => unreachable,
        };
    }

    /// The pictures of the build's agents, W-Engines, disc sets and Bangboos, of the enemies of the
    /// rotations its zones are, and the six attributes', that `images\` doesn't hold yet.
    fn wantedPictures(self: *Missing, build: items.Lists, matched: []const Matched) ![]const Wanted {
        var found: Wants = .{};
        for (build.characters) |item| try self.wantId(&found, .agent, item.id, self.info.agents);
        for (build.w_engines) |item| try self.wantId(&found, .w_engine, item.id, self.info.w_engines);
        for (build.disc_sets) |item| try self.wantId(&found, .disc_set, item.id, self.info.disc_sets);
        for (build.bangboos) |id| try self.wantId(&found, .bangboo, id, self.info.bangboos);
        for (matched) |rotation| {
            const details = self.info.details.map.get(rotation.key) orelse continue;
            for (details.modes) |mode| {
                for (mode.stages) |stage| try self.wantEnemy(&found, stage.boss);
            }
            if (details.floor) |floor| {
                for (floor.sides) |side| {
                    for (side.enemies) |enemy| try self.wantEnemy(&found, enemy);
                }
            }
        }
        for (gameinfo.attributes) |name| try self.want(&found, .element, name, null, try nanoka.attributePicture(self.ctx.allocator, name));
        return found.list.items;
    }

    /// An agent, W-Engine, disc set or Bangboo: gachabase's, else nanoka's when the kept lists name one.
    fn wantId(self: *Missing, found: *Wants, kind: gameinfo.Kind, id: u32, kept: anytype) !void {
        const key = try std.fmt.allocPrint(self.ctx.allocator, "{d}", .{id});
        const nanoka_picture = if (kept.map.get(key)) |entry| entry.picture else null;
        try self.want(found, kind, key, id, nanoka_picture);
    }

    /// A boss or enemy, from nanoka.
    fn wantEnemy(self: *Missing, found: *Wants, enemy: gameinfo.Enemy) !void {
        const name = enemy.picture orelse return;
        try self.want(found, .boss, name, null, name);
    }

    fn want(self: *Missing, found: *Wants, kind: gameinfo.Kind, key: []const u8, page: ?u32, nanoka_picture: ?[]const u8) !void {
        const a = self.ctx.allocator;
        // A key that can't name a file is left out.
        const file = (try gameinfo.pictureName(a, kind, key, .png)) orelse return;
        const label = file[0 .. file.len - ".png".len];
        if ((try found.seen.getOrPut(a, label)).found_existing) return;
        if (self.root) |dir| {
            if (try gameinfo.picture(a, self.ctx.io, dir, kind, key) != null) return;
        }
        try found.list.append(a, .{ .kind = kind, .key = key, .label = label, .page = page, .nanoka_picture = nanoka_picture });
    }

    /// The pictures, one at a time, each written to `images\` as it comes. One that can't be written ends
    /// the pictures part.
    fn getPictures(self: *Missing, wanted: []const Wanted) void {
        const folder = self.openImages() orelse {
            self.unsaved = true;
            self.left += @intCast(wanted.len);
            return;
        };
        defer folder.close(self.ctx.io);
        for (wanted, 0..) |w, i| {
            const found = self.getPicture(folder, w) catch |err| {
                if (err == error.OutOfMemory) self.ctx.events.note("names and pictures: {s}: OutOfMemory", .{w.label}) else self.unsaved = true;
                self.left += @intCast(wanted.len - i);
                return;
            };
            switch (found) {
                .got => {
                    self.got_pictures += 1;
                    self.arrived();
                },
                .not_found => self.not_found += 1,
                .left => |site| {
                    self.left += 1;
                    self.left_pictures.getPtr(site).* += 1;
                },
                .stopped => {
                    self.left += @intCast(wanted.len - i);
                    return;
                },
            }
            self.step();
        }
    }

    /// `images\`, made when missing; null (noted) when it can't be.
    fn openImages(self: *Missing) ?std.Io.Dir {
        const io = self.ctx.io;
        const dir = self.root orelse {
            self.ctx.events.note("names and pictures: {s}: the folder couldn't be opened", .{gameinfo.images});
            return null;
        };
        dir.createDirPath(io, gameinfo.images) catch |err| {
            self.ctx.events.note("names and pictures: {s}: {s}", .{ gameinfo.images, @errorName(err) });
            return null;
        };
        return dir.openDir(io, gameinfo.images, .{}) catch |err| {
            self.ctx.events.note("names and pictures: {s}: {s}", .{ gameinfo.images, @errorName(err) });
            return null;
        };
    }

    /// gachabase's picture, else nanoka's. With a site out of reach it's looked for again next time,
    /// not counted as not found.
    fn getPicture(self: *Missing, folder: std.Io.Dir, w: Wanted) error{ OutOfMemory, PictureNotSaved }!Found {
        defer _ = self.scratch.reset(.free_all);
        const scratch = self.scratch.allocator();
        var missed: ?Site = null;
        if (w.page) |id| {
            switch (try self.fromGachabase(scratch, folder, w, id)) {
                .got => return .got,
                .none => {},
                .down => missed = .gachabase,
                .stopped => return .stopped,
            }
        }
        if (w.nanoka_picture) |name| {
            switch (try self.keepPicture(scratch, folder, w, .nanoka, try nanoka.pictureUrl(scratch, name))) {
                .got => return .got,
                .none => {},
                .down => missed = missed orelse .nanoka,
                .stopped => return .stopped,
            }
        }
        return if (missed) |site| .{ .left = site } else .not_found;
    }

    /// gachabase's page, then the picture its og:image leads to.
    fn fromGachabase(self: *Missing, scratch: std.mem.Allocator, folder: std.Io.Dir, w: Wanted, id: u32) error{ OutOfMemory, PictureNotSaved }!Asked {
        const url = (try gachabase.pageUrl(scratch, w.kind, id)) orelse return .none;
        const page = switch (try self.ask(scratch, .gachabase, w.label, url, .{ .limit_ms = page_limit_ms, .max_bytes = gachabase.page_max, .page = true }, .page)) {
            .body => |body| body,
            .none => return .none,
            .down => return .down,
            .stopped => return .stopped,
        };
        const address = (try gachabase.pictureUrl(scratch, page)) orelse {
            self.noteFailure(w.label, .gachabase, error.NoPicture);
            return .none;
        };
        return self.keepPicture(scratch, folder, w, .gachabase, address);
    }

    /// The picture at `url`, shrunk and written to `images\` whole.
    fn keepPicture(self: *Missing, scratch: std.mem.Allocator, folder: std.Io.Dir, w: Wanted, site: Site, url: []const u8) error{ OutOfMemory, PictureNotSaved }!Asked {
        const body = switch (try self.ask(scratch, site, w.label, url, .{ .limit_ms = self.pictures.picture_ms, .max_bytes = picture_max, .page = true }, .picture)) {
            .body => |b| b,
            .none => return .none,
            .down => return .down,
            .stopped => return .stopped,
        };
        const ext = gameinfo.sniff(body) orelse {
            self.noteFailure(w.label, site, error.NotAPicture);
            return .none;
        };
        const shrunk = try self.pictures.shrink(scratch, body, ext);
        const file = (try gameinfo.pictureName(scratch, w.kind, w.key, shrunk.ext)) orelse return .none;
        try self.write(folder, file, shrunk.bytes);
        return .got;
    }

    fn write(self: *Missing, folder: std.Io.Dir, file: []const u8, bytes: []const u8) error{PictureNotSaved}!void {
        const io = self.ctx.io;
        var atomic = folder.createFileAtomic(io, file, .{ .replace = true }) catch |err| return self.notSaved(file, err);
        defer atomic.deinit(io);
        atomic.file.writeStreamingAll(io, bytes) catch |err| return self.notSaved(file, err);
        swap.replace(io, &atomic) catch |err| return self.notSaved(file, err);
    }

    fn notSaved(self: *Missing, file: []const u8, err: anyerror) error{PictureNotSaved} {
        self.ctx.events.note("names and pictures: {s}\\{s}: {s}", .{ gameinfo.images, file, @errorName(err) });
        return error.PictureNotSaved;
    }

    /// One request to `site`, unless a Stop was asked or the site is out of reach. A failure is noted;
    /// one that isn't a 404 or a web page marks the site out of reach, except a picture that didn't come
    /// in time: a large one on a slow line, which is looked for again next time while the site is still
    /// asked for the rest.
    fn ask(self: *Missing, scratch: std.mem.Allocator, site: Site, label: []const u8, url: []const u8, how: net_mod.Fetch, request: Request) error{OutOfMemory}!Answer {
        if (self.stopAsked()) return .stopped;
        if (self.down.get(site)) return .down;
        const body = self.net.fetch(scratch, self.ctx.io, url, how) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            self.noteFailure(label, site, err);
            if (unreadableError(err)) return .{ .none = err };
            if (!(request == .picture and err == error.TimedOut)) self.down.set(site, true);
            return .down;
        };
        return .{ .body = body };
    }

    /// A task's Stop (zift's flag) or the start check's own.
    fn stopAsked(self: *Missing) bool {
        if (!self.stopped) {
            self.paused = if (self.pictures.stop) |flag| flag.load(.acquire) else false;
            self.stopped = self.paused or zift.stopRequested();
        }
        return self.stopped;
    }

    fn noteFailure(self: *Missing, label: []const u8, site: Site, err: anyerror) void {
        self.ctx.events.note("names and pictures: {s} from {s}: {s}", .{ label, siteName(site), @errorName(err) });
    }

    /// The window's lines (Appendix A); in the background, only "Got …" is said here (`tell`). After a
    /// task's Stop, only that one follows what was got; after the start check's pause, none does (it
    /// carries on after the task, in the same launch).
    fn sayHow(self: *Missing) void {
        if (self.shown) self.ctx.events.progressDone();
        const got: Parts = .{ .pictures = self.got_pictures, .rotations = self.got_rotations };
        if (got.any()) self.ctx.events.say(.info, "Got {f}.", .{got});
        if (self.stopped) {
            if (!self.paused) self.tell("{s}", .{lines.stopped});
            return;
        }
        if (self.unsaved) self.tell("{s}", .{lines.pictures_unsaved});
        for (std.enums.values(Site)) |site| {
            const left: Parts = .{ .pictures = self.left_pictures.get(site), .rotations = self.left_rotations.get(site) };
            if (left.any()) self.tell("Couldn't reach {s}, so {f} {s} looked for again when the window next opens.", .{ siteName(site), left, left.verb() });
        }
        if (self.not_found == 1) self.tell("1 picture isn't on the sites yet, so it's looked for again when the window next opens.", .{});
        if (self.not_found > 1) self.tell("{d} pictures aren't on the sites yet, so they're looked for again when the window next opens.", .{self.not_found});
    }

    fn addTo(self: *const Missing, outcome: *Outcome) void {
        outcome.got_pictures = self.got_pictures;
        outcome.got_rotations = self.got_rotations;
        outcome.not_found = self.not_found;
        outcome.left = self.left;
        outcome.stopped = self.stopped;
    }
};

// Tests

const testing = @import("testing.zig");
const Recorder = events_mod.Recorder;

/// Tests: the recorder's events, with the last progress kept.
const Watch = struct {
    recorder: *Recorder,
    label: []const u8 = "",
    done: u64 = 0,
    total: u64 = 0,
    /// How many times progress was shown.
    counts: usize = 0,
    /// The total it was first shown with.
    first_total: u64 = 0,
    /// Progress ever moved back: `done` or `total` went down, `done` passed `total`, or a full bar
    /// (`done` = `total`) was followed by one that isn't.
    went_back: bool = false,
    ended: bool = false,
    /// How many times the background check's first line was said, and how much of the notes (its
    /// requests among them) there was when it last was.
    background_said: usize = 0,
    notes_at_background: usize = 0,
    /// Set: whether this file was there when the background check's first line was last said.
    look_for: ?LookFor = null,
    there_at_background: bool = false,
    /// Set: saved as `gameinfo.json` at the first progress (after the check has loaded it, before it saves
    /// the rotations' details), as a task saving fresher lists meanwhile would; then cleared.
    saved_meanwhile: ?Meanwhile = null,

    const Meanwhile = struct { dir: std.Io.Dir, allocator: std.mem.Allocator, info: gameinfo.Info };
    const LookFor = struct { dir: std.Io.Dir, path: []const u8 };

    fn events(self: *Watch) Events {
        var e = self.recorder.events();
        e.context = self;
        e.vtable = &vtable;
        return e;
    }

    fn inner(context: ?*anyopaque) Events {
        const self: *Watch = @ptrCast(@alignCast(context.?));
        return self.recorder.events();
    }

    const vtable: Events.VTable = .{
        .message = struct {
            fn call(context: ?*anyopaque, level: events_mod.Level, text: []const u8) void {
                const self: *Watch = @ptrCast(@alignCast(context.?));
                if (std.mem.eql(u8, text, background_line)) {
                    self.background_said += 1;
                    self.notes_at_background = self.recorder.notes.written().len;
                    if (self.look_for) |file| {
                        self.there_at_background = if (file.dir.statFile(std.testing.io, file.path, .{})) |_| true else |_| false;
                    }
                }
                const e = inner(context);
                e.vtable.message(e.context, level, text);
            }
        }.call,
        .progress = struct {
            fn call(context: ?*anyopaque, label: []const u8, done: u64, total: u64, _: events_mod.Unit) void {
                const self: *Watch = @ptrCast(@alignCast(context.?));
                if (self.saved_meanwhile) |meanwhile| {
                    self.saved_meanwhile = null;
                    gameinfo.save(meanwhile.allocator, std.testing.io, meanwhile.dir, meanwhile.info) catch {};
                }
                if (self.counts == 0) self.first_total = total;
                if (self.counts > 0) {
                    const was_full = self.done == self.total;
                    if (done < self.done or total < self.total or (was_full and done < total)) self.went_back = true;
                }
                if (done > total) self.went_back = true;
                self.label = label;
                self.done = done;
                self.total = total;
                self.counts += 1;
            }
        }.call,
        .progressDone = struct {
            fn call(context: ?*anyopaque) void {
                const self: *Watch = @ptrCast(@alignCast(context.?));
                self.ended = true;
            }
        }.call,
        .detail = struct {
            fn call(context: ?*anyopaque, text: []const u8) void {
                const e = inner(context);
                e.vtable.detail(e.context, text);
            }
        }.call,
        .startFreshLog = struct {
            fn call(context: ?*anyopaque) void {
                const e = inner(context);
                e.vtable.startFreshLog(e.context);
            }
        }.call,
    };
};

/// Tests: pictures kept as they came.
fn same(_: std.mem.Allocator, bytes: []const u8, ext: gameinfo.Ext) error{OutOfMemory}!picture.Shrunk {
    return .{ .bytes = bytes, .ext = ext };
}

const Rig = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    fake: net_mod.Fake,
    recorder: Recorder,
    watch: Watch,
    root: []const u8,
    source: ?[]const u8,
    pictures: ?Pictures,
    now: i64,

    fn create(self: *Rig) !void {
        self.arena = .init(std.testing.allocator);
        const a = self.arena.allocator();
        self.tmp = std.testing.tmpDir(.{});
        self.fake = .{ .allocator = a };
        self.recorder = .init(std.testing.allocator, &.{});
        self.watch = .{ .recorder = &self.recorder };
        self.root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.source = null;
        self.pictures = null;
        self.now = 1_800_000_000;
        try testing.addNanoka(&self.fake);
    }

    fn destroy(self: *Rig) void {
        self.recorder.deinit();
        self.tmp.cleanup();
        self.arena.deinit();
    }

    /// The window's check: the sample server's tables as the active build's, gachabase's pages, and
    /// pictures kept as they come (`std.testing.allocator` catches a picture's memory not given back).
    fn forWindow(self: *Rig) !void {
        try items.writeSampleSource(std.testing.io, self.tmp.dir, "source");
        self.source = try std.fs.path.join(self.arena.allocator(), &.{ self.root, "source" });
        self.pictures = .{ .gpa = std.testing.allocator, .shrink = same };
        try testing.addGachabase(&self.fake);
        try testing.onlyBuildRotations(&self.fake);
    }

    /// nanoka's two lists of rotations, as of `version`.
    fn rotationLists(self: *Rig, version: []const u8, boss: []const u8, shiyu: []const u8) !void {
        const a = self.arena.allocator();
        try self.fake.put(try nanoka.listUrl(a, version, .boss), boss);
        try self.fake.put(try nanoka.listUrl(a, version, .shiyu), shiyu);
    }

    /// nanoka's newest version is `version`: its other lists as before, and these two.
    fn newer(self: *Rig, version: []const u8, boss: []const u8, shiyu: []const u8) !void {
        const a = self.arena.allocator();
        try self.fake.put(nanoka.manifest_url, try std.fmt.allocPrint(a, "{{\"zzz\":{{\"latest\":\"{s}\"}}}}", .{version}));
        for ([_]nanoka.List{ .noun, .character, .weapon, .equipment, .bangboo }) |list| {
            try self.fake.put(try nanoka.listUrl(a, version, list), self.fake.pages.get(try nanoka.listUrl(a, "9.9.9+1", list)).?);
        }
        try self.rotationLists(version, boss, shiyu);
    }

    fn page(self: *Rig, version: []const u8, kind: gameinfo.RotationKind, id: u32, body: []const u8) !void {
        try self.fake.put(try nanoka.detailsUrl(self.arena.allocator(), version, kind, id), body);
    }

    /// How often a rotation's page was asked for.
    fn read(self: *Rig, version: []const u8, kind: gameinfo.RotationKind, id: u32) !usize {
        return self.asked(try nanoka.detailsUrl(self.arena.allocator(), version, kind, id));
    }

    /// endgame.moe answers with `version`, and `buffs` (a JSON object) for each of `ids`.
    fn endgameAt(self: *Rig, version: []const u8, ids: []const struct { gameinfo.RotationKind, u32 }, buffs: []const u8) !void {
        const a = self.arena.allocator();
        try self.fake.put(endgame.version_url, try std.fmt.allocPrint(a, "{{\"version\":\"{s}\",\"rows\":[]}}", .{version}));
        for (ids) |id| try self.fake.put(try endgame.textsUrl(a, id[0], id[1], version), try std.fmt.allocPrint(a, "{{\"version\":\"{s}\",\"buffs\":{s}}}", .{ version, buffs }));
    }

    /// The first text endgame.moe gave for a rotation, as kept; "" when it has none.
    fn textOf(self: *Rig, id: []const u8) ![]const u8 {
        const texts = (try self.kept()).texts.rotations.map.get(id) orelse return error.NotKept;
        return if (texts.buffs.len == 0) "" else texts.buffs[0].text[0].text;
    }

    fn context(self: *Rig) Context {
        return .{
            .allocator = self.arena.allocator(),
            .io = std.testing.io,
            .net = self.fake.net(),
            .events = self.watch.events(),
            .root = self.root,
            .source = self.source,
            .now = self.now,
            .pictures = self.pictures,
        };
    }

    fn keep(self: *Rig, info: gameinfo.Info) !void {
        try gameinfo.save(self.arena.allocator(), std.testing.io, self.tmp.dir, info);
    }

    fn kept(self: *Rig) !gameinfo.Info {
        return gameinfo.load(self.arena.allocator(), std.testing.io, self.tmp.dir);
    }

    /// Whether `images\` holds `name`.
    fn has(self: *Rig, name: []const u8) bool {
        var buffer: [128]u8 = undefined;
        const path = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ gameinfo.images, name }) catch return false;
        _ = self.tmp.dir.statFile(std.testing.io, path, .{}) catch return false;
        return true;
    }

    /// How many files `images\` holds.
    fn pictureCount(self: *Rig) !usize {
        var dir = self.tmp.dir.openDir(std.testing.io, gameinfo.images, .{ .iterate = true }) catch return 0;
        defer dir.close(std.testing.io);
        var it = dir.iterate();
        var count: usize = 0;
        while (try it.next(std.testing.io)) |_| count += 1;
        return count;
    }

    /// How many requests the log shows to addresses starting with `prefix`.
    fn asked(self: *Rig, prefix: []const u8) usize {
        var buffer: [128]u8 = undefined;
        const line = std.fmt.bufPrint(&buffer, "GET {s}", .{prefix}) catch return 0;
        return std.mem.count(u8, self.recorder.notes.written(), line);
    }
};

const build_boss = testing.nanoka.build_boss;
const build_shiyu = testing.nanoka.build_shiyu;

/// The 12 pictures the window's check gets from the fixtures.
const got_all = [_][]const u8{
    "agent-1011.png",         "agent-1991.webp",          "w-engine-14164.png",
    "disc-set-328.png",       "bangboo-54001.png",        "boss-Monster_TestGolem.webp",
    "element-Physical.webp",  "element-Fire.webp",        "element-Ice.webp",
    "element-Electric.webp",  "element-Ether.webp",       "element-Wind.webp",
};

const read_line = "info: Names and game details updated from zzz.nanoka.cc.\n";
/// The background check's first line (Appendix A), in the tests' own words.
const background_line = "Getting rotations and pictures in the background...";
const background_info = "info: " ++ background_line ++ "\n";

fn keptAgents(a: std.mem.Allocator, name: []const u8) !gameinfo.Info {
    var info: gameinfo.Info = .{};
    try info.agents.map.put(a, "1011", .{ .name = name });
    return info;
}

test "the check reads nanoka's lists and says one line" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.read, outcome.lists);
    try std.testing.expectEqualStrings("info: Names and game details updated from zzz.nanoka.cc.\n", rig.recorder.log.written());
    try std.testing.expectEqual(@as(usize, 8), rig.fake.requests);
    const info = try rig.kept();
    try std.testing.expectEqualStrings("9.9.9+1", info.version);
    try std.testing.expectEqual(@as(i64, 1_800_000_000), info.read_at);
    try std.testing.expectEqualStrings("Testa", info.agents.map.get("1011").?.name.?);
}

test "with nanoka out of reach the kept names stay, and the line says so" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.keep(try keptAgents(rig.arena.allocator(), "Kept Name"));
    rig.fake.failures = 100;
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.@"unreachable", outcome.lists);
    try std.testing.expectEqualStrings("info: Couldn't reach zzz.nanoka.cc for the newest names, so the ones ZZZPSTools already has are used.\n", rig.recorder.log.written());
    // The first request, and its one more try at once.
    try std.testing.expectEqual(@as(usize, 2), rig.fake.requests);
    try std.testing.expectEqualStrings("Kept Name", (try rig.kept()).agents.map.get("1011").?.name.?);
}

test "a list in a shape this version can't read keeps what was kept for it" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.keep(try keptAgents(rig.arena.allocator(), "Kept Name"));
    const url = try nanoka.listUrl(rig.arena.allocator(), "9.9.9+1", .character);
    try rig.fake.put(url, "[]");
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.unreadable, outcome.lists);
    try std.testing.expectEqualStrings("info: zzz.nanoka.cc's lists have changed in a way ZZZPSTools can't read yet, so the names it already has are used.\n", rig.recorder.log.written());
    try std.testing.expect(rig.recorder.noted("names and pictures: character: SiteChanged"));
    const info = try rig.kept();
    try std.testing.expectEqualStrings("Kept Name", info.agents.map.get("1011").?.name.?);
    try std.testing.expectEqualStrings("Made Up Edge", info.w_engines.map.get("14164").?.name.?);
}

test "a temporary name never replaces a final one" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.keep(try keptAgents(rig.arena.allocator(), "Testa"));
    const url = try nanoka.listUrl(rig.arena.allocator(), "9.9.9+1", .character);
    try rig.fake.put(url,
        \\{"1011":{"en":"Item_Avatar_1011_Name","rank":4,"type":2,"element":203,"skin":{}}}
    );
    try std.testing.expectEqual(.read, run(rig.context(), .always).lists);
    const info = try rig.kept();
    try std.testing.expectEqualStrings("Testa", info.agents.map.get("1011").?.name.?);
    try std.testing.expectEqualStrings("Electric", info.agents.map.get("1011").?.attribute.?);
}

test "lists are read at the window's opening only when none are kept" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    var info = try keptAgents(rig.arena.allocator(), "Kept Name");
    info.version = "1.0.0";
    info.dated = true;
    info.versioned = true;
    try rig.keep(info);
    const outcome = run(rig.context(), .when_missing);
    try std.testing.expectEqual(.kept, outcome.lists);
    try std.testing.expectEqual(@as(usize, 0), rig.fake.requests);
    try std.testing.expectEqualStrings("", rig.recorder.log.written());

    try rig.keep(try keptAgents(rig.arena.allocator(), "Kept Name"));
    try std.testing.expectEqual(.read, run(rig.context(), .when_missing).lists);
    try std.testing.expectEqual(@as(usize, 8), rig.fake.requests);
    try std.testing.expectEqualStrings("Testa", (try rig.kept()).agents.map.get("1011").?.name.?);
}

test "kept lists without dates are read again in the background, and old details with them" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    // As a version from before the dates kept it.
    try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = gameinfo.file_name, .data =
        \\{"format":1,"version":"9.9.9+1","read_at":5,"agents":{"1011":{"name":"Kept Name"}},
        \\ "rotations":{"690491":{"kind":"deadly_assault","name":"Made Up Assault","sort":1},"61001":{"kind":"shiyu","name":"Made Up Defense","sort":3}},
        \\ "details":{"690491":{"begin":"2030-04-01 04:00:00","modes":[{"id":690491,"hard":true}]},"61001":{"floor":{"number":1}}}}
    });

    try std.testing.expectEqual(.read, run(rig.context(), .when_missing).lists);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(nanoka.manifest_url));
    for (std.enums.values(nanoka.List)) |list| {
        try std.testing.expectEqual(@as(usize, 1), rig.asked(try nanoka.listUrl(rig.arena.allocator(), "9.9.9+1", list)));
    }
    try std.testing.expectEqual(@as(usize, 2), rig.asked("https://static.nanoka.cc/zzz/9.9.9+1/en/boss/") + rig.asked("https://static.nanoka.cc/zzz/9.9.9+1/en/shiyu/"));
    const info = try rig.kept();
    try std.testing.expect(info.dated);
    try std.testing.expectEqualStrings("2026-02-01 04:00:00", info.rotations.map.get("690491").?.begin.?);
    for ([_][]const u8{ "690491", "61001" }) |id| {
        try std.testing.expectEqual(@as(u32, gameinfo.details_format), info.details.map.get(id).?.format);
    }
    try std.testing.expect(!info.details.map.get("690491").?.modes[0].hard);

    const before = rig.asked("https://static.nanoka.cc/zzz/") + rig.asked(nanoka.manifest_url);
    try std.testing.expectEqual(.kept, run(rig.context(), .when_missing).lists);
    try std.testing.expectEqual(before, rig.asked("https://static.nanoka.cc/zzz/") + rig.asked(nanoka.manifest_url));
}

test "lists cut short before the rotations' don't count as dated, so they're read again" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    const a = rig.arena.allocator();
    const boss = try nanoka.listUrl(a, "9.9.9+1", .boss);
    var info = try keptAgents(a, "Kept Name");
    info.version = "1.0.0";
    try rig.keep(info);

    // The lists before it came and are kept, but the rotations have no dates yet.
    try rig.fake.failWith(boss, .{ .err = error.ConnectionResetByPeer }, 100);
    try std.testing.expectEqual(.@"unreachable", run(rig.context(), .when_missing).lists);
    info = try rig.kept();
    try std.testing.expectEqualStrings("Testa", info.agents.map.get("1011").?.name.?);
    try std.testing.expect(!info.dated);

    rig.fake.scripted.clearRetainingCapacity();
    try std.testing.expectEqual(.read, run(rig.context(), .when_missing).lists);
    info = try rig.kept();
    try std.testing.expect(info.dated);
    try std.testing.expectEqualStrings("2026-02-01 04:00:00", info.rotations.map.get("690491").?.begin.?);

    // Cut short again, they keep the dates they had.
    try rig.fake.failWith(boss, .{ .err = error.ConnectionResetByPeer }, 100);
    try std.testing.expectEqual(.@"unreachable", run(rig.context(), .always).lists);
    info = try rig.kept();
    try std.testing.expect(info.dated);
    try std.testing.expect(info.rotations.map.get("690491").?.begin != null);

    // A list in another shape was still reached: it isn't read again at every opening.
    rig.fake.scripted.clearRetainingCapacity();
    info.dated = false;
    try rig.keep(info);
    try rig.fake.put(boss, "[]");
    try std.testing.expectEqual(.unreadable, run(rig.context(), .when_missing).lists);
    try std.testing.expect((try rig.kept()).dated);
    try std.testing.expectEqual(.kept, run(rig.context(), .when_missing).lists);
}

test "names that can't be saved end the check softly" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.tmp.dir.createDir(std.testing.io, gameinfo.file_name, .default_dir);
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.unsaved, outcome.lists);
    try std.testing.expectEqualStrings("info: The newest names from zzz.nanoka.cc couldn't be saved, so the ones ZZZPSTools already has are used.\n", rig.recorder.log.written());
}

test "the lists and the window's pictures run apart, and without the window the pictures part does nothing" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try testing.onlyBuildRotations(&rig.fake);
    // The command line: the one line, and nothing more.
    try std.testing.expectEqual(.read, runLists(rig.context(), .always).lists);
    const cli = runPictures(rig.context(), .always);
    try std.testing.expectEqual(@as(u32, 0), cli.got_pictures + cli.got_rotations + cli.not_found + cli.left);
    try std.testing.expectEqualStrings(read_line, rig.recorder.log.written());
    try std.testing.expectEqual(@as(usize, 8), rig.fake.requests);
    try std.testing.expectEqual(@as(usize, 0), rig.watch.counts);

    // The window: the pictures part reads what the lists part saved, and asks for no list again.
    try rig.forWindow();
    const outcome = runPictures(rig.context(), .always);
    try std.testing.expectEqual(.kept, outcome.lists);
    try std.testing.expectEqual(@as(u32, 12), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    try std.testing.expectEqualStrings(read_line ++
        "info: Looking for 15 pictures and 2 rotations the window doesn't have yet...\n" ++
        "info: Got 12 pictures and 2 rotations.\n" ++
        "info: 3 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n", rig.recorder.log.written());
    try std.testing.expectEqual(@as(usize, 8 + 2 + 20), rig.fake.requests);
}

test "the window's check gets the build's rotations and pictures, one request at a time" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.read, outcome.lists);
    try std.testing.expectEqualStrings(read_line ++
        "info: Looking for 15 pictures and 2 rotations the window doesn't have yet...\n" ++
        "info: Got 12 pictures and 2 rotations.\n" ++
        "info: 3 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n", rig.recorder.log.written());

    // Agent 1991's page has no picture yet, so nanoka's is kept; W-Engine 12016, disc set 317 and
    // Bangboo 50001 are on neither site.
    for (got_all) |name| {
        if (!rig.has(name)) std.debug.print("not kept: {s}\n", .{name});
        try std.testing.expect(rig.has(name));
    }
    try std.testing.expectEqual(got_all.len, try rig.pictureCount());
    try std.testing.expectEqual(@as(u32, 12), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    try std.testing.expectEqual(@as(u32, 3), outcome.not_found);
    try std.testing.expectEqual(@as(u32, 0), outcome.left);
    try std.testing.expect(!outcome.stopped);

    // The sample zones 61001 and 6904911 are the rotations 61001 and 690491.
    const info = try rig.kept();
    try std.testing.expectEqual(@as(usize, 2), info.details.map.count());
    try std.testing.expectEqualStrings("Monster_TestGolem", info.details.map.get("690491").?.modes[0].stages[0].boss.picture.?);
    try std.testing.expectEqual(@as(usize, 2), info.details.map.get("61001").?.floor.?.sides.len);

    // While the rotations come, the total is the 2 rotations and the 14 pictures known to be missing
    // already; the boss the rotations' details name grows it to 17. It never moves back.
    try std.testing.expectEqual(@as(u64, 2 + 14), rig.watch.first_total);
    try std.testing.expect(!rig.watch.went_back);
    try std.testing.expectEqualStrings("Getting rotations and pictures", rig.watch.label);
    try std.testing.expectEqual(@as(u64, 17), rig.watch.done);
    try std.testing.expectEqual(@as(u64, 17), rig.watch.total);
    try std.testing.expect(rig.watch.ended);
    // Each asked for once: the lists, the two rotations, then two requests for each gachabase picture
    // (page and picture), one for each page with none, and one for each of nanoka's.
    try std.testing.expectEqual(@as(usize, 8 + 2 + 20), rig.fake.requests);
}

test "the rotations' details are laid over gameinfo.json as it's kept then, so fresher lists saved meanwhile stay" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = runLists(rig.context(), .always);
    var fresher = try rig.kept();
    try fresher.agents.map.put(rig.arena.allocator(), "1011", .{ .name = "Fresher Name" });
    rig.watch.saved_meanwhile = .{ .dir = rig.tmp.dir, .allocator = rig.arena.allocator(), .info = fresher };
    const outcome = runPictures(rig.context(), .always);
    try std.testing.expect(rig.watch.saved_meanwhile == null);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    const info = try rig.kept();
    try std.testing.expectEqualStrings("Fresher Name", info.agents.map.get("1011").?.name.?);
    try std.testing.expectEqual(@as(usize, 2), info.details.map.count());
    try std.testing.expectEqualStrings("Monster_TestGolem", info.details.map.get("690491").?.modes[0].stages[0].boss.picture.?);
}

test "the rotations the build lacks are got too, with their enemies' pictures" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    const boss = build_boss[0 .. build_boss.len - 1] ++
        \\,"99001":{"sort":9,"en":"Trial","live_begin":"2027-01-01 04:00:00","live_end":"2027-01-29 03:59:59"},
        \\"700011":{"sort":9,"en":"Left Out","live_begin":"2027-01-01 04:00:00","live_end":"2027-01-29 03:59:59"}}
    ;
    try rig.rotationLists("9.9.9+1", boss, build_shiyu);
    try rig.page("9.9.9+1", .deadly_assault, 99001, testing.nanoka.details_99001);
    try rig.fake.put(try nanoka.pictureUrl(rig.arena.allocator(), "Monster_TestHusk"), testing.nanoka.webp);
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(@as(u32, 3), outcome.got_rotations);
    try std.testing.expectEqual(@as(usize, 1), try rig.read("9.9.9+1", .deadly_assault, 99001));
    // Zones 700001 to 700999 aren't shown at all.
    try std.testing.expectEqual(@as(usize, 0), try rig.read("9.9.9+1", .deadly_assault, 700011));
    try std.testing.expect((try rig.kept()).details.map.contains("99001"));
    try std.testing.expect(rig.has("boss-Monster_TestHusk.webp"));

    // A build whose table can't be read lists nothing, so nothing is asked for either.
    try rig.tmp.dir.deleteFile(std.testing.io, gameinfo.file_name);
    try rig.tmp.dir.deleteFile(std.testing.io, "source/assets/filecfg/ZoneInfoTemplateTb.zon");
    _ = run(rig.context(), .always);
    try std.testing.expectEqual(@as(usize, 1), try rig.read("9.9.9+1", .deadly_assault, 99001));
}

test "after a newer version, a rotation that hadn't ended is read again" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    // By the test's clock it's 2027-01-15 08:00 UTC: 99001 ended 4 hours ago, which some servers haven't had yet.
    const boss = build_boss[0 .. build_boss.len - 1] ++
        \\,"99001":{"sort":9,"en":"Trial","live_begin":"2027-01-01 04:00:00","live_end":"2027-01-15 03:59:59"},
        \\"690541":{"sort":9,"en":"Trial","begin":"2026-11-25 04:00:00","end":"2026-12-25 03:59:59"}}
    ;
    try rig.rotationLists("9.9.9+1", boss, build_shiyu);
    try rig.page("9.9.9+1", .deadly_assault, 99001, testing.nanoka.details_99001);
    try rig.page("9.9.9+1", .deadly_assault, 690541, testing.nanoka.details_690491);
    _ = run(rig.context(), .always);
    try std.testing.expectEqualStrings("9.9.9+1", (try rig.kept()).details.map.get("99001").?.version);
    // The same version has nothing new.
    _ = run(rig.context(), .always);
    for ([_]u32{ 99001, 690541, 690491 }) |id| try std.testing.expectEqual(@as(usize, 1), try rig.read("9.9.9+1", .deadly_assault, id));

    try rig.newer("9.9.9+2", boss, build_shiyu);
    try rig.page("9.9.9+2", .deadly_assault, 99001, try std.mem.replaceOwned(u8, rig.arena.allocator(), testing.nanoka.details_99001, "Plain rule.", "Another rule."));
    try rig.page("9.9.9+2", .shiyu, 61001, testing.nanoka.details_61001);
    const second = run(rig.context(), .always);
    try std.testing.expectEqual(@as(u32, 2), second.got_rotations);
    // Over for good.
    try std.testing.expectEqual(@as(usize, 0), try rig.read("9.9.9+2", .deadly_assault, 690491));
    // A test's end isn't one.
    try std.testing.expectEqual(@as(usize, 1), try rig.read("9.9.9+2", .deadly_assault, 690541));
    const info = try rig.kept();
    try std.testing.expectEqualStrings("Another rule.", info.details.map.get("99001").?.modes[1].stages[0].buffs[1].text[0].text);
    // Its page isn't there, so the one before stays, and is asked for again next time.
    try std.testing.expectEqualStrings("9.9.9+1", info.details.map.get("690541").?.version);
    try std.testing.expectEqual(@as(usize, 1), info.details.map.get("690541").?.modes.len);
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 2), try rig.read("9.9.9+2", .deadly_assault, 690541));
    try std.testing.expectEqual(@as(usize, 1), try rig.read("9.9.9+2", .deadly_assault, 99001));
}

test "a file from before details kept their version has its lists read again, since nanoka may have taken that version away" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = gameinfo.file_name, .data =
        \\{"format":1,"version":"1.0.0","read_at":5,"dated":true,
        \\ "rotations":{"690491":{"kind":"deadly_assault","name":"Made Up Assault","sort":1},"61001":{"kind":"shiyu","name":"Made Up Defense","sort":3}},
        \\ "details":{"690491":{"format":2,"modes":[{"id":690491,"hard":true}]},"61001":{"format":2,"floor":{"number":1}}}}
    });
    const first = run(rig.context(), .when_missing);
    try std.testing.expectEqual(.read, first.lists);
    try std.testing.expectEqual(@as(u32, 2), first.got_rotations);
    try std.testing.expectEqual(@as(usize, 0), rig.asked("https://static.nanoka.cc/zzz/1.0.0/"));
    try std.testing.expectEqualStrings("9.9.9+1", (try rig.kept()).details.map.get("690491").?.version);
    // Once is enough.
    const second = run(rig.context(), .when_missing);
    try std.testing.expectEqual(.kept, second.lists);
    try std.testing.expectEqual(@as(u32, 0), second.got_rotations);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(nanoka.manifest_url));
}

test "details kept without their version are read again once" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = run(rig.context(), .always);
    var info = try rig.kept();
    for (info.details.map.values()) |*details| {
        details.version = "";
        details.settled = false;
    }
    try rig.keep(info);
    for (0..2) |_| _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 2), try rig.read("9.9.9+1", .deadly_assault, 690491));
    try std.testing.expectEqual(@as(usize, 2), try rig.read("9.9.9+1", .shiyu, 61001));
}

/// `build_boss` and `build_shiyu` with rotations in testing: 990541, 990551 and 980661.
const testing_boss = build_boss[0 .. build_boss.len - 1] ++
    \\,"990541":{"sort":9,"en":"Trial","begin":"2026-11-25 04:00:00","end":"2027-02-03 03:59:59"},
    \\"990551":{"sort":9,"en":"Trial","begin":"2026-11-25 04:00:00","end":"2027-02-03 03:59:59"}}
;
const testing_shiyu = build_shiyu[0 .. build_shiyu.len - 1] ++
    \\,"980661":{"sort":9,"en":"Node","begin":"2026-11-25 04:00:00","end":"2027-02-03 03:59:59"}}
;
const texts_address = "https://endgame.moe/api/beta-changes?";
const day_s = 24 * 60 * 60;

fn withTesting(rig: *Rig) !void {
    try rig.create();
    errdefer rig.destroy();
    try rig.forWindow();
    try rig.rotationLists("9.9.9+1", testing_boss, testing_shiyu);
}

test "endgame.moe is asked once a day for the texts of the rotations in testing" {
    var rig: Rig = undefined;
    try withTesting(&rig);
    defer rig.destroy();
    const a = rig.arena.allocator();
    try rig.endgameAt("9.9.9+7", &.{ .{ .deadly_assault, 990541 }, .{ .shiyu, 980661 } }, "{\"9101\":{\"title\":\"\",\"desc\":\"First text.\"}}");
    // It has none for this one.
    const none = try endgame.textsUrl(a, .deadly_assault, 990551, "9.9.9+7");
    try rig.fake.failWith(none, .{ .status = 400 }, 100);

    _ = run(rig.context(), .always);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(endgame.version_url));
    try std.testing.expectEqual(@as(usize, 3), rig.asked(texts_address));
    try std.testing.expectEqualStrings("First text.", try rig.textOf("990541"));
    try std.testing.expectEqualStrings("First text.", try rig.textOf("980661"));
    try std.testing.expectEqualStrings("", try rig.textOf("990551"));
    try std.testing.expectEqual(@as(usize, 3), (try rig.kept()).texts.rotations.map.count());
    // Nothing is said about it.
    try std.testing.expect(!rig.recorder.saw("endgame"));

    // Not again within the day; after it, only its version when there's nothing new.
    rig.now += day_s - 1;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(endgame.version_url));
    rig.now += 1;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 2), rig.asked(endgame.version_url));
    try std.testing.expectEqual(@as(usize, 3), rig.asked(texts_address));
    try std.testing.expectEqualStrings("First text.", try rig.textOf("990541"));

    // Its next version.
    try rig.endgameAt("9.9.9+8", &.{ .{ .deadly_assault, 990541 }, .{ .deadly_assault, 990551 } }, "{\"9101\":{\"desc\":\"Second text.\"}}");
    try rig.fake.put(try endgame.textsUrl(a, .shiyu, 980661, "9.9.9+8"), "<html>Sorry</html>");
    rig.now += day_s;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 6), rig.asked(texts_address));
    try std.testing.expectEqualStrings("Second text.", try rig.textOf("990541"));
    try std.testing.expectEqualStrings("Second text.", try rig.textOf("990551"));
    // A page isn't an answer: what it had stays, and it's asked for again the next day.
    try std.testing.expectEqualStrings("First text.", try rig.textOf("980661"));
    try rig.fake.put(try endgame.textsUrl(a, .shiyu, 980661, "9.9.9+8"), "{\"version\":\"9.9.9+8\",\"buffs\":{\"9101\":{\"desc\":\"Third text.\"}}}");
    rig.now += day_s;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 7), rig.asked(texts_address));
    try std.testing.expectEqualStrings("Third text.", try rig.textOf("980661"));

    // A clock set back doesn't keep it from being asked.
    rig.now -= 100 * day_s;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 5), rig.asked(endgame.version_url));
}

test "endgame.moe is asked at once after nanoka's lists have a newer version" {
    var rig: Rig = undefined;
    try withTesting(&rig);
    defer rig.destroy();
    try rig.endgameAt("9.9.9+7", &.{ .{ .deadly_assault, 990541 }, .{ .deadly_assault, 990551 }, .{ .shiyu, 980661 } }, "{\"9101\":{\"desc\":\"First text.\"}}");
    _ = run(rig.context(), .always);
    _ = run(rig.context(), .always);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(endgame.version_url));

    // 990541 is out: its texts are nanoka's from then on.
    const out = try std.mem.replaceOwned(u8, rig.arena.allocator(), testing_boss, "\"990541\":{\"sort\":9,\"en\":\"Trial\",\"begin\"", "\"990541\":{\"sort\":9,\"en\":\"Trial\",\"live_end\":\"2027-02-03 03:59:59\",\"live_begin\"");
    try rig.newer("9.9.9+2", out, testing_shiyu);
    _ = run(rig.context(), .always);
    try std.testing.expectEqual(@as(usize, 2), rig.asked(endgame.version_url));
    try std.testing.expectEqual(@as(usize, 3), rig.asked(texts_address));
    try std.testing.expectError(error.NotKept, rig.textOf("990541"));
    try std.testing.expectEqualStrings("First text.", try rig.textOf("990551"));
}

test "with endgame.moe out of reach its texts stay, and it's asked again a day later" {
    var rig: Rig = undefined;
    try withTesting(&rig);
    defer rig.destroy();
    try rig.endgameAt("9.9.9+7", &.{ .{ .deadly_assault, 990541 }, .{ .deadly_assault, 990551 }, .{ .shiyu, 980661 } }, "{\"9101\":{\"desc\":\"First text.\"}}");
    _ = run(rig.context(), .always);
    const said = rig.recorder.log.written().len;

    rig.now += day_s;
    try rig.fake.failWith("https://endgame.moe/", .{ .err = error.ConnectionRefused }, 2);
    _ = run(rig.context(), .when_missing);
    try std.testing.expect(rig.recorder.noted("names and pictures: buff texts from endgame.moe: CantConnect"));
    try std.testing.expectEqual(@as(usize, 2), rig.asked(endgame.version_url));
    try std.testing.expectEqualStrings("First text.", try rig.textOf("990541"));
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 2), rig.asked(endgame.version_url));
    rig.now += day_s;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 3), rig.asked(endgame.version_url));

    // An answer in another shape is the same.
    rig.now += day_s;
    try rig.fake.put(endgame.version_url, "{\"rows\":[]}");
    _ = run(rig.context(), .when_missing);
    try std.testing.expect(rig.recorder.noted("names and pictures: buff texts from endgame.moe: SiteChanged"));
    try std.testing.expectEqualStrings("First text.", try rig.textOf("990541"));
    try std.testing.expectEqualStrings("", rig.recorder.log.written()[said..]);
}

/// Saves fresher names while endgame.moe is asked for its version, as a task might.
const SaveMeanwhile = struct {
    var rig: *Rig = undefined;
    var inner: net_mod.Net = undefined;

    fn get(context: ?*anyopaque, url: []const u8, out: *std.Io.Writer) anyerror!u16 {
        if (std.mem.eql(u8, url, endgame.version_url)) {
            var fresher = try rig.kept();
            try fresher.agents.map.put(rig.arena.allocator(), "1011", .{ .name = "Fresher Name" });
            try rig.keep(fresher);
        }
        return inner.getFn(context, url, out);
    }
};

test "endgame.moe's texts are laid over gameinfo.json as it's kept then" {
    var rig: Rig = undefined;
    try withTesting(&rig);
    defer rig.destroy();
    try rig.endgameAt("9.9.9+7", &.{.{ .deadly_assault, 990541 }}, "{\"9101\":{\"desc\":\"First text.\"}}");
    SaveMeanwhile.rig = &rig;
    SaveMeanwhile.inner = rig.fake.net();
    var ctx = rig.context();
    ctx.net.getFn = SaveMeanwhile.get;
    _ = run(ctx, .always);
    try std.testing.expectEqualStrings("Fresher Name", (try rig.kept()).agents.map.get("1011").?.name.?);
    try std.testing.expectEqualStrings("First text.", try rig.textOf("990541"));
}

/// Stops the start check once the first rotation's texts were asked for.
const StopAfterTexts = struct {
    var stop: std.atomic.Value(bool) = .init(false);
    var inner: net_mod.Net = undefined;

    fn get(context: ?*anyopaque, url: []const u8, out: *std.Io.Writer) anyerror!u16 {
        const status = try inner.getFn(context, url, out);
        if (std.mem.startsWith(u8, url, texts_address)) stop.store(true, .release);
        return status;
    }
};

test "paused part-way through endgame.moe's texts, the check asks for the rest when it carries on" {
    var rig: Rig = undefined;
    try withTesting(&rig);
    defer rig.destroy();
    try rig.endgameAt("9.9.9+7", &.{ .{ .deadly_assault, 990541 }, .{ .deadly_assault, 990551 }, .{ .shiyu, 980661 } }, "{\"9101\":{\"desc\":\"First text.\"}}");
    StopAfterTexts.stop.store(false, .release);
    StopAfterTexts.inner = rig.fake.net();
    var ctx = rig.context();
    ctx.net.getFn = StopAfterTexts.get;
    ctx.pictures.?.stop = &StopAfterTexts.stop;
    try std.testing.expect(run(ctx, .always).stopped);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(texts_address));

    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(usize, 3), rig.asked(texts_address));
    for ([_][]const u8{ "990541", "990551", "980661" }) |id| try std.testing.expectEqualStrings("First text.", try rig.textOf(id));
}

test "a second check asks only for what's missing" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = run(rig.context(), .always);

    rig.fake.requests = 0;
    var from = rig.recorder.log.written().len;
    const second = run(rig.context(), .always);
    // The lists, then the three missing pictures' pages (nanoka's lists name no picture for them).
    try std.testing.expectEqual(@as(usize, 8 + 3), rig.fake.requests);
    try std.testing.expectEqualStrings(read_line ++
        "info: Looking for 3 pictures the window doesn't have yet...\n" ++
        "info: 3 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n", rig.recorder.log.written()[from..]);
    try std.testing.expectEqual(@as(u32, 0), second.got_pictures + second.got_rotations);
    try std.testing.expectEqual(@as(u32, 3), second.not_found);

    for ([_][]const u8{ "w-engine-12016.png", "disc-set-317.png", "bangboo-50001.png" }) |name| {
        var buffer: [64]u8 = undefined;
        try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "images/{s}", .{name}), .data = testing.gachabase.png });
    }
    rig.fake.requests = 0;
    rig.watch.counts = 0;
    rig.watch.ended = false;
    from = rig.recorder.log.written().len;
    const third = run(rig.context(), .always);
    try std.testing.expectEqual(@as(usize, 8), rig.fake.requests);
    try std.testing.expectEqualStrings(read_line ++ "info: The window has every picture and rotation already.\n", rig.recorder.log.written()[from..]);
    try std.testing.expectEqual(@as(u32, 0), third.not_found + third.left);
    try std.testing.expectEqual(@as(usize, 0), rig.watch.counts);
    try std.testing.expect(!rig.watch.ended);
}

test "at the window's opening with nothing missing the check says nothing and asks nothing" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = run(rig.context(), .always);
    // The three that aren't on the sites, put there by hand.
    for ([_][]const u8{ "w-engine-12016.png", "disc-set-317.png", "bangboo-50001.png" }) |name| {
        var buffer: [64]u8 = undefined;
        try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = try std.fmt.bufPrint(&buffer, "images/{s}", .{name}), .data = testing.gachabase.png });
    }

    rig.fake.requests = 0;
    rig.watch.counts = 0;
    const said = rig.recorder.log.written().len;
    const noted = rig.recorder.notes.written().len;
    const outcome = run(rig.context(), .when_missing);
    try std.testing.expectEqual(.kept, outcome.lists);
    try std.testing.expectEqual(@as(usize, 0), rig.fake.requests);
    try std.testing.expectEqualStrings("", rig.recorder.log.written()[said..]);
    try std.testing.expectEqualStrings("", rig.recorder.notes.written()[noted..]);
    try std.testing.expectEqual(@as(usize, 0), rig.watch.background_said);
    try std.testing.expectEqual(@as(usize, 0), rig.watch.counts);
    // With `always`, the line still says so.
    _ = run(rig.context(), .always);
    try std.testing.expect(rig.recorder.saw("info: The window has every picture and rotation already.\n"));
}

test "in the background the check says it's getting them once, as soon as the first rotation has come" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    // The window's first opening: no lists kept, so they're read first, and said as always.
    const outcome = run(rig.context(), .when_missing);
    try std.testing.expectEqual(.read, outcome.lists);
    try std.testing.expectEqual(@as(u32, 12), outcome.got_pictures);
    try std.testing.expectEqualStrings(read_line ++ background_info ++ "info: Got 12 pictures and 2 rotations.\n", rig.recorder.log.written());
    try std.testing.expectEqual(@as(usize, 1), rig.watch.background_said);
    // Before it: nanoka's manifest, its seven lists, and the first rotation's details, which came.
    const before = rig.recorder.notes.written()[0..rig.watch.notes_at_background];
    try std.testing.expectEqual(@as(usize, 8 + 1), std.mem.count(u8, before, "GET "));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, before, "/en/boss/") + std.mem.count(u8, before, "/en/shiyu/"));
    try std.testing.expect(std.mem.indexOf(u8, before, "gachabase") == null);
    try std.testing.expectEqual(@as(usize, 8 + 2 + 20), rig.fake.requests);
}

test "in the background the check says it's getting them once, right after the first picture is kept" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = run(rig.context(), .always);
    for ([_][]const u8{ "images/agent-1011.png", "images/w-engine-14164.png" }) |name| try rig.tmp.dir.deleteFile(std.testing.io, name);
    rig.watch.look_for = .{ .dir = rig.tmp.dir, .path = "images/agent-1011.png" };

    const said = rig.recorder.log.written().len;
    const noted = rig.recorder.notes.written().len;
    const outcome = run(rig.context(), .when_missing);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_pictures);
    try std.testing.expectEqualStrings(background_info ++ "info: Got 2 pictures.\n", rig.recorder.log.written()[said..]);
    try std.testing.expectEqual(@as(usize, 1), rig.watch.background_said);
    // Said once agent 1011's page and picture had come and the picture was kept, before anything else.
    try std.testing.expect(rig.watch.there_at_background);
    const before = rig.recorder.notes.written()[noted..rig.watch.notes_at_background];
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, before, "GET "));
    try std.testing.expect(std.mem.indexOf(u8, before, "agents/1011") != null);
}

test "at the window's opening the kept lists aren't read again, but what's missing still is" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = run(rig.context(), .always);
    try rig.tmp.dir.deleteFile(std.testing.io, "images/agent-1011.png");

    rig.fake.requests = 0;
    const from = rig.recorder.log.written().len;
    const outcome = run(rig.context(), .when_missing);
    try std.testing.expectEqual(.kept, outcome.lists);
    try std.testing.expect(rig.has("agent-1011.png"));
    try std.testing.expectEqual(@as(u32, 1), outcome.got_pictures);
    // agent 1011's page and picture, and the pages of the three that aren't on the sites.
    try std.testing.expectEqual(@as(usize, 2 + 3), rig.fake.requests);
    // That it's getting them, and what it got, are said; the rest is in the log.
    try std.testing.expectEqualStrings(background_info ++ "info: Got 1 picture.\n", rig.recorder.log.written()[from..]);
    try std.testing.expectEqual(@as(usize, 1), rig.watch.background_said);
    try std.testing.expect(rig.recorder.noted("Looking for 4 pictures the window doesn't have yet...\n"));
    try std.testing.expect(rig.recorder.noted("3 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n"));
}

test "in the background a check that gets nothing says nothing, and notes why" {
    defer zift.clearStop();
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    _ = run(rig.context(), .always);
    var said = rig.recorder.log.written().len;

    // Three pictures no site has: asked for, but nothing comes, so nothing is said.
    const asked = rig.fake.requests;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqual(asked + 3, rig.fake.requests);
    try std.testing.expectEqualStrings("", rig.recorder.log.written()[said..]);
    try std.testing.expect(rig.recorder.noted("Looking for 3 pictures the window doesn't have yet...\n"));
    try std.testing.expect(rig.recorder.noted("3 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n"));

    // gachabase out of reach.
    try rig.tmp.dir.deleteFile(std.testing.io, "images/agent-1011.png");
    try rig.fake.failWith(testing.gachabase.page_address, .{ .err = error.ConnectionResetByPeer }, 100);
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqualStrings("", rig.recorder.log.written()[said..]);
    try std.testing.expect(rig.recorder.noted("Couldn't reach zzz.gachabase.net, so 4 pictures are looked for again when the window next opens.\n"));
    try std.testing.expectEqual(@as(usize, 0), rig.watch.background_said);

    // A task's Stop after one picture: that it was getting them, and that one, are said.
    said = rig.recorder.log.written().len;
    for ([_][]const u8{ "images/element-Physical.webp", "images/element-Fire.webp" }) |name| try rig.tmp.dir.deleteFile(std.testing.io, name);
    rig.pictures.?.shrink = sameThenTaskStop;
    const stopped = run(rig.context(), .when_missing);
    try std.testing.expect(stopped.stopped);
    try std.testing.expectEqualStrings(background_info ++ "info: Got 1 picture.\n", rig.recorder.log.written()[said..]);
    try std.testing.expect(rig.recorder.noted("Stopped getting pictures; the rest are looked for again when the window next opens.\n"));
    try std.testing.expectEqual(@as(usize, 1), rig.watch.background_said);
}

test "when a site stops answering, nothing more is asked of it, and the other still fills gaps" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    try rig.fake.failWith(testing.gachabase.page_address, .{ .err = error.ConnectionResetByPeer }, 100);
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(@as(usize, 1), rig.asked(testing.gachabase.page_address));
    try std.testing.expectEqual(@as(usize, 0), rig.asked("https://cdn.gachabase.net/"));
    try std.testing.expect(rig.recorder.noted("names and pictures: agent-1011 from zzz.gachabase.net: ConnectionDropped"));

    for ([_][]const u8{ "agent-1991.webp", "boss-Monster_TestGolem.webp", "element-Physical.webp", "element-Fire.webp", "element-Ice.webp", "element-Electric.webp", "element-Ether.webp", "element-Wind.webp" }) |name| {
        try std.testing.expect(rig.has(name));
    }
    try std.testing.expectEqual(@as(usize, 8), try rig.pictureCount());
    try std.testing.expectEqual(@as(u32, 8), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    try std.testing.expectEqual(@as(u32, 7), outcome.left);
    try std.testing.expectEqual(@as(u32, 0), outcome.not_found);
    try std.testing.expectEqualStrings(read_line ++
        "info: Looking for 15 pictures and 2 rotations the window doesn't have yet...\n" ++
        "info: Got 8 pictures and 2 rotations.\n" ++
        "info: Couldn't reach zzz.gachabase.net, so 7 pictures are looked for again when the window next opens.\n", rig.recorder.log.written());
}

test "a picture that doesn't come in time is looked for again, and its site is still asked" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    rig.fake.stalls = std.testing.io;
    rig.fake.stalls_only = testing.gachabase.picture("madeup1011.png");
    rig.pictures.?.picture_ms = 200;
    const outcome = run(rig.context(), .always);
    try std.testing.expect(!rig.has("agent-1011.png"));
    try std.testing.expect(rig.recorder.noted("names and pictures: agent-1011 from zzz.gachabase.net: TimedOut"));
    // gachabase isn't taken as down: the rest still come from it.
    for ([_][]const u8{ "w-engine-14164.png", "disc-set-328.png", "bangboo-54001.png" }) |name| try std.testing.expect(rig.has(name));
    try std.testing.expectEqual(@as(u32, 11), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 3), outcome.not_found);
    try std.testing.expectEqual(@as(u32, 1), outcome.left);
    try std.testing.expect(rig.recorder.saw("info: Couldn't reach zzz.gachabase.net, so 1 picture is looked for again when the window next opens.\n"));
}

test "nanoka out of reach for the lists isn't asked again for rotations or pictures" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    try rig.fake.failWith("https://static.nanoka.cc/", .{ .err = error.ConnectionResetByPeer }, 100);
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.@"unreachable", outcome.lists);
    try std.testing.expectEqual(@as(usize, 1), rig.asked("https://static.nanoka.cc/"));
    // No lists were ever read, so there are no rotations and no nanoka picture names: gachabase's four
    // pictures are got, its three 404s and agent 1991's page without one are not found, and the six
    // attributes are left.
    try std.testing.expectEqual(@as(u32, 4), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 4), outcome.not_found);
    try std.testing.expectEqual(@as(u32, 6), outcome.left);
    try std.testing.expectEqualStrings("info: Couldn't reach zzz.nanoka.cc for the newest names, so the ones ZZZPSTools already has are used.\n" ++
        "info: Looking for 14 pictures the window doesn't have yet...\n" ++
        "info: Got 4 pictures.\n" ++
        "info: Couldn't reach zzz.nanoka.cc, so 6 pictures are looked for again when the window next opens.\n" ++
        "info: 4 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n", rig.recorder.log.written());
}

test "a body that isn't a picture is never kept" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    try rig.fake.put(testing.gachabase.picture("madeup1011.png"), "<html>error</html>");
    try rig.fake.put(testing.gachabase.picture("madeup32800.png"), "");
    const outcome = run(rig.context(), .always);
    for ([_][]const u8{ "agent-1011.png", "agent-1011.webp", "agent-1011.jpg", "disc-set-328.png", "disc-set-328.webp", "disc-set-328.jpg" }) |name| {
        try std.testing.expect(!rig.has(name));
    }
    try std.testing.expect(rig.recorder.noted("names and pictures: agent-1011 from zzz.gachabase.net: NotAPicture"));
    try std.testing.expect(rig.recorder.noted("names and pictures: disc-set-328 from zzz.gachabase.net: NotAPicture"));
    // gachabase isn't taken as down: the rest still come from it.
    try std.testing.expect(rig.has("w-engine-14164.png"));
    try std.testing.expect(rig.has("bangboo-54001.png"));
    try std.testing.expectEqual(@as(u32, 10), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 5), outcome.not_found);
    try std.testing.expectEqual(@as(u32, 0), outcome.left);
    try std.testing.expect(rig.recorder.saw("info: 5 pictures aren't on the sites yet, so they're looked for again when the window next opens.\n"));
    try std.testing.expect(!rig.recorder.saw("Couldn't reach"));
}

/// Tests: `Pictures.gpa`, whose bytes in use `sameAndMeasured` reads.
var measured: ?*std.testing.FailingAllocator = null;
/// The most of it in use as a small picture came.
var in_use_at_small: usize = 0;

/// Tests: pictures kept as they came; as a small one comes, how much of `measured` is in use is kept.
fn sameAndMeasured(_: std.mem.Allocator, bytes: []const u8, ext: gameinfo.Ext) error{OutOfMemory}!picture.Shrunk {
    if (measured) |gpa| if (bytes.len < 1024) {
        in_use_at_small = @max(in_use_at_small, gpa.allocated_bytes - gpa.freed_bytes);
    };
    return .{ .bytes = bytes, .ext = ext };
}

test "each picture's memory is given back after it" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    // Agent 1011's picture, the first asked for, is 4 MiB; the pictures after it are small.
    const big = try rig.arena.allocator().alloc(u8, 4 * 1024 * 1024);
    @memset(big, 0);
    @memcpy(big[0..testing.gachabase.png.len], testing.gachabase.png);
    try rig.fake.put(testing.gachabase.picture("madeup1011.png"), big);
    var gpa: std.testing.FailingAllocator = .init(std.testing.allocator, .{});
    measured = &gpa;
    defer measured = null;
    in_use_at_small = 0;
    rig.pictures.?.gpa = gpa.allocator();
    rig.pictures.?.shrink = sameAndMeasured;
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(@as(u32, 12), outcome.got_pictures);
    try std.testing.expect(rig.has("agent-1011.png"));
    // Well under the big one's 4 MiB: given back after it, not kept for the next.
    try std.testing.expect(in_use_at_small > 0);
    try std.testing.expect(in_use_at_small < 1024 * 1024);
}

var stop_pressed: std.atomic.Value(bool) = .init(false);

/// Tests: pictures kept as they came, with the window's start check paused (its own flag) after the first.
fn sameThenStop(_: std.mem.Allocator, bytes: []const u8, ext: gameinfo.Ext) error{OutOfMemory}!picture.Shrunk {
    stop_pressed.store(true, .release);
    return .{ .bytes = bytes, .ext = ext };
}

/// Tests: pictures kept as they came, with a task's Stop (zift's flag) pressed after the first.
fn sameThenTaskStop(_: std.mem.Allocator, bytes: []const u8, ext: gameinfo.Ext) error{OutOfMemory}!picture.Shrunk {
    zift.requestStop();
    return .{ .bytes = bytes, .ext = ext };
}

test "a task's Stop ends the check early, keeps what it got, and says so" {
    defer zift.clearStop();
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    rig.pictures.?.shrink = sameThenTaskStop;
    const outcome = run(rig.context(), .always);
    try std.testing.expect(outcome.stopped);
    try std.testing.expectEqual(@as(usize, 1), try rig.pictureCount());
    try std.testing.expect(rig.has("agent-1011.png"));
    try std.testing.expectEqual(@as(u32, 1), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    try std.testing.expectEqual(@as(u32, 14), outcome.left);
    try std.testing.expectEqualStrings(read_line ++
        "info: Looking for 15 pictures and 2 rotations the window doesn't have yet...\n" ++
        "info: Got 1 picture and 2 rotations.\n" ++
        "info: Stopped getting pictures; the rest are looked for again when the window next opens.\n", rig.recorder.log.written());
    try std.testing.expectEqual(@as(usize, 2), (try rig.kept()).details.map.count());
    try std.testing.expect(rig.watch.ended);
}

test "a pause of the window's start check ends it early and keeps what it got, without the Stopped line" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    stop_pressed.store(false, .release);
    rig.pictures.?.shrink = sameThenStop;
    rig.pictures.?.stop = &stop_pressed;
    const outcome = run(rig.context(), .when_missing);
    try std.testing.expect(outcome.stopped);
    try std.testing.expectEqual(@as(usize, 1), try rig.pictureCount());
    try std.testing.expectEqual(@as(u32, 1), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    try std.testing.expectEqual(@as(u32, 14), outcome.left);
    // It carries on after the task in the same launch, so "looked for again when the window next
    // opens" would be untrue. In the background only that it's getting them, and what was got, are said.
    try std.testing.expectEqualStrings(read_line ++ background_info ++ "info: Got 1 picture and 2 rotations.\n", rig.recorder.log.written());
    try std.testing.expect(rig.recorder.noted("Looking for 15 pictures and 2 rotations the window doesn't have yet...\n"));
    try std.testing.expect(!rig.recorder.noted("Stopped getting pictures"));
    try std.testing.expect(rig.watch.ended);

    // Paused before its first request, it says nothing at all.
    try rig.tmp.dir.deleteFile(std.testing.io, "images/agent-1011.png");
    const said = rig.recorder.log.written().len;
    const asked = rig.fake.requests;
    stop_pressed.store(true, .release);
    try std.testing.expect(run(rig.context(), .when_missing).stopped);
    try std.testing.expectEqualStrings("", rig.recorder.log.written()[said..]);
    try std.testing.expectEqual(asked, rig.fake.requests);
}

test "pictures that can't be saved end the check softly" {
    var rig: Rig = undefined;
    try rig.create();
    defer rig.destroy();
    try rig.forWindow();
    try rig.tmp.dir.writeFile(std.testing.io, .{ .sub_path = gameinfo.images, .data = "not a folder" });
    const outcome = run(rig.context(), .always);
    try std.testing.expectEqual(.read, outcome.lists);
    try std.testing.expectEqual(@as(u32, 0), outcome.got_pictures);
    try std.testing.expectEqual(@as(u32, 2), outcome.got_rotations);
    try std.testing.expectEqual(@as(u32, 15), outcome.left);
    try std.testing.expectEqualStrings(read_line ++
        "info: Looking for 15 pictures and 2 rotations the window doesn't have yet...\n" ++
        "info: Got 2 rotations.\n" ++
        "info: Couldn't save pictures in the images folder, so they're looked for again when the window next opens.\n", rig.recorder.log.written());
    // No picture was asked for.
    try std.testing.expectEqual(@as(usize, 8 + 2), rig.fake.requests);
    const info = try rig.kept();
    try std.testing.expectEqualStrings("9.9.9+1", info.version);
    try std.testing.expectEqual(@as(usize, 2), info.details.map.count());

    // In the background it's only noted: nothing came, so nothing is said.
    const said = rig.recorder.log.written().len;
    _ = run(rig.context(), .when_missing);
    try std.testing.expectEqualStrings("", rig.recorder.log.written()[said..]);
    try std.testing.expect(rig.recorder.noted("Looking for 15 pictures the window doesn't have yet...\n"));
    try std.testing.expect(rig.recorder.noted("Couldn't save pictures in the images folder, so they're looked for again when the window next opens.\n"));
}

test "nanoka and gachabase still read as this version expects (only with ZZZPSTOOLS_NETWORK_TESTS)" {
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_NETWORK_TESTS") catch false)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var http: net_mod.Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var environ = try std.testing.environ.createMap(a);
    http.client.initDefaultProxies(a, &environ) catch {};
    const network = http.net();

    const lists: net_mod.Fetch = .{ .limit_ms = list_limit_ms, .max_bytes = list_max };
    const version = try nanoka.latest(a, try network.fetch(a, io, nanoka.manifest_url, lists));
    // All seven lists, each under its cap (a body as long as the cap was cut there).
    var info: gameinfo.Info = .{};
    for (std.enums.values(nanoka.List)) |list| {
        const bytes = try network.fetch(a, io, try nanoka.listUrl(a, version, list), lists);
        try std.testing.expect(bytes.len < list_max);
        try nanoka.readList(a, &info, list, bytes);
    }
    try std.testing.expect(info.agents.map.count() > 0);

    // The newest Deadly Assault and Shiyu Defense rotations the lists name, their pages under the cap.
    for ([_]gameinfo.RotationKind{ .deadly_assault, .shiyu }) |kind| {
        var newest: ?struct { id: u32, sort: u32 } = null;
        for (info.rotations.map.keys(), info.rotations.map.values()) |key, rotation| {
            if (rotation.kind != kind) continue;
            if (newest == null or rotation.sort > newest.?.sort) newest = .{ .id = try std.fmt.parseInt(u32, key, 10), .sort = rotation.sort };
        }
        const id = (newest orelse return error.TestNoRotation).id;
        const bytes = try network.fetch(a, io, try nanoka.detailsUrl(a, version, kind, id), .{ .limit_ms = page_limit_ms, .max_bytes = details_max });
        try std.testing.expect(bytes.len < details_max);
        _ = try nanoka.readDetails(a, kind, id, bytes, info.terms);
    }

    const url = (try gachabase.pageUrl(a, .agent, 1011)).?;
    const page = try network.fetch(a, io, url, .{ .limit_ms = page_limit_ms, .max_bytes = gachabase.page_max, .page = true });
    try std.testing.expect(try gachabase.pictureUrl(a, page) != null);
}
