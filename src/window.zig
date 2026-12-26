//! The native window: a Win32 window, its message loop and two plain boxes. It knows
//! nothing about WebView2; `Window.hwnd` is opaque so callers need no Windows types.
//! Nothing here stops the program starting on any Windows 10: `GetDpiForSystem` (version
//! 1607) is looked up when it's used, as `TaskDialogIndirect` is.

const std = @import("std");
const windows = std.os.windows;
const BOOL = windows.BOOL;
const HWND = windows.HWND;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Rect = struct { x: i32, y: i32, width: i32, height: i32 };

/// 1280 x 860 at 96 dpi, scaled by `dpi / 96`, no more than the work area less 40 px each
/// side, centred in the work area.
pub fn placement(dpi: u32, work: Rect) Rect {
    const scale: i64 = dpi;
    const want_w: i32 = @intCast(@divTrunc(1280 * scale, 96));
    const want_h: i32 = @intCast(@divTrunc(860 * scale, 96));
    const w = @min(want_w, work.width - 80);
    const h = @min(want_h, work.height - 80);
    return .{
        .x = work.x + @divTrunc(work.width - w, 2),
        .y = work.y + @divTrunc(work.height - h, 2),
        .width = w,
        .height = h,
    };
}

/// The remembered rectangle, moved and shrunk to fit the work area it overlaps most; null
/// when it's on no screen now.
pub fn fit(remembered: Rect, works: []const Rect) ?Rect {
    var best: ?Rect = null;
    var best_area: i64 = 0;
    for (works) |work| {
        const area = overlap(remembered, work);
        if (area > best_area) {
            best = work;
            best_area = area;
        }
    }
    const work = best orelse return null;
    const width = @min(remembered.width, work.width);
    const height = @min(remembered.height, work.height);
    return .{
        .x = std.math.clamp(remembered.x, work.x, work.x + work.width - width),
        .y = std.math.clamp(remembered.y, work.y, work.y + work.height - height),
        .width = width,
        .height = height,
    };
}

/// How many pixels `a` and `b` share; 0 when none. Counted in 64 bits, since a remembered
/// rectangle comes from a file and may hold anything.
fn overlap(a: Rect, b: Rect) i64 {
    const left = @max(@as(i64, a.x), b.x);
    const right = @min(@as(i64, a.x) + a.width, @as(i64, b.x) + b.width);
    const top = @max(@as(i64, a.y), b.y);
    const bottom = @min(@as(i64, a.y) + a.height, @as(i64, b.y) + b.height);
    if (right <= left or bottom <= top) return 0;
    return (right - left) * (bottom - top);
}

/// Whether a window opens maximised again, from `GetWindowPlacement`'s `show_cmd` and `flags`:
/// maximised now, or minimised from maximised (Windows keeps that as a flag).
pub fn maximizedPlacement(show_cmd: u32, flags: u32) bool {
    return switch (show_cmd) {
        SW_SHOWMAXIMIZED => true,
        SW_SHOWMINIMIZED => flags & WPF_RESTORETOMAXIMIZED != 0,
        else => false,
    };
}

/// "Local\\ZZZPSTools-window-" and 16 hex digits of `instanceHash`: the name that keeps
/// one window per folder. `final_path` is the folder's path as `win.finalPath` gives it.
pub fn instanceName(allocator: std.mem.Allocator, final_path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(allocator, "Local\\ZZZPSTools-window-{x:0>16}", .{instanceHash(final_path)});
}

/// FNV-1a 64 of the folder's final path, its ASCII letters upper-cased and trailing
/// backslashes dropped, so the same folder however typed gives the same number.
pub fn instanceHash(final_path: []const u8) u64 {
    var hash = std.hash.Fnv1a_64.init();
    for (std.mem.trimEnd(u8, final_path, "\\")) |char| hash.update(&.{std.ascii.toUpper(char)});
    return hash.final();
}

/// What the window tells its owner. Every callback runs on the window's thread.
pub const Handler = struct {
    context: *anyopaque,
    resized: *const fn (*anyopaque, width: i32, height: i32) void,
    wake: *const fn (*anyopaque) void,
    /// The window is going; nothing comes after it.
    closing: *const fn (*anyopaque) void,
    /// The X, Alt+F4 or the taskbar's Close. The window stays open until `close`.
    close_requested: *const fn (*anyopaque) void,
    moved: *const fn (*anyopaque) void,
    /// Minimised (true), or shown again (false).
    minimized: *const fn (*anyopaque, bool) void,
    /// Windows' light or dark setting for apps may have changed.
    theme_changed: *const fn (*anyopaque) void,
    /// The window got the keyboard focus.
    focused: *const fn (*anyopaque) void,
    /// The timer `startTimer` set went off.
    tick: *const fn (*anyopaque) void,
    /// Windows is about to sign out or shut down: what must finish first is told to stop. What
    /// that is, for Windows to show while it waits; null when there's nothing.
    ending: *const fn (*anyopaque) ?[]const u8,
    /// Windows is signing out or shutting down, and may end the program once this returns, so it
    /// waits here for what `ending` named.
    ended: *const fn (*anyopaque) void,
};

/// How the window first shows.
pub const Look = struct {
    maximized: bool = false,
    /// A dark title bar.
    dark: bool = false,
    /// The colour behind the page, 0xRRGGBB, seen before the page draws.
    background: u32,
};

// ---- Windows ----

const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const POINT = extern struct { x: i32, y: i32 };
const MSG = extern struct { hwnd: ?HWND, message: u32, wParam: usize, lParam: isize, time: u32, pt: POINT, private: u32 };
const WndProc = *const fn (HWND, u32, usize, isize) callconv(.winapi) isize;
const WNDCLASSEXW = extern struct {
    cbSize: u32 = @sizeOf(WNDCLASSEXW),
    style: u32 = 0,
    lpfnWndProc: WndProc,
    cbClsExtra: i32 = 0,
    cbWndExtra: i32 = 0,
    hInstance: ?*anyopaque = null,
    hIcon: ?*anyopaque = null,
    hCursor: ?*anyopaque = null,
    hbrBackground: ?*anyopaque = null,
    lpszMenuName: ?[*:0]const u16 = null,
    lpszClassName: [*:0]const u16,
    hIconSm: ?*anyopaque = null,
};
const CREATESTRUCTW = extern struct {
    lpCreateParams: ?*anyopaque,
    hInstance: ?*anyopaque,
    hMenu: ?*anyopaque,
    hwndParent: ?HWND,
    cy: i32,
    cx: i32,
    y: i32,
    x: i32,
    style: i32,
    lpszName: ?[*:0]const u16,
    lpszClass: ?[*:0]const u16,
    dwExStyle: u32,
};

extern "user32" fn RegisterClassExW(c: *const WNDCLASSEXW) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(ex: u32, cls: [*:0]const u16, title: [*:0]const u16, style: u32, x: i32, y: i32, w: i32, h: i32, parent: ?HWND, menu: ?*anyopaque, inst: ?*anyopaque, param: ?*anyopaque) callconv(.winapi) ?HWND;
extern "user32" fn DefWindowProcW(h: HWND, m: u32, w: usize, l: isize) callconv(.winapi) isize;
extern "user32" fn GetMessageW(msg: *MSG, h: ?HWND, a: u32, b: u32) callconv(.winapi) BOOL;
extern "user32" fn TranslateMessage(msg: *const MSG) callconv(.winapi) BOOL;
extern "user32" fn DispatchMessageW(msg: *const MSG) callconv(.winapi) isize;
extern "user32" fn PostQuitMessage(code: i32) callconv(.winapi) void;
extern "user32" fn PostMessageW(h: HWND, m: u32, w: usize, l: isize) callconv(.winapi) BOOL;
extern "user32" fn ShowWindow(h: HWND, cmd: i32) callconv(.winapi) BOOL;
extern "user32" fn DestroyWindow(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn SetWindowPos(h: HWND, after: ?HWND, x: i32, y: i32, w: i32, h2: i32, flags: u32) callconv(.winapi) BOOL;
extern "user32" fn LoadCursorW(i: ?*anyopaque, name: usize) callconv(.winapi) ?*anyopaque;
extern "user32" fn SetWindowLongPtrW(h: HWND, index: i32, value: isize) callconv(.winapi) isize;
extern "user32" fn GetWindowLongPtrW(h: HWND, index: i32) callconv(.winapi) isize;
extern "user32" fn SystemParametersInfoW(action: u32, param: u32, data: ?*anyopaque, flags: u32) callconv(.winapi) BOOL;
extern "user32" fn MessageBoxW(h: ?HWND, text: [*:0]const u16, caption: [*:0]const u16, kind: u32) callconv(.winapi) i32;
extern "user32" fn LoadImageW(instance: ?*anyopaque, name: usize, kind: u32, width: i32, height: i32, flags: u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn DestroyIcon(icon: *anyopaque) callconv(.winapi) BOOL;
extern "user32" fn GetSystemMetrics(index: i32) callconv(.winapi) i32;
extern "user32" fn GetClientRect(h: HWND, area: *RECT) callconv(.winapi) BOOL;
extern "user32" fn GetWindowRect(h: HWND, area: *RECT) callconv(.winapi) BOOL;
extern "user32" fn FillRect(dc: *anyopaque, area: *const RECT, brush: *anyopaque) callconv(.winapi) i32;
extern "user32" fn InvalidateRect(h: HWND, area: ?*const RECT, erase: BOOL) callconv(.winapi) BOOL;
extern "user32" fn IsIconic(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn IsZoomed(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn GetWindowPlacement(h: HWND, placement: *WINDOWPLACEMENT) callconv(.winapi) BOOL;
extern "user32" fn GetForegroundWindow() callconv(.winapi) ?HWND;
extern "user32" fn SetForegroundWindow(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn ShutdownBlockReasonCreate(h: HWND, reason: [*:0]const u16) callconv(.winapi) BOOL;
extern "user32" fn ShutdownBlockReasonDestroy(h: HWND) callconv(.winapi) BOOL;
extern "user32" fn FlashWindowEx(info: *const FLASHWINFO) callconv(.winapi) BOOL;
extern "user32" fn SetTimer(h: ?HWND, id: usize, ms: u32, call: ?*const fn (HWND, u32, usize, u32) callconv(.winapi) void) callconv(.winapi) usize;
extern "user32" fn KillTimer(h: ?HWND, id: usize) callconv(.winapi) BOOL;
extern "user32" fn SetPropW(h: HWND, name: [*:0]const u16, data: ?*anyopaque) callconv(.winapi) BOOL;
extern "user32" fn GetPropW(h: HWND, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn RemovePropW(h: HWND, name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "user32" fn EnumWindows(each: *const fn (HWND, isize) callconv(.winapi) BOOL, data: isize) callconv(.winapi) BOOL;
extern "user32" fn GetClassNameW(h: HWND, name: [*]u16, size: i32) callconv(.winapi) i32;
extern "user32" fn EnumDisplayMonitors(dc: ?*anyopaque, clip: ?*const RECT, each: *const fn (*anyopaque, ?*anyopaque, ?*RECT, isize) callconv(.winapi) BOOL, data: isize) callconv(.winapi) BOOL;
extern "user32" fn GetMonitorInfoW(monitor: *anyopaque, info: *MONITORINFO) callconv(.winapi) BOOL;
extern "gdi32" fn CreateSolidBrush(color: u32) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn DeleteObject(object: *anyopaque) callconv(.winapi) BOOL;
extern "dwmapi" fn DwmSetWindowAttribute(h: HWND, attribute: u32, value: *const anyopaque, size: u32) callconv(.winapi) i32;
extern "kernel32" fn SetProcessShutdownParameters(level: u32, flags: u32) callconv(.winapi) BOOL;
extern "kernel32" fn GetModuleHandleW(name: ?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;

const FLASHWINFO = extern struct {
    cbSize: u32 = @sizeOf(FLASHWINFO),
    hwnd: HWND,
    dwFlags: u32,
    uCount: u32 = 0,
    dwTimeout: u32 = 0,
};
const WINDOWPLACEMENT = extern struct {
    length: u32 = @sizeOf(WINDOWPLACEMENT),
    flags: u32 = 0,
    showCmd: u32 = 0,
    ptMinPosition: POINT = .{ .x = 0, .y = 0 },
    ptMaxPosition: POINT = .{ .x = 0, .y = 0 },
    rcNormalPosition: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 },
};
const MONITORINFO = extern struct {
    cbSize: u32 = @sizeOf(MONITORINFO),
    rcMonitor: RECT = undefined,
    rcWork: RECT = undefined,
    dwFlags: u32 = 0,
};

const WM_NCCREATE = 0x0081;
const WM_SIZE = 0x0005;
const WM_MOVE = 0x0003;
const WM_SETFOCUS = 0x0007;
const WM_CLOSE = 0x0010;
const WM_QUERYENDSESSION = 0x0011;
const WM_ERASEBKGND = 0x0014;
const WM_ENDSESSION = 0x0016;
const WM_SETTINGCHANGE = 0x001A;
const WM_TIMER = 0x0113;
const SIZE_RESTORED = 0;
const SIZE_MINIMIZED = 1;
const SIZE_MAXIMIZED = 2;
const WM_DESTROY = 0x0002;
const WM_DPICHANGED = 0x02E0;
const WM_APP = 0x8000;
const GWLP_USERDATA = -21;
const SPI_GETWORKAREA = 0x0030;
const WS_OVERLAPPEDWINDOW = 0x00CF0000;
const WS_CLIPCHILDREN = 0x02000000;
const SW_SHOWNORMAL = 1;
const SW_SHOWMINIMIZED = 2;
const SW_SHOWMAXIMIZED = 3;
/// `WINDOWPLACEMENT.flags`: a minimised window opens maximised when restored.
const WPF_RESTORETOMAXIMIZED = 0x2;
const SW_RESTORE = 9;
const SWP_NOSIZE = 0x0001;
const SWP_NOMOVE = 0x0002;
const SWP_NOZORDER = 0x0004;
const SWP_NOACTIVATE = 0x0010;
const SWP_FRAMECHANGED = 0x0020;
const IDC_ARROW = 32512;
const IMAGE_ICON = 1;
const SM_CXICON = 11;
const SM_CYICON = 12;
const SM_CXSMICON = 49;
const SM_CYSMICON = 50;
const FLASHW_TRAY = 0x2;
const FLASHW_TIMERNOFG = 0xC;
/// Windows 10 20H1 and later; the number before it is older Windows 10's.
const DWMWA_USE_IMMERSIVE_DARK_MODE = 20;
const DWMWA_USE_IMMERSIVE_DARK_MODE_OLD = 19;
/// The `startTimer` timer's ID. Tests use 1 for timers of their own.
const tick_timer: usize = 100;
/// The exe's icon in `res/ZZZPSTools.rc`.
const icon_id: usize = 1;
const class_name = L("ZZZPSTools");
/// The window property `mark` sets; another copy of the program reads it with `findOpen`.
const instance_property = L("ZZZPSTools.instance");

pub const Window = struct {
    hwnd: *anyopaque,
    handler: Handler,
    /// Windows' error code when `create` failed, or 0.
    last_error: u32 = 0,
    /// Where it was last while neither minimised nor maximised, in screen pixels.
    normal: Rect = .{ .x = 0, .y = 0, .width = 0, .height = 0 },
    /// Whether it's minimised, as last told to the owner.
    minimised: bool = false,
    /// Paints the background until the page covers it; `setTheme` replaces it.
    brush: ?*anyopaque = null,

    /// Fills `self` in place so the window procedure can find it; `self` must not move
    /// afterwards. The title bar and background match `look` before the window shows.
    pub fn create(self: *Window, title: []const u8, where: Rect, visible: bool, look: Look, handler: Handler) !void {
        self.* = .{ .hwnd = undefined, .handler = handler, .normal = where };
        var title_buf: [256:0]u16 = undefined;
        const n = std.unicode.wtf8ToWtf16Le(&title_buf, title) catch return error.TitleTooLong;
        title_buf[n] = 0;
        const instance = GetModuleHandleW(null);
        register(instance);
        self.brush = CreateSolidBrush(colorRef(look.background));
        // WS_CLIPCHILDREN: the window never paints over WebView2's own child window.
        const hwnd = CreateWindowExW(0, class_name, &title_buf, WS_OVERLAPPEDWINDOW | WS_CLIPCHILDREN, where.x, where.y, where.width, where.height, null, null, instance, self) orelse {
            self.last_error = @intFromEnum(windows.GetLastError());
            self.dropBrush();
            return error.CreateWindowFailed;
        };
        self.hwnd = hwnd;
        darkTitleBar(hwnd, look.dark);
        if (visible) _ = ShowWindow(hwnd, if (look.maximized) SW_SHOWMAXIMIZED else SW_SHOWNORMAL);
    }

    /// Posts a message so the work runs after the current one, on the window's thread.
    pub fn wake(self: *Window) void {
        _ = PostMessageW(@ptrCast(self.hwnd), WM_APP, 0, 0);
    }

    pub fn close(self: *Window) void {
        _ = DestroyWindow(@ptrCast(self.hwnd));
    }

    /// A dark or light title bar, and `background` (0xRRGGBB) behind the page.
    pub fn setTheme(self: *Window, dark: bool, background: u32) void {
        const h: HWND = @ptrCast(self.hwnd);
        darkTitleBar(h, dark);
        self.dropBrush();
        self.brush = CreateSolidBrush(colorRef(background));
        // Draws the frame again, so the title bar changes now rather than at the next click.
        _ = SetWindowPos(h, null, 0, 0, 0, 0, SWP_NOMOVE | SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE | SWP_FRAMECHANGED);
        _ = InvalidateRect(h, null, .TRUE);
    }

    /// Flashes the taskbar button until the window is brought to the front.
    pub fn flash(self: *Window) void {
        const info: FLASHWINFO = .{ .hwnd = @ptrCast(self.hwnd), .dwFlags = FLASHW_TRAY | FLASHW_TIMERNOFG };
        _ = FlashWindowEx(&info);
    }

    /// Whether this is the window the person is using.
    pub fn isForeground(self: *const Window) bool {
        const front = GetForegroundWindow() orelse return false;
        return @as(*anyopaque, @ptrCast(front)) == self.hwnd;
    }

    /// `handler.tick` every `ms` milliseconds until the window closes.
    pub fn startTimer(self: *Window, ms: u32) void {
        _ = SetTimer(@ptrCast(self.hwnd), tick_timer, ms, null);
    }

    /// Marks the window with `hash` (`instanceHash`), for `findOpen` in another copy of
    /// the program.
    pub fn mark(self: *Window, hash: u64) void {
        _ = SetPropW(@ptrCast(self.hwnd), instance_property, @ptrFromInt(@as(usize, hash)));
    }

    /// Where the window was last while neither minimised nor maximised, in screen pixels:
    /// the place to remember. Before it has moved, where it was created.
    pub fn normalRect(self: *const Window) Rect {
        return self.normal;
    }

    /// Whether it opens maximised next time: maximised now, or minimised from maximised.
    pub fn restoresMaximized(self: *const Window) bool {
        var placed: WINDOWPLACEMENT = .{};
        if (!GetWindowPlacement(@ptrCast(self.hwnd), &placed).toBool()) return IsZoomed(@ptrCast(self.hwnd)).toBool();
        return maximizedPlacement(placed.showCmd, placed.flags);
    }

    /// Whether it's minimised now, as when it was started minimised from a shortcut.
    pub fn isMinimized(self: *const Window) bool {
        return IsIconic(@ptrCast(self.hwnd)).toBool();
    }

    /// Keeps where the window is, unless it's minimised or maximised.
    fn keepNormal(self: *Window, h: HWND) void {
        if (IsIconic(h).toBool() or IsZoomed(h).toBool()) return;
        var area: RECT = undefined;
        if (!GetWindowRect(h, &area).toBool()) return;
        self.normal = .{ .x = area.left, .y = area.top, .width = area.right - area.left, .height = area.bottom - area.top };
    }

    fn dropBrush(self: *Window) void {
        if (self.brush) |brush| _ = DeleteObject(brush);
        self.brush = null;
    }
};

/// Registers the window class once, with the exe's icon at the system's large and small
/// sizes for the title bar and the taskbar.
fn register(instance: ?*anyopaque) void {
    const big = LoadImageW(instance, icon_id, IMAGE_ICON, GetSystemMetrics(SM_CXICON), GetSystemMetrics(SM_CYICON), 0);
    const small = LoadImageW(instance, icon_id, IMAGE_ICON, GetSystemMetrics(SM_CXSMICON), GetSystemMetrics(SM_CYSMICON), 0);
    const class: WNDCLASSEXW = .{
        .lpfnWndProc = wndProc,
        .hInstance = instance,
        .hIcon = big,
        .hCursor = LoadCursorW(null, IDC_ARROW),
        .lpszClassName = class_name,
        .hIconSm = small,
    };
    // Registering twice fails harmlessly (tests make several windows); the spare icons go.
    if (RegisterClassExW(&class) == 0) {
        if (big) |icon| _ = DestroyIcon(icon);
        if (small) |icon| _ = DestroyIcon(icon);
    }
}

/// Windows' dark title bar on or off. Older Windows 10 knows the setting by another number;
/// before that there is none, and the title bar stays light.
fn darkTitleBar(h: HWND, dark: bool) void {
    const value: BOOL = if (dark) .TRUE else .FALSE;
    if (DwmSetWindowAttribute(h, DWMWA_USE_IMMERSIVE_DARK_MODE, &value, @sizeOf(BOOL)) >= 0) return;
    _ = DwmSetWindowAttribute(h, DWMWA_USE_IMMERSIVE_DARK_MODE_OLD, &value, @sizeOf(BOOL));
}

/// 0xRRGGBB as Windows' COLORREF, 0x00BBGGRR.
fn colorRef(rgb: u32) u32 {
    return ((rgb >> 16) & 0xFF) | (rgb & 0xFF00) | ((rgb & 0xFF) << 16);
}

/// The open window marked with `hash`, in this program or another, or null.
pub fn findOpen(hash: u64) ?*anyopaque {
    var search: Search = .{ .hash = hash };
    _ = EnumWindows(Search.each, @bitCast(@intFromPtr(&search)));
    return search.found;
}

const Search = struct {
    hash: u64,
    found: ?*anyopaque = null,

    fn each(h: HWND, data: isize) callconv(.winapi) BOOL {
        const self: *Search = @ptrFromInt(@as(usize, @bitCast(data)));
        // Room for longer names, so one that only starts with ours never matches.
        var name: [64]u16 = undefined;
        const len = GetClassNameW(h, &name, name.len);
        if (len != class_name.len or !std.mem.eql(u16, name[0..class_name.len], class_name)) return .TRUE;
        // A window that isn't marked reads as 0, which no folder's hash is taken to be.
        const marked = GetPropW(h, instance_property) orelse return .TRUE;
        if (@as(u64, @intFromPtr(marked)) != self.hash) return .TRUE;
        self.found = h;
        return .FALSE;
    }
};

/// Shows `hwnd` again if it's minimised, and puts it in front.
pub fn bringToFront(hwnd: *anyopaque) void {
    const h: HWND = @ptrCast(hwnd);
    if (IsIconic(h).toBool()) _ = ShowWindow(h, SW_RESTORE);
    _ = SetForegroundWindow(h);
}

/// The system's DPI. `GetDpiForSystem` is looked up when used, since Windows 10 before
/// version 1607 lacks it and importing it would stop the program starting there; 96 there.
pub fn systemDpi() u32 {
    const user32 = GetModuleHandleW(L("user32.dll")) orelse return 96;
    const found = GetProcAddress(user32, "GetDpiForSystem") orelse return 96;
    const getDpiForSystem: *const fn () callconv(.winapi) u32 = @ptrCast(found);
    return getDpiForSystem();
}

/// The work area (the screen less the taskbar) of every screen, in screen pixels.
pub fn workAreas(allocator: std.mem.Allocator) ![]Rect {
    var found: Areas = .{ .allocator = allocator };
    errdefer found.list.deinit(allocator);
    if (!EnumDisplayMonitors(null, null, Areas.each, @bitCast(@intFromPtr(&found))).toBool() and !found.out_of_memory) return error.Unexpected;
    if (found.out_of_memory) return error.OutOfMemory;
    return found.list.toOwnedSlice(allocator);
}

const Areas = struct {
    allocator: std.mem.Allocator,
    list: std.ArrayList(Rect) = .empty,
    out_of_memory: bool = false,

    fn each(monitor: *anyopaque, _: ?*anyopaque, _: ?*RECT, data: isize) callconv(.winapi) BOOL {
        const self: *Areas = @ptrFromInt(@as(usize, @bitCast(data)));
        var info: MONITORINFO = .{};
        if (!GetMonitorInfoW(monitor, &info).toBool()) return .TRUE;
        const work = info.rcWork;
        self.list.append(self.allocator, .{ .x = work.left, .y = work.top, .width = work.right - work.left, .height = work.bottom - work.top }) catch {
            self.out_of_memory = true;
            return .FALSE;
        };
        return .TRUE;
    }
};

fn wndProc(h: HWND, m: u32, w: usize, l: isize) callconv(.winapi) isize {
    if (m == WM_NCCREATE) {
        const cs: *const CREATESTRUCTW = @ptrFromInt(@as(usize, @bitCast(l)));
        _ = SetWindowLongPtrW(h, GWLP_USERDATA, @bitCast(@intFromPtr(cs.lpCreateParams)));
        return DefWindowProcW(h, m, w, l);
    }
    const raw: usize = @bitCast(GetWindowLongPtrW(h, GWLP_USERDATA));
    if (raw == 0) return DefWindowProcW(h, m, w, l);
    const self: *Window = @ptrFromInt(raw);
    const handler = self.handler;
    switch (m) {
        WM_SIZE => {
            self.keepNormal(h);
            // Told only when it changes: minimised, or shown again (restored or maximised).
            if (w == SIZE_RESTORED or w == SIZE_MINIMIZED or w == SIZE_MAXIMIZED) {
                const minimised = w == SIZE_MINIMIZED;
                if (minimised != self.minimised) {
                    self.minimised = minimised;
                    handler.minimized(handler.context, minimised);
                }
            }
            const bits: usize = @bitCast(l);
            handler.resized(handler.context, @intCast(bits & 0xFFFF), @intCast((bits >> 16) & 0xFFFF));
            return 0;
        },
        WM_MOVE => {
            self.keepNormal(h);
            handler.moved(handler.context);
            return 0;
        },
        WM_CLOSE => {
            handler.close_requested(handler.context);
            return 0;
        },
        WM_ERASEBKGND => {
            // No device context to paint on: Windows' own handling.
            if (w == 0) return DefWindowProcW(h, m, w, l);
            const brush = self.brush orelse return DefWindowProcW(h, m, w, l);
            var area: RECT = undefined;
            if (!GetClientRect(h, &area).toBool()) return DefWindowProcW(h, m, w, l);
            _ = FillRect(@ptrFromInt(w), &area, brush);
            return 1;
        },
        WM_SETTINGCHANGE => {
            if (l != 0) {
                const what = std.mem.span(@as([*:0]const u16, @ptrFromInt(@as(usize, @bitCast(l)))));
                if (std.mem.eql(u16, what, L("ImmersiveColorSet"))) handler.theme_changed(handler.context);
            }
            return DefWindowProcW(h, m, w, l);
        },
        WM_SETFOCUS => {
            handler.focused(handler.context);
            return 0;
        },
        WM_TIMER => {
            if (w != tick_timer) return DefWindowProcW(h, m, w, l);
            handler.tick(handler.context);
            return 0;
        },
        WM_QUERYENDSESSION => {
            if (handler.ending(handler.context)) |what| blockShutdown(h, what);
            // Windows may go on: the owner stops what it must without asking, and WM_ENDSESSION
            // waits for it.
            return 1;
        },
        WM_ENDSESSION => {
            // 0: the shutdown was called off.
            if (w != 0) handler.ended(handler.context);
            _ = ShutdownBlockReasonDestroy(h);
            return 0;
        },
        WM_DPICHANGED => {
            const r: *const RECT = @ptrFromInt(@as(usize, @bitCast(l)));
            _ = SetWindowPos(h, null, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
            return 0;
        },
        WM_APP => {
            handler.wake(handler.context);
            return 0;
        },
        WM_DESTROY => {
            handler.closing(handler.context);
            _ = KillTimer(h, tick_timer);
            _ = RemovePropW(h, instance_property);
            self.dropBrush();
            PostQuitMessage(0);
            return 0;
        },
        else => return DefWindowProcW(h, m, w, l),
    }
}

/// Where the first window goes on the primary screen.
pub fn startPlacement() Rect {
    var work: RECT = .{ .left = 0, .top = 0, .right = 1280, .bottom = 800 };
    _ = SystemParametersInfoW(SPI_GETWORKAREA, 0, &work, 0);
    return placement(systemDpi(), .{ .x = work.left, .y = work.top, .width = work.right - work.left, .height = work.bottom - work.top });
}

/// Windows shuts programs down from the highest level to the lowest, and every program starts at
/// 0x280. At the top of the range for programs, this one is asked first, while the servers it has to
/// save and stop (its helper's) still run.
pub fn endFirst() void {
    _ = SetProcessShutdownParameters(0x3FF, 0);
}

/// What Windows shows, a few seconds into a shutdown, for why it waits for this window.
fn blockShutdown(h: HWND, what: []const u8) void {
    var wide: [128:0]u16 = undefined;
    if (what.len >= wide.len) return;
    const n = std.unicode.wtf8ToWtf16Le(&wide, what) catch return;
    wide[n] = 0;
    _ = ShutdownBlockReasonCreate(h, &wide);
}

/// Runs messages until `WM_QUIT`.
pub fn loop() void {
    var msg: MSG = undefined;
    while (GetMessageW(&msg, null, 0, 0).toBool()) {
        _ = TranslateMessage(&msg);
        _ = DispatchMessageW(&msg);
    }
}

// ---- The boxes ----

pub const Choice = enum { download, close };

// CommCtrl.h packs these 1-byte, so every field is align(1).
const TaskDialogButton = extern struct {
    nButtonID: i32 align(1),
    pszButtonText: ?[*:0]const u16 align(1),
};

const TaskDialogConfig = extern struct {
    cbSize: u32 align(1),
    hwndParent: ?HWND align(1) = null,
    hInstance: ?*anyopaque align(1) = null,
    dwFlags: u32 align(1) = 0,
    dwCommonButtons: u32 align(1) = 0,
    pszWindowTitle: ?[*:0]const u16 align(1) = null,
    pszMainIcon: ?*anyopaque align(1) = null,
    pszMainInstruction: ?[*:0]const u16 align(1) = null,
    pszContent: ?[*:0]const u16 align(1) = null,
    cButtons: u32 align(1) = 0,
    pButtons: ?[*]const TaskDialogButton align(1) = null,
    nDefaultButton: i32 align(1) = 0,
    cRadioButtons: u32 align(1) = 0,
    pRadioButtons: ?[*]const TaskDialogButton align(1) = null,
    nDefaultRadioButton: i32 align(1) = 0,
    pszVerificationText: ?[*:0]const u16 align(1) = null,
    pszExpandedInformation: ?[*:0]const u16 align(1) = null,
    pszExpandedControlText: ?[*:0]const u16 align(1) = null,
    pszCollapsedControlText: ?[*:0]const u16 align(1) = null,
    pszFooterIcon: ?*anyopaque align(1) = null,
    pszFooter: ?[*:0]const u16 align(1) = null,
    pfCallback: ?*anyopaque align(1) = null,
    lpCallbackData: isize align(1) = 0,
    cxWidth: u32 align(1) = 0,
};

const TaskDialogIndirectFn = *const fn (*const TaskDialogConfig, *i32, ?*i32, ?*BOOL) callconv(.winapi) i32;

const TDF_ALLOW_DIALOG_CANCELLATION = 0x8;
const TD_WARNING_ICON: usize = 0xFFFF;
const MB_OK = 0x0;
const MB_YESNO = 0x4;
const MB_ICONERROR = 0x10;
const MB_ICONWARNING = 0x30;
const IDYES = 6;
const button_download = 100;
const button_close = 101;

fn wideZ(text: []const u8) ?[:0]u16 {
    return std.unicode.wtf8ToWtf16LeAllocZ(std.heap.page_allocator, text) catch null;
}

/// The "WebView2 is missing" box. Esc and the X mean Close.
pub fn missingRuntime(heading: []const u8, text: []const u8) Choice {
    const heading_w = wideZ(heading) orelse return .close;
    defer std.heap.page_allocator.free(heading_w);
    const text_w = wideZ(text) orelse return .close;
    defer std.heap.page_allocator.free(text_w);

    // Without the manifest's common controls 6, comctl32 has no TaskDialogIndirect, and
    // importing it would stop the program from starting, so it is looked up here.
    const dialog: ?TaskDialogIndirectFn = blk: {
        const lib = LoadLibraryW(L("comctl32.dll")) orelse break :blk null;
        const f = GetProcAddress(lib, "TaskDialogIndirect") orelse break :blk null;
        break :blk @ptrCast(f);
    };
    if (dialog) |taskDialog| {
        const buttons = [_]TaskDialogButton{
            .{ .nButtonID = button_download, .pszButtonText = L("Download it") },
            .{ .nButtonID = button_close, .pszButtonText = L("Close") },
        };
        const config: TaskDialogConfig = .{
            .cbSize = @sizeOf(TaskDialogConfig),
            .dwFlags = TDF_ALLOW_DIALOG_CANCELLATION,
            .pszWindowTitle = class_name,
            .pszMainIcon = @ptrFromInt(TD_WARNING_ICON),
            .pszMainInstruction = heading_w.ptr,
            .pszContent = text_w.ptr,
            .cButtons = buttons.len,
            .pButtons = &buttons,
            .nDefaultButton = button_download,
        };
        var pressed: i32 = 0;
        if (taskDialog(&config, &pressed, null, null) >= 0) {
            return if (pressed == button_download) .download else .close;
        }
    }
    const full = std.fmt.allocPrint(std.heap.page_allocator, "{s}\n\n{s}\n\nDownload it now?", .{ heading, text }) catch return .close;
    defer std.heap.page_allocator.free(full);
    const full_w = wideZ(full) orelse return .close;
    defer std.heap.page_allocator.free(full_w);
    return if (MessageBoxW(null, full_w.ptr, class_name, MB_YESNO | MB_ICONWARNING) == IDYES) .download else .close;
}

/// The "something went wrong" box.
pub fn failed(text: []const u8) void {
    const text_w = wideZ(text) orelse return;
    defer std.heap.page_allocator.free(text_w);
    _ = MessageBoxW(null, text_w.ptr, class_name, MB_OK | MB_ICONERROR);
}

// ---- Tests ----

test "the window starts at 1280x860, scaled for the screen, inside it and centred" {
    try std.testing.expectEqual(Rect{ .x = 320, .y = 90, .width = 1280, .height = 860 }, placement(96, .{ .x = 0, .y = 0, .width = 1920, .height = 1040 }));
    try std.testing.expectEqual(Rect{ .x = 320, .y = 55, .width = 1920, .height = 1290 }, placement(144, .{ .x = 0, .y = 0, .width = 2560, .height = 1400 }));
    try std.testing.expectEqual(Rect{ .x = 40, .y = 40, .width = 1840, .height = 960 }, placement(144, .{ .x = 0, .y = 0, .width = 1920, .height = 1040 }));
    // A taskbar on the left.
    try std.testing.expectEqual(Rect{ .x = 344, .y = 110, .width = 1280, .height = 860 }, placement(96, .{ .x = 48, .y = 0, .width = 1872, .height = 1080 }));
}

test "the task dialog's layout matches Windows' packed one" {
    try std.testing.expectEqual(@as(usize, 160), @sizeOf(TaskDialogConfig));
    try std.testing.expectEqual(@as(usize, 64), @offsetOf(TaskDialogConfig, "pButtons"));
    try std.testing.expectEqual(@as(usize, 12), @sizeOf(TaskDialogButton));
}

test "Windows' structures here have Windows' sizes" {
    try std.testing.expectEqual(@as(usize, 32), @sizeOf(FLASHWINFO));
    try std.testing.expectEqual(@as(usize, 40), @sizeOf(MONITORINFO));
    try std.testing.expectEqual(@as(usize, 44), @sizeOf(WINDOWPLACEMENT));
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Window);
}

/// What a test window told its owner. `wake` closes the window; a close request and the
/// first tick wake it.
const Heard = struct {
    window: *Window = undefined,
    woke: u32 = 0,
    closed: u32 = 0,
    resized: u32 = 0,
    close_requests: u32 = 0,
    moves: u32 = 0,
    minimize_calls: u32 = 0,
    last_minimized: ?bool = null,
    theme_changes: u32 = 0,
    focuses: u32 = 0,
    ticks: u32 = 0,
    endings: u32 = 0,
    /// What `ending` says must finish first.
    must_finish: ?[]const u8 = null,
    ends: u32 = 0,
    /// Whether the window was still there when `wake` ran.
    still_there: bool = false,

    fn get(ctx: *anyopaque) *Heard {
        return @ptrCast(@alignCast(ctx));
    }

    fn handler(self: *Heard) Handler {
        return .{
            .context = self,
            .resized = onResized,
            .wake = onWake,
            .closing = onClosing,
            .close_requested = onCloseRequested,
            .moved = onMoved,
            .minimized = onMinimized,
            .theme_changed = onThemeChanged,
            .focused = onFocused,
            .tick = onTick,
            .ending = onEnding,
            .ended = onEnded,
        };
    }

    /// Opens a hidden test window at `where`.
    fn open(self: *Heard, win: *Window, where: Rect) !void {
        self.window = win;
        try win.create("ZZZPSTools", where, false, .{ .background = 0xf6f6f8 }, self.handler());
    }

    fn onResized(ctx: *anyopaque, _: i32, _: i32) void {
        get(ctx).resized += 1;
    }
    fn onWake(ctx: *anyopaque) void {
        const self = get(ctx);
        self.woke += 1;
        self.still_there = Probe.IsWindow(@ptrCast(self.window.hwnd)).toBool();
        self.window.close();
    }
    fn onClosing(ctx: *anyopaque) void {
        get(ctx).closed += 1;
    }
    fn onCloseRequested(ctx: *anyopaque) void {
        const self = get(ctx);
        self.close_requests += 1;
        self.window.wake();
    }
    fn onMoved(ctx: *anyopaque) void {
        get(ctx).moves += 1;
    }
    fn onMinimized(ctx: *anyopaque, minimized: bool) void {
        const self = get(ctx);
        self.minimize_calls += 1;
        self.last_minimized = minimized;
    }
    fn onThemeChanged(ctx: *anyopaque) void {
        get(ctx).theme_changes += 1;
    }
    fn onFocused(ctx: *anyopaque) void {
        get(ctx).focuses += 1;
    }
    fn onTick(ctx: *anyopaque) void {
        const self = get(ctx);
        self.ticks += 1;
        if (self.ticks == 1) self.window.wake();
    }
    fn onEnding(ctx: *anyopaque) ?[]const u8 {
        get(ctx).endings += 1;
        return get(ctx).must_finish;
    }
    fn onEnded(ctx: *anyopaque) void {
        get(ctx).ends += 1;
    }
};

/// Fails a test that would hang: closes the window after 5 seconds.
const Guard = struct {
    var fired = false;
    fn onTimer(hwnd: HWND, _: u32, _: usize, _: u32) callconv(.winapi) void {
        fired = true;
        _ = DestroyWindow(hwnd);
    }

    fn arm(win: *Window) void {
        fired = false;
        _ = SetTimer(@ptrCast(win.hwnd), 1, 5_000, onTimer);
    }
};

/// Windows calls only the tests use.
const Probe = struct {
    extern "user32" fn IsWindow(h: ?HWND) callconv(.winapi) BOOL;
    extern "user32" fn SendMessageW(h: HWND, m: u32, w: usize, l: isize) callconv(.winapi) isize;
    extern "user32" fn GetClassLongPtrW(h: HWND, index: i32) callconv(.winapi) usize;
    extern "user32" fn ShutdownBlockReasonQuery(h: HWND, reason: ?[*]u16, size: *u32) callconv(.winapi) BOOL;
    extern "kernel32" fn GetProcessShutdownParameters(level: *u32, flags: *u32) callconv(.winapi) BOOL;

    /// The reason Windows would show for waiting for the window, or null.
    fn blockReason(buffer: []u8, h: HWND) !?[]const u8 {
        var wide: [256]u16 = undefined;
        var size: u32 = wide.len;
        if (!ShutdownBlockReasonQuery(h, &wide, &size).toBool()) return null;
        const n = std.mem.indexOfScalar(u16, &wide, 0) orelse return error.TestUnexpectedResult;
        return buffer[0..try std.unicode.utf16LeToUtf8(buffer, wide[0..n])];
    }

    const GCLP_HICON = -14;
    const GCLP_HICONSM = -34;
    const GWL_STYLE = -16;
};

test "work asked for later runs after the current message, on the window's own thread" {
    var heard: Heard = .{};
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    Guard.arm(&win);
    win.wake();
    win.wake();
    // Nothing runs until the loop pumps messages.
    try std.testing.expectEqual(@as(u32, 0), heard.woke);
    loop();
    try std.testing.expect(!Guard.fired);
    try std.testing.expect(heard.woke >= 1);
    try std.testing.expectEqual(@as(u32, 1), heard.closed);
}

test "a remembered window opens where it was, on a screen that exists" {
    const one = [_]Rect{.{ .x = 0, .y = 0, .width = 1920, .height = 1040 }};
    try std.testing.expectEqual(@as(?Rect, .{ .x = 100, .y = 80, .width = 1280, .height = 860 }), fit(.{ .x = 100, .y = 80, .width = 1280, .height = 860 }, &one));
    // Its screen is gone.
    try std.testing.expectEqual(@as(?Rect, null), fit(.{ .x = 3000, .y = 80, .width = 1280, .height = 860 }, &one));
    // Partly off the screen: moved back onto it.
    try std.testing.expectEqual(@as(?Rect, .{ .x = 640, .y = 80, .width = 1280, .height = 860 }), fit(.{ .x = 1500, .y = 80, .width = 1280, .height = 860 }, &one));
    // Bigger than the screen: shrunk to it.
    try std.testing.expectEqual(@as(?Rect, .{ .x = 0, .y = 0, .width = 1920, .height = 1040 }), fit(.{ .x = 0, .y = 0, .width = 2500, .height = 1400 }, &one));
    // Two screens: on the second one, where it was.
    const two = [_]Rect{ .{ .x = 0, .y = 0, .width = 1920, .height = 1040 }, .{ .x = 1920, .y = 0, .width = 2560, .height = 1400 } };
    try std.testing.expectEqual(@as(?Rect, .{ .x = 2000, .y = 100, .width = 1280, .height = 860 }), fit(.{ .x = 2000, .y = 100, .width = 1280, .height = 860 }, &two));
    // A screen to the left of the main one; across both, it goes to the one holding more of it.
    const left = [_]Rect{ .{ .x = 0, .y = 0, .width = 1920, .height = 1040 }, .{ .x = -1920, .y = 0, .width = 1920, .height = 1040 } };
    try std.testing.expectEqual(@as(?Rect, .{ .x = -1500, .y = 40, .width = 1280, .height = 860 }), fit(.{ .x = -1500, .y = 40, .width = 1280, .height = 860 }, &left));
    try std.testing.expectEqual(@as(?Rect, .{ .x = -1280, .y = 40, .width = 1280, .height = 860 }), fit(.{ .x = -1200, .y = 40, .width = 1280, .height = 860 }, &left));
    // Nothing remembered that could be a window.
    try std.testing.expectEqual(@as(?Rect, null), fit(.{ .x = 100, .y = 80, .width = 0, .height = 860 }, &one));
    try std.testing.expectEqual(@as(?Rect, null), fit(.{ .x = std.math.maxInt(i32), .y = std.math.maxInt(i32), .width = std.math.maxInt(i32), .height = std.math.maxInt(i32) }, &one));
}

test "a maximised window is remembered as maximised, even when it's minimised" {
    try std.testing.expect(!maximizedPlacement(SW_SHOWNORMAL, 0));
    try std.testing.expect(maximizedPlacement(SW_SHOWMAXIMIZED, 0));
    // Minimised from a normal window, then from a maximised one.
    try std.testing.expect(!maximizedPlacement(SW_SHOWMINIMIZED, 0));
    try std.testing.expect(maximizedPlacement(SW_SHOWMINIMIZED, WPF_RESTORETOMAXIMIZED));
    // The flag means nothing unless minimised.
    try std.testing.expect(!maximizedPlacement(SW_SHOWNORMAL, WPF_RESTORETOMAXIMIZED));
}

test "two installs get two windows; the same folder gets one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const prefix = "Local\\ZZZPSTools-window-";
    const name = try instanceName(a, "D:\\Tools\\ZZZ");
    try std.testing.expectEqualStrings(name, try instanceName(a, "d:\\tools\\zzz\\"));
    try std.testing.expect(!std.mem.eql(u8, name, try instanceName(a, "D:\\Tools\\ZZZ2")));
    try std.testing.expectEqual(instanceHash("D:\\Tools\\ZZZ"), instanceHash("d:\\TOOLS\\zzz\\\\"));
    for ([_][]const u8{ name, try instanceName(a, "D:\\Spiele\\ZZZ Tools ü") }) |each| {
        try std.testing.expect(std.mem.startsWith(u8, each, prefix));
        const digits = each[prefix.len..];
        try std.testing.expectEqual(@as(usize, 16), digits.len);
        for (digits) |c| try std.testing.expect(std.ascii.isHex(c));
    }
    // The name carries the hash a window is marked with.
    try std.testing.expectEqual(instanceHash("D:\\Tools\\ZZZ"), try std.fmt.parseInt(u64, name[prefix.len..], 16));
    try std.testing.expect(instanceHash("D:\\Spiele\\ZZZ Tools ü") != instanceHash("D:\\Tools\\ZZZ"));
}

test "a second launch finds the open window of its own folder only" {
    var heard_first: Heard = .{};
    var heard_second: Heard = .{};
    var first: Window = undefined;
    var second: Window = undefined;
    try heard_first.open(&first, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    heard_second.open(&second, .{ .x = 20, .y = 20, .width = 400, .height = 300 }) catch |err| {
        first.close();
        loop();
        return err;
    };
    first.mark(1);
    second.mark(2);
    const found_second = findOpen(2);
    const found_first = findOpen(1);
    const found_none = findOpen(3);
    first.close();
    second.close();
    // Takes the quit message the closes left.
    loop();
    try std.testing.expectEqual(@as(?*anyopaque, second.hwnd), found_second);
    try std.testing.expectEqual(@as(?*anyopaque, first.hwnd), found_first);
    try std.testing.expectEqual(@as(?*anyopaque, null), found_none);
    // A closed window is found no more.
    try std.testing.expectEqual(@as(?*anyopaque, null), findOpen(2));
}

test "closing the window asks its owner first" {
    var heard: Heard = .{};
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    Guard.arm(&win);
    _ = PostMessageW(@ptrCast(win.hwnd), WM_CLOSE, 0, 0);
    loop();
    try std.testing.expect(!Guard.fired);
    try std.testing.expectEqual(@as(u32, 1), heard.close_requests);
    // The window was still there after the close was asked for; `close` ended it.
    try std.testing.expect(heard.still_there);
    try std.testing.expectEqual(@as(u32, 1), heard.closed);
}

test "the window's icon is the exe's" {
    var heard: Heard = .{};
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    const big = Probe.GetClassLongPtrW(@ptrCast(win.hwnd), Probe.GCLP_HICON);
    const small = Probe.GetClassLongPtrW(@ptrCast(win.hwnd), Probe.GCLP_HICONSM);
    win.close();
    loop();
    try std.testing.expect(big != 0);
    try std.testing.expect(small != 0);
}

test "the system's DPI is found without needing Windows 10 1607" {
    try std.testing.expect(systemDpi() >= 96);
}

test "the window tells its owner when it moves, minimises, changes theme, gets focus, ticks or Windows ends" {
    var heard: Heard = .{};
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    Guard.arm(&win);
    const h: HWND = @ptrCast(win.hwnd);
    // Sent straight to the window, so it never shows.
    _ = Probe.SendMessageW(h, WM_MOVE, 0, 0);
    _ = Probe.SendMessageW(h, WM_SIZE, SIZE_MINIMIZED, 0);
    const minimized_once = heard.last_minimized;
    _ = Probe.SendMessageW(h, WM_SIZE, SIZE_MINIMIZED, 0);
    _ = Probe.SendMessageW(h, WM_SIZE, SIZE_RESTORED, (300 << 16) | 400);
    _ = Probe.SendMessageW(h, WM_SETTINGCHANGE, 0, @bitCast(@intFromPtr(L("ImmersiveColorSet"))));
    _ = Probe.SendMessageW(h, WM_SETTINGCHANGE, 0, @bitCast(@intFromPtr(L("intl"))));
    _ = Probe.SendMessageW(h, WM_SETTINGCHANGE, 0, 0);
    _ = Probe.SendMessageW(h, WM_SETFOCUS, 0, 0);
    const may_end = Probe.SendMessageW(h, WM_QUERYENDSESSION, 0, 0);
    // The first tick wakes the window, which closes it.
    win.startTimer(10);
    loop();
    try std.testing.expect(!Guard.fired);
    try std.testing.expectEqual(@as(u32, 1), heard.moves);
    try std.testing.expectEqual(@as(?bool, true), minimized_once);
    // Minimised twice in a row is told once; shown again is told too.
    try std.testing.expectEqual(@as(u32, 2), heard.minimize_calls);
    try std.testing.expectEqual(@as(?bool, false), heard.last_minimized);
    // Only Windows' light or dark setting counts as a theme change.
    try std.testing.expectEqual(@as(u32, 1), heard.theme_changes);
    try std.testing.expectEqual(@as(u32, 1), heard.focuses);
    try std.testing.expectEqual(@as(u32, 1), heard.endings);
    // Windows may go on ending; the owner deals with its task.
    try std.testing.expectEqual(@as(isize, 1), may_end);
    try std.testing.expect(heard.ticks >= 1);
    try std.testing.expectEqual(@as(u32, 1), heard.closed);
}

test "a shutdown waits for what must finish, and Windows can say what that is" {
    const reason = "Saving the game and stopping the servers\u{2026}";
    var heard: Heard = .{ .must_finish = reason };
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    Guard.arm(&win);
    const h: HWND = @ptrCast(win.hwnd);
    var buffer: [512]u8 = undefined;
    const may_end = Probe.SendMessageW(h, WM_QUERYENDSESSION, 0, 0);
    const shown = try Probe.blockReason(&buffer, h);
    // Called off (another program's box, or the person's): nothing to wait for any more.
    _ = Probe.SendMessageW(h, WM_ENDSESSION, 0, 0);
    const ends_when_off = heard.ends;
    var off_buffer: [512]u8 = undefined;
    const shown_when_off = try Probe.blockReason(&off_buffer, h);
    // Again, and this time Windows goes on.
    _ = Probe.SendMessageW(h, WM_QUERYENDSESSION, 0, 0);
    _ = Probe.SendMessageW(h, WM_ENDSESSION, 1, 0);
    var end_buffer: [512]u8 = undefined;
    const shown_at_end = try Probe.blockReason(&end_buffer, h);
    // With nothing to finish, Windows is told nothing.
    heard.must_finish = null;
    _ = Probe.SendMessageW(h, WM_QUERYENDSESSION, 0, 0);
    var none_buffer: [512]u8 = undefined;
    const shown_for_none = try Probe.blockReason(&none_buffer, h);
    win.close();
    loop();
    try std.testing.expect(!Guard.fired);
    try std.testing.expectEqual(@as(isize, 1), may_end);
    try std.testing.expectEqualStrings(reason, shown orelse return error.NoReasonShown);
    try std.testing.expectEqual(@as(u32, 0), ends_when_off);
    try std.testing.expect(shown_when_off == null);
    try std.testing.expectEqual(@as(u32, 1), heard.ends);
    try std.testing.expect(shown_at_end == null);
    try std.testing.expect(shown_for_none == null);
}

test "Windows ends this program before the ones it started" {
    endFirst();
    var level: u32 = 0;
    var flags: u32 = 0;
    try std.testing.expect(Probe.GetProcessShutdownParameters(&level, &flags).toBool());
    // Above 0x280, what every program starts with: the servers' helper and the servers.
    try std.testing.expect(level > 0x280);
    try std.testing.expectEqual(@as(u32, 0), flags);
}

test "the window keeps its normal place as it moves, and its theme can change" {
    var heard: Heard = .{};
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 10, .y = 20, .width = 400, .height = 300 });
    const at_first = win.normalRect();
    _ = SetWindowPos(@ptrCast(win.hwnd), null, 30, 40, 500, 350, SWP_NOZORDER | SWP_NOACTIVATE);
    const moved = win.normalRect();
    const maximized = win.restoresMaximized();
    const minimized = win.isMinimized();
    // Hidden, so nothing shows; it only must not fail.
    win.setTheme(true, 0x17171b);
    win.setTheme(false, 0xf6f6f8);
    win.close();
    loop();
    try std.testing.expectEqual(Rect{ .x = 10, .y = 20, .width = 400, .height = 300 }, at_first);
    try std.testing.expectEqual(Rect{ .x = 30, .y = 40, .width = 500, .height = 350 }, moved);
    try std.testing.expect(!maximized);
    try std.testing.expect(!minimized);
    try std.testing.expect(heard.moves >= 1);
}

test "the window never paints over its page, and leaves Windows a background erase it can't do" {
    var heard: Heard = .{};
    var win: Window = undefined;
    try heard.open(&win, .{ .x = 0, .y = 0, .width = 400, .height = 300 });
    const h: HWND = @ptrCast(win.hwnd);
    const style: usize = @bitCast(GetWindowLongPtrW(h, Probe.GWL_STYLE));
    // An erase with no device context to paint on goes to Windows, which does nothing either.
    const erased = Probe.SendMessageW(h, WM_ERASEBKGND, 0, 0);
    win.close();
    loop();
    try std.testing.expect(style & WS_CLIPCHILDREN != 0);
    try std.testing.expectEqual(@as(isize, 0), erased);
}

test "every screen's work area is found, and the first window's place is on one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const areas = try workAreas(arena.allocator());
    try std.testing.expect(areas.len >= 1);
    for (areas) |area| try std.testing.expect(area.width > 0 and area.height > 0);
    // The first window's place is inside the main screen's work area, so it fits as it is.
    try std.testing.expectEqual(@as(?Rect, startPlacement()), fit(startPlacement(), areas));
}
