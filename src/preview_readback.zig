//! Socket-preview frame readback (labelle-bgfx#288).
//!
//! `LABELLE_PREVIEW=host:port` makes the generated game dial an editor
//! (labelle-gui) and stream its rendered frames into a shared-memory ring
//! (`engine.Preview`, labelle-engine `src/preview/*`). The raylib backend did
//! this with a GL PBO ring; this is the bgfx port, and it exposes the SAME
//! surface the assembler's codegen drives (`window.preview_pbo.attach` /
//! `frame` / `deinit`, with the same vtable field names), so the generated
//! `main.zig` is shared between the two backends.
//!
//! How a frame travels
//! -------------------
//! The capture uses the same `bgfx::requestScreenShot` as the windowed
//! `--screenshot`. The request is queued and fulfilled a frame later, but the
//! readback itself is BLOCKING on every renderer: bgfx waits for the GPU copy
//! of the backbuffer before it calls `screenShot`, so each captured frame
//! stalls the render thread for that copy (the per-frame cost at high
//! resolution is tracked in labelle-bgfx#291):
//!
//!   frame N   main thread: `frame()` asks for a capture → `endFrame` queues
//!             `requestScreenShot(backbuffer, capture_path)` before the swap.
//!   frame N+1 render thread: bgfx fulfils it through `bgfx_callback.screenShot`,
//!             which spots `capture_path` and hands the pixels to `onCapture`
//!             instead of writing a `.tga`. They are converted into `back`.
//!   frame N+2 main thread: `frame()` swaps `back` and `front` and publishes
//!             `front` through the vtable.
//!
//! `onCapture` runs on bgfx's RENDER thread while `frame()` runs on the main
//! thread, so the buffers they share are guarded by a small spin lock. The
//! render thread never allocates: the main thread sizes both buffers when it
//! (re)negotiates the stream.
//!
//! Frame format: the engine takes tightly packed, top-down RGBA8 of exactly
//! `width * height * 4` bytes (`Preview.publishFrame`; on macOS
//! `publishFrameIOSurface` swizzles it to BGRA itself). bgfx hands over the
//! backbuffer in the renderer's own layout — BGRA8 on Metal / Vulkan / D3D,
//! RGBA8 on OpenGL, bottom-up when `yflip` — with a pitch that may be padded.
//! `convertToRgba` turns either into the engine's format.
//!
//! Pure Zig with no bgfx import, so the whole state machine runs as a host
//! unit test (`zig build test-preview-readback`).

const std = @import("std");
const builtin = @import("builtin");

/// Vtable exposing `engine.Preview`'s frame-stream methods to this backend
/// without an engine module dependency. Field names match labelle-raylib's
/// `PreviewPboVtable`, because the assembler's codegen builds the value as an
/// anonymous struct literal and passes it to `attach` for either backend.
pub const PreviewPboVtable = struct {
    ctx: *anyopaque,
    /// Linux/Windows SHM stream path.
    beginFrameStream: *const fn (ctx: *anyopaque, w: u32, h: u32) anyerror!void,
    publishFrame: *const fn (ctx: *anyopaque, pixels: []const u8) anyerror!void,
    endFrameStream: *const fn (ctx: *anyopaque) void,
    /// macOS IOSurface stream path (the same lifecycle, zero-copy on the editor side).
    beginFrameStreamIOSurface: *const fn (ctx: *anyopaque, w: u32, h: u32) anyerror!void,
    publishFrameIOSurface: *const fn (ctx: *anyopaque, pixels: []const u8) anyerror!void,
    endFrameStreamIOSurface: *const fn (ctx: *anyopaque) void,
    isFrameAccepted: *const fn (ctx: *anyopaque) bool,
};

/// The file path a preview capture is requested under. bgfx copies it into the
/// screenshot request and hands it back to `screenShot`, which is how the
/// callback tells a preview capture from a user's `--screenshot`. Never
/// written to disk.
///
/// A single plain name on purpose: bgfx stores the request as a `bx::FilePath`,
/// which NORMALISES what it is given (`a://b` comes back as `a:/b`), so any
/// separator or dot segment here would not survive the round trip and the
/// capture would no longer match. A plain name comes back byte-for-byte.
pub const capture_path: [:0]const u8 = "__labelle_preview_frame__";

/// True when a `screenShot` callback is answering a preview capture.
pub fn isCaptureRequest(file_path: []const u8) bool {
    return std.mem.eql(u8, file_path, capture_path);
}

/// Byte order of the source pixels bgfx hands to `screenShot`.
pub const ChannelOrder = enum { rgba, bgra };

/// Which engine stream to use. macOS uses the IOSurface triple, like raylib.
const use_iosurface = builtin.target.os.tag == .macos;

/// Copy a bgfx capture into `dst` as tightly packed top-down RGBA8.
///
/// `src` holds `height` rows of `pitch` bytes (`pitch >= width * 4`); when
/// `yflip` is set its first row is the image's BOTTOM row. `dst` must be
/// exactly `width * height * 4` bytes. Returns false, leaving `dst` untouched,
/// when the sizes don't add up.
pub fn convertToRgba(
    dst: []u8,
    src: []const u8,
    width: u32,
    height: u32,
    pitch: u32,
    order: ChannelOrder,
    yflip: bool,
) bool {
    const row_bytes: usize = @as(usize, width) * 4;
    if (width == 0 or height == 0) return false;
    if (dst.len != row_bytes * height) return false;
    if (pitch < row_bytes) return false;
    if (src.len < @as(usize, pitch) * (height - 1) + row_bytes) return false;

    var y: usize = 0;
    while (y < height) : (y += 1) {
        const src_y = if (yflip) height - 1 - y else y;
        const src_row = src[src_y * pitch ..][0..row_bytes];
        const dst_row = dst[y * row_bytes ..][0..row_bytes];
        switch (order) {
            .rgba => @memcpy(dst_row, src_row),
            .bgra => {
                var i: usize = 0;
                while (i < row_bytes) : (i += 4) {
                    dst_row[i + 0] = src_row[i + 2];
                    dst_row[i + 1] = src_row[i + 1];
                    dst_row[i + 2] = src_row[i + 0];
                    dst_row[i + 3] = src_row[i + 3];
                }
            },
        }
    }
    return true;
}

/// Spin lock for the buffers shared with the render thread. Held only for a
/// row-by-row copy or a pointer swap. (Zig 0.17 has no `std.Thread.Mutex`, and
/// `std.Io.Mutex` needs an `Io` the render thread does not have.)
const SpinLock = struct {
    locked: std.atomic.Value(bool) = .init(false),

    fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

// ── Main-thread state ──────────────────────────────────────────────────
var vt: ?PreviewPboVtable = null;
var allocator: std.mem.Allocator = undefined;
/// Dimensions of the stream negotiated with the editor (0 = none yet).
var stream_w: u32 = 0;
var stream_h: u32 = 0;
/// The buffer the main thread publishes from.
var front: []u8 = &.{};
/// Set by `frame()`, consumed by `window.endFrame` via `takeCaptureRequest`.
var capture_wanted: bool = false;

// ── State shared with the render thread (guarded by `shared_lock`) ─────
var shared_lock: SpinLock = .{};
/// The buffer `onCapture` writes into, sized `back_w * back_h * 4`.
var back: []u8 = &.{};
var back_w: u32 = 0;
var back_h: u32 = 0;
/// `back` holds a finished capture that has not been published yet.
var back_ready: bool = false;

/// Wire the `engine.Preview` vtable and the allocator for the pixel buffers.
/// Called once by the generated `main.zig` after the preview handshake.
pub fn attach(vtable: PreviewPboVtable, alloc: std.mem.Allocator) void {
    vt = vtable;
    allocator = alloc;
}

/// Per-frame step, called from the game loop before `window.endFrame`, with
/// the backbuffer size in pixels. Publishes the newest finished capture and
/// asks for the next one. No-op until `attach`, and no capture is requested
/// until the editor accepts the stream.
pub fn frame(width: i32, height: i32) void {
    const v = vt orelse return;
    if (width <= 0 or height <= 0) return;
    const w: u32 = @intCast(width);
    const h: u32 = @intCast(height);

    // First frame or a resize: (re)offer the stream and (re)size both buffers.
    if (w != stream_w or h != stream_h) {
        capture_wanted = false;
        const begin = if (use_iosurface) v.beginFrameStreamIOSurface else v.beginFrameStream;
        begin(v.ctx, w, h) catch return;
        if (!resizeBuffers(w, h)) return; // retried next frame: stream_w/h stay stale
        stream_w = w;
        stream_h = h;
    }

    // Take the newest finished capture, if any.
    var have_frame = false;
    shared_lock.lock();
    if (back_ready) {
        std.mem.swap([]u8, &front, &back);
        back_ready = false;
        have_frame = true;
    }
    shared_lock.unlock();

    const accepted = v.isFrameAccepted(v.ctx);
    if (have_frame and accepted) {
        const publish = if (use_iosurface) v.publishFrameIOSurface else v.publishFrame;
        publish(v.ctx, front) catch {};
    }
    // Only pay for a readback when someone is reading.
    capture_wanted = accepted;
}

/// Resize `front` and `back` to `w * h * 4`. False (both buffers left empty)
/// on allocation failure.
fn resizeBuffers(w: u32, h: u32) bool {
    const needed: usize = @as(usize, w) * @as(usize, h) * 4;
    shared_lock.lock();
    defer shared_lock.unlock();
    freeBuffersLocked();
    const f = allocator.alloc(u8, needed) catch return false;
    const b = allocator.alloc(u8, needed) catch {
        allocator.free(f);
        return false;
    };
    front = f;
    back = b;
    back_w = w;
    back_h = h;
    return true;
}

fn freeBuffersLocked() void {
    if (front.len != 0) allocator.free(front);
    if (back.len != 0) allocator.free(back);
    front = &.{};
    back = &.{};
    back_w = 0;
    back_h = 0;
    back_ready = false;
}

/// Consumed by `window.endFrame`: true when this frame should queue a
/// preview capture (`requestScreenShot(backbuffer, capture_path)`).
pub fn takeCaptureRequest() bool {
    const wanted = capture_wanted;
    capture_wanted = false;
    return wanted;
}

/// Render-thread side: store a fulfilled preview capture. A capture whose size
/// no longer matches the negotiated stream (a resize in flight) is dropped.
pub fn onCapture(
    width: u32,
    height: u32,
    pitch: u32,
    order: ChannelOrder,
    data: []const u8,
    yflip: bool,
) void {
    shared_lock.lock();
    defer shared_lock.unlock();
    if (back.len == 0 or width != back_w or height != back_h) return;
    if (convertToRgba(back, data, width, height, pitch, order, yflip)) back_ready = true;
}

/// Tear down: free the buffers and close the engine stream. Safe to call when
/// nothing was ever attached or started.
pub fn deinit() void {
    shared_lock.lock();
    if (vt != null) freeBuffersLocked();
    shared_lock.unlock();
    if (vt) |v| {
        if (use_iosurface) v.endFrameStreamIOSurface(v.ctx) else v.endFrameStream(v.ctx);
    }
    vt = null;
    stream_w = 0;
    stream_h = 0;
    capture_wanted = false;
}

// ── Tests ──────────────────────────────────────────────────────────────
const testing = std.testing;

test "convertToRgba copies RGBA rows top-down and drops pitch padding" {
    // 2x2, pitch 12 (4 bytes of padding per row).
    const src = [_]u8{
        1, 2,  3,  4,  5,  6,  7,  8,  0xEE, 0xEE, 0xEE, 0xEE,
        9, 10, 11, 12, 13, 14, 15, 16, 0xEE, 0xEE, 0xEE, 0xEE,
    };
    var dst: [16]u8 = undefined;
    try testing.expect(convertToRgba(&dst, &src, 2, 2, 12, .rgba, false));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, &dst);
}

test "convertToRgba swaps R and B for BGRA sources" {
    const src = [_]u8{ 30, 20, 10, 40 }; // B G R A
    var dst: [4]u8 = undefined;
    try testing.expect(convertToRgba(&dst, &src, 1, 1, 4, .bgra, false));
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, &dst);
}

test "convertToRgba flips bottom-up sources" {
    const src = [_]u8{
        1, 1, 1, 1, // bottom row first
        2, 2, 2, 2,
    };
    var dst: [8]u8 = undefined;
    try testing.expect(convertToRgba(&dst, &src, 1, 2, 4, .rgba, true));
    try testing.expectEqualSlices(u8, &.{ 2, 2, 2, 2, 1, 1, 1, 1 }, &dst);
}

test "convertToRgba rejects mismatched sizes" {
    var dst: [16]u8 = undefined;
    const src: [16]u8 = @splat(0);
    try testing.expect(!convertToRgba(dst[0..12], &src, 2, 2, 8, .rgba, false)); // dst too small
    try testing.expect(!convertToRgba(&dst, &src, 2, 2, 4, .rgba, false)); // pitch < row
    try testing.expect(!convertToRgba(&dst, src[0..12], 2, 2, 8, .rgba, false)); // src too short
    try testing.expect(!convertToRgba(dst[0..0], src[0..0], 0, 0, 0, .rgba, false)); // empty
}

test "isCaptureRequest only matches the preview path" {
    try testing.expect(isCaptureRequest(capture_path));
    try testing.expect(!isCaptureRequest("/tmp/shot"));
    try testing.expect(!isCaptureRequest("__labelle_preview_frame__.tga"));
    // bgfx normalises the path it stores; the sentinel must need none.
    try testing.expect(std.mem.indexOfAny(u8, capture_path, "/\\.") == null);
}

/// Records what the readback asked of `engine.Preview`.
const FakePreview = struct {
    accepted: bool = false,
    begins: u32 = 0,
    ends: u32 = 0,
    begin_w: u32 = 0,
    begin_h: u32 = 0,
    published: u32 = 0,
    last: [64]u8 = undefined,
    last_len: usize = 0,

    fn from(ctx: *anyopaque) *FakePreview {
        return @ptrCast(@alignCast(ctx));
    }
    fn begin(ctx: *anyopaque, w: u32, h: u32) anyerror!void {
        const p = from(ctx);
        p.begins += 1;
        p.begin_w = w;
        p.begin_h = h;
    }
    fn publish(ctx: *anyopaque, pixels: []const u8) anyerror!void {
        const p = from(ctx);
        p.published += 1;
        @memcpy(p.last[0..pixels.len], pixels);
        p.last_len = pixels.len;
    }
    fn end(ctx: *anyopaque) void {
        from(ctx).ends += 1;
    }
    fn isAccepted(ctx: *anyopaque) bool {
        return from(ctx).accepted;
    }

    fn vtable(self: *FakePreview) PreviewPboVtable {
        return .{
            .ctx = self,
            .beginFrameStream = begin,
            .publishFrame = publish,
            .endFrameStream = end,
            .beginFrameStreamIOSurface = begin,
            .publishFrameIOSurface = publish,
            .endFrameStreamIOSurface = end,
            .isFrameAccepted = isAccepted,
        };
    }
};

test "frame is a no-op until attach" {
    frame(4, 2);
    try testing.expect(!takeCaptureRequest());
    deinit();
}

test "the stream is offered at the backbuffer size and captures wait for accept" {
    var fake: FakePreview = .{};
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    frame(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.begins);
    try testing.expectEqual(@as(u32, 2), fake.begin_w);
    try testing.expectEqual(@as(u32, 1), fake.begin_h);
    // Not accepted yet: no readback is requested.
    try testing.expect(!takeCaptureRequest());

    fake.accepted = true;
    frame(2, 1);
    // Same size: no second offer.
    try testing.expectEqual(@as(u32, 1), fake.begins);
    try testing.expect(takeCaptureRequest());
    // Consumed once.
    try testing.expect(!takeCaptureRequest());
}

test "a capture is converted on the render side and published on the next frame" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    frame(2, 1);
    try testing.expect(takeCaptureRequest());
    try testing.expectEqual(@as(u32, 0), fake.published);

    // bgfx fulfils it: a BGRA, bottom-up 2x1 capture (one row, so the flip is moot).
    onCapture(2, 1, 8, .bgra, &.{ 3, 2, 1, 4, 30, 20, 10, 40 }, true);
    frame(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 10, 20, 30, 40 }, fake.last[0..fake.last_len]);

    // Nothing new captured: nothing new published.
    frame(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
}

test "a resize re-offers the stream and drops captures of the old size" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    frame(1, 1);
    frame(2, 1); // resized before the 1x1 capture landed
    try testing.expectEqual(@as(u32, 2), fake.begins);
    onCapture(1, 1, 4, .rgba, &.{ 9, 9, 9, 9 }, false);
    frame(2, 1);
    try testing.expectEqual(@as(u32, 0), fake.published);

    onCapture(2, 1, 8, .rgba, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, false);
    frame(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, fake.last[0..fake.last_len]);
}

test "a capture is not published while the editor has not accepted" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    frame(1, 1);
    onCapture(1, 1, 4, .rgba, &.{ 1, 2, 3, 4 }, false);
    fake.accepted = false; // e.g. the editor asked for a resize
    frame(1, 1);
    try testing.expectEqual(@as(u32, 0), fake.published);
    try testing.expect(!takeCaptureRequest());
}

test "deinit closes the stream once and leaves nothing behind" {
    var fake: FakePreview = .{};
    attach(fake.vtable(), testing.allocator);
    frame(2, 2);
    deinit();
    try testing.expectEqual(@as(u32, 1), fake.ends);
    // A late render-thread capture after teardown is dropped, not written.
    const zeros: [16]u8 = @splat(0);
    onCapture(2, 2, 8, .rgba, &zeros, false);
    // A second deinit is harmless and does not close again.
    deinit();
    try testing.expectEqual(@as(u32, 1), fake.ends);
}
