//! Downloads over HTTPS, with retries and SHA-256 checks.

const std = @import("std");
const Events = @import("events.zig").Events;
const git_pack = @import("git.zig");
const zig_git = @import("zig_git.zig");

pub const Sha256 = std.crypto.hash.sha2.Sha256;

/// What a failed request returns: one error per cause (spec 3.5).
pub const Error = error{
    SiteBlocked,
    SiteNameNotFound,
    CantConnect,
    SecureConnectionFailed,
    RateLimited,
    DownloadRefused,
    SiteTrouble,
    ConnectionDropped,
    TimedOut,
    NotFound,
    DownloadFailed,
    GotWebPage,
};

/// Why a request failed, as the player is told (spec 2.1).
pub const Cause = enum {
    blocked,
    name_not_found,
    cant_connect,
    secure_failed,
    rate_limited,
    refused,
    site_trouble,
    dropped,
    no_answer,
    missing,
    /// A web page came instead of the file, as when a site sends visitors to sign in.
    web_page,
    other,

    /// Whether another try could help (spec 3.3). A failed secure connection is retried
    /// too: Zig reports any failed handshake as `TlsInitializationFailed`, a dropped
    /// connection included.
    pub fn retried(cause: Cause) bool {
        return switch (cause) {
            .cant_connect, .secure_failed, .site_trouble, .dropped, .other => true,
            else => false,
        };
    }

    /// Whether a DNS block could be behind it (spec 3.2).
    pub fn checksDns(cause: Cause) bool {
        return switch (cause) {
            .name_not_found, .cant_connect, .secure_failed => true,
            else => false,
        };
    }

    pub fn toError(cause: Cause) Error {
        return switch (cause) {
            .blocked => error.SiteBlocked,
            .name_not_found => error.SiteNameNotFound,
            .cant_connect => error.CantConnect,
            .secure_failed => error.SecureConnectionFailed,
            .rate_limited => error.RateLimited,
            .refused => error.DownloadRefused,
            .site_trouble => error.SiteTrouble,
            .dropped => error.ConnectionDropped,
            .no_answer => error.TimedOut,
            .missing => error.NotFound,
            .web_page => error.GotWebPage,
            .other => error.DownloadFailed,
        };
    }
};

/// The last failed request: which site, why, and what was seen (spec 3.4).
pub const Failure = struct {
    cause: Cause = .other,
    host_buffer: [std.Io.net.HostName.max_len]u8 = undefined,
    host_len: usize = 0,
    /// The HTTP status, when there was one.
    status: u16 = 0,
    /// Seconds the site said to wait (`Retry-After` on a rate limit), 0 when it didn't say.
    retry_after: u32 = 0,
    /// Zig's error name, when there was one.
    error_name: []const u8 = "",
    /// The first fake address the site was sent to, when `cause` is `.blocked`.
    fake_buffer: [48]u8 = undefined,
    fake_len: usize = 0,

    pub fn of(cause: Cause, host_name: []const u8) Failure {
        var failure: Failure = .{ .cause = cause };
        const n = @min(host_name.len, failure.host_buffer.len);
        @memcpy(failure.host_buffer[0..n], host_name[0..n]);
        failure.host_len = n;
        return failure;
    }

    pub fn host(self: *const Failure) []const u8 {
        return self.host_buffer[0..self.host_len];
    }

    pub fn fakeAddress(self: *const Failure) []const u8 {
        return self.fake_buffer[0..self.fake_len];
    }
};

/// What one try saw when it failed: an HTTP status, or an error.
pub const Outcome = union(enum) {
    status: u16,
    err: anyerror,
};

/// The host of `url`: `https://git.xeondev.com/api/…` -> `git.xeondev.com`.
pub fn hostOf(url: []const u8) []const u8 {
    const after = if (std.mem.indexOf(u8, url, "://")) |i| url[i + 3 ..] else url;
    const end = std.mem.indexOfAny(u8, after, "/:?#") orelse after.len;
    return after[0..end];
}

/// Whether `bytes`, the start of a body, is a web page: `<!doctype html` or `<html` in any
/// letter case, after a UTF-8 byte-order mark and white space. Nothing ZZZPSTools downloads is
/// one, so it's what a site sent instead of the file, such as its sign-in page.
pub fn looksLikeWebPage(bytes: []const u8) bool {
    const rest = std.mem.trimStart(u8, if (std.mem.startsWith(u8, bytes, "\xEF\xBB\xBF")) bytes[3..] else bytes, " \t\r\n");
    return std.ascii.startsWithIgnoreCase(rest, "<!doctype html") or std.ascii.startsWithIgnoreCase(rest, "<html");
}

/// Whether `address` is one a real public site never has: this PC (127.x, ::1,
/// ::ffff:127.x), nowhere (0.x, ::), or the documentation range 2001:db8::/32 (spec 3.2).
pub fn isBlockAddress(address: std.Io.net.IpAddress) bool {
    return switch (address) {
        .ip4 => |a| a.bytes[0] == 127 or a.bytes[0] == 0,
        .ip6 => |a| blk: {
            const b = a.bytes;
            if (std.mem.eql(u8, b[0..4], &.{ 0x20, 0x01, 0x0d, 0xb8 })) break :blk true;
            if (std.mem.allEqual(u8, b[0..15], 0) and (b[15] == 0 or b[15] == 1)) break :blk true;
            if (std.mem.allEqual(u8, b[0..10], 0) and b[10] == 0xff and b[11] == 0xff and b[12] == 127) break :blk true;
            break :blk false;
        },
    };
}

/// The proxy in use, for the log: host and port only, never its password (spec 4.4).
pub fn describeProxy(buffer: []u8, kind: []const u8, proxy: std.http.Client.Proxy) []const u8 {
    return std.fmt.bufPrint(buffer, "proxy for {s}: {s}:{d} (from the environment)", .{ kind, proxy.host.bytes, proxy.port }) catch "proxy in use";
}

/// `127.111.0.1`, or IPv6 as eight groups: `2001:db8:0:0:0:0:0:1`.
fn writeAddress(w: *std.Io.Writer, address: std.Io.net.IpAddress) !void {
    switch (address) {
        .ip4 => |a| try w.print("{d}.{d}.{d}.{d}", .{ a.bytes[0], a.bytes[1], a.bytes[2], a.bytes[3] }),
        .ip6 => |a| for (0..8) |i| {
            if (i != 0) try w.writeByte(':');
            try w.print("{x}", .{std.mem.readInt(u16, a.bytes[i * 2 ..][0..2], .big)});
        },
    }
}

fn errorCause(err: anyerror) Cause {
    return switch (err) {
        error.UnknownHostName, error.NoAddressReturned, error.NameServerFailure, error.InvalidDnsARecord, error.InvalidDnsAAAARecord, error.InvalidDnsCnameRecord => .name_not_found,
        error.ConnectionRefused, error.HostUnreachable, error.NetworkUnreachable, error.Timeout, error.AccessDenied, error.AddressUnavailable => .cant_connect,
        error.TlsInitializationFailed, error.CertificateBundleLoadFailure => .secure_failed,
        error.ConnectionResetByPeer, error.EndOfStream, error.ReadFailed, error.HttpConnectionClosing => .dropped,
        // The connection closed partway through a reply's head, a chunked body, or a secure one.
        error.HttpRequestTruncated, error.HttpChunkTruncated, error.TlsConnectionTruncated => .dropped,
        // No data for `Net.stall_ms`: the connection is as good as gone.
        error.DownloadStalled => .dropped,
        // Git: sent elsewhere than the git server (a sign-in page), and a commit it doesn't have.
        error.GotWebPage, error.UnparseableRedirect => .web_page,
        error.GitCommitMissing => .missing,
        else => if (std.mem.startsWith(u8, @errorName(err), "Tls")) .secure_failed else .other,
    };
}

fn statusCause(status: u16, host: []const u8) Cause {
    if (status == 404) return .missing;
    // GitHub's answer for a commit id it doesn't know; another try can't help.
    if (status == 422 and std.mem.eql(u8, host, "api.github.com")) return .missing;
    // endgame.moe's for a rotation it has no buff texts for.
    if (status == 400 and std.mem.eql(u8, host, "endgame.moe")) return .missing;
    if ((status == 403 or status == 429) and std.mem.eql(u8, host, "api.github.com")) return .rate_limited;
    // GitLab answers 429 once a connection asks too much; its 403 is a real refusal.
    if (status == 429 and std.mem.eql(u8, host, "gitlab.com")) return .rate_limited;
    if (status == 401 or status == 403) return .refused;
    if (status >= 500 and status <= 599) return .site_trouble;
    return .other;
}

/// A file of a pretend git repository (`Fake.putRepo`).
pub const RepoFile = struct { path: []const u8, data: []const u8 };

/// One commit of a git repository to fetch (`Net.fetchGit`).
pub const GitFetch = struct {
    /// For example `https://git.xeondev.com/remielle/thaumiel.git`.
    repo_url: []const u8,
    /// The 40-character commit id.
    commit: []const u8,
    /// Where the commit is checked out: emptied before each try, removed on failure.
    dest: []const u8,
    /// Progress (bytes received, total unknown) is shown as `label`.
    events: ?Events = null,
    label: []const u8 = "",
    /// Set to the first file that couldn't be written, relative to `dest`, on
    /// `error.SourceFileNotWritten`.
    unwritten: ?*[]const u8 = null,
    /// Beaten as the pack arrives, so `Net.fetchGit` can tell a stalled fetch (set by it).
    pulse: ?*Pulse = null,
};

/// One ref of a git repository (`Net.listRefs`): its full name, as `refs/heads/main`, and
/// the 40-hex commit it points at.
pub const GitRef = struct { name: []const u8, commit: []const u8 };

/// A whole repository's history to fetch as one pack file (`Net.fetchPack`).
pub const PackFetch = struct {
    repo_url: []const u8,
    /// The 40-hex commits wanted, each with all its history.
    wants: []const []const u8,
    /// The pack file written: deleted before each try, and on failure.
    path: []const u8,
    /// Progress (bytes received, total unknown) is shown as `label`.
    events: ?Events = null,
    label: []const u8 = "",
    /// Beaten as the pack arrives, so `Net.fetchPack` can tell a stalled fetch (set by it).
    pulse: ?*Pulse = null,
};

/// What one command, window look or window task knows about ZZZPSTools' local git copies
/// (`mirror.zig`): where they live, and what this command's one update of each gave. One thread.
pub const Copies = struct {
    /// The ZZZPSTools folder: the copies are in its `mirrors` folder.
    root: []const u8,
    /// For `tried`'s keys and table: the command's, look's or task's arena.
    allocator: std.mem.Allocator,
    /// By repo name: the update this command made, or tried to make.
    tried: std.StringHashMapUnmanaged(Tried) = .empty,
    /// Where a fetch of a whole copy is said and its progress shown: the command's or task's
    /// events. Null for window looks and background checks, which fetch without a word.
    events: ?Events = null,

    /// `err` and `failure`: why the update failed (null when it worked); `has_copy`: a copy
    /// was there to use as it is; `said`: the player was told it may be missing commits.
    pub const Tried = struct { err: ?anyerror = null, failure: ?Failure = null, has_copy: bool = true, said: bool = false };
};

/// When data last arrived for one try, so a try that has gone quiet can be given up on
/// (`Net.stall_ms`). The watcher may read it from another thread.
pub const Pulse = struct {
    last_ms: std.atomic.Value(i64),

    /// Started now: connecting and waiting for the reply's head count as quiet too.
    pub fn init(io: std.Io) Pulse {
        return .{ .last_ms = .init(nowMs(io)) };
    }

    pub fn beat(self: *Pulse, io: std.Io) void {
        self.last_ms.store(nowMs(io), .monotonic);
    }

    /// Everything has arrived: what's left (a git fetch's checkout) is the PC's own work,
    /// which is never given up on, nor stopped part-way.
    pub fn done(self: *Pulse) void {
        self.last_ms.store(std.math.maxInt(i64), .monotonic);
    }

    /// How long since the last beat; below zero once `done`.
    pub fn quietMs(self: *const Pulse, io: std.Io) i64 {
        return nowMs(io) - self.last_ms.load(.monotonic);
    }

    fn nowMs(io: std.Io) i64 {
        return std.Io.Timestamp.now(io, .awake).toMilliseconds();
    }
};

/// A writer that beats `pulse` each time it passes data on to `inner`. Its own buffer is
/// small (`pulse_buffer_len`), so even a slow trickle beats it, unlike a download's 64 KiB
/// hashing buffer, which a line slower than about 1 KiB/s wouldn't fill in a minute.
/// Flush it before flushing `inner`.
pub const PulseWriter = struct {
    pulse: *Pulse,
    io: std.Io,
    inner: *std.Io.Writer,
    writer: std.Io.Writer,

    pub fn init(pulse: *Pulse, io: std.Io, inner: *std.Io.Writer, buffer: []u8) PulseWriter {
        return .{ .pulse = pulse, .io = io, .inner = inner, .writer = .{ .buffer = buffer, .vtable = &.{ .drain = drain } } };
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *PulseWriter = @alignCast(@fieldParentPtr("writer", w));
        self.pulse.beat(self.io);
        return w.consume(try self.inner.writeSplatHeader(w.buffered(), data, splat));
    }
};

/// A `PulseWriter`'s buffer: fewer bytes than this in `Net.stall_ms` counts as stalled.
pub const pulse_buffer_len = 256;

/// What `Net.watched` returns for a try returning `T`: its result, `error.DownloadStalled`,
/// or `error.Interrupted`.
fn Watched(comptime T: type) type {
    const info = @typeInfo(T).error_union;
    return (info.error_set || error{ DownloadStalled, Interrupted, Canceled })!info.payload;
}

/// Why `waitForQuiet` returned.
const Quiet = enum { stalled, stopped };

/// Returns once `pulse` has been quiet for `stall_ms` (`.stalled`), or for one step while
/// `stopped` says a stop was asked (`.stopped`), checking a few times a second. With
/// `stop_anytime`, a stop ends it while data still comes too, until `pulse` is done.
fn waitForQuiet(io: std.Io, pulse: *const Pulse, stall_ms: i64, stopped: ?*const fn () bool, stop_anytime: bool) std.Io.Cancelable!Quiet {
    const step: i64 = @max(1, @min(1000, @divFloor(stall_ms, 4)));
    while (true) {
        const quiet = pulse.quietMs(io);
        if (quiet >= stall_ms) return .stalled;
        if (quiet >= step or (stop_anytime and quiet >= 0)) if (stopped) |asked| if (asked()) return .stopped;
        try io.sleep(.fromMilliseconds(step), .awake);
    }
}

/// What `Net.fetch` is given: how long, how much, and what kind of body.
pub const Fetch = struct {
    /// Given up after this long: `error.TimedOut`, kept as a no-answer failure.
    limit_ms: i64,
    /// At most this much is read; a longer body is cut there and still counts as fetched.
    max_bytes: usize,
    /// An HTML page is what's wanted (gachabase's), not a sign of a sign-in page.
    page: bool = false,
};

/// Fetches URLs. `Http` is the real one; tests use `Fake`.
pub const Net = struct {
    context: ?*anyopaque,
    /// Writes the body of `url` to `out` and returns the HTTP status.
    getFn: *const fn (context: ?*anyopaque, url: []const u8, out: *std.Io.Writer) anyerror!u16,
    /// Fetches `fetch.commit` into the empty folder `fetch.dest` and returns the pack's size.
    /// A network problem returns `error.NetworkFailed` with what was seen in `seen`; any other
    /// error (a file problem, `error.SourceFileNotWritten`) is returned as it is.
    gitFn: *const fn (context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: GitFetch, seen: *Outcome) anyerror!u64,
    /// Lists every ref of the repository at the URL. Errors as `gitFn`'s; null: `error.Unsupported`.
    refsFn: ?*const fn (context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, repo_url: []const u8, seen: *Outcome) anyerror![]GitRef = null,
    /// Fetches a whole history into the file `fetch.path` and returns its size. Errors as
    /// `gitFn`'s; null: `error.Unsupported`.
    packFn: ?*const fn (context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: PackFetch, seen: *Outcome) anyerror!u64 = null,
    /// Waits before each retry, in milliseconds: three retries, longer each time.
    retry_waits_ms: []const i64 = &.{ 1000, 3000, 9000 },
    /// Where each request's tries are written for the log (spec 4.4); null writes nothing.
    notes: ?Events = null,
    /// Where the last failure is kept (spec 3.4): the real or fake network's own
    /// `last_failure`. Null keeps none.
    failure: ?*?Failure = null,
    /// Where the last answer's `Retry-After` seconds are kept (0 for none): the real or fake
    /// network's own `retry_after`. Null reads none.
    retry_after: ?*const u32 = null,
    /// Looks up a host's addresses for the DNS check (spec 3.2); null skips the check.
    lookupFn: ?*const fn (context: ?*anyopaque, io: std.Io, host: []const u8, out: []std.Io.net.IpAddress) anyerror!usize = null,
    /// A proxy is in use, so the proxy looks sites up, not this PC (spec 3.2).
    proxied: bool = false,
    /// A try of `text`, `download` or `fetchGit` that gets no data for this long is given up
    /// on as `error.DownloadStalled`, a dropped connection, and retried (release spec 6.5).
    /// Not a limit on the whole download: a slow one that keeps sending always finishes.
    stall_ms: i64 = 60_000,
    /// Whether Ctrl+C or the window's Stop has asked the current task to stop (Zift's flag):
    /// a try of `text`, `download` or `fetchGit` that's quiet then ends at once as
    /// `error.Interrupted`, and no try is retried. One that keeps getting data finishes first.
    /// Null for background checks, which Stop isn't for.
    stopped: ?*const fn () bool = null,
    /// The command's, look's or task's record of the local git copies (`mirror.get`); null
    /// where nothing reads one.
    copies: ?*Copies = null,

    /// The body of `url`. A failure returns its cause's error (spec 3.5) once retrying
    /// can't help (spec 3.3); `error.NotFound` for a 404.
    pub fn text(self: Net, allocator: std.mem.Allocator, io: std.Io, url: []const u8) ![]u8 {
        self.note("GET {s}", .{url});
        var tries: Tries = .{ .net = self, .io = io, .url = url };
        while (true) {
            var body: std.Io.Writer.Allocating = .init(allocator);
            defer body.deinit();
            var pulse: Pulse = .init(io);
            var space: [pulse_buffer_len]u8 = undefined;
            var pulsed: PulseWriter = .init(&pulse, io, &body.writer, &space);
            if (self.watched(io, &pulse, Net.getPulsed, .{ self, url, &pulsed })) |status| {
                if (status == 200 and looksLikeWebPage(body.written())) {
                    try tries.failed(.{ .err = error.GotWebPage });
                } else if (status == 200) {
                    self.note("  try {d}: 200", .{tries.count + 1});
                    return body.toOwnedSlice();
                }
                try tries.failed(.{ .status = status });
            } else |err| switch (err) {
                error.OutOfMemory, error.Canceled, error.Interrupted => return err,
                else => try tries.failed(.{ .err = err }),
            }
        }
    }

    /// The body of `url`, from one try that's given up after `limit_ms`: `error.TimedOut`
    /// then. Zig's HTTP client has no time limit of its own, so the request runs alongside
    /// a timer, and whichever is still going when the other ends is cancelled.
    pub fn textWithin(self: Net, allocator: std.mem.Allocator, io: std.Io, url: []const u8, limit_ms: i64) ![]u8 {
        var once = self;
        once.retry_waits_ms = &.{};
        return once.within(io, url, limit_ms, Net.text, .{ once, allocator, io, url });
    }

    /// `url` for the names-and-pictures check, within `how.limit_ms` for all its tries: a failure
    /// returns its cause's error (`error.NotFound` for a 404, `error.GotWebPage` for a page when
    /// `how.page` is false) and is kept as `text`'s are; notes as `text` writes them. A failure
    /// retrying can fix, such as a pooled connection the site has quietly closed, is tried once
    /// more at once; a 404, a page, or no answer is not.
    pub fn fetch(self: Net, allocator: std.mem.Allocator, io: std.Io, url: []const u8, how: Fetch) ![]u8 {
        var once = self;
        once.retry_waits_ms = &.{0};
        return once.within(io, url, how.limit_ms, Net.fetchOnce, .{ once, allocator, io, url, how });
    }

    /// The tries `fetch` times: each body goes into a fresh `Head`, so a long one is cut at the cap.
    fn fetchOnce(self: Net, allocator: std.mem.Allocator, io: std.Io, url: []const u8, how: Fetch) ![]u8 {
        self.note("GET {s}", .{url});
        var tries: Tries = .{ .net = self, .io = io, .url = url };
        while (true) {
            var head: Head = .init(allocator, how.max_bytes);
            defer head.deinit();
            if (self.getFn(self.context, url, &head.writer)) |status| {
                if (status == 200 and (how.page or !looksLikeWebPage(head.written()))) {
                    self.note("  try {d}: 200", .{tries.count + 1});
                    return head.toOwnedSlice();
                }
                try tries.failed(if (status == 200) .{ .err = error.GotWebPage } else .{ .status = status });
            } else |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => try tries.failed(.{ .err = err }),
            }
        }
    }

    /// Runs `try_fn(args)` alongside a timer: its result, or `error.TimedOut` once `limit_ms`
    /// has passed, the request then cancelled. Zig's HTTP client has no time limit of its own.
    fn within(self: Net, io: std.Io, url: []const u8, limit_ms: i64, comptime try_fn: anytype, args: anytype) ![]u8 {
        const Race = union(enum) {
            body: anyerror![]u8,
            late: std.Io.Cancelable!void,
        };
        var buffer: [2]Race = undefined;
        var select: std.Io.Select(Race) = .init(io, &buffer);
        // Without a second thread there's no timer: one try, as before.
        select.concurrent(.body, try_fn, args) catch return @call(.auto, try_fn, args);
        select.concurrent(.late, std.Io.sleep, .{ io, .fromMilliseconds(limit_ms), .awake }) catch
            return (try select.await()).body;
        const first = try select.await();
        select.cancelDiscard();
        return switch (first) {
            .body => |body| body,
            .late => late: {
                self.remember(Failure.of(.no_answer, hostOf(url)));
                self.note("  no answer within {d} ms", .{limit_ms});
                break :late error.TimedOut;
            },
        };
    }

    /// Runs one try, `try_fn(args)`, alongside a watcher of `pulse`: the try's result, or
    /// `error.DownloadStalled` once `pulse` has been quiet for `stall_ms`, the try then
    /// cancelled. Ctrl+C or the window's Stop (`stopped`) ends a quiet try the same way, as
    /// `error.Interrupted`. A cancel of the Io task itself cancels both and returns
    /// `error.Canceled`.
    fn watched(self: Net, io: std.Io, pulse: *const Pulse, comptime try_fn: anytype, args: anytype) Watched(@TypeOf(@call(.auto, try_fn, args))) {
        return self.watchedStopping(io, pulse, false, try_fn, args);
    }

    /// `watched`, where with `stop_anytime` a stop ends the try while data still comes too.
    fn watchedStopping(self: Net, io: std.Io, pulse: *const Pulse, stop_anytime: bool, comptime try_fn: anytype, args: anytype) Watched(@TypeOf(@call(.auto, try_fn, args))) {
        const Race = union(enum) {
            done: @TypeOf(@call(.auto, try_fn, args)),
            quiet: std.Io.Cancelable!Quiet,
        };
        var buffer: [2]Race = undefined;
        var select: std.Io.Select(Race) = .init(io, &buffer);
        // Without a second thread there's no watcher: the try alone, as `within` does.
        select.concurrent(.done, try_fn, args) catch return @call(.auto, try_fn, args);
        select.concurrent(.quiet, waitForQuiet, .{ io, pulse, self.stall_ms, self.stopped, stop_anytime }) catch {
            const alone = select.await() catch |err| {
                select.cancelDiscard();
                return err;
            };
            return alone.done;
        };
        const first = select.await() catch |err| {
            select.cancelDiscard();
            return err;
        };
        select.cancelDiscard();
        switch (first) {
            .done => |result| return result,
            .quiet => |waited| switch (try waited) {
                .stalled => {
                    self.note("  no data for {d} ms", .{self.stall_ms});
                    return error.DownloadStalled;
                },
                .stopped => {
                    if (stop_anytime) self.note("  stopped", .{}) else self.note("  stopped while no data was coming", .{});
                    return error.Interrupted;
                },
            },
        }
    }

    /// One `getFn` call through `pulsed`, flushed, as `text`'s tries make it.
    fn getPulsed(self: Net, url: []const u8, pulsed: *PulseWriter) anyerror!u16 {
        const status = try self.getFn(self.context, url, &pulsed.writer);
        try pulsed.writer.flush();
        return status;
    }

    /// One `gitFn` call, as `fetchGit`'s tries make it.
    fn gitOnce(self: Net, allocator: std.mem.Allocator, io: std.Io, source: GitFetch, seen: *Outcome) anyerror!u64 {
        return self.gitFn(self.context, allocator, io, source, seen);
    }

    pub const Downloaded = struct {
        /// Lowercase hex SHA-256 of what was saved.
        sha256: [64]u8,
        bytes: u64,
    };

    /// Saves `url` to the file `path`, showing progress as `label` (`total` 0 if unknown).
    /// If it fails, nothing is left at `path`. A full drive or a file problem isn't retried.
    pub fn download(self: Net, io: std.Io, url: []const u8, path: []const u8, events: ?Events, label: []const u8, total: u64) !Downloaded {
        return self.downloadStopping(io, url, path, events, label, total, false);
    }

    /// `download`, where a stop ends it while data still comes too: for a big file that no
    /// task can go on with half of, so there's nothing to wait for.
    pub fn downloadStoppable(self: Net, io: std.Io, url: []const u8, path: []const u8, events: ?Events, label: []const u8, total: u64) !Downloaded {
        return self.downloadStopping(io, url, path, events, label, total, true);
    }

    fn downloadStopping(self: Net, io: std.Io, url: []const u8, path: []const u8, events: ?Events, label: []const u8, total: u64, stop_anytime: bool) !Downloaded {
        self.note("GET {s} -> {s}", .{ url, path });
        var tries: Tries = .{ .net = self, .io = io, .url = url };
        while (true) {
            var seen: Outcome = undefined;
            var pulse: Pulse = .init(io);
            if (self.watchedStopping(io, &pulse, stop_anytime, Net.downloadOnce, .{ self, io, url, path, events, label, total, &seen, &pulse })) |result| {
                self.note("  try {d}: 200, {d} bytes", .{ tries.count + 1, result.bytes });
                return result;
            } else |err| switch (err) {
                error.NetworkFailed => try tries.failed(seen),
                error.DownloadStalled => try tries.failed(.{ .err = err }),
                else => |e| return e,
            }
        }
    }

    /// One try, beating `pulse` as data arrives. A network problem returns
    /// `error.NetworkFailed`, with what was seen in `seen`.
    fn downloadOnce(self: Net, io: std.Io, url: []const u8, path: []const u8, events: ?Events, label: []const u8, total: u64, seen: *Outcome, pulse: *Pulse) !Downloaded {
        const cwd = std.Io.Dir.cwd();
        var file = try cwd.createFile(io, path, .{});
        var keep = false;
        defer {
            file.close(io);
            if (!keep) cwd.deleteFile(io, path) catch {};
        }
        var file_buffer: [64 * 1024]u8 = undefined;
        var file_writer = file.writer(io, &file_buffer);
        var hash_buffer: [64 * 1024]u8 = undefined;
        var counted = file_writer.interface.hashed(Counter{ .events = events, .label = label, .total = total }, &hash_buffer);
        var pulse_buffer: [pulse_buffer_len]u8 = undefined;
        var pulsed: PulseWriter = .init(pulse, io, &counted.writer, &pulse_buffer);
        const status = self.getFn(self.context, url, &pulsed.writer) catch |err| {
            if (file_writer.err) |file_err| return file_err;
            switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => {
                    seen.* = .{ .err = err };
                    return error.NetworkFailed;
                },
            }
        };
        if (status != 200) {
            seen.* = .{ .status = status };
            return error.NetworkFailed;
        }
        pulsed.writer.flush() catch return file_writer.err orelse error.WriteFailed;
        counted.writer.flush() catch return file_writer.err orelse error.WriteFailed;
        file_writer.interface.flush() catch return file_writer.err orelse error.WriteFailed;
        if (events) |shown| shown.progressDone();
        if (looksLikeWebPage(counted.hasher.start())) {
            seen.* = .{ .err = error.GotWebPage };
            return error.NetworkFailed;
        }
        keep = true;
        return .{ .sha256 = counted.hasher.hex(), .bytes = counted.hasher.bytes };
    }

    /// Fetches one commit of a git repository into `source.dest`, emptied before each try, with
    /// the same retries, DNS check and kept failure as a download. A failure leaves no folder;
    /// a file problem, or `error.SourceFileNotWritten`, isn't retried.
    pub fn fetchGit(self: Net, allocator: std.mem.Allocator, io: std.Io, source: GitFetch) !void {
        self.note("git {s}#{s} -> {s}", .{ source.repo_url, source.commit, source.dest });
        const cwd = std.Io.Dir.cwd();
        errdefer cwd.deleteTree(io, source.dest) catch {};
        var tries: Tries = .{ .net = self, .io = io, .url = source.repo_url };
        while (true) {
            try cwd.deleteTree(io, source.dest);
            try cwd.createDirPath(io, source.dest);
            var seen: Outcome = undefined;
            var pulse: Pulse = .init(io);
            var watched_source = source;
            watched_source.pulse = &pulse;
            if (self.watched(io, &pulse, Net.gitOnce, .{ self, allocator, io, watched_source, &seen })) |bytes| {
                self.note("  try {d}: ok, {d} bytes", .{ tries.count + 1, bytes });
                return;
            } else |err| switch (err) {
                error.NetworkFailed => try tries.failed(seen),
                error.DownloadStalled => try tries.failed(.{ .err = err }),
                else => |e| return e,
            }
        }
    }

    /// Every ref the repository's server sends (`refs/heads/` first asked for; filtering is
    /// the caller's), with the same retries, DNS check, kept failure and stall watch as `fetchGit`.
    pub fn listRefs(self: Net, allocator: std.mem.Allocator, io: std.Io, repo_url: []const u8) ![]GitRef {
        if (self.refsFn == null) return error.Unsupported;
        self.note("git ls-refs {s}", .{repo_url});
        var tries: Tries = .{ .net = self, .io = io, .url = repo_url };
        while (true) {
            var seen: Outcome = undefined;
            var pulse: Pulse = .init(io);
            if (self.watched(io, &pulse, Net.refsOnce, .{ self, allocator, io, repo_url, &seen })) |refs| {
                self.note("  try {d}: ok, {d} refs", .{ tries.count + 1, refs.len });
                return refs;
            } else |err| switch (err) {
                error.NetworkFailed => try tries.failed(seen),
                error.DownloadStalled => try tries.failed(.{ .err = err }),
                else => |e| return e,
            }
        }
    }

    fn refsOnce(self: Net, allocator: std.mem.Allocator, io: std.Io, repo_url: []const u8, seen: *Outcome) anyerror![]GitRef {
        return self.refsFn.?(self.context, allocator, io, repo_url, seen);
    }

    /// Fetches the whole history of `want.wants` into the file `want.path` and returns its
    /// size, with the same tries and watch as `fetchGit`. The file is deleted before each try
    /// and on failure; a file problem isn't retried.
    pub fn fetchPack(self: Net, allocator: std.mem.Allocator, io: std.Io, want: PackFetch) !u64 {
        if (self.packFn == null) return error.Unsupported;
        self.note("git fetch {s} ({d} heads, whole history) -> {s}", .{ want.repo_url, want.wants.len, want.path });
        const cwd = std.Io.Dir.cwd();
        errdefer cwd.deleteFile(io, want.path) catch {};
        var tries: Tries = .{ .net = self, .io = io, .url = want.repo_url };
        while (true) {
            cwd.deleteFile(io, want.path) catch |err| if (err != error.FileNotFound) return err;
            var seen: Outcome = undefined;
            var pulse: Pulse = .init(io);
            var watched_fetch = want;
            watched_fetch.pulse = &pulse;
            // Unlike other downloads, a stop ends it while data still comes: what arrived is
            // thrown away anyway, and a whole history is big enough to wait on for long.
            if (self.watchedStopping(io, &pulse, true, Net.packOnce, .{ self, allocator, io, watched_fetch, &seen })) |bytes| {
                self.note("  try {d}: ok, {d} bytes", .{ tries.count + 1, bytes });
                return bytes;
            } else |err| switch (err) {
                error.NetworkFailed => try tries.failed(seen),
                error.DownloadStalled => try tries.failed(.{ .err = err }),
                else => |e| return e,
            }
        }
    }

    fn packOnce(self: Net, allocator: std.mem.Allocator, io: std.Io, want: PackFetch, seen: *Outcome) anyerror!u64 {
        return self.packFn.?(self.context, allocator, io, want, seen);
    }

    /// The last failed request's site and cause, if any request has failed (spec 3.4).
    pub fn lastFailure(self: Net) ?*const Failure {
        const kept = self.failure orelse return null;
        return if (kept.*) |*failure| failure else null;
    }

    fn remember(self: Net, failure: Failure) void {
        if (self.failure) |kept| kept.* = failure;
    }

    /// Whether Ctrl+C or the window's Stop has asked this task to stop (`stopped`).
    fn stopAsked(self: Net) bool {
        return if (self.stopped) |asked| asked() else false;
    }

    fn note(self: Net, comptime format: []const u8, args: anytype) void {
        if (self.notes) |events| events.note(format, args);
    }

    /// Looks `host` up, and makes `failure` a block when every address is fake (spec 3.2).
    fn checkDns(self: Net, io: std.Io, host: []const u8, failure: *Failure) void {
        if (self.proxied) return self.note("  a proxy is in use, so the DNS check is skipped", .{});
        const lookup = self.lookupFn orelse return;
        var addresses: [16]std.Io.net.IpAddress = undefined;
        const count = lookup(self.context, io, host, &addresses) catch |err|
            return self.note("  DNS for {s}: lookup failed ({s})", .{ host, @errorName(err) });
        var list_buffer: [16 * 48]u8 = undefined;
        var list: std.Io.Writer = .fixed(&list_buffer);
        for (addresses[0..count], 0..) |address, i| {
            if (i != 0) list.writeAll(", ") catch {};
            writeAddress(&list, address) catch {};
        }
        const blocked = count != 0 and for (addresses[0..count]) |address| {
            if (!isBlockAddress(address)) break false;
        } else true;
        self.note("  DNS for {s}: {s} -> {s}", .{ host, if (count == 0) "no addresses" else list.buffered(), if (blocked) "blocked, not retried" else "not a block" });
        if (!blocked) return;
        failure.cause = .blocked;
        var first: std.Io.Writer = .fixed(&failure.fake_buffer);
        writeAddress(&first, addresses[0]) catch {};
        failure.fake_len = first.buffered().len;
    }
};

/// One request's tries: sorts each failure, waits, and gives up when retrying can't help.
const Tries = struct {
    net: Net,
    io: std.Io,
    url: []const u8,
    count: usize = 0,
    dns_checked: bool = false,

    /// Records a failed try. Returns after the wait when another try is worth it; otherwise
    /// returns the cause's error.
    fn failed(self: *Tries, outcome: Outcome) !void {
        const host = hostOf(self.url);
        var failure: Failure = switch (outcome) {
            .status => |status| blk: {
                var f = Failure.of(statusCause(status, host), host);
                f.status = status;
                if (f.cause == .rate_limited) if (self.net.retry_after) |seconds| {
                    f.retry_after = seconds.*;
                };
                self.net.note("  try {d}: HTTP {d}", .{ self.count + 1, status });
                break :blk f;
            },
            .err => |err| blk: {
                var f = Failure.of(errorCause(err), host);
                f.error_name = @errorName(err);
                self.net.note("  try {d}: {s}", .{ self.count + 1, @errorName(err) });
                break :blk f;
            },
        };
        _ = &failure;
        if (self.net.stopAsked()) {
            self.net.note("  stopped, so not retried", .{});
            return error.Interrupted;
        }
        if (!self.dns_checked and failure.cause.checksDns()) {
            self.dns_checked = true;
            self.net.checkDns(self.io, host, &failure);
        }
        self.net.remember(failure);
        if (!failure.cause.retried()) {
            self.net.note("  not retried", .{});
            return failure.cause.toError();
        }
        if (self.count == self.net.retry_waits_ms.len) {
            self.net.note("  gave up after {d} tries", .{self.count + 1});
            return failure.cause.toError();
        }
        const wait = self.net.retry_waits_ms[self.count];
        self.net.note("  waiting {d} ms", .{wait});
        self.count += 1;
        try self.io.sleep(.fromMilliseconds(wait), .awake);
    }
};

/// Hashes and counts what passes through, reporting progress about every MiB.
const Counter = struct {
    sha: Sha256 = .init(.{}),
    bytes: u64 = 0,
    reported: u64 = 0,
    events: ?Events,
    label: []const u8,
    total: u64,
    /// The first bytes, to tell a web page from the file (`looksLikeWebPage`).
    head: [64]u8 = undefined,
    head_len: usize = 0,

    pub fn update(self: *Counter, data: []const u8) void {
        self.sha.update(data);
        const kept = @min(data.len, self.head.len - self.head_len);
        @memcpy(self.head[self.head_len..][0..kept], data[0..kept]);
        self.head_len += kept;
        self.bytes += data.len;
        const shown = self.events orelse return;
        if (self.bytes - self.reported < 1024 * 1024 and self.bytes != self.total) return;
        self.reported = self.bytes;
        shown.progress(self.label, self.bytes, self.total);
    }

    fn start(self: *const Counter) []const u8 {
        return self.head[0..self.head_len];
    }

    fn hex(self: *Counter) [64]u8 {
        var digest: [Sha256.digest_length]u8 = undefined;
        self.sha.final(&digest);
        return std.fmt.bytesToHex(digest, .lower);
    }
};

/// A writer keeping at most `max` bytes; past that it ends the body (`error.WriteFailed`) and
/// `isCut` says so. `Http.get` and `Fake.get` then still return the reply's status.
pub const Head = struct {
    allocator: std.mem.Allocator,
    max: usize,
    kept: std.ArrayList(u8) = .empty,
    cut: bool = false,
    writer: std.Io.Writer = .{ .buffer = &.{}, .vtable = &vtable },

    const vtable: std.Io.Writer.VTable = .{ .drain = drain };

    pub fn init(allocator: std.mem.Allocator, max: usize) Head {
        return .{ .allocator = allocator, .max = max };
    }

    pub fn deinit(self: *Head) void {
        self.kept.deinit(self.allocator);
    }

    pub fn written(self: *const Head) []const u8 {
        return self.kept.items;
    }

    /// What was kept, given to the caller.
    pub fn toOwnedSlice(self: *Head) ![]u8 {
        return self.kept.toOwnedSlice(self.allocator);
    }

    /// Whether `w` is a `Head`'s writer that has been cut at its cap.
    pub fn isCut(w: *std.Io.Writer) bool {
        if (w.vtable != &vtable) return false;
        const self: *const Head = @fieldParentPtr("writer", w);
        return self.cut;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *Head = @fieldParentPtr("writer", w);
        var taken: usize = 0;
        for (data, 0..) |chunk, i| {
            const times = if (i + 1 == data.len) splat else 1;
            for (0..times) |_| {
                const room = self.max - self.kept.items.len;
                self.kept.appendSlice(self.allocator, chunk[0..@min(chunk.len, room)]) catch return error.WriteFailed;
                if (chunk.len > room) {
                    self.cut = true;
                    return error.WriteFailed;
                }
            }
            taken += chunk.len * times;
        }
        return taken;
    }
};

/// Lowercase hex SHA-256 of the file at `path`.
pub fn sha256File(io: std.Io, path: []const u8) ![64]u8 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    var sha: Sha256 = .init(.{});
    var buffer: [64 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (true) {
        const count = try file.readPositionalAll(io, &buffer, offset);
        if (count == 0) break;
        sha.update(buffer[0..count]);
        offset += count;
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    sha.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

/// The real network, through Zig's HTTP client.
pub const Http = struct {
    client: std.http.Client,
    last_failure: ?Failure = null,
    /// The last 429 answer's `Retry-After`, in seconds; 0 when it had none, or the answer wasn't a 429.
    retry_after: u32 = 0,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) Http {
        // A big read buffer: gachabase's pages answer with about 12.5 KB of headers, more than the default 8 KB.
        return .{ .client = .{ .allocator = allocator, .io = io, .read_buffer_size = 64 * 1024 } };
    }

    pub fn deinit(self: *Http) void {
        self.client.deinit();
    }

    /// Call after the proxies are set (`initDefaultProxies`).
    pub fn net(self: *Http) Net {
        return .{ .context = self, .getFn = get, .gitFn = git, .refsFn = refs, .packFn = pack, .lookupFn = lookup, .failure = &self.last_failure, .retry_after = &self.retry_after, .proxied = self.client.https_proxy != null or self.client.http_proxy != null };
    }

    /// One commit through Zig's own git client, as Zig's package fetch does it: the pack is
    /// saved in `<dest>\.git\pkg.pack`, then checked out (`git.checkout`).
    fn git(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: GitFetch, seen: *Outcome) anyerror!u64 {
        const self: *Http = @ptrCast(@alignCast(context.?));
        const buffer = try allocator.alloc(u8, zig_git.Packet.max_data_length);
        var session = zig_git.Session.init(allocator, &self.client, try std.Uri.parse(fetch.repo_url), buffer) catch |err|
            return network(seen, err);
        var stream: zig_git.Session.FetchStream = undefined;
        session.fetch(&stream, &.{fetch.commit}, buffer) catch |err|
            // What a git server sends for a commit it doesn't have: an error line, then the end.
            return network(seen, if (err == error.EndOfStream) error.GitCommitMissing else err);
        defer stream.deinit();

        const file_path = try std.fs.path.join(allocator, &.{ fetch.dest, git_pack.pack_folder, git_pack.pack_name });
        const bytes = try savePack(io, &stream, file_path, fetch.events, fetch.label, fetch.pulse, seen);
        git_pack.checkout(allocator, io, fetch.dest, fetch.commit, fetch.unwritten) catch |err|
            return if (git_pack.damaged(err)) network(seen, err) else err;
        return bytes;
    }

    /// Saves the pack `stream` carries to the file `file_path` (its folder made first), showing
    /// progress as `label` and beating `pulse` as data arrives, and returns its size. A network
    /// problem returns `error.NetworkFailed`, with what was seen in `seen`.
    fn savePack(io: std.Io, stream: *zig_git.Session.FetchStream, file_path: []const u8, events: ?Events, label: []const u8, pulse: ?*Pulse, seen: *Outcome) anyerror!u64 {
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(file_path)) |folder| try cwd.createDirPath(io, folder);
        var file = try cwd.createFile(io, file_path, .{});
        defer file.close(io);
        var file_buffer: [64 * 1024]u8 = undefined;
        var file_writer = file.writer(io, &file_buffer);
        var hash_buffer: [64 * 1024]u8 = undefined;
        var counted = file_writer.interface.hashed(Counter{ .events = events, .label = label, .total = 0 }, &hash_buffer);
        // The pack goes through a `PulseWriter` when `fetchGit` or `fetchPack` watches for a stall.
        var pulse_buffer: [pulse_buffer_len]u8 = undefined;
        var pulsed: ?PulseWriter = if (pulse) |beating| .init(beating, io, &counted.writer, &pulse_buffer) else null;
        const into = if (pulsed) |*p| &p.writer else &counted.writer;
        const bytes = stream.reader.streamRemaining(into) catch |err| switch (err) {
            error.ReadFailed => return network(seen, streamError(stream)),
            error.WriteFailed => return file_writer.err orelse error.WriteFailed,
        };
        if (pulsed) |*p| p.writer.flush() catch return file_writer.err orelse error.WriteFailed;
        counted.writer.flush() catch return file_writer.err orelse error.WriteFailed;
        file_writer.interface.flush() catch return file_writer.err orelse error.WriteFailed;
        if (events) |shown| shown.progressDone();
        // What follows is the PC's own work (a checkout), no longer watched for a stall.
        if (pulse) |beating| beating.done();
        return bytes;
    }

    /// Every ref of the repository, through Zig's own git client (protocol v2's ls-refs).
    fn refs(context: ?*anyopaque, allocator: std.mem.Allocator, _: std.Io, repo_url: []const u8, seen: *Outcome) anyerror![]GitRef {
        const self: *Http = @ptrCast(@alignCast(context.?));
        const buffer = try allocator.alloc(u8, zig_git.Packet.max_data_length);
        defer allocator.free(buffer);
        var session = zig_git.Session.init(allocator, &self.client, try std.Uri.parse(repo_url), buffer) catch |err|
            return network(seen, err);
        var it: zig_git.Session.RefIterator = undefined;
        session.listRefs(&it, .{ .ref_prefixes = &.{"refs/heads/"}, .buffer = buffer }) catch |err|
            return network(seen, err);
        defer it.deinit();
        var found: std.ArrayList(GitRef) = .empty;
        errdefer found.deinit(allocator);
        while (it.next() catch |err| return network(seen, err)) |ref| {
            const name = try allocator.dupe(u8, ref.name);
            errdefer allocator.free(name);
            const commit = try std.fmt.allocPrint(allocator, "{f}", .{ref.oid});
            errdefer allocator.free(commit);
            try found.append(allocator, .{ .name = name, .commit = commit });
        }
        return found.toOwnedSlice(allocator);
    }

    /// The whole history of `fetch.wants`, saved as the pack file `fetch.path`, with no checkout.
    fn pack(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: PackFetch, seen: *Outcome) anyerror!u64 {
        const self: *Http = @ptrCast(@alignCast(context.?));
        const buffer = try allocator.alloc(u8, zig_git.Packet.max_data_length);
        var session = zig_git.Session.init(allocator, &self.client, try std.Uri.parse(fetch.repo_url), buffer) catch |err|
            return network(seen, err);
        session.full_history = true;
        var stream: zig_git.Session.FetchStream = undefined;
        session.fetch(&stream, fetch.wants, buffer) catch |err|
            // What a git server sends for a commit it doesn't have: an error line, then the end.
            return network(seen, if (err == error.EndOfStream) error.GitCommitMissing else err);
        defer stream.deinit();
        return savePack(io, &stream, fetch.path, fetch.events, fetch.label, fetch.pulse, seen);
    }

    /// Why reading the pack failed: the git client's own reason, or the connection's.
    fn streamError(stream: *zig_git.Session.FetchStream) anyerror {
        if (stream.err) |err| if (err != error.ReadFailed) return err;
        return readError(&stream.request, null);
    }

    /// A failed try that another try may fix, with what was seen.
    fn network(seen: *Outcome, err: anyerror) anyerror {
        if (err == error.OutOfMemory or err == error.Canceled) return err;
        seen.* = .{ .err = err };
        return error.NetworkFailed;
    }

    /// Zig's own lookup: the hosts file, then Windows' `DnsQueryEx`, the path antivirus
    /// filters intercept. Runs alongside the reading of its answers, as Zig's own
    /// `HostName.connectMany` does, so a long answer can't fill the queue and wait forever.
    fn lookup(_: ?*anyopaque, io: std.Io, host: []const u8, out: []std.Io.net.IpAddress) anyerror!usize {
        const HostName = std.Io.net.HostName;
        const name = try HostName.init(host);
        var buffer: [32]HostName.LookupResult = undefined;
        var queue: std.Io.Queue(HostName.LookupResult) = .init(&buffer);
        var looking = io.async(HostName.lookup, .{ name, io, &queue, .{ .port = 443 } });
        defer looking.cancel(io) catch {};
        var count: usize = 0;
        while (queue.getOne(io)) |result| switch (result) {
            .address => |address| if (count < out.len) {
                out[count] = address;
                count += 1;
            },
            .canonical_name => {},
        } else |err| switch (err) {
            error.Closed => {},
            else => |e| return e,
        }
        try looking.await(io);
        return count;
    }

    /// What Zig's `fetch` does, without its panic when the connection drops in the middle
    /// of a body: three redirects at most, and compressed bodies unpacked.
    fn get(context: ?*anyopaque, url: []const u8, out: *std.Io.Writer) anyerror!u16 {
        const self: *Http = @ptrCast(@alignCast(context.?));
        const client = &self.client;
        self.retry_after = 0;
        var request = try client.request(.GET, try std.Uri.parse(url), .{
            .redirect_behavior = .init(3),
            // GitHub's API refuses requests without a User-Agent.
            .headers = .{ .user_agent = .{ .override = "ZZZPSTools" } },
        });
        defer request.deinit();
        try request.sendBodiless();
        var redirect_buffer: [8 * 1024]u8 = undefined;
        var response = request.receiveHead(&redirect_buffer) catch |err| switch (err) {
            error.ReadFailed => return readError(&request, null),
            else => |e| return e,
        };
        const status = response.head.status;
        if (status == .too_many_requests) {
            var headers = response.head.iterateHeaders();
            while (headers.next()) |header| {
                if (std.ascii.eqlIgnoreCase(header.name, "retry-after")) self.retry_after = std.fmt.parseInt(u32, header.value, 10) catch 0;
            }
        }
        const encoding = response.head.content_encoding;
        const decompress_buffer: []u8 = switch (encoding) {
            .identity => &.{},
            .zstd => try client.allocator.alloc(u8, std.compress.zstd.default_window_len),
            .deflate, .gzip => try client.allocator.alloc(u8, std.compress.flate.max_window_len),
            .compress => return error.UnsupportedCompressionMethod,
        };
        defer client.allocator.free(decompress_buffer);
        var transfer_buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        const body = response.readerDecompressing(&transfer_buffer, &decompress, decompress_buffer);
        _ = body.streamRemaining(out) catch |err| switch (err) {
            // `decompress` is only set up for a compressed body.
            error.ReadFailed => return readError(&request, if (encoding == .identity) null else &decompress),
            // A `Head` cut at its cap ends the body on purpose; the status stands.
            error.WriteFailed => |e| return if (Head.isCut(out)) @backingInt(status) else e,
        };
        // Zig takes a closed connection as the end of the body, even before its Content-Length.
        if (encoding == .identity and request.reader.state == .body_remaining_content_length) return error.EndOfStream;
        return @backingInt(status);
    }

    /// Why reading `request`'s reply failed with `error.ReadFailed`: a broken chunk, the
    /// connection's own error (a reset, a secure connection cut off), or a broken compressed
    /// body. `fetch` only looks for the first, and panics when it's anything else.
    fn readError(request: *std.http.Client.Request, decompress: ?*const std.http.Decompress) anyerror {
        if (request.reader.body_err) |err| return err;
        if (request.connection) |connection| {
            if (connection.stream_reader.err) |err| return err;
            if (connection.protocol == .tls) {
                // What `Connection.getReadError` reads, without its panic when neither is set.
                const tls: *std.crypto.tls.Client = @alignCast(@fieldParentPtr("reader", connection.reader()));
                if (tls.read_err) |err| return err;
            }
        }
        if (decompress) |unpacking| switch (unpacking.*) {
            .flate => |*flate| if (flate.err) |err| return err,
            .zstd => |*zstd| if (zstd.err) |err| return err,
            .none => {},
        };
        return error.ReadFailed;
    }
};

/// Test helper: serves pages from a table; anything else is a 404.
pub const Fake = struct {
    allocator: std.mem.Allocator,
    pages: std.StringHashMapUnmanaged([]const u8) = .empty,
    /// How many of the next requests fail as if the connection dropped.
    failures: usize = 0,
    /// Set to make every request wait here, as a connection that stops answering does,
    /// until it's cancelled.
    stalls: ?std.Io = null,
    /// With `stalls`: only requests whose address starts with this wait.
    stalls_only: ?[]const u8 = null,
    requests: usize = 0,
    /// How many git fetches were asked for (also counted in `requests`).
    repo_fetches: usize = 0,
    /// Set to keep each page request's address in `urls`.
    record_urls: bool = false,
    urls: std.ArrayList([]u8) = .empty,
    /// Requests whose address starts with `prefix` fail as `outcome`, `times` times.
    scripted: std.ArrayList(Scripted) = .empty,
    last_failure: ?Failure = null,
    /// The `Retry-After` seconds every scripted status answer pretends to carry (0: none).
    retry_after: u32 = 0,
    /// Pretend DNS answers; a host not listed fails the lookup.
    dns: std.StringHashMapUnmanaged([]const std.Io.net.IpAddress) = .empty,
    /// Pretend a proxy is set, as `HTTPS_PROXY` does.
    proxied: bool = false,
    /// Pretend git repositories: `<url>#<commit>` -> its files.
    repos: std.StringHashMapUnmanaged([]const RepoFile) = .empty,
    /// Set to send each page in `pieces` parts with `gap_ms` between them, as a slow line does.
    trickle: ?Trickle = null,
    /// How long a git fetch's checkout takes once its pack has arrived, as a slow PC's does.
    checkout_ms: i64 = 0,
    /// Pretend whole repositories: `url` -> its refs and its pack (`putGitRepo`).
    git_repos: std.StringHashMapUnmanaged(GitRepo) = .empty,
    /// How many ref lists and pack fetches were asked for (also counted in `requests`).
    ref_lists: usize = 0,
    pack_fetches: usize = 0,
    /// The commits the last pack fetch asked for.
    last_wants: []const []const u8 = &.{},
    /// How long after its pack is written a pack fetch goes on, as a slow line does.
    pack_ms: i64 = 0,
    /// Passed on as `Net.copies` (`testing.copiesAt`).
    copies: ?*Copies = null,

    pub const GitRepo = struct { refs: []const GitRef, pack: []const u8 };
    pub const Scripted = struct { prefix: []const u8, outcome: Outcome, times: usize };
    pub const Trickle = struct { io: std.Io, pieces: usize, gap_ms: i64 };

    pub fn deinit(self: *Fake) void {
        var keys = self.repos.keyIterator();
        while (keys.next()) |key| self.allocator.free(key.*);
        self.repos.deinit(self.allocator);
        self.git_repos.deinit(self.allocator);
        self.pages.deinit(self.allocator);
        self.scripted.deinit(self.allocator);
        self.dns.deinit(self.allocator);
        for (self.urls.items) |url| self.allocator.free(url);
        self.urls.deinit(self.allocator);
    }

    /// `body` must outlive the fake.
    pub fn put(self: *Fake, url: []const u8, body: []const u8) !void {
        try self.pages.put(self.allocator, url, body);
    }

    /// A git repository at `url` with `commit`, whose files are `files`; they must outlive the fake.
    pub fn putRepo(self: *Fake, url: []const u8, commit: []const u8, files: []const RepoFile) !void {
        const key = try std.fmt.allocPrint(self.allocator, "{s}#{s}", .{ url, commit });
        const slot = try self.repos.getOrPut(self.allocator, key);
        if (slot.found_existing) self.allocator.free(key);
        slot.value_ptr.* = files;
    }

    /// A whole git repository at `url`, with `refs` and its history as `pack`; they must outlive the fake.
    pub fn putGitRepo(self: *Fake, url: []const u8, listed: []const GitRef, pack_bytes: []const u8) !void {
        try self.git_repos.put(self.allocator, url, .{ .refs = listed, .pack = pack_bytes });
    }

    /// `addresses` must outlive the fake.
    pub fn answer(self: *Fake, host: []const u8, addresses: []const std.Io.net.IpAddress) !void {
        try self.dns.put(self.allocator, host, addresses);
    }

    /// Makes requests to addresses starting with `prefix` fail as `outcome`, `times` times.
    pub fn failWith(self: *Fake, prefix: []const u8, outcome: Outcome, times: usize) !void {
        try self.scripted.append(self.allocator, .{ .prefix = prefix, .outcome = outcome, .times = times });
    }

    pub fn net(self: *Fake) Net {
        return .{ .context = self, .getFn = get, .gitFn = git, .refsFn = refs, .packFn = pack, .lookupFn = lookup, .retry_waits_ms = &.{ 0, 0, 0 }, .failure = &self.last_failure, .retry_after = &self.retry_after, .proxied = self.proxied, .copies = self.copies };
    }

    /// Scripted failures come before the files are written; `failures` after, so a dropped
    /// try leaves files behind, as a real one cut off part-way can.
    /// The Io to wait on when a request to `url` stalls (`stalls`, `stalls_only`).
    fn stalled(self: *const Fake, url: []const u8) ?std.Io {
        const io = self.stalls orelse return null;
        if (self.stalls_only) |prefix| if (!std.mem.startsWith(u8, url, prefix)) return null;
        return io;
    }

    fn git(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: GitFetch, seen: *Outcome) anyerror!u64 {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        self.repo_fetches += 1;
        if (self.stalled(fetch.repo_url)) |waits| try waits.sleep(.fromSeconds(600), .awake);
        for (self.scripted.items) |*scripted| {
            if (scripted.times == 0 or !std.mem.startsWith(u8, fetch.repo_url, scripted.prefix)) continue;
            scripted.times -= 1;
            seen.* = scripted.outcome;
            return error.NetworkFailed;
        }
        const files = self.repos.get(try std.fmt.allocPrint(allocator, "{s}#{s}", .{ fetch.repo_url, fetch.commit })) orelse {
            seen.* = .{ .err = error.GitCommitMissing };
            return error.NetworkFailed;
        };
        // The pack has arrived: what follows is the checkout, the PC's own work, no longer
        // watched for a stall, as the real one does.
        if (fetch.pulse) |pulse| pulse.done();
        if (self.checkout_ms > 0) try io.sleep(.fromMilliseconds(self.checkout_ms), .awake);
        var dest = try std.Io.Dir.cwd().openDir(io, fetch.dest, .{});
        defer dest.close(io);
        var bytes: u64 = 0;
        for (files) |file| {
            if (std.fs.path.dirname(file.path)) |parent| try dest.createDirPath(io, parent);
            try dest.writeFile(io, .{ .sub_path = file.path, .data = file.data });
            bytes += file.data.len;
        }
        // As the real one shows the pack arriving, so a test can press Ctrl+C during a fetch.
        if (fetch.events) |events| events.progress(fetch.label, bytes, 0);
        if (self.failures > 0) {
            self.failures -= 1;
            seen.* = .{ .err = error.ConnectionResetByPeer };
            return error.NetworkFailed;
        }
        return bytes;
    }

    /// The scripted failure for `url`, if one is due: it is used up and returned as the outcome.
    fn scriptedFor(self: *Fake, url: []const u8, seen: *Outcome) bool {
        for (self.scripted.items) |*scripted| {
            if (scripted.times == 0 or !std.mem.startsWith(u8, url, scripted.prefix)) continue;
            scripted.times -= 1;
            seen.* = scripted.outcome;
            return true;
        }
        return false;
    }

    fn refs(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, repo_url: []const u8, seen: *Outcome) anyerror![]GitRef {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        self.ref_lists += 1;
        if (self.stalled(repo_url)) |waits| try waits.sleep(.fromSeconds(600), .awake);
        if (self.scriptedFor(repo_url, seen)) return error.NetworkFailed;
        const repo = self.git_repos.get(repo_url) orelse {
            seen.* = .{ .err = error.GitCommitMissing };
            return error.NetworkFailed;
        };
        if (self.failures > 0) {
            self.failures -= 1;
            seen.* = .{ .err = error.ConnectionResetByPeer };
            return error.NetworkFailed;
        }
        const found = try allocator.alloc(GitRef, repo.refs.len);
        for (repo.refs, found) |ref, *copy| copy.* = .{ .name = try allocator.dupe(u8, ref.name), .commit = try allocator.dupe(u8, ref.commit) };
        _ = io;
        return found;
    }

    fn pack(context: ?*anyopaque, allocator: std.mem.Allocator, io: std.Io, fetch: PackFetch, seen: *Outcome) anyerror!u64 {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        self.pack_fetches += 1;
        self.last_wants = fetch.wants;
        if (self.stalled(fetch.repo_url)) |waits| try waits.sleep(.fromSeconds(600), .awake);
        if (self.scriptedFor(fetch.repo_url, seen)) return error.NetworkFailed;
        const repo = self.git_repos.get(fetch.repo_url) orelse {
            seen.* = .{ .err = error.GitCommitMissing };
            return error.NetworkFailed;
        };
        _ = allocator;
        const cwd = std.Io.Dir.cwd();
        if (std.fs.path.dirname(fetch.path)) |folder| try cwd.createDirPath(io, folder);
        try cwd.writeFile(io, .{ .sub_path = fetch.path, .data = repo.pack });
        // The pack has arrived, as the real one's end does.
        if (fetch.events) |events| events.progress(fetch.label, repo.pack.len, 0);
        if (fetch.pulse) |pulse| pulse.beat(io);
        if (self.pack_ms > 0) try io.sleep(.fromMilliseconds(self.pack_ms), .awake);
        if (self.failures > 0) {
            self.failures -= 1;
            seen.* = .{ .err = error.ConnectionResetByPeer };
            return error.NetworkFailed;
        }
        return repo.pack.len;
    }

    fn lookup(context: ?*anyopaque, _: std.Io, host: []const u8, out: []std.Io.net.IpAddress) anyerror!usize {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        const addresses = self.dns.get(host) orelse return error.UnknownHostName;
        const count = @min(addresses.len, out.len);
        @memcpy(out[0..count], addresses[0..count]);
        return count;
    }

    fn get(context: ?*anyopaque, url: []const u8, out: *std.Io.Writer) anyerror!u16 {
        const self: *Fake = @ptrCast(@alignCast(context.?));
        self.requests += 1;
        if (self.record_urls) try self.urls.append(self.allocator, try self.allocator.dupe(u8, url));
        if (self.stalled(url)) |io| try io.sleep(.fromSeconds(600), .awake);
        if (self.failures > 0) {
            self.failures -= 1;
            return error.ConnectionResetByPeer;
        }
        for (self.scripted.items) |*scripted| {
            if (scripted.times == 0 or !std.mem.startsWith(u8, url, scripted.prefix)) continue;
            scripted.times -= 1;
            switch (scripted.outcome) {
                .err => |err| return err,
                .status => |status| {
                    try writeBody(out, "scripted");
                    return status;
                },
            }
        }
        const body = self.pages.get(url) orelse {
            try writeBody(out, "Not Found");
            return 404;
        };
        if (self.trickle) |slow| {
            // Each piece is flushed on its way, as data arriving off the network is.
            const piece = (body.len + slow.pieces - 1) / slow.pieces;
            var at: usize = 0;
            while (at < body.len) : (at += piece) {
                if (at != 0) try slow.io.sleep(.fromMilliseconds(slow.gap_ms), .awake);
                try out.writeAll(body[at..@min(body.len, at + piece)]);
                try out.flush();
            }
            return 200;
        }
        try writeBody(out, body);
        return 200;
    }

    /// A body cut by a `Head` is not a failure, as with the real network.
    fn writeBody(out: *std.Io.Writer, body: []const u8) !void {
        out.writeAll(body) catch |err| if (err != error.WriteFailed or !Head.isCut(out)) return err;
    }
};

test "a rate limit keeps the site's Retry-After, and only a rate limit does" {
    var fake: Fake = .{ .allocator = std.testing.allocator };
    defer fake.deinit();
    const network = fake.net();
    const url = "https://gitlab.com/api/v4/projects/a%2Fb/repository/branches";
    fake.retry_after = 3200;
    try fake.failWith(url, .{ .status = 429 }, 1);
    try std.testing.expectError(error.RateLimited, network.text(std.testing.allocator, std.testing.io, url));
    try std.testing.expectEqual(@as(u32, 3200), network.lastFailure().?.retry_after);
    try fake.failWith(url, .{ .status = 403 }, 1);
    try std.testing.expectError(error.DownloadRefused, network.text(std.testing.allocator, std.testing.io, url));
    try std.testing.expectEqual(@as(u32, 0), network.lastFailure().?.retry_after);
}

const Recorder = @import("events.zig").Recorder;
const zift = @import("zift");

test "text retries a dropped connection and gives up after three retries" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    defer fake.deinit();
    try fake.put("https://example.test/a", "hello");
    const net = fake.net();

    fake.failures = 2;
    const body = try net.text(allocator, io, "https://example.test/a");
    defer allocator.free(body);
    try std.testing.expectEqualStrings("hello", body);
    try std.testing.expectEqual(@as(usize, 3), fake.requests);

    fake.requests = 0;
    fake.failures = 10;
    try std.testing.expectError(error.ConnectionDropped, net.text(allocator, io, "https://example.test/a"));
    try std.testing.expectEqual(@as(usize, 4), fake.requests);

    fake.requests = 0;
    fake.failures = 0;
    try std.testing.expectError(error.NotFound, net.text(allocator, io, "https://example.test/missing"));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
}

test "a request that stops answering is given up on after its time limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/a", "hello");
    try std.testing.expectEqualStrings("hello", try fake.net().textWithin(allocator, io, "https://example.test/a", 5000));

    fake.stalls = io;
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.TimedOut, fake.net().textWithin(allocator, io, "https://example.test/a", 200));
    try std.testing.expectEqual(Cause.no_answer, fake.last_failure.?.cause);
    try std.testing.expectEqualStrings("example.test", fake.last_failure.?.host());
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 5000);
    // One try only.
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
}

test "a real server that takes the connection but never answers is given up on too" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    // Windows accepts the connection for a listening socket even though nothing reads it.
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/names.json", .{server.socket.address.getPort()});
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.TimedOut, http.net().textWithin(allocator, io, url, 300));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 5000);
}

test "a download that stops sending is retried, then fails as a dropped connection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/zig.zip", "pretend zip");
    fake.stalls = io;
    var network = fake.net();
    network.stall_ms = 100;
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.ConnectionDropped, network.download(io, "https://example.test/zig.zip", try tmpPath(allocator, &tmp, "zig.zip"), null, "Downloading", 0));
    try std.testing.expectEqual(@as(usize, 4), fake.requests);
    try std.testing.expectEqual(Cause.dropped, fake.last_failure.?.cause);
    try std.testing.expectEqualStrings("DownloadStalled", fake.last_failure.?.error_name);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "zig.zip", .{}));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 5000);
}

test "a slow download that keeps sending is never cut off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/big", "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789");
    // Each gap is well under the limit; the whole download, about 600 ms, is well over it.
    fake.trickle = .{ .io = io, .pieces = 10, .gap_ms = 60 };
    var network = fake.net();
    network.stall_ms = 200;
    const saved = try network.download(io, "https://example.test/big", try tmpPath(allocator, &tmp, "big"), null, "Downloading", 0);
    try std.testing.expectEqual(@as(u64, 100), saved.bytes);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
}

test "a git fetch that stops sending is retried, then leaves no folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.putRepo("https://git.example.test/a.git", example_commit, &.{.{ .path = "build.zig", .data = "// build" }});
    fake.stalls = io;
    fake.stalls_only = "https://git.example.test/";
    var network = fake.net();
    network.stall_ms = 100;
    const fetch: GitFetch = .{ .repo_url = "https://git.example.test/a.git", .commit = example_commit, .dest = try tmpPath(allocator, &tmp, "src") };
    try std.testing.expectError(error.ConnectionDropped, network.fetchGit(allocator, io, fetch));
    try std.testing.expectEqual(@as(usize, 4), fake.requests);
    try std.testing.expectEqualStrings("DownloadStalled", fake.last_failure.?.error_name);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src", .{}));
}

test "a request for text that stops answering is retried, then fails as dropped" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/list.json", "{}");
    fake.stalls = io;
    var network = fake.net();
    network.stall_ms = 100;
    try std.testing.expectError(error.ConnectionDropped, network.text(allocator, io, "https://example.test/list.json"));
    try std.testing.expectEqual(@as(usize, 4), fake.requests);
    try std.testing.expectEqual(Cause.dropped, fake.last_failure.?.cause);
}

test "cancelling a download while it waits stops at once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/zig.zip", "pretend zip");
    fake.stalls = io;
    var recorder: Recorder = .init(allocator, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    network.stall_ms = 60_000;
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    var downloading = try io.concurrent(Net.download, .{ network, io, "https://example.test/zig.zip", try tmpPath(allocator, &tmp, "zig.zip"), null, "Downloading", 0 });
    try io.sleep(.fromMilliseconds(100), .awake);
    try std.testing.expectError(error.Canceled, downloading.cancel(io));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expect(!recorder.noted("waiting"));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 5000);
}

test "Ctrl+C or Stop during a stalled download ends it at once, without retrying" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/zig.zip", "pretend zip");
    fake.stalls = io;
    var recorder: Recorder = .init(allocator, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    network.stall_ms = 3000;
    network.stopped = zift.stopRequested;
    defer zift.clearStop();
    var downloading = try io.concurrent(Net.download, .{ network, io, "https://example.test/zig.zip", try tmpPath(allocator, &tmp, "zig.zip"), null, "Downloading", 0 });
    try io.sleep(.fromMilliseconds(100), .awake);
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    zift.requestStop();
    try std.testing.expectError(error.Interrupted, downloading.await(io));
    // Within about a second (the watcher's step at a 3 s limit is 750 ms), well before the limit.
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 2500);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expect(!recorder.noted("waiting"));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "zig.zip", .{}));
}

test "a try that fails after Ctrl+C or Stop isn't retried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/list.json", "{}");
    fake.failures = 10;
    var recorder: Recorder = .init(allocator, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    network.retry_waits_ms = &.{ 2000, 2000, 2000 };
    network.stopped = zift.stopRequested;
    zift.requestStop();
    defer zift.clearStop();
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.Interrupted, network.text(allocator, io, "https://example.test/list.json"));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 1500);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expect(!recorder.noted("waiting"));
}

test "a download that keeps sending still finishes after Ctrl+C or Stop" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/big", "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789");
    // Each gap (60 ms) is well under the watcher's step (500 ms at a 2 s limit).
    fake.trickle = .{ .io = io, .pieces = 10, .gap_ms = 60 };
    var network = fake.net();
    network.stall_ms = 2000;
    network.stopped = zift.stopRequested;
    zift.requestStop();
    defer zift.clearStop();
    const saved = try network.download(io, "https://example.test/big", try tmpPath(allocator, &tmp, "big"), null, "Downloading", 0);
    try std.testing.expectEqual(@as(u64, 100), saved.bytes);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
}

test "a stoppable download ends at a Stop while data still comes, and leaves nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/big", "0123456789012345678901234567890123456789012345678901234567890123456789012345678901234567890123456789");
    // The whole download takes about 2.7 s.
    fake.trickle = .{ .io = io, .pieces = 10, .gap_ms = 300 };
    var network = fake.net();
    network.stall_ms = 2000;
    const asked = struct {
        fn stop() bool {
            return true;
        }
    };
    network.stopped = asked.stop;
    const path = try tmpPath(allocator, &tmp, "big");
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.Interrupted, network.downloadStoppable(io, "https://example.test/big", path, null, "Downloading", 0));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 1500);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
    // Any other download still finishes first.
    fake.trickle = .{ .io = io, .pieces = 10, .gap_ms = 60 };
    try std.testing.expectEqual(@as(u64, 100), (try network.download(io, "https://example.test/big", path, null, "Downloading", 0)).bytes);
}

test "a slow checkout after a git fetch's pack has arrived is never cut off" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.putRepo("https://git.example.test/a.git", example_commit, &.{.{ .path = "build.zig", .data = "// build" }});
    // The checkout takes four times the limit, with nothing arriving meanwhile.
    fake.checkout_ms = 400;
    var network = fake.net();
    network.stall_ms = 100;
    const fetch: GitFetch = .{ .repo_url = "https://git.example.test/a.git", .commit = example_commit, .dest = try tmpPath(allocator, &tmp, "src") };
    try network.fetchGit(allocator, io, fetch);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    _ = try tmp.dir.statFile(io, "src/build.zig", .{});
}

/// Test helper: a real server that reads one request, sends `reply`, then keeps the connection
/// open and quiet for `hold_ms`, as a site that stops sending part-way does.
fn serveAndGoQuiet(io: std.Io, server: *std.Io.net.Server, reply: []const u8, hold_ms: i64) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    while (!std.mem.eql(u8, try reader.interface.takeDelimiterInclusive('\n'), "\r\n")) {}
    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    try writer.interface.writeAll(reply);
    try writer.interface.flush();
    try io.sleep(.fromMilliseconds(hold_ms), .awake);
}

test "a real server that sends part of a body and goes quiet is given up on" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveAndGoQuiet, .{ io, &server, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial", 3000 });
    defer serving.cancel(io) catch {};
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var network = http.net();
    network.stall_ms = 300;
    network.retry_waits_ms = &.{};
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/names.json", .{server.socket.address.getPort()});
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.ConnectionDropped, network.text(allocator, io, url));
    try std.testing.expectEqualStrings("DownloadStalled", http.last_failure.?.error_name);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - before < 3000);
}

test "fetch reads at most its cap and still counts the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    const big = try allocator.alloc(u8, 100_000);
    @memset(big, 'a');
    try fake.put("https://example.test/big", big);
    const body = try fake.net().fetch(allocator, io, "https://example.test/big", .{ .limit_ms = 5000, .max_bytes = 65536 });
    try std.testing.expectEqual(@as(usize, 65536), body.len);
    try std.testing.expectError(error.NotFound, fake.net().fetch(allocator, io, "https://example.test/gone", .{ .limit_ms = 5000, .max_bytes = 65536 }));
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
}

test "fetch tries once more at once, then gives up, and gives up at its limit" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/a", "hello");
    const how: Fetch = .{ .limit_ms = 5000, .max_bytes = 100 };
    // One dropped connection is recovered from.
    fake.failures = 1;
    try std.testing.expectEqualStrings("hello", try fake.net().fetch(allocator, io, "https://example.test/a", how));
    try std.testing.expectEqual(@as(usize, 2), fake.requests);

    // Two are not: one retry only.
    fake.requests = 0;
    fake.failures = 2;
    try std.testing.expectError(error.ConnectionDropped, fake.net().fetch(allocator, io, "https://example.test/a", how));
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
    try std.testing.expectEqual(Cause.dropped, fake.net().lastFailure().?.cause);

    // A 404 is not retried.
    fake.requests = 0;
    try std.testing.expectError(error.NotFound, fake.net().fetch(allocator, io, "https://example.test/gone", how));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);

    // No answer is not retried, and the limit holds.
    fake.requests = 0;
    fake.stalls = io;
    const before = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.TimedOut, fake.net().fetch(allocator, io, "https://example.test/a", .{ .limit_ms = 200, .max_bytes = 100 }));
    const took = std.Io.Timestamp.now(io, .awake).toMilliseconds() - before;
    try std.testing.expect(took >= 200 and took < 5000);
    try std.testing.expectEqual(Cause.no_answer, fake.last_failure.?.cause);
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
}

test "fetch retries a stale pooled connection's WriteFailed and HttpConnectionClosing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/a", "hello");
    const how: Fetch = .{ .limit_ms = 5000, .max_bytes = 100 };
    const errors = [_]anyerror{ error.WriteFailed, error.HttpConnectionClosing };
    for (errors) |err| {
        fake.requests = 0;
        try fake.failWith("https://example.test/a", .{ .err = err }, 1);
        try std.testing.expectEqualStrings("hello", try fake.net().fetch(allocator, io, "https://example.test/a", how));
        try std.testing.expectEqual(@as(usize, 2), fake.requests);
    }
}

/// Test helper: a real server that answers one request on each of two connections and closes
/// each after its reply, as a site does with an idle pooled connection.
fn serveTwoConnections(io: std.Io, server: *std.Io.net.Server, replies: []const []const u8) !void {
    try serve(io, server, replies[0..1], .close);
    try serve(io, server, replies[1..2], .close);
}

test "fetch on a real client recovers when the site closed the pooled connection" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    const replies = [_][]const u8{
        "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nfirst",
        "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\nsecond",
    };
    var serving = try io.concurrent(serveTwoConnections, .{ io, &server, &replies });
    defer serving.cancel(io) catch {};
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/list.json", .{server.socket.address.getPort()});
    const how: Fetch = .{ .limit_ms = 5000, .max_bytes = 100 };
    try std.testing.expectEqualStrings("first", try http.net().fetch(allocator, io, url, how));
    try std.testing.expectEqualStrings("second", try http.net().fetch(allocator, io, url, how));
}

test "fetch takes a web page only when one is wanted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/p", "<!DOCTYPE html><html>");
    try std.testing.expectError(error.GotWebPage, fake.net().fetch(allocator, io, "https://example.test/p", .{ .limit_ms = 5000, .max_bytes = 100 }));
    try std.testing.expectEqualStrings("<!DOCTYPE html><html>", try fake.net().fetch(allocator, io, "https://example.test/p", .{ .limit_ms = 5000, .max_bytes = 100, .page = true }));
}

test "a real connection is cut at the cap and gives its status" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    const tail: [990]u8 = @splat('x');
    const replies = [_][]const u8{"HTTP/1.1 200 OK\r\nContent-Length: 1000\r\n\r\n0123456789" ++ tail};
    var serving = try io.concurrent(serve, .{ io, &server, &replies, .close });
    defer serving.cancel(io) catch {};
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/list.json", .{server.socket.address.getPort()});
    try std.testing.expectEqualStrings("0123456789", try http.net().fetch(allocator, io, url, .{ .limit_ms = 5000, .max_bytes = 10 }));
}

test "a 404 whose body is longer than the cap is still not found" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    // The fake's 404 says "Not Found": longer than 4 bytes.
    var fake: Fake = .{ .allocator = allocator };
    try std.testing.expectError(error.NotFound, fake.net().fetch(allocator, io, "https://example.test/gone", .{ .limit_ms = 5000, .max_bytes = 4 }));

    // A real one, with a page of 1000 bytes.
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    const tail: [990]u8 = @splat('x');
    const replies = [_][]const u8{"HTTP/1.1 404 Not Found\r\nContent-Length: 1000\r\n\r\n0123456789" ++ tail};
    var serving = try io.concurrent(serve, .{ io, &server, &replies, .close });
    defer serving.cancel(io) catch {};
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/gone.json", .{server.socket.address.getPort()});
    try std.testing.expectError(error.NotFound, http.net().fetch(allocator, io, url, .{ .limit_ms = 5000, .max_bytes = 10 }));
}

test "a reply with about 20 KB of headers is still read" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    const filler: [20000]u8 = @splat('a');
    const replies = [_][]const u8{"HTTP/1.1 200 OK\r\nLink: " ++ filler ++ "\r\nContent-Length: 5\r\n\r\nhello"};
    var serving = try io.concurrent(serve, .{ io, &server, &replies, .close });
    defer serving.cancel(io) catch {};
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/page", .{server.socket.address.getPort()});
    try std.testing.expectEqualStrings("hello", try http.net().fetch(allocator, io, url, .{ .limit_ms = 5000, .max_bytes = 100 }));
}

/// How `serve` ends its connection.
const Ending = enum {
    /// Normally, after reading every request.
    close,
    /// Once the client is reading the last reply, with that reply's request left unread,
    /// which makes Windows reset the connection, as a crashed server or a dropped line does.
    reset,
};

/// Test helper: a real server that answers one connection's requests with `replies`, in
/// order, then ends it as `ending` says. Each request it reads must carry ZZZPSTools'
/// User-Agent.
fn serve(io: std.Io, server: *std.Io.net.Server, replies: []const []const u8, ending: Ending) !void {
    const stream = try server.accept(io);
    defer stream.close(io);
    var read_buffer: [1024]u8 = undefined;
    var reader = stream.reader(io, &read_buffer);
    var write_buffer: [256]u8 = undefined;
    var writer = stream.writer(io, &write_buffer);
    for (replies, 0..) |reply, i| {
        if (ending == .close or i + 1 < replies.len) {
            var user_agent = false;
            while (true) {
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (std.mem.eql(u8, line, "\r\n")) break;
                if (std.ascii.eqlIgnoreCase(line, "User-Agent: ZZZPSTools\r\n")) user_agent = true;
            }
            if (!user_agent) return error.NoUserAgent;
        }
        try writer.interface.writeAll(reply);
        try writer.interface.flush();
    }
    if (ending == .reset) try io.sleep(.fromMilliseconds(300), .awake);
}

test "a real server's reply is read whole: plain, compressed, or after a redirect" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    // "hello", gzipped.
    const gzip_hello = "\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\x0a\xcb\x48\xcd\xc9\xc9\x07\x00\x86\xa6\x10\x36\x05\x00\x00\x00";
    const cases = [_][]const []const u8{
        &.{"HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"},
        &.{"HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 25\r\n\r\n" ++ gzip_hello},
        &.{ "HTTP/1.1 302 Found\r\nLocation: /moved.json\r\nContent-Length: 0\r\n\r\n", "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello" },
    };
    for (cases) |replies| {
        const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try any_port.listen(io, .{});
        defer server.deinit(io);
        var serving = try io.concurrent(serve, .{ io, &server, replies, .close });
        defer serving.cancel(io) catch {};
        var http: Http = .init(std.testing.allocator, io);
        defer http.deinit();
        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/names.json", .{server.socket.address.getPort()});
        try std.testing.expectEqualStrings("hello", try http.net().textWithin(allocator, io, url, 5000));
        try serving.await(io);
    }
}

test "a connection cut off in the middle of a reply is a dropped connection, not a crash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const Case = struct { reply: []const u8, ending: Ending, error_name: []const u8 };
    const cases = [_]Case{
        // Zig's own `fetch` panicked on these two.
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial", .ending = .reset, .error_name = "ConnectionResetByPeer" },
        .{ .reply = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n64\r\npartial", .ending = .reset, .error_name = "ConnectionResetByPeer" },
        // Zig takes a normal close as the end of the body, however much more was promised.
        .{ .reply = "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\npartial", .ending = .close, .error_name = "EndOfStream" },
        .{ .reply = "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n64\r\npartial", .ending = .close, .error_name = "HttpChunkTruncated" },
    };
    for (cases) |case| {
        const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var server = try any_port.listen(io, .{});
        defer server.deinit(io);
        const replies = [_][]const u8{case.reply};
        var serving = try io.concurrent(serve, .{ io, &server, &replies, case.ending });
        defer serving.cancel(io) catch {};
        var http: Http = .init(std.testing.allocator, io);
        defer http.deinit();
        const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/names.json", .{server.socket.address.getPort()});
        try std.testing.expectError(error.ConnectionDropped, http.net().textWithin(allocator, io, url, 5000));
        try std.testing.expectEqual(Cause.dropped, http.last_failure.?.cause);
        try std.testing.expectEqualStrings(case.error_name, http.last_failure.?.error_name);
        try serving.await(io);
    }
}

/// Test helper: a pretend git server. It answers requests with `replies`, in order and across
/// connections (when one ends, the next is accepted), then ends as `ending` says. It reads each
/// request's head and, with a `Content-Length`, its body. Git's requests carry Zig's own
/// User-Agent, so unlike `serve` it doesn't look for ZZZPSTools'. With `bodies`, each request's
/// body is kept in it (in a page allocator's memory, as a test's own).
fn serveGit(io: std.Io, server: *std.Io.net.Server, replies: []const []const u8, ending: Ending, bodies: ?*std.ArrayList([]const u8)) !void {
    var next: usize = 0;
    while (next < replies.len) {
        const stream = try server.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var reader = stream.reader(io, &read_buffer);
        var write_buffer: [256]u8 = undefined;
        var writer = stream.writer(io, &write_buffer);
        requests: while (next < replies.len) : (next += 1) {
            // A reset leaves the last request unread, as `serve` does.
            if (ending == .close or next + 1 < replies.len) {
                var body: usize = 0;
                while (true) {
                    const line = reader.interface.takeDelimiterInclusive('\n') catch |err| switch (err) {
                        error.EndOfStream => break :requests,
                        else => |e| return e,
                    };
                    if (std.mem.eql(u8, line, "\r\n")) break;
                    if (std.ascii.startsWithIgnoreCase(line, "Content-Length: "))
                        body = try std.fmt.parseUnsigned(usize, std.mem.trimEnd(u8, line["Content-Length: ".len..], "\r\n"), 10);
                }
                if (bodies) |kept| {
                    try kept.append(std.heap.page_allocator, try reader.interface.readAllocAll(std.heap.page_allocator, body));
                } else try reader.interface.discardAll(body);
            }
            try writer.interface.writeAll(replies[next]);
            try writer.interface.flush();
            // Closed once the client is reading the last reply, which Windows turns into a reset.
            if (ending == .reset and next + 1 == replies.len) try io.sleep(.fromMilliseconds(300), .awake);
        }
    }
}

/// One git packet line: its length (4 hex digits, itself included), then `data`.
fn pkt(allocator: std.mem.Allocator, data: []const u8) ![]u8 {
    return std.fmt.allocPrint(allocator, "{x:0>4}{s}", .{ data.len + 4, data });
}

/// A 200 reply of `content_type` whose `Content-Length` promises `missing` more bytes than `body`.
fn gitReply(allocator: std.mem.Allocator, content_type: []const u8, body: []const u8, missing: usize) ![]u8 {
    return std.fmt.allocPrint(allocator, "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ content_type, body.len + missing, body });
}

/// What a protocol v2 git server answers to `info/refs`.
fn gitCapabilities(allocator: std.mem.Allocator) ![]u8 {
    const body = try std.mem.concat(allocator, u8, &.{ try pkt(allocator, "version 2\n"), try pkt(allocator, "fetch=shallow\n"), try pkt(allocator, "object-format=sha1\n"), "0000" });
    return gitReply(allocator, "application/x-git-upload-pack-advertisement", body, 0);
}

/// What it answers to a fetch: a `packfile` section carrying `pack` on band 1. With `cut`, the
/// last `cut` bytes of the answer aren't sent, though its `Content-Length` still counts them.
fn gitPack(allocator: std.mem.Allocator, pack: []const u8, cut: usize) ![]u8 {
    const body = try std.mem.concat(allocator, u8, &.{ try pkt(allocator, "packfile\n"), try pkt(allocator, try std.mem.concat(allocator, u8, &.{ "\x01", pack })), "0000" });
    return gitReply(allocator, "application/x-git-upload-pack-result", body[0 .. body.len - cut], cut);
}

/// Fetches `commit` from a pretend git server answering with `replies`, with one try only.
fn fetchFromPretendServer(allocator: std.mem.Allocator, io: std.Io, http: *Http, replies: []const []const u8, ending: Ending, commit: []const u8, dest: []const u8) !void {
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    var serving = try io.concurrent(serveGit, .{ io, &server, replies, ending, null });
    defer serving.cancel(io) catch {};
    var network = http.net();
    network.retry_waits_ms = &.{};
    const url = try std.fmt.allocPrint(allocator, "http://127.0.0.1:{d}/repo.git", .{server.socket.address.getPort()});
    try network.fetchGit(allocator, io, .{ .repo_url = url, .commit = commit, .dest = dest });
    // After a failure the server may still be waiting for a request; `cancel` above ends it.
    try serving.await(io);
}

test "the real git fetch checks a commit out from a git server" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pack = try @import("testing.zig").pretendPack(allocator);
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    const replies = [_][]const u8{ try gitCapabilities(allocator), try gitPack(allocator, pack.bytes, 0) };
    try fetchFromPretendServer(allocator, io, &http, &replies, .close, &pack.commit, try tmpPath(allocator, &tmp, "src"));
    try std.testing.expectEqualStrings("// build", try tmp.dir.readFileAlloc(io, "src/build.zig", allocator, .limited(64)));
    _ = try tmp.dir.statFile(io, "src/src/launcher.zig", .{});
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src/.git", .{}));
}

test "the real git fetch words a sign-in page, a missing commit and a cut-off pack" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pack = try @import("testing.zig").pretendPack(allocator);
    const dest = try tmpPath(allocator, &tmp, "src");
    const sign_in = "<!DOCTYPE html><html>Sign in</html>";
    const Case = struct { replies: []const []const u8, ending: Ending = .close, err: anyerror, cause: Cause, error_name: []const u8 };
    const cases = [_]Case{
        .{ .replies = &.{
            "HTTP/1.1 302 Found\r\nLocation: /user/login?redirect_to=%2Frepo.git%2Finfo%2Frefs\r\nContent-Length: 0\r\n\r\n",
            try gitReply(allocator, "text/html", sign_in, 0),
        }, .err = error.GotWebPage, .cause = .web_page, .error_name = "UnparseableRedirect" },
        .{ .replies = &.{
            try gitCapabilities(allocator),
            try gitReply(allocator, "application/x-git-upload-pack-result", try pkt(allocator, "ERR upload-pack: not our ref 0123456789abcdef0123456789abcdef01234567\n"), 0),
        }, .err = error.NotFound, .cause = .missing, .error_name = "GitCommitMissing" },
        // Cut inside the pack: its end and the closing "0000" never come.
        .{ .replies = &.{ try gitCapabilities(allocator), try gitPack(allocator, pack.bytes, 40) }, .ending = .reset, .err = error.ConnectionDropped, .cause = .dropped, .error_name = "ConnectionResetByPeer" },
    };
    for (cases) |case| {
        var http: Http = .init(std.testing.allocator, io);
        defer http.deinit();
        try std.testing.expectError(case.err, fetchFromPretendServer(allocator, io, &http, case.replies, case.ending, &pack.commit, dest));
        try std.testing.expectEqual(case.cause, http.last_failure.?.cause);
        try std.testing.expectEqualStrings(case.error_name, http.last_failure.?.error_name);
        try std.testing.expectEqualStrings("127.0.0.1", http.last_failure.?.host());
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src", .{}));
    }
}

test "the real git client lists a repo's refs and fetches its whole history" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const pack = try @import("testing.zig").pretendPack(a);
    const listing = try std.mem.concat(a, u8, &.{
        try pkt(a, try std.fmt.allocPrint(a, "{s} refs/heads/main\n", .{&pack.commit})),
        try pkt(a, try std.fmt.allocPrint(a, "{s} refs/merge-requests/1/head\n", .{&pack.commit})),
        "0000",
    });
    // Capabilities (it offers shallow fetches), the refs; capabilities, the pack.
    const replies = [_][]const u8{
        try gitCapabilities(a),
        try gitReply(a, "application/x-git-upload-pack-result", listing, 0),
        try gitCapabilities(a),
        try gitPack(a, pack.bytes, 0),
    };
    const any_port: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any_port.listen(io, .{});
    defer server.deinit(io);
    var bodies: std.ArrayList([]const u8) = .empty;
    var serving = try io.concurrent(serveGit, .{ io, &server, &replies, Ending.close, &bodies });
    defer serving.cancel(io) catch {};
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var network = http.net();
    network.retry_waits_ms = &.{};
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/repo.git", .{server.socket.address.getPort()});

    const refs = try network.listRefs(a, io, url);
    try std.testing.expectEqual(@as(usize, 2), refs.len);
    try std.testing.expectEqualStrings("refs/heads/main", refs[0].name);
    try std.testing.expectEqualStrings(&pack.commit, refs[0].commit);
    try std.testing.expectEqualStrings("refs/merge-requests/1/head", refs[1].name);

    const pack_path = try tmpPath(a, &tmp, "copy.pack");
    const bytes = try network.fetchPack(a, io, .{ .repo_url = url, .wants = &.{&pack.commit}, .path = pack_path });
    try std.testing.expectEqual(@as(u64, pack.bytes.len), bytes);
    try std.testing.expectEqualSlices(u8, pack.bytes, try tmp.dir.readFileAlloc(io, "copy.pack", a, .unlimited));
    try serving.await(io);
    // The fetch asked for the whole history, though the server offers shallow fetches.
    try std.testing.expectEqual(@as(usize, 4), bodies.items.len);
    try std.testing.expect(std.mem.indexOf(u8, bodies.items[3], "want " ++ &pack.commit ++ "\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, bodies.items[3], "deepen") == null);
}

test "listing refs and fetching a pack retry, keep the failure and write the log like a git fetch" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const url = "https://gitlab.com/a/b.git";
    const other = "2222222222222222222222222222222222222222";
    var fake: Fake = .{ .allocator = a };
    try fake.putGitRepo(url, &.{
        .{ .name = "refs/heads/main", .commit = example_commit },
        .{ .name = "refs/merge-requests/1/head", .commit = other },
    }, "pretend pack");
    var recorder: Recorder = .init(a, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    const pack_path = try tmpPath(a, &tmp, "copy.pack");
    const fetch: PackFetch = .{ .repo_url = url, .wants = &.{example_commit}, .path = pack_path };

    // listRefs: one dropped try, then success.
    fake.failures = 1;
    const refs = try network.listRefs(a, io, url);
    try std.testing.expectEqual(@as(usize, 2), refs.len);
    try std.testing.expectEqualStrings("refs/merge-requests/1/head", refs[1].name);
    try std.testing.expectEqualStrings(other, refs[1].commit);
    try std.testing.expectEqual(@as(usize, 2), fake.ref_lists);
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
    try std.testing.expect(recorder.noted("git ls-refs https://gitlab.com/a/b.git"));
    try std.testing.expect(recorder.noted("  try 2: ok, 2 refs"));

    // fetchPack: one dropped try (it leaves a file behind), then the file holds the pack.
    fake.failures = 1;
    try std.testing.expectEqual(@as(u64, 12), try network.fetchPack(a, io, fetch));
    try std.testing.expectEqual(@as(usize, 2), fake.pack_fetches);
    try std.testing.expectEqual(@as(usize, 4), fake.requests);
    try std.testing.expectEqualStrings("pretend pack", try tmp.dir.readFileAlloc(io, "copy.pack", a, .unlimited));
    try std.testing.expectEqual(@as(usize, 1), fake.last_wants.len);
    try std.testing.expectEqualStrings(example_commit, fake.last_wants[0]);
    try std.testing.expect(recorder.noted(try std.fmt.allocPrint(a, "git fetch {s} (1 heads, whole history) -> {s}", .{ url, pack_path })));
    try std.testing.expect(recorder.noted("  try 2: ok, 12 bytes"));

    // A repo the server doesn't have: not retried.
    try std.testing.expectError(error.NotFound, network.listRefs(a, io, "https://gitlab.com/none.git"));
    try std.testing.expectEqual(@as(usize, 5), fake.requests);

    // A Net without the requests can't do them.
    var bare = network;
    bare.refsFn = null;
    bare.packFn = null;
    try std.testing.expectError(error.Unsupported, bare.listRefs(a, io, url));
    try std.testing.expectError(error.Unsupported, bare.fetchPack(a, io, fetch));

    // gitlab.com refusing: RateLimited, the failure kept with its host; no pack file is left.
    try fake.failWith("https://gitlab.com/", .{ .status = 429 }, 100);
    const before = fake.pack_fetches;
    try std.testing.expectError(error.RateLimited, network.fetchPack(a, io, fetch));
    try std.testing.expectEqualStrings("gitlab.com", fake.last_failure.?.host());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "copy.pack", .{}));
    // A rate limit isn't retried: the refused fetch was tried once.
    try std.testing.expectEqual(before + 1, fake.pack_fetches);
}

test "the real sites' sources are fetched with git (only with ZZZPSTOOLS_NETWORK_TESTS)" {
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_NETWORK_TESTS") catch false)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var environ = try std.testing.environ.createMap(allocator);
    http.client.initDefaultProxies(allocator, &environ) catch {};
    const Source = struct { url: []const u8, commit: []const u8, files: usize };
    const sources = [_]Source{
        .{ .url = "https://git.xeondev.com/remielle/thaumiel.git", .commit = "4d4eb35733b9d8d7aeabf798c8df2775c318cc6f", .files = 21 },
        .{ .url = "https://git.xeondev.com/remielle/remielle.git", .commit = "783bcf7a7e4c322acc75345e58cd0990cc4e611f", .files = 160 },
        .{ .url = "https://gitea.com/analytics.moe/analytics-server.git", .commit = "f770b5230312c98108d5501dfa544f1d5acd09fc", .files = 161 },
        .{ .url = "https://gitea.com/analytics.moe/analytics-patch.git", .commit = "34062198e8c625b5f61f537b54b1bce7fd1eec8e", .files = 21 },
    };
    for (sources, 0..) |source, i| {
        const name = try std.fmt.allocPrint(allocator, "source{d}", .{i});
        try http.net().fetchGit(allocator, io, .{ .repo_url = source.url, .commit = source.commit, .dest = try tmpPath(allocator, &tmp, name) });
        var dir = try tmp.dir.openDir(io, name, .{ .iterate = true });
        defer dir.close(io);
        _ = try dir.statFile(io, "build.zig", .{});
        var walker = try dir.walk(allocator);
        var files: usize = 0;
        while (try walker.next(io)) |entry| {
            if (entry.kind == .file) files += 1;
        }
        try std.testing.expectEqual(source.files, files);
    }
}

test "a Kaysanrooms commit is fetched with git from gitlab.com (only with ZZZPSTOOLS_NETWORK_TESTS)" {
    if (!(std.testing.environ.containsUnempty(std.testing.allocator, "ZZZPSTOOLS_NETWORK_TESTS") catch false)) return error.SkipZigTest;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var http: Http = .init(std.testing.allocator, io);
    defer http.deinit();
    var environ = try std.testing.environ.createMap(allocator);
    http.client.initDefaultProxies(allocator, &environ) catch {};
    const dest = try tmpPath(allocator, &tmp, "kaysanrooms");
    try http.net().fetchGit(allocator, io, .{ .repo_url = "https://gitlab.com/na-group9403544/kaysanrooms.git", .commit = "78fc4e1e1c369e54a9ba5ed0cffc8963d435ec64", .dest = dest });
    var dir = try tmp.dir.openDir(io, "kaysanrooms", .{});
    defer dir.close(io);
    for ([_][]const u8{ "server/build.zig", "patch/build.zig", "scripts/Install-ClientPatch352.ps1" }) |file| _ = try dir.statFile(io, file, .{});
    // The DLL matches its own list, so it isn't a Git LFS pointer either.
    const checked = try @import("prebuilt.zig").check(allocator, io, try std.fs.path.join(allocator, &.{ dest, "patch" }), .kaysanrooms, "CNBetaWin3.5.2");
    try std.testing.expect(checked == .ok);
}

test "a download is saved with its SHA-256, and a failed one leaves nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path });
    const path = try std.fs.path.join(allocator, &.{ root, "zig.zip" });
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/zig.zip", "pretend zip");
    fake.failures = 1;

    const saved = try fake.net().download(io, "https://example.test/zig.zip", path, null, "Downloading", 0);
    try std.testing.expectEqual(@as(u64, 11), saved.bytes);
    var expected: [Sha256.digest_length]u8 = undefined;
    Sha256.hash("pretend zip", &expected, .{});
    try std.testing.expectEqualStrings(&std.fmt.bytesToHex(expected, .lower), &saved.sha256);
    try std.testing.expectEqualStrings(&saved.sha256, &try sha256File(io, path));

    try std.testing.expectError(error.NotFound, fake.net().download(io, "https://example.test/gone.zip", try std.fs.path.join(allocator, &.{ root, "gone.zip" }), null, "Downloading", 0));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "gone.zip", .{}));
}

test "a web page is told apart from a file by its first bytes" {
    try std.testing.expect(looksLikeWebPage("<!DOCTYPE html><html><body>Sign in</body></html>"));
    try std.testing.expect(looksLikeWebPage("\xEF\xBB\xBF\r\n\n  <!DOCTYPE HTML>"));
    try std.testing.expect(looksLikeWebPage("\t<html lang=\"en\">"));
    try std.testing.expect(!looksLikeWebPage("<?xml version=\"1.0\"?><html/>"));
    try std.testing.expect(!looksLikeWebPage("{\"a\":1}"));
    try std.testing.expect(!looksLikeWebPage(""));
    try std.testing.expect(!looksLikeWebPage("<htm"));
    try std.testing.expect(!looksLikeWebPage("PK\x03\x04"));
}

test "a web page instead of a file isn't retried, and a download leaves nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const sign_in = "<!DOCTYPE html><html>Sign in</html>";
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/list.json", sign_in);
    try fake.put("https://example.test/zig.zip", sign_in);
    const network = fake.net();

    try std.testing.expectError(error.GotWebPage, network.text(allocator, io, "https://example.test/list.json"));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expectEqual(Cause.web_page, network.lastFailure().?.cause);
    try std.testing.expectEqualStrings("example.test", network.lastFailure().?.host());

    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "zig.zip" });
    try std.testing.expectError(error.GotWebPage, network.download(io, "https://example.test/zig.zip", path, null, "Downloading", 0));
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "zig.zip", .{}));

    // Only a 200 reply is looked at: a 404 stays "missing".
    try fake.failWith("https://example.test/gone.json", .{ .status = 404 }, 1);
    try std.testing.expectError(error.NotFound, network.text(allocator, io, "https://example.test/gone.json"));
}

const example_commit = "1111111111111111111111111111111111111111";

/// A tmp folder's path, as the tests hand it to Zig's Windows calls.
fn tmpPath(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir, name: []const u8) ![]const u8 {
    return std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, name });
}

test "a commit is fetched with git into an emptied folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.putRepo("https://example.test/a.git", example_commit, &.{
        .{ .path = "build.zig", .data = "// build" },
        .{ .path = "src/a.zig", .data = "x" },
    });
    try tmp.dir.createDirPath(io, "src");
    try tmp.dir.writeFile(io, .{ .sub_path = "src/stray.txt", .data = "left from before" });
    var recorder: Recorder = .init(allocator, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    const dest = try tmpPath(allocator, &tmp, "src");

    try network.fetchGit(allocator, io, .{ .repo_url = "https://example.test/a.git", .commit = example_commit, .dest = dest });
    try std.testing.expectEqualStrings("// build", try tmp.dir.readFileAlloc(io, "src/build.zig", allocator, .limited(64)));
    try std.testing.expectEqualStrings("x", try tmp.dir.readFileAlloc(io, "src/src/a.zig", allocator, .limited(64)));
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src/stray.txt", .{}));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expect(recorder.noted(try std.fmt.allocPrint(allocator, "git https://example.test/a.git#{s} -> {s}\n", .{ example_commit, dest })));
    try std.testing.expect(recorder.noted("  try 1: ok, 9 bytes\n"));
}

test "a dropped git fetch is retried, and a failed one leaves no folder" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.putRepo("https://example.test/a.git", example_commit, &.{.{ .path = "build.zig", .data = "// build" }});
    const network = fake.net();
    const fetch: GitFetch = .{ .repo_url = "https://example.test/a.git", .commit = example_commit, .dest = try tmpPath(allocator, &tmp, "src") };

    fake.failures = 1;
    try network.fetchGit(allocator, io, fetch);
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
    _ = try tmp.dir.statFile(io, "src/build.zig", .{});

    try fake.failWith("https://example.test/a.git", .{ .err = error.ConnectionResetByPeer }, std.math.maxInt(usize));
    try std.testing.expectError(error.ConnectionDropped, network.fetchGit(allocator, io, fetch));
    try std.testing.expectEqual(@as(usize, 6), fake.requests);
    try std.testing.expectEqual(Cause.dropped, network.lastFailure().?.cause);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src", .{}));
}

test "a git sign-in redirect and a missing commit aren't retried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fake: Fake = .{ .allocator = allocator };
    try fake.putRepo("https://example.test/a.git", example_commit, &.{.{ .path = "build.zig", .data = "// build" }});
    const network = fake.net();
    const dest = try tmpPath(allocator, &tmp, "src");

    try fake.failWith("https://example.test/a.git", .{ .err = error.UnparseableRedirect }, std.math.maxInt(usize));
    try std.testing.expectError(error.GotWebPage, network.fetchGit(allocator, io, .{ .repo_url = "https://example.test/a.git", .commit = example_commit, .dest = dest }));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expectEqual(Cause.web_page, network.lastFailure().?.cause);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src", .{}));

    const unknown = "0123456789abcdef0123456789abcdef01234567";
    try std.testing.expectError(error.NotFound, network.fetchGit(allocator, io, .{ .repo_url = "https://example.test/b.git", .commit = unknown, .dest = dest }));
    try std.testing.expectEqual(@as(usize, 2), fake.requests);
    try std.testing.expectEqual(Cause.missing, network.lastFailure().?.cause);
    try std.testing.expectEqualStrings("example.test", network.lastFailure().?.host());
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "src", .{}));
}

test "each failure is sorted into its cause, and only what can recover is retried" {
    const allocator = std.testing.allocator;
    const io = std.testing.io;
    const Case = struct { url: []const u8 = "https://example.test/a", outcome: Outcome, cause: Cause, requests: usize, err: anyerror };
    const cases = [_]Case{
        .{ .outcome = .{ .err = error.UnknownHostName }, .cause = .name_not_found, .requests = 1, .err = error.SiteNameNotFound },
        .{ .outcome = .{ .err = error.ConnectionRefused }, .cause = .cant_connect, .requests = 4, .err = error.CantConnect },
        // Zig reports any failed handshake this way, a dropped connection included, so it's retried.
        .{ .outcome = .{ .err = error.TlsInitializationFailed }, .cause = .secure_failed, .requests = 4, .err = error.SecureConnectionFailed },
        .{ .outcome = .{ .err = error.TlsCertificateNotVerified }, .cause = .secure_failed, .requests = 4, .err = error.SecureConnectionFailed },
        .{ .url = "https://api.github.com/repos/a/b/branches", .outcome = .{ .status = 403 }, .cause = .rate_limited, .requests = 1, .err = error.RateLimited },
        .{ .url = "https://api.github.com/repos/a/b/branches", .outcome = .{ .status = 429 }, .cause = .rate_limited, .requests = 1, .err = error.RateLimited },
        .{ .url = "https://gitlab.com/api/v4/projects/a%2Fb/repository/branches", .outcome = .{ .status = 429 }, .cause = .rate_limited, .requests = 1, .err = error.RateLimited },
        .{ .url = "https://gitlab.com/api/v4/projects/a%2Fb/repository/branches", .outcome = .{ .status = 403 }, .cause = .refused, .requests = 1, .err = error.DownloadRefused },
        .{ .outcome = .{ .status = 403 }, .cause = .refused, .requests = 1, .err = error.DownloadRefused },
        .{ .outcome = .{ .status = 401 }, .cause = .refused, .requests = 1, .err = error.DownloadRefused },
        .{ .outcome = .{ .status = 503 }, .cause = .site_trouble, .requests = 4, .err = error.SiteTrouble },
        .{ .outcome = .{ .err = error.ConnectionResetByPeer }, .cause = .dropped, .requests = 4, .err = error.ConnectionDropped },
        .{ .outcome = .{ .err = error.EndOfStream }, .cause = .dropped, .requests = 4, .err = error.ConnectionDropped },
        .{ .outcome = .{ .err = error.HttpChunkTruncated }, .cause = .dropped, .requests = 4, .err = error.ConnectionDropped },
        // A secure connection cut off after its handshake is a drop, not a failed handshake.
        .{ .outcome = .{ .err = error.TlsConnectionTruncated }, .cause = .dropped, .requests = 4, .err = error.ConnectionDropped },
        .{ .outcome = .{ .status = 404 }, .cause = .missing, .requests = 1, .err = error.NotFound },
        .{ .url = "https://api.github.com/repos/a/b/commits/0000000", .outcome = .{ .status = 422 }, .cause = .missing, .requests = 1, .err = error.NotFound },
        .{ .url = "https://endgame.moe/api/beta-changes?da-buffs=1&version=2", .outcome = .{ .status = 400 }, .cause = .missing, .requests = 1, .err = error.NotFound },
        .{ .outcome = .{ .status = 400 }, .cause = .other, .requests = 4, .err = error.DownloadFailed },
        .{ .outcome = .{ .status = 418 }, .cause = .other, .requests = 4, .err = error.DownloadFailed },
        .{ .outcome = .{ .err = error.SomethingNobodyExpected }, .cause = .other, .requests = 4, .err = error.DownloadFailed },
        .{ .outcome = .{ .err = error.GotWebPage }, .cause = .web_page, .requests = 1, .err = error.GotWebPage },
    };
    for (cases) |case| {
        var fake: Fake = .{ .allocator = allocator };
        defer fake.deinit();
        try fake.failWith(case.url, case.outcome, std.math.maxInt(usize));
        const network = fake.net();
        try std.testing.expectError(case.err, network.text(allocator, io, case.url));
        try std.testing.expectEqual(case.requests, fake.requests);
        const failure = network.lastFailure().?;
        try std.testing.expectEqual(case.cause, failure.cause);
        try std.testing.expectEqualStrings(hostOf(case.url), failure.host());
    }
}

test "each try's result and the waits are written to the log" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/a", "hello");
    try fake.failWith("https://example.test/a", .{ .err = error.ConnectionRefused }, 1);
    var recorder: Recorder = .init(allocator, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    try std.testing.expectEqualStrings("hello", try network.text(allocator, io, "https://example.test/a"));
    try std.testing.expect(recorder.noted("GET https://example.test/a\n"));
    try std.testing.expect(recorder.noted("  try 1: ConnectionRefused\n"));
    try std.testing.expect(recorder.noted("  waiting 0 ms\n"));
    try std.testing.expect(recorder.noted("  try 2: 200\n"));
    // The failure is kept after the success: it's the *last failure* (spec 3.4).
    try std.testing.expectEqual(Cause.cant_connect, network.lastFailure().?.cause);
}

test "a refused download stops at once and leaves nothing behind" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try std.fs.path.join(allocator, &.{ ".zig-cache", "tmp", &tmp.sub_path, "zig.zip" });
    var fake: Fake = .{ .allocator = allocator };
    try fake.put("https://example.test/zig.zip", "pretend zip");
    try fake.failWith("https://example.test/", .{ .status = 403 }, std.math.maxInt(usize));
    try std.testing.expectError(error.DownloadRefused, fake.net().download(io, "https://example.test/zig.zip", path, null, "Downloading", 0));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "zig.zip", .{}));
}

fn ip4(a: u8, b: u8, c: u8, d: u8) std.Io.net.IpAddress {
    return .{ .ip4 = .{ .bytes = .{ a, b, c, d }, .port = 443 } };
}

fn ip6(bytes: [16]u8) std.Io.net.IpAddress {
    return .{ .ip6 = .{ .bytes = bytes, .port = 443 } };
}

const doc_ip6 = [16]u8{ 0x20, 0x01, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1 };

test "fake addresses count as a block, real ones don't" {
    const zeros: [16]u8 = @splat(0);
    try std.testing.expect(isBlockAddress(ip4(127, 111, 0, 1)));
    try std.testing.expect(isBlockAddress(ip4(0, 0, 0, 0)));
    try std.testing.expect(isBlockAddress(ip6(doc_ip6)));
    try std.testing.expect(isBlockAddress(ip6(zeros[0..15].* ++ [_]u8{1}))); // ::1
    try std.testing.expect(isBlockAddress(ip6(zeros))); // ::
    try std.testing.expect(isBlockAddress(ip6(zeros[0..10].* ++ [_]u8{ 0xff, 0xff, 127, 0, 0, 1 }))); // ::ffff:127.0.0.1
    try std.testing.expect(!isBlockAddress(ip4(104, 21, 32, 1)));
    try std.testing.expect(!isBlockAddress(ip6([_]u8{ 0x26, 0x06, 0x47, 0x00 } ++ zeros[0..10].* ++ [_]u8{ 0x68, 0x10 })));
}

test "a blocked site is named with its fake address, checked once and not retried" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    var fake: Fake = .{ .allocator = allocator };
    try fake.failWith("https://git.xeondev.com/", .{ .err = error.ConnectionRefused }, std.math.maxInt(usize));
    const fake_addresses = [_]std.Io.net.IpAddress{ ip4(127, 111, 0, 1), ip6(doc_ip6) };
    try fake.answer("git.xeondev.com", &fake_addresses);
    var recorder: Recorder = .init(allocator, &.{});
    var network = fake.net();
    network.notes = recorder.events();
    try std.testing.expectError(error.SiteBlocked, network.text(allocator, io, "https://git.xeondev.com/api/v1/repos/remielle/thaumiel/branches?limit=50"));
    try std.testing.expectEqual(@as(usize, 1), fake.requests);
    const failure = network.lastFailure().?;
    try std.testing.expectEqual(Cause.blocked, failure.cause);
    try std.testing.expectEqualStrings("127.111.0.1", failure.fakeAddress());
    try std.testing.expect(recorder.noted("  DNS for git.xeondev.com: 127.111.0.1, 2001:db8:0:0:0:0:0:1 -> blocked, not retried\n"));
}

test "real addresses, a failed lookup or a proxy mean no block, and the DNS check runs once" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const io = std.testing.io;
    const url = "https://git.xeondev.com/a";

    // A mix of real and fake addresses isn't a block: retried as "can't connect".
    var mixed: Fake = .{ .allocator = allocator };
    try mixed.failWith(url, .{ .err = error.ConnectionRefused }, std.math.maxInt(usize));
    const mixed_addresses = [_]std.Io.net.IpAddress{ ip4(104, 21, 32, 1), ip4(127, 0, 0, 1) };
    try mixed.answer("git.xeondev.com", &mixed_addresses);
    var recorder: Recorder = .init(allocator, &.{});
    var network = mixed.net();
    network.notes = recorder.events();
    try std.testing.expectError(error.CantConnect, network.text(allocator, io, url));
    try std.testing.expectEqual(@as(usize, 4), mixed.requests);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, recorder.notes.written(), "DNS for"));

    // The lookup fails: the original cause stands.
    var unknown: Fake = .{ .allocator = allocator };
    try unknown.failWith(url, .{ .err = error.ConnectionRefused }, std.math.maxInt(usize));
    var unknown_notes: Recorder = .init(allocator, &.{});
    var unknown_net = unknown.net();
    unknown_net.notes = unknown_notes.events();
    try std.testing.expectError(error.CantConnect, unknown_net.text(allocator, io, url));
    try std.testing.expect(unknown_notes.noted("  DNS for git.xeondev.com: lookup failed (UnknownHostName)\n"));

    // A proxy looks sites up itself: no check.
    var proxied: Fake = .{ .allocator = allocator, .proxied = true };
    try proxied.failWith(url, .{ .err = error.ConnectionRefused }, std.math.maxInt(usize));
    const blocked_address = [_]std.Io.net.IpAddress{ip4(127, 111, 0, 1)};
    try proxied.answer("git.xeondev.com", &blocked_address);
    var proxied_notes: Recorder = .init(allocator, &.{});
    var proxied_net = proxied.net();
    proxied_net.notes = proxied_notes.events();
    try std.testing.expectError(error.CantConnect, proxied_net.text(allocator, io, url));
    try std.testing.expect(proxied_notes.noted("  a proxy is in use, so the DNS check is skipped\n"));
}

test "the real lookup reads its answers without waiting forever" {
    // `localhost` is answered without the network: ::1 and 127.0.0.1, both block addresses.
    var addresses: [16]std.Io.net.IpAddress = undefined;
    const count = try Http.lookup(null, std.testing.io, "localhost", &addresses);
    try std.testing.expect(count >= 1);
    for (addresses[0..count]) |address| try std.testing.expect(isBlockAddress(address));
}

test "a proxy is described without its password" {
    const proxy: std.http.Client.Proxy = .{
        .protocol = .plain,
        .host = try std.Io.net.HostName.init("proxy.example"),
        .authorization = "Basic dXNlcjpzZWNyZXQ=",
        .port = 8080,
        .supports_connect = true,
    };
    var buffer: [256]u8 = undefined;
    const line = describeProxy(&buffer, "https", proxy);
    try std.testing.expectEqualStrings("proxy for https: proxy.example:8080 (from the environment)", line);
    try std.testing.expect(std.mem.indexOf(u8, line, "dXNlcjpzZWNyZXQ") == null);
}
