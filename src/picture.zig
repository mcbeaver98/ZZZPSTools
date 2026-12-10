//! Pictures shrunk with Windows' own picture tools, Windows Imaging Component (WIC). The only file
//! that knows WIC.

const std = @import("std");
const windows = std.os.windows;
const gameinfo = @import("gameinfo.zig");

/// Longest side kept (spec 13: about 192 px).
pub const side = 192;
pub const Shrunk = struct { bytes: []const u8, ext: gameinfo.Ext };

/// `bytes` (a picture of type `ext`) at most `side` px on its longer side, as PNG. One that's no larger, or
/// that Windows can't read (a WebP without its codec), comes back as it is. Fails only for memory.
/// A shrunk picture's bytes are new, from `allocator`; one that comes back as it is, is `bytes` itself.
pub fn shrink(allocator: std.mem.Allocator, bytes: []const u8, ext: gameinfo.Ext) error{OutOfMemory}!Shrunk {
    const same: Shrunk = .{ .bytes = bytes, .ext = ext };
    const wic = Wic.open() orelse return same;
    defer wic.close();
    const decoded = Decoded.open(wic.factory, bytes) orelse return same;
    defer decoded.close();
    const width, const height = decoded.size() orelse return same;
    if (width <= side and height <= side) return same;
    const to_width, const to_height = fit(width, height);

    const scaler = wic.create(factory_create_bitmap_scaler) orelse return same;
    defer release(scaler);
    // IWICBitmapScaler::Initialize (slot 8).
    if (slot(*const fn (*anyopaque, *anyopaque, u32, u32, u32) callconv(.winapi) HRESULT, scaler, 8)(scaler, decoded.frame, to_width, to_height, WICBitmapInterpolationModeHighQualityCubic) < 0) return same;

    const converter = wic.create(factory_create_format_converter) orelse return same;
    defer release(converter);
    // IWICFormatConverter::Initialize (slot 8): no dither, no palette, alpha threshold 0, custom palette type.
    if (slot(*const fn (*anyopaque, *anyopaque, *const windows.GUID, u32, ?*anyopaque, f64, u32) callconv(.winapi) HRESULT, converter, 8)(converter, scaler, &GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, null, 0.0, WICBitmapPaletteTypeCustom) < 0) return same;

    const png = (try encodePng(allocator, wic.factory, converter)) orelse return same;
    return .{ .bytes = png, .ext = .png };
}

/// Width and height, as Windows reads them.
pub fn size(bytes: []const u8) !struct { width: u32, height: u32 } {
    const wic = Wic.open() orelse return error.PictureUnreadable;
    defer wic.close();
    const decoded = Decoded.open(wic.factory, bytes) orelse return error.PictureUnreadable;
    defer decoded.close();
    const width, const height = decoded.size() orelse return error.PictureUnreadable;
    return .{ .width = width, .height = height };
}

/// Tests: a plain-coloured PNG of that size, made with WIC.
pub fn testPng(allocator: std.mem.Allocator, width: u32, height: u32) ![]u8 {
    const stride = std.math.mul(u32, width, 4) catch return error.Overflow;
    const length = std.math.mul(u32, stride, height) catch return error.Overflow;
    const pixels = try allocator.alloc(u8, length);
    defer allocator.free(pixels);
    // Blue, green, red, alpha.
    for (0..pixels.len / 4) |i| pixels[i * 4 ..][0..4].* = .{ 0xC0, 0x80, 0x40, 0xFF };

    const wic = Wic.open() orelse return error.Unexpected;
    defer wic.close();
    var made: ?*anyopaque = null;
    // IWICImagingFactory::CreateBitmapFromMemory (slot 20); the bitmap keeps its own copy of the pixels.
    if (slot(*const fn (*anyopaque, u32, u32, *const windows.GUID, u32, u32, [*]u8, *?*anyopaque) callconv(.winapi) HRESULT, wic.factory, 20)(wic.factory, width, height, &GUID_WICPixelFormat32bppBGRA, stride, length, pixels.ptr, &made) < 0 or made == null) return error.Unexpected;
    const bitmap = made.?;
    defer release(bitmap);
    return (try encodePng(allocator, wic.factory, bitmap)) orelse return error.Unexpected;
}

/// The size keeping `width`:`height` with the longer side `side`; the other is rounded, and at least 1.
fn fit(width: u32, height: u32) [2]u32 {
    const long = @max(width, height);
    const short = @min(width, height);
    const scaled: u32 = @intCast(@max(1, (@as(u64, short) * side + long / 2) / long));
    return if (width >= height) .{ side, scaled } else .{ scaled, side };
}

/// COM for this thread and WIC's factory, for one call.
const Wic = struct {
    factory: *anyopaque,
    /// This call set COM up for the thread, so it undoes it.
    began: bool,

    fn open() ?Wic {
        const started = CoInitializeEx(null, COINIT_MULTITHREADED);
        // RPC_E_CHANGED_MODE: the thread has another kind of apartment already (the window's); WIC is
        // free-threaded and works there too, and that set-up isn't this call's to undo.
        const began = started == S_OK or started == S_FALSE;
        if (started < 0 and started != RPC_E_CHANGED_MODE) return null;
        var made: ?*anyopaque = null;
        if (CoCreateInstance(&CLSID_WICImagingFactory, null, CLSCTX_INPROC_SERVER, &IID_IWICImagingFactory, &made) < 0 or made == null) {
            if (began) CoUninitialize();
            return null;
        }
        return .{ .factory = made.?, .began = began };
    }

    fn close(self: Wic) void {
        release(self.factory);
        if (self.began) CoUninitialize();
    }

    /// A factory method that makes an object with nothing else to say (a scaler, a format converter).
    fn create(self: Wic, index: usize) ?*anyopaque {
        var object: ?*anyopaque = null;
        if (slot(*const fn (*anyopaque, *?*anyopaque) callconv(.winapi) HRESULT, self.factory, index)(self.factory, &object) < 0) return null;
        return object;
    }
};

/// A picture WIC has read: its stream, its decoder and the first frame, released together.
const Decoded = struct {
    stream: *anyopaque,
    decoder: *anyopaque,
    frame: *anyopaque,

    /// Null when WIC can't read `bytes`.
    fn open(factory: *anyopaque, bytes: []const u8) ?Decoded {
        const length = std.math.cast(u32, bytes.len) orelse return null;
        // A stream over a copy of the bytes.
        const stream = SHCreateMemStream(if (length == 0) null else bytes.ptr, length) orelse return null;
        var made_decoder: ?*anyopaque = null;
        // IWICImagingFactory::CreateDecoderFromStream (slot 4).
        if (slot(*const fn (*anyopaque, *anyopaque, ?*const windows.GUID, u32, *?*anyopaque) callconv(.winapi) HRESULT, factory, 4)(factory, stream, null, WICDecodeMetadataCacheOnDemand, &made_decoder) < 0 or made_decoder == null) {
            release(stream);
            return null;
        }
        const decoder = made_decoder.?;
        var made_frame: ?*anyopaque = null;
        // IWICBitmapDecoder::GetFrame (slot 13).
        if (slot(*const fn (*anyopaque, u32, *?*anyopaque) callconv(.winapi) HRESULT, decoder, 13)(decoder, 0, &made_frame) < 0 or made_frame == null) {
            release(decoder);
            release(stream);
            return null;
        }
        return .{ .stream = stream, .decoder = decoder, .frame = made_frame.? };
    }

    fn close(self: Decoded) void {
        release(self.frame);
        release(self.decoder);
        release(self.stream);
    }

    /// Width and height; null when WIC can't say.
    fn size(self: Decoded) ?[2]u32 {
        var width: u32 = 0;
        var height: u32 = 0;
        // IWICBitmapSource::GetSize (slot 3).
        if (slot(*const fn (*anyopaque, *u32, *u32) callconv(.winapi) HRESULT, self.frame, 3)(self.frame, &width, &height) < 0) return null;
        if (width == 0 or height == 0) return null;
        return .{ width, height };
    }
};

/// `source` (a WIC bitmap source) as PNG, in memory from `allocator`; null when WIC fails.
fn encodePng(allocator: std.mem.Allocator, factory: *anyopaque, source: *anyopaque) error{OutOfMemory}!?[]u8 {
    var made_stream: ?*anyopaque = null;
    if (CreateStreamOnHGlobal(null, .TRUE, &made_stream) < 0 or made_stream == null) return null;
    const stream = made_stream.?;
    defer release(stream);

    var made_encoder: ?*anyopaque = null;
    // IWICImagingFactory::CreateEncoder (slot 8).
    if (slot(*const fn (*anyopaque, *const windows.GUID, ?*const windows.GUID, *?*anyopaque) callconv(.winapi) HRESULT, factory, 8)(factory, &GUID_ContainerFormatPng, null, &made_encoder) < 0 or made_encoder == null) return null;
    const encoder = made_encoder.?;
    defer release(encoder);
    // IWICBitmapEncoder::Initialize (slot 3).
    if (slot(*const fn (*anyopaque, *anyopaque, u32) callconv(.winapi) HRESULT, encoder, 3)(encoder, stream, WICBitmapEncoderNoCache) < 0) return null;

    var made_frame: ?*anyopaque = null;
    // IWICBitmapEncoder::CreateNewFrame (slot 10), without the encoder options.
    if (slot(*const fn (*anyopaque, *?*anyopaque, ?*?*anyopaque) callconv(.winapi) HRESULT, encoder, 10)(encoder, &made_frame, null) < 0 or made_frame == null) return null;
    const frame = made_frame.?;
    defer release(frame);
    // IWICBitmapFrameEncode: Initialize 3, WriteSource 11 (the source's own size and pixel format), Commit 12.
    if (slot(*const fn (*anyopaque, ?*anyopaque) callconv(.winapi) HRESULT, frame, 3)(frame, null) < 0) return null;
    if (slot(*const fn (*anyopaque, *anyopaque, ?*const anyopaque) callconv(.winapi) HRESULT, frame, 11)(frame, source, null) < 0) return null;
    if (call(frame, 12) < 0) return null;
    // IWICBitmapEncoder::Commit (slot 11).
    if (call(encoder, 11) < 0) return null;
    return readAll(allocator, stream);
}

/// Everything an `IStream` holds, in memory from `allocator`; null when it can't be read, or holds
/// nothing (never an empty picture).
fn readAll(allocator: std.mem.Allocator, stream: *anyopaque) error{OutOfMemory}!?[]u8 {
    // IStream::Seek (slot 5): to the end for the length, then back to the start.
    const seek = slot(*const fn (*anyopaque, i64, u32, ?*u64) callconv(.winapi) HRESULT, stream, 5);
    var end: u64 = 0;
    if (seek(stream, 0, STREAM_SEEK_END, &end) < 0) return null;
    if (end == 0) return null;
    const length = std.math.cast(usize, end) orelse return null;
    if (seek(stream, 0, STREAM_SEEK_SET, null) < 0) return null;
    const out = try allocator.alloc(u8, length);
    var done: usize = 0;
    while (done < length) {
        var got: u32 = 0;
        const want = std.math.cast(u32, length - done) orelse std.math.maxInt(u32);
        // IStream::Read (slot 3).
        if (slot(*const fn (*anyopaque, [*]u8, u32, *u32) callconv(.winapi) HRESULT, stream, 3)(stream, out[done..].ptr, want, &got) < 0 or got == 0) {
            allocator.free(out);
            return null;
        }
        done += got;
    }
    return out;
}

/// Calls slot `index` of a COM object's method table, typed as `F`. Slot numbers follow the C method
/// tables in wincodec.h and objidlbase.h: IUnknown 0-2 first.
fn slot(comptime F: type, object: *anyopaque, index: usize) F {
    const table: [*]const *const anyopaque = @as(*const [*]const *const anyopaque, @ptrCast(@alignCast(object))).*;
    return @ptrCast(table[index]);
}

/// A method with no arguments.
fn call(object: *anyopaque, index: usize) HRESULT {
    return slot(*const fn (*anyopaque) callconv(.winapi) HRESULT, object, index)(object);
}

/// IUnknown::Release (slot 2).
fn release(object: *anyopaque) void {
    _ = slot(*const fn (*anyopaque) callconv(.winapi) u32, object, 2)(object);
}

const HRESULT = i32;
const S_OK: HRESULT = 0;
const S_FALSE: HRESULT = 1;
const RPC_E_CHANGED_MODE: HRESULT = @bitCast(@as(u32, 0x80010106));
const COINIT_MULTITHREADED: u32 = 0x0;
const CLSCTX_INPROC_SERVER: u32 = 0x1;
const STREAM_SEEK_SET: u32 = 0;
const STREAM_SEEK_END: u32 = 2;
const WICDecodeMetadataCacheOnDemand: u32 = 0;
const WICBitmapEncoderNoCache: u32 = 2;
const WICBitmapDitherTypeNone: u32 = 0;
const WICBitmapPaletteTypeCustom: u32 = 0;
/// Windows 10 and later; not in the mingw-w64 wincodec.h Zig ships (Microsoft's documents it as 4).
const WICBitmapInterpolationModeHighQualityCubic: u32 = 4;
/// IWICImagingFactory's makers (slots 10 and 11).
const factory_create_format_converter = 10;
const factory_create_bitmap_scaler = 11;
const CLSID_WICImagingFactory = windows.GUID.parse("{cacaf262-9370-4615-a13b-9f5539da4c0a}");
const IID_IWICImagingFactory = windows.GUID.parse("{ec5ec8a9-c395-4314-9c77-54d7a935ff70}");
const GUID_ContainerFormatPng = windows.GUID.parse("{1b7cfaf4-713f-473c-bbcd-6137425faeaf}");
const GUID_WICPixelFormat32bppBGRA = windows.GUID.parse("{6fddc324-4e03-4bfe-b185-3d77768dc90f}");

extern "ole32" fn CoInitializeEx(reserved: ?*anyopaque, flags: u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(class: *const windows.GUID, outer: ?*anyopaque, context: u32, iid: *const windows.GUID, out: *?*anyopaque) callconv(.winapi) HRESULT;
extern "ole32" fn CreateStreamOnHGlobal(memory: ?*anyopaque, delete_on_release: windows.BOOL, stream: *?*anyopaque) callconv(.winapi) HRESULT;
extern "shlwapi" fn SHCreateMemStream(data: ?[*]const u8, len: u32) callconv(.winapi) ?*anyopaque;

test "a large picture is shrunk to 192 px, a small one kept as it came" {
    const a = std.testing.allocator;

    const wide = try testPng(a, 400, 300);
    defer a.free(wide);
    const made = try size(wide);
    try std.testing.expectEqual(@as(u32, 400), made.width);
    try std.testing.expectEqual(@as(u32, 300), made.height);
    const shrunk = try shrink(a, wide, .png);
    defer if (shrunk.bytes.ptr != wide.ptr) a.free(shrunk.bytes);
    try std.testing.expect(shrunk.bytes.ptr != wide.ptr);
    try std.testing.expectEqual(gameinfo.Ext.png, shrunk.ext);
    try std.testing.expectEqual(gameinfo.Ext.png, gameinfo.sniff(shrunk.bytes).?);
    const got = try size(shrunk.bytes);
    try std.testing.expectEqual(@as(u32, 192), got.width);
    try std.testing.expectEqual(@as(u32, 144), got.height);

    // Taller than wide: the height is 192, the width rounded (150 × 192 / 500 = 57.6).
    const tall = try testPng(a, 150, 500);
    defer a.free(tall);
    const narrowed = try shrink(a, tall, .png);
    defer if (narrowed.bytes.ptr != tall.ptr) a.free(narrowed.bytes);
    const tall_got = try size(narrowed.bytes);
    try std.testing.expectEqual(@as(u32, 58), tall_got.width);
    try std.testing.expectEqual(@as(u32, 192), tall_got.height);

    const small = try testPng(a, 100, 80);
    defer a.free(small);
    const kept = try shrink(a, small, .png);
    try std.testing.expect(kept.bytes.ptr == small.ptr and kept.bytes.len == small.len);
    try std.testing.expectEqual(gameinfo.Ext.png, kept.ext);

    // A WebP Windows can't read (no codec, or junk) comes back as it came.
    const webp = "RIFF\x00\x00\x00\x00WEBPVP8 " ++ "not really a picture";
    const as_is = try shrink(a, webp, .webp);
    try std.testing.expect(as_is.bytes.ptr == webp.ptr and as_is.bytes.len == webp.len);
    try std.testing.expectEqual(gameinfo.Ext.webp, as_is.ext);
    try std.testing.expectError(error.PictureUnreadable, size(webp));
}

test "an encoder's empty stream is no picture" {
    const wic = Wic.open() orelse return error.Unexpected;
    defer wic.close();
    var made: ?*anyopaque = null;
    if (CreateStreamOnHGlobal(null, .TRUE, &made) < 0 or made == null) return error.Unexpected;
    defer release(made.?);
    // `shrink` then gives the picture back as it came.
    try std.testing.expect(try readAll(std.testing.allocator, made.?) == null);
}

test "a thread whose COM a window set up still shrinks pictures, and keeps its set-up" {
    const a = std.testing.allocator;
    const wide = try testPng(a, 400, 300);
    defer a.free(wide);
    const Window = struct {
        const COINIT_APARTMENTTHREADED: u32 = 0x2;
        fn main(bytes: []const u8, ok: *bool) void {
            if (CoInitializeEx(null, COINIT_APARTMENTTHREADED) != S_OK) return;
            defer CoUninitialize();
            const shrunk = shrink(std.testing.allocator, bytes, .png) catch return;
            defer if (shrunk.bytes.ptr != bytes.ptr) std.testing.allocator.free(shrunk.bytes);
            const got = size(shrunk.bytes) catch return;
            // Still set up: setting it up again only counts once more (S_FALSE), not afresh (S_OK).
            const again = CoInitializeEx(null, COINIT_APARTMENTTHREADED);
            if (again >= 0) CoUninitialize();
            ok.* = got.width == side and got.height == 144 and again == S_FALSE;
        }
    };
    var ok = false;
    const thread = try std.Thread.spawn(.{}, Window.main, .{ wide, &ok });
    thread.join();
    try std.testing.expect(ok);
}
