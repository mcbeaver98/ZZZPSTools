//! `ZZZPSTools update [file...]`: newer server and patch commits, a newer client version with
//! `.ziff` files, a step at a time, or with hdiff packages, or an older server commit (spec section
//! 9.1). It uses setup's steps, and like setup it changes nothing until both builds have worked.

const std = @import("std");
const zift = @import("zift");
const catalog = @import("catalog.zig");
const sourcetable = @import("sourcetable.zig");
const commits = @import("commits.zig");
const game = @import("game.zig");
const layout_mod = @import("layout.zig");
const lock = @import("lock.zig");
const loggersetup = @import("loggersetup.zig");
const older = @import("older.zig");
const players = @import("players.zig");
const servers = @import("servers.zig");
const livesetup = @import("livesetup.zig");
const setup = @import("setup.zig");
const state_mod = @import("state.zig");
const steps = @import("steps.zig");
const words = @import("words.zig");

pub const Context = setup.Context;

/// What `update` installs: a version from the list, and the update file or packages that bring
/// the game to its client version when that changes.
pub const Choice = struct {
    selection: catalog.Entry,
    update: ?setup.UpdateFiles = null,
    /// The new build was picked on purpose (spec 3.6).
    picked: bool = false,
};

/// What was typed after `update`.
pub const Options = struct {
    /// The update files, if any; then no version is asked for.
    files: []const []const u8 = &.{},
    /// `--commit <id>`: the server commit to install, without the list.
    commit: ?[]const u8 = null,
    /// What the window's Update screen picked; "Install which?" isn't asked then. The command line
    /// never sets it.
    pick: ?Pick = null,
};

/// What an Update button on the window's Update screen picked, so "Install which?" isn't asked
/// again. The command line never sets it.
pub const Pick = union(enum) {
    /// The newest game version on the list; its update files are asked for, as the choice does.
    newest_game,
    /// The newest server and patch for the game version installed.
    newest_build,
    /// A server commit of the installed build's branch, 7 to 40 hex characters, as `--commit` takes it.
    commit: []const u8,
    /// Finish it: the update stopped part-way or between steps, finished as `update` alone
    /// finishes it. With none stopped now (finished elsewhere meanwhile), nothing is done.
    finish,
};

/// `--commit <id>` anywhere, once; everything else is an update file. Null when `--commit` has no
/// id after it, or comes twice.
pub fn parseArgs(allocator: std.mem.Allocator, options: []const [:0]const u8) !?Options {
    var files: std.ArrayList([]const u8) = .empty;
    var commit: ?[]const u8 = null;
    var at: usize = 0;
    while (at < options.len) : (at += 1) {
        if (!std.mem.eql(u8, options[at], "--commit")) {
            try files.append(allocator, options[at]);
            continue;
        }
        if (commit != null or at + 1 == options.len) return null;
        at += 1;
        commit = options[at];
    }
    return .{ .files = try files.toOwnedSlice(allocator), .commit = commit };
}

/// `files` are the update files typed after `update`, if any; then nothing is asked.
pub fn run(ctx: Context, files: []const []const u8) !void {
    return runWith(ctx, .{ .files = files });
}

/// With `options.commit`, installs that server commit of the installed build's branch instead of
/// asking which version (spec 3.7). Update files then have to lead to its game version. With
/// `options.pick` (the window's), a pick that changes nothing is `error.Aborted`, said first.
pub fn runWith(ctx: Context, options: Options) !void {
    const io = ctx.io;
    // Builds need the same short folder outside Program Files that setup checks for.
    if (layout_mod.checkRoot(ctx.layout.root)) |problem| return setup.refuseRoot(ctx, problem);
    try game.refuseSmartAppControl(ctx.events, ctx.system.smartAppControl());
    var root = try std.Io.Dir.cwd().openDir(io, ctx.layout.root, .{});
    defer root.close(io);
    var current = try state_mod.load(ctx.allocator, io, root);
    const active = current.active orelse return notSetUp(ctx);
    const installed = current.game orelse return notSetUp(ctx);
    try servers.takeLockFor(setup.lockContext(ctx, current), root, &current, .update);
    defer lock.release(ctx.allocator, io, root, ctx.program.pid);
    // The beta's own audio back, and no second names for an update to meet (live-audio spec 3.6, 3.7).
    try livesetup.settle(ctx.allocator, io, ctx.events, ctx.system, current);
    try livesetup.dropStore(ctx.allocator, io, current);
    var cache = try commits.Cache.load(ctx.allocator, io, root);
    const commit_ctx = setup.commitContext(ctx, root, &cache);

    // An update stopped part-way is finished with the same .ziff, or the same packages: Zift
    // carries on. The half-updated game can't say its version, so it's taken as the one the build
    // is for.
    try game.refuseHalfUnpacked(io, ctx.events, installed.folder);
    const unfinished = try game.unfinishedKind(io, ctx.events, installed.folder);
    // An update in steps that stopped, which this one carries on (spec 3.8).
    var carrying: ?state_mod.SteppedUpdate = null;
    var game_version = active.selection.client_version;
    if (unfinished) |kind| {
        setup.warnUnfinished(ctx, kind);
        if (kind == .ziff) if (current.stepped) |record| {
            carrying = record;
            ctx.events.say(.info, "It was step {s} -> {s} of an update to {s}.", .{ record.from, record.to, record.selection.client_version });
        };
    } else {
        // An update starts from the game the installed build is for.
        const client = try setup.clientVersion(ctx, installed.folder);
        if (!std.mem.eql(u8, client, active.selection.client_version)) {
            const record = game.stoppedUpdate(current, client) orelse {
                ctx.events.say(.failure, "The game is {s}, but the installed server is for {s}.", .{ client, active.selection.client_version });
                ctx.events.say(.info, "Run `ZZZPSTools setup` instead: it can update the game with an update file (.ziff or hdiff package), or install a version for this game.", .{});
                return error.Reported;
            };
            carrying = record;
            game_version = client;
            ctx.events.say(.info, "An update to {s} stopped at {s}.", .{ record.selection.client_version, client });
        }
    }
    // The window's Finish it goes on as `update` alone does for a stopped update. One finished
    // elsewhere since the window showed it leaves nothing to finish.
    const finish_picked = if (options.pick) |pick| pick == .finish else false;
    if (finish_picked and unfinished == null and carrying == null) {
        ctx.events.say(.info, "There's no stopped update to finish now, so nothing was changed.", .{});
        return error.Aborted;
    }
    const window_pick: ?Pick = if (finish_picked) null else options.pick;

    const listing = try setup.refreshCatalog(ctx, root, &current, active.selection.source);
    try setup.checkStop();
    // A stopped update is finished first: no commit goes in beside a half-updated game.
    if ((options.commit != null or window_pick != null) and (unfinished != null or carrying != null)) {
        ctx.events.say(.failure, "Finish the update that was stopped first: run `ZZZPSTools update` without --commit.", .{});
        return error.Reported;
    }
    const given: ?setup.UpdateFiles = if (unfinished) |kind|
        try setup.finishingFiles(ctx, kind, options.files, carrying)
    else if (options.files.len != 0)
        try setup.sortUpdateFiles(ctx, options.files)
    else
        null;
    const choice = (if (window_pick) |pick|
        try forPick(ctx, commit_ctx, listing, active.selection, installed.folder, pick)
    else if (options.commit) |id|
        try forTyped(ctx, commit_ctx, listing, active.selection, installed.folder, given, id)
    else if (unfinished == .ziff)
        try finishZiffs(ctx, commit_ctx, listing, active.selection, installed.folder, given.?.ziffs, &carrying, options.files.len != 0)
    else if (carrying) |record|
        try carryOn(ctx, commit_ctx, listing, active.selection, record, game_version, given)
    else
        try choose(ctx, commit_ctx, listing, active, installed.folder, given, unfinished != null)) orelse return;
    if (choice.update == null and sameBuild(choice.selection, active.selection)) {
        ctx.events.say(.info, "That's the commit installed now, so nothing changes.", .{});
        if (choice.picked and !active.picked) {
            ctx.events.say(.info, "It's now marked as picked on purpose, so `ZZZPSTools update` offers to stay on it.", .{});
            current.active.?.picked = true;
            try state_mod.save(io, root, current);
        }
        // The window ends it as nothing updated, not as an update that's complete.
        if (options.pick != null) return error.Aborted;
        return;
    }
    // Before anything changes and before the builds: what the .ziff can't do in this game.
    if (choice.update) |files| if (files == .ziffs) steps.checkAll(setup.stepsContext(ctx), installed.folder, files.ziffs, carrying != null or unfinished != null) catch |err| {
        if (err == error.Reported and carrying != null and unfinished == null)
            ctx.events.say(.info, "To stay on {s} instead, run `ZZZPSTools update` without files and pick that.", .{game_version});
        return err;
    };
    // Upstream never uses the logger (gui-design spec 10): its copy is made sure of first.
    const logger_out = try loggersetup.makeWay(setup.loggerContext(ctx), current, installed.folder, choice.selection.source);
    try setup.backupSavesAndTidy(ctx, root);
    const built = try setup.prepare(ctx, current, choice.selection);
    // A new update replaces a record of an older one, which this isn't carrying on.
    if (carrying == null and current.stepped != null) {
        current.stepped = null;
        try state_mod.save(io, root, current);
    }
    // Only now, with both builds done: an update can't be undone.
    const applied = if (choice.update) |update| setup.applyUpdate(ctx, installed.folder, choice.selection, update, .{ .root = root, .current = &current, .picked = choice.picked, .carrying = carrying != null }) catch |err| {
        dropIfUnchanged(ctx, root, &current, installed.folder, active.selection.client_version);
        return err;
    } else 0;
    const finished = try setup.finish(ctx, root, &current, choice.selection, built, installed.folder, choice.picked);
    if (logger_out) loggersetup.sayUpstream(setup.loggerContext(ctx));
    if (finished.logger_gone) {
        _ = try loggersetup.offerBack(setup.loggerContext(ctx), root, &current, .{
            .game = current.game.?,
            .game_version = choice.selection.client_version,
            .patch_dir = try ctx.layout.path(ctx.allocator, &.{ "builds", built.folder, "patch" }),
        });
    }
    try setup.namesCheck(ctx);
    try setup.offerNewCharacters(ctx, active.folder, built.folder, choice.selection);
    try summarize(ctx, active.selection, choice, applied, carrying != null);
}

/// An update that stopped without changing anything leaves no record: the player said no at
/// "Continue?", say. Trouble looking only leaves the record, which then doesn't count.
fn dropIfUnchanged(ctx: Context, root: std.Io.Dir, current: *state_mod.State, folder: []const u8, was: []const u8) void {
    if (current.stepped == null) return;
    const kind = zift.unfinishedUpdateKind(ctx.io, folder) catch return;
    if (kind != null) return;
    const identity = (zift.detectIdentity(ctx.allocator, ctx.io, folder) catch return) orelse return;
    if (!std.mem.eql(u8, identity.version, was)) return;
    current.stepped = null;
    state_mod.save(ctx.io, root, current.*) catch {};
}

/// What finishes an update of a `.ziff` that was stopped part-way, from `ziffs`: the stopped file,
/// then the files that connect after it, which are asked for when none were typed and `carrying`
/// says there's further to go. `carrying` is cleared when the stopped file isn't that record's step.
fn finishZiffs(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, folder: []const u8, ziffs: []const setup.Ziff, carrying: *?state_mod.SteppedUpdate, typed: bool) !?Choice {
    const context = setup.stepsContext(ctx);
    const read = try ctx.allocator.alloc(setup.Ziff, ziffs.len);
    for (ziffs, read) |ziff, *one| one.* = (try steps.read(context, ziff.path)) orelse return error.Reported;
    const index = try setup.findStopped(ctx, folder, read, carrying.*);
    const stopped = read[index];
    if (carrying.*) |record| if (!steps.sameStep(stopped.from, record.from) or !steps.sameStep(stopped.to, record.to)) {
        carrying.* = null;
    };
    const found = try steps.connect(context, stopped.from, read, index);
    if (carrying.*) |record| {
        const target = record.selection;
        if (found.stray.len == 0 and steps.sameStep(found.end, target.client_version)) return .{ .selection = target, .update = .{ .ziffs = found.chain }, .picked = record.picked };
        if (typed) return try stopShort(ctx, commit_ctx, listing, active, found);
        const likely = try commits.likelySteps(commit_ctx, target.source, target.patch.branch, stopped.to, target.client_version);
        setup.sayLikely(ctx, likely);
        const settled = (try setup.askSteps(ctx, .{
            .start = stopped.from,
            .target = target.client_version,
            .likely = likely,
            .offer = .{ .commit_ctx = commit_ctx, .listing = listing, .source = target.source, .branch = target.server.branch },
            .first = stopped,
        })) orelse return error.Reported;
        return carriedChoice(listing, record, settled);
    }
    if (found.stray.len == 0) if (leadsTo(listing.entries, active, found.end)) |entry| return .{ .selection = entry, .update = .{ .ziffs = found.chain } };
    return try stopShort(ctx, commit_ctx, listing, active, found);
}

/// What carrying on an update in steps takes, with the game whole at `version` (spec 3.8): nothing
/// when it's already at the target, then the files typed, connecting from `version`, or the
/// questions, which also offer to stay on `version` with the server for it.
fn carryOn(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, record: state_mod.SteppedUpdate, version: []const u8, given: ?setup.UpdateFiles) !?Choice {
    const target = record.selection;
    if (steps.sameStep(version, target.client_version)) {
        ctx.events.say(.info, "The game is already {s}.", .{target.client_version});
        return .{ .selection = target, .picked = record.picked };
    }
    if (given) |files| switch (files) {
        .packages => {
            ctx.events.say(.failure, "An update in steps carries on with .ziff files, not hdiff packages. It needs a file from {s}.", .{version});
            return error.Reported;
        },
        .ziffs => |ziffs| {
            const context = setup.stepsContext(ctx);
            const read = try ctx.allocator.alloc(setup.Ziff, ziffs.len);
            for (ziffs, read) |ziff, *one| one.* = (try steps.read(context, ziff.path)) orelse return error.Reported;
            const found = try steps.connect(context, version, read, null);
            if (found.chain.len != 0) {
                if (found.stray.len == 0 and steps.sameStep(found.end, target.client_version)) return .{ .selection = target, .update = .{ .ziffs = found.chain }, .picked = record.picked };
                return try stopShort(ctx, commit_ctx, listing, active, found);
            }
            if (found.stray.len != 0) {
                for (found.stray) |one| ctx.events.say(.failure, "That .ziff updates {s} -> {s}, but the game is {s}.", .{ one.from, one.to, version });
                return error.Reported;
            }
            // Only files the game is past (said): the rest is asked for.
        },
    };
    const likely = try commits.likelySteps(commit_ctx, target.source, target.patch.branch, version, target.client_version);
    setup.sayLikely(ctx, likely);
    const settled = (try setup.askSteps(ctx, .{
        .start = version,
        .target = target.client_version,
        .likely = likely,
        .offer = .{ .commit_ctx = commit_ctx, .listing = listing, .source = target.source, .branch = target.server.branch },
        .carrying = true,
    })) orelse return error.Reported;
    return carriedChoice(listing, record, settled);
}

/// The questions' answer as a choice, while carrying on `record`.
fn carriedChoice(listing: catalog.Listing, record: state_mod.SteppedUpdate, settled: setup.Asked) Choice {
    const update: ?setup.UpdateFiles = if (settled.files == .ziffs and settled.files.ziffs.len == 0) null else settled.files;
    if (settled.stop_at) |entry| return .{ .selection = entry, .update = update, .picked = !catalog.isNewest(listing.heads, entry) };
    return .{ .selection = record.selection, .update = update, .picked = record.picked };
}

/// Whether `a` and `b` are the same build: the same server and patch commits.
fn sameBuild(a: catalog.Entry, b: catalog.Entry) bool {
    return std.mem.eql(u8, a.server.commit, b.server.commit) and std.mem.eql(u8, a.patch.commit, b.patch.commit);
}

fn notSetUp(ctx: Context) error{Reported} {
    ctx.events.say(.failure, "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.", .{});
    return error.Reported;
}

fn short(commit: []const u8) []const u8 {
    return commit[0..@min(12, commit.len)];
}

/// What to update to, or null when there's nothing to do (said so). With `given`, the update
/// files typed after `update`, the version comes from them. Otherwise "Install which?" offers
/// keeping the `active` build, a newer client version, newer commits for this one, and an older
/// commit. `folder` is the game's. With `finishing`, the files finish an update that was stopped
/// part-way, so the game isn't compared with them.
fn choose(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: state_mod.Build, folder: []const u8, given: ?setup.UpdateFiles, finishing: bool) !?Choice {
    const selection = active.selection;
    if (given) |files| return try fromUpdateFiles(ctx, commit_ctx, listing, selection, active.picked, folder, files, finishing);
    const newer_client = catalog.newerClient(listing.entries, selection);
    const newer_commits = catalog.newerCommits(listing.entries, selection);
    const likely: []const []const u8 = if (newer_client) |newer| try commits.likelySteps(commit_ctx, newer.source, newer.patch.branch, selection.client_version, newer.client_version) else &.{};

    const Option = enum { keep, newer_client, newer_commits, older };
    var options: std.ArrayList(Option) = .empty;
    var labels: std.ArrayList([]const u8) = .empty;
    try options.append(ctx.allocator, .keep);
    try labels.append(ctx.allocator, if (active.picked)
        "Stay on this commit"
    else if (newer_client == null and newer_commits == null)
        "Keep this build (it's up to date)"
    else
        "Keep this build");
    if (newer_client) |newer| {
        ctx.events.say(.info, "A newer client version is available: {s}.", .{newer.client_version});
        setup.sayLikely(ctx, likely);
        try options.append(ctx.allocator, .newer_client);
        try labels.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "{s}: the newest game version (needs {s} from {s})", .{
            newer.client_version,
            if (likely.len > 2) "update files" else "an update file",
            selection.client_version,
        }));
    }
    if (newer_commits) |newer| {
        try options.append(ctx.allocator, .newer_commits);
        try labels.append(ctx.allocator, try std.fmt.allocPrint(ctx.allocator, "The newest server and patch for {s} (server {s}, patch {s})", .{ newer.client_version, short(newer.server.commit), short(newer.patch.commit) }));
    }
    try options.append(ctx.allocator, .older);
    try labels.append(ctx.allocator, "An older commit...");
    // A commit picked on purpose stays preselected; otherwise the first newer entry, if any.
    const preselected: usize = if (!active.picked and (newer_client != null or newer_commits != null)) 1 else 0;
    if (active.picked) ctx.events.say(.info, "You picked this commit on purpose (server commit {s}).", .{short(selection.server.commit)});

    switch (options.items[try ctx.events.prompter.choose("Install which?", labels.items, preselected)]) {
        .keep => {
            // A commit picked on purpose stays as it is, whatever the list holds for its version.
            if (newer_commits == null and !active.picked)
                ctx.events.say(.success, "The server and patch for {s} are up to date (server commit {s}, patch commit {s}).", .{ selection.client_version, short(selection.server.commit), short(selection.patch.commit) })
            else
                ctx.events.say(.info, "The server and patch for {s} stay as they are (server commit {s}, patch commit {s}).", .{ selection.client_version, short(selection.server.commit), short(selection.patch.commit) });
            return null;
        },
        .newer_client => return try toNewestGame(ctx, commit_ctx, listing, selection, folder, newer_client.?, likely),
        .newer_commits => return .{ .selection = newer_commits.? },
        .older => return try fromList(ctx, commit_ctx, listing, selection, folder),
    }
}

const count_words = [_][]const u8{ "two", "three", "four", "five", "six", "seven", "eight", "nine" };

/// The line under the newest game version: which update files it probably needs. `likely` is the
/// game's version to `to`, oldest first; fewer than 2 means there's no guess.
pub fn likelyNote(allocator: std.mem.Allocator, from: []const u8, to: []const u8, likely: []const []const u8) ![]const u8 {
    if (likely.len < 2) return std.fmt.allocPrint(allocator, "Needs update files from {s}, one step at a time.", .{from});
    if (likely.len == 2) return std.fmt.allocPrint(allocator, "Needs an update file from {s} to {s}.", .{ from, to });
    const hops = likely.len - 1;
    var out: std.ArrayList(u8) = .empty;
    if (hops >= 2 and hops - 2 < count_words.len) {
        try out.print(allocator, "Needs update files from {s}, probably {s}: ", .{ from, count_words[hops - 2] });
    } else {
        try out.print(allocator, "Needs update files from {s}, probably {d}: ", .{ from, hops });
    }
    for (0..hops) |at| {
        if (at > 0) try out.appendSlice(allocator, ", then ");
        try out.print(allocator, "{s} \u{2192} {s}", .{ likely[at], likely[at + 1] });
    }
    try out.append(allocator, '.');
    return out.toOwnedSlice(allocator);
}

/// What the newest game version, `newer`, takes: its update files, asked for a step at a time (and
/// a stop at an earlier step is a commit picked on purpose).
fn toNewestGame(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, selection: catalog.Entry, folder: []const u8, newer: catalog.Entry, likely: []const []const u8) !Choice {
    // The window shows this under the update-file question; the terminal ignores hints.
    ctx.events.hint(.{ .notes = .{ .question = try likelyNote(ctx.allocator, selection.client_version, newer.client_version, likely) } });
    const asked = try askUpdate(ctx, folder, selection.client_version, newer.client_version, likely, .{
        .commit_ctx = commit_ctx,
        .listing = listing,
        .source = selection.source,
        .branch = selection.server.branch,
    });
    if (asked.stop_at) |entry| return .{ .selection = entry, .update = asked.files, .picked = !catalog.isNewest(listing.heads, entry) };
    return .{ .selection = newer, .update = asked.files };
}

/// What the window's `pick` takes. What it picked may have gone from the list since it was shown:
/// that's said, and nothing is changed (`error.Aborted`). "Pick another commit" ends it the same
/// way: the window has its own list.
fn forPick(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, folder: []const u8, pick: Pick) !Choice {
    switch (pick) {
        .newest_game => {
            const newer = catalog.newerClient(listing.entries, active) orelse {
                ctx.events.say(.info, "There's no newer game version on the list now, so nothing was changed.", .{});
                return error.Aborted;
            };
            const likely = try commits.likelySteps(commit_ctx, newer.source, newer.patch.branch, active.client_version, newer.client_version);
            setup.sayLikely(ctx, likely);
            return toNewestGame(ctx, commit_ctx, listing, active, folder, newer, likely);
        },
        .newest_build => return .{ .selection = catalog.newerCommits(listing.entries, active) orelse {
            ctx.events.say(.info, "The server and patch for {s} are up to date now, so nothing was changed.", .{active.client_version});
            return error.Aborted;
        } },
        .commit => |id| {
            const entry = try older.typed(commit_ctx, listing, active.source, active.server.branch, id) orelse return error.Reported;
            switch (try forCommit(ctx, commit_ctx, listing, active, folder, entry, null)) {
                .choice => |choice| return choice,
                .another => {
                    ctx.events.say(.info, "Nothing was changed. Pick another commit from the list.", .{});
                    return error.Aborted;
                },
                .other_client => {
                    ctx.events.say(.info, "To install it, run `ZZZPSTools setup` and pick a game folder with the {s}.", .{game.clientKind(entry.client_version)});
                    return error.Reported;
                },
            }
        },
        // `runWith` finishes a stopped update itself.
        .finish => unreachable,
    }
}

/// What installing a commit from the `active` build's branch list takes. The list is asked again
/// when the player wants another commit (`forCommit`).
fn fromList(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, folder: []const u8) !Choice {
    while (true) {
        const entry = try older.pick(commit_ctx, listing, active.source, active.server.branch);
        switch (try forCommit(ctx, commit_ctx, listing, active, folder, entry, null)) {
            .choice => |choice| return choice,
            .another => {},
            .other_client => ctx.events.say(.info, "Pick another commit.", .{}),
        }
    }
}

/// `update --commit`: what installing the typed `id`, a commit of the `active` build's branch,
/// takes. A commit that can't be installed is explained: `error.Reported`, since there's no list to
/// go back to. "Pick another commit" opens the list. With `given`, the update files typed after it,
/// they have to lead to the commit's game version.
fn forTyped(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, folder: []const u8, given: ?setup.UpdateFiles, id: []const u8) !Choice {
    const entry = try older.typed(commit_ctx, listing, active.source, active.server.branch, id) orelse return error.Reported;
    switch (try forCommit(ctx, commit_ctx, listing, active, folder, entry, given)) {
        .choice => |choice| return choice,
        .another => return fromList(ctx, commit_ctx, listing, active, folder),
        .other_client => {
            ctx.events.say(.info, "To install it, run `ZZZPSTools setup` and pick a game folder with the {s}.", .{game.clientKind(entry.client_version)});
            return error.Reported;
        },
    }
}

/// Asks for the update files from `from`, the game's version, to `to`, a step at a time, and checks
/// packages against the game in `folder`. Files that can't be used are explained: `error.Reported`.
fn askUpdate(ctx: Context, folder: []const u8, from: []const u8, to: []const u8, likely: []const []const u8, offer: ?setup.StopOffer) !setup.Asked {
    const asked = try setup.askSteps(ctx, .{ .start = from, .target = to, .likely = likely, .offer = offer });
    if (asked) |settled| {
        if (settled.files == .ziffs) return settled;
        var files = settled.files;
        if (try fitsGame(ctx, folder, &files, from, to)) return .{ .files = files };
    }
    ctx.events.say(.info, "Get {s}, then run `ZZZPSTools update` again. To stay on {s} for now, keep this build when update asks.", .{ try setup.updateWords(ctx, likely, from, to), from });
    return error.Reported;
}

/// Whether `files` take the game in `folder` from `from` to `to`: `.ziff` files connect and lead
/// there, or hdiff packages do and fit the game. When they don't, says why. `.ziff` files are put
/// in order.
fn fitsGame(ctx: Context, folder: []const u8, files: *setup.UpdateFiles, from: []const u8, to: []const u8) !bool {
    switch (files.*) {
        .ziffs => |ziffs| {
            const context = setup.stepsContext(ctx);
            const read = try ctx.allocator.alloc(setup.Ziff, ziffs.len);
            for (ziffs, read) |ziff, *one| one.* = (try steps.read(context, ziff.path)) orelse return false;
            const found = try steps.connect(context, from, read, null);
            if (found.chain.len != 0 and found.stray.len == 0 and steps.sameStep(found.end, to)) {
                files.ziffs = found.chain;
                return true;
            }
            if (found.chain.len > 1) {
                ctx.events.say(.failure, "Those files update {s} -> {s}, not {s} -> {s}.", .{ from, found.end, from, to });
            } else {
                for (read) |one| ctx.events.say(.failure, "That .ziff updates {s} -> {s}, not {s} -> {s}.", .{ one.from, one.to, from, to });
            }
            return false;
        },
        .packages => |*packages| return setup.checkPackages(ctx, folder, packages, from, to, false),
    }
}

/// What `forCommit` found.
const Installing = union(enum) {
    /// Install this.
    choice: Choice,
    /// The player wants another commit.
    another,
    /// The commit is for another kind of client than the game, so it can't be installed (said).
    other_client,
};

/// What installing `entry`, a commit of the `active` build's branch, takes. The commit installed
/// now keeps the build it's in, even when the patch for its version moved on. A commit for another
/// kind of client (a Live commit for a CN Beta game) is refused, since no update file turns one
/// into the other. A commit for a newer game version than the game needs the update file to it;
/// one for an older version asks what now (`setup.olderGame`, without the game-folder choice:
/// update keeps the game folder). With `given`, the update files typed after `update --commit`,
/// nothing is asked: they have to lead from the game to the commit's version (`fitsGame`), so
/// the player never wants another commit then. A commit for an older version is refused with
/// them, since no update file takes a game back.
fn forCommit(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, folder: []const u8, entry: catalog.Entry, given: ?setup.UpdateFiles) !Installing {
    const picked = !catalog.isNewest(listing.heads, entry);
    // The game is the version the active build is for: `run` checked.
    const installed = active.client_version;
    const wanted = entry.client_version;
    if (!game.sameClient(installed, wanted)) {
        ctx.events.say(.failure, "That commit is for the {s} ({s}), but the game is the {s} ({s}). An update file can't turn one into the other.", .{ game.clientKind(wanted), wanted, game.clientKind(installed), installed });
        return .other_client;
    }
    const installed_now = std.mem.eql(u8, entry.server.commit, active.server.commit);
    const likely: []const []const u8 = if (catalog.compareVersions(installed, wanted) == .lt) try commits.likelySteps(commit_ctx, entry.source, entry.patch.branch, installed, wanted) else &.{};
    if (given) |typed| {
        if (catalog.compareVersions(installed, wanted) == .gt) {
            ctx.events.say(.failure, "That commit is for {s}, an older version than the game ({s}). An update file can't take a game back to an older version.", .{ wanted, installed });
            ctx.events.say(.info, "Run `ZZZPSTools update --commit {s}` without the update file to see the choices.", .{short(entry.server.commit)});
            return error.Reported;
        }
        var files = typed;
        if (!try fitsGame(ctx, folder, &files, installed, wanted)) {
            if (catalog.compareVersions(installed, wanted) == .lt)
                ctx.events.say(.info, "Get {s}, then run `ZZZPSTools update --commit {s}` again with {s}.", .{
                    try setup.updateWords(ctx, likely, installed, wanted),
                    short(entry.server.commit),
                    if (likely.len == 2) "it" else "them",
                });
            return error.Reported;
        }
        return .{ .choice = .{ .selection = if (installed_now) active else entry, .update = files, .picked = picked } };
    }
    if (installed_now) return .{ .choice = .{ .selection = active, .picked = picked } };
    if (std.mem.eql(u8, installed, wanted)) return .{ .choice = .{ .selection = entry, .picked = picked } };
    if (catalog.compareVersions(installed, wanted) == .gt) return switch (try setup.olderGame(ctx, folder, installed, wanted, .commit, false, sourcetable.of(entry.source).client_pin == null)) {
        .other_pick => .another,
        .anyway => .{ .choice = .{ .selection = entry, .picked = picked } },
        .other_folder => unreachable, // Not offered without the game-folder choice.
    };
    setup.sayLikely(ctx, likely);
    if (!try ctx.events.prompter.yesNo(try setup.haveFilesQuestion(ctx, likely, installed, wanted), true)) {
        const one = likely.len == 2;
        ctx.events.say(.failure, "That commit needs {s} ({s}). Get {s}, then run `ZZZPSTools update` again.", .{
            try setup.updateWords(ctx, likely, installed, wanted),
            if (one) "a .ziff file or an hdiff package" else ".ziff files or hdiff packages",
            if (one) "it" else "them",
        });
        return error.Reported;
    }
    return .{ .choice = .{ .selection = entry, .update = (try askUpdate(ctx, folder, installed, wanted, likely, null)).files, .picked = picked } };
}

/// The version the update files lead to: `.ziff` files (see `fromZiffs`) or hdiff packages, which are
/// checked against the game in `folder` first (only their versions with `finishing`: a swap that
/// was cut short leaves a game that can't be compared) and give the version they end at. Packages
/// that leave the game at the active build's version (a voice package, say) keep that build, and
/// whether it was `picked` on purpose: it's built already, so nothing is built again. Null when
/// `.ziff` files turn out to be ones the game is past (said).
fn fromUpdateFiles(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, picked: bool, folder: []const u8, files: setup.UpdateFiles, finishing: bool) !?Choice {
    const entries = listing.entries;
    switch (files) {
        .ziffs => |ziffs| return fromZiffs(ctx, commit_ctx, listing, active, ziffs),
        .packages => |given| {
            var packages = given;
            if (!try setup.checkPackages(ctx, folder, &packages, active.client_version, null, finishing)) return neededUpdate(ctx, commit_ctx, entries, active);
            const summary = packages.summary.?;
            if (game.sameVersion(summary.target_version, active.client_version)) return .{ .selection = active, .update = .{ .packages = packages }, .picked = picked };
            const entry = leadsTo(entries, active, summary.target_version) orelse {
                ctx.events.say(.failure, "{s} the game to {s}, but {s} has no version for it yet.", .{
                    if (summary.packages.len > 1) "Those packages update" else "That package updates",
                    summary.target_version,
                    active.source.title(),
                });
                return error.Reported;
            };
            return .{ .selection = entry, .update = .{ .packages = packages } };
        },
    }
}

/// The newest entry in the list for the client version `target`, from the same source and for
/// the same client as `active`, that isn't `active`'s own.
fn leadsTo(entries: []const catalog.Entry, active: catalog.Entry, target: []const u8) ?catalog.Entry {
    for (entries) |entry| {
        if (entry.source != active.source or !game.sameClient(entry.client_version, active.client_version)) continue;
        if (std.mem.eql(u8, entry.client_version, active.client_version)) continue;
        if (game.sameVersion(target, entry.client_version)) return entry;
    }
    return null;
}

/// What the `.ziff` files typed after `update` (already cleaned) lead to, in any order (spec 3.3):
/// connected from the game's version, the newest in the list for the client version they end at,
/// from the same source, for the same client. When they stop short of that or aren't on the list,
/// names what's missing and offers to stop where they end (`stopShort`). Null when the game is past
/// them all (said).
fn fromZiffs(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, ziffs: []const setup.Ziff) !?Choice {
    const entries = listing.entries;
    const context = setup.stepsContext(ctx);
    const read = try ctx.allocator.alloc(setup.Ziff, ziffs.len);
    for (ziffs, read) |ziff, *one| one.* = (try steps.read(context, ziff.path)) orelse return neededUpdate(ctx, commit_ctx, entries, active);
    const found = try steps.connect(context, active.client_version, read, null);
    if (found.chain.len == 0) {
        if (found.stray.len == 0) {
            ctx.events.say(.info, "The game is already {s}, so those files aren't needed.", .{active.client_version});
            try sayNeeded(ctx, commit_ctx, entries, active);
            return null;
        }
        for (found.stray) |one| ctx.events.say(.failure, "That .ziff updates {s} -> {s}, but the game is {s}.", .{ one.from, one.to, active.client_version });
        return neededUpdate(ctx, commit_ctx, entries, active);
    }
    if (found.stray.len == 0) if (leadsTo(entries, active, found.end)) |entry| return .{ .selection = entry, .update = .{ .ziffs = found.chain } };
    return try stopShort(ctx, commit_ctx, listing, active, found);
}

/// `found` ends short of the newest version, or on one the list doesn't have (spec 3.4). Names
/// what's missing, and offers to stop where they end when a server for that version is found. No is
/// `error.Aborted`; without such a server it's refused (`error.Reported`).
fn stopShort(ctx: Context, commit_ctx: commits.Context, listing: catalog.Listing, active: catalog.Entry, found: steps.Connected) !Choice {
    const end = found.end;
    const behind: ?catalog.Entry = if (catalog.newerClient(listing.entries, active)) |newest|
        if (catalog.compareVersions(end, newest.client_version) == .lt) newest else null
    else
        null;
    const listed = leadsTo(listing.entries, active, end);
    const entry = listed orelse if (behind != null)
        try commits.forVersion(commit_ctx, listing, active.source, active.server.branch, end)
    else
        null;
    if (entry == null) ctx.events.say(.failure, "{s} the game to {s}, but {s} has no version for it yet.", .{
        if (found.chain.len > 1) "Those files update" else "That .ziff updates",
        end,
        active.source.title(),
    });
    if (found.stray.len != 0) {
        ctx.events.say(.info, "Nothing here goes from {s}: {s} starts from {s}.", .{ end, std.fs.path.basename(found.stray[0].path), found.stray[0].from });
    } else if (behind) |newest| {
        const likely = try commits.likelySteps(commit_ctx, newest.source, newest.patch.branch, end, newest.client_version);
        if (likely.len >= 2)
            ctx.events.say(.info, "There's no file for {s} -> {s} yet.", .{ end, likely[1] })
        else
            ctx.events.say(.info, "Nothing here goes on from {s}.", .{end});
    }
    const stopping = entry orelse return error.Reported;
    const question = try std.fmt.allocPrint(ctx.allocator, "Update to {s} and install the server for it?", .{end});
    if (!try ctx.events.prompter.yesNo(question, true)) return error.Aborted;
    return .{ .selection = stopping, .update = .{ .ziffs = found.chain }, .picked = !catalog.isNewest(listing.heads, stopping) };
}

/// Names what the next game version needs, when the list has one: the file for one step, the
/// likely steps, or where the files have to start.
fn sayNeeded(ctx: Context, commit_ctx: commits.Context, entries: []const catalog.Entry, active: catalog.Entry) !void {
    const newer = catalog.newerClient(entries, active) orelse return;
    const from = active.client_version;
    const likely = try commits.likelySteps(commit_ctx, newer.source, newer.patch.branch, from, newer.client_version);
    if (likely.len == 2) {
        ctx.events.say(.info, "The next game version needs the update {s} -> {s} (a .ziff file or an hdiff package).", .{ from, newer.client_version });
    } else if (likely.len > 2) {
        ctx.events.say(.info, "The next game version needs {s} (.ziff files or hdiff packages).", .{try setup.updateWords(ctx, likely, from, newer.client_version)});
    } else {
        ctx.events.say(.info, "The next game version needs update files from {s} up to {s} (.ziff files or hdiff packages).", .{ from, newer.client_version });
    }
}

/// Names what the next game version needs, when the list has one, and refuses.
fn neededUpdate(ctx: Context, commit_ctx: commits.Context, entries: []const catalog.Entry, active: catalog.Entry) anyerror {
    try sayNeeded(ctx, commit_ctx, entries, active);
    return error.Reported;
}


/// `applied` is how many of the update files were applied (`setup.applyUpdate`). `carried`: this
/// carried on an update in steps, so the game moved on whether or not files were applied just now.
fn summarize(ctx: Context, before: catalog.Entry, choice: Choice, applied: usize, carried: bool) !void {
    const after = choice.selection;
    if (carried and choice.update == null) {
        ctx.events.say(.success, "Updated the game from {s} to {s}, with the server and patch for it.", .{ before.client_version, after.client_version });
    } else if (choice.update) |update| {
        // Packages that leave the version as it is keep the build there was.
        if (update == .packages and std.mem.eql(u8, before.client_version, after.client_version))
            ctx.events.say(.success, "Applied {s} to the game; it's still {s}.", .{ try setup.fileNames(ctx, update.packages.paths[0..applied]), after.client_version })
        else if (update == .ziffs and applied > 1)
            ctx.events.say(.success, "Updated the game from {s} to {s}, in {d} steps, with the server and patch for it.", .{ before.client_version, after.client_version, applied })
        else
            ctx.events.say(.success, "Updated the game from {s} to {s}, with the server and patch for it.", .{ before.client_version, after.client_version });
    } else {
        ctx.events.say(.success, "Updated the server (commit {s} -> {s}) and the patch (commit {s} -> {s}) for {s}.", .{ short(before.server.commit), short(after.server.commit), short(before.patch.commit), short(after.patch.commit), after.client_version });
        ctx.events.say(.info, "If something's wrong with it, `ZZZPSTools rollback` switches back to the build before.", .{});
    }
    // The game was `before`'s version (`runWith` checked), and only update files change it. After
    // "Install it anyway" it isn't the new build's, and update refuses until they match.
    const game_now = if (choice.update != null or carried) after.client_version else before.client_version;
    if (choice.picked and std.mem.eql(u8, game_now, after.client_version))
        ctx.events.say(.info, "You picked this commit on purpose, so `ZZZPSTools update` offers to stay on it; the newest is one choice away.", .{});
    ctx.events.say(.success, "Update complete. Run `ZZZPSTools run`.", .{});
}

const testing = @import("testing.zig");
const hosts = @import("hosts.zig");
const Recorder = @import("events.zig").Recorder;
const liveaudio = @import("liveaudio.zig");
const items_mod = @import("items.zig");
const savefile = @import("savefile.zig");
const World = setup.World;

const newer_server = "8888888888888888888888888888888888888888";
const newer_patch = "9999999999999999999999999999999999999999";

test "update on Upstream with a logger kept from before puts the normal thaumiel.dll in" {
    const logger = @import("logger.zig");
    const net = @import("net.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    var upstream: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .choose = 0 }, .{ .choose = 0 }, .{ .yes_no = false } });
    try setup.run(world.context(&upstream));
    // What switching to Upstream left before 2026-11-11: the logger still kept.
    const dll = try logger.fakeLogger(allocator, "CNBetaWin3.3.4", "a");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/thaumiel.dll", .data = dll });
    const sha = try net.sha256File(io, try std.fs.path.join(allocator, &.{ game_path, "thaumiel.dll" }));
    var current = try world.state();
    current.patch_files = try logger.recorded(allocator, current.patch_files, &sha);
    current.combat_logger = true;
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    try state_mod.save(io, root, current);
    root.close(io);

    try testing.addNewerBattlestats(allocator, &world.fake, testing.battlestats_commit, newer_patch, "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one, so the normal thaumiel.dll went back in."));
    const saved = try world.state();
    try std.testing.expectEqual(catalog.Source.remielle, saved.active.?.selection.source);
    try std.testing.expectEqualStrings(newer_patch, saved.active.?.selection.patch.commit);
    try std.testing.expect(!saved.combat_logger);
    try std.testing.expectEqual(@as(?game.PatchProblem, null), try game.checkPatch(allocator, io, game_path, try sourcetable.gameFiles(allocator, saved.active.?.selection.source, saved.active.?.selection.client_version), saved.patch_files));
    try std.testing.expect(!std.mem.eql(u8, dll, try world.tmp.dir.readFileAlloc(io, "game/thaumiel.dll", allocator, .limited(1 << 20))));
    try std.testing.expectEqualSlices(u8, dll, try world.tmp.dir.readFileAlloc(io, "ZZZPSTools/logger/thaumiel.dll", allocator, .limited(1 << 20)));
}

test "update stops before anything is downloaded or built while Smart App Control is on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    const requests = world.fake.requests;
    const runs = world.builds.runs;
    world.system.smart_app_control = .on;
    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{}));
    try std.testing.expect(recorder.saw("failure: Smart App Control is on"));
    try std.testing.expectEqual(requests, world.fake.requests);
    try std.testing.expectEqual(runs, world.builds.runs);
}

test "update rebuilds newer commits for the same client, and keeps the build before" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    const before = (try world.state()).active.?;
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    data.close(io);
    // Eleven older save backups: one more than are kept.
    for (1..12) |day| try world.tmp.dir.createDirPath(io, try std.fmt.allocPrint(allocator, "ZZZPSTools/backups/Persistent-2026-09-{d:0>2}_12-00-00", .{day}));
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Install which? [The newest server and patch for CNBetaWin3.3.4 (server 888888888888, patch 999999999999)]"));
    try std.testing.expect(recorder.saw("success: Updated the server (commit 111111111111 -> 888888888888) and the patch (commit 444444444444 -> 999999999999) for CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("`ZZZPSTools rollback` switches back"));
    try std.testing.expect(recorder.saw("success: Update complete. Run `ZZZPSTools run`."));
    const after = try world.state();
    try std.testing.expectEqualStrings(newer_server, after.active.?.selection.server.commit);
    try std.testing.expectEqualStrings(before.folder, after.previous.?.folder);
    try std.testing.expectEqual(@as(usize, 4), world.builds.runs);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
    // This update's backup, and the newest nine before it.
    try std.testing.expect(world.exists("ZZZPSTools/backups/Persistent-2026-09-28_19-15-17/SDK/passwd"));
    try std.testing.expect(!world.exists("ZZZPSTools/backups/Persistent-2026-09-02_12-00-00"));
    try std.testing.expect(world.exists("ZZZPSTools/backups/Persistent-2026-09-03_12-00-00"));

    // Run again, nothing is newer.
    var again: Recorder = .init(allocator, &.{.{ .choose = 0 }});
    try run(world.context(&again), &.{});
    try std.testing.expect(again.asked("Install which? [Keep this build (it's up to date)]"));
    try std.testing.expect(again.saw("success: The server and patch for CNBetaWin3.3.4 are up to date (server commit 888888888888, patch commit 999999999999)."));
    try std.testing.expectEqual(@as(usize, 4), world.builds.runs);
}

test "update switches to a newer client with a .ziff, applied only once both builds work" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    world.builds.fail = .server;
    var failed: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .text = update } });
    try std.testing.expectError(error.Reported, run(world.context(&failed), &.{}));
    try std.testing.expect(failed.saw("A newer client version is available: CNBetaWin3.3.5."));
    try std.testing.expect(failed.saw("The server didn't build, so nothing was changed"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);

    world.builds.fail = null;
    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, // Install which? The newest game version
        .{ .text = update },
        .{ .toggles = &.{ false, true, false } }, // Zift's menu: Verify only
        .{ .yes_no = true }, // Zift: Continue?
    });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Install which? [CNBetaWin3.3.5: the newest game version (needs an update file from CNBetaWin3.3.4)]"));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    const after = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", after.active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", after.previous.?.selection.client_version);
}

test "update installs an older commit, and then offers to stay on it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();

    var older_commit: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, // Install which? An older commit...
        .{ .choose = 1 }, // Commit: Update to v3.3.4
    });
    try run(world.context(&older_commit), &.{});
    try std.testing.expect(older_commit.finished());
    try std.testing.expect(older_commit.asked("Install which? [Keep this build (it's up to date)]"));
    try std.testing.expect(older_commit.saw("info: You picked this commit on purpose, so `ZZZPSTools update` offers to stay on it; the newest is one choice away.\n"));
    const picked = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.history.v334, picked.selection.server.commit);
    try std.testing.expect(picked.picked);
    const runs = world.builds.runs;

    // The next update offers to stay, and staying changes nothing.
    var stay: Recorder = .init(allocator, &.{.{ .choose = 0 }});
    try run(world.context(&stay), &.{});
    try std.testing.expect(stay.finished());
    try std.testing.expect(stay.asked("Install which? [Stay on this commit]"));
    try std.testing.expect(stay.asked("  - The newest server and patch for CNBetaWin3.3.4 (server 111111111111, patch 444444444444)"));
    try std.testing.expect(stay.saw("You picked this commit on purpose (server commit a33400000000)."));
    try std.testing.expect(stay.saw("info: The server and patch for CNBetaWin3.3.4 stay as they are (server commit a33400000000, patch commit 444444444444).\n"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expect((try world.state()).active.?.picked);

    // The newest is one choice away, and isn't picked on purpose.
    var newest: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&newest), &.{});
    try std.testing.expect(newest.finished());
    const after = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.battlestats_commit, after.selection.server.commit);
    try std.testing.expect(!after.picked);
    try std.testing.expect(!newest.saw("You picked this commit on purpose, so"));
}

test "an older commit for an older game version than the game shows what can be done in update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.installed();

    var another: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, // Install which? An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // What now? Pick another commit
        .{ .choose = 1 }, // Commit: Update to v3.3.4
    });
    try run(world.context(&another), &.{});
    try std.testing.expect(another.finished());
    try std.testing.expect(another.saw("success: Update complete. Run `ZZZPSTools run`."));
    try std.testing.expect(another.saw("warning: That commit is for CNBetaWin3.3.3, but the game in"));
    try std.testing.expect(another.asked("What now? [Pick another commit]"));
    try std.testing.expect(another.asked("  - Cancel\n"));
    try std.testing.expect(!another.asked("Pick a game folder"));
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);

    // Installed anyway, the build is for the older game version, and the game stays as it is.
    var anyway: Recorder = .init(allocator, &.{
        .{ .choose = 2 }, // Install which? An older commit... (after Stay and the newest)
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 1 }, // What now? Install it anyway
    });
    try run(world.context(&anyway), &.{});
    try std.testing.expect(anyway.finished());
    // update refuses until the game and the build match, so it isn't offered as the way on.
    try std.testing.expect(!anyway.saw("offers to stay on it"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try world.state()).active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);

    // update keeps refusing while the game and the build differ.
    var refused: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&refused), &.{}));
    try std.testing.expect(refused.saw("Run `ZZZPSTools setup` instead"));

    // rollback goes back to the build for the game, but not forwards to the one that isn't.
    var back: Recorder = .init(allocator, &.{});
    try @import("rollback.zig").run(world.context(&back));
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);
    var forwards: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, @import("rollback.zig").run(world.context(&forwards)));
    try std.testing.expect(forwards.saw("The previous build is for CNBetaWin3.3.3, but the game is now CNBetaWin3.3.4."));

    // Cancel changes nothing.
    const runs = world.builds.runs;
    var cancel: Recorder = .init(allocator, &.{
        .{ .choose = 2 }, // Install which? An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 2 }, // What now? Cancel
    });
    try std.testing.expectError(error.Aborted, run(world.context(&cancel), &.{}));
    try std.testing.expect(cancel.finished());
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);
}

test "picking the commit installed now changes nothing but marks it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();
    // The branch and the patch have both moved on.
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.4");
    try world.fake.put(try commits.listUrl(allocator, hosts.battlestats, "0.1.x", 1), try testing.commitList(allocator, &.{
        .{ .id = newer_server, .date = "2026-10-07T08:00:00Z", .message = "A newer commit" },
        .{ .id = testing.battlestats_commit, .date = "2026-09-25T16:33:43Z", .message = "fix(rmpb): correct properties typo" },
        .{ .id = testing.history.v334, .date = "2026-09-25T16:04:43Z", .message = "Update to v3.3.4" },
    }));
    const runs = world.builds.runs;

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 2 }, // Install which? An older commit... (after Keep and the newest)
        .{ .choose = 1 }, // Commit: the one installed now
    });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: That's the commit installed now, so nothing changes.\n"));
    try std.testing.expect(recorder.saw("info: It's now marked as picked on purpose, so `ZZZPSTools update` offers to stay on it.\n"));
    try std.testing.expect(!recorder.saw("success:"));
    // The patch for its version moved on, but the build installed now stays as it is.
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.battlestats_commit, active.selection.server.commit);
    try std.testing.expectEqualStrings(testing.patch_commit, active.selection.patch.commit);
    try std.testing.expect(active.picked);
    try std.testing.expectEqual(runs, world.builds.runs);
}

test "the newest server and patch is installed when only the patch moved on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    // The branch's head is the server commit installed now; only the patch has a newer commit.
    // Its archives are made in a folder of their own: the server's is in scratch already.
    try world.tmp.dir.createDirPath(io, "newer");
    try testing.addNewerBattlestats(allocator, &world.fake,testing.battlestats_commit, newer_patch, "CNBetaWin3.3.4");
    const runs = world.builds.runs;

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }}); // Install which? The newest server and patch
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Install which? [The newest server and patch for CNBetaWin3.3.4 (server 111111111111, patch 999999999999)]"));
    try std.testing.expect(!recorder.saw("That's the commit installed now"));
    try std.testing.expect(recorder.saw("success: Updated the server (commit 111111111111 -> 111111111111) and the patch (commit 444444444444 -> 999999999999) for CNBetaWin3.3.4."));
    try std.testing.expect(world.builds.runs > runs);
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.battlestats_commit, active.selection.server.commit);
    try std.testing.expectEqualStrings(newer_patch, active.selection.patch.commit);
    try std.testing.expect(!active.picked);
}

test "an older commit for a newer game version asks for the update file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    var installing: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&installing);
    try std.testing.expect(installing.finished());
    const update = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const runs = world.builds.runs;

    // The list has nothing newer for 3.3.3, but a commit picked on purpose stays as it is: it
    // isn't "up to date".
    var stay: Recorder = .init(allocator, &.{.{ .choose = 0 }}); // Install which? Stay on this commit
    try run(world.context(&stay), &.{});
    try std.testing.expect(stay.finished());
    try std.testing.expect(stay.saw("info: The server and patch for CNBetaWin3.3.3 stay as they are (server commit a33300000000, patch commit b33300000000).\n"));
    try std.testing.expect(!stay.saw("are up to date"));
    try std.testing.expectEqual(runs, world.builds.runs);

    // Without the update file, nothing changes.
    var without: Recorder = .init(allocator, &.{
        .{ .choose = 2 }, // Install which? An older commit... (after Stay and the newest game version)
        .{ .choose = 1 }, // Commit: Update to v3.3.4
        .{ .yes_no = false }, // Do you have an update file?
    });
    try std.testing.expectError(error.Reported, run(world.context(&without), &.{}));
    try std.testing.expect(without.finished());
    try std.testing.expect(without.saw("failure: That commit needs the update CNBetaWin3.3.3 -> CNBetaWin3.3.4 (a .ziff file or an hdiff package). Get it, then run `ZZZPSTools update` again.\n"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings(testing.history.v333, (try world.state()).active.?.selection.server.commit);

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 2 }, // Install which? An older commit...
        .{ .choose = 1 }, // Commit: Update to v3.3.4
        .{ .yes_no = true }, // Do you have an update file?
        .{ .text = update },
        .{ .toggles = &.{ false, true, false } }, // Zift's menu: Verify only
        .{ .yes_no = true }, // Zift: Continue?
    });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Install which? [Stay on this commit]"));
    try std.testing.expect(recorder.asked("  - CNBetaWin3.3.4: the newest game version (needs an update file from CNBetaWin3.3.3)"));
    try std.testing.expect(recorder.asked("Do you have an update file from CNBetaWin3.3.3 to CNBetaWin3.3.4 (.ziff or hdiff package)? [yes]"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", active.selection.client_version);
    try std.testing.expectEqualStrings(testing.history.v334, active.selection.server.commit);
    try std.testing.expect(active.picked);
}

test "update --commit installs that commit without the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.installed();
    try world.fake.failWith(try commits.lookupUrl(allocator, hosts.battlestats, "0000000"), .{ .status = 404 }, 1);

    // The version the game is, so nothing is asked.
    var typed: Recorder = .init(allocator, &.{});
    try runWith(world.context(&typed), .{ .commit = "a334000" });
    try std.testing.expect(typed.finished());
    try std.testing.expect(!typed.asked("Install which?"));
    try std.testing.expect(typed.saw("success: Update complete. Run `ZZZPSTools run`."));
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.history.v334, active.selection.server.commit);
    try std.testing.expect(active.picked);

    // A commit that can't be installed ends the command, with nothing built.
    const runs = world.builds.runs;
    var no_patch: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&no_patch), .{ .commit = "a332000" }));
    try std.testing.expect(no_patch.saw("No patch was made for CNBetaWin3.3.2"));
    var unknown: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&unknown), .{ .commit = "0000000" }));
    try std.testing.expect(unknown.saw("failure: No commit 0000000 in Battle-stats (adds combat logs).\n"));
    // No update file takes a game back to an older version, whatever the file is.
    const ziff = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var backwards: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&backwards), .{ .commit = "a333000", .files = &.{ziff} }));
    try std.testing.expect(backwards.finished());
    try std.testing.expect(backwards.saw("failure: That commit is for CNBetaWin3.3.3, an older version than the game (CNBetaWin3.3.4). An update file can't take a game back to an older version.\n"));
    try std.testing.expect(backwards.saw("info: Run `ZZZPSTools update --commit a33300000000` without the update file to see the choices.\n"));
    try std.testing.expect(!backwards.saw("That .ziff updates"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);

    // A commit for an older game version asks what now. "Pick another commit" opens the list.
    var another: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // What now? Pick another commit
        .{ .choose = 0 }, // Commit: the branch's newest
    });
    try runWith(world.context(&another), .{ .commit = "a333000" });
    try std.testing.expect(another.finished());
    try std.testing.expect(another.saw("warning: That commit is for CNBetaWin3.3.3, but the game in"));
    try std.testing.expect(another.asked("What now? [Pick another commit]"));
    try std.testing.expect(another.asked("Commit [2026-09-25  CNBetaWin3.3.4"));
    try std.testing.expectEqualStrings(testing.battlestats_commit, (try world.state()).active.?.selection.server.commit);

    // Installed anyway, the build is for the older version and the game stays as it is.
    var anyway: Recorder = .init(allocator, &.{.{ .choose = 1 }}); // What now? Install it anyway
    try runWith(world.context(&anyway), .{ .commit = "a333000" });
    try std.testing.expect(anyway.finished());
    const older_build = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.history.v333, older_build.selection.server.commit);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", older_build.selection.client_version);
    try std.testing.expect(older_build.picked);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "update --commit with an update file takes the game to that commit's version" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    var installing: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&installing);
    try std.testing.expect(installing.finished());
    const wrong = try world.at("zzz-3.3.3-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, wrong, "CNBetaWin3.3.3", "CNBetaWin3.3.5");
    const right = try world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, right, "CNBetaWin3.3.3", "CNBetaWin3.3.4");

    // A .ziff for another version is refused before anything changes.
    const runs = world.builds.runs;
    var refused: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&refused), .{ .commit = "a334000", .files = &.{wrong} }));
    try std.testing.expect(refused.saw("failure: That .ziff updates CNBetaWin3.3.3 -> CNBetaWin3.3.5, not CNBetaWin3.3.3 -> CNBetaWin3.3.4."));
    try std.testing.expect(refused.saw("info: Get the update CNBetaWin3.3.3 -> CNBetaWin3.3.4, then run `ZZZPSTools update --commit a33400000000` again with it.\n"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings(testing.history.v333, (try world.state()).active.?.selection.server.commit);

    // The right one is asked for nothing: only Zift's own questions.
    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ false, true, false } }, // Zift's menu: Verify only
        .{ .yes_no = true }, // Zift: Continue?
    });
    try runWith(world.context(&recorder), .{ .commit = "a334000", .files = &.{right} });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Do you have an update file"));
    try std.testing.expect(!recorder.asked("Install which?"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.3 to CNBetaWin3.3.4, with the server and patch for it."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", active.selection.client_version);
    try std.testing.expectEqualStrings(testing.history.v334, active.selection.server.commit);
    try std.testing.expect(active.picked);
}

test "update --commit waits until a stopped update is finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.installed();
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);
    const runs = world.builds.runs;

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&recorder), .{ .commit = "a334000" }));
    try std.testing.expect(recorder.saw("warning: The game's last update with a .ziff was stopped part-way."));
    try std.testing.expect(recorder.saw("failure: Finish the update that was stopped first: run `ZZZPSTools update` without --commit.\n"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings(testing.battlestats_commit, (try world.state()).active.?.selection.server.commit);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "update refuses a commit for another kind of client" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();
    // A battle-stats commit for the official global client. The patch for it is in thaumiel's
    // prod history.
    const live = "a022000000000000000000000000000000000000";
    try world.fake.put(try hosts.fileUrl(allocator, hosts.battlestats, live, "dpsv/config.zon"), ".{ .listen_address = \"127.0.0.1:12401\", .versions = .{ .@\"OSPRODWin3.2.0\" = .{ .servers = .{\"remielle\"} } } }");
    try world.fake.put(try hosts.fileUrl(allocator, hosts.battlestats, live, "build.zig.zon"), testing.build_zon);
    try world.fake.put(try commits.lookupUrl(allocator, hosts.battlestats, live[0..7]), try testing.commitObject(allocator, .{ .id = live, .date = "2026-09-20T10:00:00Z", .message = "Live server" }));
    const refusal = "failure: That commit is for the official global client (OSPRODWin3.2.0), but the game is the CN Beta client (CNBetaWin3.3.4). An update file can't turn one into the other.\n";
    const runs = world.builds.runs;

    // Typed: no list to go back to, so it ends, and says where such a commit can be installed.
    var typed: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&typed), .{ .commit = live[0..7] }));
    try std.testing.expect(typed.saw(refusal));
    try std.testing.expect(typed.saw("info: To install it, run `ZZZPSTools setup` and pick a game folder with the official global client.\n"));
    try std.testing.expect(!typed.asked("What now?"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings(testing.battlestats_commit, (try world.state()).active.?.selection.server.commit);

    // From the list: the list is asked again.
    try world.fake.put(try commits.listUrl(allocator, hosts.battlestats, "0.1.x", 1), try testing.commitList(allocator, &.{
        .{ .id = live, .date = "2026-09-26T10:00:00Z", .message = "Live server" },
        .{ .id = testing.battlestats_commit, .date = "2026-09-25T16:33:43Z", .message = "fix(rmpb): correct properties typo" },
        .{ .id = testing.history.v334, .date = "2026-09-25T16:04:43Z", .message = "Update to v3.3.4" },
    }));
    var listed: Recorder = .init(allocator, &.{
        .{ .choose = 1 }, // Install which? An older commit...
        .{ .choose = 0 }, // Commit: the Live one
        .{ .choose = 2 }, // Commit: Update to v3.3.4
    });
    try runWith(world.context(&listed), .{});
    try std.testing.expect(listed.finished());
    try std.testing.expect(listed.saw(refusal));
    try std.testing.expect(listed.saw("info: Pick another commit.\n"));
    try std.testing.expect(!listed.asked("What now?"));
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);
}

test "update file.ziff asks nothing but Zift's own questions" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    // Dragged into the console, so in quotes.
    try run(world.context(&recorder), &.{try std.fmt.allocPrint(allocator, "\"{s}\"", .{update})});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("A newer client version is available"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "dragged package paths in quotes and with spaces are accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try world.tmp.dir.createDirPath(io, "with space");
    const folder = try world.at("with space");
    const first = try std.fs.path.join(allocator, &.{ folder, "a.tar.zst" });
    const second = try std.fs.path.join(allocator, &.{ folder, "b.tar.zst" });
    try testing.writePackage(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6");
    const dragged_first = try std.fmt.allocPrint(allocator, "\"{s}\"", .{first});
    const dragged_second = try std.fmt.allocPrint(allocator, "\"{s}\"", .{second});
    const clean_first = try layout_mod.cleanPath(allocator, io, first);
    const clean_second = try layout_mod.cleanPath(allocator, io, second);
    try std.testing.expect(std.mem.indexOf(u8, clean_first, "with space") != null);
    try std.testing.expect(std.mem.indexOfScalar(u8, clean_first, '"') == null);

    // Typed after `update`: one, then two.
    var typed_one: Recorder = .init(allocator, &.{});
    const one = try setup.sortUpdateFiles(world.context(&typed_one), &.{dragged_first});
    try std.testing.expect(one == .packages);
    try std.testing.expectEqual(@as(usize, 1), one.packages.paths.len);
    try std.testing.expectEqualStrings(clean_first, one.packages.paths[0]);
    var typed_two: Recorder = .init(allocator, &.{});
    const two = try setup.sortUpdateFiles(world.context(&typed_two), &.{ dragged_first, dragged_second });
    try std.testing.expect(two == .packages);
    try std.testing.expectEqual(@as(usize, 2), two.packages.paths.len);
    try std.testing.expectEqualStrings(clean_first, two.packages.paths[0]);
    try std.testing.expectEqualStrings(clean_second, two.packages.paths[1]);

    // Answered when asked.
    var answered: Recorder = .init(allocator, &.{ .{ .text = dragged_first }, .{ .yes_no = true }, .{ .text = dragged_second }, .{ .yes_no = false } });
    const asked = try setup.askUpdateFiles(world.context(&answered));
    try std.testing.expect(answered.finished());
    try std.testing.expect(asked == .packages);
    try std.testing.expectEqual(@as(usize, 2), asked.packages.paths.len);
    try std.testing.expectEqualStrings(clean_first, asked.packages.paths[0]);
    try std.testing.expectEqualStrings(clean_second, asked.packages.paths[1]);
}

test "update refuses a .ziff given with a package, before anything is built" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const ziff = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    const package = try world.at("zzz_3.3.4_3.3.5_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{ ziff, package }));
    try std.testing.expect(recorder.saw("failure: A .ziff can't be combined with an hdiff package. Use .ziff files on their own."));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "update takes hdiff packages for a newer client, typed or asked for" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    // Typed after `update`, with Back up, Delete package and the basic check chosen in Zift's menu.
    const typed_world = try World.init(allocator);
    defer typed_world.deinit();
    const typed_game = try typed_world.installed();
    try testing.addFileList(allocator, io, typed_game);
    try testing.addNewerBattlestats(allocator, &typed_world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const typed_package = try typed_world.at("zzz_3.3.4_3.3.5_hdiff.tar.zst");
    try testing.writePackage(allocator, io, typed_package, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var typed: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ true, true, true } },
        .{ .choose = 1 },
        .{ .yes_no = true },
    });
    try run(typed_world.context(&typed), &.{typed_package});
    try std.testing.expect(typed.finished());
    try std.testing.expect(typed.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, typed_game)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try typed_world.state()).active.?.selection.client_version);
    try std.testing.expectEqual(@as(usize, 4), typed_world.builds.runs);
    // Delete package removed the package; Back up left its file in the game folder, and said so.
    try std.testing.expect(!typed_world.exists("zzz_3.3.4_3.3.5_hdiff.tar.zst"));
    try std.testing.expect(typed_world.exists("game/zzz_3.3.4_3.3.5_hdiff_backup.tar.zst"));
    const backup = try std.fs.path.join(allocator, &.{ try layout_mod.cleanPath(allocator, io, typed_game), "zzz_3.3.4_3.3.5_hdiff_backup.tar.zst" });
    try std.testing.expect(typed.saw(try std.fmt.allocPrint(allocator, "info: The files this update replaced are backed up in {s}.", .{backup})));
    try std.testing.expect(typed.noted(try std.fmt.allocPrint(allocator, "backup {s}: ", .{backup})));
    try std.testing.expect(typed.noted("packages deleted after the update: 1"));
    // Nothing is wrong with the game, so the check has nothing to warn about.
    try std.testing.expect(!typed.saw("The check found"));

    // Asked for after picking the newest game version, with Zift's defaults.
    const asked_world = try World.init(allocator);
    defer asked_world.deinit();
    const asked_game = try asked_world.installed();
    try testing.addFileList(allocator, io, asked_game);
    try testing.addNewerBattlestats(allocator, &asked_world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const asked_package = try asked_world.at("zzz_3.3.4_3.3.5_hdiff.tar.zst");
    try testing.writePackage(allocator, io, asked_package, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var asked: Recorder = .init(allocator, &.{
        .{ .choose = 1 },
        .{ .text = asked_package },
        .{ .yes_no = false },
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try run(asked_world.context(&asked), &.{});
    try std.testing.expect(asked.finished());
    try std.testing.expect(asked.asked("Install which? [CNBetaWin3.3.5: the newest game version (needs an update file from CNBetaWin3.3.4)]"));
    try std.testing.expect(asked.saw("success: Update complete. Run `ZZZPSTools run`."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, asked_game)).?.version);
    // Neither Back up nor Delete package was chosen.
    try std.testing.expect(asked_world.exists("zzz_3.3.4_3.3.5_hdiff.tar.zst"));
    try std.testing.expect(!asked.saw("backed up in"));
}

test "update with two packages applies both with one menu" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    // The first package says no version of its own; the last one says where they end.
    const first = try world.at("zzz_3.3.4_3.3.5a_hdiff.tar.zst");
    var spec = try testing.packageSpec(allocator, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5a");
    spec.version_info = null;
    try zift.testing.writeHdiffPackage(allocator, io, first, spec);
    const second = try world.at("zzz_3.3.5a_3.3.5_hdiff.zip");
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.5a", "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try run(world.context(&recorder), &.{ first, second });
    // One menu and one "Start the update?" for both.
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
    try std.testing.expect(recorder.saw("success: Update complete. Run `ZZZPSTools run`."));
    try std.testing.expect(recorder.saw("info: The game is now CNBetaWin3.3.5."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data CNBetaWin3.3.5",try world.tmp.dir.readFileAlloc(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", allocator, .limited(1024)));
    const after = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", after.active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", after.previous.?.selection.client_version);
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expect(recorder.noted("package versions: CNBetaWin3.3.4 -> CNBetaWin3.3.5 (from version_info)"));
}

test "a second package that fails leaves the first applied and says how to finish" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const first = try world.at("zzz_3.3.4_3.3.5a_hdiff.tar.zst");
    try testing.writePackage(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5a");
    // The second one's file list gives data.blk another MD5 (the same size), so it stops before its swap.
    const second = try world.at("zzz_3.3.5a_3.3.5_hdiff.zip");
    var spec = try testing.packageSpec(allocator, second, "CNBetaWin3.3.5a", "CNBetaWin3.3.5");
    spec.pkg_version = try std.mem.concat(allocator, u8, &.{
        try testing.manifestRow(allocator, "ZenlessZoneZeroBeta.exe", "pretend game"),
        try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/resources.assets", try testing.resources(allocator, "CNBetaWin3.3.5")),
        try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", "pretend game data CNBetaWin3.3.X"),
    });
    try zift.testing.writeHdiffPackage(allocator, io, second, spec);

    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{ first, second }));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("failure: The game was updated with zzz_3.3.4_3.3.5a_hdiff.tar.zst, but not with zzz_3.3.5a_3.3.5_hdiff.zip."));
    try std.testing.expect(recorder.saw("info: To finish, run `ZZZPSTools setup` again and give it the packages still to apply."));
    // The game moved to the first package's version, and nothing is half-done. The build for the
    // version they lead to was made, but isn't the active one: the active build is as it was.
    try std.testing.expectEqualStrings("CNBetaWin3.3.5a", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    const after = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", after.active.?.selection.client_version);
    try std.testing.expect(after.previous == null);
    try std.testing.expect(!recorder.saw("success:"));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));

    // Following the advice: setup with the second package made right finishes the update.
    try std.Io.Dir.cwd().deleteFile(io, second);
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.5a", "CNBetaWin3.3.5");
    var finishing: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.5
        .{ .choose = 0 }, // Game: keep the current folder
        .{ .yes_no = true }, // I have an update file from CNBetaWin3.3.5a
        .{ .text = second },
        .{ .yes_no = false },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try setup.run(world.context(&finishing));
    try std.testing.expect(finishing.finished());
    try std.testing.expect(finishing.asked("Do you have an update file from CNBetaWin3.3.5a (.ziff or hdiff package)?"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

/// Gives the pretend game at `game` (next to the ZZZPSTools folder) the voice-pack file
/// `testing.voicePackageSpec` patches, as it was.
fn addOldVoice(world: *World) !void {
    try world.tmp.dir.createDirPath(std.testing.io, "game/ZenlessZoneZeroBeta_Data/Persistent/Audio");
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/" ++ testing.voice_file, .data = "old voice" });
}

test "packages that leave the game's version as it is are applied without another build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try addOldVoice(world);
    const before = (try world.state()).active.?;
    const voice = try world.at("zzz_3.3.4_voice_hdiff.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, voice, try testing.voicePackageSpec(allocator, voice, "CNBetaWin3.3.4", "pretend game data"));

    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try run(world.context(&recorder), &.{voice});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Applied zzz_3.3.4_voice_hdiff.tar.zst to the game; it's still CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("success: Update complete. Run `ZZZPSTools run`."));
    try std.testing.expect(!recorder.saw("Updated the"));
    try std.testing.expect(!recorder.saw("rollback"));
    try std.testing.expect(recorder.noted("package versions: CNBetaWin3.3.4 -> CNBetaWin3.3.4 (from unchanged)"));
    // The voice file is new, the game's version is the same, and nothing was built again.
    try std.testing.expectEqualStrings("new voice", try world.tmp.dir.readFileAlloc(io, "game/" ++ testing.voice_file, allocator, .limited(64)));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    const after = try world.state();
    try std.testing.expectEqualStrings(before.folder, after.active.?.folder);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", after.active.?.selection.client_version);
    try std.testing.expect(after.previous == null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "update names only the packages it applied" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try addOldVoice(world);
    const voice = try world.at("zzz_3.3.4_voice_hdiff.tar.zst");
    try zift.testing.writeHdiffPackage(allocator, io, voice, try testing.voicePackageSpec(allocator, voice, "CNBetaWin3.3.4", "pretend game data"));
    // It doesn't change the version either, and its pkg_version gives data.blk another MD5 (the
    // same size), so it stops before its swap.
    const broken = try world.at("zzz_3.3.4_fix_hdiff.tar.zst");
    const data_blk = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk";
    try zift.testing.writeHdiffPackage(allocator, io, broken, .{
        .files = &.{.{ .path = data_blk, .data = "pretend game data" }},
        .pkg_version = try std.mem.concat(allocator, u8, &.{
            try testing.manifestRow(allocator, "ZenlessZoneZeroBeta.exe", "pretend game"),
            try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/resources.assets", try testing.resources(allocator, "CNBetaWin3.3.4")),
            try testing.manifestRow(allocator, data_blk, "pretend game datX"),
        }),
    });

    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try run(world.context(&recorder), &.{ voice, broken });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("new voice", try world.tmp.dir.readFileAlloc(io, "game/" ++ testing.voice_file, allocator, .limited(64)));
    try std.testing.expect(recorder.saw("warning: zzz_3.3.4_fix_hdiff.tar.zst wasn't applied."));
    try std.testing.expect(recorder.saw("success: Applied zzz_3.3.4_voice_hdiff.tar.zst to the game; it's still CNBetaWin3.3.4."));
    try std.testing.expect(!recorder.saw("Applied zzz_3.3.4_voice_hdiff.tar.zst, zzz_3.3.4_fix_hdiff.tar.zst"));
    try std.testing.expect(recorder.saw("success: Update complete. Run `ZZZPSTools run`."));
}

test "a package left out after the game reached its version is saved with the build and applied by update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    try testing.addFileList(allocator, io, game_path);
    try addOldVoice(world);
    const game_package = try world.at("zzz_3.3.3_3.3.4_hdiff.tar.zst");
    try testing.writePackage(allocator, io, game_package, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    // The voice package also rewrites data.blk, and its pkg_version gives that another MD5 (the
    // same size), so it stops before its swap, once the game package has made the game 3.3.4.
    const voice = try world.at("zzz_3.3.4_voice_hdiff.tar.zst");
    const data_blk = "ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk";
    var bad = try testing.voicePackageSpec(allocator, voice, "CNBetaWin3.3.4", "pretend game data CNBetaWin3.3.4");
    bad.files = &.{.{ .path = data_blk, .data = "pretend game data CNBetaWin3.3.4" }};
    bad.pkg_version = try std.mem.concat(allocator, u8, &.{
        try testing.manifestRow(allocator, "ZenlessZoneZeroBeta.exe", "pretend game"),
        try testing.manifestRow(allocator, "ZenlessZoneZeroBeta_Data/resources.assets", try testing.resources(allocator, "CNBetaWin3.3.4")),
        try testing.manifestRow(allocator, data_blk, "pretend game data CNBetaWin3.3.X"),
    });
    try zift.testing.writeHdiffPackage(allocator, io, voice, bad);

    var recorder: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 0 }, // Version: CNBetaWin3.3.4
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = true }, // I have an update file
        .{ .text = game_package },
        .{ .yes_no = true }, // Another package
        .{ .text = voice },
        .{ .yes_no = false },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try setup.run(world.context(&recorder));
    try std.testing.expect(recorder.finished());
    // The game reports the version setup wanted, so setup saved the build, and says what's left.
    const typed = try layout_mod.cleanPath(allocator, io, voice);
    try std.testing.expect(recorder.saw(try std.fmt.allocPrint(allocator, "warning: zzz_3.3.4_voice_hdiff.tar.zst wasn't applied. To apply it, run `ZZZPSTools update {s}`.", .{typed})));
    try std.testing.expect(!recorder.saw("ZZZPSTools setup` again"));
    try std.testing.expect(recorder.saw("info: The game is now CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("success: Setup complete. Run `ZZZPSTools run`."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("old voice", try world.tmp.dir.readFileAlloc(io, "game/" ++ testing.voice_file, allocator, .limited(64)));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);

    // Following the advice, with the voice package made right.
    try std.Io.Dir.cwd().deleteFile(io, voice);
    try zift.testing.writeHdiffPackage(allocator, io, voice, try testing.voicePackageSpec(allocator, voice, "CNBetaWin3.3.4", "pretend game data CNBetaWin3.3.4"));
    var later: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ false, false, true } },
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try run(world.context(&later), &.{typed});
    try std.testing.expect(later.finished());
    try std.testing.expect(later.saw("success: Applied zzz_3.3.4_voice_hdiff.tar.zst to the game; it's still CNBetaWin3.3.4."));
    try std.testing.expectEqualStrings("new voice", try world.tmp.dir.readFileAlloc(io, "game/" ++ testing.voice_file, allocator, .limited(64)));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);
}

test "update <package> takes the version from the package" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const unknown = try world.at("zzz_3.3.4_3.3.9_hdiff.tar.zst");
    try testing.writePackage(allocator, io, unknown, "CNBetaWin3.3.4", "CNBetaWin3.3.9");

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{unknown}));
    try std.testing.expect(recorder.saw("failure: That package updates the game to CNBetaWin3.3.9, but Battle-stats (adds combat logs) has no version for it yet."));
    try std.testing.expect(recorder.noted("package versions: CNBetaWin3.3.4 -> CNBetaWin3.3.9 (from version_info)"));

    // Two packages that lead there: plural.
    const first = try world.at("first.tar.zst");
    try testing.writePackage(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.8");
    const second = try world.at("second.zip");
    try testing.writePackage(allocator, io, second, "CNBetaWin3.3.8", "CNBetaWin3.3.9");
    var several: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&several), &.{ first, second }));
    try std.testing.expect(several.saw("failure: Those packages update the game to CNBetaWin3.3.9, but Battle-stats (adds combat logs) has no version for it yet."));

    // Nothing was built or changed, and the lock is gone.
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a version the game doesn't report after the update still shows the backup" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    // The package says it leads to 3.3.5, but its resources.assets reports 3.3.6.
    const package = try world.at("zzz_3.3.4_3.3.5_hdiff.tar.zst");
    var spec = try testing.packageSpec(allocator, package, "CNBetaWin3.3.4", "CNBetaWin3.3.6");
    spec.version_info = "CNBetaWin3.3.5";
    try zift.testing.writeHdiffPackage(allocator, io, package, spec);

    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ true, false, true } }, // Back up
        .{ .choose = 0 },
        .{ .yes_no = true },
    });
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{package}));
    try std.testing.expect(recorder.finished());
    // The game changed and can't be undone, so the backup is the way back: it is named, and so
    // is the version the game reports, in that order.
    const backup = try std.fs.path.join(allocator, &.{ try layout_mod.cleanPath(allocator, io, game_path), "zzz_3.3.4_3.3.5_hdiff_backup.tar.zst" });
    const backup_line = try std.fmt.allocPrint(allocator, "info: The files this update replaced are backed up in {s}.", .{backup});
    const mismatch = "failure: After the update the game reports CNBetaWin3.3.6, not CNBetaWin3.3.5.";
    const log = recorder.log.written();
    const backup_at = std.mem.indexOf(u8, log, backup_line) orelse return error.TestUnexpectedResult;
    const mismatch_at = std.mem.indexOf(u8, log, mismatch) orelse return error.TestUnexpectedResult;
    try std.testing.expect(backup_at < mismatch_at);
    try std.testing.expect(recorder.noted(try std.fmt.allocPrint(allocator, "backup {s}: ", .{backup})));
    try std.testing.expect(world.exists("game/zzz_3.3.4_3.3.5_hdiff_backup.tar.zst"));
    try std.testing.expect(!recorder.saw("The game is now"));
    // The game was updated and state.zon wasn't saved: the active build is as it was.
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);
}

test "update refuses packages that don't fit before anything is built" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");

    // Asked for after picking the newest game version, a package for another version is refused
    // with the update the next version needs.
    const other = try world.at("zzz_3.3.4_3.3.9_hdiff.tar.zst");
    try testing.writePackage(allocator, io, other, "CNBetaWin3.3.4", "CNBetaWin3.3.9");
    var wrong: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .text = other }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, run(world.context(&wrong), &.{}));
    try std.testing.expect(wrong.finished());
    try std.testing.expect(wrong.saw("failure: That package updates the game to CNBetaWin3.3.9, not CNBetaWin3.3.5."));
    try std.testing.expect(wrong.saw("Get the update files from CNBetaWin3.3.4, then run `ZZZPSTools update` again. To stay on CNBetaWin3.3.4 for now, keep this build when update asks."));

    // A package that doesn't fit the game says so, and doesn't send the player for another one.
    const misfit = try world.at("zzz_3.3.10_3.3.5_hdiff.tar.zst");
    try testing.writePackage(allocator, io, misfit, "CNBetaWin3.3.10", "CNBetaWin3.3.5");
    var unfit: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&unfit), &.{misfit}));
    try std.testing.expect(unfit.saw("failure: This package doesn't fit the game: 1 game file isn't what it expects."));
    try std.testing.expect(!unfit.saw("The next game version needs the update"));
    var unfit_asked: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .text = misfit }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, run(world.context(&unfit_asked), &.{}));
    try std.testing.expect(unfit_asked.finished());
    try std.testing.expect(unfit_asked.saw("failure: This package doesn't fit the game: 1 game file isn't what it expects."));
    try std.testing.expect(!unfit_asked.saw("Get the update"));

    // Not an update package at all.
    const full_game = try world.at("full-game.zip");
    try zift.testing.writeZip(allocator, io, full_game, &.{.{ .path = "ZenlessZoneZeroBeta.exe", .data = "exe" }});
    var not_package: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&not_package), &.{full_game}));
    try std.testing.expect(not_package.saw(try std.fmt.allocPrint(allocator, "failure: {s} isn't an update package: it has no hdifffiles.txt.", .{try layout_mod.cleanPath(allocator, io, full_game)})));
    try std.testing.expect(not_package.saw("The next game version needs update files from CNBetaWin3.3.4 up to CNBetaWin3.3.5 (.ziff files or hdiff packages)."));

    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a .ziff that doesn't fit is refused before anything changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const old = try world.at("old.ziff");
    try testing.writeUpdate(allocator, io, old, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    const unknown = try world.at("unknown.ziff");
    try testing.writeUpdate(allocator, io, unknown, "CNBetaWin3.3.4", "CNBetaWin3.3.9");

    // A file the game is past isn't an error: nothing is needed from it.
    var given_old: Recorder = .init(allocator, &.{});
    try run(world.context(&given_old), &.{old});
    try std.testing.expect(given_old.saw("info: Not needed: old.ziff (the game is already past it)."));
    try std.testing.expect(given_old.saw("info: The game is already CNBetaWin3.3.4, so those files aren't needed."));
    try std.testing.expect(given_old.saw("The next game version needs update files from CNBetaWin3.3.4 up to CNBetaWin3.3.5 (.ziff files or hdiff packages)."));

    var given_unknown: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&given_unknown), &.{unknown}));
    try std.testing.expect(given_unknown.saw("That .ziff updates the game to CNBetaWin3.3.9, but Battle-stats (adds combat logs) has no version for it yet."));

    var asked: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .text = old } });
    try std.testing.expectError(error.Reported, run(world.context(&asked), &.{}));
    try std.testing.expect(asked.saw("That .ziff updates CNBetaWin3.3.3 -> CNBetaWin3.3.4, but the game is CNBetaWin3.3.4."));
    try std.testing.expect(asked.saw("Get the update files from CNBetaWin3.3.4, then run `ZZZPSTools update` again."));

    // Keeping this build: this version's server and patch are already the newest.
    var declined: Recorder = .init(allocator, &.{.{ .choose = 0 }});
    try run(world.context(&declined), &.{});
    try std.testing.expect(declined.saw("The server and patch for CNBetaWin3.3.4 are up to date"));

    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "an update stopped part-way through the .ziff is finished with the same .ziff, and nothing else touches the game first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);

    // Not rolled back, cleaned or verified while it's half updated.
    var rolled: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, @import("rollback.zig").run(world.context(&rolled)));
    try std.testing.expect(rolled.saw("The game's last update with a .ziff was stopped part-way"));
    for ([_]@import("gamefiles.zig").Which{ .clean, .verify }) |which| {
        var refused: Recorder = .init(allocator, &.{});
        try std.testing.expectError(error.Reported, @import("gamefiles.zig").run(world.context(&refused), which));
        try std.testing.expect(refused.saw("The game's last update with a .ziff was stopped part-way"));
    }

    // Answering no at Zift's "Continue?" leaves it as it was, and says how to finish it.
    var declined: Recorder = .init(allocator, &.{ .{ .text = update }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, run(world.context(&declined), &.{}));
    try std.testing.expect(declined.saw("Finishing it needs the same .ziff file."));
    try std.testing.expect(declined.saw("run the same command again with the same .ziff"));
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);

    // update asks for the .ziff, and Zift carries on where it stopped.
    var recorder: Recorder = .init(allocator, &.{ .{ .text = update }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

test "a stopped .ziff with files that don't fit is asked about and finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    // A shared sound file (as LiveAudio leaves it), a missing crash handler, an older voice file.
    const full = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full";
    const sound = full ++ "/SoundBank_SFX_0.pck";
    const voice = full ++ "/Cn/SoundBank_Cn_0.pck";
    const sound_old = try testing.repeated(allocator, "shared sound 3.3.4\n", 700);
    const voice_old = try testing.repeated(allocator, "voice bank 3.3.4\n", 700);
    const crash_old = try testing.repeated(allocator, "crash handler 3.3.4\n", 700);
    try world.tmp.dir.createDirPath(io, "outside");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "outside/SoundBank_SFX_0.pck", .data = sound_old });
    try world.tmp.dir.createDirPath(io, "game/" ++ full ++ "/Cn");
    try zift.testing.hardLink(allocator, try world.at("outside/SoundBank_SFX_0.pck"), try world.at("game/" ++ sound));
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice, .data = voice_old[0 .. voice_old.len / 2] });
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{
        .{ .path = sound, .old = sound_old, .new = try std.mem.concat(allocator, u8, &.{ sound_old, "3.3.5" }) },
        .{ .path = voice, .old = voice_old, .new = try std.mem.concat(allocator, u8, &.{ voice_old, "3.3.5" }) },
        .{ .path = "UnityCrashHandler64.exe", .old = crash_old, .new = try std.mem.concat(allocator, u8, &.{ crash_old, "3.3.5" }) },
    });
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));

    var recorder: Recorder = .init(allocator, &.{ .{ .text = update }, .{ .yes_no = true }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: 1 game file is also kept in another folder"));
    try std.testing.expect(recorder.asked("Update everything else and leave these files as they are? [yes]"));
    try std.testing.expect(recorder.saw("warning: Left as they were: 2 files."));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings(sound_old, try world.tmp.dir.readFileAlloc(io, "outside/SoundBank_SFX_0.pck", allocator, .unlimited));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

test "a .ziff that already ran through with errors is checked and finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    // As the owner's game was: the first run (an older ZZZPSTools, no check) stopped on a shared
    // sound file, a missing crash handler and an older voice file, and finished the files after them.
    const full = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full";
    const sound = full ++ "/SoundBank_SFX_0.pck";
    const voice = full ++ "/Cn/SoundBank_Cn_0.pck";
    const sound_old = try testing.repeated(allocator, "shared sound 3.3.4\n", 700);
    const voice_old = try testing.repeated(allocator, "voice bank 3.3.4\n", 700);
    const crash_old = try testing.repeated(allocator, "crash handler 3.3.4\n", 700);
    try world.tmp.dir.createDirPath(io, "outside");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "outside/SoundBank_SFX_0.pck", .data = sound_old });
    try world.tmp.dir.createDirPath(io, "game/" ++ full ++ "/Cn");
    try zift.testing.hardLink(allocator, try world.at("outside/SoundBank_SFX_0.pck"), try world.at("game/" ++ sound));
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice, .data = voice_old[0 .. voice_old.len / 2] });
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{
        .{ .path = sound, .old = sound_old, .new = try std.mem.concat(allocator, u8, &.{ sound_old, "3.3.5" }) },
        .{ .path = voice, .old = voice_old, .new = try std.mem.concat(allocator, u8, &.{ voice_old, "3.3.5" }) },
        .{ .path = "UnityCrashHandler64.exe", .old = crash_old, .new = try std.mem.concat(allocator, u8, &.{ crash_old, "3.3.5" }) },
    });
    var none: zift.ScriptedPrompter = .{ .answers = &.{} };
    var output: std.Io.Writer.Discarding = .init(&.{});
    try std.testing.expectError(error.CompletedWithErrors, zift.applyDelta(allocator, io, .{ .delta_path = update, .directory_path = game_path, .options = .{}, .assume_yes = true, .prompter = none.prompter(), .out = &output.writer }));
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));
    const resources_new = try world.tmp.dir.readFileAlloc(io, "game/ZenlessZoneZeroBeta_Data/resources.assets", allocator, .unlimited);

    var recorder: Recorder = .init(allocator, &.{ .{ .text = update }, .{ .yes_no = true }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: 1 game file is also kept in another folder"));
    try std.testing.expect(recorder.saw("warning: Left as they were: 2 files."));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings(resources_new, try world.tmp.dir.readFileAlloc(io, "game/ZenlessZoneZeroBeta_Data/resources.assets", allocator, .unlimited));
    try std.testing.expectEqualStrings(sound_old, try world.tmp.dir.readFileAlloc(io, "outside/SoundBank_SFX_0.pck", allocator, .unlimited));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

test "an update stopped part-way through the .ziff isn't finished with packages" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);
    const package = try world.at("zzz_3.3.4_3.3.5_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    const wrong = "failure: That's an hdiff package, but the update that was stopped used a .ziff.";

    // Typed after `update`, or asked for.
    var typed: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&typed), &.{package}));
    try std.testing.expect(typed.saw(wrong));
    try std.testing.expect(typed.saw("info: Finishing it needs the same .ziff file."));
    var asked: Recorder = .init(allocator, &.{.{ .text = package }});
    try std.testing.expectError(error.Reported, run(world.context(&asked), &.{}));
    try std.testing.expect(asked.finished());
    try std.testing.expect(asked.asked("Update file (.ziff) []\n  = file .ziff\n"));
    try std.testing.expect(asked.asked("Update file (.ziff)"));
    try std.testing.expect(asked.saw(wrong));

    // Nothing was built or changed.
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .ziff), try zift.unfinishedUpdateKind(io, game_path));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a package swap cut short is finished with the same packages, and nothing else touches the game first" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addFileList(allocator, io, game_path);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.5");
    const package = try world.at("zzz_3.3.4_3.3.5_hdiff.tar.zst");
    try testing.cutShortSwap(allocator, io, game_path, package, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, game_path));
    // The half-swapped game doesn't fit the package, which is why only its versions are checked.
    var probe: Recorder = .init(allocator, &.{});
    var unfit: setup.Packages = .{ .paths = &.{package} };
    try std.testing.expectError(error.Reported, setup.checkPackages(world.context(&probe), game_path, &unfit, null, null, false));
    try std.testing.expect(probe.saw("failure: This package doesn't fit the game: 1 game file isn't what it expects."));

    // Not rolled back, cleaned or verified while it's half updated.
    var rolled: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, @import("rollback.zig").run(world.context(&rolled)));
    try std.testing.expect(rolled.saw("failure: The game's last update with an hdiff package was cut short while swapping files, so some game files are new and some aren't."));
    try std.testing.expect(rolled.saw("info: To finish it, run `ZZZPSTools update <package>...` with the same package files, or `ZZZPSTools setup` again if setup was updating the game."));
    // And how to get out when it can't be finished: a reinstall over the folder leaves the
    // record and the work folders, which keep refusing until they're deleted.
    const way_out = "info: If it can't be finished, install the game into a new folder with `ZZZPSTools setup` (pick \"A full-client archive (.zip or .tar.zst) to unpack\"), or, after reinstalling it over this folder or unpacking the backup, delete .zift-package-update and the .zift-work folders in the game folder.";
    try std.testing.expect(rolled.saw(way_out));
    for ([_]@import("gamefiles.zig").Which{ .clean, .verify }) |which| {
        var refused: Recorder = .init(allocator, &.{});
        try std.testing.expectError(error.Reported, @import("gamefiles.zig").run(world.context(&refused), which));
        try std.testing.expect(refused.saw("failure: The game's last update with an hdiff package was cut short while swapping files, so some game files are new and some aren't."));
        try std.testing.expect(refused.saw(way_out));
        try std.testing.expect(!refused.saw(".ziff"));
    }

    // A .ziff can't finish it, typed or asked for.
    const ziff = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, ziff, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    const wrong = "failure: That's a .ziff, but the update that was cut short used hdiff packages.";
    var typed: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&typed), &.{ziff}));
    try std.testing.expect(typed.saw("warning: The game's last update with an hdiff package was cut short while swapping files. Finishing it needs the same package files."));
    try std.testing.expect(typed.saw(wrong));
    var asked_ziff: Recorder = .init(allocator, &.{.{ .text = ziff }});
    try std.testing.expectError(error.Reported, run(world.context(&asked_ziff), &.{}));
    try std.testing.expect(asked_ziff.finished());
    try std.testing.expect(asked_ziff.saw(wrong));
    try std.testing.expectEqual(@as(?zift.UnfinishedKind, .package), try zift.unfinishedUpdateKind(io, game_path));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);

    // The same package finishes it. Nothing is left to apply after that, so there's no menu.
    var recorder: Recorder = .init(allocator, &.{ .{ .text = package }, .{ .yes_no = false } });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.saw("info: Finished the update that was cut short."));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
    try std.testing.expect(recorder.saw("info: The game is now CNBetaWin3.3.5."));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("pretend game data CNBetaWin3.3.5", try world.tmp.dir.readFileAlloc(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets/data.blk", allocator, .limited(1024)));
    const after = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", after.active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", after.previous.?.selection.client_version);
}

test "a damaged record of an update in progress stops update with plain words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/.zift-package-update", .data = "not a record" });

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{}));
    try std.testing.expect(recorder.saw("failure: The record of a game update in progress (.zift-package-update in the game folder) is damaged. Install the game again, or delete that file if you're sure the last update finished."));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "a save backup that can't be removed is kept with a warning, and the update carries on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    data.close(io);
    // Every backup holds another save: a copy would go before the oldest one.
    for (1..12) |day| {
        const folder = try std.fmt.allocPrint(allocator, "ZZZPSTools/backups/Persistent-2026-09-{d:0>2}_12-00-00", .{day});
        try world.tmp.dir.createDirPath(io, folder);
        try world.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/USD_1.bin", .{folder}), .data = folder });
    }
    // The oldest backup has a file another program holds open.
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/backups/Persistent-2026-09-01_12-00-00/open.bin", .data = "in use" });
    const held = try testing.holdOpen(allocator, try world.at("ZZZPSTools/backups/Persistent-2026-09-01_12-00-00/open.bin"));
    defer testing.release(held);
    try testing.addNewerBattlestats(allocator, &world.fake,newer_server, newer_patch, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.saw("warning: Couldn't remove all the old save backups in backups\\"));
    try std.testing.expect(recorder.saw("success: Update complete."));
    try std.testing.expectEqualStrings(newer_server, (try world.state()).active.?.selection.server.commit);
    // The held file can't even be looked at, so check its folder is still there.
    var kept = try world.tmp.dir.openDir(io, "ZZZPSTools/backups/Persistent-2026-09-01_12-00-00", .{});
    kept.close(io);
}

test "updates that fail again and again back the same saves up once, so the older backups stay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    // Nine older backups of other saves: with this one, as many as are kept.
    for (1..10) |day| {
        const folder = try std.fmt.allocPrint(allocator, "ZZZPSTools/backups/Persistent-2026-09-{d:0>2}_12-00-00/SDK", .{day});
        try world.tmp.dir.createDirPath(io, folder);
        try world.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "{s}/passwd", .{folder}), .data = folder });
    }
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    world.builds.fail = .server;

    var first: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try std.testing.expectError(error.Reported, run(world.context(&first), &.{}));
    try std.testing.expect(first.saw("info: Saves backed up to backups\\Persistent-2026-09-28_19-15-17."));
    for (0..2) |_| {
        world.now += 60;
        var again: Recorder = .init(allocator, &.{.{ .choose = 1 }});
        try std.testing.expectError(error.Reported, run(world.context(&again), &.{}));
        try std.testing.expect(again.saw("info: The saves are in backups\\Persistent-2026-09-28_19-15-17 already, and haven't changed since."));
        try std.testing.expect(!again.saw("Saves backed up to"));
    }
    try std.testing.expect(world.exists("ZZZPSTools/backups/Persistent-2026-09-01_12-00-00/SDK/passwd"));
    try std.testing.expect(!world.exists("ZZZPSTools/backups/Persistent-2026-09-28_19-16-17"));

    // Saves that changed are backed up again, and the oldest backup makes room.
    try players.writeSample(io, data, &.{ 1, 2 }, &.{ "tester", "friend" });
    var changed: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try std.testing.expectError(error.Reported, run(world.context(&changed), &.{}));
    try std.testing.expect(changed.saw("info: Saves backed up to backups\\Persistent-2026-09-28_19-17-17."));
    try std.testing.expect(!world.exists("ZZZPSTools/backups/Persistent-2026-09-01_12-00-00"));
    try std.testing.expect(world.exists("ZZZPSTools/backups/Persistent-2026-09-28_19-15-17/SDK/passwd"));
}

test "update refuses a ZZZPSTools folder whose path is too long, as setup does" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    var ctx = world.context(&recorder);
    ctx.layout = .{ .root = try std.fmt.allocPrint(allocator, "C:\\{s}", .{&@as([120]u8, @splat('x'))}) };
    try std.testing.expectError(error.Reported, run(ctx, &.{}));
    try std.testing.expect(recorder.saw("The ZZZPSTools folder's path is too long"));
}

test "Ctrl+C stops update between steps, with nothing changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");
    zift.requestStop();
    defer zift.clearStop();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Interrupted, run(world.context(&recorder), &.{}));
    try std.testing.expectEqualStrings(testing.battlestats_commit, (try world.state()).active.?.selection.server.commit);
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "update is refused before setup, while the servers run, and when the game was changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    var fresh: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&fresh), &.{}));
    try std.testing.expect(fresh.saw("ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first."));

    const game_path = try world.installed();
    world.system.others = &.{.{ .pid = 900, .name = "ZZZPSTools.exe" }};
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/run.lock", .data = ".{ .command = .run, .pid = 900, .program = \"ZZZPSTools.exe\" }" });
    var during_run: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&during_run), &.{}));
    try std.testing.expect(during_run.saw("The servers are running. Stop them first"));
    try std.testing.expectEqual(@as(usize, 2), world.builds.runs);

    world.system.others = &.{};
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    var changed: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&changed), &.{}));
    try std.testing.expect(changed.saw("The game is CNBetaWin3.3.3, but the installed server is for CNBetaWin3.3.4."));
    try std.testing.expect(changed.saw("Run `ZZZPSTools setup` instead: it can update the game with an update file (.ziff or hdiff package), or install a version for this game."));
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "update puts live audio left in the game back before checking the .ziff" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try layout_mod.cleanPath(allocator, io, try world.installed());
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    const p = try testing.leaveLiveAudioIn(allocator, io, game_path);
    try world.liveAudioOn(game_path);
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    const sound = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/SoundBank_SFX_0.pck";
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = sound, .old = "beta sfx", .new = "beta sfx 3.3.5" }});

    var recorder: Recorder = .init(allocator, &.{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    try run(world.context(&recorder), &.{update});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("kept in another folder"));
    try std.testing.expect(!recorder.asked("Update everything else"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("beta sfx 3.3.5", try testing.liveAudioSfx(allocator, io, p));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().statFile(io, p.beta, .{}));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, io, p));
}

const menu_and_yes = [_]zift.ScriptedPrompter.Answer{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } };

/// A game installed at 3.3.4 with the list's newest at 3.3.6, and an update file for each step.
const TwoSteps = struct {
    world: *World,
    game: []const u8,
    first: []const u8,
    second: []const u8,

    fn init(allocator: std.mem.Allocator) !TwoSteps {
        const io = std.testing.io;
        const world = try World.init(allocator);
        const game_path = try world.installed();
        try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
        const first = try world.at("zzz-3.3.4-3.3.5.ziff");
        const second = try world.at("zzz-3.3.5-3.3.6.ziff");
        try testing.writeUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
        try testing.writeUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6");
        return .{ .world = world, .game = game_path, .first = first, .second = second };
    }

    fn gameVersion(self: TwoSteps) ![]const u8 {
        return (try zift.detectIdentity(self.world.allocator, std.testing.io, self.game)).?.version;
    }

    fn backups(self: TwoSteps) !usize {
        var dir = self.world.tmp.dir.openDir(std.testing.io, "ZZZPSTools/backups", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => |e| return e,
        };
        defer dir.close(std.testing.io);
        var count: usize = 0;
        var entries = dir.iterate();
        while (try entries.next(std.testing.io)) |_| count += 1;
        return count;
    }
};

test "update takes several .ziff files in any order, with one of everything" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try t.world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try t.world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    data.close(io);
    const runs = t.world.builds.runs;

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(t.world.context(&recorder), &.{ t.second, t.first });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: Step 1 of 2: CNBetaWin3.3.4 -> CNBetaWin3.3.5\n"));
    try std.testing.expect(recorder.saw("info: Step 2 of 2: CNBetaWin3.3.5 -> CNBetaWin3.3.6\n"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.6, in 2 steps, with the server and patch for it."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
    const after = try t.world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", after.active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", after.previous.?.selection.client_version);
    // One build (server and patch), for the version it ended on, and one save backup.
    try std.testing.expectEqual(runs + 2, t.world.builds.runs);
    try std.testing.expectEqual(@as(usize, 1), try t.backups());
}

test "a single .ziff shows no step lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(world.context(&recorder), &.{update});
    try std.testing.expect(!recorder.saw("Step 1 of"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
}

test "Back up happens once, before step 1" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    const backup = try t.world.at("game backup");

    var recorder: Recorder = .init(allocator, &.{
        .{ .toggles = &.{ true, true, false } }, // Zift's menu: Back up and Verify
        .{ .choose = 1 }, // Backup folder: Another folder...
        .{ .text = backup },
        .{ .yes_no = true }, // Zift: Continue?
    });
    try run(t.world.context(&recorder), &.{ t.first, t.second });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
    // The backup holds the game as it was before step 1.
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, backup)).?.version);
}

test "a failed build changes nothing with several files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    t.world.builds.fail = .server;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{ t.first, t.second }));
    try std.testing.expect(!recorder.saw("Step 1 of 2"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try t.world.state()).active.?.selection.client_version);
}

test "live audio is put back once, before the check of several files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try layout_mod.cleanPath(allocator, io, try world.installed());
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
    const p = try testing.leaveLiveAudioIn(allocator, io, game_path);
    try world.liveAudioOn(game_path);
    const sound = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/SoundBank_SFX_0.pck";
    const first = try world.at("zzz-3.3.4-3.3.5.ziff");
    const second = try world.at("zzz-3.3.5-3.3.6.ziff");
    try testing.writeDeltaUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = sound, .old = "beta sfx", .new = "beta sfx 3.3.5" }});
    try testing.writeDeltaUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = sound, .old = "beta sfx 3.3.5", .new = "beta sfx 3.3.6" }});

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(world.context(&recorder), &.{ first, second });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("kept in another folder"));
    try std.testing.expect(!recorder.asked("Update everything else"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("beta sfx 3.3.6", try testing.liveAudioSfx(allocator, io, p));
    try std.testing.expect(!try liveaudio.sessionOpen(allocator, io, p));
}

test "the files left are said once, at the end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
    const voice = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/Cn/SoundBank_Cn_0.pck";
    const old = try testing.repeated(allocator, "voice bank line\n", 700);
    const middle = try std.mem.concat(allocator, u8, &.{ old, "3.3.5" });
    const voice_now = old[0 .. old.len / 2];
    try world.tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/Cn");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice, .data = voice_now });
    const first = try world.at("zzz-3.3.4-3.3.5.ziff");
    const second = try world.at("zzz-3.3.5-3.3.6.ziff");
    try testing.writeDeltaUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = voice, .old = old, .new = middle }});
    try testing.writeDeltaUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = voice, .old = middle, .new = try std.mem.concat(allocator, u8, &.{ middle, "3.3.6" }) }});

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    try run(world.context(&recorder), &.{ first, second });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "Left as they were: 1 file."));
    try std.testing.expectEqualStrings(voice_now, try world.tmp.dir.readFileAlloc(io, "game/" ++ voice, allocator, .unlimited));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "typed: a file the game is past is skipped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    const old = try t.world.at("zzz-3.3.3-3.3.4.ziff");
    try testing.writeUpdate(allocator, io, old, "CNBetaWin3.3.3", "CNBetaWin3.3.4");
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(t.world.context(&recorder), &.{ old, t.first, t.second });
    try std.testing.expect(recorder.saw("info: Not needed: zzz-3.3.3-3.3.4.ziff (the game is already past it)."));
    try std.testing.expect(recorder.saw("in 2 steps"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "typed: nothing connects" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{t.second}));
    try std.testing.expect(recorder.saw("failure: That .ziff updates CNBetaWin3.3.5 -> CNBetaWin3.3.6, but the game is CNBetaWin3.3.4."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
}

test "the same .ziff twice is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{ t.first, t.first }));
    try std.testing.expect(recorder.saw(" was given twice."));
}

test "a damaged .ziff among several changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try t.world.tmp.dir.writeFile(io, .{ .sub_path = "bad.ziff", .data = "ZIFF but not really one" });
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{ t.first, try t.world.at("bad.ziff") }));
    try std.testing.expect(recorder.saw("as a .ziff update."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
}

test "update --commit with several files, and one going past the commit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.at("game");
    try testing.writeGame(allocator, io, game_path, "CNBetaWin3.3.3");
    var installing: Recorder = .init(allocator, &.{
        .{ .choose = 0 }, // Server: Battle-stats
        .{ .choose = 1 }, // Version: An older commit...
        .{ .choose = 2 }, // Commit: Update to v3.3.3
        .{ .choose = 0 }, // Game: a folder I already have
        .{ .text = game_path },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    });
    try world.setup(&installing);
    const first = try world.at("first.ziff");
    const second = try world.at("second.ziff");
    const beyond = try world.at("beyond.ziff");
    try testing.writeUpdate(allocator, io, first, "CNBetaWin3.3.3", "CNBetaWin3.3.3.5");
    try testing.writeUpdate(allocator, io, second, "CNBetaWin3.3.3.5", "CNBetaWin3.3.4");
    try testing.writeUpdate(allocator, io, beyond, "CNBetaWin3.3.3.5", "CNBetaWin3.3.5");

    const runs = world.builds.runs;
    var refused: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&refused), .{ .commit = "a334000", .files = &.{ first, beyond } }));
    try std.testing.expect(refused.saw("failure: Those files update CNBetaWin3.3.3 -> CNBetaWin3.3.5, not CNBetaWin3.3.3 -> CNBetaWin3.3.4."));
    try std.testing.expectEqual(runs, world.builds.runs);

    var too_few: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&too_few), .{ .commit = "a334000", .files = &.{first} }));
    try std.testing.expect(too_few.saw("That .ziff updates CNBetaWin3.3.3 -> CNBetaWin3.3.3.5, not CNBetaWin3.3.3 -> CNBetaWin3.3.4."));

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try runWith(world.context(&recorder), .{ .commit = "a334000", .files = &.{ second, first } });
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);
}

const server_335 = "c335000000000000000000000000000000000000";
const patch_335 = "d335000000000000000000000000000000000000";

/// The patch's history (3.3.4, 3.3.5, 3.3.6) and the server's, so steps can be named and a server
/// found for 3.3.5, which the version list doesn't have.
fn addStepHistories(t: TwoSteps) !void {
    const allocator = t.world.allocator;
    const fake = &t.world.fake;
    try testing.addPatchHistory(allocator, fake, "master", &.{
        .{ .id = newer_patch, .version = "CNBetaWin3.3.6" },
        .{ .id = patch_335, .version = "CNBetaWin3.3.5" },
        .{ .id = testing.patch_commit, .version = "CNBetaWin3.3.4" },
    });
    try testing.addPatchHistory(allocator, fake, "prod", &.{.{ .id = testing.patch_prod_commit, .version = "OSPRODWin3.2.0" }});
    try testing.addServerHistory(allocator, fake, hosts.battlestats, "0.1.x", &.{
        .{ .id = newer_server, .version = "CNBetaWin3.3.6" },
        .{ .id = server_335, .version = "CNBetaWin3.3.5" },
        .{ .id = testing.battlestats_commit, .version = "CNBetaWin3.3.4" },
    });
}

test "update names the steps and asks for one file per step" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{
        .{ .choose = 1 }, // Install which? The newest game version
        .{ .text = t.first },
        .{ .choose = 0 }, // What next? I have the next file
        .{ .text = t.second },
    } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update file for CNBetaWin3.3.5 -> CNBetaWin3.3.6 (.ziff) []\n  = file .ziff\n"));
    try std.testing.expect(recorder.saw("info: Likely steps: CNBetaWin3.3.4 -> CNBetaWin3.3.5 -> CNBetaWin3.3.6, with a .ziff file for each."));
    try std.testing.expect(recorder.asked("Install which? [CNBetaWin3.3.6: the newest game version (needs update files from CNBetaWin3.3.4)]"));
    try std.testing.expect(recorder.asked("Update file for CNBetaWin3.3.4 -> CNBetaWin3.3.5 (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.asked("You have files up to CNBetaWin3.3.5. What next? [I have the update file for CNBetaWin3.3.5 -> CNBetaWin3.3.6]"));
    try std.testing.expect(recorder.asked("Update file for CNBetaWin3.3.5 -> CNBetaWin3.3.6 (.ziff)"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
    try std.testing.expect(!(try t.world.state()).active.?.picked);
}

test "one likely step keeps today's wording" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    try testing.addPatchHistory(allocator, &world.fake, "master", &.{
        .{ .id = newer_patch, .version = "CNBetaWin3.3.5" },
        .{ .id = testing.patch_commit, .version = "CNBetaWin3.3.4" },
    });
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = update } } ++ menu_and_yes);
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("Likely steps"));
    try std.testing.expect(recorder.asked("Install which? [CNBetaWin3.3.5: the newest game version (needs an update file from CNBetaWin3.3.4)]"));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "a direct file is one step, whatever the guess" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    const direct = try t.world.at("direct.ziff");
    try testing.writeUpdate(allocator, std.testing.io, direct, "CNBetaWin3.3.4", "CNBetaWin3.3.6");
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = direct } } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("What next?"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "a route the guess doesn't know is accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    const one = try t.world.at("one.ziff");
    const two = try t.world.at("two.ziff");
    try testing.writeUpdate(allocator, io, one, "CNBetaWin3.3.4", "CNBetaWin3.3.4.5");
    try testing.writeUpdate(allocator, io, two, "CNBetaWin3.3.4.5", "CNBetaWin3.3.6");
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = one }, .{ .choose = 0 }, .{ .text = two } } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update file from CNBetaWin3.3.4.5 (.ziff) []\n  = file .ziff\n"));
    try std.testing.expect(recorder.asked("Update file from CNBetaWin3.3.4.5 (.ziff)"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "no guess asks from where the file ended" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = t.first }, .{ .choose = 0 }, .{ .text = t.second } } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("Likely steps"));
    try std.testing.expect(recorder.noted("no likely steps"));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expect(recorder.asked("You have files up to CNBetaWin3.3.5. What next? [I have an update file from CNBetaWin3.3.5]"));
    try std.testing.expect(recorder.asked("Update file from CNBetaWin3.3.5 (.ziff)"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "a wrong later file asks that step again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    const other = try t.world.at("other.ziff");
    const beyond = try t.world.at("beyond.ziff");
    try testing.writeUpdate(allocator, io, other, "CNBetaWin3.3.2", "CNBetaWin3.3.3");
    try testing.writeUpdate(allocator, io, beyond, "CNBetaWin3.3.5", "CNBetaWin3.3.9");
    try t.world.tmp.dir.writeFile(io, .{ .sub_path = "bad.ziff", .data = "ZIFF but not really one" });
    const bad = try t.world.at("bad.ziff");
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{
        .{ .choose = 1 }, // Install which? The newest game version
        .{ .text = t.first },
        .{ .choose = 0 },
        .{ .text = other },
        .{ .choose = 0 },
        .{ .text = beyond },
        .{ .choose = 0 },
        .{ .text = bad },
        .{ .choose = 0 },
        .{ .text = t.first },
        .{ .choose = 0 },
        .{ .text = t.second },
    } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("failure: That .ziff updates CNBetaWin3.3.2 -> CNBetaWin3.3.3, but the next step starts from CNBetaWin3.3.5."));
    try std.testing.expect(recorder.saw("failure: That .ziff updates CNBetaWin3.3.5 -> CNBetaWin3.3.9, which goes past CNBetaWin3.3.6."));
    try std.testing.expect(recorder.saw("as a .ziff update."));
    try std.testing.expect(recorder.saw(" was given twice."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "a package after a .ziff is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    const package = try t.world.at("zzz_3.3.5_3.3.6_hdiff.tar.zst");
    try testing.writePackage(allocator, io, package, "CNBetaWin3.3.5", "CNBetaWin3.3.6");
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .text = t.first }, .{ .choose = 0 }, .{ .text = package } });
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{}));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("A .ziff can't be combined with an hdiff package."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
}

test "Cancel at What next? changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    const runs = t.world.builds.runs;
    // Without a server for 3.3.5 the choices are the next file and Cancel.
    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .text = t.first }, .{ .choose = 1 } });
    try std.testing.expectError(error.Aborted, run(t.world.context(&recorder), &.{}));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("  - Cancel"));
    try std.testing.expect(!recorder.asked("only and install the server"));
    try std.testing.expectEqual(runs, t.world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
}

test "stopping short, asked: the game goes as far as the files, with a server for it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 1 }, .{ .text = t.first }, .{ .choose = 1 } } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("  - Update to CNBetaWin3.3.5 only and install the server for it"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.gameVersion());
    const active = (try t.world.state()).active.?;
    try std.testing.expectEqualStrings(server_335, active.selection.server.commit);
    try std.testing.expectEqualStrings(patch_335, active.selection.patch.commit);
    try std.testing.expect(active.picked);

    // The next update stays on it, or goes on with the newest one choice away.
    var next: Recorder = .init(allocator, &.{.{ .choose = 0 }});
    try run(t.world.context(&next), &.{});
    try std.testing.expect(next.asked("Install which? [Stay on this commit]"));
    try std.testing.expect(next.asked("  - CNBetaWin3.3.6: the newest game version (needs an update file from CNBetaWin3.3.5)"));
}

test "stopping short, typed: names what's missing and offers to stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);

    // No changes nothing.
    var declined: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, run(t.world.context(&declined), &.{t.first}));
    try std.testing.expect(declined.saw("info: There's no file for CNBetaWin3.3.5 -> CNBetaWin3.3.6 yet."));
    try std.testing.expect(declined.asked("Update to CNBetaWin3.3.5 and install the server for it? [yes]"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{t.first});
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.gameVersion());
    const active = (try t.world.state()).active.?;
    try std.testing.expectEqualStrings(server_335, active.selection.server.commit);
    try std.testing.expect(active.picked);
}

test "stopping short, typed: without a server for it nothing changes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{t.first}));
    try std.testing.expect(recorder.saw("failure: That .ziff updates the game to CNBetaWin3.3.5, but Battle-stats (adds combat logs) has no version for it yet."));
    try std.testing.expect(recorder.saw("info: Nothing here goes on from CNBetaWin3.3.5."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
}

test "a typed gap offers the same stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    const later = try t.world.at("later.ziff");
    try testing.writeUpdate(allocator, std.testing.io, later, "CNBetaWin3.3.6", "CNBetaWin3.3.7");
    var recorder: Recorder = .init(allocator, &.{.{ .yes_no = false }});
    try std.testing.expectError(error.Aborted, run(t.world.context(&recorder), &.{ later, t.first }));
    try std.testing.expect(recorder.saw("info: Nothing here goes from CNBetaWin3.3.5: later.ziff starts from CNBetaWin3.3.6."));
    try std.testing.expect(recorder.asked("Update to CNBetaWin3.3.5 and install the server for it? [yes]"));
}

test "--commit offers no stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    try t.world.fake.put(try commits.lookupUrl(allocator, hosts.battlestats, "c336000"), try testing.commitObject(allocator, .{ .id = newer_server, .date = "2026-10-01T12:00:00Z", .message = "Update to CNBetaWin3.3.6" }));
    const runs = t.world.builds.runs;
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(t.world.context(&recorder), .{ .commit = "c336000", .files = &.{t.first} }));
    try std.testing.expect(recorder.saw("That .ziff updates CNBetaWin3.3.4 -> CNBetaWin3.3.5, not CNBetaWin3.3.4 -> CNBetaWin3.3.6."));
    try std.testing.expect(!recorder.asked("install the server"));
    try std.testing.expectEqual(runs, t.world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());

    // Asked through "An older commit...", the choices are the next file and Cancel.
    var asked: Recorder = .init(allocator, &.{
        .{ .choose = 2 }, // Install which? An older commit...
        .{ .choose = 0 }, // Commit: the newest
        .{ .yes_no = true }, // Do you have the update files?
        .{ .text = t.first },
        .{ .choose = 1 }, // What next? Cancel
    });
    try std.testing.expectError(error.Aborted, run(t.world.context(&asked), &.{}));
    try std.testing.expect(asked.asked("Do you have the update files for this? [yes]"));
    try std.testing.expect(!asked.asked("only and install the server"));
}

/// Applies step 1 and stops with Ctrl+C before step 2, as `update first second` would.
fn stopBetweenSteps(t: TwoSteps) !void {
    var recorder: Recorder = .init(t.world.allocator, &menu_and_yes);
    recorder.stop_on_note = "Step 1 of 2 finished";
    defer zift.clearStop();
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{ t.first, t.second }));
    // What happened, then why, then what to do.
    const log = recorder.log.written();
    const done = std.mem.indexOf(u8, log, "info: Step 1 of 2 is done: the game is now CNBetaWin3.3.5.") orelse return error.TestUnexpectedResult;
    const why = std.mem.indexOf(u8, log, "Stopped by Ctrl+C") orelse return error.TestUnexpectedResult;
    const next = std.mem.indexOf(u8, log, "Run `ZZZPSTools update` to carry on. The game can't connect until then.") orelse return error.TestUnexpectedResult;
    try std.testing.expect(done < why and why < next);
}

/// Writes `edit` over state.zon, as an earlier run would have left it.
fn saveState(t: TwoSteps, edit: state_mod.State) !void {
    var root = try std.Io.Dir.cwd().openDir(std.testing.io, t.world.root, .{});
    defer root.close(std.testing.io);
    try state_mod.save(std.testing.io, root, edit);
}

/// Step 1 is done, and step 2 stopped part-way, with its record saved first.
fn stopPartWayThroughStep2(t: TwoSteps) !void {
    try stopBetweenSteps(t);
    var current = try t.world.state();
    current.stepped.?.from = "CNBetaWin3.3.5";
    current.stepped.?.to = "CNBetaWin3.3.6";
    try saveState(t, current);
    try zift.testing.stopUpdatePartWay(t.world.allocator, std.testing.io, t.second, t.game);
}

test "Ctrl+C between steps keeps the record and the old build" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const t = try TwoSteps.init(arena.allocator());
    defer t.world.deinit();
    try stopBetweenSteps(t);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.gameVersion());
    const current = try t.world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", current.active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", current.stepped.?.to);
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", current.stepped.?.selection.client_version);
}

test "update carries on from where it stopped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    try stopBetweenSteps(t);
    const runs = t.world.builds.runs;

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 0 }, .{ .text = t.second } } ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: An update to CNBetaWin3.3.6 stopped at CNBetaWin3.3.5."));
    try std.testing.expect(recorder.asked("The game is at CNBetaWin3.3.5. What next? [I have the update file for CNBetaWin3.3.5 -> CNBetaWin3.3.6]"));
    try std.testing.expect(recorder.asked("  - Stay on CNBetaWin3.3.5 with the server for it"));
    try std.testing.expect(recorder.asked("Update file for CNBetaWin3.3.5 -> CNBetaWin3.3.6 (.ziff)"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.6, with the server and patch for it."));
    // The build was made before the first step.
    try std.testing.expectEqual(runs, t.world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
    const current = try t.world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", current.active.?.selection.client_version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", current.previous.?.selection.client_version);
    try std.testing.expect(current.stepped == null);
}

test "carrying on with a renamed file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    const renamed = try t.world.at("moved elsewhere.ziff");
    try testing.writeUpdate(allocator, io, renamed, "CNBetaWin3.3.5", "CNBetaWin3.3.6");
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(t.world.context(&recorder), &.{renamed});
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
    try std.testing.expect((try t.world.state()).stepped == null);
}

test "re-running the same typed command carries on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(t.world.context(&recorder), &.{ t.first, t.second });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: Not needed: zzz-3.3.4-3.3.5.ziff (the game is already past it)."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "stay on the version it stopped at" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    try stopBetweenSteps(t);
    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.gameVersion());
    const current = try t.world.state();
    try std.testing.expectEqualStrings(server_335, current.active.?.selection.server.commit);
    try std.testing.expect(current.active.?.picked);
    try std.testing.expect(current.stepped == null);
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
}

test "a stop part-way through step 2 is finished, asked" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopPartWayThroughStep2(t);

    // Nothing else touches the game while it's part-way.
    var rolled: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, @import("rollback.zig").run(t.world.context(&rolled)));
    try std.testing.expect(rolled.saw("The game's last update with a .ziff was stopped part-way"));

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .text = t.second }} ++ menu_and_yes);
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("It was step CNBetaWin3.3.5 -> CNBetaWin3.3.6 of an update to CNBetaWin3.3.6."));
    try std.testing.expect(recorder.asked("Update file for CNBetaWin3.3.5 -> CNBetaWin3.3.6 (.ziff)"));
    try std.testing.expect(!try zift.unfinishedUpdate(io, t.game));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
    const current = try t.world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", current.active.?.selection.client_version);
    try std.testing.expect(current.stepped == null);
}

test "a stop part-way through step 2 is finished, typed, and the rest is taken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopPartWayThroughStep2(t);
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(t.world.context(&recorder), &.{ t.first, t.second });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("info: Not needed: zzz-3.3.4-3.3.5.ziff (the game is already past it)."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "a file that isn't the stopped one is refused in plain words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopPartWayThroughStep2(t);
    var recorder: Recorder = .init(allocator, &.{.{ .text = t.first }});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{}));
    try std.testing.expect(recorder.saw("failure: That isn't the .ziff that was stopped."));
    try std.testing.expect(recorder.saw("info: Finishing it needs the same file (CNBetaWin3.3.5 -> CNBetaWin3.3.6)."));
    try std.testing.expect(!recorder.saw("Something unexpected"));

    // The same with one file, and no record.
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    const other = try world.at("other.ziff");
    try testing.writeUpdate(allocator, std.testing.io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try testing.writeUpdate(allocator, std.testing.io, other, "CNBetaWin3.3.4", "CNBetaWin3.3.5.1");
    try zift.testing.stopUpdatePartWay(allocator, std.testing.io, update, game_path);
    var single: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&single), &.{other}));
    try std.testing.expect(single.saw("failure: That isn't the .ziff that was stopped."));
    try std.testing.expect(single.saw("info: Finishing it needs the same file."));
    try std.testing.expect(!single.saw("Something unexpected"));
}

test "the files left so far survive a stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
    const voice = "ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/Cn/SoundBank_Cn_0.pck";
    const long = try testing.repeated(allocator, "voice bank line\n", 700);
    const short_old = try testing.repeated(allocator, "voice bank line\n", 300);
    const voice_now = try testing.repeated(allocator, "voice bank line\n", 400);
    try world.tmp.dir.createDirPath(io, "game/ZenlessZoneZeroBeta_Data/StreamingAssets/Audio/Windows/Full/Cn");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/" ++ voice, .data = voice_now });
    const first = try world.at("zzz-3.3.4-3.3.5.ziff");
    const second = try world.at("zzz-3.3.5-3.3.6.ziff");
    try testing.writeDeltaUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = voice, .old = long, .new = try std.mem.concat(allocator, u8, &.{ long, "3.3.5" }) }});
    // By size alone this one fits what the game has, so only the record says the file is old.
    try testing.writeDeltaUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = voice, .old = short_old, .new = try std.mem.concat(allocator, u8, &.{ short_old, "3.3.6" }) }});

    var stopping: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    stopping.stop_on_note = "Step 1 of 2 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, run(world.context(&stopping), &.{ first, second }));
    }
    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    try run(world.context(&recorder), &.{second});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update everything else and leave these files as they are? [yes]"));
    try std.testing.expectEqualStrings(voice_now, try world.tmp.dir.readFileAlloc(io, "game/" ++ voice, allocator, .unlimited));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", (try zift.detectIdentity(allocator, io, game_path)).?.version);
}

test "the last step done but finish failed goes straight to finish" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    var current = try t.world.state();
    current.stepped.?.from = "CNBetaWin3.3.5";
    current.stepped.?.to = "CNBetaWin3.3.6";
    try saveState(t, current);
    try testing.writeGame(allocator, std.testing.io, t.game, "CNBetaWin3.3.6");

    var recorder: Recorder = .init(allocator, &.{});
    try run(t.world.context(&recorder), &.{});
    try std.testing.expect(recorder.saw("info: The game is already CNBetaWin3.3.6."));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.6, with the server and patch for it."));
    const after = try t.world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", after.active.?.selection.client_version);
    try std.testing.expect(after.stepped == null);
}

test "a declined update drops its record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    var recorder: Recorder = .init(allocator, &.{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = false } });
    try std.testing.expectError(error.Aborted, run(t.world.context(&recorder), &.{ t.first, t.second }));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", try t.gameVersion());
    try std.testing.expect((try t.world.state()).stepped == null);
}

test "a new update replaces an old record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    // A file with the right size and the wrong contents: only found while applying, so this
    // single-file update ends part-way.
    const old = try testing.repeated(allocator, "game data line\n", 700);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/data.bin", .data = try testing.repeated(allocator, "wrong data line\n"[1..], 700) });
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = "data.bin", .old = old, .new = try std.mem.concat(allocator, u8, &.{ old[0 .. old.len / 2], "changed" }) }});
    var current = try world.state();
    current.stepped = .{ .selection = current.active.?.selection, .from = "CNBetaWin3.3.1", .to = "CNBetaWin3.3.2" };
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{update}));
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));
    try std.testing.expect((try world.state()).stepped == null);
}

test "a game the launcher updated doesn't count as this update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    try testing.writeGame(allocator, std.testing.io, t.game, "CNBetaWin3.3.9");
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{}));
    try std.testing.expect(recorder.saw("Run `ZZZPSTools setup` instead"));
}

test "update --commit waits for an update stopped between steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(t.world.context(&recorder), .{ .commit = "abcdef0" }));
    try std.testing.expect(recorder.saw("Finish the update that was stopped first: run `ZZZPSTools update` without --commit."));
}

test "a real failure part-way through step 2 names the step and keeps the record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
    const old = try testing.repeated(allocator, "game data line\n", 700);
    try world.tmp.dir.writeFile(io, .{ .sub_path = "game/data.bin", .data = try testing.repeated(allocator, "wrong data line\n"[1..], 700) });
    const first = try world.at("zzz-3.3.4-3.3.5.ziff");
    const second = try world.at("zzz-3.3.5-3.3.6.ziff");
    try testing.writeDeltaUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{});
    try testing.writeDeltaUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = "data.bin", .old = old, .new = try std.mem.concat(allocator, u8, &.{ old[0 .. old.len / 2], "changed" }) }});

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{ first, second }));
    try std.testing.expect(recorder.saw("failure: Step 2 of 2 stopped part-way."));
    try std.testing.expect(!recorder.saw("Step 1 of 2 is done"));
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));
    const current = try world.state();
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", current.stepped.?.from);
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", current.stepped.?.to);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", current.active.?.selection.client_version);
}

/// A game at 3.3.4 with 80 files an update can patch, and a missing crash handler it would change:
/// enough files for a stop to get well past the one left. Returns what to give `writeDeltaUpdate`.
fn manyFiles(world: *World, version: []const u8) ![]const zift.testing.Changed {
    const allocator = world.allocator;
    const io = std.testing.io;
    var files: std.ArrayList(zift.testing.Changed) = .empty;
    const crash_old = try testing.repeated(allocator, "crash handler line\n", 700);
    try files.append(allocator, .{ .path = "UnityCrashHandler64.exe", .old = crash_old, .new = try std.mem.concat(allocator, u8, &.{ crash_old, version }) });
    try world.tmp.dir.createDirPath(io, "game/ZZdata");
    for (0..80) |number| {
        const name = try std.fmt.allocPrint(allocator, "ZZdata/g{d:0>3}", .{number});
        const old = try testing.repeated(allocator, try std.fmt.allocPrint(allocator, "{s} line\n", .{name}), 700);
        try world.tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(allocator, "game/{s}", .{name}), .data = old });
        try files.append(allocator, .{ .path = name, .old = old, .new = try std.mem.concat(allocator, u8, &.{ old, version }) });
    }
    return files.items;
}

test "a stop past a left file's turn is asked about and finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5", try manyFiles(world, "3.3.5"));
    try zift.testing.stopUpdateLeaving(allocator, io, update, game_path, &.{"UnityCrashHandler64.exe"}, 60);
    try std.testing.expect(try zift.unfinishedUpdate(io, game_path));

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .text = update }, .{ .yes_no = true } } ++ menu_and_yes);
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Update everything else and leave these files as they are? [yes]"));
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

test "a stop in step 2 past a left file's turn is asked about and finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
    const first = try world.at("zzz-3.3.4-3.3.5.ziff");
    const second = try world.at("zzz-3.3.5-3.3.6.ziff");
    try testing.writeDeltaUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{});
    try testing.writeDeltaUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6", try manyFiles(world, "3.3.6"));

    var stopping: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    stopping.stop_on_note = "Step 1 of 2 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, run(world.context(&stopping), &.{ first, second }));
    }
    var current = try world.state();
    current.stepped.?.from = "CNBetaWin3.3.5";
    current.stepped.?.to = "CNBetaWin3.3.6";
    var root = try std.Io.Dir.cwd().openDir(io, world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, current);
    try zift.testing.stopUpdateLeaving(allocator, io, second, game_path, &.{"UnityCrashHandler64.exe"}, 60);

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .text = second }, .{ .yes_no = true } } ++ menu_and_yes);
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!try zift.unfinishedUpdate(io, game_path));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", (try world.state()).active.?.selection.client_version);
}

test "a file a step wrote whole isn't old after a stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.7");
    const helper = "Tools/helper.bin";
    const v0 = try testing.repeated(allocator, "helper version zero\n", 700);
    const v2 = try testing.repeated(allocator, "helper version two!\n", 900);
    const v3 = try std.mem.concat(allocator, u8, &.{ v2, "v3" });
    const s1 = try world.at("s1.ziff");
    const s2 = try world.at("s2.ziff");
    const s3 = try world.at("s3.ziff");
    try testing.writeDeltaUpdate(allocator, io, s1, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = helper, .old = v0, .new = try std.mem.concat(allocator, u8, &.{ v0, "v1" }) }});
    try testing.writeDeltaUpdate(allocator, io, s2, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = helper, .old = null, .new = v2 }});
    try testing.writeDeltaUpdate(allocator, io, s3, "CNBetaWin3.3.6", "CNBetaWin3.3.7", &.{.{ .path = helper, .old = v2, .new = v3 }});

    var stopping: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    stopping.stop_on_note = "Step 2 of 3 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, run(world.context(&stopping), &.{ s1, s2, s3 }));
    }

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(world.context(&recorder), &.{s3});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.saw("can't be applied"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.7", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings(v3, try world.tmp.dir.readFileAlloc(io, "game/" ++ helper, allocator, .unlimited));
}

test "a wrong typed file is told the steps, not one file to the newest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{t.second}));
    try std.testing.expect(recorder.saw("That .ziff updates CNBetaWin3.3.5 -> CNBetaWin3.3.6, but the game is CNBetaWin3.3.4."));
    try std.testing.expect(recorder.saw("The next game version needs the update files CNBetaWin3.3.4 -> CNBetaWin3.3.5 -> CNBetaWin3.3.6 (.ziff files or hdiff packages)."));
}

test "a carry-on stopped before its first file says the game is where it was" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    var recorder: Recorder = .init(allocator, &.{ .{ .toggles = &.{ false, true, false } }, .{ .yes_no = false } });
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{t.second}));
    try std.testing.expect(recorder.saw("info: The game is still CNBetaWin3.3.5. Run `ZZZPSTools update` to carry on. The game can't connect until then."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.gameVersion());
    try std.testing.expect((try t.world.state()).stepped != null);
}

test "the whole update's left files are said after a carry-on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.6");
    const crash_old = try testing.repeated(allocator, "crash handler line\n", 700);
    const first = try world.at("zzz-3.3.4-3.3.5.ziff");
    const second = try world.at("zzz-3.3.5-3.3.6.ziff");
    // Only the first step touches the file it leaves.
    try testing.writeDeltaUpdate(allocator, io, first, "CNBetaWin3.3.4", "CNBetaWin3.3.5", &.{.{ .path = "UnityCrashHandler64.exe", .old = crash_old, .new = try std.mem.concat(allocator, u8, &.{ crash_old, "3.3.5" }) }});
    try testing.writeDeltaUpdate(allocator, io, second, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{});
    var stopping: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{.{ .yes_no = true }} ++ menu_and_yes);
    stopping.stop_on_note = "Step 1 of 2 finished";
    {
        defer zift.clearStop();
        try std.testing.expectError(error.Reported, run(world.context(&stopping), &.{ first, second }));
    }

    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(world.context(&recorder), &.{second});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: Left as they were: 1 file."));
    try std.testing.expect(recorder.saw("info: UnityCrashHandler64.exe\n"));
}

test "a stopped file renamed since still finishes the update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopPartWayThroughStep2(t);
    const renamed = try t.world.at("moved elsewhere.ziff");
    try std.Io.Dir.cwd().rename(t.second, std.Io.Dir.cwd(), renamed, io);
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try run(t.world.context(&recorder), &.{renamed});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!try zift.unfinishedUpdate(io, t.game));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "a refusal while carrying on says the steps done stay done, and how to stay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    const old = try testing.repeated(allocator, "game data line\n", 700);
    try t.world.tmp.dir.writeFile(io, .{ .sub_path = "game/data.bin", .data = old[0 .. old.len / 2] });
    const unfit = try t.world.at("unfit.ziff");
    try testing.writeDeltaUpdate(allocator, io, unfit, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = "data.bin", .old = old, .new = try std.mem.concat(allocator, u8, &.{ old, "v6" }) }});

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(t.world.context(&recorder), &.{unfit}));
    try std.testing.expect(recorder.saw("info: Nothing more was changed in the game, and the steps already done stay done."));
    try std.testing.expect(!recorder.saw("Nothing in the game was changed"));
    try std.testing.expect(recorder.saw("info: To stay on CNBetaWin3.3.5 instead, run `ZZZPSTools update` without files and pick that."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", try t.gameVersion());
}

test "setup starting to apply replaces update's record" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try stopBetweenSteps(t);
    try std.testing.expect((try t.world.state()).stepped != null);
    // Right size, wrong contents: only found while applying, so setup stops part-way.
    const old = try testing.repeated(allocator, "game data line\n", 700);
    try t.world.tmp.dir.writeFile(io, .{ .sub_path = "game/data.bin", .data = try testing.repeated(allocator, "wrong data line\n"[1..], 700) });
    const update = try t.world.at("wrong.ziff");
    try testing.writeDeltaUpdate(allocator, io, update, "CNBetaWin3.3.5", "CNBetaWin3.3.6", &.{.{ .path = "data.bin", .old = old, .new = try std.mem.concat(allocator, u8, &.{ old[0 .. old.len / 2], "changed" }) }});

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{
        .{ .choose = 0 }, // Server
        .{ .choose = 0 }, // Version
        .{ .choose = 0 }, // Game: keep the current folder
        .{ .yes_no = true }, // Do you have an update file?
        .{ .text = update },
        .{ .yes_no = false }, // No live audio
        .{ .yes_no = false }, // No combat logger
    } ++ menu_and_yes);
    try std.testing.expectError(error.Reported, setup.run(t.world.context(&recorder)));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(try zift.unfinishedUpdate(io, t.game));
    // The record was about an update this one replaced, so it can't name the wrong step later.
    try std.testing.expect((try t.world.state()).stepped == null);
}

test "a next step that fails before changing anything says where the game is" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    var ziffs = [_]setup.Ziff{
        .{ .path = t.first, .from = "CNBetaWin3.3.4", .to = "CNBetaWin3.3.5" },
        .{ .path = try t.world.at("gone.ziff"), .from = "CNBetaWin3.3.5", .to = "CNBetaWin3.3.6" },
    };
    var recorder: Recorder = .init(allocator, &menu_and_yes);
    try std.testing.expectError(error.Reported, setup.applyUpdate(t.world.context(&recorder), t.game, (try t.world.state()).active.?.selection, .{ .ziffs = &ziffs }, null));
    try std.testing.expect(recorder.saw("info: Step 1 of 2 is done: the game is now CNBetaWin3.3.5."));
    try std.testing.expect(recorder.saw("Run `ZZZPSTools setup` again to carry on. The game can't connect until then."));
}

/// An installed world whose source holds the sample tables, UID 666's save as `save`, and a new
/// patch on the same server commit: the update makes a new build folder with the same source.
fn withNewPatch(allocator: std.mem.Allocator, save: []const u8) !*World {
    const io = std.testing.io;
    const world = try World.init(allocator);
    _ = try world.installed();
    const selection = (try world.state()).active.?.selection;
    try items_mod.writeSampleSource(io, std.Io.Dir.cwd(), try (layout_mod.Layout{ .root = world.root }).serverSource(allocator, io, selection));
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/data");
    var data = try world.tmp.dir.openDir(io, "ZZZPSTools/data", .{});
    defer data.close(io);
    try players.writeSample(io, data, &.{1}, &.{"tester"});
    try data.writeFile(io, .{ .sub_path = "Persistent/LocalStorage/USD_666.bin", .data = save });
    try world.tmp.dir.createDirPath(io, "newer");
    try testing.addNewerBattlestats(allocator, &world.fake, testing.battlestats_commit, newer_patch, "CNBetaWin3.3.4");
    return world;
}

fn saveOn(world: *World) ![]const u8 {
    return world.tmp.dir.readFileAlloc(std.testing.io, "ZZZPSTools/data/Persistent/LocalStorage/USD_666.bin", world.allocator, .limited(1024 * 1024));
}

test "a new build offers to add new characters, before the summary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withNewPatch(allocator, try savefile.sample(allocator, .{ .characters = &.{1011} }));
    defer world.deinit();

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .yes_no = true } });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.asked("Add the new character to UID 666's save? (Character 1991) [yes]"));
    const said = recorder.log.written();
    try std.testing.expect(std.mem.indexOf(u8, said, "Added Character 1991").? < std.mem.indexOf(u8, said, "Update complete.").?);
    try std.testing.expect((try savefile.parse(allocator, try saveOn(world))).character(1991) != null);
    try std.testing.expect(!world.exists("ZZZPSTools/run.lock"));
}

test "an update reads only the names, before the new-characters question, and never the rotations or pictures (the window as the command line)" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withNewPatch(allocator, try savefile.sample(allocator, .{ .characters = &.{1011} }));
    defer world.deinit();
    try testing.addNanoka(&world.fake);
    try testing.addGachabase(&world.fake);

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .yes_no = true } });
    var progress: setup.Progress = .{ .recorder = &recorder };
    var ctx = world.context(&recorder);
    ctx.events = progress.events();
    try run(ctx, &.{});
    try std.testing.expect(recorder.finished());
    // No rotation or picture asked for, and no progress for them: the window gets them in the background.
    try std.testing.expect(!world.exists("ZZZPSTools/images"));
    try std.testing.expect(!recorder.noted("zzz.gachabase.net"));
    try std.testing.expect(!recorder.noted("/en/boss/"));
    try std.testing.expect(!progress.pictures_shown);
    // The fresher names are in the question; the summary ends it.
    try std.testing.expect(recorder.asked("Add the new character to UID 666's save? (Zed Made) [yes]"));
    const said = recorder.log.written();
    const names = try setup.whereSaid(said, "info: Names and game details updated from zzz.nanoka.cc.");
    const added = try setup.whereSaid(said, "Added Zed Made");
    const summary = try setup.whereSaid(said, "success: Updated the server");
    try std.testing.expect(names < added and added < summary);
    try std.testing.expect(std.mem.endsWith(u8, said, "success: Update complete. Run `ZZZPSTools run`.\n"));
}

test "a no leaves the save as it was, and the update still finishes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const before = try savefile.sample(allocator, .{ .characters = &.{1011} });
    const world = try withNewPatch(allocator, before);
    defer world.deinit();

    var recorder: Recorder = .init(allocator, &.{ .{ .choose = 1 }, .{ .yes_no = false } });
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expectEqualSlices(u8, before, try saveOn(world));
    try std.testing.expect(recorder.saw("success: Update complete."));
    try std.testing.expect(recorder.saw("success: Updated the server"));
}

test "a save that can't be read doesn't stop an update" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try withNewPatch(allocator, "not a save");
    defer world.deinit();

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: Can't read UID 666's save"));
    try std.testing.expect(recorder.saw("success: Update complete."));
    try std.testing.expect(recorder.saw("success: Updated the server"));
    try std.testing.expect((try world.state()).active.?.selection.patch.commit[0] == '9');
}

test "a window's pick installs the newest server and patch without asking which" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{});
    try runWith(world.context(&recorder), .{ .pick = .newest_build });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Install which?"));
    try std.testing.expectEqualStrings(newer_server, (try world.state()).active.?.selection.server.commit);
    try std.testing.expect(recorder.saw("Updated the server (commit 111111111111 -> 888888888888)"));
}

test "a window's pick for the newest game version asks only for its update file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{
        .{ .text = update },
        .{ .toggles = &.{ false, true, false } }, // Zift's menu: Verify only
        .{ .yes_no = true }, // Zift: Continue?
    });
    try runWith(world.context(&recorder), .{ .pick = .newest_game });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Install which?"));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try zift.detectIdentity(allocator, io, game_path)).?.version);
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

test "the newest game version's update-file question is hinted with which files it needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    try testing.addPatchHistory(allocator, &world.fake, "master", &.{
        .{ .id = newer_patch, .version = "CNBetaWin3.3.5" },
        .{ .id = testing.patch_commit, .version = "CNBetaWin3.3.4" },
    });
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");

    var recorder: Recorder = .init(allocator, &.{
        .{ .text = update },
        .{ .toggles = &.{ false, true, false } },
        .{ .yes_no = true },
    });
    try runWith(world.context(&recorder), .{ .pick = .newest_game });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.hinted("notes Needs an update file from CNBetaWin3.3.4 to CNBetaWin3.3.5."));
    try std.testing.expect(recorder.asked("Update file (.ziff, .zip or .tar.zst)"));
}

test "the likely note says which update files the newest game version probably needs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings(
        "Needs an update file from CNBetaWin3.4.2 to CNBetaWin3.4.3.",
        try likelyNote(a, "CNBetaWin3.4.2", "CNBetaWin3.4.3", &.{ "CNBetaWin3.4.2", "CNBetaWin3.4.3" }),
    );
    try std.testing.expectEqualStrings(
        "Needs update files from CNBetaWin3.4.2, probably two: CNBetaWin3.4.2 \u{2192} CNBetaWin3.4.3, then CNBetaWin3.4.3 \u{2192} CNBetaWin3.4.4.",
        try likelyNote(a, "CNBetaWin3.4.2", "CNBetaWin3.4.4", &.{ "CNBetaWin3.4.2", "CNBetaWin3.4.3", "CNBetaWin3.4.4" }),
    );
    try std.testing.expectEqualStrings(
        "Needs update files from CNBetaWin3.4.2, one step at a time.",
        try likelyNote(a, "CNBetaWin3.4.2", "CNBetaWin3.4.9", &.{}),
    );
    // Past nine steps, the number is in digits.
    const long = [_][]const u8{ "v1", "v2", "v3", "v4", "v5", "v6", "v7", "v8", "v9", "v10", "v11", "v12" };
    const many = try likelyNote(a, "v1", "v12", &long);
    try std.testing.expect(std.mem.startsWith(u8, many, "Needs update files from v1, probably 11: v1 \u{2192} v2, then v2 \u{2192} v3, then"));
}

test "a window's pick of a commit installs it without the list" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();
    try world.fake.failWith(try commits.lookupUrl(allocator, hosts.battlestats, "0000000"), .{ .status = 404 }, 1);

    var typed: Recorder = .init(allocator, &.{});
    try runWith(world.context(&typed), .{ .pick = .{ .commit = "a334000" } });
    try std.testing.expect(typed.finished());
    try std.testing.expect(!typed.asked("Install which?"));
    try std.testing.expect(!typed.asked("Commit"));
    try std.testing.expect(typed.saw("success: Update complete. Run `ZZZPSTools run`."));
    const active = (try world.state()).active.?;
    try std.testing.expectEqualStrings(testing.history.v334, active.selection.server.commit);
    try std.testing.expect(active.picked);
}

test "a window's pick of the commit installed now ends with nothing updated; the command line's doesn't" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();
    var first: Recorder = .init(allocator, &.{});
    try runWith(world.context(&first), .{ .pick = .{ .commit = "a334000" } });
    const runs = world.builds.runs;

    // The same commit again, typed in the window.
    var again: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Aborted, runWith(world.context(&again), .{ .pick = .{ .commit = "a334000" } }));
    try std.testing.expect(again.saw("info: That's the commit installed now, so nothing changes.\n"));
    try std.testing.expect(!again.saw("success:"));
    // The command line's `--commit` ends as it always has.
    var typed: Recorder = .init(allocator, &.{});
    try runWith(world.context(&typed), .{ .commit = "a334000" });
    try std.testing.expect(typed.saw("info: That's the commit installed now, so nothing changes.\n"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings(testing.history.v334, (try world.state()).active.?.selection.server.commit);
}

test "a pick that isn't on offer any more says so and changes nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    const runs = world.builds.runs;
    const before = (try world.state()).active.?;

    var build: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Aborted, runWith(world.context(&build), .{ .pick = .newest_build }));
    try std.testing.expect(build.saw("info: The server and patch for CNBetaWin3.3.4 are up to date now, so nothing was changed."));
    var newest: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Aborted, runWith(world.context(&newest), .{ .pick = .newest_game }));
    try std.testing.expect(newest.saw("info: There's no newer game version on the list now, so nothing was changed."));
    try std.testing.expectEqual(runs, world.builds.runs);
    const after = (try world.state()).active.?;
    try std.testing.expectEqualStrings(before.selection.server.commit, after.selection.server.commit);
    try std.testing.expectEqualStrings(before.selection.patch.commit, after.selection.patch.commit);
}

test "a window's pick waits until a stopped update is finished" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    const game_path = try world.installed();
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);
    const runs = world.builds.runs;

    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, runWith(world.context(&recorder), .{ .pick = .newest_build }));
    try std.testing.expect(recorder.saw("Finish the update that was stopped first"));
    try std.testing.expectEqual(runs, world.builds.runs);
}

test "the window's Finish it finishes a stopped update, or says there's none, never asking which" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const world = try World.init(allocator);
    defer world.deinit();
    const game_path = try world.installed();
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.5");
    const runs = world.builds.runs;

    // Finished elsewhere meanwhile: nothing is asked, and nothing changes.
    var none: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Aborted, runWith(world.context(&none), .{ .pick = .finish }));
    try std.testing.expect(none.saw("info: There's no stopped update to finish now, so nothing was changed.\n"));
    try std.testing.expect(!none.asked("Install which?"));
    try std.testing.expectEqual(runs, world.builds.runs);
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try world.state()).active.?.selection.client_version);

    // Stopped part-way: finished as `update` alone finishes it.
    const update = try world.at("zzz-3.3.4-3.3.5.ziff");
    try testing.writeUpdate(allocator, io, update, "CNBetaWin3.3.4", "CNBetaWin3.3.5");
    try zift.testing.stopUpdatePartWay(allocator, io, update, game_path);
    var recorder: Recorder = .init(allocator, &.{ .{ .text = update }, .{ .toggles = &.{ false, true, false } }, .{ .yes_no = true } });
    try runWith(world.context(&recorder), .{ .pick = .finish });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Install which?"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.5, with the server and patch for it."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.5", (try world.state()).active.?.selection.client_version);
}

test "the window's Finish it carries on an update stopped between steps" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const t = try TwoSteps.init(allocator);
    defer t.world.deinit();
    try addStepHistories(t);
    try stopBetweenSteps(t);

    var recorder: Recorder = .init(allocator, &[_]zift.ScriptedPrompter.Answer{ .{ .choose = 0 }, .{ .text = t.second } } ++ menu_and_yes);
    try runWith(t.world.context(&recorder), .{ .pick = .finish });
    try std.testing.expect(recorder.finished());
    try std.testing.expect(!recorder.asked("Install which?"));
    try std.testing.expect(recorder.saw("success: Updated the game from CNBetaWin3.3.4 to CNBetaWin3.3.6, with the server and patch for it."));
    try std.testing.expectEqualStrings("CNBetaWin3.3.6", try t.gameVersion());
}

test "Pick another commit ends a window's pick with nothing changed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    try testing.addHistory(allocator, &world.fake);
    _ = try world.installed();
    const runs = world.builds.runs;

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 0 }}); // What now? Pick another commit
    try std.testing.expectError(error.Aborted, runWith(world.context(&recorder), .{ .pick = .{ .commit = "a333000" } }));
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("Nothing was changed. Pick another commit from the list."));
    try std.testing.expect(!recorder.asked("Commit ["));
    try std.testing.expectEqual(runs, world.builds.runs);
}

test "an update gets the newest names after the patch, and a site out of reach changes nothing else" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try testing.addNanoka(&world.fake);
    try world.fake.failWith("https://static.nanoka.cc/", .{ .err = error.ConnectionResetByPeer }, 100);
    try testing.addNewerBattlestats(allocator, &world.fake, newer_server, newer_patch, "CNBetaWin3.3.4");

    var recorder: Recorder = .init(allocator, &.{.{ .choose = 1 }});
    try run(world.context(&recorder), &.{});
    try std.testing.expect(recorder.finished());
    const said = recorder.log.written();
    const unreachable_line = std.mem.indexOf(u8, said, "info: Couldn't reach zzz.nanoka.cc for the newest names, so the ones ZZZPSTools already has are used.").?;
    try std.testing.expect(unreachable_line < std.mem.indexOf(u8, said, "Updated the server").?);
    try std.testing.expectEqualStrings(newer_server, (try world.state()).active.?.selection.server.commit);
}

test "update refuses a folder a full client is only partly unpacked into" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const world = try setup.World.init(allocator);
    defer world.deinit();
    _ = try world.installed();
    try world.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/.zift-unpacking", .data = "{\"format\":1,\"archive\":\"D:\\\\client.zip\",\"size\":9,\"list_sha256\":\"00\",\"files\":3,\"done\":2}" });
    var recorder: Recorder = .init(allocator, &.{});
    try std.testing.expectError(error.Reported, run(world.context(&recorder), &.{}));
    try std.testing.expect(recorder.saw("holds only part of a game: unpacking stopped after 2 of 3 files.\n"));
}
