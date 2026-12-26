//! The combat logger's questions and swaps (complete-logger spec 3.4, 3.6, 3.7): what `run`,
//! `setup`, `update` and `rollback` share, and what the GUI's Settings will call. Everything it
//! says or asks goes through `Events`. Callers hold `run.lock`.

const std = @import("std");
const catalog = @import("catalog.zig");
const game_mod = @import("game.zig");
const layout_mod = @import("layout.zig");
const logger = @import("logger.zig");
const net = @import("net.zig");
const node = @import("node.zig");
const sourcetable = @import("sourcetable.zig");
const state_mod = @import("state.zig");
const words = @import("words.zig");
const testing = @import("testing.zig");
const Events = @import("events.zig").Events;
const Recorder = @import("events.zig").Recorder;
const System = @import("system.zig").System;

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    net: net.Net,
    events: Events,
    system: System,
};

/// The game the logger is for.
pub const Where = struct {
    game: state_mod.Game,
    /// What Zift detects in the game folder.
    game_version: []const u8,
    /// The active build's `patch` folder, for the normal `thaumiel.dll`.
    patch_dir: []const u8,
};

fn dllPath(ctx: Context, where: Where) ![]const u8 {
    return std.fs.path.join(ctx.allocator, &.{ where.game.folder, "thaumiel.dll" });
}

fn read(ctx: Context, path: []const u8) ![]const u8 {
    return std.Io.Dir.cwd().readFileAlloc(ctx.io, path, ctx.allocator, .limited(64 * 1024 * 1024));
}

/// Says that the logger `named` won't work with the game `game_version`.
fn sayMisfit(ctx: Context, named: ?[]const u8, game_version: []const u8) void {
    if (named) |version| if (!std.mem.eql(u8, version, game_version)) {
        ctx.events.say(.warning, "It was made for {s}, but the game is {s}, so it will switch itself off.", .{ version, game_version });
        return;
    };
    ctx.events.say(.warning, "It said it wasn't made for {s}, so it will switch itself off.", .{game_version});
}

/// Asks for a logger file until it gets one. Its bytes, or null for Enter.
pub fn askFile(ctx: Context) !?[]const u8 {
    while (true) {
        // The default is what makes Enter work: without one, the question is asked again.
        const typed = std.mem.trim(u8, try ctx.events.prompter.path("Combat logger file (its thaumiel.dll), or Enter to skip", "skip", .{ .kind = .file, .types = &.{".dll"} }), " \t\"");
        if (typed.len == 0 or std.ascii.eqlIgnoreCase(typed, "skip")) return null;
        const path = try layout_mod.cleanPath(ctx.allocator, ctx.io, typed);
        const bytes = read(ctx, path) catch |err| {
            if (err == error.OutOfMemory) return err;
            ctx.events.note("reading the logger file: {s}", .{@errorName(err)});
            ctx.events.say(.warning, "{s} can't be opened. Check the path and try again, or press Enter to skip.", .{path});
            continue;
        };
        if (logger.exportsLogger(bytes)) return bytes;
        ctx.events.say(.warning, "{s} isn't a combat logger.", .{path});
    }
}

/// The server that keeps a player's logger, for words that name it.
fn keepsLogger() catalog.Source {
    for (sourcetable.all) |source| if (sourcetable.of(source).logger.keepsPlayerDll()) return source;
    unreachable;
}

/// Whether the active server may use the logger: Battle-stats only, since Upstream remielle writes
/// no battle logs for it (the owner, 2026-11-11; gui-design spec 10).
pub fn allowed(current: state_mod.State) bool {
    const active = current.active orelse return true;
    return sourcetable.of(active.selection.source).logger.keepsPlayerDll();
}

/// Before the normal `thaumiel.dll` replaces a logger in the game `folder` for Upstream remielle:
/// makes sure ZZZPSTools' copy holds it, as `turnOff` does (a kept logger becomes the copy; one
/// dropped in only when there's none). Whether a logger is there. A copy that can't be made is
/// explained and refused, so the caller stops before anything changes.
pub fn keepForUpstream(ctx: Context, current: state_mod.State, folder: []const u8) !bool {
    const a = ctx.allocator;
    const there = read(ctx, try std.fs.path.join(a, &.{ folder, "thaumiel.dll" })) catch |err| {
        if (err == error.OutOfMemory) return err;
        return false;
    };
    if (!logger.exportsLogger(there)) return false;
    const same_folder = if (current.game) |game| std.ascii.eqlIgnoreCase(game.folder, folder) else false;
    const kept = same_folder and current.combat_logger and try game_mod.checkFile(a, ctx.io, folder, current.patch_files, "thaumiel.dll") == null;
    if (logger.readCopy(a, ctx.io, ctx.layout)) |copy| if (!kept or std.mem.eql(u8, copy, there)) return true;
    logger.writeCopy(a, ctx.io, ctx.layout, there) catch |err| {
        if (err == error.OutOfMemory) return err;
        ctx.events.say(.failure, "thaumiel.dll in the game folder is a combat logger, and ZZZPSTools couldn't keep its own copy of it, so nothing was changed.", .{});
        words.report(ctx.events, err);
        ctx.events.say(.info, "To keep the logger, move thaumiel.dll out of the game folder yourself, then try again.", .{});
        return error.Reported;
    };
    return true;
}

/// The logger question's other half, for `source` (its logger rule decides): whether a logger in `folder`
/// must make way for the build's own `thaumiel.dll` (the caller then says so with `sayUpstream`).
/// `.player_dll` keeps it (nothing is read). `.none` makes sure ZZZPSTools' copy holds it first.
/// `.bundled` does the same for the copy, but leaves the file in place, as the build has no
/// `thaumiel.dll` of its own.
pub fn makeWay(ctx: Context, current: state_mod.State, folder: []const u8, source: sourcetable.Source) !bool {
    const rule = sourcetable.of(source).logger;
    if (rule == .player_dll) return false;
    const there = try keepForUpstream(ctx, current, folder);
    if (rule == .none) return there;
    if (there) ctx.events.note("thaumiel.dll is a combat logger; {s} brings its own, so it's left in place and ZZZPSTools keeps a copy", .{source.name()});
    return false;
}

/// Says a logger made way for the normal `thaumiel.dll` on Upstream remielle.
pub fn sayUpstream(ctx: Context) void {
    ctx.events.say(.info, "thaumiel.dll in the game folder is a combat logger, and Upstream remielle doesn't use one, so the normal thaumiel.dll went back in.", .{});
    ctx.events.say(.info, "ZZZPSTools keeps its copy of the logger. After switching back to Battle-stats, `ZZZPSTools run --logger` turns it on.", .{});
}

/// `run` on Upstream remielle: a logger in the game folder makes way for the build's normal
/// `thaumiel.dll`, with its copy kept, and none is kept afterwards. Nothing is asked. The caller
/// holds `run.lock` and reinstalls whatever else is wrong.
pub fn leaveUpstream(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    if (try keepForUpstream(ctx, current.*, where.game.folder)) {
        try switchToNormal(ctx, root, current, where);
        sayUpstream(ctx);
    } else current.combat_logger = false;
}

/// `run --logger`, and later the GUI's Settings (complete-logger spec 3.6): turns the logger on,
/// from the game folder, ZZZPSTools' copy or an asked file. Refused on Upstream remielle. The
/// caller holds `run.lock`.
pub fn turnOn(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    const a = ctx.allocator;
    if (!allowed(current.*)) {
        ctx.events.say(.failure, "The combat logger works only with {s}, and the installed server is {s}, so `--logger` can't turn it on.", .{ keepsLogger().title(), current.active.?.selection.source.title() });
        ctx.events.say(.info, "To use it, run `ZZZPSTools setup` and pick {s}.", .{keepsLogger().title()});
        return error.Reported;
    }
    if (current.combat_logger and try game_mod.checkFile(a, ctx.io, where.game.folder, current.patch_files, "thaumiel.dll") == null) return;
    const there = read(ctx, try dllPath(ctx, where)) catch null;
    const dropped = if (there) |bytes| logger.exportsLogger(bytes) else false;
    const copy = logger.readCopy(a, ctx.io, ctx.layout);
    const bytes = (if (dropped) there else copy) orelse try askFile(ctx) orelse {
        ctx.events.say(.info, "The combat logger stays off.", .{});
        return;
    };
    // What the status file said was about the logger it was said about: the copy.
    const is_copy = if (copy) |known| std.mem.eql(u8, known, bytes) else false;
    try putIn(ctx, root, current, where, bytes, .{
        .refused = if (is_copy) current.logger_refused else "",
        .answered = current.logger_answered,
        .dropped = dropped,
    });
}

/// The GUI's Use a newer file (gui-design spec 10): asks for a logger file and puts it in as
/// `turnOn` does, asking first when it doesn't fit the game. An empty answer changes nothing.
/// Battle-stats only, which the caller checks. The caller holds `run.lock`.
pub fn useFile(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    const bytes = try askFile(ctx) orelse {
        ctx.events.say(.info, "The combat logger stays as it was.", .{});
        return;
    };
    // The remembered answers are about the copy, so they count only when this file is the copy.
    const is_copy = if (logger.readCopy(ctx.allocator, ctx.io, ctx.layout)) |known| std.mem.eql(u8, known, bytes) else false;
    try putIn(ctx, root, current, where, bytes, .{
        .refused = if (is_copy) current.logger_refused else "",
        .answered = if (is_copy) current.logger_answered else "",
        .dropped = false,
    });
}

/// What's known about a logger's bytes before `putIn` checks them.
const Known = struct {
    /// The game version its status file said it wasn't made for.
    refused: []const u8,
    /// The game version "Turn it on anyway?" was last answered for.
    answered: []const u8,
    /// They're in the game folder now, so a no puts the normal thaumiel.dll back.
    dropped: bool,
};

/// The end of `turnOn` and `useFile`: a logger that doesn't fit the game is said and asked about
/// (unless that was answered for this game version), then it's installed, and a yes is remembered.
fn putIn(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where, bytes: []const u8, known: Known) !void {
    const named = logger.namedVersion(bytes);
    const fits = logger.fits(named, where.game_version, known.refused);
    if (!fits and !std.mem.eql(u8, known.answered, where.game_version)) {
        sayMisfit(ctx, named, where.game_version);
        if (!try ctx.events.prompter.yesNo("Turn it on anyway?", false)) {
            ctx.events.say(.info, "A logger made for {s} can be dropped into the game folder, or given to `ZZZPSTools setup`.", .{where.game_version});
            if (known.dropped) try switchToNormal(ctx, root, current, where);
            return;
        }
    }
    try install(ctx, root, current, where, bytes);
    if (!fits) {
        current.logger_answered = where.game_version;
        try state_mod.save(ctx.io, root, current.*);
    }
}

/// `run --no-logger`, and later the GUI's Settings (complete-logger spec 3.6): the build's patch
/// goes in, and the copy stays so `turnOn` can bring the logger back. With no logger kept and
/// none in the game folder, nothing happens. The caller holds `run.lock`.
pub fn turnOff(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    const a = ctx.allocator;
    const there = read(ctx, try dllPath(ctx, where)) catch null;
    const dropped = if (there) |bytes| logger.exportsLogger(bytes) else false;
    if (!current.combat_logger and !dropped) return;
    const in_place = current.combat_logger and try game_mod.checkFile(a, ctx.io, where.game.folder, current.patch_files, "thaumiel.dll") == null;
    if (in_place) {
        try keepCopy(ctx, current.*, where);
        if (!isSafe(ctx, there)) return sayStays(ctx);
    } else if (dropped and logger.readCopy(a, ctx.io, ctx.layout) == null) {
        // Not lost. An existing copy stays: there's only one, and this one may not fit.
        logger.writeCopy(a, ctx.io, ctx.layout, there.?) catch |err| {
            if (err == error.OutOfMemory) return err;
            warnNoCopy(ctx, err);
            return sayStays(ctx);
        };
    }
    try switchToNormal(ctx, root, current, where);
    ctx.events.say(.info, "The combat logger is off. `ZZZPSTools run --logger` turns it back on.", .{});
}

/// Whether the logger bytes `there`, about to be replaced in the game folder, are also in
/// ZZZPSTools' copy, so they can come back.
fn isSafe(ctx: Context, there: ?[]const u8) bool {
    const bytes = there orelse return true;
    const copy = logger.readCopy(ctx.allocator, ctx.io, ctx.layout) orelse return false;
    return std.mem.eql(u8, copy, bytes);
}

/// Says the logger wasn't replaced: it's the player's own file, and there's no copy of it.
fn sayStays(ctx: Context) void {
    ctx.events.say(.warning, "The combat logger stays in the game folder for now, so it isn't lost.", .{});
}

/// Says the copy can't be made. The logger still works; only swapping back won't.
fn warnNoCopy(ctx: Context, err: anyerror) void {
    ctx.events.say(.warning, "ZZZPSTools couldn't keep its own copy of the combat logger, so `ZZZPSTools run --logger` can't bring it back until it can.", .{});
    words.report(ctx.events, err);
}

/// Puts the logger `bytes` in the game folder, makes the copy (one warning if it can't) and
/// records it as kept. Files first, then `state.zon`. A logger that vanishes straight after
/// it's copied is explained, and isn't kept.
pub fn install(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where, bytes: []const u8) !void {
    const a = ctx.allocator;
    const copy = logger.readCopy(a, ctx.io, ctx.layout);
    if (copy == null or !std.mem.eql(u8, copy.?, bytes)) {
        current.logger_answered = "";
        current.logger_refused = "";
        logger.writeCopy(a, ctx.io, ctx.layout, bytes) catch |err| {
            if (err == error.OutOfMemory) return err;
            warnNoCopy(ctx, err);
        };
    }
    const path = try dllPath(ctx, where);
    const there = read(ctx, path) catch "";
    if (!std.mem.eql(u8, there, bytes)) try std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = path, .data = bytes });
    const sha = net.sha256File(ctx.io, path) catch |err| {
        if (err != error.FileNotFound) return err;
        ctx.events.say(.warning, "The combat logger disappeared from {s} straight after it was copied there. Antivirus software, such as Windows Security, usually does this.", .{where.game.folder});
        game_mod.antivirusAdvice(ctx.events, ctx.layout.root);
        current.combat_logger = false;
        return;
    };
    current.patch_files = try logger.recorded(a, current.patch_files, &sha);
    current.combat_logger = true;
    try state_mod.save(ctx.io, root, current.*);
}

/// A different logger than the recorded one is in the game folder: asks whether to keep it. On
/// no, it's still there and isn't kept; the caller reinstalls the patch.
pub fn askKeep(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    const bytes = try read(ctx, try dllPath(ctx, where));
    const named = logger.namedVersion(bytes);
    const fits = logger.fits(named, where.game_version, "");
    ctx.events.say(.info, "thaumiel.dll in the game folder is a combat logger.", .{});
    if (!fits) sayMisfit(ctx, named, where.game_version);
    if (!try ctx.events.prompter.yesNo("Keep the combat logger?", fits)) return;
    try install(ctx, root, current, where, bytes);
    if (!fits) {
        current.logger_answered = where.game_version;
        try state_mod.save(ctx.io, root, current.*);
    }
}

/// The kept logger is missing from the game folder (complete-logger spec 3.4). Says so, and offers
/// to put the copy back. Whether it's kept afterwards. On false, `current` says so, and the caller
/// has the build's patch in place, or still has to install it.
pub fn offerBack(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !bool {
    ctx.events.say(.warning, "The combat logger is missing from the game folder.", .{});
    const bytes = logger.readCopy(ctx.allocator, ctx.io, ctx.layout) orelse {
        ctx.events.say(.info, "The normal thaumiel.dll goes in for now.", .{});
        current.combat_logger = false;
        return false;
    };
    if (!try ctx.events.prompter.yesNo("Put the combat logger back?", true)) {
        current.combat_logger = false;
        return false;
    }
    try install(ctx, root, current, where, bytes);
    return current.combat_logger;
}

/// With a logger kept and in place: makes the copy when it's missing or differs, without a word
/// (complete-logger spec 3.1). A logger kept before there were copies gets one this way.
pub fn keepCopy(ctx: Context, current: state_mod.State, where: Where) !void {
    if (!current.combat_logger) return;
    const bytes = read(ctx, try dllPath(ctx, where)) catch return;
    if (logger.readCopy(ctx.allocator, ctx.io, ctx.layout)) |copy| if (std.mem.eql(u8, copy, bytes)) return;
    logger.writeCopy(ctx.allocator, ctx.io, ctx.layout, bytes) catch |err| {
        if (err == error.OutOfMemory) return err;
        warnNoCopy(ctx, err);
    };
}

/// With a logger kept: if it doesn't fit the game and this version hasn't been answered for,
/// asks whether to switch to the normal `thaumiel.dll` (complete-logger spec 3.4). Either answer
/// is remembered for this game version.
pub fn checkVersion(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    if (!current.combat_logger) return;
    const named = logger.versionOf(ctx.allocator, ctx.io, try dllPath(ctx, where));
    if (logger.fits(named, where.game_version, current.logger_refused)) return;
    if (std.mem.eql(u8, current.logger_answered, where.game_version)) return;
    const label = try std.fmt.allocPrint(ctx.allocator, "The combat logger doesn't support {s} yet. Switch to the normal thaumiel.dll for now?", .{where.game_version});
    const to_normal = try ctx.events.prompter.yesNo(label, true);
    current.logger_answered = where.game_version;
    if (!to_normal) return state_mod.save(ctx.io, root, current.*);
    if (!isSafe(ctx, read(ctx, try dllPath(ctx, where)) catch null)) {
        sayStays(ctx);
        return state_mod.save(ctx.io, root, current.*);
    }
    try switchToNormal(ctx, root, current, where);
    ctx.events.say(.info, "The combat logger is off. A logger made for {s} turns it back on: drop it into the game folder, or use `ZZZPSTools setup`.", .{where.game_version});
}

/// What `setup` will do about the logger once the game is ready (complete-logger spec 3.7).
pub const Wanted = union(enum) {
    /// Nothing changes.
    nothing,
    /// The build's patch goes in, and the logger is no longer kept.
    off,
    /// The logger that's there stays (the player's kept one, or the patch's own), and gets Node.js.
    keep: Node,
    /// This logger goes in, whether from ZZZPSTools' copy or a file.
    logger: Chosen,

    pub const Chosen = struct {
        bytes: []const u8,
        /// It doesn't fit, and the player said to use it anyway.
        answered: bool = false,
        node: Node = .found,
    };
};

/// `setup`'s question (complete-logger spec 3.7), asked for the game `game_version` in `folder`
/// on `source`. Nothing is written: `apply` does that after `setup.finish`.
pub fn ask(ctx: Context, current: state_mod.State, folder: []const u8, game_version: []const u8, source: sourcetable.Source) !Wanted {
    const a = ctx.allocator;
    const prompter = ctx.events.prompter;
    const copy = logger.readCopy(a, ctx.io, ctx.layout);
    // A logger kept in another game folder stays behind there.
    const same_folder = if (current.game) |game| std.ascii.eqlIgnoreCase(game.folder, folder) else false;
    if (same_folder and current.combat_logger) {
        const in_place = try game_mod.checkFile(a, ctx.io, folder, current.patch_files, "thaumiel.dll");
        if (in_place == null or copy != null) {
            const path = try std.fs.path.join(a, &.{ folder, "thaumiel.dll" });
            const named = if (in_place == null) logger.versionOf(a, ctx.io, path) else logger.namedVersion(copy.?);
            const keep = if (named) |version| try std.fmt.allocPrint(a, "Keep it (made for {s})", .{version}) else "Keep it";
            return switch (try prompter.choose("Combat logger", &.{ keep, "Use a newer file...", "Turn it off" }, 0)) {
                0 => if (in_place == null)
                    .{ .keep = try askNode(ctx, folder, source) }
                else
                    .{ .logger = .{ .bytes = copy.?, .node = try askNode(ctx, folder, source) } },
                1 => newer: {
                    const picked = try askNewer(ctx, folder, game_version, source);
                    // Enter there leaves a logger that's in place as it is, as Keep it does.
                    if (picked != .nothing or in_place != null) break :newer picked;
                    break :newer .{ .keep = try askNode(ctx, folder, source) };
                },
                else => .off,
            };
        }
        if (in_place.?.missing) ctx.events.say(.warning, "The combat logger is missing from the game folder.", .{});
    } else if (copy) |bytes| {
        const named = logger.namedVersion(bytes);
        const on = if (named) |version| try std.fmt.allocPrint(a, "Turn it on (made for {s})", .{version}) else "Turn it on";
        switch (try prompter.choose("Combat logger", &.{ "Leave it off", on, "Use a newer file..." }, 0)) {
            0 => return .nothing,
            1 => {
                const fits = logger.fits(named, game_version, current.logger_refused);
                if (!fits) {
                    sayMisfit(ctx, named, game_version);
                    if (!try prompter.yesNo("Use it anyway?", false)) return .nothing;
                }
                return .{ .logger = .{ .bytes = bytes, .answered = !fits, .node = try askNode(ctx, folder, source) } };
            },
            else => return askNewer(ctx, folder, game_version, source),
        }
    }
    if (!try prompter.yesNo("Do you have a combat logger (a custom thaumiel.dll)?", false)) return .nothing;
    return askNewer(ctx, folder, game_version, source);
}

/// Asks for a logger file until one will do. `.nothing` for Enter.
fn askNewer(ctx: Context, folder: []const u8, game_version: []const u8, source: sourcetable.Source) !Wanted {
    while (try askFile(ctx)) |bytes| {
        const named = logger.namedVersion(bytes);
        const fits = logger.fits(named, game_version, "");
        if (!fits) {
            sayMisfit(ctx, named, game_version);
            if (!try ctx.events.prompter.yesNo("Use it anyway?", false)) continue;
        }
        return .{ .logger = .{ .bytes = bytes, .answered = !fits, .node = try askNode(ctx, folder, source) } };
    }
    return .nothing;
}

/// Node.js for the combat logger of one game folder: what there is, or what's to be done.
pub const Node = union(enum) {
    /// The logger finds it: nothing to do.
    found,
    /// This version goes in once the logger is there: it's kept, or the player said yes.
    get: []const u8,
    /// There is none, and that has been said.
    missing,
};

/// `setup`'s half of the Node.js offer, for the game `folder`: asks, and writes nothing.
pub fn askNode(ctx: Context, folder: []const u8, source: sourcetable.Source) !Node {
    return lookUp(ctx, folder, source, false);
}

/// The other half, once the logger is there. Whether the logger finds Node.js now; when not, that
/// has been said.
pub fn getNode(ctx: Context, folder: []const u8, source: sourcetable.Source, wanted: Node) !bool {
    const version = switch (wanted) {
        .found => return true,
        .missing => return false,
        .get => |version| version,
    };
    if (!try putNode(ctx, folder, source, version)) return false;
    ctx.events.say(.info, "Node.js {s} is in the game's Combat Logs folder now, so the combat logger can make its files.", .{node.plain(version)});
    return true;
}

/// `askNode` and `getNode` at once, for a logger added outside `setup`: a Cancel at the question
/// is a No.
pub fn offerNode(ctx: Context, folder: []const u8, source: sourcetable.Source) !bool {
    return getNode(ctx, folder, source, try lookUp(ctx, folder, source, true));
}

/// Before a launch: whether the logger won't find Node.js, which is then said. A kept one goes
/// back into the game `folder` without a question, and only the log says so.
pub fn nodeMissing(ctx: Context, folder: []const u8, source: sourcetable.Source) !bool {
    if (logger.nodeFound(ctx.allocator, ctx.io, ctx.system, folder)) return false;
    const version = try node.kept(ctx.allocator, ctx.io, ctx.layout) orelse {
        warnNode(ctx, source);
        return true;
    };
    if (!try putNode(ctx, folder, source, version)) return true;
    ctx.events.note("Node.js {s} went back into the game's Combat Logs folder.", .{node.plain(version)});
    return false;
}

/// What there is for the game `folder`, and the question when it has to be downloaded.
/// `cancel_is_no` marks the question so.
fn lookUp(ctx: Context, folder: []const u8, source: sourcetable.Source, cancel_is_no: bool) !Node {
    if (logger.nodeFound(ctx.allocator, ctx.io, ctx.system, folder)) return .found;
    if (try node.kept(ctx.allocator, ctx.io, ctx.layout)) |version| return .{ .get = version };
    ctx.events.say(.info, "Looking up the newest Node.js for the combat logger...", .{});
    const version = node.find(ctx.allocator, ctx.io, ctx.net) catch |err| {
        try sayNodeFailed(ctx, source, .download, err, ctx.net.lastFailure());
        return .missing;
    };
    const label = try std.fmt.allocPrint(ctx.allocator, "The combat logger needs Node.js to make its files, and it isn't on this PC. Download Node.js {s} ({s}) from nodejs.org into the game's Combat Logs folder?", .{ node.plain(version), node.about_size });
    // The hint holds for the next question only, so it goes right before it.
    if (cancel_is_no) ctx.events.hint(.cancel_is_no);
    const yes = ctx.events.prompter.yesNo(label, true) catch |err| switch (err) {
        // The input has ended, as with answers piped in: nobody said yes.
        error.InputRequired => false,
        else => |e| return e,
    };
    if (yes) return .{ .get = version };
    warnNode(ctx, source);
    return .missing;
}

/// Puts Node.js `version` into the game `folder`, downloading it first if needed. False when that
/// failed, which has been said.
fn putNode(ctx: Context, folder: []const u8, source: sourcetable.Source, version: []const u8) !bool {
    const a = ctx.allocator;
    const from = node.ensure(a, ctx.io, ctx.net, ctx.layout, version, ctx.events) catch |err| {
        try sayNodeFailed(ctx, source, .download, err, ctx.net.lastFailure());
        return false;
    };
    node.putIn(a, ctx.io, from, try logger.nodeFolder(a, folder)) catch |err| {
        try sayNodeFailed(ctx, source, .copy, err, null);
        return false;
    };
    if (logger.nodeFound(a, ctx.io, ctx.system, folder)) return true;
    try sayNodeFailed(ctx, source, .copy, error.NodeGone, null);
    return false;
}

/// Says why there's no Node.js: `failed`, with `err`. Then that the logger needs it, or after a
/// `copy` into the game folder that the next start tries again, since it's kept. A Stop, a cancel
/// and running out of memory go up instead.
fn sayNodeFailed(ctx: Context, source: sourcetable.Source, failed: enum { download, copy }, err: anyerror, failure: ?*const net.Failure) !void {
    switch (err) {
        error.OutOfMemory, error.Canceled, error.Interrupted => |e| return e,
        else => {},
    }
    switch (failed) {
        .download => ctx.events.say(.warning, "Node.js couldn't be downloaded.", .{}),
        .copy => ctx.events.say(.warning, "Node.js couldn't be put in the game's Combat Logs folder.", .{}),
    }
    words.reason(ctx.events, err, failure);
    if (err == error.NodeGone) game_mod.antivirusAdvice(ctx.events, ctx.layout.root);
    if (failed == .download) return warnNode(ctx, source);
    ctx.events.say(.warning, "The combat logger can't make its files until it's there. The next start tries again.", .{});
    sayLoose(ctx, source);
}

/// Carries out `ask`'s answer, after `setup.finish`. Returns what's left for `getNode`, which can
/// wait for the caller's other steps: `.found` when there's nothing to get, also when the logger
/// isn't kept after all.
pub fn apply(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where, wanted: Wanted) !Node {
    switch (wanted) {
        .nothing => return .found,
        .off => {
            try turnOff(ctx, root, current, where);
            return .found;
        },
        .keep => |wanted_node| {
            // `finish` may have found the player's logger gone. The patch's own is always there.
            const players_own = sourcetable.of(current.active.?.selection.source).logger.keepsPlayerDll();
            return if (players_own and !current.combat_logger) .found else wanted_node;
        },
        .logger => |chosen| {
            try install(ctx, root, current, where, chosen.bytes);
            if (!current.combat_logger) return .found;
            if (chosen.answered) {
                current.logger_answered = where.game_version;
                try state_mod.save(ctx.io, root, current.*);
            }
            ctx.events.say(.info, "The combat logger is installed.", .{});
            return chosen.node;
        },
    }
}

/// Says Node.js is missing (complete-logger spec 3.4).
pub fn warnNode(ctx: Context, source: sourcetable.Source) void {
    ctx.events.say(.warning, "The combat logger needs Node.js to make its files, and it isn't on this PC. `ZZZPSTools setup` can download it, or get it from https://nodejs.org (the LTS version). If you've just installed it, open a new window first.", .{});
    sayLoose(ctx, source);
}

/// Where `source` writes battle logs, their loose originals wait for a logger without Node.js.
fn sayLoose(ctx: Context, source: sourcetable.Source) void {
    const description = sourcetable.of(source);
    if (description.battle_logs) ctx.events.say(.info, "Until then, battle files also stay loose in data\\{s}, so the logger can catch up later.", .{description.battle_folder});
}

/// Just before launching, with a logger kept: says it's on, or why it won't work
/// (complete-logger spec 3.4). `node_said`: it was already said that Node.js is missing. Returns
/// whether that has been said.
pub fn beforeLaunch(ctx: Context, current: state_mod.State, where: Where, node_said: bool) !bool {
    const named = logger.versionOf(ctx.allocator, ctx.io, try dllPath(ctx, where));
    const fits = logger.fits(named, where.game_version, current.logger_refused);
    if (!fits) {
        const other = if (named) |version| !std.mem.eql(u8, version, where.game_version) else false;
        if (other) {
            ctx.events.say(.warning, "The combat logger is on, but it was made for {s} and the game is {s}, so it will probably switch itself off.", .{ named.?, where.game_version });
        } else ctx.events.say(.warning, "The combat logger is on, but it said it wasn't made for {s}, so it will probably switch itself off.", .{where.game_version});
    }
    const missing = if (node_said)
        !logger.nodeFound(ctx.allocator, ctx.io, ctx.system, where.game.folder)
    else
        try nodeMissing(ctx, where.game.folder, current.active.?.selection.source);
    if (fits and !missing) ctx.events.say(.info, "The combat logger is on.", .{});
    return node_said or missing;
}

/// While the game runs, once: what the logger says about itself in its status file, the final
/// word on whether it fits (complete-logger spec 3.5).
pub const StatusWatch = struct {
    /// A file written before this is from an earlier launch.
    since_unix: i64,
    game_folder: []const u8,
    game_version: []const u8,
    /// `state.zon`'s `logger_answered` and `logger_refused` when the game was launched.
    answered: []const u8,
    refused: []const u8,
    /// Whether it was already said that Node.js is missing: `beforeLaunch`'s answer, or for the
    /// bundled logger `nodeMissing`'s.
    node_warned: bool,
    done: bool = false,
    /// The patch's own logger (Kaysanrooms): it has no question about an older logger, no Battle-stats
    /// refusal to remember, and where its switch files sit isn't known here.
    bundled: bool = false,

    /// Reads the file if it's there yet. A half-written one has no verdict, and is read again at
    /// the next look. `root` is the ZZZPSTools folder, whose `run.lock` the caller holds.
    pub fn look(self: *StatusWatch, ctx: Context, root: std.Io.Dir) void {
        if (self.done) return;
        const status = logger.readStatus(ctx.allocator, ctx.io, self.game_folder, self.since_unix) orelse return;
        self.done = true;
        const events = ctx.events;
        const why = "Combat Logs\\logger status.txt in the game folder says why.";
        if (status.on) {
            if (!self.bundled and self.refused.len != 0) rememberRefused(ctx, root, "");
            if (!status.summaries_on and !self.node_warned) events.say(.warning, "The combat logger says it can't make its files. {s}", .{why});
            return;
        }
        switch (status.off_reason) {
            .wrong_version => {
                if (!self.bundled) rememberRefused(ctx, root, self.game_version);
                events.say(.warning, "The combat logger switched itself off: it wasn't made for this version of the game. The game plays normally without it.", .{});
                if (!std.mem.eql(u8, self.answered, self.game_version)) events.say(.info, "The next `ZZZPSTools run` asks what to do.", .{});
            },
            .disable_file => if (!self.bundled) events.say(.info, "The combat logger is switched off by logger-disable.txt next to remielle.exe.", .{}),
            .none, .other => events.say(.warning, "The combat logger says it's off. {s}", .{why}),
        }
    }

};

/// Changes only `logger_refused` in `state.zon`, reloading it first. A problem here costs only
/// one question at the next run, so it goes no further than the log.
fn rememberRefused(ctx: Context, root: std.Io.Dir, refused: []const u8) void {
    saveRefused(ctx, root, refused) catch |err| ctx.events.note("remembering what the logger said: {s}", .{@errorName(err)});
}

/// The load, change and save, in their turn. Nothing is logged while it's held.
fn saveRefused(ctx: Context, root: std.Io.Dir, refused: []const u8) !void {
    state_mod.turn.lockUncancelable(ctx.io);
    defer state_mod.turn.unlock(ctx.io);
    var latest = try state_mod.load(ctx.allocator, ctx.io, root);
    latest.logger_refused = refused;
    try state_mod.save(ctx.io, root, latest);
}

test "a half-written status file is read again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "game/Combat Logs");
    try state_mod.save(io, tmp.dir, .{});
    var fake: testing.FakeSystem = .{};
    var downloads: net.Fake = .{ .allocator = a };
    var recorder: Recorder = .init(a, &.{});
    const ctx: Context = .{ .allocator = a, .io = io, .layout = .{ .root = base }, .net = downloads.net(), .events = recorder.events(), .system = fake.system() };
    var watch: StatusWatch = .{ .since_unix = 0, .game_folder = try std.fs.path.join(a, &.{ base, "game" }), .game_version = "CNBetaWin3.3.4", .answered = "", .refused = "", .node_warned = false };

    watch.look(ctx, tmp.dir);
    try std.testing.expect(!watch.done);
    try tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/logger status.txt", .data = "Combat log" });
    watch.look(ctx, tmp.dir);
    try std.testing.expect(!watch.done);
    try std.testing.expect(!recorder.saw("combat logger"));

    try tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/logger status.txt", .data = "Combat logger: OFF\r\nThis game version is not the one this logger was made for (x),\r\n" });
    watch.look(ctx, tmp.dir);
    try std.testing.expect(watch.done);
    watch.look(ctx, tmp.dir);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.log.written(), "switched itself off"));
    try std.testing.expectEqualStrings("CNBetaWin3.3.4", (try state_mod.load(a, io, tmp.dir)).logger_refused);
}

test "the bundled logger's status leaves the Battle-stats refusal alone and says nothing of logger-disable.txt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "game/Combat Logs");
    try state_mod.save(io, tmp.dir, .{ .logger_refused = "CNBetaWin3.3.3" });
    var fake: testing.FakeSystem = .{};
    var downloads: net.Fake = .{ .allocator = a };
    var recorder: Recorder = .init(a, &.{});
    const ctx: Context = .{ .allocator = a, .io = io, .layout = .{ .root = base }, .net = downloads.net(), .events = recorder.events(), .system = fake.system() };
    const game = try std.fs.path.join(a, &.{ base, "game" });
    for ([_][]const u8{
        "Combat logger: OFF\r\nThis game version is not the one this logger was made for (x),\r\n",
        "Combat logger: ON\r\nSummaries: ON\r\n",
    }) |text| {
        try tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/logger status.txt", .data = text });
        var watch: StatusWatch = .{ .since_unix = 0, .game_folder = game, .game_version = "CNBetaWin3.5.2", .answered = "CNBetaWin3.5.2", .refused = "", .node_warned = false, .bundled = true };
        watch.look(ctx, tmp.dir);
        try std.testing.expect(watch.done);
        try std.testing.expectEqualStrings("CNBetaWin3.3.3", (try state_mod.load(a, io, tmp.dir)).logger_refused);
    }
    try std.testing.expect(!recorder.saw("The next `ZZZPSTools run` asks"));
    try tmp.dir.writeFile(io, .{ .sub_path = "game/Combat Logs/logger status.txt", .data = "Combat logger: OFF\r\nlogger-disable.txt found\r\n" });
    var disabled: StatusWatch = .{ .since_unix = 0, .game_folder = game, .game_version = "CNBetaWin3.5.2", .answered = "", .refused = "", .node_warned = false, .bundled = true };
    disabled.look(ctx, tmp.dir);
    try std.testing.expect(!recorder.saw("remielle.exe"));
}

test "nodeMissing puts a kept Node.js back without a word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "game");
    try tmp.dir.createDirPath(io, "toolchain/node/v26.15.1");
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchain/node/v26.15.1/node.exe", .data = "pretend node" });
    try tmp.dir.writeFile(io, .{ .sub_path = "toolchain/node/v26.15.1/LICENSE", .data = "pretend licence" });
    var fake: testing.FakeSystem = .{ .no_node = true };
    var downloads: net.Fake = .{ .allocator = a };
    var recorder: Recorder = .init(a, &.{});
    const ctx: Context = .{ .allocator = a, .io = io, .layout = .{ .root = base }, .net = downloads.net(), .events = recorder.events(), .system = fake.system() };
    const game = try std.fs.path.join(a, &.{ base, "game" });

    try std.testing.expect(!try nodeMissing(ctx, game, .battlestats));
    try std.testing.expect(logger.nodeFound(a, io, fake.system(), game));
    try std.testing.expectEqualStrings("", recorder.log.written());
    try std.testing.expect(recorder.noted("Node.js 26.15.1 went back into the game's Combat Logs folder."));
    try std.testing.expectEqual(@as(usize, 0), downloads.requests);
}

test "a Node.js question that can't be answered is a No" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    try tmp.dir.createDirPath(io, "scratch");
    var fake: testing.FakeSystem = .{ .no_node = true };
    var downloads: net.Fake = .{ .allocator = a };
    try testing.addNode(a, io, &downloads, try std.fs.path.join(a, &.{ base, "scratch" }), &testing.node_files);
    var recorder: Recorder = .init(a, &.{});
    var ctx: Context = .{ .allocator = a, .io = io, .layout = .{ .root = base }, .net = downloads.net(), .events = recorder.events(), .system = fake.system() };
    const game = try std.fs.path.join(a, &.{ base, "game" });
    // Any other failure to ask still goes up.
    try std.testing.expectError(error.UnexpectedPrompt, askNode(ctx, game, .battlestats));
    const ended = struct {
        fn yesNo(_: ?*anyopaque, _: []const u8, _: bool) anyerror!bool {
            return error.InputRequired;
        }
    };
    var vtable = ctx.events.prompter.vtable.*;
    vtable.yesNo = ended.yesNo;
    ctx.events.prompter.vtable = &vtable;
    try std.testing.expect(try askNode(ctx, game, .battlestats) == .missing);
    try std.testing.expect(!try offerNode(ctx, game, .battlestats));
    try std.testing.expect(recorder.saw("warning: The combat logger needs Node.js"));
}

/// A folder with a kept Node.js, a game folder `game` and a PC without Node.js, for the tests of
/// the Node.js functions.
const KeptNode = struct {
    tmp: std.testing.TmpDir,
    base: []const u8,
    game: []const u8,
    system: testing.FakeSystem = .{ .no_node = true },
    downloads: net.Fake,
    recorder: Recorder,

    fn init(a: std.mem.Allocator) !*KeptNode {
        const io = std.testing.io;
        const self = try a.create(KeptNode);
        self.* = .{ .tmp = std.testing.tmpDir(.{}), .base = undefined, .game = undefined, .downloads = .{ .allocator = a }, .recorder = .init(a, &.{}) };
        self.base = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        self.game = try std.fs.path.join(a, &.{ self.base, "game" });
        try self.tmp.dir.createDirPath(io, "game");
        try self.tmp.dir.createDirPath(io, "toolchain/node/v26.15.1");
        try self.tmp.dir.writeFile(io, .{ .sub_path = "toolchain/node/v26.15.1/node.exe", .data = "pretend node" });
        try self.tmp.dir.writeFile(io, .{ .sub_path = "toolchain/node/v26.15.1/LICENSE", .data = "pretend licence" });
        return self;
    }

    fn context(self: *KeptNode, a: std.mem.Allocator) Context {
        return .{ .allocator = a, .io = std.testing.io, .layout = .{ .root = self.base }, .net = self.downloads.net(), .events = self.recorder.events(), .system = self.system.system() };
    }
};

test "apply hands back the Node.js a kept logger still needs, and nothing once it's no longer kept" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setting = try KeptNode.init(a);
    defer setting.tmp.cleanup();
    const ctx = setting.context(a);
    var current: state_mod.State = .{ .active = .{ .folder = "build", .selection = state_mod.sample_entry } };
    const where: Where = .{ .game = .{ .folder = setting.game, .exe_name = state_mod.sample_entry.exe_name }, .game_version = "CNBetaWin3.3.4", .patch_dir = "" };
    const wanted: Wanted = .{ .keep = .{ .get = "v26.15.1" } };

    try std.testing.expect(try apply(ctx, setting.tmp.dir, &current, where, wanted) == .found);
    current.combat_logger = true;
    try std.testing.expectEqualStrings("v26.15.1", (try apply(ctx, setting.tmp.dir, &current, where, wanted)).get);
    // Getting it is left to the caller.
    try std.testing.expect(!logger.nodeFound(a, std.testing.io, setting.system.system(), setting.game));
    try std.testing.expectEqualStrings("", setting.recorder.log.written());
}

test "a node.exe that antivirus takes from the game folder is said with the advice, and that the next start tries again" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setting = try KeptNode.init(a);
    defer setting.tmp.cleanup();

    try sayNodeFailed(setting.context(a), .battlestats, .copy, error.NodeGone, null);
    const said = setting.recorder.log.written();
    var at: usize = 0;
    for ([_][]const u8{
        "warning: Node.js couldn't be put in the game's Combat Logs folder.\n",
        "node.exe disappeared straight after it was put in place.",
        "Add exclusions for the ZZZPSTools folder",
        "warning: The combat logger can't make its files until it's there. The next start tries again.\n",
        "info: Until then, battle files also stay loose in data\\logs, so the logger can catch up later.\n",
    }) |line| at = std.mem.indexOfPos(u8, said, at, line) orelse return error.TestNotSaid;
    try std.testing.expect(std.mem.indexOf(u8, said, "needs Node.js") == null);
}

test "nodeMissing warns once when a kept Node.js can't be put back" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const setting = try KeptNode.init(a);
    defer setting.tmp.cleanup();
    try setting.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "game/Combat Logs", .data = "in the way" });

    try std.testing.expect(try nodeMissing(setting.context(a), setting.game, .battlestats));
    const said = setting.recorder.log.written();
    try std.testing.expect(setting.recorder.saw("warning: Node.js couldn't be put in the game's Combat Logs folder."));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, said, "warning: The combat logger can't make its files until it's there. The next start tries again."));
    try std.testing.expect(!setting.recorder.saw("The combat logger needs Node.js"));
    try std.testing.expect(!setting.recorder.noted("went back into"));
}

/// Installs the build's patch over whatever is in the game folder, and the logger is no longer
/// kept. The copy stays. Says nothing itself.
pub fn switchToNormal(ctx: Context, root: std.Io.Dir, current: *state_mod.State, where: Where) !void {
    // `where.patch_dir` is the active build's patch, so there is an active build.
    const files = try sourcetable.gameFiles(ctx.allocator, current.active.?.selection.source, current.active.?.selection.client_version);
    const patch = game_mod.installPatch(ctx.allocator, ctx.io, where.patch_dir, where.game.folder, files, null) catch |err| switch (err) {
        error.PatchFilesMissing => return game_mod.explainAntivirusFor(ctx.allocator, ctx.events, where.game.folder, ctx.layout.root, current.active.?.selection.source, current.active.?.selection.client_version),
        else => |e| return e,
    };
    current.patch_files = patch.files;
    current.combat_logger = false;
    try state_mod.save(ctx.io, root, current.*);
}
