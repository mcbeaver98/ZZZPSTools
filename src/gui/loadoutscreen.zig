//! The Loadout screen's looks (its design, 4, 6 and 8): `loadout.view` gives the player line and what the
//! boxes to choose from hold, and `loadout.form` does what was clicked, settles the form and words all of it:
//! the boxes, the rolls and why one more can't be added, the stats, and what putting it on would do. No
//! window code, and both write nothing.

const std = @import("std");
const discstats = @import("../discstats.zig");
const gameinfo = @import("../gameinfo.zig");
const names_mod = @import("../names.zig");
const puton = @import("../puton.zig");
const sheet = @import("../sheet.zig");
const sourcetable = @import("../sourcetable.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const characterscreen = @import("characterscreen.zig");
const discform = @import("discform.zig");
const discscreen = @import("discscreen.zig");
const loadoutform = @import("loadoutform.zig");
const rollrules = @import("rollrules.zig");
const savesscreen = @import("savesscreen.zig");
const wenginescreen = @import("wenginescreen.zig");
const worker = @import("worker.zig");

// ---- the words (Appendix A) ----

const pick_hover = "Click to choose another one";
const who_hover = "Click to choose someone else, or the same one again to put back what they have on.";
const no_character = "Choose a character first.";
const no_set_yet = "No set yet";
const no_main_yet = "No main stat yet";
const no_substats = "No substats";
const different_sets = "Different sets";
const stats_missing = "This build's stats couldn't be read, so they can't be shown.";
const six_most = "6 is the most on one line: with more, the game shows 0.";
const standard_hover = "28 added rolls, 48 in total, and at most 14 on one substat, as on ZZZ Combat Analytics. Off, every line can have 6.";
const plus_hover = "Adds 2 to the most this substat can have, up to 14. It only helps one that is also a main stat.";
const all_engines_note = "Any character can wear any W-Engine, but its effect only works for its own specialty.";
const refused_text = "This server won't put on a Custom… stat, or a disc with the same substat twice. Create the discs instead, and put them on in the game.";

/// The two set boxes.
const Spec = struct { pc: []const u8, where: []const u8, title: []const u8, first: []const u8, discs: [2]usize };
const four_spec: Spec = .{ .pc = "4pc", .where = "Discs 1 to 4", .title = "Choose the 4-piece set", .first = "Choose the 4-piece set first.", .discs = .{ 0, 4 } };
const two_spec: Spec = .{ .pc = "2pc", .where = "Discs 5 and 6", .title = "Choose the 2-piece set", .first = "Choose the 2-piece set first.", .discs = .{ 4, 6 } };

// ---- what a look reads ----

const Here = struct {
    build: changeparts.Build,
    a: std.mem.Allocator,
    /// The build's stat tables, or null when they can't be read.
    tables: ?sheet.Tables,
    /// What the form's clicks read, with the player's save.
    form: loadoutform.Here,

    fn open(build: changeparts.Build, uid_text: []const u8) !Here {
        const look = build.look;
        const a = look.allocator;
        const tables = try sheet.load(a, look.io, try look.layout.serverCode(a, look.io, build.selection));
        const saved: characterscreen.Saved = if (changeparts.parseUid(uid_text)) |uid| try characterscreen.savedIn(a, look.io, look.layout, build.tables, uid) else .no_uid;
        return .{ .build = build, .a = a, .tables = tables, .form = .{ .a = a, .names = build.names, .tables = tables, .saved = saved, .sent = &look.changes.sent, .put_on = &look.changes.put_on } };
    }

    fn agent(self: Here, id: u32) !gameinfo.Agent {
        return self.build.info.agents.map.get(try std.fmt.allocPrint(self.a, "{d}", .{id})) orelse .{};
    }

    /// The server's own word for it, else the game info's.
    fn specialty(self: Here, id: u32) !?[]const u8 {
        if (self.tables) |tables| if (sheet.kindOf(tables, id)) |kind| if (sheet.specialtyOf(kind.weapon_type)) |word| return word;
        return (try self.agent(id)).specialty;
    }

    fn attribute(self: Here, id: u32) !?[]const u8 {
        if (self.tables) |tables| if (sheet.kindOf(tables, id)) |kind| if (sheet.attributeOf(kind.element)) |word| return word;
        return (try self.agent(id)).attribute;
    }

    fn name(self: Here, id: u32) ![]const u8 {
        return characterscreen.nameIn(self.a, self.build.names, id);
    }

    /// The W-Engine made for a character, or null when it isn't known.
    fn signature(self: Here, id: u32) ?u32 {
        return sheet.signatureOf(self.tables orelse return null, id);
    }

    /// Why there's no save to read, in Character's words; null when there is one, or no UID.
    fn noSave(self: Here) !?[]const u8 {
        return switch (self.form.saved) {
            .no_uid, .found => null,
            .no_save => |uid| try std.fmt.allocPrint(self.a, characterscreen.no_save_text, .{uid}),
            .being_written => |uid| try std.fmt.allocPrint(self.a, characterscreen.being_written_text, .{uid}),
        };
    }
};

// ---- the view: what the boxes hold ----

const ViewArgs = struct { uid: []const u8 = "", who: ?u32 = null, all: bool = false };

const ViewReply = struct {
    uid: changeparts.UidOut,
    no_uid: ?[]const u8,
    who: struct { title: []const u8, tiles: []const changeparts.Tile, empty: ?[]const u8 },
    engines: struct { title: []const u8, tiles: []const changeparts.Tile, chips: []const changeparts.ChipOut, note: ?[]const u8, empty: ?[]const u8 },
    sets: struct { four: []const u8, two: []const u8, tiles: []const changeparts.Tile, empty: ?[]const u8 },
};

/// The `loadout.view` look. Args: {"uid": the box's text, "who": the character picked|null, "all": every
/// W-Engine instead of their specialty's}. Reply: {"uid":{"name","note"},"no_uid":text|null,"who":{"title",
/// "tiles","empty"} (everyone in the save, highest ID first),"engines":{"title","tiles","chips","note","empty"}
/// (their own first),"sets":{"four","two","tiles","empty"}}. error.NotSetUp with nothing set up, and
/// error.NotUnderstood for anything else the page sends. It writes nothing.
pub fn view(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    const want = try discform.parse(ViewArgs, a, args);
    if (want.who) |id| if (!changeparts.inRange(.character, id)) return error.NotUnderstood;
    var build = try changeparts.Build.open(look);
    defer build.close();
    const here = try Here.open(build, want.uid);

    var people: std.ArrayList(changeparts.Tile) = .empty;
    if (here.form.saved == .found) {
        var ids: std.ArrayList(u32) = .empty;
        for (here.form.saved.found.save.characters) |who| if (std.mem.indexOfScalar(u32, ids.items, who.id) == null) try ids.append(a, who.id);
        std.mem.sort(u32, ids.items, {}, std.sort.desc(u32));
        for (ids.items) |id| try people.append(a, try characterscreen.tileIn(build, here.form.saved, id));
    }

    const own = if (want.who) |id| here.signature(id) else null;
    const kind = if (want.who) |id| try here.specialty(id) else null;
    const listed = try wenginescreen.gridIds(a, build);
    var theirs: usize = 0;
    var engines: std.ArrayList(changeparts.Tile) = .empty;
    var i = listed.len;
    while (i > 0) {
        i -= 1;
        if (try ofSpecialty(here, listed[i], kind)) theirs += 1;
    }
    // Without the game info no W-Engine's specialty is known.
    const every = want.all or theirs == 0;
    i = listed.len;
    while (i > 0) {
        i -= 1;
        const id = listed[i];
        if (!every and !try ofSpecialty(here, id, kind)) continue;
        const label = try wenginescreen.nameIn(a, build.names, id);
        const tile: changeparts.Tile = .{ .id = id, .pic = battlecard.pic(build.words, .w_engine, id, label), .sub = if (own == id) "Signature" else null, .locked = false, .hover = label };
        if (own == id) try engines.insert(a, 0, tile) else try engines.append(a, tile);
    }
    var chips: std.ArrayList(changeparts.ChipOut) = .empty;
    if (theirs > 0) try chips.append(a, .{ .value = "own", .label = kind.?, .icon = null, .on = !every });
    try chips.append(a, .{ .value = "all", .label = "All", .icon = null, .on = every });

    const sets = try discscreen.setTiles(build);
    return std.json.Stringify.valueAlloc(a, ViewReply{
        .uid = try changeparts.uidOut(build, want.uid),
        .no_uid = if (changeparts.parseUid(want.uid) == null) changeparts.no_uid_text else null,
        .who = .{ .title = "Choose a character", .tiles = people.items, .empty = try here.noSave() },
        .engines = .{
            .title = if (want.who) |id| try std.fmt.allocPrint(a, "Choose a W-Engine for {s}", .{try here.name(id)}) else "Choose a W-Engine",
            .tiles = engines.items,
            .chips = chips.items,
            .note = if (every and theirs > 0) all_engines_note else null,
            .empty = if (listed.len == 0) "This build's W-Engines couldn't be read." else null,
        },
        .sets = .{
            .four = four_spec.title,
            .two = two_spec.title,
            .tiles = sets,
            .empty = if (sets.len == 0) "This build's disc sets couldn't be read. On Drive disc you can still open one by its ID." else null,
        },
    }, .{});
}

fn ofSpecialty(here: Here, id: u32, kind: ?[]const u8) !bool {
    const wanted = kind orelse return false;
    const info = here.build.info.w_engines.map.get(try std.fmt.allocPrint(here.a, "{d}", .{id})) orelse return false;
    return std.mem.eql(u8, info.specialty orelse return false, wanted);
}

// ---- the form, worded ----

/// One of the four boxes at the top.
const Box = struct {
    id: ?u32 = null,
    pic: ?battlecard.Pic = null,
    name: []const u8,
    lines: []const []const u8 = &.{},
    pc: ?[]const u8 = null,
    where: ?[]const u8 = null,
    two: []const changeparts.SpanOut = &.{},
    four: []const changeparts.SpanOut = &.{},
    hover: []const u8,
    off: bool = false,
};
const EngineRows = struct { level: changeparts.FormRow, phase: changeparts.FormRow, modification: []const u8 };
const MainOut = struct { disc: usize, label: []const u8, options: []const discform.Option };
/// `sum` is what the rolls add up to, `low` a most below 14, and `more` why one more can't be added.
const RollOut = struct { key: u32, label: []const u8, sum: []const u8, count: u32, limit: ?u32, low: bool, over: bool, more: ?[]const u8 };
const Effective = struct { label: []const u8, options: []const discform.Option };
const Plus = struct { label: []const u8, hover: []const u8, options: []const discform.Option };
const SheetOut = struct {
    title: []const u8,
    rows: []const sheet.Row = &.{},
    note: ?[]const u8 = null,
    /// The save is being written: the page keeps the stats it shows.
    wait: bool = false,
};
/// `more` is why each of its four lines can't have one more roll.
const DiscOut = struct {
    disc: usize,
    title: []const u8,
    set: []const u8,
    pic: ?battlecard.Pic,
    main: []const u8,
    mark: ?[]const u8,
    lines: []const discform.Count,
    none: []const u8,
    why: ?[]const u8,
    more: [4]?[]const u8,
};
const FormReply = struct {
    form: loadoutform.Form,
    who: Box,
    engine: Box,
    four: Box,
    two: Box,
    engine_rows: ?EngineRows,
    no_engine: ?[]const u8,
    mains: []const MainOut,
    stats: []const discform.Option,
    line_rolls: struct { min: u32, max: u32 },
    rolled: struct { title: []const u8, text: []const u8, part: u32, over: bool },
    rolls: []const RollOut,
    standard: struct { label: []const u8, hover: []const u8, effective: Effective, plus: ?Plus, over: ?[]const u8 },
    sheet: SheetOut,
    level: changeparts.FormRow,
    put: struct { label: []const u8, why: ?[]const u8, note: []const u8 },
    all: struct { label: []const u8, why: ?[]const u8 },
    discs: []const DiscOut,
};

/// The `loadout.form` look. Args: {"uid": the box's text, "form": what the page has|null for a new one, "acts":
/// what was clicked since, in order (`loadoutform.Act`)}. Reply: the form settled, and everything the page
/// draws of it (`FormReply`). A character the save doesn't have, and a set the build doesn't list, come back as
/// not chosen. error.NotSetUp with nothing set up, and error.NotUnderstood for anything the form doesn't offer.
/// It writes nothing.
pub fn form(look: worker.Look, args: std.json.Value) anyerror![]const u8 {
    const a = look.allocator;
    var uid: []const u8 = "";
    var sent: std.json.Value = .null;
    var clicked: ?std.json.Value = null;
    switch (args) {
        .null => {},
        .object => |object| {
            var it = object.iterator();
            while (it.next()) |entry| {
                const key = entry.key_ptr.*;
                if (std.mem.eql(u8, key, "uid")) {
                    uid = try changeparts.stringOf(entry.value_ptr.*);
                } else if (std.mem.eql(u8, key, "form")) {
                    sent = entry.value_ptr.*;
                } else if (std.mem.eql(u8, key, "acts")) {
                    clicked = entry.value_ptr.*;
                } else return error.NotUnderstood;
            }
        },
        else => return error.NotUnderstood,
    }
    const acts = try loadoutform.actsOf(a, clicked);

    var build = try changeparts.Build.open(look);
    defer build.close();
    const here = try Here.open(build, uid);
    var now = if (sent == .null) try loadoutform.blank(a, build.names) else try loadoutform.parse(a, sent);
    try loadoutform.validate(a, build.names, now);
    try settle(here, &now);
    for (acts) |act| try loadoutform.apply(here.form, &now, act);

    const added = rollrules.addedOf(build.names, &now.discs);
    const total = rollrules.totalOf(build.names, &now.discs);
    const over = try rollrules.over(a, build.names, &now.discs, now.rules());
    const put = try putOf(here.form, now, .{
        .strict = sourcetable.of(build.selection.source).strict_loadout,
        .w_engines = try wenginescreen.gridIds(a, build),
        .disc_sets = try discscreen.setIds(a, build),
    });
    return std.json.Stringify.valueAlloc(a, FormReply{
        .form = now,
        .who = try whoBox(here, now),
        .engine = try engineBox(here, now),
        .four = try setBox(here, now, four_spec, now.four),
        .two = try setBox(here, now, two_spec, now.two),
        .engine_rows = if (now.engine) |engine| .{
            .level = .{ .key = "level", .label = "Level", .kind = .step, .min = 1, .max = 60, .start = 60 },
            .phase = .{ .key = "phase", .label = "Phase", .kind = .seg, .min = 1, .max = 5, .start = 1 },
            .modification = try std.fmt.allocPrint(a, "Modification {d}", .{loadoutform.engineOf(engine).star}),
        } else null,
        .no_engine = if (now.engine != null) null else if (now.who == null) "Choose a character to change their W-Engine." else "Choose a W-Engine first.",
        .mains = try mainsOut(here),
        .stats = try discform.subOptions(a, build.names),
        .line_rolls = .{ .min = 1, .max = discstats.max_rolls },
        .rolled = .{
            .title = "Rolls for the whole set",
            .text = if (now.standard) try std.fmt.allocPrint(a, "{d} of {d} added \u{b7} {d} in total", .{ added, rollrules.added_most, total }) else try std.fmt.allocPrint(a, "{d} in total", .{total}),
            .part = @min(100, added * 100 / rollrules.added_most),
            .over = over != null,
        },
        .rolls = try rollsOut(here, now),
        .standard = .{ .label = "TC standard", .hover = standard_hover, .effective = try effectiveOut(here), .plus = if (now.standard and now.effective == 2) try plusOut(here) else null, .over = over },
        .sheet = try sheetOut(here, now),
        .level = .{ .key = "level", .label = "Disc level, all six", .kind = .step, .min = 0, .max = discstats.max_level, .start = discstats.max_level },
        .put = .{
            .label = if (now.who) |id| try std.fmt.allocPrint(a, "Put on {s}", .{try here.name(id)}) else "Put on a character",
            .why = put.why,
            .note = if (put.needs != null and (put.why == null or put.all_on)) try noteOf(a, put.needs.?) else "",
        },
        .all = .{ .label = "Create all six", .why = try allWhy(a, build.names, now) },
        .discs = try discsOut(here, now, put.needs),
    }, .{});
}

/// Lets go of a character the player's save doesn't have, and their W-Engine with them: only once a save was
/// read, so a slip in the UID box loses nothing. A set the build doesn't list leaves its box, and its discs keep
/// it as their own: someone can wear one that only a newer version has. Not when no set could be read.
fn settle(here: Here, now: *loadoutform.Form) !void {
    if (now.who) |id| if (here.form.saved == .found and here.form.saved.found.save.character(id) == null) {
        now.who = null;
    };
    if (now.who == null) now.engine = null;
    const listed = try discscreen.setIds(here.a, here.build);
    if (listed.len == 0) return;
    for ([_]*?u32{ &now.four, &now.two }, [_]Spec{ four_spec, two_spec }) |set, spec| if (set.*) |id| {
        if (std.mem.indexOfScalar(u32, listed, id) != null) continue;
        set.* = null;
        for (now.own[spec.discs[0]..spec.discs[1]]) |*own| if (own.* == null) {
            own.* = id;
        };
    };
}

fn whoBox(here: Here, now: loadoutform.Form) !Box {
    const a = here.a;
    const id = now.who orelse return .{ .name = "Choose a character", .lines = &.{"To see their stats, and to put gear on them"}, .hover = "Click to choose a character", .off = here.form.saved == .no_uid };
    var lines: std.ArrayList([]const u8) = .empty;
    const facts = try changeparts.factsLine(a, &.{ try here.attribute(id), try here.specialty(id) }, null);
    if (facts.len > 0) try lines.append(a, facts);
    if (loadoutform.whoOf(here.form, id)) |who| try lines.append(a, try std.fmt.allocPrint(a, "Level {d} \u{b7} Core Skill {d}", .{ who.level, who.core }));
    const name = try here.name(id);
    // Their gear is the save's, so its age says how much it can lag behind the game.
    var hover: []const u8 = who_hover;
    if (here.form.saved == .found) {
        const found = here.form.saved.found;
        const look = here.build.look;
        const when = try savesscreen.savedText(a, look.system.localTime(found.modified), look.system.localTime(look.now).year);
        hover = try std.fmt.allocPrint(a, who_hover ++ "\n\n" ++ characterscreen.saved_text, .{ found.uid, when });
    }
    return .{ .id = id, .pic = battlecard.pic(here.build.words, .agent, id, name), .name = name, .lines = lines.items, .hover = hover };
}

fn engineBox(here: Here, now: loadoutform.Form) !Box {
    const a = here.a;
    const who = now.who orelse return .{ .name = "W-Engine", .lines = &.{"Choose a character first"}, .hover = no_character, .off = true };
    const engine = now.engine orelse return .{ .name = "No W-Engine", .lines = &.{"Click to choose one"}, .hover = "Click to choose a W-Engine" };
    const worn = loadoutform.engineOf(engine);
    var lines: std.ArrayList([]const u8) = .empty;
    try lines.append(a, try std.fmt.allocPrint(a, "{s}Phase {d}", .{ if (here.signature(who) == engine.id) "Signature \u{b7} " else "", engine.phase }));
    if (here.tables) |tables| if (try sheet.engineText(a, tables, .{ .id = worn.id, .level = worn.level, .star = worn.star })) |text| try lines.append(a, text);
    const name = try wenginescreen.nameIn(a, here.build.names, engine.id);
    return .{ .id = engine.id, .pic = battlecard.pic(here.build.words, .w_engine, engine.id, name), .name = name, .lines = lines.items, .hover = pick_hover };
}

/// A set's box, with its bonuses; the 2-piece box shows only that one, and its hover both. Discs loaded with sets
/// of their own say so until one is picked, unless they're all the same one.
fn setBox(here: Here, now: loadoutform.Form, spec: Spec, set: ?u32) !Box {
    const a = here.a;
    const id = set orelse loadoutform.oneSet(now.own[spec.discs[0]..spec.discs[1]]) orelse {
        const own = for (now.own[spec.discs[0]..spec.discs[1]]) |one| {
            if (one != null) break true;
        } else false;
        return .{ .pc = spec.pc, .where = spec.where, .name = if (own) different_sets else "Choose a set", .hover = if (own) "Click to choose one set for them" else "Click to choose a set" };
    };
    const name = try discscreen.setName(a, here.build.names, id);
    const info = try discscreen.infoOf(here.build, id) orelse gameinfo.DiscSet{};
    return .{
        .id = id,
        .pic = battlecard.pic(here.build.words, .disc_set, id, name),
        .name = name,
        .pc = spec.pc,
        .where = spec.where,
        .two = try changeparts.spansOut(a, info.two, here.build.info.terms),
        .four = if (spec.discs[0] == 0) try changeparts.spansOut(a, info.four, here.build.info.terms) else &.{},
        .hover = try std.mem.concat(a, u8, &.{ "Click to choose another set", try changeparts.bonusLines(a, info) }),
    };
}

fn mainsOut(here: Here) ![]const MainOut {
    const out = try here.a.alloc(MainOut, 3);
    for (out, 4..) |*main, slot| main.* = .{
        .disc = slot,
        .label = try std.fmt.allocPrint(here.a, "Disc {d}", .{slot}),
        .options = try discform.mainOptions(here.a, here.build.names, @intCast(slot), "(choose)"),
    };
    return out;
}

fn rollsOut(here: Here, now: loadoutform.Form) ![]const RollOut {
    const a = here.a;
    const names = here.build.names;
    const out = try a.alloc(RollOut, names.roll_order.len);
    for (names.roll_order, out) |key, *one| {
        const count = rollrules.rollsOf(&now.discs, key);
        const limit = rollrules.limitOf(names, &now.discs, now.rules(), key);
        var amount: u32 = 0;
        for (now.discs) |disc| for (disc.subs) |sub| if (discform.subKey(sub) == key) if (discform.subOf(names, sub)) |property| {
            amount += property.value * property.amount;
        };
        one.* = .{
            .key = key,
            .label = try discform.labelOf(a, names, key),
            .sum = if (count == 0) "" else try sheet.amountText(a, key, amount),
            .count = count,
            .limit = limit,
            .low = if (limit) |most| most < rollrules.stat_most else false,
            .over = if (limit) |most| count > most else false,
            .more = try rollrules.whyNotMore(a, names, &now.discs, now.rules(), key),
        };
    }
    return out;
}

fn effectiveOut(here: Here) !Effective {
    return .{ .label = "Effective substats", .options = try here.a.dupe(discform.Option, &.{ .{ .value = "3", .label = "3 or more" }, .{ .value = "2", .label = "2" } }) };
}

/// "(none)" and the ten substats.
fn plusOut(here: Here) !Plus {
    const options = try here.a.alloc(discform.Option, 1 + here.build.names.roll_order.len);
    options[0] = .{ .value = "", .label = "(none)" };
    for (here.build.names.roll_order, options[1..]) |key, *option| option.* = .{ .value = try std.fmt.allocPrint(here.a, "{d}", .{key}), .label = try discform.labelOf(here.a, here.build.names, key) };
    return .{ .label = "+2 rolls on", .hover = plus_hover, .options = options };
}

fn sheetOut(here: Here, now: loadoutform.Form) !SheetOut {
    const a = here.a;
    const id = now.who orelse return .{ .title = "Stats with this gear", .note = "Choose a character to see their stats, as the game shows them." };
    var out: SheetOut = .{ .title = try std.fmt.allocPrint(a, "{s}'s stats with this gear", .{try here.name(id)}) };
    if (here.form.saved != .found) {
        out.wait = true;
        return out;
    }
    if (here.tables) |tables| if (loadoutform.whoOf(here.form, id)) |who| {
        const engine: ?sheet.Engine = if (now.engine) |one| blk: {
            const worn = loadoutform.engineOf(one);
            break :blk .{ .id = worn.id, .level = worn.level, .star = worn.star };
        } else null;
        if (try sheet.work(a, tables, here.build.names.conversions, who, engine, try loadoutform.sheetGear(a, here.build.names, now))) |stats| {
            out.rows = try sheet.rows(a, stats);
            return out;
        }
    };
    out.note = stats_missing;
    return out;
}

/// What putting the form on would do: why it can't be yet, what each item needs once that can be told, and
/// whether all of it is on already.
const Put = struct { why: ?[]const u8, needs: ?puton.Needs = null, all_on: bool = false };

fn putOf(here: loadoutform.Here, now: loadoutform.Form, server: puton.Server) !Put {
    const a = here.a;
    const id = now.who orelse return .{ .why = no_character };
    const want = switch (try loadoutform.wantedOf(a, here.names, now)) {
        .ready => |gear| gear,
        .why => |why| return .{ .why = why },
    };
    const over = try rollrules.over(a, here.names, &now.discs, now.rules());
    const found = switch (here.saved) {
        .found => |found| found,
        .no_uid => return .{ .why = over orelse changeparts.no_uid_text },
        .no_save => |uid| return .{ .why = over orelse try std.fmt.allocPrint(a, characterscreen.no_save_text, .{uid}) },
        .being_written => |uid| return .{ .why = over orelse try std.fmt.allocPrint(a, characterscreen.being_written_text, .{uid}) },
    };
    const name = try characterscreen.nameIn(a, here.names, id);
    const on = try loadoutform.onNow(here, id) orelse return .{ .why = over orelse try std.fmt.allocPrint(a, characterscreen.locked_text, .{ name, found.uid }) };
    var put: Put = .{ .why = over, .needs = puton.needsOf(found.save, id, on, want) };
    if (put.why != null) return put;
    // What's on already can stay on, but nothing else goes in that the server doesn't have: it would refuse it,
    // and in the save file it could keep the player from logging in.
    if (want.engine) |engine| if (put.needs.?.engine.? != .on and !server.hasEngine(engine.id)) {
        put.why = try std.fmt.allocPrint(a, "This server version doesn't have {s}. Choose another W-Engine.", .{try wenginescreen.nameIn(a, here.names, engine.id)});
        return put;
    };
    for (want.discs, put.needs.?.discs) |disc, need| if (need.? != .on and !server.hasSet(disc.?.id / 100)) {
        put.why = try std.fmt.allocPrint(a, "This server version doesn't have {s}. Choose another set.", .{try discscreen.setName(a, here.names, disc.?.id / 100)});
        return put;
    };
    if (server.strict) for (want.discs, put.needs.?.discs) |disc, need| {
        if (need.? != .on and puton.oddDisc(here.names, disc.?)) {
            put.why = refused_text;
            return put;
        }
    };
    const count = put.needs.?.count();
    if (count.new + count.spare == 0) {
        put.all_on = true;
        put.why = try std.fmt.allocPrint(a, "{s} has all of this on already.", .{name});
    }
    return put;
}

/// What **Put on** waits for, or null.
pub fn putWhy(here: loadoutform.Here, now: loadoutform.Form, server: puton.Server) !?[]const u8 {
    return (try putOf(here, now, server)).why;
}

/// What Create all six waits for, or null: the sets and main stats, an unfinished Custom… stat, and then the TC
/// standard.
pub fn allWhy(a: std.mem.Allocator, names: names_mod.Names, now: loadoutform.Form) !?[]const u8 {
    return switch (try loadoutform.wantedOf(a, names, now)) {
        .why => |why| why,
        .ready => try rollrules.over(a, names, &now.discs, now.rules()),
    };
}

/// What disc `i` + 1's own Create waits for, or null.
pub fn discWhy(a: std.mem.Allocator, names: names_mod.Names, now: loadoutform.Form, i: usize) !?[]const u8 {
    const checked = try discform.check(a, names, @intCast(i + 1), now.discs[i], true);
    if (loadoutform.setOf(now, i) == null) return if (discstats.usesFour(@intCast(i + 1))) four_spec.first else two_spec.first;
    return if (checked == .why) checked.why else null;
}

/// "New W-Engine, 2 new discs, 1 from your inventory, 3 unchanged": the W-Engine only when it isn't on, and
/// "discs" on the first of their three.
fn noteOf(a: std.mem.Allocator, needs: puton.Needs) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    if (needs.engine) |need| switch (need) {
        .on => {},
        .spare => try parts.append(a, "W-Engine from your inventory"),
        .new => try parts.append(a, "New W-Engine"),
    };
    var discs = needs;
    discs.engine = null;
    const count = discs.count();
    if (count.new + count.spare == 0 and parts.items.len == 0) return "All of this is on already";
    var noun_left = true;
    for ([_]struct { u32, []const u8, []const u8 }{
        .{ count.new, " new", "" },
        .{ count.spare, "", " from your inventory" },
        .{ count.on, "", " unchanged" },
    }) |one| {
        if (one[0] == 0) continue;
        const noun = if (!noun_left) "" else if (one[0] == 1) " disc" else " discs";
        noun_left = false;
        try parts.append(a, try std.fmt.allocPrint(a, "{d}{s}{s}{s}", .{ one[0], one[1], noun, one[2] }));
    }
    return std.mem.join(a, ", ", parts.items);
}

fn discsOut(here: Here, now: loadoutform.Form, needs: ?puton.Needs) ![]const DiscOut {
    const a = here.a;
    const names = here.build.names;
    const out = try a.alloc(DiscOut, 6);
    for (now.discs, out, 0..) |disc, *one, i| {
        const slot: u32 = @intCast(i + 1);
        const set = loadoutform.setOf(now, i);
        const name = if (set) |id| try discscreen.setName(a, names, id) else no_set_yet;
        one.* = .{
            .disc = i + 1,
            .title = try std.fmt.allocPrint(a, "Disc {d}", .{i + 1}),
            .set = name,
            .pic = if (set) |id| battlecard.pic(here.build.words, .disc_set, id, name) else null,
            .main = if (discform.mainKey(names, slot, disc)) |key| try discform.labelOf(a, names, key) else no_main_yet,
            .mark = if (needs) |known| switch (known.discs[i].?) {
                .on => null,
                .spare => "From inventory",
                .new => "New",
            } else null,
            .lines = try discform.rolls(a, names, &.{disc}),
            .none = no_substats,
            .why = try discWhy(a, names, now, i),
            .more = @splat(null),
        };
        for (disc.subs, &one.more) |sub, *more| {
            if (sub.pick.len == 0) continue;
            if (sub.rolls >= discstats.max_rolls) {
                more.* = six_most;
            } else if (discform.subKey(sub)) |key| {
                if (std.mem.indexOfScalar(u32, names.roll_order, key) != null) more.* = try rollrules.atMost(a, names, &now.discs, now.rules(), key);
            }
        }
    }
    return out;
}

// ---- tests ----

const catalog = @import("../catalog.zig");
const changes = @import("changes.zig");
const layout_mod = @import("../layout.zig");
const savefile = @import("../savefile.zig");
const World = @import("../setup.zig").World;
const testing = std.testing;
const parsed = characterscreen.parsed;
const get = characterscreen.get;

const test_info =
    \\{"format":1,"version":"9.9","read_at":1,
    \\ "agents":{
    \\  "1041":{"attribute":"Fire","specialty":"Attack","rarity":"S"},
    \\  "1121":{"attribute":"Fire","specialty":"Defense","rarity":"A"},
    \\  "1331":{"attribute":"Ether","specialty":"Anomaly","rarity":"S"}},
    \\ "w_engines":{
    \\  "14102":{"specialty":"Attack"},"14160":{"specialty":"Attack"},"14164":{"specialty":"Attack"},
    \\  "14115":{"specialty":"Stun"}},
    \\ "terms":{"5":{"name":"Anomaly","desc":"Made-up."}},
    \\ "disc_sets":{
    \\  "343":{"name":"Velvet Arc","two":[{"text":"ATK +10%."}],
    \\         "four":[{"text":"CRIT Rate "},{"text":"+8%.","color":"#FFFFFF"}]},
    \\  "400":{"name":"Dusk Choir","two":[{"text":"Anomaly ","term":5},{"text":"+30","color":"#FF8800FF"}],
    \\         "four":[{"text":"Only four."}]}}}
;

/// The stat tests' game in a ZZZPSTools folder on `source`, with one more Attack W-Engine (14102), a Stun one
/// (14115) and the set 400, and `saves` as UID 666 onwards, last written at `characterscreen.saved_at`.
pub fn withStats(a: std.mem.Allocator, saves: []const ?[]const u8, source: catalog.Source) !*World {
    const world = try characterscreen.withCharactersOn(a, saves, source);
    var tables = try loadoutform.statTables(a);
    var engines: std.ArrayList(@TypeOf(tables.w_engines[0])) = .empty;
    for ([_]u32{ 14102, 14115 }) |id| {
        try engines.append(a, tables.w_engines[1]);
        engines.items[engines.items.len - 1].item_id = id;
    }
    try engines.appendSlice(a, tables.w_engines);
    tables.w_engines = engines.items;
    tables.sets = try std.mem.concat(a, @TypeOf(tables.sets[0]), &.{ tables.sets, &.{.{ .id = 40000, .primary_suit_propertys = &.{} }} });
    try sheet.writeTestFiles(a, try sourceOf(a, world), tables);
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = "ZZZPSTools/gameinfo.json", .data = test_info });
    return world;
}

fn sourceOf(a: std.mem.Allocator, world: *World) ![]const u8 {
    return (layout_mod.Layout{ .root = world.root }).serverCode(a, testing.io, (try world.state()).active.?.selection);
}

fn viewOf(world: *World, args: []const u8) !std.json.Value {
    const a = world.allocator;
    return parsed(a, try view(characterscreen.lookAt(world, &changes.idle_for_tests), try parsed(a, args)));
}

/// What `loadout.form` answers, and its form.
const Asked = struct { reply: std.json.Value, form: loadoutform.Form };

fn ask(world: *World, uid: []const u8, form_before: ?loadoutform.Form, acts: []const u8) !Asked {
    const a = world.allocator;
    const before = if (form_before) |one| try std.json.Stringify.valueAlloc(a, one, .{}) else "null";
    const args = try std.fmt.allocPrint(a, "{{\"uid\":\"{s}\",\"form\":{s},\"acts\":{s}}}", .{ uid, before, acts });
    const reply = try parsed(a, try form(characterscreen.lookAt(world, &changes.idle_for_tests), try parsed(a, args)));
    return .{ .reply = reply, .form = try loadoutform.parse(a, get(reply, "form")) };
}

const pick_soldier = "[{\"do\":\"who\",\"id\":1041}]";

/// The text at `path` in a reply ("sheet.title", "discs.1.mark"), or null.
fn at(value: std.json.Value, path: []const u8) ?std.json.Value {
    var now = value;
    var parts = std.mem.splitScalar(u8, path, '.');
    while (parts.next()) |part| now = switch (now) {
        .array => |list| blk: {
            const index = std.fmt.parseInt(usize, part, 10) catch return null;
            break :blk if (index < list.items.len) list.items[index] else return null;
        },
        .object => |object| object.get(part) orelse return null,
        else => return null,
    };
    return if (now == .null) null else now;
}

fn expectAt(reply: std.json.Value, want: []const struct { []const u8, ?[]const u8 }) !void {
    for (want) |pair| {
        const got = at(reply, pair[0]);
        errdefer std.debug.print("\n== at {s}\n", .{pair[0]});
        if (pair[1]) |text| try testing.expectEqualStrings(text, (got orelse return error.TestNothingThere).string) else try testing.expect(got == null);
    }
}

fn expectRows(reply: std.json.Value, want: []const [2][]const u8) !void {
    const rows = at(reply, "sheet.rows").?.array.items;
    for (want) |pair| {
        for (rows) |one| {
            if (!std.mem.eql(u8, get(one, "label").string, pair[0])) continue;
            try testing.expectEqualStrings(pair[1], get(one, "value").string);
            break;
        } else return error.TestNoRow;
    }
}

fn rollRow(reply: std.json.Value, key: i64) !std.json.Value {
    for (at(reply, "rolls").?.array.items) |one| if (get(one, "key").integer == key) return one;
    return error.TestNoRow;
}

test "a character's stats follow every change" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{try puton.gearedSave(a)}, .battlestats);
    defer world.deinit();

    const first = try ask(world, "666", null, pick_soldier);
    try expectAt(first.reply, &.{
        .{ "who.name", "Soldier 11" },
        .{ "who.lines.0", "Fire \u{b7} Attack" },
        .{ "who.lines.1", "Level 60 \u{b7} Core Skill 7" },
        .{ "engine.name", "Plume of Rebirth" },
        .{ "engine.lines.0", "Signature \u{b7} Phase 1" },
        .{ "engine.lines.1", "ATK 713 \u{b7} Crit Rate 24%" },
        .{ "engine_rows.modification", "Modification 5" },
        .{ "no_engine", null },
        .{ "four.name", "Velvet Arc" },
        .{ "four.pc", "4pc" },
        .{ "two.where", "Discs 5 and 6" },
        .{ "sheet.title", "Soldier 11's stats with this gear" },
        .{ "sheet.note", null },
        .{ "rolled.text", "28 of 28 added \u{b7} 48 in total" },
        .{ "put.label", "Put on Soldier 11" },
        .{ "put.why", "Soldier 11 has all of this on already." },
        .{ "put.note", "All of this is on already" },
        .{ "all.why", null },
        .{ "discs.0.title", "Disc 1" },
        .{ "discs.0.set", "Velvet Arc" },
        .{ "discs.0.main", "Flat HP" },
        .{ "discs.3.main", "Crit Rate" },
        .{ "discs.4.none", "No substats" },
    });
    for (0..6) |i| try testing.expect(at(first.reply, try std.fmt.allocPrint(a, "discs.{d}.mark", .{i})) == null);
    try testing.expectEqual(@as(i64, 100), at(first.reply, "rolled.part").?.integer);
    // Picking them again is how to put it all back, and how old the save is matters for that.
    const hover = at(first.reply, "who.hover").?.string;
    try testing.expectStringStartsWith(hover, "Click to choose someone else, or the same one again to put back what they have on.\n\nFrom UID 666's save, last saved ");
    try testing.expectStringEndsWith(hover, ". Kick saves it, so this catches up.");
    try expectRows(first.reply, &.{ .{ "HP", "9,972" }, .{ "ATK", "2,848" }, .{ "Crit Rate", "74.6%" }, .{ "Crit DMG", "146%" }, .{ "PEN Ratio", "32%" }, .{ "Fire DMG Bonus", "0%" }, .{ "Energy Regen", "1.2" } });

    // One roll moved, in one answer.
    const moved = try ask(world, "666", first.form, "[{\"do\":\"less\",\"key\":21103},{\"do\":\"more\",\"key\":11102}]");
    try expectRows(moved.reply, &.{ .{ "HP", "10,185" }, .{ "Crit DMG", "141.2%" } });
    try expectAt(moved.reply, &.{ .{ "put.why", null }, .{ "put.note", "2 new discs, 4 unchanged" }, .{ "discs.0.mark", null }, .{ "discs.1.mark", "New" }, .{ "discs.2.mark", "New" }, .{ "discs.3.mark", null } });

    // Disc 2 as the spare one in the bag, and then another W-Engine.
    var other = first.form;
    other.discs[1].subs = .{ .{ .pick = "21103", .rolls = 6 }, .{ .pick = "20103", .rolls = 6 }, .{}, .{} };
    try expectAt((try ask(world, "666", other, "[]")).reply, &.{ .{ "put.note", "1 disc from your inventory, 5 unchanged" }, .{ "discs.1.mark", "From inventory" } });
    other.discs[2].subs[0].rolls = 1;
    try expectAt((try ask(world, "666", other, "[]")).reply, &.{.{ "put.note", "1 new disc, 1 from your inventory, 4 unchanged" }});
    const spare = try ask(world, "666", first.form, "[{\"do\":\"engine\",\"id\":14160}]");
    try expectAt(spare.reply, &.{ .{ "put.note", "W-Engine from your inventory, 6 discs unchanged" }, .{ "engine.lines.0", "Phase 1" } });
    var phase = spare.form;
    phase.engine.?.phase = 2;
    phase.engine.?.level = 41;
    phase.engine.?.star = null;
    try expectAt((try ask(world, "666", phase, "[]")).reply, &.{ .{ "put.note", "New W-Engine, 6 discs unchanged" }, .{ "engine_rows.modification", "Modification 4" } });
    phase = first.form;
    phase.engine.?.phase = 5;
    phase.level = 9;
    try expectAt((try ask(world, "666", phase, "[]")).reply, &.{.{ "put.note", "New W-Engine, 6 new discs" }});
}

test "the ten rows, their limits and why + is off" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{try puton.gearedSave(a)}, .battlestats);
    defer world.deinit();

    const first = try ask(world, "666", null, pick_soldier);
    try testing.expectEqual(@as(usize, 10), at(first.reply, "rolls").?.array.items.len);
    const rate = try rollRow(first.reply, 20103);
    try testing.expectEqualStrings("Crit Rate", get(rate, "label").string);
    try testing.expectEqualStrings("21.6%", get(rate, "sum").string);
    try testing.expectEqual(@as(i64, 9), get(rate, "count").integer);
    try testing.expectEqual(@as(i64, 12), get(rate, "limit").integer);
    try testing.expect(get(rate, "low").bool and !get(rate, "over").bool);
    try testing.expectEqualStrings("All 28 added rolls are used. Take one off another substat first.", get(rate, "more").string);
    const dmg = try rollRow(first.reply, 21103);
    try testing.expectEqualStrings("Crit DMG is at its most, 14.", get(dmg, "more").string);
    try testing.expect(!get(dmg, "low").bool);
    try testing.expectEqualStrings("38", get(try rollRow(first.reply, 12103), "sum").string);
    // On a disc: 6 is the most on a line, whatever the standard says, and a (none) line has no reason.
    const six = "6 is the most on one line: with more, the game shows 0.";
    try expectAt(first.reply, &.{ .{ "discs.0.more.0", six }, .{ "discs.1.more.1", "All 28 added rolls are used. Take one off another substat first." }, .{ "discs.4.more.0", null }, .{ "discs.0.lines.0.label", "Crit DMG" } });

    // Over in a roundabout way: said, and it holds both buttons for the whole set, not a disc's own.
    var over = first.form;
    over.discs[3].main.pick = "21103";
    const said = "Crit DMG has 14 rolls and the most is 12. Take 2 off.";
    const over_reply = (try ask(world, "666", over, "[]")).reply;
    try testing.expect(get(try rollRow(over_reply, 21103), "over").bool);
    try testing.expect(at(over_reply, "rolled.over").?.bool);
    try expectAt(over_reply, &.{ .{ "standard.over", said }, .{ "put.why", said }, .{ "put.note", "" }, .{ "all.why", said }, .{ "discs.3.why", null } });

    // Without the standard: no limits but the lines'.
    over.standard = false;
    const off = (try ask(world, "666", over, "[]")).reply;
    try expectAt(off, &.{ .{ "rolled.text", "48 in total" }, .{ "standard.over", null }, .{ "standard.plus", null }, .{ "put.why", null }, .{ "discs.0.more.0", six }, .{ "discs.1.more.1", null } });
    try testing.expect(get(try rollRow(off, 21103), "limit") == .null);
    try testing.expect(!get(try rollRow(off, 21103), "low").bool);
    // A stat with no rolls adds up to nothing.
    var none = first.form;
    none.discs = @splat(.{});
    try testing.expectEqualStrings("", get(try rollRow((try ask(world, "666", none, "[]")).reply, 21103), "sum").string);
}

test "effective substats" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{try puton.gearedSave(a)}, .battlestats);
    defer world.deinit();
    const vivian = try ask(world, "666", null, "[{\"do\":\"who\",\"id\":1331}]");
    try testing.expectEqual(@as(u32, 2), vivian.form.effective);
    const plus = at(vivian.reply, "standard.plus.options").?.array.items;
    try testing.expectEqual(@as(usize, 11), plus.len);
    try testing.expectEqualStrings("(none)", get(plus[0], "label").string);
    try testing.expectEqualStrings("", get(plus[0], "value").string);
    try testing.expectEqualStrings("21103", get(plus[1], "value").string);
    try expectAt(vivian.reply, &.{ .{ "standard.effective.label", "Effective substats" }, .{ "standard.effective.options.0.label", "3 or more" }, .{ "standard.effective.options.1.value", "2" }, .{ "standard.plus.label", "+2 rolls on" } });

    var soldier = try ask(world, "666", null, pick_soldier);
    try expectAt(soldier.reply, &.{.{ "standard.plus", null }});
    soldier.form.effective = 2;
    soldier.form.plus = 20103;
    try testing.expectEqual(@as(i64, 14), get(try rollRow((try ask(world, "666", soldier.form, "[]")).reply, 20103), "limit").integer);
}

test "no W-Engine on" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const save = try savefile.parse(a, try puton.gearedSave(a));
    var discs: std.ArrayList(savefile.DiscIn) = .empty;
    for (save.discs[0..6]) |disc| {
        const lines = try a.alloc([3]u32, disc.lines.len);
        for (disc.lines, lines) |line, *out| out.* = .{ line.key, line.base, line.add };
        try discs.append(a, .{ .uid = disc.uid, .id = disc.id, .lines = lines });
    }
    const bare = try savefile.made(a, .{ .who = &.{.{ .id = 1041, .discs = &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20005, 0x20006 } }}, .engines = &.{}, .discs = discs.items });
    const world = try withStats(a, &.{bare}, .battlestats);
    defer world.deinit();
    const first = try ask(world, "666", null, pick_soldier);
    try expectAt(first.reply, &.{ .{ "engine.name", "No W-Engine" }, .{ "engine.lines.0", "Click to choose one" }, .{ "engine_rows", null }, .{ "no_engine", "Choose a W-Engine first." }, .{ "put.why", "Soldier 11 has all of this on already." } });
    try expectRows(first.reply, &.{.{ "Crit Rate", "50.6%" }});
    const moved = try ask(world, "666", first.form, "[{\"do\":\"less\",\"key\":21103}]");
    try expectAt(moved.reply, &.{.{ "put.note", "1 new disc, 5 unchanged" }});
}

test "nobody picked, no UID, no save, a save being written" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{ try puton.gearedSave(a), null, try savefile.made(a, .{ .who = &.{.{ .id = 1331 }} }) }, .battlestats);
    defer world.deinit();

    const nobody = try ask(world, "666", null, "[]");
    try expectAt(nobody.reply, &.{
        .{ "who.name", "Choose a character" },
        .{ "who.lines.0", "To see their stats, and to put gear on them" },
        .{ "engine.name", "W-Engine" },
        .{ "engine.lines.0", "Choose a character first" },
        .{ "no_engine", "Choose a character to change their W-Engine." },
        .{ "four.name", "Choose a set" },
        .{ "sheet.title", "Stats with this gear" },
        .{ "sheet.note", "Choose a character to see their stats, as the game shows them." },
        .{ "who.hover", "Click to choose a character" },
        .{ "put.label", "Put on a character" },
        .{ "put.why", "Choose a character first." },
        .{ "put.note", "" },
        .{ "all.why", "Choose both sets and the main stats for discs 4 to 6 first." },
        .{ "rolled.text", "0 of 28 added \u{b7} 20 in total" },
        .{ "discs.0.set", "No set yet" },
        .{ "discs.0.why", "Choose the 4-piece set first." },
        .{ "discs.3.main", "No main stat yet" },
    });
    try testing.expect(!at(nobody.reply, "who.off").?.bool);
    try testing.expect(at(nobody.reply, "engine.off").?.bool);
    try testing.expectEqual(@as(usize, 0), at(nobody.reply, "sheet.rows").?.array.items.len);

    // No UID: the character box is off, and the rest can be set up.
    try testing.expect(at((try ask(world, "", null, "[]")).reply, "who.off").?.bool);
    try expectAt(try viewOf(world, "{}"), &.{ .{ "no_uid", "Type the player's UID first." }, .{ "who.empty", null } });
    // No save yet.
    try expectAt(try viewOf(world, "{\"uid\":\"667\"}"), &.{ .{ "no_uid", null }, .{ "who.empty", "UID 667 has no save on this server yet. Log in to the game, then Kick to save." } });

    // Another player who doesn't have them: nobody is picked, and the discs stay.
    const soldier = try ask(world, "666", null, pick_soldier);
    const other = try ask(world, "668", soldier.form, "[]");
    try testing.expectEqual(null, other.form.who);
    try testing.expectEqual(null, other.form.engine);
    try testing.expectEqualDeep(soldier.form.discs, other.form.discs);
    try testing.expectEqual(soldier.form.four, other.form.four);

    // A slip in the UID box, or an empty one: no save was read, so what's set up stays for when it's right again.
    const mine = try ask(world, "666", soldier.form, "[{\"do\":\"less\",\"key\":21103},{\"do\":\"engine\",\"id\":14160}]");
    for ([_][2][]const u8{ .{ "6665", "UID 6665 has no save on this server yet. Log in to the game, then Kick to save." }, .{ "", "Type the player's UID first." } }) |slip| {
        const away = try ask(world, slip[0], mine.form, "[]");
        try expectAt(away.reply, &.{ .{ "who.name", "Soldier 11" }, .{ "put.why", slip[1] }, .{ "sheet.note", null } });
        try testing.expect(at(away.reply, "sheet.wait").?.bool);
        try testing.expectEqualDeep(mine.form, (try ask(world, "666", away.form, "[]")).form);
    }

    // Being written: they stay picked, and the page keeps the stats it has.
    const path = try characterscreen.savePathIn(world, 666);
    const whole = try world.tmp.dir.readFileAlloc(testing.io, path, a, .limited(1 << 20));
    try world.tmp.dir.writeFile(testing.io, .{ .sub_path = path, .data = whole[0 .. whole.len - 1] });
    const waiting = try ask(world, "666", soldier.form, "[]");
    try testing.expectEqual(@as(?u32, 1041), waiting.form.who);
    try testing.expect(at(waiting.reply, "sheet.wait").?.bool);
    try expectAt(waiting.reply, &.{ .{ "sheet.note", null }, .{ "who.name", "Soldier 11" }, .{ "who.hover", "Click to choose someone else, or the same one again to put back what they have on." }, .{ "put.why", "UID 666's save is being written. It shows again in a moment." } });
    try expectAt(try viewOf(world, "{\"uid\":\"666\"}"), &.{.{ "who.empty", "UID 666's save is being written. It shows again in a moment." }});
}

test "no stat tables" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{try puton.gearedSave(a)}, .battlestats);
    defer world.deinit();
    try std.Io.Dir.cwd().deleteFile(testing.io, try std.fs.path.join(a, &.{ try sourceOf(a, world), "assets", "filecfg", "WeaponStarTemplateTb.zon" }));
    const first = try ask(world, "666", null, pick_soldier);
    try expectAt(first.reply, &.{
        .{ "sheet.note", "This build's stats couldn't be read, so they can't be shown." },
        .{ "sheet.title", "Soldier 11's stats with this gear" },
        // Their attribute and specialty are the game info's then.
        .{ "who.lines.0", "Fire \u{b7} Attack" },
        .{ "engine.lines.0", "Phase 1" },
        .{ "engine.lines.1", null },
        .{ "all.why", null },
        .{ "put.why", "Soldier 11 has all of this on already." },
    });
    // Rolls and gear work as ever.
    const moved = try ask(world, "666", first.form, "[{\"do\":\"less\",\"key\":21103}]");
    try expectAt(moved.reply, &.{ .{ "put.note", "1 new disc, 5 unchanged" }, .{ "put.why", null } });
}

test "different sets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ben = try savefile.made(a, .{ .who = &.{.{ .id = 1121, .discs = &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20005, 0x20006 } }}, .discs = &.{
        .{ .uid = 1, .id = 34341, .lines = &.{ .{ 11103, 550, 0 }, .{ 13102, 480, 2 } } },
        .{ .uid = 2, .id = 34342, .lines = &.{.{ 12103, 79, 0 }} },
        .{ .uid = 3, .id = 32843, .lines = &.{.{ 13103, 46, 0 }} },
        .{ .uid = 4, .id = 34344, .lines = &.{.{ 20103, 600, 0 }} },
        .{ .uid = 5, .id = 34345, .lines = &.{.{ 31603, 750, 0 }} },
        .{ .uid = 6, .id = 32846, .lines = &.{.{ 12102, 750, 0 }} },
    } });
    const world = try withStats(a, &.{ben}, .battlestats);
    defer world.deinit();
    const first = try ask(world, "666", null, "[{\"do\":\"who\",\"id\":1121}]");
    try expectAt(first.reply, &.{
        .{ "four.name", "Different sets" },
        .{ "four.hover", "Click to choose one set for them" },
        .{ "two.name", "Different sets" },
        .{ "discs.0.set", "Velvet Arc" },
        .{ "discs.2.set", "Astral Voice" },
        .{ "discs.4.set", "Velvet Arc" },
        .{ "put.why", "Ben has all of this on already." },
    });
    const less = try ask(world, "666", first.form, "[{\"do\":\"less\",\"key\":13102}]");
    try expectAt(less.reply, &.{ .{ "put.why", null }, .{ "put.note", "1 new disc, 5 unchanged" }, .{ "all.why", null } });

    // A set picked counts for the whole box, and one the build doesn't list isn't one.
    var picked = first.form;
    picked.four = 400;
    try expectAt((try ask(world, "666", picked, "[]")).reply, &.{ .{ "four.name", "Dusk Choir" }, .{ "discs.2.set", "Dusk Choir" }, .{ "two.name", "Different sets" } });
    picked.four = 650;
    const unlisted = try ask(world, "666", picked, "[]");
    try testing.expectEqual(null, unlisted.form.four);
    try expectAt(unlisted.reply, &.{.{ "four.name", "Different sets" }});
}

test "gear this server version doesn't have" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Discs 1 to 4 are of a set only a newer version has, as after a rollback.
    var what = try puton.geared(a);
    const discs = try a.dupe(savefile.DiscIn, what.discs);
    for (discs[0..4]) |*disc| disc.id = 65040 + disc.id % 10;
    what.discs = discs;
    const world = try withStats(a, &.{try savefile.made(a, what)}, .battlestats);
    defer world.deinit();
    var now = try ask(world, "666", null, pick_soldier);
    // It stays with them however often the page asks, and the other discs can change.
    for (0..2) |_| {
        try expectAt(now.reply, &.{ .{ "four.name", "Disc set 650" }, .{ "discs.0.set", "Disc set 650" }, .{ "put.why", "Soldier 11 has all of this on already." } });
        now = try ask(world, "666", now.form, "[]");
    }
    var pen = now.form;
    pen.discs[4].main = .{ .pick = "31603" };
    try expectAt((try ask(world, "666", pen, "[]")).reply, &.{ .{ "put.why", null }, .{ "put.note", "1 new disc, 5 unchanged" }, .{ "four.name", "Disc set 650" } });
    // A new disc of it can't be put on.
    const less = try ask(world, "666", now.form, "[{\"do\":\"less\",\"key\":21103}]");
    try expectAt(less.reply, &.{ .{ "put.why", "This server version doesn't have Disc set 650. Choose another set." }, .{ "put.note", "" } });
    // Nor a W-Engine, picked while a newer version was installed.
    var newer = now.form;
    newer.engine = .{ .id = 14999 };
    try expectAt((try ask(world, "666", newer, "[]")).reply, &.{ .{ "engine.name", "W-Engine 14999" }, .{ "put.why", "This server version doesn't have W-Engine 14999. Choose another W-Engine." }, .{ "put.note", "" } });
}

test "what the boxes hold" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{try puton.gearedSave(a)}, .battlestats);
    defer world.deinit();
    const ids = struct {
        fn of(alloc: std.mem.Allocator, reply: std.json.Value, path: []const u8) ![]const u8 {
            var out: std.ArrayList(u8) = .empty;
            for (at(reply, path).?.array.items) |tile| try out.print(alloc, "{d} ", .{get(tile, "id").integer});
            return out.items;
        }
    }.of;

    // Everyone in the save, highest ID first, with their Mindscape as on Character.
    const soldier = try viewOf(world, "{\"uid\":\"666\",\"who\":1041}");
    try testing.expectEqualStrings("1331 1041 ", try ids(a, soldier, "who.tiles"));
    try expectAt(soldier, &.{ .{ "uid.name", "tester" }, .{ "who.title", "Choose a character" }, .{ "who.tiles.1.sub", "M0" }, .{ "who.tiles.1.pic.name", "Soldier 11" } });
    // Their specialty's W-Engines, their own first, then highest ID first.
    try testing.expectEqualStrings("14164 14160 14102 ", try ids(a, soldier, "engines.tiles"));
    try expectAt(soldier, &.{
        .{ "engines.title", "Choose a W-Engine for Soldier 11" },
        .{ "engines.tiles.0.sub", "Signature" },
        .{ "engines.tiles.1.sub", null },
        .{ "engines.chips.0.label", "Attack" },
        .{ "engines.chips.1.label", "All" },
        .{ "engines.note", null },
        .{ "engines.empty", null },
        .{ "sets.four", "Choose the 4-piece set" },
        .{ "sets.two", "Choose the 2-piece set" },
    });
    try testing.expect(at(soldier, "engines.chips.0.on").?.bool and !at(soldier, "engines.chips.1.on").?.bool);
    try testing.expectEqualStrings("317 328 340 343 400 ", try ids(a, soldier, "sets.tiles"));

    const all = try viewOf(world, "{\"uid\":\"666\",\"who\":1041,\"all\":true}");
    try testing.expectEqualStrings("14164 14160 14115 14102 ", try ids(a, all, "engines.tiles"));
    try testing.expect(at(all, "engines.chips.1.on").?.bool);
    try expectAt(all, &.{.{ "engines.note", "Any character can wear any W-Engine, but its effect only works for its own specialty." }});

    // Without the game info no W-Engine's specialty is known, so there's only All.
    try world.tmp.dir.deleteFile(testing.io, "ZZZPSTools/gameinfo.json");
    const plain = try viewOf(world, "{\"uid\":\"666\",\"who\":1041}");
    try testing.expectEqualStrings("14164 14160 14115 14102 ", try ids(a, plain, "engines.tiles"));
    try testing.expectEqual(@as(usize, 1), at(plain, "engines.chips").?.array.items.len);
    try expectAt(plain, &.{.{ "engines.chips.0.label", "All" }});

    // Nothing read.
    for ([_][]const u8{ "WeaponTemplateTb.zon", "EquipmentSuitTemplateTb.zon" }) |name| try std.Io.Dir.cwd().deleteFile(testing.io, try std.fs.path.join(a, &.{ try sourceOf(a, world), "assets", "filecfg", name }));
    try expectAt(try viewOf(world, "{\"uid\":\"666\",\"who\":1041}"), &.{ .{ "engines.empty", "This build's W-Engines couldn't be read." }, .{ "sets.empty", "This build's disc sets couldn't be read. On Drive disc you can still open one by its ID." } });
}

test "a Custom… stat can't be put on by a strict server" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const refused = "This server won't put on a Custom… stat, or a disc with the same substat twice. Create the discs instead, and put them on in the game.";
    for ([_]catalog.Source{ .kaysanrooms, .battlestats }, [_]?[]const u8{ refused, null }) |source, why| {
        const world = try withStats(a, &.{try puton.gearedSave(a)}, source);
        defer world.deinit();
        const first = try ask(world, "666", null, pick_soldier);
        var odd = first.form;
        odd.discs[4].subs[0] = .{ .pick = discform.custom, .id = "777", .value = "5", .rolls = 2 };
        try expectAt((try ask(world, "666", odd, "[]")).reply, &.{ .{ "put.why", why }, .{ "all.why", null } });
        // The same substat twice is refused as well.
        odd = first.form;
        odd.discs[4].subs[0] = .{ .pick = "31203", .rolls = 1 };
        odd.discs[4].subs[1] = .{ .pick = "31203", .rolls = 1 };
        odd.standard = false;
        try expectAt((try ask(world, "666", odd, "[]")).reply, &.{ .{ "put.why", why }, .{ "all.why", null } });
    }
}

test "the looks take only what the page sends" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{try puton.gearedSave(a)}, .battlestats);
    defer world.deinit();
    const look = characterscreen.lookAt(world, &changes.idle_for_tests);
    for ([_][]const u8{ "{\"uid\":666}", "{\"who\":\"1041\"}", "{\"all\":1}", "{\"four\":343}", "[]" }) |args| {
        try testing.expectError(error.NotUnderstood, view(look, try parsed(a, args)));
    }
    for ([_][]const u8{ "{\"uid\":666}", "{\"form\":{\"level\":16}}", "{\"form\":{\"colour\":1}}", "{\"acts\":[{\"do\":\"steal\"}]}", "{\"acts\":[{\"do\":\"load\"}]}", "{\"acts\":{}}", "{\"by\":1}", "[]" }) |args| {
        try testing.expectError(error.NotUnderstood, form(look, try parsed(a, args)));
    }
    // Nothing at all is a new form for nobody.
    _ = try form(look, .null);
}

test "how long a click takes in a real ZZZPSTools folder (only with ZZZPSTOOLS_SHEET_ROOT)" {
    if (!(testing.environ.containsUnempty(testing.allocator, "ZZZPSTOOLS_SHEET_ROOT") catch false)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withStats(a, &.{null}, .battlestats);
    defer world.deinit();
    // The looks only read, so the real folder stays as it is. Everything the test makes is in `world`'s own.
    world.root = try testing.environ.getAlloc(a, "ZZZPSTOOLS_SHEET_ROOT");
    const uid = try std.fmt.allocPrint(a, "{d}", .{(try world.state()).answers.last_uid orelse return error.TestNoUid});

    const everyone = try viewOf(world, try std.fmt.allocPrint(a, "{{\"uid\":\"{s}\"}}", .{uid}));
    const who = get(at(everyone, "who.tiles.0") orelse return error.TestNobody, "id").integer;
    const loaded = try ask(world, uid, null, try std.fmt.allocPrint(a, "[{{\"do\":\"who\",\"id\":{d}}}]", .{who}));
    const key = get(at(loaded.reply, "rolls.0").?, "key").integer;
    const took = .{
        .plain = try medianOf(world, uid, loaded.form, "[]"),
        .click = try medianOf(world, uid, loaded.form, try std.fmt.allocPrint(a, "[{{\"do\":\"less\",\"key\":{d}}}]", .{key})),
    };
    std.debug.print("loadout.form, median of 20: {d:.1} ms plain, {d:.1} ms with a click\n", .{ took.plain, took.click });
}

/// The middle one of 20 times, in milliseconds, each with its own memory as the window's looks have.
fn medianOf(world: *World, uid: []const u8, now: loadoutform.Form, acts: []const u8) !f64 {
    const args = try std.fmt.allocPrint(world.allocator, "{{\"uid\":\"{s}\",\"form\":{s},\"acts\":{s}}}", .{ uid, try std.json.Stringify.valueAlloc(world.allocator, now, .{}), acts });
    var times: [20]f64 = undefined;
    for (&times) |*time| {
        var arena = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
        defer arena.deinit();
        var look = characterscreen.lookAt(world, &changes.idle_for_tests);
        look.allocator = arena.allocator();
        const started = std.Io.Timestamp.now(testing.io, .awake);
        _ = try form(look, try parsed(arena.allocator(), args));
        time.* = @as(f64, @floatFromInt(started.untilNow(testing.io, .awake).toMicroseconds())) / 1000;
    }
    std.mem.sort(f64, &times, {}, std.sort.asc(f64));
    return times[times.len / 2];
}
