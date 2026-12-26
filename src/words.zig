//! Plain words for ZZZPSTools' own errors, on top of Zift's. Players never see raw error names.

const std = @import("std");
const zift = @import("zift");
const Events = @import("events.zig").Events;
const net = @import("net.zig");

/// What went wrong, in plain words, or null when `err` has no wording yet.
pub fn text(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.SiteBlocked => "Something on this PC or network blocks a download site. Antivirus web protection, such as Malwarebytes, or a router filter usually does this.",
        error.SiteNameNotFound => "A download site's name can't be found. Check the internet connection.",
        error.CantConnect => "Can't connect to a download site. A firewall or the network may be blocking it.",
        error.SecureConnectionFailed => "A download site's secure connection couldn't be checked. Antivirus HTTPS scanning can cause this.",
        error.RateLimited => "GitHub is limiting downloads from this connection (60 an hour without an account). Try again in an hour.",
        error.DownloadRefused => "A download site refused the download. Try again later.",
        error.SiteTrouble => "A download site is having problems. Try again later.",
        error.ConnectionDropped => "The connection to a download site kept dropping. Try again. If it keeps happening, the network may be unstable.",
        error.TimedOut => "A download site stopped answering. Try again later.",
        error.DownloadFailed => "A download failed. Try again. If it keeps happening, send ZZZPSTools.log when asking for help.",
        error.NotFound => "A file to download wasn't on the server. The source may have just changed; try again later.",
        error.GotWebPage => "A download site sent a web page instead of the file. It may now ask visitors to sign in. Try again later. If it keeps happening, a newer ZZZPSTools may be needed.",
        error.UnexpectedReply => "A download site sent something unexpected. Try again later.",
        error.DownloadDamaged => "A download arrived damaged. Try again to download it again.",
        error.NotInCopy => "ZZZPSTools' copy of the repo doesn't have this commit. It may be newer than the copy, or no longer on any branch. Try again later.",
        error.PackDamaged => "ZZZPSTools' copy of a repo is damaged or cut short, so it's downloaded again next time. Try again.",
        error.NoCopyFolder => "ZZZPSTools has no folder to keep its copy of a repo in. Try again. If it keeps happening, send ZZZPSTools.log when asking for help.",
        error.ZigVersionNotFound => "The Zig version this source needs isn't available from ziglang.org.",
        error.ToolchainIncomplete => "Zig was unpacked but zig.exe is missing. Antivirus software may have removed it.",
        error.NodeGone => "node.exe disappeared straight after it was put in place. Antivirus software, such as Windows Security, usually does this.",
        error.StateDamaged => "ZZZPSTools' settings file, state.zon, is damaged. Rename it, then run `ZZZPSTools setup` again.",
        error.SaveDataDamaged => "The server's account list (data\\Persistent\\LocalStorage\\GENERAL_DATA.bin) is damaged.",
        error.InvalidExpectedState => "The game's own file list (pkg_version) is damaged, so the update can't be checked. Installing the game again fixes the list.",
        error.InvalidPackageMarker => "The record of a game update in progress (.zift-package-update in the game folder) is damaged. Install the game again, or delete that file if you're sure the last update finished.",
        error.InputRequired => "An answer was needed, but the input ended.",
        error.LockBusy => "Another ZZZPSTools command started at the same moment. Try again.",
        error.LockViolation => "Another program has the file open. Close it, for example a File Explorer window showing the file or a program reading it, and try again.",
        error.Aborted => "Cancelled.",
        else => zift.reasonText(err),
    };
}

/// Explains `err` as an error message: plain words, or for an error with no wording yet,
/// a code to quote in a bug report. `error.Reported` was already explained, so it says nothing.
/// The error's name goes to the log.
pub fn report(events: Events, err: anyerror) void {
    if (err == error.Reported) return;
    if (text(err)) |words| {
        events.say(if (err == error.Aborted) .warning else .failure, "{s}", .{words});
    } else {
        events.say(.failure, "Something unexpected went wrong. If it keeps happening, report it with this code: {s}", .{@errorName(err)});
    }
    events.note("error behind that message: {s}", .{@errorName(err)});
}

/// `report`, naming the site for a download error (spec 2.1). `failure` is the network's
/// last failure: it's used only when `err` is that failure's own error, so a stale failure is
/// never attached to an unrelated error (spec 3.4).
pub fn explain(events: Events, err: anyerror, failure: ?*const net.Failure) void {
    const seen = matching(err, failure) orelse return report(events, err);
    var buffer: [1024]u8 = undefined;
    events.say(.failure, "{s}", .{siteText(&buffer, seen)});
    events.note("error behind that message: {s}", .{@errorName(err)});
}

/// The reason as a warning, after a warning that a saved copy is used instead (spec 2.2).
pub fn reason(events: Events, err: anyerror, failure: ?*const net.Failure) void {
    var buffer: [1024]u8 = undefined;
    if (reasonWords(&buffer, err, failure)) |words| events.say(.warning, "{s}", .{words});
    events.note("error behind that warning: {s}", .{@errorName(err)});
}

/// What `reason` says: the site's words when `failure` is `err`'s, else `text(err)`; null for nothing.
/// May point into `buffer`.
fn reasonWords(buffer: []u8, err: anyerror, failure: ?*const net.Failure) ?[]const u8 {
    if (matching(err, failure)) |seen| return siteText(buffer, seen);
    return text(err);
}

/// What `reason` says, as text for the window (null when `reason` says nothing). Owned by `allocator`.
pub fn reasonText(allocator: std.mem.Allocator, err: anyerror, failure: ?*const net.Failure) !?[]const u8 {
    var buffer: [1024]u8 = undefined;
    const words = reasonWords(&buffer, err, failure) orelse return null;
    return try allocator.dupe(u8, words);
}

/// `failure` when it's what caused `err`, or else null.
fn matching(err: anyerror, failure: ?*const net.Failure) ?*const net.Failure {
    const seen = failure orelse return null;
    return if (err == seen.cause.toError()) seen else null;
}

/// The message for a failed download, naming the site (spec 2.1).
pub fn siteText(buffer: []u8, failure: *const net.Failure) []const u8 {
    const site = failure.host();
    return (switch (failure.cause) {
        .blocked => std.fmt.bufPrint(buffer, "Can't reach {s}: something on this PC or network blocks it (it sends the site to {s}). Antivirus web protection, such as Malwarebytes, or a router filter usually does this. Allow {s} there, run `ipconfig /flushdns`, and try again.", .{ site, failure.fakeAddress(), site }),
        .name_not_found => std.fmt.bufPrint(buffer, "Can't find {s}. Check the internet connection. If other sites work, the site may be down or gone.", .{site}),
        .cant_connect => std.fmt.bufPrint(buffer, "Can't connect to {s}. A firewall or the network may be blocking it. If other sites work, try again later.", .{site}),
        .secure_failed => std.fmt.bufPrint(buffer, "{s}'s secure connection couldn't be checked. Antivirus HTTPS scanning, or an unusual certificate installed in Windows, can cause this.", .{site}),
        .rate_limited => if (std.mem.eql(u8, site, "gitlab.com"))
            (if (failure.retry_after == 0)
                std.fmt.bufPrint(buffer, "gitlab.com is limiting downloads from this connection. Try again in a few minutes.", .{})
            else
                std.fmt.bufPrint(buffer, "gitlab.com is limiting downloads from this connection. Try again in about {d} {s}.", .{ (@as(u64, failure.retry_after) + 59) / 60, if (failure.retry_after <= 60) "minute" else "minutes" }))
        else
            std.fmt.bufPrint(buffer, "GitHub is limiting downloads from this connection (60 an hour without an account). Try again in an hour.", .{}),
        .refused => std.fmt.bufPrint(buffer, "{s} refused the download. Try again later. If it keeps happening, the site may be blocking downloads.", .{site}),
        .site_trouble => std.fmt.bufPrint(buffer, "{s} is having problems. Try again later.", .{site}),
        .dropped => std.fmt.bufPrint(buffer, "The connection to {s} kept dropping. Try again. If it keeps happening, the network may be unstable.", .{site}),
        .no_answer => std.fmt.bufPrint(buffer, "{s} stopped answering. Try again later.", .{site}),
        .missing => std.fmt.bufPrint(buffer, "{s} doesn't have a file ZZZPSTools needs. The source may have just changed; try again later.", .{site}),
        .web_page => std.fmt.bufPrint(buffer, "{s} sent a web page instead of the file. The site may now ask visitors to sign in, so ZZZPSTools can't download from it this way. Try again later. If it keeps happening, a newer ZZZPSTools may be needed.", .{site}),
        .other => if (failure.error_name.len != 0)
            std.fmt.bufPrint(buffer, "Couldn't download from {s}. If it keeps happening, report it with this code: {s}", .{ site, failure.error_name })
        else
            std.fmt.bufPrint(buffer, "Couldn't download from {s}. If it keeps happening, report it with this code: HTTP {d}", .{ site, failure.status }),
    }) catch "A download failed. Try again later.";
}

/// Sizes for messages: `512 bytes`, `46 KB`, `97 MB`, `1.2 GB`.
pub fn size(buffer: []u8, bytes: u64) []const u8 {
    const result = if (bytes >= 1_000_000_000)
        std.fmt.bufPrint(buffer, "{d}.{d} GB", .{ bytes / 1_000_000_000, bytes % 1_000_000_000 / 100_000_000 })
    else if (bytes >= 1_000_000)
        std.fmt.bufPrint(buffer, "{d} MB", .{(bytes + 500_000) / 1_000_000})
    else if (bytes >= 1000)
        std.fmt.bufPrint(buffer, "{d} KB", .{(bytes + 500) / 1000})
    else
        std.fmt.bufPrint(buffer, "{d} bytes", .{bytes});
    return result catch "?";
}

test "errors are explained in plain words, with a code only when there's no wording" {
    var recorder: @import("events.zig").Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    report(recorder.events(), error.ConnectionDropped);
    try std.testing.expect(recorder.saw("failure: The connection to a download site kept dropping."));
    report(recorder.events(), error.AccessDenied);
    try std.testing.expect(recorder.saw("failure: Windows denied access."));
    report(recorder.events(), error.LockViolation);
    try std.testing.expect(recorder.saw("failure: Another program has the file open. Close it, for example a File Explorer window showing the file or a program reading it, and try again."));
    report(recorder.events(), error.GotWebPage);
    try std.testing.expect(recorder.saw("failure: A download site sent a web page instead of the file. It may now ask visitors to sign in. Try again later. If it keeps happening, a newer ZZZPSTools may be needed."));
    report(recorder.events(), error.SomethingNobodyWorded);
    try std.testing.expect(recorder.saw("report it with this code: SomethingNobodyWorded"));
    report(recorder.events(), error.Reported);
    try std.testing.expect(!recorder.saw("Reported"));
}

test "the errors of update files and packages have plain words" {
    for ([_]anyerror{ error.NotAnUpdatePackage, error.PackageDamaged, error.PackageVersionUnknown, error.SamePackageTwice, error.NotAnUpdateFile, error.InvalidExpectedState, error.InvalidPackageMarker }) |err| {
        try std.testing.expect(text(err) != null);
    }
    // Not `verify`: it reads the same damaged list.
    try std.testing.expectEqualStrings("The game's own file list (pkg_version) is damaged, so the update can't be checked. Installing the game again fixes the list.", text(error.InvalidExpectedState).?);
    try std.testing.expectEqualStrings("The record of a game update in progress (.zift-package-update in the game folder) is damaged. Install the game again, or delete that file if you're sure the last update finished.", text(error.InvalidPackageMarker).?);
}

test "the copy of a repo's errors have plain words" {
    try std.testing.expectEqualStrings("ZZZPSTools' copy of the repo doesn't have this commit. It may be newer than the copy, or no longer on any branch. Try again later.", text(error.NotInCopy).?);
    try std.testing.expectEqualStrings("ZZZPSTools' copy of a repo is damaged or cut short, so it's downloaded again next time. Try again.", text(error.PackDamaged).?);
    try std.testing.expectEqualStrings("ZZZPSTools has no folder to keep its copy of a repo in. Try again. If it keeps happening, send ZZZPSTools.log when asking for help.", text(error.NoCopyFolder).?);
}

test "sizes read naturally" {
    var buffer: [32]u8 = undefined;
    try std.testing.expectEqualStrings("512 bytes", size(&buffer, 512));
    try std.testing.expectEqualStrings("46 KB", size(&buffer, 45_747));
    try std.testing.expectEqualStrings("97 MB", size(&buffer, 97_217_739));
    try std.testing.expectEqualStrings("1.0 GB", size(&buffer, 1024 * 1024 * 1024));
    try std.testing.expectEqualStrings("78.3 GB", size(&buffer, 78_311_072_096));
}

/// `siteText` for a failure with no status, error name or fake address.
fn worded(buffer: []u8, cause: net.Cause, host: []const u8) []const u8 {
    const failure = net.Failure.of(cause, host);
    return siteText(buffer, &failure);
}

test "download failures name the site and say what to do" {
    var buffer: [1024]u8 = undefined;
    var blocked = net.Failure.of(.blocked, "git.xeondev.com");
    @memcpy(blocked.fake_buffer[0..11], "127.111.0.1");
    blocked.fake_len = 11;
    try std.testing.expectEqualStrings("Can't reach git.xeondev.com: something on this PC or network blocks it (it sends the site to 127.111.0.1). Antivirus web protection, such as Malwarebytes, or a router filter usually does this. Allow git.xeondev.com there, run `ipconfig /flushdns`, and try again.", siteText(&buffer, &blocked));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .name_not_found, "ziglang.org"), "Can't find ziglang.org."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .cant_connect, "ziglang.org"), "Can't connect to ziglang.org."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .secure_failed, "github.com"), "github.com's secure connection couldn't be checked."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .rate_limited, "api.github.com"), "GitHub is limiting downloads from this connection"));
    try std.testing.expectEqualStrings("gitlab.com is limiting downloads from this connection. Try again in a few minutes.", worded(&buffer, .rate_limited, "gitlab.com"));
    try std.testing.expectEqualStrings("GitHub is limiting downloads from this connection (60 an hour without an account). Try again in an hour.", worded(&buffer, .rate_limited, "api.github.com"));
    // gitlab.com's Retry-After, in seconds, becomes minutes rounded up; GitHub's wording ignores it.
    var waited = net.Failure.of(.rate_limited, "gitlab.com");
    waited.retry_after = 3200;
    try std.testing.expectEqualStrings("gitlab.com is limiting downloads from this connection. Try again in about 54 minutes.", siteText(&buffer, &waited));
    waited.retry_after = std.math.maxInt(u32);
    try std.testing.expectEqualStrings("gitlab.com is limiting downloads from this connection. Try again in about 71582789 minutes.", siteText(&buffer, &waited));
    waited.retry_after = 5;
    try std.testing.expectEqualStrings("gitlab.com is limiting downloads from this connection. Try again in about 1 minute.", siteText(&buffer, &waited));
    var github = net.Failure.of(.rate_limited, "api.github.com");
    github.retry_after = 3200;
    try std.testing.expect(std.mem.endsWith(u8, siteText(&buffer, &github), "Try again in an hour."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .refused, "git.xeondev.com"), "git.xeondev.com refused the download."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .site_trouble, "git.xeondev.com"), "git.xeondev.com is having problems."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .dropped, "github.com"), "The connection to github.com kept dropping."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .no_answer, "raw.githubusercontent.com"), "raw.githubusercontent.com stopped answering."));
    try std.testing.expect(std.mem.startsWith(u8, worded(&buffer, .missing, "github.com"), "github.com doesn't have a file ZZZPSTools needs."));
    try std.testing.expectEqualStrings("git.xeondev.com sent a web page instead of the file. The site may now ask visitors to sign in, so ZZZPSTools can't download from it this way. Try again later. If it keeps happening, a newer ZZZPSTools may be needed.", worded(&buffer, .web_page, "git.xeondev.com"));
    var other = net.Failure.of(.other, "github.com");
    other.status = 418;
    try std.testing.expectEqualStrings("Couldn't download from github.com. If it keeps happening, report it with this code: HTTP 418", siteText(&buffer, &other));
}

test "explain names the site for a matching failure, and notes the error behind it" {
    var recorder: @import("events.zig").Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    const failure = net.Failure.of(.dropped, "github.com");
    explain(recorder.events(), error.ConnectionDropped, &failure);
    try std.testing.expect(recorder.saw("failure: The connection to github.com kept dropping."));
    try std.testing.expect(recorder.noted("error behind that message: ConnectionDropped"));
    reason(recorder.events(), error.ConnectionDropped, &failure);
    try std.testing.expect(recorder.saw("warning: The connection to github.com kept dropping."));
}

test "a stale download failure is never attached to an unrelated error" {
    var recorder: @import("events.zig").Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    const failure = net.Failure.of(.blocked, "git.xeondev.com");
    explain(recorder.events(), error.AccessDenied, &failure);
    try std.testing.expect(recorder.saw("failure: Windows denied access."));
    try std.testing.expect(recorder.noted("error behind that message: AccessDenied"));
    try std.testing.expect(!recorder.saw("git.xeondev.com"));
    // A download error from a different cause isn't worded with this site either.
    explain(recorder.events(), error.RateLimited, &failure);
    try std.testing.expect(recorder.saw("failure: GitHub is limiting downloads"));
    try std.testing.expect(!recorder.saw("git.xeondev.com"));
}

test "the reason as text is what reason says" {
    var recorder: @import("events.zig").Recorder = .init(std.testing.allocator, &.{});
    defer recorder.deinit();
    const failure = net.Failure.of(.blocked, "git.xeondev.com");
    reason(recorder.events(), error.SiteBlocked, &failure);
    const blocked = (try reasonText(std.testing.allocator, error.SiteBlocked, &failure)).?;
    defer std.testing.allocator.free(blocked);
    try std.testing.expect(std.mem.startsWith(u8, blocked, "Can't reach git.xeondev.com"));
    const blocked_line = try std.fmt.allocPrint(std.testing.allocator, "warning: {s}", .{blocked});
    defer std.testing.allocator.free(blocked_line);
    try std.testing.expect(recorder.saw(blocked_line));
    reason(recorder.events(), error.RateLimited, null);
    const limited = (try reasonText(std.testing.allocator, error.RateLimited, null)).?;
    defer std.testing.allocator.free(limited);
    const limited_line = try std.fmt.allocPrint(std.testing.allocator, "warning: {s}", .{limited});
    defer std.testing.allocator.free(limited_line);
    try std.testing.expect(recorder.saw(limited_line));
    try std.testing.expect((try reasonText(std.testing.allocator, error.Reported, null)) == null);
}

test "a node.exe that went missing is put down to antivirus" {
    try std.testing.expectEqualStrings("node.exe disappeared straight after it was put in place. Antivirus software, such as Windows Security, usually does this.", text(error.NodeGone).?);
}
