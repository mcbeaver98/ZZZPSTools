//! The window's own words for messages that name a CLI command or a key. The engine says
//! "`ZZZPSTools run --logger` turns it back on"; the window has no command line, so it says
//! where to click instead. Anything not in the table is shown as it is.

const std = @import("std");
const words_mod = @import("../words.zig");

pub const Default = enum { keep, empty };

/// `cli` and `window` may each hold `{}` several times, the same number each: the text there is
/// carried over. A row matches inside a longer text and replaces just the part it matched; a
/// `whole` row matches only the entire text.
pub const Row = struct { cli: []const u8, window: []const u8, default: Default = .keep, whole: bool = false };

/// A yes/no question (its whole label) the window answers Yes by default, though the engine's
/// default is No, and the task rows it applies to. The owner asked for it on 2026-11-14 for Zift's
/// "Continue?" right before a .ziff is applied (so only in the rows that apply update files).
/// Clean asks the same "Continue?" before it deletes files, and there No stays the default. The
/// terminal keeps its own default (`[y/N]`). "Continue?" is Zift's literal; worker.zig's test pins it.
pub const YesIn = struct { label: []const u8, tasks: []const []const u8 };

pub const yes_in_window: []const YesIn = &.{
    .{ .label = "Continue?", .tasks = &.{ "update", "setup", "setup.first" } },
};

pub fn yesInWindow(label: []const u8, task: []const u8) bool {
    for (yes_in_window) |one| {
        if (!std.mem.eql(u8, one.label, label)) continue;
        for (one.tasks) |name| if (std.mem.eql(u8, name, task)) return true;
    }
    return false;
}

pub const rows: []const Row = &.{
    .{
        .cli = "Run `ZZZPSTools update-tool` to update it.",
        .window = "Use Update ZZZPSTools on the Update screen to update it.",
    },
    .{
        .cli = "The combat logger is off. `ZZZPSTools run --logger` turns it back on.",
        .window = "The combat logger is off. Turn it on again here in Settings.",
    },
    .{
        .cli = "ZZZPSTools couldn't keep its own copy of the combat logger, so `ZZZPSTools run --logger` can't bring it back until it can.",
        .window = "ZZZPSTools couldn't keep its own copy of the combat logger, so Settings can't turn it back on until it can.",
    },
    .{
        .cli = "A logger made for {} can be dropped into the game folder, or given to `ZZZPSTools setup`.",
        .window = "A logger made for {} can be picked with Use a newer file.",
    },
    .{
        .cli = "`ZZZPSTools setup` can download it, or get it from",
        .window = "Setup can download it, or get it from",
    },
    .{
        .cli = "If you've just installed it, open a new window first.",
        .window = "If you've just installed it, close ZZZPSTools and open it again first.",
    },
    .{
        .cli = "Combat logger file (its thaumiel.dll), or Enter to skip",
        .window = "The combat logger file (its thaumiel.dll)",
        .default = .empty,
    },
    .{
        .cli = "Live game folder (the one with ZenlessZoneZero.exe), or Enter to skip",
        .window = "Live game folder (the one with ZenlessZoneZero.exe)",
        .default = .empty,
    },
    .{
        .cli = "{} can't be opened. Check the path and try again, or press Enter to skip.",
        .window = "{} can't be opened. Check the path and try again.",
    },
    .{
        .cli = "The servers are running. Stop them first: press q in the window where `ZZZPSTools run` is active.",
        .window = "The servers are running. Stop them first, in the command-line window they were started from.",
    },
    .{
        .cli = "`ZZZPSTools {}` is running in another window. Wait for it to finish, then try again.",
        .window = "ZZZPSTools is busy with {} in another window. Wait for it to finish, then try again.",
    },
    .{
        .cli = "Servers started by an earlier `ZZZPSTools run` are still running.",
        .window = "Servers started earlier are still running.",
    },
    .{
        .cli = "Check that the game files are complete, for example with `ZZZPSTools verify`.",
        .window = "Check that the game files are complete, for example with Verify in Setup.",
    },
    // livesetup.settle, which Settings' Delete the copy reaches.
    .{
        .cli = "The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first (or turn on live audio in ZZZPSTools with `ZZZPSTools live-audio on`).",
        .window = "The LiveAudio script's live audio is still in the game folder. Run its RESTORE beta audio.cmd first, then try again.",
    },
    .{
        .cli = "The game is still running with live audio in. Close it, then run the command again.",
        .window = "The game is still running with live audio in. Close it, then try again.",
    },
    .{
        .cli = "The beta's own audio couldn't be put back (1 file). Close the game (and check antivirus software isn't holding the file), then run the command again.",
        .window = "The beta's own audio couldn't be put back (1 file). Close the game (and check antivirus software isn't holding the file), then try again.",
    },
    .{
        .cli = "The beta's own audio couldn't be put back ({} files). Close the game (and check antivirus software isn't holding the files), then run the command again.",
        .window = "The beta's own audio couldn't be put back ({} files). Close the game (and check antivirus software isn't holding the files), then try again.",
    },
    // words.reason, which a Settings task can reach if state.zon breaks after the look.
    .{
        .cli = "ZZZPSTools' settings file, state.zon, is damaged. Rename it, then run `ZZZPSTools setup` again.",
        .window = "ZZZPSTools' settings file, state.zon, is damaged. Rename it, then set up again.",
    },
    // Setup, Verify, Clean and Settings (piece 8, Part A). The most specific rows come first, so a
    // general one at the end can't spoil them.
    // A full client whose archive is used up while it's unpacked.
    .{
        .cli = "Part of the archive is used up, so don't delete either. Run `ZZZPSTools setup` again to carry on.",
        .window = "Part of the archive is used up, so don't delete either. Set up again to carry on.",
    },
    .{
        .cli = "None of the archive is used up yet. Run `ZZZPSTools setup` again to carry on.",
        .window = "None of the archive is used up yet. Set up again to carry on.",
    },
    .{
        .cli = "files are out. Run `ZZZPSTools setup` again to finish.",
        .window = "files are out. Set up again to finish.",
    },
    .{
        .cli = "Run `ZZZPSTools setup` and pick \"Carry on unpacking\", or \"A full-client archive\" with the same archive and folder.",
        .window = "Set up again and pick \"Carry on unpacking\", or \"A full-client archive\" with the same archive and folder.",
    },
    .{
        .cli = "Setup complete. Run `ZZZPSTools run`.",
        .window = "Setup complete. Start the game from Play.",
    },
    .{
        .cli = "Pick a game folder with the {}, or run setup again and pick a version for the {}.",
        .window = "Pick a game folder with the {}, or set up again and pick a version for the {}.",
    },
    .{
        .cli = "{} isn't an update package: it has no hdifffiles.txt. If it's a full game, run `ZZZPSTools setup` and pick \"A full-client archive (.zip or .tar.zst) to unpack\".",
        .window = "{} isn't an update package: it has no hdifffiles.txt. If it's a full game, set up again and pick \"A full-client archive (.zip or .tar.zst) to unpack\".",
    },
    .{
        .cli = "`ZZZPSTools verify` checks them.",
        .window = "Verify in Setup checks them.",
    },
    .{
        .cli = "`ZZZPSTools verify` checks again.",
        .window = "Verify in Setup checks again.",
    },
    .{
        .cli = "Run `ZZZPSTools update` to carry on.",
        .window = "Carry on from the Update screen.",
    },
    .{
        .cli = "Run `ZZZPSTools setup` again to carry on.",
        .window = "Set up again to carry on.",
    },
    .{
        .cli = "{} {} applied. To apply {}, run `ZZZPSTools update {}`.",
        .window = "{} {} applied. To apply {}, use Update with {}.",
    },
    .{
        .cli = "To finish, run `ZZZPSTools setup` again and give it the packages still to apply.",
        .window = "To finish, set up again and give it the packages still to apply.",
    },
    .{
        .cli = "into a new folder with `ZZZPSTools setup` (pick",
        .window = "into a new folder with Setup (pick",
    },
    .{
        .cli = "To finish it, run `ZZZPSTools update <file.ziff>` with the same .ziff file, or `ZZZPSTools setup` again if setup was updating the game. It carries on where it stopped.",
        .window = "To finish it, use Update with the same .ziff file, or set up again if setup was updating the game. It carries on where it stopped.",
    },
    .{
        .cli = "To finish it, run `ZZZPSTools update <package>...` with the same package files, or `ZZZPSTools setup` again if setup was updating the game.",
        .window = "To finish it, use Update with the same package files, or set up again if setup was updating the game.",
    },
    .{
        .cli = "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup` first.",
        .window = "ZZZPSTools isn't set up yet. Set it up first, in Setup.",
    },
    .{
        .cli = "Run `ZZZPSTools verify` to check every game file.",
        .window = "Verify in Setup checks every game file.",
    },
    .{
        .cli = "; Ctrl+C stops it.",
        .window = ".",
    },
    // Before the shorter `ZZZPSTools run` rows below, which its own text also holds.
    .{
        .cli = "The combat logger is missing from the game folder. `ZZZPSTools run` {}.",
        .window = "The combat logger is missing from the game folder. Starting the servers {}.",
    },
    .{
        .cli = "`ZZZPSTools run` asks whether to keep it.",
        .window = "Starting the servers asks whether to keep it.",
    },
    .{
        .cli = "`ZZZPSTools run` puts the normal thaumiel.dll back.",
        .window = "Starting the servers puts the normal thaumiel.dll back.",
    },
    .{
        .cli = "`ZZZPSTools run` reinstalls it before starting.",
        .window = "Starting the servers reinstalls it first.",
    },
    .{
        .cli = "then run `ZZZPSTools verify` again.",
        .window = "then verify again.",
    },
    .{
        .cli = "From now on, start the game with `ZZZPSTools run` only; don't use the script's START, SETUP or RESTORE any more.",
        .window = "From now on, start the game from ZZZPSTools only; don't use the script's START, SETUP or RESTORE any more.",
    },
    .{
        .cli = "Only Kaysanrooms puts in the live game's voices; other servers use live audio (`ZZZPSTools live-audio`).",
        .window = "Only Kaysanrooms puts in the live game's voices; other servers use live audio, on Play.",
    },
    .{
        .cli = "`ZZZPSTools voices delete` removes them.",
        .window = "Delete them in Settings.",
    },
    .{
        .cli = "Run `ZZZPSTools voices` to give its folder.",
        .window = "Use Put in the live game's voices in Settings to give its folder.",
    },
    .{
        .cli = "Live audio stays off. Turn it on later with `ZZZPSTools live-audio on`.",
        .window = "Live audio stays off. Turn it on later on Play.",
    },
    .{
        .cli = "ZZZPSTools keeps its copy of the logger. After switching back to Battle-stats, `ZZZPSTools run --logger` turns it on.",
        .window = "ZZZPSTools keeps its copy of the logger. After switching back to Battle-stats, turn it on in Settings.",
    },
    .{
        .cli = "The combat logger works only with {}, and the installed server is {}, so `--logger` can't turn it on.",
        .window = "The combat logger works only with {}, and the installed server is {}, so it can't be turned on.",
    },
    .{
        .cli = "To use it, run `ZZZPSTools setup` and pick {}.",
        .window = "To use it, set up again and pick {}.",
    },
    .{
        .cli = "The combat logger is off. A logger made for {} turns it back on: drop it into the game folder, or use `ZZZPSTools setup`.",
        .window = "The combat logger is off. A logger made for {} turns it back on: pick it with Use a newer file in Settings.",
    },
    .{
        .cli = "The next `ZZZPSTools run` asks what to do.",
        .window = "Starting the servers next time asks what to do.",
    },
    .{
        .cli = "`ZZZPSTools run` is already active in another window.",
        .window = "ZZZPSTools is already running the servers from another window.",
    },
    .{
        .cli = "Do you have an update file from {} to {} (.ziff or hdiff package)?",
        .window = "Do you have a .ziff update file for {} to {}?",
    },
    .{
        .cli = "Do you have an update file from {} (.ziff or hdiff package)?",
        .window = "Do you have a .ziff update file from {}?",
    },
    .{
        .cli = "Update file (.ziff, .zip or .tar.zst)",
        .window = "Update file (.ziff)",
    },
    .{
        .cli = "Live (prod): emulates the current live version of ZZZ",
        .window = "Live (prod): emulates the currently available live version of ZZZ",
    },
    // A choice and the Server question; the same words inside a longer message stay.
    .{
        .cli = "Battle-stats (adds combat logs)",
        .window = "Battle-stats",
        .whole = true,
    },
    .{
        .cli = ", and run it again.",
        .window = ", then open it again.",
    },
    // rollback.zig: Go back's reasons (Part B).
    .{
        .cli = "There's no previous build to go back to. One is kept when `ZZZPSTools update` or `ZZZPSTools setup` installs another.",
        .window = "There's no previous build to go back to. One is kept when Update or Setup installs another.",
    },
    .{
        .cli = "To go back anyway, restore the game folder from a backup, then run `ZZZPSTools setup`.",
        .window = "To go back anyway, restore the game folder from a backup, then set up again.",
    },
    .{
        .cli = "The previous build in builds\\{} is incomplete, so ZZZPSTools can't go back to it. Run `ZZZPSTools setup` to install that version again.",
        .window = "The previous build in builds\\{} is incomplete, so ZZZPSTools can't go back to it. Setup can install that version again.",
    },
    // update.zig, status.zig and the rest of rollback.zig (Part B).
    .{
        .cli = "Run `ZZZPSTools setup` instead: it can update the game with an update file (.ziff or hdiff package), or install a version for this game.",
        .window = "Set up again instead: it can update the game with a .ziff update file, or install a version for this game.",
    },
    .{
        .cli = "Finish the update that was stopped first: run `ZZZPSTools update` without --commit.",
        .window = "Finish the update that was stopped first, with Finish it on the Update screen.",
    },
    // Before the shorter one it holds.
    .{
        .cli = "You picked this commit on purpose, so `ZZZPSTools update` offers to stay on it; the newest is one choice away.",
        .window = "You picked this commit on purpose: the Update screen still offers the newest, but doesn't remind you of it.",
    },
    .{
        .cli = "It's now marked as picked on purpose, so `ZZZPSTools update` offers to stay on it.",
        .window = "It's now marked as picked on purpose: the Update screen still offers the newest, but doesn't remind you of it.",
    },
    .{
        .cli = "To install it, run `ZZZPSTools setup` and pick a game folder with the {}.",
        .window = "To install it, set up again and pick a game folder with the {}.",
    },
    .{
        .cli = "Get {}, then run `ZZZPSTools update` again. To stay on {} for now, keep this build when update asks.",
        .window = "Get {}, then use Update again. Until then, {} stays as it is.",
    },
    .{
        .cli = "That commit needs {} ({}). Get {}, then run `ZZZPSTools update` again.",
        .window = "That commit needs {} ({}). Get {}, then use Update again.",
    },
    .{
        .cli = "If something's wrong with it, `ZZZPSTools rollback` switches back to the build before.",
        .window = "If something's wrong with it, Roll back on the Update screen switches back to the build before.",
    },
    .{
        .cli = "Update complete. Run `ZZZPSTools run`.",
        .window = "Update complete. Start the game from Play.",
    },
    .{
        .cli = "Run `ZZZPSTools rollback` again to switch to the other build.",
        .window = "Roll back again to switch to the other build.",
    },
    .{
        .cli = "`ZZZPSTools update` will offer to stay on this commit.",
        .window = "The Update screen won't remind you of newer commits while you stay on it.",
    },
    .{
        .cli = "`ZZZPSTools update` offers the newest when you want it.",
        .window = "The Update screen offers the newest when you want it.",
    },
    .{
        .cli = "; `ZZZPSTools update` names them.",
        .window = "; Update names them.",
    },
    .{
        .cli = "{} in the game folder is {}. Run `ZZZPSTools setup` again to reinstall the patch.",
        .window = "{} in the game folder is {}. Set up again to reinstall the patch.",
    },
    .{
        .cli = "Combat logger: off. `ZZZPSTools run --logger` turns it on.",
        .window = "Combat logger: off. Turn it on in Settings.",
    },
    .{
        .cli = "`ZZZPSTools run` asks whether to put it back.",
        .window = "Starting the servers asks whether to put it back.",
    },
    .{
        .cli = "ZZZPSTools isn't set up yet. Run `ZZZPSTools setup`.",
        .window = "ZZZPSTools isn't set up yet. Set it up first, in Setup.",
    },
    // The general ones, last.
    .{
        .cli = "(a .ziff file or an hdiff package)",
        .window = "(a .ziff file)",
    },
    .{
        .cli = "(.ziff files or hdiff packages)",
        .window = "(.ziff files)",
    },
    .{
        .cli = "then run setup again.",
        .window = "then set up again.",
    },
    .{
        .cli = "then run import-save again.",
        .window = "then try again.",
    },
    .{
        .cli = ", and ZZZPSTools import-save puts it back.",
        .window = ", and Import a save on the Saves screen puts it back.",
    },
    .{
        .cli = "run the same command again",
        .window = "try again",
    },
    .{
        .cli = "then run `ZZZPSTools run` again.",
        .window = "then use Start servers and game again.",
    },
    .{
        .cli = "Then run `ZZZPSTools run` again.",
        .window = "Then use Start servers and game again.",
    },
    .{
        .cli = "Run `ZZZPSTools run` again",
        .window = "Use Start servers and game again",
    },
    .{
        .cli = "Next time, stop them with q in this window: changes are saved first.",
        .window = "Next time, stop them with Stop servers on Play: changes are saved first.",
    },
    // run.endLive's wait for the game to close: Play's card has Leave it for next time for it.
    .{
        .cli = "Press q to leave that for the next ZZZPSTools command.",
        .window = "Use Leave it for next time on Play to leave that until the next start.",
    },
    .{
        .cli = "To see why, run `ZZZPSTools run --logs` and look at the end of its log in server-logs.",
        .window = "To see why, tick Save server logs, start the servers again and look at the end of its log in server-logs.",
    },
    .{
        .cli = "Run `ZZZPSTools setup` again: it can update the game with an update file (.ziff or hdiff package), or install a version for this game.",
        .window = "Use Setup again: it can update the game with a .ziff update file, or install a version for this game.",
    },
    // Play's Live audio only switches it on or off; Setup's live-audio question picks the folder and copies.
    .{
        .cli = "Run `ZZZPSTools live-audio` to pick it again.",
        .window = "Pick it again with Setup.",
    },
    .{
        .cli = "Run `ZZZPSTools live-audio on` to make one.",
        .window = "Use Setup again to make one.",
    },
    .{
        .cli = "To switch, run `ZZZPSTools setup`.",
        .window = "To switch, use Setup.",
    },
    .{
        .cli = "when a battle ends during `ZZZPSTools run`.",
        .window = "when a battle ends while the servers run.",
    },
    // The terminal's key list: the window has buttons, so these lines go to the log only.
    .{
        .cli = "While you play, press a key in this window:",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  b  Turn battle summaries on or off (they're {} now).",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  c  Change characters, W-Engines, discs, or Shiyu Defense / Deadly Assault.",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  k  Kick player. Changes are saved when a player is kicked, so this also works as a save.",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  l  Open the battle-logs folder.",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  a  Turn live audio off or on (it's {} now).",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  v  Put the live audio in now.",
        .window = "",
        .whole = true,
    },
    .{
        .cli = "  q  Stop the servers. Changes are saved first.",
        .window = "",
        .whole = true,
    },
    // A voice language added in the game: Play's Kick is for the key.
    .{
        .cli = "kick yourself (k), let the game",
        .window = "kick yourself, let the game",
    },
    // Voices switched in the game: the same.
    .{
        .cli = "kick yourself (k), and log in",
        .window = "kick yourself, and log in",
    },
    // ctl.zig's no_server, and menus.zig's check before the ctl menus (the setup line there is the
    // existing "isn't set up yet" row's).
    .{
        .cli = "The game server isn't answering, so nothing was changed. Is `ZZZPSTools run` still running?",
        .window = "The game server isn't answering, so nothing was changed. Are the servers still running?",
    },
    .{
        .cli = "The servers aren't running. Start them with `ZZZPSTools run`, then use ctl from here or press c in that window.",
        .window = "The servers aren't running. Start them on Play first.",
    },
    .{
        .cli = "Stopped by Ctrl+C",
        .window = "Stopped",
    },
};

/// `hidden`: the row's window words are empty, so the line goes to the log only.
pub const Found = struct { text: []const u8, default: Default, hidden: bool = false };

/// The window's words for `text` (a message or a question's label), or null to show it as it is.
/// The result's text is owned by `allocator`.
/// Every row is tried once, in table order, on the text as earlier rows left it; a row matches
/// inside the text and only the part it matched is replaced.
pub fn forWindow(allocator: std.mem.Allocator, table: []const Row, text: []const u8) !?Found {
    var current = text;
    var changed = false;
    var default: Default = .keep;
    for (table) |row| {
        const matched = match(row.cli, current) orelse continue;
        if (row.whole and (matched.start != 0 or matched.end != current.len)) continue;
        const middle = try fill(allocator, row.window, matched.values[0..matched.count]);
        current = try std.mem.concat(allocator, u8, &.{ current[0..matched.start], middle, current[matched.end..] });
        changed = true;
        if (row.default == .empty) default = .empty;
    }
    return if (changed) .{ .text = current, .default = default, .hidden = current.len == 0 } else null;
}

const max_values = 8;

/// Where a pattern's literal pieces (between its `{}`s) stand in a text, and the text standing at
/// each `{}`.
const Matched = struct { start: usize, end: usize, values: [max_values][]const u8, count: usize };

/// The first piece is found at its first place (a leading `{}` takes the text from its start);
/// each next piece is found after the one before; a trailing `{}` takes the text to its end.
fn match(pattern: []const u8, text: []const u8) ?Matched {
    var found: Matched = .{ .start = 0, .end = 0, .values = undefined, .count = 0 };
    var pieces = std.mem.splitSequence(u8, pattern, "{}");
    const first = pieces.next().?;
    var cursor: usize = 0;
    if (first.len > 0) {
        const at = std.mem.indexOf(u8, text, first) orelse return null;
        found.start = at;
        cursor = at + first.len;
    }
    while (pieces.next()) |piece| {
        if (found.count == max_values) return null;
        const last = pieces.peek() == null;
        var value_end = text.len;
        var piece_end = text.len;
        if (piece.len > 0) {
            value_end = std.mem.indexOfPos(u8, text, cursor, piece) orelse return null;
            piece_end = value_end + piece.len;
        } else if (!last) return null;
        found.values[found.count] = text[cursor..value_end];
        found.count += 1;
        cursor = piece_end;
    }
    found.end = cursor;
    return found;
}

/// `window` with its `{}`s taking `values` in order (a `{}` past the last value takes nothing).
fn fill(allocator: std.mem.Allocator, window: []const u8, values: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var pieces = std.mem.splitSequence(u8, window, "{}");
    var index: usize = 0;
    while (pieces.next()) |piece| : (index += 1) {
        if (index > 0 and index - 1 < values.len) try out.appendSlice(allocator, values[index - 1]);
        try out.appendSlice(allocator, piece);
    }
    return out.toOwnedSlice(allocator);
}

/// `window` with every `{}` taking `value` (tests use it).
fn fillAll(allocator: std.mem.Allocator, window: []const u8, value: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, allocator, window, "{}", value);
}

/// Whether text tells the player to type a command or press a key (tests use it). "Press " is
/// there too, so a key named at the start of a sentence counts.
pub fn namesCommand(text: []const u8) bool {
    const needles = [_][]const u8{
        "`ZZZPSTools",           "Ctrl+C",          "press ",         "Press ",            "Enter to skip",          "run the same command",
        "run the command again", "run setup again", "then run setup", "import-save again", "ZZZPSTools import-save", "this window",
        " --",                   "(k)",
    };
    for (needles) |needle| {
        if (std.mem.indexOf(u8, text, needle) != null) return true;
    }
    return false;
}

/// A source text that names a command or key and that the window can't reach yet, with the piece
/// (or part) that will word it.
pub const Later = struct { text: []const u8, piece: []const u8 };

pub const later: []const Later = &.{
    .{ .text = "To stay on {s} instead, run `ZZZPSTools update` without files and pick that.", .piece = "never shown: only with update files typed after update" },
    .{ .text = "Run `ZZZPSTools update --commit {s}` without the update file to see the choices.", .piece = "never shown: only with update files typed after update" },
    .{ .text = "Get {s}, then run `ZZZPSTools update --commit {s}` again with {s}.", .piece = "never shown: only with update files typed after update" },
    // run.toggleSummaries says it after `b`, which the window never sends (play.key takes a, v and q).
    .{ .text = "Battle summaries are off. Press b to turn them back on.", .piece = "never shown: the window never sends b" },
    // A test folder name in run.zig's test scaffolding (outside any `test` block), not a message.
    .{ .text = "B01 ----", .piece = "never shown: a test folder name" },
    // Folder names in logger.zig's test scaffolding (outside any `test` block), not messages.
    .{ .text = "logs/S/B01 ----", .piece = "never shown: a test folder name" },
    .{ .text = "logs/S/B01 ----/endbattle_1.pb", .piece = "never shown: a test file name" },
};

/// The window's own texts (not the terminal's): "this window" there is ZZZPSTools' window, so
/// they need no row.
const window_only = [_][]const u8{
    "The servers aren't running from this window.", // gui/commands.zig: Play's keys without a run task
    "This is for everyone on the server. It isn't in the game until you log out and in again, and Kick does the logging out. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.", // gui/rotationsscreen.zig: under Use
    "This is for everyone on the server. It shows in the game straight away. The server keeps it when it stops cleanly: with Stop servers, or when you close the game or this window. It's lost if the servers crash.", // gui/rotationsscreen.zig: under Use, on Kaysanrooms
};

const Source = struct { name: []const u8, text: []const u8 };

/// Engine files whose texts the window can show; every command-naming text in them has words.
const covered = [_]Source{
    .{ .name = "events.zig", .text = @embedFile("../events.zig") },
    .{ .name = "git.zig", .text = @embedFile("../git.zig") },
    .{ .name = "logger.zig", .text = @embedFile("../logger.zig") },
    .{ .name = "loggersetup.zig", .text = @embedFile("../loggersetup.zig") },
    .{ .name = "steps.zig", .text = @embedFile("../steps.zig") },
    .{ .name = "zon.zig", .text = @embedFile("../zon.zig") },
    .{ .name = "catalog.zig", .text = @embedFile("../catalog.zig") },
    .{ .name = "state.zig", .text = @embedFile("../state.zig") },
    .{ .name = "swap.zig", .text = @embedFile("../swap.zig") },
    .{ .name = "layout.zig", .text = @embedFile("../layout.zig") },
    .{ .name = "net.zig", .text = @embedFile("../net.zig") },
    .{ .name = "mirror.zig", .text = @embedFile("../mirror.zig") },
    .{ .name = "log.zig", .text = @embedFile("../log.zig") },
    .{ .name = "hosts.zig", .text = @embedFile("../hosts.zig") },
    .{ .name = "sourcetable.zig", .text = @embedFile("../sourcetable.zig") },
    .{ .name = "prebuilt.zig", .text = @embedFile("../prebuilt.zig") },
    .{ .name = "clientpin.zig", .text = @embedFile("../clientpin.zig") },
    .{ .name = "python.zig", .text = @embedFile("../python.zig") },
    .{ .name = "prestart.zig", .text = @embedFile("../prestart.zig") },
    .{ .name = "toolchain.zig", .text = @embedFile("../toolchain.zig") },
    .{ .name = "node.zig", .text = @embedFile("../node.zig") },
    .{ .name = "builder.zig", .text = @embedFile("../builder.zig") },
    .{ .name = "game.zig", .text = @embedFile("../game.zig") },
    .{ .name = "players.zig", .text = @embedFile("../players.zig") },
    .{ .name = "words.zig", .text = @embedFile("../words.zig") },
    .{ .name = "setup.zig", .text = @embedFile("../setup.zig") },
    .{ .name = "win.zig", .text = @embedFile("../win.zig") },
    .{ .name = "lock.zig", .text = @embedFile("../lock.zig") },
    .{ .name = "system.zig", .text = @embedFile("../system.zig") },
    .{ .name = "servers.zig", .text = @embedFile("../servers.zig") },
    .{ .name = "battlelogs.zig", .text = @embedFile("../battlelogs.zig") },
    .{ .name = "names.zig", .text = @embedFile("../names.zig") },
    .{ .name = "items.zig", .text = @embedFile("../items.zig") },
    .{ .name = "marks.zig", .text = @embedFile("../marks.zig") },
    .{ .name = "gameinfo.zig", .text = @embedFile("../gameinfo.zig") },
    .{ .name = "loadout.zig", .text = @embedFile("../loadout.zig") },
    .{ .name = "combatlog.zig", .text = @embedFile("../combatlog.zig") },
    .{ .name = "battles.zig", .text = @embedFile("../battles.zig") },
    .{ .name = "battlelist.zig", .text = @embedFile("../battlelist.zig") },
    .{ .name = "nanoka.zig", .text = @embedFile("../nanoka.zig") },
    .{ .name = "gamecheck.zig", .text = @embedFile("../gamecheck.zig") },
    .{ .name = "gachabase.zig", .text = @embedFile("../gachabase.zig") },
    .{ .name = "endgame.zig", .text = @embedFile("../endgame.zig") },
    .{ .name = "rotations.zig", .text = @embedFile("../rotations.zig") },
    .{ .name = "picture.zig", .text = @embedFile("../picture.zig") },
    .{ .name = "protobuf.zig", .text = @embedFile("../protobuf.zig") },
    .{ .name = "savefile.zig", .text = @embedFile("../savefile.zig") },
    .{ .name = "battlereport.zig", .text = @embedFile("../battlereport.zig") },
    .{ .name = "gamefiles.zig", .text = @embedFile("../gamefiles.zig") },
    .{ .name = "commits.zig", .text = @embedFile("../commits.zig") },
    .{ .name = "older.zig", .text = @embedFile("../older.zig") },
    .{ .name = "liveaudio.zig", .text = @embedFile("../liveaudio.zig") },
    .{ .name = "livecopy.zig", .text = @embedFile("../livecopy.zig") },
    .{ .name = "livesetup.zig", .text = @embedFile("../livesetup.zig") },
    .{ .name = "livewatch.zig", .text = @embedFile("../livewatch.zig") },
    .{ .name = "voiceimport.zig", .text = @embedFile("../voiceimport.zig") },
    .{ .name = "heldvoices.zig", .text = @embedFile("../heldvoices.zig") },
    .{ .name = "unlock.zig", .text = @embedFile("../unlock.zig") },
    .{ .name = "importsave.zig", .text = @embedFile("../importsave.zig") },
    .{ .name = "gui/updatescreen.zig", .text = @embedFile("updatescreen.zig") },
    .{ .name = "gui/checks.zig", .text = @embedFile("checks.zig") },
    .{ .name = "gui/startcheck.zig", .text = @embedFile("startcheck.zig") },
    .{ .name = "gui/app.zig", .text = @embedFile("app.zig") },
    .{ .name = "gui/commands.zig", .text = @embedFile("commands.zig") },
    .{ .name = "gui/welcome.zig", .text = @embedFile("welcome.zig") },
    .{ .name = "gui/setupscreen.zig", .text = @embedFile("setupscreen.zig") },
    .{ .name = "gui/savesscreen.zig", .text = @embedFile("savesscreen.zig") },
    .{ .name = "gui/battlecard.zig", .text = @embedFile("battlecard.zig") },
    .{ .name = "gui/battlesscreen.zig", .text = @embedFile("battlesscreen.zig") },
    .{ .name = "gui/playscreen.zig", .text = @embedFile("playscreen.zig") },
    .{ .name = "gui/settingsscreen.zig", .text = @embedFile("settingsscreen.zig") },
    .{ .name = "gui/menu.zig", .text = @embedFile("menu.zig") },
    .{ .name = "gui/worker.zig", .text = @embedFile("worker.zig") },
    .{ .name = "status.zig", .text = @embedFile("../status.zig") },
    .{ .name = "selfupdate.zig", .text = @embedFile("../selfupdate.zig") },
    .{ .name = "rollback.zig", .text = @embedFile("../rollback.zig") },
    .{ .name = "update.zig", .text = @embedFile("../update.zig") },
    .{ .name = "run.zig", .text = @embedFile("../run.zig") },
    .{ .name = "logs.zig", .text = @embedFile("../logs.zig") },
    .{ .name = "launch.zig", .text = @embedFile("../launch.zig") },
    .{ .name = "ctl.zig", .text = @embedFile("../ctl.zig") },
    .{ .name = "session.zig", .text = @embedFile("../session.zig") },
    .{ .name = "menus.zig", .text = @embedFile("../menus.zig") },
    .{ .name = "potential.zig", .text = @embedFile("../potential.zig") },
    .{ .name = "gui/changes.zig", .text = @embedFile("changes.zig") },
    .{ .name = "gui/changeparts.zig", .text = @embedFile("changeparts.zig") },
    .{ .name = "gui/characterscreen.zig", .text = @embedFile("characterscreen.zig") },
    .{ .name = "gui/characteractions.zig", .text = @embedFile("characteractions.zig") },
    .{ .name = "gui/wenginescreen.zig", .text = @embedFile("wenginescreen.zig") },
    .{ .name = "gui/discscreen.zig", .text = @embedFile("discscreen.zig") },
    .{ .name = "discstats.zig", .text = @embedFile("../discstats.zig") },
    .{ .name = "sheet.zig", .text = @embedFile("../sheet.zig") },
    .{ .name = "puton.zig", .text = @embedFile("../puton.zig") },
    .{ .name = "gui/discform.zig", .text = @embedFile("discform.zig") },
    .{ .name = "gui/rollrules.zig", .text = @embedFile("rollrules.zig") },
    .{ .name = "gui/loadoutform.zig", .text = @embedFile("loadoutform.zig") },
    .{ .name = "gui/loadoutscreen.zig", .text = @embedFile("loadoutscreen.zig") },
    .{ .name = "gui/loadoutactions.zig", .text = @embedFile("loadoutactions.zig") },
    .{ .name = "gui/rotationcard.zig", .text = @embedFile("rotationcard.zig") },
    .{ .name = "gui/rotationsscreen.zig", .text = @embedFile("rotationsscreen.zig") },
};

const NotYet = struct { name: []const u8, why: []const u8 };

/// Engine files the window doesn't reach yet, or never shows.
const not_yet = [_]NotYet{
    .{ .name = "discs.zig", .why = "never shown in the window" },
    .{ .name = "pick.zig", .why = "never shown in the window" },
    .{ .name = "main.zig", .why = "never shown in the window" },
    .{ .name = "console.zig", .why = "never shown in the window" },
    .{ .name = "serve.zig", .why = "never shown in the window" },
    .{ .name = "testing.zig", .why = "never shown in the window" },
    .{ .name = "zig_git.zig", .why = "never shown in the window" },
    .{ .name = "exedetails.zig", .why = "never shown in the window" },
    .{ .name = "webview.zig", .why = "never shown in the window" },
    .{ .name = "window.zig", .why = "never shown in the window" },
    .{ .name = "gui.zig", .why = "never shown in the window" },
    .{ .name = "gui/settingsfile.zig", .why = "never shown in the window" },
    .{ .name = "gui/activity.zig", .why = "never shown in the window" },
    .{ .name = "gui/wording.zig", .why = "never shown in the window" },
    .{ .name = "gui/taskstate.zig", .why = "never shown in the window" },
    .{ .name = "gui/files.zig", .why = "never shown in the window" },
    .{ .name = "gui/crash.zig", .why = "never shown in the window" },
};

/// Every string literal of `source`, unescaped, outside test blocks and comments.
fn literalsOf(allocator: std.mem.Allocator, source: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, source, '\n');
    var in_test = false;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (in_test) {
            if (std.mem.eql(u8, line, "}")) in_test = false;
            continue;
        }
        if (std.mem.startsWith(u8, line, "test \"")) {
            in_test = true;
            continue;
        }
        const trimmed = std.mem.trimStart(u8, line, " ");
        if (std.mem.startsWith(u8, trimmed, "//")) continue;
        if (std.mem.startsWith(u8, trimmed, "\\\\")) {
            try out.append(allocator, trimmed[2..]);
            continue;
        }
        var i: usize = 0;
        while (i < line.len) {
            const c = line[i];
            if (c == '/' and i + 1 < line.len and line[i + 1] == '/') break;
            if (c == '\'') {
                // A character literal such as '"' or '\\'.
                i += if (i + 1 < line.len and line[i + 1] == '\\') 4 else 3;
                continue;
            }
            if (c != '"') {
                i += 1;
                continue;
            }
            var text: std.ArrayList(u8) = .empty;
            i += 1;
            while (i < line.len and line[i] != '"') : (i += 1) {
                if (line[i] != '\\' or i + 1 >= line.len) {
                    try text.append(allocator, line[i]);
                    continue;
                }
                i += 1;
                try text.append(allocator, switch (line[i]) {
                    'n' => '\n',
                    't' => '\t',
                    'r' => '\r',
                    else => line[i],
                });
            }
            i += 1;
            try out.append(allocator, try text.toOwnedSlice(allocator));
        }
    }
    return out.toOwnedSlice(allocator);
}

/// `text` with every `{...}` replaced by `with`.
fn replaceBraces(allocator: std.mem.Allocator, text: []const u8, with: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '{') {
            if (std.mem.indexOfScalarPos(u8, text, i, '}')) |close| {
                try out.appendSlice(allocator, with);
                i = close;
                continue;
            }
        }
        try out.append(allocator, text[i]);
    }
    return out.toOwnedSlice(allocator);
}

/// `text` with every `{...}` written as `{}`.
fn braces(allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
    return replaceBraces(allocator, text, "{}");
}

fn isLater(text: []const u8) bool {
    for (window_only) |own| {
        if (std.mem.eql(u8, own, text)) return true;
    }
    for (later) |l| {
        if (std.mem.eql(u8, l.text, text)) return true;
    }
    return false;
}

test "a row matches inside a longer message and keeps the rest" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = (try forWindow(arena.allocator(), rows, "Fix them first, then run the same command again: it carries on where it stopped.")).?;
    try std.testing.expectEqualStrings("Fix them first, then try again: it carries on where it stopped.", found.text);
}

test "a whole row leaves the same words inside a longer message; a leading or trailing value runs to the text's edge" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("Battle-stats", (try forWindow(a, rows, "Battle-stats (adds combat logs)")).?.text);
    try std.testing.expect((try forWindow(a, rows, "Only Battle-stats (adds combat logs) here")) == null);
    const edges = [_]Row{.{ .cli = "{}-b-{}", .window = "[{}|{}]" }};
    try std.testing.expectEqualStrings("[a|c d]", (try forWindow(a, &edges, "a-b-c d")).?.text);
    try std.testing.expect((try forWindow(a, &edges, "a-c")) == null);
}

test "a row can carry several values over" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = (try forWindow(arena.allocator(), rows, "Do you have an update file from A to B (.ziff or hdiff package)?")).?;
    try std.testing.expectEqualStrings("Do you have a .ziff update file for A to B?", found.text);
}

test "every message that names a command or key has the window's words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var bad: usize = 0;
    for (covered) |file| {
        for (try literalsOf(a, file.text)) |literal| {
            if (!namesCommand(literal) or isLater(literal)) continue;
            const filled = try replaceBraces(a, literal, "X");
            const found = (try forWindow(a, rows, filled)) orelse {
                std.debug.print("no words in {s}: {s}\n", .{ file.name, literal });
                bad += 1;
                continue;
            };
            if (namesCommand(found.text)) {
                std.debug.print("still names a command, {s}: {s}\n", .{ file.name, found.text });
                bad += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 0), bad);
}

test "every engine file is covered, or named as not reached by the window yet" {
    const main_source = @embedFile("../main.zig");
    const start = std.mem.lastIndexOf(u8, main_source, "\ntest {") orelse return error.NoTestBlock;
    var lines = std.mem.splitScalar(u8, main_source[start + 1 ..], '\n');
    _ = lines.next();
    var missing: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \r");
        if (std.mem.eql(u8, line, "}")) break;
        const open = std.mem.indexOf(u8, line, "@import(\"") orelse continue;
        const name = line[open + 9 ..][0 .. std.mem.indexOf(u8, line[open + 9 ..], "\"") orelse continue];
        var known = false;
        for (covered) |file| known = known or std.mem.eql(u8, file.name, name);
        for (not_yet) |file| known = known or std.mem.eql(u8, file.name, name);
        if (!known) {
            std.debug.print("not covered, nor named as not reached yet: {s}\n", .{name});
            missing += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 0), missing);
}

test "the window has its own words for messages that name a command" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const off = (try forWindow(a, rows, "The combat logger is off. `ZZZPSTools run --logger` turns it back on.")).?;
    try std.testing.expectEqualStrings("The combat logger is off. Turn it on again here in Settings.", off.text);
    try std.testing.expectEqual(Default.keep, off.default);
    const busy = (try forWindow(a, rows, "`ZZZPSTools update` is running in another window. Wait for it to finish, then try again.")).?;
    try std.testing.expectEqualStrings("ZZZPSTools is busy with update in another window. Wait for it to finish, then try again.", busy.text);
    const path = (try forWindow(a, rows, "D:\\x.dll can't be opened. Check the path and try again, or press Enter to skip.")).?;
    try std.testing.expectEqualStrings("D:\\x.dll can't be opened. Check the path and try again.", path.text);
    try std.testing.expect((try forWindow(a, rows, "Setup is running in another window. Wait for it to finish, then try again.")) == null);
    // A damaged state.zon, which a Settings task can reach, names no command in the window.
    const damaged = (try forWindow(a, rows, words_mod.text(error.StateDamaged).?)) orelse return error.NoWindowWords;
    try std.testing.expectEqualStrings("ZZZPSTools' settings file, state.zon, is damaged. Rename it, then set up again.", damaged.text);
    // A combat logger without Node.js: the window has no command to type or window to open.
    const needs_node = (try forWindow(a, rows, "The combat logger needs Node.js to make its files, and it isn't on this PC. `ZZZPSTools setup` can download it, or get it from https://nodejs.org (the LTS version). If you've just installed it, open a new window first.")).?;
    try std.testing.expectEqualStrings("The combat logger needs Node.js to make its files, and it isn't on this PC. Setup can download it, or get it from https://nodejs.org (the LTS version). If you've just installed it, close ZZZPSTools and open it again first.", needs_node.text);
    // Import a save's own lines name no command in the window.
    const once = (try forWindow(a, rows, "Log in once with the account you want it for, close the game, then run import-save again.")).?;
    try std.testing.expectEqualStrings("Log in once with the account you want it for, close the game, then try again.", once.text);
    const first = (try forWindow(a, rows, "Log in once with it, close the game, then run import-save again. Otherwise its first login would overwrite the imported save.")).?;
    try std.testing.expectEqualStrings("Log in once with it, close the game, then try again. Otherwise its first login would overwrite the imported save.", first.text);
    const readback = (try forWindow(a, rows, "UID 10001's save didn't read back as written. The save before this is in backups\\x, and ZZZPSTools import-save puts it back.")).?;
    try std.testing.expectEqualStrings("UID 10001's save didn't read back as written. The save before this is in backups\\x, and Import a save on the Saves screen puts it back.", readback.text);
    // run's wait for the game to close names Play's button, not q.
    const wait = (try forWindow(a, rows, "Waiting for the game to close, to put the beta's audio back. Press q to leave that for the next ZZZPSTools command.")).?;
    try std.testing.expectEqualStrings("Waiting for the game to close, to put the beta's audio back. Use Leave it for next time on Play to leave that until the next start.", wait.text);
    // Live audio's folder and copy are Setup's, not Play's.
    const gone = (try forWindow(a, rows, "Run `ZZZPSTools live-audio` to pick it again.")).?;
    try std.testing.expectEqualStrings("Pick it again with Setup.", gone.text);
    const none = (try forWindow(a, rows, "Run `ZZZPSTools live-audio on` to make one.")).?;
    try std.testing.expectEqualStrings("Use Setup again to make one.", none.text);
    // The prefix and suffix may not overlap.
    const overlap = [_]Row{.{ .cli = "ab{}ba", .window = "<{}>" }};
    try std.testing.expect((try forWindow(a, &overlap, "aba")) == null);
    try std.testing.expectEqualStrings("<>", (try forWindow(a, &overlap, "abba")).?.text);
}

test "the line about an added voice language names no key in the window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = (try forWindow(arena.allocator(), rows, "You added English voices. They're silent until the game has the rest of them: kick yourself (k), let the game download the rest on the title screen (once, 1 to 2 GB), and log in when live audio is back in.")) orelse return error.NoWindowWords;
    try std.testing.expectEqualStrings("You added English voices. They're silent until the game has the rest of them: kick yourself, let the game download the rest on the title screen (once, 1 to 2 GB), and log in when live audio is back in.", found.text);
}

test "the line about voices switched in the game names no key in the window" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = (try forWindow(arena.allocator(), rows, "The game put its own Japanese voices over live audio's, because the voice language was switched in the game, so they're silent until a kick: kick yourself (k), and log in when live audio is back in. Switching on the title screen needs no kick.")) orelse return error.NoWindowWords;
    try std.testing.expectEqualStrings("The game put its own Japanese voices over live audio's, because the voice language was switched in the game, so they're silent until a kick: kick yourself, and log in when live audio is back in. Switching on the title screen needs no kick.", found.text);
}

test "ctl's no-server line has window words" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = (try forWindow(arena.allocator(), rows, "The game server isn't answering, so nothing was changed. Is `ZZZPSTools run` still running?")) orelse return error.NoWindowWords;
    try std.testing.expectEqualStrings("The game server isn't answering, so nothing was changed. Are the servers still running?", found.text);
}

test "a question's label gets the window's words, and its default can go" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = (try forWindow(arena.allocator(), rows, "Combat logger file (its thaumiel.dll), or Enter to skip")).?;
    try std.testing.expectEqualStrings("The combat logger file (its thaumiel.dll)", found.text);
    try std.testing.expectEqual(Default.empty, found.default);
    const live = (try forWindow(arena.allocator(), rows, "Live game folder (the one with ZenlessZoneZero.exe), or Enter to skip")) orelse return error.NoWindowWords;
    try std.testing.expectEqualStrings("Live game folder (the one with ZenlessZoneZero.exe)", live.text);
    try std.testing.expectEqual(Default.empty, live.default);
}

test "no wording claims saves work with both versions" {
    // Never tested (release spec 6.6): neither the command line nor the window says it.
    for (rows) |row| {
        try std.testing.expect(std.mem.indexOf(u8, row.cli, "aves work") == null);
        try std.testing.expect(std.mem.indexOf(u8, row.window, "aves work") == null);
    }
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const lines = [_][]const u8{
        "To go back anyway, restore the game folder from a backup, then run `ZZZPSTools setup`.",
        "Run `ZZZPSTools rollback` again to switch to the other build.",
    };
    for (lines) |line| _ = (try forWindow(a, rows, line)) orelse return error.NoWindowWords;
}

test "no window wording names a command or a key" {
    for (rows) |row| try std.testing.expect(!namesCommand(row.window));
}

test "the put-back failure has window words for one file and for several" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one = (try forWindow(a, rows, "The beta's own audio couldn't be put back (1 file). Close the game (and check antivirus software isn't holding the file), then run the command again.")).?;
    try std.testing.expectEqualStrings("The beta's own audio couldn't be put back (1 file). Close the game (and check antivirus software isn't holding the file), then try again.", one.text);
    const many = (try forWindow(a, rows, "The beta's own audio couldn't be put back (2 files). Close the game (and check antivirus software isn't holding the files), then run the command again.")).?;
    try std.testing.expectEqualStrings("The beta's own audio couldn't be put back (2 files). Close the game (and check antivirus software isn't holding the files), then try again.", many.text);
}

test "every wording row matches its own command-line text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const value = "D:\\Games\\logger.dll";
    for (rows) |row| {
        const sample = try fillAll(a, row.cli, value);
        const found = (try forWindow(a, rows, sample)) orelse return error.RowNeverMatches;
        const want = try fillAll(a, row.window, value);
        try std.testing.expectEqualStrings(want, found.text);
        try std.testing.expectEqual(row.default, found.default);
    }
}

test "Continue? has Yes in the window only in the rows that apply update files" {
    try std.testing.expect(yesInWindow("Continue?", "update"));
    try std.testing.expect(yesInWindow("Continue?", "setup"));
    try std.testing.expect(yesInWindow("Continue?", "setup.first"));
    try std.testing.expect(!yesInWindow("Continue?", "clean"));
    try std.testing.expect(!yesInWindow("Continue without them? They stay as they are.", "update"));
}

test "every wording row is a message the engine really says" {
    const sources = [_][]const u8{
        @embedFile("../catalog.zig"),
        @embedFile("../game.zig"),
        @embedFile("../gamefiles.zig"),
        @embedFile("../ctl.zig"),
        @embedFile("../importsave.zig"),
        @embedFile("../launch.zig"),
        @embedFile("../livesetup.zig"),
        @embedFile("../loggersetup.zig"),
        @embedFile("../logs.zig"),
        @embedFile("../menus.zig"),
        @embedFile("../rollback.zig"),
        @embedFile("../run.zig"),
        @embedFile("../servers.zig"),
        @embedFile("../setup.zig"),
        @embedFile("../status.zig"),
        @embedFile("../steps.zig"),
        @embedFile("../unlock.zig"),
        @embedFile("../voiceimport.zig"),
        @embedFile("../heldvoices.zig"),
        @embedFile("../update.zig"),
        @embedFile("../words.zig"),
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The source's literals, each {s}, {d} or {t} written as {}.
    var literals: std.ArrayList([]const u8) = .empty;
    for (sources) |source| {
        for (try literalsOf(a, source)) |literal| try literals.append(a, try braces(a, literal));
    }
    for (rows) |row| {
        var found = false;
        for (literals.items) |literal| {
            if (std.mem.indexOf(u8, literal, row.cli) != null) found = true;
        }
        if (!found) std.debug.print("not in the engine's source: {s}\n", .{row.cli});
        try std.testing.expect(found);
    }
}
