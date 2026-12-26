//! The one table between the page and the engine (gui-design spec 3.4): every command the page
//! can call, by name, and what it does. A command is answered at once on the window's thread
//! (`now`), reads facts on a short thread of its own (`look`), or runs on the worker, one at a
//! time (`task`). Adding a command is a function, a row and a test.

const std = @import("std");
const catalog = @import("../catalog.zig");
const log_mod = @import("../log.zig");
const logs = @import("../logs.zig");
const older = @import("../older.zig");
const setup = @import("../setup.zig");
const status = @import("../status.zig");
const app_mod = @import("app.zig");
const files = @import("files.zig");
const menu = @import("menu.zig");
const playscreen = @import("playscreen.zig");
const settingsfile = @import("settingsfile.zig");
const savesscreen = @import("savesscreen.zig");
const settingsscreen = @import("settingsscreen.zig");
const setupscreen = @import("setupscreen.zig");
const taskstate = @import("taskstate.zig");
const updatescreen = @import("updatescreen.zig");
const welcome = @import("welcome.zig");
const worker = @import("worker.zig");
const battlesscreen = @import("battlesscreen.zig");
const characterscreen = @import("characterscreen.zig");
const characteractions = @import("characteractions.zig");
const wenginescreen = @import("wenginescreen.zig");
const discscreen = @import("discscreen.zig");
const loadoutactions = @import("loadoutactions.zig");
const loadoutscreen = @import("loadoutscreen.zig");
const rotationsscreen = @import("rotationsscreen.zig");
const App = app_mod.App;

pub const Does = union(enum) {
    now: *const fn (app: *App, scratch: std.mem.Allocator, args: std.json.Value) anyerror![]const u8,
    look: *const fn (look: worker.Look, args: std.json.Value) anyerror![]const u8,
    task: worker.Task,
};

pub const Command = struct { name: []const u8, does: Does };

pub const table = [_]Command{
    .{ .name = "hello", .does = .{ .now = &hello } },
    .{ .name = "facts", .does = .{ .now = &facts } },
    .{ .name = "settings", .does = .{ .look = &settingsscreen.facts } },
    .{ .name = "settings.set", .does = .{ .now = &settingsSet } },
    .{ .name = "activity", .does = .{ .now = &activity } },
    .{ .name = "activity.copy", .does = .{ .now = &activityCopy } },
    .{ .name = "log.open", .does = .{ .now = &logOpen } },
    .{ .name = "licence.open", .does = .{ .now = &licenceOpen } },
    .{ .name = "answer", .does = .{ .now = &answer } },
    .{ .name = "browse", .does = .{ .now = &browse } },
    .{ .name = "drop", .does = .{ .now = &drop } },
    .{ .name = "task.stop", .does = .{ .now = &taskStop } },
    .{ .name = "task.again", .does = .{ .now = &taskAgain } },
    .{ .name = "task.copy", .does = .{ .now = &taskCopy } },
    .{ .name = "task.file", .does = .{ .now = &taskFile } },
    .{ .name = "close.confirm", .does = .{ .now = &closeConfirm } },
    .{ .name = "close.cancel", .does = .{ .now = &closeCancel } },
    settingsTask("logger.on", settingsscreen.logger_on_title, &settingsscreen.loggerOn),
    settingsTask("logger.off", settingsscreen.logger_off_title, &settingsscreen.loggerOff),
    settingsTask("logger.file", settingsscreen.logger_file_title, &settingsscreen.loggerFile),
    settingsTask("liveaudio.delete", settingsscreen.delete_live_copy_title, &settingsscreen.deleteLiveCopy),
    settingsTask("voices.import", settingsscreen.voices_import_title, &settingsscreen.voicesImport),
    settingsTask("voices.delete", settingsscreen.voices_delete_title, &settingsscreen.voicesDelete),
    .{ .name = "setup.facts", .does = .{ .look = &setupscreen.facts } },
    .{ .name = "setup", .does = .{ .task = .{ .name = "setup", .label = "Setup", .title = setupscreen.setup_title, .screen = "setup", .run = &setupscreen.setupTask, .ends = setup_ends } } },
    .{ .name = "verify", .does = .{ .task = .{ .name = "verify", .label = "Verify", .title = setupscreen.verify_title, .screen = "setup", .run = &setupscreen.verifyTask, .ends = verify_ends } } },
    .{ .name = "clean", .does = .{ .task = .{ .name = "clean", .label = "Clean", .title = setupscreen.clean_title, .screen = "setup", .run = &setupscreen.cleanTask, .ends = clean_ends } } },
    .{ .name = "welcome", .does = .{ .look = &welcome.facts } },
    .{ .name = "welcome.done", .does = .{ .now = &welcomeDone } },
    .{ .name = "folder.open", .does = .{ .now = &folderOpen } },
    .{ .name = "setup.first", .does = .{ .task = .{ .name = "setup.first", .label = "Setup", .title = welcome.first_title, .screen = "welcome", .run = &setupscreen.setupTask, .ends = first_ends } } },
    .{ .name = "update.facts", .does = .{ .now = &updateFacts } },
    .{ .name = "update.check", .does = .{ .now = &updateCheck } },
    .{ .name = "update.commits", .does = .{ .look = &updatescreen.commitsLook } },
    .{ .name = "update.typed", .does = .{ .now = &updateTyped } },
    .{ .name = "update", .does = .{ .task = .{ .name = "update", .label = "Update", .title = updatescreen.update_title, .screen = "update", .run = &updatescreen.updateTask, .ends = update_ends } } },
    .{ .name = "rollback", .does = .{ .task = .{ .name = "rollback", .label = "Roll back", .title = updatescreen.rollback_title, .screen = "update", .run = &updatescreen.rollbackTask, .ends = rollback_ends } } },
    .{ .name = "update.tool", .does = .{ .task = .{ .name = "update.tool", .label = updatescreen.tool_button, .title = "Updating ZZZPSTools", .screen = "update", .run = &updatescreen.toolTask, .ends = tool_ends } } },
    .{ .name = "saves.facts", .does = .{ .look = &savesscreen.facts } },
    .{ .name = "import-save", .does = .{ .task = .{ .name = "import-save", .label = "Import", .title = savesscreen.import_title, .screen = "saves", .run = &savesscreen.importTask, .ends = import_ends } } },
    .{ .name = "backups.open", .does = .{ .now = &backupsOpen } },
    .{ .name = "reminder.close", .does = .{ .now = &reminderClose } },
    .{ .name = "battles.list", .does = .{ .look = &battlesscreen.list } },
    .{ .name = "battle.open", .does = .{ .now = &battleOpen } },
    .{ .name = "battle.drag", .does = .{ .now = &battleDrag } },
    .{ .name = "release.open", .does = .{ .now = &releaseOpen } },
    .{ .name = "play.facts", .does = .{ .look = &playscreen.facts } },
    .{ .name = "play.uid", .does = .{ .look = &playscreen.uid } },
    .{ .name = "play", .does = .{ .task = playscreen.play_task } },
    .{ .name = "kick", .does = .{ .task = playscreen.kick_task } },
    .{ .name = "play.key", .does = .{ .now = &playKey } },
    .{ .name = "play.kick", .does = .{ .now = &playKick } },
    .{ .name = "play.choose", .does = .{ .now = &playChoose } },
    .{ .name = "play.logs", .does = .{ .now = &playLogs } },
    .{ .name = "play.site", .does = .{ .now = &playSite } },
    .{ .name = "character.view", .does = .{ .look = &characterscreen.view } },
    .{ .name = "character.changes", .does = .{ .now = &characterChanges } },
    .{ .name = "character.apply", .does = .{ .now = &characterApply } },
    .{ .name = "character.unlock", .does = .{ .now = &characterUnlock } },
    .{ .name = "wengine.view", .does = .{ .look = &wenginescreen.view } },
    .{ .name = "wengine.add", .does = .{ .now = &wengineAdd } },
    .{ .name = "drivedisc.view", .does = .{ .look = &discscreen.view } },
    .{ .name = "drivedisc.form", .does = .{ .look = &discscreen.form } },
    .{ .name = "drivedisc.add", .does = .{ .now = &drivediscAdd } },
    .{ .name = "loadout.view", .does = .{ .look = &loadoutscreen.view } },
    .{ .name = "loadout.form", .does = .{ .look = &loadoutscreen.form } },
    .{ .name = "loadout.create", .does = .{ .now = &loadoutCreate } },
    .{ .name = "loadout.puton", .does = .{ .now = &loadoutPutOn } },
    .{ .name = "rotations.view", .does = .{ .look = &rotationsscreen.view } },
    .{ .name = "rotations.use", .does = .{ .now = &rotationsUse } },
    .{ .name = "rotations.typed", .does = .{ .now = &rotationsTyped } },
    .{ .name = "window.close", .does = .{ .now = &windowClose } },
};

/// The row named `name`, or null.
pub fn find(name: []const u8) ?Command {
    for (table) |command| {
        if (std.mem.eql(u8, command.name, name)) return command;
    }
    return null;
}

/// What the page is told for a message it sent that ZZZPSTools can't read, or a call that
/// isn't in the table.
pub const not_understood = "ZZZPSTools didn't understand that message.";

/// The page's words for a command that can't do what was asked, or null for an error nobody
/// expected (the program's words for it are used then).
pub fn refusal(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.NotUnderstood => not_understood,
        error.ShowUpdatesOff => "Turn on Show new updates first.",
        error.NoLogYet => "There's no ZZZPSTools.log yet.",
        error.AnswerDoesNotFit => "That answer doesn't fit the question.",
        error.NothingToRepeat => "There's nothing to run again.",
        error.NotSetUp => "ZZZPSTools isn't set up yet.",
        error.NoFileOffered => "There's no file to open.",
        error.DropUnreadable => "ZZZPSTools couldn't tell where that came from. Use Browse\u{2026} instead.",
        error.NoSuchBattle => "That battle's folder isn't there any more.",
        error.Busy => "A task is still running. Wait for it to finish, or stop it first.",
        error.NotRunningHere => "The servers aren't running from this window.",
        error.StillStarting => "The servers are still starting.",
        error.ServersStopped => playscreen.kick_stopped_text,
        error.NoBattleLogs => "No battles yet. They appear here when a battle ends while the servers run.",
        error.AppliesNextStart => playscreen.next_start_text,
        error.UpstreamHasNoLogs => playscreen.upstream_logs_text,
        error.ChangeBusy => "A change is still being sent. Wait a moment.",
        error.NoUid => "Type the player's UID first.",
        error.NoRotationId => "Type the rotation ID as a number.",
        else => null,
    };
}

/// Where Open the licence goes when there's no LICENSE next to ZZZPSTools.exe.
pub const licence_url = "https://www.gnu.org/licenses/agpl-3.0.html";

/// Settings' tasks end with Done and have no Try again; Stop changes nothing else.
const settings_ends: taskstate.Ends = .{
    .stop_question = "Stop this?",
    .stop_note = "Nothing else is changed.",
    .back = "Done",
    .again = null,
};

/// Setup's words: a stop leaves what was installed before in place.
const setup_ends: taskstate.Ends = .{
    .done = "Setup complete",
    .failed = "Setup stopped with an error",
    .stopped = "Setup stopped",
    .cancelled = "Setup cancelled",
    .unchanged = "What was installed before is still installed, and the game folder hasn't been changed.",
    .carry_on = "Starting setup again carries on from here.",
    .back = "Done",
    .stop_question = "Stop setup?",
};

/// The first launch's setup: the same task as Setup's, in the first launch's words.
const first_ends: taskstate.Ends = .{
    .done = "You're all set",
    .failed = "Setup stopped with an error",
    .stopped = "Setup stopped",
    .cancelled = "Setup cancelled",
    .unchanged = "Nothing was installed.",
    .carry_on = "Starting setup again carries on from here.",
    .again = "Try again",
    .back = "Back to the start",
    .stop = "Cancel",
    .stop_question = "Cancel setup?",
    .stop_note = "A download or build already under way finishes first, so stopping can take a little while.",
    .stop_confirm = "Cancel setup",
};

/// Verify only reads the game folder.
const verify_ends: taskstate.Ends = .{
    .done = "Verify finished",
    .failed = "Verify found a problem",
    .stopped = "Verify stopped",
    .again = "Verify again",
    .back = "Done",
    .stop_question = "Stop verifying?",
    .stop_note = "Nothing in the game folder is changed.",
};

/// Clean deletes files, and what's already deleted stays deleted.
const clean_ends: taskstate.Ends = .{
    .done = "Clean finished",
    .failed = "Clean stopped with an error",
    .stopped = "Clean stopped",
    .cancelled = "Nothing was deleted",
    .back = "Done",
    .stop_question = "Stop cleaning?",
    .stop_note = "Files already deleted stay deleted.",
};

/// Update's words: until it swaps builds, the previous one stays active.
const update_ends: taskstate.Ends = .{
    .done = "Update complete",
    .failed = "Update stopped with an error",
    .stopped = "Update stopped",
    .cancelled = "Nothing was updated",
    .unchanged = "The previous build stays active, and the game folder hasn't been changed.",
    .carry_on = "Starting the update again carries on from here.",
    .back = "Done",
    .stop_question = "Stop the update?",
};

/// Update ZZZPSTools: until the program is swapped, the version running is the one kept.
const tool_ends: taskstate.Ends = .{
    .done = "ZZZPSTools updated",
    .failed = "ZZZPSTools wasn't updated",
    .stopped = "Update stopped",
    .cancelled = "Nothing was changed",
    .unchanged = "The version you have was kept.",
    .back = "Done",
    .stop_question = "Stop updating ZZZPSTools?",
};

/// Roll back only switches builds.
const rollback_ends: taskstate.Ends = .{
    .done = "Switched back to the previous build",
    .failed = "Roll back stopped with an error",
    .stopped = "Roll back stopped",
    .cancelled = "Nothing was changed",
    .unchanged = "The build that was active is still active.",
    .back = "Done",
    .stop_question = "Stop rolling back?",
    .stop_note = "Nothing else is changed.",
};

/// Import a save's words: once the save is replaced it stays replaced, and the old one is kept.
const import_ends: taskstate.Ends = .{
    .done = "Save imported",
    .failed = "Import stopped with an error",
    .stopped = "Import stopped",
    .cancelled = "Nothing was imported",
    .unchanged = "No save was changed.",
    .back = "Done",
    .stop_question = "Stop importing?",
    .stop_note = "If the save has been replaced already, it stays replaced, and the one before it is in the backups folder.",
};

/// A Settings button's task: label "Settings", shown on the Settings screen.
fn settingsTask(comptime name: []const u8, title: []const u8, run: *const fn (setup.Context, std.json.Value) anyerror!void) Command {
    return .{ .name = name, .does = .{ .task = .{ .name = name, .label = "Settings", .title = title, .screen = "settings", .run = run, .ends = settings_ends } } };
}

/// JSON text written as it is inside a larger value; null writes null.
pub const Raw = struct {
    text: ?[]const u8,

    pub fn jsonStringify(self: Raw, jw: anytype) !void {
        const text = self.text orelse return jw.write(null);
        try jw.beginWriteRaw();
        try jw.writer.writeAll(text);
        jw.endWriteRaw();
    }
};

/// Everything the page draws first: the version, the theme, the facts, the latest task (ended
/// or not), the newest Activity line, and the screen to show.
fn hello(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    return std.json.Stringify.valueAlloc(scratch, .{
        .version = app.base.version,
        .theme = app.theme(),
        .facts = Raw{ .text = try app.factsJson(scratch) },
        .task = Raw{ .text = try app.shared.worker.snapshot(scratch) },
        .latest = Raw{ .text = try app.shared.activity.latest(scratch) },
        .first = app.first_launch,
        .screen = if (app.first_launch) "welcome" else "play",
    }, .{});
}

/// Go to Play, on the first launch's ending: the first launch is over once something is set up.
fn welcomeDone(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try app.finishFirstLaunch(scratch);
    return "null";
}

/// Open this folder, on the welcome page's folder card: File Explorer opens the ZZZPSTools folder.
fn folderOpen(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try app.queue(.{ .open_folder = app.base.layout.root });
    return "null";
}

/// Open backups folder: `backups` under the ZZZPSTools folder, made first when there's none
/// yet, opened by the window.
fn backupsOpen(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    const path = try app.base.layout.path(scratch, &.{"backups"});
    try std.Io.Dir.cwd().createDirPath(app.base.io, path);
    try app.queue(.{ .open_folder = path });
    return "null";
}

/// Open folder on a battle: {"session","folder"} under data\logs, opened by the window.
fn battleOpen(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.queue(.{ .open_folder = try battlesscreen.folderOf(scratch, app.base.io, app.base.layout, args) });
    return "null";
}

/// Dragging a battle's folder out of the window: the same two names; the window runs the drag
/// and the page gets `dropped`.
fn battleDrag(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.queue(.{ .drag = try battlesscreen.folderOf(scratch, app.base.io, app.base.layout, args) });
    return "null";
}

/// The `facts` event's data, read now.
fn facts(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    return app.factsJson(scratch);
}

/// {theme?, show_updates?, other_updates?}: saved to settings.zon. Turning on Updates for other
/// servers needs Show new updates on.
fn settingsSet(app: *App, _: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object) return error.NotUnderstood;
    var next = app.settings;
    if (args.object.get("theme")) |value| next.theme = try themeOf(value);
    if (args.object.get("show_updates")) |value| next.show_updates = try boolOf(value);
    if (args.object.get("other_updates")) |value| next.other_updates = try boolOf(value);
    if (next.other_updates and !app.settings.other_updates and !next.show_updates) return error.ShowUpdatesOff;
    try app.changeSettings(next);
    return "null";
}

fn themeOf(value: std.json.Value) !settingsfile.Theme {
    if (value != .string) return error.NotUnderstood;
    return std.meta.stringToEnum(settingsfile.Theme, value.string) orelse error.NotUnderstood;
}

fn boolOf(value: std.json.Value) !bool {
    if (value != .bool) return error.NotUnderstood;
    return value.bool;
}

/// Show all: every Activity line, newest first.
fn activity(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    return app.shared.activity.json(scratch);
}

/// Copy: the window puts the Activity on the clipboard as text.
fn activityCopy(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try app.queue(.{ .copy = try app.shared.activity.copyText(scratch) });
    return "null";
}

/// Open the log: ZZZPSTools.log next to ZZZPSTools.exe, opened by the window.
fn logOpen(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    const path = try app.base.layout.path(scratch, &.{log_mod.file_name});
    if (!exists(app.base.io, path)) return error.NoLogYet;
    try app.queue(.{ .open_file = path });
    return "null";
}

/// Open the licence: LICENSE next to ZZZPSTools.exe, or the licence's page when it isn't there.
fn licenceOpen(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    const path = try app.base.layout.path(scratch, &.{"LICENSE"});
    try app.queue(if (exists(app.base.io, path)) .{ .open_file = path } else .{ .open_url = licence_url });
    return "null";
}

fn exists(io: std.Io, path: []const u8) bool {
    _ = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return true;
}

/// The page's answer to the task's question: {"question":<id>,"kind":"answer"|"cancel","value":...}.
fn answer(app: *App, _: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    app.shared.worker.answer(args) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.AnswerDoesNotFit,
    };
    return "null";
}

/// Browse…: {"question":<id>} names the waiting file or folder question; the window shows
/// Windows' picker for it (the filter lists the endings the question takes) and the page gets
/// `browsed` with the pick. A question that isn't waiting, or has no path to pick, is refused.
fn browse(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object) return error.AnswerDoesNotFit;
    const id = args.object.get("question") orelse return error.AnswerDoesNotFit;
    if (id != .integer) return error.AnswerDoesNotFit;
    const hint = app.shared.worker.pathHint(id.integer) catch return error.AnswerDoesNotFit;
    const filter = try files.browseFilter(scratch, if (hint.kind == .file) hint.types else &.{});
    try app.queue(.{ .browse = .{ .question = id.integer, .folder = hint.kind == .folder, .filter = filter } });
    return "null";
}

/// A file or folder dropped onto a question's box: {"question":<id>}. The window hands over the
/// dropped paths with the message (`app.dropped`). The first one fills the question's box through
/// `browsed` when it fits what the question wants; otherwise the page is told why. A question that
/// isn't waiting is refused, and so is a drop whose paths the window couldn't read.
fn drop(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object) return error.AnswerDoesNotFit;
    const id = args.object.get("question") orelse return error.AnswerDoesNotFit;
    if (id != .integer) return error.AnswerDoesNotFit;
    const hint = app.shared.worker.pathHint(id.integer) catch return error.AnswerDoesNotFit;
    if (app.dropped.len == 0) return error.DropUnreadable;
    const path = app.dropped[0];
    if (try taskstate.dropRefusal(scratch, hint, path, isFolder(app.base.io, path))) |words| {
        app.refusal = words;
        return error.RefusedWith;
    }
    app.browsed(id.integer, path);
    return "null";
}

fn isFolder(io: std.Io, path: []const u8) bool {
    const stat = std.Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// Stop: the running task stops, and a waiting question is cancelled. {"task":<id>} names the
/// task the page meant; a Stop for one that has ended does nothing to the next.
fn taskStop(app: *App, _: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    var named: ?i64 = null;
    if (args == .object) {
        if (args.object.get("task")) |id| {
            if (id != .integer) return error.NotUnderstood;
            named = id.integer;
        }
    }
    app.shared.worker.stopTask(named);
    return "null";
}

/// Try again: the latest task's row runs again with the same arguments. Its end is noted first (a
/// Setup or Update brings the background check back), and the background check gives way to the new
/// run once it has started, as to any task.
fn taskAgain(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    app.noteEndedTask();
    try app.shared.worker.again();
    app.shared.start_check.pause();
    return "null";
}

/// Copy: the latest task's title, lines and ending, put on the clipboard by the window.
fn taskCopy(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    const text = (try app.shared.worker.copyText(scratch)) orelse return "null";
    try app.queue(.{ .copy = text });
    return "null";
}

/// The file the latest task offered (such as the build log), opened by the window.
fn taskFile(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    const path = app.shared.worker.offeredFile(scratch) orelse return error.NoFileOffered;
    try app.queue(.{ .open_file = path });
    return "null";
}

/// The close box's Stop and close.
fn closeConfirm(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    app.confirmClose();
    return "null";
}

/// The close box's Keep it running.
fn closeCancel(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    app.cancelClose();
    return "null";
}

/// The Update screen's facts: {"checked","checking","check_off","waiting","busy","servers",
/// "set_up","screen","others"} (`App.updateFacts`).
fn updateFacts(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    return app.updateFacts(scratch);
}

/// Check now. The `update` event comes when the check has ended.
fn updateCheck(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try app.checkNow(scratch);
    return "null";
}

/// A typed commit ID: {"commit":"<text>"}. Checked before anything starts; a good one starts
/// Update with it, as Install on a listed commit does.
fn updateTyped(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    if (args != .object) return error.NotUnderstood;
    const typed = args.object.get("commit") orelse return error.NotUnderstood;
    if (typed != .string) return error.NotUnderstood;
    const id = try older.idShape(scratch, typed.string) orelse {
        app.refusal = older.id_words;
        return error.RefusedWith;
    };
    app.startNamed("update", try std.json.Stringify.valueAlloc(scratch, .{ .commit = id }, .{})) catch |err| {
        if (err != error.Busy) return err;
        app.refusal = try app.busyRefusal(scratch, "Update");
        return error.RefusedWith;
    };
    return "null";
}

/// The reminder's close button: hidden until the next launch.
fn reminderClose(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    app.closeReminder();
    return "null";
}

/// About's Open the download page.
fn releaseOpen(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try app.queue(.{ .open_url = status.releases_page });
    return "null";
}

/// A key for the servers running from this window: {"key":"a"|"v"|"q"} (Live audio while running,
/// Put it in now, Stop servers). Refused, never kept, unless the run is in its play loop. Live
/// audio once Play's run is past it (stopping, or waiting for the game to close) is a saved choice
/// again, which `play.choose` takes only once the run has ended: refused in its words till then.
fn playKey(app: *App, _: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const key = try playscreen.keyOf(args);
    app.shared.worker.key(key) catch |err| {
        const play_runs = if (app.shared.worker.runningTask()) |task| task.run_task else false;
        if (err == error.NotRunningHere and key == 'a' and play_runs) return error.AppliesNextStart;
        return err;
    };
    return "null";
}

/// Kick: {"uid":"<the box's text>"}. The servers running from this window kick at their next look,
/// as `k` does; servers from a terminal are kicked by the `kick` task. Stopped: refused.
fn playKick(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const text = try playscreen.kickText(args);
    app.shared.worker.kick(text) catch |err| switch (err) {
        error.NotRunningHere => {
            // Not this window's run in its play loop: servers from a terminal, or none.
            const now = try menu.gather(scratch, app.base.io, app.base.layout, app.base.system, app.base.program.pid);
            if (now.servers != .terminal) return error.ServersStopped;
            app.startNamed(playscreen.kick_task.name, try std.json.Stringify.valueAlloc(scratch, .{ .uid = text }, .{})) catch |start_err| {
                if (start_err != error.Busy) return start_err;
                app.refusal = try app.busyRefusal(scratch, playscreen.kick_task.label);
                return error.RefusedWith;
            };
        },
        else => return err,
    };
    return "null";
}

/// A checkbox: {"console"|"logs"|"live": bool}, saved to state.zon at once. Only while no task runs,
/// so it never meets a task saving state.zon (`run` while the servers run, which takes Live audio
/// as `a` instead). Refused error.AppliesNextStart while Play's run runs (its wait for the game to
/// close included) or the servers run anywhere, and error.Busy while another task runs.
fn playChoose(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    const choice = try playscreen.choiceOf(args);
    // While the servers run (from this window, Play's run included before it holds run.lock, or
    // from a terminal) a checkbox would change only the next start: refused, as the facts grey it.
    const play_runs = if (app.shared.worker.runningTask()) |task| task.run_task else false;
    if (play_runs) return error.AppliesNextStart;
    const now = try menu.gather(scratch, app.base.io, app.base.layout, app.base.system, app.base.program.pid);
    if (now.servers != .stopped) return error.AppliesNextStart;
    // The one lock for the window's saves of state.zon: never with a task's, or an update check's.
    if (!app.shared.worker.holdForSave()) return error.Busy;
    defer app.shared.worker.letGoAfterSave();
    try playscreen.choose(scratch, app.base.io, app.base.layout, choice);
    return "null";
}

/// Battle logs folder: File Explorer where `logs` opens it, with the newest battle selected.
/// Upstream remielle writes no battle logs.
fn playLogs(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try playscreen.writesBattleLogs(scratch, app.base.io, app.base.layout);
    const at = (try logs.where(scratch, app.base.io, app.base.layout)) orelse return error.NoBattleLogs;
    try app.queue(.{ .show = .{ .folder = at.folder, .item = at.select } });
    return "null";
}

/// ZZZ Combat Analytics ↗: the site, in the usual browser. Not on Upstream remielle.
fn playSite(app: *App, scratch: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try playscreen.writesBattleLogs(scratch, app.base.io, app.base.layout);
    try app.queue(.{ .open_url = logs.site });
    return "null";
}

/// The Character screen's Apply and Undo: {"start","form"} gives the count and Apply's label
/// (`characteractions.count`).
fn characterChanges(_: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    return characteractions.count(scratch, args);
}

/// Apply: {"uid": the box's text, "id", "form"} sends the rows that changed on the Change lane.
/// Refused with no UID in the box, or while another change is being sent.
fn characterApply(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(characteractions.apply_change, try characteractions.applyArgs(scratch, args));
    return "null";
}

/// Unlock {Name} ({"uid","ids":[id]}) and Unlock all ({"uid","all":true}) on the Change lane.
/// Refused as Apply is.
fn characterUnlock(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(characteractions.unlock_change, try characteractions.unlockArgs(scratch, args));
    return "null";
}

/// W-Engine's Add to player: {"uid": the box's text, "id", "level", "modification", "phase"} adds
/// one on the Change lane. Refused as Apply is.
fn wengineAdd(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(wenginescreen.add_change, try wenginescreen.addArgs(scratch, args));
    return "null";
}

/// Drive disc's Add to player: {"uid": the box's text, "id": the set, "form": as `drivedisc.form`
/// answered it} adds one on the Change lane. Refused as Apply is.
fn drivediscAdd(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(discscreen.add_change, try discscreen.addArgs(scratch, args));
    return "null";
}

/// Loadout's Create and Create all six: {"uid": the box's text, "which": a disc's number, or 0 for all
/// six, "form": as `loadout.form` answered it} on the Change lane. Refused as Apply is.
fn loadoutCreate(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(loadoutactions.create_change, try loadoutactions.createArgs(scratch, args));
    return "null";
}

/// Loadout's Put on: {"uid": the box's text, "form": as `loadout.form` answered it} on the Change lane.
/// Refused as Apply is.
fn loadoutPutOn(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(loadoutactions.put_change, try loadoutactions.putArgs(scratch, args));
    return "null";
}

/// A rotation's Use: {"entrance","id": its `target`} sets that entry on the Change lane, for everyone on
/// the server. Refused while another change is being sent.
fn rotationsUse(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(rotationsscreen.use_change, try rotationsscreen.useArgs(scratch, args));
    return "null";
}

/// Use a rotation by ID: {"entrance","text": the box's}, as `rotationsUse`. Refused when the text isn't an ID.
fn rotationsTyped(app: *App, scratch: std.mem.Allocator, args: std.json.Value) ![]const u8 {
    try app.startChange(rotationsscreen.use_change, try rotationsscreen.typedArgs(scratch, args));
    return "null";
}

/// The stopped box's Close: the window closes. Refused while a task runs.
fn windowClose(app: *App, _: std.mem.Allocator, _: std.json.Value) ![]const u8 {
    try app.closeNow();
    return "null";
}

test "every command and every screen has an answer in the preview" {
    const preview = @embedFile("page/preview.js");
    var buffer: [128]u8 = undefined;
    for (table) |command| {
        const quoted = try std.fmt.bufPrint(&buffer, "\"{s}\"", .{command.name});
        if (std.mem.indexOf(u8, preview, quoted) == null) {
            std.debug.print("the preview has no answer for {s}\n", .{quoted});
            return error.NotInThePreview;
        }
    }
    for (menu.screens) |screen| {
        const quoted = try std.fmt.bufPrint(&buffer, "\"{s}\"", .{screen.id});
        if (std.mem.indexOf(u8, preview, quoted) == null) {
            std.debug.print("the preview has no screen {s}\n", .{quoted});
            return error.NotInThePreview;
        }
    }
}

test "the preview offers the same servers as Setup" {
    // Turning Upstream back on in `catalog.offered` must turn it on in the preview too.
    const preview = @embedFile("page/preview.js");
    comptime var expected: []const u8 = "const offeredServers = [";
    inline for (catalog.offered, 0..) |source, i| {
        const name = switch (source) {
            .battlestats => "battlestats",
            .remielle => "upstream",
            .kaysanrooms => "kaysanrooms",
            .kaysanrooms_no_voices => "kaysanrooms-no-voices",
        };
        expected = expected ++ (if (i > 0) ", " else "") ++ "\"" ++ name ++ "\"";
    }
    expected = expected ++ "];";
    if (std.mem.indexOf(u8, preview, expected) == null) {
        std.debug.print("the preview has no line {s}\n", .{expected});
        return error.NotInThePreview;
    }
}

test "every command has a name of its own" {
    for (table, 0..) |command, i| {
        try std.testing.expectEqualStrings(command.name, find(command.name).?.name);
        for (table[i + 1 ..]) |other| try std.testing.expect(!std.mem.eql(u8, command.name, other.name));
    }
    try std.testing.expect(find("nope") == null);
    // The Battles list is a look; opening and dragging a folder answer at once.
    try std.testing.expect(find("battles.list").?.does == .look);
    try std.testing.expect(find("battle.open").?.does == .now);
    try std.testing.expect(find("battle.drag").?.does == .now);
    // A task row's name is its log's name, and its label is the screen's.
    const task = find("liveaudio.delete").?.does.task;
    try std.testing.expectEqualStrings("liveaudio.delete", task.name);
    try std.testing.expectEqualStrings("Settings", task.label);
    try std.testing.expectEqualStrings("settings", task.screen);
    try std.testing.expectEqualStrings(settingsscreen.delete_live_copy_title, task.title);
    // Update and Roll back show on the Update screen.
    try std.testing.expectEqualStrings("update", find("update").?.does.task.screen);
    try std.testing.expectEqualStrings("Roll back", find("rollback").?.does.task.label);
    try std.testing.expectEqualStrings("update", find("rollback").?.does.task.screen);
    try std.testing.expectEqualStrings("Update ZZZPSTools", find("update.tool").?.does.task.label);
    try std.testing.expectEqualStrings("update", find("update.tool").?.does.task.screen);
    try std.testing.expectEqualStrings("ZZZPSTools updated", find("update.tool").?.does.task.ends.done);
    // Import a save shows on the Saves screen.
    try std.testing.expectEqualStrings("saves", find("import-save").?.does.task.screen);
    try std.testing.expectEqualStrings("Import", find("import-save").?.does.task.label);
    // Play: its facts and the UID box are looks; Play and Kick are tasks on Play, Play the run;
    // the keys, the kick, the checkboxes, the folder, the site and the stopped box's Close answer at once.
    try std.testing.expect(find("play.facts").?.does == .look);
    try std.testing.expect(find("play.uid").?.does == .look);
    // The Character screen's facts are a look.
    try std.testing.expect(find("character.view").?.does == .look);
    const play = find("play").?.does.task;
    try std.testing.expectEqualStrings("Play", play.label);
    try std.testing.expectEqualStrings("play", play.screen);
    try std.testing.expect(play.run_task);
    try std.testing.expect(play.closing != null);
    const kick = find("kick").?.does.task;
    try std.testing.expectEqualStrings("Kick", kick.label);
    try std.testing.expectEqualStrings("play", kick.screen);
    try std.testing.expect(!kick.run_task);
    for ([_][]const u8{ "play.key", "play.kick", "play.choose", "play.logs", "play.site", "window.close" }) |name| {
        try std.testing.expect(find(name).?.does == .now);
    }
}

test "Play's refusals are in words" {
    try std.testing.expectEqualStrings("The servers aren't running from this window.", refusal(error.NotRunningHere).?);
    try std.testing.expectEqualStrings("The servers are still starting.", refusal(error.StillStarting).?);
    try std.testing.expectEqualStrings("Start the servers to kick a player.", refusal(error.ServersStopped).?);
    try std.testing.expectEqualStrings("No battles yet. They appear here when a battle ends while the servers run.", refusal(error.NoBattleLogs).?);
    try std.testing.expectEqualStrings("This applies the next time the servers start.", refusal(error.AppliesNextStart).?);
    try std.testing.expectEqualStrings("Upstream remielle doesn't write battle logs; Battle-stats does. To switch, use Setup.", refusal(error.UpstreamHasNoLogs).?);
}

const changes_mod = @import("changes.zig");
const state_mod = @import("../state.zig");

var held: changes_mod.Hold = .{};

/// A change that waits until the test lets it go.
fn heldChange(ctx: changes_mod.Context, _: std.json.Value) anyerror!void {
    held.wait(ctx.io);
}

/// A build set up in the fixture's install, as every change needs.
fn setUp(f: *app_mod.Fixture) !void {
    const io = std.testing.io;
    var root = try std.Io.Dir.cwd().openDir(io, f.world.root, .{});
    defer root.close(io);
    try state_mod.save(io, root, .{ .active = .{ .folder = "x", .selection = state_mod.sample_entry } });
}

test "a second change while one is sent is refused, and an empty UID box too" {
    const io = std.testing.io;
    try std.testing.expectEqualStrings("A change is still being sent. Wait a moment.", refusal(error.ChangeBusy).?);
    try std.testing.expectEqualStrings("Type the player's UID first.", refusal(error.NoUid).?);
    for ([_][]const u8{ "character.changes", "character.apply", "character.unlock" }) |name| try std.testing.expect(find(name).?.does == .now);

    var f: app_mod.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try setUp(&f);
    try std.testing.expectEqualStrings("{\"count\":1,\"edited\":[\"level\"],\"apply\":\"Apply 1 change\"}", try f.ok("character.changes", "{\"start\":{\"level\":60},\"form\":{\"level\":50}}"));
    try f.refused("character.apply", "{\"uid\":\"\",\"id\":1331,\"form\":{\"level\":50}}", "Type the player's UID first.");
    try f.refused("character.unlock", "{\"uid\":\"abc\",\"ids\":[1271]}", "Type the player's UID first.");

    held = .{};
    try f.app.startChange(.{ .label = "Character", .screen = "character", .run = heldChange }, "");
    try f.refused("character.apply", "{\"uid\":\"666\",\"id\":1331,\"form\":{\"level\":50}}", "A change is still being sent. Wait a moment.");
    try f.refused("character.unlock", "{\"uid\":\"666\",\"all\":true}", "A change is still being sent. Wait a moment.");
    held.letGo(io);
    f.app.shared.changes.join();
}

test "W-Engine's rows" {
    try std.testing.expect(find("wengine.view").?.does == .look);
    try std.testing.expect(find("wengine.add").?.does == .now);

    var f: app_mod.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try setUp(&f);
    try f.refused("wengine.add", "{\"uid\":\"\",\"id\":14164,\"level\":60,\"modification\":5,\"phase\":1}", "Type the player's UID first.");
    // A value the form doesn't offer is refused before the UID is looked at.
    try f.refused("wengine.add", "{\"uid\":\"\",\"id\":14164,\"level\":61,\"modification\":5,\"phase\":1}", not_understood);

    held = .{};
    try f.app.startChange(.{ .label = "W-Engine", .screen = "wengine", .run = heldChange }, "");
    try f.refused("wengine.add", "{\"uid\":\"666\",\"id\":14164,\"level\":60,\"modification\":5,\"phase\":1}", "A change is still being sent. Wait a moment.");
    held.letGo(std.testing.io);
    f.app.shared.changes.join();
}

test "Drive disc's rows" {
    try std.testing.expect(find("drivedisc.view").?.does == .look);
    try std.testing.expect(find("drivedisc.form").?.does == .look);
    try std.testing.expect(find("drivedisc.add").?.does == .now);

    var f: app_mod.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try setUp(&f);

    // The form starts with null, which gives the blank one, and goes on from there.
    const blank = try f.ok("drivedisc.form", "{\"form\":null}");
    const start = "{\"form\":{\"slot\":1,\"level\":15,\"disc\":{\"main\":{\"pick\":\"11103\",\"id\":\"\",\"value\":\"\"},\"subs\":[" ++
        "{\"pick\":\"\",\"id\":\"\",\"value\":\"\",\"rolls\":1}";
    try std.testing.expectStringStartsWith(blank, start);
    try std.testing.expect(std.mem.endsWith(u8, blank, "\"button\":\"Add to player\",\"why\":null}"));
    const custom = try f.ok("drivedisc.form", "{\"form\":{\"disc\":{\"main\":{\"pick\":\"custom\"}}}}");
    try std.testing.expect(std.mem.endsWith(u8, custom, "\"why\":\"Custom… needs a stat ID from 1 to 65535 and a value from 0 to 4095.\"}"));

    try f.refused("drivedisc.add", "{\"uid\":\"\",\"id\":328,\"form\":{\"slot\":4,\"level\":15}}", "Type the player's UID first.");
    // A value the form doesn't offer is refused before the UID is looked at.
    try f.refused("drivedisc.add", "{\"uid\":\"\",\"id\":328,\"form\":{\"slot\":7,\"level\":15}}", not_understood);

    held = .{};
    try f.app.startChange(.{ .label = "Drive disc", .screen = "drivedisc", .run = heldChange }, "");
    try f.refused("drivedisc.add", "{\"uid\":\"666\",\"id\":328,\"form\":{\"slot\":1,\"level\":15}}", "A change is still being sent. Wait a moment.");
    held.letGo(std.testing.io);
    f.app.shared.changes.join();
}

test "Loadout's rows" {
    for ([_][]const u8{ "loadout.view", "loadout.form" }) |name| try std.testing.expect(find(name).?.does == .look);
    for ([_][]const u8{ "loadout.create", "loadout.puton" }) |name| try std.testing.expect(find(name).?.does == .now);
    // It took Discset's place.
    for (table) |command| try std.testing.expect(!std.mem.startsWith(u8, command.name, "discset."));

    var f: app_mod.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try setUp(&f);

    // The form starts with null, which gives a new set for nobody, and goes on from there.
    const blank = try f.ok("loadout.form", "{\"uid\":\"\",\"form\":null,\"acts\":[]}");
    try std.testing.expectStringStartsWith(blank, "{\"form\":{\"who\":null,\"engine\":null,\"four\":null,\"two\":null,\"own\":[null,null,null,null,null,null],\"level\":15,\"discs\":[{\"main\":{\"pick\":\"\",\"id\":\"\",\"value\":\"\"},\"subs\":[{\"pick\":\"21103\",\"id\":\"\",\"value\":\"\",\"rolls\":2},");
    const waits = "\"all\":{\"label\":\"Create all six\",\"why\":\"Choose both sets and the main stats for discs 4 to 6 first.\"}";
    try std.testing.expect(std.mem.indexOf(u8, blank, waits) != null);
    const ready = try f.ok("loadout.form", "{\"uid\":\"\",\"form\":{\"four\":328,\"two\":317,\"discs\":[{},{},{},{\"main\":{\"pick\":\"20103\"}},{\"main\":{\"pick\":\"12102\"}},{\"main\":{\"pick\":\"13102\"}}]},\"acts\":[{\"do\":\"more\",\"key\":21103}]}");
    try std.testing.expect(std.mem.indexOf(u8, ready, "\"all\":{\"label\":\"Create all six\",\"why\":null}") != null);
    try std.testing.expect(std.mem.indexOf(u8, ready, "{\"pick\":\"21103\",\"id\":\"\",\"value\":\"\",\"rolls\":1}") != null);
    try std.testing.expect(std.mem.indexOf(u8, try f.ok("loadout.view", "{\"uid\":\"\",\"who\":null,\"all\":false}"), "\"no_uid\":\"Type the player's UID first.\"") != null);

    // All six (0), one disc, and all of it on a character, each with the form the page has.
    const form = "\"form\":{\"who\":1041,\"four\":328,\"two\":317}}";
    try f.refused("loadout.create", "{\"uid\":\"\",\"which\":0," ++ form, "Type the player's UID first.");
    try f.refused("loadout.create", "{\"uid\":\"abc\",\"which\":1," ++ form, "Type the player's UID first.");
    try f.refused("loadout.puton", "{\"uid\":\"\"," ++ form, "Type the player's UID first.");
    // A value the form doesn't offer is refused before the UID is looked at.
    try f.refused("loadout.create", "{\"uid\":\"\",\"which\":7," ++ form, not_understood);
    try f.refused("loadout.create", "{\"uid\":\"\",\"which\":1,\"form\":{\"four\":328,\"level\":16}}", not_understood);
    try f.refused("loadout.puton", "{\"uid\":\"\",\"form\":{\"four\":328,\"level\":16}}", not_understood);
    try f.refused("loadout.puton", "{\"uid\":\"666\",\"which\":0," ++ form, not_understood);

    held = .{};
    try f.app.startChange(.{ .label = "Loadout", .screen = "loadout", .run = heldChange }, "");
    try f.refused("loadout.create", "{\"uid\":\"666\",\"which\":1," ++ form, "A change is still being sent. Wait a moment.");
    try f.refused("loadout.puton", "{\"uid\":\"666\"," ++ form, "A change is still being sent. Wait a moment.");
    held.letGo(std.testing.io);
    f.app.shared.changes.join();
}

test "Shiyu Defense / Deadly Assault's rows" {
    try std.testing.expectEqualStrings("Type the rotation ID as a number.", refusal(error.NoRotationId).?);
    try std.testing.expect(find("rotations.view").?.does == .look);
    try std.testing.expect(find("rotations.use").?.does == .now);
    try std.testing.expect(find("rotations.typed").?.does == .now);

    var f: app_mod.Fixture = undefined;
    try f.init();
    defer f.deinit();
    try setUp(&f);
    try f.refused("rotations.use", "{\"entrance\":\"boss_challenge_trial_1\",\"id\":\"99001\"}", not_understood);
    try f.refused("rotations.typed", "{\"entrance\":\"boss_challenge_trial_1\",\"text\":\"99001x\"}", "Type the rotation ID as a number.");
    try f.refused("rotations.typed", "{\"entrance\":\"boss_challenge_trial_1\",\"text\":\"\",\"uid\":\"666\"}", not_understood);

    held = .{};
    try f.app.startChange(.{ .label = "Shiyu Defense / Deadly Assault", .screen = "rotations", .run = heldChange }, "");
    try f.refused("rotations.use", "{\"entrance\":\"boss_challenge_trial_1\",\"id\":99001}", "A change is still being sent. Wait a moment.");
    try f.refused("rotations.typed", "{\"entrance\":\"boss_challenge_trial_1\",\"text\":\"99001\"}", "A change is still being sent. Wait a moment.");
    held.letGo(std.testing.io);
    f.app.shared.changes.join();
}
