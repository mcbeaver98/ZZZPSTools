//! The Drive disc screen's engine side (gui-design spec 8): `drivedisc.view` gives the disc sets as
//! tiles, the ID box's answer, the Player UID line and the right panel (the set picked, with its
//! bonuses); `drivedisc.form` settles the add form the page sent and gives its lists; Add sends one
//! `create-equip` through the Change lane. No window code, and the view and the form write nothing.

const std = @import("std");
const ctl = @import("../ctl.zig");
const discstats = @import("../discstats.zig");
const gameinfo = @import("../gameinfo.zig");
const items_mod = @import("../items.zig");
const names_mod = @import("../names.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const changes = @import("changes.zig");
const discform = @import("discform.zig");
const worker = @import("worker.zig");

// ---- the words (Appendix A) ----

const no_list_text = "This build's disc sets couldn't be read. You can still open one by its ID.";
const form_note = "A substat can have 1 to 6 rolls. The game shows 0 for more than that.";
const add_button = "Add to player";
const added_text = "Added {s} (slot {d}) to UID {d}.";

// ---- the form's rows ----

/// The add form's rows above the stats, in the panel's order. The page sends each by its `key`.
pub const rows = [_]changeparts.FormRow{
    .{ .key = "slot", .label = "Slot", .kind = .seg, .min = 1, .max = 6, .start = 1 },
    .{ .key = "level", .label = "Level", .kind = .step, .min = 0, .max = discstats.max_level, .start = discstats.max_level },
};

// ---- a set's name and tile ----

/// A set as the screens name it: the saved name, else "Disc set 343".
pub fn setName(a: std.mem.Allocator, names: names_mod.Names, set: u32) ![]const u8 {
    return names.discSet(set) orelse try std.fmt.allocPrint(a, "Disc set {d}", .{set});
}

/// Every set the build lists, each once, lowest first.
pub fn setIds(a: std.mem.Allocator, build: changeparts.Build) ![]const u32 {
    return setIdsIn(a, build.tables);
}

/// `setIds` from the tables alone, for a change, which has no `Build`.
pub fn setIdsIn(a: std.mem.Allocator, tables: items_mod.Lists) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (tables.disc_sets) |item| {
        if (std.mem.indexOfScalar(u32, out.items, item.id) == null) try out.append(a, item.id);
    }
    std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
    return out.items;
}

/// What the game info knows of `set`, if anything.
pub fn infoOf(build: changeparts.Build, set: u32) !?gameinfo.DiscSet {
    const key = try std.fmt.allocPrint(build.look.allocator, "{d}", .{set});
    return build.info.disc_sets.map.get(key);
}

/// The build's disc sets as tiles, lowest ID first, with the bonuses on hover. Discset's picker uses it too.
pub fn setTiles(build: changeparts.Build) ![]const changeparts.Tile {
    const a = build.look.allocator;
    const ids = try setIds(a, build);
    const out = try a.alloc(changeparts.Tile, ids.len);
    for (ids, out) |set, *tile| {
        const name = try setName(a, build.names, set);
        const hover = if (try infoOf(build, set)) |info| try changeparts.bonusHover(a, name, info) else name;
        tile.* = .{ .id = set, .pic = battlecard.pic(build.words, .disc_set, set, name), .sub = null, .locked = false, .hover = hover };
    }
    return out;
}

// ---- the view ----

const Refused = struct { refused: []const u8 };
const Panel = struct {
    id: u32,
    pic: battlecard.Pic,
    name: []const u8,
    note: ?[]const u8,
    two: []const changeparts.SpanOut,
    four: []const changeparts.SpanOut,
};
const ViewReply = struct {
    uid: changeparts.UidOut,
    no_uid: ?[]const u8,
    tiles: []const changeparts.Tile,
    empty: ?[]const u8,
    by_id: ?Refused,
    panel: ?Panel,
};

/// The `drivedisc.view` look. Args: {"uid": the box's text, "selected": a set ID or null, "by_id":
/// the ID box's text or null}; anything missing takes its default; a "selected" that is neither listed
/// nor a set the server can hold is error.NotUnderstood, and so is any other key. Reply: {"uid":
/// {"name","note"},"no_uid":text|null,"tiles":[{"id","pic","sub","locked","hover"}],"empty":text|null,
/// "by_id":{"refused"}|null,"panel":null|{"id","pic","name","note","two","four"}}. error.NotSetUp
/// with nothing set up. It writes nothing.
pub fn view(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const want = try changeparts.wantOf(args);
    // Drive disc has no search or chips.
    if (want.q.len > 0 or want.attribute != null or want.specialty != null or want.rarity != null) return error.NotUnderstood;
    var build = try changeparts.Build.open(look);
    defer build.close();

    const listed = try setIds(a, build);
    const tiles = try setTiles(build);
    var reply: ViewReply = .{
        .uid = try changeparts.uidOut(build, want.uid),
        .no_uid = if (changeparts.parseUid(want.uid) == null) changeparts.no_uid_text else null,
        .tiles = tiles,
        .empty = if (tiles.len > 0) null else no_list_text,
        .by_id = null,
        .panel = null,
    };

    // The page only keeps a set picked that is listed or one the server can hold.
    if (want.selected) |set| {
        if (std.mem.indexOfScalar(u32, listed, set) == null and !changeparts.isSetId(set)) return error.NotUnderstood;
    }
    var picked: ?u32 = want.selected;
    if (want.by_id) |text| switch (try changeparts.byId(a, .disc_set, text, listed)) {
        .listed, .opened => |set| picked = set,
        .refused => |why| reply.by_id = .{ .refused = why },
    };
    if (picked == null and tiles.len > 0) picked = tiles[0].id;
    if (picked) |set| reply.panel = try panelOf(build, set, std.mem.indexOfScalar(u32, listed, set) == null);
    return std.json.Stringify.valueAlloc(a, reply, .{});
}

/// The right panel for `set`; `by_id` when it isn't in the grid (a letter tile and the by-ID note).
fn panelOf(build: changeparts.Build, set: u32, by_id: bool) !Panel {
    const a = build.look.allocator;
    const name = try setName(a, build.names, set);
    var pic = battlecard.pic(build.words, .disc_set, set, name);
    if (by_id) pic.picture = null;
    const info = try infoOf(build, set) orelse gameinfo.DiscSet{};
    return .{
        .id = set,
        .pic = pic,
        .name = name,
        .note = if (by_id) changeparts.by_id_text else null,
        .two = try changeparts.spansOut(a, info.two, build.info.terms),
        .four = try changeparts.spansOut(a, info.four, build.info.terms),
    };
}

// ---- the form ----

const FormReply = struct {
    form: discform.One,
    rows: []const changeparts.FormRow,
    mains: []const discform.Option,
    stats: []const discform.Option,
    rolls: struct { min: u32, max: u32 },
    note: []const u8,
    button: []const u8,
    why: ?[]const u8,
};

/// The form the page sent, as `T` (One or Six): {"form": T|null} and nothing else, or null for the blank one.
pub fn formArg(comptime T: type, a: std.mem.Allocator, args: std.json.Value) !T {
    const sent: std.json.Value = switch (args) {
        .null => .null,
        .object => |o| blk: {
            if (o.count() == 0) break :blk .null;
            if (o.count() > 1) return error.NotUnderstood;
            break :blk o.get("form") orelse return error.NotUnderstood;
        },
        else => return error.NotUnderstood,
    };
    return discform.parse(T, a, sent);
}

/// The form with its slot and level checked and its main stat settled: kept when the slot's list has
/// it or it's Custom…, else the slot's first. A main stat that is no main stat at all (not an ID the
/// lists write, or not a stat that can be a main stat) is error.NotUnderstood.
fn settled(a: std.mem.Allocator, names: names_mod.Names, sent: discform.One) !discform.One {
    if (sent.slot < 1 or sent.slot > 6 or sent.level > discstats.max_level) return error.NotUnderstood;
    var out = sent;
    const pick = sent.disc.main.pick;
    if (std.mem.eql(u8, pick, discform.custom)) return out;
    const options = try discform.mainOptions(a, names, sent.slot, null);
    for (options) |option| if (std.mem.eql(u8, option.value, pick)) return out;
    // A blank pick is settled to the first; any other must at least be a main stat of the build.
    if (pick.len > 0) {
        const id = discform.listedId(pick) orelse return error.NotUnderstood;
        for (names.stats) |stat| {
            if (stat.id == id and stat.main_value != null) break;
        } else return error.NotUnderstood;
    }
    out.disc.main.pick = options[0].value;
    return out;
}

/// The `drivedisc.form` look. Args: {"form": One|null}; it opens the active build and uses its names. Reply: {"form": what
/// was sent with the main stat settled,"rows":[{"key","label","kind","min","max","start"}],"mains":
/// [{"value","label"}],"stats":[{"value","label"}],"rolls":{"min","max"},"note","button","why":
/// text|null}. A slot or level the rows don't offer, or a pick the lists don't, is error.NotUnderstood.
/// It writes nothing.
pub fn form(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const sent = try formArg(discform.One, a, args);
    var build = try changeparts.Build.open(look);
    defer build.close();
    const names = build.names;

    const one = try settled(a, names, sent);
    const why: ?[]const u8 = switch (try discform.check(a, names, one.slot, one.disc, false)) {
        .ready => null,
        .why => |text| text,
    };
    return std.json.Stringify.valueAlloc(a, FormReply{
        .form = one,
        .rows = &rows,
        .mains = try discform.mainOptions(a, names, one.slot, null),
        .stats = try discform.subOptions(a, names),
        .rolls = .{ .min = 1, .max = discstats.max_rolls },
        .note = form_note,
        .button = add_button,
        .why = why,
    }, .{});
}

// ---- Add ----

/// Add on the Change lane: `addArgs`'s JSON.
pub const add_change: changes.Change = .{ .label = "Drive disc", .screen = "drivedisc", .run = &addRun };

/// What the page sent, once its shape, the set, the slot and the level are checked.
const Shape = struct { uid: std.json.Value, set: u32, form: discform.One };

/// {"uid","id","form"} and nothing else: the set ID one the server can hold, the slot 1 to 6 and the
/// level 0 to 15, else error.NotUnderstood.
fn shapeOf(a: std.mem.Allocator, args: std.json.Value) !Shape {
    if (args != .object or args.object.count() != 3) return error.NotUnderstood;
    const set = try changeparts.numberArg(args.object.get("id"));
    if (!changeparts.isSetId(set)) return error.NotUnderstood;
    const one = try discform.parse(discform.One, a, args.object.get("form") orelse return error.NotUnderstood);
    if (one.slot < 1 or one.slot > 6 or one.level > discstats.max_level) return error.NotUnderstood;
    return .{ .uid = args.object.get("uid") orelse return error.NotUnderstood, .set = set, .form = one };
}

/// What `drivedisc.add` passes to the lane, from what the page sent: {"uid": the box's text, "id": the
/// set, "form"} becomes the same with the UID as a number. Anything off the form is
/// error.NotUnderstood; then a box holding no UID is error.NoUid.
pub fn addArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const shape = try shapeOf(a, args);
    const uid = try changeparts.uidArg(shape.uid);
    return std.json.Stringify.valueAlloc(a, .{ .uid = uid, .id = shape.set, .form = shape.form }, .{});
}

/// Checks the form again, then sends one `create-equip`: a form that isn't ready is said as a warning
/// and sends nothing. A refusal is `ctl.explain` (the card). The server creates the disc at once, so
/// it's said as added, and the player is kept.
fn addRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const shape = try shapeOf(a, args);
    const uid = try changeparts.numberArg(shape.uid);
    const one = shape.form;
    const ready = switch (try discform.check(a, ctx.names, one.slot, one.disc, false)) {
        .why => |text| return ctx.events.say(.warning, "{s}", .{text}),
        .ready => |r| r,
    };

    const outcome = try changes.send(ctx, try ctl.createEquip(a, uid, ctl.discId(shape.set, one.slot), one.level, ready.main, ready.substats));
    if (outcome != .ok) return ctl.explain(ctx.events, outcome, uid);
    ctx.events.say(.success, added_text, .{ try setName(a, ctx.names, shape.set), one.slot, uid });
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

/// The build's sets, in no order, with 343 twice. 328 has no game info.
const test_table =
    \\.{
    \\    .{ .id = 40000, .primary_condition = 2 },
    \\    .{ .id = 34300, .primary_condition = 2 },
    \\    .{ .id = 32800, .primary_condition = 2 },
    \\    .{ .id = 34300, .primary_condition = 2 },
    \\}
;

pub const test_info =
    \\{"format":1,"version":"9.9","read_at":1,
    \\ "terms":{"5":{"name":"Anomaly","desc":"Made-up."}},
    \\ "disc_sets":{
    \\  "343":{"name":"Velvet Arc","two":[{"text":"ATK +10%."}],
    \\         "four":[{"text":"CRIT Rate "},{"text":"+8%.","color":"#FFFFFF"}]},
    \\  "400":{"name":"Dusk Choir","two":[{"text":"Anomaly ","term":5},{"text":"+30","color":"#FF8800FF"}],
    \\         "four":[{"text":"Only four."}]}}}
;

pub fn tablePath(a: std.mem.Allocator, world: *World) ![]const u8 {
    const selection = (try world.state()).active.?.selection;
    const source = try (layout_mod.Layout{ .root = world.root }).serverSource(a, testing.io, selection);
    return std.fs.path.join(a, &.{ source, "assets", "filecfg", "EquipmentSuitTemplateTb.zon" });
}

/// A world with the made-up table and game info, and one account (UID 666).
fn withSets(a: std.mem.Allocator) !*World {
    const world = try characterscreen.withCharacters(a, &.{try characterscreen.usualSave(a)});
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try tablePath(a, world), .data = test_table });
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/gameinfo.json", .data = test_info });
    return world;
}

fn lookOf(world: *World) worker.Look {
    return characterscreen.lookAt(world, &changes.idle_for_tests);
}

fn viewOf(world: *World, args: []const u8) !std.json.Value {
    const a = world.allocator;
    return parsed(a, try view(lookOf(world), try parsed(a, args)));
}

fn formOf(world: *World, args: []const u8) !std.json.Value {
    const a = world.allocator;
    return parsed(a, try form(lookOf(world), try parsed(a, args)));
}

fn tileIds(a: std.mem.Allocator, got: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (get(got, "tiles").array.items) |t| try out.print(a, "{d} ", .{get(t, "id").integer});
    return out.items;
}

fn expectSpan(span: std.json.Value, text: []const u8, color: ?[]const u8, strong: bool, hover: ?[]const u8) !void {
    try testing.expectEqualStrings(text, get(span, "text").string);
    if (color) |c| try testing.expectEqualStrings(c, get(span, "color").string) else try testing.expect(get(span, "color") == .null);
    try testing.expectEqual(strong, get(span, "strong").bool);
    if (hover) |h| try testing.expectEqualStrings(h, get(span, "hover").string) else try testing.expect(get(span, "hover") == .null);
}

test "the sets, lowest ID first, with their bonuses on hover and in the panel" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    const got = try viewOf(world, "{\"uid\":\"666\"}");
    // 343 is listed twice and shown once.
    try testing.expectEqualStrings("328 343 400 ", try tileIds(a, got));
    const tiles = get(got, "tiles").array.items;
    try testing.expectEqualStrings("Astral Voice", get(tiles[0], "hover").string);
    try testing.expectEqualStrings("Velvet Arc\n\n2-piece: ATK +10%.\n\n4-piece: CRIT Rate +8%.", get(tiles[1], "hover").string);
    try testing.expectEqualStrings("Dusk Choir\n\n2-piece: Anomaly +30\n\n4-piece: Only four.", get(tiles[2], "hover").string);
    try testing.expectEqualStrings("Velvet Arc", get(get(tiles[1], "pic"), "name").string);
    for (tiles) |tile| {
        try testing.expect(get(tile, "sub") == .null);
        try testing.expect(!get(tile, "locked").bool);
    }
    try testing.expect(get(got, "empty") == .null);
    try testing.expect(get(got, "by_id") == .null);
    try testing.expect(get(got, "no_uid") == .null);
    try testing.expectEqualStrings("tester", get(get(got, "uid"), "name").string);
    try testing.expectEqualStrings("Type the player's UID first.", get(try viewOf(world, "{}"), "no_uid").string);

    // Nothing picked: the first tile, with no bonuses known.
    const first = get(got, "panel");
    try testing.expectEqual(@as(i64, 328), get(first, "id").integer);
    try testing.expectEqualStrings("Astral Voice", get(first, "name").string);
    try testing.expect(get(first, "note") == .null);
    try testing.expectEqual(@as(usize, 0), get(first, "two").array.items.len);

    // A picked set shows its bonuses, in colour and with a term's hover where it has them.
    const dusk = get(try viewOf(world, "{\"selected\":400}"), "panel");
    try testing.expectEqualStrings("Dusk Choir", get(dusk, "name").string);
    try testing.expect(get(dusk, "note") == .null);
    const two = get(dusk, "two").array.items;
    try testing.expectEqual(@as(usize, 2), two.len);
    try expectSpan(two[0], "Anomaly ", null, true, "Made-up.");
    try expectSpan(two[1], "+30", "#FF8800", true, null);
    try expectSpan(get(dusk, "four").array.items[0], "Only four.", null, false, null);
    const velvet = get(try viewOf(world, "{\"selected\":343}"), "panel");
    try expectSpan(get(velvet, "four").array.items[1], "+8%.", null, true, null);

    // What the page sends is read strictly.
    try testing.expectError(error.NotUnderstood, view(lookOf(world), try parsed(a, "{\"q\":\"x\"}")));
    try testing.expectError(error.NotUnderstood, view(lookOf(world), try parsed(a, "{\"selected\":\"343\"}")));
    try testing.expectError(error.NotUnderstood, view(lookOf(world), try parsed(a, "{\"loudest\":true}")));
}

test "a set opened as 343, 34300 or an ID the build lacks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    for ([_][]const u8{ "343", "34300", " 343 " }) |text| {
        const got = try viewOf(world, try std.fmt.allocPrint(a, "{{\"by_id\":\"{s}\"}}", .{text}));
        try testing.expect(get(got, "by_id") == .null);
        try testing.expectEqual(@as(i64, 343), get(get(got, "panel"), "id").integer);
        try testing.expect(get(get(got, "panel"), "note") == .null);
    }
    const open = try viewOf(world, "{\"by_id\":\"654\"}");
    const panel = get(open, "panel");
    try testing.expectEqual(@as(i64, 654), get(panel, "id").integer);
    try testing.expectEqualStrings("Disc set 654", get(panel, "name").string);
    try testing.expect(get(get(panel, "pic"), "picture") == .null);
    try testing.expectEqualStrings("D", get(get(panel, "pic"), "letter").string);
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(panel, "note").string);
    try testing.expectEqual(@as(usize, 0), get(panel, "two").array.items.len);
    try testing.expectEqual(@as(usize, 0), get(panel, "four").array.items.len);
    // It isn't added to the grid.
    try testing.expectEqualStrings("328 343 400 ", try tileIds(a, open));
    // The page keeps sending it as the one picked.
    try testing.expectEqualStrings("Disc set 654", get(get(try viewOf(world, "{\"selected\":654}"), "panel"), "name").string);

    // Out of range or not a number: refused, and the picked one stays.
    const refused = try viewOf(world, "{\"by_id\":\"700\",\"selected\":400}");
    try testing.expectEqualStrings("The active build has no disc set with ID 700.", get(get(refused, "by_id"), "refused").string);
    try testing.expectEqual(@as(i64, 400), get(get(refused, "panel"), "id").integer);
    try testing.expectEqualStrings("Type the disc set ID as a number.", get(get(try viewOf(world, "{\"by_id\":\"x\"}"), "by_id"), "refused").string);
    // A picked set that is neither listed nor one the server can hold is refused.
    for ([_][]const u8{ "5", "99", "655", "34300" }) |id| {
        const text = try std.fmt.allocPrint(a, "{{\"selected\":{s}}}", .{id});
        try testing.expectError(error.NotUnderstood, view(lookOf(world), try parsed(a, text)));
    }
}

fn expectOptions(options: std.json.Value, want: []const []const u8) !void {
    const items = options.array.items;
    try testing.expectEqual(want.len, items.len);
    for (items, want) |item, value| try testing.expectEqualStrings(value, get(item, "value").string);
}

test "the blank form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    // Asked for many times, it gives the same and writes nothing.
    for ([_][]const u8{ "{}", "{\"form\":null}", "null", "{}" }) |text| {
        const got = try formOf(world, text);
        const one = get(got, "form");
        try testing.expectEqual(@as(i64, 1), get(one, "slot").integer);
        try testing.expectEqual(@as(i64, 15), get(one, "level").integer);
        try testing.expectEqualStrings("11103", get(get(get(one, "disc"), "main"), "pick").string);
        const subs = get(get(one, "disc"), "subs").array.items;
        try testing.expectEqual(@as(usize, 4), subs.len);
        for (subs) |sub| {
            try testing.expectEqualStrings("", get(sub, "pick").string);
            try testing.expectEqual(@as(i64, 1), get(sub, "rolls").integer);
        }
        // Flat HP and Custom…, with no blank row.
        try expectOptions(get(got, "mains"), &.{ "11103", "custom" });
        try testing.expectEqualStrings("Flat HP", get(get(got, "mains").array.items[0], "label").string);
        try testing.expectEqualStrings("Custom…", get(get(got, "mains").array.items[1], "label").string);
        const stats = get(got, "stats").array.items;
        try testing.expectEqualStrings("", get(stats[0], "value").string);
        try testing.expectEqualStrings("(none)", get(stats[0], "label").string);
        try testing.expectEqualStrings("custom", get(stats[stats.len - 1], "value").string);
        try testing.expectEqual(@as(i64, 1), get(get(got, "rolls"), "min").integer);
        try testing.expectEqual(@as(i64, 6), get(get(got, "rolls"), "max").integer);
        try testing.expectEqualStrings("A substat can have 1 to 6 rolls. The game shows 0 for more than that.", get(got, "note").string);
        try testing.expectEqualStrings("Add to player", get(got, "button").string);
        try testing.expect(get(got, "why") == .null);
        const form_rows = get(got, "rows").array.items;
        try testing.expectEqual(@as(usize, 2), form_rows.len);
        const want = [_]struct { key: []const u8, label: []const u8, kind: []const u8, min: i64, max: i64, start: i64 }{
            .{ .key = "slot", .label = "Slot", .kind = "seg", .min = 1, .max = 6, .start = 1 },
            .{ .key = "level", .label = "Level", .kind = "step", .min = 0, .max = 15, .start = 15 },
        };
        for (form_rows, want) |row, w| {
            try testing.expectEqualStrings(w.key, get(row, "key").string);
            try testing.expectEqualStrings(w.label, get(row, "label").string);
            try testing.expectEqualStrings(w.kind, get(row, "kind").string);
            try testing.expectEqual(w.min, get(row, "min").integer);
            try testing.expectEqual(w.max, get(row, "max").integer);
            try testing.expectEqual(w.start, get(row, "start").integer);
        }
    }
}

fn mainPick(got: std.json.Value) []const u8 {
    return get(get(get(got, "form"), "disc"), "main").object.get("pick").?.string;
}

test "another slot keeps the main stat when it can" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    const with = struct {
        fn of(w: *World, slot: u32, pick: []const u8) !std.json.Value {
            const text = try std.fmt.allocPrint(w.allocator, "{{\"form\":{{\"slot\":{d},\"disc\":{{\"main\":{{\"pick\":\"{s}\"}}}}}}}}", .{ slot, pick });
            return formOf(w, text);
        }
    }.of;

    // HP% on slot 4, then slot 5: kept. On slot 6 too; on slot 1 it isn't offered, so the first.
    try testing.expectEqualStrings("11102", mainPick(try with(world, 4, "11102")));
    try testing.expectEqualStrings("11102", mainPick(try with(world, 5, "11102")));
    try testing.expectEqualStrings("11102", mainPick(try with(world, 6, "11102")));
    try testing.expectEqualStrings("11103", mainPick(try with(world, 1, "11102")));
    try testing.expectEqualStrings("12103", mainPick(try with(world, 2, "11102")));
    // Physical DMG Bonus is slot 5's; slot 6 gets its first, HP%.
    try testing.expectEqualStrings("31503", mainPick(try with(world, 5, "31503")));
    try testing.expectEqualStrings("11102", mainPick(try with(world, 6, "31503")));
    // A blank pick is settled to the slot's first.
    try testing.expectEqualStrings("11102", mainPick(try with(world, 4, "")));
    // The lists follow the slot.
    try expectOptions(get(try with(world, 2, "12103"), "mains"), &.{ "12103", "custom" });

    // Custom… with its texts stays on every slot.
    var slot: u32 = 1;
    while (slot <= 6) : (slot += 1) {
        const text = try std.fmt.allocPrint(a, "{{\"form\":{{\"slot\":{d},\"disc\":{{\"main\":{{\"pick\":\"custom\",\"id\":\"777\",\"value\":\"5\"}}}}}}}}", .{slot});
        const got = try formOf(world, text);
        const main = get(get(get(got, "form"), "disc"), "main");
        try testing.expectEqualStrings("custom", get(main, "pick").string);
        try testing.expectEqualStrings("777", get(main, "id").string);
        try testing.expectEqualStrings("5", get(main, "value").string);
        try testing.expect(get(got, "why") == .null);
    }

    // A main stat that is no stat of this build, or can't be a main stat at all, is refused.
    for ([_][]const u8{ "99999", "abc", "23203", "11102x", "011102" }) |pick| {
        try testing.expectError(error.NotUnderstood, form(lookOf(world), try parsed(a, try std.fmt.allocPrint(a, "{{\"form\":{{\"disc\":{{\"main\":{{\"pick\":\"{s}\"}}}}}}}}", .{pick}))));
    }
}

test "the form takes only what it offers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    const refused = [_][]const u8{
        "{\"form\":{\"slot\":0}}",
        "{\"form\":{\"slot\":7}}",
        "{\"form\":{\"level\":16}}",
        "{\"form\":{\"level\":-1}}",
        "{\"form\":{\"disc\":{\"subs\":[{\"rolls\":0}]}}}",
        "{\"form\":{\"disc\":{\"subs\":[{\"rolls\":7}]}}}",
        "{\"form\":{\"disc\":{\"subs\":[{\"pick\":\"99999\"}]}}}",
        "{\"form\":{\"disc\":{\"subs\":[{\"pick\":\"31503\"}]}}}",
        "{\"form\":{\"disc\":{\"subs\":[{},{},{},{},{}]}}}",
        "{\"form\":{\"extra\":1}}",
        "{\"form\":{\"slot\":\"1\"}}",
        "{\"form\":null,\"more\":1}",
        "{\"other\":1}",
        "[1]",
    };
    for (refused) |text| try testing.expectError(error.NotUnderstood, form(lookOf(world), try parsed(a, text)));
    // The edges are offered.
    const edge = try formOf(world, "{\"form\":{\"slot\":6,\"level\":0,\"disc\":{\"subs\":[{\"pick\":\"21103\",\"rolls\":6}]}}}");
    try testing.expect(get(edge, "why") == .null);
    try testing.expectEqual(@as(i64, 0), get(get(edge, "form"), "level").integer);
}

test "an unfinished Custom… says why Add is off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    const why = "Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.";
    const unfinished = [_][]const u8{
        "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\"}}}}",
        "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\",\"id\":\"777\"}}}}",
        "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\",\"id\":\"0\",\"value\":\"5\"}}}}",
        "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\",\"id\":\"777\",\"value\":\"4096\"}}}}",
        "{\"form\":{\"disc\":{\"subs\":[{\"pick\":\"custom\",\"id\":\"777\"}]}}}",
    };
    for (unfinished) |text| try testing.expectEqualStrings(why, get(try formOf(world, text), "why").string);
    // Finished, at the edges.
    try testing.expect(get(try formOf(world, "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\",\"id\":\"65535\",\"value\":\"4095\"}}}}"), "why") == .null);
    try testing.expect(get(try formOf(world, "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\",\"id\":\" 1 \",\"value\":\"0\"}}}}"), "why") == .null);
}

test "no game info and no table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    // No gameinfo.json: names from names.json, no bonuses, the hover is the name.
    try world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/gameinfo.json");
    const bare = try viewOf(world, "{}");
    try testing.expectEqualStrings("328 343 400 ", try tileIds(a, bare));
    const tiles = get(bare, "tiles").array.items;
    try testing.expectEqualStrings("Rank Stele", get(tiles[1], "hover").string);
    try testing.expectEqualStrings("Disc set 400", get(tiles[2], "hover").string);
    try testing.expectEqualStrings("R", get(get(tiles[1], "pic"), "letter").string);
    try testing.expect(get(get(tiles[1], "pic"), "picture") == .null);
    const panel = get(try viewOf(world, "{\"selected\":343}"), "panel");
    try testing.expectEqualStrings("Rank Stele", get(panel, "name").string);
    try testing.expectEqual(@as(usize, 0), get(panel, "two").array.items.len);
    try testing.expectEqual(@as(usize, 0), get(panel, "four").array.items.len);

    // No table either: no tiles, the sentence, no panel; an ID still opens.
    try std.Io.Dir.cwd().deleteFile(testing.io, try tablePath(a, world));
    const none = try viewOf(world, "{}");
    try testing.expectEqual(@as(usize, 0), get(none, "tiles").array.items.len);
    try testing.expectEqualStrings("This build's disc sets couldn't be read. You can still open one by its ID.", get(none, "empty").string);
    try testing.expect(get(none, "panel") == .null);
    const opened = try viewOf(world, "{\"by_id\":\"328\"}");
    try testing.expectEqualStrings("Astral Voice", get(get(opened, "panel"), "name").string);
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(get(opened, "panel"), "note").string);
    // The form needs no table.
    try testing.expect(get(try formOf(world, "{}"), "why") == .null);
}

test "nothing set up is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try World.init(a);
    defer fresh.deinit();
    try testing.expectError(error.NotSetUp, view(lookOf(fresh), try parsed(a, "{}")));
    try testing.expectError(error.NotSetUp, form(lookOf(fresh), try parsed(a, "{}")));
}

/// What the page sends for UID 666: Astral Voice (328), slot 4, level 15, Crit Rate, Crit DMG twice
/// and a Custom… substat with 6 rolls.
const add_form = "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":4,\"level\":15,\"disc\":{\"main\":{\"pick\":\"20103\"}," ++
    "\"subs\":[{\"pick\":\"21103\",\"rolls\":2},{\"pick\":\"custom\",\"id\":\"777\",\"value\":\"5\",\"rolls\":6}]}}}";

/// Sends `page_args` the way the window does: through `addArgs`, then the lane.
fn add(b: *actions.Bench, page_args: []const u8) !void {
    const a = b.arena.allocator();
    try b.send(add_change, try addArgs(a, try parsed(a, page_args)));
}

test "Add sends one disc and says so" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var b: actions.Bench = undefined;
    try b.init(&.{try characterscreen.usualSave(arena.allocator())});
    defer b.deinit();

    try add(&b, add_form);
    try testing.expectEqualStrings("create-equip 666 32844 15 5 20103 600 0 21103 480 2 777 5 6", try b.commands());
    try actions.expectShown(try b.shown(), "Added Astral Voice (slot 4) to UID 666.");
    try testing.expectEqualStrings("{\"screen\":\"drivedisc\",\"ok\":true}", try b.changed());
    try testing.expectEqual(@as(?u32, 666), (try b.world.state()).answers.last_uid);
    try testing.expectEqual(@as(usize, 0), b.page.count("{\"event\":\"error\","));

    // A slot with one fixed main stat needs none picked; a set is named as the screens name it.
    try add(&b, "{\"uid\":\" 666 \",\"id\":343,\"form\":{\"slot\":1,\"level\":0}}");
    try testing.expectEqualStrings("create-equip 666 32844 15 5 20103 600 0 21103 480 2 777 5 6 | create-equip 666 34341 0 5 11103 550 0", try b.commands());
    try actions.expectShown(try b.shown(), "Added Rank Stele (slot 1) to UID 666.");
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
    try testing.expectEqualStrings("{\"screen\":\"drivedisc\",\"ok\":false}", try b.changed());
    try testing.expect(std.mem.indexOf(u8, try b.shown(), "Added") == null);
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);

    b.ctl.refusal = "\x1b[31merror\x1b[0m: error: no_space_left (12)\n";
    try add(&b, add_form);
    try testing.expectEqualStrings("UID 666 already has as many as the server allows, so nothing was added.", try b.card());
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

    // The shape, the set, the slot and the level are refused before the UID is looked at.
    const not_understood = [_][]const u8{
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":0}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":7}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"level\":16}}",
        "{\"uid\":\"666\",\"id\":99,\"form\":{}}",
        "{\"uid\":\"666\",\"id\":655,\"form\":{}}",
        "{\"uid\":\"666\",\"id\":34300,\"form\":{}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"bogus\":1}}",
        "{\"uid\":\"666\",\"id\":328}",
        "{\"uid\":\"666\",\"form\":{}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{},\"extra\":1}",
        "{\"uid\":666,\"id\":328,\"form\":{}}",
        "{\"uid\":\"\",\"id\":700,\"form\":{}}",
        "[1]",
    };
    for (not_understood) |text| try testing.expectError(error.NotUnderstood, addArgs(a, try parsed(a, text)));
    try testing.expectError(error.NoUid, addArgs(a, try parsed(a, "{\"uid\":\"\",\"id\":328,\"form\":{}}")));
    // The edges go through, with the UID as a number.
    const edge = try addArgs(a, try parsed(a, "{\"uid\":\" 666 \",\"id\":100,\"form\":{\"slot\":6,\"level\":0}}"));
    try testing.expect(std.mem.startsWith(u8, edge, "{\"uid\":666,\"id\":100,\"form\":{\"slot\":6,\"level\":0,"));
    try testing.expectEqualStrings("", try b.commands());

    // What the lists don't offer reaches the change, which refuses it again and sends nothing.
    const off_list = [_][]const u8{
        // A main stat slot 5 hasn't (Crit Rate), one that is no stat, rolls 0 and 7, a sub that can't be one.
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":5,\"disc\":{\"main\":{\"pick\":\"20103\"}}}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":4,\"disc\":{\"main\":{\"pick\":\"99999\"}}}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":1,\"disc\":{\"subs\":[{\"pick\":\"21103\",\"rolls\":0}]}}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":1,\"disc\":{\"subs\":[{\"pick\":\"21103\",\"rolls\":7}]}}}",
        "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":1,\"disc\":{\"subs\":[{\"pick\":\"31503\"}]}}}",
    };
    for (off_list) |text| {
        try add(&b, text);
        try testing.expectEqualStrings("{\"screen\":\"drivedisc\",\"ok\":false}", try b.changed());
    }
    try testing.expectEqualStrings("", try b.commands());

    // A Custom… that is unfinished is sent anyway: the card says why, and nothing goes.
    try add(&b, "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":1,\"disc\":{\"main\":{\"pick\":\"custom\",\"id\":\"777\"}}}}");
    try testing.expectEqualStrings("Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"drivedisc\",\"ok\":false}", try b.changed());
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);
}
