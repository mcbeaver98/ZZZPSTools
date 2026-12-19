//! The Character screen's engine side (gui-design spec 8): `character.view` gives the grid with its
//! search and chips, the ID box's answer, the Player UID line, Unlock all and the right panel (who,
//! the saved line, the locked panel, Has on now and the Change rows), so the page only draws what
//! it's given. No window code, and nothing here writes.

const std = @import("std");
const ctl = @import("../ctl.zig");
const gameinfo = @import("../gameinfo.zig");
const items = @import("../items.zig");
const layout_mod = @import("../layout.zig");
const loadout = @import("../loadout.zig");
const names_mod = @import("../names.zig");
const players = @import("../players.zig");
const potential_mod = @import("../potential.zig");
const savefile = @import("../savefile.zig");
const unlock = @import("../unlock.zig");
const battlecard = @import("battlecard.zig");
const changeparts = @import("changeparts.zig");
const savesscreen = @import("savesscreen.zig");
const worker = @import("worker.zig");

// ---- the Change rows ----

pub const Kind = enum { seg, step, select };

/// What a row sends: a `mod-avatar-meta` field, or a skill's level.
pub const Sends = union(enum) { field: ctl.Field, skill: ctl.Skill };

/// A Change row. `min` and `max` are its limits; Potential's `max` is the character's own number
/// of rows, and Skin's limits are its options.
pub const Row = struct { key: []const u8, label: []const u8, kind: Kind, min: u32, max: u32, sends: Sends };

/// The row a tile's `M2` follows too.
const mindscape_key = "mindscape";

/// The Change rows, in the panel's order. The page sends each change by its `key`.
pub const rows = [_]Row{
    .{ .key = mindscape_key, .label = "Mindscape", .kind = .seg, .min = 0, .max = 6, .sends = .{ .field = .talents } },
    .{ .key = "level", .label = "Level", .kind = .step, .min = 1, .max = 60, .sends = .{ .field = .level } },
    .{ .key = "rank", .label = "Rank (promotion)", .kind = .seg, .min = 1, .max = 6, .sends = .{ .field = .rank } },
    .{ .key = "core_skill", .label = "Core Skill", .kind = .step, .min = 1, .max = 7, .sends = .{ .skill = .core_skill } },
    .{ .key = "basic_attack", .label = "Basic Attack", .kind = .step, .min = 1, .max = 12, .sends = .{ .skill = .common_attack } },
    .{ .key = "dodge", .label = "Dodge", .kind = .step, .min = 1, .max = 12, .sends = .{ .skill = .evade } },
    .{ .key = "assist", .label = "Assist", .kind = .step, .min = 1, .max = 12, .sends = .{ .skill = .assist_skill } },
    .{ .key = "special_attack", .label = "Special Attack", .kind = .step, .min = 1, .max = 12, .sends = .{ .skill = .special_attack } },
    .{ .key = "chain_attack", .label = "Chain Attack", .kind = .step, .min = 1, .max = 12, .sends = .{ .skill = .cooperate_skill } },
    .{ .key = "potential", .label = "Potential", .kind = .seg, .min = 0, .max = 0, .sends = .{ .field = .awakening } },
    .{ .key = "skin", .label = "Skin", .kind = .select, .min = 0, .max = 0, .sends = .{ .field = .skin } },
    .{ .key = "favorite", .label = "Favorite in game", .kind = .seg, .min = 0, .max = 1, .sends = .{ .field = .favorite } },
};

// ---- the words (Appendix A) ----

const no_match_text = "No agent matches.";
const saved_text = "From UID {d}'s save, last saved {s}. Kick saves it, so this catches up.";
pub const no_save_text = "UID {d} has no save on this server yet. Log in to the game, then Kick to save.";
pub const being_written_text = "UID {d}'s save is being written. It shows again in a moment.";
pub const locked_text = "{s} isn't in UID {d}'s save yet, so the game shows them as locked.";
const unlocking_text = "Unlocking kicks UID {d} if they're in the game, and backs up the save first.";
const unlock_all_hint = "Kicks UID {d} if they're in the game and backs up the save first.";
const potential_off_text = "Turning it on kicks UID {d} if they're in the game, and backs up the save first.";
const potential_level_off_text = "The save has level {d}, but it's switched off. Pick a level to turn it on: that kicks UID {d} if they're in the game, and backs up the save first.";

// ---- the reply ----

const Chips = struct { attribute: []const changeparts.ChipOut, specialty: []const changeparts.ChipOut, rarity: []const changeparts.ChipOut };
const Refused = struct { refused: []const u8 };
const UnlockAll = struct { label: []const u8, hint: []const u8 };
const Locked = struct { lines: [2][]const u8, button: []const u8 };
const Weapon = struct { pic: battlecard.Pic, name: []const u8, line: []const u8 };
const SetOut = struct { pic: battlecard.Pic, pc: []const u8, name: []const u8 };
const DiscOut = struct { title: []const u8, line: []const u8 };
const Worn = struct {
    weapon: ?Weapon,
    sets: []const SetOut,
    mains: []const []const u8,
    substats: []const []const u8,
    discs: []const DiscOut,
};
const Option = struct { value: u32, label: []const u8 };
const RowOut = struct {
    key: []const u8,
    label: []const u8,
    kind: Kind,
    /// A skill level: the page puts Skill levels and Max all with these, and Max all sets them.
    skill: bool,
    /// Null for a select.
    min: ?u32,
    max: ?u32,
    options: ?[]const Option,
    /// The save's value; 0 for Potential while the save has it switched off.
    start: u32,
    /// What this window sent after the save was written, else `start`.
    value: u32,
    /// A line for under the row: what turning Potential on does, while it's off. Null for the rest.
    note: ?[]const u8,
};
const Panel = struct {
    id: u32,
    pic: battlecard.Pic,
    name: []const u8,
    facts: []const u8,
    saved: ?[]const u8 = null,
    note: ?[]const u8 = null,
    locked: ?Locked = null,
    worn: ?Worn = null,
    rows: []const RowOut = &.{},
};
const Reply = struct {
    uid: changeparts.UidOut,
    chips: Chips,
    tiles: []const changeparts.Tile,
    empty: ?[]const u8,
    by_id: ?Refused,
    unlock_all: ?UnlockAll,
    panel: ?Panel,
};

/// What the UID box's save gave: no UID typed, no save, one being written (or unreadable), or the save.
pub const Saved = union(enum) {
    no_uid,
    no_save: u32,
    being_written: u32,
    found: struct { uid: u32, save: savefile.Save, modified: i64, locked: []const u32 },
};

/// What every part of the reply is worded from: the build, and what the UID box's save gave.
const Here = struct {
    build: changeparts.Build,
    saved: Saved,
};

/// The `character.view` look. Args: {"uid": the box's text, "q": the search, "attribute",
/// "specialty", "rarity": a chip's value or null, "selected": an ID or null, "by_id": the ID box's
/// text or null}; anything missing takes its default. Reply: {"uid":{"name","note"},
/// "chips":{"attribute","specialty","rarity":[{"value","label","icon","on"}]},"tiles":[{"id",
/// "pic","sub","locked","hover"}],"empty","by_id":{"refused"}|null,"unlock_all":{"label","hint"}|null,
/// "panel":null|{"id","pic","name","facts","saved","note","locked":{"lines","button"}|null,
/// "worn":{"weapon":{"pic","name","line"}|null,"sets":[{"pic","pc","name"}],"mains","substats",
/// "discs":[{"title","line"}]}|null,"rows":[{"key","label","kind","skill","min","max","options","start",
/// "value","note"}]}}. error.NotSetUp with nothing set up; bad shapes error.NotUnderstood.
pub fn view(look: worker.Look, args: std.json.Value) ![]const u8 {
    const a = look.allocator;
    const want = try changeparts.wantOf(args);
    var build = try changeparts.Build.open(look);
    defer build.close();

    var here: Here = .{ .build = build, .saved = .no_uid };
    const uid_line = try changeparts.uidOut(build, want.uid);
    if (changeparts.parseUid(want.uid)) |uid| here.saved = try savedIn(a, look.io, look.layout, build.tables, uid);

    const listed = try gridIds(a, here);
    var tiles: std.ArrayList(changeparts.Tile) = .empty;
    for (listed) |id| if (try matches(here, id, want)) try tiles.append(a, try tileOf(here, id));

    var reply: Reply = .{
        .uid = uid_line,
        .chips = .{
            .attribute = try changeparts.chipsOf(build, changeparts.attribute_chips, want.attribute, true),
            .specialty = try changeparts.chipsOf(build, changeparts.specialty_chips, want.specialty, false),
            .rarity = try changeparts.chipsOf(build, changeparts.rarity_chips, want.rarity, false),
        },
        .tiles = tiles.items,
        .empty = if (tiles.items.len == 0) no_match_text else null,
        .by_id = null,
        .unlock_all = null,
        .panel = null,
    };
    if (here.saved == .found) {
        const found = here.saved.found;
        if (found.locked.len > 0) reply.unlock_all = .{
            .label = try std.fmt.allocPrint(a, "Unlock all {d}", .{found.locked.len}),
            .hint = try std.fmt.allocPrint(a, unlock_all_hint, .{found.uid}),
        };
    }

    var picked: ?u32 = want.selected;
    if (want.by_id) |text| switch (try changeparts.byId(a, .character, text, listed)) {
        .listed, .opened => |id| picked = id,
        .refused => |why| reply.by_id = .{ .refused = why },
    };
    if (picked == null and tiles.items.len > 0) picked = tiles.items[0].id;
    if (picked) |id| reply.panel = try panelOf(here, id, std.mem.indexOfScalar(u32, listed, id) == null);
    return std.json.Stringify.valueAlloc(a, reply, .{});
}

/// UID `uid`'s save and when it was last written, in arena `a`. A save with no character list yet
/// reads as none: the server fills it in at the next login. Apply reads its start from it too.
pub fn savedIn(a: std.mem.Allocator, io: std.Io, layout: layout_mod.Layout, tables: items.Lists, uid: u32) !Saved {
    var data = std.Io.Dir.cwd().openDir(io, try layout.path(a, &.{"data"}), .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .no_save = uid },
        error.Canceled => return err,
        else => return .{ .being_written = uid },
    };
    defer data.close(io);
    // Its time before its bytes: a save landing between the two then counts as older than what was
    // sent, so that still shows until the next look.
    const stat = data.statFile(io, try players.savePath(a, uid), .{}) catch |err| switch (err) {
        error.FileNotFound => return .{ .no_save = uid },
        error.Canceled => return err,
        else => return .{ .being_written = uid },
    };
    const bytes = savefile.load(a, io, data, uid) catch |err| switch (err) {
        error.FileNotFound => return .{ .no_save = uid },
        error.OutOfMemory, error.Canceled => return err,
        else => return .{ .being_written = uid },
    };
    // The server rewrites the file in place, so a look can catch it empty.
    if (bytes.len == 0) return .{ .being_written = uid };
    const save = savefile.parse(a, bytes) catch |err| switch (err) {
        error.OutOfMemory => return err,
        error.Malformed => return .{ .being_written = uid },
    };
    if (!save.has_characters) return .{ .no_save = uid };
    return .{ .found = .{ .uid = uid, .save = save, .modified = stat.mtime.toSeconds(), .locked = try unlock.lockedIn(a, tables, save) } };
}

/// Everyone the build lists plus anyone in the save, highest ID first.
fn gridIds(a: std.mem.Allocator, here: Here) ![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (here.build.tables.characters) |item| {
        if (std.mem.indexOfScalar(u32, out.items, item.id) == null) try out.append(a, item.id);
    }
    if (here.saved == .found) for (here.saved.found.save.characters) |who| {
        if (std.mem.indexOfScalar(u32, out.items, who.id) == null) try out.append(a, who.id);
    };
    std.mem.sort(u32, out.items, {}, std.sort.desc(u32));
    return out.items;
}

fn keyOf(a: std.mem.Allocator, id: u32) ![]const u8 {
    return std.fmt.allocPrint(a, "{d}", .{id});
}

fn nameOf(here: Here, id: u32) ![]const u8 {
    return nameIn(here.build.look.allocator, here.build.names, id);
}

/// A character's name as the screen shows it: the saved names (freshened from the game info), else
/// "Character {id}".
pub fn nameIn(a: std.mem.Allocator, names: names_mod.Names, id: u32) ![]const u8 {
    return names.character(id) orelse try std.fmt.allocPrint(a, "Character {d}", .{id});
}

/// The search (inside the name, any case) and each chip picked; a chip needs the game info's fact.
fn matches(here: Here, id: u32, want: changeparts.Want) !bool {
    const a = here.build.look.allocator;
    if (!try changeparts.nameHas(a, try nameOf(here, id), want.q)) return false;
    const agent = here.build.info.agents.map.get(try keyOf(a, id)) orelse gameinfo.Agent{};
    return changeparts.same(want.attribute, agent.attribute) and changeparts.same(want.specialty, agent.specialty) and changeparts.same(want.rarity, agent.rarity);
}

/// `M2`, or `Locked`; nothing when the save isn't known. The Mindscape is the one this window sent
/// since the save was written, if any: the server applies a change at once, and the save follows.
fn tileOf(here: Here, id: u32) !changeparts.Tile {
    const pic = battlecard.pic(here.build.words, .agent, id, try nameOf(here, id));
    if (here.saved != .found) return .{ .id = id, .pic = pic, .sub = null, .locked = false };
    const found = here.saved.found;
    if (found.save.character(id)) |who| {
        const mindscape = here.build.look.changes.sent.after(found.uid, id, mindscape_key, found.modified) orelse who.talents;
        return .{ .id = id, .pic = pic, .sub = try std.fmt.allocPrint(here.build.look.allocator, "M{d}", .{mindscape}), .locked = false };
    }
    const locked = std.mem.indexOfScalar(u32, found.locked, id) != null;
    return .{ .id = id, .pic = pic, .sub = if (locked) "Locked" else null, .locked = locked };
}

/// "Ether · Anomaly · S-rank", from what the game info knows.
fn factsOf(here: Here, id: u32) ![]const u8 {
    const agent = here.build.info.agents.map.get(try keyOf(here.build.look.allocator, id)) orelse return "";
    return changeparts.factsLine(here.build.look.allocator, &.{ agent.attribute, agent.specialty }, agent.rarity);
}

/// The right panel for `id`; `by_id` when it isn't in the grid (a letter tile, and no facts).
fn panelOf(here: Here, id: u32, by_id: bool) !Panel {
    const look = here.build.look;
    const a = look.allocator;
    const name = try nameOf(here, id);
    var pic = battlecard.pic(here.build.words, .agent, id, name);
    if (by_id) pic.picture = null;
    var panel: Panel = .{ .id = id, .pic = pic, .name = name, .facts = if (by_id) changeparts.by_id_text else try factsOf(here, id) };
    switch (here.saved) {
        .no_uid => panel.note = changeparts.no_uid_text,
        .no_save => |uid| panel.note = try std.fmt.allocPrint(a, no_save_text, .{uid}),
        .being_written => |uid| panel.note = try std.fmt.allocPrint(a, being_written_text, .{uid}),
        .found => |found| {
            const when = try savesscreen.savedText(a, look.system.localTime(found.modified), look.system.localTime(look.now).year);
            panel.saved = try std.fmt.allocPrint(a, saved_text, .{ found.uid, when });
            if (found.save.character(id)) |who| {
                panel.worn = try wornOf(here, found.save, who);
                panel.rows = try rowsOf(here, found.uid, found.modified, who);
            } else {
                panel.locked = .{
                    .lines = .{ try std.fmt.allocPrint(a, locked_text, .{ name, found.uid }), try std.fmt.allocPrint(a, unlocking_text, .{found.uid}) },
                    .button = try std.fmt.allocPrint(a, "Unlock {s}", .{name}),
                };
            }
        },
    }
    return panel;
}

/// The save's discs as a battle's loadout holds them: the first line is the main stat, the rest
/// substats whose rolls are their add value; an empty line is left out.
fn discsAsLoadout(a: std.mem.Allocator, discs: []const savefile.Disc) ![]const loadout.Disc {
    const out = try a.alloc(loadout.Disc, discs.len);
    for (discs, out) |d, *o| {
        o.* = .{ .slot = d.slot(), .id = d.id, .level = d.level };
        if (d.lines.len == 0) continue;
        if (d.lines[0].key != 0) o.main = .{ .key = d.lines[0].key, .base = d.lines[0].base, .rolls = 0 };
        var lines: std.ArrayList(loadout.Stat) = .empty;
        for (d.lines[1..]) |line| if (line.key != 0) try lines.append(a, .{ .key = line.key, .base = line.base, .rolls = line.add });
        o.subs = lines.items;
    }
    std.mem.sort(loadout.Disc, out, {}, struct {
        fn less(_: void, x: loadout.Disc, y: loadout.Disc) bool {
            return x.slot < y.slot;
        }
    }.less);
    return out;
}

/// Has on now, in a battle card's words.
fn wornOf(here: Here, save: savefile.Save, who: savefile.Character) !Worn {
    const a = here.build.look.allocator;
    const discs = try discsAsLoadout(a, try save.discsOf(a, who));
    var avatar: loadout.Avatar = .{ .id = who.id, .mindscape = who.talents, .discs = discs };
    if (save.weaponOf(who)) |w| avatar.weapon = .{ .id = w.id, .level = w.level, .refine = w.refine, .star = w.star };
    const gear = try battlecard.gearOf(a, avatar, here.build.words);

    const sets = try a.alloc(SetOut, gear.sets.len);
    for (gear.sets, sets) |s, *o| o.* = .{ .pic = s.pic, .pc = s.pc, .name = s.pic.name };
    const out_discs = try a.alloc(DiscOut, discs.len);
    for (discs, out_discs) |d, *o| {
        var parts: std.ArrayList([]const u8) = .empty;
        if (d.main) |m| try parts.append(a, try battlecard.statName(a, here.build.names, m.key));
        for (d.subs) |s| try parts.append(a, try std.fmt.allocPrint(a, "{s} \u{d7}{d}", .{ try battlecard.statName(a, here.build.names, s.key), s.rolls }));
        o.* = .{ .title = try std.fmt.allocPrint(a, "Disc {d}", .{d.slot}), .line = try std.mem.join(a, " \u{b7} ", parts.items) };
    }
    return .{
        .weapon = if (gear.weapon) |w| .{ .pic = w.pic, .name = w.pic.name, .line = w.line } else null,
        .sets = sets,
        .mains = gear.mains,
        .substats = gear.subs,
        .discs = out_discs,
    };
}

/// The Change rows for a character in the save, starting at the save's values, each shown at what
/// this window sent since the save was written.
fn rowsOf(here: Here, uid: u32, modified: i64, who: savefile.Character) ![]const RowOut {
    const a = here.build.look.allocator;
    const potential = try here.build.tables.potentialOf(a, who.id);
    const skins = try here.build.tables.skinsOf(a, who.id);
    var out: std.ArrayList(RowOut) = .empty;
    for (rows) |row| {
        const start = startOf(row, who, potential, skins) orelse continue;
        const limits = limitsOf(row, potential);
        var o: RowOut = .{ .key = row.key, .label = row.label, .kind = row.kind, .skill = row.sends == .skill, .min = if (limits) |l| l.min else null, .max = if (limits) |l| l.max else null, .options = null, .start = start, .value = start, .note = null };
        switch (row.sends) {
            .skill => {},
            .field => |field| switch (field) {
                .favorite => o.options = try a.dupe(Option, &.{ .{ .value = 1, .label = "Yes" }, .{ .value = 0, .label = "No" } }),
                .skin => {
                    var options: std.ArrayList(Option) = .empty;
                    for (skins) |skin| try options.append(a, .{ .value = skin, .label = try skinName(here, skin) });
                    if (std.mem.indexOfScalar(u32, skins, start) == null) try options.append(a, .{ .value = start, .label = try skinName(here, start) });
                    o.options = options.items;
                },
                .awakening => o.note = try potentialNote(a, uid, who, potential),
                else => {},
            },
        }
        o.value = here.build.look.changes.sent.after(uid, who.id, row.key, modified) orelse start;
        try out.append(a, o);
    }
    return out.items;
}

pub const Limits = struct { min: u32, max: u32 };

/// A row's limits: the table's, with Potential's top at the character's number of `potential`
/// rows. Null for Skin, whose options are its limits.
pub fn limitsOf(row: Row, potential: []const u32) ?Limits {
    if (row.sends == .field) switch (row.sends.field) {
        .awakening => return .{ .min = 0, .max = @intCast(potential.len) },
        .skin => return null,
        else => {},
    };
    return .{ .min = row.min, .max = row.max };
}

/// Whether the row offers `value` for a character whose save holds `start`: within its limits, or
/// for Skin one of `skins` or the save's own. Apply sends nothing else.
pub fn offers(row: Row, value: u32, start: u32, potential: []const u32, skins: []const u32) bool {
    const limits = limitsOf(row, potential) orelse return value == start or std.mem.indexOfScalar(u32, skins, value) != null;
    return value >= limits.min and value <= limits.max;
}

/// A row's start for `who`: the save's value (Potential as a level, 0 for none or while the save has
/// it switched off, so that its own level is a change; Skin as its ID, the first of `skins` for 0).
/// Null when the row isn't shown for them: Potential with no `potential` rows, Skin with no `skins`.
pub fn startOf(row: Row, who: savefile.Character, potential: []const u32, skins: []const u32) ?u32 {
    return switch (row.sends) {
        .skill => |skill| if (@intFromEnum(skill) < who.skill_levels.len) who.skill_levels[@intFromEnum(skill)] else row.min,
        .field => |field| switch (field) {
            .talents => who.talents,
            .level => who.level,
            .rank => who.rank,
            .favorite => @intFromBool(who.favorite),
            .awakening => if (potential.len == 0) null else if (potential_mod.isOn(who)) levelOf(who, potential) else 0,
            .skin => if (skins.len == 0) null else if (who.skin_id == 0) skins[0] else who.skin_id,
            .skill_level => unreachable,
        },
    };
}

/// The Potential level the save holds for `who`, on or off: 0 for none, or for one not in `potential`.
fn levelOf(who: savefile.Character, potential: []const u32) u32 {
    const i = std.mem.indexOfScalar(u32, potential, who.awake_id) orelse return 0;
    return @intCast(i + 1);
}

/// The Potential row's note: what turning it on does, while the save has it off; null once it's on.
fn potentialNote(a: std.mem.Allocator, uid: u32, who: savefile.Character, potential: []const u32) !?[]const u8 {
    if (potential_mod.isOn(who)) return null;
    const level = levelOf(who, potential);
    if (level == 0) return try std.fmt.allocPrint(a, potential_off_text, .{uid});
    return try std.fmt.allocPrint(a, potential_level_off_text, .{ level, uid });
}

/// The game info's name for a skin, else `Skin <id>`.
fn skinName(here: Here, id: u32) ![]const u8 {
    const a = here.build.look.allocator;
    return here.build.info.skins.map.get(try keyOf(a, id)) orelse try std.fmt.allocPrint(a, "Skin {d}", .{id});
}

// ---- tests ----

const protobuf = @import("../protobuf.zig");
const setup = @import("../setup.zig");
const changes_mod = @import("changes.zig");
const menu = @import("menu.zig");
const settingsfile = @import("settingsfile.zig");

const World = setup.World;
const testing = std.testing;

pub fn lookAt(world: *World, lane: *changes_mod.Changes) worker.Look {
    return .{
        .allocator = world.allocator,
        .io = testing.io,
        .layout = .{ .root = world.root },
        .system = world.system.system(),
        .settings = settingsfile.Settings{},
        .servers = menu.Servers.here,
        .task_label = "Play",
        .version = "0.1.0",
        .net = world.fake.net(),
        .now = world.now,
        .newer_release = null,
        .changes = lane,
    };
}

pub fn parsed(a: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
}

pub fn get(v: std.json.Value, name: []const u8) std.json.Value {
    return v.object.get(name).?;
}

/// `character.view` with `args` (JSON), parsed.
pub fn viewOf(world: *World, lane: *changes_mod.Changes, args: []const u8) !std.json.Value {
    const a = world.allocator;
    return parsed(a, try view(lookAt(world, lane), try parsed(a, args)));
}

fn idle(world: *World, args: []const u8) !std.json.Value {
    return viewOf(world, &changes_mod.idle_for_tests, args);
}

/// The build's list: Anby, Soldier 11, Ben, Seth, Vivian and a newcomer with two Potential rows.
const test_avatars =
    \\.{
    \\    .{ .id = 1011, .camp = 1 },
    \\    .{ .id = 1041, .camp = 1 },
    \\    .{ .id = 1121, .camp = 2 },
    \\    .{ .id = 1271, .camp = 3 },
    \\    .{ .id = 1331, .camp = 4 },
    \\    .{ .id = 1991, .camp = 12 },
    \\}
;

const test_gameinfo =
    \\{"format":1,"version":"9.9","read_at":1,
    \\ "agents":{
    \\  "1011":{"name":"Anby","attribute":"Electric","specialty":"Stun","rarity":"A"},
    \\  "1041":{"name":"Soldier 11","attribute":"Fire","specialty":"Attack","rarity":"S"},
    \\  "1121":{"name":"Ben","attribute":"Fire","specialty":"Defense","rarity":"A"},
    \\  "1271":{"name":"Seth","attribute":"Electric","specialty":"Defense","rarity":"A"},
    \\  "1331":{"name":"Vivian","attribute":"Ether","specialty":"Anomaly","rarity":"S"},
    \\  "1991":{"name":"Testa","attribute":"Fire","specialty":"Attack","rarity":"A"}},
    \\ "skins":{"3110110":"Test Outfit"}}
;

/// One character entry as the server writes it.
pub const Who = struct {
    id: u32,
    level: u32 = 60,
    rank: u32 = 6,
    talents: u32 = 0,
    favorite: bool = false,
    skills: [7]u32 = .{ 12, 12, 12, 12, 12, 7, 12 },
    skin: u32 = 0,
    weapon_uid: u32 = 0,
    discs: []const u32 = &.{},
    /// Potential is on when both are; `awake_id` is its level's row.
    awake_available: bool = false,
    awake_enabled: bool = false,
    awake_id: u32 = 0,
};

/// A disc: uid, id (set × 100 + rarity × 10 + slot), then lines of key, base and add.
pub const DiscIn = struct { uid: u32, id: u32, lines: []const [3]u32 };

pub fn saveBytes(a: std.mem.Allocator, who: []const Who, discs: []const DiscIn) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try protobuf.appendMessage(&out, a, 1, &.{ 0x08, 0x01 });
    var section: std.ArrayList(u8) = .empty;
    for (who) |w| {
        var entry: std.ArrayList(u8) = .empty;
        try protobuf.appendNumber(&entry, a, 1, w.id);
        try protobuf.appendNumber(&entry, a, 2, w.level);
        try protobuf.appendNumber(&entry, a, 4, w.rank);
        try protobuf.appendNumber(&entry, a, 5, w.talents);
        try protobuf.appendNumber(&entry, a, 7, @intFromBool(w.favorite));
        for (w.skills) |level| try protobuf.appendNumber(&entry, a, 8, level);
        try protobuf.appendNumber(&entry, a, 9, w.skin);
        try protobuf.appendNumber(&entry, a, 10, w.weapon_uid);
        for (w.discs) |uid| try protobuf.appendNumber(&entry, a, 11, uid);
        try protobuf.appendNumber(&entry, a, 12, @intFromBool(w.awake_available));
        try protobuf.appendNumber(&entry, a, 13, @intFromBool(w.awake_enabled));
        try protobuf.appendNumber(&entry, a, 14, w.awake_id);
        try protobuf.appendNumber(&entry, a, 15, 255);
        try protobuf.appendMessage(&section, a, 1, entry.items);
    }
    try protobuf.appendMessage(&out, a, 2, section.items);
    var engines: std.ArrayList(u8) = .empty;
    var engine: std.ArrayList(u8) = .empty;
    for ([_]u64{ 1, 14164, 60, 5, 1 }, 1..) |value, number| try protobuf.appendNumber(&engine, a, @intCast(number), value);
    try protobuf.appendMessage(&engines, a, 1, engine.items);
    try protobuf.appendMessage(&out, a, 3, engines.items);
    var disc_section: std.ArrayList(u8) = .empty;
    for (discs) |d| {
        var entry: std.ArrayList(u8) = .empty;
        for ([_]u64{ d.uid, d.id, 15, 5 }, 1..) |value, number| try protobuf.appendNumber(&entry, a, @intCast(number), value);
        for (d.lines) |fields| {
            var line: std.ArrayList(u8) = .empty;
            for (fields, 1..) |value, number| if (value != 0) try protobuf.appendNumber(&line, a, @intCast(number), value);
            try protobuf.appendMessage(&entry, a, 5, line.items);
        }
        try protobuf.appendMessage(&disc_section, a, 1, entry.items);
    }
    try protobuf.appendMessage(&out, a, 4, disc_section.items);
    return out.items;
}

/// Each disc's substats: Crit DMG twice, ATK% and Flat PEN once; disc 1 also HP% once, and disc 2
/// an empty line, as the server writes for a substat not rolled yet.
const subs = [_][3]u32{ .{ 21103, 48, 2 }, .{ 12102, 30, 1 }, .{ 23203, 9, 1 } };
const vivian_discs = [_]DiscIn{
    .{ .uid = 1, .id = 34341, .lines = &(.{.{ 11103, 2200, 0 }} ++ subs ++ .{.{ 11102, 30, 1 }}) },
    .{ .uid = 2, .id = 34342, .lines = &(.{.{ 12103, 316, 0 }} ++ subs ++ .{.{ 0, 0, 0 }}) },
    .{ .uid = 3, .id = 34343, .lines = &(.{.{ 13103, 184, 0 }} ++ subs) },
    .{ .uid = 4, .id = 34344, .lines = &(.{.{ 20103, 240, 0 }} ++ subs) },
    .{ .uid = 5, .id = 32845, .lines = &(.{.{ 31903, 300, 0 }} ++ subs) },
    .{ .uid = 6, .id = 32846, .lines = &(.{.{ 12102, 300, 0 }} ++ subs) },
};

/// UID 666's save: Anby, Soldier 11 at M6, Vivian geared, the newcomer at Potential 2, and 1502,
/// who isn't in the build's list. Ben and Seth are locked.
pub fn usualSave(a: std.mem.Allocator) ![]u8 {
    return saveBytes(a, &.{
        .{ .id = 1011 },
        .{ .id = 1041, .talents = 6 },
        .{ .id = 1331, .rank = 5, .talents = 2, .favorite = true, .skills = .{ 11, 10, 9, 8, 12, 6, 7 }, .weapon_uid = 0x10001, .discs = &.{ 0x20001, 0x20002, 0x20003, 0x20004, 0x20005, 0x20006 } },
        .{ .id = 1991, .awake_available = true, .awake_enabled = true, .awake_id = 199101 },
        .{ .id = 1502, .talents = 1 },
    }, &vivian_discs);
}

/// A save holding everyone the build lists.
fn fullSave(a: std.mem.Allocator) ![]u8 {
    return saveBytes(a, &.{ .{ .id = 1011 }, .{ .id = 1041 }, .{ .id = 1121 }, .{ .id = 1271 }, .{ .id = 1331 }, .{ .id = 1991 } }, &.{});
}

/// When the test saves were last written: 2026-09-28 18:15:17 UTC.
pub const saved_at: i64 = 1790622917 - 3600;

/// A world set up with the test list, game info and pictures, and one account per save (UID 666
/// onwards; none for a null), each save last written at `saved_at`. It and the helpers above are
/// shared with characteractions.zig's tests.
pub fn withCharacters(a: std.mem.Allocator, saves: []const ?[]const u8) !*World {
    return withCharactersOn(a, saves, .battlestats);
}

/// `withCharacters` on `source`; on Kaysanrooms the tables are in `server\`.
pub fn withCharactersOn(a: std.mem.Allocator, saves: []const ?[]const u8, source_kind: @import("../catalog.zig").Source) !*World {
    const io = testing.io;
    const world = try unlock.withSavesOn(a, saves, source_kind);
    const selection = (try world.state()).active.?.selection;
    const source = try (layout_mod.Layout{ .root = world.root }).serverCode(a, io, selection);
    const table = try std.fs.path.join(a, &.{ source, "assets", "filecfg", "AvatarBaseTemplateTb.zon" });
    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = table, .data = test_avatars });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/gameinfo.json", .data = test_gameinfo });
    try world.tmp.dir.createDirPath(io, "ZZZPSTools/images");
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/images/agent-1331.png", .data = "x" });
    try world.tmp.dir.writeFile(io, .{ .sub_path = "ZZZPSTools/images/element-Fire.png", .data = "x" });
    for (saves, 0..) |save, index| if (save != null) try touch(world, @intCast(666 + index), saved_at);
    return world;
}

pub fn savePathIn(world: *World, uid: u32) ![]const u8 {
    return std.fmt.allocPrint(world.allocator, "ZZZPSTools/data/Persistent/LocalStorage/USD_{d}.bin", .{uid});
}

/// Sets UID `uid`'s save's modified time.
pub fn touch(world: *World, uid: u32, seconds: i64) !void {
    var file = try world.tmp.dir.openFile(testing.io, try savePathIn(world, uid), .{ .mode = .read_write });
    defer file.close(testing.io);
    try file.setTimestamps(testing.io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(@as(i96, seconds) * std.time.ns_per_s) } });
}

fn tileIds(a: std.mem.Allocator, got: std.json.Value) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (get(got, "tiles").array.items) |t| try out.print(a, "{d} ", .{get(t, "id").integer});
    return out.items;
}

pub fn rowOf(panel: std.json.Value, key: []const u8) ?std.json.Value {
    for (get(panel, "rows").array.items) |r| if (std.mem.eql(u8, get(r, "key").string, key)) return r;
    return null;
}

test "the grid holds the build's characters and the save's, highest ID first, with M and Locked" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withCharacters(a, &.{try usualSave(a)});
    defer world.deinit();

    const got = try idle(world, "{\"uid\":\"666\"}");
    try testing.expectEqualStrings("1991 1502 1331 1271 1121 1041 1011 ", try tileIds(a, got));
    const tiles = get(got, "tiles").array.items;
    const want_sub = [_][]const u8{ "M0", "M1", "M2", "Locked", "Locked", "M6", "M0" };
    for (tiles, want_sub) |t, sub| try testing.expectEqualStrings(sub, get(t, "sub").string);
    try testing.expect(get(tiles[3], "locked").bool and get(tiles[4], "locked").bool);
    try testing.expect(!get(tiles[2], "locked").bool);
    // Names from the game info, a plain name for one the build lacks, and pictures where kept.
    try testing.expectEqualStrings("Testa", get(get(tiles[0], "pic"), "name").string);
    try testing.expectEqualStrings("Character 1502", get(get(tiles[1], "pic"), "name").string);
    try testing.expectEqualStrings("C", get(get(tiles[1], "pic"), "letter").string);
    try testing.expectEqualStrings("/images/agent-1331.png", get(get(tiles[2], "pic"), "picture").string);
    try testing.expect(get(get(tiles[3], "pic"), "picture") == .null);
    try testing.expect(get(got, "empty") == .null);
    try testing.expect(get(got, "by_id") == .null);
    // The UID line names the player.
    try testing.expectEqualStrings("tester", get(get(got, "uid"), "name").string);
    try testing.expect(get(get(got, "uid"), "note") == .null);
    // Nothing picked: the first tile is shown.
    try testing.expectEqual(@as(i64, 1991), get(get(got, "panel"), "id").integer);
    // The chips, with the attribute pictures kept.
    const chips = get(got, "chips");
    const attributes = get(chips, "attribute").array.items;
    try testing.expectEqual(@as(usize, 6), attributes.len);
    try testing.expectEqualStrings("Fire", get(attributes[1], "value").string);
    try testing.expectEqualStrings("/images/element-Fire.png", get(attributes[1], "icon").string);
    try testing.expect(get(attributes[0], "icon") == .null);
    try testing.expect(!get(attributes[1], "on").bool);
    try testing.expectEqual(@as(usize, 7), get(chips, "specialty").array.items.len);
    try testing.expectEqualStrings("S", get(get(chips, "rarity").array.items[0], "label").string);
}

test "search and the chips filter the grid" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withCharacters(a, &.{try usualSave(a)});
    defer world.deinit();

    try testing.expectEqualStrings("1331 1011 ", try tileIds(a, try idle(world, "{\"uid\":\"666\",\"q\":\"an\"}")));
    try testing.expectEqualStrings("1331 1011 ", try tileIds(a, try idle(world, "{\"uid\":\"666\",\"q\":\"AN\"}")));
    const fire = try idle(world, "{\"uid\":\"666\",\"attribute\":\"Fire\",\"specialty\":\"Attack\",\"rarity\":\"S\"}");
    try testing.expectEqualStrings("1041 ", try tileIds(a, fire));
    try testing.expect(get(get(get(fire, "chips"), "attribute").array.items[1], "on").bool);
    try testing.expect(get(get(get(fire, "chips"), "specialty").array.items[0], "on").bool);
    try testing.expectEqualStrings("1991 1121 1041 ", try tileIds(a, try idle(world, "{\"uid\":\"666\",\"attribute\":\"Fire\",\"q\":\"e\"}")));
    const nothing = try idle(world, "{\"uid\":\"666\",\"q\":\"zzz\"}");
    try testing.expectEqual(@as(usize, 0), get(nothing, "tiles").array.items.len);
    try testing.expectEqualStrings("No agent matches.", get(nothing, "empty").string);
    // What the page sends is read strictly.
    try testing.expectError(error.NotUnderstood, view(lookAt(world, &changes_mod.idle_for_tests), try parsed(a, "{\"q\":1}")));
    try testing.expectError(error.NotUnderstood, view(lookAt(world, &changes_mod.idle_for_tests), try parsed(a, "{\"loudest\":true}")));
    try testing.expectError(error.NotUnderstood, view(lookAt(world, &changes_mod.idle_for_tests), try parsed(a, "[1]")));
}

test "a character in the save shows what they have on and starts the rows at the save" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withCharacters(a, &.{try usualSave(a)});
    defer world.deinit();

    const got = try idle(world, "{\"uid\":\"666\",\"selected\":1331}");
    const panel = get(got, "panel");
    try testing.expectEqual(@as(i64, 1331), get(panel, "id").integer);
    try testing.expectEqualStrings("Vivian", get(panel, "name").string);
    try testing.expectEqualStrings("Ether \u{b7} Anomaly \u{b7} S-rank", get(panel, "facts").string);
    const when = try savesscreen.savedText(a, world.system.system().localTime(saved_at), world.system.system().localTime(world.now).year);
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "From UID 666's save, last saved {s}. Kick saves it, so this catches up.", .{when}), get(panel, "saved").string);
    try testing.expectEqualStrings("From UID 666's save, last saved 28 Sep, 14:15. Kick saves it, so this catches up.", get(panel, "saved").string);
    try testing.expect(get(panel, "note") == .null);
    try testing.expect(get(panel, "locked") == .null);

    const worn = get(panel, "worn");
    const weapon = get(worn, "weapon");
    try testing.expectEqualStrings("Plume of Rebirth", get(weapon, "name").string);
    try testing.expectEqualStrings("R1 \u{b7} Lv60", get(weapon, "line").string);
    const sets = get(worn, "sets").array.items;
    try testing.expectEqual(@as(usize, 2), sets.len);
    try testing.expectEqualStrings("4pc", get(sets[0], "pc").string);
    try testing.expectEqualStrings("2pc", get(sets[1], "pc").string);
    try testing.expectEqualStrings("Astral Voice", get(sets[1], "name").string);
    const mains = get(worn, "mains").array.items;
    try testing.expectEqual(@as(usize, 3), mains.len);
    try testing.expectEqualStrings("[4] Crit Rate", mains[0].string);
    try testing.expectEqualStrings("[5] Ether DMG Bonus", mains[1].string);
    try testing.expectEqualStrings("[6] ATK%", mains[2].string);
    const substats = get(worn, "substats").array.items;
    try testing.expectEqual(@as(usize, 4), substats.len);
    try testing.expectEqualStrings("Crit DMG \u{d7}12", substats[0].string);
    // A tie follows names.json's roll order: ATK% before Flat PEN.
    try testing.expectEqualStrings("ATK% \u{d7}6", substats[1].string);
    try testing.expectEqualStrings("Flat PEN \u{d7}6", substats[2].string);
    try testing.expectEqualStrings("HP% \u{d7}1", substats[3].string);
    const discs = get(worn, "discs").array.items;
    try testing.expectEqual(@as(usize, 6), discs.len);
    try testing.expectEqualStrings("Disc 1", get(discs[0], "title").string);
    try testing.expectEqualStrings("Flat HP \u{b7} Crit DMG \u{d7}2 \u{b7} ATK% \u{d7}1 \u{b7} Flat PEN \u{d7}1 \u{b7} HP% \u{d7}1", get(discs[0], "line").string);
    try testing.expectEqualStrings("Flat ATK \u{b7} Crit DMG \u{d7}2 \u{b7} ATK% \u{d7}1 \u{b7} Flat PEN \u{d7}1", get(discs[1], "line").string);
    try testing.expectEqualStrings("Disc 6", get(discs[5], "title").string);

    // The rows, in order, starting at the save; no Potential or Skin for her.
    var keys: std.ArrayList(u8) = .empty;
    for (get(panel, "rows").array.items) |r| try keys.print(a, "{s} ", .{get(r, "key").string});
    try testing.expectEqualStrings("mindscape level rank core_skill basic_attack dodge assist special_attack chain_attack favorite ", keys.items);
    const starts = [_]struct { key: []const u8, start: i64 }{
        .{ .key = "mindscape", .start = 2 },      .{ .key = "level", .start = 60 },        .{ .key = "rank", .start = 5 },
        .{ .key = "core_skill", .start = 6 },     .{ .key = "basic_attack", .start = 11 }, .{ .key = "dodge", .start = 9 },
        .{ .key = "assist", .start = 7 },         .{ .key = "special_attack", .start = 10 }, .{ .key = "chain_attack", .start = 8 },
        .{ .key = "favorite", .start = 1 },
    };
    for (starts) |s| {
        const r = rowOf(panel, s.key).?;
        try testing.expectEqual(s.start, get(r, "start").integer);
        try testing.expectEqual(s.start, get(r, "value").integer);
    }
    // The skill levels say so (Skill levels and Max all go with them); no other row does.
    var skill_keys: std.ArrayList(u8) = .empty;
    for (get(panel, "rows").array.items) |r| {
        const skill = r.object.get("skill") orelse return error.NoSkillField;
        if (skill.bool) try skill_keys.print(a, "{s} ", .{get(r, "key").string});
    }
    try testing.expectEqualStrings("core_skill basic_attack dodge assist special_attack chain_attack ", skill_keys.items);
    const mindscape = rowOf(panel, "mindscape").?;
    try testing.expectEqualStrings("Mindscape", get(mindscape, "label").string);
    try testing.expectEqualStrings("seg", get(mindscape, "kind").string);
    try testing.expectEqual(@as(i64, 0), get(mindscape, "min").integer);
    try testing.expectEqual(@as(i64, 6), get(mindscape, "max").integer);
    try testing.expect(get(mindscape, "options") == .null);
    const level = rowOf(panel, "level").?;
    try testing.expectEqualStrings("step", get(level, "kind").string);
    try testing.expectEqual(@as(i64, 1), get(level, "min").integer);
    try testing.expectEqual(@as(i64, 60), get(level, "max").integer);
    try testing.expectEqualStrings("Rank (promotion)", get(rowOf(panel, "rank").?, "label").string);
    try testing.expectEqual(@as(i64, 7), get(rowOf(panel, "core_skill").?, "max").integer);
    try testing.expectEqualStrings("Chain Attack", get(rowOf(panel, "chain_attack").?, "label").string);
    try testing.expectEqual(@as(i64, 12), get(rowOf(panel, "chain_attack").?, "max").integer);
    const favorite = rowOf(panel, "favorite").?;
    try testing.expectEqualStrings("Favorite in game", get(favorite, "label").string);
    const yes_no = get(favorite, "options").array.items;
    try testing.expectEqualStrings("Yes", get(yes_no[0], "label").string);
    try testing.expectEqual(@as(i64, 1), get(yes_no[0], "value").integer);
    try testing.expectEqualStrings("No", get(yes_no[1], "label").string);

    // The newcomer has two Potential rows and reached the second.
    const testa = get(try idle(world, "{\"uid\":\"666\",\"selected\":1991}"), "panel");
    const potential = rowOf(testa, "potential").?;
    try testing.expectEqualStrings("seg", get(potential, "kind").string);
    try testing.expectEqual(@as(i64, 0), get(potential, "min").integer);
    try testing.expectEqual(@as(i64, 2), get(potential, "max").integer);
    try testing.expectEqual(@as(i64, 2), get(potential, "start").integer);
    try testing.expect(rowOf(testa, "skin") == null);
    // Anby has a skin, named by the game info; 0 in the save is the first.
    const anby = get(try idle(world, "{\"uid\":\"666\",\"selected\":1011}"), "panel");
    try testing.expect(rowOf(anby, "potential") == null);
    const skin = rowOf(anby, "skin").?;
    try testing.expectEqualStrings("select", get(skin, "kind").string);
    try testing.expect(get(skin, "min") == .null);
    try testing.expectEqual(@as(i64, 3110110), get(skin, "start").integer);
    const skins = get(skin, "options").array.items;
    try testing.expectEqual(@as(usize, 1), skins.len);
    try testing.expectEqualStrings("Test Outfit", get(skins[0], "label").string);
    // Nothing on: no W-Engine and no discs.
    const anby_worn = get(anby, "worn");
    try testing.expect(get(anby_worn, "weapon") == .null);
    try testing.expectEqual(@as(usize, 0), get(anby_worn, "discs").array.items.len);
    try testing.expectEqual(@as(usize, 0), get(anby_worn, "sets").array.items.len);
}

test "Potential that's switched off starts at 0, and its row says what turning it on does" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const newcomers = [_]Who{
        .{ .id = 1991, .awake_id = 199101 },
        .{ .id = 1991 },
        .{ .id = 1991, .awake_available = true, .awake_enabled = true, .awake_id = 199101 },
        .{ .id = 1991, .awake_available = true, .awake_id = 199100 },
        .{ .id = 1991, .awake_enabled = true, .awake_id = 199100 },
        // A level this build has no row for reads as none.
        .{ .id = 1991, .awake_id = 199109 },
    };
    var saves: [newcomers.len]?[]const u8 = undefined;
    for (newcomers, &saves) |who, *save| save.* = try saveBytes(a, &.{ .{ .id = 1011 }, who }, &.{});
    const world = try withCharacters(a, &saves);
    defer world.deinit();

    const cases = [_]struct { start: i64, note: ?[]const u8 }{
        .{ .start = 0, .note = "The save has level 2, but it's switched off. Pick a level to turn it on: that kicks UID 666 if they're in the game, and backs up the save first." },
        .{ .start = 0, .note = "Turning it on kicks UID 667 if they're in the game, and backs up the save first." },
        .{ .start = 2, .note = null },
        .{ .start = 0, .note = "The save has level 1, but it's switched off. Pick a level to turn it on: that kicks UID 669 if they're in the game, and backs up the save first." },
        .{ .start = 0, .note = "The save has level 1, but it's switched off. Pick a level to turn it on: that kicks UID 670 if they're in the game, and backs up the save first." },
        .{ .start = 0, .note = "Turning it on kicks UID 671 if they're in the game, and backs up the save first." },
    };
    for (cases, 666..) |case, uid| {
        const panel = get(try idle(world, try std.fmt.allocPrint(a, "{{\"uid\":\"{d}\",\"selected\":1991}}", .{uid})), "panel");
        const potential = rowOf(panel, "potential").?;
        try testing.expectEqual(case.start, get(potential, "start").integer);
        try testing.expectEqual(case.start, get(potential, "value").integer);
        // What the row offers is the same, on or off.
        try testing.expectEqual(@as(i64, 0), get(potential, "min").integer);
        try testing.expectEqual(@as(i64, 2), get(potential, "max").integer);
        for (get(panel, "rows").array.items) |r| {
            const note = r.object.get("note") orelse return error.NoNoteField;
            const wanted = if (std.mem.eql(u8, get(r, "key").string, "potential")) case.note else null;
            if (wanted) |text| try testing.expectEqualStrings(text, note.string) else try testing.expect(note == .null);
        }
    }
}

test "a locked character offers the unlock, and Unlock all counts them" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withCharacters(a, &.{ try usualSave(a), try fullSave(a) });
    defer world.deinit();

    const got = try idle(world, "{\"uid\":\"666\",\"selected\":1271}");
    const panel = get(got, "panel");
    try testing.expectEqualStrings("Seth", get(panel, "name").string);
    const locked = get(panel, "locked");
    const lines = get(locked, "lines").array.items;
    try testing.expectEqual(@as(usize, 2), lines.len);
    try testing.expectEqualStrings("Seth isn't in UID 666's save yet, so the game shows them as locked.", lines[0].string);
    try testing.expectEqualStrings("Unlocking kicks UID 666 if they're in the game, and backs up the save first.", lines[1].string);
    try testing.expectEqualStrings("Unlock Seth", get(locked, "button").string);
    try testing.expect(get(panel, "worn") == .null);
    try testing.expectEqual(@as(usize, 0), get(panel, "rows").array.items.len);
    try testing.expect(get(panel, "saved") != .null);
    const all = get(got, "unlock_all");
    try testing.expectEqualStrings("Unlock all 2", get(all, "label").string);
    try testing.expectEqualStrings("Kicks UID 666 if they're in the game and backs up the save first.", get(all, "hint").string);

    // UID 667 has everyone.
    const full = try idle(world, "{\"uid\":\"667\"}");
    try testing.expect(get(full, "unlock_all") == .null);
    for (get(full, "tiles").array.items) |t| try testing.expect(!get(t, "locked").bool);
}

/// What character `id`'s tile says under the name.
fn tileSub(view_reply: std.json.Value, id: i64) []const u8 {
    for (get(view_reply, "tiles").array.items) |tile| {
        if (get(tile, "id").integer == id) return get(tile, "sub").string;
    }
    return "no tile";
}

test "sent values start the rows and show on the tile until the save is newer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withCharacters(a, &.{try usualSave(a)});
    defer world.deinit();
    var lane: changes_mod.Changes = .init(testing.allocator, testing.io);
    defer lane.deinit();

    try lane.sent.put(666, 1331, "level", 50, saved_at + 10);
    // Another player's and another character's are left alone.
    try lane.sent.put(667, 1331, "mindscape", 6, saved_at + 10);
    try lane.sent.put(666, 1011, "mindscape", 6, saved_at + 10);
    const sent = get(try viewOf(world, &lane, "{\"uid\":\"666\",\"selected\":1331}"), "panel");
    try testing.expectEqual(@as(i64, 50), get(rowOf(sent, "level").?, "value").integer);
    try testing.expectEqual(@as(i64, 60), get(rowOf(sent, "level").?, "start").integer);
    try testing.expectEqual(@as(i64, 2), get(rowOf(sent, "mindscape").?, "value").integer);

    // The server applies a change at once, so the tile shows the Mindscape sent, not the save's.
    const before = try viewOf(world, &lane, "{\"uid\":\"666\",\"selected\":1331}");
    try testing.expectEqualStrings("M2", tileSub(before, 1331));
    try lane.sent.put(666, 1331, "mindscape", 5, saved_at + 10);
    const now = try viewOf(world, &lane, "{\"uid\":\"666\",\"selected\":1331}");
    try testing.expectEqualStrings("M5", tileSub(now, 1331));
    try testing.expectEqual(@as(i64, 5), get(rowOf(get(now, "panel"), "mindscape").?, "value").integer);

    // The save written after it: the save's value.
    try touch(world, 666, saved_at + 20);
    const last = try viewOf(world, &lane, "{\"uid\":\"666\",\"selected\":1331}");
    const later = get(last, "panel");
    try testing.expectEqual(@as(i64, 60), get(rowOf(later, "level").?, "value").integer);
    try testing.expectEqualStrings("M2", tileSub(last, 1331));
}

test "a UID with no save, an odd UID box and a save cut mid-write" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const good = try usualSave(a);
    const world = try withCharacters(a, &.{ good, null });
    defer world.deinit();

    const none = try idle(world, "{\"uid\":\"667\"}");
    const none_panel = get(none, "panel");
    try testing.expectEqualStrings("UID 667 has no save on this server yet. Log in to the game, then Kick to save.", get(none_panel, "note").string);
    try testing.expect(get(none_panel, "saved") == .null);
    try testing.expectEqual(@as(usize, 0), get(none_panel, "rows").array.items.len);
    try testing.expect(get(none_panel, "locked") == .null);
    try testing.expect(get(none, "unlock_all") == .null);
    // The build's list, nobody marked.
    try testing.expectEqualStrings("1991 1331 1271 1121 1041 1011 ", try tileIds(a, none));
    // An account with no username kept: no name and no note.
    try testing.expect(get(get(none, "uid"), "name") == .null and get(get(none, "uid"), "note") == .null);

    const away = try idle(world, "{\"uid\":\"999\"}");
    try testing.expectEqualStrings("not on this server yet", get(get(away, "uid"), "note").string);

    for ([_][]const u8{ "{\"uid\":\"\"}", "{\"uid\":\"abc\"}", "{}" }) |args| {
        const empty = try idle(world, args);
        try testing.expect(get(get(empty, "uid"), "note") == .null);
        try testing.expect(get(get(empty, "uid"), "name") == .null);
        const panel = get(empty, "panel");
        try testing.expectEqual(@as(usize, 0), get(panel, "rows").array.items.len);
        try testing.expectEqualStrings("Type the player's UID first.", get(panel, "note").string);
        try testing.expect(get(empty, "unlock_all") == .null);
        for (get(empty, "tiles").array.items) |t| try testing.expect(get(t, "sub") == .null);
    }

    // Cut mid-write, or just emptied for it: the grid still shows, and nobody is marked Locked.
    for ([_][]const u8{ good[0 .. good.len / 2], "" }) |part| {
        try world.tmp.dir.writeFile(testing.io, .{ .sub_path = try savePathIn(world, 666), .data = part });
        const cut = try idle(world, "{\"uid\":\"666\",\"selected\":1271}");
        try testing.expectEqualStrings("UID 666's save is being written. It shows again in a moment.", get(get(cut, "panel"), "note").string);
        try testing.expect(get(get(cut, "panel"), "locked") == .null);
        try testing.expectEqualStrings("1991 1331 1271 1121 1041 1011 ", try tileIds(a, cut));
        for (get(cut, "tiles").array.items) |t| {
            try testing.expect(!get(t, "locked").bool);
            try testing.expect(get(t, "sub") == .null);
        }
        try testing.expect(get(cut, "unlock_all") == .null);
    }
}

test "opened by ID" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const world = try withCharacters(a, &.{try usualSave(a)});
    defer world.deinit();

    const got = try idle(world, "{\"uid\":\"666\",\"by_id\":\"1999\"}");
    try testing.expect(get(got, "by_id") == .null);
    const panel = get(got, "panel");
    try testing.expectEqual(@as(i64, 1999), get(panel, "id").integer);
    try testing.expect(get(get(panel, "pic"), "picture") == .null);
    try testing.expectEqualStrings("C", get(get(panel, "pic"), "letter").string);
    try testing.expectEqualStrings("Character 1999", get(panel, "name").string);
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(panel, "facts").string);
    try testing.expectEqualStrings("Character 1999 isn't in UID 666's save yet, so the game shows them as locked.", get(get(panel, "locked"), "lines").array.items[0].string);
    // It isn't added to the grid.
    try testing.expectEqualStrings("1991 1502 1331 1271 1121 1041 1011 ", try tileIds(a, got));
    // The page keeps sending it as the one picked.
    try testing.expectEqualStrings("Opened by ID. It isn't in this list yet.", get(get(try idle(world, "{\"uid\":\"666\",\"selected\":1999}"), "panel"), "facts").string);

    // A listed ID jumps to its tile.
    const listed = try idle(world, "{\"uid\":\"666\",\"by_id\":\" 1331 \"}");
    try testing.expectEqual(@as(i64, 1331), get(get(listed, "panel"), "id").integer);
    try testing.expectEqualStrings("Ether \u{b7} Anomaly \u{b7} S-rank", get(get(listed, "panel"), "facts").string);

    // Out of range or not a number: refused, and the picked one stays.
    const refused = try idle(world, "{\"uid\":\"666\",\"by_id\":\"2011\",\"selected\":1041}");
    try testing.expectEqualStrings("The active build has no character with ID 2011.", get(get(refused, "by_id"), "refused").string);
    try testing.expectEqual(@as(i64, 1041), get(get(refused, "panel"), "id").integer);
    try testing.expectEqualStrings("Type the character ID as a number.", get(get(try idle(world, "{\"uid\":\"666\",\"by_id\":\"Seth\"}"), "by_id"), "refused").string);
}

test "nothing set up is refused" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try World.init(a);
    defer fresh.deinit();
    try testing.expectError(error.NotSetUp, view(lookAt(fresh, &changes_mod.idle_for_tests), try parsed(a, "{\"uid\":\"666\"}")));
}

test "the rows table names what each row sends" {
    try testing.expectEqual(@as(usize, 12), rows.len);
    try testing.expectEqualStrings("mindscape", rows[0].key);
    try testing.expectEqual(Sends{ .field = .talents }, rows[0].sends);
    try testing.expectEqual(Sends{ .skill = .core_skill }, rows[3].sends);
    try testing.expectEqual(Sends{ .skill = .common_attack }, rows[4].sends);
    try testing.expectEqual(Sends{ .skill = .evade }, rows[5].sends);
    try testing.expectEqual(Sends{ .skill = .assist_skill }, rows[6].sends);
    try testing.expectEqual(Sends{ .skill = .special_attack }, rows[7].sends);
    try testing.expectEqual(Sends{ .skill = .cooperate_skill }, rows[8].sends);
    try testing.expectEqual(Sends{ .field = .awakening }, rows[9].sends);
    try testing.expectEqual(Sends{ .field = .skin }, rows[10].sends);
    try testing.expectEqual(Sends{ .field = .favorite }, rows[11].sends);
}
