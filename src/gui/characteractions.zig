//! The Character screen's actions (gui-design spec 8): the count on Apply and Undo
//! (`character.changes`), Apply (only the rows that changed, through the Change lane, then the
//! Potential fix) and the unlock (a kick, a backup and the new characters). No window code.

const std = @import("std");
const ctl = @import("../ctl.zig");
const potential = @import("../potential.zig");
const savefile = @import("../savefile.zig");
const unlock = @import("../unlock.zig");
const changes = @import("changes.zig");
const changeparts = @import("changeparts.zig");
const characterscreen = @import("characterscreen.zig");
const Row = characterscreen.Row;

// ---- the words (Appendix A) ----

/// Applied, not waiting: the server changes the character at once and tells the game. Only the
/// save waits, for the next kick or a clean stop.
const sent_text = "{s}: {d} {s} applied for UID {d}.";
const stopped_text = "{s}: {d} of {d} changes applied for UID {d}. The rest weren't.";
const nothing_text = "Nothing to apply.";

/// "Apply 2 changes", or "Nothing to apply" for none.
fn applyLabel(a: std.mem.Allocator, n: usize) ![]const u8 {
    if (n == 0) return "Nothing to apply";
    return std.fmt.allocPrint(a, "Apply {d} {s}", .{ n, changesWord(n) });
}

fn changesWord(n: usize) []const u8 {
    return if (n == 1) "change" else "changes";
}

// ---- character.changes ----

/// `character.changes` (answered at once): {"start":{key:n},"form":{key:n}} gives
/// {"count","edited":[the keys that differ, in the form's order],"apply":"Apply 2 changes"|
/// "Nothing to apply"}. A key of the form that `start` lacks, or a value that isn't a whole
/// number, is error.NotUnderstood.
pub fn count(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object) return error.NotUnderstood;
    const start = try objectOf(args.object.get("start") orelse return error.NotUnderstood);
    const form = try objectOf(args.object.get("form") orelse return error.NotUnderstood);
    var edited: std.ArrayList([]const u8) = .empty;
    var it = form.iterator();
    while (it.next()) |entry| {
        const was = try changeparts.numberArg(start.get(entry.key_ptr.*) orelse return error.NotUnderstood);
        if (try changeparts.numberArg(entry.value_ptr.*) != was) try edited.append(a, entry.key_ptr.*);
    }
    var check = start.iterator();
    while (check.next()) |entry| _ = try changeparts.numberArg(entry.value_ptr.*);
    return std.json.Stringify.valueAlloc(a, .{ .count = edited.items.len, .edited = edited.items, .apply = try applyLabel(a, edited.items.len) }, .{});
}

fn objectOf(value: std.json.Value) !std.json.ObjectMap {
    if (value != .object) return error.NotUnderstood;
    return value.object;
}

fn rowNamed(key: []const u8) ?Row {
    for (characterscreen.rows) |row| if (std.mem.eql(u8, row.key, key)) return row;
    return null;
}

// ---- Apply ----

/// Apply on the Change lane: `applyArgs`'s JSON.
pub const apply_change: changes.Change = .{ .label = "Character", .screen = "character", .run = &applyRun };

/// What `character.apply` passes to the lane, from what the page sent: {"uid": the box's text,
/// "id", "form":{row key: value}} becomes {"uid":n,"id","form"}. A form value is what
/// `character.view` gives as a row's `value` (Potential a level, Skin its ID, Favorite 1 or 0).
/// error.NoUid when the box holds no UID; a key that isn't a row, or any other shape,
/// error.NotUnderstood.
pub fn applyArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object) return error.NotUnderstood;
    const id = try changeparts.numberArg(args.object.get("id") orelse return error.NotUnderstood);
    const form = try objectOf(args.object.get("form") orelse return error.NotUnderstood);
    if (args.object.count() != 3) return error.NotUnderstood;
    var it = form.iterator();
    while (it.next()) |entry| {
        if (rowNamed(entry.key_ptr.*) == null) return error.NotUnderstood;
        _ = try changeparts.numberArg(entry.value_ptr.*);
    }
    const uid = try changeparts.uidArg(args.object.get("uid"));
    return std.json.Stringify.valueAlloc(a, .{ .uid = uid, .id = id, .form = std.json.Value{ .object = form } }, .{});
}

/// What the page sent and `applyArgs` checked.
const Applied = struct { uid: u32, id: u32, form: std.json.ObjectMap };

fn appliedOf(args: std.json.Value) !Applied {
    if (args != .object) return error.NotUnderstood;
    const uid = try changeparts.numberArg(args.object.get("uid") orelse return error.NotUnderstood);
    const id = try changeparts.numberArg(args.object.get("id") orelse return error.NotUnderstood);
    return .{ .uid = uid, .id = id, .form = try objectOf(args.object.get("form") orelse return error.NotUnderstood) };
}

/// The unlock's, the Potential fix's and Loadout's save edit's context, from the change's.
pub fn unlockContext(ctx: changes.Context) unlock.Context {
    return .{ .allocator = ctx.allocator, .io = ctx.io, .layout = ctx.layout, .events = ctx.events, .now = ctx.now, .selection = ctx.selection };
}

/// A row to send and the value the page wants.
const Wanted = struct { row: Row, value: u32 };

/// Reads the start again (the save, and what this window sent since it was written), sends a
/// command for each row the form changes, in the rows' order, and keeps each one the server took in
/// `Sent`. It stops at the first refusal (`ctl.explain`, the card), then says how many went. When
/// the server took Potential above 0, it switches Potential on in an older save
/// (`potential.turnOn`, which kicks), and only then keeps it in `Sent`: when that fails, the row
/// offers the level again.
fn applyRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const events = ctx.events;
    const want = try appliedOf(args);
    const uid = want.uid;
    const id = want.id;
    const unlock_ctx = unlockContext(ctx);
    const known = try unlock.facts(unlock_ctx);
    const name = try characterscreen.nameIn(a, ctx.names, id);

    const found = switch (try characterscreen.savedIn(a, ctx.io, ctx.layout, known.tables, uid)) {
        .no_uid => unreachable,
        .no_save => {
            events.say(.warning, characterscreen.no_save_text, .{uid});
            return;
        },
        .being_written => {
            events.say(.warning, characterscreen.being_written_text, .{uid});
            return;
        },
        .found => |f| f,
    };
    const who = found.save.character(id) orelse {
        events.say(.warning, characterscreen.locked_text, .{ name, uid });
        return;
    };
    const levels = try known.tables.potentialOf(a, id);
    const skins = try known.tables.skinsOf(a, id);

    // Every value is one the view offers, or nothing is sent: the page offers no other.
    var plan: std.ArrayList(Wanted) = .empty;
    for (characterscreen.rows) |row| {
        const start = characterscreen.startOf(row, who, levels, skins) orelse continue;
        const now = ctx.sent.after(uid, id, row.key, found.modified) orelse start;
        const value = changeparts.numberArg(want.form.get(row.key) orelse continue) catch return error.NotUnderstood;
        if (!characterscreen.offers(row, value, start, levels, skins)) return error.NotUnderstood;
        if (value != now) try plan.append(a, .{ .row = row, .value = value });
    }
    if (plan.items.len == 0) {
        events.say(.info, nothing_text, .{});
        return;
    }

    var sent: usize = 0;
    // Whatever ends this, an error included, the server took these.
    defer if (sent > 0) changes.remember(ctx, uid);
    // Potential, its row ID and when, once the server has taken a level above 0.
    var awakened: ?struct { wanted: Wanted, row: u32, at: i64 } = null;
    for (plan.items) |wanted| {
        const outcome = try send(ctx, uid, id, wanted, levels);
        if (outcome != .ok) {
            ctl.explain(events, outcome, uid);
            break;
        }
        sent += 1;
        // When the server took it: a save written before that lacks it.
        const at = ctx.system.unixNow();
        if (wanted.row.sends == .field and wanted.row.sends.field == .awakening and wanted.value > 0) {
            awakened = .{ .wanted = wanted, .row = levels[wanted.value - 1], .at = at };
        } else {
            try ctx.sent.put(uid, id, wanted.row.key, wanted.value, at);
        }
    }
    if (sent == plan.items.len) {
        events.say(.success, sent_text, .{ name, sent, changesWord(sent), uid });
    } else if (sent > 0) {
        // None sent: the refusal says nothing was changed.
        events.say(.info, stopped_text, .{ name, sent, plan.items.len, uid });
    }
    if (awakened) |on| {
        try potential.turnOn(unlock_ctx, ctx.runner, uid, id, name, on.row, on.wanted.value, @intCast(levels.len));
        try ctx.sent.put(uid, id, on.wanted.row.key, on.wanted.value, on.at);
    }
}

/// One row's command: `mod-avatar-meta` (Potential as its row ID, 0 for none) or a skill's level.
/// `wanted` is one the row offers (`characterscreen.offers`).
fn send(ctx: changes.Context, uid: u32, id: u32, wanted: Wanted, levels: []const u32) !ctl.Outcome {
    const a = ctx.allocator;
    const command = switch (wanted.row.sends) {
        .skill => |skill| try ctl.skillLevel(a, uid, id, skill, wanted.value),
        .field => |field| try ctl.avatarMeta(a, field, uid, id, switch (field) {
            .awakening => if (wanted.value == 0) 0 else levels[wanted.value - 1],
            else => wanted.value,
        }),
    };
    return changes.send(ctx, command);
}

// ---- the unlock ----

/// The unlock on the Change lane: `unlockArgs`'s JSON.
pub const unlock_change: changes.Change = .{ .label = "Unlock", .screen = "character", .run = &unlockRun };

/// What `character.unlock` passes to the lane, from what the page sent: {"uid": the box's text,
/// "ids":[one or more]} or {"uid", "all": true} (everyone locked in that save, worked out by the
/// change). error.NoUid when the box holds no UID; any other shape error.NotUnderstood.
pub fn unlockArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object or args.object.count() != 2) return error.NotUnderstood;
    if (args.object.get("all")) |all| {
        if (all != .bool or !all.bool) return error.NotUnderstood;
        return std.json.Stringify.valueAlloc(a, .{ .uid = try changeparts.uidArg(args.object.get("uid")), .all = true }, .{});
    }
    const ids = try idsOf(a, args.object.get("ids"));
    return std.json.Stringify.valueAlloc(a, .{ .uid = try changeparts.uidArg(args.object.get("uid")), .ids = ids }, .{});
}

/// "ids": one or more character IDs.
fn idsOf(a: std.mem.Allocator, value: ?std.json.Value) ![]const u32 {
    const list = value orelse return error.NotUnderstood;
    if (list != .array or list.array.items.len == 0) return error.NotUnderstood;
    const ids = try a.alloc(u32, list.array.items.len);
    for (list.array.items, ids) |one, *id| id.* = try changeparts.numberArg(one);
    return ids;
}

/// Looks at the save first, so whatever can be refused is, in the unlock's words, before anyone is
/// kicked: a save that can't take characters, and one of "ids" that the build lacks or the save has.
/// Then it kicks the player, backs the save up and adds them (`unlock.addAfterKick`, which checks
/// again), whose own lines go to the Activity and refusals to the card. A save is only ever written
/// after a kick.
fn unlockRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const events = ctx.events;
    if (args != .object) return error.NotUnderstood;
    const uid = try changeparts.numberArg(args.object.get("uid") orelse return error.NotUnderstood);
    const unlock_ctx = unlockContext(ctx);
    const known = try unlock.facts(unlock_ctx);
    const given: ?[]const u32 = if (args.object.get("all") != null) null else try idsOf(a, args.object.get("ids"));
    const ready = switch (try unlock.look(unlock_ctx, known, uid)) {
        .ready => |ready| ready,
        .no_save => {
            events.say(.failure, unlock.no_save_text, .{uid});
            return error.Reported;
        },
        .server_fills => {
            events.say(.failure, unlock.server_fills_text, .{uid});
            return error.Reported;
        },
        .unreadable => |err| {
            events.note("save read: {s}", .{@errorName(err)});
            events.say(.failure, unlock.cant_read, .{uid});
            return error.Reported;
        },
        .format_changed => {
            events.say(.failure, unlock.format_changed, .{uid});
            return error.Reported;
        },
    };
    const ids = given orelse ready.locked;
    if (ids.len == 0) {
        events.say(.info, "Everyone this build lists is in UID {d}'s save already.", .{uid});
        return;
    }
    try unlock.checkIds(unlock_ctx, known, uid, ready.save, ids);
    try unlock.addAfterKick(unlock_ctx, known, ctx.runner, uid, ids);
    changes.remember(ctx, uid);
}

// ---- tests ----

const log_mod = @import("../log.zig");
const setup = @import("../setup.zig");
const testing_mod = @import("../testing.zig");
const activity_mod = @import("activity.zig");
const worker = @import("worker.zig");

const World = setup.World;
const testing = std.testing;
const parsed = characterscreen.parsed;

fn fixedClock(_: ?*anyopaque) log_mod.Clock.Now {
    return .{
        .local = .{ .year = 2026, .month = 9, .day = 28, .hour = 15, .minute = 15, .second = 17 },
        .utc = .{ .year = 2026, .month = 9, .day = 28, .hour = 19, .minute = 15, .second = 17 },
    };
}

/// The world's now: an hour after the test saves were written.
fn fixedNow(_: std.Io) i64 {
    return 1790622917;
}

/// The lane at once (`How.now`) on characterscreen.zig's test world, rmctl played by a `FakeCtl`
/// and the page by a `PageDouble`.
pub const Bench = struct {
    arena: std.heap.ArenaAllocator,
    world: *World,
    ctl: testing_mod.FakeCtl,
    system: testing_mod.FakeSystem,
    activity: activity_mod.Activity,
    page: worker.PageDouble,
    lane: changes.Changes,

    /// In place, since the page's outbox points back into it.
    pub fn init(self: *Bench, saves: []const ?[]const u8) !void {
        return self.initOn(saves, .battlestats);
    }

    pub fn initOn(self: *Bench, saves: []const ?[]const u8, source: @import("../catalog.zig").Source) !void {
        const io = testing.io;
        self.arena = .init(testing.allocator);
        errdefer self.arena.deinit();
        const a = self.arena.allocator();
        self.world = try characterscreen.withCharactersOn(a, saves, source);
        self.ctl = .{ .allocator = a };
        self.system = .{};
        self.activity = .init(testing.allocator, io);
        self.page.init(testing.allocator, io);
        self.lane = .init(testing.allocator, io);
    }

    pub fn deinit(self: *Bench) void {
        self.lane.deinit();
        self.page.deinit();
        self.activity.deinit();
        self.world.deinit();
        self.arena.deinit();
    }

    fn base(self: *Bench) worker.Base {
        return .{
            .io = testing.io,
            .layout = .{ .root = self.world.root },
            .net = self.world.fake.net(),
            .runner = self.ctl.runner(),
            .system = self.system.system(),
            .program = .{ .pid = 100, .path = "C:\\ZZZPSTools\\ZZZPSTools.exe" },
            .clock = .{ .nowFn = fixedClock },
            .version = "0.1.0",
            .windows = "10.0.26200",
            .now = fixedNow,
        };
    }

    /// Apply, with what the page sent (its row checks it and passes it on).
    fn apply(self: *Bench, page_args: []const u8) !void {
        const a = self.arena.allocator();
        try self.lane.start(.now, self.base(), &self.page.outbox, &self.activity, apply_change, try applyArgs(a, try parsed(a, page_args)));
    }

    /// Any change on the lane at once, with the JSON its `...Args` function made.
    pub fn send(self: *Bench, change: changes.Change, args_json: []const u8) !void {
        try self.lane.start(.now, self.base(), &self.page.outbox, &self.activity, change, args_json);
    }

    /// The unlock, with what the page sent.
    fn unlockWith(self: *Bench, page_args: []const u8) !void {
        const a = self.arena.allocator();
        try self.lane.start(.now, self.base(), &self.page.outbox, &self.activity, unlock_change, try unlockArgs(a, try parsed(a, page_args)));
    }

    pub fn shown(self: *Bench) ![]const u8 {
        return self.activity.copyText(self.arena.allocator());
    }

    pub fn commands(self: *Bench) ![]const u8 {
        return std.mem.join(self.arena.allocator(), " | ", self.ctl.commands.items);
    }

    pub fn changed(self: *Bench) ![]const u8 {
        return std.json.Stringify.valueAlloc(self.arena.allocator(), try self.page.nextEvent("changed"), .{});
    }

    pub fn card(self: *Bench) ![]const u8 {
        return (try self.page.nextEvent("error")).object.get("text").?.string;
    }

    pub fn backups(self: *Bench) !usize {
        var dir = self.world.tmp.dir.openDir(testing.io, "ZZZPSTools/backups", .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return 0,
            else => return err,
        };
        defer dir.close(testing.io);
        var found: usize = 0;
        var it = dir.iterate();
        while (try it.next(testing.io)) |_| found += 1;
        return found;
    }

    /// What the next view shows for UID 666's newcomer: the Potential row's value, and whether the
    /// row has a note.
    fn expectPotential(self: *Bench, value: i64, note: bool) !void {
        const get = characterscreen.get;
        const panel = get(try characterscreen.viewOf(self.world, &self.lane, "{\"uid\":\"666\",\"selected\":1991}"), "panel");
        const row = characterscreen.rowOf(panel, "potential").?;
        try testing.expectEqual(value, get(row, "value").integer);
        const said = row.object.get("note") orelse return error.NoNoteField;
        try testing.expectEqual(note, said != .null);
    }

    pub fn save(self: *Bench, uid: u32) !savefile.Save {
        return savefile.parse(self.arena.allocator(), try unlock.saveOf(self.world, uid));
    }
};

fn expectBefore(text: []const u8, first: []const u8, second: []const u8) !void {
    const at_first = std.mem.indexOf(u8, text, first) orelse return error.TestExpectedLine;
    const at_second = std.mem.indexOf(u8, text, second) orelse return error.TestExpectedLine;
    try testing.expect(at_first < at_second);
}

pub fn expectShown(text: []const u8, line: []const u8) !void {
    if (std.mem.indexOf(u8, text, line) == null) {
        std.debug.print("\n== not in the Activity: {s}\n== the Activity:\n{s}\n", .{ line, text });
        return error.TestExpectedLine;
    }
}

/// UID 666: Anby, and Vivian as the server first writes her (M0, every skill at its top but Core
/// Skill, not a favorite).
fn plainVivian(a: std.mem.Allocator) ![]u8 {
    return characterscreen.saveBytes(a, &.{ .{ .id = 1011 }, .{ .id = 1331 } }, &.{});
}

/// Vivian's whole form, as the page sends it: Mindscape 0 → 2, Basic Attack 12 → 10, Favorite No → Yes.
const vivian_form =
    \\{"uid":"666","id":1331,"form":{"mindscape":2,"level":60,"rank":6,"core_skill":7,"basic_attack":10,
    \\"dodge":12,"assist":12,"special_attack":12,"chain_attack":12,"favorite":1}}
;

test "the count is the rows that differ" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"count\":1,\"edited\":[\"level\"],\"apply\":\"Apply 1 change\"}", try count(a, try parsed(a, "{\"start\":{\"level\":60,\"s0\":7},\"form\":{\"level\":50,\"s0\":7}}")));
    try testing.expectEqualStrings("{\"count\":0,\"edited\":[],\"apply\":\"Nothing to apply\"}", try count(a, try parsed(a, "{\"start\":{\"level\":60,\"s0\":7},\"form\":{\"level\":60,\"s0\":7}}")));
    try testing.expectEqualStrings("{\"count\":3,\"edited\":[\"mindscape\",\"level\",\"favorite\"],\"apply\":\"Apply 3 changes\"}", try count(a, try parsed(a, "{\"start\":{\"mindscape\":0,\"level\":60,\"rank\":6,\"favorite\":0},\"form\":{\"mindscape\":2,\"level\":50,\"rank\":6,\"favorite\":1}}")));
    // What the page sends is read strictly.
    try testing.expectError(error.NotUnderstood, count(a, try parsed(a, "{\"start\":{}}")));
    try testing.expectError(error.NotUnderstood, count(a, try parsed(a, "{\"start\":{\"level\":60},\"form\":{\"level\":\"50\"}}")));
    try testing.expectError(error.NotUnderstood, count(a, try parsed(a, "{\"start\":{},\"form\":{\"level\":50}}")));
}

test "Apply sends only what changed, in the rows' order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try plainVivian(arena.allocator())});
    defer b.deinit();

    try b.apply(vivian_form);
    try testing.expectEqualStrings("mod-avatar-meta talents 666 1331 2 | mod-avatar-meta skill_level 666 1331 0 10 | mod-avatar-meta favorite 666 1331 1", try b.commands());
    try expectShown(try b.shown(), "Vivian: 3 changes applied for UID 666.");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));
    // Sent holds them, so the screen shows them before the save does.
    const saved_at = characterscreen.saved_at;
    try testing.expectEqual(@as(?u32, 2), b.lane.sent.after(666, 1331, "mindscape", saved_at));
    try testing.expectEqual(@as(?u32, 10), b.lane.sent.after(666, 1331, "basic_attack", saved_at));
    try testing.expectEqual(@as(?u32, 1), b.lane.sent.after(666, 1331, "favorite", saved_at));
    try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1331, "level", saved_at));

    // The start is read again with what was sent: the same form has nothing left to send.
    try b.apply(vivian_form);
    try testing.expectEqual(@as(usize, 3), b.ctl.commands.items.len);
    try expectShown(try b.shown(), "Nothing to apply.");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
}

test "each row is kept as sent when the server took it, not when the change started" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try plainVivian(arena.allocator())});
    defer b.deinit();
    const started = b.system.unix_now;
    b.ctl.slow = .{ .system = &b.system, .ms = 2000 };

    try b.apply(vivian_form);
    try testing.expectEqual(@as(usize, 3), b.ctl.commands.items.len);
    // A save written up to a second before a row was taken lacks it; one written then has it.
    for ([_][]const u8{ "mindscape", "basic_attack", "favorite" }, [_]u32{ 2, 10, 1 }, [_]i64{ 2, 4, 6 }) |key, value, taken| {
        try testing.expectEqual(@as(?u32, value), b.lane.sent.after(666, 1331, key, started + taken - 1));
        try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1331, key, started + taken));
    }
}

/// What `zig build ctl` prints for a player who isn't logged in.
pub const no_entry = "\x1b[31merror\x1b[0m: error: no_entry (0)\n";

test "a change the server took makes that player the last one used" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Bench = undefined;
    try b.init(&.{ try plainVivian(a), try characterscreen.usualSave(a) });
    defer b.deinit();
    const lastUid = struct {
        fn of(bench: *Bench) !?u32 {
            return (try bench.world.state()).answers.last_uid;
        }
    }.of;

    // Refused at once: nothing was taken, so nobody is remembered.
    b.ctl.refusal = no_entry;
    try b.apply(vivian_form);
    try testing.expectEqual(@as(?u32, null), try lastUid(&b));

    b.ctl.refusal = null;
    try b.apply("{\"uid\":\"667\",\"id\":1011,\"form\":{\"level\":50}}");
    try testing.expectEqual(@as(?u32, 667), try lastUid(&b));

    // Refused again: the last player stays.
    b.ctl.refusal = no_entry;
    try b.apply(vivian_form);
    try testing.expectEqual(@as(?u32, 667), try lastUid(&b));

    b.ctl.refusal = null;
    try b.unlockWith("{\"uid\":\"666\",\"ids\":[1271]}");
    try testing.expectEqual(@as(?u32, 666), try lastUid(&b));
}

test "Apply stops at the first refusal and says how many went through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try plainVivian(arena.allocator())});
    defer b.deinit();
    b.ctl.refusal = no_entry;
    b.ctl.ok_first = 1;

    try b.apply(vivian_form);
    // The third was never sent.
    try testing.expectEqualStrings("mod-avatar-meta talents 666 1331 2 | mod-avatar-meta skill_level 666 1331 0 10", try b.commands());
    try testing.expectEqualStrings("UID 666 isn't logged in, so nothing was changed. Log in to the game first.", try b.card());
    try expectShown(try b.shown(), "Vivian: 1 of 3 changes applied for UID 666. The rest weren't.");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    try testing.expectEqual(@as(?u32, 2), b.lane.sent.after(666, 1331, "mindscape", characterscreen.saved_at));
    try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1331, "basic_attack", characterscreen.saved_at));
    // A partly taken Apply remembers the player.
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);
}

/// What a change to a player's save sends: the kick and a second one for nobody, then both again to see that
/// it stayed (`unlock.AfterKick`).
fn kicksOf(comptime uid: []const u8) []const u8 {
    const both = "kick-player " ++ uid ++ " | kick-player 1";
    return both ++ " | " ++ both;
}
const kicked = kicksOf("666");

/// UID 666: Anby, and the newcomer (Testa) with Potential 2 in the save but switched off.
fn potentialOff(a: std.mem.Allocator) ![]u8 {
    return characterscreen.saveBytes(a, &.{ .{ .id = 1011 }, .{ .id = 1991, .awake_id = 199101 } }, &.{});
}

test "Apply with Potential above 0 on an older save switches it on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try potentialOff(arena.allocator())});
    defer b.deinit();

    // Past the newcomer's two rows: no row offers it, so nothing is sent.
    try b.apply("{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":3}}");
    try testing.expectEqual(@as(usize, 0), b.ctl.commands.items.len);
    try testing.expectEqualStrings(unexpected_not_understood, try b.card());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());

    // Potential 1: the first row's ID, then the save is switched on.
    try b.apply("{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":1}}");
    try testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199100 | " ++ kicked, try b.commands());
    const shown = try b.shown();
    try expectBefore(shown, "Testa: 1 change applied for UID 666.", "Turning on Testa's Potential in the save. That kicks you from the game.");
    try expectBefore(shown, "Turning on Testa's Potential in the save. That kicks you from the game.", "Testa's Potential is on. Log in again.");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(usize, 1), try b.backups());
    const testa = (try b.save(666)).character(1991).?;
    try testing.expect(testa.awake_available and testa.awake_enabled);
    try testing.expectEqual(@as(u32, 199100), testa.awake_id);
    try testing.expectEqual(@as(?u32, 1), b.lane.sent.after(666, 1991, "potential", characterscreen.saved_at));
}

test "the save's own Potential, switched off, is a change: Apply sends it and switches it on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try potentialOff(arena.allocator())});
    defer b.deinit();

    try b.expectPotential(0, true);
    try b.apply("{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":2}}");
    try testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199101 | " ++ kicked, try b.commands());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(usize, 1), try b.backups());
    const testa = (try b.save(666)).character(1991).?;
    try testing.expect(testa.awake_available and testa.awake_enabled);
    try testing.expectEqual(@as(u32, 199101), testa.awake_id);
    try testing.expectEqual(@as(u32, 0), testa.awake_material_count);
    // It's on now: the row starts at the level, and its note is gone.
    try b.expectPotential(2, false);
}

test "Potential that couldn't be switched on is offered again, and a second Apply works" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const older = try potentialOff(a);
    const form = "{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":2}}";
    {
        // The server took the level, but not the kick.
        var b: Bench = undefined;
        try b.init(&.{older});
        defer b.deinit();
        b.ctl.refusal = "error: receive failed: PortUnreachable\n";
        b.ctl.ok_first = 1;
        try b.apply(form);
        try testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199101 | kick-player 666", try b.commands());
        try testing.expectEqualStrings("The game server isn't answering, so nothing was changed. Are the servers still running?", try b.card());
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
        try testing.expectEqual(@as(usize, 0), try b.backups());
        try testing.expectEqualSlices(u8, older, try unlock.saveOf(b.world, 666));
        try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1991, "potential", characterscreen.saved_at));
        try b.expectPotential(0, true);

        b.ctl.refusal = null;
        b.ctl.commands.clearRetainingCapacity();
        try b.apply(form);
        try testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199101 | " ++ kicked, try b.commands());
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
        try testing.expect((try b.save(666)).character(1991).?.awake_enabled);
        try b.expectPotential(2, false);
    }
    {
        // They're back in before the save is changed, every time: after the second, fourth and sixth kick.
        var b: Bench = undefined;
        try b.init(&.{older});
        defer b.deinit();
        var server: unlock.GameServer = .{ .world = b.world, .ctl = &b.ctl, .logins = &.{ 3, 5, 7 } };
        b.ctl.on_command = server.hook();
        try b.apply(form);
        try testing.expectEqualStrings("UID 666's save is still being written, so Potential wasn't switched on in it. Try again in a moment.", try b.card());
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
        try testing.expect(std.mem.indexOf(u8, try b.shown(), "Potential is on") == null);
        try testing.expectEqual(@as(usize, 3), try b.backups());
        try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1991, "potential", characterscreen.saved_at));

        // They stay out: the level is there, still switched off.
        try testing.expectEqualSlices(u8, older, try unlock.saveOf(b.world, 666));
        b.ctl.on_command = null;
        try characterscreen.touch(b.world, 666, characterscreen.saved_at);
        try b.expectPotential(0, true);
        try b.apply(form);
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
        try testing.expect((try b.save(666)).character(1991).?.awake_enabled);
    }
}

test "Potential is switched on even when a later row is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try potentialOff(arena.allocator())});
    defer b.deinit();
    // Only the second command, Favorite, is refused.
    b.ctl.refusal = "\x1b[31merror\x1b[0m: error: invalid_parameter (0)\n";
    b.ctl.ok_first = 1;
    b.ctl.refusals = 1;

    try b.apply("{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":1,\"favorite\":1}}");
    try testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199100 | mod-avatar-meta favorite 666 1991 1 | " ++ kicked, try b.commands());
    try testing.expectEqualStrings("The server rejected this value, so nothing was changed.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    try expectBefore(try b.shown(), "Testa: 1 of 2 changes applied for UID 666. The rest weren't.", "Testa's Potential is on. Log in again.");
    try testing.expectEqual(@as(usize, 1), try b.backups());
    try testing.expect((try b.save(666)).character(1991).?.awake_enabled);
    try testing.expectEqual(@as(?u32, 1), b.lane.sent.after(666, 1991, "potential", characterscreen.saved_at));
    try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1991, "favorite", characterscreen.saved_at));
}

test "Potential that's on only changes its level, and nobody is kicked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: Bench = undefined;
    try b.init(&.{try characterscreen.usualSave(arena.allocator())});
    defer b.deinit();

    try b.expectPotential(2, false);
    try b.apply("{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":1}}");
    try b.expectPotential(1, false);
    try b.apply("{\"uid\":\"666\",\"id\":1991,\"form\":{\"potential\":0}}");
    try b.expectPotential(0, false);
    try testing.expectEqualStrings("mod-avatar-meta awakening 666 1991 199100 | mod-avatar-meta awakening 666 1991 0", try b.commands());
    try testing.expectEqual(@as(usize, 0), try b.backups());
}

/// Field 100, a varint: character data this build doesn't know.
const unknown_field = [_]u8{ 0xa0, 0x06, 0x01 };

test "Unlock Seth kicks, backs up and adds them; Unlock all adds every locked one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Bench = undefined;
    try b.init(&.{
        try characterscreen.usualSave(a),
        try characterscreen.saveBytes(a, &.{.{ .id = 1011 }}, &.{}),
        try savefile.sample(a, .{ .characters = &.{1011}, .extra_in_character = &unknown_field }),
    });
    defer b.deinit();

    try b.unlockWith("{\"uid\":\"667\",\"ids\":[1271]}");
    const first = comptime kicksOf("667");
    try testing.expectEqualStrings(first, try b.commands());
    try expectShown(try b.shown(), "Added Seth to UID 667's save. It'll show the next time UID 667 logs in. The save before this is in backups\\USD_667-");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    try testing.expect((try b.save(667)).character(1271) != null);
    try testing.expectEqual(@as(usize, 1), try b.backups());

    // Unlock all: everyone locked in UID 666's save, worked out here.
    try b.unlockWith("{\"uid\":\"666\",\"all\":true}");
    try testing.expectEqualStrings(first ++ " | " ++ kicked, try b.commands());
    try expectShown(try b.shown(), "Added Ben and Seth to UID 666's save. They'll show the next time UID 666 logs in.");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    const full = try b.save(666);
    try testing.expect(full.character(1121) != null and full.character(1271) != null);
    try testing.expectEqual(@as(usize, 2), try b.backups());

    // The unlock's own refusals are the card: a save of a newer format, and an ID the build lacks.
    try b.unlockWith("{\"uid\":\"668\",\"all\":true}");
    try testing.expectEqualStrings("UID 668's save holds character data this ZZZPSTools doesn't know, so the save format may have changed. Nothing was added, and the save is as it was. A newer ZZZPSTools may be able to.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    const before = try unlock.saveOf(b.world, 666);
    try b.unlockWith("{\"uid\":\"666\",\"ids\":[1999]}");
    try testing.expectEqualStrings("Character 1999 isn't in this build's list of characters, so it can't be added to a save.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    // Neither kicked anyone, and the saves are as they were.
    try testing.expectEqualStrings(first ++ " | " ++ kicked, try b.commands());
    try testing.expectEqual(@as(usize, 2), try b.backups());
    try testing.expectEqualSlices(u8, before, try unlock.saveOf(b.world, 666));
}

test "the window's unlock on Kaysanrooms kicks through server\\, then edits the save" {
    for ([_]@import("../catalog.zig").Source{ .kaysanrooms, .kaysanrooms_no_voices }) |source| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        var b: Bench = undefined;
        try b.initOn(&.{try characterscreen.usualSave(a)}, source);
        defer b.deinit();
        try testing.expect((try b.save(666)).character(1121) == null);
        try b.unlockWith("{\"uid\":\"666\",\"all\":true}");
        try testing.expectEqualStrings(kicked, try b.commands());
        try testing.expect(std.mem.endsWith(u8, b.ctl.last_cwd, "\\server"));
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
        const full = try b.save(666);
        try testing.expect(full.character(1121) != null and full.character(1271) != null);
        try expectShown(try b.shown(), "Added Ben and Seth to UID 666's save.");
        try testing.expectEqual(@as(usize, 1), try b.backups());
    }
}

test "Unlock refuses before anyone is kicked, and the save is as it was" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const saves = [_]?[]const u8{
        try characterscreen.usualSave(a),
        try savefile.sample(a, .{ .characters = &.{1011}, .extra_in_character = &unknown_field }),
        "not a save",
        try savefile.sample(a, .{ .characters = null }),
        null,
    };
    var b: Bench = undefined;
    try b.init(&saves);
    defer b.deinit();

    const cases = [_]struct { args: []const u8, card: []const u8 }{
        .{ .args = "{\"uid\":\"666\",\"ids\":[1999]}", .card = "Character 1999 isn't in this build's list of characters, so it can't be added to a save." },
        .{ .args = "{\"uid\":\"666\",\"ids\":[1011]}", .card = "Anby is already in UID 666's save." },
        // One bad ID among good ones refuses the lot.
        .{ .args = "{\"uid\":\"666\",\"ids\":[1271,1331]}", .card = "Vivian is already in UID 666's save." },
        .{ .args = "{\"uid\":\"667\",\"ids\":[1271]}", .card = "UID 667's save holds character data this ZZZPSTools doesn't know, so the save format may have changed. Nothing was added, and the save is as it was. A newer ZZZPSTools may be able to." },
        .{ .args = "{\"uid\":\"668\",\"ids\":[1271]}", .card = "Can't read UID 668's save, so ZZZPSTools can't tell if any characters are missing from it. It's as it was." },
        .{ .args = "{\"uid\":\"669\",\"ids\":[1271]}", .card = "UID 669's save has no character list, so the server fills it in at the next login. There's nothing to add." },
        .{ .args = "{\"uid\":\"670\",\"ids\":[1271]}", .card = "UID 670 has no save yet, so there's nothing to add to. Log in once with that account, then close the game." },
    };
    for (cases) |case| {
        try b.unlockWith(case.args);
        try testing.expectEqualStrings(case.card, try b.card());
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
        try testing.expectEqualStrings("", try b.commands());
    }
    try testing.expectEqual(@as(usize, 0), try b.backups());
    for (saves[0..4], 666..) |save, uid| try testing.expectEqualSlices(u8, save.?, try unlock.saveOf(b.world, @intCast(uid)));
    try testing.expectError(error.FileNotFound, unlock.saveOf(b.world, 670));
}

test "what Apply and the unlock take from the page" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("{\"uid\":666,\"id\":1331,\"form\":{\"level\":50}}", try applyArgs(a, try parsed(a, "{\"uid\":\" 666 \",\"id\":1331,\"form\":{\"level\":50}}")));
    try testing.expectError(error.NoUid, applyArgs(a, try parsed(a, "{\"uid\":\"\",\"id\":1331,\"form\":{}}")));
    try testing.expectError(error.NoUid, applyArgs(a, try parsed(a, "{\"uid\":\"abc\",\"id\":1331,\"form\":{}}")));
    try testing.expectError(error.NotUnderstood, applyArgs(a, try parsed(a, "{\"uid\":\"666\",\"id\":1331,\"form\":{\"loudest\":1}}")));
    try testing.expectError(error.NotUnderstood, applyArgs(a, try parsed(a, "{\"uid\":\"666\",\"id\":1331,\"form\":{\"level\":-1}}")));
    try testing.expectError(error.NotUnderstood, applyArgs(a, try parsed(a, "{\"uid\":\"666\",\"form\":{}}")));

    try testing.expectEqualStrings("{\"uid\":666,\"ids\":[1271]}", try unlockArgs(a, try parsed(a, "{\"uid\":\"666\",\"ids\":[1271]}")));
    try testing.expectEqualStrings("{\"uid\":666,\"all\":true}", try unlockArgs(a, try parsed(a, "{\"uid\":\"666\",\"all\":true}")));
    try testing.expectError(error.NoUid, unlockArgs(a, try parsed(a, "{\"uid\":\"\",\"all\":true}")));
    try testing.expectError(error.NotUnderstood, unlockArgs(a, try parsed(a, "{\"uid\":\"666\",\"ids\":[]}")));
    try testing.expectError(error.NotUnderstood, unlockArgs(a, try parsed(a, "{\"uid\":\"666\",\"ids\":[1271],\"all\":true}")));
    try testing.expectError(error.NotUnderstood, unlockArgs(a, try parsed(a, "{\"uid\":\"666\"}")));
}

const unexpected_not_understood = "Something unexpected went wrong. If it keeps happening, report it with this code: NotUnderstood";

test "Apply refuses a value no row offers before anything is sent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Bench = undefined;
    // UID 666: plain Vivian; UID 667: the usual save (Anby has a skin, the newcomer two Potential rows).
    try b.init(&.{ try plainVivian(a), try characterscreen.usualSave(a) });
    defer b.deinit();

    const forms = [_][]const u8{
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"mindscape\":9}}",
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"level\":0}}",
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"rank\":7}}",
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"basic_attack\":99}}",
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"core_skill\":8}}",
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"favorite\":5}}",
        // A good change beside a bad one: nothing goes.
        "{\"uid\":\"666\",\"id\":1331,\"form\":{\"mindscape\":2,\"level\":61}}",
        "{\"uid\":\"667\",\"id\":1011,\"form\":{\"skin\":1234}}",
        "{\"uid\":\"667\",\"id\":1991,\"form\":{\"mindscape\":2,\"potential\":3}}",
    };
    for (forms) |form| {
        try b.apply(form);
        try testing.expectEqualStrings(unexpected_not_understood, try b.card());
        try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    }
    try testing.expectEqual(@as(usize, 0), b.ctl.commands.items.len);
    try testing.expectEqual(@as(?u32, null), b.lane.sent.after(666, 1331, "mindscape", characterscreen.saved_at));
    try testing.expectEqual(@as(?u32, null), b.lane.sent.after(667, 1991, "mindscape", characterscreen.saved_at));

    // What the view offers goes: the top of each row, and the save's own skin.
    try b.apply("{\"uid\":\"666\",\"id\":1331,\"form\":{\"mindscape\":6,\"level\":1,\"core_skill\":7,\"favorite\":0}}");
    try testing.expectEqualStrings("mod-avatar-meta talents 666 1331 6 | mod-avatar-meta level 666 1331 1", try b.commands());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    try b.apply("{\"uid\":\"667\",\"id\":1011,\"form\":{\"skin\":3110110}}");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(usize, 2), b.ctl.commands.items.len);
}

test "Unlock all says why a save can't take anyone, and writes nothing without a kick" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Bench = undefined;
    // 666: no character list yet; 667: no save; 668: a save that can't be read; 669: an empty list.
    try b.init(&.{ try savefile.sample(a, .{ .characters = null }), null, "not a save", try savefile.sample(a, .{ .characters = &.{} }) });
    defer b.deinit();
    const before = try unlock.saveOf(b.world, 668);

    try b.unlockWith("{\"uid\":\"666\",\"all\":true}");
    try testing.expectEqualStrings("UID 666's save has no character list, so the server fills it in at the next login. There's nothing to add.", try b.card());
    try b.unlockWith("{\"uid\":\"667\",\"all\":true}");
    try testing.expectEqualStrings("UID 667 has no save yet, so there's nothing to add to. Log in once with that account, then close the game.", try b.card());
    try b.unlockWith("{\"uid\":\"668\",\"all\":true}");
    try testing.expectEqualStrings("Can't read UID 668's save, so ZZZPSTools can't tell if any characters are missing from it. It's as it was.", try b.card());
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(usize, 0), try b.backups());
    try testing.expectEqualSlices(u8, before, try unlock.saveOf(b.world, 668));

    // An empty list is written only after the kick.
    try b.unlockWith("{\"uid\":\"669\",\"all\":true}");
    try testing.expectEqualStrings(comptime kicksOf("669"), try b.commands());
    try testing.expectEqual(@as(usize, 6), (try b.save(669)).characters.len);
    try testing.expectEqual(@as(usize, 1), try b.backups());
}

test "an unlock whose kick is refused changes nothing" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: Bench = undefined;
    try b.init(&.{try characterscreen.usualSave(a)});
    defer b.deinit();
    const before = try unlock.saveOf(b.world, 666);
    // What `zig build ctl` prints with no server running.
    b.ctl.refusal = "error: receive failed: PortUnreachable\n";

    try b.unlockWith("{\"uid\":\"666\",\"ids\":[1271]}");
    try testing.expectEqualStrings("kick-player 666", try b.commands());
    try testing.expectEqualStrings("The game server isn't answering, so nothing was changed. Are the servers still running?", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    try b.unlockWith("{\"uid\":\"666\",\"all\":true}");
    try testing.expectEqualStrings("{\"screen\":\"character\",\"ok\":false}", try b.changed());
    try testing.expectEqual(@as(usize, 0), try b.backups());
    try testing.expectEqualSlices(u8, before, try unlock.saveOf(b.world, 666));
}
