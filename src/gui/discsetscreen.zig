//! The Discset screen's engine side (gui-design spec 8): `discset.view` gives the two set boxes and
//! the picker's tiles, `discset.form` settles the six discs' form the page sent and says what each
//! button waits for, and Create makes one disc or all six through the Change lane. No window code,
//! and the view and the form write nothing.

const std = @import("std");
const ctl = @import("../ctl.zig");
const discstats = @import("../discstats.zig");
const events_mod = @import("../events.zig");
const gameinfo = @import("../gameinfo.zig");
const items_mod = @import("../items.zig");
const names_mod = @import("../names.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const changes = @import("changes.zig");
const discform = @import("discform.zig");
const discscreen = @import("discscreen.zig");
const worker = @import("worker.zig");

// ---- the words (Appendix A) ----

const no_list_text = "This build's disc sets couldn't be read. On Drive disc you can still open one by its ID.";
const choose_a_set = "Choose a set";
const choose_hover = "Click to choose a set";
const choose_another_hover = "Click to choose another set";
const no_set_yet = "No set yet";
const no_substats = "No substats yet";
const blank_main = "(choose a main stat)";
const create_all_button = "Create all six";
const all_waits_text = "Choose both sets and the main stats for discs 4 to 6 first.";
const total_note = "Counts include each substat's first roll. A substat set to 1 has only that first roll. 1 is the lowest you can set, because the game shows 0 for a substat with no rolls.";

fn setFirstText(i: usize) []const u8 {
    return if (discstats.usesFour(@intCast(i + 1))) "Choose the 4-piece set first." else "Choose the 2-piece set first.";
}

// ---- the form's shape ----

/// The set a disc uses: the 4-piece set for discs 1 to 4, the 2-piece set for 5 and 6.
fn halfSet(six: discform.Six, i: usize) ?u32 {
    return if (discstats.usesFour(@intCast(i + 1))) six.four else six.two;
}

/// The level is one the row offers and a set chosen is one the server can hold.
fn validSix(six: discform.Six) !void {
    if (six.level > discstats.max_level) return error.NotUnderstood;
    try validSets(six.four, six.two);
}

/// A set chosen is one the server can hold, else error.NotUnderstood.
fn validSets(four: ?u32, two: ?u32) !void {
    for ([_]?u32{ four, two }) |pick| {
        if (pick) |set| if (!changeparts.isSetId(set)) return error.NotUnderstood;
    }
}

/// What one disc waits for, or the disc ready to send.
const Verdict = union(enum) { ready: discform.Ready, why: []const u8 };

/// Every disc's verdict. Every pick in the form is checked, so a value no list offers is
/// error.NotUnderstood whichever disc holds it. A disc with a fixed main stat offers nothing but that stat.
fn verdicts(a: std.mem.Allocator, names: names_mod.Names, six: discform.Six) ![6]Verdict {
    var out: [6]Verdict = undefined;
    for (&out, 0..) |*verdict, i| {
        const slot: u32 = @intCast(i + 1);
        const pick = six.discs[i].main.pick;
        if (discstats.fixedMain(names, slot)) |fixed| {
            if (pick.len > 0 and discform.listedId(pick) != fixed.id) return error.NotUnderstood;
        }
        const checked = try discform.check(a, names, slot, six.discs[i], true);
        verdict.* = if (halfSet(six, i) == null)
            .{ .why = setFirstText(i) }
        else switch (checked) {
            .ready => |ready| .{ .ready = ready },
            .why => |text| .{ .why = text },
        };
    }
    return out;
}

fn whyOf(verdict: Verdict) ?[]const u8 {
    return switch (verdict) {
        .ready => null,
        .why => |text| text,
    };
}

/// Whether a disc's main stat is still to be chosen: it has no fixed one and the pick is blank.
fn mainMissing(names: names_mod.Names, six: discform.Six) bool {
    for (six.discs, 1..) |disc, slot| {
        if (disc.main.pick.len == 0 and discstats.fixedMain(names, @intCast(slot)) == null) return true;
    }
    return false;
}

/// What Create all waits for: both sets and the main stats while any is missing, then the first
/// disc's own why.
fn allWhy(names: names_mod.Names, six: discform.Six, all: [6]Verdict) ?[]const u8 {
    if (six.four == null or six.two == null or mainMissing(names, six)) return all_waits_text;
    for (all) |verdict| if (whyOf(verdict)) |text| return text;
    return null;
}

// ---- the view ----

const Spec = struct { half: []const u8, pc: []const u8, where: []const u8, title: []const u8, with_four: bool };
const specs = [2]Spec{
    .{ .half = "four", .pc = "4pc", .where = "Discs 1 to 4", .title = "Choose the 4-piece set", .with_four = true },
    .{ .half = "two", .pc = "2pc", .where = "Discs 5 and 6", .title = "Choose the 2-piece set", .with_four = false },
};

const SetOut = struct {
    half: []const u8,
    pc: []const u8,
    where: []const u8,
    title: []const u8,
    id: ?u32,
    pic: ?battlecard.Pic,
    name: []const u8,
    two: []const changeparts.SpanOut,
    four: []const changeparts.SpanOut,
    hover: []const u8,
};

const ViewReply = struct {
    uid: changeparts.UidOut,
    no_uid: ?[]const u8,
    tiles: []const changeparts.Tile,
    empty: ?[]const u8,
    sets: []const SetOut,
};

const ViewArgs = struct { uid: []const u8 = "", four: ?u32 = null, two: ?u32 = null };

/// {"uid": text, "four": a set|null, "two": a set|null}; anything missing takes its default, and
/// anything else, or a set the server can't hold, is error.NotUnderstood.
fn viewArgs(a: std.mem.Allocator, args: std.json.Value) !ViewArgs {
    const out = try discform.parse(ViewArgs, a, args);
    try validSets(out.four, out.two);
    return out;
}

/// One set box; `set` is a listed set or null (nothing chosen).
fn boxOf(build: changeparts.Build, spec: Spec, set: ?u32) !SetOut {
    const a = build.look.allocator;
    var out: SetOut = .{
        .half = spec.half,
        .pc = spec.pc,
        .where = spec.where,
        .title = spec.title,
        .id = null,
        .pic = null,
        .name = choose_a_set,
        .two = &.{},
        .four = &.{},
        .hover = choose_hover,
    };
    const id = set orelse return out;
    const name = try discscreen.setName(a, build.names, id);
    const info = try discscreen.infoOf(build, id) orelse gameinfo.DiscSet{};
    // The 2-piece box shows only the 2-piece bonus, but its hover gives both, as the 4-piece box's does.
    const shown: gameinfo.DiscSet = if (spec.with_four) info else .{ .two = info.two };
    out.id = id;
    out.pic = battlecard.pic(build.words, .disc_set, id, name);
    out.name = name;
    out.two = try changeparts.spansOut(a, shown.two, build.info.terms);
    out.four = try changeparts.spansOut(a, shown.four, build.info.terms);
    out.hover = try std.mem.concat(a, u8, &.{ choose_another_hover, try changeparts.bonusLines(a, info) });
    return out;
}

/// The `discset.view` look. Args: {"uid": the box's text, "four": a set ID|null, "two": a set
/// ID|null}. Reply: {"uid":{"name","note"},"no_uid":text|null,"tiles":[Tile],"empty":text|null,
/// "sets":[{"half","pc","where","title","id","pic","name","two","four","hover"} for the 4-piece and
/// the 2-piece box]}. A set the build doesn't list comes back as not chosen (the page lets it go);
/// a number the server can't hold is error.NotUnderstood, as is any other key. error.NotSetUp with
/// nothing set up. It writes nothing.
pub fn view(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const want = try viewArgs(a, args);
    var build = try changeparts.Build.open(look);
    defer build.close();

    const listed = try discscreen.setIds(a, build);
    const tiles = try discscreen.setTiles(build);
    var sets: [2]SetOut = undefined;
    for (specs, [2]?u32{ want.four, want.two }, &sets) |spec, pick, *out| {
        const chosen: ?u32 = if (pick) |set| (if (std.mem.indexOfScalar(u32, listed, set) != null) set else null) else null;
        out.* = try boxOf(build, spec, chosen);
    }
    return std.json.Stringify.valueAlloc(a, ViewReply{
        .uid = try changeparts.uidOut(build, want.uid),
        .no_uid = if (changeparts.parseUid(want.uid) == null) changeparts.no_uid_text else null,
        .tiles = tiles,
        .empty = if (tiles.len > 0) null else no_list_text,
        .sets = &sets,
    }, .{});
}

// ---- the form ----

const level_row: changeparts.FormRow = .{ .key = "level", .label = "Level, all six", .kind = .step, .min = 0, .max = discstats.max_level, .start = discstats.max_level };

const DiscOut = struct {
    disc: u32,
    title: []const u8,
    half: []const u8,
    set: []const u8,
    main: ?[]const u8,
    mains: ?[]const discform.Option,
    lines: []const discform.Count,
    none: []const u8,
    why: ?[]const u8,
};

const AllOut = struct { button: []const u8, why: ?[]const u8 };

const FormReply = struct {
    form: discform.Six,
    row: changeparts.FormRow,
    stats: []const discform.Option,
    rolls: struct { min: u32, max: u32 },
    discs: []const DiscOut,
    all: AllOut,
    totals: []const discform.Count,
    total: []const u8,
    note: []const u8,
};

/// The `discset.form` look. Args: {"form": Six|null}; it opens the active build and uses its names. Reply: {"form": what
/// was sent,"row": the level row,"stats":[{"value","label"}],"rolls":{"min","max"},"discs":[{"disc",
/// "title","half","set","main","mains","lines","none","why"} ×6],"all":{"button","why"},"totals":
/// [{"label","count"}],"total","note"}. A level, set or pick the form doesn't offer is
/// error.NotUnderstood. It writes nothing.
pub fn form(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const six = try discscreen.formArg(discform.Six, a, args);
    try validSix(six);
    var build = try changeparts.Build.open(look);
    defer build.close();
    const names = build.names;

    const all = try verdicts(a, names, six);
    var discs: [6]DiscOut = undefined;
    for (&discs, 0..) |*out, i| {
        const slot: u32 = @intCast(i + 1);
        const fixed = discstats.fixedMain(names, slot);
        out.* = .{
            .disc = slot,
            .title = try std.fmt.allocPrint(a, "Disc {d}", .{slot}),
            .half = if (discstats.usesFour(slot)) "four" else "two",
            .set = if (halfSet(six, i)) |set| try discscreen.setName(a, names, set) else no_set_yet,
            .main = if (fixed) |stat| stat.name else null,
            .mains = if (fixed == null) try discform.mainOptions(a, names, slot, blank_main) else null,
            .lines = try discform.rolls(a, names, six.discs[i .. i + 1]),
            .none = no_substats,
            .why = whyOf(all[i]),
        };
    }
    const totals = try discform.totals(a, names, &six.discs);
    var sum: u32 = 0;
    for (totals) |entry| sum += entry.count;
    return std.json.Stringify.valueAlloc(a, FormReply{
        .form = six,
        .row = level_row,
        .stats = try discform.subOptions(a, names),
        .rolls = .{ .min = 1, .max = discstats.max_rolls },
        .discs = &discs,
        .all = .{ .button = create_all_button, .why = allWhy(names, six, all) },
        .totals = totals,
        .total = try std.fmt.allocPrint(a, "{d} in total", .{sum}),
        .note = total_note,
    }, .{});
}

// ---- Create ----

/// Create on the Change lane: `createArgs`'s JSON.
pub const create_change: changes.Change = .{ .label = "Discset", .screen = "discset", .run = &createRun };

/// What the page sent, once its shape, `which`, the level and the set numbers are checked.
const Shape = struct { uid: std.json.Value, which: u32, form: discform.Six };

/// {"uid","which","form"} and nothing else: `which` 0 (all six) or a disc's number, else
/// error.NotUnderstood.
fn shapeOf(a: std.mem.Allocator, args: std.json.Value) !Shape {
    if (args != .object or args.object.count() != 3) return error.NotUnderstood;
    const which = try changeparts.numberArg(args.object.get("which"));
    if (which > 6) return error.NotUnderstood;
    const six = try discform.parse(discform.Six, a, args.object.get("form") orelse return error.NotUnderstood);
    try validSix(six);
    return .{ .uid = args.object.get("uid") orelse return error.NotUnderstood, .which = which, .form = six };
}

/// What `discset.create` passes to the lane, from what the page sent: {"uid": the box's text,
/// "which","form"} becomes the same with the UID as a number. Anything off the form is
/// error.NotUnderstood; then a box holding no UID is error.NoUid.
pub fn createArgs(a: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const shape = try shapeOf(a, args);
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

/// Checks the form again, then sends one `create-equip` per disc in order, and stops at the first
/// refusal. The sets it needs must be in the build's list (else error.NotUnderstood) and every disc to
/// send must be ready (else the why is said as a warning and nothing is sent). Every command is built
/// before the first is sent, so once a disc exists only `changes.send` can fail. A refusal before any
/// disc was created is `ctl.explain`; after some were, the card says which exist and which don't. An
/// error Windows gives part-way says the same, then its own words. The player is kept once the
/// server took a disc.
fn createRun(ctx: changes.Context, args: std.json.Value) anyerror!void {
    const a = ctx.allocator;
    const shape = try shapeOf(a, args);
    const uid = try changeparts.numberArg(shape.uid);
    const six = shape.form;
    const names = ctx.names;
    const all = try verdicts(a, names, six);
    const first: usize = if (shape.which == 0) 0 else shape.which - 1;
    const last: usize = if (shape.which == 0) 6 else shape.which;

    const tables = try items_mod.load(a, ctx.io, try ctx.layout.serverSource(a, ctx.io, ctx.selection), names);
    const listed = try discscreen.setIdsIn(a, tables);
    for (first..last) |i| {
        if (halfSet(six, i)) |set| if (std.mem.indexOfScalar(u32, listed, set) == null) return error.NotUnderstood;
    }
    const waits = if (shape.which == 0) allWhy(names, six, all) else whyOf(all[first]);
    if (waits) |text| return ctx.events.say(.warning, "{s}", .{text});

    var commands: [6][]const []const u8 = undefined;
    for (first..last) |i| {
        const slot: u32 = @intCast(i + 1);
        commands[i] = try ctl.createEquip(a, uid, ctl.discId(halfSet(six, i).?, slot), six.level, all[i].ready.main, all[i].ready.substats);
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

// ---- tests ----

const actions = @import("characteractions.zig");
const characterscreen = @import("characterscreen.zig");
const World = @import("../setup.zig").World;
const testing = std.testing;
const parsed = characterscreen.parsed;
const get = characterscreen.get;

/// The build's sets: 317 has no name and no game info, 343 is listed twice.
const test_table =
    \\.{
    \\    .{ .id = 40000, .primary_condition = 2 },
    \\    .{ .id = 34300, .primary_condition = 2 },
    \\    .{ .id = 31700, .primary_condition = 2 },
    \\    .{ .id = 32800, .primary_condition = 2 },
    \\    .{ .id = 34300, .primary_condition = 2 },
    \\}
;

/// Gives a test world the made-up table and game info.
fn giveSets(a: std.mem.Allocator, world: *World) !void {
    try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = try discscreen.tablePath(a, world), .data = test_table });
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/gameinfo.json", .data = discscreen.test_info });
}

fn withSets(a: std.mem.Allocator) !*World {
    const world = try characterscreen.withCharacters(a, &.{try characterscreen.usualSave(a)});
    try giveSets(a, world);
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

fn expectBox(box: std.json.Value, half: []const u8, pc: []const u8, where: []const u8, title: []const u8) !void {
    try testing.expectEqualStrings(half, get(box, "half").string);
    try testing.expectEqualStrings(pc, get(box, "pc").string);
    try testing.expectEqualStrings(where, get(box, "where").string);
    try testing.expectEqualStrings(title, get(box, "title").string);
}

test "the two set boxes, empty and chosen" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    // Nothing chosen: two empty boxes, and the build's sets (343 once) for the picker.
    const empty = try viewOf(world, "{\"uid\":\"666\",\"four\":null,\"two\":null}");
    try testing.expectEqualStrings("317 328 343 400 ", try tileIds(a, empty));
    try testing.expect(get(empty, "empty") == .null);
    try testing.expect(get(empty, "no_uid") == .null);
    try testing.expectEqualStrings("tester", get(get(empty, "uid"), "name").string);
    try testing.expectEqualStrings("Type the player's UID first.", get(try viewOf(world, "{}"), "no_uid").string);
    const boxes = get(empty, "sets").array.items;
    try testing.expectEqual(@as(usize, 2), boxes.len);
    try expectBox(boxes[0], "four", "4pc", "Discs 1 to 4", "Choose the 4-piece set");
    try expectBox(boxes[1], "two", "2pc", "Discs 5 and 6", "Choose the 2-piece set");
    for (boxes) |box| {
        try testing.expect(get(box, "id") == .null);
        try testing.expect(get(box, "pic") == .null);
        try testing.expectEqualStrings("Choose a set", get(box, "name").string);
        try testing.expectEqualStrings("Click to choose a set", get(box, "hover").string);
        try testing.expectEqual(@as(usize, 0), get(box, "two").array.items.len);
        try testing.expectEqual(@as(usize, 0), get(box, "four").array.items.len);
    }

    // Two sets chosen: the 4-piece box shows both bonuses, the 2-piece box only its own.
    const chosen = get(try viewOf(world, "{\"uid\":\"666\",\"four\":343,\"two\":400}"), "sets").array.items;
    try expectBox(chosen[0], "four", "4pc", "Discs 1 to 4", "Choose the 4-piece set");
    try testing.expectEqual(@as(i64, 343), get(chosen[0], "id").integer);
    try testing.expectEqualStrings("Velvet Arc", get(chosen[0], "name").string);
    try testing.expectEqualStrings("Velvet Arc", get(get(chosen[0], "pic"), "name").string);
    try testing.expectEqualStrings("Click to choose another set\n\n2-piece: ATK +10%.\n\n4-piece: CRIT Rate +8%.", get(chosen[0], "hover").string);
    try testing.expectEqual(@as(usize, 1), get(chosen[0], "two").array.items.len);
    try testing.expectEqual(@as(usize, 2), get(chosen[0], "four").array.items.len);
    try testing.expectEqual(@as(i64, 400), get(chosen[1], "id").integer);
    try testing.expectEqualStrings("Dusk Choir", get(chosen[1], "name").string);
    try testing.expectEqualStrings("Click to choose another set\n\n2-piece: Anomaly +30\n\n4-piece: Only four.", get(chosen[1], "hover").string);
    try testing.expectEqual(@as(usize, 2), get(chosen[1], "two").array.items.len);
    try testing.expectEqualStrings("Anomaly ", get(get(chosen[1], "two").array.items[0], "text").string);
    try testing.expectEqual(@as(usize, 0), get(chosen[1], "four").array.items.len);

    // The same set in both boxes.
    const same = get(try viewOf(world, "{\"four\":343,\"two\":343}"), "sets").array.items;
    try testing.expectEqual(@as(i64, 343), get(same[0], "id").integer);
    try testing.expectEqual(@as(i64, 343), get(same[1], "id").integer);

    // A set the build lacks (but the server can hold) comes back not chosen; the other box stays.
    const lacks = get(try viewOf(world, "{\"four\":500,\"two\":328}"), "sets").array.items;
    try testing.expect(get(lacks[0], "id") == .null);
    try testing.expectEqualStrings("Choose a set", get(lacks[0], "name").string);
    try testing.expectEqualStrings("Click to choose a set", get(lacks[0], "hover").string);
    try testing.expectEqual(@as(i64, 328), get(lacks[1], "id").integer);
    // No game info for 328: the bonuses are empty and the hover is the name.
    try testing.expectEqualStrings("Click to choose another set", get(lacks[1], "hover").string);

    // What the page sends is read strictly; a number the server can't hold is refused everywhere.
    const refused = [_][]const u8{
        "{\"four\":99}",
        "{\"two\":655}",
        "{\"four\":34300}",
        "{\"four\":-1}",
        "{\"four\":\"343\"}",
        "{\"uid\":666}",
        "{\"selected\":343}",
        "[1]",
    };
    for (refused) |text| try testing.expectError(error.NotUnderstood, view(lookOf(world), try parsed(a, text)));
}

fn expectOptionValues(options: std.json.Value, first: []const u8, count: usize) !void {
    const items = options.array.items;
    try testing.expectEqual(count, items.len);
    try testing.expectEqualStrings(first, get(items[0], "value").string);
    try testing.expectEqualStrings("custom", get(items[items.len - 1], "value").string);
}

test "the blank form" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    for ([_][]const u8{ "{}", "{\"form\":null}", "null" }) |text| {
        const got = try formOf(world, text);
        try testing.expectEqual(@as(i64, 15), get(get(got, "form"), "level").integer);
        const row = get(got, "row");
        try testing.expectEqualStrings("level", get(row, "key").string);
        try testing.expectEqualStrings("Level, all six", get(row, "label").string);
        try testing.expectEqualStrings("step", get(row, "kind").string);
        try testing.expectEqual(@as(i64, 0), get(row, "min").integer);
        try testing.expectEqual(@as(i64, 15), get(row, "max").integer);
        try testing.expectEqual(@as(i64, 15), get(row, "start").integer);
        try testing.expectEqualStrings("", get(get(got, "stats").array.items[0], "value").string);
        try testing.expectEqualStrings("(none)", get(get(got, "stats").array.items[0], "label").string);
        try testing.expectEqual(@as(i64, 1), get(get(got, "rolls"), "min").integer);
        try testing.expectEqual(@as(i64, 6), get(get(got, "rolls"), "max").integer);

        const discs = get(got, "discs").array.items;
        try testing.expectEqual(@as(usize, 6), discs.len);
        const fixed = [_][]const u8{ "Flat HP", "Flat ATK", "Flat DEF" };
        for (discs, 0..) |disc, i| {
            try testing.expectEqual(@as(i64, @intCast(i + 1)), get(disc, "disc").integer);
            try testing.expectEqualStrings(try std.fmt.allocPrint(a, "Disc {d}", .{i + 1}), get(disc, "title").string);
            try testing.expectEqualStrings(if (i < 4) "four" else "two", get(disc, "half").string);
            try testing.expectEqualStrings("No set yet", get(disc, "set").string);
            try testing.expectEqual(@as(usize, 0), get(disc, "lines").array.items.len);
            try testing.expectEqualStrings("No substats yet", get(disc, "none").string);
            try testing.expectEqualStrings(if (i < 4) "Choose the 4-piece set first." else "Choose the 2-piece set first.", get(disc, "why").string);
            if (i < 3) {
                try testing.expectEqualStrings(fixed[i], get(disc, "main").string);
                try testing.expect(get(disc, "mains") == .null);
            } else {
                try testing.expect(get(disc, "main") == .null);
                const mains = get(disc, "mains");
                try testing.expectEqualStrings("(choose a main stat)", get(mains.array.items[0], "label").string);
                try expectOptionValues(mains, "", mains.array.items.len);
            }
        }
        // Disc 4 has six main stats, each list with the blank row and Custom….
        try testing.expectEqual(@as(usize, 1 + 6 + 1), get(discs[3], "mains").array.items.len);

        try testing.expectEqualStrings("Create all six", get(get(got, "all"), "button").string);
        try testing.expectEqualStrings("Choose both sets and the main stats for discs 4 to 6 first.", get(get(got, "all"), "why").string);
        const totals = get(got, "totals").array.items;
        try testing.expectEqual(@as(usize, 10), totals.len);
        for (totals) |entry| try testing.expectEqual(@as(i64, 0), get(entry, "count").integer);
        try testing.expectEqualStrings("0 in total", get(got, "total").string);
        try testing.expectEqualStrings("Counts include each substat's first roll. A substat set to 1 has only that first roll. 1 is the lowest you can set, because the game shows 0 for a substat with no rolls.", get(got, "note").string);
    }
}

test "each disc's rolls and the totals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    const got = try formOf(world,
        \\{"form":{"four":328,"two":317,"discs":[
        \\ {"subs":[{"pick":"21103","rolls":3},{"pick":"21103","rolls":2},{"pick":"","rolls":4}]},
        \\ {"subs":[{"pick":"12102","rolls":1}]},
        \\ {},
        \\ {"main":{"pick":"20103"},"subs":[{"pick":"custom","id":"777","value":"5","rolls":4}]}]}}
    );
    const discs = get(got, "discs").array.items;
    // Crit DMG twice on disc 1 is one line of 5; the (none) row isn't counted.
    const lines = get(discs[0], "lines").array.items;
    try testing.expectEqual(@as(usize, 1), lines.len);
    try testing.expectEqualStrings("Crit DMG", get(lines[0], "label").string);
    try testing.expectEqual(@as(i64, 5), get(lines[0], "count").integer);
    try testing.expectEqualStrings("ATK%", get(get(discs[1], "lines").array.items[0], "label").string);
    try testing.expectEqual(@as(usize, 0), get(discs[2], "lines").array.items.len);
    try testing.expectEqualStrings("Stat 777", get(get(discs[3], "lines").array.items[0], "label").string);

    // The ten in the spec's order, then the custom one; main stats don't count.
    const want = [_]struct { []const u8, i64 }{
        .{ "Crit DMG", 5 }, .{ "Crit Rate", 0 }, .{ "ATK%", 1 },     .{ "Anomaly Proficiency", 0 },
        .{ "HP%", 0 },      .{ "DEF%", 0 },      .{ "Flat ATK", 0 }, .{ "Flat HP", 0 },
        .{ "Flat DEF", 0 }, .{ "Flat PEN", 0 },  .{ "Stat 777", 4 },
    };
    const totals = get(got, "totals").array.items;
    try testing.expectEqual(want.len, totals.len);
    for (want, totals) |expected, entry| {
        try testing.expectEqualStrings(expected[0], get(entry, "label").string);
        try testing.expectEqual(expected[1], get(entry, "count").integer);
    }
    try testing.expectEqualStrings("10 in total", get(got, "total").string);
}

fn discWhy(got: std.json.Value, disc: usize) std.json.Value {
    return get(get(got, "discs").array.items[disc], "why");
}

test "what each button waits for" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    // Only the 4-piece set: discs 1 to 3 are ready, 4 waits for its main stat, 5 and 6 for the set.
    const four = try formOf(world, "{\"form\":{\"four\":328}}");
    for (0..3) |i| try testing.expect(discWhy(four, i) == .null);
    try testing.expectEqualStrings("Choose disc 4's main stat first.", discWhy(four, 3).string);
    try testing.expectEqualStrings("Choose the 2-piece set first.", discWhy(four, 4).string);
    try testing.expectEqualStrings("Choose the 2-piece set first.", discWhy(four, 5).string);
    try testing.expectEqualStrings("Astral Voice", get(get(four, "discs").array.items[0], "set").string);
    try testing.expectEqualStrings("Dusk Choir", get(get(try formOf(world, "{\"form\":{\"two\":400}}"), "discs").array.items[5], "set").string);
    const all_waits = "Choose both sets and the main stats for discs 4 to 6 first.";
    try testing.expectEqualStrings(all_waits, get(get(four, "all"), "why").string);

    // Only the 2-piece set: discs 1 to 4 wait for the 4-piece set, 5 and 6 for their main stats.
    const two = try formOf(world, "{\"form\":{\"two\":317}}");
    try testing.expectEqualStrings("Choose the 4-piece set first.", discWhy(two, 0).string);
    try testing.expectEqualStrings("Choose disc 5's main stat first.", discWhy(two, 4).string);

    // Both sets, the three main stats: everything is ready.
    const ready_text =
        \\{"form":{"four":328,"two":317,"discs":[{},{},{},{"main":{"pick":"20103"}},{"main":{"pick":"11102"}},{"main":{"pick":"11102"}}]}}
    ;
    const ready = try formOf(world, ready_text);
    for (0..6) |i| try testing.expect(discWhy(ready, i) == .null);
    try testing.expect(get(get(ready, "all"), "why") == .null);

    // A bad Custom… on disc 2: its own why and Create all's, the others fine.
    const bad = try formOf(world,
        \\{"form":{"four":328,"two":317,"discs":[{},{"subs":[{"pick":"custom","id":"777"}]},{},{"main":{"pick":"20103"}},{"main":{"pick":"11102"}},{"main":{"pick":"11102"}}]}}
    );
    const custom_why = "Disc 2's Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.";
    try testing.expect(discWhy(bad, 0) == .null);
    try testing.expectEqualStrings(custom_why, discWhy(bad, 1).string);
    for ([_]usize{ 2, 3, 4, 5 }) |i| try testing.expect(discWhy(bad, i) == .null);
    try testing.expectEqualStrings(custom_why, get(get(bad, "all"), "why").string);

    // A main stat still missing outranks that on Create all.
    const both = try formOf(world, "{\"form\":{\"four\":328,\"two\":317,\"discs\":[{},{\"subs\":[{\"pick\":\"custom\"}]}]}}");
    try testing.expectEqualStrings(all_waits, get(get(both, "all"), "why").string);
    try testing.expectEqualStrings(custom_why, discWhy(both, 1).string);

    // A Custom… main on disc 4 finishes it.
    const custom_main = try formOf(world,
        \\{"form":{"four":328,"two":317,"discs":[{},{},{},{"main":{"pick":"custom","id":"9","value":"5"}},{"main":{"pick":"11102"}},{"main":{"pick":"11102"}}]}}
    );
    try testing.expect(get(get(custom_main, "all"), "why") == .null);
}

test "the form takes only what it offers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    const refused = [_][]const u8{
        "{\"form\":{\"level\":16}}",
        "{\"form\":{\"level\":-1}}",
        "{\"form\":{\"four\":99}}",
        "{\"form\":{\"two\":655}}",
        "{\"form\":{\"four\":\"328\"}}",
        "{\"form\":{\"discs\":[{},{},{},{},{},{},{}]}}",
        "{\"form\":{\"discs\":[{\"main\":{\"pick\":\"20103\"}}]}}",
        "{\"form\":{\"discs\":[{},{},{},{\"main\":{\"pick\":\"99999\"}}]}}",
        "{\"form\":{\"discs\":[{},{},{},{\"main\":{\"pick\":\"020103\"}}]}}",
        "{\"form\":{\"discs\":[{\"subs\":[{\"pick\":\"31503\"}]}]}}",
        "{\"form\":{\"discs\":[{},{},{},{},{},{\"subs\":[{\"rolls\":0}]}]}}",
        "{\"form\":{\"discs\":[{},{},{},{},{},{\"subs\":[{\"rolls\":7}]}]}}",
        "{\"form\":{\"slot\":1}}",
        "{\"form\":null,\"more\":1}",
        "{\"other\":1}",
        "[1]",
    };
    for (refused) |text| try testing.expectError(error.NotUnderstood, form(lookOf(world), try parsed(a, text)));
    // The edges are offered.
    const edge = try formOf(world, "{\"form\":{\"four\":100,\"two\":654,\"level\":0}}");
    try testing.expectEqual(@as(i64, 0), get(get(edge, "form"), "level").integer);
}

/// The six discs for sets 328 and 317 at level 15, with the three main stats chosen.
const ready_form =
    \\{"four":328,"two":317,"level":15,"discs":[{},{},{},{"main":{"pick":"20103"}},{"main":{"pick":"11102"}},{"main":{"pick":"11102"}}]}
;

/// A bench with the made-up sets in its world.
fn bench(b: *actions.Bench) !void {
    // The save is written into the world, so it can go once `init` has it.
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    try b.init(&.{try characterscreen.usualSave(scratch.allocator())});
    errdefer b.deinit();
    try giveSets(b.arena.allocator(), b.world);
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
    try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":true}", try b.changed());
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
    try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":true}", try b.changed());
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
    try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":false}", try b.changed());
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
    try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":false}", try b.changed());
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
    try testing.expect(std.mem.startsWith(u8, edge, "{\"uid\":666,\"which\":6,\"form\":{\"four\":100,\"two\":654,\"level\":0,"));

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
        // A disc with a fixed main stat offers no Custom… main either.
        "{\"uid\":\"666\",\"which\":2,\"form\":{\"four\":328,\"discs\":[{},{\"main\":{\"pick\":\"custom\",\"id\":\"7\",\"value\":\"1\"}}]}}",
    };
    for (off_list) |text| {
        try create(&b, text);
        try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":false}", try b.changed());
    }
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqual(@as(?u32, null), (try b.world.state()).answers.last_uid);

    // Not finished: the card says why, and nothing goes.
    try createWith(&b, "666", 0, "{\"four\":328,\"two\":317}");
    try testing.expectEqualStrings("Choose both sets and the main stats for discs 4 to 6 first.", try b.card());
    try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":false}", try b.changed());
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

test "no game info and no table" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withSets(a);
    defer world.deinit();

    // No gameinfo.json: names from names.json, no bonuses, the hover is the name.
    try world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/gameinfo.json");
    const bare = try viewOf(world, "{\"four\":343,\"two\":400}");
    try testing.expectEqualStrings("317 328 343 400 ", try tileIds(a, bare));
    const boxes = get(bare, "sets").array.items;
    try testing.expectEqualStrings("Rank Stele", get(boxes[0], "name").string);
    try testing.expectEqualStrings("Click to choose another set", get(boxes[0], "hover").string);
    try testing.expectEqual(@as(usize, 0), get(boxes[0], "two").array.items.len);
    try testing.expectEqual(@as(usize, 0), get(boxes[0], "four").array.items.len);
    try testing.expect(get(get(boxes[0], "pic"), "picture") == .null);
    try testing.expectEqualStrings("R", get(get(boxes[0], "pic"), "letter").string);
    try testing.expectEqualStrings("Disc set 400", get(boxes[1], "name").string);

    // No table either: no tiles and the sentence; no set can be chosen, and the form still works.
    try std.Io.Dir.cwd().deleteFile(testing.io, try discscreen.tablePath(a, world));
    const none = try viewOf(world, "{\"four\":343,\"two\":400}");
    try testing.expectEqual(@as(usize, 0), get(none, "tiles").array.items.len);
    try testing.expectEqualStrings("This build's disc sets couldn't be read. On Drive disc you can still open one by its ID.", get(none, "empty").string);
    for (get(none, "sets").array.items) |box| {
        try testing.expect(get(box, "id") == .null);
        try testing.expectEqualStrings("Choose a set", get(box, "name").string);
    }
    try testing.expectEqualStrings("Choose both sets and the main stats for discs 4 to 6 first.", get(get(try formOf(world, "{}"), "all"), "why").string);

    // A set that is chosen but not listed is refused by Create, with nothing sent.
    var b: actions.Bench = undefined;
    try bench(&b);
    defer b.deinit();
    try std.Io.Dir.cwd().deleteFile(testing.io, try discscreen.tablePath(b.arena.allocator(), b.world));
    try createWith(&b, "666", 0, ready_form);
    try testing.expectEqualStrings("", try b.commands());
    try testing.expectEqualStrings("{\"screen\":\"discset\",\"ok\":false}", try b.changed());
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
