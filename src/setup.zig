//! `ZZZPSTools setup`: install, or switch source or version (spec section 6). Its steps are
//! shared with `update` (section 9.1).

const std = @import("std");
const zift = @import("zift");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const commits = @import("commits.zig");
const game = @import("game.zig");
const gamecheck = @import("gamecheck.zig");
const hosts = @import("hosts.zig");
const layout_mod = @import("layout.zig");
const livesetup = @import("livesetup.zig");
const loggersetup = @import("loggersetup.zig");
const lock = @import("lock.zig");
const net_mod = @import("net.zig");
const older = @import("older.zig");
const players = @import("players.zig");
const servers = @import("servers.zig");
const state_mod = @import("state.zig");
const steps = @import("steps.zig");
const system_mod = @import("system.zig");
const toolchain = @import("toolchain.zig");
const unlock = @import("unlock.zig");
const words = @import("words.zig");
const events_mod = @import("events.zig");
const Events = events_mod.Events;

/// Free space setup wants on the ZZZPSTools drive for Zig, its cache and the builds.
pub const needed_space: u64 = 1024 * 1024 * 1024;

/// Everything setup uses from outside, and the other commands that change the install
/// (`update`, `rollback`, `import-save`, `clean`, `verify`). Tests swap in fakes.
pub const Context = struct {
    /// An arena: setup allocates freely and never frees.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    net: net_mod.Net,
    runner: builder.Runner,
    events: Events,
    /// For `run.lock`: the programs running, and stopping servers a closed `run` left behind.
    system: system_mod.System,
    program: system_mod.Program,
    /// Unix seconds, for backup names and the saved version list.
    now: i64,
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = zift.freeSpace,
    /// The servers Setup offers (`catalog.offered`). The test world offers both, as Setup will
    /// again once Upstream's zinni branch is supported, so its tests keep both forms covered.
    offered: []const catalog.Source = &catalog.offered,
};

pub fn run(ctx: Context) !void {
    const io = ctx.io;
    if (layout_mod.checkRoot(ctx.layout.root)) |problem| return refuseRoot(ctx, problem);
    try game.refuseSmartAppControl(ctx.events, ctx.system.smartAppControl());
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{ .iterate = true });
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    try servers.takeLock(lockContext(ctx, current), root, .setup);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    // The beta's own audio back, and no second names for an update to meet (live-audio spec 3.6, 3.7).
    try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);
    try livesetup.dropStore(ctx.allocator, io, current);
    var cache = try commits.Cache.load(ctx.allocator, io, root);
    const commit_ctx = commitContext(ctx, root, &cache);

    const listing = try refreshCatalog(ctx, root, &current, null);
    try checkStop();
    var pick = try pickVersion(ctx, commit_ctx, listing, try pickSource(ctx, current, listing));
    var folder = try pickGame(ctx, current, pick.entry);
    const update = while (true) {
        switch (try checkClient(ctx, commit_ctx, listing, folder, pick.entry, pick.from)) {
            .ready => |ready| {
                if (ready.entry) |entry| pick = .{ .entry = entry, .from = .commit };
                break ready.files;
            },
            .other_folder => folder = try pickGame(ctx, current, pick.entry),
            .other_pick => {
                const entry = pick.entry;
                pick = switch (pick.from) {
                    .commit => blk: {
                        ctx.events.hint(.{ .step = .version });
                        break :blk .{ .entry = try older.pick(commit_ctx, listing, entry.source, entry.server.branch), .from = .commit };
                    },
                    .version => try pickVersion(ctx, commit_ctx, listing, entry.source),
                };
                if (!try isGameFolder(ctx, folder, pick.entry)) folder = try pickGame(ctx, current, pick.entry);
            },
        }
    };
    const selection = pick.entry;
    // Asked with the other questions, before the builds; copied after them (live-audio spec 3.1).
    ctx.events.hint(.{ .step = .extras });
    const live = try livesetup.ask(ctx, current, .{ .folder = folder, .exe_name = selection.exe_name }, true);
    // Battle-stats only: the other server writes no battle files for the logger to match.
    const logger_wanted: loggersetup.Wanted = if (selection.source == .battlestats) try loggersetup.ask(loggerContext(ctx), current, folder, selection.client_version) else .nothing;
    ctx.events.hint(.{ .step = .install });
    // Upstream never uses it (gui-design spec 10): `finish` puts the normal thaumiel.dll in, so the
    // logger's copy is made sure of first, before anything changes.
    const logger_out = selection.source != .battlestats and try loggersetup.keepForUpstream(loggerContext(ctx), current, folder);
    // Before anything changes and before the builds: what the .ziff can't do in this game.
    if (update) |files| if (files == .ziffs) try steps.checkAll(stepsContext(ctx), folder, files.ziffs, (try game.unfinishedKind(ctx.io, ctx.events, folder)) != null);

    if (current.active != null) try backupSaves(ctx, root);
    const built = try prepare(ctx, current, selection);
    // This update replaces one `update` recorded for this game, which can't be carried on now.
    if (update != null and current.stepped != null) if (current.game) |known| if (std.ascii.eqlIgnoreCase(known.folder, folder)) {
        current.stepped = null;
        try state_mod.save(io, root, current);
    };
    if (update) |files| _ = try applyUpdate(ctx, folder, selection, files, null);
    if (live == null) if (current.live_audio) |*kept| {
        kept.on = false;
    };
    const folder_before: ?[]const u8 = if (current.active) |active| active.folder else null;
    // The question above has already settled what happens to a logger that's gone.
    _ = try finish(ctx, root, &current, selection, built, folder, pick.from == .commit and !catalog.isNewest(listing.heads, selection));
    if (logger_out) loggersetup.sayUpstream(loggerContext(ctx));
    if (live) |wanted| try livesetup.turnOn(ctx, root, &current, current.game.?, wanted);
    try loggersetup.apply(loggerContext(ctx), root, &current, .{
        .game = current.game.?,
        .game_version = selection.client_version,
        .patch_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", built.folder, "patch" }),
    }, logger_wanted);
    try namesCheck(ctx);
    try offerNewCharacters(ctx, folder_before, built.folder, selection);
    ctx.events.say(.success, "Setup complete. Run `ZZZPSTools run`.", .{});
}

/// What the character unlock needs.
pub fn unlockContext(ctx: Context, selection: catalog.Entry) unlock.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .events = ctx.events, .now = ctx.now, .selection = selection };
}

/// The names-and-pictures check's lists and its one line, before the new-characters question so that it
/// has the newest names; then a Stop asked during it ends the command. Only the lists, in the window as
/// in the command line: the window gets the rotations and pictures in the background afterwards.
pub fn namesCheck(ctx: Context) !void {
    _ = gamecheck.runLists(.{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .net = ctx.net,
        .events = ctx.events,
        .root = ctx.layout.root,
        .source = null,
        .now = ctx.now,
    }, .always);
    try checkStop();
}

/// Asks about new characters after a different build became active. The same build again has
/// nothing new, so it isn't asked about at every setup.
pub fn offerNewCharacters(ctx: Context, before: ?[]const u8, after: []const u8, selection: catalog.Entry) !void {
    if (before) |folder| if (std.mem.eql(u8, folder, after)) return;
    try unlock.offerAll(unlockContext(ctx, selection));
}

/// commits.Context over this command's root and cache.
pub fn commitContext(ctx: Context, root: std.Io.Dir, cache: *commits.Cache) commits.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .net = ctx.net, .events = ctx.events, .root = root, .cache = cache };
}

/// What update files in steps need.
pub fn stepsContext(ctx: Context) steps.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .events = ctx.events, .free_space = ctx.free_space };
}

/// What the combat logger's questions and swaps need.
pub fn loggerContext(ctx: Context) loggersetup.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .events = ctx.events, .system = ctx.system };
}

/// What `servers.takeLock` needs, for any command that changes the install.
pub fn lockContext(ctx: Context, current: state_mod.State) servers.Context {
    return .{
        .allocator = ctx.allocator,
        .io = ctx.io,
        .layout = ctx.layout,
        .system = ctx.system,
        .runner = ctx.runner,
        .events = ctx.events,
        .program = ctx.program,
        .selection = if (current.active) |active| active.selection else null,
    };
}

/// A version built and ready to install: its folder in `builds/`, and the source archives
/// to remember.
pub const Built = struct {
    folder: []const u8,
    archives: []const state_mod.FileHash,
};

/// Makes sure `selection` is built in `builds/`: Zig, both sources and both builds, each
/// downloaded or built only when it isn't there yet. A finished build needs only the server's
/// Zig and source, which playing, the menus and ctl use; the patch's are for building. Free
/// space is checked first when anything will be downloaded or built. Nothing in the game
/// folder changes.
pub fn prepare(ctx: Context, current: state_mod.State, selection: catalog.Entry) !Built {
    const folder = try layout_mod.buildFolder(ctx.allocator, selection);
    const finished = try buildComplete(ctx, try ctx.layout.path(ctx.allocator, &.{ "builds", folder }));
    if (try needsWork(ctx, selection, finished)) try checkSpace(ctx);
    const server_zig = try toolchain.ensure(ctx.allocator, ctx.io, ctx.net, ctx.layout, selection.server.zig, ctx.events);
    const patch_zig = if (finished) "" else try toolchain.ensure(ctx.allocator, ctx.io, ctx.net, ctx.layout, selection.patch.zig, ctx.events);
    try checkStop();
    var archives: std.ArrayList(state_mod.FileHash) = .empty;
    try archives.appendSlice(ctx.allocator, current.source_archives);
    const server_dir = try fetchSource(ctx, hosts.serverRepo(selection.source), selection.server, &archives);
    try checkStop();
    if (finished) {
        ctx.events.say(.info, "Using the finished build in builds\\{s}.", .{folder});
    } else {
        const patch_dir = try fetchSource(ctx, hosts.patchRepo(selection.source), selection.patch, &archives);
        try checkStop();
        try buildBoth(ctx, folder, server_zig, patch_zig, server_dir, patch_dir);
    }
    return .{ .folder = folder, .archives = archives.items };
}

/// What `finish` found. `logger_gone`: the kept combat logger was missing from the game folder,
/// so the build's patch went in, and the logger is no longer kept.
pub const Finished = struct { logger_gone: bool };

/// Installs the patch from `built` into the game `folder`, makes `built` the active build
/// (the one before it becomes the previous build), saves state.zon, and removes builds and
/// sources neither uses. `picked`: the new build was picked on purpose (spec 3.6). For Upstream
/// remielle a kept logger is replaced too: callers make sure of its copy first
/// (`loggersetup.keepForUpstream`).
pub fn finish(ctx: Context, root: std.Io.Dir, current: *state_mod.State, selection: catalog.Entry, built: Built, folder: []const u8, picked: bool) !Finished {
    ctx.events.hint(.changing);
    ctx.events.say(.info, "Installing the patch into the game folder...", .{});
    const patch_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", built.folder, "patch" });
    // A logger kept in another game folder stays behind there, and Upstream never uses one.
    const same_folder = if (current.game) |known| std.ascii.eqlIgnoreCase(known.folder, folder) else false;
    const keep = same_folder and selection.source == .battlestats;
    const installed = game.installPatch(ctx.allocator, ctx.io, patch_dir, folder, if (keep) state_mod.loggerHash(current.*) else null) catch |err| switch (err) {
        error.PatchFilesMissing => return game.explainAntivirus(ctx.events, folder, ctx.layout.root, null),
        else => |e| return e,
    };
    current.patch_files = installed.files;
    current.combat_logger = installed.logger_kept;
    if (current.active) |active| {
        if (!std.mem.eql(u8, active.folder, built.folder)) current.previous = active;
    }
    current.active = .{ .folder = built.folder, .selection = selection, .picked = picked };
    current.game = .{ .folder = folder, .exe_name = selection.exe_name };
    current.source_archives = try keptArchives(ctx, current.*, built.archives);
    current.stepped = null;
    try state_mod.save(ctx.io, root, current.*);
    prune(ctx, root, current.*);
    return .{ .logger_gone = installed.logger_gone };
}

/// Ctrl+C is noticed between steps. A download or build that's running finishes first.
pub fn checkStop() !void {
    if (zift.stopRequested()) return error.Interrupted;
}

/// The two texts of the refusal for a folder ZZZPSTools can't work from: what's wrong, then what to do.
pub const RootWords = struct { text: []const u8, note: []const u8 };

/// `refuseRoot`'s words, for a front end that shows them itself. Owned by `allocator`.
pub fn rootWords(allocator: std.mem.Allocator, problem: layout_mod.RootProblem, root: []const u8) !RootWords {
    const text = switch (problem) {
        .too_long => try std.fmt.allocPrint(allocator, "The ZZZPSTools folder's path is too long ({d} characters; the limit is {d}): {s}", .{ root.len, layout_mod.max_root_length, root }),
        .program_files => "ZZZPSTools can't work from inside Program Files, because writing there needs administrator rights.",
    };
    return .{ .text = text, .note = "Move the ZZZPSTools folder somewhere shorter that you own, for example C:\\ZZZPSTools, and run it again." };
}

pub fn refuseRoot(ctx: Context, problem: layout_mod.RootProblem) error{Reported} {
    const said = rootWords(ctx.allocator, problem, ctx.layout.root) catch {
        ctx.events.say(.failure, "ZZZPSTools can't work from this folder.", .{});
        return error.Reported;
    };
    ctx.events.say(.failure, "{s}", .{said.text});
    ctx.events.say(.info, "{s}", .{said.note});
    return error.Reported;
}

/// The version list from the source repos, saved for next time. A server whose list can't be
/// downloaded keeps its saved part, with a warning where it matters: for `installed` (update),
/// or for every server when it's null (setup, where one is chosen); otherwise only the log says
/// so. With nothing downloaded and nothing saved, `error.Reported`.
pub fn refreshCatalog(ctx: Context, root: std.Io.Dir, current: *state_mod.State, installed: ?catalog.Source) !catalog.Listing {
    ctx.events.say(.info, "Checking which versions are available...", .{});
    const saved: catalog.Listing = .{ .entries = current.catalog, .heads = current.heads };
    const active_source: ?catalog.Source = if (current.active) |active| active.selection.source else null;
    const fetched = try hosts.fetchCatalog(ctx.allocator, ctx.io, ctx.net, saved, try hosts.toRead(ctx.allocator, ctx.offered, active_source));
    if (fetched.none()) {
        const missed = if (installed) |source| fetched.missedFor(source).? else fetched.missed[0];
        if (current.catalog.len == 0 and current.heads.len == 0) {
            ctx.events.say(.failure, "Can't download the list of versions, and there's no saved copy yet.", .{});
            words.explain(ctx.events, missed.err, if (missed.failure) |*failure| failure else null);
            return error.Reported;
        }
        ctx.events.say(.warning, "Can't download the list of versions, so the saved list is used. It may be out of date.", .{});
        words.reason(ctx.events, missed.err, if (missed.failure) |*failure| failure else null);
        return saved;
    }
    for (fetched.missed) |missed| {
        if (installed) |source| {
            if (missed.source != source) {
                ctx.events.note("The list of versions for {s} couldn't be downloaded ({s}), so its saved part is kept.", .{ missed.source.title(), @errorName(missed.err) });
                continue;
            }
            ctx.events.say(.warning, "Can't download the list of versions, so the saved list is used. It may be out of date.", .{});
        } else if (hasPart(saved, missed.source)) {
            ctx.events.say(.warning, "Can't download the list of versions for {s}, so its saved list is used. It may be out of date.", .{missed.source.title()});
        } else ctx.events.say(.warning, "Can't download the list of versions for {s}, and there's no saved copy yet, so it has no versions to offer right now.", .{missed.source.title()});
        words.reason(ctx.events, missed.err, if (missed.failure) |*failure| failure else null);
    }
    current.catalog = fetched.listing.entries;
    current.heads = fetched.listing.heads;
    // The list's time is when the installed server's part was fetched (any part, before setup).
    const own = if (current.active) |active| fetched.missedFor(active.selection.source) else null;
    if (own == null) current.catalog_time = ctx.now;
    try state_mod.save(ctx.io, root, current.*);
    return fetched.listing;
}

/// Whether `listing` has anything from `source`.
fn hasPart(listing: catalog.Listing, source: catalog.Source) bool {
    for (listing.entries) |entry| if (entry.source == source) return true;
    for (listing.heads) |head| if (head.source == source) return true;
    return false;
}

/// What a window shows under the "Server" question: what both servers do, then one note for each
/// choice (each server in `offered`, in its order), whose last sentence is worked out from `listing`.
pub fn serverNotes(allocator: std.mem.Allocator, listing: catalog.Listing, offered: []const catalog.Source) !events_mod.Notes {
    const choices = try allocator.alloc(?[]const u8, offered.len);
    for (offered, choices) |source, *choice| {
        const base = switch (source) {
            .battlestats => "Remielle with battle stats added. After every battle it saves the battle's report and each agent's gear, shows a summary of damage, daze and anomaly, and fills the Battles screen. Works with a combat logger and ZZZ Combat Analytics.",
            .remielle => "The original Remielle server, by xeondev. It usually gets updates the soonest, but has the most limited feature set: no battle reports, summaries or Battles screen.",
        };
        choice.* = try std.fmt.allocPrint(allocator, "{s} {s}", .{ base, try versionsSentence(allocator, listing, source) });
    }
    return .{
        .question = "Both run the game, and both let you change characters, gear and Shiyu Defense / Deadly Assault while you play. You can switch later in Setup.",
        .choices = choices,
    };
}

/// The last sentence of a server's note: how many versions it has in `listing`, and the Live one.
fn versionsSentence(allocator: std.mem.Allocator, listing: catalog.Listing, source: catalog.Source) ![]const u8 {
    const live_words = "Live (prod), which emulates the currently available live version of ZZZ";
    var count: usize = 0;
    var only: ?catalog.Entry = null;
    var has_prod = false;
    for (listing.entries) |entry| {
        if (entry.source != source) continue;
        count += 1;
        only = entry;
        if (std.mem.eql(u8, entry.server.branch, "prod")) has_prod = true;
    }
    if (count == 0) return "No version has a matching patch right now.";
    if (count > 1) return std.fmt.allocPrint(allocator, "More versions to choose from{s}{s}.", .{ if (has_prod) ", including " else "", if (has_prod) live_words else "" });
    const entry = only.?;
    if (has_prod) return "One version: " ++ live_words ++ ".";
    if (std.mem.startsWith(u8, entry.client_version, "CNBeta")) return "One version: the newest CN Beta.";
    return std.fmt.allocPrint(allocator, "One version: {s}.", .{entry.client_version});
}

/// "Server", asked only while Setup offers more than one (`ctx.offered`). With one, it's used, and
/// one line says which server isn't offered and which is used instead.
fn pickSource(ctx: Context, current: state_mod.State, listing: catalog.Listing) !catalog.Source {
    ctx.events.hint(.{ .step = .server });
    if (ctx.offered.len == 1) {
        const used = ctx.offered[0];
        for (std.enums.values(catalog.Source)) |source| {
            if (source == used) continue;
            ctx.events.say(.info, "{s} is unavailable for now, so {s} is used.", .{ source.name(), used.name() });
            break;
        }
        return used;
    }
    var default_source: usize = 0;
    if (current.active) |active| {
        if (std.mem.indexOfScalar(catalog.Source, ctx.offered, active.selection.source)) |index| default_source = index;
    }
    const titles = try ctx.allocator.alloc([]const u8, ctx.offered.len);
    for (ctx.offered, titles) |source, *title| title.* = source.title();
    ctx.events.hint(.{ .notes = try serverNotes(ctx.allocator, listing, ctx.offered) });
    return ctx.offered[try ctx.events.prompter.choose("Server", titles, default_source)];
}

/// What was picked when the game turned out newer (spec 3.5).
pub const Picked = enum { commit, version };

/// A version entry, and whether it came from the Version list or the commit list.
const Pick = struct { entry: catalog.Entry, from: Picked };

/// "Version": `source`'s versions, then "An older commit...", which asks for a commit (`older.pick`).
/// When no version has a matching patch, only "An older commit..." is offered.
fn pickVersion(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, source: catalog.Source) !Pick {
    ctx.events.hint(.{ .step = .version });
    var options: std.ArrayList(catalog.Entry) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    for (listing.entries) |entry| {
        if (entry.source != source) continue;
        try options.append(ctx.allocator, entry);
        const label = catalog.label(entry);
        try labels.append(ctx.allocator, if (label.len == 0) entry.client_version else try std.fmt.allocPrint(ctx.allocator, "{s} - {s}", .{ entry.client_version, label }));
    }
    if (options.items.len == 0) {
        const has_head = for (listing.heads) |head| {
            if (head.source == source) break true;
        } else false;
        if (!has_head) {
            ctx.events.say(.failure, "No version of {s} can be installed right now, because none has a matching patch.", .{source.title()});
            return error.Reported;
        }
        ctx.events.say(.info, "No version of {s} has a matching patch right now. An older commit may still have one.", .{source.title()});
    }
    try labels.append(ctx.allocator, "An older commit...");
    const index = try ctx.events.prompter.choose("Version", labels.items, 0);
    if (index < options.items.len) return .{ .entry = options.items[index], .from = .version };
    return .{ .entry = try older.pick(commit_ctx, listing, source, null), .from = .commit };
}

/// The game folder to use: the current one, another one, or a full client unpacked now.
fn pickGame(ctx: Context, current: state_mod.State, selection: catalog.Entry) ![]const u8 {
    ctx.events.hint(.{ .step = .game });
    var choices: std.ArrayList([]const u8) = .empty;
    if (current.game) |known| try choices.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "Keep the current game folder ({s})", .{known.folder}));
    try choices.append(ctx.allocator, "A game folder I already have");
    try choices.append(ctx.allocator, "A full-client archive (.zip or .tar.zst) to unpack");
    const offset: usize = if (current.game != null) 0 else 1;
    while (true) {
        const picked = try ctx.events.prompter.choose("Game", choices.items, 0) + offset;
        const folder = switch (picked) {
            0 => current.game.?.folder,
            1 => try askPath(ctx, "Game folder (type it, or drag it here)", folder_hint),
            else => try unpackClient(ctx) orelse continue,
        };
        if (try isGameFolder(ctx, folder, selection)) return folder;
        if (try ctx.events.prompter.choose("What now?", &.{ "Pick another game folder", "Cancel setup" }, 0) != 0) return error.Aborted;
    }
}

/// A folder question.
pub const folder_hint: zift.PathHint = .{ .kind = .folder };
/// A question that takes a .ziff or a package. The hint is window polish and only names .ziff:
/// the window has no screens for HDiff, and the terminal ignores hints; a package's path typed in
/// is still accepted.
pub const update_file_hint: zift.PathHint = .{ .kind = .file, .types = &.{".ziff"} };
/// A question that takes a .ziff.
pub const ziff_hint: zift.PathHint = .{ .kind = .file, .types = &.{".ziff"} };
/// A question that takes a full-client archive.
pub const archive_hint: zift.PathHint = .{ .kind = .file, .types = &.{ ".zip", ".tar.zst" } };

/// A typed or dragged path, cleaned (`layout.cleanPath`).
pub fn askPath(ctx: Context, label: []const u8, hint: zift.PathHint) ![]const u8 {
    return layout_mod.cleanPath(ctx.allocator, ctx.io, try ctx.events.prompter.path(label, null, hint));
}

/// Unpacks a full client and returns its folder, or null when Zift explained a problem.
fn unpackClient(ctx: Context) !?[]const u8 {
    const archive = try askPath(ctx, "Full-client archive (type it, or drag it here)", archive_hint);
    const folder = try askPath(ctx, "Empty or new folder to unpack it into", folder_hint);
    // Files are about to appear in the player's folder, so a stop from here on isn't "nothing installed".
    ctx.events.hint(.changing);
    zift.extractArchive(ctx.allocator, ctx.io, .{ .archive_path = archive, .destination = folder, .out = ctx.events.zift_out }) catch |err| switch (err) {
        error.Reported => return null,
        else => |e| return e,
    };
    return folder;
}

/// Whether `folder` holds the client `selection` needs: Zenless Zone Zero, and the same
/// client (CN Beta or global), since no `.ziff` turns one into the other.
fn isGameFolder(ctx: Context, folder: []const u8, selection: catalog.Entry) !bool {
    const identity = zift.detectIdentity(ctx.allocator, ctx.io, folder) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.say(.failure, "Can't open the game folder {s}.", .{folder});
        words.report(ctx.events, err);
        return false;
    };
    const found = identity orelse {
        ctx.events.say(.failure, "{s} isn't a Zenless Zone Zero game folder: it has no ZenlessZoneZeroBeta.exe or ZenlessZoneZero.exe.", .{folder});
        return false;
    };
    if (found.software != .zzz) {
        ctx.events.say(.failure, "{s} holds a different game, not Zenless Zone Zero.", .{folder});
        return false;
    }
    const wanted = selection.client_version;
    if (found.version.len != 0 and !game.sameClient(found.version, wanted)) {
        const name = if (std.mem.eql(u8, selection.server.branch, "prod")) "Live (prod)" else "This version";
        ctx.events.say(.failure, "{s} needs the {s} ({s}), but the game in {s} is the {s} ({s}). An update file can't turn one into the other.", .{
            name, game.clientKind(wanted), wanted, folder, game.clientKind(found.version), found.version,
        });
        ctx.events.say(.info, "Pick a game folder with the {s}, or run setup again and pick a version for the {s}.", .{ game.clientKind(wanted), game.clientKind(found.version) });
        return false;
    }
    return true;
}

/// Hdiff update packages (`.zip` or `.tar.zst`), in the order they apply.
pub const Packages = struct {
    paths: []const []const u8,
    /// Filled once the packages are checked against the game.
    summary: ?zift.PackagesSummary = null,
    /// Leave voice-pack files that don't fit as they are, instead of refusing.
    skip_voice: bool = false,
};

pub const Ziff = steps.Ziff;

/// What updates the game: `.ziff` files, or one or more hdiff packages.
pub const UpdateFiles = union(enum) { ziffs: []Ziff, packages: Packages };

/// The update files named so far. `.ziff` files don't mix with packages, and no file is named twice.
const Gathered = struct {
    paths: std.ArrayList([]const u8) = .empty,
    ziff: bool = false,

    /// Adds `path` (already cleaned). When it can't be used, says why and returns `error.Reported`.
    fn add(self: *Gathered, ctx: Context, path: []const u8) !void {
        const kind = zift.updateFileKind(ctx.io, path) catch |err| switch (err) {
            error.Canceled => return err,
            error.NotAnUpdateFile => {
                ctx.events.say(.failure, "{s} isn't an update file: it's not a .ziff, a .zip or a .tar.zst.", .{path});
                return error.Reported;
            },
            else => {
                ctx.events.say(.failure, "Can't open {s}.", .{path});
                words.report(ctx.events, err);
                return error.Reported;
            },
        };
        if (self.paths.items.len != 0 and self.ziff != (kind == .ziff)) {
            ctx.events.say(.failure, "A .ziff can't be combined with an hdiff package. Use .ziff files on their own.", .{});
            return error.Reported;
        }
        for (self.paths.items) |earlier| {
            // Windows paths don't tell capitals apart.
            if (!std.ascii.eqlIgnoreCase(earlier, path)) continue;
            ctx.events.say(.failure, "{s} was given twice.", .{path});
            return error.Reported;
        }
        try self.paths.append(ctx.allocator, path);
        self.ziff = kind == .ziff;
    }

    fn files(self: Gathered, allocator: std.mem.Allocator) !UpdateFiles {
        if (!self.ziff) return .{ .packages = .{ .paths = self.paths.items } };
        const ziffs = try allocator.alloc(Ziff, self.paths.items.len);
        for (ziffs, self.paths.items) |*ziff, path| ziff.* = .{ .path = path };
        return .{ .ziffs = ziffs };
    }
};

/// Asks for the update files: "Update file (.ziff, .zip or .tar.zst)", then, after a package,
/// "Another package for this update?" until the answer is no. A file that can't be used is
/// explained and ends it with `error.Reported`; nothing is asked again.
pub fn askUpdateFiles(ctx: Context) !UpdateFiles {
    var gathered: Gathered = .{};
    while (true) {
        try gathered.add(ctx, try askPath(ctx, "Update file (.ziff, .zip or .tar.zst)", update_file_hint));
        if (gathered.ziff) break;
        if (!try ctx.events.prompter.yesNo("Another package for this update?", false)) break;
    }
    return gathered.files(ctx.allocator);
}

/// Where a server for an in-between version can be looked for, to offer stopping there (spec 3.4).
pub const StopOffer = struct { commit_ctx: commits.Context, listing: catalog.Listing, source: catalog.Source, branch: []const u8 };

/// What `askSteps` needs.
pub const AskSteps = struct {
    start: []const u8,
    target: []const u8,
    /// `commits.likelySteps`' answer: empty when there's no guess.
    likely: []const []const u8,
    /// Null: no stopping short (a commit fixes the target).
    offer: ?StopOffer = null,
    /// A file already settled as the first step: a stopped one being finished.
    first: ?Ziff = null,
    /// Carrying on after a stop between steps: no first question, straight to what next.
    carrying: bool = false,
};

/// What the questions settled. With `stop_at`, the game stops at that entry's version, where the
/// files end.
pub const Asked = struct { files: UpdateFiles, stop_at: ?catalog.Entry = null };

/// Says the likely steps, when there are two or more.
pub fn sayLikely(ctx: Context, likely: []const []const u8) void {
    if (likely.len > 2) ctx.events.say(.info, "Likely steps: {s}, with a .ziff file for each.", .{joinSteps(ctx.allocator, likely) catch return});
}

fn joinSteps(allocator: std.mem.Allocator, likely: []const []const u8) ![]const u8 {
    return std.mem.join(allocator, " -> ", likely);
}

/// How to name what's needed: the one file, the likely steps, or where the files have to start.
pub fn updateWords(ctx: Context, likely: []const []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (likely.len == 2) return std.fmt.allocPrint(ctx.allocator, "the update {s} -> {s}", .{ from, to });
    if (likely.len > 2) return std.fmt.allocPrint(ctx.allocator, "the update files {s}", .{try joinSteps(ctx.allocator, likely)});
    return std.fmt.allocPrint(ctx.allocator, "the update files from {s}", .{from});
}

/// "Do you have…" for going from `from` to `to`: one file, several, or a file to start with.
pub fn haveFilesQuestion(ctx: Context, likely: []const []const u8, from: []const u8, to: []const u8) ![]const u8 {
    if (likely.len == 2) return std.fmt.allocPrint(ctx.allocator, "Do you have an update file from {s} to {s} (.ziff or hdiff package)?", .{ from, to });
    if (likely.len > 2) return "Do you have the update files for this?";
    return std.fmt.allocPrint(ctx.allocator, "Do you have an update file from {s} (.ziff or hdiff package)?", .{from});
}

/// The version after `at` in `likely`, when the guess knows it.
fn nextLikely(likely: []const []const u8, at: []const u8) ?[]const u8 {
    for (likely, 0..) |version, index| {
        if (steps.sameStep(version, at)) return if (index + 1 < likely.len) likely[index + 1] else null;
    }
    return null;
}

/// Asks for the files from `request.start` to `request.target` a step at a time (spec 3.2): the
/// first question also takes hdiff packages, which go on as ever. Null when the first file can't
/// make this update (said): the caller says what to get. A later file that's wrong is explained
/// and asked for again, so the files already given aren't lost. `error.Aborted` on Cancel.
pub fn askSteps(ctx: Context, request: AskSteps) !?Asked {
    const context = stepsContext(ctx);
    var chain: std.ArrayList(Ziff) = .empty;
    var at = request.start;
    if (request.first) |stopped| {
        try chain.append(ctx.allocator, stopped);
        at = stopped.to;
    } else if (!request.carrying) {
        const label = if (request.likely.len > 2)
            try std.fmt.allocPrint(ctx.allocator, "Update file for {s} -> {s} (.ziff, .zip or .tar.zst)", .{ at, nextLikely(request.likely, at).? })
        else
            "Update file (.ziff, .zip or .tar.zst)";
        var gathered: Gathered = .{};
        try gathered.add(ctx, try askPath(ctx, label, update_file_hint));
        if (!gathered.ziff) {
            while (try ctx.events.prompter.yesNo("Another package for this update?", false)) {
                try gathered.add(ctx, try askPath(ctx, "Update file (.ziff, .zip or .tar.zst)", update_file_hint));
            }
            return .{ .files = try gathered.files(ctx.allocator) };
        }
        const ziff = try steps.read(context, gathered.paths.items[0]) orelse return null;
        if (!steps.sameStep(ziff.from, at)) {
            ctx.events.say(.failure, "That .ziff updates {s} -> {s}, but the game is {s}.", .{ ziff.from, ziff.to, at });
            return null;
        }
        if (catalog.compareVersions(ziff.to, request.target) == .gt) {
            ctx.events.say(.failure, "That .ziff updates {s} -> {s}, which goes past {s}.", .{ ziff.from, ziff.to, request.target });
            return null;
        }
        try chain.append(ctx.allocator, ziff);
        at = ziff.to;
    }
    var stop: ?catalog.Entry = null;
    var looked_at: []const u8 = "";
    while (!steps.sameStep(at, request.target)) {
        if (request.offer) |offer| if (!std.mem.eql(u8, looked_at, at)) {
            stop = try commits.forVersion(offer.commit_ctx, offer.listing, offer.source, offer.branch, at);
            looked_at = at;
        };
        const next = nextLikely(request.likely, at);
        var choices: std.ArrayList([]const u8) = .empty;
        try choices.append(ctx.allocator, if (next) |known|
            try std.fmt.allocPrint(ctx.allocator, "I have the update file for {s} -> {s}", .{ at, known })
        else
            try std.fmt.allocPrint(ctx.allocator, "I have an update file from {s}", .{at}));
        const none_yet = chain.items.len == 0;
        if (stop != null) try choices.append(ctx.allocator, if (none_yet)
            try std.fmt.allocPrint(ctx.allocator, "Stay on {s} with the server for it", .{at})
        else
            try std.fmt.allocPrint(ctx.allocator, "Update to {s} only and install the server for it", .{at}));
        try choices.append(ctx.allocator, "Cancel");
        const question = if (none_yet)
            try std.fmt.allocPrint(ctx.allocator, "The game is at {s}. What next?", .{at})
        else
            try std.fmt.allocPrint(ctx.allocator, "You have files up to {s}. What next?", .{at});
        const picked = try ctx.events.prompter.choose(question, choices.items, 0);
        if (picked == choices.items.len - 1) return error.Aborted;
        if (picked == 1) return .{ .files = .{ .ziffs = chain.items }, .stop_at = stop };
        const ziff = try askLaterStep(ctx, at, next, chain.items) orelse continue;
        if (!steps.sameStep(ziff.from, at)) {
            ctx.events.say(.failure, "That .ziff updates {s} -> {s}, but the next step starts from {s}.", .{ ziff.from, ziff.to, at });
            continue;
        }
        if (catalog.compareVersions(ziff.to, request.target) == .gt) {
            ctx.events.say(.failure, "That .ziff updates {s} -> {s}, which goes past {s}.", .{ ziff.from, ziff.to, request.target });
            continue;
        }
        try chain.append(ctx.allocator, ziff);
        at = ziff.to;
    }
    return .{ .files = .{ .ziffs = chain.items } };
}

/// Asks for the next file. Null when it can't be used (said). A package is refused as a mix
/// (`error.Reported`).
fn askLaterStep(ctx: Context, at: []const u8, next: ?[]const u8, chain: []const Ziff) !?Ziff {
    const label = if (next) |known|
        try std.fmt.allocPrint(ctx.allocator, "Update file for {s} -> {s} (.ziff)", .{ at, known })
    else
        try std.fmt.allocPrint(ctx.allocator, "Update file from {s} (.ziff)", .{at});
    const path = try askPath(ctx, label, ziff_hint);
    const kind = zift.updateFileKind(ctx.io, path) catch |err| switch (err) {
        error.Canceled => return err,
        error.NotAnUpdateFile => {
            ctx.events.say(.failure, "{s} isn't an update file: it's not a .ziff, a .zip or a .tar.zst.", .{path});
            return null;
        },
        else => {
            ctx.events.say(.failure, "Can't open {s}.", .{path});
            words.report(ctx.events, err);
            return null;
        },
    };
    if (kind != .ziff) {
        ctx.events.say(.failure, "A .ziff can't be combined with an hdiff package. Use .ziff files on their own.", .{});
        return error.Reported;
    }
    for (chain) |earlier| {
        if (!std.ascii.eqlIgnoreCase(earlier.path, path)) continue;
        ctx.events.say(.failure, "{s} was given twice.", .{path});
        return null;
    }
    return steps.read(stepsContext(ctx), path);
}

/// The update files typed after `update` (at least one): `.ziff` files, or packages. Each path is
/// cleaned, since dragging a file into the console quotes it. A mix, a file given twice, and a file
/// that isn't an update file are explained (`error.Reported`).
pub fn sortUpdateFiles(ctx: Context, paths: []const []const u8) !UpdateFiles {
    std.debug.assert(paths.len != 0);
    var gathered: Gathered = .{};
    for (paths) |typed| try gathered.add(ctx, try layout_mod.cleanPath(ctx.allocator, ctx.io, typed));
    return gathered.files(ctx.allocator);
}

/// Warns that an update of the kind `unfinished` was stopped part-way, and what finishing it needs.
pub fn warnUnfinished(ctx: Context, unfinished: zift.UnfinishedKind) void {
    switch (unfinished) {
        .ziff => ctx.events.say(.warning, "The game's last update with a .ziff was stopped part-way. Finishing it needs the same .ziff file.", .{}),
        .package => ctx.events.say(.warning, "The game's last update with an hdiff package was cut short while swapping files. Finishing it needs the same package files.", .{}),
    }
}

/// The update files that finish an update of the kind `unfinished`, which was stopped part-way:
/// the ones typed after `update` (`typed`), or, when there are none, the one asked for, named from
/// `record` when an update in steps was under way. Only the files it used finish it, so the other
/// kind is refused (`error.Reported`): a `.ziff` for a package swap that was cut short, and packages
/// for a `.ziff` update that was stopped.
pub fn finishingFiles(ctx: Context, unfinished: zift.UnfinishedKind, typed: []const []const u8, record: ?state_mod.SteppedUpdate) !UpdateFiles {
    const files: UpdateFiles = if (typed.len != 0)
        try sortUpdateFiles(ctx, typed)
    else switch (unfinished) {
        .ziff => ziff: {
            var gathered: Gathered = .{};
            const label = if (record) |step|
                try std.fmt.allocPrint(ctx.allocator, "Update file for {s} -> {s} (.ziff)", .{ step.from, step.to })
            else
                "Update file (.ziff)";
            try gathered.add(ctx, try askPath(ctx, label, ziff_hint));
            break :ziff try gathered.files(ctx.allocator);
        },
        .package => try askUpdateFiles(ctx),
    };
    switch (files) {
        .ziffs => if (unfinished == .package) {
            ctx.events.say(.failure, "That's a .ziff, but the update that was cut short used hdiff packages.", .{});
            ctx.events.say(.info, "Finishing it needs the same package files, in the same order.", .{});
            return error.Reported;
        },
        .packages => if (unfinished == .ziff) {
            ctx.events.say(.failure, "That's an hdiff package, but the update that was stopped used a .ziff.", .{});
            ctx.events.say(.info, "Finishing it needs the same .ziff file.", .{});
            return error.Reported;
        },
    }
    return files;
}

/// Which of `ziffs` is the one whose update of the game in `folder` was stopped part-way. When
/// none is, says so in plain words, naming the step from `record` when there is one
/// (`error.Reported`).
pub fn findStopped(ctx: Context, folder: []const u8, ziffs: []const Ziff, record: ?state_mod.SteppedUpdate) !usize {
    for (ziffs, 0..) |ziff, index| {
        const stopped = zift.ziffIsStopped(ctx.allocator, ctx.io, ziff.path, folder) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => {
                ctx.events.say(.failure, "Can't tell whether {s} is the .ziff that was stopped.", .{ziff.path});
                words.report(ctx.events, err);
                return error.Reported;
            },
        };
        if (stopped) return index;
    }
    ctx.events.say(.failure, "{s} the .ziff that was stopped.", .{if (ziffs.len == 1) "That isn't" else "None of those is"});
    if (record) |step|
        ctx.events.say(.info, "Finishing it needs the same file ({s} -> {s}).", .{ step.from, step.to })
    else
        ctx.events.say(.info, "Finishing it needs the same file.", .{});
    return error.Reported;
}

/// The game is ready, with the update files that bring it to the version if it needs any. With
/// `entry`, those files stop short and that commit becomes the pick.
const Ready = struct { files: ?UpdateFiles, entry: ?catalog.Entry = null };

/// What the client check found: the game is ready, or the player wants another game folder, or
/// another commit or version.
const ClientCheck = union(enum) { ready: Ready, other_folder, other_pick };

/// Checks the game in `folder` is the client version `selection` needs. When the game is older,
/// asks for the update files that update it there, a step at a time: `.ziff` files, or hdiff
/// packages, checked here against the game too (`checkPackages`). Nothing is changed yet:
/// `applyUpdate` applies them once both builds have worked, because an update can't be undone. When
/// the game is newer, asks what now (`olderGame`).
fn checkClient(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, folder: []const u8, selection: catalog.Entry, picked: Picked) !ClientCheck {
    const wanted = selection.client_version;
    const offer: StopOffer = .{ .commit_ctx = commit_ctx, .listing = listing, .source = selection.source, .branch = selection.server.branch };
    if (try game.unfinishedKind(ctx.io, ctx.events, folder)) |unfinished| {
        // The half-updated game can't say where it started; Zift tells the same file apart, and
        // for packages only the versions are checked here (`checkPackages`).
        warnUnfinished(ctx, unfinished);
        var files = try finishingFiles(ctx, unfinished, &.{}, null);
        switch (files) {
            .ziffs => |ziffs| {
                const stopped = (try steps.read(stepsContext(ctx), ziffs[0].path)) orelse return error.Reported;
                _ = try findStopped(ctx, folder, &.{stopped}, null);
                if (catalog.compareVersions(stopped.to, wanted) == .gt) {
                    ctx.events.say(.failure, "That .ziff updates the game to {s}, not {s}.", .{ stopped.to, wanted });
                    return error.Reported;
                }
                const likely: []const []const u8 = if (steps.sameStep(stopped.to, wanted)) &.{} else try commits.likelySteps(commit_ctx, selection.source, selection.patch.branch, stopped.to, wanted);
                sayLikely(ctx, likely);
                const asked = (try askSteps(ctx, .{ .start = stopped.from, .target = wanted, .likely = likely, .offer = offer, .first = stopped })) orelse return error.Reported;
                return .{ .ready = .{ .files = asked.files, .entry = asked.stop_at } };
            },
            .packages => |*packages| if (!try checkPackages(ctx, folder, packages, null, wanted, true)) return error.Reported,
        }
        return .{ .ready = .{ .files = files } };
    }
    const installed = try clientVersion(ctx, folder);
    if (std.mem.eql(u8, installed, wanted)) {
        try checkExe(ctx, folder, selection);
        return .{ .ready = .{ .files = null } };
    }
    if (catalog.compareVersions(installed, wanted) == .gt) return switch (try olderGame(ctx, folder, installed, wanted, picked, true)) {
        .other_folder => .other_folder,
        .other_pick => .other_pick,
        .anyway => .{ .ready = .{ .files = null } },
    };
    ctx.events.say(.info, "The game is {s}, but this version needs {s}.", .{ installed, wanted });
    const likely = try commits.likelySteps(commit_ctx, selection.source, selection.patch.branch, installed, wanted);
    sayLikely(ctx, likely);
    if (!try ctx.events.prompter.yesNo(try haveFilesQuestion(ctx, likely, installed, wanted), true)) return needUpdate(ctx, likely, installed, wanted);
    const asked = (try askSteps(ctx, .{ .start = installed, .target = wanted, .likely = likely, .offer = offer })) orelse return needUpdate(ctx, likely, installed, wanted);
    var files = asked.files;
    if (files == .packages) if (!try checkPackages(ctx, folder, &files.packages, installed, wanted, false)) return needUpdate(ctx, likely, installed, wanted);
    return .{ .ready = .{ .files = files, .entry = asked.stop_at } };
}

pub const OlderGame = enum { other_folder, other_pick, anyway };

/// Says the game in `folder` (`installed`) is newer than `wanted` and asks what now. Without
/// `folder_choice` (update) there's no "Pick a game folder". Cancel is error.Aborted.
pub fn olderGame(ctx: Context, folder: []const u8, installed: []const u8, wanted: []const u8, picked: Picked, folder_choice: bool) !OlderGame {
    switch (picked) {
        .commit => ctx.events.say(.warning, "That commit is for {s}, but the game in {s} is {s}.", .{ wanted, folder, installed }),
        .version => ctx.events.say(.warning, "This version is for {s}, but the game in {s} is {s}.", .{ wanted, folder, installed }),
    }
    ctx.events.say(.info, "A game can't be taken back to an older version, and a {s} game can't connect to a server made for {s}.", .{ catalog.numberPart(installed), catalog.numberPart(wanted) });
    var choices: std.ArrayList([]const u8) = .empty;
    if (folder_choice) try choices.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "Pick a game folder that has {s}", .{wanted}));
    try choices.append(ctx.allocator, switch (picked) {
        .commit => "Pick another commit",
        .version => "Pick another version",
    });
    try choices.append(ctx.allocator, "Install it anyway (the game most likely won't connect)");
    try choices.append(ctx.allocator, if (folder_choice) "Cancel setup" else "Cancel");
    const offset: usize = if (folder_choice) 0 else 1;
    switch (try ctx.events.prompter.choose("What now?", choices.items, 0) + offset) {
        0 => return .other_folder,
        1 => return .other_pick,
        2 => {
            ctx.events.say(.warning, "Installing it anyway. The game most likely won't connect until the game and the server are the same version.", .{});
            return .anyway;
        },
        else => return error.Aborted,
    }
}

/// Reads `packages` against the game in `folder` (one full read) and checks them: they start from
/// `from` when a package says where it starts, they end at `to` when given, the game files fit, the
/// voice files that don't are asked about, and there's room. Fills `packages.summary` and
/// `packages.skip_voice` once they pass. Nothing is changed.
///
/// Says why and returns false when the files can't make this update: not an update package,
/// damaged, no version, or the wrong start or end. When they can but the game can't take them (files
/// that don't fit, too little room) it says why and returns `error.Reported`. `error.Aborted` when
/// the player won't go on without the voice files that don't match.
///
/// With `finishing` (a swap that was cut short, whose game can't be compared) only the versions are
/// checked: fit, voice files and room are not, and `from` may be null.
pub fn checkPackages(ctx: Context, folder: []const u8, packages: *Packages, from: ?[]const u8, to: ?[]const u8, finishing: bool) !bool {
    std.debug.assert(packages.paths.len != 0);
    const started = std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
    const summary = try readPackageFiles(ctx, folder, packages.paths, !finishing) orelse return false;
    logPackages(ctx, summary, from);
    noteTook(ctx, "reading the packages", started);
    if (!versionsFit(ctx, summary, from, to)) return false;
    packages.skip_voice = false;
    if (!finishing) packages.skip_voice = try packagesFit(ctx, folder, summary);
    packages.summary = summary;
    return true;
}

/// Reads the packages with Zift. When one can't be read, says why and returns null. A damaged
/// file list in the game is the game's problem, not the package's: said, and `error.Reported`.
/// Ctrl+C and running out of memory pass through.
fn readPackageFiles(ctx: Context, folder: []const u8, paths: []const []const u8, check_fit: bool) !?zift.PackagesSummary {
    var failed: usize = 0;
    return zift.readPackages(ctx.allocator, ctx.io, .{
        .paths = paths,
        .directory = folder,
        .check_fit = check_fit,
        .failed = &failed,
        .out = ctx.events.zift_out,
    }) catch |err| switch (err) {
        error.OutOfMemory, error.Interrupted, error.Canceled => return err,
        // The game's own file list, not the package.
        error.InvalidExpectedState => {
            words.report(ctx.events, err);
            return error.Reported;
        },
        else => {
            explainPackage(ctx, paths[@min(failed, paths.len - 1)], err);
            return null;
        },
    };
}

/// Says why the package at `path` can't be read.
fn explainPackage(ctx: Context, path: []const u8, err: anyerror) void {
    switch (err) {
        error.NotAnUpdatePackage => ctx.events.say(.failure, "{s} isn't an update package: it has no hdifffiles.txt. If it's a full game, run `ZZZPSTools setup` and pick \"A full-client archive (.zip or .tar.zst) to unpack\".", .{path}),
        error.PackageDamaged => ctx.events.say(.failure, "{s} is damaged or incomplete, so it can't be used. Download it again.", .{path}),
        error.PackageVersionUnknown => ctx.events.say(.failure, "Can't tell which version {s} updates the game to: it has no version_info, doesn't update resources.assets, and the game's own version can't be read.", .{path}),
        error.SamePackageTwice => ctx.events.say(.failure, "{s} was given twice.", .{path}),
        error.SourcePreflightFailed => ctx.events.say(.failure, "{s} can't tell which version it leads to, because the game's resources.assets isn't the one it expects. The package may be for another version, or the game files may be damaged; `ZZZPSTools verify` checks them.", .{path}),
        else => {
            ctx.events.say(.failure, "Can't read {s} as an update package.", .{path});
            // `report` notes the error behind its message itself.
            words.report(ctx.events, err);
            return;
        },
    }
    ctx.events.note("error behind that message: {s}", .{@errorName(err)});
}

/// The log lines for what the packages hold and which version they lead to.
fn logPackages(ctx: Context, summary: zift.PackagesSummary, from: ?[]const u8) void {
    for (summary.packages) |info| {
        ctx.events.note("package {s}: {d} bytes, {s}, {d} patches, {d} full files, {d} deletions ({d} not in the game)", .{
            info.path,
            info.size,
            switch (info.kind) {
                .zip => "zip",
                .tar_zstd => "tar.zst",
            },
            info.patches,
            info.full_files,
            info.deletions,
            info.absent_deletions,
        });
    }
    ctx.events.note("package versions: {s} -> {s} (from {s})", .{
        from orelse "unknown",
        summary.target_version,
        switch (summary.version_from) {
            .version_info => "version_info",
            .resources_assets => "resources.assets",
            // No package states or changes it: the game's own version, left as it is.
            .unchanged => "unchanged",
        },
    });
    for (summary.packages) |info| {
        for (info.misfits) |misfit| {
            const kind = if (misfit.voice) "voice" else "game";
            if (misfit.found_size) |found|
                ctx.events.note("package misfit ({s}): {s}: expected {d} bytes, found {d}", .{ kind, misfit.path, misfit.expected_size, found })
            else
                ctx.events.note("package misfit ({s}): {s}: expected {d} bytes, found missing", .{ kind, misfit.path, misfit.expected_size });
        }
    }
}

/// Whether the packages start where the game is (as far as they say) and end at `to`, when given.
/// When not, says so. Only the first package starts from the game; a later one starts from what
/// the ones before it leave.
fn versionsFit(ctx: Context, summary: zift.PackagesSummary, from: ?[]const u8, to: ?[]const u8) bool {
    const several = summary.packages.len > 1;
    if (from) |start| {
        if (summary.packages[0].source_version) |source| {
            if (!game.sameVersion(source, start)) {
                if (several)
                    ctx.events.say(.failure, "The first package updates {s}, but the game is {s}.", .{ source, start })
                else
                    ctx.events.say(.failure, "That package updates {s} -> {s}, but the game is {s}.", .{ source, summary.target_version, start });
                return false;
            }
        }
    }
    if (to) |wanted| {
        if (!game.sameVersion(summary.target_version, wanted)) {
            // No package states or changes the version (voice packs, say): the game keeps its own.
            if (summary.version_from == .unchanged) {
                if (several)
                    ctx.events.say(.failure, "Those packages don't change the game's version (it stays {s}), so they can't update the game to {s}.", .{ summary.target_version, wanted })
                else
                    ctx.events.say(.failure, "That package doesn't change the game's version (it stays {s}), so it can't update the game to {s}.", .{ summary.target_version, wanted });
                return false;
            }
            if (several)
                ctx.events.say(.failure, "Those packages update the game to {s}, not {s}.", .{ summary.target_version, wanted })
            else
                ctx.events.say(.failure, "That package updates the game to {s}, not {s}.", .{ summary.target_version, wanted });
            return false;
        }
    }
    return true;
}

/// How many game files, or voice-pack files, the packages don't fit.
fn misfitCount(summary: zift.PackagesSummary, voice: bool) usize {
    var count: usize = 0;
    for (summary.packages) |info| {
        for (info.misfits) |misfit| {
            if (misfit.voice == voice) count += 1;
        }
    }
    return count;
}

const shown_rows = steps.shown_rows;

/// The first three game files (or voice-pack files) that don't fit, a row each, and how many more.
fn sayMisfits(ctx: Context, summary: zift.PackagesSummary, voice: bool) void {
    var shown: usize = 0;
    for (summary.packages) |info| {
        for (info.misfits) |misfit| {
            if (misfit.voice != voice) continue;
            shown += 1;
            if (shown > shown_rows) continue;
            if (misfit.found_size) |found|
                ctx.events.say(.info, "{s}: expected {d} bytes, found {d}.", .{ misfit.path, misfit.expected_size, found })
            else
                ctx.events.say(.info, "{s}: missing.", .{misfit.path});
        }
    }
    if (shown > shown_rows) ctx.events.say(.info, "…and {d} more (all are in ZZZPSTools.log).", .{shown - shown_rows});
}

/// Refuses (`error.Reported`) when a game file doesn't fit or there's too little room, and asks
/// about voice-pack files that don't. Returns whether the player agreed to leave those as they are.
fn packagesFit(ctx: Context, folder: []const u8, summary: zift.PackagesSummary) !bool {
    const several = summary.packages.len > 1;
    const game_files = misfitCount(summary, false);
    if (game_files != 0) {
        ctx.events.say(.failure, "{s} the game: {d} {s} what it expects.", .{
            if (several) "These packages don't fit" else "This package doesn't fit",
            game_files,
            if (game_files == 1) "game file isn't" else "game files aren't",
        });
        sayMisfits(ctx, summary, false);
        ctx.events.say(.info, "Nothing was changed. The package may be for another version, or the game files may be damaged; `ZZZPSTools verify` checks them.", .{});
        return error.Reported;
    }

    const voice_files = misfitCount(summary, true);
    if (voice_files != 0) {
        ctx.events.say(.warning, "{d} voice-pack {s} match {s}:", .{
            voice_files,
            if (voice_files == 1) "file doesn't" else "files don't",
            if (several) "these packages" else "this package",
        });
        sayMisfits(ctx, summary, true);
        if (!try ctx.events.prompter.yesNo("Continue without them? They stay as they are.", true)) return error.Aborted;
    }

    const free = ctx.free_space(ctx.io, folder) catch null;
    if (free) |available|
        ctx.events.note("package space: {d} bytes needed, {d} free", .{ summary.space_required, available })
    else
        ctx.events.note("package space: {d} bytes needed, free space unknown", .{summary.space_required});
    if (free) |available| {
        if (available < summary.space_required) {
            var needed_buffer: [32]u8 = undefined;
            var free_buffer: [32]u8 = undefined;
            const drive = std.fs.path.diskDesignator(folder);
            ctx.events.say(.failure, "Not enough free space on {s} to update the game: it needs {s}, and {s} is free. Free up space and run it again.", .{
                if (drive.len != 0) drive else folder,
                words.size(&needed_buffer, summary.space_required),
                words.size(&free_buffer, available),
            });
            return error.Reported;
        }
    }
    return voice_files != 0;
}

/// Applies the update files `checkClient` (or `update`) accepted, and returns how many of them
/// were applied, counted from the first: all, unless a later package was left out (see
/// `explainStoppedPackages`). Only call it once both builds have worked: an update can't be undone.
pub fn applyUpdate(ctx: Context, folder: []const u8, selection: catalog.Entry, files: UpdateFiles, keep: ?Keep) !usize {
    ctx.events.hint(.changing);
    switch (files) {
        .ziffs => |ziffs| return applyZiffs(ctx, folder, selection, ziffs, keep),
        .packages => |packages| return applyPackageFiles(ctx, folder, selection, packages),
    }
}

/// How `update` keeps the record of an update in steps (spec 3.8). `setup` keeps none: it works
/// from the game's real version, and its later answers only apply at its end.
pub const Keep = struct {
    root: std.Io.Dir,
    current: *state_mod.State,
    picked: bool,
    /// This carries on an update in steps that stopped.
    carrying: bool = false,
};

/// How to carry on after a stop between steps.
fn carryOnWords(keep: ?Keep) []const u8 {
    return if (keep != null) "Run `ZZZPSTools update` to carry on." else "Run `ZZZPSTools setup` again to carry on.";
}

/// Says step `done` is finished and where the game is, why the next one didn't run, and how to
/// carry on (spec 3.8).
fn sayStepDone(ctx: Context, done: usize, ziffs: []const Ziff, keep: ?Keep, err: anyerror) void {
    ctx.events.say(.info, "Step {d} of {d} is done: the game is now {s}.", .{ done, ziffs.len, ziffs[done - 1].to });
    sayStopped(ctx, err);
    ctx.events.say(.info, "{s} The game can't connect until then.", .{carryOnWords(keep)});
}

/// Applies `.ziff` files that connect and that `steps.checkAll` accepted, in order (spec 3.7). The
/// pre-update menu is asked before the first, and its answers hold for the rest. Back up copies
/// the game once, before the first. Ctrl+C is noticed between files, and after each one the game
/// has to report that file's version. With `keep`, an update of several steps is recorded before
/// each one, so a stop can be carried on.
fn applyZiffs(ctx: Context, folder: []const u8, selection: catalog.Entry, ziffs: []const Ziff, keep: ?Keep) !usize {
    var chosen: zift.ApplyOptions = .{};
    for (ziffs, 0..) |ziff, index| {
        const first = index == 0;
        if (keep) |kept| if (ziffs.len > 1 or kept.current.stepped != null) {
            kept.current.stepped = .{ .selection = selection, .picked = kept.picked, .from = ziff.from, .to = ziff.to };
            try state_mod.save(ctx.io, kept.root, kept.current.*);
        };
        if (ziffs.len > 1) ctx.events.say(.info, "Step {d} of {d}: {s} -> {s}", .{ index + 1, ziffs.len, ziff.from, ziff.to });
        const step: ?[]const u8 = if (ziffs.len > 1) try std.fmt.allocPrint(ctx.allocator, "Step {d} of {d}", .{ index + 1, ziffs.len }) else null;
        applyZiff(ctx, folder, ziff, if (first) null else chosen, if (first) &chosen else null, step) catch |err| {
            // A file that never got going leaves the game whole, where the last one left it.
            if ((zift.unfinishedUpdateKind(ctx.io, folder) catch null) != null) return err;
            if (!first) {
                sayStepDone(ctx, index, ziffs, keep, err);
                return error.Reported;
            }
            if (keep) |kept| if (kept.carrying) {
                sayStopped(ctx, err);
                ctx.events.say(.info, "The game is still {s}. {s} The game can't connect until then.", .{ ziff.from, carryOnWords(keep) });
                return error.Reported;
            };
            return err;
        };
        if (ziffs.len > 1) ctx.events.note("Step {d} of {d} finished.", .{ index + 1, ziffs.len });
        if (index + 1 == ziffs.len) break;
        checkStop() catch |err| {
            sayStepDone(ctx, index + 1, ziffs, keep, err);
            return error.Reported;
        };
        const reported = try clientVersion(ctx, folder);
        if (!steps.sameStep(ziff.to, reported)) {
            ctx.events.say(.failure, "After the update the game reports {s}, not {s}.", .{ reported, ziff.to });
            return error.Reported;
        }
    }
    _ = try checkUpdated(ctx, folder, selection);
    var left: std.ArrayList([]const u8) = .empty;
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    for (ziffs) |ziff| for (ziff.leave) |path| {
        if (!(try seen.getOrPut(ctx.allocator, path)).found_existing) try left.append(ctx.allocator, path);
    };
    // Carrying on, the steps before the stop may have left others: the whole update counts.
    if (keep) |kept| if (kept.carrying) for (zift.ziffLeftFiles(ctx.allocator, ctx.io, folder) catch &.{}) |path| {
        if (!(try seen.getOrPut(ctx.allocator, path)).found_existing) try left.append(ctx.allocator, path);
    };
    if (left.items.len != 0) {
        ctx.events.say(.warning, "Left as they were: {d} {s}.", .{ left.items.len, if (left.items.len == 1) "file" else "files" });
        steps.sayRows(stepsContext(ctx), left.items);
    }
    return ziffs.len;
}

/// Applies one `.ziff`, giving shared files their own copy and leaving the files the player agreed
/// to leave. With `options`, those are used and nothing is asked; without, Zift's pre-update menu
/// is asked, and `chosen` gets its answers. If it stops once it has started changing files, the
/// same `.ziff` finishes it, and the player is told so, naming `step` when there are several.
fn applyZiff(ctx: Context, folder: []const u8, update: Ziff, options: ?zift.ApplyOptions, chosen: ?*zift.ApplyOptions, step: ?[]const u8) !void {
    zift.applyDelta(ctx.allocator, ctx.io, .{
        .delta_path = update.path,
        .directory_path = folder,
        .options = options,
        .assume_yes = options != null,
        .prompter = ctx.events.prompter,
        .out = ctx.events.zift_out,
        .copy_shared = update.copy_shared,
        .leave = update.leave,
        .chosen = chosen,
    }) catch |err| {
        if (try unfinishedAfter(ctx, folder, err) != .ziff) return err;
        if (step) |name| ctx.events.say(.failure, "{s} stopped part-way.", .{name});
        // Zift listed what went wrong; running it again only helps once that's fixed.
        if (err == error.CompletedWithErrors) {
            ctx.events.say(.failure, "The update stopped on the problems listed above.", .{});
            ctx.events.say(.info, "Fix them first (for example free some space, or let antivirus software allow the game folder), then run the same command again: it carries on where it stopped. Until then the game can't start.", .{});
            return error.Reported;
        }
        sayStopped(ctx, err);
        ctx.events.say(.info, "To finish it, run the same command again with the same .ziff file: it carries on where it stopped. Until then the game can't start.", .{});
        return error.Reported;
    };
}

/// Which kind of update of the game in `folder` the error `err` left stopped part-way, if any.
/// When the record of a package update in progress can't be read, nobody can tell how far it
/// got: what stopped the update is said, then that, and it's `error.Reported`. Any other
/// trouble looking is no news: the update's own error is what matters then.
fn unfinishedAfter(ctx: Context, folder: []const u8, err: anyerror) !?zift.UnfinishedKind {
    return zift.unfinishedUpdateKind(ctx.io, folder) catch |check| {
        if (check == error.OutOfMemory or check == error.Canceled) return check;
        if (check != error.InvalidPackageMarker) return null;
        if (check != err) sayStopped(ctx, err);
        words.report(ctx.events, check);
        return error.Reported;
    };
}

/// Says what stopped an update part-way: Ctrl+C, or the error in plain words (nothing for
/// `error.Reported`, which was explained already).
fn sayStopped(ctx: Context, err: anyerror) void {
    if (err == error.Interrupted) ctx.events.say(.warning, "Stopped by Ctrl+C part-way through updating the game.", .{}) else words.report(ctx.events, err);
}

/// Applies hdiff packages that `checkPackages` accepted, through Zift's pre-update menu (one for
/// all of them), and returns how many were applied. When it stops, the player is told what the
/// game is left as, and how to go on.
fn applyPackageFiles(ctx: Context, folder: []const u8, selection: catalog.Entry, packages: Packages) !usize {
    std.debug.assert(packages.paths.len != 0);
    const started = std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds();
    var applied: usize = 0;
    var stopped_by: ?anyerror = null;
    const result = zift.applyPackages(ctx.allocator, ctx.io, .{
        .package_paths = packages.paths,
        .directory_path = folder,
        .options = null,
        .skip_voice_misfits = packages.skip_voice,
        .applied = &applied,
        .prompter = ctx.events.prompter,
        .out = ctx.events.zift_out,
    }) catch |err| failed: {
        stopped_by = err;
        break :failed zift.PackageResult{};
    };
    noteTook(ctx, "applying the packages", started);
    // Comes back only when the update stands anyway.
    if (stopped_by) |err| try explainStoppedPackages(ctx, folder, selection.client_version, packages.paths, applied, err);
    // First, so the backups are named even when the game doesn't report the wanted version: they
    // are the only way back from an update that can't be undone.
    try reportPackageResult(ctx, result);
    const version = try checkUpdated(ctx, folder, selection);
    ctx.events.say(.info, "The game is now {s}.", .{version});
    return applied;
}

/// Explains why `zift.applyPackages` stopped, after it had applied `applied` of `paths`, and
/// returns the error the caller returns: `error.Reported` once it's explained. It returns normally
/// when the game reports `wanted` after some packages were applied, so the build can be saved:
/// every package applied and only the steps after it (clean, check, deleting the packages) failed,
/// or packages left that don't change the version (a voice package, say).
///
/// - A swap cut short (`unfinishedUpdateKind`): the game is half updated until the same packages
///   finish it. When Zift explained already (`error.Reported`), it also said what to do: the same
///   package files, or the game installed again when the built files are gone. Then nothing here
///   may say otherwise, but how to get out when it can't be finished is said (`game.repair_hint`).
/// - Nothing applied: the game is as it was, which is said, unless it was a no to "Start the
///   update?" ("Cancelled." says enough); the error is returned as it is.
/// - Some packages applied, some not: the game has moved forward. When it reports `wanted`
///   already, setup wouldn't ask for the rest again, so `ZZZPSTools update` with them applies
///   them; otherwise running setup again with them does.
fn explainStoppedPackages(ctx: Context, folder: []const u8, wanted: []const u8, paths: []const []const u8, applied: usize, err: anyerror) !void {
    if (err == error.OutOfMemory or err == error.Canceled) return err;
    if (err == error.Aborted and applied == 0) return err;
    const unfinished = try unfinishedAfter(ctx, folder, err);
    if (unfinished == .package) {
        sayStopped(ctx, err);
        if (err == error.Reported)
            ctx.events.say(.info, "Until the update is finished the game can't start. Follow the advice above.", .{})
        else
            ctx.events.say(.info, "To finish it, run the same command again with the same package files: it carries on where it stopped. Until then the game can't start.", .{});
        ctx.events.say(.info, "{s}", .{game.repair_hint});
        return error.Reported;
    }
    if (applied == 0) {
        // Stopped before any swap: Zift changed nothing (spec 3.6).
        ctx.events.say(.info, "Nothing in the game was changed; run the same command again to start over.", .{});
        return err;
    }
    const reached = reports(ctx, folder, wanted);
    if (applied < paths.len) {
        const left = paths[applied..];
        if (reached) {
            const one = left.len == 1;
            ctx.events.say(.warning, "{s} {s} applied. To apply {s}, run `ZZZPSTools update {s}`.", .{ try fileNames(ctx, left), if (one) "wasn't" else "weren't", if (one) "it" else "them", try commandPaths(ctx, left) });
            return;
        }
        ctx.events.say(.failure, "The game was updated with {s}, but not with {s}.", .{ try fileNames(ctx, paths[0..applied]), try fileNames(ctx, left) });
        ctx.events.say(.info, "To finish, run `ZZZPSTools setup` again and give it the packages still to apply.", .{});
        return error.Reported;
    }
    if (reached) {
        ctx.events.say(.warning, "The game was updated, but the steps after the update (clean, check, deleting the package) didn't finish.", .{});
        words.report(ctx.events, err);
        return;
    }
    return err;
}

/// Whether the game in `folder` reports the client version `wanted`. One whose version can't be
/// read doesn't.
fn reports(ctx: Context, folder: []const u8, wanted: []const u8) bool {
    const identity = zift.detectIdentity(ctx.allocator, ctx.io, folder) catch return false;
    const found = identity orelse return false;
    return std.mem.eql(u8, found.version, wanted);
}

/// `paths` as they're typed after a command: separated by spaces, each in quotes when it has one.
fn commandPaths(ctx: Context, paths: []const []const u8) ![]const u8 {
    var line: std.Io.Writer.Allocating = .init(ctx.allocator);
    for (paths, 0..) |path, index| {
        if (index != 0) try line.writer.writeByte(' ');
        if (std.mem.indexOfScalar(u8, path, ' ') != null)
            try line.writer.print("\"{s}\"", .{path})
        else
            try line.writer.writeAll(path);
    }
    return line.written();
}

/// The names of the files at `paths`, separated by ", ".
pub fn fileNames(ctx: Context, paths: []const []const u8) ![]const u8 {
    var names: std.Io.Writer.Allocating = .init(ctx.allocator);
    for (paths, 0..) |path, index| {
        if (index != 0) try names.writer.writeAll(", ");
        try names.writer.writeAll(std.fs.path.basename(path));
    }
    return names.written();
}

/// Tells what applying packages did besides updating the game: a swap that was cut short and has
/// been finished, voice-pack files that were left as they were, backups, a stop by Ctrl+C once the
/// game was updated, and problems the check found. The log gets the details.
fn reportPackageResult(ctx: Context, result: zift.PackageResult) !void {
    const events = ctx.events;
    if (result.finished_cut_short) events.say(.info, "Finished the update that was cut short.", .{});
    const voice_files = result.skipped_voice.len;
    if (voice_files != 0) {
        events.say(.warning, "{d} voice-pack {s} left as {s}:", .{
            voice_files,
            if (voice_files == 1) "file was" else "files were",
            if (voice_files == 1) "it was" else "they were",
        });
        for (result.skipped_voice, 0..) |path, index| {
            events.note("voice-pack file left as it was: {s}", .{path});
            if (index < shown_rows) events.say(.info, "{s}", .{path});
        }
        if (voice_files > shown_rows) events.say(.info, "…and {d} more (all are in ZZZPSTools.log).", .{voice_files - shown_rows});
    }
    for (result.backups) |path| {
        events.say(.info, "The files this update replaced are backed up in {s}.", .{path});
        if (std.Io.Dir.cwd().statFile(ctx.io, path, .{})) |stat| {
            events.note("backup {s}: {d} bytes", .{ path, stat.size });
        } else |err| {
            if (err == error.Canceled) return err;
            events.note("backup {s}: size unknown", .{path});
        }
    }
    if (result.stopped_after_swap) events.say(.warning, "Stopped by Ctrl+C after the game files were updated, so the steps after it (clean, check, deleting the package) were skipped.", .{});
    if (result.check_problems != 0) {
        events.say(.warning, "The check found {d} {s} with the game files (listed above). The update itself is complete; `ZZZPSTools verify` checks again.", .{
            result.check_problems,
            if (result.check_problems == 1) "problem" else "problems",
        });
    }
    events.note("packages deleted after the update: {d}", .{result.deleted_packages});
}

/// Logs how long `what` took since `started`, a reading of the awake clock in milliseconds.
fn noteTook(ctx: Context, what: []const u8, started: i64) void {
    const took = @max(0, std.Io.Timestamp.now(ctx.io, .awake).toMilliseconds() - started);
    ctx.events.note("{s} took {d}.{d} s", .{ what, @divTrunc(took, 1000), @divTrunc(@rem(took, 1000), 100) });
}

/// After the update: the game must report the client version `selection` is for, and the exe its
/// patch starts must be there. Returns the version the game reports.
fn checkUpdated(ctx: Context, folder: []const u8, selection: catalog.Entry) ![]const u8 {
    const wanted = selection.client_version;
    const updated = try clientVersion(ctx, folder);
    if (!std.mem.eql(u8, updated, wanted)) {
        ctx.events.say(.failure, "After the update the game reports {s}, not {s}.", .{ updated, wanted });
        return error.Reported;
    }
    try checkExe(ctx, folder, selection);
    return updated;
}

fn checkExe(ctx: Context, folder: []const u8, selection: catalog.Entry) !void {
    const exe = try std.fs.path.join(ctx.allocator, &.{ folder, selection.exe_name });
    _ = std.Io.Dir.cwd().statFile(ctx.io, exe, .{}) catch {
        ctx.events.say(.failure, "This version starts {s}, which isn't in the game folder.", .{selection.exe_name});
        return error.Reported;
    };
}

/// The client version of the game in `folder`. `error.Reported`, explained, when it can't be told.
pub fn clientVersion(ctx: Context, folder: []const u8) ![]const u8 {
    const identity = try zift.detectIdentity(ctx.allocator, ctx.io, folder);
    if (identity) |found| if (found.version.len != 0) return found.version;
    ctx.events.say(.failure, "Can't tell which version the game in {s} is.", .{folder});
    ctx.events.say(.info, "Check that the game files are complete, for example with `ZZZPSTools verify`.", .{});
    return error.Reported;
}

fn needUpdate(ctx: Context, likely: []const []const u8, from: []const u8, to: []const u8) error{Reported} {
    if (likely.len == 2) {
        ctx.events.say(.failure, "Setup needs the update {s} -> {s} (a .ziff file or an hdiff package). Get it, then run setup again.", .{ from, to });
    } else if (likely.len > 2) {
        const named = joinSteps(ctx.allocator, likely) catch from;
        ctx.events.say(.failure, "Setup needs the update files {s} (.ziff files or hdiff packages). Get them, then run setup again.", .{named});
    } else {
        ctx.events.say(.failure, "Setup needs update files from {s} up to {s} (.ziff files or hdiff packages). Get them, then run setup again.", .{ from, to });
    }
    return error.Reported;
}

/// Copies `data/Persistent` to `backups/Persistent-<date>/`, when there is one.
pub fn backupSaves(ctx: Context, root: std.Io.Dir) !void {
    var data = root.openDir(ctx.io, "data", .{}) catch |err| switch (err) {
        error.FileNotFound => return,
        else => |e| return e,
    };
    defer data.close(ctx.io);
    var backups = try root.createDirPathOpen(ctx.io, "backups", .{});
    defer backups.close(ctx.io);
    var buffer: [19]u8 = undefined;
    if (try players.backupPersistent(ctx.allocator, ctx.io, data, backups, players.stamp(&buffer, ctx.now))) |name|
        ctx.events.say(.info, "Saves backed up to backups\\{s}.", .{name});
}

/// Whether getting `selection` ready downloads or builds anything: always when its build isn't
/// `finished`; otherwise only when the server's Zig or source is missing.
fn needsWork(ctx: Context, selection: catalog.Entry, finished: bool) !bool {
    if (!finished) return true;
    _ = std.Io.Dir.cwd().statFile(ctx.io, try ctx.layout.zigExe(ctx.allocator, selection.server.zig), .{}) catch return true;
    return try ctx.layout.foundSource(ctx.allocator, ctx.io, hosts.serverRepo(selection.source).name, selection.server.branch, selection.server.commit) == null;
}

fn checkSpace(ctx: Context) !void {
    const free = (ctx.free_space(ctx.io, ctx.layout.root) catch null) orelse return;
    if (free >= needed_space) return;
    var needed_buffer: [32]u8 = undefined;
    var free_buffer: [32]u8 = undefined;
    ctx.events.say(.failure, "Not enough space on {s}. Zig, the sources and the builds need about {s}; {s} is free.", .{
        std.fs.path.diskDesignator(ctx.layout.root),
        words.size(&needed_buffer, needed_space),
        words.size(&free_buffer, free),
    });
    return error.Reported;
}

/// Makes sure a folder in `sources/` holds the source at `part.commit`: one already there under
/// any branch's name (`Layout.foundSource`), else `sources/<folder>/` unpacked from a
/// `<folder>.zip` kept from before while it has the SHA-256 recorded for it, otherwise fetched
/// with git, which records nothing (spec: git sources). A `.zip` that doesn't match is dropped.
fn fetchSource(ctx: Context, repo: hosts.Repo, part: catalog.Part, archives: *std.ArrayList(state_mod.FileHash)) ![]const u8 {
    const io = ctx.io;
    const cwd = std.Io.Dir.cwd();
    if (try ctx.layout.foundSource(ctx.allocator, io, repo.name, part.branch, part.commit)) |found| return found;
    const name = try layout_mod.sourceFolder(ctx.allocator, repo.name, part.branch, part.commit);
    const dir = try ctx.layout.path(ctx.allocator, &.{ "sources", name });
    const zip = try std.fmt.allocPrint(ctx.allocator, "{s}.zip", .{dir});
    // Such as what's left of a checkout cut short.
    try cwd.deleteTree(io, dir);
    try cwd.createDirPath(io, std.fs.path.dirname(dir).?);

    const recorded: ?usize = for (archives.items, 0..) |archive, index| {
        if (std.mem.eql(u8, archive.name, name)) break index;
    } else null;
    // An archive kept from before is reused when it still has the SHA-256 recorded for it.
    const cached = blk: {
        const index = recorded orelse break :blk false;
        const actual = net_mod.sha256File(io, zip) catch break :blk false;
        break :blk std.mem.eql(u8, &actual, archives.items[index].sha256);
    };
    const short = part.commit[0..@min(12, part.commit.len)];
    if (cached) {
        try zift.extractArchive(ctx.allocator, io, .{ .archive_path = zip, .destination = dir, .out = ctx.events.zift_out });
    } else {
        if (recorded) |index| _ = archives.orderedRemove(index);
        // Such as the sign-in page git.xeondev.com sent instead of an archive.
        cwd.deleteFile(io, zip) catch {};
        ctx.events.say(.info, "Downloading the {s} source ({s}, commit {s})...", .{ repo.name, part.branch, short });
        var unwritten: []const u8 = "";
        ctx.net.fetchGit(ctx.allocator, io, .{
            .repo_url = try hosts.gitUrl(ctx.allocator, repo),
            .commit = part.commit,
            .dest = dir,
            .events = ctx.events,
            .label = name,
            .unwritten = &unwritten,
        }) catch |err| switch (err) {
            error.SourceFileNotWritten => {
                ctx.events.say(.failure, "Couldn't write the {s} source into sources\\{s}: {s} couldn't be created. Antivirus software may have blocked it. Check its quarantine or protection history, then try again.", .{ repo.name, name, unwritten });
                return error.Reported;
            },
            else => |e| return e,
        };
    }
    _ = cwd.statFile(io, try std.fs.path.join(ctx.allocator, &.{ dir, "build.zig" }), .{}) catch {
        cwd.deleteTree(io, dir) catch {};
        ctx.events.say(.failure, "The {s} source ({s}, commit {s}) has no build.zig, so ZZZPSTools can't build it. Pick another version or commit.", .{ repo.name, part.branch, short });
        return error.Reported;
    };
    return dir;
}

/// Builds the server and the patch into `builds/<folder>/`, replacing whatever an unfinished build left.
fn buildBoth(ctx: Context, folder: []const u8, server_zig: []const u8, patch_zig: []const u8, server_dir: []const u8, patch_dir: []const u8) !void {
    const io = ctx.io;
    const cwd = std.Io.Dir.cwd();
    const build_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", folder });
    try cwd.deleteTree(io, build_dir);
    try cwd.createDirPath(io, build_dir);
    const log_path = try std.fs.path.join(ctx.allocator, &.{ build_dir, "build.log" });
    var log_file = try cwd.createFile(io, log_path, .{});
    defer log_file.close(io);
    var log_buffer: [4096]u8 = undefined;
    var log = log_file.writer(io, &log_buffer);
    const zig_cache = try ctx.layout.zigCache(ctx.allocator);
    const jobs = [_]struct { builder.Kind, []const u8, []const u8 }{
        .{ .server, server_zig, server_dir },
        .{ .patch, patch_zig, patch_dir },
    };
    for (jobs) |job| {
        ctx.events.say(.info, "Building the {t}. This can take a few minutes...", .{job[0]});
        var missing: []const u8 = "";
        builder.build(ctx.allocator, io, ctx.runner, .{
            .kind = job[0],
            .zig_exe = job[1],
            .zig_cache = zig_cache,
            .source_dir = job[2],
            .out_dir = try std.fs.path.join(ctx.allocator, &.{ build_dir, @tagName(job[0]) }),
            .log = &log.interface,
            .missing = &missing,
        }) catch |err| switch (err) {
            // Ctrl+C reaches the build too, which then fails.
            error.BuildFailed => return if (zift.stopRequested()) error.Interrupted else refuseBuild(ctx, job[0], log_path),
            error.BuildOutputMissing => return game.explainAntivirus(ctx.events, try std.fs.path.join(ctx.allocator, &.{ job[2], "zig-out", "bin" }), ctx.layout.root, missing),
            else => |e| return e,
        };
    }
}

/// Whether `build_dir` holds every program both builds make.
pub fn buildComplete(ctx: Context, build_dir: []const u8) !bool {
    for ([_]builder.Kind{ .server, .patch }) |kind| {
        for (builder.outputs(kind)) |name| {
            const path = try std.fs.path.join(ctx.allocator, &.{ build_dir, @tagName(kind), name });
            _ = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
        }
    }
    return true;
}

fn refuseBuild(ctx: Context, kind: builder.Kind, log_path: []const u8) error{Reported} {
    const log = std.Io.Dir.cwd().readFileAlloc(ctx.io, log_path, ctx.allocator, .limited(64 * 1024 * 1024)) catch "";
    ctx.events.hint(.{ .file = .{ .label = "Open build log", .path = log_path } });
    ctx.events.say(.failure, "The {t} didn't build, so nothing was changed: what was installed before is still installed.", .{kind});
    ctx.events.say(.info, "The end of the build log:\n{s}", .{builder.lastLines(log, 20)});
    ctx.events.say(.info, "Full build log: {s}", .{log_path});
    return error.Reported;
}

/// A source by its repo's name and commit: its folder may be named with any branch.
const SourceId = struct { name: []const u8, commit: []const u8 };

/// The sources the active and previous builds came from.
fn keptSources(ctx: Context, current: state_mod.State) ![]const SourceId {
    var kept: std.ArrayList(SourceId) = .empty;
    for ([_]?state_mod.Build{ current.active, current.previous }) |maybe| {
        const build = maybe orelse continue;
        const s = build.selection;
        try kept.append(ctx.allocator, .{ .name = hosts.serverRepo(s.source).name, .commit = s.server.commit });
        try kept.append(ctx.allocator, .{ .name = hosts.patchRepo(s.source).name, .commit = s.patch.commit });
    }
    return kept.items;
}

/// Whether `folder`, a source folder's name (or a kept archive's, without `.zip`), holds one of `kept`.
fn keptSource(kept: []const SourceId, folder: []const u8) bool {
    for (kept) |source| if (layout_mod.isSourceFolder(folder, source.name, source.commit)) return true;
    return false;
}

fn contains(names: []const []const u8, name: []const u8) bool {
    for (names) |kept| if (std.mem.eql(u8, kept, name)) return true;
    return false;
}

fn keptArchives(ctx: Context, current: state_mod.State, archives: []const state_mod.FileHash) ![]const state_mod.FileHash {
    const kept = try keptSources(ctx, current);
    var result: std.ArrayList(state_mod.FileHash) = .empty;
    for (archives) |archive| if (keptSource(kept, archive.name)) try result.append(ctx.allocator, archive);
    return result.items;
}

/// Removes builds other than the active and previous ones, and sources neither uses.
/// A folder that can't be removed only gets a warning.
fn prune(ctx: Context, root: std.Io.Dir, current: state_mod.State) void {
    var builds_kept: [2][]const u8 = undefined;
    var builds_count: usize = 0;
    for ([_]?state_mod.Build{ current.active, current.previous }) |maybe| {
        const build = maybe orelse continue;
        builds_kept[builds_count] = build.folder;
        builds_count += 1;
    }
    const sources_kept = keptSources(ctx, current) catch return;
    for ([_][]const u8{ "builds", "sources" }) |parent| {
        var dir = root.openDir(ctx.io, parent, .{ .iterate = true }) catch continue;
        defer dir.close(ctx.io);
        var stale: std.ArrayList([]const u8) = .empty;
        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |entry| {
            const base = if (std.mem.endsWith(u8, entry.name, ".zip")) entry.name[0 .. entry.name.len - 4] else entry.name;
            const keep = if (std.mem.eql(u8, parent, "builds")) contains(builds_kept[0..builds_count], base) else keptSource(sources_kept, base);
            if (!keep) stale.append(ctx.allocator, ctx.allocator.dupe(u8, entry.name) catch continue) catch continue;
        }
        for (stale.items) |name| dir.deleteTree(ctx.io, name) catch {
            ctx.events.say(.warning, "Couldn't remove the old {s}\\{s}. You can delete it yourself.", .{ parent, name });
        };
    }
}

const logger_mod = @import("logger.zig");
const testing = @import("testing.zig");
const Recorder = @import("events.zig").Recorder;
const liveaudio = @import("liveaudio.zig");
const livecopy = @import("livecopy.zig");
const win = @import("win.zig");
const items_mod = @import("items.zig");
const savefile = @import("savefile.zig");

fn plentyOfSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return 100 * needed_space;
}

fn littleSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return 300 * 1000 * 1000;
}

/// Less room than even a pretend update package needs.
fn noRoom(_: std.Io, _: []const u8) anyerror!?u64 {
    return 10;
}

fn unknownSpace(_: std.Io, _: []const u8) anyerror!?u64 {
    return null;
}

pub const World = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    path: []const u8,
    root: []const u8,
    fake: net_mod.Fake,
    builds: testing.FakeBuilds = .{},
    system: testing.FakeSystem = .{},
    free_space: *const fn (std.Io, []const u8) anyerror!?u64 = plentyOfSpace,
    now: i64 = 1790622917,
    /// Both servers, as Setup offers them once Upstream is back; `&catalog.offered` for what ships.
    offered: []const catalog.Source = &hosts.sources,

    /// A ZZZPSTools folder with nothing installed, the pretend source repos and downloads,
    /// and room for game folders next to it. Also used by `update`'s and the other commands' tests.
    pub fn init(allocator: std.mem.Allocator) !*World {
        const io = std.testing.io;
        const self = try allocator.create(World);
        self.* = .{ .allocator = allocator, .tmp = std.testing.tmpDir(.{}), .path = undefined, .root = undefined, .fake = .{ .allocator = allocator } };
        self.path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.root = try self.at("ZZZPSTools");
        try self.tmp.dir.createDirPath(io, "ZZZPSTools");
        try self.tmp.dir.createDirPath(io, "scratch");
        try testing.addRemote(allocator, &self.fake);
        try testing.addDownloads(allocator, io, &self.fake, try self.at("scratch"));
        return self;
    }

    pub fn deinit(self: *World) void {
        self.tmp.cleanup();
    }

    /// The path of `name` next to the ZZZPSTools folder.
    pub fn at(self: *World, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.allocator, &.{ self.path, name });
    }

    pub fn context(self: *World, recorder: *Recorder) Context {
        return .{
            .allocator = self.allocator,
            .io = std.testing.io,
            .layout = .{ .root = self.root },
            .net = self.fake.net(),
            .runner = self.builds.runner(),
            .events = recorder.events(),
            .system = self.system.system(),
            .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
            .now = self.now,
            .free_space = self.free_space,
            .offered = self.offered,
        };
    }

    pub fn setup(self: *World, recorder: *Recorder) !void {
        return run(self.context(recorder));
    }

    /// Installs battle-stats CNBetaWin3.3.4 into a pretend game folder `game` that's already
    /// that version, and returns the game folder's path.
    pub fn installed(self: *World) ![]const u8 {
        const game_path = try self.at("game");
        try testing.writeGame(self.allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
        // No live audio.
        var recorder: Recorder = .init(self.allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
        try self.setup(&recorder);
        return game_path;
    }

    pub fn state(self: *World) !state_mod.State {
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, self.root, .{});
        defer root.close(std.testing.io);
        return state_mod.load(self.allocator, std.testing.io, root);
    }

    /// Marks live audio as on for `game_folder` in state.zon.
    pub fn liveAudioOn(self: *World, game_folder: []const u8) !void {
        var current = try self.state();
        current.live_audio = .{ .on = true, .live_folder = "D:\\Live", .game_folder = game_folder };
        var root = try std.Io.Dir.cwd().openDir(std.testing.io, self.root, .{});
        defer root.close(std.testing.io);
        try state_mod.save(std.testing.io, root, current);
    }

    /// Whether `name`, a path next to the ZZZPSTools folder, exists.
    pub fn exists(self: *World, name: []const u8) bool {
        _ = self.tmp.dir.statFile(std.testing.io, name, .{}) catch return false;
        return true;
    }
};

test "setup installs battle-stats into a game folder that needs one .ziff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("ZZZ 3.3.3");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const update = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4, the newest
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = try std.fmt.allocPrint(allocator, "\"{s}\"", .{game_path}) }, // dragged, so in quotes
        .{ .yes_no = true }, // I have the .ziff
        .{ .text = update },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, true, false } }, // Zift's menu: Verify only
        .{ .yes_no = true }, // Zift: Continue?
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Game folder (type it, or drag it here) []\n  = folder\n"));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst) []\n  = file .ziff\n"));
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));

    const saved = try world.state();
    const active = saved.active.?;
    try std.testing.expectEqual(catalog.Source.battlestats, active.selection.source);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", active.selection.client_version);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, game_path), saved.game.?.folder);
    try std.testing.expectEqualStrings("ZenlessZoneZeroBeta.exe", saved.game.?.exe_name);
    try std.testing.expectEqual(@as(usize, 2), saved.patch_files.len);
    try std.testing.expectEqual(@as(usize, 0), saved.source_archives.len);
    try std.testing.expectEqual(@as(usize, 3), saved.catalog.len);
    try std.testing.expectEqual(@as(usize, 3), saved.heads.len);
    try std.testing.expect(saved.previous == null);

    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(world.exists("ZZZ 3.3.3/thaumiel.dll"));
    try std.testing.expect(world.exists("ZZZ 3.3.3/remielle.exe"));
    const build_dir = try std.fmt.allocPrint(allocator, "ZZZPSTools/builds/{s}", .{active.folder});
    try std.testing.expect(world.exists(try std.fmt.allocPrint(allocator, "{s}/server/remielle-gamesv.exe", .{build_dir})));
    try std.testing.expect(world.exists(try std.fmt.allocPrint(allocator, "{s}/build.log", .{build_dir})));
    try std.testing.expect(world.exists("ZZZPSTools/toolchain/zig-0.16.0/zig.exe"));
    try std.testing.expect(world.exists("ZZZPSTools/sources/battlestats-0.1.x-111111111111/build.zig"));
    try std.testing.expect(!world.exists("ZZZPSTools/sources/battlestats-0.1.x-111111111111.zip"));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "setup finishes a .ziff update that was stopped part-way, with the same .ziff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("ZZZ 3.3.3");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const update = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .text = update }, // the same .ziff, asked for at once
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, true, false } }, // Zift's menu: Verify only
        .{ .yes_no = true }, // Zift: Continue?
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("The game's last update with a .ziff was stopped part-way. Finishing it needs the same .ziff file."));
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "a game whose version can't be read points to verify" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/ZenlessZoneZeroBeta_Data/resources.assets", .data = "damaged" });
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path } });
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("Can't tell which version the game in"));
    try std.testing.expect(recorder.saw("Check that the game files are complete, for example with `ZZZPSTools verify`."));
    try std.testing.expect(!recorder.saw("once it's available"));
}

test "setup is refused while the servers run, and while another setup runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};

    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    var during_run: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.setup(&during_run));
    try std.testing.expect(during_run.saw("The servers are running. Stop them first: press q in the window where `ZZZPSTools run` is active."));

    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .setup, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    var during_setup: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.setup(&during_setup));
    try std.testing.expect(during_setup.saw("Setup is running in another window."));
    // Nothing was asked or downloaded, and the other setup's lock is still there.
    try std.testing.expectEqual(@as(usize, 0), world.fake.requests);
    try std.testing.expect(world.exists("ZZZPSTools/run.lock"));
}

test "setup stops and names the update when there's no .ziff for the game" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.3");

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.asked("Do you have an update file from CNBetaWin3.3.3 (.ziff or hdiff package)?"));
    try std.testing.expect(recorder.saw("Setup needs update files from CNBetaWin3.3.3 up to CNBetaWin3.3.4 (.ziff files or hdiff packages). Get them, then run setup again."));
    try std.testing.expect((try world.state()).active == null);
    try std.testing.expect(!world.exists("game/thaumiel.dll"));
}

const step_server = "8888888888888888888888888888888888888888";
const step_patch = "9999999999999999999999999999999999999999";

/// A game at 3.3.3 with the list's newest at 3.3.5, the patch's and server's histories, and the
/// two files between them.
const SetupSteps = struct {
    world: *World,
    game: []const u8,
    first: []const u8,
    second: []const u8,

    fn init(allocator: std.mem.Allocator) !SetupSteps {
        const io = std.testing.io;
        const world = try World.init(allocator);
        const game_path = try world.at("ZZZ steps");
        try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
        try testing.addNewerBattlestats(allocator, &world.fake, step_server, step_patch, "CNBetaWin3.3.5");
        try testing.addPatchHistory(allocator, &world.fake, "master", &.{
            .{ .id = step_patch, .version = "CNBetaWin3.3.5" },
            .{ .id = testing.patch_commit, .version = "CNBetaWin3.3.4" },
            .{ .id = "d333000000000000000000000000000000000000", .version = "CNBetaWin3.3.3" },
        });
        try testing.addPatchHistory(allocator, &world.fake, "prod", &.{.{ .id = testing.patch_prod_commit, .version = "OSPRODWin3.2.0" }});
        try testing.addServerHistory(allocator, &world.fake, hosts.battlestats, "0.1.x", &.{
            .{ .id = step_server, .version = "CNBetaWin3.3.5" },
            .{ .id = testing.battlestats_commit, .version = "CNBetaWin3.3.4" },
        });
        const first = try world.at("zzz-3.3.3-3.3.4.ziff");
        const second = try world.at("zzz-3.3.4-3.3.5.ziff");
        try testing.writeUpdate(allocator, io, first, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
        try testing.writeUpdate(allocator, io, second, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
        return .{ .world = world, .game = game_path, .first = first, .second = second };
    }

    fn version(self: SetupSteps) ![]const u8 {
        return (try zift.detectIdentity(self.world.allocator, std.testing.io, self.game)).?.version;
    }
};

/// Server and version chosen, the game folder given, and "Do you have…" answered yes.
fn stepsStart(game_path: []const u8) [5]zift.ScriptedPrompter.Answer {
    return .{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = true } };
}

const no_extras_then_menu = [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = false }, .{ .yes_no = false }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } };

test "setup takes several steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{ .{ .text = t.first }, .{ .choose = 0 }, .{ .text = t.second } } ++ no_extras_then_menu));
    try t.world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: The game is CNBetaWin3.3.3, but this version needs CNBetaWin3.3.5."));
    try std.testing.expect(recorder.saw("info: Likely steps: CNBetaWin3.3.3 -> CNBetaWin3.3.4 -> CNBetaWin3.3.5, with a .ziff file for each."));
    try std.testing.expect(recorder.asked("Do you have the update files for this? [yes]"));
    try std.testing.expect(recorder.asked("Update file for CNBetaWin3.3.3 -> CNBetaWin3.3.4 (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.saw("success: Setup complete."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.version());
    // One build: a server and a patch.
    try std.testing.expectEqual(@as(usize, 2), t.world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try t.world.state()).active.?.selection.client_version);
}

test "one likely step keeps setup's question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    try testing.writeGame(allocator, std.testing.io, t.game, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{.{ .text = t.second }} ++ no_extras_then_menu));
    try t.world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Do you have an update file from CNBetaWin3.3.4 to CNBetaWin3.3.5 (.ziff or hdiff package)? [yes]"));
    try std.testing.expect(!recorder.saw("Likely steps"));
}

test "setup names the steps when there are no files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = t.game }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, t.world.setup(&recorder));
    try std.testing.expect(recorder.saw("Setup needs the update files CNBetaWin3.3.3 -> CNBetaWin3.3.4 -> CNBetaWin3.3.5 (.ziff files or hdiff packages). Get them, then run setup again."));
}

test "setup can stop short, and the commit becomes the pick" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{ .{ .text = t.first }, .{ .choose = 1 } } ++ no_extras_then_menu));
    try t.world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("  - Update to CNBetaWin3.3.4 only and install the server for it"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.version());
    const active = (try t.world.state()).active.?;
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", active.selection.client_version);
    try std.testing.expectEqualStrings(testing.battlestats_commit, active.selection.server.commit);
    try std.testing.expect(active.picked);
}

test "setup writes no record, and a stop says to run setup again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    var stopping: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{ .{ .text = t.first }, .{ .choose = 0 }, .{ .text = t.second } } ++ no_extras_then_menu));
    stopping.stop_on_note = "Step 1 of 2 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, t.world.setup(&stopping));
    }
    try std.testing.expect(stopping.saw("info: Step 1 of 2 is done: the game is now CNBetaWin3.3.4."));
    try std.testing.expect(stopping.saw("Run `ZZZPSTools setup` again to carry on. The game can't connect until then."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.version());
    const stopped = try t.world.state();
    try std.testing.expect(stopped.stepped == null);
    try std.testing.expect(stopped.active == null);

    // setup again goes on from where the game is.
    var again: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{.{ .text = t.second }} ++ no_extras_then_menu));
    try t.world.setup(&again);
    try std.testing.expect(again.finished());
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.version());
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try t.world.state()).active.?.selection.client_version);
}

test "a stop while setup updates another folder leaves the installed game's record alone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    const installed = try t.world.at("game");
    try testing.writeGame(allocator, std.testing.io, installed, "CNBetaWin3.3.5");
    var first_setup: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = installed }, .{ .yes_no = false }, .{ .yes_no = false } });
    try t.world.setup(&first_setup);

    var stopping: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{
        .{ .choose = 0 }, // Server
        .{ .choose = 0 }, // Version
        .{ .choose = 1 }, // Game: a folder I already have
        .{ .text = t.game },
        .{ .yes_no = true },
        .{ .text = t.first },
        .{ .choose = 0 },
        .{ .text = t.second },
    } ++ no_extras_then_menu);
    stopping.stop_on_note = "Step 1 of 2 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, t.world.setup(&stopping));
    }
    const current = try t.world.state();
    try std.testing.expect(current.stepped == null);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, std.testing.io, installed), try layout_mod.cleanPath(allocator, std.testing.io, current.game.?.folder));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, std.testing.io, installed)).?.version);
}

test "setup finishes a part-way step of several" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    try zift.testing.stopUpdatePartWay(allocator, io, t.first, t.game);

    // A file that isn't the stopped one is refused in plain words.
    var wrong_file: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = t.game }, .{ .text = t.second } });
    try std.testing.expectError(error.Reported, t.world.setup(&wrong_file));
    try std.testing.expect(wrong_file.saw("failure: That isn't the .ziff that was stopped."));

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{
        .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = t.game },
        .{ .text = t.first }, // the same .ziff, asked for at once
        .{ .choose = 0 }, // What next? I have the next file
        .{ .text = t.second },
    } ++ no_extras_then_menu);
    try t.world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!try zift.unfinishedUpdate(io, t.game));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.version());
}

test "setup remembers a file left before a stop, and doesn't patch it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try SetupSteps.init(allocator);
    defer t.world.deinit();
    const step_a = try t.world.at("a.ziff");
    const step_b = try t.world.at("b.ziff");
    const long = try testing.repeated(allocator, "voice bank line\n", 700);
    const fits = try testing.repeated(allocator, "voice bank line\n", 300);
    // An older voice file: too short for step 1, long enough for step 2, other content.
    const voice_now = try testing.repeated(allocator, "older bank line\n", 400);
    var game_dir = try std.Io.Dir.cwd().openDir(io, t.game, .{});
    defer game_dir.close(io);
    try game_dir.createDirPath(io, sound_dir ++ "/Cn");
    try game_dir.writeFile(io, .{ .sub_path = voice_file, .data = voice_now });
    try testing.writeDeltaUpdate(allocator, io, step_a, "CNBetaWin3.3.3", "CNBetaWin3.3.4", &.{.{ .path = voice_file, .old = long, .new = try std.mem.concat(allocator, u8, &.{ long, "3.3.4" }) }});
    try testing.writeDeltaUpdate(allocator, io, step_b, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = voice_file, .old = fits, .new = try std.mem.concat(allocator, u8, &.{ fits, "3.3.5" }) }});

    var stopping: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{ .{ .text = step_a }, .{ .choose = 0 }, .{ .text = step_b }, .{ .yes_no = false }, .{ .yes_no = false }, .{ .yes_no = true }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } }));
    stopping.stop_on_note = "Step 1 of 2 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, t.world.setup(&stopping));
    }

    // setup again: by size step 2 fits, but the file was left, so it's listed and left again.
    var again: Recorder = .init(allocator, &(stepsStart(t.game) ++ [_]zift.ScriptedPrompter.Answer{ .{ .text = step_b }, .{ .yes_no = false }, .{ .yes_no = false }, .{ .yes_no = true }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } }));
    try t.world.setup(&again);
    try std.testing.expect(again.finished());
    try std.testing.expect(again.asked("Update everything else and leave these files as they are? [yes]"));
    try std.testing.expect(!try zift.unfinishedUpdate(io, t.game));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.version());
    try std.testing.expectEqualStrings(voice_now, try game_dir.readFileAlloc(io, voice_file, allocator, .unlimited));
}

test "findStopped says when it can't tell, rather than blaming the file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const gone = try world.at("gone.ziff");
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, findStopped(world.context(&recorder), game_path, &.{.{ .path = gone }}, null));
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "failure: Can't tell whether {s} is the .ziff that was stopped.", .{gone})));
    try std.testing.expect(!recorder.saw("That isn't"));
}

test "setup's finish clears a record from an earlier update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    var current = try world.state();
    current.stepped = .{ .selection = current.active.?.selection, .from = "CNBetaWin3.3.1", .to = "CNBetaWin3.3.2" };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&recorder);
    try std.testing.expect((try world.state()).stepped == null);
}

test "a .ziff for other versions is refused before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const update = try world.at("old.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.2", "CNBetaWin3.3.3");

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = true }, .{ .text = update } });
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("That .ziff updates CNBetaWin3.3.2 -> CNBetaWin3.3.3, but the game is CNBetaWin3.3.3."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "a folder that isn't a game is explained, and setup can be cancelled" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try world.tmp.dir.createDirPath(std.testing.io, "Documents");

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = try world.at("Documents") }, .{ .choose = 1 } });
    try std.testing.expectError(error.Aborted, world.setup(&recorder));
    try std.testing.expect(recorder.saw("isn't a Zenless Zone Zero game folder"));
}

test "a CN Beta game for the Live version is explained, without asking for a .ziff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, // Server: Upstream remielle
        .{ .choose = 1 }, // Version: OSPRODWin3.2.0 - Live (prod)
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .choose = 1 }, // What now? Cancel setup
    });
    try std.testing.expectError(error.Aborted, world.setup(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("Live (prod) needs the official global client (OSPRODWin3.2.0), but the game in "));
    try std.testing.expect(recorder.saw("is the CN Beta client (CNBetaWin3.3.4). An update file can't turn one into the other."));
    try std.testing.expect(!recorder.asked("Do you have an update file from"));
}

test "a full-client archive is unpacked and used" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const archive = try world.at("client.zip");
    try zift.testing.writeZip(allocator, io, archive, &.{
        .{ .path = "ZZZ CNBetaWin3.3.4/ZenlessZoneZeroBeta.exe", .data = "pretend game" },
        .{ .path = "ZZZ CNBetaWin3.3.4/ZenlessZoneZeroBeta_Data/resources.assets", .data = try testing.resources(allocator, "CNBetaWin3.3.4") },
    });
    const unpacked = try world.at("Games");

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 1 }, .{ .text = archive }, .{ .text = unpacked }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Full-client archive (type it, or drag it here) []\n  = file .zip .tar.zst\n"));
    try std.testing.expect(recorder.asked("Empty or new folder to unpack it into []\n  = folder\n"));
    try std.testing.expect(world.exists("Games/ZenlessZoneZeroBeta.exe"));
    try std.testing.expect(world.exists("Games/thaumiel.dll"));
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, unpacked), (try world.state()).game.?.folder);
    // Unpacking changes the player's disk, so it's hinted before the extras step, not only at install.
    const hints = recorder.hints.written();
    const game_step = std.mem.indexOf(u8, hints, "step game\n") orelse return error.TestUnexpectedResult;
    const extras_step = std.mem.indexOf(u8, hints, "step extras\n") orelse return error.TestUnexpectedResult;
    const changing = std.mem.indexOfPos(u8, hints, game_step, "changing\n") orelse return error.TestUnexpectedResult;
    try std.testing.expect(changing < extras_step);
}

test "running setup again switches source, backs up saves, keeps the previous build, and works offline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");

    var first: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&first);
    const battlestats_build = (try world.state()).active.?.folder;

    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    data.close(io);

    // Upstream remielle, keeping the game folder (now offered first).
    var second: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } });
    try world.setup(&second);
    try std.testing.expect(second.saw("Saves backed up to backups\\Persistent-2026-09-28_19-15-17."));
    try std.testing.expect(world.exists("ZZZPSTools/backups/Persistent-2026-09-28_19-15-17/SDK/passwd"));
    const switched = try world.state();
    try std.testing.expectEqual(catalog.Source.remielle, switched.active.?.selection.source);
    try std.testing.expectEqualStrings(battlestats_build, switched.previous.?.folder);
    try std.testing.expectEqual(@as(usize, 4), world.builds.runs);

    // Back to battle-stats with no network: the saved list and the kept build are used.
    world.fake.failures = 1_000_000;
    var third: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&third);
    try std.testing.expect(third.saw("warning: Can't download the list of versions, so the saved list is used."));
    try std.testing.expect(third.saw("kept dropping."));
    try std.testing.expect(third.saw("Using the finished build"));
    try std.testing.expectEqual(@as(usize, 4), world.builds.runs);
    const back = try world.state();
    try std.testing.expectEqualStrings(battlestats_build, back.active.?.folder);
    try std.testing.expectEqual(catalog.Source.remielle, back.previous.?.selection.source);
}

test "a failed build leaves the installed version as it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    var first: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&first);
    const before = try world.state();

    world.builds.fail = .server;
    var second: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, world.setup(&second));
    try std.testing.expect(second.saw("The server didn't build, so nothing was changed"));
    try std.testing.expect(second.saw("pretend failure"));
    const after = try world.state();
    try std.testing.expectEqualStrings(before.active.?.folder, after.active.?.folder);
    try std.testing.expect(after.previous == null);
}

test "a build that fails offers its log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    world.builds.fail = .server;
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.hinted("file Open build log: "));
    const text = recorder.hints.written();
    const line = text[std.mem.indexOf(u8, text, "file Open build log: ").?..];
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, line[0 .. std.mem.indexOfScalar(u8, line, '\n') orelse line.len], "\r"), "build.log"));
}

fn testEntry(source: catalog.Source, version: []const u8, branch: []const u8) catalog.Entry {
    return .{
        .source = source,
        .client_version = version,
        .server = .{ .branch = branch, .commit = "s", .zig = "0.16.0" },
        .patch = .{ .branch = version, .commit = "p", .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    };
}

const battlestats_base = "Remielle with battle stats added. After every battle it saves the battle's report and each agent's gear, shows a summary of damage, daze and anomaly, and fills the Battles screen. Works with a combat logger and ZZZ Combat Analytics.";
const upstream_base = "The original Remielle server, by xeondev. It usually gets updates the soonest, but has the most limited feature set: no battle reports, summaries or Battles screen.";

test "with only Battle-stats offered, setup doesn't ask Server and says why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    world.offered = &catalog.offered;
    try world.fake.failWith("https://git.xeondev.com/", .{ .status = 403 }, 1000);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Server ["));
    try std.testing.expect(recorder.saw("info: Upstream remielle is unavailable for now, so Battle-stats is used."));
    const saved = try world.state();
    try std.testing.expectEqual(catalog.Source.battlestats, saved.active.?.selection.source);
    for (saved.catalog) |entry| try std.testing.expectEqual(catalog.Source.battlestats, entry.source);
    // git.xeondev.com was never asked.
    try std.testing.expectEqual(@as(usize, 1000), world.fake.scripted.items[0].times);
}

test "an install on Upstream that sets up again moves to Battle-stats without being asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    // Installed while both were offered: Upstream, CNBetaWin3.3.4, a folder I already have, no live audio.
    var upstream: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false } });
    try world.setup(&upstream);
    try std.testing.expectEqual(catalog.Source.remielle, (try world.state()).active.?.selection.source);

    world.offered = &catalog.offered;
    // Version, keep the current game folder, no live audio, no combat logger.
    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(again.finished());
    try std.testing.expect(!again.asked("Server ["));
    try std.testing.expect(again.saw("info: Upstream remielle is unavailable for now, so Battle-stats is used."));
    try std.testing.expectEqual(catalog.Source.battlestats, (try world.state()).active.?.selection.source);
}

test "the server notes follow the versions the list really has" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const mixed = try serverNotes(allocator, .{ .entries = &.{
        testEntry(.battlestats, "CNBetaWin3.4.2", "0.1.x"),
        testEntry(.remielle, "CNBetaWin3.4.2", "0.1.x"),
        testEntry(.remielle, "OSWin3.4.0", "0.1.x-3.4.0"),
        testEntry(.remielle, "CNWin3.4.0", "prod"),
    } }, &hosts.sources);
    try std.testing.expectEqualStrings("Both run the game, and both let you change characters, gear and Shiyu Defense / Deadly Assault while you play. You can switch later in Setup.", mixed.question.?);
    try std.testing.expectEqual(@as(usize, 2), mixed.choices.len);
    try std.testing.expectEqualStrings(battlestats_base ++ " One version: the newest CN Beta.", mixed.choices[0].?);
    try std.testing.expectEqualStrings(upstream_base ++ " More versions to choose from, including Live (prod), which emulates the currently available live version of ZZZ.", mixed.choices[1].?);

    const upstream_only = try serverNotes(allocator, .{ .entries = &.{testEntry(.remielle, "CNBetaWin3.4.2", "0.1.x")} }, &hosts.sources);
    try std.testing.expectEqualStrings(battlestats_base ++ " No version has a matching patch right now.", upstream_only.choices[0].?);
    try std.testing.expectEqualStrings(upstream_base ++ " One version: the newest CN Beta.", upstream_only.choices[1].?);

    const others = try serverNotes(allocator, .{ .entries = &.{
        testEntry(.battlestats, "CNWin3.4.0", "prod"),
        testEntry(.remielle, "OSWin3.4.0", "0.1.x"),
        testEntry(.remielle, "OSWin3.3.0", "0.1.x-3.3.0"),
    } }, &hosts.sources);
    try std.testing.expectEqualStrings(battlestats_base ++ " One version: Live (prod), which emulates the currently available live version of ZZZ.", others.choices[0].?);
    try std.testing.expectEqualStrings(upstream_base ++ " More versions to choose from.", others.choices[1].?);

    const odd = try serverNotes(allocator, .{ .entries = &.{testEntry(.battlestats, "OSWin3.4.0", "0.1.x")} }, &hosts.sources);
    try std.testing.expectEqualStrings(battlestats_base ++ " One version: OSWin3.4.0.", odd.choices[0].?);
}

test "setup says which first-launch step each question belongs to" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&recorder);

    const hints = recorder.hints.written();
    var at: usize = 0;
    for ([_][]const u8{ "step server\n", "notes Both run the game", "step version\n", "step game\n", "step extras\n", "step install\n", "changing\n" }) |wanted| {
        const found = std.mem.indexOfPos(u8, hints, at, wanted) orelse return error.TestUnexpectedResult;
        at = found + wanted.len;
    }
    // The terminal's questions are as they were.
    try std.testing.expect(recorder.asked("Server [Battle-stats (adds combat logs)]"));
    try std.testing.expect(recorder.asked("Version ["));
    try std.testing.expect(recorder.asked("Game ["));
}

test "a failed build leaves a game that needed a .ziff as it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const update = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    world.builds.fail = .server;

    // A .ziff can't be undone, so it's applied only once both builds have worked.
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 },                         .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path },
        .{ .yes_no = true },                      .{ .text = update },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true },
    });
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("The server didn't build, so nothing was changed"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "a build that loses a program names it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    world.builds.lose = "remielle-gamesv.exe";
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("failure: remielle-gamesv.exe disappeared from "));
    try std.testing.expect(recorder.saw("zig-out" ++ std.fs.path.sep_str ++ "bin. Antivirus software"));
    try std.testing.expect((try world.state()).active == null);
}

test "setup asks for free space only when it downloads or builds something" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    world.free_space = littleSpace;
    var short: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, world.setup(&short));
    try std.testing.expect(short.saw("Not enough space on "));
    try std.testing.expect(short.saw("Zig, the sources and the builds need about 1.0 GB; 300 MB is free."));
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);

    world.free_space = plentyOfSpace;
    var first: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&first);

    // Everything for this version is there already, so nothing is downloaded or built.
    world.free_space = littleSpace;
    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(again.saw("Setup complete."));
    try std.testing.expect(!again.saw("Not enough space"));
}

test "setup stops before anything is downloaded while Smart App Control is on" {
    // It blocks every program built on the PC: Zig's build runner first (seen on a clean
    // Windows 11 with it on), then the server and the patch.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    world.system.smart_app_control = .on;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("failure: Smart App Control is on"));
    try std.testing.expectEqual(@as(usize, 0), world.fake.requests);
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);
}

test "setup goes ahead while Smart App Control is in evaluation" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    world.system.smart_app_control = .evaluation;
    _ = try world.installed();
    try std.testing.expect((try world.state()).active != null);
}

test "setup refuses a ZZZPSTools folder whose path is too long" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: net_mod.Fake = .{ .allocator = allocator };
    var builds: testing.FakeBuilds = .{};
    var system: testing.FakeSystem = .{};
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(.{
        .allocator = allocator,
        .io = std.testing.io,
        .layout = .{ .root = try std.fmt.allocPrint(allocator, "C:\\{s}", .{&@as([120]u8, @splat('x'))}) },
        .net = fake.net(),
        .runner = builds.runner(),
        .events = recorder.events(),
        .system = system.system(),
        .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
        .now = 0,
    }));
    try std.testing.expect(recorder.saw("path is too long"));
    try std.testing.expectEqual(@as(usize, 0), fake.requests);
}

test "the folder refusal reads as before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var fake: net_mod.Fake = .{ .allocator = allocator };
    var builds: testing.FakeBuilds = .{};
    var system: testing.FakeSystem = .{};
    const note = "Move the ZZZPSTools folder somewhere shorter that you own, for example C:\\ZZZPSTools, and run it again.";

    var inside: Recorder = .init(allocator, &.{});
    var ctx: Context = .{
        .allocator = allocator,
        .io = std.testing.io,
        .layout = .{ .root = "C:\\Program Files\\ZZZPSTools" },
        .net = fake.net(),
        .runner = builds.runner(),
        .events = inside.events(),
        .system = system.system(),
        .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
        .now = 0,
    };
    try std.testing.expectEqual(error.Reported, refuseRoot(ctx, .program_files));
    try std.testing.expectEqualStrings("failure: ZZZPSTools can't work from inside Program Files, because writing there needs administrator rights.\ninfo: " ++ note ++ "\n", inside.log.written());

    const long = try std.fmt.allocPrint(allocator, "C:\\{s}", .{&@as([120]u8, @splat('x'))});
    var too_long: Recorder = .init(allocator, &.{});
    ctx.layout = .{ .root = long };
    ctx.events = too_long.events();
    try std.testing.expectEqual(error.Reported, refuseRoot(ctx, .too_long));
    const text = try std.fmt.allocPrint(allocator, "The ZZZPSTools folder's path is too long (123 characters; the limit is 120): {s}", .{long});
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(allocator, "failure: {s}\ninfo: " ++ note ++ "\n", .{text}), too_long.log.written());

    // The same two texts, for a front end that shows them itself.
    const said = try rootWords(allocator, .too_long, long);
    try std.testing.expectEqualStrings(text, said.text);
    try std.testing.expectEqualStrings(note, said.note);
}

/// The patch of the pretend catalog's CNBetaWin3.3.4 versions.
const pretend_patch: catalog.Part = .{ .branch = "master", .commit = testing.patch_commit, .zig = "0.16.0" };
const sign_in_page = "<!DOCTYPE html><html>Sign in</html>";

/// thaumiel's branches once the pretend patch commit is the head of `bricked` (its master moved on).
const patch_on_bricked =
    \\[{"name":"bricked","commit":{"id":"4444444444444444444444444444444444444444","timestamp":"2026-09-28T22:15:17+03:00"}},
    \\ {"name":"prod","commit":{"id":"5555555555555555555555555555555555555555","timestamp":"2026-09-20T10:00:00+02:00"}}]
;

test "a finished build downloads no source, so a site that's down doesn't stop setup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.fake.put(try hosts.branchesUrl(allocator, hosts.analytics_patch), patch_on_bricked);
    for ([_]hosts.Repo{ hosts.analytics_patch, hosts.battlestats }) |repo| try world.fake.failWith(try hosts.gitUrl(allocator, repo), .{ .err = error.ConnectionResetByPeer }, std.math.maxInt(usize));
    world.free_space = littleSpace;

    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(!again.saw("Downloading the"));
    try std.testing.expect(!again.saw("Not enough space"));
    try std.testing.expect(again.saw("info: Using the finished build in builds\\battlestats-CNBetaWin3.3.4-11111111-44444444."));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("bricked", (try world.state()).active.?.selection.patch.branch);
    // The clean-up keeps the patch's folder under its old branch name.
    try std.testing.expect(world.exists("ZZZPSTools/sources/analytics-patch-master-444444444444/build.zig"));

    // With no patch source at all, the finished build still needs nothing.
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/sources/analytics-patch-master-444444444444");
    var third: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&third);
    try std.testing.expect(!third.saw("Downloading the"));
}

test "a source under another branch name is reused for a build that isn't finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.deleteTree(std.testing.io, "ZZZPSTools/builds");
    try world.fake.put(try hosts.branchesUrl(allocator, hosts.analytics_patch), patch_on_bricked);
    try world.fake.failWith(try hosts.gitUrl(allocator, hosts.analytics_patch), .{ .err = error.ConnectionResetByPeer }, std.math.maxInt(usize));
    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(!again.saw("Downloading the analytics-patch source"));
    try std.testing.expectEqual(@as(usize, 4), world.builds.runs);
}

test "a finished build's server folder under another branch name is used, and the server is read from it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    // Battle-stats' commit is on branch 0.1.x-3.3.4 now, and neither site can be fetched from.
    try world.fake.put(try hosts.branchesUrl(allocator, hosts.battlestats), "[{\"name\":\"0.1.x-3.3.4\",\"commit\":{\"id\":\"" ++ testing.battlestats_commit ++ "\"}}]");
    for ([_]hosts.Repo{ hosts.analytics_patch, hosts.battlestats }) |repo| try world.fake.failWith(try hosts.gitUrl(allocator, repo), .{ .err = error.ConnectionResetByPeer }, std.math.maxInt(usize));
    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(!again.saw("Downloading the"));
    const selection = (try world.state()).active.?.selection;
    try std.testing.expectEqualStrings("0.1.x-3.3.4", selection.server.branch);
    try std.testing.expect(world.exists("ZZZPSTools/sources/battlestats-0.1.x-111111111111/build.zig"));

    // The players' UIDs come from that folder's config, as run, ctl, the menus and status read it.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/sources/battlestats-0.1.x-111111111111/gamesv/config.zon", .data = ".{ .base_player_uid = 1000 }" });
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    data.close(io);
    const found = try servers.accounts(allocator, io, world.context(&again).layout, selection);
    try std.testing.expectEqual(@as(u32, 1000), found[0].uid);
}

test "the clean-up keeps a source .zip and its record named with another branch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    // A .zip an older ZZZPSTools kept for the patch, when its branch had another name.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/sources/analytics-patch-old-444444444444.zip", .data = "kept" });
    var current = try world.state();
    current.source_archives = &.{.{ .name = "analytics-patch-old-444444444444", .sha256 = &@as([64]u8, @splat('0')) }};
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    try state_mod.save(io, root, current);
    root.close(io);

    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(world.exists("ZZZPSTools/sources/analytics-patch-old-444444444444.zip"));
    const kept = (try world.state()).source_archives;
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("analytics-patch-old-444444444444", kept[0].name);
}

test "Ctrl+C while a finished build's server source downloads stops before anything is installed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.deleteTree(std.testing.io, "ZZZPSTools/sources/battlestats-0.1.x-111111111111");
    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    again.stop_after_bytes = 1;
    defer zift.clearStop();
    try std.testing.expectError(error.Interrupted, world.setup(&again));
    try std.testing.expect(again.saw("info: Downloading the battlestats source (0.1.x, commit 111111111111)..."));
    try std.testing.expect(!again.saw("Installing the patch"));
}

test "a source folder with a leftover .git isn't taken as finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/sources/thaumiel-master-444444444444/.git");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/sources/thaumiel-master-444444444444/build.zig", .data = "// cut short" });
    var archives: std.ArrayList(state_mod.FileHash) = .empty;
    var recorder: Recorder = .init(allocator, &.{});
    _ = try fetchSource(world.context(&recorder), hosts.thaumiel, pretend_patch, &archives);
    try std.testing.expect(recorder.saw("info: Downloading the thaumiel source (master, commit 444444444444)..."));
    try std.testing.expect(!world.exists("ZZZPSTools/sources/thaumiel-master-444444444444/.git"));
    try std.testing.expectEqualStrings("// build", try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/sources/thaumiel-master-444444444444/build.zig", allocator, .limited(64)));
}

test "every source is fetched with git, and no archive is recorded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&recorder);
    try std.testing.expect(recorder.saw("info: Downloading the battlestats source (0.1.x, commit 111111111111)..."));
    // Battle-stats has its own patch.
    try std.testing.expect(recorder.saw("info: Downloading the analytics-patch source (master, commit 444444444444)..."));
    try std.testing.expect(!recorder.saw("Downloading the thaumiel source"));
    try std.testing.expectEqual(@as(usize, 0), (try world.state()).source_archives.len);
    for ([_][]const u8{ "battlestats-0.1.x-111111111111", "analytics-patch-master-444444444444" }) |name| {
        try std.testing.expect(world.exists(try std.fmt.allocPrint(allocator, "ZZZPSTools/sources/{s}/build.zig", .{name})));
        try std.testing.expect(!world.exists(try std.fmt.allocPrint(allocator, "ZZZPSTools/sources/{s}.zip", .{name})));
    }

    // Upstream remielle keeps thaumiel.
    var upstream: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } });
    try world.setup(&upstream);
    try std.testing.expect(upstream.saw("info: Downloading the thaumiel source (master, commit 444444444444)..."));
    try std.testing.expect(!upstream.saw("Downloading the analytics-patch source"));
    try std.testing.expect(world.exists("ZZZPSTools/sources/thaumiel-master-444444444444/build.zig"));
}

test "a kept source .zip is still used, with nothing fetched" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/sources");
    const zip = try world.at("ZZZPSTools/sources/thaumiel-master-444444444444.zip");
    try zift.testing.writeZip(allocator, io, zip, &.{.{ .path = "thaumiel/build.zig", .data = "// kept" }});
    var archives: std.ArrayList(state_mod.FileHash) = .empty;
    try archives.append(allocator, .{ .name = "thaumiel-master-444444444444", .sha256 = try allocator.dupe(u8, &try net_mod.sha256File(io, zip)) });
    var recorder: Recorder = .init(allocator, &.{});
    const before = world.fake.requests;
    _ = try fetchSource(world.context(&recorder), hosts.thaumiel, pretend_patch, &archives);
    try std.testing.expectEqual(before, world.fake.requests);
    try std.testing.expectEqualStrings("// kept", try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/sources/thaumiel-master-444444444444/build.zig", allocator, .limited(64)));
    try std.testing.expectEqual(@as(usize, 1), archives.items.len);
}

test "a stale source .zip is dropped and the source is fetched with git" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    // The sign-in page an earlier ZZZPSTools saved as the .zip, never recorded; then one
    // recorded with another hash.
    for ([_]bool{ false, true }) |recorded| {
        const world = try World.init(allocator);
        defer world.deinit();
        try world.tmp.dir.createDirPath(io, "ZZZPSTools/sources");
        try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/sources/thaumiel-master-444444444444.zip", .data = sign_in_page });
        var archives: std.ArrayList(state_mod.FileHash) = .empty;
        if (recorded) try archives.append(allocator, .{ .name = "thaumiel-master-444444444444", .sha256 = &@as([64]u8, @splat('0')) });
        var recorder: Recorder = .init(allocator, &.{});
        _ = try fetchSource(world.context(&recorder), hosts.thaumiel, pretend_patch, &archives);
        try std.testing.expect(recorder.saw("info: Downloading the thaumiel source (master, commit 444444444444)..."));
        try std.testing.expect(world.exists("ZZZPSTools/sources/thaumiel-master-444444444444/build.zig"));
        try std.testing.expect(!world.exists("ZZZPSTools/sources/thaumiel-master-444444444444.zip"));
        try std.testing.expectEqual(@as(usize, 0), archives.items.len);
    }
}

test "a git fetch that fails leaves no source folder, and says why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const Case = struct { outcome: anyerror, err: anyerror, words: []const u8 };
    const cases = [_]Case{
        .{ .outcome = error.ConnectionResetByPeer, .err = error.ConnectionDropped, .words = "failure: The connection to git.xeondev.com kept dropping." },
        .{ .outcome = error.UnparseableRedirect, .err = error.GotWebPage, .words = "failure: git.xeondev.com sent a web page instead of the file. The site may now ask visitors to sign in" },
    };
    for (cases) |case| {
        const world = try World.init(allocator);
        defer world.deinit();
        try world.fake.failWith(try hosts.gitUrl(allocator, hosts.thaumiel), .{ .err = case.outcome }, std.math.maxInt(usize));
        var recorder: Recorder = .init(allocator, &.{});
        var archives: std.ArrayList(state_mod.FileHash) = .empty;
        try std.testing.expectError(case.err, fetchSource(world.context(&recorder), hosts.thaumiel, pretend_patch, &archives));
        try std.testing.expect(!world.exists("ZZZPSTools/sources/thaumiel-master-444444444444"));
        words.explain(recorder.events(), case.err, world.fake.net().lastFailure());
        try std.testing.expect(recorder.saw(case.words));
    }
}

test "a fetched source without build.zig is refused in plain words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try world.fake.putRepo(try hosts.gitUrl(allocator, hosts.thaumiel), testing.patch_commit, &.{.{ .path = "README.md", .data = "# not a source" }});
    var recorder: Recorder = .init(allocator, &.{});
    var archives: std.ArrayList(state_mod.FileHash) = .empty;
    try std.testing.expectError(error.Reported, fetchSource(world.context(&recorder), hosts.thaumiel, pretend_patch, &archives));
    try std.testing.expect(recorder.saw("failure: The thaumiel source (master, commit 444444444444) has no build.zig, so ZZZPSTools can't build it. Pick another version or commit."));
    try std.testing.expect(!world.exists("ZZZPSTools/sources/thaumiel-master-444444444444"));
}

/// A git fetch whose files can't be written, as when antivirus holds one.
fn unwritable(_: ?*anyopaque, _: std.mem.Allocator, _: std.Io, fetch: net_mod.GitFetch, _: *net_mod.Outcome) anyerror!u64 {
    if (fetch.unwritten) |slot| slot.* = "src/main.zig";
    return error.SourceFileNotWritten;
}

test "a source file that can't be written is named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.context(&recorder);
    ctx.net.gitFn = unwritable;
    var archives: std.ArrayList(state_mod.FileHash) = .empty;
    try std.testing.expectError(error.Reported, fetchSource(ctx, hosts.thaumiel, pretend_patch, &archives));
    try std.testing.expect(recorder.saw("failure: Couldn't write the thaumiel source into sources\\thaumiel-master-444444444444: src/main.zig couldn't be created. Antivirus software may have blocked it. Check its quarantine or protection history, then try again."));
}

test "a version list that comes as a web page falls back to the saved copy, saying why" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    // Battle-stats' own patch site, for a Battle-stats install's update.
    try world.fake.put(try hosts.branchesUrl(allocator, hosts.analytics_patch), sign_in_page);
    var current = try world.state();
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var recorder: Recorder = .init(allocator, &.{});
    _ = try refreshCatalog(world.context(&recorder), root, &current, .battlestats);
    try std.testing.expect(recorder.saw("warning: Can't download the list of versions, so the saved list is used."));
    try std.testing.expect(recorder.saw("warning: gitea.com sent a web page instead of the file."));
}

test "setup says which server's list couldn't be downloaded, and reads the other fresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    // Battle-stats moves on to 3.3.6 after the list was saved; git.xeondev.com is blocked.
    try testing.addNewerBattlestats(allocator, &world.fake, "8888888888888888888888888888888888888888", "9999999999999999999999999999999999999999", "CNBetaWin3.3.6");
    try world.fake.failWith(try hosts.branchesUrl(allocator, hosts.remielle), .{ .status = 403 }, 100);
    var current = try world.state();
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var recorder: Recorder = .init(allocator, &.{});
    const listing = try refreshCatalog(world.context(&recorder), root, &current, null);
    try std.testing.expect(hasVersion(listing.entries, .battlestats, "CNBetaWin3.3.6"));
    try std.testing.expect(hasVersion(listing.entries, .remielle, "OSPRODWin3.2.0"));
    try std.testing.expect(recorder.saw("warning: Can't download the list of versions for Upstream remielle, so its saved list is used. It may be out of date."));
    try std.testing.expect(recorder.saw("warning: git.xeondev.com refused the download."));
    try std.testing.expect(!recorder.saw("Can't download the list of versions, so"));
}

test "update warns only when the installed server's list can't be downloaded" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, "8888888888888888888888888888888888888888", "9999999999999999999999999999999999999999", "CNBetaWin3.3.6");
    try world.fake.failWith(try hosts.branchesUrl(allocator, hosts.remielle), .{ .status = 403 }, 100);
    var current = try world.state();
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.context(&recorder);
    ctx.now = 1790622917;
    const listing = try refreshCatalog(ctx, root, &current, .battlestats);
    try std.testing.expect(hasVersion(listing.entries, .battlestats, "CNBetaWin3.3.6"));
    try std.testing.expect(hasVersion(listing.entries, .remielle, "OSPRODWin3.2.0"));
    try std.testing.expect(!recorder.saw("Can't download"));
    try std.testing.expect(recorder.noted("The list of versions for Upstream remielle couldn't be downloaded (DownloadRefused), so its saved part is kept."));
    try std.testing.expectEqual(@as(i64, 1790622917), (try world.state()).catalog_time);
}

fn hasVersion(entries: []const catalog.Entry, source: catalog.Source, client_version: []const u8) bool {
    for (entries) |entry| if (entry.source == source and std.mem.eql(u8, entry.client_version, client_version)) return true;
    return false;
}

const sound_dir = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full";
const voice_file = sound_dir ++ "/Cn/SoundBank_Cn_0.pck";
const crash_handler = "UnityCrashHandler64.exe";

/// Setup's answers up to the update file: Battle-stats, its newest version, `game`, and yes, `update`;
/// then no live audio.
fn untilUpdateFile(folder: []const u8, update: []const u8) [8]zift.ScriptedPrompter.Answer {
    return .{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = folder }, .{ .yes_no = true }, .{ .text = update }, .{ .yes_no = false }, .{ .yes_no = false } };
}

test "a .ziff with a shared file gives it its own copy and asks nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const sound = sound_dir ++ "/SoundBank_SFX_0.pck";
    const old = try testing.repeated(allocator, "shared sound 3.3.3\n", 700);
    const new = try std.mem.concat(allocator, u8, &.{ old, "3.3.4" });
    try world.tmp.dir.createDirPath(io, "outside");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "outside/SoundBank_SFX_0.pck", .data = old });
    try world.tmp.dir.createDirPath(io, "game/" ++ sound_dir);
    try zift.testing.hardLink(allocator, try world.at("outside/SoundBank_SFX_0.pck"), try world.at("game/" ++ sound));
    const update = try world.at("update.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4", &.{.{ .path = sound, .old = old, .new = new }});

    var recorder: Recorder = .init(allocator, &(untilUpdateFile(game_path, update) ++ [_]zift.ScriptedPrompter.Answer{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: Checking the game's files against the update..."));
    var size_buffer: [32]u8 = undefined;
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "info: 1 game file is also kept in another folder (hard links, such as the LiveAudio tool's). The update gives the game its own copy of each before changing it; the other folder's copies stay as they are. This needs about {s} more space.", .{words.size(&size_buffer, old.len)})));
    try std.testing.expectEqualStrings(new, try world.tmp.dir.readFileAlloc(io, "game/" ++ sound, allocator, .unlimited));
    try std.testing.expectEqualStrings(old, try world.tmp.dir.readFileAlloc(io, "outside/SoundBank_SFX_0.pck", allocator, .unlimited));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

/// A game at CNBetaWin3.3.3 without the crash handler and with an older voice file, and a
/// `.ziff` to 3.3.4 that changes both. Returns the `.ziff`'s path and the voice file's content.
fn misfitGame(world: *World, game_path: []const u8) !struct { update: []const u8, voice: []const u8 } {
    const allocator = world.allocator;
    const io = std.testing.io;
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const crash_old = try testing.repeated(allocator, "crash handler 3.3.3\n", 700);
    const voice_old = try testing.repeated(allocator, "voice bank 3.3.3\n", 700);
    const voice = voice_old[0 .. voice_old.len / 2];
    try world.tmp.dir.createDirPath(io, "game/" ++ sound_dir ++ "/Cn");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice_file, .data = voice });
    const update = try world.at("update.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4", &.{
        .{ .path = crash_handler, .old = crash_old, .new = try std.mem.concat(allocator, u8, &.{ crash_old, "3.3.4" }) },
        .{ .path = voice_file, .old = voice_old, .new = try std.mem.concat(allocator, u8, &.{ voice_old, "3.3.4" }) },
    });
    return .{ .update = update, .voice = voice };
}

test "files that can't be updated are listed, and Yes leaves them as they are" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    const unfit = try misfitGame(world, game_path);

    var recorder: Recorder = .init(allocator, &(untilUpdateFile(game_path, unfit.update) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: These files can't be updated, so they would stay as they are:"));
    try std.testing.expect(recorder.saw("info: " ++ crash_handler ++ ": it isn't in the game folder."));
    try std.testing.expect(recorder.saw("info: " ++ voice_file ++ ": it's a different version from the one this update was made from."));
    try std.testing.expect(recorder.asked("Update everything else and leave these files as they are? [yes]"));
    try std.testing.expect(recorder.saw("warning: Left as they were: 2 files."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings(unfit.voice, try world.tmp.dir.readFileAlloc(io, "game/" ++ voice_file, allocator, .unlimited));
    try std.testing.expect(!world.exists("game/" ++ crash_handler));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);
}

test "No to leaving files changes nothing and builds nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    const unfit = try misfitGame(world, game_path);

    var recorder: Recorder = .init(allocator, &(untilUpdateFile(game_path, unfit.update) ++ [_]zift.ScriptedPrompter.Answer{.{ .yes_no = false }}));
    try std.testing.expectError(error.Aborted, world.setup(&recorder));
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings(unfit.voice, try world.tmp.dir.readFileAlloc(io, "game/" ++ voice_file, allocator, .unlimited));
}

test "a main game file that doesn't fit refuses the update before the builds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    const data = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk";
    const data_old = try testing.repeated(allocator, "game data 3.3.3\n", 700);
    try world.tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ data, .data = data_old[0 .. data_old.len / 2] });
    const update = try world.at("update.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4", &.{.{ .path = data, .old = data_old, .new = try std.mem.concat(allocator, u8, &.{ data_old, "3.3.4" }) }});

    var recorder: Recorder = .init(allocator, &untilUpdateFile(game_path, update));
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("failure: This update can't be applied: 1 game file doesn't fit it, and only sound files or files the game doesn't have can be left as they are:"));
    try std.testing.expect(recorder.saw("info: " ++ data ++ ": it's a different version from the one this update was made from."));
    try std.testing.expect(recorder.saw("info: Nothing in the game was changed. Install the game again, or get an update file made from this game's version."));
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "an update that stops with errors says to fix them first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    // The right size, so the check passes, but other content: only Zift's final check sees it.
    const data = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk";
    const data_old = try testing.repeated(allocator, "game data 3.3.3\n", 700);
    const changed = try allocator.dupe(u8, data_old);
    changed[0] = 'G';
    try world.tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ data, .data = changed });
    const update = try world.at("update.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4", &.{.{ .path = data, .old = data_old, .new = try std.mem.concat(allocator, u8, &.{ data_old, "3.3.4" }) }});

    var recorder: Recorder = .init(allocator, &(untilUpdateFile(game_path, update) ++ [_]zift.ScriptedPrompter.Answer{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } }));
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.saw("failure: The update stopped on the problems listed above."));
    try std.testing.expect(recorder.saw("info: Fix them first (for example free some space, or let antivirus software allow the game folder), then run the same command again: it carries on where it stopped. Until then the game can't start."));
    try std.testing.expect(!recorder.saw("Something unexpected went wrong"));
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));
}

test "setup names a blocked site and says what to do" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const fake_addresses = [_]std.Io.net.IpAddress{
        .{ .ip4 = .{ .bytes = .{ 127, 111, 0, 1 }, .port = 443 } },
        .{ .ip6 = .{ .bytes = .{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 }, .port = 443 } },
    };

    // Only Upstream's site is blocked, on a first setup: Battle-stats' list still comes.
    const world = try World.init(allocator);
    defer world.deinit();
    try world.fake.failWith("https://git.xeondev.com/", .{ .err = error.ConnectionRefused }, std.math.maxInt(usize));
    try world.fake.answer("git.xeondev.com", &fake_addresses);
    var current = try world.state();
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var recorder: Recorder = .init(allocator, &.{});
    const listing = try refreshCatalog(world.context(&recorder), root, &current, null);
    try std.testing.expect(hasVersion(listing.entries, .battlestats, "CNBetaWin3.3.4"));
    try std.testing.expect(!hasVersion(listing.entries, .remielle, "CNBetaWin3.3.4"));
    try std.testing.expect(recorder.saw("warning: Can't download the list of versions for Upstream remielle, and there's no saved copy yet, so it has no versions to offer right now."));
    try std.testing.expect(recorder.saw("warning: Can't reach git.xeondev.com: something on this PC or network blocks it (it sends the site to 127.111.0.1)."));
    try std.testing.expect(!recorder.saw("Check your internet connection"));

    // Both sites are blocked, and nothing is saved: setup stops, naming Battle-stats' site.
    const blocked = try World.init(allocator);
    defer blocked.deinit();
    for ([_][]const u8{ "git.xeondev.com", "gitea.com" }) |site| {
        try blocked.fake.failWith(try std.fmt.allocPrint(allocator, "https://{s}/", .{site}), .{ .err = error.ConnectionRefused }, std.math.maxInt(usize));
        try blocked.fake.answer(site, &fake_addresses);
    }
    var stopped: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, blocked.setup(&stopped));
    try std.testing.expect(stopped.saw("failure: Can't download the list of versions, and there's no saved copy yet."));
    try std.testing.expect(stopped.saw("failure: Can't reach gitea.com: something on this PC or network blocks it (it sends the site to 127.111.0.1)."));
}

test "setup installs an older commit picked from the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));
    try std.testing.expect(recorder.asked("Version [CNBetaWin3.3.4 - CN Beta]"));
    try std.testing.expect(recorder.asked("  - An older commit..."));
    try std.testing.expect(!recorder.asked("Do you have an update file"));
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.history.v333, active.selection.server.commit);
    try std.testing.expectEqualStrings(testing.history.patch333, active.selection.patch.commit);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", active.selection.client_version);
    try std.testing.expect(active.picked);
    // What was read about the commits is kept next to state.zon.
    try std.testing.expect(world.exists("ZZZPSTools/" ++ commits.cache_file));
}

test "the newest commit picked from the list isn't picked on purpose" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 0 }, // Commit: the branch's newest
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.battlestats_commit, active.selection.server.commit);
    try std.testing.expect(!active.picked);
}

test "a commit for an older game version offers another commit, or installing it anyway" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.installed();
    const folder = try layout_mod.cleanPath(allocator, io, game_path);

    var another: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: keep the current game folder (3.3.4)
        .{ .choose = 1 }, // What now? Pick another commit
        .{ .choose = 1 }, // Commit: Update to v3.3.4
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&another);
    try std.testing.expect(another.finished());
    try std.testing.expect(another.saw(try std.fmt.allocPrint(allocator, "warning: That commit is for CNBetaWin3.3.3, but the game in {s} is CNBetaWin3.3.4.\n", .{folder})));
    try std.testing.expect(another.saw("info: A game can't be taken back to an older version, and a 3.3.4 game can't connect to a server made for 3.3.3.\n"));
    try std.testing.expect(another.asked("What now? [Pick a game folder that has CNBetaWin3.3.3]"));
    try std.testing.expect(another.asked("  - Pick another commit"));
    try std.testing.expect(another.asked("  - Install it anyway (the game most likely won't connect)"));
    try std.testing.expect(another.asked("  - Cancel setup"));
    try std.testing.expect(!another.asked("Do you have an update file"));
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);

    var anyway: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: keep the current game folder (3.3.4)
        .{ .choose = 2 }, // What now? Install it anyway
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&anyway);
    try std.testing.expect(anyway.finished());
    try std.testing.expect(anyway.saw("warning: Installing it anyway. The game most likely won't connect until the game and the server are the same version.\n"));
    const saved = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", saved.active.?.selection.client_version);
    try std.testing.expect(saved.active.?.picked);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "a commit for an older game version offers cancelling, or another game folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();
    const runs = world.builds.runs;

    var cancel: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: keep the current game folder (3.3.4)
        .{ .choose = 3 }, // What now? Cancel setup
    });
    try std.testing.expectError(error.Aborted, world.setup(&cancel));
    try std.testing.expect(cancel.finished());
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings(testing.battlestats_commit, (try world.state()).active.?.selection.server.commit);

    const second_game = try world.at("ZZZ 3.3.3");
    try testing.writeGame(allocator, io, second_game, "CNBetaWin3.3.3");
    var other: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: keep the current game folder (3.3.4)
        .{ .choose = 0 }, // What now? Pick a game folder that has CNBetaWin3.3.3
        .{ .choose = 1 }, // Game: a folder I already have
        .{ .text = second_game },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&other);
    try std.testing.expect(other.finished());
    const saved = try world.state();
    try std.testing.expectEqualStrings(testing.history.v333, saved.active.?.selection.server.commit);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, second_game), saved.game.?.folder);
    try std.testing.expect(world.exists("ZZZ 3.3.3/thaumiel.dll"));
}

test "a version older than the game gets the same choices instead of an update file that can't exist" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .choose = 3 }, // What now? Cancel setup
    });
    try std.testing.expectError(error.Aborted, world.setup(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: This version is for CNBetaWin3.3.4, but the game in"));
    try std.testing.expect(recorder.asked("  - Pick another version"));
    try std.testing.expect(!recorder.asked("Do you have an update file from CNBetaWin3.3.5"));
    try std.testing.expect((try world.state()).active == null);
}

test "setup offers older commits when no version has a matching patch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    // Battle-stats' 0.1.x moves on to a game version the patch doesn't support yet.
    const newest = "e335000000000000000000000000000000000000";
    try world.fake.put(try hosts.branchesUrl(allocator, hosts.battlestats), "[{\"name\":\"0.1.x\",\"commit\":{\"id\":\"" ++ newest ++ "\"}}]");
    try world.fake.put(try hosts.fileUrl(allocator, hosts.battlestats, newest, "dpsv/config.zon"), ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"CNBetaWin3.3.5\" = .{ .servers = .{\"remielle\"} } } }");
    try world.fake.put(try hosts.fileUrl(allocator, hosts.battlestats, newest, "build.zig.zon"), testing.build_zon);
    try world.fake.put(try commits.listUrl(allocator, hosts.battlestats, "0.1.x", 1), try testing.commitList(allocator, &.{
        .{ .id = newest, .date = "2026-10-20T12:00:00Z", .message = "Update to v3.3.5" },
        .{ .id = testing.battlestats_commit, .date = "2026-09-25T16:33:43Z", .message = "fix(rmpb): correct properties typo" },
        .{ .id = testing.history.v334, .date = "2026-09-25T16:04:43Z", .message = "Update to v3.3.4" },
    }));
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: An older commit..., the only entry
        .{ .choose = 1 }, // Commit: fix(rmpb), for 3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: No version of Battle-stats (adds combat logs) has a matching patch right now. An older commit may still have one.\n"));
    try std.testing.expect(recorder.asked("Version [An older commit...]"));
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.battlestats_commit, active.selection.server.commit);
    try std.testing.expectEqualStrings(testing.patch_commit, active.selection.patch.commit);
    try std.testing.expect(active.picked);
}

test "update files are .ziff files, or packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const ziff = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const first = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, first, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const second = try world.at("zzz_3.3.4_3.3.5_hdiff.zip");
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    const notes = try world.at("notes.txt");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not an update file" });
    const missing = try world.at("gone.tar.zst");

    // A .ziff on its own, and several.
    var alone: Recorder = .init(allocator, &.{});
    const single = try sortUpdateFiles(world.context(&alone), &.{ziff});
    try std.testing.expect(single == .ziffs);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, ziff), single.ziffs[0].path);
    const later_ziff = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, later_ziff, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    const pair = try sortUpdateFiles(world.context(&alone), &.{ later_ziff, ziff });
    try std.testing.expectEqual(@as(usize, 2), pair.ziffs.len);

    // Packages, in the order given.
    var several: Recorder = .init(allocator, &.{});
    const both = try sortUpdateFiles(world.context(&several), &.{ first, second });
    try std.testing.expect(both == .packages);
    try std.testing.expectEqual(@as(usize, 2), both.packages.paths.len);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, first), both.packages.paths[0]);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, second), both.packages.paths[1]);
    try std.testing.expect(both.packages.summary == null);
    try std.testing.expect(!both.packages.skip_voice);

    // A .ziff can't be combined with a package, in either order.
    for ([_][]const []const u8{ &.{ ziff, first }, &.{ first, ziff } }) |mix| {
        var mixed: Recorder = .init(allocator, &.{});
        try std.testing.expectError(error.Reported, sortUpdateFiles(world.context(&mixed), mix));
        try std.testing.expect(mixed.saw("failure: A .ziff can't be combined with an hdiff package. Use .ziff files on their own."));
    }

    var ziff_twice: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, sortUpdateFiles(world.context(&ziff_twice), &.{ ziff, ziff }));
    try std.testing.expect(ziff_twice.saw(" was given twice."));

    var twice: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, sortUpdateFiles(world.context(&twice), &.{ first, second, first }));
    try std.testing.expect(twice.saw(try std.fmt.allocPrint(allocator, "failure: {s} was given twice.", .{try layout_mod.cleanPath(allocator, io, first)})));

    var not_update: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, sortUpdateFiles(world.context(&not_update), &.{ first, notes }));
    try std.testing.expect(not_update.saw(try std.fmt.allocPrint(allocator, "failure: {s} isn't an update file: it's not a .ziff, a .zip or a .tar.zst.", .{try layout_mod.cleanPath(allocator, io, notes)})));

    var gone: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, sortUpdateFiles(world.context(&gone), &.{missing}));
    try std.testing.expect(gone.saw(try std.fmt.allocPrint(allocator, "failure: Can't open {s}.", .{try layout_mod.cleanPath(allocator, io, missing)})));
    try std.testing.expect(gone.saw("failure: A file or folder it needs is missing."));
}

test "askUpdateFiles asks for more packages until the answer is no" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const first = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, first, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const second = try world.at("zzz_3.3.4_3.3.5_hdiff.zip");
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{ .{ .text = first }, .{ .yes_no = true }, .{ .text = second }, .{ .yes_no = false } });
    const files = try askUpdateFiles(world.context(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(files == .packages);
    try std.testing.expectEqual(@as(usize, 2), files.packages.paths.len);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, first), files.packages.paths[0]);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, second), files.packages.paths[1]);
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.asked("Another package for this update? [no]"));

    // One package and no more.
    var one: Recorder = .init(allocator, &.{ .{ .text = first }, .{ .yes_no = false } });
    const only = try askUpdateFiles(world.context(&one));
    try std.testing.expect(one.finished());
    try std.testing.expectEqual(@as(usize, 1), only.packages.paths.len);
}

test "askUpdateFiles takes a .ziff on its own and explains a file it can't use, without asking again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const ziff = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const notes = try world.at("notes.txt");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "notes.txt", .data = "not an update file" });

    // A .ziff is one file: "another package" isn't asked.
    var alone: Recorder = .init(allocator, &.{.{ .text = ziff }});
    const files = try askUpdateFiles(world.context(&alone));
    try std.testing.expect(alone.finished());
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, ziff), files.ziffs[0].path);
    try std.testing.expect(!alone.asked("Another package"));

    // A .ziff after a package is refused, as is the same package again.
    var after: Recorder = .init(allocator, &.{ .{ .text = package }, .{ .yes_no = true }, .{ .text = ziff } });
    try std.testing.expectError(error.Reported, askUpdateFiles(world.context(&after)));
    try std.testing.expect(after.finished());
    try std.testing.expect(after.saw("A .ziff can't be combined with an hdiff package. Use .ziff files on their own."));
    var again: Recorder = .init(allocator, &.{ .{ .text = package }, .{ .yes_no = true }, .{ .text = package } });
    try std.testing.expectError(error.Reported, askUpdateFiles(world.context(&again)));
    try std.testing.expect(again.finished());
    try std.testing.expect(again.saw(" was given twice."));

    // A file that isn't an update file, first or later: explained, and nothing is asked again.
    var at_first: Recorder = .init(allocator, &.{.{ .text = notes }});
    try std.testing.expectError(error.Reported, askUpdateFiles(world.context(&at_first)));
    try std.testing.expect(at_first.finished());
    try std.testing.expect(at_first.saw("isn't an update file: it's not a .ziff, a .zip or a .tar.zst."));
    var later: Recorder = .init(allocator, &.{ .{ .text = package }, .{ .yes_no = true }, .{ .text = notes } });
    try std.testing.expectError(error.Reported, askUpdateFiles(world.context(&later)));
    try std.testing.expect(later.finished());
    try std.testing.expect(later.saw("isn't an update file"));
}

/// A pretend CN Beta 3.3.3 game with its file list, in `game` next to the ZZZPSTools folder.
fn gameWithList(world: *World) ![]const u8 {
    const game_path = try world.at("game");
    try testing.writeGame(world.allocator, std.testing.io, game_path, "CNBetaWin3.3.3");
    try testing.addFileList(world.allocator, std.testing.io, game_path);
    return game_path;
}

/// What `data.blk` holds in the pretend game `gameWithList` made (which `testing.writePackage` rewrites).
fn dataBlk(allocator: std.mem.Allocator, world: *World) ![]const u8 {
    return world.tmp.dir.readFileAlloc(std.testing.io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", allocator, .limited(1024));
}

test "setup installs into a game that needs a package, applied only after both builds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    // A build that fails: the game is as it was, and Zift's menu was never shown (no answers for it).
    world.builds.fail = .server;
    var failed: Recorder = .init(allocator, try withPackage(allocator, game_path, package, &.{ .{ .yes_no = false }, .{ .yes_no = false } }));
    try std.testing.expectError(error.Reported, world.setup(&failed));
    try std.testing.expect(failed.finished());
    try std.testing.expect(failed.saw("The server didn't build, so nothing was changed"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data", try dataBlk(allocator, world));
    try std.testing.expect((try world.state()).active == null);

    // Both builds work: the package is applied, then the patch is installed and the build saved.
    world.builds.fail = null;
    var recorder: Recorder = .init(allocator, try withPackage(allocator, game_path, package, &.{
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, false, true } }, // Zift's menu: Clean only
        .{ .choose = 0 }, // no check afterwards
        .{ .yes_no = true }, // Start the update?
    }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));
    try std.testing.expect(recorder.saw("info: The game is now CNBetaWin3.3.4."));
    try std.testing.expect(!recorder.saw("failure:"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data CNBetaWin3.3.4", try dataBlk(allocator, world));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    const saved = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.active.?.selection.client_version);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, game_path), saved.game.?.folder);
    try std.testing.expect(world.exists("game/thaumiel.dll"));
    // Delete package was off: the package is still there. What the update did is in the log.
    try std.testing.expect(world.exists("zzz_3.3.3_3.3.4_hdiff.tar.zst"));
    try std.testing.expect(recorder.noted("package versions: CNBetaWin3.3.3 -> CNBetaWin3.3.4 (from version_info)"));
    try std.testing.expect(recorder.noted("packages deleted after the update: 0"));
    try std.testing.expect(recorder.noted("applying the packages took "));
}

/// What a player answers to pick Battle-stats' newest version and a game folder they have, say
/// they have an update file and give `package` (no other), followed by `rest`.
fn withPackage(allocator: std.mem.Allocator, game_path: []const u8, package: []const u8, rest: []const zift.ScriptedPrompter.Answer) ![]const zift.ScriptedPrompter.Answer {
    var answers: std.ArrayList(zift.ScriptedPrompter.Answer) = .empty;
    try answers.appendSlice(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = true }, // I have an update file
        .{ .text = package },
        .{ .yes_no = false }, // No other package
    });
    try answers.appendSlice(allocator, rest);
    return answers.items;
}

test "setup checks a package before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);

    // A package that leads to another version.
    const other = try world.at("zzz_3.3.3_3.3.5_hdiff.tar.zst");
    try testing.writePackage(allocator, io, other, "CNBetaWin3.3.3", "CNBetaWin3.3.5");
    var wrong: Recorder = .init(allocator, try withPackage(allocator, game_path, other, &.{}));
    try std.testing.expectError(error.Reported, world.setup(&wrong));
    try std.testing.expect(wrong.finished());
    try std.testing.expect(wrong.saw("failure: That package updates the game to CNBetaWin3.3.5, not CNBetaWin3.3.4."));
    try std.testing.expect(wrong.saw("failure: Setup needs update files from CNBetaWin3.3.3 up to CNBetaWin3.3.4 (.ziff files or hdiff packages). Get them, then run setup again."));

    // A game file isn't what the package expects.
    const misfit = try world.at("zzz_3.3.10_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, misfit, "CNBetaWin3.3.10", "CNBetaWin3.3.4");
    var unfit: Recorder = .init(allocator, try withPackage(allocator, game_path, misfit, &.{}));
    try std.testing.expectError(error.Reported, world.setup(&unfit));
    try std.testing.expect(unfit.finished());
    const expected = (try testing.resources(allocator, "CNBetaWin3.3.10")).len;
    const found = (try testing.resources(allocator, "CNBetaWin3.3.3")).len;
    try std.testing.expect(unfit.saw("failure: This package doesn't fit the game: 1 game file isn't what it expects."));
    try std.testing.expect(unfit.saw(try std.fmt.allocPrint(allocator, "info: ZenlessZoneZeroBeta_Data/resources.assets: expected {d} bytes, found {d}.", .{ expected, found })));
    try std.testing.expect(unfit.saw("info: Nothing was changed. The package may be for another version, or the game files may be damaged; `ZZZPSTools verify` checks them."));
    try std.testing.expect(unfit.noted(try std.fmt.allocPrint(allocator, "package misfit (game): ZenlessZoneZeroBeta_Data/resources.assets: expected {d} bytes, found {d}", .{ expected, found })));
    // The game doesn't need a different update file, so setup doesn't ask for one.
    try std.testing.expect(!unfit.saw("Setup needs"));

    // Neither time was anything built or changed.
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!world.exists("game/thaumiel.dll"));
    try std.testing.expect((try world.state()).active == null);
}

test "voice files that don't match are asked about" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writeVoicePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    // No: cancelled, with nothing built.
    var declined: Recorder = .init(allocator, try withPackage(allocator, game_path, package, &.{.{ .yes_no = false }}));
    try std.testing.expectError(error.Aborted, world.setup(&declined));
    try std.testing.expect(declined.finished());
    try std.testing.expect(declined.saw("warning: 1 voice-pack file doesn't match this package:"));
    try std.testing.expect(declined.saw("info: " ++ testing.voice_file ++ ": missing."));
    try std.testing.expect(declined.asked("Continue without them? They stay as they are. [yes]"));
    words.report(declined.events(), error.Aborted);
    try std.testing.expect(declined.saw("warning: Cancelled."));
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect((try world.state()).active == null);

    // Yes: the check records the answer (setup then applies the package: see "voice files left as
    // they were are listed after the update").
    var direct: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    var packages: Packages = .{ .paths = &.{package} };
    try std.testing.expect(try checkPackages(world.context(&direct), game_path, &packages, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(direct.finished());
    try std.testing.expect(packages.skip_voice);

    // A voice file of another size is shown with both sizes.
    try world.tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data/Persistent/Audio");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ testing.voice_file, .data = "a longer voice" });
    var sized: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    var again: Packages = .{ .paths = &.{package} };
    try std.testing.expect(try checkPackages(world.context(&sized), game_path, &again, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(sized.saw("info: " ++ testing.voice_file ++ ": expected 9 bytes, found 14."));
    try std.testing.expect(sized.noted("package misfit (voice): " ++ testing.voice_file ++ ": expected 9 bytes, found 14"));

    // With no voice files to leave out, nothing is asked.
    const plain = try world.at("plain.tar.zst");
    try testing.writePackage(allocator, io, plain, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    var quiet: Recorder = .init(allocator, &.{});
    var simple: Packages = .{ .paths = &.{plain} };
    try std.testing.expect(try checkPackages(world.context(&quiet), game_path, &simple, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(!simple.skip_voice);
}

test "voice files left as they were are listed after the update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writeVoicePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, try withPackage(allocator, game_path, package, &.{
        .{ .yes_no = true }, // Continue without the voice files?
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 1 }, // Basic check: the voice file is in the game's lists, but not in the game
        .{ .yes_no = true },
    }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));
    // The game is updated, and the voice file the game never had is still not there.
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!world.exists("game/" ++ testing.voice_file));
    // It is listed once the update has worked, and in the log.
    try std.testing.expect(recorder.saw("warning: 1 voice-pack file was left as it was:"));
    try std.testing.expect(recorder.saw("info: " ++ testing.voice_file));
    try std.testing.expect(recorder.noted("voice-pack file left as it was: " ++ testing.voice_file));
    // Left out of the game, it is a problem for the check, which says the update itself worked.
    try std.testing.expect(recorder.saw("warning: The check found 1 problem with the game files (listed above). The update itself is complete; `ZZZPSTools verify` checks again."));
}

test "what applying packages did is told after the update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "a_backup.tar.zst", .data = "12345" });
    const backup = try world.at("a_backup.tar.zst");
    const lost = try world.at("b_backup.tar.zst");

    var recorder: Recorder = .init(allocator, &.{});
    try reportPackageResult(world.context(&recorder), .{
        .finished_cut_short = true,
        .skipped_voice = &.{ "v/1.pck", "v/2.pck", "v/3.pck", "v/4.pck", "v/5.pck" },
        .backups = &.{ backup, lost },
        .check_problems = 3,
        .deleted_packages = 2,
    });
    try std.testing.expect(recorder.saw("info: Finished the update that was cut short."));
    // Three voice files are shown, the rest counted, and all of them go to the log.
    try std.testing.expect(recorder.saw("warning: 5 voice-pack files were left as they were:"));
    try std.testing.expect(recorder.saw("info: v/1.pck"));
    try std.testing.expect(recorder.saw("info: v/3.pck"));
    try std.testing.expect(!recorder.saw("v/4.pck"));
    try std.testing.expect(recorder.saw("info: …and 2 more (all are in ZZZPSTools.log)."));
    for ([_][]const u8{ "v/1.pck", "v/2.pck", "v/3.pck", "v/4.pck", "v/5.pck" }) |path| {
        try std.testing.expect(recorder.noted(try std.fmt.allocPrint(allocator, "voice-pack file left as it was: {s}", .{path})));
    }
    // Each backup is named and its size logged, when it can be told.
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "info: The files this update replaced are backed up in {s}.", .{backup})));
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "info: The files this update replaced are backed up in {s}.", .{lost})));
    try std.testing.expect(recorder.noted(try std.fmt.allocPrint(allocator, "backup {s}: 5 bytes", .{backup})));
    try std.testing.expect(recorder.noted(try std.fmt.allocPrint(allocator, "backup {s}: size unknown", .{lost})));
    try std.testing.expect(recorder.saw("warning: The check found 3 problems with the game files (listed above). The update itself is complete; `ZZZPSTools verify` checks again."));
    try std.testing.expect(recorder.noted("packages deleted after the update: 2"));
    try std.testing.expect(!recorder.saw("Stopped by Ctrl+C"));

    // Nothing to tell says nothing; only the log counts what was deleted.
    var quiet: Recorder = .init(allocator, &.{});
    try reportPackageResult(world.context(&quiet), .{});
    try std.testing.expectEqual(@as(usize, 0), quiet.log.written().len);
    try std.testing.expect(quiet.noted("packages deleted after the update: 0"));

    // One of each reads as one.
    var single: Recorder = .init(allocator, &.{});
    try reportPackageResult(world.context(&single), .{ .skipped_voice = &.{"v/1.pck"}, .check_problems = 1 });
    try std.testing.expect(single.saw("warning: 1 voice-pack file was left as it was:"));
    try std.testing.expect(single.saw("warning: The check found 1 problem with the game files (listed above)."));
    try std.testing.expect(!single.saw("…and"));
}

test "Ctrl+C during the package swap is reported, and the update carries on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();

    // The swap finished, so Zift returns a result (not an error): `applyUpdate` returns normally,
    // and `finish` saves the new build, so the game and state.zon agree.
    var recorder: Recorder = .init(allocator, &.{});
    try reportPackageResult(world.context(&recorder), .{ .stopped_after_swap = true });
    try std.testing.expect(recorder.saw("warning: Stopped by Ctrl+C after the game files were updated, so the steps after it (clean, check, deleting the package) were skipped."));
    try std.testing.expect(!recorder.saw("failure:"));
}

/// A pretend logger for the game of the setup tests, in a file beside it; its full path.
fn loggerFile(world: *World, name: []const u8, version: []const u8, extra: []const u8) ![]const u8 {
    const path = try world.at(name);
    try std.Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = path, .data = try logger_mod.fakeLogger(world.allocator, version, extra) });
    return path;
}

/// The answers up to and including the setup question's: Battle-stats, the first version, a game
/// folder, no live audio.
fn untilLogger(folder: []const u8) [5]zift.ScriptedPrompter.Answer {
    return .{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = folder }, .{ .yes_no = false } };
}

/// The answers before the question when setup runs again on the same game: no folder question.
fn againUntilLogger() [4]zift.ScriptedPrompter.Answer {
    return .{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } };
}

/// Setup again on the same game, switching to Upstream remielle: it asks nothing about the logger.
const to_upstream = [_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } };

/// Installs Battle-stats with the logger `extra` from a file, then removes ZZZPSTools' copy of
/// it, so only the game folder has it. Returns the logger's bytes.
fn installLoggerWithoutCopy(world: *World, game_path: []const u8, extra: []const u8) ![]const u8 {
    const io = std.testing.io;
    try testing.writeGame(world.allocator, io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "logger.dll", "CNBetaWin3.3.4", extra);
    var install: Recorder = .init(world.allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&install);
    if (!(try world.state()).combat_logger) return error.NotKept;
    try world.tmp.dir.deleteTree(io, "ZZZPSTools/logger");
    return std.Io.Dir.cwd().readFileAlloc(io, file, world.allocator, .limited(1 << 20));
}

test "setup switching to Upstream puts the normal thaumiel.dll in, and keeps a copy of the logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    const bytes = try installLoggerWithoutCopy(world, game_path, "a");

    var recorder: Recorder = .init(allocator, &to_upstream);
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one, so the normal thaumiel.dll went back in."));
    try std.testing.expect(recorder.saw("info: ZZZPSTools keeps its copy of the logger. After switching back to Battle-stats, `ZZZPSTools run --logger` turns it on."));
    const saved = try world.state();
    try std.testing.expectEqual(catalog.Source.remielle, saved.active.?.selection.source);
    try std.testing.expect(!saved.combat_logger);
    const dll = try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" });
    try std.testing.expect(!std.mem.eql(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20))));
    try std.testing.expectEqual(@as(?game.PatchProblem, null), try game.checkPatch(allocator, io, game_path, saved.patch_files));
    try std.testing.expectEqualSlices(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(io, try world.at("ZZZPSTools/logger/thaumiel.dll"), allocator, .limited(1 << 20)));
}

test "setup switching to Upstream stops before anything changes when the logger can't be copied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    const bytes = try installLoggerWithoutCopy(world, game_path, "a");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/logger", .data = "in the way" });
    const builds = world.builds.runs;

    var recorder: Recorder = .init(allocator, &to_upstream);
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("failure: thaumiel.dll in the game folder is a combat logger, and ZZZPSTools couldn't keep its own copy of it, so nothing was changed."));
    try std.testing.expectEqual(builds, world.builds.runs);
    const saved = try world.state();
    try std.testing.expectEqual(catalog.Source.battlestats, saved.active.?.selection.source);
    try std.testing.expect(saved.combat_logger);
    const dll = try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" });
    try std.testing.expectEqualSlices(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));
}

test "setup asks about the combat logger, and no skips it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{.{ .yes_no = false }}));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Do you have a combat logger (a custom thaumiel.dll)? [no]"));
    try std.testing.expect(!recorder.saw("combat logger"));
    try std.testing.expect(!world.exists("ZZZPSTools/logger"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "setup installs a logger from a file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "my logger.dll", "CNBetaWin3.3.4", "a");
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: The combat logger is installed."));
    const bytes = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, allocator, .limited(1 << 20));
    const dll = try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" });
    try std.testing.expectEqualSlices(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, dll, allocator, .limited(1 << 20)));
    const copy = try world.at("ZZZPSTools/logger/thaumiel.dll");
    try std.testing.expectEqualSlices(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(std.testing.io, copy, allocator, .limited(1 << 20)));
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    const sha = try net_mod.sha256File(std.testing.io, dll);
    try std.testing.expectEqualStrings(&sha, state_mod.loggerHash(saved).?);
}

test "setup's file question skips on Enter" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = "skip" } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("combat logger is installed"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "setup warns of a file that doesn't fit, and asks again on no" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    const old = try loggerFile(world, "old.dll", "CNBetaWin3.3.3", "a");
    const good = try loggerFile(world, "good.dll", "CNBetaWin3.3.4", "b");
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = old }, .{ .yes_no = false }, .{ .text = good } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("It was made for CNBetaWin3.3.3, but the game is CNBetaWin3.3.4, so it will switch itself off."));
    try std.testing.expect(recorder.asked("Use it anyway? [no]"));
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("", saved.logger_answered);
}

test "setup uses a file that doesn't fit when told to, and remembers that" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    const old = try loggerFile(world, "old.dll", "CNBetaWin3.3.3", "a");
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = old }, .{ .yes_no = true } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    const saved = try world.state();
    try std.testing.expect(saved.combat_logger);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.logger_answered);
}

test "setup warns when Node.js is missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    world.system.no_node = true;
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "good.dll", "CNBetaWin3.3.4", "a");
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.saw("warning: The combat logger needs Node.js"));
    try std.testing.expect((try world.state()).combat_logger);
}

test "setup with a logger kept offers keep, newer, off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const dll = try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" });
    const file = try loggerFile(world, "first.dll", "CNBetaWin3.3.4", "a");
    const first = try std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(1 << 20));
    var install: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&install);

    var keep: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 0 }}));
    try world.setup(&keep);
    try std.testing.expect(keep.finished());
    try std.testing.expect(keep.asked("Combat logger [Keep it (made for CNBetaWin3.3.4)]"));
    try std.testing.expect(keep.asked("  - Use a newer file..."));
    try std.testing.expect(keep.asked("  - Turn it off"));
    try std.testing.expect(!keep.saw("combat logger"));
    try std.testing.expectEqualSlices(u8, first, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);

    const newer_file = try loggerFile(world, "newer.dll", "CNBetaWin3.3.4", "b");
    const newer = try std.Io.Dir.cwd().readFileAlloc(io, newer_file, allocator, .limited(1 << 20));
    var replace: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = newer_file } }));
    try world.setup(&replace);
    try std.testing.expect(replace.finished());
    try std.testing.expectEqualSlices(u8, newer, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));

    // Enter at the file question changes nothing.
    var skipped: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = "skip" } }));
    try world.setup(&skipped);
    try std.testing.expect(skipped.finished());
    try std.testing.expectEqualSlices(u8, newer, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);

    var off: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 2 }}));
    try world.setup(&off);
    try std.testing.expect(off.finished());
    try std.testing.expect(off.saw("info: The combat logger is off. `ZZZPSTools run --logger` turns it back on."));
    try std.testing.expect(!std.mem.eql(u8, newer, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20))));
    try std.testing.expect(!(try world.state()).combat_logger);

    // Off, with a copy: it's offered again.
    var on: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 1 }}));
    try world.setup(&on);
    try std.testing.expect(on.finished());
    try std.testing.expect(on.asked("Combat logger [Leave it off]"));
    try std.testing.expect(on.asked("  - Turn it on (made for CNBetaWin3.3.4)"));
    try std.testing.expect(on.asked("  - Use a newer file..."));
    try std.testing.expect(on.saw("info: The combat logger is installed."));
    try std.testing.expectEqualSlices(u8, newer, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));

    var left: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 2 }}));
    try world.setup(&left);
    var leave: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 0 }}));
    try world.setup(&leave);
    try std.testing.expect(leave.finished());
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "setup's Turn it on checks the copy fits" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try std.Io.Dir.cwd().createDirPath(io, try world.at("ZZZPSTools/logger"));
    _ = game_path;
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try world.at("ZZZPSTools/logger/thaumiel.dll"), .data = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.3", "a") });
    var recorder: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Use it anyway? [no]"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "a logger that names no version leaves out the brackets" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try std.Io.Dir.cwd().createDirPath(io, try world.at("ZZZPSTools/logger"));
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = try world.at("ZZZPSTools/logger/thaumiel.dll"), .data = try logger_mod.fakeDll(allocator, &.{ "capture_battle_awake", "capture_battle_destroy" }) });
    var recorder: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 0 }}));
    try world.setup(&recorder);
    try std.testing.expect(recorder.asked("  - Turn it on"));
    try std.testing.expect(!recorder.asked("  - Turn it on ("));
}

test "setup on another game folder doesn't take the kept logger along or call it gone" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "first.dll", "CNBetaWin3.3.4", "a");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(1 << 20));
    var install: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&install);

    const other = try world.at("other");
    try testing.writeGame(allocator, io, other, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 1 }, .{ .text = other }, .{ .yes_no = false }, .{ .choose = 0 } });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Combat logger [Leave it off]"));
    try std.testing.expect(!recorder.saw("missing from the game folder"));
    try std.testing.expect(!(try world.state()).combat_logger);
    const dll = try std.fs.path.join(allocator, &.{ other, "thaumiel.dll" });
    try std.testing.expect(!std.mem.eql(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20))));
}

test "a logger missing from the same folder is put back by Keep it, with no second question" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "first.dll", "CNBetaWin3.3.4", "a");
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, file, allocator, .limited(1 << 20));
    var install: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&install);
    const dll = try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" });
    try std.Io.Dir.cwd().deleteFile(io, dll);

    var recorder: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .choose = 0 }}));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualSlices(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);
}

test "a logger missing with no copy says it's gone, then asks as if there were none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "first.dll", "CNBetaWin3.3.4", "a");
    var install: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try world.setup(&install);
    try std.Io.Dir.cwd().deleteFile(io, try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" }));
    try std.Io.Dir.cwd().deleteFile(io, try world.at("ZZZPSTools/logger/thaumiel.dll"));

    var recorder: Recorder = .init(allocator, &(againUntilLogger() ++ [_]zift.ScriptedPrompter.Answer{.{ .yes_no = false }}));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: The combat logger is missing from the game folder.\n"));
    try std.testing.expect(recorder.asked("Do you have a combat logger (a custom thaumiel.dll)? [no]"));
    try std.testing.expect(!(try world.state()).combat_logger);
}

test "nothing is written if setup stops before finish" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const file = try loggerFile(world, "first.dll", "CNBetaWin3.3.4", "a");
    world.builds.fail = .server;
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = file } }));
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(!world.exists("ZZZPSTools/logger"));
    try std.testing.expect(!world.exists("game/thaumiel.dll"));
}

test "a chosen file in the game folder itself survives finish" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const bytes = try logger_mod.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    const dll = try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = dll, .data = bytes });
    var recorder: Recorder = .init(allocator, &(untilLogger(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = dll } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualSlices(u8, bytes, try std.Io.Dir.cwd().readFileAlloc(io, dll, allocator, .limited(1 << 20)));
    try std.testing.expect((try world.state()).combat_logger);
}

test "upstream Remielle isn't asked about the logger" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, std.testing.io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = game_path }, .{ .yes_no = false } });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Do you have a combat logger"));
}

/// The Battle-stats entry for `version`, as the catalog would make it.
fn entryFor(version: []const u8) catalog.Entry {
    return .{
        .source = .battlestats,
        .client_version = version,
        .server = .{ .branch = "0.1.x", .commit = testing.battlestats_commit, .zig = "0.16.0" },
        .patch = .{ .branch = "master", .commit = testing.patch_commit, .zig = "0.16.0" },
        .exe_name = "ZenlessZoneZeroBeta.exe",
    };
}

test "a package swap that was cut short is explained, and the same package finishes it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const other = try world.at("other.zip");
    try testing.writePackage(allocator, io, other, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    try zift.testing.stopPackageSwapPartWay(allocator, io, package, game_path);
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, game_path));
    const selection = entryFor("CNBetaWin3.3.4");
    const finish_it = "info: To finish it, run the same command again with the same package files: it carries on where it stopped. Until then the game can't start.";
    const until_finished = "info: Until the update is finished the game can't start. Follow the advice above.";
    const way_out = "info: " ++ game.repair_hint;

    // Another package can't finish it: Zift says which can, and ZZZPSTools sends the player to
    // that, since Zift may as well have said the game must be installed again.
    var wrong: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, applyUpdate(world.context(&wrong), game_path, selection, .{ .packages = .{ .paths = &.{other} } }, null));
    try std.testing.expect(std.mem.indexOf(u8, wrong.zift_output.written(), "cut short while swapping files from zzz_3.3.3_3.3.4_hdiff.tar.zst") != null);
    try std.testing.expect(wrong.saw(until_finished));
    try std.testing.expect(wrong.saw(way_out));
    try std.testing.expect(!wrong.saw("run the same command again"));
    try std.testing.expect(!wrong.saw("failure:"));
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, game_path));

    // A swap that failed and couldn't be put back keeps the record too, and Zift explained it
    // (`error.Reported`): ZZZPSTools adds how to get out when it can't be finished.
    var conflict: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&conflict), game_path, "CNBetaWin3.3.4", &.{package}, 0, error.Reported));
    try std.testing.expect(conflict.saw(until_finished));
    try std.testing.expect(conflict.saw(way_out));

    // Ctrl+C is worded as such.
    var stopped: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&stopped), game_path, "CNBetaWin3.3.4", &.{package}, 0, error.Interrupted));
    try std.testing.expect(stopped.saw("warning: Stopped by Ctrl+C part-way through updating the game."));
    try std.testing.expect(stopped.saw(finish_it));
    try std.testing.expect(stopped.saw(way_out));
    try std.testing.expect(!stopped.saw("Nothing in the game was changed"));

    // Another error is worded too, never named.
    var damaged: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&damaged), game_path, "CNBetaWin3.3.4", &.{package}, 0, error.AccessDenied));
    try std.testing.expect(damaged.saw("failure: Windows denied access."));
    try std.testing.expect(damaged.saw(finish_it));
    try std.testing.expect(damaged.saw(way_out));

    // The same package finishes it, asking nothing: the game needs it.
    var finishing: Recorder = .init(allocator, &.{});
    try std.testing.expectEqual(@as(usize, 1), try applyUpdate(world.context(&finishing), game_path, selection, .{ .packages = .{ .paths = &.{package} } }, null));
    try std.testing.expect(finishing.finished());
    try std.testing.expect(finishing.saw("info: Finished the update that was cut short."));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data CNBetaWin3.3.4", try dataBlk(allocator, world));
}

test "setup finishes a cut-short package swap" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.cutShortSwap(allocator, io, game_path, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    // The half-swapped game doesn't fit the package, which is why only its versions are checked.
    var probe: Recorder = .init(allocator, &.{});
    var unfit: Packages = .{ .paths = &.{package} };
    try std.testing.expectError(error.Reported, checkPackages(world.context(&probe), game_path, &unfit, null, null, false));
    try std.testing.expect(probe.saw("failure: This package doesn't fit the game: 1 game file isn't what it expects."));

    // The same package, asked for at once: no "do you have an update file" question, and no
    // menu, since nothing is left to apply after the swap is finished.
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .text = package },
        .{ .yes_no = false }, // No other package
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: The game's last update with an hdiff package was cut short while swapping files. Finishing it needs the same package files."));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(!recorder.asked("Update file (.ziff) ["));
    try std.testing.expect(!recorder.asked("Do you have an update file"));
    try std.testing.expect(recorder.saw("info: Finished the update that was cut short."));
    try std.testing.expect(recorder.saw("info: The game is now CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));
    try std.testing.expect(!recorder.saw("failure:"));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data CNBetaWin3.3.4", try dataBlk(allocator, world));
    const saved = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", saved.active.?.selection.client_version);
    try std.testing.expect(world.exists("game/thaumiel.dll"));
    // The versions were all that was checked: the half-swapped game isn't compared with the package.
    try std.testing.expect(recorder.noted("package versions: unknown -> CNBetaWin3.3.4 (from version_info)"));
    try std.testing.expect(!recorder.noted("package misfit"));
}

test "an update file of the other kind can't finish an update that was cut short or stopped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    // A package swap that was cut short, and a .ziff given.
    const swap_world = try World.init(allocator);
    defer swap_world.deinit();
    const swap_game = try gameWithList(swap_world);
    const package = try swap_world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    try zift.testing.stopPackageSwapPartWay(allocator, io, package, swap_game);
    const ziff = try swap_world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    var cut_short: Recorder = .init(allocator, &.{
        .{ .choose = 0 },
        .{ .choose = 0 },
        .{ .choose = 0 },
        .{ .text = swap_game },
        .{ .text = ziff },
    });
    try std.testing.expectError(error.Reported, swap_world.setup(&cut_short));
    try std.testing.expect(cut_short.finished());
    try std.testing.expect(cut_short.saw("failure: That's a .ziff, but the update that was cut short used hdiff packages."));
    try std.testing.expect(cut_short.saw("info: Finishing it needs the same package files, in the same order."));
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, swap_game));
    try std.testing.expectEqual(@as(usize, 0), swap_world.builds.runs);

    // A .ziff update that was stopped, and a package given.
    const ziff_world = try World.init(allocator);
    defer ziff_world.deinit();
    const ziff_game = try gameWithList(ziff_world);
    const stopped = try ziff_world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, stopped, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    try zift.testing.stopUpdatePartWay(allocator, io, stopped, ziff_game);
    const other = try ziff_world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, other, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    var half_done: Recorder = .init(allocator, &.{
        .{ .choose = 0 },
        .{ .choose = 0 },
        .{ .choose = 0 },
        .{ .text = ziff_game },
        .{ .text = other },
    });
    try std.testing.expectError(error.Reported, ziff_world.setup(&half_done));
    try std.testing.expect(half_done.finished());
    try std.testing.expect(half_done.saw("failure: That's an hdiff package, but the update that was stopped used a .ziff."));
    try std.testing.expect(half_done.saw("info: Finishing it needs the same .ziff file."));
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .ziff), try zift.unfinishedUpdateKind(io, ziff_game));
    try std.testing.expectEqual(@as(usize, 0), ziff_world.builds.runs);
}

test "a cut-short swap that can't be finished isn't met with advice that contradicts Zift" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    try zift.testing.stopPackageSwapPartWay(allocator, io, package, game_path);
    // The built files are gone, as after a swap that couldn't be put back and was cleaned up.
    var game_dir = try world.tmp.dir.openDir(io, "game", .{ .iterate = true });
    defer game_dir.close(io);
    var work: std.ArrayList([]const u8) = .empty;
    var entries = game_dir.iterate();
    while (try entries.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, ".zift-work")) try work.append(allocator, try allocator.dupe(u8, entry.name));
    }
    try std.testing.expect(work.items.len != 0);
    for (work.items) |name| try game_dir.deleteTree(io, name);

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, applyUpdate(world.context(&recorder), game_path, entryFor("CNBetaWin3.3.4"), .{ .packages = .{ .paths = &.{package} } }, null));
    // Zift says it can't be finished and the game must be installed again; ZZZPSTools adds nothing
    // that says otherwise, only its own commands for getting out.
    try std.testing.expect(std.mem.indexOf(u8, recorder.zift_output.written(), "The update that was cut short can't be finished") != null);
    try std.testing.expect(std.mem.indexOf(u8, recorder.zift_output.written(), "To repair it, install the game again into a new folder, or, after reinstalling it over this folder, delete .zift-package-update and the .zift-work folders in the game folder.") != null);
    try std.testing.expect(recorder.saw("info: Until the update is finished the game can't start. Follow the advice above."));
    try std.testing.expect(recorder.saw("info: " ++ game.repair_hint));
    try std.testing.expect(!recorder.saw("run the same command again"));
    try std.testing.expect(!recorder.saw("it carries on where it stopped"));
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, game_path));
}

test "a damaged record of an update in progress is explained, whatever stopped the update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/.zift-package-update", .data = "not a record" });
    const plain = "failure: The record of a game update in progress (.zift-package-update in the game folder) is damaged. Install the game again, or delete that file if you're sure the last update finished.";
    const selection = entryFor("CNBetaWin3.3.4");
    const paths: []const []const u8 = &.{"C:\\dl\\one.zip"};

    // Setup looking at the game.
    var looking: Recorder = .init(allocator, &.{});
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    var cache: commits.Cache = .{};
    try std.testing.expectError(error.Reported, checkClient(world.context(&looking), commitContext(world.context(&looking), root, &cache), .{ .entries = &.{} }, game_path, selection, .version));
    try std.testing.expect(looking.saw(plain));

    // After an update stopped: what stopped it first, then the record, and nothing is hidden.
    var stopped: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&stopped), game_path, "CNBetaWin3.3.4", paths, 0, error.AccessDenied));
    const denied_at = std.mem.indexOf(u8, stopped.log.written(), "failure: Windows denied access.") orelse return error.TestUnexpectedResult;
    const record_at = std.mem.indexOf(u8, stopped.log.written(), plain) orelse return error.TestUnexpectedResult;
    try std.testing.expect(denied_at < record_at);
    var itself: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&itself), game_path, "CNBetaWin3.3.4", paths, 0, error.InvalidPackageMarker));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, itself.log.written(), plain));

    // A .ziff that stops: the same.
    var ziff: Recorder = .init(allocator, &.{});
    var missing_ziff = [_]Ziff{.{ .path = try world.at("missing.ziff") }};
    try std.testing.expectError(error.Reported, applyUpdate(world.context(&ziff), game_path, selection, .{ .ziffs = &missing_ziff }, null));
    try std.testing.expect(ziff.saw(plain));
}

test "an error after some packages were applied says which are done and which are not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const paths: []const []const u8 = &.{ "C:\\dl\\one.zip", "C:\\dl\\two.tar.zst", "C:\\dl\\three.zip" };

    // Some are applied: each side is named, and nothing is said to be unfinished.
    var some: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&some), game_path, "CNBetaWin3.3.4", paths, 2, error.Reported));
    try std.testing.expect(some.saw("failure: The game was updated with one.zip, two.tar.zst, but not with three.zip."));
    try std.testing.expect(some.saw("info: To finish, run `ZZZPSTools setup` again and give it the packages still to apply."));
    // Some are applied, and the game already reports the version wanted (a voice package left,
    // say): setup carries on and saves the build, and `update` applies the rest, since setup
    // wouldn't ask for packages the game's version doesn't need.
    var reached: Recorder = .init(allocator, &.{});
    try explainStoppedPackages(world.context(&reached), game_path, "CNBetaWin3.3.3", paths, 2, error.Reported);
    try std.testing.expect(reached.saw("warning: three.zip wasn't applied. To apply it, run `ZZZPSTools update C:\\dl\\three.zip`."));
    try std.testing.expect(!reached.saw("ZZZPSTools setup"));
    try std.testing.expect(!reached.saw("failure:"));
    var reached_two: Recorder = .init(allocator, &.{});
    const spaced: []const []const u8 = &.{ "C:\\dl\\one.zip", "C:\\my downloads\\two.tar.zst", "C:\\dl\\three.zip" };
    try explainStoppedPackages(world.context(&reached_two), game_path, "CNBetaWin3.3.3", spaced, 1, error.Interrupted);
    try std.testing.expect(reached_two.saw("warning: two.tar.zst, three.zip weren't applied. To apply them, run `ZZZPSTools update \"C:\\my downloads\\two.tar.zst\" C:\\dl\\three.zip`."));
    // A cancel after the first was finished from a cut-short swap leaves the game moved too.
    var cancelled: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, explainStoppedPackages(world.context(&cancelled), game_path, "CNBetaWin3.3.4", paths, 1, error.Aborted));
    try std.testing.expect(cancelled.saw("failure: The game was updated with one.zip, but not with two.tar.zst, three.zip."));
    try std.testing.expect(!cancelled.saw("Cancelled."));

    // None is applied: the error is passed on as it is. A cancel says nothing more ("Cancelled."
    // follows); any other stop says the game wasn't changed (spec 3.6).
    const unchanged = "info: Nothing in the game was changed; run the same command again to start over.";
    var none: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Aborted, explainStoppedPackages(world.context(&none), game_path, "CNBetaWin3.3.4", paths, 0, error.Aborted));
    try std.testing.expectEqual(@as(usize, 0), none.log.written().len);
    for ([_]anyerror{ error.Reported, error.Interrupted, error.AccessDenied }) |err| {
        var refused: Recorder = .init(allocator, &.{});
        try std.testing.expectError(err, explainStoppedPackages(world.context(&refused), game_path, "CNBetaWin3.3.4", paths, 0, err));
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, refused.log.written(), "\n"));
        try std.testing.expect(refused.saw(unchanged));
    }

    // All are applied and an error came after: it stands when the game now reports the wanted
    // version, and otherwise the error is passed on as it is.
    var stands: Recorder = .init(allocator, &.{});
    try explainStoppedPackages(world.context(&stands), game_path, "CNBetaWin3.3.3", paths, 3, error.AccessDenied);
    try std.testing.expect(stands.saw("warning: The game was updated, but the steps after the update (clean, check, deleting the package) didn't finish."));
    try std.testing.expect(stands.saw("failure: Windows denied access."));
    var differs: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.AccessDenied, explainStoppedPackages(world.context(&differs), game_path, "CNBetaWin3.3.4", paths, 3, error.AccessDenied));
    try std.testing.expectEqual(@as(usize, 0), differs.log.written().len);
    // Running out of memory or being cancelled is never turned into a message.
    try std.testing.expectError(error.OutOfMemory, explainStoppedPackages(world.context(&differs), game_path, "CNBetaWin3.3.3", paths, 3, error.OutOfMemory));
    try std.testing.expectError(error.Canceled, explainStoppedPackages(world.context(&differs), game_path, "CNBetaWin3.3.3", paths, 3, error.Canceled));
}

/// Answers as `recorder` does, and raises the stop flag, as Ctrl+C would, once "Start the
/// update?" is answered: a stop before anything in the game changes.
const StopAtStart = struct {
    recorder: *Recorder,

    fn prompter(self: *StopAtStart) zift.Prompter {
        return .{ .context = self, .vtable = &vtable };
    }

    const vtable: zift.Prompter.VTable = .{ .yesNo = yesNo, .choose = choose, .text = text, .toggles = toggles };

    fn inner(context: ?*anyopaque) zift.Prompter {
        const self: *StopAtStart = @ptrCast(@alignCast(context.?));
        return self.recorder.events().prompter;
    }

    fn yesNo(context: ?*anyopaque, label: []const u8, default: bool) anyerror!bool {
        const answer = try inner(context).yesNo(label, default);
        if (std.mem.eql(u8, label, "Start the update?")) zift.requestStop();
        return answer;
    }

    fn choose(context: ?*anyopaque, label: []const u8, choices: []const []const u8, default: usize) anyerror!usize {
        return inner(context).choose(label, choices, default);
    }

    fn text(context: ?*anyopaque, label: []const u8, default: ?[]const u8) anyerror![]const u8 {
        return inner(context).text(label, default);
    }

    fn toggles(context: ?*anyopaque, title: []const u8, items: []zift.ToggleItem) anyerror!void {
        return inner(context).toggles(title, items);
    }
};

test "Ctrl+C before the first swap says the game wasn't changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    defer zift.clearStop();
    var recorder: Recorder = .init(allocator, try withPackage(allocator, game_path, package, &.{
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true }, // Start the update? Then Ctrl+C, before Zift reads the package again.
    }));
    var stop: StopAtStart = .{ .recorder = &recorder };
    var ctx = world.context(&recorder);
    ctx.events.prompter = stop.prompter();
    try std.testing.expectError(error.Interrupted, run(ctx));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: Nothing in the game was changed; run the same command again to start over."));
    try std.testing.expect(!recorder.saw("To finish"));
    // The game, its files and state.zon are as they were.
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data", try dataBlk(allocator, world));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expect((try world.state()).active == null);
    try std.testing.expect(!world.exists("game/thaumiel.dll"));
}

test "a package's facts go to the log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const size = (try std.Io.Dir.cwd().statFile(io, package, .{})).size;

    var recorder: Recorder = .init(allocator, &.{});
    var packages: Packages = .{ .paths = &.{package} };
    try std.testing.expect(try checkPackages(world.context(&recorder), game_path, &packages, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(recorder.noted("package "));
    // Besides data.blk, the package writes its pkg_version and version_info whole.
    try std.testing.expect(recorder.noted(try std.fmt.allocPrint(allocator, "package {s}: {d} bytes, tar.zst, 1 patches, 3 full files, 0 deletions (0 not in the game)", .{ package, size })));
    try std.testing.expect(recorder.noted("package versions: CNBetaWin3.3.3 -> CNBetaWin3.3.4 (from version_info)"));
    try std.testing.expect(recorder.noted("package space: "));
    try std.testing.expect(recorder.noted(" bytes needed, 107374182400 free"));
    try std.testing.expect(recorder.noted("reading the packages took "));
    try std.testing.expect(recorder.noted(" s\n"));
    // The summary is kept for applying them.
    const summary = packages.summary.?;
    try std.testing.expectEqual(@as(usize, 1), summary.packages.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", summary.target_version);

    // Two packages, as a ZIP and a tar.zst, with deletions of a file the game has and one it hasn't;
    // the second says its version only by what it does to resources.assets.
    const first = try world.at("first.zip");
    try zift.testing.writeHdiffPackage(allocator, io, first, .{
        .format = .zip,
        .patches = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = try testing.resources(allocator, "CNBetaWin3.3.3"), .new = try testing.resources(allocator, "CNBetaWin3.3.4") }},
        .deletions = &.{ "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", "gone.bin" },
    });
    var by_assets: Recorder = .init(allocator, &.{});
    var one: Packages = .{ .paths = &.{first} };
    try std.testing.expect(try checkPackages(world.context(&by_assets), game_path, &one, "CNBetaWin3.3.3", null, false));
    try std.testing.expect(by_assets.noted(", zip, 1 patches, 1 full files, 2 deletions (1 not in the game)"));
    try std.testing.expect(by_assets.noted("package versions: CNBetaWin3.3.3 -> CNBetaWin3.3.4 (from resources.assets)"));

    // Free space that can't be told isn't a reason to refuse.
    var unknown_world: Recorder = .init(allocator, &.{});
    var unknown: Packages = .{ .paths = &.{package} };
    var ctx = world.context(&unknown_world);
    ctx.free_space = unknownSpace;
    try std.testing.expect(try checkPackages(ctx, game_path, &unknown, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(unknown_world.noted(" bytes needed, free space unknown"));
}

test "too little free space for a package is refused before the builds" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    world.free_space = noRoom;
    var recorder: Recorder = .init(allocator, try withPackage(allocator, game_path, package, &.{}));
    try std.testing.expectError(error.Reported, world.setup(&recorder));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("failure: Not enough free space on "));
    try std.testing.expect(recorder.saw(" to update the game: it needs "));
    try std.testing.expect(recorder.saw(", and 10 bytes is free. Free up space and run it again."));
    try std.testing.expect(recorder.noted("package space: "));
    try std.testing.expect(!recorder.saw("Setup needs"));
    try std.testing.expectEqual(@as(usize, 0), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect((try world.state()).active == null);
}

test "game files that don't fit are listed three at a time, and all go to the log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    // Five patches of game files the game doesn't have.
    var patches: std.ArrayList(zift.testing.Patch) = .empty;
    for (0..5) |index| try patches.append(allocator, .{ .path = try std.fmt.allocPrint(allocator, "ZenlessZoneZeroBeta_Data/Extra{d}.bin", .{index}), .old = "old", .new = "new" });
    const many = try world.at("many.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, many, .{ .patches = patches.items, .version_info = "CNBetaWin3.3.4" });

    var one: Recorder = .init(allocator, &.{});
    var alone: Packages = .{ .paths = &.{many} };
    try std.testing.expect(!try checkPackagesOrReported(world.context(&one), game_path, &alone, "CNBetaWin3.3.3", "CNBetaWin3.3.4"));
    try std.testing.expect(one.saw("failure: This package doesn't fit the game: 5 game files aren't what it expects."));
    try std.testing.expect(one.saw("info: ZenlessZoneZeroBeta_Data/Extra0.bin: missing."));
    try std.testing.expect(one.saw("info: ZenlessZoneZeroBeta_Data/Extra2.bin: missing."));
    try std.testing.expect(!one.saw("Extra3.bin: missing."));
    try std.testing.expect(one.saw("info: …and 2 more (all are in ZZZPSTools.log)."));
    for (0..5) |index| {
        try std.testing.expect(one.noted(try std.fmt.allocPrint(allocator, "package misfit (game): ZenlessZoneZeroBeta_Data/Extra{d}.bin: expected 3 bytes, found missing", .{index})));
    }

    // With two packages the words are plural.
    const next = try world.at("next.zip");
    try testing.writePackage(allocator, io, next, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var two: Recorder = .init(allocator, &.{});
    var both: Packages = .{ .paths = &.{ many, next } };
    try std.testing.expect(!try checkPackagesOrReported(world.context(&two), game_path, &both, "CNBetaWin3.3.3", "CNBetaWin3.3.5"));
    try std.testing.expect(two.saw("failure: These packages don't fit the game: 5 game files aren't what it expects."));

    // Exactly three are all shown, with no "and more" row.
    var three_patches = patches;
    three_patches.items.len = 3;
    const three = try world.at("three.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, three, .{ .patches = three_patches.items, .version_info = "CNBetaWin3.3.4" });
    var shown: Recorder = .init(allocator, &.{});
    var few: Packages = .{ .paths = &.{three} };
    try std.testing.expect(!try checkPackagesOrReported(world.context(&shown), game_path, &few, "CNBetaWin3.3.3", "CNBetaWin3.3.4"));
    try std.testing.expect(shown.saw("3 game files aren't what it expects."));
    try std.testing.expect(shown.saw("Extra2.bin: missing."));
    try std.testing.expect(!shown.saw("…and"));
}

/// `checkPackages`, with a fit or room refusal (`error.Reported`, explained) taken as false too.
fn checkPackagesOrReported(ctx: Context, folder: []const u8, packages: *Packages, from: ?[]const u8, to: ?[]const u8) !bool {
    return checkPackages(ctx, folder, packages, from, to, false) catch |err| switch (err) {
        error.Reported => return false,
        else => |e| return e,
    };
}

test "finishing a cut-short swap checks the versions only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    // Fits nothing, needs voice files the game hasn't, and there's no room.
    const package = try world.at("zzz_3.3.10_3.3.4_hdiff.tar.zst");
    try testing.writeVoicePackage(allocator, io, package, "CNBetaWin3.3.10", "CNBetaWin3.3.4");
    world.free_space = noRoom;

    var recorder: Recorder = .init(allocator, &.{});
    var packages: Packages = .{ .paths = &.{package} };
    // The half-swapped game can't say its version.
    try std.testing.expect(try checkPackages(world.context(&recorder), game_path, &packages, null, "CNBetaWin3.3.4", true));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("doesn't fit"));
    try std.testing.expect(!recorder.saw("voice-pack"));
    try std.testing.expect(!recorder.saw("free space"));
    // The game isn't even compared with the packages.
    try std.testing.expect(!recorder.noted("package misfit"));
    try std.testing.expect(!recorder.noted("package space:"));
    try std.testing.expect(!packages.skip_voice);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", packages.summary.?.target_version);
    try std.testing.expect(recorder.noted("package versions: unknown -> CNBetaWin3.3.4 (from version_info)"));

    // The versions are still checked.
    var wrong: Recorder = .init(allocator, &.{});
    var again: Packages = .{ .paths = &.{package} };
    try std.testing.expect(!try checkPackages(world.context(&wrong), game_path, &again, null, "CNBetaWin3.3.5", true));
    try std.testing.expect(wrong.saw("failure: That package updates the game to CNBetaWin3.3.4, not CNBetaWin3.3.5."));
}

test "several packages are checked together, and a package that names its source is checked against the game" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const first = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, first, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const second = try world.at("zzz_3.3.4_3.3.5_hdiff.zip");
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    var fine: Recorder = .init(allocator, &.{});
    var both: Packages = .{ .paths = &.{ first, second } };
    try std.testing.expect(try checkPackages(world.context(&fine), game_path, &both, "CNBetaWin3.3.3", "CNBetaWin3.3.5", false));
    try std.testing.expectEqual(@as(usize, 2), both.summary.?.packages.len);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", both.summary.?.target_version);

    var wrong: Recorder = .init(allocator, &.{});
    var chosen: Packages = .{ .paths = &.{ first, second } };
    try std.testing.expect(!try checkPackages(world.context(&wrong), game_path, &chosen, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(wrong.saw("failure: Those packages update the game to CNBetaWin3.3.5, not CNBetaWin3.3.4."));

    // Without a version wanted, any target is accepted (update reads it from the packages).
    var open: Recorder = .init(allocator, &.{});
    var any: Packages = .{ .paths = &.{first} };
    try std.testing.expect(try checkPackages(world.context(&open), game_path, &any, "CNBetaWin3.3.3", null, false));

    // A package made by Zift says where it starts.
    const sourced = try world.at("sourced.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, sourced, .{
        .patches = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = try testing.resources(allocator, "CNBetaWin3.3.2"), .new = try testing.resources(allocator, "CNBetaWin3.3.4") }},
        .extra = &.{.{ .path = ".zift-source-v1.json", .data = "{\"software\":\"zzz\",\"version\":\"CNBetaWin3.3.2\"}" }},
        .version_info = "CNBetaWin3.3.4",
    });
    var mismatch: Recorder = .init(allocator, &.{});
    var from_other: Packages = .{ .paths = &.{sourced} };
    try std.testing.expect(!try checkPackages(world.context(&mismatch), game_path, &from_other, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(mismatch.saw("failure: That package updates CNBetaWin3.3.2 -> CNBetaWin3.3.4, but the game is CNBetaWin3.3.3."));
    var match: Recorder = .init(allocator, &.{});
    var from_here: Packages = .{ .paths = &.{sourced} };
    try std.testing.expect(try checkPackages(world.context(&match), game_path, &from_here, "CNBetaWin3.3.2", "CNBetaWin3.3.4", false));

    // Only the first package starts from the game; a later one starts from what the first leaves.
    var chain: Recorder = .init(allocator, &.{});
    var after_first: Packages = .{ .paths = &.{ first, sourced } };
    try std.testing.expect(try checkPackages(world.context(&chain), game_path, &after_first, "CNBetaWin3.3.3", null, false));
}

test "a package that can't be used is explained in plain words, with the file named" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    const good = try world.at("good.tar.zst");
    try testing.writePackage(allocator, io, good, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    // A full game, not an update package: the second file is the one named.
    const full_game = try world.at("full-game.zip");
    try zift.testing.writeZip(allocator, io, full_game, &.{.{ .path = "ZenlessZoneZeroBeta.exe", .data = "exe" }});
    try expectUnusable(world, game_path, &.{ good, full_game }, try std.fmt.allocPrint(allocator, "failure: {s} isn't an update package: it has no hdifffiles.txt. If it's a full game, run `ZZZPSTools setup` and pick \"A full-client archive (.zip or .tar.zst) to unpack\".", .{full_game}));

    // A download cut short.
    const whole = try world.tmp.dir.readFileAlloc(io, "good.tar.zst", allocator, .limited(1 << 20));
    try world.tmp.dir.writeFile(io, .{ .sub_path = "cut.tar.zst", .data = whole[0 .. whole.len / 2] });
    const cut = try world.at("cut.tar.zst");
    try expectUnusable(world, game_path, &.{cut}, try std.fmt.allocPrint(allocator, "failure: {s} is damaged or incomplete, so it can't be used. Download it again.", .{cut}));

    // Nothing says which version it leads to: it leaves the game's own, which isn't the one wanted.
    const unversioned = try world.at("unversioned.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, unversioned, .{ .files = &.{.{ .path = "new.txt", .data = "new" }} });
    try expectUnusable(world, game_path, &.{unversioned}, "failure: That package doesn't change the game's version (it stays CNBetaWin3.3.3), so it can't update the game to CNBetaWin3.3.4.");
    const also_unversioned = try world.at("also-unversioned.zip");
    try zift.testing.writeHdiffPackage(allocator, io, also_unversioned, .{ .format = .zip, .files = &.{.{ .path = "other.txt", .data = "other" }} });
    try expectUnusable(world, game_path, &.{ unversioned, also_unversioned }, "failure: Those packages don't change the game's version (it stays CNBetaWin3.3.3), so they can't update the game to CNBetaWin3.3.4.");
    // And the game's own version can't be read either.
    const assets = "game/ZenlessZoneZeroBeta_Data/resources.assets";
    const kept = try world.tmp.dir.readFileAlloc(io, assets, allocator, .limited(1024));
    try world.tmp.dir.writeFile(io, .{ .sub_path = assets, .data = "no version here" });
    try expectUnusable(world, game_path, &.{unversioned}, try std.fmt.allocPrint(allocator, "failure: Can't tell which version {s} updates the game to: it has no version_info, doesn't update resources.assets, and the game's own version can't be read.", .{unversioned}));
    try world.tmp.dir.writeFile(io, .{ .sub_path = assets, .data = kept });

    // The version is only in a resources.assets patch, and the patch doesn't fit the game's file.
    const unfit = try world.at("unfit.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, unfit, .{
        .patches = &.{.{ .path = "ZenlessZoneZeroBeta_Data/resources.assets", .old = try testing.resources(allocator, "CNBetaWin3.3.10"), .new = try testing.resources(allocator, "CNBetaWin3.3.4") }},
    });
    try expectUnusable(world, game_path, &.{unfit}, try std.fmt.allocPrint(allocator, "failure: {s} can't tell which version it leads to, because the game's resources.assets isn't the one it expects.", .{unfit}));

    // The same file twice, reached by one path.
    try expectUnusable(world, game_path, &.{ good, good }, try std.fmt.allocPrint(allocator, "failure: {s} was given twice.", .{good}));

    // Some other trouble reading the file: named, with its plain reason.
    const gone = try world.at("gone.tar.zst");
    try expectUnusable(world, game_path, &.{gone}, try std.fmt.allocPrint(allocator, "failure: Can't read {s} as an update package.", .{gone}));
    try expectUnusable(world, game_path, &.{gone}, "failure: A file or folder it needs is missing.");
}

/// Checks `paths` against the game and expects the check to say `text` and refuse them (false).
fn expectUnusable(world: *World, game_path: []const u8, paths: []const []const u8, text: []const u8) !void {
    var recorder: Recorder = .init(world.allocator, &.{});
    var packages: Packages = .{ .paths = paths };
    try std.testing.expect(!try checkPackages(world.context(&recorder), game_path, &packages, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(packages.summary == null);
    try std.testing.expect(recorder.saw(text));
    try std.testing.expect(!recorder.saw("Something unexpected"));
}

test "a damaged file list in the game is explained, and is the game's problem" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try gameWithList(world);
    // The game's lists are read to tell game files from voice-pack files, once something doesn't fit.
    const package = try world.at("misfit.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.10", "CNBetaWin3.3.4");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/pkg_version", .data = "this is not a file list" });

    var recorder: Recorder = .init(allocator, &.{});
    var packages: Packages = .{ .paths = &.{package} };
    try std.testing.expectError(error.Reported, checkPackages(world.context(&recorder), game_path, &packages, "CNBetaWin3.3.3", "CNBetaWin3.3.4", false));
    try std.testing.expect(recorder.saw("failure: The game's own file list (pkg_version) is damaged, so the update can't be checked. Installing the game again fixes the list."));
    try std.testing.expect(!recorder.saw("verify"));
    try std.testing.expect(!recorder.saw("as an update package"));
    try std.testing.expect(recorder.noted("error behind that message: InvalidExpectedState"));
}

const live_sfx_rel = "ZenlessZoneZero_Data\\StreamingAssets\\Audio\\Windows\\Full\\SoundBank_SFX_0.pck";

/// A pretend live game in `Live` beside the ZZZPSTools folder, which HoYoPlay's registry names.
fn liveGame(world: *World) ![]const u8 {
    const allocator = world.allocator;
    const io = std.testing.io;
    const live = try layout_mod.cleanPath(allocator, io, try world.at("Live"));
    for ([_][2][]const u8{
        .{ live_sfx_rel, "live sfx" },
        .{ "ZenlessZoneZero_Data\\Persistent\\Audio\\Windows\\Full\\En\\SoundBank_En_0.pck", "live english" },
    }) |file| {
        const full = try std.fs.path.join(allocator, &.{ live, file[0] });
        try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(full).?);
        try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = full, .data = file[1] });
    }
    world.system.registry = try allocator.dupe(testing.FakeSystem.RegValue, &.{.{ .key = "Software\\Cognosphere\\HYP\\1_0\\nap_cn", .value = "GameInstallPath", .data = live }});
    return live;
}

/// Setup's answers for a game already at the newest version, up to the live-audio question.
fn untilLiveAudio(folder: []const u8) [4]zift.ScriptedPrompter.Answer {
    return .{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .text = folder } };
}

test "setup asks about live audio, finds the live game and copies its audio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const live = try liveGame(world);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &(untilLiveAudio(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .yes_no = true }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: Live audio: the beta can play with the voices and sound effects of the live game installed on this PC. Its audio (about 14 GB) is copied once into the game folder. The newest agents of the beta's own version stay silent with it."));
    try std.testing.expect(recorder.asked("Use the live game's voices and sounds? [no]"));
    try std.testing.expect(recorder.asked(try std.fmt.allocPrint(allocator, "Use the live game in {s}? [yes]", .{live})));
    try std.testing.expect(recorder.saw("info: The live game's audio is 20 bytes; the game's drive has"));
    try std.testing.expect(recorder.saw("success: Live audio is on. It goes in each time you `run`."));
    try std.testing.expectEqualStrings("live sfx", try world.tmp.dir.readFileAlloc(io, "game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck", allocator, .unlimited));
    try std.testing.expectEqualStrings("live english", try world.tmp.dir.readFileAlloc(io, "game/live-audio/live/Persistent/Windows/Full/En/SoundBank_En_0.pck", allocator, .unlimited));
    const saved = (try world.state()).live_audio.?;
    try std.testing.expect(saved.on);
    try std.testing.expectEqualStrings(live, saved.live_folder);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, game_path), saved.game_folder);
    try std.testing.expectEqual(@as(usize, 64), saved.live_print.len);
}

test "a no to live audio changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try liveGame(world);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &(untilLiveAudio(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = false }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!world.exists("game/live-audio"));
    try std.testing.expect((try world.state()).live_audio == null);
}

test "no live game found asks for its folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    const not_live = try world.at("NotLive");
    try std.Io.Dir.cwd().createDirPath(io, not_live);
    var recorder: Recorder = .init(allocator, &(untilLiveAudio(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .text = not_live }, .{ .text = "" }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Live game folder (the one with ZenlessZoneZero.exe) []\n  = folder\n"));
    try std.testing.expect(recorder.asked("Live game folder (the one with ZenlessZoneZero.exe)"));
    try std.testing.expect(recorder.saw("has no ZenlessZoneZero_Data\\StreamingAssets\\Audio, so it isn't the live game."));
    try std.testing.expect(recorder.saw("info: Live audio stays off."));
    try std.testing.expect(recorder.saw("success: Setup complete."));
    try std.testing.expect((try world.state()).live_audio == null);
}

test "the script's copy is taken over" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const live = try liveGame(world);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    // The script's copy, made as its SETUP does (times kept).
    const p = try liveaudio.paths(allocator, try layout_mod.cleanPath(allocator, io, game_path), "ZenlessZoneZeroBeta.exe");
    var quiet: Recorder = .init(allocator, &.{});
    try livecopy.mirror(allocator, io, quiet.events(), live, p);
    const copied = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" }), .{});

    var recorder: Recorder = .init(allocator, &(untilLiveAudio(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .yes_no = true }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: The LiveAudio script's copy of the live audio is in the game folder; ZZZPSTools uses it as it is."));
    try std.testing.expect(recorder.saw("info: From now on, start the game with `ZZZPSTools run` only; don't use the script's START, SETUP or RESTORE any more."));
    try std.testing.expect(recorder.saw("success: Live audio is on."));
    const after = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(allocator, &.{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" }), .{});
    try std.testing.expectEqual(copied.inode, after.inode);
}

test "a live game that's running stops only live audio" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try liveGame(world);
    world.system.others = &.{.{ .pid = 77, .name = "ZenlessZoneZero.exe" }};
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &(untilLiveAudio(game_path) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .yes_no = true }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: The live game is running. Close it first: its audio is only copied while it's closed."));
    try std.testing.expect(recorder.saw("info: Live audio stays off. Turn it on later with `ZZZPSTools live-audio on`."));
    try std.testing.expect(recorder.saw("success: Setup complete."));
    try std.testing.expect(!(try world.state()).live_audio.?.on);
    try std.testing.expect(!world.exists("game/live-audio/live"));
}

test "a new game folder on the same drive takes the copy along" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try liveGame(world);
    const first = try world.at("first");
    try testing.writeGame(allocator, io, first, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &(untilLiveAudio(first) ++ [_]zift.ScriptedPrompter.Answer{ .{ .yes_no = true }, .{ .yes_no = true }, .{ .yes_no = false } }));
    try world.setup(&recorder);
    const copied = try world.tmp.dir.statFile(io, "first/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck", .{});

    const second = try world.at("second");
    try testing.writeGame(allocator, io, second, "CNBetaWin3.3.4");
    // Game: "A game folder I already have" comes after "Keep the current game folder".
    var again: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 1 }, .{ .text = second }, .{ .yes_no = true }, .{ .yes_no = true }, .{ .yes_no = false } });
    try world.setup(&again);
    try std.testing.expect(again.finished());
    try std.testing.expect(again.asked("Use the live game's voices and sounds? [yes]"));
    try std.testing.expect(!world.exists("first/live-audio"));
    const moved = try world.tmp.dir.statFile(io, "second/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck", .{});
    try std.testing.expectEqual(copied.inode, moved.inode);
    try std.testing.expectEqualStrings(try layout_mod.cleanPath(allocator, io, second), (try world.state()).live_audio.?.game_folder);
}

test "live-audio on finds the live game and copies, and off remembers it and can delete the copy" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    const live = try liveGame(world);
    _ = try world.installed();

    var on: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try livesetup.command(world.context(&on), "on");
    try std.testing.expect(on.finished());
    try std.testing.expect(on.asked(try std.fmt.allocPrint(allocator, "Use the live game in {s}? [yes]", .{live})));
    try std.testing.expect(!on.asked("Use the live game's voices and sounds?"));
    try std.testing.expect(on.saw("success: Live audio is on. It goes in each time you `run`."));
    try std.testing.expect(world.exists("game/live-audio/live/StreamingAssets/Windows/Full/SoundBank_SFX_0.pck"));
    try std.testing.expect((try world.state()).live_audio.?.on);

    var off: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try livesetup.command(world.context(&off), "off");
    try std.testing.expect(off.finished());
    try std.testing.expect(off.asked("Delete the live audio copy (20 bytes) too? [no]"));
    try std.testing.expect(off.saw("info: Live audio is off."));
    try std.testing.expect(!world.exists("game/live-audio/live"));
    const saved = (try world.state()).live_audio.?;
    try std.testing.expect(!saved.on);
    try std.testing.expectEqualStrings(live, saved.live_folder);

    // No answer given: it says how it is and asks.
    var asked: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try livesetup.command(world.context(&asked), null);
    try std.testing.expect(asked.saw("info: Live audio: off"));
    try std.testing.expect(asked.asked("Use the live game's voices and sounds? [no]"));
}

test "live-audio on takes over a session the script left open" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const live = try liveGame(world);
    const game_path = try world.installed();
    // The script's folder with its session left open: its store, its copy, the game's sound
    // file swapped for the live one.
    const p = try liveaudio.paths(allocator, try layout_mod.cleanPath(allocator, io, game_path), "ZenlessZoneZeroBeta.exe");
    const sfx = try std.fs.path.join(allocator, &.{ p.streaming, "Windows\\Full\\SoundBank_SFX_0.pck" });
    try std.Io.Dir.cwd().createDirPath(io, std.fs.path.dirname(sfx).?);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = sfx, .data = "beta sfx" });
    try liveaudio.makeStore(allocator, io, p);
    var quiet: Recorder = .init(allocator, &.{});
    try livecopy.mirror(allocator, io, quiet.events(), live, p);
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = p.session, .data = "" });
    try std.Io.Dir.cwd().deleteFile(io, sfx);
    try win.hardLink(allocator, try std.fs.path.join(allocator, &.{ p.live_sa, "Windows\\Full\\SoundBank_SFX_0.pck" }), sfx);

    // Other commands refuse while live audio isn't set up in ZZZPSTools.
    var refused: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, livesetup.settle(allocator, io, refused.events(), world.system.system(), try world.state()));

    var on: Recorder = .init(allocator, &.{.{ .yes_no = true }});
    try livesetup.command(world.context(&on), "on");
    try std.testing.expect(on.finished());
    try std.testing.expect(on.saw("info: The LiveAudio script's copy of the live audio is in the game folder; ZZZPSTools uses it as it is."));
    try std.testing.expect(on.saw("success: Live audio is on."));
    try std.testing.expectEqualStrings("beta sfx", try std.Io.Dir.cwd().readFileAlloc(io, sfx, allocator, .unlimited));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, io, p));
}

test "setup asks about new characters only when the build changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    const selection = (try world.state()).active.?.selection;
    try items_mod.writeSampleSource(io, std.Io.Dir.cwd(), try (layout_mod.Layout{ .root = world.root }).serverSource(allocator, io, selection));
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    try data.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = try savefile.sample(allocator, .{ .characters = &.{1011} }) });

    // Same version, same build folder: nothing new, so nothing asked.
    var same: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false } });
    try world.setup(&same);
    try std.testing.expect(!same.asked("Add the"));
    try std.testing.expect(same.finished());

    // The same server with a newer patch is a new build folder.
    try testing.addNewerBattlestats(allocator, &world.fake, testing.battlestats_commit, step_patch, "CNBetaWin3.3.4");
    var changed: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false }, .{ .yes_no = true } });
    try world.setup(&changed);
    try std.testing.expect(changed.asked("Add the new character to UID 666's save? (Character 1991) [yes]"));
    try std.testing.expect(changed.finished());
    const said = changed.log.written();
    try std.testing.expect(std.mem.indexOf(u8, said, "Added Character 1991").? < std.mem.indexOf(u8, said, "Setup complete.").?);
}

/// The world of the test above: installed, character 1991 in the sample server and new to a player's save.
fn worldWithNewCharacter(allocator: std.mem.Allocator) !*World {
    const io = std.testing.io;
    const world = try World.init(allocator);
    _ = try world.installed();
    const selection = (try world.state()).active.?.selection;
    try items_mod.writeSampleSource(io, std.Io.Dir.cwd(), try (layout_mod.Layout{ .root = world.root }).serverSource(allocator, io, selection));
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    try data.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = try savefile.sample(allocator, .{ .characters = &.{1011} }) });
    return world;
}

/// Tests: the recorder's events, noting whether progress for rotations and pictures was shown.
pub const Progress = struct {
    recorder: *Recorder,
    pictures_shown: bool = false,

    pub fn events(self: *Progress) Events {
        var e = self.recorder.events();
        e.context = self;
        e.vtable = &vtable;
        return e;
    }

    fn inner(context: ?*anyopaque) Events {
        const self: *Progress = @ptrCast(@alignCast(context.?));
        return self.recorder.events();
    }

    const vtable: Events.VTable = .{
        .message = struct {
            fn call(context: ?*anyopaque, level: events_mod.Level, text: []const u8) void {
                const e = inner(context);
                e.vtable.message(e.context, level, text);
            }
        }.call,
        .progress = struct {
            fn call(context: ?*anyopaque, label: []const u8, _: u64, _: u64, _: events_mod.Unit) void {
                const self: *Progress = @ptrCast(@alignCast(context.?));
                if (std.mem.eql(u8, label, "Getting rotations and pictures")) self.pictures_shown = true;
            }
        }.call,
        .progressDone = struct {
            fn call(_: ?*anyopaque) void {}
        }.call,
        .detail = struct {
            fn call(context: ?*anyopaque, text: []const u8) void {
                const e = inner(context);
                e.vtable.detail(e.context, text);
            }
        }.call,
        .startFreshLog = struct {
            fn call(_: ?*anyopaque) void {}
        }.call,
    };
};

/// Where `text` first is in `said`; the test fails when it isn't there.
pub fn whereSaid(said: []const u8, text: []const u8) !usize {
    return std.mem.indexOf(u8, said, text) orelse {
        std.debug.print("\n== not said ==\n{s}\n== in ==\n{s}\n==\n", .{ text, said });
        return error.TestNotSaid;
    };
}

test "setup reads only the names, before the new-characters question, and never the rotations or pictures (the window as the command line)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try worldWithNewCharacter(allocator);
    defer world.deinit();
    try testing.addNanoka(&world.fake);
    try testing.addGachabase(&world.fake);
    // A newer patch is a new build folder, so the new character is asked about.
    try testing.addNewerBattlestats(allocator, &world.fake, testing.battlestats_commit, step_patch, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 0 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false }, .{ .yes_no = false }, .{ .yes_no = true } });
    var progress: Progress = .{ .recorder = &recorder };
    var ctx = world.context(&recorder);
    ctx.events = progress.events();
    try run(ctx);
    try std.testing.expect(recorder.finished());
    // No rotation or picture asked for, and no progress for them: the window gets them in the background.
    try std.testing.expect(!world.exists("ZZZPSTools/images"));
    try std.testing.expect(!recorder.noted("zzz.gachabase.net"));
    try std.testing.expect(!recorder.noted("/en/boss/"));
    try std.testing.expect(!progress.pictures_shown);
    // The fresher names are in the question, and "Setup complete." is the last line.
    try std.testing.expect(recorder.asked("Add the new character to UID 666's save? (Zed Made) [yes]"));
    const said = recorder.log.written();
    const names = try whereSaid(said, "info: Names and game details updated from zzz.nanoka.cc.");
    const added = try whereSaid(said, "Added Zed Made");
    try std.testing.expect(names < added);
    try std.testing.expect(std.mem.endsWith(u8, said, "success: Setup complete. Run `ZZZPSTools run`.\n"));
}
