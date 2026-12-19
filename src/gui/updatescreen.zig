//! The Update screen's words (gui-design spec 11): what one update check found, worded for the
//! window as JSON, and what the Update reminders and badges need to know. No I/O: `Inputs` holds
//! everything the check found, and every word and rule here has a test. The page only draws.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("../catalog.zig");
const commits = @import("../commits.zig");
const events_mod = @import("../events.zig");
const game = @import("../game.zig");
const hosts = @import("../hosts.zig");
const mirror = @import("../mirror.zig");
const older = @import("../older.zig");
const rollback = @import("../rollback.zig");
const setup = @import("../setup.zig");
const state_mod = @import("../state.zig");
const status = @import("../status.zig");
const update = @import("../update.zig");
const selfupdate = @import("../selfupdate.zig");
const build_options = @import("build_options");
const words = @import("../words.zig");
const setupscreen = @import("setupscreen.zig");
const wording = @import("wording.zig");
const worker = @import("worker.zig");

/// "Checked just now" (under a minute, or a time ahead of now), "Last checked 12 min ago",
/// "Last checked 3 h ago" (under 48 hours), "Last checked 2 days ago"; null when `then` is 0.
pub fn checkedText(allocator: std.mem.Allocator, now: i64, then: i64) !?[]const u8 {
    if (then == 0) return null;
    const seconds = now - then;
    if (seconds < 60) return try allocator.dupe(u8, "Checked just now");
    if (seconds < 3600) return try std.fmt.allocPrint(allocator, "Last checked {d} min ago", .{@divFloor(seconds, 60)});
    if (seconds < 48 * 3600) return try std.fmt.allocPrint(allocator, "Last checked {d} h ago", .{@divFloor(seconds, 3600)});
    return try std.fmt.allocPrint(allocator, "Last checked {d} days ago", .{@divFloor(seconds, 86400)});
}

const month_names = [_][]const u8{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" };

/// `2026-11-01` → "1 Nov" in `this_year`, "1 Nov 2025" in another; anything else as it is.
pub fn dateText(allocator: std.mem.Allocator, date: []const u8, this_year: u16) ![]const u8 {
    if (date.len != 10 or date[4] != '-' or date[7] != '-') return allocator.dupe(u8, date);
    const year = std.fmt.parseInt(u16, date[0..4], 10) catch return allocator.dupe(u8, date);
    const month = std.fmt.parseInt(u8, date[5..7], 10) catch return allocator.dupe(u8, date);
    const day = std.fmt.parseInt(u8, date[8..10], 10) catch return allocator.dupe(u8, date);
    if (month < 1 or month > 12 or day < 1 or day > 31) return allocator.dupe(u8, date);
    const name = month_names[month - 1];
    if (year == this_year) return std.fmt.allocPrint(allocator, "{d} {s}", .{ day, name });
    return std.fmt.allocPrint(allocator, "{d} {s} {d}", .{ day, name, year });
}

/// A commit as the window shows it: `commits.shown`'s title and details, `dateText`, the game version.
pub const Commit = struct { id: []const u8, short: []const u8, title: []const u8, details: []const u8, date: []const u8, version: []const u8 };

pub fn commitOf(allocator: std.mem.Allocator, commit: commits.Commit, version: []const u8, this_year: u16) !Commit {
    const shown = try commits.shown(allocator, commit.message);
    return .{
        .id = commit.id,
        .short = shortOf(commit.id),
        .title = if (shown.title.len > 0) shown.title else commit.summary,
        .details = shown.details,
        .date = try dateText(allocator, commit.date, this_year),
        .version = if (version.len > 0) version else "version unknown",
    };
}

fn shortOf(commit: []const u8) []const u8 {
    return commit[0..@min(commit.len, 12)];
}

/// What one check found, before it's worded.
pub const Inputs = struct {
    facts: status.Facts,
    /// The newest server commit's message, when it could be looked up.
    newest_commit: ?commits.Commit = null,
    unfinished: ?zift.UnfinishedKind = null,
    back: rollback.Verdict,
    now: i64,
    /// The servers Setup offers: only these are named under Other servers.
    offered: []const catalog.Source = &catalog.offered,
};

/// The screen's JSON; `others` apart, since they show only with that setting on.
pub const Worded = struct { screen: []const u8, others: []const u8, news: News };

/// What the reminders and badges need.
/// `installable`: ZZZPSTools can install `newer_release` itself (Update ZZZPSTools).
pub const News = struct { available: bool = false, partway: bool = false, other: ?[]const u8 = null, newer_release: ?[]const u8 = null, installable: bool = false };

const Installed = struct { title: []const u8, commits: []const u8, note: ?[]const u8 };
const Problem = struct { text: []const u8, reason: ?[]const u8 };
const Row = struct {
    kind: []const u8,
    title: []const u8,
    note: ?[]const u8 = null,
    button: ?[]const u8 = null,
    pick: ?[]const u8 = null,
    commit: ?Commit = null,
};
const Older = struct { off: ?[]const u8 };
const Other = struct { title: []const u8, note: []const u8, button: []const u8 };

/// Go back: `{"can": true, title, note, button}` or `{"can": false, reason}`.
const Back = struct {
    can: bool,
    title: []const u8 = "",
    note: []const u8 = "",
    button: []const u8 = "",
    reason: []const u8 = "",

    pub fn jsonStringify(self: Back, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("can");
        try jw.write(self.can);
        if (self.can) {
            try jw.objectField("title");
            try jw.write(self.title);
            try jw.objectField("note");
            try jw.write(self.note);
            try jw.objectField("button");
            try jw.write(self.button);
        } else {
            try jw.objectField("reason");
            try jw.write(self.reason);
        }
        try jw.endObject();
    }
};

const Screen = struct {
    installed: ?Installed,
    failed: ?[]const u8,
    problem: ?Problem,
    available: []const Row,
    older: Older,
    back: Back,
    tool: ?Tool,
};

/// The ZZZPSTools section: a newer release and its button, which runs `call` (`update.tool`, or
/// `release.open` when ZZZPSTools can't install that release itself).
const Tool = struct { title: []const u8, button: []const u8, call: []const u8 };

/// A newer ZZZPSTools, for the screen's section and the news.
const ToolNews = struct { tool: ?Tool = null, version: ?[]const u8 = null, installable: bool = false };

fn toolNews(allocator: std.mem.Allocator, current: []const u8, release: status.Release) !ToolNews {
    const newer = switch (release) {
        .newer => |found| found,
        else => return .{},
    };
    const installable = newer.installable != null;
    return .{
        .tool = .{
            .title = try std.fmt.allocPrint(allocator, "ZZZPSTools {s} is available (this is {s}).", .{ newer.version, current }),
            .button = if (installable) tool_button else "Open the download page",
            .call = if (installable) "update.tool" else "release.open",
        },
        .version = newer.version,
        .installable = installable,
    };
}

/// The button, and the task's label, that update ZZZPSTools itself.
pub const tool_button = "Update ZZZPSTools";

const finish_first = "Finish the update that stopped first.";

/// The screen's JSON, the other servers' JSON and the news, from what one check found.
pub fn word(allocator: std.mem.Allocator, inputs: Inputs) !Worded {
    const tool = try toolNews(allocator, inputs.facts.version, inputs.facts.release);
    const install = inputs.facts.install orelse {
        const not_set_up = "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.";
        const found = try wording.forWindow(allocator, wording.rows, not_set_up);
        return failedWorded(allocator, if (found) |f| f.text else not_set_up, tool);
    };

    const this_year = yearOf(inputs.now);
    const build = install.build;
    const client = build.selection.client_version;
    const game_version: ?[]const u8 = if (install.game) |g| switch (g.found) {
        .version => |version| if (version.len > 0) version else null,
        .unreadable => null,
    } else null;
    const stopped: ?state_mod.SteppedUpdate = if (install.game) |g| g.stopped else null;
    const partway = inputs.unfinished != null or stopped != null;
    const mismatch = !partway and game_version != null and !std.mem.eql(u8, game_version.?, client);

    var rows: std.ArrayList(Row) = .empty;
    var older_off: ?[]const u8 = null;
    if (partway) {
        older_off = finish_first;
        try rows.append(allocator, .{
            .kind = "finish",
            .title = "An update stopped part-way",
            .note = try finishNote(allocator, inputs.unfinished, stopped, game_version),
            .button = "Finish it",
            .pick = "finish",
        });
    } else if (mismatch) {
        older_off = "Set up again first: the game and the installed server are for different versions.";
        try rows.append(allocator, .{
            .kind = "mismatch",
            .title = try std.fmt.allocPrint(allocator, "The game is {s}, but the installed server is for {s}.", .{ game_version.?, client }),
            .note = "Setup can update the game with a .ziff update file, or install a version for this game.",
            .button = "Go to Setup",
        });
    } else {
        if (install.newer_client) |newer| {
            try rows.append(allocator, .{
                .kind = "game",
                .title = try std.fmt.allocPrint(allocator, "{s}: the newest game version", .{newer.version}),
                .note = try update.likelyNote(allocator, client, newer.version, newer.likely),
                .button = "Update",
                .pick = "newest_game",
            });
        }
        if (catalog.newerCommits(install.listing.entries, build.selection)) |newest| {
            try rows.append(allocator, .{
                .kind = "build",
                .title = try std.fmt.allocPrint(allocator, "The newest server and patch for {s}", .{client}),
                .note = if (build.picked)
                    "No update file needed. It replaces the commit you picked on purpose."
                else
                    "No update file needed.",
                .button = "Update",
                .pick = "newest_build",
                .commit = if (inputs.newest_commit) |commit| try commitOf(allocator, commit, newest.client_version, this_year) else null,
            });
        }
        if (rows.items.len == 0) try rows.append(allocator, .{ .kind = "none", .title = "You're up to date" });
    }

    const others = try otherServers(allocator, install, inputs.offered);
    const screen: Screen = .{
        .installed = .{
            .title = try setupscreen.installedTitle(allocator, build.selection),
            .commits = try std.fmt.allocPrint(allocator, "Server {s}, patch {s}", .{ shortOf(build.selection.server.commit), shortOf(build.selection.patch.commit) }),
            .note = try pickedNote(allocator, build, install.newest),
        },
        .failed = null,
        .problem = if (install.catalog_problem) |*problem| .{
            .text = try status.problemLine(allocator, problem.*),
            .reason = try words.reasonText(allocator, problem.err, if (problem.failure) |*failure| failure else null),
        } else null,
        .available = rows.items,
        .older = .{ .off = older_off },
        .back = try backOf(allocator, inputs.back),
        .tool = tool.tool,
    };
    return .{
        .screen = try std.json.Stringify.valueAlloc(allocator, screen, .{}),
        .others = try std.json.Stringify.valueAlloc(allocator, others, .{}),
        .news = .{
            .available = install.newer_client != null or install.newer_commits != null,
            .partway = partway,
            .other = if (others.len > 0) others[0].name else null,
            .newer_release = tool.version,
            .installable = tool.installable,
        },
    };
}

/// A screen with nothing to show but `failed`.
fn failedWorded(allocator: std.mem.Allocator, failed: []const u8, tool: ToolNews) !Worded {
    const screen: Screen = .{
        .installed = null,
        .failed = failed,
        .problem = null,
        .available = &.{},
        .older = .{ .off = null },
        .back = .{ .can = false },
        .tool = tool.tool,
    };
    return .{
        .screen = try std.json.Stringify.valueAlloc(allocator, screen, .{}),
        .others = "[]",
        .news = .{ .newer_release = tool.version, .installable = tool.installable },
    };
}

fn yearOf(now: i64) u16 {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(now, 0)) };
    return epoch.getEpochDay().calculateYearDay().year;
}

fn pickedNote(allocator: std.mem.Allocator, build: state_mod.Build, newest: ?status.Newest) !?[]const u8 {
    if (!build.picked) return null;
    const head = newest orelse return "You picked this commit on purpose.";
    const no_patch = if (head.has_patch) "" else ", which has no patch yet";
    return try std.fmt.allocPrint(allocator, "You picked this commit on purpose. The newest on {s} is {s}{s}.", .{ build.selection.server.branch, shortOf(head.commit), no_patch });
}

fn finishNote(allocator: std.mem.Allocator, unfinished: ?zift.UnfinishedKind, stopped: ?state_mod.SteppedUpdate, game_version: ?[]const u8) ![]const u8 {
    if (unfinished) |kind| switch (kind) {
        .package => return "The game's last update with an hdiff package was cut short. The same package files finish it.",
        .ziff => if (stopped) |record| {
            return std.fmt.allocPrint(allocator, "The game is between {s} and {s}. The same .ziff file finishes it.", .{ record.from, record.to });
        } else return "The game's last update with a .ziff was stopped part-way. The same .ziff file finishes it.",
    };
    const record = stopped.?;
    return std.fmt.allocPrint(allocator, "An update to {s} stopped at {s}. Finish it carries on from there.", .{ record.selection.client_version, game_version orelse record.to });
}

fn backOf(allocator: std.mem.Allocator, verdict: rollback.Verdict) !Back {
    switch (verdict) {
        .can => |previous| return .{
            .can = true,
            .title = "The previous build",
            .note = try std.fmt.allocPrint(allocator, "{s}: server {s}, patch {s}.", .{
                try setupscreen.installedTitle(allocator, previous.selection),
                shortOf(previous.selection.server.commit),
                shortOf(previous.selection.patch.commit),
            }),
            .button = "Roll back",
        },
        .unfinished => return .{ .can = false, .reason = finish_first },
        .game_unknown => |folder| return .{
            .can = false,
            .reason = try std.fmt.allocPrint(allocator, "Can't tell which version the game in {s} is.", .{folder}),
        },
        else => {
            const text = (try rollback.reasonText(allocator, verdict)) orelse "";
            const found = try wording.forWindow(allocator, wording.rows, text);
            return .{ .can = false, .reason = if (found) |f| f.text else text };
        },
    }
}

/// The newest entry of each other server Setup offers whose client is the same kind and newer than
/// both the build's version and the newest one the installed server lists.
fn otherServers(allocator: std.mem.Allocator, install: status.Install, offered: []const catalog.Source) ![]const OtherServer {
    const mine = install.build.selection;
    var baseline = mine.client_version;
    for (install.listing.entries) |entry| {
        if (entry.source != mine.source or !game.sameClient(entry.client_version, mine.client_version)) continue;
        if (catalog.compareVersions(entry.client_version, baseline) == .gt) baseline = entry.client_version;
    }
    var out: std.ArrayList(OtherServer) = .empty;
    for (offered) |source| {
        if (source == mine.source) continue;
        var newest: ?[]const u8 = null;
        for (install.listing.entries) |entry| {
            if (entry.source != source or !game.sameClient(entry.client_version, mine.client_version)) continue;
            if (catalog.compareVersions(entry.client_version, baseline) != .gt) continue;
            if (newest == null or catalog.compareVersions(entry.client_version, newest.?) == .gt) newest = entry.client_version;
        }
        const version = newest orelse continue;
        const other = setupscreen.sourceName(source);
        try out.append(allocator, .{
            .name = other,
            .title = try std.fmt.allocPrint(allocator, "{s} has an update", .{other}),
            .note = try std.fmt.allocPrint(allocator, "{s} has {s}, which {s} doesn't have yet. You can switch servers in Setup.", .{ other, version, setupscreen.sourceName(mine.source) }),
            .button = "Go to Setup",
        });
    }
    return out.toOwnedSlice(allocator);
}

/// An other server's row; `name` is for the news and isn't part of the JSON.
const OtherServer = struct {
    name: []const u8,
    title: []const u8,
    note: []const u8,
    button: []const u8,

    pub fn jsonStringify(self: OtherServer, jw: anytype) !void {
        try jw.write(Other{ .title = self.title, .note = self.note, .button = self.button });
    }
};

// ---- the check, the commit list and the tasks ----

/// What one check found, owned by the caller's allocator.
pub const Found = struct {
    worded: Worded,
    /// The active build's server and patch commits and game folder ("" before setup, or when
    /// state.zon can't be read), to tell when the install has changed since.
    build: []const u8,
    /// When the version list was fetched (Unix seconds; the saved list's time when it couldn't be).
    checked_at: i64,
    /// The sites couldn't be reached, so the saved list was used.
    problem: bool,
};

fn quietMessage(_: ?*anyopaque, _: events_mod.Level, _: []const u8) void {}
fn quietProgress(_: ?*anyopaque, _: []const u8, _: u64, _: u64, _: events_mod.Unit) void {}
fn quietDone(_: ?*anyopaque) void {}
fn quietDetail(_: ?*anyopaque, _: []const u8) void {}
fn quietFresh(_: ?*anyopaque) void {}

const quiet_vtable: events_mod.Events.VTable = .{
    .message = quietMessage,
    .progress = quietProgress,
    .progressDone = quietDone,
    .detail = quietDetail,
    .startFreshLog = quietFresh,
};

fn noYesNo(_: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
    return error.Aborted;
}
fn noChoice(_: ?*anyopaque, _: []const u8, _: []const []const u8, _: usize) anyerror!usize {
    return error.Aborted;
}
fn noText(_: ?*anyopaque, _: []const u8, _: ?[]const u8) anyerror![]const u8 {
    return error.Aborted;
}
fn noToggles(_: ?*anyopaque, _: []const u8, _: []zift.ToggleItem) anyerror!void {
    return error.Aborted;
}

const aborting_prompter: zift.Prompter.VTable = .{ .yesNo = noYesNo, .choose = noChoice, .text = noText, .toggles = noToggles };

/// Events that say nothing and answer every question with `error.Aborted`: a look asks none.
pub fn quiet(output: *std.Io.Writer) events_mod.Events {
    return .{ .context = null, .vtable = &quiet_vtable, .prompter = .{ .context = null, .vtable = &aborting_prompter }, .zift_out = output };
}

/// One update check: `status.gather` with `gate`, the newest commit's message (`commits.lookup`;
/// a failure only leaves it out), `zift.unfinishedUpdateKind`, `rollback.look`, then `word`.
/// Says nothing. A check that fails gives `failed` with its words, for the build state.zon named
/// before the work ("" when it couldn't be read), so the Update screen shows it until it's old.
/// Stop on any task stops a check too (Zift's stop flag is the program's): `error.Interrupted`,
/// which is no answer, as OutOfMemory and Canceled aren't.
pub fn check(ctx: setup.Context, version: []const u8, gate: ?status.Gate) !Found {
    var build: []const u8 = "";
    return checkOnce(ctx, version, gate, &build) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled or err == error.Interrupted) return err;
        return failedFound(ctx.allocator, err, build);
    };
}

/// A check that couldn't read what it needs, for the build `build` names: the screen says why,
/// in the window's words.
fn failedFound(allocator: std.mem.Allocator, err: anyerror, build: []const u8) !Found {
    const own = if (words.text(err)) |text| try wording.forWindow(allocator, wording.rows, text) else null;
    const text = if (own) |found| found.text else words.text(err) orelse
        try std.fmt.allocPrint(allocator, "Something unexpected went wrong. If it keeps happening, report it with this code: {s}", .{@errorName(err)});
    return .{ .worded = try failedWorded(allocator, text, .{}), .build = build, .checked_at = 0, .problem = false };
}

/// `build` is set to the installed build's key as soon as state.zon is read.
fn checkOnce(ctx: setup.Context, version: []const u8, gate: ?status.Gate, build: *[]const u8) !Found {
    var discard: std.Io.Writer.Discarding = .init(&.{});
    const events = quiet(&discard.writer);
    var net = ctx.net;
    net.notes = null;
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    const current = try state_mod.load(ctx.allocator, ctx.io, root);
    build.* = try buildKey(ctx.allocator, current);
    const facts = try status.gather(.{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .layout = ctx.layout,
        .net = net,
        .system = ctx.system,
        .events = events,
        .now = ctx.now,
        .version = version,
        .gate = gate,
        .offered = ctx.offered,
    });

    var newest_commit: ?commits.Commit = null;
    if (facts.install) |install| {
        if (catalog.newerCommits(install.listing.entries, install.build.selection)) |newer| {
            var cache: commits.Cache = .{};
            newest_commit = commits.lookup(.{
                .allocator = ctx.allocator,
                .io = ctx.io,
                .net = net,
                .events = events,
                .root = root,
                .cache = &cache,
            }, hosts.serverRepo(newer.source), newer.server.commit) catch |err| blk: {
                if (err == error.OutOfMemory or err == error.Canceled) return err;
                break :blk null;
            };
        }
    }

    // A folder that can't be read counts as nothing unfinished here; Go back's look treats it as unfinished.
    const unfinished: ?zift.UnfinishedKind = if (current.game) |installed|
        zift.unfinishedUpdateKind(ctx.io, installed.folder) catch null
    else
        null;
    var quiet_ctx = ctx;
    quiet_ctx.events = events;
    quiet_ctx.net = net;
    const back = try rollback.look(quiet_ctx, current);

    return .{
        .worded = try word(ctx.allocator, .{ .facts = facts, .newest_commit = newest_commit, .unfinished = unfinished, .back = back, .now = ctx.now, .offered = ctx.offered }),
        .build = build.*,
        .checked_at = if (facts.install) |install| install.catalog_time else 0,
        .problem = if (facts.install) |install| install.catalog_problem != null else false,
    };
}

/// "<server commit>|<patch commit>|<game folder>", or "" before setup.
pub fn buildKey(allocator: std.mem.Allocator, current: state_mod.State) ![]const u8 {
    const active = current.active orelse return "";
    const folder = if (current.game) |installed| installed.folder else "";
    return std.fmt.allocPrint(allocator, "{s}|{s}|{s}", .{ active.selection.server.commit, active.selection.patch.commit, folder });
}

/// How many older commits the list adds each time.
pub const commits_step = 8;

fn countOf(args: std.json.Value) usize {
    if (args != .object) return commits_step;
    const value = args.object.get("count") orelse return commits_step;
    if (value != .integer or value.integer < 1) return commits_step;
    return @intCast(@min(value.integer, 1000));
}

const CommitsReply = struct { rows: []const Commit, more: bool, next: usize, problem: ?[]const u8 };

/// The `update.commits` look: {"count": n} (commits_step when missing) -> {"rows":[Commit...],"more":bool,"next":n+commits_step,"problem":null|"<words>"}.
/// The installed build's branch, newest first, pages of 20 read until `count` rows; branch merges
/// (`commits.mergesBranches`) and the installed commit left out; each version from `commits.serverVersions`
/// (none: "version unknown").
pub fn commitsLook(look: worker.Look, args: std.json.Value) ![]const u8 {
    const a = look.allocator;
    const count = countOf(args);
    var root = try std.Io.Dir.cwd().openDir(look.io, look.layout.root, .{});
    defer root.close(look.io);
    const current = try state_mod.load(a, look.io, root);
    const selection = (current.active orelse return emptyCommits(a, count)).selection;

    var discard: std.Io.Writer.Discarding = .init(&.{});
    var cache = try commits.Cache.load(a, look.io, root);
    const ctx: commits.Context = .{ .allocator = a, .io = look.io, .net = look.net, .events = quiet(&discard.writer), .root = root, .cache = &cache };
    defer if (cache.changed) cache.save(a, look.io, root);
    const repo = hosts.serverRepo(selection.source);
    const this_year = yearOf(look.now);

    var rows: std.ArrayList(Commit) = .empty;
    var more = false;
    var problem: ?[]const u8 = null;
    var page: usize = 1;
    var reads: usize = 0;
    var refused_run: usize = 0;
    var budget_spent = false;
    read: while (true) : (page += 1) {
        const listed = commits.list(ctx, repo, selection.server.branch, page) catch |err| {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            const reason = try words.reasonText(a, err, look.net.lastFailure());
            const head = try std.fmt.allocPrint(a, "Can't download the list of commits for {s}, branch {s}.", .{ setupscreen.sourceName(selection.source), selection.server.branch });
            problem = if (reason) |text| try std.fmt.allocPrint(a, "{s} {s}", .{ head, text }) else head;
            break;
        };
        for (listed) |commit| {
            const text = if (commit.message.len > 0) commit.message else commit.summary;
            if (commits.mergesBranches(text) or std.mem.eql(u8, commit.id, selection.server.commit)) continue;
            // A kept verdict costs nothing; a commit still to read costs one of the call's reads.
            const verdict = commits.knownInstallable(&cache, selection.source, commit.id) orelse unknown: {
                if (reads >= older.verdict_reads) {
                    more = true;
                    budget_spent = true;
                    break :read;
                }
                reads += 1;
                // A read that fails (a site refusing, rate limit included) ends the call at once:
                // asking on only makes the site refuse longer. The rows found so far stay.
                const read = commits.readInstallable(ctx, selection.source, commit.id) catch |err| {
                    if (err == error.OutOfMemory or err == error.Canceled or err == error.Interrupted) return err;
                    problem = try words.reasonText(a, err, look.net.lastFailure()) orelse "Can't check more of these commits right now. Try again later.";
                    more = true;
                    break :read;
                };
                // Refused commits come in runs: after a few in a row, the rest are very likely older ones.
                if (read == .no) {
                    refused_run += 1;
                    if (refused_run >= older.refused_in_a_row) {
                        more = true;
                        budget_spent = true;
                        break :read;
                    }
                } else refused_run = 0;
                break :unknown read;
            };
            if (verdict == .no) continue;
            if (rows.items.len >= count) {
                more = true;
                break :read;
            }
            try rows.append(a, try commitOf(a, commit, try gameVersionOf(ctx, selection.source, commit.id), this_year));
        }
        if (listed.len < commits.page_size) break;
        if (rows.items.len >= count) {
            // A full page was read to its end: the next one may hold more.
            more = true;
            break;
        }
    }
    if (budget_spent and rows.items.len < count and problem == null) {
        problem = try older.noneText(a, rows.items.len > 0, reads, setupscreen.sourceName(selection.source));
    }
    if (rows.items.len == 0 and !more and problem == null and commits.hasRequirements(selection.source)) {
        problem = try std.fmt.allocPrint(a, older.no_installable, .{ setupscreen.sourceName(selection.source), selection.server.branch });
    }
    // With no other problem: a copy that couldn't be updated may be missing the newest commits.
    if (problem == null) problem = try mirror.staleText(a, look.net, repo);
    return std.json.Stringify.valueAlloc(a, CommitsReply{ .rows = rows.items, .more = more, .next = count + commits_step, .problem = problem }, .{});
}


fn emptyCommits(allocator: std.mem.Allocator, count: usize) ![]const u8 {
    return std.json.Stringify.valueAlloc(allocator, CommitsReply{ .rows = &.{}, .more = false, .next = count + commits_step, .problem = null }, .{});
}

/// A server commit's newest game version, or "" when it can't be read right now.
fn gameVersionOf(ctx: commits.Context, source: catalog.Source, id: []const u8) ![]const u8 {
    const versions = commits.serverVersions(ctx, source, id) catch |err| {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        return "";
    };
    return catalog.newestVersion(versions) orelse "";
}

pub const update_title = "Updating";
pub const rollback_title = "Rolling back";

/// {"pick":"newest_game"|"newest_build"|"finish"}, {"commit":"<id>"}, or nothing (as `update` on the
/// command line) -> `update.runWith`. Anything else: error.NotUnderstood.
/// Update ZZZPSTools: the window reopens on the new version once the task has ended.
pub fn toolTask(ctx: setup.Context, _: std.json.Value) !void {
    if (try selfupdate.run(ctx, build_options.version) != null) ctx.events.say(.info, "The window is reopening on the new version.", .{});
}

pub fn updateTask(ctx: setup.Context, args: std.json.Value) !void {
    return update.runWith(ctx, .{ .pick = try pickOf(ctx.allocator, args) });
}

fn pickOf(allocator: std.mem.Allocator, args: std.json.Value) !?update.Pick {
    const object = switch (args) {
        .null => return null,
        .object => |object| object,
        else => return error.NotUnderstood,
    };
    if (object.count() == 0) return null;
    if (object.count() != 1) return error.NotUnderstood;
    if (object.get("pick")) |value| {
        if (value != .string) return error.NotUnderstood;
        if (std.mem.eql(u8, value.string, "newest_game")) return .newest_game;
        if (std.mem.eql(u8, value.string, "newest_build")) return .newest_build;
        if (std.mem.eql(u8, value.string, "finish")) return .finish;
        return error.NotUnderstood;
    }
    if (object.get("commit")) |value| {
        if (value != .string) return error.NotUnderstood;
        const id = try older.idShape(allocator, value.string) orelse return error.NotUnderstood;
        return .{ .commit = id };
    }
    return error.NotUnderstood;
}

pub fn rollbackTask(ctx: setup.Context, _: std.json.Value) !void {
    return rollback.run(ctx);
}

// ---- tests ----

const testing = std.testing;

fn expectText(want: []const u8, got: ?[]const u8) !void {
    try testing.expectEqualStrings(want, got orelse return error.TestExpectedText);
}

test "last checked reads in minutes, hours or days" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect((try checkedText(a, 10_000, 0)) == null);
    try expectText("Checked just now", try checkedText(a, 10_000, 10_000 - 30));
    try expectText("Checked just now", try checkedText(a, 10_000, 10_000 + 5));
    try expectText("Last checked 12 min ago", try checkedText(a, 100_000, 100_000 - 720));
    try expectText("Last checked 3 h ago", try checkedText(a, 100_000, 100_000 - 3 * 3600));
    try expectText("Last checked 2 days ago", try checkedText(a, 1_000_000, 1_000_000 - 50 * 3600));
}

test "commit dates read like the mock-up" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("1 Nov", try dateText(a, "2026-11-01", 2026));
    try testing.expectEqualStrings("1 Nov 2026", try dateText(a, "2026-11-01", 2027));
    try testing.expectEqualStrings("soon", try dateText(a, "soon", 2026));
}

fn entryOf(source: catalog.Source, version: []const u8, server_commit: []const u8, patch_commit: []const u8) catalog.Entry {
    return .{
        .source = source,
        .client_version = version,
        .server = .{ .branch = "0.1.x", .commit = server_commit, .zig = "0.16.0" },
        .patch = .{ .branch = "master", .commit = patch_commit, .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    };
}

fn factsOf(build: state_mod.Build, entries: []const catalog.Entry) status.Facts {
    return .{
        .version = "0.1.0",
        .install = .{
            .build = build,
            .listing = .{ .entries = entries },
            .catalog_time = 0,
            .catalog_problem = null,
            .newest = null,
            .newer_commits = null,
            .newer_client = null,
            .game = null,
            .live_audio = null,
            .players = .nobody_yet,
        },
        .release = .newest,
    };
}

fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

fn field(value: std.json.Value, name: []const u8) !std.json.Value {
    return value.object.get(name) orelse error.TestMissingField;
}

fn string(value: std.json.Value, name: []const u8) ![]const u8 {
    return (try field(value, name)).string;
}

const old_server = "a334aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
const new_server = "b334bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb";
const patch_one = "c111cccccccccccccccccccccccccccccccccccc";

test "Available offers the newest game, the newest server, or says you're up to date" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{
        entryOf(.battlestats, "CNBetaWin3.3.5", old_server, patch_one),
        entryOf(.battlestats, "CNBetaWin3.3.4", new_server, patch_one),
    };
    var facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    facts.install.?.newer_client = .{ .version = "CNBetaWin3.3.5", .likely = &.{ "CNBetaWin3.3.4", "CNBetaWin3.3.5" } };
    facts.install.?.newer_commits = entries[1];
    const merge: commits.Commit = .{
        .id = new_server,
        .date = "2026-11-01",
        .summary = "Merge pull request #8 from x/y",
        .message = "Merge pull request #8 from x/y\n\nAdd the thing\n\nMore details",
    };
    const worded = try word(a, .{ .facts = facts, .newest_commit = merge, .back = .no_previous, .now = 1_793_000_000 });
    const screen = try parsed(a, worded.screen);
    const rows = (try field(screen, "available")).array.items;
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expectEqualStrings("game", try string(rows[0], "kind"));
    try testing.expectEqualStrings("CNBetaWin3.3.5: the newest game version", try string(rows[0], "title"));
    try testing.expectEqualStrings("Needs an update file from CNBetaWin3.3.4 to CNBetaWin3.3.5.", try string(rows[0], "note"));
    try testing.expectEqualStrings("Update", try string(rows[0], "button"));
    try testing.expectEqualStrings("newest_game", try string(rows[0], "pick"));
    try testing.expectEqualStrings("build", try string(rows[1], "kind"));
    try testing.expectEqualStrings("The newest server and patch for CNBetaWin3.3.4", try string(rows[1], "title"));
    try testing.expectEqualStrings("No update file needed.", try string(rows[1], "note"));
    try testing.expectEqualStrings("newest_build", try string(rows[1], "pick"));
    const commit = try field(rows[1], "commit");
    try testing.expectEqualStrings("Add the thing", try string(commit, "title"));
    try testing.expectEqualStrings("More details", try string(commit, "details"));
    try testing.expectEqualStrings("b334bbbbbbbb", try string(commit, "short"));
    try testing.expectEqualStrings("1 Nov", try string(commit, "date"));
    try testing.expectEqualStrings("CNBetaWin3.3.4", try string(commit, "version"));
    try testing.expect(worded.news.available);
    try testing.expect(!worded.news.partway);
    try testing.expectEqualStrings("Battle-stats for CNBetaWin3.3.4", try string(try field(screen, "installed"), "title"));
    try testing.expectEqualStrings("Server a334aaaaaaaa, patch c111cccccccc", try string(try field(screen, "installed"), "commits"));
    try testing.expect((try field(screen, "problem")) == .null);
    try testing.expect((try field(try field(screen, "older"), "off")) == .null);

    // A build picked on purpose is still offered the newest, and says it replaces the pick.
    var picked = facts;
    picked.install.?.build.picked = true;
    picked.install.?.newer_commits = null;
    picked.install.?.newest = .{ .commit = new_server, .has_patch = false };
    picked.install.?.newer_client = null;
    const on_purpose = try word(a, .{ .facts = picked, .back = .no_previous, .now = 0 });
    const pscreen = try parsed(a, on_purpose.screen);
    const prows = (try field(pscreen, "available")).array.items;
    try testing.expectEqual(@as(usize, 1), prows.len);
    try testing.expectEqualStrings("No update file needed. It replaces the commit you picked on purpose.", try string(prows[0], "note"));
    try testing.expect((try field(prows[0], "commit")) == .null);
    try testing.expectEqualStrings("You picked this commit on purpose. The newest on 0.1.x is b334bbbbbbbb, which has no patch yet.", try string(try field(pscreen, "installed"), "note"));
    try testing.expect(!on_purpose.news.available);

    // Nothing newer.
    const same = [_]catalog.Entry{mine};
    const none = try word(a, .{ .facts = factsOf(.{ .folder = "b", .selection = mine }, &same), .back = .no_previous, .now = 0 });
    const nscreen = try parsed(a, none.screen);
    const nrows = (try field(nscreen, "available")).array.items;
    try testing.expectEqual(@as(usize, 1), nrows.len);
    try testing.expectEqualStrings("none", try string(nrows[0], "kind"));
    try testing.expectEqualStrings("You're up to date", try string(nrows[0], "title"));
    try testing.expect(!none.news.available);
    try testing.expectEqualStrings("[]", none.others);
}

fn gameAt(version: []const u8, stopped: ?state_mod.SteppedUpdate) status.Game {
    return .{ .folder = "G", .found = .{ .version = version }, .stopped = stopped, .logger = null, .patch_problem = null };
}

test "a stopped update offers only Finish it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.4.1", old_server, patch_one);
    const target = entryOf(.battlestats, "CNBetaWin3.4.3", old_server, patch_one);
    const entries = [_]catalog.Entry{ target, mine };
    var facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    const record: state_mod.SteppedUpdate = .{ .selection = target, .from = "CNBetaWin3.4.2", .to = "CNBetaWin3.4.3" };
    facts.install.?.game = gameAt("CNBetaWin3.4.2", record);
    const worded = try word(a, .{ .facts = facts, .unfinished = .ziff, .back = .unfinished, .now = 0 });
    const screen = try parsed(a, worded.screen);
    const rows = (try field(screen, "available")).array.items;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("finish", try string(rows[0], "kind"));
    try testing.expectEqualStrings("An update stopped part-way", try string(rows[0], "title"));
    try testing.expectEqualStrings("The game is between CNBetaWin3.4.2 and CNBetaWin3.4.3. The same .ziff file finishes it.", try string(rows[0], "note"));
    try testing.expectEqualStrings("Finish it", try string(rows[0], "button"));
    try testing.expectEqualStrings("finish", try string(rows[0], "pick"));
    try testing.expectEqualStrings("Finish the update that stopped first.", try string(try field(screen, "older"), "off"));
    try testing.expect(worded.news.partway);
    try testing.expect(!worded.news.available);
    const back = try field(screen, "back");
    try testing.expect((try field(back, "can")).bool == false);
    try testing.expectEqualStrings("Finish the update that stopped first.", try string(back, "reason"));

    // Between steps, with no swap stopped: its own note.
    const between = try word(a, .{ .facts = facts, .back = .unfinished, .now = 0 });
    const brows = (try field(try parsed(a, between.screen), "available")).array.items;
    try testing.expectEqual(@as(usize, 1), brows.len);
    try testing.expectEqualStrings("An update to CNBetaWin3.4.3 stopped at CNBetaWin3.4.2. Finish it carries on from there.", try string(brows[0], "note"));
    try testing.expect(between.news.partway);

    // A stopped swap with no record, of either kind.
    var plain = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    plain.install.?.game = gameAt("CNBetaWin3.4.1", null);
    const ziff = try word(a, .{ .facts = plain, .unfinished = .ziff, .back = .unfinished, .now = 0 });
    const zrows = (try field(try parsed(a, ziff.screen), "available")).array.items;
    try testing.expectEqualStrings("The game's last update with a .ziff was stopped part-way. The same .ziff file finishes it.", try string(zrows[0], "note"));
    const package = try word(a, .{ .facts = plain, .unfinished = .package, .back = .unfinished, .now = 0 });
    const prows = (try field(try parsed(a, package.screen), "available")).array.items;
    try testing.expectEqualStrings("The game's last update with an hdiff package was cut short. The same package files finish it.", try string(prows[0], "note"));
}

test "a game on another version than the server offers only Go to Setup" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{ entryOf(.battlestats, "CNBetaWin3.3.5", old_server, patch_one), mine };
    var facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    facts.install.?.game = gameAt("CNBetaWin3.3.2", null);
    facts.install.?.newer_client = .{ .version = "CNBetaWin3.3.5", .likely = &.{} };
    const worded = try word(a, .{ .facts = facts, .back = .{ .game_unknown = "G" }, .now = 0 });
    const screen = try parsed(a, worded.screen);
    const rows = (try field(screen, "available")).array.items;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("mismatch", try string(rows[0], "kind"));
    try testing.expectEqualStrings("The game is CNBetaWin3.3.2, but the installed server is for CNBetaWin3.3.4.", try string(rows[0], "title"));
    try testing.expectEqualStrings("Setup can update the game with a .ziff update file, or install a version for this game.", try string(rows[0], "note"));
    try testing.expectEqualStrings("Go to Setup", try string(rows[0], "button"));
    try testing.expectEqualStrings("Set up again first: the game and the installed server are for different versions.", try string(try field(screen, "older"), "off"));
    try testing.expectEqualStrings("Can't tell which version the game in G is.", try string(try field(screen, "back"), "reason"));
    try testing.expect(!worded.news.partway);

    // A game folder that can't be read is neither.
    var unreadable = facts;
    unreadable.install.?.game = .{ .folder = "G", .found = .{ .unreadable = error.FileNotFound }, .stopped = null, .logger = null, .patch_problem = null };
    const plain = try word(a, .{ .facts = unreadable, .back = .no_previous, .now = 0 });
    const prows = (try field(try parsed(a, plain.screen), "available")).array.items;
    try testing.expectEqualStrings("game", try string(prows[0], "kind"));
}

test "Go back says Roll back, or why not, never claiming saves work with both" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", new_server, patch_one);
    const previous = entryOf(.remielle, "CNBetaWin3.3.4", old_server, "d222dddddddddddddddddddddddddddddddddddd");
    const entries = [_]catalog.Entry{mine};
    const facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);

    const can = try parsed(a, (try word(a, .{ .facts = facts, .back = .{ .can = .{ .folder = "p", .selection = previous } }, .now = 0 })).screen);
    const back = try field(can, "back");
    try testing.expect((try field(back, "can")).bool);
    try testing.expectEqualStrings("The previous build", try string(back, "title"));
    try testing.expectEqualStrings("Upstream remielle for CNBetaWin3.3.4: server a334aaaaaaaa, patch d222dddddddd.", try string(back, "note"));
    try testing.expectEqualStrings("Roll back", try string(back, "button"));

    const none = try parsed(a, (try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 })).screen);
    try testing.expectEqualStrings(
        "There's no previous build to go back to. One is kept when Update or Setup installs another.",
        try string(try field(none, "back"), "reason"),
    );

    const other = try parsed(a, (try word(a, .{ .facts = facts, .back = .{ .other_version = .{ .wanted = "CNBetaWin3.3.3", .game = "CNBetaWin3.3.5" } }, .now = 0 })).screen);
    const reason = try string(try field(other, "back"), "reason");
    try testing.expectEqualStrings("The previous build is for CNBetaWin3.3.3, but the game is now CNBetaWin3.3.5. An update of the game can't be undone, so ZZZPSTools can't go back.", reason);
    try testing.expect(!wording.namesCommand(reason));
    try testing.expect(std.mem.indexOf(u8, reason, "Saves work") == null);

    const broken = try parsed(a, (try word(a, .{ .facts = facts, .back = .{ .incomplete = "folder-x" }, .now = 0 })).screen);
    try testing.expectEqualStrings(
        "The previous build in builds\\folder-x is incomplete, so ZZZPSTools can't go back to it. Setup can install that version again.",
        try string(try field(broken, "back"), "reason"),
    );
}

test "Other servers names a server with a newer game version than yours offers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{ mine, entryOf(.remielle, "CNBetaWin3.3.5", new_server, patch_one) };
    const worded = try word(a, .{ .facts = factsOf(.{ .folder = "b", .selection = mine }, &entries), .back = .no_previous, .now = 0, .offered = &@import("../testing.zig").two_servers });
    const others = (try parsed(a, worded.others)).array.items;
    try testing.expectEqual(@as(usize, 1), others.len);
    try testing.expectEqualStrings("Upstream remielle has an update", try string(others[0], "title"));
    try testing.expectEqualStrings(
        "Upstream remielle has CNBetaWin3.3.5, which Battle-stats doesn't have yet. You can switch servers in Setup.",
        try string(others[0], "note"),
    );
    try testing.expectEqualStrings("Go to Setup", try string(others[0], "button"));
    try testing.expectEqualStrings("Upstream remielle", worded.news.other.?);

    // Not when the installed server lists that version too, or the other's is another client.
    const both = [_]catalog.Entry{ mine, entryOf(.battlestats, "CNBetaWin3.3.5", new_server, patch_one), entries[1] };
    const same = try word(a, .{ .facts = factsOf(.{ .folder = "b", .selection = mine }, &both), .back = .no_previous, .now = 0, .offered = &@import("../testing.zig").two_servers });
    try testing.expectEqualStrings("[]", same.others);
    try testing.expect(same.news.other == null);
    const global = [_]catalog.Entry{ mine, entryOf(.remielle, "OSPRODWin3.3.9", new_server, patch_one) };
    const away = try word(a, .{ .facts = factsOf(.{ .folder = "b", .selection = mine }, &global), .back = .no_previous, .now = 0, .offered = &@import("../testing.zig").two_servers });
    try testing.expectEqualStrings("[]", away.others);
    try testing.expect(away.news.other == null);
}

test "Other servers never names a server Setup doesn't offer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Upstream remielle isn't offered (until the zinni branch), so Battle-stats hears nothing of it.
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{ mine, entryOf(.remielle, "CNBetaWin3.3.5", new_server, patch_one) };
    const worded = try word(a, .{ .facts = factsOf(.{ .folder = "b", .selection = mine }, &entries), .back = .no_previous, .now = 0 });
    try testing.expectEqualStrings("[]", worded.others);
    try testing.expect(worded.news.other == null);

    // An install on Upstream still hears of Battle-stats.
    const up = entryOf(.remielle, "CNBetaWin3.3.4", old_server, patch_one);
    const newer = [_]catalog.Entry{ up, entryOf(.battlestats, "CNBetaWin3.3.5", new_server, patch_one) };
    const upstream = try word(a, .{ .facts = factsOf(.{ .folder = "b", .selection = up }, &newer), .back = .no_previous, .now = 0 });
    const others = (try parsed(a, upstream.others)).array.items;
    try testing.expectEqual(@as(usize, 1), others.len);
    try testing.expectEqualStrings("Battle-stats has an update", try string(others[0], "title"));
    try testing.expectEqualStrings("Battle-stats", upstream.news.other.?);
}

test "the Update screen offers Update ZZZPSTools when a newer release can be installed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{mine};
    var facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    facts.version = "0.2.0";
    const installable: status.Release = .{ .newer = .{ .version = "0.2.1", .installable = .{ .url = "https://example.invalid/z.zip", .size = 1, .sha256 = @splat('0') } } };
    facts.release = installable;
    const worded = try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 });
    const tool = try field(try parsed(a, worded.screen), "tool");
    try testing.expectEqualStrings("ZZZPSTools 0.2.1 is available (this is 0.2.0).", try string(tool, "title"));
    try testing.expectEqualStrings("Update ZZZPSTools", try string(tool, "button"));
    try testing.expectEqualStrings("update.tool", try string(tool, "call"));
    try testing.expect(worded.news.installable);

    facts.release = .{ .newer = .{ .version = "0.2.1", .installable = null } };
    const plain = try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 });
    const page = try field(try parsed(a, plain.screen), "tool");
    try testing.expectEqualStrings("Open the download page", try string(page, "button"));
    try testing.expectEqualStrings("release.open", try string(page, "call"));
    try testing.expect(!plain.news.installable);

    facts.release = .newest;
    const newest = try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 });
    try testing.expect(try field(try parsed(a, newest.screen), "tool") == .null);

    // Before setup, the same section.
    var empty = facts;
    empty.install = null;
    empty.release = installable;
    const bare = try word(a, .{ .facts = empty, .back = .no_previous, .now = 0 });
    const early = try field(try parsed(a, bare.screen), "tool");
    try testing.expectEqualStrings("ZZZPSTools 0.2.1 is available (this is 0.2.0).", try string(early, "title"));
    try testing.expectEqualStrings("update.tool", try string(early, "call"));
}

test "the screen says why a saved list is used, and when ZZZPSTools has a newer release" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{mine};
    var facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    facts.install.?.catalog_problem = .{ .err = error.ConnectionRefused, .failure = null };
    facts.release = .{ .newer = .{ .version = "0.2.0", .installable = null } };
    const worded = try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 });
    const problem = try field(try parsed(a, worded.screen), "problem");
    try testing.expectEqualStrings("Can't check for updates right now, so the saved list of versions is used. It may be out of date.", try string(problem, "text"));
    try testing.expectEqualStrings("0.2.0", worded.news.newer_release.?);

    // Before setup there's nothing to read.
    var empty = facts;
    empty.install = null;
    const bare = try word(a, .{ .facts = empty, .back = .no_previous, .now = 0 });
    const failed = try field(try parsed(a, bare.screen), "failed");
    try testing.expectEqualStrings("ZZZPSTools isn't set up yet. Set it up first, in Setup.", failed.string);
}

test "the screen says the copy line when the installed server's copy couldn't be updated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mine = entryOf(.battlestats, "CNBetaWin3.3.4", old_server, patch_one);
    const entries = [_]catalog.Entry{mine};
    var facts = factsOf(.{ .folder = "b", .selection = mine }, &entries);
    facts.install.?.catalog_problem = .{ .err = error.RateLimited, .failure = .{ .status = 429 }, .copy = .{ .site = "gitlab.com", .title = "Kaysanrooms" } };
    const worded = try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 });
    const problem = try field(try parsed(a, worded.screen), "problem");
    try testing.expectEqualStrings("Can't reach gitlab.com to update ZZZPSTools' copy of Kaysanrooms, so its newest commits may be missing.", try string(problem, "text"));
    try testing.expect((try string(problem, "reason")).len > 0);
    // A local failure doesn't blame the site.
    facts.install.?.catalog_problem = .{ .err = error.AccessDenied, .failure = null, .copy = .{ .site = "gitlab.com", .title = "Kaysanrooms" } };
    const local = try field(try parsed(a, (try word(a, .{ .facts = facts, .back = .no_previous, .now = 0 })).screen), "problem");
    try testing.expectEqualStrings("Can't update ZZZPSTools' copy of Kaysanrooms, so its newest commits may be missing.", try string(local, "text"));
}

// ---- tests of the check, the commit list and the tasks ----

const fixtures = @import("../testing.zig");
const Recorder = @import("../events.zig").Recorder;
const World = setup.World;
const settingsfile = @import("settingsfile.zig");
const changes_mod = @import("changes.zig");

const task_server = "8888888888888888888888888888888888888888";
const task_patch = "9999999999999999999999999999999999999999";

fn lookAt(world: *World) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = std.testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = .stopped,
        .task_label = null,
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = &changes_mod.idle_for_tests,
    };
}

fn readState(world: *World) ![]u8 {
    return world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/state.zon", world.allocator, .limited(1 << 20));
}

test "a check finds the newest server and patch with its newest commit's message" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try fixtures.addNewerBattlestats(a, &world.fake, task_server, task_patch, "CNBetaWin3.3.4");
    try world.fake.put(try commits.lookupUrl(a, hosts.battlestats, task_server), try fixtures.commitObject(a, .{
        .id = task_server,
        .date = "2026-11-01T10:00:00Z",
        .message = "Merge pull request #8 from a/b\n\nFaster logins\n\nWhat changed.",
    }));

    var recorder: Recorder = .init(a, &.{});
    const found = try check(world.context(&recorder), "0.1.0", null);
    try testing.expectEqual(@as(usize, 0), recorder.log.written().len);
    const rows = (try field(try parsed(a, found.worded.screen), "available")).array.items;
    try testing.expectEqual(@as(usize, 1), rows.len);
    try testing.expectEqualStrings("The newest server and patch for CNBetaWin3.3.4", try string(rows[0], "title"));
    const commit = try field(rows[0], "commit");
    try testing.expectEqualStrings("Faster logins", try string(commit, "title"));
    try testing.expectEqualStrings("What changed.", try string(commit, "details"));
    try testing.expect(found.worded.news.available);
    try testing.expectEqual(world.now, found.checked_at);
    try testing.expect(!found.problem);
    const current = try world.state();
    const want = try std.fmt.allocPrint(a, "{s}|{s}|{s}", .{ current.active.?.selection.server.commit, current.active.?.selection.patch.commit, current.game.?.folder });
    try testing.expectEqualStrings(want, found.build);
}

test "a check on Battle-stats doesn't need Upstream's site" {
    // Seen on 10 Dec: a router blocking git.xeondev.com made every check on Battle-stats fail.
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try fixtures.addNewerBattlestats(a, &world.fake, task_server, task_patch, "CNBetaWin3.3.4");
    try world.fake.failWith("https://git.xeondev.com/", .{ .status = 403 }, 1000);

    var recorder: Recorder = .init(a, &.{});
    const found = try check(world.context(&recorder), "0.1.0", null);
    try testing.expect(!found.problem);
    try testing.expectEqual(world.now, found.checked_at);
    const screen = try parsed(a, found.worded.screen);
    try testing.expect((try field(screen, "problem")) == .null);
    const rows = (try field(screen, "available")).array.items;
    try testing.expectEqualStrings("The newest server and patch for CNBetaWin3.3.4", try string(rows[0], "title"));
}

test "a check that can't reach the sites uses the saved list and says why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const before = try readState(world);
    try world.fake.failWith("https://", .{ .status = 403 }, 1000);

    var recorder: Recorder = .init(a, &.{});
    const found = try check(world.context(&recorder), "0.1.0", null);
    try testing.expect(found.problem);
    const problem = try field(try parsed(a, found.worded.screen), "problem");
    try testing.expectEqualStrings("Can't check for updates right now, so the saved list of versions is used. It may be out of date.", try string(problem, "text"));
    const reason = try string(problem, "reason");
    try testing.expect(std.mem.indexOf(u8, reason, "refused the download") != null);
    try testing.expectEqualStrings(before, try readState(world));
}

test "a check before setup, and with a damaged state.zon" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();

    var recorder: Recorder = .init(a, &.{});
    const bare = try check(world.context(&recorder), "0.1.0", null);
    const screen = try parsed(a, bare.worded.screen);
    try testing.expect((try field(screen, "installed")) == .null);
    try testing.expectEqualStrings("", bare.build);

    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/state.zon", .data = "this is not a state file" });
    const damaged = try check(world.context(&recorder), "0.1.0", null);
    const failed = try string(try parsed(a, damaged.worded.screen), "failed");
    const window = (try wording.forWindow(a, wording.rows, words.text(error.StateDamaged).?)).?;
    try testing.expectEqualStrings(window.text, failed);
    try testing.expectEqualStrings("", damaged.build);
    try testing.expectEqual(@as(usize, 0), recorder.log.written().len);
}

test "a check that fails once state.zon is read says which build it was for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    // The players' folder can't be read: a file has its name.
    world.tmp.dir.deleteTree(std.testing.io, "ZZZPSTools/data") catch {};
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "ZZZPSTools/data", .data = "not a folder" });

    var recorder: Recorder = .init(a, &.{});
    const found = try check(world.context(&recorder), "0.1.0", null);
    _ = try string(try parsed(a, found.worded.screen), "failed");
    try testing.expectEqualStrings(try buildKey(a, try world.state()), found.build);
    try testing.expect(!found.problem);
}

test "a check stopped by Stop on a task is interrupted, not a failure" {
    defer zift.clearStop();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    // A newer game version, so the check looks for the likely steps, where Stop is noticed.
    try fixtures.addNewerBattlestats(a, &world.fake, task_server, task_patch, "CNBetaWin3.4.1");

    // Stop is for every task at once: a check running meanwhile notices it too.
    zift.requestStop();
    var recorder: Recorder = .init(a, &.{});
    try testing.expectError(error.Interrupted, check(world.context(&recorder), "0.1.0", null));
}

test "the commit list shows 8 at a time, leaving out branch merges and the installed commit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    try fixtures.addHistory(a, &world.fake);
    _ = try world.installed();
    // Page 1 again, with a branch merge among its commits.
    const h = fixtures.history;
    var page: std.ArrayList(fixtures.Listed) = .empty;
    try page.appendSlice(a, &.{
        .{ .id = fixtures.battlestats_commit, .date = "2026-09-25T16:33:43Z", .message = "fix(rmpb): correct properties typo" },
        .{ .id = "e000000000000000000000000000000000000001", .date = "2026-09-25T16:20:00Z", .message = "Merge branch 'x' into 0.1.x" },
        .{ .id = h.v334, .date = "2026-09-25T16:04:43Z", .message = "Update to v3.3.4" },
        .{ .id = h.v333, .date = "2026-09-22T17:47:34Z", .message = "Update to v3.3.3" },
    });
    for (1..17) |n| try page.append(a, .{ .id = try std.fmt.allocPrint(a, "f{d:0>39}", .{n}), .date = "2026-09-10T12:00:00Z", .message = try std.fmt.allocPrint(a, "Filler commit {d}", .{n}) });
    try testing.expectEqual(@as(usize, commits.page_size), page.items.len);
    try world.fake.put(try commits.listUrl(a, hosts.battlestats, "0.1.x", 1), try fixtures.commitList(a, page.items));
    // The installed build is at v334.
    var current = try world.state();
    current.active.?.selection.server.commit = h.v334;
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);
    const page_two = try commits.listUrl(a, hosts.battlestats, "0.1.x", 2);

    // 8 rows from page 1 alone: page 2 isn't even asked for.
    try world.fake.failWith(page_two, .{ .status = 403 }, 1000);
    const eight = try parsed(a, try commitsLook(lookAt(world), try parsed(a, "{\"count\":8}")));
    const rows = (try field(eight, "rows")).array.items;
    try testing.expectEqual(@as(usize, 8), rows.len);
    try testing.expect((try field(eight, "more")).bool);
    try testing.expectEqual(@as(i64, 16), (try field(eight, "next")).integer);
    try testing.expect((try field(eight, "problem")) == .null);
    for (rows) |row| {
        const id = try string(row, "id");
        try testing.expect(!std.mem.eql(u8, id, h.v334));
        try testing.expect(!std.mem.startsWith(u8, id, "e0000"));
    }
    try testing.expectEqualStrings("CNBetaWin3.3.3", try string(rows[1], "version"));
    try testing.expectEqualStrings("Update to v3.3.3", try string(rows[1], "title"));

    // No count: the same 8. A count past the end: every row, page 2 included.
    const plain = try parsed(a, try commitsLook(lookAt(world), .null));
    try testing.expectEqual(@as(usize, 8), (try field(plain, "rows")).array.items.len);
    world.fake.scripted.clearRetainingCapacity();
    const all = try parsed(a, try commitsLook(lookAt(world), try parsed(a, "{\"count\":100}")));
    const everything = (try field(all, "rows")).array.items;
    try testing.expectEqual(@as(usize, 20), everything.len);
    try testing.expect(!(try field(all, "more")).bool);
    try testing.expectEqualStrings(h.v330, try string(everything[18], "id"));
}

test "the commit list says why it couldn't be read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try world.fake.failWith("https://", .{ .status = 403 }, 1000);
    const out = try parsed(a, try commitsLook(lookAt(world), .null));
    try testing.expectEqual(@as(usize, 0), (try field(out, "rows")).array.items.len);
    try testing.expect(!(try field(out, "more")).bool);
    const problem = try string(out, "problem");
    try testing.expect(std.mem.startsWith(u8, problem, "Can't download the list of commits for Battle-stats, branch 0.1.x."));
    try testing.expect(std.mem.indexOf(u8, problem, "gitea.com refused the download.") != null);
}

test "the update task passes the window's pick on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    try fixtures.addNewerBattlestats(a, &world.fake, task_server, task_patch, "CNBetaWin3.3.4");

    var refused: Recorder = .init(a, &.{});
    try testing.expectError(error.NotUnderstood, updateTask(world.context(&refused), try parsed(a, "{\"pick\":\"soon\"}")));
    try testing.expectError(error.NotUnderstood, updateTask(world.context(&refused), try parsed(a, "{\"commit\":\"xyz\"}")));
    try testing.expectError(error.NotUnderstood, updateTask(world.context(&refused), try parsed(a, "{\"pick\":\"newest_build\",\"commit\":\"abcdef0\"}")));
    try testing.expectError(error.NotUnderstood, updateTask(world.context(&refused), try parsed(a, "[]")));

    var recorder: Recorder = .init(a, &.{});
    try updateTask(world.context(&recorder), try parsed(a, "{\"pick\":\"newest_build\"}"));
    try testing.expect(recorder.finished());
    try testing.expect(!recorder.asked("Install which?"));
    try testing.expectEqualStrings(task_server, (try world.state()).active.?.selection.server.commit);

    // Finish it, with no update stopped now: nothing to finish, and no "Install which?".
    var finish: Recorder = .init(a, &.{});
    try testing.expectError(error.Aborted, updateTask(world.context(&finish), try parsed(a, "{\"pick\":\"finish\"}")));
    try testing.expect(finish.saw("info: There's no stopped update to finish now, so nothing was changed.\n"));
    try testing.expect(!finish.asked("Install which?"));
}

test "the roll back task goes back to the previous build" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    _ = try world.installed();
    const first = (try world.state()).active.?.selection.server.commit;
    try fixtures.addNewerBattlestats(a, &world.fake, task_server, task_patch, "CNBetaWin3.3.4");
    var updating: Recorder = .init(a, &.{});
    try updateTask(world.context(&updating), try parsed(a, "{\"pick\":\"newest_build\"}"));

    var recorder: Recorder = .init(a, &.{});
    try rollbackTask(world.context(&recorder), .null);
    try testing.expectEqualStrings(first, (try world.state()).active.?.selection.server.commit);
}

/// Installed Kaysanrooms at `commit`, on `kaysanroomswithparse`, with its pretend host.
fn kaysanInstalled(world: *World, commit: []const u8) !void {
    try fixtures.addKaysanrooms(world.allocator, &world.fake);
    _ = try world.installed();
    var current = try world.state();
    current.active.?.selection = fixtures.kaysanEntry(.kaysanrooms);
    current.active.?.selection.server.commit = commit;
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);
}

test "Update's older commits on Kaysanrooms are only installable ones, and a list of none says why" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    try kaysanInstalled(world, fixtures.kaysan_commit);

    const out = try parsed(a, try commitsLook(lookAt(world), .null));
    const rows = (try field(out, "rows")).array.items;
    try testing.expectEqual(@as(usize, 2), rows.len);
    try testing.expect(std.mem.startsWith(u8, try string(rows[0], "id"), fixtures.kaysan_old_352_commit[0..8]));
    try testing.expect(std.mem.startsWith(u8, try string(rows[1], "id"), fixtures.kaysan_351_commit[0..8]));
    try testing.expect(!(try field(out, "more")).bool);
    try testing.expect((try field(out, "problem")) == .null);

    // Installed at the head of a branch whose other commits can't be installed: none is listed, and why.
    const bare = try World.init(a);
    defer bare.deinit();
    _ = try kaysanInstalledWith(bare, &.{ .real_351, .no_logger });
    const none = try parsed(a, try commitsLook(lookAt(bare), .null));
    try testing.expectEqual(@as(usize, 0), (try field(none, "rows")).array.items.len);
    try testing.expect(!(try field(none, "more")).bool);
    try testing.expectEqualStrings("No older commit of Kaysanrooms on branch kaysanroomswithparse can be installed by ZZZPSTools, so none is listed.", try string(none, "problem"));
}

/// Installed Kaysanrooms at the head of a pretend `kaysanroomswithparse` whose older commits are
/// of `kinds` (newest first); the ids, the head first. The copy is made already.
fn kaysanInstalledWith(world: *World, kinds: []const fixtures.KaysanKind) ![]const []const u8 {
    const ids = try kaysanInstalledNoCopy(world, kinds);
    _ = try hosts.copyOf(world.allocator, std.testing.io, world.fake.net(), hosts.kaysanrooms);
    return ids;
}

/// `kaysanInstalledWith` with no copy made.
fn kaysanInstalledNoCopy(world: *World, kinds: []const fixtures.KaysanKind) ![]const []const u8 {
    const a = world.allocator;
    const steps = try a.alloc(fixtures.KaysanStep, kinds.len + 1);
    steps[0] = .{ .kind = .installable_352 };
    for (kinds, steps[1..]) |kind, *step| step.* = .{ .kind = kind };
    const ids = try fixtures.addKaysanHistory(a, &world.fake, steps, &fixtures.kaysan_main_steps);
    _ = try world.installed();
    var current = try world.state();
    current.active.?.selection = fixtures.kaysanEntry(.kaysanrooms);
    current.active.?.selection.server.commit = ids.with_parse[0];
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, current);
    return ids.with_parse;
}

/// How many Kaysanrooms server commits commits.zon keeps a "can't be installed" for.
fn keptRefusals(world: *World) !usize {
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, world.root, .{});
    defer root.close(std.testing.io);
    const cache = try commits.Cache.load(world.allocator, std.testing.io, root);
    var count: usize = 0;
    for (cache.facts.items) |facts| {
        if (!std.mem.eql(u8, facts.repo, "kaysanrooms-server")) continue;
        if (facts.installable) |can| if (!can) {
            count += 1;
        };
    }
    return count;
}

test "Update's older-commit list stops reading after 6 refused commits in a row" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    // The head, then 60 commits that have no files at all.
    _ = try kaysanInstalledWith(world, &@as([60]fixtures.KaysanKind, @splat(.no_files)));

    const first = try parsed(a, try commitsLook(lookAt(world), .null));
    try testing.expect((try field(first, "more")).bool);
    try testing.expectEqual(@as(usize, 0), (try field(first, "rows")).array.items.len);
    try testing.expectEqualStrings("None of the next 6 commits of Kaysanrooms can be installed by ZZZPSTools.", try string(first, "problem"));
    try testing.expectEqual(@as(usize, 6), try keptRefusals(world));

    // Kept verdicts cost nothing: the next call reads 6 more past the 6 it knows.
    const second = try parsed(a, try commitsLook(lookAt(world), try parsed(a, "{\"count\":16}")));
    try testing.expect((try field(second, "more")).bool);
    try testing.expectEqual(@as(usize, 12), try keptRefusals(world));
    try testing.expectEqualStrings("None of the next 6 commits of Kaysanrooms can be installed by ZZZPSTools.", try string(second, "problem"));
}

test "Update's older-commit list reads at most 12 unknown verdicts per call" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    // Every sixth commit has a blank build.zig (an answer that tells nothing), the rest have no files.
    var kinds: [40]fixtures.KaysanKind = undefined;
    for (&kinds, 0..) |*kind, n| kind.* = if (n % 6 == 5) .blank_build else .no_files;
    _ = try kaysanInstalledWith(world, &kinds);

    const out = try parsed(a, try commitsLook(lookAt(world), .null));
    try testing.expect((try field(out, "more")).bool);
    try testing.expectEqual(@as(usize, 2), (try field(out, "rows")).array.items.len);
    try testing.expectEqualStrings("The next 12 commits of Kaysanrooms after these can't be installed by ZZZPSTools, so they aren't listed.", try string(out, "problem"));
    // 12 read: the 2 blank ones listed, and 10 refusals kept.
    try testing.expectEqual(@as(usize, 10), try keptRefusals(world));
}

test "Update's older-commit list with no copy and gitlab.com refusing says why, after one ls-refs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    var kinds: [10]fixtures.KaysanKind = @splat(.no_files);
    kinds[0] = .blank_build;
    kinds[2] = .installable_352;
    _ = try kaysanInstalledNoCopy(world, &kinds);
    try world.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    // gitlab.com says when to come back: 3200 seconds.
    world.fake.retry_after = 3200;
    world.fake.copies = try fixtures.copiesAt(a, world.root);
    const before = world.fake.requests;
    const lists_before = world.fake.ref_lists;

    const out = try parsed(a, try commitsLook(lookAt(world), .null));
    // One ls-refs, and nothing after the refusal.
    try testing.expectEqual(@as(usize, 1), world.fake.requests - before);
    try testing.expectEqual(@as(usize, 1), world.fake.ref_lists - lists_before);
    try testing.expectEqual(@as(usize, 0), (try field(out, "rows")).array.items.len);
    try testing.expect(!(try field(out, "more")).bool);
    try testing.expectEqualStrings("Can't download the list of commits for Kaysanrooms, branch kaysanroomswithparse. gitlab.com is limiting downloads from this connection. Try again in about 54 minutes.", try string(out, "problem"));
}

test "a Choose… on Kaysanrooms costs at most two git requests and no web request" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try World.init(a);
    defer world.deinit();
    try kaysanInstalled(world, fixtures.kaysan_commit);
    world.fake.ref_lists = 0;
    world.fake.pack_fetches = 0;
    world.fake.record_urls = true;
    world.fake.copies = try fixtures.copiesAt(a, world.root);
    const out = try parsed(a, try commitsLook(lookAt(world), .null));
    try testing.expectEqual(@as(usize, 2), (try field(out, "rows")).array.items.len);
    try testing.expect(world.fake.ref_lists + world.fake.pack_fetches <= 2);
    for (world.fake.urls.items) |url| try testing.expect(std.mem.indexOf(u8, url, "gitlab.com") == null);
    // Show more (a new look): one ls-refs, no fetch.
    world.fake.copies = try fixtures.copiesAt(a, world.root);
    _ = try commitsLook(lookAt(world), try parsed(a, "{\"count\":16}"));
    try testing.expectEqual(@as(usize, 2), world.fake.ref_lists);
    try testing.expectEqual(@as(usize, 1), world.fake.pack_fetches);
    for (world.fake.urls.items) |url| try testing.expect(std.mem.indexOf(u8, url, "gitlab.com") == null);
}

test "Update's older commits say when the Kaysanrooms copy couldn't be updated" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Copy made; a new look finds gitlab.com answering 429: the rows are the copy's, and the
    // problem says its newest commits may be missing.
    const world = try World.init(a);
    defer world.deinit();
    try kaysanInstalled(world, fixtures.kaysan_commit);
    _ = try hosts.copyOf(a, std.testing.io, world.fake.net(), hosts.kaysanrooms);
    world.fake.copies = try fixtures.copiesAt(a, world.root);
    try world.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    const out = try parsed(a, try commitsLook(lookAt(world), .null));
    try testing.expectEqual(@as(usize, 2), (try field(out, "rows")).array.items.len);
    const problem = try string(out, "problem");
    try testing.expect(std.mem.startsWith(u8, problem, "Can't reach gitlab.com to update ZZZPSTools' copy of Kaysanrooms, so its newest commits may be missing."));
    try testing.expect(std.mem.indexOf(u8, problem, "gitlab.com is limiting downloads from this connection.") != null);

    // No copy and gitlab.com refusing: no rows, and why, with gitlab.com's words.
    const bare = try World.init(a);
    defer bare.deinit();
    try kaysanInstalled(bare, fixtures.kaysan_commit);
    bare.fake.copies = try fixtures.copiesAt(a, bare.root);
    try bare.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    const none = try parsed(a, try commitsLook(lookAt(bare), .null));
    try testing.expectEqual(@as(usize, 0), (try field(none, "rows")).array.items.len);
    const why = try string(none, "problem");
    try testing.expect(std.mem.startsWith(u8, why, "Can't download the list of commits for Kaysanrooms, branch kaysanroomswithparse."));
    try testing.expect(std.mem.indexOf(u8, why, "gitlab.com is limiting downloads from this connection.") != null);
}
