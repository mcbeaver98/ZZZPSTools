//! Loadout's changes (its design, 7), through the Change lane: Create makes one disc or all six, and **Put on**
//! puts the W-Engine and the discs on a character. Put on asks the server first, which works while they play.
//! For someone who isn't logged in it changes their save instead, with a backup, and so it does on a server
//! without the command, after a kick. No window code.

const std = @import("std");
const ctl = @import("../ctl.zig");
const events_mod = @import("../events.zig");
const items_mod = @import("../items.zig");
const names_mod = @import("../names.zig");
const puton = @import("../puton.zig");
const savefile = @import("../savefile.zig");
const sourcetable = @import("../sourcetable.zig");
const unlock = @import("../unlock.zig");
const actions = @import("characteractions.zig");
const changeparts = @import("changeparts.zig");
const changes = @import("changes.zig");
const characterscreen = @import("characterscreen.zig");
const discform = @import("discform.zig");
const discscreen = @import("discscreen.zig");
const loadoutform = @import("loadoutform.zig");
const loadoutscreen = @import("loadoutscreen.zig");
const wenginescreen = @import("wenginescreen.zig");

// ---- Create ----

/// Create on the Change lane: `createArgs`'s JSON.
pub const create_change: changes.Change = .{ .label = "Loadout", .screen = "loadout", .run = &createRun };

/// What the page sent, once its shape and numbers are checked; the change checks the picks, which need names.
const Shape = struct { uid: std.json.Value, which: u32 = 0, form: loadoutform.Form };

/// {"uid","form"}, with "which" for Create: 0 (all six) or a disc's number. Anything else is error.NotUnderstood.
fn shapeOf(a: std.mem.Allocator, args: std.json.Value, with_which: bool) !Shape {
    if (args != .object or args.object.count() != @as(usize, if (with_which) 3 else 2)) return error.NotUnderstood;
    const which = if (with_which) try changeparts.numberArg(args.object.get("which")) else 0;
    if (which > 6) return error.NotUnderstood;
    const form = try loadoutform.parse(a, args.object.get("form") orelse return error.NotUnderstood);
    try loadoutform.validNumbers(form);
    return .{ .uid = args.object.get("uid") orelse return error.NotUnderstood, .which = which, .form = form };
}

/// What `loadout.create` passes to the lane, from what the page sent: {"uid": the box's text, "which",
/// "form"} becomes the same with the UID as a number. Anything off the form is error.NotUnderstood; then a box
/// holding no UID is error.NoUid.
pub fn createArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const shape = try shapeOf(a, args, true);
    const uid = try changeparts.uidArg(shape.uid);
    return std.json.Stringify.valueAlloc(a, .{ .uid = uid, .which = shape.which, .form = shape.form }, .{});
}

/// "Discs 1 to 3", "Discs 5 and 6" or "Disc 6", or the same with a small d, in `buffer`.
fn discsText(buffer: []u8, first: usize, last: usize, small: bool) []const u8 {
    const word: []const u8 = if (small) "disc" else "Disc";
    const text = if (first == last)
        std.fmt.bufPrint(buffer, "{s} {d}", .{ word, first })
    else if (last == first + 1)
        std.fmt.bufPrint(buffer, "{s}s {d} and {d}", .{ word, first, last })
    else
        std.fmt.bufPrint(buffer, "{s}s {d} to {d}", .{ word, first, last });
    return text catch buffer[0..0];
}

/// Says, as a warning, which discs exist after a stop at disc `created + 1` (`created` is 1 to 5),
/// which don't, and why: `outcome` is what the server answered, or null for an error of Windows's,
/// whose own words the lane adds after this. It allocates nothing, so it can't fail when it matters
/// most; `say` cuts a very long reason (the server's last lines) and never the sentence before it.
fn sayStopped(events: events_mod.Events, created: usize, uid: u32, outcome: ?ctl.Outcome) void {
    var done_buffer: [32]u8 = undefined;
    var rest_buffer: [32]u8 = undefined;
    var sentence_buffer: [256]u8 = undefined;
    const left = 6 - created;
    const sentence = std.fmt.bufPrint(&sentence_buffer, "{s} {s} created for UID {d}, but {s} {s}: use Create on {s}, so none is added twice.", .{
        discsText(&done_buffer, 1, created, false),
        if (created == 1) "was" else "were",
        uid,
        discsText(&rest_buffer, created + 1, 6, true),
        if (left == 1) "wasn't" else "weren't",
        if (left == 1) "it" else "each of those",
    }) catch sentence_buffer[0..0];
    const why = outcome orelse return events.say(.warning, "{s}", .{sentence});
    switch (why) {
        .ok => unreachable,
        .no_server => events.say(.warning, "{s} The game server stopped answering.", .{sentence}),
        .not_logged_in => events.say(.warning, "{s} UID {d} isn't logged in any more.", .{ sentence, uid }),
        .rejected => events.say(.warning, "{s} The server rejected disc {d}.", .{ sentence, created + 1 }),
        .full => events.say(.warning, "{s} UID {d} already has as many as the server allows.", .{ sentence, uid }),
        .unsupported => events.say(.warning, "{s} This server version doesn't have that command.", .{sentence}),
        .failed => |text| events.say(.warning, "{s} The command failed:\n{s}", .{ sentence, text }),
    }
}

/// Checks the form again, then sends one `create-equip` per disc in order, and stops at the first refusal. A
/// set picked must be in the build's list (else error.NotUnderstood; a loaded disc's own is the server's to
/// judge), and every disc to send must be ready (else the why is said as a warning and nothing is sent). Every
/// command is built before the first is sent, so once a disc exists only `changes.send` can fail. A refusal
/// before any disc was created is `ctl.explain`; after some were, the card says which exist and which don't. An
/// error Windows gives part-way says the same, then its own words. The player is kept once the server took a disc.
fn createRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const shape = try shapeOf(a, args, true);
    const uid = try changeparts.numberArg(shape.uid);
    const form = shape.form;
    const names = ctx.names;
    try loadoutform.validate(a, names, form);
    const first: usize = if (shape.which == 0) 0 else shape.which - 1;
    const last: usize = if (shape.which == 0) 6 else shape.which;

    const tables = try items_mod.load(a, ctx.io, try ctx.layout.serverCode(a, ctx.io, ctx.selection), names);
    const listed = try discscreen.setIdsIn(a, tables);
    for (first..last) |i| {
        const set = loadoutform.setOf(form, i) orelse continue;
        if (form.own[i] != set and std.mem.indexOfScalar(u32, listed, set) == null) return error.NotUnderstood;
    }
    const waits = if (shape.which == 0) try loadoutscreen.allWhy(a, names, form) else try loadoutscreen.discWhy(a, names, form, first);
    if (waits) |text| return ctx.events.say(.warning, "{s}", .{text});

    var commands: [6][]const []const u8 = undefined;
    for (first..last) |i| {
        const slot: u32 = @intCast(i + 1);
        const ready = (try discform.check(a, names, slot, form.discs[i], true)).ready;
        commands[i] = try ctl.createEquip(a, uid, ctl.discId(loadoutform.setOf(form, i).?, slot), form.level, ready.main, ready.substats);
    }

    var created: usize = 0;
    // Whatever ends this, an error included, the server took these.
    defer if (created > 0) changes.remember(ctx, uid);
    for (first..last) |i| {
        const outcome = changes.send(ctx, commands[i]) catch |err| {
            if (created > 0) sayStopped(ctx.events, created, uid, null);
            return err;
        };
        if (outcome != .ok) {
            if (created == 0) return ctl.explain(ctx.events, outcome, uid);
            return sayStopped(ctx.events, created, uid, outcome);
        }
        created += 1;
    }
    if (shape.which == 0) {
        ctx.events.say(.success, "Created all six discs for UID {d}.", .{uid});
    } else {
        ctx.events.say(.success, "Created disc {d} for UID {d}.", .{ shape.which, uid });
    }
}

// ---- Put on ----

/// Put on, on the Change lane: `putArgs`'s JSON.
pub const put_change: changes.Change = .{ .label = "Loadout", .screen = "loadout", .run = &putRun };

/// What `loadout.puton` passes to the lane: {"uid": the box's text, "form"} with the UID as a number, refused as
/// `createArgs` is.
pub fn putArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const shape = try shapeOf(a, args, false);
    const uid = try changeparts.uidArg(shape.uid);
    return std.json.Stringify.valueAlloc(a, .{ .uid = uid, .form = shape.form }, .{});
}

const not_told_text = "{s} has it on now, but the game couldn't be told. Log in again to see it.";

/// The loadout file, in the ZZZPSTools folder while the command runs.
const file_name = "loadout-put.json";

/// Checks everything again on the save as it is now, then has the server put it on. When it says they aren't
/// logged in, or doesn't have the command, it goes into their save (`putInSave`). What was put on is kept in
/// `PutOn` until the save has it.
fn putRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const shape = try shapeOf(a, args, false);
    const uid = try changeparts.numberArg(shape.uid);
    const form = shape.form;
    const names = ctx.names;
    try loadoutform.validate(a, names, form);

    const tables = try items_mod.load(a, ctx.io, try ctx.layout.serverCode(a, ctx.io, ctx.selection), names);
    const here: loadoutform.Here = .{
        .a = a,
        .names = names,
        // Only picking a character and loading need them.
        .tables = null,
        .saved = try characterscreen.savedIn(a, ctx.io, ctx.layout, tables, uid),
        .sent = ctx.sent,
        .put_on = ctx.put_on,
    };
    const server: puton.Server = .{
        .strict = sourcetable.of(ctx.selection.source).strict_loadout,
        .w_engines = try wenginescreen.idsIn(a, tables),
        .disc_sets = try discscreen.setIdsIn(a, tables),
    };
    if (try loadoutscreen.putWhy(here, form, server)) |why| return ctx.events.say(.warning, "{s}", .{why});

    // `putWhy` had all of these.
    const id = form.who.?;
    const name = try characterscreen.nameIn(a, names, id);
    const save = here.saved.found.save;
    const on = (try loadoutform.onNow(here, id)).?;
    const want = (try loadoutform.wantedOf(a, names, form)).ready;
    const needs = puton.needsOf(save, id, on, want);
    const after = try puton.afterwards(a, save, on, want, needs);

    const text = try puton.file(a, names, save, id, on, want, needs, server);
    const said = try sendFile(ctx, uid, text);
    switch (said.outcome) {
        .ok => {},
        .not_logged_in => return putInSave(ctx, uid, id, name, want, .{ .text = text, .after = after }),
        .unsupported => return putInSave(ctx, uid, id, name, want, null),
        else => return ctl.explain(ctx.events, said.outcome, uid),
    }
    changes.remember(ctx, uid);
    try ctx.put_on.put(uid, id, after, ctx.system.unixNow());
    const answer = puton.answerOf(said.text) orelse return ctx.events.say(.success, "{s} has it on now.", .{name});
    if (answer.reconnect) return ctx.events.say(.warning, not_told_text, .{name});
    const all = needs.count();
    ctx.events.say(.success, "{s} has it on now: {s}.", .{ name, try countsText(a, answer.new, answer.spare, (all.new + all.spare + all.on) -| (answer.new + answer.spare)) });
}

/// Writes the loadout file, has the server read it, and deletes it whatever happened.
fn sendFile(ctx: changes.Context, uid: u32, text: []const u8) !ctl.Said {
    const a = ctx.allocator;
    var root = try std.Io.Dir.cwd().openDir(ctx.io, ctx.layout.root, .{});
    defer root.close(ctx.io);
    defer root.deleteFile(ctx.io, file_name) catch |err| ctx.events.note("{s} not deleted: {s}", .{ file_name, @errorName(err) });
    try root.writeFile(ctx.io, .{ .sub_path = file_name, .data = text });
    // The command runs in the server's folder, so it needs the whole path.
    const path = try std.fs.path.join(a, &.{ ctx.layout.root, file_name });
    const whole = if (std.fs.path.isAbsolute(path)) path else try std.fs.path.resolveAlloc(a, &.{ try std.process.currentPathAlloc(ctx.io, a), path });
    return changes.sendSaying(ctx, try ctl.applyLoadout(a, uid, whole));
}

/// "2 new, 1 from the inventory, 4 unchanged", without those that are 0.
fn countsText(a: std.mem.Allocator, new: u32, spare: u32, unchanged: u32) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for ([_]struct { u32, []const u8 }{ .{ new, "new" }, .{ spare, "from the inventory" }, .{ unchanged, "unchanged" } }) |one| {
        if (one[0] > 0) try parts.append(a, try std.fmt.allocPrint(a, "{d} {s}", .{ one[0], one[1] }));
    }
    return std.mem.join(a, ", ", parts.items);
}

/// The loadout file a server found nobody for, and what they have on once it's taken.
const Asked = struct { text: []const u8, after: puton.Gear };

/// The other way: says why it's this one, and changes their save.
///
/// `asked` is null for a server without the command: they're kicked, and it goes in until it stays
/// (`putAfterKick`). Any other server has just said that nobody by that UID is in the game, so there's nobody to
/// kick, and it has written whatever it had of them before it answered. It's asked again once the save is changed:
/// someone who logged in meanwhile got the save from before it, which the server would write back over this one, so
/// they get it in the game.
fn putInSave(ctx: changes.Context, uid: u32, id: u32, name: []const u8, want: puton.Gear, asked: ?Asked) !void {
    const events = ctx.events;
    if (asked != null) {
        events.say(.info, "UID {d} isn't logged in, so it goes into the save file.", .{uid});
    } else {
        events.say(.info, "This server version can't put gear on while you play, so it goes into the save file. That kicks you from the game.", .{});
    }
    const tried = if (asked != null) putOnce(ctx, uid, id, name, want) else putAfterKick(ctx, uid, id, name, want);
    const put = (tried catch |err| switch (err) {
        error.NeverSettled => return events.say(.warning, "UID {d}'s save is still being written, so nothing was put on. Try again in a moment.", .{uid}),
        else => return err,
    }) orelse return events.say(.success, "{s} has all of this on already.", .{name});
    changes.remember(ctx, uid);
    const counts = try countsText(ctx.allocator, put.count.new, put.count.spare, put.count.on);
    if (asked) |first| {
        // The save has it by now, so a command that can't be started changes nothing.
        const said: ctl.Said = sendFile(ctx, uid, first.text) catch |err| blk: {
            events.note("not asked again: {s}", .{@errorName(err)});
            break :blk .{ .outcome = .no_server };
        };
        switch (said.outcome) {
            .not_logged_in, .no_server, .unsupported => {},
            .ok => {
                try ctx.put_on.put(uid, id, first.after, ctx.system.unixNow());
                const answer = puton.answerOf(said.text);
                if (answer != null and answer.?.reconnect) return events.say(.warning, not_told_text, .{name});
                return events.say(.success, "{s} has it on now: {s}.", .{ name, counts });
            },
            else => return ctl.explain(events, said.outcome, uid),
        }
    }
    events.say(.success, "{s} has it on in UID {d}'s save: {s}. Log in to see it. The save before this is in backups\\{s}.", .{ name, uid, counts, put.backup });
}

/// What went into a save, and the backup of the save from right before that.
const Put = struct { count: puton.Needs.Count, backup: []const u8 };

/// Changes the save as it is. Null when they have all of it on already. Errors as `withOn`'s.
fn putOnce(ctx: changes.Context, uid: u32, id: u32, name: []const u8, want: puton.Gear) !?Put {
    const edit = actions.unlockContext(ctx);
    const edited = (try withOn(ctx, uid, id, name, want, try unlock.readSave(edit, uid))) orelse return null;
    return .{ .count = edited.needs.count(), .backup = try unlock.replaceSave(edit, uid, edited.bytes) };
}

/// `putOnce` after a kick, which has the server write their save, until it stays (`unlock.AfterKick`).
fn putAfterKick(ctx: changes.Context, uid: u32, id: u32, name: []const u8, want: puton.Gear) !?Put {
    var saves: unlock.AfterKick = .{ .ctx = actions.unlockContext(ctx), .runner = ctx.runner, .uid = uid };
    var count: puton.Needs.Count = .{};
    while (try withOn(ctx, uid, id, name, want, try saves.next())) |edited| {
        try saves.write(edited.bytes);
        count = edited.needs.count();
    }
    return .{ .count = count, .backup = saves.backup orelse return null };
}

/// The save `on_disk` with `want` on character `id`, which reads back in memory as the same characters with all of
/// it on; null when they have it on already. One that can't take it is said, and is error.Reported. One that isn't
/// whole is error.NeverSettled, unsaid.
fn withOn(ctx: changes.Context, uid: u32, id: u32, name: []const u8, want: puton.Gear, on_disk: unlock.Read) !?puton.Edited {
    const events = ctx.events;
    const found = switch (on_disk) {
        .found => |found| found,
        .no_save => {
            events.say(.warning, characterscreen.no_save_text, .{uid});
            return error.Reported;
        },
        .unreadable => |err| {
            events.note("save not read: {s}", .{@errorName(err)});
            return error.NeverSettled;
        },
    };
    const edited = puton.inSave(ctx.allocator, found.bytes, id, want) catch |err| switch (err) {
        error.NotInSave => {
            events.say(.warning, characterscreen.locked_text, .{ name, uid });
            return error.Reported;
        },
        error.InventoryFull => {
            ctl.explain(events, .full, uid);
            return error.Reported;
        },
        error.Malformed => return error.NeverSettled,
        error.OutOfMemory => return err,
    };
    const count = edited.needs.count();
    if (count.new + count.spare == 0) return null;
    if (!try wears(ctx.allocator, found.save, edited.bytes, id, want)) return error.LoadoutNotRight;
    return edited;
}

/// Whether the changed save reads, holds the same characters as `before`, and has `want` on character `id`.
fn wears(a: std.mem.Allocator, before: savefile.Save, bytes: []const u8, id: u32, want: puton.Gear) !bool {
    const save = savefile.parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return false,
    };
    if (save.characters.len != before.characters.len) return false;
    for (save.characters, before.characters) |now, was| if (now.id != was.id) return false;
    const count = puton.needsOf(save, id, try puton.wornBy(a, save, save.character(id) orelse return false), want).count();
    return count.new + count.spare == 0;
}

// ---- tests ----

const catalog = @import("../catalog.zig");
const layout_mod = @import("../layout.zig");
const testing = std.testing;
const parsed = characterscreen.parsed;
const get = characterscreen.get;

/// The six discs for sets 328 and 317 at level 15, with the three main stats chosen.
const ready_form =
    \\{"four":328,"two":317,"level":15,"discs":[{},{},{},{"main":{"pick":"20103"}},{"main":{"pick":"11102"}},{"main":{"pick":"11102"}}]}
;

/// A bench on `source` with the disc tests' sets in its world, and `save` as UID 666's.
fn benchOn(b: *actions.Bench, save: []const u8, source: catalog.Source) !void {
    try b.initOn(&.{save}, source);
    errdefer b.deinit();
    const a = b.arena.allocator();
    const code = try (layout_mod.Layout{ .root = b.world.root }).serverCode(a, testing.io, (try b.world.state()).active.?.selection);
    const table = try std.fs.path.join(a, &.{ code, "assets", "filecfg", "EquipmentSuitTemplateTb.zon" });
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = table, .data = test_sets });
    try b.world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/gameinfo.json", .data = discscreen.test_info });
}

const test_sets =
    \\.{ .{ .id = 40000 }, .{ .id = 34300 }, .{ .id = 31700 }, .{ .id = 32800 } }
;

fn bench(b: *actions.Bench) !void {
    // The save is written into the world, so it can go once `init` has it.
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    try benchOn(b, try characterscreen.usualSave(scratch.allocator()), .battlestats);
}

/// Sends `page_args` the way the window does: through `createArgs`, then the lane.
fn create(b: *actions.Bench, page_args: []const u8) !void {
    const a = b.arena.allocator();
    try b.send(create_change, try createArgs(a, try parsed(a, page_args)));
}

fn createWith(b: *actions.Bench, uid: []const u8, which: u32, form_json: []const u8) !void {
    const a = b.arena.allocator();
    try create(b, try std.fmt.allocPrint(a, "{{\"uid\":\"{s}\",\"which\":{d},\"form\":{s}}}", .{ uid, which, form_json }));
}

fn commandList(b: *actions.Bench) []const []const u8 {
    return b.ctl.commands.items;
}

test "Create all six sends them in order" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();

    try createWith(&b, "666", 0, ready_form);
    const sent = commandList(&b);
    try testing.expectEqual(@as(usize, 6), sent.len);
    const ids = [_][]const u8{ "32841", "32842", "32843", "32844", "31745", "31746" };
    for (sent, ids) |command, id| {
        const start = try std.fmt.allocPrint(b.arena.allocator(), "create-equip 666 {s} 15 5 ", .{id});
        try testing.expect(std.mem.startsWith(u8, command, start));
    }
    try testing.expectEqualStrings("create-equip 666 32841 15 5 11103 550 0", sent[0]);
    try testing.expectEqualStrings("create-equip 666 32844 15 5 20103 600 0", sent[3]);
    // One line for the lot.
    try actions.expectShown(try b.shown(), "Created all six discs for UID 666.");
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "Created disc") == null);
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));

    // The level goes to all six, and the substats with it.
    try createWith(&b, "666", 0,
        \\{"four":343,"two":400,"level":3,"discs":[{"subs":[{"pick":"21103","rolls":2}]},{},{},{"main":{"pick":"20103"}},{"main":{"pick":"11102"}},{"main":{"pick":"11102"}}]}
    );
    const more = commandList(&b);
    try testing.expectEqual(@as(usize, 12), more.len);
    try testing.expectEqualStrings("create-equip 666 34341 3 5 11103 550 0 21103 480 2", more[6]);
    try testing.expect(std.mem.startsWith(u8, more[11], "create-equip 666 40046 3 5 "));
}

test "Create sends only that disc" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();

    // Disc 5, while disc 6 has no main stat yet.
    try createWith(&b, "666", 5, "{\"four\":328,\"two\":317,\"discs\":[{},{},{},{},{\"main\":{\"pick\":\"11102\"}}]}");
    const sent = commandList(&b);
    try testing.expectEqual(@as(usize, 1), sent.len);
    try testing.expect(std.mem.startsWith(u8, sent[0], "create-equip 666 31745 15 5 11102 "));
    try actions.expectShown(try b.shown(), "Created disc 5 for UID 666.");
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);

    // Disc 2 needs only the 4-piece set, whatever the other half holds, and a UID with spaces goes.
    try createWith(&b, " 666 ", 2, "{\"four\":328,\"two\":500,\"discs\":[{},{},{\"subs\":[{\"pick\":\"custom\"}]}]}");
    try testing.expectEqualStrings("create-equip 666 32842 15 5 12103 79 0", commandList(&b)[1]);
    try actions.expectShown(try b.shown(), "Created disc 2 for UID 666.");
}

/// Runs "Create all six" on a fresh bench where `refusal` starts after `ok_first` commands; the card
/// the player gets must be `card`, and the player is kept when `kept`.
fn expectStopped(ok_first: usize, refusal: []const u8, card: []const u8, kept: bool) !void {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    b.ctl.refusal = refusal;
    b.ctl.ok_first = ok_first;
    try createWith(&b, "666", 0, ready_form);
    try testing.expectEqual(ok_first + 1, commandList(&b).len);
    try testing.expectEqualStrings(card, try b.card());
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "Created all six") == null);
    try testing.expectEqual(if (kept) @as(?u32, 666) else null, (try b.world.state()).answers.last_uid);
}

const no_space = "\x1b[31merror\x1b[0m: error: no_space_left (12)\n";
const not_here = ", but discs 4 to 6 weren't: use Create on each of those, so none is added twice. ";

test "Create all six stops at a refusal and says which discs exist" {
    try expectStopped(3, actions.no_entry, "Discs 1 to 3 were created for UID 666" ++ not_here ++ "UID 666 isn't logged in any more.", true);
    try expectStopped(1, actions.no_entry, "Disc 1 was created for UID 666, but discs 2 to 6 weren't: use Create on each of those, so none is added twice. UID 666 isn't logged in any more.", true);
    try expectStopped(2, actions.no_entry, "Discs 1 and 2 were created for UID 666, but discs 3 to 6 weren't: use Create on each of those, so none is added twice. UID 666 isn't logged in any more.", true);
    try expectStopped(4, actions.no_entry, "Discs 1 to 4 were created for UID 666, but discs 5 and 6 weren't: use Create on each of those, so none is added twice. UID 666 isn't logged in any more.", true);
    try expectStopped(5, actions.no_entry, "Discs 1 to 5 were created for UID 666, but disc 6 wasn't: use Create on it, so none is added twice. UID 666 isn't logged in any more.", true);
    try expectStopped(3, no_space, "Discs 1 to 3 were created for UID 666" ++ not_here ++ "UID 666 already has as many as the server allows.", true);
    // The other reasons.
    try expectStopped(3, "error: invalid_parameter\n", "Discs 1 to 3 were created for UID 666" ++ not_here ++ "The server rejected disc 4.", true);
    try expectStopped(3, "error: invalid action provided\n", "Discs 1 to 3 were created for UID 666" ++ not_here ++ "This server version doesn't have that command.", true);
    try expectStopped(3, "error: PortUnreachable\n", "Discs 1 to 3 were created for UID 666" ++ not_here ++ "The game server stopped answering.", true);
    try expectStopped(3, "something odd happened\n", "Discs 1 to 3 were created for UID 666" ++ not_here ++ "The command failed:\nsomething odd happened", true);
    // Nothing created: ctl.explain's own words, and nothing about discs that exist.
    try expectStopped(0, actions.no_entry, "UID 666 isn't logged in, so nothing was changed. Log in to the game first.", false);
    try expectStopped(0, no_space, "UID 666 already has as many as the server allows, so nothing was added.", false);
}

/// What the player is told for an error Windows gives that the server didn't answer.
const windows_words = "Windows ran out of memory. Close other programs and try again.";

test "Create all six when Windows can't start a command part-way" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    b.ctl.breaks_after = 2;
    try createWith(&b, "666", 0, ready_form);
    try testing.expectEqual(@as(usize, 2), commandList(&b).len);
    const first = "Discs 1 and 2 were created for UID 666, but discs 3 to 6 weren't: use Create on each of those, so none is added twice. ";
    // The error's own words follow, and the player is kept.
    try testing.expectEqualStrings(first ++ windows_words, try b.card());
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);

    // Before the first one: only the error's words.
    var c: actions.Bench = undefined;
    try bench(&c);
    defer c.deinit();
    c.ctl.breaks_after = 0;
    try createWith(&c, "666", 0, ready_form);
    try testing.expectEqual(@as(usize, 0), commandList(&c).len);
    try testing.expectEqualStrings(windows_words, try c.card());
    try testing.expectEqual(@as(?u32, null), (try c.world.state()).answers.last_uid);

    // One disc on its own: no sentence about the others either.
    var d: actions.Bench = undefined;
    try bench(&d);
    defer d.deinit();
    d.ctl.breaks_after = 0;
    try createWith(&d, "666", 3, ready_form);
    try testing.expectEqualStrings(windows_words, try d.card());
}

test "an allocation that fails after a disc exists still says which exist" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    const a = b.arena.allocator();
    var root = try std.Io.Dir.cwd().openDir(testing.io, b.world.root, .{});
    defer root.close(testing.io);
    const names = try names_mod.saved(a, testing.io, root);
    const selection = (try b.world.state()).active.?.selection;
    var sent_log = changes.Sent.init(testing.allocator, testing.io);
    defer sent_log.deinit();
    var put_on_log = changes.PutOn.init(testing.allocator, testing.io);
    defer put_on_log.deinit();
    const args = try parsed(a, try createArgs(a, try parsed(a, "{\"uid\":\"666\",\"which\":0,\"form\":" ++ ready_form ++ "}")));

    // Fail the n-th allocation of the change, for each n, after the discs before it were created.
    var stops: usize = 0;
    var n: usize = 0;
    while (n < 3000) : (n += 1) {
        var failing = std.testing.FailingAllocator.init(a, .{ .fail_index = n });
        var recorder = events_mod.Recorder.init(testing.allocator, &.{});
        defer recorder.deinit();
        b.ctl.commands.clearRetainingCapacity();
        const ctx: changes.Context = .{
            .allocator = failing.allocator(),
            .io = testing.io,
            .layout = .{ .root = b.world.root },
            .runner = b.ctl.runner(),
            .system = b.system.system(),
            .events = recorder.events(),
            .selection = selection,
            .names = names,
            .sent = &sent_log,
            .put_on = &put_on_log,
            .now = 0,
        };
        createRun(ctx, args) catch {};
        const sent = b.ctl.commands.items.len;
        if (sent >= 1 and sent <= 5) {
            stops += 1;
            if (!recorder.saw("created for UID 666")) {
                std.debug.print("\n== failing allocation {d}: {d} discs sent, the player was told:\n{s}\n", .{ n, sent, recorder.log.written() });
                return error.TestExpectedLine;
            }
        }
        if (!failing.has_induced_failure) break;
    }
    try testing.expect(stops > 0);
}

test "Create takes only what the form offers" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    const a = b.arena.allocator();

    // The shape, which and the level and set numbers are refused before the UID is looked at.
    const not_understood = [_][]const u8{
        "{\"uid\":\"666\",\"which\":7,\"form\":{}}",
        "{\"uid\":\"666\",\"which\":-1,\"form\":{}}",
        "{\"uid\":\"666\",\"which\":\"1\",\"form\":{}}",
        "{\"uid\":\"666\",\"form\":{}}",
        "{\"uid\":\"666\",\"which\":0}",
        "{\"which\":0,\"form\":{}}",
        "{\"uid\":\"666\",\"which\":0,\"form\":{\"level\":16}}",
        "{\"uid\":\"666\",\"which\":0,\"form\":{\"four\":99}}",
        "{\"uid\":\"666\",\"which\":0,\"form\":{\"two\":655}}",
        "{\"uid\":\"666\",\"which\":0,\"form\":{\"slot\":1}}",
        "{\"uid\":\"666\",\"which\":0,\"form\":{},\"extra\":1}",
        "{\"uid\":666,\"which\":0,\"form\":{}}",
        "{\"uid\":\"\",\"which\":7,\"form\":{}}",
        "[1]",
    };
    for (not_understood) |text| try testing.expectError(error.NotUnderstood, createArgs(a, try parsed(a, text)));
    try testing.expectError(error.NoUid, createArgs(a, try parsed(a, "{\"uid\":\"\",\"which\":0,\"form\":{}}")));
    const edge = try createArgs(a, try parsed(a, "{\"uid\":\" 666 \",\"which\":6,\"form\":{\"four\":100,\"two\":654,\"level\":0}}"));
    try testing.expect(std.mem.startsWith(u8, edge, "{\"uid\":666,\"which\":6,\"form\":{\"who\":null,\"engine\":null,\"four\":100,\"two\":654,"));

    // What the lists don't offer reaches the change, which refuses it again and sends nothing.
    const off_list = [_][]const u8{
        // A set the build lacks, for all six, the 4-piece half and the 2-piece half.
        "{\"uid\":\"666\",\"which\":0,\"form\":{\"four\":500,\"two\":317}}",
        "{\"uid\":\"666\",\"which\":3,\"form\":{\"four\":500,\"two\":317}}",
        "{\"uid\":\"666\",\"which\":6,\"form\":{\"four\":328,\"two\":500,\"discs\":[{},{},{},{},{},{\"main\":{\"pick\":\"11102\"}}]}}",
        // A value no list offers, on a disc that isn't the one sent.
        "{\"uid\":\"666\",\"which\":1,\"form\":{\"four\":328,\"discs\":[{},{},{},{},{},{\"subs\":[{\"pick\":\"31503\"}]}]}}",
        "{\"uid\":\"666\",\"which\":1,\"form\":{\"four\":328,\"discs\":[{},{},{},{\"main\":{\"pick\":\"99999\"}}]}}",
        "{\"uid\":\"666\",\"which\":1,\"form\":{\"four\":328,\"discs\":[{},{},{},{\"main\":{\"pick\":\"020103\"}}]}}",
        "{\"uid\":\"666\",\"which\":1,\"form\":{\"four\":328,\"discs\":[{\"subs\":[{\"pick\":\"21103\",\"rolls\":0}]}]}}",
        "{\"uid\":\"666\",\"which\":1,\"form\":{\"four\":328,\"discs\":[{},{},{},{},{\"subs\":[{\"pick\":\"21103\",\"rolls\":7}]}]}}",
        "{\"uid\":\"666\",\"which\":1,\"form\":{\"four\":328,\"discs\":[{\"main\":{\"pick\":\"20103\"}}]}}",
    };
    for (off_list) |text| {
        try create(&b, text);
        try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
    }
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);

    // Not finished: the card says why, and nothing goes.
    try createWith(&b, "666", 0, "{\"four\":328,\"two\":317}");
    try testing.expectEqualStrings("Choose both sets and the main stats for discs 4 to 6 first.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
    try createWith(&b, "666", 4, "{\"four\":328,\"two\":317}");
    try testing.expectEqualStrings("Choose disc 4's main stat first.", try b.card());
    _ = try b.changed();
    try createWith(&b, "666", 5, "{\"four\":328}");
    try testing.expectEqualStrings("Choose the 2-piece set first.", try b.card());
    _ = try b.changed();
    try createWith(&b, "666", 1, "{\"two\":317}");
    try testing.expectEqualStrings("Choose the 4-piece set first.", try b.card());
    _ = try b.changed();
    try createWith(&b, "666", 2, "{\"four\":328,\"discs\":[{},{\"subs\":[{\"pick\":\"custom\",\"id\":\"7\"}]}]}");
    try testing.expectEqualStrings("Disc 2's Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.", try b.card());
    _ = try b.changed();
    try createWith(&b, "666", 0, "{\"four\":328,\"two\":317,\"discs\":[{},{\"subs\":[{\"pick\":\"custom\",\"id\":\"7\"}]},{},{\"main\":{\"pick\":\"20103\"}},{\"main\":{\"pick\":\"11102\"}},{\"main\":{\"pick\":\"11102\"}}]}");
    try testing.expectEqualStrings("Disc 2's Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.", try b.card());
    _ = try b.changed();
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);
}

test "Create all six keeps to the TC standard, a disc's own Create doesn't" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    // 14 rolls of Crit DMG, with Crit DMG as disc 4's main stat.
    const line = "\"subs\":[{\"pick\":\"21103\",\"rolls\":6}]";
    const over = "{\"four\":328,\"two\":317,\"discs\":[{" ++ line ++ "},{" ++ line ++ "},{\"subs\":[{\"pick\":\"21103\",\"rolls\":2}]},{\"main\":{\"pick\":\"21103\"}},{\"main\":{\"pick\":\"11102\"}},{\"main\":{\"pick\":\"11102\"}}]";
    try createWith(&b, "666", 0, over ++ "}");
    try testing.expectEqualStrings("Crit DMG has 14 rolls and the most is 12. Take 2 off.", try b.card());
    try testing.expectEqualStrings("", try b.commands());
    try createWith(&b, "666", 1, over ++ "}");
    try testing.expectEqual(@as(usize, 1), commandList(&b).len);
    try createWith(&b, "666", 0, over ++ ",\"standard\":false}");
    try testing.expectEqual(@as(usize, 7), commandList(&b).len);
}

test "Create makes a loaded disc with its own set" {
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    // Disc 3's own set, while its box has none; and one of another build, which the server then refuses.
    try createWith(&b, "666", 3, "{\"own\":[null,null,343,null,null,null]}");
    try testing.expectEqualStrings("create-equip 666 34343 15 5 13103 46 0", commandList(&b)[0]);
    b.ctl.refusal = "error: invalid value for id\n";
    try createWith(&b, "666", 3, "{\"own\":[null,null,500,null,null,null]}");
    try testing.expectEqualStrings("The server rejected this value, so nothing was changed.", try b.card());
}

// ---- Put on's tests ----

/// What `loadout.form` gives for UID 666 after `acts`, starting from `before` (a form's JSON, or null).
fn formAfter(b: *actions.Bench, before: []const u8, acts: []const u8) !std.json.Value {
    const a = b.arena.allocator();
    const args = try parsed(a, try std.fmt.allocPrint(a, "{{\"uid\":\"666\",\"form\":{s},\"acts\":{s}}}", .{ before, acts }));
    var look = characterscreen.lookAt(b.world, &b.lane);
    look.allocator = a;
    return parsed(a, try loadoutscreen.form(look, args));
}

fn textOf(b: *actions.Bench, value: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(b.arena.allocator(), value, .{});
}

/// Soldier 11's gear with one roll moved from disc 3's Crit DMG to disc 2's HP%: two new discs.
fn movedForm(b: *actions.Bench) ![]const u8 {
    return textOf(b, get(try formAfter(b, "null", "[{\"do\":\"who\",\"id\":1041},{\"do\":\"less\",\"key\":21103},{\"do\":\"more\",\"key\":11102}]"), "form"));
}

fn putOn(b: *actions.Bench, uid: []const u8, form_json: []const u8) !void {
    const a = b.arena.allocator();
    try b.send(put_change, try putArgs(a, try parsed(a, try std.fmt.allocPrint(a, "{{\"uid\":\"{s}\",\"form\":{s}}}", .{ uid, form_json }))));
}

/// Reads the loadout file while the command runs, as the server's program does.
const Reader = struct {
    b: *actions.Bench,
    path: []const u8 = "",
    text: []const u8 = "",

    fn hook(self: *Reader) @TypeOf(@as(@import("../testing.zig").FakeCtl, .{ .allocator = undefined }).on_command) {
        return .{ .context = self, .call = &call };
    }

    fn call(context: *anyopaque) anyerror!void {
        const self: *Reader = @ptrCast(@alignCast(context));
        const argv = self.b.ctl.last_argv;
        if (!std.mem.eql(u8, argv[argv.len - 4], "loadout")) return;
        // The change's own memory goes when it ends.
        const a = self.b.arena.allocator();
        self.path = try a.dupe(u8, argv[argv.len - 1]);
        self.text = try std.Io.Dir.cwd().readFileAlloc(testing.io, self.path, a, .limited(1 << 20));
    }
};

/// The server while nobody by that UID is in the game: `loadout apply` finds no one the first `away` times. After
/// that it answers `then`, or puts it on.
const Away = struct {
    b: *actions.Bench,
    away: usize,
    then: ?[]const u8 = null,
    /// What the save holds once it has answered the first time.
    leaves: ?[]const u8 = null,
    reader: Reader,
    /// Each file it was given.
    texts: [2][]const u8 = @splat(""),
    asked: usize = 0,

    fn init(b: *actions.Bench, away: usize) Away {
        return .{ .b = b, .away = away, .reader = .{ .b = b } };
    }

    fn hook(self: *Away) @TypeOf(@as(@import("../testing.zig").FakeCtl, .{ .allocator = undefined }).on_command) {
        return .{ .context = self, .call = &call };
    }

    fn call(context: *anyopaque) anyerror!void {
        const self: *Away = @ptrCast(@alignCast(context));
        const argv = self.b.ctl.last_argv;
        // There's nobody to kick.
        if (!std.mem.eql(u8, argv[argv.len - 4], "loadout")) return error.UnexpectedCommand;
        try Reader.call(&self.reader);
        self.texts[self.asked] = self.reader.text;
        self.asked += 1;
        self.b.ctl.refusal = if (self.asked <= self.away) actions.no_entry else self.then;
        if (self.leaves) |bytes| if (self.asked == 1) try writeSave(self.b, bytes);
    }
};

fn writeSave(b: *actions.Bench, bytes: []const u8) !void {
    try b.world.tmp.dir.writeFile(testing.io, .{ .sub_path = try characterscreen.savePathIn(b.world, 666), .data = bytes });
}

/// What `zig build ctl` prints on a server without `loadout`.
const no_command = "\x1b[31merror\x1b[0m: invalid action provided; consider reading the source to find out what's accepted.\n";

/// Soldier 11 with what `form_json` asks for, in `save`: as the save edit makes it.
fn withForm(b: *actions.Bench, save: []const u8, form_json: []const u8) ![]const u8 {
    const a = b.arena.allocator();
    const want = (try loadoutform.wantedOf(a, try names_mod.parse(a, names_mod.built_in), try loadoutform.parse(a, try parsed(a, form_json)))).ready;
    return (try puton.inSave(a, save, 1041, want)).bytes;
}

fn expectNoFile(b: *actions.Bench) !void {
    try testing.expectError(error.FileNotFound, b.world.tmp.dir.statFile(testing.io, "ZZZPSTools/loadout-put.json", .{}));
}

const kaysan_answer = "Applied for player 666\nAgent 1041\n  Disc 1 (34341) unchanged\n  Disc 2 (34342) created\n  Disc 3 (34343) created\n  Disc 4 (34344) unchanged\n  Disc 5 (32845) unchanged\n  Disc 6 (32846) unchanged\n";

test "Put on, while they're logged in" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    var b: actions.Bench = undefined;
    try benchOn(&b, saved, .kaysanrooms);
    defer b.deinit();
    var reader: Reader = .{ .b = &b };
    b.ctl.on_command = reader.hook();
    b.ctl.printed = kaysan_answer;

    const form_json = try movedForm(&b);
    try putOn(&b, " 666 ", form_json);
    // One command, with the whole path of a file that's there while it runs, and gone after.
    try testing.expectEqual(@as(usize, 1), commandList(&b).len);
    try testing.expect(std.mem.startsWith(u8, commandList(&b)[0], "loadout apply 666 "));
    try testing.expect(std.fs.path.isAbsolute(reader.path) and std.mem.endsWith(u8, reader.path, "ZZZPSTools\\loadout-put.json"));
    try expectNoFile(&b);
    try testing.expect(std.mem.startsWith(u8, reader.text, "{\"avatars\":[{\"avatar_id\":1041,\"weapon\":{\"id\":14164,\"level\":60,\"star\":5,\"refine\":1},\"drive_discs\":[{\"slot\":1,\"id\":34341,"));
    try testing.expect(std.mem.indexOf(u8, reader.text, "{\"key\":11102,\"base_value\":300,\"add_value\":3}") != null);
    // Disc 5 as the server has it, its line with 0 rolls too.
    const five = "{\"slot\":5,\"id\":32845,\"level\":15,\"star\":5,\"properties\":[{\"key\":23103,\"base_value\":600,\"add_value\":0},{\"key\":21103,\"base_value\":480,\"add_value\":0}]}";
    try testing.expect(std.mem.indexOf(u8, reader.text, five) != null);

    try actions.expectShown(try b.shown(), "Soldier 11 has it on now: 2 new, 5 unchanged.");
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);
    // The server saves them itself: nothing here touched the save.
    try testing.expectEqualSlices(u8, saved, try unlock.saveOf(b.world, 666));
    try testing.expectEqual(@as(usize, 0), try b.backups());

    // The save doesn't have it yet, but the screen knows, and there's nothing to do again.
    const after = try formAfter(&b, form_json, "[]");
    try testing.expectEqualStrings("Soldier 11 has all of this on already.", get(get(after, "put"), "why").string);
    for (get(after, "discs").array.items) |disc| try testing.expect(get(disc, "mark") == .null);
    try putOn(&b, "666", form_json);
    try testing.expectEqualStrings("Soldier 11 has all of this on already.", try b.card());
    try testing.expectEqual(@as(usize, 1), commandList(&b).len);

    // Another roll moved: what stays is still sent exactly as the server has it.
    try putOn(&b, "666", try textOf(&b, get(try formAfter(&b, form_json, "[{\"do\":\"less\",\"key\":20103}]"), "form")));
    try testing.expectEqual(@as(usize, 2), commandList(&b).len);
    try testing.expect(std.mem.indexOf(u8, reader.text, five) != null);
}

test "what the server says it did is what's said" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    const cases = [_]struct { []const u8, []const u8, ?[]const u8 }{
        .{ "Applied: 1 Agent(s).\nDrive Discs: 4 kept, 1 reused from the inventory, 1 new.\nW-Engines: 0 kept, 0 reused from the inventory, 0 new.\n", "Soldier 11 has it on now: 1 new, 1 from the inventory, 5 unchanged.", null },
        .{ "Applied: 1 Agent(s).\nDrive Discs: 6 kept, 0 reused from the inventory, 0 new.\nW-Engines: 0 kept, 0 reused from the inventory, 0 new.\n", "Soldier 11 has it on now: 7 unchanged.", null },
        // Words from a newer server: it went through, and that's all that's known.
        .{ "All good.\n", "Soldier 11 has it on now.", null },
        .{ "Applied but client sync failed. Reconnect to refresh equipment for player 666\nAgent 1041\n  Disc 2 (34342) created\n", "Soldier 11 has it on now, but the game couldn't be told. Log in again to see it.", "Soldier 11 has it on now, but the game couldn't be told. Log in again to see it." },
    };
    for (cases) |case| {
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .battlestats);
        defer b.deinit();
        b.ctl.printed = case[0];
        const form_json = try movedForm(&b);
        try putOn(&b, "666", form_json);
        try actions.expectShown(try b.shown(), case[1]);
        if (case[2]) |card| try testing.expectEqualStrings(card, try b.card());
        // Either way it's on.
        try testing.expectEqualStrings("Soldier 11 has all of this on already.", get(get(try formAfter(&b, form_json, "[]"), "put"), "why").string);
        try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);
    }
}

test "the W-Engine shown is put on when the save is behind the game" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    var b: actions.Bench = undefined;
    try benchOn(&b, saved, .battlestats);
    defer b.deinit();
    var reader: Reader = .{ .b = &b };
    b.ctl.on_command = reader.hook();
    // Battle-stats writes the save only when they leave, and in the game Soldier 11 has another W-Engine on by now.
    b.ctl.printed = "Applied: 1 Agent(s).\nDrive Discs: 4 kept, 0 reused from the inventory, 2 new.\nW-Engines: 0 kept, 1 reused from the inventory, 0 new.\n";
    try putOn(&b, "666", try movedForm(&b));
    try testing.expect(std.mem.indexOf(u8, reader.text, "\"weapon\":{\"id\":14164,\"level\":60,\"star\":5,\"refine\":1}") != null);
    try actions.expectShown(try b.shown(), "Soldier 11 has it on now: 2 new, 1 from the inventory, 4 unchanged.");
}

test "someone who logs in while it goes into the save" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    const in_save = "Soldier 11 has it on in UID 666's save: 2 new, 5 unchanged. Log in to see it. The save before this is in backups\\USD_666-2026-09-28_19-15-17.bin.";
    const cases = [_]struct { then: ?[]const u8, printed: []const u8 = kaysan_answer, says: []const u8, ok: bool = true }{
        // The server read the old save when they logged in, and would write that back over the new one. Asked
        // again, it puts it on in the game.
        .{ .then = null, .says = "Soldier 11 has it on now: 2 new, 5 unchanged." },
        .{ .then = null, .printed = "Applied but client sync failed. Reconnect to refresh equipment for player 666\nAgent 1041\n", .says = "Soldier 11 has it on now, but the game couldn't be told. Log in again to see it.", .ok = false },
        // It has stopped meanwhile: the save is what counts.
        .{ .then = "error: receive failed: PortUnreachable\n", .says = in_save },
        // They're in the game, and it won't have it.
        .{ .then = "\x1b[31merror\x1b[0m: error: invalid_parameter (0)\n", .says = "The server rejected this value, so nothing was changed.", .ok = false },
    };
    for (cases) |case| {
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .kaysanrooms);
        defer b.deinit();
        const form_json = try movedForm(&b);
        var away: Away = .init(&b, 1);
        away.then = case.then;
        b.ctl.on_command = away.hook();
        b.ctl.printed = case.printed;
        try putOn(&b, "666", form_json);
        try testing.expectEqual(@as(usize, 2), commandList(&b).len);
        // The same file again: the server has what the first one was made for.
        try testing.expect(away.texts[0].len > 0);
        try testing.expectEqualStrings(away.texts[0], away.texts[1]);
        try expectNoFile(&b);
        const shown = try b.shown();
        try actions.expectShown(shown, "UID 666 isn't logged in, so it goes into the save file.");
        try actions.expectShown(shown, case.says);
        try testing.expectEqual(std.mem.eql(u8, case.says, in_save), std.mem.indexOf(u8, shown, "in UID 666's save") != null);
        try testing.expectEqualStrings(if (case.ok) "{\"screen\":\"loadout\",\"ok\":true}" else "{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
        try testing.expectEqual(@as(usize, 1), try b.backups());
    }
    {
        // Windows can't start the second one: the save has it, and that's what is said.
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .kaysanrooms);
        defer b.deinit();
        const form_json = try movedForm(&b);
        var away: Away = .init(&b, 1);
        b.ctl.on_command = away.hook();
        b.ctl.breaks_after = 1;
        try putOn(&b, "666", form_json);
        try actions.expectShown(try b.shown(), in_save);
        try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":true}", try b.changed());
        try expectNoFile(&b);
    }
}

test "Put on for someone who isn't logged in" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    var b: actions.Bench = undefined;
    try benchOn(&b, saved, .battlestats);
    defer b.deinit();
    const a = b.arena.allocator();
    const form_json = try movedForm(&b);
    // The server knows nobody by that UID, so their save is whole and there's nobody to kick. Once the save is
    // written it's asked again, and still knows nobody.
    var away: Away = .init(&b, 2);
    b.ctl.on_command = away.hook();
    try putOn(&b, "666", form_json);
    try testing.expectEqual(@as(usize, 2), commandList(&b).len);
    for (commandList(&b)) |command| try testing.expect(std.mem.startsWith(u8, command, "loadout apply 666 "));
    try expectNoFile(&b);
    const shown = try b.shown();
    try actions.expectShown(shown, "UID 666 isn't logged in, so it goes into the save file.");
    try actions.expectShown(shown, "Soldier 11 has it on in UID 666's save: 2 new, 5 unchanged. Log in to see it. The save before this is in backups\\USD_666-2026-09-28_19-15-17.bin.");
    try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);

    // Exactly what the save edit makes, and the old save whole in backups\.
    try testing.expectEqualSlices(u8, try withForm(&b, saved, form_json), try unlock.saveOf(b.world, 666));
    try testing.expectEqual(@as(usize, 1), try b.backups());
    try testing.expectEqualSlices(u8, saved, try b.world.tmp.dir.readFileAlloc(testing.io, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin", a, .limited(1 << 20)));
    try testing.expectEqualStrings("Soldier 11 has all of this on already.", get(get(try formAfter(&b, form_json, "[]"), "put"), "why").string);
}

test "an older server kicks first" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    var b: actions.Bench = undefined;
    try benchOn(&b, saved, .battlestats);
    defer b.deinit();
    const a = b.arena.allocator();
    // They're in the game: the kick has the server write a newer save, with one more disc, number 9.
    var vivian: puton.Gear = .{};
    vivian.discs[0] = .{ .id = 34341, .level = 15, .lines = &.{.{ .key = 11103, .base = 550 }} };
    const newer = (try puton.inSave(a, saved, 1331, vivian)).bytes;
    const form_json = try movedForm(&b);
    var server: unlock.GameServer = .{ .world = b.world, .ctl = &b.ctl, .playing = newer };
    b.ctl.on_command = server.hook();
    b.ctl.refusal = no_command;
    b.ctl.refusals = 1;
    try putOn(&b, "666", form_json);
    try server.leave();
    // The kick and a second one for nobody, then both again to see that it stayed.
    try testing.expectEqualStrings("kick-player 666 | kick-player 1 | kick-player 666 | kick-player 1", try std.mem.join(a, " | ", commandList(&b)[1..]));
    try actions.expectShown(try b.shown(), "This server version can't put gear on while you play, so it goes into the save file. That kicks you from the game.");
    try actions.expectShown(try b.shown(), "Soldier 11 has it on in UID 666's save: 2 new, 5 unchanged.");
    // The save the kick wrote is the one changed: disc 9 is still there, and the new ones come after it.
    const save = try b.save(666);
    try testing.expectEqual(@as(usize, 11), save.discs.len);
    try testing.expectEqual(@as(u32, 0x20009), save.character(1331).?.equipment_uids[0]);
    try testing.expectEqualSlices(u32, &.{ 0x20001, 0x2000a, 0x2000b, 0x20004, 0x20005, 0x20006 }, save.character(1041).?.equipment_uids);
    try testing.expectEqualSlices(u8, newer, try b.world.tmp.dir.readFileAlloc(testing.io, "ZZZPSTools/backups/USD_666-2026-09-28_19-15-17.bin", a, .limited(1 << 20)));
}

test "someone who logs in while an older server's save is changed keeps what was put on" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    // The first command is the one it doesn't have. They're back in right after a kick for nobody: once, twice, once
    // it's in the save, and every time.
    const cases = [_]struct { logins: []const usize, stays: bool, backups: usize }{
        .{ .logins = &.{3}, .stays = true, .backups = 2 },
        .{ .logins = &.{ 3, 5 }, .stays = true, .backups = 3 },
        .{ .logins = &.{4}, .stays = true, .backups = 1 },
        .{ .logins = &.{ 3, 5, 7 }, .stays = false, .backups = 3 },
    };
    for (cases) |case| {
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .battlestats);
        defer b.deinit();
        const form_json = try movedForm(&b);
        var server: unlock.GameServer = .{ .world = b.world, .ctl = &b.ctl, .playing = saved, .logins = case.logins };
        b.ctl.on_command = server.hook();
        b.ctl.refusal = no_command;
        b.ctl.refusals = 1;
        try putOn(&b, "666", form_json);
        try server.leave();
        try testing.expectEqualSlices(u8, if (case.stays) try withForm(&b, saved, form_json) else saved, try unlock.saveOf(b.world, 666));
        try testing.expectEqual(case.backups, try b.backups());
        const shown = try b.shown();
        try testing.expectEqual(@as(usize, @intFromBool(case.stays)), std.mem.count(u8, shown, "Soldier 11 has it on in UID 666's save: 2 new, 5 unchanged."));
        if (!case.stays) try testing.expectEqualStrings(still_written, try b.card());
        try testing.expectEqualStrings(if (case.stays) "{\"screen\":\"loadout\",\"ok\":true}" else "{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
        try testing.expectEqual(if (case.stays) @as(?u32, 666) else null, (try b.world.state()).answers.last_uid);
    }
}

const still_written = "UID 666's save is still being written, so nothing was put on. Try again in a moment.";

test "a save that can't take it stays as it is" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const s = scratch.allocator();
    const saved = try puton.gearedSave(s);
    var full_bag = try puton.geared(s);
    var many: std.ArrayList(savefile.DiscIn) = .empty;
    try many.appendSlice(s, full_bag.discs);
    while (many.items.len < puton.most_discs) try many.append(s, .{ .uid = @intCast(many.items.len + 1), .id = 31741, .lines = &.{.{ 11103, 550, 0 }} });
    full_bag.discs = many.items;
    // What's in it once the server has answered (nobody is in the game), or once the kick has it written (an older one).
    const cases = [_]struct { []const u8, []const u8 }{
        .{ saved[0 .. saved.len / 2], still_written },
        .{ try savefile.made(s, full_bag), "UID 666 already has as many as the server allows, so nothing was added." },
        .{ try savefile.sample(s, .{ .characters = &.{1011} }), "Soldier 11 isn't in UID 666's save yet, so the game shows them as locked." },
    };
    for (cases) |case| for ([_]bool{ false, true }) |older| {
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .battlestats);
        defer b.deinit();
        const form_json = try movedForm(&b);
        var away: Away = .init(&b, 1);
        away.leaves = case[0];
        var server: unlock.GameServer = .{ .world = b.world, .ctl = &b.ctl, .playing = case[0] };
        if (older) {
            b.ctl.on_command = server.hook();
            b.ctl.refusal = no_command;
            b.ctl.refusals = 1;
        } else b.ctl.on_command = away.hook();
        try putOn(&b, "666", form_json);
        try testing.expectEqualStrings(case[1], try b.card());
        try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
        try testing.expectEqual(@as(usize, if (older) 3 else 1), commandList(&b).len);
        try testing.expectEqual(@as(usize, 0), try b.backups());
        try testing.expectEqualSlices(u8, case[0], try unlock.saveOf(b.world, 666));
        try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);
    };
    {
        // The save the kick wrote has all of it on already.
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .battlestats);
        defer b.deinit();
        const form_json = try movedForm(&b);
        const on = try withForm(&b, saved, form_json);
        var server: unlock.GameServer = .{ .world = b.world, .ctl = &b.ctl, .playing = on };
        b.ctl.on_command = server.hook();
        b.ctl.refusal = no_command;
        b.ctl.refusals = 1;
        try putOn(&b, "666", form_json);
        try actions.expectShown(try b.shown(), "Soldier 11 has all of this on already.");
        try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":true}", try b.changed());
        try testing.expectEqual(@as(usize, 0), try b.backups());
        try testing.expectEqualSlices(u8, on, try unlock.saveOf(b.world, 666));
    }
    {
        // An older server that stops before the kick.
        var b: actions.Bench = undefined;
        try benchOn(&b, saved, .battlestats);
        defer b.deinit();
        const form_json = try movedForm(&b);
        var server: unlock.GameServer = .{ .world = b.world, .ctl = &b.ctl, .stops_after = 1 };
        b.ctl.on_command = server.hook();
        b.ctl.refusal = no_command;
        try putOn(&b, "666", form_json);
        try testing.expectEqualStrings("The game server isn't answering, so nothing was changed. Are the servers still running?", try b.card());
        try testing.expectEqualSlices(u8, saved, try unlock.saveOf(b.world, 666));
        try testing.expectEqual(@as(usize, 0), try b.backups());
    }
}

test "Put on's refusals" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const saved = try puton.gearedSave(scratch.allocator());
    var b: actions.Bench = undefined;
    try benchOn(&b, saved, .kaysanrooms);
    defer b.deinit();
    const a = b.arena.allocator();
    const loaded = try loadoutform.parse(a, get(try formAfter(&b, "null", "[{\"do\":\"who\",\"id\":1041}]"), "form"));

    var nobody = loaded;
    nobody.who = null;
    var over = loaded;
    over.discs[3].main.pick = "21103";
    var no_main = loaded;
    no_main.discs[4].main = .{};
    var custom = loaded;
    custom.discs[4].subs[0] = .{ .pick = discform.custom, .id = "777", .value = "5" };
    var gone = loaded;
    gone.who = 1991;
    var newer = loaded;
    newer.engine = .{ .id = 14999 };
    const cases = [_]struct { loadoutform.Form, []const u8 }{
        .{ nobody, "Choose a character first." },
        .{ over, "Crit DMG has 14 rolls and the most is 12. Take 2 off." },
        .{ no_main, "Choose both sets and the main stats for discs 4 to 6 first." },
        .{ custom, "This server won't put on a Custom… stat, or a disc with the same substat twice. Create the discs instead, and put them on in the game." },
        .{ loaded, "Soldier 11 has all of this on already." },
        .{ gone, "Character 1991 isn't in UID 666's save yet, so the game shows them as locked." },
        .{ newer, "This server version doesn't have W-Engine 14999. Choose another W-Engine." },
    };
    for (cases) |case| {
        try putOn(&b, "666", try std.json.Stringify.valueAlloc(a, case[0], .{}));
        try testing.expectEqualStrings(case[1], try b.card());
        try testing.expectEqualStrings("{\"screen\":\"loadout\",\"ok\":false}", try b.changed());
    }
    // Another player, with no save here.
    try putOn(&b, "667", try std.json.Stringify.valueAlloc(a, loaded, .{}));
    try testing.expectEqualStrings("UID 667 has no save on this server yet. Log in to the game, then Kick to save.", try b.card());
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);

    for ([_][]const u8{ "{\"uid\":\"666\"}", "{\"form\":{}}", "{\"uid\":666,\"form\":{}}", "{\"uid\":\"666\",\"form\":{\"level\":16}}", "{\"uid\":\"666\",\"form\":{\"engine\":{\"id\":5}}}", "{\"uid\":\"666\",\"form\":{},\"which\":0}", "[1]" }) |bad| {
        try testing.expectError(error.NotUnderstood, putArgs(a, try parsed(a, bad)));
    }
    try testing.expectError(error.NoUid, putArgs(a, try parsed(a, "{\"uid\":\"\",\"form\":{}}")));

    // Windows can't start the command: its own words, and the file is gone all the same.
    b.ctl.broken = true;
    try putOn(&b, "666", try movedForm(&b));
    _ = try b.changed();
    try testing.expectEqualStrings(windows_words, try b.card());
    try expectNoFile(&b);
}
