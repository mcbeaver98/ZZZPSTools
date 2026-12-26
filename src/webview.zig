//! WebView2, and only here: finding the WebView2 Runtime, and the COM host that shows a
//! page in a window. Nothing else in the program knows about WebView2.

// The notice below covers the interface layouts and IDs copied from the WebView2 SDK's
// WebView2.h. It is the SDK's LICENSE.txt, word for word.
//
// Copyright (C) Microsoft Corporation. All rights reserved.
//
// Redistribution and use in source and binary forms, with or without
// modification, are permitted provided that the following conditions are
// met:
//
//    * Redistributions of source code must retain the above copyright
// notice, this list of conditions and the following disclaimer.
//    * Redistributions in binary form must reproduce the above
// copyright notice, this list of conditions and the following disclaimer
// in the documentation and/or other materials provided with the
// distribution.
//    * The name of Microsoft Corporation, or the names of its contributors
// may not be used to endorse or promote products derived from this
// software without specific prior written permission.
//
// THIS SOFTWARE IS PROVIDED BY THE COPYRIGHT HOLDERS AND CONTRIBUTORS
// "AS IS" AND ANY EXPRESS OR IMPLIED WARRANTIES, INCLUDING, BUT NOT
// LIMITED TO, THE IMPLIED WARRANTIES OF MERCHANTABILITY AND FITNESS FOR
// A PARTICULAR PURPOSE ARE DISCLAIMED. IN NO EVENT SHALL THE COPYRIGHT
// OWNER OR CONTRIBUTORS BE LIABLE FOR ANY DIRECT, INDIRECT, INCIDENTAL,
// SPECIAL, EXEMPLARY, OR CONSEQUENTIAL DAMAGES (INCLUDING, BUT NOT
// LIMITED TO, PROCUREMENT OF SUBSTITUTE GOODS OR SERVICES; LOSS OF USE,
// DATA, OR PROFITS; OR BUSINESS INTERRUPTION) HOWEVER CAUSED AND ON ANY
// THEORY OF LIABILITY, WHETHER IN CONTRACT, STRICT LIABILITY, OR TORT
// (INCLUDING NEGLIGENCE OR OTHERWISE) ARISING IN ANY WAY OUT OF THE USE
// OF THIS SOFTWARE, EVEN IF ADVISED OF THE POSSIBILITY OF SUCH DAMAGE.

const std = @import("std");
const windows = std.os.windows;

/// How the runtime is present: installed on the PC, or a fixed folder the caller named.
pub const Kind = enum(i32) { installed = 0, fixed = 1 };

/// Where the runtime's DLL is, and how it got there. `dll` is owned by the allocator
/// given to the lookup.
pub const Runtime = struct { dll: []const u8, kind: Kind };

/// What the lookup found, before choosing. `folder` is `WEBVIEW2_BROWSER_EXECUTABLE_FOLDER`;
/// `machine` and `user` are the `EBWebView` value of WebView2's key under
/// `HKEY_LOCAL_MACHINE` and `HKEY_CURRENT_USER`.
pub const Places = struct {
    folder: ?[]const u8 = null,
    machine: ?[]const u8 = null,
    user: ?[]const u8 = null,
};

const dll_tail = "\\EBWebView\\x64\\EmbeddedBrowserWebView.dll";
const client_key = "SOFTWARE\\Microsoft\\EdgeUpdate\\ClientState\\{F3017226-FE2A-4295-8BDF-00C3A9A7E4C5}";

/// The first stable runtime. Older ones lack what the host needs.
const first_stable = [4]u32{ 86, 0, 616, 0 };

/// Whether the last part of `path` is a version a.b.c.d of at least `first_stable`.
fn versionOk(path: []const u8) bool {
    const trimmed = std.mem.trimEnd(u8, path, "\\/");
    const start = if (std.mem.lastIndexOfAny(u8, trimmed, "\\/")) |i| i + 1 else 0;
    var parts = std.mem.splitScalar(u8, trimmed[start..], '.');
    var version: [4]u32 = undefined;
    for (&version) |*part| {
        const text = parts.next() orelse return false;
        part.* = std.fmt.parseInt(u32, text, 10) catch return false;
    }
    if (parts.next() != null) return false;
    for (version, first_stable) |have, need| {
        if (have != need) return have > need;
    }
    return true;
}

fn dllIn(allocator: std.mem.Allocator, base: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, base, "\\/");
    return std.mem.concat(allocator, u8, &.{ trimmed, dll_tail });
}

/// Chooses the runtime from what was found, by the rules of Microsoft's own loader: a
/// non-empty `folder` wins unchecked, then the machine-wide install, then this user's.
/// Null when none qualifies. Whether the DLL is really there is for `present` to find out.
pub fn pick(allocator: std.mem.Allocator, places: Places) !?Runtime {
    if (places.folder) |folder| {
        if (folder.len > 0) return .{ .dll = try dllIn(allocator, folder), .kind = .fixed };
    }
    for ([_]?[]const u8{ places.machine, places.user }) |place| {
        const value = place orelse continue;
        if (versionOk(value)) return .{ .dll = try dllIn(allocator, value), .kind = .installed };
    }
    return null;
}

extern "advapi32" fn RegGetValueW(key: windows.HKEY, sub_key: ?[*:0]const u16, value: [*:0]const u16, flags: u32, kind: ?*u32, data: ?*anyopaque, size: ?*u32) callconv(.winapi) i32;

const RRF_RT_REG_SZ: u32 = 0x2;
const RRF_SUBKEY_WOW6432KEY: u32 = 0x20000;

/// The `EBWebView` string under `root`, or null when it can't be read.
fn readClient(allocator: std.mem.Allocator, root: windows.HKEY) !?[]u8 {
    const key = std.unicode.utf8ToUtf16LeStringLiteral(client_key);
    const name = std.unicode.utf8ToUtf16LeStringLiteral("EBWebView");
    const flags = RRF_RT_REG_SZ | RRF_SUBKEY_WOW6432KEY;
    var bytes: u32 = 0;
    if (RegGetValueW(root, key, name, flags, null, null, &bytes) != 0 or bytes < 2) return null;
    const units = try allocator.alloc(u16, bytes / 2 + 1);
    defer allocator.free(units);
    if (RegGetValueW(root, key, name, flags, null, units.ptr, &bytes) != 0) return null;
    var len = @min(bytes / 2, units.len);
    while (len > 0 and units[len - 1] == 0) len -= 1;
    return std.unicode.wtf16LeToWtf8Alloc(allocator, units[0..len]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
    };
}

/// Finds the WebView2 Runtime: `folder` (the value of `WEBVIEW2_BROWSER_EXECUTABLE_FOLDER`, if
/// set) and the registry, then `pick`. A registry value that can't be read counts as missing.
pub fn findRuntime(allocator: std.mem.Allocator, folder: ?[]const u8) !?Runtime {
    const machine = try readClient(allocator, windows.HKEY_LOCAL_MACHINE);
    defer if (machine) |m| allocator.free(m);
    const user = try readClient(allocator, windows.HKEY_CURRENT_USER);
    defer if (user) |u| allocator.free(u);
    return pick(allocator, .{ .folder = folder, .machine = machine, .user = user });
}

/// Whether `runtime`'s DLL loads and has WebView2's entry point, so the caller can say the
/// runtime is missing before it makes anything. The DLL stays loaded: `Host.start` uses it.
pub fn present(runtime: Runtime) bool {
    // UTF-16 never takes more units than UTF-8 takes bytes, so a path that fits as bytes fits.
    var dll: [windows.PATH_MAX_WIDE:0]u16 = undefined;
    if (runtime.dll.len >= dll.len) return false;
    const len = std.unicode.wtf8ToWtf16Le(&dll, runtime.dll) catch return false;
    dll[len] = 0;
    const module = LoadLibraryW(dll[0..len :0]) orelse return false;
    return GetProcAddress(module, "CreateWebViewEnvironmentWithOptionsInternal") != null;
}

// ---- The host ----

/// What a request is answered with.
pub const Served = union(enum) {
    bytes: struct { data: []const u8, mime: []const u8 },
    file: struct { path: []const u8, mime: []const u8 },
    refused,
};

/// What the host asks of whoever shows the page. Every callback runs on the window's
/// thread. Strings passed in, and anything made with `scratch`, last only until the
/// callback returns.
pub const Page = struct {
    context: *anyopaque,
    /// Every request the page makes, our page included, is answered from here.
    serve: *const fn (*anyopaque, scratch: std.mem.Allocator, uri: []const u8) Served,
    /// Whether the page may go to `uri`. For a new window it's only asked, so the
    /// answer can open the usual browser; no second window ever opens.
    allow: *const fn (*anyopaque, scratch: std.mem.Allocator, uri: []const u8) bool,
    /// A message the page posted, as JSON, and the paths of the files and folders it sent along
    /// (`chrome.webview.postMessageWithAdditionalObjects`, which is how a drop reaches us): none
    /// for most messages, and none on a runtime without that. They last only for the call.
    message: *const fn (*anyopaque, scratch: std.mem.Allocator, json: []const u8, dropped: []const []const u8) void,
    /// WebView2 is up and the page is about to load.
    ready: *const fn (*anyopaque, runtime_version: []const u8) void,
    /// WebView2 couldn't start; `code` is the HRESULT it gave.
    failed: *const fn (*anyopaque, code: u32) void,
    /// A part of WebView2 stopped. `kind` is WebView2's own number for it
    /// (`COREWEBVIEW2_PROCESS_FAILED_KIND`): 0 its browser part, so WebView2 is gone; 1 the
    /// page's renderer; 2 the page stopped answering; the others are helpers it restarts.
    process_failed: *const fn (*anyopaque, kind: u32) void,
};

/// WebView2 in a window, showing only what `page.serve` answers. Start it once, on the
/// window's thread, after OLE is set up there; the window's message loop runs everything.
pub const Host = struct {
    allocator: std.mem.Allocator,
    page: Page,
    /// The HRESULT behind `error.StartFailed`, or behind the last `page.failed`.
    code: u32 = 0,

    window: ?*anyopaque = null,
    start_uri: ?[:0]u16 = null,
    /// Emptied as each callback starts, so a window open for days doesn't grow.
    scratch: ?std.heap.ArenaAllocator = null,
    /// Callbacks under way; the scratch arena is emptied or freed only when none is.
    depth: u32 = 0,
    closed: bool = false,
    environment: ?*anyopaque = null,
    controller: ?*anyopaque = null,
    webview: ?*anyopaque = null,
    /// The colour `setBackground` was given, applied when the controller arrives.
    background: ?u32 = null,
    on_environment: EnvironmentDone = .{},
    on_controller: ControllerDone = .{},
    on_request: RequestHandler = .{},
    on_navigation: NavigationHandler = .{},
    on_new_window: NewWindowHandler = .{},
    on_message: MessageHandler = .{},
    on_process_failed: ProcessFailedHandler = .{},
    /// What the last message's additional objects were, for the opt-in test.
    probe: Probe = .{},

    /// Loads the runtime and starts WebView2 in `window`, with its working files in
    /// `data_folder`; `start_uri` is shown once it's ready. The rest happens in the
    /// window's message loop and ends in `page.ready` or `page.failed`. `self` must not
    /// move afterwards.
    ///
    /// `data_folder` must be a full path to a folder that exists and can be written:
    /// WebView2 shows a box of its own, outside our control, when it can't use it.
    pub fn start(self: *Host, runtime: Runtime, window: *anyopaque, data_folder: []const u8, start_uri: []const u8) error{ RuntimeMissing, StartFailed, OutOfMemory }!void {
        const dll = std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, runtime.dll) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidWtf8 => return error.RuntimeMissing,
        };
        defer self.allocator.free(dll);
        // It stays loaded: WebView2 runs from it for as long as the program does.
        const module = LoadLibraryW(dll) orelse return error.RuntimeMissing;
        const create: CreateEnvironment = @ptrCast(GetProcAddress(module, "CreateWebViewEnvironmentWithOptionsInternal") orelse return error.RuntimeMissing);

        const folder = try self.wideArgument(data_folder);
        defer self.allocator.free(folder);
        self.start_uri = try self.wideArgument(start_uri);
        errdefer {
            self.allocator.free(self.start_uri.?);
            self.start_uri = null;
        }
        self.scratch = .init(self.allocator);
        errdefer self.dropScratch();
        self.window = window;
        const hr = create(true, @intFromEnum(runtime.kind), folder, null, &self.on_environment);
        if (hr < 0) {
            self.code = @bitCast(hr);
            return error.StartFailed;
        }
    }

    fn wideArgument(self: *Host, text: []const u8) error{ StartFailed, OutOfMemory }![:0]u16 {
        return std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.InvalidWtf8 => {
                self.code = @bitCast(E_INVALIDARG);
                return error.StartFailed;
            },
        };
    }

    /// Fits the page to a window now `width` x `height`.
    pub fn resize(self: *Host, width: i32, height: i32) void {
        const controller = self.controller orelse return;
        putBounds(controller, .{ .left = 0, .top = 0, .right = width, .bottom = height });
    }

    // The window's calls below each say whether WebView2 took them, which only tests need.
    // Before WebView2 is ready and after `close` there's nothing to take them.

    /// The colour, 0xRRGGBB, WebView2 shows before the page draws and behind it. Before
    /// WebView2 is ready it's kept, applied when it is, and counts as taken.
    pub fn setBackground(self: *Host, rgb: u32) bool {
        if (self.closed) return false;
        self.background = rgb;
        const controller = self.controller orelse return true;
        return applyBackground(controller, rgb);
    }

    /// Tells WebView2 the window moved, so its drop-down lists and pop-ups open in the
    /// right place.
    pub fn moved(self: *Host) bool {
        const controller = self.controller orelse return false;
        return call(controller, 23) >= 0; // NotifyParentWindowPositionChanged
    }

    /// Shows or hides the page: hidden while the window is minimised, it does less work.
    pub fn show(self: *Host, visible: bool) bool {
        const controller = self.controller orelse return false;
        return putBool(controller, 4, visible) >= 0; // put_IsVisible
    }

    /// Moves the keyboard focus into the page.
    pub fn focus(self: *Host) bool {
        const controller = self.controller orelse return false;
        return slot(*const fn (*anyopaque, i32) callconv(.winapi) HRESULT, controller, 12)(controller, move_focus_programmatic) >= 0; // MoveFocus
    }

    /// Loads the page again, as after its renderer stopped.
    pub fn reload(self: *Host) bool {
        const webview = self.webview orelse return false;
        return call(webview, 31) >= 0; // Reload
    }

    /// Sends the page a message, which it gets as `event.data`. Nothing happens before
    /// WebView2 is ready.
    pub fn post(self: *Host, json: []const u8) void {
        const webview = self.webview orelse return;
        // Not the scratch arena: a callback may be using it.
        const text = std.unicode.wtf8ToWtf16LeAllocZ(self.allocator, json) catch return;
        defer self.allocator.free(text);
        _ = putText(webview, 32, text); // PostWebMessageAsJson
    }

    /// Closes WebView2 and lets everything go. Safe more than once, but never from inside
    /// a WebView2 callback: queue the close and wake the window, so it runs from the
    /// window's own message. The `Host` must outlive the window's message loop.
    pub fn close(self: *Host) void {
        if (self.closed) return;
        self.closed = true;
        if (self.controller) |controller| _ = call(controller, 24); // Close
        for ([_]?*anyopaque{ self.webview, self.controller, self.environment }) |object| {
            if (object) |o| release(o);
        }
        self.webview = null;
        self.controller = null;
        self.environment = null;
        if (self.start_uri) |uri| self.allocator.free(uri);
        self.start_uri = null;
        if (self.depth == 0) self.dropScratch();
    }

    fn dropScratch(self: *Host) void {
        if (self.scratch) |*arena| arena.deinit();
        self.scratch = null;
    }

    /// Starts a callback: the scratch arena, emptied unless another callback is still
    /// under way. Null once closed.
    fn enter(self: *Host) ?std.mem.Allocator {
        if (self.closed) return null;
        const arena = if (self.scratch) |*arena| arena else return null;
        if (self.depth == 0) _ = arena.reset(.retain_capacity);
        self.depth += 1;
        return arena.allocator();
    }

    fn leave(self: *Host) void {
        self.depth -= 1;
        if (self.depth == 0 and self.closed) self.dropScratch();
    }

    /// `hr` as an error, keeping it in `code`.
    fn check(self: *Host, hr: HRESULT) error{Failed}!void {
        if (hr >= 0) return;
        self.code = @bitCast(hr);
        return error.Failed;
    }

    fn useEnvironment(self: *Host, hr: HRESULT, made: ?*anyopaque) error{Failed}!void {
        try self.check(hr);
        const environment = made orelse return self.check(E_FAIL);
        addRef(environment);
        self.environment = environment;
        const create = slot(*const fn (*anyopaque, *anyopaque, *anyopaque) callconv(.winapi) HRESULT, environment, 3); // CreateCoreWebView2Controller
        try self.check(create(environment, self.window.?, &self.on_controller));
    }

    fn useController(self: *Host, hr: HRESULT, made: ?*anyopaque) error{Failed}!void {
        try self.check(hr);
        const controller = made orelse return self.check(E_FAIL);
        addRef(controller);
        self.controller = controller;
        var area: RECT = .{ .left = 0, .top = 0, .right = 0, .bottom = 0 };
        _ = GetClientRect(self.window.?, &area);
        putBounds(controller, area);
        // At once, before anything draws, so there's no white flash.
        if (self.background) |rgb| _ = applyBackground(controller, rgb);
        if (queryInterface(controller, &iid_controller4)) |controller4| {
            defer release(controller4);
            // On: a drop is the page's to see (it cancels every one, so nothing is ever opened);
            // its files reach us only through the page's own message.
            _ = putBool(controller4, 37, true); // put_AllowExternalDrop
        }
        var got: ?*anyopaque = null;
        try self.check(getObject(controller, 25, &got)); // get_CoreWebView2
        const webview = got orelse return self.check(E_FAIL);
        self.webview = webview;
        try self.configure(webview);
        // Any of these missing would let the page reach past `page`, so each one must work.
        try self.check(addHandler(webview, 55, &self.on_request)); // add_WebResourceRequested
        try self.check(addHandler(webview, 7, &self.on_navigation)); // add_NavigationStarting
        try self.check(addHandler(webview, 44, &self.on_new_window)); // add_NewWindowRequested
        try self.check(addHandler(webview, 34, &self.on_message)); // add_WebMessageReceived
        try self.check(putTextNumber(webview, 57, L("*"), all_requests)); // AddWebResourceRequestedFilter
        // Not a guard like those, but every runtime has it, so it must work too.
        try self.check(addHandler(webview, 25, &self.on_process_failed)); // add_ProcessFailed

        const scratch = self.enter() orelse return;
        defer self.leave();
        const version = getText(scratch, self.environment.?, 5) orelse ""; // get_BrowserVersionString
        self.page.ready(self.page.context, version);
        if (self.closed) return;
        try self.check(putText(webview, 5, self.start_uri.?)); // Navigate
    }

    /// The settings a page of our own wants; a setting this runtime lacks is skipped.
    fn configure(self: *Host, webview: *anyopaque) error{Failed}!void {
        var got: ?*anyopaque = null;
        try self.check(getObject(webview, 3, &got)); // get_Settings
        const settings = got orelse return self.check(E_FAIL);
        defer release(settings);
        _ = putBool(settings, 10, false); // put_IsStatusBarEnabled
        _ = putBool(settings, 12, builtin.mode == .debug); // put_AreDevToolsEnabled: Debug builds only
        _ = putBool(settings, 14, false); // put_AreDefaultContextMenusEnabled
        if (queryInterface(settings, &iid_settings3)) |settings3| {
            defer release(settings3);
            _ = putBool(settings3, 24, false); // put_AreBrowserAcceleratorKeysEnabled
        }
        if (queryInterface(settings, &iid_settings4)) |settings4| {
            defer release(settings4);
            _ = putBool(settings4, 26, false); // put_IsPasswordAutosaveEnabled
            _ = putBool(settings4, 28, false); // put_IsGeneralAutofillEnabled
        }
        // SmartScreen: a page of our own has nothing to check, and it would send its
        // addresses to Microsoft.
        if (queryInterface(settings, &iid_settings8)) |settings8| {
            defer release(settings8);
            _ = putBool(settings8, 36, false); // put_IsReputationCheckingRequired
        }
    }

    /// Answers a request with what `page.serve` said.
    fn respond(self: *Host, scratch: std.mem.Allocator, args: *anyopaque, served: Served) void {
        const environment = self.environment orelse return;
        var stream: ?*anyopaque = null;
        var headers: ?[:0]u16 = null;
        switch (served) {
            .refused => {},
            .bytes => |bytes| {
                headers = okHeaders(scratch, bytes.mime);
                if (headers != null) stream = memoryStream(bytes.data);
            },
            .file => |file| {
                headers = okHeaders(scratch, file.mime);
                if (headers != null) stream = fileStream(scratch, file.path);
            },
        }
        const status: i32 = if (served == .refused) 403 else if (stream == null) 404 else 200;
        if (status == 404) stream = memoryStream("Not found");
        if (status == 403) stream = memoryStream("Blocked");
        defer if (stream) |s| release(s);
        const reason = switch (status) {
            200 => L("OK"),
            404 => L("Not found"),
            else => L("Blocked"),
        };
        const head: [*:0]const u16 = if (status == 200) headers.?.ptr else L("Content-Type: text/plain; charset=utf-8");
        var response: ?*anyopaque = null;
        const create = slot(*const fn (*anyopaque, ?*anyopaque, i32, [*:0]const u16, [*:0]const u16, *?*anyopaque) callconv(.winapi) HRESULT, environment, 4); // CreateWebResourceResponse
        if (create(environment, stream, status, reason, head, &response) < 0) return;
        const made = response orelse return;
        defer release(made);
        _ = slot(*const fn (*anyopaque, *anyopaque) callconv(.winapi) HRESULT, args, 5)(args, made); // put_Response
    }
};

/// The page's rules: everything comes from ZZZPSTools' own files, and a script only from a file of
/// its own, never written into the page (names and texts from other sites are drawn there). Styles
/// may be: parts.js gives sizes and the game's colours that way.
const page_rules = "default-src 'self' data:; script-src 'self'; style-src 'self' 'unsafe-inline'";

fn okHeaders(scratch: std.mem.Allocator, mime: []const u8) ?[:0]u16 {
    const text = std.fmt.allocPrint(scratch, "Content-Type: {s}\r\nContent-Security-Policy: {s}", .{ mime, page_rules }) catch return null;
    return std.unicode.wtf8ToWtf16LeAllocZ(scratch, text) catch null;
}

/// A stream holding a copy of `data`, or null.
fn memoryStream(data: []const u8) ?*anyopaque {
    const len = std.math.cast(u32, data.len) orelse return null;
    return SHCreateMemStream(if (len == 0) null else data.ptr, len);
}

/// A stream reading the file at `path`, or null when it can't be opened.
fn fileStream(scratch: std.mem.Allocator, path: []const u8) ?*anyopaque {
    const wide = std.unicode.wtf8ToWtf16LeAllocZ(scratch, path) catch return null;
    var stream: ?*anyopaque = null;
    if (SHCreateStreamOnFileEx(wide, STGM_READ | STGM_SHARE_DENY_WRITE, 0, .FALSE, null, &stream) < 0) return null;
    return stream;
}

// The handlers WebView2 calls back.

fn environmentDone(host: *Host, hr: HRESULT, environment: ?*anyopaque) void {
    if (host.closed) return;
    host.useEnvironment(hr, environment) catch host.page.failed(host.page.context, host.code);
}

fn controllerDone(host: *Host, hr: HRESULT, controller: ?*anyopaque) void {
    if (host.closed) {
        // Closed while it was being made: close it at once.
        if (controller) |c| _ = call(c, 24); // Close
        return;
    }
    host.useController(hr, controller) catch host.page.failed(host.page.context, host.code);
}

fn requested(host: *Host, _: ?*anyopaque, event: ?*anyopaque) void {
    const args = event orelse return;
    const scratch = host.enter() orelse return;
    defer host.leave();
    const served: Served = served: {
        var got: ?*anyopaque = null;
        if (getObject(args, 3, &got) < 0) break :served .refused; // get_Request
        const request = got orelse break :served .refused;
        defer release(request);
        const uri = getText(scratch, request, 3) orelse break :served .refused; // get_Uri
        break :served host.page.serve(host.page.context, scratch, uri);
    };
    if (host.closed) return;
    host.respond(scratch, args, served);
}

fn navigating(host: *Host, _: ?*anyopaque, event: ?*anyopaque) void {
    const args = event orelse return;
    const allowed = allowed: {
        const scratch = host.enter() orelse break :allowed false;
        defer host.leave();
        const uri = getText(scratch, args, 3) orelse break :allowed false; // get_Uri
        break :allowed host.page.allow(host.page.context, scratch, uri);
    };
    if (!allowed) _ = putBool(args, 8, true); // put_Cancel
}

fn newWindow(host: *Host, _: ?*anyopaque, event: ?*anyopaque) void {
    const args = event orelse return;
    // Handled, always: no second window ever opens.
    defer _ = putBool(args, 6, true); // put_Handled
    const scratch = host.enter() orelse return;
    defer host.leave();
    const uri = getText(scratch, args, 3) orelse return; // get_Uri
    _ = host.page.allow(host.page.context, scratch, uri);
}

fn messaged(host: *Host, _: ?*anyopaque, event: ?*anyopaque) void {
    const args = event orelse return;
    const scratch = host.enter() orelse return;
    defer host.leave();
    const json = getText(scratch, args, 4) orelse return; // get_WebMessageAsJson
    const dropped = droppedPaths(scratch, args, &host.probe);
    host.page.message(host.page.context, scratch, json, dropped);
}

/// What `droppedPaths` found, for the opt-in test: whether the runtime has the newer interfaces
/// and answered, and how many objects came with the last message and how many gave a path. A
/// message sent with no objects may give a null collection, which counts as none.
pub const Probe = struct { has_interfaces: bool = false, objects: u32 = 0, paths: u32 = 0 };

/// The paths of the files and folders sent with a message (its additional objects), made with
/// `scratch`. A runtime without the newer interfaces, a message with none, an object that isn't
/// a file or folder and a path that can't be read all give nothing for that part. Every COM object
/// asked for is released here.
fn droppedPaths(scratch: std.mem.Allocator, args: *anyopaque, probe: *Probe) []const []const u8 {
    probe.* = .{};
    const args2 = queryInterface(args, &iid_message_args2) orelse return &.{};
    defer release(args2);
    var got: ?*anyopaque = null;
    if (getObject(args2, 6, &got) < 0) return &.{}; // get_AdditionalObjects
    probe.has_interfaces = true;
    const objects = got orelse return &.{};
    defer release(objects);
    var count: u32 = 0;
    if (slot(*const fn (*anyopaque, *u32) callconv(.winapi) HRESULT, objects, 3)(objects, &count) < 0) return &.{}; // get_Count
    probe.objects = count;
    var paths: std.ArrayList([]const u8) = .empty;
    var i: u32 = 0;
    while (i < count) : (i += 1) {
        var object: ?*anyopaque = null;
        // An entry is null when the page passed null or undefined.
        if (slot(*const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT, objects, 4)(objects, i, &object) < 0) continue; // GetValueAtIndex
        const entry = object orelse continue;
        defer release(entry);
        const path = pathOf(scratch, entry) orelse continue;
        paths.append(scratch, path) catch return &.{};
    }
    probe.paths = @intCast(paths.items.len);
    return paths.items;
}

/// The path of a dropped object. A drop comes as a File (a folder too); a file system handle is
/// still read if one is ever sent.
fn pathOf(scratch: std.mem.Allocator, entry: *anyopaque) ?[]u8 {
    if (queryInterface(entry, &iid_file_system_handle)) |handle| {
        defer release(handle);
        return getText(scratch, handle, 4); // get_Path (get_Kind is 3)
    }
    if (queryInterface(entry, &iid_file)) |file| {
        defer release(file);
        return getText(scratch, file, 3); // get_Path
    }
    return null;
}

fn processFailed(host: *Host, _: ?*anyopaque, event: ?*anyopaque) void {
    if (host.closed) return;
    const args = event orelse return;
    var kind: i32 = 0;
    if (slot(*const fn (*anyopaque, *i32) callconv(.winapi) HRESULT, args, 3)(args, &kind) < 0) return; // get_ProcessFailedKind
    host.page.process_failed(host.page.context, @bitCast(kind));
}

/// A COM object WebView2 calls back: `QueryInterface`, `AddRef`, `Release`, `Invoke`.
/// It is the field `field` of a `Host`, which owns it, so `AddRef` and `Release` count
/// nothing; `run` gets the host.
fn Callback(comptime iid: GUID, comptime field: []const u8, comptime First: type, comptime run: fn (*Host, First, ?*anyopaque) void) type {
    return extern struct {
        table: *const Table = &methods,

        const Self = @This();
        const Table = extern struct {
            QueryInterface: *const fn (*Self, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT,
            AddRef: *const fn (*Self) callconv(.winapi) u32,
            Release: *const fn (*Self) callconv(.winapi) u32,
            Invoke: *const fn (*Self, First, ?*anyopaque) callconv(.winapi) HRESULT,
        };
        const methods: Table = .{ .QueryInterface = queryInterfaceOf, .AddRef = count, .Release = count, .Invoke = invoke };

        fn queryInterfaceOf(self: *Self, wanted: *const GUID, out: *?*anyopaque) callconv(.winapi) HRESULT {
            if (std.meta.eql(wanted.*, iid) or std.meta.eql(wanted.*, iid_unknown)) {
                out.* = self;
                return S_OK;
            }
            out.* = null;
            return E_NOINTERFACE;
        }

        fn count(_: *Self) callconv(.winapi) u32 {
            return 1;
        }

        fn invoke(self: *Self, first: First, second: ?*anyopaque) callconv(.winapi) HRESULT {
            run(@fieldParentPtr(field, self), first, second);
            return S_OK;
        }
    };
}

const EnvironmentDone = Callback(iid_environment_done, "on_environment", HRESULT, environmentDone);
const ControllerDone = Callback(iid_controller_done, "on_controller", HRESULT, controllerDone);
const RequestHandler = Callback(iid_request_handler, "on_request", ?*anyopaque, requested);
const NavigationHandler = Callback(iid_navigation_handler, "on_navigation", ?*anyopaque, navigating);
const NewWindowHandler = Callback(iid_new_window_handler, "on_new_window", ?*anyopaque, newWindow);
const MessageHandler = Callback(iid_message_handler, "on_message", ?*anyopaque, messaged);
const ProcessFailedHandler = Callback(iid_process_failed_handler, "on_process_failed", ?*anyopaque, processFailed);

// ---- COM, the WebView2 way ----
// A method is called through its slot in the object's function table, counting
// `QueryInterface` as 0, typed at the call. The slots and IDs are WebView2.h's.

const builtin = @import("builtin");
const BOOL = windows.BOOL;
const GUID = windows.GUID;
const HRESULT = i32;
const L = std.unicode.utf8ToUtf16LeStringLiteral;

const S_OK: HRESULT = 0;
const E_FAIL: HRESULT = @bitCast(@as(u32, 0x80004005));
const E_NOINTERFACE: HRESULT = @bitCast(@as(u32, 0x80004002));
const E_INVALIDARG: HRESULT = @bitCast(@as(u32, 0x80070057));
const STGM_READ: u32 = 0x0;
const STGM_SHARE_DENY_WRITE: u32 = 0x20;
/// `COREWEBVIEW2_WEB_RESOURCE_CONTEXT_ALL`: every kind of request.
const all_requests: i32 = 0;
/// `COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC`: focus moved by the program, not by Tab.
const move_focus_programmatic: i32 = 0;

const iid_unknown = GUID.parse("{00000000-0000-0000-C000-000000000046}");
const iid_environment_done = GUID.parse("{4E8A3389-C9D8-4BD2-B6B5-124FEE6CC14D}");
const iid_controller_done = GUID.parse("{6C4819F3-C9B7-4260-8127-C9F5BDE7F68C}");
const iid_request_handler = GUID.parse("{AB00B74C-15F1-4646-80E8-E76341D25D71}");
const iid_navigation_handler = GUID.parse("{9ADBE429-F36D-432B-9DDC-F8881FBD76E3}");
const iid_new_window_handler = GUID.parse("{D4C185FE-C81C-4989-97AF-2D3FA7AB5651}");
const iid_message_handler = GUID.parse("{57213F19-00E6-49FA-8E07-898EA01ECBD2}");
const iid_process_failed_handler = GUID.parse("{79E0AEA4-990B-42D9-AA1D-0FCC2E5BC7F1}");
const iid_controller2 = GUID.parse("{C979903E-D4CA-4228-92EB-47EE3FA96EAB}");
const iid_controller4 = GUID.parse("{97D418D5-A426-4E49-A151-E1A10F327D9E}");
// ICoreWebView2WebMessageReceivedEventArgs2: get_AdditionalObjects is slot 6 (the base interface
// has get_Source 3, get_WebMessageAsJson 4, TryGetWebMessageAsString 5).
const iid_message_args2 = GUID.parse("{06FC7AB7-C90C-4297-9389-33CA01CF6D5E}");
// ICoreWebView2ObjectCollectionView: get_Count 3, GetValueAtIndex 4 (no IID is needed: it is what
// get_AdditionalObjects hands out).
// ICoreWebView2File: get_Path 3.
const iid_file = GUID.parse("{F2C19559-6BC1-4583-A757-90021BE9AFEC}");
// ICoreWebView2FileSystemHandle: get_Kind 3, get_Path 4.
const iid_file_system_handle = GUID.parse("{C65100AC-0DE2-5551-A362-23D9BD1D0E1F}");
const iid_settings3 = GUID.parse("{FDB5AB74-AF33-4854-84F0-0A631DEB5EBA}");
const iid_settings4 = GUID.parse("{CB56846C-4168-4D53-B04F-03B6D6796FF2}");
const iid_settings8 = GUID.parse("{9E6B0E8F-86AD-4E81-8147-A9B5EDB68650}");

/// `CreateWebViewEnvironmentWithOptionsInternal`, the runtime DLL's own entry point.
const CreateEnvironment = *const fn (bool, i32, ?[*:0]const u16, ?*anyopaque, *anyopaque) callconv(.winapi) HRESULT;

const RECT = extern struct { left: i32, top: i32, right: i32, bottom: i32 };

fn slot(comptime F: type, object: *anyopaque, index: usize) F {
    const table: [*]const *const anyopaque = @as(*const [*]const *const anyopaque, @ptrCast(@alignCast(object))).*;
    return @ptrCast(table[index]);
}

fn queryInterface(object: *anyopaque, iid: *const GUID) ?*anyopaque {
    var out: ?*anyopaque = null;
    const hr = slot(*const fn (*anyopaque, *const GUID, *?*anyopaque) callconv(.winapi) HRESULT, object, 0)(object, iid, &out);
    return if (hr >= 0) out else null;
}

fn addRef(object: *anyopaque) void {
    _ = slot(*const fn (*anyopaque) callconv(.winapi) u32, object, 1)(object);
}

fn release(object: *anyopaque) void {
    _ = slot(*const fn (*anyopaque) callconv(.winapi) u32, object, 2)(object);
}

/// A method with no arguments.
fn call(object: *anyopaque, index: usize) HRESULT {
    return slot(*const fn (*anyopaque) callconv(.winapi) HRESULT, object, index)(object);
}

/// A getter that hands out an object, which the caller then releases.
fn getObject(object: *anyopaque, index: usize, out: *?*anyopaque) HRESULT {
    return slot(*const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT, object, index)(object, out);
}

/// A getter that hands out a string, returned as UTF-8 made with `scratch`; WebView2's
/// copy is freed here. Null when there's none.
fn getText(scratch: std.mem.Allocator, object: *anyopaque, index: usize) ?[]u8 {
    var text: ?[*:0]u16 = null;
    const hr = slot(*const fn (*anyopaque, *?[*:0]u16) callconv(.winapi) HRESULT, object, index)(object, &text);
    defer CoTaskMemFree(text);
    if (hr < 0) return null;
    const got = text orelse return null;
    return std.unicode.wtf16LeToWtf8Alloc(scratch, std.mem.span(got)) catch null;
}

fn putBool(object: *anyopaque, index: usize, value: bool) HRESULT {
    return slot(*const fn (*anyopaque, BOOL) callconv(.winapi) HRESULT, object, index)(object, if (value) .TRUE else .FALSE);
}

fn putText(object: *anyopaque, index: usize, text: [*:0]const u16) HRESULT {
    return slot(*const fn (*anyopaque, [*:0]const u16) callconv(.winapi) HRESULT, object, index)(object, text);
}

fn putTextNumber(object: *anyopaque, index: usize, text: [*:0]const u16, number: i32) HRESULT {
    return slot(*const fn (*anyopaque, [*:0]const u16, i32) callconv(.winapi) HRESULT, object, index)(object, text, number);
}

/// `add_*`: the handler, and a token to take it off again, which nothing needs: closing
/// the controller takes every handler off.
fn addHandler(object: *anyopaque, index: usize, handler: *anyopaque) HRESULT {
    var token: i64 = 0;
    return slot(*const fn (*anyopaque, *anyopaque, *i64) callconv(.winapi) HRESULT, object, index)(object, handler, &token);
}

/// `put_Bounds`, which takes the `RECT` itself.
fn putBounds(controller: *anyopaque, area: RECT) void {
    _ = slot(*const fn (*anyopaque, RECT) callconv(.winapi) HRESULT, controller, 6)(controller, area);
}

/// `COREWEBVIEW2_COLOR`, passed by value.
const Color = extern struct { a: u8, r: u8, g: u8, b: u8 };

/// 0xRRGGBB as WebView2's colour, opaque: WebView2 takes no other see-through amount.
fn colorOf(rgb: u32) Color {
    return .{ .a = 255, .r = @truncate(rgb >> 16), .g = @truncate(rgb >> 8), .b = @truncate(rgb) };
}

/// `put_DefaultBackgroundColor`, which a runtime without `ICoreWebView2Controller2` lacks.
fn applyBackground(controller: *anyopaque, rgb: u32) bool {
    const controller2 = queryInterface(controller, &iid_controller2) orelse return false;
    defer release(controller2);
    return slot(*const fn (*anyopaque, Color) callconv(.winapi) HRESULT, controller2, 27)(controller2, colorOf(rgb)) >= 0;
}

extern "kernel32" fn LoadLibraryW(name: [*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(m: *anyopaque, name: [*:0]const u8) callconv(.winapi) ?*const anyopaque;
extern "ole32" fn CoTaskMemFree(memory: ?*anyopaque) callconv(.winapi) void;
extern "shlwapi" fn SHCreateMemStream(data: ?[*]const u8, len: u32) callconv(.winapi) ?*anyopaque;
extern "shlwapi" fn SHCreateStreamOnFileEx(path: [*:0]const u16, mode: u32, attributes: u32, create: BOOL, template: ?*anyopaque, stream: *?*anyopaque) callconv(.winapi) HRESULT;
extern "user32" fn GetClientRect(window: *anyopaque, area: *RECT) callconv(.winapi) BOOL;

test "the runtime is found where Microsoft's own loader looks" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const machine = "C:\\Program Files (x86)\\Microsoft\\EdgeWebView\\Application\\156.0.4314.58";
    const installed = (try pick(a, .{ .machine = machine })).?;
    try std.testing.expectEqualStrings(machine ++ "\\EBWebView\\x64\\EmbeddedBrowserWebView.dll", installed.dll);
    try std.testing.expectEqual(Kind.installed, installed.kind);
    // Installed for this Windows user only.
    const user = "C:\\Users\\Pat\\AppData\\Local\\Microsoft\\EdgeWebView\\Application\\150.0.3179.73";
    try std.testing.expectEqualStrings(user ++ "\\EBWebView\\x64\\EmbeddedBrowserWebView.dll", (try pick(a, .{ .user = user })).?.dll);
    // WEBVIEW2_BROWSER_EXECUTABLE_FOLDER wins, as with the official loader.
    const fixed = (try pick(a, .{ .folder = "D:\\Runtime ü\\", .machine = machine })).?;
    try std.testing.expectEqualStrings("D:\\Runtime ü\\EBWebView\\x64\\EmbeddedBrowserWebView.dll", fixed.dll);
    try std.testing.expectEqual(Kind.fixed, fixed.kind);
    // Set but empty: ignored.
    try std.testing.expectEqual(Kind.installed, (try pick(a, .{ .folder = "", .machine = machine })).?.kind);
}

test "no runtime, or one too old or unreadable, counts as none" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect((try pick(a, .{})) == null);
    try std.testing.expect((try pick(a, .{ .machine = "" })) == null);
    try std.testing.expect((try pick(a, .{ .machine = "C:\\WebView\\85.0.564.44" })) == null);
    try std.testing.expect((try pick(a, .{ .machine = "C:\\WebView\\Application" })) == null);
    try std.testing.expect((try pick(a, .{ .machine = "C:\\WebView\\156.0.x.58" })) == null);
    // Too old for everyone, fine for this user: this user's.
    const user = "C:\\Users\\Pat\\WebView\\120.0.2210.91";
    try std.testing.expectEqualStrings(user ++ "\\EBWebView\\x64\\EmbeddedBrowserWebView.dll", (try pick(a, .{ .machine = "C:\\WebView\\80.0.361.0", .user = user })).?.dll);
}

test "the registry lookup compiles" {
    // Not called: the registry is the PC's, not made-up data. Naming it makes Zig check it.
    _ = &findRuntime;
}

test "a runtime whose DLL isn't really there counts as missing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "Runtime ü", .default_dir);
    // WEBVIEW2_BROWSER_EXECUTABLE_FOLDER naming an empty folder.
    const empty = try tmp.dir.realPathFileAlloc(io, "Runtime ü", a);
    try std.testing.expect(!present((try pick(a, .{ .folder = empty })).?));
    // A runtime the registry names, since uninstalled.
    const gone = try std.fs.path.join(a, &.{ empty, "156.0.4314.58", "EBWebView", "x64", "EmbeddedBrowserWebView.dll" });
    try std.testing.expect(!present(.{ .dll = gone, .kind = .installed }));
    // A DLL without WebView2's entry point.
    try std.testing.expect(!present(.{ .dll = "kernel32.dll", .kind = .fixed }));
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(Host);
    // GUID.parse gives the header's own form of an ID.
    try std.testing.expectEqual(GUID{ .Data1 = 0x4e8a3389, .Data2 = 0xc9d8, .Data3 = 0x4bd2, .Data4 = .{ 0xb6, 0xb5, 0x12, 0x4f, 0xee, 0x6c, 0xc1, 0x4d } }, iid_environment_done);
}

test "a page's scripts come only from ZZZPSTools' own files" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const headers = try std.unicode.wtf16LeToWtf8Alloc(a, okHeaders(a, "text/html") orelse return error.NoHeaders);
    try std.testing.expectEqualStrings("Content-Type: text/html\r\nContent-Security-Policy: default-src 'self' data:; script-src 'self'; style-src 'self' 'unsafe-inline'", headers);
}

test "the page's background colour reaches WebView2 opaque, in its own byte order" {
    try std.testing.expectEqual(@as(usize, 4), @sizeOf(Color));
    try std.testing.expectEqual(Color{ .a = 255, .r = 0xf6, .g = 0xf6, .b = 0xf8 }, colorOf(0xf6f6f8));
    try std.testing.expectEqual(Color{ .a = 255, .r = 0x17, .g = 0x17, .b = 0x1b }, colorOf(0x17171b));
}

/// A page side for the opt-in tests: it records what the host asks and answers.
const Trial = struct {
    const window = @import("window.zig");
    const processes = @import("win.zig");
    const origin = "https://zzzpstools.localhost";
    const away = "https://example.com/";
    const page_html =
        \\<!doctype html><html><head><meta charset="utf-8"><title>WebView2 test</title></head><body>
        \\<div id="styled" style="width:123px"></div>
        \\<script>window.written = "ran";</script>
        \\<script src="/page.js"></script></body></html>
    ;
    const page_js =
        \\const view = window.chrome.webview;
        \\const picture = new Promise(done => {
        \\  const img = new Image();
        \\  img.onload = () => done("loaded " + img.naturalWidth + "x" + img.naturalHeight);
        \\  img.onerror = () => done("error");
        \\  img.src = "/images/dot.png";
        \\  document.body.appendChild(img);
        \\});
        \\view.addEventListener("message", async event => {
        \\  if (event.data.kind !== "pong") return;
        \\  const fetched = await fetch("https://example.com/").then(() => "ok", () => "failed");
        \\  const own = await fetch("/nothing-here").then(answer => answer.status, () => "failed");
        \\  const width = document.getElementById("styled").offsetWidth;
        \\  view.postMessage({ kind: "results", img: await picture, fetch: fetched, own: own, written: window.written || "blocked", width: width });
        \\  location.href = "https://example.com/";
        \\});
        \\try { view.postMessageWithAdditionalObjects({ kind: "drop-none" }, []); } catch (err) { }
        \\view.postMessage({ kind: "hello" });
    ;

    /// For what's recorded; freed all at once by the test.
    record: std.mem.Allocator,
    /// The folder `dot.png` is served from.
    images: []const u8 = "",
    host: Host,
    win: window.Window = undefined,
    to_serve: std.ArrayList([]const u8) = .empty,
    to_allow: std.ArrayList([]const u8) = .empty,
    version: ?[]const u8 = null,
    results: ?[]const u8 = null,
    /// What a message sent with an empty list of additional objects reached us as.
    drop_none: ?Seen = null,
    failures: u32 = 0,
    code: u32 = 0,
    /// The host's window calls WebView2 refused, by name.
    refused: std.ArrayList([]const u8) = .empty,
    /// WebView2's background colour when it was ready, and after it was set again then.
    background_at_ready: ?u32 = null,
    background_after: ?u32 = null,
    /// WebView2's browser process, waited for before its data folder may be deleted.
    browser: ?windows.HANDLE = null,
    started: bool = false,
    browser_gone: bool = false,

    const Seen = struct { probe: Probe, paths: usize };

    fn init(record: std.mem.Allocator) Trial {
        return .{ .record = record, .host = .{ .allocator = std.testing.allocator, .page = undefined } };
    }

    /// Whether the data folder may be deleted: no browser was started, or it has ended. A
    /// browser that finds its folder gone shows its own box, which a test must never do.
    fn mayDelete(self: *const Trial) bool {
        return !self.started or self.browser_gone;
    }

    /// Leaves the temporary folder where it is, closing only its handles.
    fn keepFolder(tmp: *std.testing.TmpDir) void {
        tmp.dir.close(std.testing.io);
        tmp.parent_dir.close(std.testing.io);
    }

    /// Waits for WebView2's browser process to end after the window closed.
    fn waitForBrowser(self: *Trial) void {
        const browser = self.browser orelse return;
        self.browser_gone = processes.wait(browser, 15_000);
        windows.CloseHandle(browser);
        self.browser = null;
    }

    /// Opens the hidden window and starts WebView2 in it, then runs messages until the
    /// window closes, or fails after 20 seconds, and waits for the browser to end.
    /// `self` must not move.
    fn run(self: *Trial, data_folder: []const u8) !void {
        self.host.page = .{ .context = self, .serve = serve, .allow = allow, .message = message, .ready = ready, .failed = failed, .process_failed = crashed };
        const runtime = (try findRuntime(self.record, null)) orelse return error.NoWebView2Runtime;
        if (CoInitializeEx(null, COINIT_APARTMENTTHREADED) < 0) return error.ComNotReady;
        try self.win.create("ZZZPSTools", .{ .x = 0, .y = 0, .width = 400, .height = 300 }, false, .{ .dark = true, .background = 0x17171b }, .{
            .context = self,
            .resized = resized,
            .wake = wake,
            .closing = closing,
            .close_requested = wake,
            .moved = nothing,
            .minimized = nothingBool,
            .theme_changed = nothing,
            .focused = nothing,
            .tick = nothing,
            .ending = nothingToFinish,
            .ended = nothing,
        });
        Guard.fired = false;
        _ = SetTimer(@ptrCast(self.win.hwnd), 1, 20_000, Guard.onTimer);
        // Kept until WebView2 is ready, then applied.
        self.expect(self.host.setBackground(0x17171b), "setBackground before start");
        self.started = true;
        self.host.start(runtime, self.win.hwnd, data_folder, origin ++ "/") catch |err| {
            self.win.close();
            window.loop();
            return err;
        };
        window.loop();
        self.waitForBrowser();
        if (Guard.fired) return error.TimedOut;
    }

    fn get(context: *anyopaque) *Trial {
        return @ptrCast(@alignCast(context));
    }

    fn keep(self: *Trial, list: *std.ArrayList([]const u8), text: []const u8) void {
        const copy = self.record.dupe(u8, text) catch return;
        list.append(self.record, copy) catch {};
    }

    fn serve(context: *anyopaque, scratch: std.mem.Allocator, uri: []const u8) Served {
        const self = get(context);
        self.keep(&self.to_serve, uri);
        if (std.mem.eql(u8, uri, origin ++ "/")) return .{ .bytes = .{ .data = page_html, .mime = "text/html; charset=utf-8" } };
        if (std.mem.eql(u8, uri, origin ++ "/page.js")) return .{ .bytes = .{ .data = page_js, .mime = "text/javascript; charset=utf-8" } };
        if (std.mem.eql(u8, uri, origin ++ "/images/dot.png")) {
            const path = std.fmt.allocPrint(scratch, "{s}\\dot.png", .{self.images}) catch return .refused;
            return .{ .file = .{ .path = path, .mime = "image/png" } };
        }
        return .refused;
    }

    fn allow(context: *anyopaque, _: std.mem.Allocator, uri: []const u8) bool {
        const self = get(context);
        self.keep(&self.to_allow, uri);
        if (std.mem.eql(u8, uri, away)) self.finishIfDone();
        return std.mem.eql(u8, uri, origin ++ "/");
    }

    fn message(context: *anyopaque, _: std.mem.Allocator, json: []const u8, dropped: []const []const u8) void {
        const self = get(context);
        if (std.mem.eql(u8, json, "{\"kind\":\"drop-none\"}")) {
            self.drop_none = .{ .probe = self.host.probe, .paths = dropped.len };
        }
        if (std.mem.eql(u8, json, "{\"kind\":\"hello\"}")) self.host.post("{\"kind\":\"pong\"}");
        if (std.mem.startsWith(u8, json, "{\"kind\":\"results\"")) {
            self.results = self.record.dupe(u8, json) catch null;
            self.finishIfDone();
        }
    }

    fn ready(context: *anyopaque, runtime_version: []const u8) void {
        const self = get(context);
        self.version = self.record.dupe(u8, runtime_version) catch null;
        const webview = self.host.webview orelse return;
        var pid: u32 = 0;
        const get_pid = slot(*const fn (*anyopaque, *u32) callconv(.winapi) HRESULT, webview, 37); // get_BrowserProcessId
        if (get_pid(webview, &pid) >= 0) self.browser = processes.openProcess(pid);

        // What the real window asks of the host, on a hidden window.
        const controller = self.host.controller orelse return;
        self.background_at_ready = backgroundOf(controller);
        self.expect(self.host.setBackground(0xf6f6f8), "setBackground once ready");
        self.background_after = backgroundOf(controller);
        self.expect(self.host.show(false), "show(false)");
        self.expect(self.host.show(true), "show(true)");
        self.expect(self.host.moved(), "moved");
        self.expect(self.host.focus(), "focus");
    }

    fn failed(context: *anyopaque, code: u32) void {
        const self = get(context);
        self.failures += 1;
        self.code = code;
        self.win.wake();
    }

    /// Registering the handler is what's tested; a real crash can't be made safely.
    fn crashed(_: *anyopaque, _: u32) void {}

    /// Notes `what` as refused unless `took`.
    fn expect(self: *Trial, took: bool, what: []const u8) void {
        if (!took) self.keep(&self.refused, what);
    }

    /// WebView2's own background colour, as 0xRRGGBB; null unless it reads back opaque.
    fn backgroundOf(controller: *anyopaque) ?u32 {
        const controller2 = queryInterface(controller, &iid_controller2) orelse return null;
        defer release(controller2);
        var color: Color = undefined;
        if (slot(*const fn (*anyopaque, *Color) callconv(.winapi) HRESULT, controller2, 26)(controller2, &color) < 0) return null; // get_DefaultBackgroundColor
        if (color.a != 255) return null;
        return @as(u32, color.r) << 16 | @as(u32, color.g) << 8 | color.b;
    }

    fn nothingToFinish(_: *anyopaque) ?[]const u8 {
        return null;
    }
    fn nothing(_: *anyopaque) void {}
    fn nothingBool(_: *anyopaque, _: bool) void {}

    /// Closes the window once the results are in and the way out was asked about. The
    /// close waits for the message after this one, outside WebView2's callback.
    fn finishIfDone(self: *Trial) void {
        if (self.results == null) return;
        for (self.to_allow.items) |uri| {
            if (std.mem.eql(u8, uri, away)) return self.win.wake();
        }
    }

    fn has(list: std.ArrayList([]const u8), text: []const u8) bool {
        for (list.items) |item| if (std.mem.eql(u8, item, text)) return true;
        return false;
    }

    fn resized(context: *anyopaque, width: i32, height: i32) void {
        get(context).host.resize(width, height);
    }

    fn wake(context: *anyopaque) void {
        get(context).win.close();
    }

    fn closing(context: *anyopaque) void {
        get(context).host.close();
    }

    /// Fails a test that hangs: closes the window after 20 seconds.
    const Guard = struct {
        var fired = false;
        fn onTimer(hwnd: windows.HWND, _: u32, _: usize, _: u32) callconv(.winapi) void {
            fired = true;
            _ = DestroyWindow(hwnd);
        }
    };

    extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, flags: u32) callconv(.winapi) i32;
    extern "user32" fn SetTimer(hwnd: ?windows.HWND, id: usize, ms: u32, call: ?*const fn (windows.HWND, u32, usize, u32) callconv(.winapi) void) callconv(.winapi) usize;
    extern "user32" fn DestroyWindow(h: windows.HWND) callconv(.winapi) BOOL;
    const COINIT_APARTMENTTHREADED: u32 = 0x2;
};

fn webviewTestsWanted() bool {
    return std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_WEBVIEW_TESTS") catch false;
}

test "a real WebView2 shows our page and a picture from a folder, passes messages both ways, and loads nothing else (only with ZZZPSTOOLS_WEBVIEW_TESTS)" {
    if (!webviewTestsWanted()) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    var trial: Trial = .init(a);
    // Deleted only once WebView2's browser has ended. A file still held a moment longer
    // doesn't fail the test: cleanup ignores errors.
    defer if (trial.mayDelete()) tmp.cleanup() else Trial.keepFolder(&tmp);
    try tmp.dir.createDirPath(io, "Tools ü\\images");
    const png = [_]u8{ 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89, 0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54, 0x18, 0x57, 0x63, 0x78, 0x17, 0x3B, 0xE1, 0x3F, 0x00, 0x06, 0xF3, 0x02, 0xDB, 0x39, 0x9B, 0x3E, 0x58, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82 };
    try tmp.dir.writeFile(io, .{ .sub_path = "Tools ü\\images\\dot.png", .data = &png });
    const data_folder = try tmp.dir.realPathFileAlloc(io, "Tools ü", a);
    trial.images = try std.fs.path.join(a, &.{ data_folder, "images" });
    try trial.run(data_folder);

    try std.testing.expectEqual(@as(u32, 0), trial.code); // the HRESULT, had it failed
    try std.testing.expectEqual(@as(u32, 0), trial.failures);
    try std.testing.expect(trial.version != null and trial.version.?.len > 0);
    // Our page and the picture were asked for; so was a page of ours that isn't there,
    // which was refused. The fetch to another site never reached the handler: the page's
    // own rules (the Content-Security-Policy header) stopped it first.
    try std.testing.expect(Trial.has(trial.to_serve, "https://zzzpstools.localhost/"));
    try std.testing.expect(Trial.has(trial.to_serve, "https://zzzpstools.localhost/images/dot.png"));
    try std.testing.expect(Trial.has(trial.to_serve, "https://zzzpstools.localhost/nothing-here"));
    try std.testing.expect(!Trial.has(trial.to_serve, Trial.away));
    // Going to another site was asked about, and refused.
    try std.testing.expect(Trial.has(trial.to_allow, "https://example.com/"));
    // A script written into the page itself didn't run, and a style there counted.
    try std.testing.expectEqualStrings("{\"kind\":\"results\",\"img\":\"loaded 1x1\",\"fetch\":\"failed\",\"own\":403,\"written\":\"blocked\",\"width\":123}", trial.results orelse "(no results)");
    // A message sent with an empty list of objects reaches us with no paths, and the newer
    // interfaces were asked for without failing: the runtime has them and the list was empty.
    const none = trial.drop_none orelse return error.NoDropMessage;
    try std.testing.expect(none.probe.has_interfaces);
    try std.testing.expectEqual(@as(u32, 0), none.probe.objects);
    try std.testing.expectEqual(@as(usize, 0), none.paths);
    // WebView2's working files went where they were told.
    try tmp.dir.access(io, "Tools ü\\EBWebView", .{});
    // The window's own calls all worked on a hidden window, the crash handler included
    // (its registration failing would have been a failure above). The colour set before
    // the start was there once WebView2 was ready.
    try std.testing.expectEqualStrings("", try std.mem.join(a, ", ", trial.refused.items));
    try std.testing.expectEqual(@as(?u32, 0x17171b), trial.background_at_ready);
    try std.testing.expectEqual(@as(?u32, 0xf6f6f8), trial.background_after);
}
