//! What every ctl menu shares (spec section 8): the item lists, the player the changes are
//! for, and sending one rmctl command at a time, printed before it runs.

const std = @import("std");
const builder = @import("builder.zig");
const catalog = @import("catalog.zig");
const ctl = @import("ctl.zig");
const items = @import("items.zig");
const layout_mod = @import("layout.zig");
const names_mod = @import("names.zig");
const servers = @import("servers.zig");
const state_mod = @import("state.zig");
const Events = @import("events.zig").Events;
const system_mod = @import("system.zig");

pub const Context = struct {
    /// An arena.
    allocator: std.mem.Allocator,
    io: std.Io,
    layout: layout_mod.Layout,
    /// Runs `zig build ctl`.
    runner: builder.Runner,
    events: Events,
    /// The installed version.
    selection: catalog.Entry,
    names: names_mod.Names,
    /// The clock and the process list, for what waits on the server (a kick).
    system: system_mod.System,
};

/// One visit to the menus.
pub const Session = struct {
    ctx: Context,
    lists: items.Lists,
    /// The player the changes are for, once known.
    uid: ?u32 = null,
    commands_run: usize = 0,

    /// Reads the item lists from the installed server's source.
    pub fn init(ctx: Context) !Session {
        return .{ .ctx = ctx, .lists = try items.load(ctx.allocator, ctx.io, try ctx.layout.serverSource(ctx.allocator, ctx.io, ctx.selection), ctx.names) };
    }

    /// Runs one rmctl command, printing it first. True when the server took it.
    /// `uid` is the player it's for, to name in messages.
    pub fn send(self: *Session, args: []const []const u8, uid: u32) !bool {
        const ctx = self.ctx;
        ctx.events.say(.info, "ctl: {s}", .{try std.mem.join(ctx.allocator, " ", args)});
        if (self.commands_run == 0) ctx.events.say(.info, "(The first command can take a few seconds.)", .{});
        self.commands_run += 1;
        const outcome = try ctl.run(.{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .runner = ctx.runner, .selection = ctx.selection }, args);
        if (outcome == .ok) {
            ctx.events.say(.success, "Done.", .{});
            return true;
        }
        ctl.explain(ctx.events, outcome, uid);
        return false;
    }

    /// The player changes are for: the only account, or with several, the one picked (the
    /// last one used is offered, and remembered in state.zon). Asked once per visit. Null
    /// when nobody has logged in yet.
    pub fn player(self: *Session) !?u32 {
        if (self.uid) |uid| return uid;
        const ctx = self.ctx;
        const accounts = try servers.accounts(ctx.allocator, ctx.io, ctx.layout, ctx.selection);
        if (accounts.len == 0) {
            ctx.events.say(.warning, "Nobody has logged in to this server yet. Log in to the game first.", .{});
            return null;
        }
        if (accounts.len == 1) {
            self.uid = accounts[0].uid;
            return self.uid;
        }
        var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
        defer root.close(ctx.io);
        var current = try state_mod.load(ctx.allocator, ctx.io, root);
        const uid = try askUid(ctx, "UID of the player to change", current.answers.last_uid orelse accounts[0].uid);
        if (current.answers.last_uid != uid) {
            current.answers.last_uid = uid;
            try state_mod.save(ctx.io, root, current);
        }
        self.uid = uid;
        return uid;
    }
};

/// Asks for a UID, offering `default`, until a number is given.
pub fn askUid(ctx: Context, label: []const u8, default: u32) !u32 {
    var buffer: [16]u8 = undefined;
    const offered = std.fmt.bufPrint(&buffer, "{d}", .{default}) catch unreachable;
    while (true) {
        const answer = std.mem.trim(u8, try ctx.events.prompter.text(label, offered), " \t");
        if (std.fmt.parseInt(u32, answer, 10)) |uid| return uid else |_| {}
        ctx.events.say(.warning, "Enter a UID: a number such as {d}.", .{default});
    }
}

/// The label of `id` in `list`, e.g. `Anby (1011)`.
pub fn labelOf(allocator: std.mem.Allocator, list: []const items.Item, id: u32) ![]const u8 {
    for (list) |one| if (one.id == id) return one.label;
    return std.fmt.allocPrint(allocator, "ID {d}", .{id});
}

const testing = @import("testing.zig");
const players = @import("players.zig");
const Recorder = @import("events.zig").Recorder;

/// Test helper: a ZZZPSTools folder with battle-stats installed, its source holding the
/// sample tables from `items.zig`, accounts that have logged in, and rmctl faked.
pub const Bench = struct {
    allocator: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    ctl: testing.FakeCtl,
    /// The `system` of every context it makes; tests set its hooks.
    system: testing.FakeSystem = .{},

    pub fn init(allocator: std.mem.Allocator, accounts: []const u64) !*Bench {
        const io = std.testing.io;
        const self = try allocator.create(Bench);
        self.* = .{ .allocator = allocator, .tmp = std.testing.tmpDir(.{}), .root = undefined, .ctl = .{ .allocator = allocator } };
        self.root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &self.tmp.sub_path });
        try items.writeSampleSource(io, self.tmp.dir, "sources/battlestats-0.1.x-99b9293b9595");
        try self.tmp.dir.createDirPath(io, "data");
        var data = try self.tmp.dir.openDir(io, "data", .{});
        defer data.close(io);
        if (accounts.len != 0) try players.writeSample(io, data, accounts, &.{"tester"});
        try state_mod.save(io, self.tmp.dir, .{ .active = .{ .folder = "build", .selection = state_mod.sample_entry } });
        return self;
    }

    pub fn deinit(self: *Bench) void {
        self.tmp.cleanup();
    }

    pub fn context(self: *Bench, recorder: *Recorder) !Context {
        return .{
            .allocator = self.allocator,
            .io = std.testing.io,
            .layout = .{ .root = self.root },
            .runner = self.ctl.runner(),
            .events = recorder.events(),
            .selection = state_mod.sample_entry,
            .names = try names_mod.parse(self.allocator, names_mod.built_in),
            .system = self.system.system(),
        };
    }

    pub fn session(self: *Bench, recorder: *Recorder) !Session {
        return Session.init(try self.context(recorder));
    }

    /// Every command rmctl was given, one per line.
    pub fn commands(self: *Bench) ![]const u8 {
        return std.mem.join(self.allocator, "\n", self.ctl.commands.items);
    }
};

test "each command is printed before it runs, and a refusal is explained" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const bench = try Bench.init(allocator, &.{1});
    defer bench.deinit();
    var recorder: Recorder = .init(allocator, &.{});
    var session = try bench.session(&recorder);
    try std.testing.expect(try session.send(try ctl.kickPlayer(allocator, 666), 666));
    try std.testing.expect(try session.send(try ctl.avatarMeta(allocator, .level, 666, 1011, 60), 666));
    try std.testing.expect(recorder.saw("info: ctl: kick-player 666\ninfo: (The first command can take a few seconds.)\nsuccess: Done.\ninfo: ctl: mod-avatar-meta level 666 1011 60\nsuccess: Done.\n"));

    bench.ctl.refusal = "\x1b[31merror\x1b[0m: error: no_entry (0)\nctl\n+- run exe rmctl failure\n";
    try std.testing.expect(!try session.send(try ctl.avatarMeta(allocator, .level, 666, 1011, 60), 666));
    try std.testing.expect(recorder.saw("warning: UID 666 isn't logged in, so nothing was changed. Log in to the game first.\n"));
}

test "the player is the only account, or the one picked from several, which is remembered" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;

    const empty = try Bench.init(allocator, &.{});
    defer empty.deinit();
    var nobody: Recorder = .init(allocator, &.{});
    var no_one = try empty.session(&nobody);
    try std.testing.expectEqual(@as(?u32, null), try no_one.player());
    try std.testing.expect(nobody.saw("warning: Nobody has logged in to this server yet. Log in to the game first."));

    const single = try Bench.init(allocator, &.{1});
    defer single.deinit();
    var quiet: Recorder = .init(allocator, &.{});
    var only = try single.session(&quiet);
    try std.testing.expectEqual(@as(?u32, 666), try only.player());

    const several = try Bench.init(allocator, &.{ 1, 2 });
    defer several.deinit();
    var recorder: Recorder = .init(allocator, &.{ .{ .text = "someone" }, .{ .text = "667" } });
    var picked = try several.session(&recorder);
    try std.testing.expectEqual(@as(?u32, 667), try picked.player());
    try std.testing.expectEqual(@as(?u32, 667), try picked.player()); // asked once
    try std.testing.expect(recorder.finished());
    try std.testing.expect(recorder.saw("warning: Enter a UID: a number such as 666."));
    try std.testing.expectEqual(@as(?u32, 667), (try state_mod.load(allocator, io, several.tmp.dir)).answers.last_uid);
}
