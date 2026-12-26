//! `ZZZPSTools status`: what's installed, whether updates exist, the game and its players (spec 9.5).

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const commits = @import("commits.zig");
const game = @import("game.zig");
const hosts = @import("hosts.zig");
const layout_mod = @import("layout.zig");
const logger_mod = @import("logger.zig");
const liveaudio = @import("liveaudio.zig");
const livesetup = @import("livesetup.zig");
const mirror = @import("mirror.zig");
const net_mod = @import("net.zig");
const players = @import("players.zig");
const servers = @import("servers.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const words = @import("words.zig");
const Events = @import("events.zig").Events;
const System = @import("system.zig").System;

pub const releases_url = "https://api.github.com/repos/mcbeaver98/ZZZPSTools/releases/latest";
pub const releases_page = "https://github.com/mcbeaver98/ZZZPSTools/releases/latest";

/// Lets `gather` save the fetched list only while nothing else may write state.zon (the
/// window's tasks). `enter` false: the fresh list is used but not saved. The CLI has none.
pub const Gate = struct {
    context: *anyopaque,
    enter: *const fn (*anyopaque) bool,
    leave: *const fn (*anyopaque) void,
};

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    net: net_mod.Net,
    /// For the combat logger's Node.js look.
    system: System,
    events: Events,
    now: i64,
    /// This program's version, e.g. `0.1.0`.
    version: []const u8,
    /// Set by the window while its tasks may run; the command line has none.
    gate: ?Gate = null,
    /// The servers Setup offers: with the installed one, the servers whose list is read.
    offered: []const catalog.Source = &catalog.offered,
};

/// Everything `status` tells, as plain data, for the CLI's lines and the window's screens.
pub const Facts = struct {
    /// ZZZPSTools' version.
    version: []const u8,
    /// Null before setup.
    install: ?Install,
    release: Release,
};

pub const Install = struct {
    build: state_mod.Build,
    /// The version list used: fetched now, or the saved copy when `catalog_problem` says why.
    listing: catalog.Listing,
    /// When the list was fetched: now for a fresh list, the saved time otherwise (0: never).
    catalog_time: i64,
    catalog_problem: ?Problem,
    /// A picked build's branch head, when the list knows it.
    newest: ?Newest,
    /// Newer server or patch commits for this game version; null when none or the build was picked.
    newer_commits: ?catalog.Entry,
    /// A newer game version; null when none, or while an update is stopped between steps.
    newer_client: ?NewerClient,
    /// Null before a game folder is known.
    game: ?Game,
    /// Null when live audio isn't set up.
    live_audio: ?LiveAudio,
    players: Players,
};

pub const Newest = struct { commit: []const u8, has_patch: bool };

pub const NewerClient = struct {
    version: []const u8,
    /// The game's version to `version`, oldest first; fewer than 2 when there's no guess.
    likely: []const []const u8,
};

/// What's in the game folder.
pub const Found = union(enum) {
    /// Its client version: "" when it can't be told.
    version: []const u8,
    /// Why the folder can't be read.
    unreadable: anyerror,
};

pub const Game = struct {
    folder: []const u8,
    found: Found,
    /// An update stopped between steps at this game version.
    stopped: ?state_mod.SteppedUpdate,
    /// Null when the folder can't be read.
    logger: ?logger_mod.Report,
    patch_problem: ?game.PatchProblem,
};

pub const LiveAudio = struct { on: bool, live_folder: []const u8, left_in_game: bool };

pub const Players = union(enum) { nobody_yet, unreadable: anyerror, list: []const players.Player };

pub const Release = union(enum) { none_published, unreachable_now: Problem, unreadable, newer: Newer, newest };

/// A newer release, and its zip when ZZZPSTools can install it itself.
pub const Newer = struct { version: []const u8, installable: ?Installable };

/// The release's `ZZZPSTools-v<version>.zip`: where to download it, its size, and the SHA-256
/// GitHub lists for it (lower-case hex).
pub const Installable = struct { url: []const u8, size: u64, sha256: [64]u8 };

/// A failed request: its error and the network's last failure, copied when it happened.
pub const Problem = struct { err: anyerror, failure: ?net_mod.Failure, copy: ?CopyNames = null };

/// The site and title of a repo's copy, set when the problem is the copy's failed update.
pub const CopyNames = struct { site: []const u8, title: []const u8 };

/// Says `status`: reads and fetches everything, then prints it. Fetching takes seconds, so it
/// first says it's checking; the window uses `gather` and `print` and has its own progress.
pub fn run(ctx: Context) !void {
    ctx.events.say(.info, "Checking for updates...", .{});
    try print(ctx.allocator, ctx.events, try gather(ctx));
}

/// Reads and fetches everything `status` tells. Says nothing: only log-only notes (the
/// addresses read). Saves the fetched version list to state.zon, as `status` always has.
pub fn gather(ctx: Context) !Facts {
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    var current = try state_mod.load(ctx.allocator, ctx.io, root);
    const install: ?Install = if (current.active) |active| try gatherInstall(ctx, root, &current, active) else null;
    return .{ .version = ctx.version, .install = install, .release = gatherRelease(ctx) };
}

fn gatherInstall(ctx: Context, root: std.Io.Dir, current: *state_mod.State, build: state_mod.Build) !Install {
    const active = build.selection;
    const refreshed = try refreshCatalog(ctx, root, current, active.source);
    const listing = refreshed.listing;
    const found: ?Found = if (current.game) |known| try readGame(ctx, known.folder) else null;
    const newest: ?Newest = if (!build.picked) null else if (catalog.headOf(listing.heads, active.source, active.server.branch)) |head|
        .{ .commit = head.commit, .has_patch = hasEntry(listing.entries, head) }
    else
        null;
    const newer_commits: ?catalog.Entry = if (build.picked) null else catalog.newerCommits(listing.entries, active);
    // An update stopped between steps is said with the game; what's next is its own business.
    const stopped = if (found) |game_found| switch (game_found) {
        .version => |version| game.stoppedUpdate(current.*, version),
        .unreadable => null,
    } else null;
    const newer_client: ?NewerClient = if (stopped != null) null else try gatherNewerClient(ctx, root, listing, active, refreshed.fresh);
    const game_facts: ?Game = if (current.game) |known| try gatherGame(ctx, current.*, known, found.?, stopped) else null;
    return .{
        .build = build,
        .listing = listing,
        .catalog_time = refreshed.catalog_time,
        .catalog_problem = refreshed.problem,
        .newest = newest,
        .newer_commits = newer_commits,
        .newer_client = newer_client,
        .game = game_facts,
        .live_audio = try gatherLiveAudio(ctx, root, current.*),
        .players = try gatherPlayers(ctx, active),
    };
}

/// The version list; whether the installed server's part of it is the one just fetched rather
/// than the saved copy, and why it isn't when it isn't.
const Refreshed = struct { listing: catalog.Listing, fresh: bool, catalog_time: i64, problem: ?Problem = null };

fn refreshCatalog(ctx: Context, root: std.Io.Dir, current: *state_mod.State, installed: catalog.Source) !Refreshed {
    const fetched = try hosts.fetchCatalog(ctx.allocator, ctx.io, ctx.net, .{ .entries = current.catalog, .heads = current.heads }, try hosts.toRead(ctx.allocator, ctx.offered, installed));
    // Another server's site that can't be read doesn't matter here: only the log says so.
    for (fetched.missed) |missed| if (missed.source != installed)
        ctx.events.note("The list of versions for {s} couldn't be downloaded ({s}), so its saved part is kept.", .{ missed.source.title(), @errorName(missed.err) });
    // A part read from a copy that couldn't be updated is used and saved; the installed server's
    // is its problem, since its newest commits may be missing.
    for (fetched.stale) |stale| if (stale.source != installed)
        ctx.events.note("The list of versions for {s} was read from ZZZPSTools' copy of its repo, which couldn't be updated ({s}).", .{ stale.source.title(), @errorName(stale.err) });
    const missed_own = fetched.missedFor(installed);
    const own = missed_own orelse fetched.staleFor(installed);
    // The list's time is when the installed server's part was fetched.
    const catalog_time = if (own == null) ctx.now else current.catalog_time;
    if (!fetched.none()) {
        current.catalog = fetched.listing.entries;
        current.heads = fetched.listing.heads;
        current.catalog_time = catalog_time;
        // status takes no lock, and fetching takes seconds: keep anything another window
        // (an update, a rollback) saved meanwhile, and change only the list.
        // The window's tasks write state.zon under run.lock, which status doesn't take: its gate
        // says when saving is safe, and a closed one only skips the save.
        const open = if (ctx.gate) |gate| gate.enter(gate.context) else true;
        if (open) {
            defer if (ctx.gate) |gate| gate.leave(gate.context);
            var latest = try state_mod.load(ctx.allocator, ctx.io, root);
            latest.catalog = fetched.listing.entries;
            latest.heads = fetched.listing.heads;
            if (own == null) latest.catalog_time = ctx.now;
            try state_mod.save(ctx.io, root, latest);
        }
    }
    return .{
        .listing = fetched.listing,
        .fresh = own == null,
        .catalog_time = catalog_time,
        .problem = if (own) |missed| .{ .err = missed.err, .failure = missed.failure, .copy = if (missed_own == null) copyNames(installed) else null } else null,
    };
}

fn copyNames(installed: catalog.Source) CopyNames {
    const repo = sourcetable.of(installed).server_repo;
    return .{ .site = repo.site, .title = mirror.titleOf(repo) };
}

fn short(commit: []const u8) []const u8 {
    return commit[0..@min(12, commit.len)];
}

/// What's in the game folder `folder`.
fn readGame(ctx: Context, folder: []const u8) !Found {
    const identity = zift.detectIdentity(ctx.allocator, ctx.io, folder) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .unreadable = err };
    };
    return .{ .version = if (identity) |game_identity| game_identity.version else "" };
}

/// The newer game version, if any, and the steps likely to get there. With the saved list
/// (`fresh` false) the sites are out of reach, so the history isn't tried.
fn gatherNewerClient(ctx: Context, root: std.Io.Dir, listing: catalog.Listing, active: catalog.Entry, fresh: bool) !?NewerClient {
    const newer = catalog.newerClient(listing.entries, active) orelse return null;
    var cache = try commits.Cache.load(ctx.allocator, ctx.io, root);
    const commit_ctx: commits.Context = .{ .allocator = ctx.allocator, .io = ctx.io, .net = ctx.net, .events = ctx.events, .root = root, .cache = &cache };
    const likely: []const []const u8 = if (fresh) try commits.likelySteps(commit_ctx, newer.source, newer.patch.branch, active.client_version, newer.client_version) else &.{};
    return .{ .version = newer.client_version, .likely = likely };
}

/// The server and patch, the client version, the updates on offer and the newer game version.
fn printVersions(allocator: std.mem.Allocator, events: Events, install: Install) !void {
    const build = install.build;
    const active = build.selection;
    if (!build.picked) {
        events.say(.info, "Server: {s}, branch {s}, commit {s}", .{ active.source.title(), active.server.branch, short(active.server.commit) });
    } else if (install.newest) |head| {
        const no_patch = if (head.has_patch) "" else ", which has no patch yet";
        events.say(.info, "Server: {s}, branch {s}, commit {s}, picked on purpose (the newest is {s}{s})", .{ active.source.title(), active.server.branch, short(active.server.commit), short(head.commit), no_patch });
    } else {
        events.say(.info, "Server: {s}, branch {s}, commit {s}, picked on purpose", .{ active.source.title(), active.server.branch, short(active.server.commit) });
    }
    events.say(.info, "Patch: {s}, branch {s}, commit {s}", .{ hosts.patchRepo(active.source).name, active.patch.branch, short(active.patch.commit) });
    const label = catalog.label(active);
    events.say(.info, "Client version: {s}{s}{s}", .{ active.client_version, if (label.len != 0) " - " else "", label });
    // After "Install it anyway" the game is another version than the build, and update refuses
    // until they match (`printGame` warns).
    const other_game = if (install.game) |game_facts| switch (game_facts.found) {
        .version => |version| version.len != 0 and !std.mem.eql(u8, version, active.client_version),
        .unreadable => false,
    } else false;
    // A commit picked on purpose isn't told of newer commits for its version, but still of a
    // newer game version.
    if (build.picked) {
        if (!other_game) events.say(.info, "`ZZZPSTools update` offers the newest when you want it.", .{});
    } else if (install.newer_commits) |newer| {
        events.say(.success, "Update available: newer server or patch commits for {s} (server {s}, patch {s}).", .{ newer.client_version, short(newer.server.commit), short(newer.patch.commit) });
    } else {
        events.say(.info, "The server and patch are up to date.", .{});
    }
    if (install.newer_client) |newer| {
        const from = active.client_version;
        if (newer.likely.len > 2) {
            events.say(.success, "A newer client version is available: {s}. Likely steps: {s}, with a .ziff file for each.", .{ newer.version, try std.mem.join(allocator, " -> ", newer.likely) });
        } else if (newer.likely.len == 2) {
            events.say(.success, "A newer client version is available: {s}. Switching needs a .ziff update from {s}.", .{ newer.version, from });
        } else {
            events.say(.success, "A newer client version is available: {s}. Updating needs .ziff files from {s}, one step at a time; `ZZZPSTools update` names them.", .{ newer.version, from });
        }
    }
}

/// Whether some entry is for `head`'s commit, so the head has a patch.
fn hasEntry(entries: []const catalog.Entry, head: catalog.Head) bool {
    for (entries) |entry| {
        if (entry.source == head.source and std.mem.eql(u8, entry.server.branch, head.branch) and std.mem.eql(u8, entry.server.commit, head.commit)) return true;
    }
    return false;
}

/// What's in the game folder `known.folder` (`found`, read already): the logger and the patch
/// files only when the folder can be read.
fn gatherGame(ctx: Context, current: state_mod.State, known: state_mod.Game, found: Found, stopped: ?state_mod.SteppedUpdate) !Game {
    const version = switch (found) {
        .version => |told| told,
        .unreadable => return .{ .folder = known.folder, .found = found, .stopped = null, .logger = null, .patch_problem = null },
    };
    return .{
        .folder = known.folder,
        .found = found,
        .stopped = stopped,
        .logger = try logger_mod.describe(ctx.allocator, ctx.io, ctx.system, ctx.layout, current, version),
        // Only asked with an active build (`gatherInstall`).
        .patch_problem = try game.checkPatch(ctx.allocator, ctx.io, known.folder, try sourcetable.gameFiles(ctx.allocator, current.active.?.selection.source, current.active.?.selection.client_version), current.patch_files),
    };
}

fn printGame(events: Events, install: Install) void {
    const active = install.build.selection;
    const game_facts = install.game orelse return;
    events.say(.info, "Game folder: {s}", .{game_facts.folder});
    const version = switch (game_facts.found) {
        .version => |told| told,
        .unreadable => |err| {
            events.say(.warning, "Can't read the game folder.", .{});
            words.report(events, err);
            return;
        },
    };
    if (version.len == 0) {
        events.say(.warning, "Can't tell which client version is in the game folder.", .{});
    } else if (!std.mem.eql(u8, version, active.client_version)) {
        events.say(.warning, "The game is {s}, but the installed server is for {s}.", .{ version, active.client_version });
        if (game_facts.stopped) |record| game.sayStoppedUpdate(events, .warning, record, version);
    } else {
        events.say(.info, "Game client: {s}", .{version});
    }
    const combat_logger = game_facts.logger.?;
    printLogger(events, combat_logger, version);
    if (game_facts.patch_problem) |problem| {
        // The line above says it better.
        const said = std.mem.eql(u8, problem.name, "thaumiel.dll") and (combat_logger.kind == .unasked or combat_logger.kind == .gone or combat_logger.kind == .upstream);
        if (!said) events.say(.warning, "{s} in the game folder is {s}. Run `ZZZPSTools setup` again to reinstall the patch.", .{ problem.name, if (problem.missing) "missing" else "not the installed version" });
    }
}

/// One line about the combat logger, and none for a player who's never had one
/// (complete-logger spec 3.9).
fn printLogger(events: Events, combat_logger: logger_mod.Report, game_version: []const u8) void {
    switch (combat_logger.kind) {
        .none => {},
        .on => {
            if (!combat_logger.fits) {
                const other = if (combat_logger.named) |named| !std.mem.eql(u8, named, game_version) else false;
                if (other) {
                    events.say(.warning, "Combat logger: on, but it was made for {s} and the game is {s}.", .{ combat_logger.named.?, game_version });
                } else events.say(.warning, "Combat logger: on, but it said it wasn't made for {s}.", .{game_version});
            }
            if (!combat_logger.node) events.say(.warning, "Combat logger: on, but Node.js isn't on this PC, so it can't make its files.", .{});
            if (combat_logger.fits and combat_logger.node) {
                if (combat_logger.named) |named| events.say(.info, "Combat logger: on (made for {s})", .{named}) else events.say(.info, "Combat logger: on", .{});
            }
        },
        .off => events.say(.info, "Combat logger: off. `ZZZPSTools run --logger` turns it on.", .{}),
        .unasked => events.say(.info, "Combat logger: thaumiel.dll in the game folder is one. `ZZZPSTools run` asks whether to keep it.", .{}),
        .gone => if (combat_logger.has_copy) {
            events.say(.warning, "Combat logger: missing from the game folder. `ZZZPSTools run` asks whether to put it back.", .{});
        } else events.say(.warning, "Combat logger: missing from the game folder. `ZZZPSTools run` puts the normal thaumiel.dll back.", .{}),
        .bundled => if (combat_logger.node) {
            events.say(.info, "Combat logger: part of Kaysanrooms", .{});
        } else events.say(.warning, "Combat logger: part of Kaysanrooms, but Node.js isn't on this PC, so it can't make its files.", .{}),
        .upstream => events.say(.info, "Combat logger: thaumiel.dll in the game folder is one, and Upstream remielle doesn't use it. `ZZZPSTools run` puts the normal thaumiel.dll back.", .{}),
    }
}

/// Whether live audio is on, and whether it was left in the game (live-audio spec 3.7).
/// Null when it isn't set up, or there's no game folder.
fn gatherLiveAudio(ctx: Context, root: std.Io.Dir, current: state_mod.State) !?LiveAudio {
    const live = current.live_audio orelse return null;
    const known = current.game orelse return null;
    const p = try liveaudio.paths(ctx.allocator, known.folder, known.exe_name);
    const in_game = liveaudio.sessionOpen(ctx.allocator, ctx.io, p) catch false;
    return .{
        .on = livesetup.isOn(current),
        .live_folder = live.live_folder,
        // Not left while the Play or `run` that put it in is open: that puts the beta's back.
        .left_in_game = in_game and !try servers.runOpen(ctx.allocator, ctx.io, root, ctx.system),
    };
}

fn printLiveAudio(events: Events, live_audio: ?LiveAudio) void {
    const live = live_audio orelse return;
    if (live.on) events.say(.info, "Live audio: on (live game {s})", .{live.live_folder}) else events.say(.info, "Live audio: off", .{});
    if (live.left_in_game) events.say(.warning, "Live audio was left in the game folder; the next command puts the beta's audio back.", .{});
}

fn gatherPlayers(ctx: Context, active: catalog.Entry) !Players {
    const source = try ctx.layout.serverCode(ctx.allocator, ctx.io, active);
    const config_path = try std.fs.path.join(ctx.allocator, &.{ source, "gamesv", "config.zon" });
    const config = std.Io.Dir.cwd().readFileAlloc(ctx.io, config_path, ctx.allocator, .limited(1024 * 1024)) catch "";
    const base_uid = players.baseUid(ctx.allocator, config);

    var data = std.Io.Dir.cwd().openDir(ctx.io, try ctx.layout.path(ctx.allocator, &.{"data"}), .{}) catch |err| switch (err) {
        error.FileNotFound => return .nobody_yet,
        else => |e| return e,
    };
    defer data.close(ctx.io);
    const list = players.list(ctx.allocator, ctx.io, data, base_uid) catch |err| {
        if (err == error.OutOfMemory) return err;
        return .{ .unreadable = err };
    };
    if (list.len == 0) return .nobody_yet;
    return .{ .list = list };
}

fn printPlayers(allocator: std.mem.Allocator, events: Events, who: Players) !void {
    switch (who) {
        .nobody_yet => events.say(.info, "Players: nobody has logged in yet.", .{}),
        .unreadable => |err| words.report(events, err),
        .list => |list| {
            events.say(.info, "Players:", .{});
            for (list) |player| events.say(.info, "  {s}", .{try players.describe(allocator, player)});
        },
    }
}

/// The version in a GitHub `releases/latest` reply, without a leading `v`.
pub fn releaseVersion(allocator: std.mem.Allocator, reply: []const u8) ?[]const u8 {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, reply, .{}) catch return null;
    if (parsed != .object) return null;
    const tag = parsed.object.get("tag_name") orelse return null;
    if (tag != .string) return null;
    return std.mem.trimStart(u8, tag.string, "vV");
}

/// The release's own zip, `ZZZPSTools-v<version>.zip`, with a SHA-256 GitHub lists for it; null
/// when the reply has none, so ZZZPSTools can't install that release itself.
pub fn releaseInstallable(allocator: std.mem.Allocator, reply: []const u8, version: []const u8) ?Installable {
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, reply, .{}) catch return null;
    if (parsed != .object) return null;
    const assets = parsed.object.get("assets") orelse return null;
    if (assets != .array) return null;
    const name = std.fmt.allocPrint(allocator, "ZZZPSTools-v{s}.zip", .{version}) catch return null;
    for (assets.array.items) |asset| {
        if (asset != .object) continue;
        const asset_name = asset.object.get("name") orelse continue;
        if (asset_name != .string or !std.mem.eql(u8, asset_name.string, name)) continue;
        const url = asset.object.get("browser_download_url") orelse return null;
        const size = asset.object.get("size") orelse return null;
        const digest = asset.object.get("digest") orelse return null;
        if (url != .string or size != .integer or size.integer < 0 or digest != .string) return null;
        const prefix = "sha256:";
        if (!std.mem.startsWith(u8, digest.string, prefix)) return null;
        const hex = digest.string[prefix.len..];
        if (hex.len != 64) return null;
        var sha256: [64]u8 = undefined;
        for (hex, 0..) |char, i| {
            if (!std.ascii.isHex(char)) return null;
            sha256[i] = std.ascii.toLower(char);
        }
        return .{ .url = url.string, .size = @intCast(size.integer), .sha256 = sha256 };
    }
    return null;
}

/// Reads GitHub's newest published release and compares it with `current_version`.
pub fn readRelease(allocator: std.mem.Allocator, io: std.Io, net: net_mod.Net, current_version: []const u8) Release {
    const reply = net.text(allocator, io, releases_url) catch |err| {
        if (err == error.NotFound) return .none_published;
        // The network's last failure, copied now, before another request replaces it.
        return .{ .unreachable_now = .{ .err = err, .failure = if (net.lastFailure()) |failure| failure.* else null } };
    };
    const latest = releaseVersion(allocator, reply) orelse return .unreadable;
    if (catalog.compareVersions(latest, current_version) != .gt) return .newest;
    return .{ .newer = .{ .version = latest, .installable = releaseInstallable(allocator, reply, latest) } };
}

fn gatherRelease(ctx: Context) Release {
    return readRelease(ctx.allocator, ctx.io, ctx.net, ctx.version);
}

fn printRelease(events: Events, version: []const u8, release: Release) void {
    switch (release) {
        .none_published => events.say(.info, "ZZZPSTools {s}. No releases have been published yet.", .{version}),
        .unreachable_now => |problem| {
            events.say(.warning, "ZZZPSTools {s}. Can't check for a newer release right now.", .{version});
            words.reason(events, problem.err, if (problem.failure) |*failure| failure else null);
        },
        .unreadable => events.say(.warning, "ZZZPSTools {s}. Can't check for a newer release right now.", .{version}),
        .newer => |latest| {
            events.say(.success, "ZZZPSTools {s} is available (this is {s}): {s}", .{ latest.version, version, releases_page });
            if (latest.installable != null) events.say(.info, "Run `ZZZPSTools update-tool` to update it.", .{});
        },
        .newest => events.say(.info, "ZZZPSTools {s} is the newest release.", .{version}),
    }
}

/// The warning for a failed version list: the copy's line when the copy couldn't be updated
/// (chosen by network or local failure), else the saved-list line.
pub fn problemLine(allocator: std.mem.Allocator, problem: Problem) ![]const u8 {
    const copy = problem.copy orelse return "Can't check for updates right now, so the saved list of versions is used. It may be out of date.";
    if (problem.failure != null) return std.fmt.allocPrint(allocator, mirror.stale_words, .{ copy.site, copy.title });
    return std.fmt.allocPrint(allocator, mirror.stale_local_words, .{copy.title});
}

/// Says `facts` exactly as `status` always has.
pub fn print(allocator: std.mem.Allocator, events: Events, facts: Facts) !void {
    if (facts.install) |install| {
        if (install.catalog_problem) |problem| {
            const line = try problemLine(allocator, problem);
            events.say(.warning, "{s}", .{line});
            words.reason(events, problem.err, if (problem.failure) |*failure| failure else null);
        }
        try printVersions(allocator, events, install);
        printGame(events, install);
        printLiveAudio(events, install.live_audio);
        try printPlayers(allocator, events, install.players);
    } else {
        events.say(.info, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup`.", .{});
    }
    printRelease(events, facts.version, facts.release);
}

const testing = @import("testing.zig");
const logger = @import("logger.zig");
const Recorder = @import("events.zig").Recorder;

test "status before setup says so and still checks for a release" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = allocator };
    var recorder: Recorder = .init(allocator, &.{});
    try run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .layout = .{ .root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path }) },
        .net = fake.net(), .system = no_windows.system(),
        .events = recorder.events(),
        .now = 0,
        .version = "0.1.0",
    });
    try std.testing.expect(recorder.saw("ZZZPSTools isn't set up yet."));
    try std.testing.expect(recorder.saw("No releases have been published yet."));
}

const release_reply =
    \\{"tag_name":"v0.2.1","assets":[
    \\{"name":"notes.txt","size":3,"digest":"sha256:0000000000000000000000000000000000000000000000000000000000000000","browser_download_url":"https://example.invalid/notes.txt"},
    \\{"name":"ZZZPSTools-v0.2.1.zip","size":2956761,
    \\"digest":"sha256:88868806027A99E7E84155B4B68FE69EB81AD85E69FBFA4A70D0CFA123164D1D",
    \\"browser_download_url":"https://github.com/mcbeaver98/ZZZPSTools/releases/download/v0.2.1/ZZZPSTools-v0.2.1.zip"}]}
;

test "a newer release names its zip, its size and its SHA-256" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const found = releaseInstallable(a, release_reply, "0.2.1") orelse return error.TestExpectedInstallable;
    try std.testing.expectEqualStrings("https://github.com/mcbeaver98/ZZZPSTools/releases/download/v0.2.1/ZZZPSTools-v0.2.1.zip", found.url);
    try std.testing.expectEqual(@as(u64, 2956761), found.size);
    try std.testing.expectEqualStrings("88868806027a99e7e84155b4b68fe69eb81ad85e69fbfa4a70d0cfa123164d1d", &found.sha256);
}

test "a release without its own zip or a SHA-256 can't be installed from inside" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = "\"browser_download_url\":\"https://github.com/mcbeaver98/ZZZPSTools/releases/download/v0.2.1/ZZZPSTools-v0.2.1.zip\"";
    const good = "88868806027a99e7e84155b4b68fe69eb81ad85e69fbfa4a70d0cfa123164d1d";
    const replies = [_][]const u8{
        "{\"tag_name\":\"v0.2.1\"}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.0.zip\",\"size\":5,\"digest\":\"sha256:" ++ good ++ "\"," ++ url ++ "}]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.1.zip\",\"size\":5,\"digest\":\"md5:0123456789abcdef0123456789abcdef\"," ++ url ++ "}]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.1.zip\",\"size\":5," ++ url ++ "}]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.1.zip\",\"size\":5,\"digest\":\"sha256:" ++ good[0..63] ++ "\"," ++ url ++ "}]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.1.zip\",\"size\":5,\"digest\":\"sha256:" ++ good[0..63] ++ "z\"," ++ url ++ "}]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[{\"name\":\"ZZZPSTools-v0.2.1.zip\",\"size\":5,\"digest\":\"sha256:" ++ good ++ "\"}]}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":{\"name\":\"ZZZPSTools-v0.2.1.zip\"}}",
        "{\"tag_name\":\"v0.2.1\",\"assets\":[\"ZZZPSTools-v0.2.1.zip\"]}",
        "not json",
    };
    for (replies) |reply| {
        if (releaseInstallable(a, reply, "0.2.1")) |found| {
            std.debug.print("installable from {s}: {s}\n", .{ reply, found.url });
            return error.TestUnexpectedInstallable;
        }
    }
}

test "status names update-tool only when the release can be installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const update_tool = "Run `ZZZPSTools update-tool` to update it.";

    var fake: net_mod.Fake = .{ .allocator = a };
    try fake.put(releases_url, release_reply);
    var recorder: Recorder = .init(a, &.{});
    try run(.{ .allocator = a, .io = std.testing.io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = recorder.events(), .now = 0, .version = "0.2.0" });
    try std.testing.expect(recorder.saw("ZZZPSTools 0.2.1 is available (this is 0.2.0)"));
    try std.testing.expect(recorder.saw(update_tool));

    var bare: net_mod.Fake = .{ .allocator = a };
    try bare.put(releases_url, "{\"tag_name\":\"v0.2.1\"}");
    var plain: Recorder = .init(a, &.{});
    try run(.{ .allocator = a, .io = std.testing.io, .layout = .{ .root = root }, .net = bare.net(), .system = no_windows.system(), .events = plain.events(), .now = 0, .version = "0.2.0" });
    try std.testing.expect(plain.saw("ZZZPSTools 0.2.1 is available (this is 0.2.0)"));
    try std.testing.expect(!plain.saw(update_tool));
}

test "status's newer release carries the file to install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: net_mod.Fake = .{ .allocator = a };
    try fake.put(releases_url, release_reply);
    var recorder: Recorder = .init(a, &.{});
    const ctx: Context = .{
        .allocator = a,
        .io = std.testing.io,
        .layout = .{ .root = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path }) },
        .net = fake.net(),
        .system = no_windows.system(),
        .events = recorder.events(),
        .now = 0,
        .version = "0.2.0",
    };
    const newer = switch ((try gather(ctx)).release) {
        .newer => |found| found,
        else => return error.TestExpectedNewer,
    };
    try std.testing.expectEqualStrings("0.2.1", newer.version);
    try std.testing.expectEqual(@as(u64, 2956761), newer.installable.?.size);

    var old: net_mod.Fake = .{ .allocator = a };
    try old.put(releases_url, "{\"tag_name\":\"v0.2.0\",\"name\":\"ZZZPSTools 0.2.0\"}");
    var older = ctx;
    older.net = old.net();
    older.version = "0.1.0";
    const plain = switch ((try gather(older)).release) {
        .newer => |found| found,
        else => return error.TestExpectedNewer,
    };
    try std.testing.expectEqualStrings("0.2.0", plain.version);
    try std.testing.expect(plain.installable == null);
}

test "status says it's checking before anything is fetched" {
    // It fetches for several seconds before it can print anything; the line keeps the window from
    // sitting blank (seen in the clean-PC test: about 15 seconds of an empty Status.cmd window).
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try Scene.open(a);
    defer scene.tmp.cleanup();
    var ctx = scene.context(a);
    var watch: FirstRequest = .{ .inner = ctx.net, .log = &scene.recorder.log, .allocator = a };
    ctx.net = watch.net();
    try run(ctx);
    try std.testing.expectEqualStrings(checking_line, watch.said orelse return error.TestExpectedRequest);
}

/// A network that notes what had been said when the first request came, then passes every
/// call on to `inner`.
const FirstRequest = struct {
    inner: net_mod.Net,
    log: *std.Io.Writer.Allocating,
    allocator: std.mem.Allocator,
    said: ?[]const u8 = null,

    fn net(self: *FirstRequest) net_mod.Net {
        var n = self.inner;
        n.context = self;
        n.getFn = get;
        n.gitFn = git;
        n.lookupFn = if (self.inner.lookupFn != null) lookup else null;
        return n;
    }

    fn from(context: ?*anyopaque) *FirstRequest {
        return @ptrCast(@alignCast(context.?));
    }

    fn noteFirst(self: *FirstRequest) !void {
        if (self.said == null) self.said = try self.allocator.dupe(u8, self.log.written());
    }

    fn get(context: ?*anyopaque, url: []const u8, out: *std.Io.Writer) anyerror!u16 {
        const self = from(context);
        try self.noteFirst();
        return self.inner.getFn(self.inner.context, url, out);
    }

    fn git(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: net_mod.GitFetch, seen: *net_mod.Outcome) anyerror!u64 {
        const self = from(context);
        try self.noteFirst();
        return self.inner.gitFn(self.inner.context, allocator, io, fetch, seen);
    }

    fn lookup(context: ?*anyopaque, io: std.Io, host: []const u8, out: []std.Io.net.IpAddress) anyerror!usize {
        const self = from(context);
        return self.inner.lookupFn.?(self.inner.context, io, host, out);
    }
};

test "status shows versions, updates, the game and the players" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    try tmp.dir.createDirPath(io, "data");
    var data = try tmp.dir.openDir(io, "data", .{});
    try players.writeSample(io, data, &.{ 1, 2 }, &.{"tester"});
    try data.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = "save" });
    data.close(io);

    var installed = state_mod.sample_entry;
    installed.server.commit = "0000000000000000000000000000000000000000";
    installed.server.branch = "0.1.x";
    try state_mod.save(io, tmp.dir, .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = installed },
    });
    var fake: net_mod.Fake = .{ .allocator = allocator };
    try testing.addRemote(allocator, &fake);
    try fake.put(releases_url, "{\"tag_name\":\"v0.2.0\",\"name\":\"ZZZPSTools 0.2.0\"}");
    var recorder: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = recorder.events(), .now = 0, .version = "0.1.0" });

    try std.testing.expect(recorder.saw("Server: Battle-stats (adds combat logs), branch 0.1.x, commit 000000000000"));
    try std.testing.expect(recorder.saw("Client version: CNBetaWin3.3.4 - CN Beta"));
    try std.testing.expect(recorder.saw("Update available: newer server or patch commits for CNBetaWin3.3.4"));
    try std.testing.expect(recorder.saw("Game client: CNBetaWin3.3.4"));
    try std.testing.expect(recorder.saw("remielle.exe in the game folder is missing."));
    try std.testing.expect(recorder.saw("UID 666  tester  save 4 bytes, "));
    try std.testing.expect(recorder.saw("UID 667  (name unknown)  no save yet"));
    try std.testing.expect(recorder.saw("ZZZPSTools 0.2.0 is available (this is 0.1.0)"));
}

test "status says whether live audio is on, and when it was left in the game folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    var state: state_mod.State = .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = state_mod.sample_entry },
        .live_audio = .{ .on = true, .live_folder = "D:\\Live\\ZenlessZoneZero Game", .game_folder = game_path },
    };
    try state_mod.save(io, tmp.dir, state);
    var fake: net_mod.Fake = .{ .allocator = allocator };
    try testing.addRemote(allocator, &fake);
    var on: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = on.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(on.saw("info: Live audio: on (live game D:\\Live\\ZenlessZoneZero Game)"));
    try std.testing.expect(!on.saw("left in the game folder"));

    // Off, with live audio left in the game (a session file).
    state.live_audio.?.on = false;
    try state_mod.save(io, tmp.dir, state);
    try tmp.dir.createDirPath(io, "game/live-audio");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/live-audio/session-persistent.txt", .data = "" });
    var off: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = off.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(off.saw("info: Live audio: off"));
    try std.testing.expect(off.saw("warning: Live audio was left in the game folder; the next command puts the beta's audio back."));

    // Never set up: no line.
    state.live_audio = null;
    try state_mod.save(io, tmp.dir, state);
    var never: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = never.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(!never.saw("Live audio"));
}

test "status doesn't call live audio left while Play or `run` that put it in is open" {
    // Seen on the test install 2026-12-10: Play held run.lock with live audio in on purpose,
    // and status said it was left in the game folder.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    try state_mod.save(io, tmp.dir, .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = state_mod.sample_entry },
        .live_audio = .{ .on = true, .live_folder = "D:\\Live\\ZenlessZoneZero Game", .game_folder = game_path },
    });
    // Live audio is in the game (a session file), and a `run` holds run.lock.
    try tmp.dir.createDirPath(io, "game/live-audio");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/live-audio/session-persistent.txt", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\", .helper = 901 }" });
    var fake: net_mod.Fake = .{ .allocator = allocator };
    try testing.addRemote(allocator, &fake);
    var system: testing.FakeSystem = .{ .others = &.{ .{ .pid = 900, .name = "ZZZPSTools.exe" }, .{ .pid = 901, .name = "ZZZPSTools.exe" } } };

    // The run is open: neither the window's facts nor the command line call it left.
    var open: Recorder = .init(allocator, &.{});
    const ctx: Context = .{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = system.system(), .events = open.events(), .now = 0, .version = "0.1.0" };
    try std.testing.expect(!(try gather(ctx)).install.?.live_audio.?.left_in_game);
    try run(ctx);
    try std.testing.expect(open.saw("info: Live audio: on (live game D:\\Live\\ZenlessZoneZero Game)"));
    try std.testing.expect(!open.saw("left in the game folder"));

    // The run's window has ended, though its servers still run: nothing will put the beta's audio back.
    system.others = &.{.{ .pid = 901, .name = "ZZZPSTools.exe" }};
    var ended: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = system.system(), .events = ended.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(ended.saw("warning: Live audio was left in the game folder; the next command puts the beta's audio back."));
}

test "status keeps what another window saved while it checked for updates" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const known: state_mod.Game = .{ .folder = "D:\\game", .exe_name = "ZenlessZoneZeroBeta.exe" };
    try state_mod.save(io, tmp.dir, .{ .game = known, .active = .{ .folder = "b", .selection = state_mod.sample_entry } });
    var current = try state_mod.load(allocator, io, tmp.dir);
    // Meanwhile an update in another window switches to build c.
    try state_mod.save(io, tmp.dir, .{ .game = known, .active = .{ .folder = "c", .selection = state_mod.sample_entry }, .previous = .{ .folder = "b", .selection = state_mod.sample_entry } });

    var fake: net_mod.Fake = .{ .allocator = allocator };
    try testing.addRemote(allocator, &fake);
    var recorder: Recorder = .init(allocator, &.{});
    const refreshed = try refreshCatalog(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = recorder.events(), .now = 1790622917, .version = "0.1.0", .offered = &testing.two_servers }, tmp.dir, &current, .battlestats);
    try std.testing.expect(refreshed.fresh);
    const saved = try state_mod.load(allocator, io, tmp.dir);
    try std.testing.expectEqualStrings("c", saved.active.?.folder);
    try std.testing.expectEqualStrings("b", saved.previous.?.folder);
    try std.testing.expectEqual(refreshed.listing.entries.len, saved.catalog.len);
    try std.testing.expectEqual(@as(usize, 3), saved.heads.len);
    try std.testing.expectEqual(@as(i64, 1790622917), saved.catalog_time);
    try std.testing.expectEqual(@as(i64, 1790622917), refreshed.catalog_time);
}

/// A gate for tests: answers `enter` with `open` and counts the leaves.
const TestGate = struct {
    open: bool,
    entered: u32 = 0,
    left: u32 = 0,

    fn enter(context: *anyopaque) bool {
        const self: *TestGate = @ptrCast(@alignCast(context));
        self.entered += 1;
        return self.open;
    }

    fn leave(context: *anyopaque) void {
        const self: *TestGate = @ptrCast(@alignCast(context));
        self.left += 1;
    }

    fn gate(self: *TestGate) Gate {
        return .{ .context = self, .enter = &enter, .leave = &leave };
    }
};

test "a closed gate leaves state.zon as it was, and the fresh list is still used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.4", "CNBetaWin3.3.4", &.{}, null);
    defer world.tmp.cleanup();
    var saved = try state_mod.load(allocator, io, world.tmp.dir);
    saved.catalog_time = 1790000000;
    try state_mod.save(io, world.tmp.dir, saved);

    var closed: TestGate = .{ .open = false };
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.context(allocator, &recorder);
    ctx.now = 1790622917;
    ctx.gate = closed.gate();
    const facts = try gather(ctx);
    try std.testing.expect(facts.install.?.newer_commits != null);
    try std.testing.expect(facts.install.?.catalog_problem == null);
    try std.testing.expectEqual(@as(i64, 1790622917), facts.install.?.catalog_time);
    try std.testing.expectEqual(@as(i64, 1790000000), (try state_mod.load(allocator, io, world.tmp.dir)).catalog_time);
    try std.testing.expectEqual(@as(u32, 0), closed.left);

    var open: TestGate = .{ .open = true };
    ctx.gate = open.gate();
    _ = try gather(ctx);
    try std.testing.expectEqual(@as(i64, 1790622917), (try state_mod.load(allocator, io, world.tmp.dir)).catalog_time);
    try std.testing.expectEqual(@as(u32, 1), open.entered);
    try std.testing.expectEqual(@as(u32, 1), open.left);
}

/// A folder with the game at `game_version` and an active build for 3.3.4, a list whose newest is
/// `newest`, and a patch history of `steps` when there are any.
const StepsWorld = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    fake: net_mod.Fake,

    fn init(allocator: std.mem.Allocator, game_version: []const u8, newest: []const u8, history: []const testing.HistoryStep, stepped: ?state_mod.SteppedUpdate) !*StepsWorld {
        const io = std.testing.io;
        const self = try allocator.create(StepsWorld);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .fake = .{ .allocator = allocator } };
        self.root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        const game_path = try std.fs.path.join(allocator, &.{ self.root, "game" });
        try testing.writeGame(allocator, io, game_path, game_version);
        try state_mod.save(io, self.tmp.dir, .{
            .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
            .active = .{ .folder = "b", .selection = state_mod.sample_entry },
            .stepped = stepped,
        });
        try testing.addRemote(allocator, &self.fake);
        try testing.addNewerBattlestats(allocator, &self.fake, "8888888888888888888888888888888888888888", "9999999999999999999999999999999999999999", newest);
        if (history.len != 0) try testing.addPatchHistory(allocator, &self.fake, "master", history);
        return self;
    }

    fn context(self: *StepsWorld, allocator: std.mem.Allocator, recorder: *Recorder) Context {
        return .{ .allocator = allocator, .io = std.testing.io, .layout = .{ .root = self.root }, .net = self.fake.net(), .system = no_windows.system(), .events = recorder.events(), .now = 0, .version = "0.1.0" };
    }
};

const history_to_336 = [_]testing.HistoryStep{
    .{ .id = "9999999999999999999999999999999999999999", .version = "CNBetaWin3.3.6" },
    .{ .id = "d335000000000000000000000000000000000000", .version = "CNBetaWin3.3.5" },
    .{ .id = "5834079284e01d020830d86e6877a714cb608ac7", .version = "CNBetaWin3.3.4" },
};

test "status names the likely steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.4", "CNBetaWin3.3.6", &history_to_336, null);
    defer world.tmp.cleanup();
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(allocator, &recorder));
    try std.testing.expect(recorder.saw("success: A newer client version is available: CNBetaWin3.3.6. Likely steps: CNBetaWin3.3.4 -> CNBetaWin3.3.5 -> CNBetaWin3.3.6, with a .ziff file for each.\n"));
}

test "one likely step keeps status's sentence" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{
        .{ .id = "9999999999999999999999999999999999999999", .version = "CNBetaWin3.3.5" },
        .{ .id = "5834079284e01d020830d86e6877a714cb608ac7", .version = "CNBetaWin3.3.4" },
    }, null);
    defer world.tmp.cleanup();
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(allocator, &recorder));
    try std.testing.expect(recorder.saw("success: A newer client version is available: CNBetaWin3.3.5. Switching needs a .ziff update from CNBetaWin3.3.4.\n"));
}

test "the saved list means no look at the history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.4", "CNBetaWin3.3.6", &history_to_336, null);
    defer world.tmp.cleanup();
    var saved = try state_mod.load(allocator, io, world.tmp.dir);
    var newer = state_mod.sample_entry;
    newer.client_version = "CNBetaWin3.3.6";
    saved.catalog = &.{newer};
    saved.catalog_time = 1790000000;
    try state_mod.save(io, world.tmp.dir, saved);
    try world.fake.failWith(try hosts.branchesUrl(allocator, hosts.analytics_patch), .{ .status = 403 }, 100);
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(allocator, &recorder));
    try std.testing.expect(recorder.saw("saved list of versions is used"));
    try std.testing.expect(recorder.saw("Updating needs .ziff files from CNBetaWin3.3.4, one step at a time; `ZZZPSTools update` names them."));
    try std.testing.expect(!recorder.noted("no likely steps"));
    try std.testing.expect(!recorder.saw("Likely steps"));
}

test "a Battle-stats install checks for updates without Upstream's site" {
    // Seen on 10 Dec: a player whose router blocks git.xeondev.com, on Battle-stats (its server
    // and patch are on gitea.com), was told updates couldn't be checked, and never saw new ones.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const world = try StepsWorld.init(a, "CNBetaWin3.3.4", "CNBetaWin3.3.6", &history_to_336, null);
    defer world.tmp.cleanup();
    var saved = try state_mod.load(a, io, world.tmp.dir);
    var upstream = state_mod.sample_entry;
    upstream.source = .remielle;
    upstream.client_version = "CNBetaWin3.3.5";
    saved.catalog = &.{upstream};
    saved.catalog_time = 1790000000;
    try state_mod.save(io, world.tmp.dir, saved);
    try world.fake.failWith(try hosts.branchesUrl(a, hosts.remielle), .{ .status = 403 }, 100);
    try world.fake.failWith(try hosts.branchesUrl(a, hosts.thaumiel), .{ .status = 403 }, 100);

    var recorder: Recorder = .init(a, &.{});
    var ctx = world.context(a, &recorder);
    ctx.now = 1790622917;
    const facts = try gather(ctx);
    const install = facts.install.?;
    try std.testing.expect(install.catalog_problem == null);
    try std.testing.expectEqual(@as(i64, 1790622917), install.catalog_time);
    // Battle-stats' part is fresh. Upstream isn't offered (until the zinni branch), so its site
    // is never asked and its saved part is dropped.
    try std.testing.expect(hasVersion(install.listing.entries, .battlestats, "CNBetaWin3.3.6"));
    try std.testing.expect(!hasVersion(install.listing.entries, .remielle, "CNBetaWin3.3.5"));
    try std.testing.expectEqual(@as(usize, 100), world.fake.scripted.items[0].times);
    const kept = try state_mod.load(a, io, world.tmp.dir);
    try std.testing.expectEqual(@as(i64, 1790622917), kept.catalog_time);
    try std.testing.expect(hasVersion(kept.catalog, .battlestats, "CNBetaWin3.3.6"));
    try std.testing.expect(!hasVersion(kept.catalog, .remielle, "CNBetaWin3.3.5"));

    try print(a, recorder.events(), facts);
    try std.testing.expect(!recorder.saw("Can't check for updates"));
    try std.testing.expect(recorder.saw("success: A newer client version is available: CNBetaWin3.3.6."));
}

test "an Upstream install still says its own site can't be reached, and keeps Battle-stats' fresh part" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const scene = try Scene.open(a);
    defer scene.tmp.cleanup();
    const game_path = try std.fs.path.join(a, &.{ scene.root, "game" });
    try testing.writeGame(a, io, game_path, "CNBetaWin3.3.4");
    var upstream = state_mod.sample_entry;
    upstream.source = .remielle;
    try state_mod.save(io, scene.tmp.dir, .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = upstream },
        .catalog = &.{upstream},
        .catalog_time = 1790000000,
    });
    try testing.addRemote(a, &scene.fake);
    try scene.fake.failWith(try hosts.branchesUrl(a, hosts.remielle), .{ .status = 403 }, 100);

    var ctx = scene.context(a);
    ctx.now = 1790622917;
    const facts = try gather(ctx);
    const install = facts.install.?;
    try std.testing.expectEqual(@as(u16, 403), install.catalog_problem.?.failure.?.status);
    // Upstream's part, the one that matters here, is from the saved list, and so is the time.
    try std.testing.expectEqual(@as(i64, 1790000000), install.catalog_time);
    const kept = try state_mod.load(a, io, scene.tmp.dir);
    try std.testing.expectEqual(@as(i64, 1790000000), kept.catalog_time);
    try std.testing.expect(hasVersion(kept.catalog, .battlestats, "CNBetaWin3.3.4"));
    try std.testing.expect(hasVersion(kept.catalog, .remielle, "CNBetaWin3.3.4"));

    try print(a, scene.recorder.events(), facts);
    try std.testing.expect(scene.recorder.saw("warning: Can't check for updates right now, so the saved list of versions is used."));
    try std.testing.expect(scene.recorder.saw("warning: git.xeondev.com refused the download."));
}

fn hasVersion(entries: []const catalog.Entry, source: catalog.Source, client_version: []const u8) bool {
    for (entries) |entry| if (entry.source == source and std.mem.eql(u8, entry.client_version, client_version)) return true;
    return false;
}

test "an up-to-date game reads no history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.4", "CNBetaWin3.3.4", &.{}, null);
    defer world.tmp.cleanup();
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(allocator, &recorder));
    try std.testing.expect(!recorder.saw("A newer client version"));
    // No history was set up, so a look at it would have said it found none.
    try std.testing.expect(!recorder.noted("no likely steps"));
}

test "status says an update stopped between steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var target = state_mod.sample_entry;
    target.client_version = "CNBetaWin3.3.6";
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &history_to_336, .{ .selection = target, .from = "CNBetaWin3.3.4", .to = "CNBetaWin3.3.5" });
    defer world.tmp.cleanup();
    var recorder: Recorder = .init(allocator, &.{});
    try run(world.context(allocator, &recorder));
    try std.testing.expect(recorder.saw("warning: The game is CNBetaWin3.3.5, but the installed server is for CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("warning: An update to CNBetaWin3.3.6 stopped at CNBetaWin3.3.5. Run `ZZZPSTools update` to carry on."));
    try std.testing.expect(!recorder.saw("A newer client version"));
}

test "status says when the installed commit was picked on purpose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    var older = state_mod.sample_entry;
    older.server.commit = testing.history.v334;
    const build: state_mod.Build = .{ .folder = "b", .selection = older, .picked = true };
    try state_mod.save(io, tmp.dir, .{ .active = build });
    var fake: net_mod.Fake = .{ .allocator = allocator };
    try testing.addRemote(allocator, &fake);

    // The branch's head has a patch: the line names it, and the "Update available" lines give way to one.
    var recorder: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = recorder.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(recorder.saw("Server: Battle-stats (adds combat logs), branch 0.1.x, commit a33400000000, picked on purpose (the newest is 111111111111)"));
    try std.testing.expect(recorder.saw("`ZZZPSTools update` offers the newest when you want it."));
    try std.testing.expect(!recorder.saw("Update available"));
    try std.testing.expect(!recorder.saw("up to date"));

    // The head moved on to a game version the patch doesn't support yet.
    const newest = "e335000000000000000000000000000000000000";
    try fake.put(try hosts.branchesUrl(allocator, hosts.battlestats), "[{\"name\":\"0.1.x\",\"commit\":{\"id\":\"" ++ newest ++ "\"}}]");
    try fake.put(try hosts.fileUrl(allocator, hosts.battlestats, newest, "dpsv/config.zon"), ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"CNBetaWin3.3.5\" = .{ .servers = .{\"remielle\"} } } }");
    try fake.put(try hosts.fileUrl(allocator, hosts.battlestats, newest, "build.zig.zon"), testing.build_zon);
    var moved: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = moved.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(moved.saw("(the newest is e33500000000, which has no patch yet)"));

    // The patch caught up: the newer game version is still named, though the commit lines aren't.
    try tmp.dir.createDirPath(io, "scratch");
    try testing.addNewerBattlestats(allocator, &fake,newest, "f335000000000000000000000000000000000000", "CNBetaWin3.3.5");
    var patched: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = patched.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(patched.saw("(the newest is e33500000000)"));
    try std.testing.expect(patched.saw("success: A newer client version is available: CNBetaWin3.3.5. Updating needs .ziff files from CNBetaWin3.3.4, one step at a time; `ZZZPSTools update` names them.\n"));
    try std.testing.expect(!patched.saw("Update available"));
    try std.testing.expect(!patched.saw("up to date"));

    // Installed anyway for an older game version than the game: update refuses until they match,
    // so it isn't offered.
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    var for_older = older;
    for_older.client_version = "CNBetaWin3.3.3";
    for_older.server.commit = testing.history.v333;
    try state_mod.save(io, tmp.dir, .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "c", .selection = for_older, .picked = true },
    });
    var anyway: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = anyway.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(anyway.saw("commit a33300000000, picked on purpose"));
    try std.testing.expect(anyway.saw("warning: The game is CNBetaWin3.3.4, but the installed server is for CNBetaWin3.3.3.\n"));
    try std.testing.expect(!anyway.saw("offers the newest when you want it"));

    // Offline, with no head saved: nothing is said about the newest.
    try state_mod.save(io, tmp.dir, .{ .active = build });
    var offline_fake: net_mod.Fake = .{ .allocator = allocator };
    var offline: Recorder = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = offline_fake.net(), .system = no_windows.system(), .events = offline.events(), .now = 0, .version = "0.1.0" });
    try std.testing.expect(offline.saw("commit a33400000000, picked on purpose\n"));
    try std.testing.expect(!offline.saw("the newest is"));
}

test "a release tag is read without its v" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("1.2.3", releaseVersion(arena.allocator(), "{\"tag_name\":\"v1.2.3\"}").?);
    try std.testing.expect(releaseVersion(arena.allocator(), "{\"message\":\"Not Found\"}") == null);
}


/// Pretend Windows for the tests that don't ask anything of it.
var no_windows: testing.FakeSystem = .{};

/// What the logger's lines in `status` are worked out from.
const LoggerScene = struct {
    /// `thaumiel.dll` in the game folder, if any.
    dll: ?[]const u8 = null,
    /// What `state.zon` records as `thaumiel.dll`. Null: the same as `dll`.
    recorded: ?[]const u8 = null,
    kept: bool = false,
    /// ZZZPSTools' copy of the logger, if any.
    copy: ?[]const u8 = null,
    no_node: bool = false,
    /// A folder whose game version can't be told.
    unknown_game: bool = false,
    /// The installed server is Upstream remielle.
    upstream: bool = false,
    /// The installed server is Kaysanrooms.
    kaysanrooms: bool = false,
    /// ZZZPSTools has a downloaded Node.js of its own.
    kept_node: bool = false,
};

fn statusOf(allocator: std.mem.Allocator, scene: LoggerScene) !*Recorder {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });
    if (scene.unknown_game) try tmp.dir.createDirPath(io, "game") else try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    try tmp.dir.writeFile(io, .{ .sub_path = "game/remielle.exe", .data = "launcher" });
    if (scene.dll) |bytes| try tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = bytes });
    if (scene.copy) |bytes| {
        try tmp.dir.createDirPath(io, "logger");
        try tmp.dir.writeFile(io, .{ .sub_path = "logger/thaumiel.dll", .data = bytes });
    }
    if (scene.kept_node) {
        try tmp.dir.createDirPath(io, "toolchain/node/v26.15.1");
        try tmp.dir.writeFile(io, .{ .sub_path = "toolchain/node/v26.15.1/node.exe", .data = "pretend node" });
        try tmp.dir.writeFile(io, .{ .sub_path = "toolchain/node/v26.15.1/LICENSE", .data = "pretend licence" });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "recorded", .data = scene.recorded orelse scene.dll orelse "patch" });
    var selection = state_mod.sample_entry;
    if (scene.upstream) selection.source = .remielle;
    if (scene.kaysanrooms) selection.source = .kaysanrooms;
    const launcher = try net_mod.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, "remielle.exe" }));
    const recorded = try net_mod.sha256File(io, try std.fs.path.join(allocator, &.{ root, "recorded" }));
    try state_mod.save(io, tmp.dir, .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = selection },
        .patch_files = &.{ .{ .name = "remielle.exe", .sha256 = &launcher }, .{ .name = "thaumiel.dll", .sha256 = &recorded } },
        .combat_logger = scene.kept,
    });
    var fake: net_mod.Fake = .{ .allocator = allocator };
    try testing.addRemote(allocator, &fake);
    var windows: testing.FakeSystem = .{ .no_node = scene.no_node };
    const recorder = try allocator.create(Recorder);
    recorder.* = .init(allocator, &.{});
    try run(.{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = windows.system(), .events = recorder.events(), .now = 0, .version = "0.1.0" });
    return recorder;
}

test "status on Kaysanrooms names its logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const recorder = try statusOf(a, .{ .kaysanrooms = true });
    try std.testing.expect(recorder.saw("info: Combat logger: part of Kaysanrooms\n"));
    // Even with a logger dropped in the game folder: Kaysanrooms never uses it.
    const dropped = try statusOf(a, .{ .kaysanrooms = true, .dll = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a"), .recorded = "patch" });
    try std.testing.expect(dropped.saw("info: Combat logger: part of Kaysanrooms\n"));
    try std.testing.expect(!dropped.saw("asks whether to keep it"));
}

test "status on Kaysanrooms says when Node.js is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const missing = try statusOf(a, .{ .kaysanrooms = true, .no_node = true });
    try std.testing.expect(missing.saw("warning: Combat logger: part of Kaysanrooms, but Node.js isn't on this PC, so it can't make its files.\n"));
    try std.testing.expect(!missing.saw("info: Combat logger: part of Kaysanrooms"));
    const there = try statusOf(a, .{ .kaysanrooms = true });
    try std.testing.expect(there.saw("info: Combat logger: part of Kaysanrooms\n"));
    try std.testing.expect(!there.saw("Node.js"));
}

test "status counts a kept Node.js, which the next start puts back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fitting = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a");
    const kept = try statusOf(a, .{ .dll = fitting, .kept = true, .copy = fitting, .no_node = true, .kept_node = true });
    try std.testing.expect(kept.saw("info: Combat logger: on (made for CNBetaWin3.3.4)\n"));
    try std.testing.expect(!kept.saw("Node.js"));
    const kaysan = try statusOf(a, .{ .kaysanrooms = true, .no_node = true, .kept_node = true });
    try std.testing.expect(kaysan.saw("info: Combat logger: part of Kaysanrooms\n"));
    try std.testing.expect(!kaysan.saw("Node.js"));
}

test "status says nothing about a logger nobody has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const recorder = try statusOf(arena.allocator(), .{ .dll = "patch" });
    try std.testing.expect(!recorder.saw("ombat logger"));
    try std.testing.expect(!recorder.saw("thaumiel.dll in the game folder"));
}

test "status shows a kept logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fitting = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a");
    const on = try statusOf(a, .{ .dll = fitting, .kept = true, .copy = fitting });
    try std.testing.expect(on.saw("info: Combat logger: on (made for CNBetaWin3.3.4)"));
    try std.testing.expect(!on.saw("warning: Combat logger"));

    const misfit = try logger.fakeLogger(a, "CNBetaWin3.3.3", "a");
    const other = try statusOf(a, .{ .dll = misfit, .kept = true, .copy = misfit });
    try std.testing.expect(other.saw("warning: Combat logger: on, but it was made for CNBetaWin3.3.3 and the game is CNBetaWin3.3.4."));

    const no_node = try statusOf(a, .{ .dll = fitting, .kept = true, .copy = fitting, .no_node = true });
    try std.testing.expect(no_node.saw("warning: Combat logger: on, but Node.js isn't on this PC, so it can't make its files."));

    const unnamed = try logger.fakeDll(a, &.{ "capture_battle_awake", "capture_battle_destroy" });
    try std.testing.expect((try statusOf(a, .{ .dll = unnamed, .kept = true, .copy = unnamed })).saw("info: Combat logger: on\n"));
}

test "status shows a logger that's off, and a damaged copy counts as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const off = try statusOf(a, .{ .dll = "patch", .copy = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a") });
    try std.testing.expect(off.saw("info: Combat logger: off. `ZZZPSTools run --logger` turns it on."));
    try std.testing.expect(!(try statusOf(a, .{ .dll = "patch", .copy = "junk" })).saw("ombat logger"));
}

test "status doesn't call a logger not the installed version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dll = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a");
    const unasked = try statusOf(a, .{ .dll = dll, .recorded = "patch" });
    try std.testing.expect(unasked.saw("info: Combat logger: thaumiel.dll in the game folder is one. `ZZZPSTools run` asks whether to keep it."));
    try std.testing.expect(!unasked.saw("not the installed version"));

    const gone = try statusOf(a, .{ .recorded = dll, .kept = true, .copy = dll });
    try std.testing.expect(gone.saw("warning: Combat logger: missing from the game folder. `ZZZPSTools run` asks whether to put it back."));
    try std.testing.expect(!gone.saw("thaumiel.dll in the game folder is missing"));

    const no_copy = try statusOf(a, .{ .recorded = dll, .kept = true });
    try std.testing.expect(no_copy.saw("warning: Combat logger: missing from the game folder. `ZZZPSTools run` puts the normal thaumiel.dll back."));

    // Anything else keeps today's warning.
    const other = try statusOf(a, .{ .dll = "something else", .recorded = "patch" });
    try std.testing.expect(other.saw("thaumiel.dll in the game folder is not the installed version."));
    try std.testing.expect(!other.saw("ombat logger"));
}

test "on Upstream, status says a logger in the game folder goes at the next run, and nothing else about it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dll = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a");
    const goes = "info: Combat logger: thaumiel.dll in the game folder is one, and Upstream remielle doesn't use it. `ZZZPSTools run` puts the normal thaumiel.dll back.";

    // Kept from before 2026-11-11, or dropped in.
    const kept = try statusOf(a, .{ .dll = dll, .kept = true, .copy = dll, .upstream = true });
    try std.testing.expect(kept.saw(goes));
    try std.testing.expect(!kept.saw("Combat logger: on"));
    const dropped = try statusOf(a, .{ .dll = dll, .recorded = "patch", .upstream = true });
    try std.testing.expect(dropped.saw(goes));
    try std.testing.expect(!dropped.saw("asks whether to keep it"));
    try std.testing.expect(!dropped.saw("not the installed version"));

    // Only a copy: nothing about the logger.
    try std.testing.expect(!(try statusOf(a, .{ .dll = "patch", .copy = dll, .upstream = true })).saw("ombat logger"));

    // A kept logger that's gone: today's line about the patch file, not the logger's.
    const gone = try statusOf(a, .{ .recorded = dll, .kept = true, .copy = dll, .upstream = true });
    try std.testing.expect(!gone.saw("ombat logger"));
    try std.testing.expect(gone.saw("thaumiel.dll in the game folder is missing."));
}

test "status with a game version it can't read gives no false alarm" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dll = try logger.fakeLogger(a, "CNBetaWin3.3.3", "a");
    const recorder = try statusOf(a, .{ .dll = dll, .kept = true, .copy = dll, .unknown_game = true });
    try std.testing.expect(recorder.saw("Can't tell which client version is in the game folder."));
    try std.testing.expect(recorder.saw("info: Combat logger: on (made for CNBetaWin3.3.3)"));
    try std.testing.expect(!recorder.saw("and the game is"));
}

/// A ZZZPSTools folder, a fake net and a recorder, for the scenes that pin what `status` says.
const Scene = struct {
    tmp: std.testing.TmpDir,
    root: []const u8,
    fake: net_mod.Fake,
    recorder: Recorder,

    fn open(allocator: std.mem.Allocator) !*Scene {
        const self = try allocator.create(Scene);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .root = undefined, .fake = .{ .allocator = allocator }, .recorder = .init(allocator, &.{}) };
        self.root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        return self;
    }

    fn context(self: *Scene, allocator: std.mem.Allocator) Context {
        return .{ .allocator = allocator, .io = std.testing.io, .layout = .{ .root = self.root }, .net = self.fake.net(), .system = no_windows.system(), .events = self.recorder.events(), .now = 0, .version = "0.1.0" };
    }
};

/// The scene of "status shows versions, updates, the game and the players", without the save
/// file (its line holds a file date).
fn richScene(allocator: std.mem.Allocator) !*Scene {
    const io = std.testing.io;
    const scene = try Scene.open(allocator);
    const game_path = try std.fs.path.join(allocator, &.{ scene.root, "game" });
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    try scene.tmp.dir.createDirPath(io, "data");
    var data = try scene.tmp.dir.openDir(io, "data", .{});
    try players.writeSample(io, data, &.{ 1, 2 }, &.{"tester"});
    data.close(io);
    var installed = state_mod.sample_entry;
    installed.server.commit = "0000000000000000000000000000000000000000";
    installed.server.branch = "0.1.x";
    try state_mod.save(io, scene.tmp.dir, .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = installed },
    });
    try testing.addRemote(allocator, &scene.fake);
    try scene.fake.put(releases_url, "{\"tag_name\":\"v0.2.0\",\"name\":\"ZZZPSTools 0.2.0\"}");
    return scene;
}

/// Not set up, and the release check fails with a 500.
fn releaseFailsScene(allocator: std.mem.Allocator) !*Scene {
    const scene = try Scene.open(allocator);
    try scene.fake.failWith(releases_url, .{ .status = 500 }, 100);
    return scene;
}

/// The scene of "the saved list means no look at the history".
fn savedListWorld(allocator: std.mem.Allocator) !*StepsWorld {
    const io = std.testing.io;
    const world = try StepsWorld.init(allocator, "CNBetaWin3.3.4", "CNBetaWin3.3.6", &history_to_336, null);
    var saved = try state_mod.load(allocator, io, world.tmp.dir);
    var newer = state_mod.sample_entry;
    newer.client_version = "CNBetaWin3.3.6";
    saved.catalog = &.{newer};
    saved.catalog_time = 1790000000;
    try state_mod.save(io, world.tmp.dir, saved);
    try world.fake.failWith(try hosts.branchesUrl(allocator, hosts.analytics_patch), .{ .status = 403 }, 100);
    return world;
}

/// The scene of "status says an update stopped between steps".
fn stoppedWorld(allocator: std.mem.Allocator) !*StepsWorld {
    var target = state_mod.sample_entry;
    target.client_version = "CNBetaWin3.3.6";
    return StepsWorld.init(allocator, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &history_to_336, .{ .selection = target, .from = "CNBetaWin3.3.4", .to = "CNBetaWin3.3.5" });
}

/// The first scene of "status says when the installed commit was picked on purpose": an older
/// commit picked, the branch's head having a patch (`moved` false) or not yet (`moved` true).
fn pickedScene(allocator: std.mem.Allocator, moved: bool) !*Scene {
    const io = std.testing.io;
    const scene = try Scene.open(allocator);
    var older = state_mod.sample_entry;
    older.server.commit = testing.history.v334;
    try state_mod.save(io, scene.tmp.dir, .{ .active = .{ .folder = "b", .selection = older, .picked = true } });
    try testing.addRemote(allocator, &scene.fake);
    if (moved) {
        const newest = "e335000000000000000000000000000000000000";
        try scene.fake.put(try hosts.branchesUrl(allocator, hosts.battlestats), "[{\"name\":\"0.1.x\",\"commit\":{\"id\":\"" ++ newest ++ "\"}}]");
        try scene.fake.put(try hosts.fileUrl(allocator, hosts.battlestats, newest, "dpsv/config.zon"), ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"CNBetaWin3.3.5\" = .{ .servers = .{\"remielle\"} } } }");
        try scene.fake.put(try hosts.fileUrl(allocator, hosts.battlestats, newest, "build.zig.zon"), testing.build_zon);
    }
    return scene;
}

/// `text` with each random temporary folder (`.zig-cache\tmp\<name>`) written as `<root>`.
fn scrubbed(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    const marker = ".zig-cache" ++ std.fs.path.sep_str ++ "tmp" ++ std.fs.path.sep_str;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, text, at, marker)) |start| {
        try out.appendSlice(allocator, text[at..start]);
        try out.appendSlice(allocator, "<root>");
        var end = start + marker.len;
        while (end < text.len and (std.ascii.isAlphanumeric(text[end]) or text[end] == '_' or text[end] == '-')) end += 1;
        at = end;
    }
    try out.appendSlice(allocator, text[at..]);
    return out.items;
}

/// The whole log is `expected`, one line per line of it, the temporary folder written `<root>`.
fn expectLog(allocator: std.mem.Allocator, recorder: *Recorder, expected: []const u8) !void {
    const wanted = try std.fmt.allocPrint(allocator, "{s}\n", .{expected});
    try std.testing.expectEqualStrings(wanted, try scrubbed(allocator, recorder.log.written()));
}

/// The line `run` says before it fetches anything.
const checking_line = "info: Checking for updates...\n";

/// `expectLog` for what `run` says: the checking line, then what `print` says.
fn expectRunLog(allocator: std.mem.Allocator, recorder: *Recorder, expected: []const u8) !void {
    try expectLog(allocator, recorder, try std.fmt.allocPrint(allocator, "{s}{s}", .{ checking_line, expected }));
}

/// The lines every logger scene starts with (a kept or loose logger in the game folder, 3.3.4).
const logger_head =
    \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit 99b9293b9595
    \\info: Patch: analytics-patch, branch master, commit 5834079284e0
    \\info: Client version: CNBetaWin3.3.4 - CN Beta
    \\success: Update available: newer server or patch commits for CNBetaWin3.3.4 (server 111111111111, patch 444444444444).
    \\info: Game folder: <root>\game
    \\info: Game client: CNBetaWin3.3.4
    \\
;

/// What `richScene` says.
const rich_log =
    \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit 000000000000
    \\info: Patch: analytics-patch, branch master, commit 5834079284e0
    \\info: Client version: CNBetaWin3.3.4 - CN Beta
    \\success: Update available: newer server or patch commits for CNBetaWin3.3.4 (server 111111111111, patch 444444444444).
    \\info: Game folder: <root>\game
    \\info: Game client: CNBetaWin3.3.4
    \\warning: remielle.exe in the game folder is missing. Run `ZZZPSTools setup` again to reinstall the patch.
    \\info: Players:
    \\info:   UID 666  tester  no save yet
    \\info:   UID 667  (name unknown)  no save yet
    \\success: ZZZPSTools 0.2.0 is available (this is 0.1.0):
++ " " ++ releases_page;

test "status says it's checking, then exactly what it said before gathering and printing were split" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Not set up.
    {
        const scene = try Scene.open(a);
        defer scene.tmp.cleanup();
        try run(scene.context(a));
        try expectRunLog(a, &scene.recorder,
            \\info: ZZZPSTools isn't set up yet. Run `ZZZPSTools setup`.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
    }
    {
        const scene = try richScene(a);
        defer scene.tmp.cleanup();
        try run(scene.context(a));
        try expectRunLog(a, &scene.recorder, rich_log);
    }
    {
        const world = try savedListWorld(a);
        defer world.tmp.cleanup();
        var recorder: Recorder = .init(a, &.{});
        try run(world.context(a, &recorder));
        try expectRunLog(a, &recorder,
            \\warning: Can't check for updates right now, so the saved list of versions is used. It may be out of date.
            \\warning: gitea.com refused the download. Try again later. If it keeps happening, the site may be blocking downloads.
            \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit 99b9293b9595
            \\info: Patch: analytics-patch, branch master, commit 5834079284e0
            \\info: Client version: CNBetaWin3.3.4 - CN Beta
            \\info: The server and patch are up to date.
            \\success: A newer client version is available: CNBetaWin3.3.6. Updating needs .ziff files from CNBetaWin3.3.4, one step at a time; `ZZZPSTools update` names them.
            \\info: Game folder: <root>\game
            \\info: Game client: CNBetaWin3.3.4
            \\warning: remielle.exe in the game folder is missing. Run `ZZZPSTools setup` again to reinstall the patch.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
    }
    {
        const world = try stoppedWorld(a);
        defer world.tmp.cleanup();
        var recorder: Recorder = .init(a, &.{});
        try run(world.context(a, &recorder));
        try expectRunLog(a, &recorder,
            \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit 99b9293b9595
            \\info: Patch: analytics-patch, branch master, commit 5834079284e0
            \\info: Client version: CNBetaWin3.3.4 - CN Beta
            \\info: The server and patch are up to date.
            \\info: Game folder: <root>\game
            \\warning: The game is CNBetaWin3.3.5, but the installed server is for CNBetaWin3.3.4.
            \\warning: An update to CNBetaWin3.3.6 stopped at CNBetaWin3.3.5. Run `ZZZPSTools update` to carry on.
            \\warning: remielle.exe in the game folder is missing. Run `ZZZPSTools setup` again to reinstall the patch.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
    }
    {
        const scene = try pickedScene(a, false);
        defer scene.tmp.cleanup();
        try run(scene.context(a));
        try expectRunLog(a, &scene.recorder,
            \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit a33400000000, picked on purpose (the newest is 111111111111)
            \\info: Patch: analytics-patch, branch master, commit 5834079284e0
            \\info: Client version: CNBetaWin3.3.4 - CN Beta
            \\info: `ZZZPSTools update` offers the newest when you want it.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
    }
    {
        const scene = try pickedScene(a, true);
        defer scene.tmp.cleanup();
        try run(scene.context(a));
        try expectRunLog(a, &scene.recorder,
            \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit a33400000000, picked on purpose (the newest is e33500000000, which has no patch yet)
            \\info: Patch: analytics-patch, branch master, commit 5834079284e0
            \\info: Client version: CNBetaWin3.3.4 - CN Beta
            \\info: `ZZZPSTools update` offers the newest when you want it.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
    }
    {
        const fitting = try logger.fakeLogger(a, "CNBetaWin3.3.4", "a");
        try expectRunLog(a, try statusOf(a, .{ .dll = fitting, .kept = true, .copy = fitting }), logger_head ++
            \\info: Combat logger: on (made for CNBetaWin3.3.4)
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
        const misfit = try logger.fakeLogger(a, "CNBetaWin3.3.3", "a");
        try expectRunLog(a, try statusOf(a, .{ .dll = misfit, .kept = true, .copy = misfit, .no_node = true }), logger_head ++
            \\warning: Combat logger: on, but it was made for CNBetaWin3.3.3 and the game is CNBetaWin3.3.4.
            \\warning: Combat logger: on, but Node.js isn't on this PC, so it can't make its files.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
        try expectRunLog(a, try statusOf(a, .{ .dll = "something else", .recorded = "patch" }), logger_head ++
            \\warning: thaumiel.dll in the game folder is not the installed version. Run `ZZZPSTools setup` again to reinstall the patch.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
        try expectRunLog(a, try statusOf(a, .{ .dll = fitting, .kept = true, .copy = fitting, .upstream = true }),
            \\info: Server: Upstream remielle, branch 0.1.x, commit 99b9293b9595
            \\info: Patch: thaumiel, branch master, commit 5834079284e0
            \\info: Client version: CNBetaWin3.3.4 - CN Beta
            \\success: Update available: newer server or patch commits for CNBetaWin3.3.4 (server 222222222222, patch 444444444444).
            \\info: Game folder: <root>\game
            \\info: Game client: CNBetaWin3.3.4
            \\info: Combat logger: thaumiel.dll in the game folder is one, and Upstream remielle doesn't use it. `ZZZPSTools run` puts the normal thaumiel.dll back.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
        try expectRunLog(a, try statusOf(a, .{ .recorded = fitting, .kept = true, .copy = fitting }), logger_head ++
            \\warning: Combat logger: missing from the game folder. `ZZZPSTools run` asks whether to put it back.
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
        try expectRunLog(a, try statusOf(a, .{ .dll = misfit, .kept = true, .copy = misfit, .unknown_game = true }),
            \\info: Server: Battle-stats (adds combat logs), branch 0.1.x, commit 99b9293b9595
            \\info: Patch: analytics-patch, branch master, commit 5834079284e0
            \\info: Client version: CNBetaWin3.3.4 - CN Beta
            \\success: Update available: newer server or patch commits for CNBetaWin3.3.4 (server 111111111111, patch 444444444444).
            \\info: Game folder: <root>\game
            \\warning: Can't tell which client version is in the game folder.
            \\info: Combat logger: on (made for CNBetaWin3.3.3)
            \\info: Players: nobody has logged in yet.
            \\info: ZZZPSTools 0.1.0. No releases have been published yet.
        );
    }
    {
        const scene = try releaseFailsScene(a);
        defer scene.tmp.cleanup();
        try run(scene.context(a));
        try expectRunLog(a, &scene.recorder,
            \\info: ZZZPSTools isn't set up yet. Run `ZZZPSTools setup`.
            \\warning: ZZZPSTools 0.1.0. Can't check for a newer release right now.
            \\warning: api.github.com is having problems. Try again later.
        );
    }
}

test "gathering says nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try richScene(a);
    defer scene.tmp.cleanup();
    const facts = try gather(scene.context(a));
    try std.testing.expectEqual(@as(usize, 0), scene.recorder.log.written().len);
    try print(a, scene.recorder.events(), facts);
    try expectLog(a, &scene.recorder, rich_log);
}

test "the facts hold what the window needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try richScene(a);
    defer scene.tmp.cleanup();
    const facts = try gather(scene.context(a));
    try std.testing.expectEqualStrings("0.1.0", facts.version);
    const install = facts.install.?;
    try std.testing.expectEqualStrings("0.1.x", install.build.selection.server.branch);
    try std.testing.expect(install.catalog_problem == null);
    // The list was fetched just now (the scene's clock says 0).
    try std.testing.expectEqual(@as(i64, 0), install.catalog_time);
    try std.testing.expect(install.newer_commits != null);
    try std.testing.expect(install.newer_client == null);
    try std.testing.expect(install.newest == null);
    const found = install.game.?;
    try std.testing.expect(std.mem.endsWith(u8, found.folder, "game"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", found.found.version);
    try std.testing.expect(found.stopped == null);
    try std.testing.expectEqualStrings("remielle.exe", found.patch_problem.?.name);
    try std.testing.expect(found.logger != null);
    try std.testing.expect(install.live_audio == null);
    try std.testing.expectEqual(@as(usize, 2), install.players.list.len);
    try std.testing.expectEqualStrings("0.2.0", facts.release.newer.version);
}

test "a failed check is a fact, said in its place" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const world = try savedListWorld(a);
    defer world.tmp.cleanup();
    var recorder: Recorder = .init(a, &.{});
    var ctx = world.context(a, &recorder);
    // Both servers read: one site fails, the other answers.
    ctx.offered = &testing.two_servers;
    const facts = try gather(ctx);
    try std.testing.expectEqual(@as(usize, 0), recorder.log.written().len);
    const problem = facts.install.?.catalog_problem.?;
    try std.testing.expectEqual(@as(u16, 403), problem.failure.?.status);
    // Battle-stats' part is the saved one; Upstream's, whose site answered, is fresh.
    try std.testing.expect(hasVersion(facts.install.?.listing.entries, .battlestats, "CNBetaWin3.3.6"));
    try std.testing.expect(!hasVersion(facts.install.?.listing.entries, .battlestats, "CNBetaWin3.3.4"));
    try std.testing.expect(hasVersion(facts.install.?.listing.entries, .remielle, "OSPRODWin3.2.0"));
    // The saved list brings the time it was fetched, not now.
    try std.testing.expectEqual(@as(i64, 1790000000), facts.install.?.catalog_time);
    try print(a, recorder.events(), facts);
    try std.testing.expect(recorder.saw("warning: Can't check for updates right now, so the saved list of versions is used."));
    try std.testing.expect(recorder.saw("warning: gitea.com refused the download."));

    const scene = try releaseFailsScene(a);
    defer scene.tmp.cleanup();
    const unreachable_facts = try gather(scene.context(a));
    try std.testing.expectEqual(@as(usize, 0), scene.recorder.log.written().len);
    try std.testing.expect(unreachable_facts.install == null);
    try std.testing.expectEqual(@as(u16, 500), unreachable_facts.release.unreachable_now.failure.?.status);
}

test "a blocked gitlab.com is only a note for a Battle-stats install" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const scene = try richScene(a);
    defer scene.tmp.cleanup();
    try scene.fake.failWith("https://gitlab.com/", .{ .status = 403 }, 100);
    var ctx = scene.context(a);
    ctx.offered = &catalog.offered;
    const facts = try gather(ctx);
    const install = facts.install.?;
    try std.testing.expect(install.catalog_problem == null);
    // Battle-stats' part was fetched just now (the scene's clock says 0).
    try std.testing.expectEqual(@as(i64, 0), install.catalog_time);
    try std.testing.expect(hasVersion(install.listing.entries, .battlestats, "CNBetaWin3.3.4"));
    try std.testing.expect(scene.recorder.noted("The list of versions for Kaysanrooms couldn't be downloaded"));
    try print(a, scene.recorder.events(), facts);
    var lines = std.mem.splitScalar(u8, scene.recorder.log.written(), '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "warning:")) try std.testing.expect(std.mem.indexOf(u8, line, "Kaysanrooms") == null);
    }
}

test "status on Kaysanrooms with a copy that can't be updated names gitlab.com and keeps the copy's list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const scene = try Scene.open(a);
    defer scene.tmp.cleanup();
    try state_mod.save(io, scene.tmp.dir, .{ .active = .{ .folder = "k", .selection = testing.kaysanEntry(.kaysanrooms) }, .catalog_time = 1790000000 });
    try testing.addKaysanrooms(a, &scene.fake);
    // The copy is made, then a new command finds gitlab.com refusing.
    scene.fake.copies = try testing.copiesAt(a, scene.root);
    var ctx = scene.context(a);
    ctx.offered = &catalog.offered;
    _ = try gather(ctx);
    // The saved list is emptied, so only the copy can give the list.
    var emptied = try state_mod.load(a, io, scene.tmp.dir);
    emptied.catalog = &.{};
    emptied.heads = &.{};
    try state_mod.save(io, scene.tmp.dir, emptied);
    scene.fake.copies = try testing.copiesAt(a, scene.root);
    try scene.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    ctx = scene.context(a);
    ctx.offered = &catalog.offered;
    const facts = try gather(ctx);
    const install = facts.install.?;
    try std.testing.expect(install.catalog_problem != null);
    try std.testing.expectEqual(error.RateLimited, install.catalog_problem.?.err);
    try std.testing.expect(hasVersion(install.listing.entries, .kaysanrooms, "CNBetaWin3.5.2"));
    try std.testing.expect(hasVersion(install.listing.entries, .kaysanrooms_no_voices, "CNBetaWin3.5.2"));
    // The copy's list is saved.
    const saved = try state_mod.load(a, io, scene.tmp.dir);
    try std.testing.expect(hasVersion(saved.catalog, .kaysanrooms_no_voices, "CNBetaWin3.5.2"));
    try print(a, scene.recorder.events(), facts);
    try std.testing.expect(scene.recorder.saw("warning: gitlab.com is limiting downloads from this connection."));
}

test "a stale Kaysanrooms copy is said as the copy, not the saved list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    const scene = try Scene.open(a);
    defer scene.tmp.cleanup();
    try state_mod.save(io, scene.tmp.dir, .{ .active = .{ .folder = "k", .selection = testing.kaysanEntry(.kaysanrooms) }, .catalog_time = 1790000000 });
    try testing.addKaysanrooms(a, &scene.fake);
    scene.fake.copies = try testing.copiesAt(a, scene.root);
    var ctx = scene.context(a);
    ctx.offered = &catalog.offered;
    _ = try gather(ctx);
    scene.fake.copies = try testing.copiesAt(a, scene.root);
    try scene.fake.failWith("https://gitlab.com/", .{ .status = 429 }, std.math.maxInt(usize));
    ctx = scene.context(a);
    ctx.offered = &catalog.offered;
    const facts = try gather(ctx);
    try std.testing.expectEqualStrings("Kaysanrooms", facts.install.?.catalog_problem.?.copy.?.title);
    try print(a, scene.recorder.events(), facts);
    const said = scene.recorder.log.written();
    try std.testing.expect(std.mem.indexOf(u8, said, "warning: Can't reach gitlab.com to update ZZZPSTools' copy of Kaysanrooms, so its newest commits may be missing.\n") != null);
    try std.testing.expect(scene.recorder.saw("warning: gitlab.com is limiting downloads from this connection."));
    try std.testing.expect(std.mem.indexOf(u8, said, "saved list of versions") == null);
}

test "status doesn't call live audio on where the server never uses it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const game_path = try std.fs.path.join(allocator, &.{ root, "game" });
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    // As a rollback from Battle-stats with live audio on leaves it.
    var state: state_mod.State = .{
        .game = .{ .folder = game_path, .exe_name = "ZenlessZoneZeroBeta.exe" },
        .active = .{ .folder = "b", .selection = state_mod.sample_entry },
        .live_audio = .{ .on = true, .live_folder = "D:\\Live", .game_folder = game_path },
    };
    var recorder: Recorder = .init(allocator, &.{});
    var fake: net_mod.Fake = .{ .allocator = allocator };
    const ctx: Context = .{ .allocator = allocator, .io = io, .layout = .{ .root = root }, .net = fake.net(), .system = no_windows.system(), .events = recorder.events(), .now = 0, .version = "0.1.0" };
    try std.testing.expect((try gatherLiveAudio(ctx, tmp.dir, state)).?.on);
    state.active.?.selection.source = .kaysanrooms;
    try std.testing.expect(!(try gatherLiveAudio(ctx, tmp.dir, state)).?.on);
}
