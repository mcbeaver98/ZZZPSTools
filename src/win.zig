//! The Windows calls ZZZPSTools needs that Zig's standard library doesn't wrap: the
//! process list, which program uses a port, named events and mutexes, job objects, the console,
//! starting programs in their own console or as administrator, local time, a folder's
//! modified time and final path, opening files, the clipboard and Windows' app theme.

const std = @import("std");
const windows = std.os.windows;
const BOOL = windows.BOOL;
const DWORD = windows.DWORD;
const HANDLE = windows.HANDLE;
const WCHAR = windows.WCHAR;
const log = @import("log.zig");

pub const Process = struct {
    pid: u32,
    /// The program's file name, e.g. `ZenlessZoneZeroBeta.exe`.
    name: []const u8,
};

/// Every running program. Everything is allocated with `allocator`: use an arena.
pub fn processes(allocator: std.mem.Allocator) ![]Process {
    const snapshot = CreateToolhelp32Snapshot(TH32CS_SNAPPROCESS, 0);
    if (snapshot == windows.INVALID_HANDLE_VALUE) return error.Unexpected;
    defer windows.CloseHandle(snapshot);
    var list: std.ArrayList(Process) = .empty;
    var entry: PROCESSENTRY32W = undefined;
    entry.dwSize = @sizeOf(PROCESSENTRY32W);
    var more = Process32FirstW(snapshot, &entry).toBool();
    while (more) : (more = Process32NextW(snapshot, &entry).toBool()) {
        const name = try std.unicode.wtf16LeToWtf8Alloc(allocator, std.mem.sliceTo(&entry.szExeFile, 0));
        try list.append(allocator, .{ .pid = entry.th32ProcessID, .name = name });
    }
    return list.items;
}

/// This program's process ID.
pub fn currentPid() u32 {
    return GetCurrentProcessId();
}

/// The program with process ID `pid` in `list`.
pub fn find(list: []const Process, pid: u32) ?Process {
    for (list) |process| if (process.pid == pid) return process;
    return null;
}

/// Whether `list` has process `pid` running the program `name`. The name is checked
/// too, because Windows reuses the IDs of programs that have ended.
pub fn isRunning(list: []const Process, pid: u32, name: []const u8) bool {
    const process = find(list, pid) orelse return false;
    return std.ascii.eqlIgnoreCase(process.name, name);
}

/// Whether `list` has any program called `name`.
pub fn anyNamed(list: []const Process, name: []const u8) bool {
    for (list) |process| if (std.ascii.eqlIgnoreCase(process.name, name)) return true;
    return false;
}

pub const Protocol = enum { tcp, udp };

/// The process ID of the program using `port` on an IPv4 address, or null when nothing
/// does. For TCP, only programs listening on it count.
pub fn portUser(allocator: std.mem.Allocator, protocol: Protocol, port: u16) !?u32 {
    var size: DWORD = 0;
    var words: []u32 = &.{};
    defer allocator.free(words);
    while (true) {
        const table: ?*anyopaque = if (words.len == 0) null else words.ptr;
        const result = switch (protocol) {
            .tcp => GetExtendedTcpTable(table, &size, .FALSE, AF_INET, TCP_TABLE_OWNER_PID_LISTENER, 0),
            .udp => GetExtendedUdpTable(table, &size, .FALSE, AF_INET, UDP_TABLE_OWNER_PID, 0),
        };
        if (result == 0) break;
        if (result != @backingInt(windows.Win32Error.INSUFFICIENT_BUFFER)) return error.Unexpected;
        allocator.free(words);
        words = &.{};
        // The table can grow between calls, so leave some room.
        words = try allocator.alloc(u32, size / 4 + 64);
        size = @intCast(words.len * 4);
    }
    return findPortUser(protocol, words, port);
}

/// Reads a table from `GetExtendedTcpTable` (`MIB_TCPTABLE_OWNER_PID`) or
/// `GetExtendedUdpTable` (`MIB_UDPTABLE_OWNER_PID`), as 32-bit words.
pub fn findPortUser(protocol: Protocol, table: []const u32, port: u16) ?u32 {
    if (table.len == 0) return null;
    // TCP rows: state, local address, local port, remote address, remote port, process ID.
    // UDP rows: local address, local port, process ID.
    const row_words: usize, const port_at: usize, const pid_at: usize = switch (protocol) {
        .tcp => .{ 6, 2, 5 },
        .udp => .{ 3, 1, 2 },
    };
    const count = @min(table[0], (table.len - 1) / row_words);
    for (0..count) |index| {
        const row = table[1 + index * row_words ..][0..row_words];
        // The port is in network byte order in the low 16 bits.
        if (@byteSwap(@as(u16, @truncate(row[port_at]))) == port) return row[pid_at];
    }
    return null;
}

/// Whether a program named `name` is in a folder on PATH. It's only looked for, never run.
pub fn onPath(allocator: std.mem.Allocator, name: []const u8) bool {
    const file = wide(allocator, name) catch return false;
    defer allocator.free(file);
    const variable = std.unicode.utf8ToUtf16LeStringLiteral("PATH");
    const size = GetEnvironmentVariableW(variable, null, 0);
    if (size == 0) return false;
    const folders = allocator.allocSentinel(u16, size, 0) catch return false;
    defer allocator.free(folders);
    if (GetEnvironmentVariableW(variable, folders.ptr, size) == 0) return false;
    return SearchPathW(folders.ptr, file.ptr, null, 0, null, null) != 0;
}

/// Every PATH folder's `name`, in PATH order. Files are only looked for, never run.
pub fn pathMatches(allocator: std.mem.Allocator, name: []const u8) ![]const []const u8 {
    const file = try wide(allocator, name);
    defer allocator.free(file);
    const variable = std.unicode.utf8ToUtf16LeStringLiteral("PATH");
    const size = GetEnvironmentVariableW(variable, null, 0);
    if (size == 0) return &.{};
    const folders = try allocator.alloc(u16, size);
    defer allocator.free(folders);
    const length = GetEnvironmentVariableW(variable, folders.ptr, size);
    if (length == 0 or length >= size) return &.{};
    var found: std.ArrayList([]const u8) = .empty;
    var pieces = std.mem.splitScalar(u16, folders[0..length], ';');
    while (pieces.next()) |piece| {
        const folder = std.mem.trim(u16, piece, &.{ '"', ' ' });
        if (folder.len == 0) continue;
        const folder_z = try allocator.allocSentinel(u16, folder.len, 0);
        defer allocator.free(folder_z);
        @memcpy(folder_z, folder);
        const needed = SearchPathW(folder_z.ptr, file.ptr, null, 0, null, null);
        if (needed == 0) continue;
        const buffer = try allocator.alloc(u16, needed);
        defer allocator.free(buffer);
        const got = SearchPathW(folder_z.ptr, file.ptr, null, needed, buffer.ptr, null);
        if (got == 0 or got >= needed) continue;
        try found.append(allocator, try std.unicode.utf16LeToUtf8Alloc(allocator, buffer[0..got]));
    }
    return found.toOwnedSlice(allocator);
}

/// Whether `file` has the hidden mark. Unknown counts as no.
pub fn isHidden(file: std.Io.File) bool {
    var status: windows.IO_STATUS_BLOCK = undefined;
    var info: windows.FILE.BASIC_INFORMATION = undefined;
    const result = windows.ntdll.NtQueryInformationFile(file.handle, &status, &info, @sizeOf(windows.FILE.BASIC_INFORMATION), .Basic);
    return result == .SUCCESS and info.FileAttributes.HIDDEN;
}

/// Puts the hidden mark on `file`, which was opened for writing.
pub fn hide(io: std.Io, file: std.Io.File) !void {
    const attributes: windows.FILE.ATTRIBUTE = .{ .HIDDEN = true, .ARCHIVE = true };
    try file.setPermissions(io, @fromBackingInt(@intCast(@as(DWORD, @bitCast(attributes)))));
}

/// A Windows string for `text`, allocated with `allocator`.
fn wide(allocator: std.mem.Allocator, text: []const u8) ![:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(allocator, text);
}

/// Creates the named event `name` (manual reset, not yet signalled). An event of that name this
/// process still has open is reset: the window starts the servers more than once in one process,
/// and the last session's stop event stays signalled.
pub fn createEvent(allocator: std.mem.Allocator, name: []const u8) !HANDLE {
    const name_w = try wide(allocator, name);
    defer allocator.free(name_w);
    const event = CreateEventW(null, .TRUE, .FALSE, name_w) orelse return error.Unexpected;
    _ = ResetEvent(event);
    return event;
}

/// Opens the named event `name` for waiting, or null when nothing has created it.
pub fn openEvent(allocator: std.mem.Allocator, name: []const u8) !?HANDLE {
    const name_w = try wide(allocator, name);
    defer allocator.free(name_w);
    return OpenEventW(SYNCHRONIZE | EVENT_MODIFY_STATE, .FALSE, name_w);
}

/// Signals the named event `name`. False when nothing has created it.
pub fn signalEvent(allocator: std.mem.Allocator, name: []const u8) !bool {
    const event = try openEvent(allocator, name) orelse return false;
    defer windows.CloseHandle(event);
    return SetEvent(event).toBool();
}

pub fn setEvent(event: HANDLE) void {
    _ = SetEvent(event);
}

/// A named mutex, made or opened. The name stays taken until every handle to it is closed.
pub const Named = struct {
    handle: HANDLE,
    /// Another program (or this one) had made it already.
    already: bool,
};

/// Makes the named mutex `name`, or opens it when it's there already: one copy of a program
/// can tell it isn't the first. Close `.handle` to let the name go.
pub fn namedMutex(allocator: std.mem.Allocator, name: []const u8) !Named {
    const name_w = try wide(allocator, name);
    defer allocator.free(name_w);
    // Windows says "already there" only through the last error, so it's cleared first.
    SetLastError(0);
    const handle = CreateMutexW(null, .FALSE, name_w) orelse return error.Unexpected;
    return .{ .handle = handle, .already = windows.GetLastError() == .ALREADY_EXISTS };
}

/// Opens process `pid` to wait for it, read its exit code or end it. Null when it's gone.
pub fn openProcess(pid: u32) ?HANDLE {
    return OpenProcess(SYNCHRONIZE | PROCESS_TERMINATE | PROCESS_QUERY_LIMITED_INFORMATION, .FALSE, pid);
}

/// The exit code of `process`, or null while it's still running.
pub fn exitCode(process: HANDLE) ?u32 {
    if (WaitForSingleObject(process, 0) != WAIT_OBJECT_0) return null;
    var code: DWORD = 0;
    if (!GetExitCodeProcess(process, &code).toBool()) return 0;
    return code;
}

/// Waits up to `ms` milliseconds for `object` (a process or event). True when it ended or was signalled.
pub fn wait(object: HANDLE, ms: u32) bool {
    return WaitForSingleObject(object, ms) == WAIT_OBJECT_0;
}

/// Waits up to `ms` milliseconds for any of `objects`. Its index, or null on timeout.
pub fn waitAny(objects: []const HANDLE, ms: u32) ?usize {
    const result = WaitForMultipleObjects(@intCast(objects.len), objects.ptr, .FALSE, ms);
    if (result >= WAIT_OBJECT_0 and result < WAIT_OBJECT_0 + objects.len) return result - WAIT_OBJECT_0;
    return null;
}

/// Waits up to `ms` milliseconds for all of `objects`. True when they all ended.
pub fn waitAll(objects: []const HANDLE, ms: u32) bool {
    const result = WaitForMultipleObjects(@intCast(objects.len), objects.ptr, .TRUE, ms);
    return result < WAIT_OBJECT_0 + objects.len;
}

pub fn terminate(process: HANDLE) void {
    _ = TerminateProcess(process, 1);
}

pub fn close(handle: HANDLE) void {
    windows.CloseHandle(handle);
}

/// A job whose programs are all ended when the job is closed, which Windows also does
/// when the program holding it ends in any way. So the servers never outlive the helper.
pub fn killOnCloseJob() !HANDLE {
    const job = CreateJobObjectW(null, null) orelse return error.Unexpected;
    var limits = std.mem.zeroes(JOBOBJECT_EXTENDED_LIMIT_INFORMATION);
    limits.BasicLimitInformation.LimitFlags = JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE;
    if (!SetInformationJobObject(job, JobObjectExtendedLimitInformation, &limits, @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION)).toBool()) {
        windows.CloseHandle(job);
        return error.Unexpected;
    }
    return job;
}

pub fn addToJob(job: HANDLE, process: HANDLE) !void {
    if (!AssignProcessToJobObject(job, process).toBool()) return error.Unexpected;
}

/// Sends Ctrl+C to every program in this console, as if it was pressed there.
pub fn sendCtrlC() bool {
    return GenerateConsoleCtrlEvent(CTRL_C_EVENT, 0).toBool();
}

/// Turns off "ignore Ctrl+C" for this program and the programs it starts. Windows passes
/// that setting on to child programs, so a program started by one that ignores Ctrl+C
/// would otherwise never see it. Handlers that are installed keep working.
pub fn acceptCtrlC() void {
    _ = SetConsoleCtrlHandler(null, .FALSE);
}

/// Lets this console show the colors programs write as escape codes.
pub fn enableColors(output: HANDLE) void {
    var mode: DWORD = 0;
    if (!GetConsoleMode(output, &mode).toBool()) return;
    _ = SetConsoleMode(output, mode | ENABLE_VIRTUAL_TERMINAL_PROCESSING);
}

/// Turns off QuickEdit in the console `input`. With it on, clicking in the window starts
/// a selection that pauses every program writing to it: here, the servers, and so the game.
pub fn disableQuickEdit(input: HANDLE) void {
    var mode: DWORD = 0;
    if (!GetConsoleMode(input, &mode).toBool()) return;
    _ = SetConsoleMode(input, withoutQuickEdit(mode));
}

/// `mode` without QuickEdit. Windows only applies that change with ENABLE_EXTENDED_FLAGS set.
fn withoutQuickEdit(mode: DWORD) DWORD {
    return (mode | ENABLE_EXTENDED_FLAGS) & ~ENABLE_QUICK_EDIT_MODE;
}

/// Waits up to `ms` milliseconds for a key press in the console `input`. The key in
/// lowercase, or null when none was pressed (or `input` isn't a console).
pub fn readKey(input: HANDLE, ms: u32) ?u8 {
    var mode: DWORD = 0;
    if (!GetConsoleMode(input, &mode).toBool()) {
        Sleep(ms);
        return null;
    }
    if (WaitForSingleObject(input, ms) != WAIT_OBJECT_0) return null;
    var pending: DWORD = 0;
    while (GetNumberOfConsoleInputEvents(input, &pending).toBool() and pending > 0) {
        var record: INPUT_RECORD = undefined;
        var read: DWORD = 0;
        if (!ReadConsoleInputW(input, &record, 1, &read).toBool() or read == 0) return null;
        if (record.EventType != KEY_EVENT) continue;
        const key = record.Event.KeyEvent;
        if (!key.bKeyDown.toBool() or key.uChar == 0 or key.uChar > 0x7f) continue;
        return std.ascii.toLower(@intCast(key.uChar));
    }
    return null;
}

pub const Started = struct {
    pid: u32,
    handle: HANDLE,
};

pub const Window = enum { new_console, hidden };

/// Starts `argv` in the folder `cwd`, in a new console window titled `title` or in a
/// console with no window. Close `.handle` when done with it.
pub fn startInConsole(allocator: std.mem.Allocator, argv: []const []const u8, cwd: []const u8, window: Window, title: []const u8) !Started {
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    for (argv, 0..) |arg, index| {
        if (index != 0) try line.append(allocator, ' ');
        try appendQuoted(allocator, &line, arg);
    }
    const line_w = try wide(allocator, line.items);
    defer allocator.free(line_w);
    const cwd_w = try wide(allocator, cwd);
    defer allocator.free(cwd_w);
    const title_w = try wide(allocator, title);
    defer allocator.free(title_w);
    var startup = std.mem.zeroes(windows.STARTUPINFOW);
    startup.cb = @sizeOf(windows.STARTUPINFOW);
    startup.lpTitle = title_w;
    var info: windows.PROCESS.INFORMATION = undefined;
    const flags: windows.CreateProcessFlags = switch (window) {
        .new_console => .{ .create_new_console = true, .create_unicode_environment = true },
        .hidden => .{ .create_no_window = true, .create_unicode_environment = true },
    };
    if (!windows.kernel32.CreateProcessW(null, line_w, null, null, .FALSE, flags, null, cwd_w, &startup, &info).toBool()) {
        return startFailure(windows.GetLastError());
    }
    windows.CloseHandle(info.hThread);
    return .{ .pid = info.dwProcessId, .handle = info.hProcess };
}

/// Adds `arg` to a Windows command line, quoted the way programs read it back.
pub fn appendQuoted(allocator: std.mem.Allocator, line: *std.ArrayList(u8), arg: []const u8) !void {
    if (arg.len != 0 and std.mem.indexOfAny(u8, arg, " \t\"") == null) return line.appendSlice(allocator, arg);
    try line.append(allocator, '"');
    var backslashes: usize = 0;
    for (arg) |char| {
        if (char == '\\') {
            backslashes += 1;
            continue;
        }
        // Backslashes before a quote are doubled, and the quote itself is escaped.
        const repeat = if (char == '"') backslashes * 2 + 1 else backslashes;
        try line.appendNTimes(allocator, '\\', repeat);
        backslashes = 0;
        try line.append(allocator, char);
    }
    // Backslashes before the closing quote are doubled.
    try line.appendNTimes(allocator, '\\', backslashes * 2);
    try line.append(allocator, '"');
}

pub const Elevation = enum { started, declined };

/// Starts `exe` as administrator, in the folder `cwd`. Windows shows one UAC prompt.
/// `.declined` when the user said no; `error.FileNotFound` when `exe` isn't there.
pub fn runAsAdmin(allocator: std.mem.Allocator, exe: []const u8, cwd: []const u8) !Elevation {
    const exe_w = try wide(allocator, exe);
    defer allocator.free(exe_w);
    const cwd_w = try wide(allocator, cwd);
    defer allocator.free(cwd_w);
    var info = std.mem.zeroes(SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(SHELLEXECUTEINFOW);
    info.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    info.lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("runas");
    info.lpFile = exe_w;
    info.lpDirectory = cwd_w;
    info.nShow = SW_SHOWNORMAL;
    if (ShellExecuteExW(&info).toBool()) return .started;
    const code = windows.GetLastError();
    if (code == .CANCELLED) return .declined;
    return startFailure(code);
}

/// Why a program couldn't be started. One that antivirus software blocks counts as
/// missing, because the explanation and the fix are the same: add an exclusion.
fn startFailure(code: windows.Win32Error) error{ FileNotFound, AccessDenied, Unexpected } {
    return switch (code) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND, .VIRUS_INFECTED, .VIRUS_DELETED => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        else => error.Unexpected,
    };
}

/// Opens `folder` in File Explorer, with the file `select` in it selected if given.
pub fn openFolder(allocator: std.mem.Allocator, folder: []const u8, select: ?[]const u8) !void {
    var parameters: std.ArrayList(u8) = .empty;
    defer parameters.deinit(allocator);
    if (select) |file| {
        try parameters.appendSlice(allocator, "/select,");
        try appendQuoted(allocator, &parameters, file);
    } else {
        try appendQuoted(allocator, &parameters, folder);
    }
    const parameters_w = try wide(allocator, parameters.items);
    defer allocator.free(parameters_w);
    var info = std.mem.zeroes(SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(SHELLEXECUTEINFOW);
    info.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    info.lpFile = std.unicode.utf8ToUtf16LeStringLiteral("explorer.exe");
    info.lpParameters = parameters_w;
    info.nShow = SW_SHOWNORMAL;
    if (!ShellExecuteExW(&info).toBool()) return error.Unexpected;
}

/// Opens `url` in the default web browser.
pub fn openUrl(allocator: std.mem.Allocator, url: []const u8) !void {
    const url_w = try wide(allocator, url);
    defer allocator.free(url_w);
    var info = std.mem.zeroes(SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(SHELLEXECUTEINFOW);
    info.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    info.lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    info.lpFile = url_w;
    info.nShow = SW_SHOWNORMAL;
    if (!ShellExecuteExW(&info).toBool()) return error.Unexpected;
}

/// Opens the file at `path` with the program Windows uses for its kind of file.
pub fn openFile(allocator: std.mem.Allocator, path: []const u8) !void {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    var info = std.mem.zeroes(SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(SHELLEXECUTEINFOW);
    info.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    info.lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    info.lpFile = path_w;
    info.nShow = SW_SHOWNORMAL;
    if (!ShellExecuteExW(&info).toBool()) return startFailure(windows.GetLastError());
}

/// Opens the file at `path` in Notepad: for a file with no extension, which Windows would
/// otherwise ask which program to open with.
pub fn openInNotepad(allocator: std.mem.Allocator, path: []const u8) !void {
    var parameters: std.ArrayList(u8) = .empty;
    defer parameters.deinit(allocator);
    try appendQuoted(allocator, &parameters, path);
    const parameters_w = try wide(allocator, parameters.items);
    defer allocator.free(parameters_w);
    var info = std.mem.zeroes(SHELLEXECUTEINFOW);
    info.cbSize = @sizeOf(SHELLEXECUTEINFOW);
    info.fMask = SEE_MASK_NOASYNC | SEE_MASK_FLAG_NO_UI;
    info.lpVerb = std.unicode.utf8ToUtf16LeStringLiteral("open");
    info.lpFile = std.unicode.utf8ToUtf16LeStringLiteral("notepad.exe");
    info.lpParameters = parameters_w;
    info.nShow = SW_SHOWNORMAL;
    if (!ShellExecuteExW(&info).toBool()) return startFailure(windows.GetLastError());
}

/// Puts `text` on the clipboard, as Ctrl+C would. `owner` is the window copying it.
pub fn copyText(allocator: std.mem.Allocator, owner: *anyopaque, text: []const u8) !void {
    const text_w = try wide(allocator, text);
    defer allocator.free(text_w);
    const units = text_w.len + 1; // with the closing 0
    // Another program may hold the clipboard for a moment.
    var tries: u32 = 1;
    while (!OpenClipboard(owner).toBool()) : (tries += 1) {
        if (tries == 5) return error.Unexpected;
        Sleep(20);
    }
    defer _ = CloseClipboard();
    if (!EmptyClipboard().toBool()) return error.Unexpected;
    const memory = GlobalAlloc(GMEM_MOVEABLE, units * 2) orelse return error.OutOfMemory;
    const locked = GlobalLock(memory) orelse {
        _ = GlobalFree(memory);
        return error.Unexpected;
    };
    const target: [*]u16 = @ptrCast(@alignCast(locked));
    @memcpy(target[0..units], text_w.ptr[0..units]);
    _ = GlobalUnlock(memory);
    // Once set, the clipboard owns the memory.
    if (SetClipboardData(CF_UNICODETEXT, memory) == null) {
        _ = GlobalFree(memory);
        return error.Unexpected;
    }
}

/// Smart App Control's setting (Windows Security, App & browser control). On, it blocks
/// every program that isn't signed or known to Microsoft's cloud, which is everything
/// ZZZPSTools builds.
pub const SmartAppControl = enum { off, evaluation, on };

/// Smart App Control's setting, as Windows keeps it. Off when it can't be read: Windows
/// before 11 has none.
pub fn smartAppControl() SmartAppControl {
    var value: DWORD = 0;
    var size: DWORD = @sizeOf(DWORD);
    const key = std.unicode.utf8ToUtf16LeStringLiteral("SYSTEM\\CurrentControlSet\\Control\\CI\\Policy");
    const name = std.unicode.utf8ToUtf16LeStringLiteral("VerifiedAndReputablePolicyState");
    if (RegGetValueW(windows.HKEY_LOCAL_MACHINE, key, name, RRF_RT_REG_DWORD, null, &value, &size) != 0) return smartAppControlFrom(null);
    return smartAppControlFrom(value);
}

/// What `VerifiedAndReputablePolicyState` means.
fn smartAppControlFrom(value: ?DWORD) SmartAppControl {
    return switch (value orelse return .off) {
        1 => .on,
        2 => .evaluation,
        else => .off,
    };
}

/// Whether Windows is set to dark for apps (Settings, Personalization, Colors). Light when
/// it can't be read, as Windows itself starts.
pub fn appsUseDark() bool {
    var value: DWORD = 1;
    var size: DWORD = @sizeOf(DWORD);
    const key = std.unicode.utf8ToUtf16LeStringLiteral("Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize");
    const name = std.unicode.utf8ToUtf16LeStringLiteral("AppsUseLightTheme");
    if (RegGetValueW(windows.HKEY_CURRENT_USER, key, name, RRF_RT_REG_DWORD, null, &value, &size) != 0) return false;
    return value == 0;
}

/// The full path Windows keeps for `folder`, however it was typed: its real letter case,
/// links followed, no `.` or `..`, and no `\\?\` in front. `error.FileNotFound` when it
/// isn't there.
pub fn finalPath(allocator: std.mem.Allocator, folder: []const u8) ![]const u8 {
    const folder_w = try wide(allocator, folder);
    defer allocator.free(folder_w);
    const handle = CreateFileW(folder_w, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
    if (handle == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND, .INVALID_NAME, .BAD_NETPATH => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        else => error.Unexpected,
    };
    defer windows.CloseHandle(handle);
    // The length first, then the path; it counts the closing 0 only the first time.
    const needed = GetFinalPathNameByHandleW(handle, null, 0, VOLUME_NAME_DOS);
    if (needed == 0) return error.Unexpected;
    const buffer = try allocator.alloc(u16, needed);
    defer allocator.free(buffer);
    const len = GetFinalPathNameByHandleW(handle, buffer.ptr, needed, VOLUME_NAME_DOS);
    if (len == 0 or len >= needed) return error.Unexpected;
    var path = buffer[0..len];
    const unc = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\UNC\\");
    const long = std.unicode.utf8ToUtf16LeStringLiteral("\\\\?\\");
    if (std.mem.startsWith(u16, path, unc)) {
        // `\\?\UNC\server\share` is `\\server\share`.
        path = path[unc.len - 2 ..];
        path[0] = '\\';
    } else if (std.mem.startsWith(u16, path, long)) {
        path = path[long.len..];
    }
    return std.unicode.wtf16LeToWtf8Alloc(allocator, path);
}

extern "version" fn GetFileVersionInfoSizeW(name: [*:0]const u16, handle: ?*u32) callconv(.winapi) u32;
extern "version" fn GetFileVersionInfoW(name: [*:0]const u16, handle: u32, len: u32, data: [*]u8) callconv(.winapi) windows.BOOL;
extern "version" fn VerQueryValueW(block: [*]const u8, sub: [*:0]const u16, buffer: *?*anyopaque, len: *u32) callconv(.winapi) windows.BOOL;

/// The start of VS_FIXEDFILEINFO, up to the product version.
const FixedVersion = extern struct { signature: u32, struc_version: u32, file_ms: u32, file_ls: u32, product_ms: u32, product_ls: u32 };

/// The program file's product version, as `major.minor.patch` (the fourth number left out).
/// `error.NoVersion` when the file has none, or can't be read.
pub fn fileVersion(allocator: std.mem.Allocator, path: []const u8) ![]const u8 {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    const size = GetFileVersionInfoSizeW(path_w, null);
    if (size == 0) return error.NoVersion;
    const block = try allocator.alignedAlloc(u8, .@"4", size);
    defer allocator.free(block);
    if (!GetFileVersionInfoW(path_w, 0, size, block.ptr).toBool()) return error.NoVersion;
    var value: ?*anyopaque = null;
    var len: u32 = 0;
    if (!VerQueryValueW(block.ptr, std.unicode.utf8ToUtf16LeStringLiteral("\\"), &value, &len).toBool()) return error.NoVersion;
    if (value == null or len < @sizeOf(FixedVersion)) return error.NoVersion;
    const fixed: *const FixedVersion = @ptrCast(@alignCast(value.?));
    if (fixed.signature != 0xFEEF04BD) return error.NoVersion;
    return std.fmt.allocPrint(allocator, "{d}.{d}.{d}", .{ fixed.product_ms >> 16, fixed.product_ms & 0xFFFF, fixed.product_ls >> 16 });
}

/// The process IDs of the programs that have the file at `path` open. The file is opened for its
/// attributes only, so asking never gets in the way of a program opening it. `error.FileNotFound`
/// when it isn't there.
pub fn fileUsers(allocator: std.mem.Allocator, path: []const u8) ![]u32 {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    const handle = CreateFileW(path_w, FILE_READ_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, 0, null);
    if (handle == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND, .INVALID_NAME, .BAD_NETPATH => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        else => error.Unexpected,
    };
    defer windows.CloseHandle(handle);
    // A count of 4 bytes, padding to 8, then that many IDs of a pointer's size.
    var size: usize = 256;
    while (true) : (size *= 2) {
        const buffer = try allocator.alignedAlloc(u8, .of(usize), size);
        defer allocator.free(buffer);
        var status: windows.IO_STATUS_BLOCK = undefined;
        switch (windows.ntdll.NtQueryInformationFile(handle, &status, buffer.ptr, @intCast(size), .ProcessIdsUsingFile)) {
            .SUCCESS => {},
            .INFO_LENGTH_MISMATCH, .BUFFER_OVERFLOW => continue,
            else => return error.Unexpected,
        }
        const count = std.mem.readInt(u32, buffer[0..4], .little);
        if (8 + count * @sizeOf(usize) > size) return error.Unexpected;
        const users = try allocator.alloc(u32, count);
        for (users, 0..) |*user, index| {
            user.* = @intCast(std.mem.readInt(usize, buffer[8 + index * @sizeOf(usize) ..][0..@sizeOf(usize)], .little));
        }
        return users;
    }
}

/// Starts OLE on this thread, which a drag and WebView2 both need. Call it once on the
/// window's thread. Already started counts as started.
pub fn initOle() error{Unexpected}!void {
    const hr = OleInitialize(null);
    if (hr != S_OK and hr != S_FALSE) return error.Unexpected;
}

pub const Dropped = enum { copied, linked, nothing };

/// Drags `folder` out of the window with the shell, as File Explorer would: it can be
/// dropped to copy or to link, never to move. Call it on the window's thread while the
/// mouse button is still down. `error.FileNotFound` when `folder` isn't there.
pub fn dragOut(allocator: std.mem.Allocator, window: *anyopaque, folder: []const u8) !Dropped {
    const folder_w = try wide(allocator, folder);
    defer allocator.free(folder_w);
    var item: ?*anyopaque = null;
    const found = SHCreateItemFromParsingName(folder_w, null, &IID_IShellItem, &item);
    if (found == HRESULT_FILE_NOT_FOUND or found == HRESULT_PATH_NOT_FOUND) return error.FileNotFound;
    if (found < 0 or item == null) return error.Unexpected;
    const shell_item = item.?;
    defer _ = comSlot(*const fn (*anyopaque) callconv(.winapi) u32, shell_item, 2)(shell_item);
    var data: ?*anyopaque = null;
    const bound = comSlot(*const fn (*anyopaque, ?*anyopaque, *const windows.GUID, *const windows.GUID, *?*anyopaque) callconv(.winapi) i32, shell_item, 3)(shell_item, null, &BHID_DataObject, &IID_IDataObject, &data);
    if (bound < 0 or data == null) return error.Unexpected;
    const data_object = data.?;
    defer _ = comSlot(*const fn (*anyopaque) callconv(.winapi) u32, data_object, 2)(data_object);
    var effect: DWORD = 0;
    const result = SHDoDragDrop(window, data_object, null, DROPEFFECT_COPY | DROPEFFECT_LINK, &effect);
    if (result != DRAGDROP_S_DROP) return .nothing;
    return switch (effect) {
        DROPEFFECT_COPY => .copied,
        DROPEFFECT_LINK => .linked,
        else => .nothing,
    };
}

/// A "files of type" line for the picker: `name` is shown, `pattern` is matched ("*.zip;*.tar.zst").
pub const Filter = struct { name: []const u8, pattern: []const u8 };

/// `text` as UTF-8, allocated with `allocator`; what Windows hands back (a picked path) is
/// converted without changing a character.
pub fn utf8FromWide(allocator: std.mem.Allocator, text: [*:0]const u16) ![]const u8 {
    return std.unicode.wtf16LeToWtf8Alloc(allocator, std.mem.sliceTo(text, 0));
}

/// Windows' file or folder picker (`IFileOpenDialog`), owned by `owner`, shown until the player
/// picks or cancels. The path of the pick, or null when cancelled. `filter` is the file type
/// list for a file (ignored for a folder). Call it on the window's thread, after `initOle`;
/// Windows runs the window's messages while the picker is open. The COM objects are released
/// on every way out; the filter's UTF-16 copies live until the dialog is done.
pub fn pickPath(allocator: std.mem.Allocator, owner: *anyopaque, folder: bool, filter: ?Filter) !?[]const u8 {
    var made: ?*anyopaque = null;
    if (CoCreateInstance(&CLSID_FileOpenDialog, null, CLSCTX_INPROC_SERVER, &IID_IFileOpenDialog, &made) < 0 or made == null) return error.Unexpected;
    const dialog = made.?;
    defer release(dialog);

    // Slot numbers follow ShObjIdl_core.h: IUnknown 0-2, IModalWindow::Show 3, then IFileDialog:
    // SetFileTypes 4, SetOptions 9, GetOptions 10, GetResult 20.
    var options: DWORD = 0;
    if (comSlot(*const fn (*anyopaque, *DWORD) callconv(.winapi) HRESULT, dialog, 10)(dialog, &options) < 0) return error.Unexpected; // GetOptions
    options |= FOS_FORCEFILESYSTEM | FOS_PATHMUSTEXIST;
    options |= if (folder) FOS_PICKFOLDERS else FOS_FILEMUSTEXIST;
    if (comSlot(*const fn (*anyopaque, DWORD) callconv(.winapi) HRESULT, dialog, 9)(dialog, options) < 0) return error.Unexpected; // SetOptions

    // The picker reads these until Show returns, so they are freed after it.
    var name_w: ?[:0]u16 = null;
    var pattern_w: ?[:0]u16 = null;
    defer if (name_w) |text| allocator.free(text);
    defer if (pattern_w) |text| allocator.free(text);
    if (!folder) {
        if (filter) |kinds| {
            name_w = try wide(allocator, kinds.name);
            pattern_w = try wide(allocator, kinds.pattern);
            const spec: COMDLG_FILTERSPEC = .{ .name = name_w.?.ptr, .spec = pattern_w.?.ptr };
            if (comSlot(*const fn (*anyopaque, u32, *const COMDLG_FILTERSPEC) callconv(.winapi) HRESULT, dialog, 4)(dialog, 1, &spec) < 0) return error.Unexpected; // SetFileTypes
        }
    }

    const shown = comSlot(*const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT, dialog, 3)(dialog, owner); // Show
    if (shown == HRESULT_CANCELLED) return null;
    if (shown < 0) return error.Unexpected;

    var picked: ?*anyopaque = null;
    if (comSlot(*const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT, dialog, 20)(dialog, &picked) < 0 or picked == null) return error.Unexpected; // GetResult
    const item = picked.?;
    defer release(item);
    var text: ?[*:0]u16 = null;
    // IShellItem: BindToHandler 3, GetParent 4, GetDisplayName 5.
    if (comSlot(*const fn (*anyopaque, u32, *?[*:0]u16) callconv(.winapi) HRESULT, item, 5)(item, SIGDN_FILESYSPATH, &text) < 0 or text == null) return error.Unexpected; // GetDisplayName
    defer CoTaskMemFree(text);
    return try utf8FromWide(allocator, text.?);
}

/// IUnknown::Release (slot 2).
fn release(object: *anyopaque) void {
    _ = comSlot(*const fn (*anyopaque) callconv(.winapi) u32, object, 2)(object);
}

/// Calls slot `index` of a COM object's method table, typed as `F`.
fn comSlot(comptime F: type, object: *anyopaque, index: usize) F {
    const table: [*]const *const anyopaque = @as(*const [*]const *const anyopaque, @ptrCast(@alignCast(object))).*;
    return @ptrCast(table[index]);
}

/// Starts a fresh copy of `exe` with no console, with `variable` set to `value` in this
/// process first so the copy can tell it was started that way (and why). It inherits the
/// environment and the working folder.
pub fn startWithoutConsole(allocator: std.mem.Allocator, exe: []const u8, variable: []const u8, value: []const u8) !void {
    const variable_w = try wide(allocator, variable);
    defer allocator.free(variable_w);
    const value_w = try wide(allocator, value);
    defer allocator.free(value_w);
    if (!SetEnvironmentVariableW(variable_w, value_w).toBool()) return error.Unexpected;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    try appendQuoted(allocator, &line, exe);
    const line_w = try wide(allocator, line.items);
    defer allocator.free(line_w);
    const exe_w = try wide(allocator, exe);
    defer allocator.free(exe_w);
    var startup = std.mem.zeroes(windows.STARTUPINFOW);
    startup.cb = @sizeOf(windows.STARTUPINFOW);
    var info: windows.PROCESS.INFORMATION = undefined;
    const flags: windows.CreateProcessFlags = .{ .detached_process = true, .create_unicode_environment = true };
    // A double-click lets this program bring its window to the front. This one ends
    // first, so the copy is allowed too; otherwise its window may open behind File Explorer.
    _ = AllowSetForegroundWindow(ASFW_ANY);
    if (!windows.kernel32.CreateProcessW(exe_w, line_w, null, null, .FALSE, flags, null, null, &startup, &info).toBool()) {
        return startFailure(windows.GetLastError());
    }
    windows.CloseHandle(info.hThread);
    windows.CloseHandle(info.hProcess);
}

/// Gives this program a console of its own.
pub fn newConsole() void {
    _ = AllocConsole();
}

/// Removes `variable` from this process's environment, so nothing it starts inherits it.
pub fn clearVariable(allocator: std.mem.Allocator, variable: []const u8) void {
    const variable_w = wide(allocator, variable) catch return;
    defer allocator.free(variable_w);
    _ = SetEnvironmentVariableW(variable_w, null);
}

/// `seconds` since 1970 as a calendar time in UTC. Times before 1970 count as 1970.
pub fn utcTime(seconds: i64) log.Time {
    const epoch: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@max(seconds, 0)) };
    const day = epoch.getEpochDay().calculateYearDay();
    const month_day = day.calculateMonthDay();
    const time = epoch.getDaySeconds();
    return .{
        .year = day.year,
        .month = month_day.month.numeric(),
        .day = month_day.day_index + 1,
        .hour = time.getHoursIntoDay(),
        .minute = time.getMinutesIntoHour(),
        .second = time.getSecondsIntoMinute(),
    };
}

/// `unix_seconds` in Windows' local time, using the time zone's rules for that date, so a
/// date in summer time gets summer time.
pub fn localTime(unix_seconds: i64) log.Time {
    const utc = utcTime(unix_seconds);
    const from: SYSTEMTIME = .{
        .wYear = utc.year,
        .wMonth = utc.month,
        .wDayOfWeek = 0,
        .wDay = utc.day,
        .wHour = utc.hour,
        .wMinute = utc.minute,
        .wSecond = utc.second,
        .wMilliseconds = 0,
    };
    var to: SYSTEMTIME = undefined;
    if (!SystemTimeToTzSpecificLocalTime(null, &from, &to).toBool()) return utc;
    return .{
        .year = to.wYear,
        .month = @intCast(to.wMonth),
        .day = @intCast(to.wDay),
        .hour = @intCast(to.wHour),
        .minute = @intCast(to.wMinute),
        .second = @intCast(to.wSecond),
    };
}

/// Sets the modified time of the folder at `path` to `unix_seconds` since 1970. The standard
/// library opens folders without the right to change their times, so this opens the folder
/// itself.
pub fn setFolderModified(allocator: std.mem.Allocator, path: []const u8, unix_seconds: i64) !void {
    // Windows counts 100-nanosecond ticks from 1601; a time it can't hold is not set.
    const since_1601 = std.math.add(i64, unix_seconds, seconds_from_1601_to_1970) catch return error.Unexpected;
    const ticks = std.math.cast(u64, std.math.mul(i64, since_1601, ticks_per_second) catch return error.Unexpected) orelse return error.Unexpected;
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    const folder = CreateFileW(path_w, FILE_WRITE_ATTRIBUTES, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, FILE_FLAG_BACKUP_SEMANTICS, null);
    if (folder == windows.INVALID_HANDLE_VALUE) return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        else => error.Unexpected,
    };
    defer windows.CloseHandle(folder);
    const modified: windows.FILETIME = .{ .dwLowDateTime = @truncate(ticks), .dwHighDateTime = @truncate(ticks >> 32) };
    if (!SetFileTime(folder, null, null, &modified).toBool()) return error.Unexpected;
}

/// Makes `new` a second name (a hard link) for the file at `existing`. Both must be on the same
/// NTFS drive: `error.NotSameDevice` otherwise, and `error.HardLinksUnsupported` on a drive
/// that can't hold them.
pub fn hardLink(allocator: std.mem.Allocator, existing: []const u8, new: []const u8) !void {
    const existing_w = try wide(allocator, existing);
    defer allocator.free(existing_w);
    const new_w = try wide(allocator, new);
    defer allocator.free(new_w);
    if (CreateHardLinkW(new_w, existing_w, null).toBool()) return;
    return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .ALREADY_EXISTS, .FILE_EXISTS => error.PathAlreadyExists,
        .NOT_SAME_DEVICE => error.NotSameDevice,
        .INVALID_FUNCTION, .NOT_SUPPORTED => error.HardLinksUnsupported,
        .SHARING_VIOLATION => error.FileBusy,
        else => error.Unexpected,
    };
}

/// Moves the file or folder at `from` to `to` on the same drive, as Windows' own move does: a read-only
/// file moves too, which Zig's rename refuses (the game's downloaded audio files are
/// read-only). `error.PathAlreadyExists` when `to` is there.
pub fn moveFile(allocator: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    const from_w = try wide(allocator, from);
    defer allocator.free(from_w);
    const to_w = try wide(allocator, to);
    defer allocator.free(to_w);
    if (MoveFileExW(from_w, to_w, 0).toBool()) return;
    return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .ALREADY_EXISTS, .FILE_EXISTS => error.PathAlreadyExists,
        .SHARING_VIOLATION => error.FileBusy,
        else => error.Unexpected,
    };
}

/// Whether the file at `path` is marked read-only, as the game's downloaded audio files are.
pub fn isReadOnly(allocator: std.mem.Allocator, path: []const u8) !bool {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    return try fileAttributes(path_w) & FILE_ATTRIBUTE_READONLY != 0;
}

/// Marks the file at `path` read-only, or not. Its other attributes stay.
pub fn setReadOnly(allocator: std.mem.Allocator, path: []const u8, on: bool) !void {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    const before = try fileAttributes(path_w);
    const after = if (on) before | FILE_ATTRIBUTE_READONLY else before & ~FILE_ATTRIBUTE_READONLY;
    if (after == before) return;
    // Windows writes "no attributes" as one of its own.
    if (!SetFileAttributesW(path_w, if (after == 0) FILE_ATTRIBUTE_NORMAL else after).toBool()) return attributesFailure();
}

/// When the file at `path` was last written, in whole seconds since 1970. It's never opened for
/// reading, so this works while a program has it for itself, and can't get in that program's way.
pub fn fileModified(allocator: std.mem.Allocator, path: []const u8) !i64 {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    var data: WIN32_FILE_ATTRIBUTE_DATA = undefined;
    if (!GetFileAttributesExW(path_w, GetFileExInfoStandard, &data).toBool()) return attributesFailure();
    const ticks: i64 = @bitCast(@as(u64, data.ftLastWriteTime.dwHighDateTime) << 32 | data.ftLastWriteTime.dwLowDateTime);
    return @divFloor(ticks, ticks_per_second) - seconds_from_1601_to_1970;
}

/// What the file at `path` holds, which must be less than `buffer` has room for. Other programs can
/// do anything with it meanwhile. It's tried once: `std.Io` would wait 4 s for a program that has
/// the file for itself.
pub fn readSmall(allocator: std.mem.Allocator, io: std.Io, path: []const u8, buffer: []u8) ![]u8 {
    const path_w = try wide(allocator, path);
    defer allocator.free(path_w);
    const handle = CreateFileW(path_w, GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE, null, OPEN_EXISTING, 0, null);
    if (handle == windows.INVALID_HANDLE_VALUE) return attributesFailure();
    const file: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    defer file.close(io);
    const len = try file.readPositionalAll(io, buffer, 0);
    return if (len == buffer.len) error.FileTooBig else buffer[0..len];
}

fn fileAttributes(path: [:0]const u16) !DWORD {
    const attributes = GetFileAttributesW(path);
    return if (attributes == INVALID_FILE_ATTRIBUTES) attributesFailure() else attributes;
}

fn attributesFailure() error{ FileNotFound, AccessDenied, FileBusy, Unexpected } {
    return switch (windows.GetLastError()) {
        .FILE_NOT_FOUND, .PATH_NOT_FOUND => error.FileNotFound,
        .ACCESS_DENIED => error.AccessDenied,
        .SHARING_VIOLATION => error.FileBusy,
        else => error.Unexpected,
    };
}

/// The string `value` (REG_SZ or REG_EXPAND_SZ, not expanded) of `HKEY_CURRENT_USER\<key>`
/// and of every key under it, at any depth. A key that isn't there gives nothing.
pub fn registryStrings(allocator: std.mem.Allocator, key: []const u8, value: []const u8) ![]const []const u8 {
    var found: std.ArrayList([]const u8) = .empty;
    try collectStrings(allocator, windows.HKEY_CURRENT_USER, try wide(allocator, key), try wide(allocator, value), &found, 0);
    return found.items;
}

fn collectStrings(allocator: std.mem.Allocator, parent: windows.HKEY, sub_key: [:0]const u16, value: [:0]const u16, found: *std.ArrayList([]const u8), depth: usize) !void {
    if (depth > 8) return;
    var key: windows.HKEY = undefined;
    if (RegOpenKeyExW(parent, sub_key, 0, KEY_READ, &key) != 0) return;
    defer _ = RegCloseKey(key);
    var kind: DWORD = 0;
    var size: DWORD = 0;
    if (RegQueryValueExW(key, value, null, &kind, null, &size) == 0 and (kind == REG_SZ or kind == REG_EXPAND_SZ) and size >= 2) {
        const buffer = try allocator.alloc(u16, size / 2);
        var got: DWORD = size;
        if (RegQueryValueExW(key, value, null, &kind, @ptrCast(buffer.ptr), &got) == 0) {
            var len: usize = @min(got / 2, buffer.len);
            while (len > 0 and buffer[len - 1] == 0) len -= 1;
            try found.append(allocator, try std.unicode.wtf16LeToWtf8Alloc(allocator, buffer[0..len]));
        }
    }
    var name: [256:0]u16 = undefined;
    var index: DWORD = 0;
    while (true) : (index += 1) {
        var name_len: DWORD = name.len;
        if (RegEnumKeyExW(key, index, &name, &name_len, null, null, null, null) != 0) break;
        name[name_len] = 0;
        try collectStrings(allocator, key, name[0..name_len :0], value, found, depth + 1);
    }
}

/// The letters of the drives Windows has, such as "CD".
pub fn driveLetters(allocator: std.mem.Allocator) ![]const u8 {
    const mask = GetLogicalDrives();
    var letters: std.ArrayList(u8) = .empty;
    for (0..26) |bit| {
        if (mask & (@as(DWORD, 1) << @intCast(bit)) != 0) try letters.append(allocator, 'A' + @as(u8, @intCast(bit)));
    }
    return letters.items;
}

const KEY_READ: DWORD = 0x20019;
const REG_SZ: DWORD = 1;
const REG_EXPAND_SZ: DWORD = 2;
const RRF_RT_REG_DWORD: DWORD = 0x10;
const FILE_READ_ATTRIBUTES: DWORD = 0x0080;
const VOLUME_NAME_DOS: DWORD = 0x0;
const GMEM_MOVEABLE: u32 = 0x0002;
const CF_UNICODETEXT: u32 = 13;

const TH32CS_SNAPPROCESS: DWORD = 0x2;
const AF_INET: u32 = 2;
const TCP_TABLE_OWNER_PID_LISTENER: c_int = 3;
const UDP_TABLE_OWNER_PID: c_int = 1;
const SYNCHRONIZE: DWORD = 0x0010_0000;
const EVENT_MODIFY_STATE: DWORD = 0x0002;
const PROCESS_TERMINATE: DWORD = 0x0001;
const PROCESS_QUERY_LIMITED_INFORMATION: DWORD = 0x1000;
const WAIT_OBJECT_0: DWORD = 0;
const JobObjectExtendedLimitInformation: c_int = 9;
const JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE: DWORD = 0x2000;
const CTRL_C_EVENT: DWORD = 0;
const ENABLE_VIRTUAL_TERMINAL_PROCESSING: DWORD = 0x0004;
const ENABLE_QUICK_EDIT_MODE: DWORD = 0x0040;
const ENABLE_EXTENDED_FLAGS: DWORD = 0x0080;
const KEY_EVENT: u16 = 0x0001;
const SEE_MASK_NOASYNC: u32 = 0x0000_0100;
const SEE_MASK_FLAG_NO_UI: u32 = 0x0000_0400;
const SW_SHOWNORMAL: c_int = 1;
const FILE_WRITE_ATTRIBUTES: DWORD = 0x0100;
const GENERIC_READ: DWORD = 0x80000000;
const FILE_SHARE_READ: DWORD = 0x1;
const FILE_SHARE_WRITE: DWORD = 0x2;
const FILE_SHARE_DELETE: DWORD = 0x4;
const OPEN_EXISTING: DWORD = 3;
const FILE_FLAG_BACKUP_SEMANTICS: DWORD = 0x0200_0000;
const FILE_ATTRIBUTE_READONLY: DWORD = 0x1;
const FILE_ATTRIBUTE_NORMAL: DWORD = 0x80;
const INVALID_FILE_ATTRIBUTES: DWORD = 0xffff_ffff;
const GetFileExInfoStandard: c_int = 0;
const HRESULT = i32;
const S_OK: HRESULT = 0;
const S_FALSE: HRESULT = 1;
const HRESULT_FILE_NOT_FOUND: HRESULT = @bitCast(@as(u32, 0x80070002));
const HRESULT_PATH_NOT_FOUND: HRESULT = @bitCast(@as(u32, 0x80070003));
const DRAGDROP_S_DROP: HRESULT = 0x00040100;
const DROPEFFECT_COPY: DWORD = 1;
const DROPEFFECT_LINK: DWORD = 4;
const CLSID_FileOpenDialog = windows.GUID.parse("{DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7}");
const IID_IFileOpenDialog = windows.GUID.parse("{D57C7288-D4AD-4768-BE02-9D969532D960}");
const CLSCTX_INPROC_SERVER: DWORD = 0x1;
const FOS_PICKFOLDERS: DWORD = 0x20;
const FOS_FORCEFILESYSTEM: DWORD = 0x40;
const FOS_PATHMUSTEXIST: DWORD = 0x800;
const FOS_FILEMUSTEXIST: DWORD = 0x1000;
const SIGDN_FILESYSPATH: u32 = 0x80058000;
/// HRESULT_FROM_WIN32(ERROR_CANCELLED): the player closed the picker.
const HRESULT_CANCELLED: HRESULT = @bitCast(@as(u32, 0x800704C7));
const COMDLG_FILTERSPEC = extern struct { name: [*:0]const u16, spec: [*:0]const u16 };
const IID_IShellItem = windows.GUID.parse("{43826D1E-E718-42EE-BC55-A1E261C37BFE}");
const BHID_DataObject = windows.GUID.parse("{B8C0BD9F-ED24-455C-83E6-D5390C4FE8C4}");
const IID_IDataObject = windows.GUID.parse("{0000010E-0000-0000-C000-000000000046}");
const seconds_from_1601_to_1970: i64 = 11_644_473_600;
const ticks_per_second: i64 = 10_000_000;

const SYSTEMTIME = extern struct {
    wYear: u16,
    wMonth: u16,
    wDayOfWeek: u16,
    wDay: u16,
    wHour: u16,
    wMinute: u16,
    wSecond: u16,
    wMilliseconds: u16,
};

const WIN32_FILE_ATTRIBUTE_DATA = extern struct {
    dwFileAttributes: DWORD,
    ftCreationTime: windows.FILETIME,
    ftLastAccessTime: windows.FILETIME,
    ftLastWriteTime: windows.FILETIME,
    nFileSizeHigh: DWORD,
    nFileSizeLow: DWORD,
};

const PROCESSENTRY32W = extern struct {
    dwSize: DWORD,
    cntUsage: DWORD,
    th32ProcessID: DWORD,
    th32DefaultHeapID: usize,
    th32ModuleID: DWORD,
    cntThreads: DWORD,
    th32ParentProcessID: DWORD,
    pcPriClassBase: i32,
    dwFlags: DWORD,
    szExeFile: [260]WCHAR,
};

const JOBOBJECT_BASIC_LIMIT_INFORMATION = extern struct {
    PerProcessUserTimeLimit: i64,
    PerJobUserTimeLimit: i64,
    LimitFlags: DWORD,
    MinimumWorkingSetSize: usize,
    MaximumWorkingSetSize: usize,
    ActiveProcessLimit: DWORD,
    Affinity: usize,
    PriorityClass: DWORD,
    SchedulingClass: DWORD,
};

const JOBOBJECT_EXTENDED_LIMIT_INFORMATION = extern struct {
    BasicLimitInformation: JOBOBJECT_BASIC_LIMIT_INFORMATION,
    IoInfo: [6]u64,
    ProcessMemoryLimit: usize,
    JobMemoryLimit: usize,
    PeakProcessMemoryUsed: usize,
    PeakJobMemoryUsed: usize,
};

const KEY_EVENT_RECORD = extern struct {
    bKeyDown: BOOL,
    wRepeatCount: u16,
    wVirtualKeyCode: u16,
    wVirtualScanCode: u16,
    uChar: WCHAR,
    dwControlKeyState: DWORD,
};

const INPUT_RECORD = extern struct {
    EventType: u16,
    Event: extern union {
        KeyEvent: KEY_EVENT_RECORD,
        padding: [16]u8,
    },
};

const SHELLEXECUTEINFOW = extern struct {
    cbSize: DWORD,
    fMask: u32,
    hwnd: ?windows.HWND,
    lpVerb: ?windows.LPCWSTR,
    lpFile: ?windows.LPCWSTR,
    lpParameters: ?windows.LPCWSTR,
    lpDirectory: ?windows.LPCWSTR,
    nShow: c_int,
    hInstApp: ?windows.HINSTANCE,
    lpIDList: ?*anyopaque,
    lpClass: ?windows.LPCWSTR,
    hkeyClass: ?windows.HKEY,
    dwHotKey: DWORD,
    hIconOrMonitor: ?HANDLE,
    hProcess: ?HANDLE,
};

extern "kernel32" fn GetCurrentProcessId() callconv(.winapi) DWORD;
extern "kernel32" fn CreateToolhelp32Snapshot(flags: DWORD, pid: DWORD) callconv(.winapi) HANDLE;
extern "kernel32" fn Process32FirstW(snapshot: HANDLE, entry: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn Process32NextW(snapshot: HANDLE, entry: *PROCESSENTRY32W) callconv(.winapi) BOOL;
extern "kernel32" fn CreateEventW(attributes: ?*anyopaque, manual_reset: BOOL, initial_state: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn OpenEventW(access: DWORD, inherit: BOOL, name: [*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetEvent(event: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn ResetEvent(event: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn CreateMutexW(attributes: ?*anyopaque, initial_owner: BOOL, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetLastError(code: DWORD) callconv(.winapi) void;
extern "kernel32" fn OpenProcess(access: DWORD, inherit: BOOL, pid: DWORD) callconv(.winapi) ?HANDLE;
extern "kernel32" fn GetExitCodeProcess(process: HANDLE, code: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn TerminateProcess(process: HANDLE, code: u32) callconv(.winapi) BOOL;
extern "kernel32" fn WaitForSingleObject(object: HANDLE, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn WaitForMultipleObjects(count: DWORD, objects: [*]const HANDLE, wait_all: BOOL, ms: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?HANDLE;
extern "kernel32" fn SetInformationJobObject(job: HANDLE, class: c_int, info: *anyopaque, size: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn AssignProcessToJobObject(job: HANDLE, process: HANDLE) callconv(.winapi) BOOL;
extern "kernel32" fn Sleep(ms: DWORD) callconv(.winapi) void;
extern "kernel32" fn SetConsoleCtrlHandler(handler: ?*const fn (DWORD) callconv(.winapi) BOOL, add: BOOL) callconv(.winapi) BOOL;
extern "kernel32" fn GenerateConsoleCtrlEvent(event: DWORD, group: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetNumberOfConsoleInputEvents(input: HANDLE, count: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn ReadConsoleInputW(input: HANDLE, records: *INPUT_RECORD, length: DWORD, read: *DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CreateFileW(name: [*:0]const u16, access: DWORD, share: DWORD, security: ?*anyopaque, disposition: DWORD, flags: DWORD, template: ?HANDLE) callconv(.winapi) HANDLE;
extern "kernel32" fn GetLogicalDrives() callconv(.winapi) DWORD;
extern "kernel32" fn GetEnvironmentVariableW(name: [*:0]const u16, buffer: ?[*]u16, size: DWORD) callconv(.winapi) DWORD;
extern "kernel32" fn SearchPathW(path: ?[*:0]const u16, file: [*:0]const u16, extension: ?[*:0]const u16, size: DWORD, buffer: ?[*]u16, file_part: ?*?[*]u16) callconv(.winapi) DWORD;
extern "advapi32" fn RegOpenKeyExW(key: windows.HKEY, sub_key: [*:0]const u16, options: DWORD, sam: DWORD, result: *windows.HKEY) callconv(.winapi) i32;
extern "advapi32" fn RegQueryValueExW(key: windows.HKEY, value: [*:0]const u16, reserved: ?*DWORD, kind: ?*DWORD, data: ?[*]u8, size: ?*DWORD) callconv(.winapi) i32;
extern "advapi32" fn RegEnumKeyExW(key: windows.HKEY, index: DWORD, name: [*]u16, name_len: *DWORD, reserved: ?*DWORD, class: ?[*]u16, class_len: ?*DWORD, last_write: ?*windows.FILETIME) callconv(.winapi) i32;
extern "advapi32" fn RegCloseKey(key: windows.HKEY) callconv(.winapi) i32;
extern "kernel32" fn MoveFileExW(existing: [*:0]const u16, new: [*:0]const u16, flags: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn GetFileAttributesW(name: [*:0]const u16) callconv(.winapi) DWORD;
extern "kernel32" fn GetFileAttributesExW(name: [*:0]const u16, level: c_int, data: *WIN32_FILE_ATTRIBUTE_DATA) callconv(.winapi) BOOL;
extern "kernel32" fn SetFileAttributesW(name: [*:0]const u16, attributes: DWORD) callconv(.winapi) BOOL;
extern "kernel32" fn CreateHardLinkW(new: [*:0]const u16, existing: [*:0]const u16, security: ?*anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn SetFileTime(file: HANDLE, created: ?*const windows.FILETIME, accessed: ?*const windows.FILETIME, modified: ?*const windows.FILETIME) callconv(.winapi) BOOL;
extern "kernel32" fn SystemTimeToTzSpecificLocalTime(zone: ?*anyopaque, utc: *const SYSTEMTIME, local: *SYSTEMTIME) callconv(.winapi) BOOL;
extern "iphlpapi" fn GetExtendedTcpTable(table: ?*anyopaque, size: *DWORD, sort: BOOL, family: u32, class: c_int, reserved: u32) callconv(.winapi) DWORD;
extern "iphlpapi" fn GetExtendedUdpTable(table: ?*anyopaque, size: *DWORD, sort: BOOL, family: u32, class: c_int, reserved: u32) callconv(.winapi) DWORD;
extern "shell32" fn ShellExecuteExW(info: *SHELLEXECUTEINFOW) callconv(.winapi) BOOL;
extern "shell32" fn SHCreateItemFromParsingName(path: [*:0]const u16, bind_context: ?*anyopaque, iid: *const windows.GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
extern "shell32" fn SHDoDragDrop(window: ?*anyopaque, data: *anyopaque, source: ?*anyopaque, allowed: DWORD, effect: *DWORD) callconv(.winapi) HRESULT;
extern "ole32" fn CoCreateInstance(class: *const windows.GUID, outer: ?*anyopaque, context: DWORD, iid: *const windows.GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn CoTaskMemFree(memory: ?*anyopaque) callconv(.winapi) void;
extern "ole32" fn OleInitialize(reserved: ?*anyopaque) callconv(.winapi) HRESULT;
extern "kernel32" fn SetEnvironmentVariableW(name: [*:0]const u16, value: ?[*:0]const u16) callconv(.winapi) BOOL;
extern "kernel32" fn AllocConsole() callconv(.winapi) BOOL;
extern "user32" fn AllowSetForegroundWindow(process: DWORD) callconv(.winapi) BOOL;
/// `AllowSetForegroundWindow`'s "any process".
const ASFW_ANY: DWORD = 0xFFFF_FFFF;
extern "kernel32" fn GetFinalPathNameByHandleW(file: HANDLE, path: ?[*]u16, size: DWORD, flags: DWORD) callconv(.winapi) DWORD;
extern "advapi32" fn RegGetValueW(key: windows.HKEY, sub_key: ?[*:0]const u16, value: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: ?*u32) callconv(.winapi) i32;
extern "user32" fn OpenClipboard(owner: ?*anyopaque) callconv(.winapi) BOOL;
extern "user32" fn CloseClipboard() callconv(.winapi) BOOL;
extern "user32" fn EmptyClipboard() callconv(.winapi) BOOL;
extern "user32" fn SetClipboardData(format: u32, memory: ?*anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalAlloc(flags: u32, bytes: usize) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalLock(memory: *anyopaque) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalUnlock(memory: *anyopaque) callconv(.winapi) BOOL;
extern "kernel32" fn GlobalFree(memory: *anyopaque) callconv(.winapi) ?*anyopaque;

test "the process list includes this program" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const list = try processes(arena.allocator());
    const me = find(list, GetCurrentProcessId()).?;
    try std.testing.expect(std.ascii.endsWithIgnoreCase(me.name, ".exe"));
    try std.testing.expect(isRunning(list, me.pid, me.name));
    try std.testing.expect(!isRunning(list, me.pid, "ZenlessZoneZeroBeta.exe"));
}

test "the program using a port is found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    try std.testing.expectEqual(@as(?u32, GetCurrentProcessId()), try portUser(allocator, .tcp, server.socket.address.getPort()));
    const socket = try any_port.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer socket.close(io);
    try std.testing.expectEqual(@as(?u32, GetCurrentProcessId()), try portUser(allocator, .udp, socket.address.getPort()));
}

test "port tables are read row by row" {
    // Two TCP rows: port 80 (0x0050, stored as 0x5000) by 7, port 12401 (0x3071) by 42.
    const tcp = [_]u32{ 2, 2, 0x0100007f, 0x5000, 0, 0, 7, 2, 0x0100007f, 0x7130, 0, 0, 42 };
    try std.testing.expectEqual(@as(?u32, 42), findPortUser(.tcp, &tcp, 12401));
    try std.testing.expectEqual(@as(?u32, null), findPortUser(.tcp, &tcp, 20100));
    const udp = [_]u32{ 1, 0x0100007f, 0x1d50, 99 };
    try std.testing.expectEqual(@as(?u32, 99), findPortUser(.udp, &udp, 20509));
    // A count larger than the table holds is cut to what's there.
    const short = [_]u32{ 5, 0x0100007f, 0x1d50, 99 };
    try std.testing.expectEqual(@as(?u32, 99), findPortUser(.udp, &short, 20509));
}

test "named events can be signalled by name" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const name = try std.fmt.allocPrint(allocator, "Local\\ZZZPSTools-test-{d}", .{GetCurrentProcessId()});
    try std.testing.expect(!try signalEvent(allocator, name));
    const event = try createEvent(allocator, name);
    defer close(event);
    try std.testing.expect(!wait(event, 0));
    try std.testing.expect(try signalEvent(allocator, name));
    try std.testing.expect(wait(event, 0));
}

test "an event made again in the same process starts unsignalled" {
    // The window runs the servers more than once in one process, so the stop event named after
    // its process ID is made again while the last session's signalled one is still open.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const name = try std.fmt.allocPrint(allocator, "Local\\ZZZPSTools-test-again-{d}", .{GetCurrentProcessId()});
    const first = try createEvent(allocator, name);
    defer close(first);
    try std.testing.expect(try signalEvent(allocator, name));
    try std.testing.expect(wait(first, 0));
    const again = try createEvent(allocator, name);
    defer close(again);
    try std.testing.expect(!wait(again, 0));
}

test "a named mutex tells a second copy it isn't the first, until the first lets it go" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const name = try std.fmt.allocPrint(allocator, "Local\\ZZZPSTools-test-mutex-{d}", .{GetCurrentProcessId()});
    const first = try namedMutex(allocator, name);
    try std.testing.expect(!first.already);
    const second = try namedMutex(allocator, name);
    try std.testing.expect(second.already);
    close(second.handle);
    close(first.handle);
    // Let go: the next one is first again.
    const third = try namedMutex(allocator, name);
    defer close(third.handle);
    try std.testing.expect(!third.already);
}

test "command lines quote what needs quoting" {
    const allocator = std.testing.allocator;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(allocator);
    for ([_][]const u8{ "C:\\ZZZPSTools\\ZZZPSTools.exe", "C:\\Games\\ZZZ 3.3.4\\", "say \"hi\"", "" }) |arg| {
        try appendQuoted(allocator, &line, arg);
        try line.append(allocator, ' ');
    }
    try std.testing.expectEqualStrings("C:\\ZZZPSTools\\ZZZPSTools.exe \"C:\\Games\\ZZZ 3.3.4\\\\\" \"say \\\"hi\\\"\" \"\" ", line.items);
}

test "a program started in a console with no window runs, and its exit code is read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const started = try startInConsole(allocator, &.{ "C:\\Windows\\System32\\cmd.exe", "/c", "exit 5" }, "C:\\Windows", .hidden, "ZZZPSTools: test");
    defer close(started.handle);
    try std.testing.expect(wait(started.handle, 10_000));
    try std.testing.expectEqual(@as(?u32, 5), exitCode(started.handle));
    try std.testing.expectError(error.FileNotFound, startInConsole(allocator, &.{"C:\\Windows\\no-such-program.exe"}, "C:\\Windows", .hidden, "x"));
}

test "a program antivirus blocks counts as missing, so the antivirus advice is shown" {
    try std.testing.expectEqual(error.FileNotFound, startFailure(.VIRUS_INFECTED));
    try std.testing.expectEqual(error.FileNotFound, startFailure(.VIRUS_DELETED));
    try std.testing.expectEqual(error.FileNotFound, startFailure(.PATH_NOT_FOUND));
    try std.testing.expectEqual(error.AccessDenied, startFailure(.ACCESS_DENIED));
    try std.testing.expectEqual(error.Unexpected, startFailure(.NOT_ENOUGH_MEMORY));
}

test "QuickEdit is turned off, and the flag that makes that count is set" {
    // 0x1F7 is a console's usual input mode, QuickEdit (0x40) included.
    try std.testing.expectEqual(@as(DWORD, 0x1B7), withoutQuickEdit(0x1F7));
    try std.testing.expectEqual(@as(DWORD, 0x087), withoutQuickEdit(0x007));
}

test "every Windows call here compiles, even before something uses it" {
    std.testing.refAllDecls(@This());
}

test "a folder's modified time can be set, and local time is a whole quarter-hour off UTC" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "battle");
    try setFolderModified(allocator, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "battle" }), 1_700_000_000);
    var folder = try tmp.dir.openDir(io, "battle", .{});
    defer folder.close(io);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), (try folder.stat(io)).mtime.toSeconds());
    try std.testing.expectError(error.FileNotFound, setFolderModified(allocator, try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "no such folder" }), 1_700_000_000));

    // The calendar for seconds since 1970, in UTC.
    try std.testing.expectEqual(log.Time{ .year = 1970, .month = 1, .day = 1 }, utcTime(0));
    try std.testing.expectEqual(log.Time{ .year = 2026, .month = 10, .day = 22, .hour = 18, .minute = 45, .second = 10 }, utcTime(1_792_694_710));

    // Local time is UTC shifted by some multiple of 15 minutes, 14 hours at most either way.
    const moment: i64 = 1_792_694_710;
    const local = localTime(moment);
    const shifted = for (0..113) |step| {
        const offset = (@as(i64, @intCast(step)) - 56) * 15 * 60;
        if (std.meta.eql(utcTime(moment + offset), local)) break true;
    } else false;
    try std.testing.expect(shifted);
}

test "struct sizes match Windows" {
    try std.testing.expectEqual(@as(usize, 568), @sizeOf(PROCESSENTRY32W));
    try std.testing.expectEqual(@as(usize, 144), @sizeOf(JOBOBJECT_EXTENDED_LIMIT_INFORMATION));
    try std.testing.expectEqual(@as(usize, 20), @sizeOf(INPUT_RECORD));
    try std.testing.expectEqual(@as(usize, 112), @sizeOf(SHELLEXECUTEINFOW));
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(SYSTEMTIME));
    try std.testing.expectEqual(@as(usize, 36), @sizeOf(WIN32_FILE_ATTRIBUTE_DATA));
}

test "a folder's final path is the same however it's typed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "Tools ü", .default_dir);
    const typed = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "Tools ü" });
    const final = try finalPath(a, typed);
    try std.testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "Tools ü", a), final);
    try std.testing.expect(std.fs.path.isAbsolute(final));
    try std.testing.expect(!std.mem.startsWith(u8, final, "\\\\?\\"));
    try std.testing.expect(std.mem.endsWith(u8, final, "\\Tools ü"));
    // Other letter case, a trailing backslash, a detour through `..`: the same folder.
    const other = try std.fs.path.join(a, &.{ ".zig-cache", "TMP", "..", "tmp", &tmp.sub_path, "TOOLS Ü\\" });
    try std.testing.expectEqualStrings(final, try finalPath(a, other));
    const gone = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "no such folder" });
    try std.testing.expectError(error.FileNotFound, finalPath(a, gone));
}

test "who has a file open, without opening it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "audio.pck", .data = "sound" });
    const path = try tmp.dir.realPathFileAlloc(io, "audio.pck", a);
    try std.testing.expectEqual(@as(usize, 0), (try fileUsers(a, path)).len);
    // Shares nothing: opening it to read would fail, and asking who has it must not.
    const testing = @import("testing.zig");
    const held = try testing.holdOpen(a, path);
    defer testing.release(held);
    try std.testing.expect(std.mem.indexOfScalar(u32, try fileUsers(a, path), currentPid()) != null);
    const missing = try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, "no such file.pck" });
    try std.testing.expectError(error.FileNotFound, fileUsers(a, missing));
}

test "read-only goes on and off, and a file's other marks stay" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(io, "audio.pck", .{ .read = true });
    defer file.close(io);
    try hide(io, file);
    const path = try tmp.dir.realPathFileAlloc(io, "audio.pck", a);
    try std.testing.expect(!try isReadOnly(a, path));
    try setReadOnly(a, path, true);
    try std.testing.expect(try isReadOnly(a, path));
    try std.testing.expect(isHidden(file));
    try setReadOnly(a, path, false);
    try std.testing.expect(!try isReadOnly(a, path));
    try std.testing.expect(isHidden(file));
    const missing = try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, "no such file.pck" });
    try std.testing.expectError(error.FileNotFound, isReadOnly(a, missing));
    try std.testing.expectError(error.FileNotFound, setReadOnly(a, missing, true));
}

test "a small file is read while another program writes it, and at once refused when it can't be" {
    const testing = @import("testing.zig");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "audio_lang", .data = "Cn\nEn\n" });
    const path = try tmp.dir.realPathFileAlloc(io, "audio_lang", a);
    var buffer: [7]u8 = undefined;
    {
        var writing = try tmp.dir.openFile(io, "audio_lang", .{ .mode = .read_write });
        defer writing.close(io);
        try std.testing.expectEqualStrings("Cn\nEn\n", try readSmall(a, io, path, &buffer));
    }
    try std.testing.expectError(error.FileTooBig, readSmall(a, io, path, buffer[0..6]));
    {
        const held = try testing.holdOpen(a, path);
        defer testing.release(held);
        try std.testing.expectError(error.FileBusy, readSmall(a, io, path, &buffer));
    }
    try std.testing.expectError(error.FileNotFound, readSmall(a, io, try std.mem.concat(a, u8, &.{ path, "2" }), &buffer));
}

test "when a file was written is read without opening it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        var file = try tmp.dir.createFile(io, "KDelResource", .{});
        defer file.close(io);
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = .fromNanoseconds(1_700_000_000 * std.time.ns_per_s + 999_000_000) } });
    }
    const path = try tmp.dir.realPathFileAlloc(io, "KDelResource", a);
    const testing = @import("testing.zig");
    const held = try testing.holdOpen(a, path);
    defer testing.release(held);
    try std.testing.expectEqual(@as(i64, 1_700_000_000), try fileModified(a, path));
    const missing = try std.fs.path.join(a, &.{ std.fs.path.dirname(path).?, "no such file" });
    try std.testing.expectError(error.FileNotFound, fileModified(a, missing));
}

test "Windows' light or dark setting for apps is read the same each time" {
    try std.testing.expectEqual(appsUseDark(), appsUseDark());
}

test "Smart App Control's setting is read the same each time" {
    try std.testing.expectEqual(smartAppControl(), smartAppControl());
}

test "Smart App Control's state: 1 is on, 2 is evaluation, anything else or nothing is off" {
    try std.testing.expectEqual(SmartAppControl.on, smartAppControlFrom(1));
    try std.testing.expectEqual(SmartAppControl.evaluation, smartAppControlFrom(2));
    try std.testing.expectEqual(SmartAppControl.off, smartAppControlFrom(0));
    try std.testing.expectEqual(SmartAppControl.off, smartAppControlFrom(7));
    try std.testing.expectEqual(SmartAppControl.off, smartAppControlFrom(null));
}

test "onPath finds a Windows program and not a made-up one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect(onPath(arena.allocator(), "cmd.exe"));
    try std.testing.expect(!onPath(arena.allocator(), "zzzps-no-such-program.exe"));
}

test "wide paths become UTF-8 unchanged" {
    const text = "D:\\Spiele\\Zenless Zone Zero ü\\游戏";
    const w = try wide(std.testing.allocator, text);
    defer std.testing.allocator.free(w);
    const back = try utf8FromWide(std.testing.allocator, w.ptr);
    defer std.testing.allocator.free(back);
    try std.testing.expectEqualStrings(text, back);
}

test "a program file's version is read from the file" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The test program carries the same version resource as ZZZPSTools.exe (see exedetails.zig).
    const own = try std.process.executablePathAlloc(std.testing.io, a);
    try std.testing.expectEqualStrings(@import("build_options").version, try fileVersion(a, own));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "notes.txt", .data = "no version here" });
    const text_path = try std.fs.path.join(a, &.{ ".zig-cache", "tmp", &tmp.sub_path, "notes.txt" });
    try std.testing.expectError(error.NoVersion, fileVersion(a, text_path));
}

test "pathMatches finds cmd.exe in System32 and not a made-up program" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const found = try pathMatches(arena.allocator(), "cmd.exe");
    try std.testing.expect(found.len >= 1);
    try std.testing.expect(std.ascii.endsWithIgnoreCase(found[0], "\\cmd.exe"));
    try std.testing.expectEqual(@as(usize, 0), (try pathMatches(arena.allocator(), "zzzps-no-such-program.exe")).len);
}
