//! The W-Engine screen's engine side (gui-design spec 8): `wengine.view` gives the grid with its
//! search and chips, the ID box's answer, the Player UID line and the right panel (the one picked
//! and the form to add it), and Add sends one `create-weapon` through the Change lane. No window
//! code, and the view writes nothing.

const std = @import("std");
const ctl = @import("../ctl.zig");
const gameinfo = @import("../gameinfo.zig");
const items_mod = @import("../items.zig");
const names_mod = @import("../names.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const changes = @import("changes.zig");
const worker = @import("worker.zig");

// ---- the form ----

/// The add form's rows, in the panel's order. The page sends each by its `key`.
pub const rows = [_]changeparts.FormRow{
    .{ .key = "level", .label = "Level", .kind = .step, .min = 1, .max = 60, .start = 60 },
    .{ .key = "modification", .label = "Modification", .kind = .seg, .min = 1, .max = 5, .start = 5 },
    .{ .key = "phase", .label = "Phase", .kind = .seg, .min = 1, .max = 5, .start = 1 },
};

// ---- the words (Appendix A) ----

const no_match_text = "No W-Engine matches.";
const no_list_text = "This build's W-Engines couldn't be read. You can still open one by its ID.";
const panel_note = "Adds a new copy to the player. It doesn't change one they already have, so you can add as many as you like.";
const add_button = "Add to player";
const added_text = "Added {s} to UID {d}.";

// ---- the reply ----

const Chips = struct { specialty: []const changeparts.ChipOut, rarity: []const changeparts.ChipOut };
const Refused = struct { refused: []const u8 };
const Panel = struct {
    id: u32,
    pic: battlecard.Pic,
    name: []const u8,
    facts: []const u8,
    rows: []const changeparts.FormRow,
    note: []const u8,
    button: []const u8,
};
const Reply = struct {
    uid: changeparts.UidOut,
    no_uid: ?[]const u8,
    chips: Chips,
    tiles: []const changeparts.Tile,
    empty: ?[]const u8,
    by_id: ?Refused,
    panel: ?Panel,
};

/// The `wengine.view` look. Args: {"uid": the box's text, "q": the search, "specialty", "rarity": a
/// chip's value or null, "selected": an ID or null, "by_id": the ID box's text or null} (an
/// "attribute" is accepted and ignored; a "selected" that is neither listed nor in W-Engine range
/// is error.NotUnderstood); anything missing takes its default. Reply: {"uid":{"name",
/// "note"},"no_uid":text|null,"chips":{"specialty","rarity":[{"value","label","icon","on"}]},
/// "tiles":[{"id","pic","sub","locked","hover"}],"empty":text|null,"by_id":{"refused"}|null,
/// "panel":null|{"id","pic","name","facts","rows":[{"key","label","kind","min","max","start"}],
/// "note","button"}}. error.NotSetUp with nothing set up; bad shapes error.NotUnderstood.
pub fn view(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const want = try changeparts.wantOf(args);
    var build = try changeparts.Build.open(look);
    defer build.close();

    const listed = try gridIds(a, build);
    var tiles: std.ArrayList(changeparts.Tile) = .empty;
    for (listed) |id| if (try matches(build, id, want)) try tiles.append(a, try tileOf(build, id));

    var reply: Reply = .{
        .uid = try changeparts.uidOut(build, want.uid),
        .no_uid = if (changeparts.parseUid(want.uid) == null) changeparts.no_uid_text else null,
        .chips = .{
            .specialty = try changeparts.chipsOf(build, changeparts.specialty_chips, want.specialty, false),
            .rarity = try changeparts.chipsOf(build, changeparts.w_engine_rarity_chips, want.rarity, false),
        },
        .tiles = tiles.items,
        .empty = if (tiles.items.len > 0) null else if (listed.len == 0) no_list_text else no_match_text,
        .by_id = null,
        .panel = null,
    };

    // The page only keeps a W-Engine picked that is listed or in range; any other has no Add that could work.
    if (want.selected) |id| {
        if (std.mem.indexOfScalar(u32, listed, id) == null and !changeparts.inRange(.w_engine, id)) return error.NotUnderstood;
    }
    var picked: ?u32 = want.selected;
    if (want.by_id) |text| switch (try changeparts.byId(a, .w_engine, text, listed)) {
        .listed, .opened => |id| picked = id,
        .refused => |why| reply.by_id = .{ .refused = why },
    };
    if (picked == null and tiles.items.len > 0) picked = tiles.items[0].id;
    if (picked) |id| reply.panel = try panelOf(build, id, std.mem.indexOfScalar(u32, listed, id) == null);
    return std.json.Stringify.valueAlloc(a, reply, .{});
}

/// Every W-Engine the build lists, each ID once, lowest first.
pub fn gridIds(a: std.mem.Allocator, build: changeparts.Build) ![]const u32 {
    return idsIn(a, build.tables);
}

/// The W-Engines the server's `tables` have, lowest ID first.
pub fn idsIn(a: std.mem.Allocator, tables: items_mod.Lists) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (tables.w_engines) |item| {
        if (std.mem.indexOfScalar(u32, out.items, item.id) == null) try out.append(a, item.id);
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.items;
}

fn keyOf(a: std.mem.Allocator, id: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{id});
}

/// A W-Engine's name as the screen shows it: the saved names (freshened from the game info), else
/// "W-Engine {id}".
pub fn nameIn(a: std.mem.Allocator, names: names_mod.Names, id: u32) ![]const u8 {
    return names.wEngine(id) orelse try std.fmt.allocPrint(a, "W-Engine {d}", .{id});
}

/// The search (inside the name, any case) and each chip picked; a chip needs the game info's fact.
fn matches(build: changeparts.Build, id: u32, want: changeparts.Want) !bool {
    const a = build.look.allocator;
    if (!try changeparts.nameHas(a, try nameIn(a, build.names, id), want.q)) return false;
    const engine = build.info.w_engines.map.get(try keyOf(a, id)) orelse gameinfo.WEngine{};
    return changeparts.same(want.specialty, engine.specialty) and changeparts.same(want.rarity, engine.rarity);
}

fn tileOf(build: changeparts.Build, id: u32) !changeparts.Tile {
    const name = try nameIn(build.look.allocator, build.names, id);
    return .{ .id = id, .pic = battlecard.pic(build.words, .w_engine, id, name), .sub = null, .locked = false, .hover = name };
}

/// "Attack · S-rank", from what the game info knows.
fn factsOf(build: changeparts.Build, id: u32) ![]const u8 {
    const a = build.look.allocator;
    const engine = build.info.w_engines.map.get(try keyOf(a, id)) orelse return "";
    return changeparts.factsLine(a, &.{engine.specialty}, engine.rarity);
}

/// The right panel for `id`; `by_id` when it isn't in the grid (a letter tile, and no facts).
fn panelOf(build: changeparts.Build, id: u32, by_id: bool) !Panel {
    const name = try nameIn(build.look.allocator, build.names, id);
    var pic = battlecard.pic(build.words, .w_engine, id, name);
    if (by_id) pic.picture = null;
    return .{
        .id = id,
        .pic = pic,
        .name = name,
        .facts = if (by_id) changeparts.by_id_text else try factsOf(build, id),
        .rows = &rows,
        .note = panel_note,
        .button = add_button,
    };
}

// ---- Add ----

/// Add on the Change lane: `addArgs`'s JSON.
pub const add_change: changes.Change = .{ .label = "W-Engine", .screen = "wengine", .run = &addRun };

/// What the page sent, once its shape, the ID and every row are checked.
const Shape = struct { uid: std.json.Value, id: u32, level: u32, modification: u32, phase: u32 };

/// {"uid","id","level","modification","phase"} and nothing else: the ID in W-Engine range
/// (`changeparts.inRange`) and each row inside its limits, else error.NotUnderstood.
fn shapeOf(args: std.json.Value) !Shape {
    if (args != .object or args.object.count() != 5) return error.NotUnderstood;
    const id = try changeparts.numberArg(args.object.get("id"));
    if (!changeparts.inRange(.w_engine, id)) return error.NotUnderstood;
    var values: [rows.len]u32 = undefined;
    for (rows, &values) |row, *value| {
        value.* = try changeparts.numberArg(args.object.get(row.key));
        if (value.* < row.min or value.* > row.max) return error.NotUnderstood;
    }
    return .{
        .uid = args.object.get("uid") orelse return error.NotUnderstood,
        .id = id,
        .level = values[0],
        .modification = values[1],
        .phase = values[2],
    };
}

/// What `wengine.add` passes to the lane, from what the page sent: {"uid": the box's text, "id",
/// "level", "modification", "phase"} becomes the same with the UID as a number. Anything off the
/// form is error.NotUnderstood; then a box holding no UID is error.NoUid.
pub fn addArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const shape = try shapeOf(args);
    const uid = try changeparts.uidArg(shape.uid);
    return std.json.Stringify.valueAlloc(a, .{ .uid = uid, .id = shape.id, .level = shape.level, .modification = shape.modification, .phase = shape.phase }, .{});
}

/// Checks the form again, then sends one `create-weapon`. A refusal is `ctl.explain` (the card). The
/// server creates the W-Engine at once, so it's said as added, and the player is kept.
fn addRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const shape = try shapeOf(args);
    const uid = try changeparts.numberArg(shape.uid);
    const name = try nameIn(a, ctx.names, shape.id);

    const outcome = try changes.send(ctx, try ctl.createWeapon(a, uid, shape.id, shape.level, shape.modification, shape.phase));
    if (outcome != .ok) return ctl.explain(ctx.events, outcome, uid);
    ctx.events.say(.success, added_text, .{ name, uid });
    changes.remember(ctx, uid);
}

// ---- tests ----

const layout_mod = @import("../layout.zig");
const actions = @import("characteractions.zig");
const characterscreen = @import("characterscreen.zig");
const World = @import("../setup.zig").World;
const testing = std.testing;
const parsed = characterscreen.parsed;
const get = characterscreen.get;

/// The build's W-Engines, in no order, with 12001 twice. 14999 has no name.
const test_table =
    \\.{
    \\    .{ .item_id = 14164, .weapon_name = "Weapon_S_1641" },
    \\    .{ .item_id = 12001, .weapon_name = "Weapon_B_1" },
    \\    .{ .item_id = 14999, .weapon_name = "Weapon_X_9" },
    \\    .{ .item_id = 13022, .weapon_name = "Weapon_A_2" },
    \\    .{ .item_id = 14160, .weapon_name = "Weapon_A_3" },
    \\    .{ .item_id = 12001, .weapon_name = "Weapon_B_1" },
    \\}
;

const test_info =
    \\{"format":1,"version":"9.9","read_at":1,
    \\ "w_engines":{
    \\  "14164":{"name":"Plume of Rebirth","specialty":"Attack","rarity":"S"},
    \\  "12001":{"name":"[Lunar] Pleniluna","specialty":"Attack","rarity":"B"},
    \\  "13022":{"name":"Candlelit Scheme","specialty":"Support","rarity":"A"},
    \\  "14160":{"name":"Dragonfire Mirage","specialty":"Attack","rarity":"A"}}}
;

fn tablePath(a: std.mem.Allocator, world: *World) ![]const u8 {
    const selection = (try world.state()).active.?.selection;
    const source = try (layout_mod.Layout{ .root = world.root }).serverSource(a, testing.io, selection);
    return std.fs.path.join(a, &.{ source, "assets", "filecfg", "WeaponTemplateTb.zon" });
}

/// A world with the made-up table and game info, and one account (UID 666).
fn withEngines(a: std.mem.Allocator) !*World {
    const world = try characterscreen.withCharacters(a, &.{try characterscreen.usualSave(a)});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try tablePath(a, world), .data = test_table });
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/gameinfo.json", .data = test_info });
    return world;
}

fn viewOf(world: *World, args: []const u8) !std.json.Value {
    const a = world.allocator;
    return parsed(a, try view(characterscreen.lookAt(world, &changes.idle_for_tests), try parsed(a, args)));
}

fn tileIds(a: std.mem.Allocator, got: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (get(got, "tiles").array.items) |t| try out.print(a, "{d} ", .{get(t, "id").integer});
    return out.items;
}

test "the grid is the build's W-Engines, lowest ID first, with B in the chips" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withEngines(a);
    defer world.deinit();

    const got = try viewOf(world, "{\"uid\":\"666\"}");
    // 12001 is listed twice and shown once.
    try testing.expectEqualStrings("12001 13022 14160 14164 14999 ", try tileIds(a, got));
    const tiles = get(got, "tiles").array.items;
    const want_names = [_][]const u8{ "[Lunar] Pleniluna", "Candlelit Scheme", "Dragonfire Mirage", "Plume of Rebirth", "W-Engine 14999" };
    for (tiles, want_names) |tile, name| {
        try testing.expectEqualStrings(name, get(get(tile, "pic"), "name").string);
        try testing.expectEqualStrings(name, get(tile, "hover").string);
        try testing.expect(get(tile, "sub") == .null);
        try testing.expect(!get(tile, "locked").bool);
    }
    try testing.expect(get(get(tiles[4], "pic"), "picture") == .null);
    try testing.expect(get(got, "empty") == .null);
    try testing.expect(get(got, "by_id") == .null);
    try testing.expect(get(got, "no_uid") == .null);
    try testing.expectEqualStrings("tester", get(get(got, "uid"), "name").string);
    const chips = get(got, "chips");
    try testing.expectEqual(@as(usize, 7), get(chips, "specialty").array.items.len);
    const rarity = get(chips, "rarity").array.items;
    try testing.expectEqual(@as(usize, 3), rarity.len);
    try testing.expectEqualStrings("B", get(rarity[2], "value").string);
    try testing.expect(chips.object.get("attribute") == null);

    // An attribute chip is accepted and ignored.
    try testing.expectEqualStrings("12001 13022 14160 14164 14999 ", try tileIds(a, try viewOf(world, "{\"uid\":\"666\",\"attribute\":\"Fire\"}")));
    // No UID typed: the line says so.
    try testing.expectEqualStrings("Type the player's UID first.", get(try viewOf(world, "{}"), "no_uid").string);
    // What the page sends is read strictly.
    try testing.expectError(error.NotUnderstood, view(characterscreen.lookAt(world, &changes.idle_for_tests), try parsed(a, "{\"q\":1}")));
    try testing.expectError(error.NotUnderstood, view(characterscreen.lookAt(world, &changes.idle_for_tests), try parsed(a, "{\"loudest\":true}")));
}

test "search, specialty and rarity filter together, and nothing left says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withEngines(a);
    defer world.deinit();

    try testing.expectEqualStrings("13022 ", try tileIds(a, try viewOf(world, "{\"q\":\"SCHEME\"}")));
    try testing.expectEqualStrings("12001 14160 14164 ", try tileIds(a, try viewOf(world, "{\"specialty\":\"Attack\"}")));
    const attack_a = try viewOf(world, "{\"specialty\":\"Attack\",\"rarity\":\"A\"}");
    try testing.expectEqualStrings("14160 ", try tileIds(a, attack_a));
    try testing.expect(get(get(get(attack_a, "chips"), "rarity").array.items[1], "on").bool);
    try testing.expect(get(get(get(attack_a, "chips"), "specialty").array.items[0], "on").bool);
    try testing.expectEqualStrings("12001 ", try tileIds(a, try viewOf(world, "{\"specialty\":\"Attack\",\"rarity\":\"B\",\"q\":\"luna\"}")));
    // One the game info knows nothing about never matches a chip, but the search finds it.
    try testing.expectEqualStrings("14999 ", try tileIds(a, try viewOf(world, "{\"q\":\"14999\"}")));
    try testing.expectEqualStrings("", try tileIds(a, try viewOf(world, "{\"q\":\"14999\",\"rarity\":\"S\"}")));

    const nothing = try viewOf(world, "{\"specialty\":\"Stun\"}");
    try testing.expectEqual(@as(usize, 0), get(nothing, "tiles").array.items.len);
    try testing.expectEqualStrings("No W-Engine matches.", get(nothing, "empty").string);
    try testing.expect(get(nothing, "panel") == .null);
}

test "the panel starts at Level 60, Modification 5 and Phase 1" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withEngines(a);
    defer world.deinit();

    const panel = get(try viewOf(world, "{\"uid\":\"666\",\"selected\":14164}"), "panel");
    try testing.expectEqual(@as(i64, 14164), get(panel, "id").integer);
    try testing.expectEqualStrings("Plume of Rebirth", get(panel, "name").string);
    try testing.expectEqualStrings("Attack \u{b7} S-rank", get(panel, "facts").string);
    try testing.expectEqualStrings("Adds a new copy to the player. It doesn't change one they already have, so you can add as many as you like.", get(panel, "note").string);
    try testing.expectEqualStrings("Add to player", get(panel, "button").string);
    const form = get(panel, "rows").array.items;
    try testing.expectEqual(@as(usize, 3), form.len);
    const want = [_]struct { key: []const u8, label: []const u8, kind: []const u8, min: i64, max: i64, start: i64 }{
        .{ .key = "level", .label = "Level", .kind = "step", .min = 1, .max = 60, .start = 60 },
        .{ .key = "modification", .label = "Modification", .kind = "seg", .min = 1, .max = 5, .start = 5 },
        .{ .key = "phase", .label = "Phase", .kind = "seg", .min = 1, .max = 5, .start = 1 },
    };
    for (form, want) |row, w| {
        try testing.expectEqualStrings(w.key, get(row, "key").string);
        try testing.expectEqualStrings(w.label, get(row, "label").string);
        try testing.expectEqualStrings(w.kind, get(row, "kind").string);
        try testing.expectEqual(w.min, get(row, "min").integer);
        try testing.expectEqual(w.max, get(row, "max").integer);
        try testing.expectEqual(w.start, get(row, "start").integer);
    }
    // Nothing picked: the first tile is shown.
    const first = get(try viewOf(world, "{}"), "panel");
    try testing.expectEqual(@as(i64, 12001), get(first, "id").integer);
    try testing.expectEqualStrings("Attack \u{b7} B-rank", get(first, "facts").string);
}

test "a W-Engine opened by ID" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withEngines(a);
    defer world.deinit();

    // Not in the table: a letter tile, and the by-ID facts.
    const got = try viewOf(world, "{\"by_id\":\"15500\"}");
    try testing.expect(get(got, "by_id") == .null);
    const panel = get(got, "panel");
    try testing.expectEqual(@as(i64, 15500), get(panel, "id").integer);
    try testing.expectEqualStrings("W-Engine 15500", get(panel, "name").string);
    try testing.expect(get(get(panel, "pic"), "picture") == .null);
    try testing.expectEqualStrings("W", get(get(panel, "pic"), "letter").string);
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(panel, "facts").string);
    try testing.expectEqual(@as(usize, 3), get(panel, "rows").array.items.len);
    // A picked ID outside the W-Engine range is refused: the Add form could only be refused.
    for ([_][]const u8{ "5", "1331" }) |id| {
        const text = try std.fmt.allocPrint(a, "{{\"selected\":{s}}}", .{id});
        try testing.expectError(error.NotUnderstood, view(characterscreen.lookAt(world, &changes.idle_for_tests), try parsed(a, text)));
    }
    // The page keeps sending it as the one picked; it isn't added to the grid.
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(get(try viewOf(world, "{\"selected\":15500}"), "panel"), "facts").string);
    try testing.expectEqualStrings("12001 13022 14160 14164 14999 ", try tileIds(a, got));

    // A listed one with no name is a letter tile too, but it is in the list.
    const unnamed = get(try viewOf(world, "{\"by_id\":\"14999\"}"), "panel");
    try testing.expectEqualStrings("W-Engine 14999", get(unnamed, "name").string);
    try testing.expectEqualStrings("", get(unnamed, "facts").string);
    // A listed ID with facts jumps to its tile.
    try testing.expectEqualStrings("Attack \u{b7} A-rank", get(get(try viewOf(world, "{\"by_id\":\" 14160 \"}"), "panel"), "facts").string);

    // Out of range or not a number: refused, and the picked one stays.
    const refused = try viewOf(world, "{\"by_id\":\"1331\",\"selected\":13022}");
    try testing.expectEqualStrings("The active build has no W-Engine with ID 1331.", get(get(refused, "by_id"), "refused").string);
    try testing.expectEqual(@as(i64, 13022), get(get(refused, "panel"), "id").integer);
    try testing.expectEqualStrings("Type the W-Engine ID as a number.", get(get(try viewOf(world, "{\"by_id\":\"x\"}"), "by_id"), "refused").string);
}

test "no game info and no table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withEngines(a);
    defer world.deinit();

    // No gameinfo.json: names come from names.json, the facts are empty, chips find nothing.
    try world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/gameinfo.json");
    const bare = try viewOf(world, "{\"selected\":14164}");
    try testing.expectEqualStrings("12001 13022 14160 14164 14999 ", try tileIds(a, bare));
    const tile = get(bare, "tiles").array.items[3];
    try testing.expectEqualStrings("Plume of Rebirth", get(get(tile, "pic"), "name").string);
    try testing.expectEqualStrings("P", get(get(tile, "pic"), "letter").string);
    try testing.expect(get(get(tile, "pic"), "picture") == .null);
    try testing.expectEqualStrings("", get(get(bare, "panel"), "facts").string);
    try testing.expectEqualStrings("", try tileIds(a, try viewOf(world, "{\"specialty\":\"Attack\"}")));

    // No table either: no tiles, the sentence, no panel; an ID still opens.
    try std.Io.Dir.cwd().deleteFile(testing.io, try tablePath(a, world));
    const none = try viewOf(world, "{}");
    try testing.expectEqual(@as(usize, 0), get(none, "tiles").array.items.len);
    try testing.expectEqualStrings("This build's W-Engines couldn't be read. You can still open one by its ID.", get(none, "empty").string);
    try testing.expect(get(none, "panel") == .null);
    const opened = try viewOf(world, "{\"by_id\":\"14164\"}");
    try testing.expectEqualStrings("Plume of Rebirth", get(get(opened, "panel"), "name").string);
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(get(opened, "panel"), "facts").string);
}

test "nothing set up is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try World.init(a);
    defer fresh.deinit();
    try testing.expectError(error.NotSetUp, view(characterscreen.lookAt(fresh, &changes.idle_for_tests), try parsed(a, "{}")));
}

/// What the page sends for UID 666 with Level 50, Modification 3 and Phase 2 of 14164.
const add_form = "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":3,\"phase\":2}";

/// Sends `page_args` the way the window does: through `addArgs`, then the lane.
fn add(b: *actions.Bench, page_args: []const u8) !void {
    const a = b.arena.allocator();
    try b.send(add_change, try addArgs(a, try parsed(a, page_args)));
}

test "Add sends one W-Engine and says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: actions.Bench = undefined;
    try b.init(&.{try characterscreen.usualSave(arena.allocator())});
    defer b.deinit();

    try add(&b, add_form);
    try testing.expectEqualStrings("create-weapon 666 14164 50 3 2", try b.commands());
    try actions.expectShown(try b.shown(), "Added Plume of Rebirth to UID 666.");
    try testing.expectEqualStrings("{\"screen\":\"wengine\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));

    // A W-Engine with no name is added by its ID, and a new copy goes each time.
    try add(&b, "{\"uid\":\" 666 \",\"id\":14999,\"level\":1,\"modification\":1,\"phase\":5}");
    try testing.expectEqualStrings("create-weapon 666 14164 50 3 2 | create-weapon 666 14999 1 1 5", try b.commands());
    try actions.expectShown(try b.shown(), "Added W-Engine 14999 to UID 666.");
}

test "Add's refusals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: actions.Bench = undefined;
    try b.init(&.{try characterscreen.usualSave(arena.allocator())});
    defer b.deinit();

    b.ctl.refusal = actions.no_entry;
    try add(&b, add_form);
    try testing.expectEqualStrings("UID 666 isn't logged in, so nothing was changed. Log in to the game first.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"wengine\",\"ok\":false}", try b.changed());
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "Added") == null);
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);

    b.ctl.refusal = "\x1b[31merror\x1b[0m: error: no_space_left (12)\n";
    try add(&b, add_form);
    try testing.expectEqualStrings("UID 666 already has as many as the server allows, so nothing was added.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"wengine\",\"ok\":false}", try b.changed());
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "Added") == null);
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);
}

test "Add takes only what the form offers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: actions.Bench = undefined;
    try b.init(&.{try characterscreen.usualSave(arena.allocator())});
    defer b.deinit();
    const a = b.arena.allocator();

    const not_understood = [_][]const u8{
        "{\"uid\":\"666\",\"id\":14164,\"level\":0,\"modification\":3,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":61,\"modification\":3,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":0,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":6,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":3,\"phase\":0}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":3,\"phase\":6}",
        "{\"uid\":\"666\",\"id\":9999,\"level\":50,\"modification\":3,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":20000,\"level\":50,\"modification\":3,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":-1,\"modification\":3,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":\"50\",\"modification\":3,\"phase\":2}",
        "{\"id\":14164,\"level\":50,\"modification\":3,\"phase\":2}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":3}",
        "{\"uid\":\"666\",\"id\":14164,\"level\":50,\"modification\":3,\"phase\":2,\"extra\":1}",
        "{\"uid\":666,\"id\":14164,\"level\":50,\"modification\":3,\"phase\":2}",
        "[1]",
    };
    for (not_understood) |text| try testing.expectError(error.NotUnderstood, addArgs(a, try parsed(a, text)));
    try testing.expectError(error.NoUid, addArgs(a, try parsed(a, "{\"uid\":\"\",\"id\":14164,\"level\":50,\"modification\":3,\"phase\":2}")));
    try testing.expectError(error.NoUid, addArgs(a, try parsed(a, "{\"uid\":\"abc\",\"id\":14164,\"level\":50,\"modification\":3,\"phase\":2}")));
    // A form that's off is NotUnderstood before the UID is looked at.
    try testing.expectError(error.NotUnderstood, addArgs(a, try parsed(a, "{\"uid\":\"\",\"id\":9999,\"level\":50,\"modification\":3,\"phase\":2}")));

    // The edges the form offers go through, with the UID as a number.
    try testing.expectEqualStrings("{\"uid\":666,\"id\":10000,\"level\":1,\"modification\":1,\"phase\":1}", try addArgs(a, try parsed(a, "{\"uid\":\" 666 \",\"id\":10000,\"level\":1,\"modification\":1,\"phase\":1}")));
    try testing.expectEqualStrings("{\"uid\":666,\"id\":19999,\"level\":60,\"modification\":5,\"phase\":5}", try addArgs(a, try parsed(a, "{\"uid\":\"666\",\"id\":19999,\"level\":60,\"modification\":5,\"phase\":5}")));
    // Nothing was sent.
    try testing.expectEqualStrings("", try b.commands());

    // The change checks them again: a value past the form reaching it sends nothing either.
    try b.send(add_change, "{\"uid\":666,\"id\":14164,\"level\":61,\"modification\":3,\"phase\":2}");
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqualStrings("{\"screen\":\"wengine\",\"ok\":false}", try b.changed());
}
