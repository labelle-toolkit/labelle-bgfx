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
//! `--screenshot`. Since labelle-bgfx#300 the pinned zbgfx fork reads the
//! backbuffer back ASYNCHRONOUSLY on Metal, Vulkan and OpenGL (ES 3.0+): the
//! render thread records a GPU copy into a host-visible buffer and moves on,
//! and the copy is delivered through `screenShot` once the GPU has finished it,
//! usually one or two frames later. The fork keeps up to three readbacks in
//! flight (`BGFX_CONFIG_SCREENSHOT_ASYNC_READBACK`, zbgfx
//! `screenshot_readback*.h`); other renderers still block on the copy:
//!
//!   frame N   main thread: `frame()` asks for a capture → `endFrame` queues
//!             `requestScreenShot(backbuffer, capture_path)` before the swap.
//!   frame N+1 render thread: bgfx records the copy and returns at once.
//!   frame N+1..N+3 render thread: once the copy is complete, bgfx calls
//!             `bgfx_callback.screenShot`, which spots `capture_path` and hands
//!             the pixels to `onCapture` instead of writing a `.tga`.
//!             `onCapture` only COPIES the rows, still in bgfx's layout, into
//!             `raw_in` and wakes the worker.
//!   worker    the conversion worker takes `raw_in`, turns it into tightly
//!             packed top-down RGBA8 IN PLACE, and only then swaps it in as
//!             `back` (labelle-bgfx#300). It never writes into `back`, so a
//!             finished frame stays publishable while the next one converts.
//!   next frame main thread: `frame()` swaps `back` and `front` and
//!             publishes `front` through the vtable.
//!
//! Three threads share the buffers: bgfx's RENDER thread (`onCapture`), the
//! conversion worker and the main thread (`frame()`). They are guarded by a
//! small spin lock that is held only for flag checks and pointer swaps; every
//! copy and conversion runs outside it, on a buffer its thread owns while a
//! `*_busy` flag is set. No thread but the main one allocates: it sizes all
//! four buffers when it (re)negotiates the stream.
//!
//! Why a worker (labelle-bgfx#300): the `screenShot` callback runs on the
//! render thread, and converting BGRA to RGBA there cost about 5 ms a frame at
//! 4K. The render thread now only does a row copy;
//! the conversion happens on the worker, off both the render and the main
//! thread. The worker sleeps on a futex while there is nothing to convert. If
//! it cannot be started, `frame()` converts on the main thread instead, the
//! consumer side, so the preview keeps working; it is never done in the
//! capture callback.
//!
//! Throttle (labelle-bgfx#291): every capture costs a GPU copy and a row copy
//! on the render thread (and a stall on renderers without the async path), so
//! captures are requested
//! at most `max_captures_per_second` times a second, not every frame.
//!
//! Frame format: the engine takes tightly packed, top-down RGBA8 of exactly
//! `width * height * 4` bytes (`Preview.publishFrame`; on macOS
//! `publishFrameIOSurface` swizzles it to BGRA itself). bgfx hands over the
//! backbuffer in the renderer's own layout — BGRA8 on Metal / Vulkan / D3D,
//! RGBA8 on OpenGL, bottom-up when `yflip` — with a pitch that may be padded.
//! `packRows` (render thread) and `toRgbaInPlace` (worker) turn either into the
//! engine's format.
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

/// The most captures `frame()` asks for in one second (labelle-bgfx#291). Each
/// capture costs a GPU copy of the backbuffer and a row copy on the render
/// thread (and, on renderers without bgfx's async readback, a render-thread
/// stall on the GPU), so a 144 Hz game would otherwise pay that 144 times a
/// second for a preview pane that does not need it. 30 is the rate an editor
/// preview is comfortable at.
pub const max_captures_per_second = 30;
const min_capture_interval_ns: i128 = std.time.ns_per_s / max_captures_per_second;

/// Turn a packed capture (`width * 4`-byte rows, as `packRows` leaves it)
/// into top-down RGBA8 IN PLACE: swap R and B for a BGRA source, and reverse
/// the row order when `yflip` says the first row is the image's BOTTOM row.
/// An RGBA, top-down capture needs no work at all. Returns false, leaving
/// `buf` untouched, when the sizes don't add up.
pub fn toRgbaInPlace(buf: []u8, width: u32, height: u32, order: ChannelOrder, yflip: bool) bool {
    const row_bytes: usize = @as(usize, width) * 4;
    if (width == 0 or height == 0) return false;
    if (buf.len != row_bytes * height) return false;
    const bgra = order == .bgra;
    if (!yflip) {
        if (bgra) swizzleRow(buf);
        return true;
    }
    var top: usize = 0;
    var bottom: usize = height - 1;
    while (top < bottom) : ({
        top += 1;
        bottom -= 1;
    }) {
        const a = buf[top * row_bytes ..][0..row_bytes];
        const b = buf[bottom * row_bytes ..][0..row_bytes];
        if (bgra) swapRows(a, b, true) else swapRows(a, b, false);
    }
    if (top == bottom and bgra) swizzleRow(buf[top * row_bytes ..][0..row_bytes]);
    return true;
}

/// R and B of every RGBA/BGRA pixel in `row`, 16 bytes (4 pixels) at a time.
const swap_rb = [16]i32{ 2, 1, 0, 3, 6, 5, 4, 7, 10, 9, 8, 11, 14, 13, 12, 15 };
const identity16 = [16]i32{ 0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15 };

fn swizzleRow(row: []u8) void {
    var i: usize = 0;
    while (i + 16 <= row.len) : (i += 16) {
        const v: @Vector(16, u8) = row[i..][0..16].*;
        row[i..][0..16].* = @shuffle(u8, v, undefined, swap_rb);
    }
    while (i < row.len) : (i += 4) std.mem.swap(u8, &row[i], &row[i + 2]);
}

/// Exchange rows `a` and `b` (same length), swizzling both when `bgra`.
fn swapRows(a: []u8, b: []u8, comptime bgra: bool) void {
    const mask = if (bgra) swap_rb else identity16;
    var i: usize = 0;
    while (i + 16 <= a.len) : (i += 16) {
        const va: @Vector(16, u8) = a[i..][0..16].*;
        const vb: @Vector(16, u8) = b[i..][0..16].*;
        a[i..][0..16].* = @shuffle(u8, vb, undefined, mask);
        b[i..][0..16].* = @shuffle(u8, va, undefined, mask);
    }
    while (i < a.len) : (i += 4) {
        const pa = a[i..][0..4].*;
        const pb = b[i..][0..4].*;
        a[i..][0..4].* = if (bgra) .{ pb[2], pb[1], pb[0], pb[3] } else pb;
        b[i..][0..4].* = if (bgra) .{ pa[2], pa[1], pa[0], pa[3] } else pa;
    }
}

/// Spin lock for the buffers shared between the threads. Held only for flag
/// checks and pointer swaps; every copy and conversion runs outside it. (Zig 0.17 has no `std.Thread.Mutex`, and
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
/// When `frame()` last asked for a capture (monotonic ns), for the throttle.
/// Null: none asked for since the stream was (re)negotiated.
var last_request_ns: ?i128 = null;

// ── State shared between the threads (guarded by `shared_lock`) ───────
var shared_lock: SpinLock = .{};
/// The negotiated stream size every buffer below is sized for (`w * h * 4`).
var back_w: u32 = 0;
var back_h: u32 = 0;
/// A finished RGBA capture that has not been published yet. Only ever
/// swapped (by the worker, or by `frame()`), never written in place, so it
/// stays publishable while the worker converts the next capture.
var back: []u8 = &.{};
var back_ready: bool = false;
/// The render thread's copy of a capture, rows packed but still in bgfx's
/// channel order and row direction (`raw_order`, `raw_yflip`). Written while
/// `render_busy` is set; `raw_full` hands it to the worker.
var raw_in: []u8 = &.{};
var raw_full: bool = false;
var raw_order: ChannelOrder = .rgba;
var raw_yflip: bool = false;
var render_busy: bool = false;
/// The worker swaps `raw_in` with this buffer, converts it in place while
/// `worker_busy` is set, then swaps it with `back`.
var raw_work: []u8 = &.{};
var worker_busy: bool = false;

// ── Conversion worker ──────────────────────────────────────────────────
/// Targets with no threads (single-threaded builds, wasm) never start the
/// worker, so its futex code is not even compiled there; `frame()` converts
/// instead.
const worker_supported = !builtin.single_threaded and !builtin.target.cpu.arch.isWasm();
var worker: ?std.Thread = null;
/// Bumped whenever there is something for the worker to look at (a capture
/// or a stop request); the worker sleeps on it as a futex.
var work_seq: std.atomic.Value(u32) = .init(0);
var worker_quit: std.atomic.Value(bool) = .init(false);
/// Tests set this to convert on the main thread, deterministically, instead
/// of starting the worker (the same path as a failed worker start).
var inline_conversion: bool = builtin.is_test;
/// Set once an unsupported capture format was reported (`noteUnsupportedFormat`).
var unsupported_reported: std.atomic.Value(bool) = .init(false);

/// Wire the `engine.Preview` vtable and the allocator for the pixel buffers.
/// Called once by the generated `main.zig` after the preview handshake.
pub fn attach(vtable: PreviewPboVtable, alloc: std.mem.Allocator) void {
    vt = vtable;
    allocator = alloc;
}

/// Per-frame step, called from the game loop before `window.endFrame`, with
/// the backbuffer size in pixels and a monotonic clock in nanoseconds.
/// Publishes the newest finished capture and asks for the next one, at most
/// `max_captures_per_second` times a second. No-op until `attach`, and no
/// capture is requested until the editor accepts the stream.
pub fn frame(width: i32, height: i32, now_ns: i128) void {
    const v = vt orelse return;
    if (width <= 0 or height <= 0) return;
    const w: u32 = @intCast(width);
    const h: u32 = @intCast(height);

    // First frame or a resize: (re)offer the stream, (re)size all four buffers
    // and start the conversion worker.
    if (w != stream_w or h != stream_h) {
        capture_wanted = false;
        const begin = if (use_iosurface) v.beginFrameStreamIOSurface else v.beginFrameStream;
        begin(v.ctx, w, h) catch return;
        if (!resizeBuffers(w, h)) return; // retried next frame: stream_w/h stay stale
        stream_w = w;
        stream_h = h;
        last_request_ns = null;
    }

    // No worker: convert on this, the consumer, side (never in the callback).
    if (worker == null) _ = convertPending();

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
    // Only pay for a readback when someone is reading, and no more often than
    // the throttle allows.
    capture_wanted = accepted and throttleAllows(now_ns);
    if (capture_wanted) last_request_ns = nextSlot(now_ns);
}

/// The time the throttle counts the next interval from. It advances by one
/// interval from the previous slot, not from `now_ns`, so a frame period that
/// does not divide the interval does not round the rate down (240 Hz would
/// otherwise give one capture every 9 frames, 27 a second). After a gap of
/// two intervals or more (a pause, a slow frame) it restarts from `now_ns`,
/// so the gap is not followed by a burst of captures catching up.
fn nextSlot(now_ns: i128) i128 {
    const last = last_request_ns orelse return now_ns;
    const elapsed = now_ns - last;
    if (elapsed < 0 or elapsed >= 2 * min_capture_interval_ns) return now_ns;
    return last + min_capture_interval_ns;
}

/// True when enough time has passed since the last capture request. A failed
/// clock read (`monotonicNs` returns 0) or a clock that went backwards allows
/// a capture rather than stopping the preview: with a clock stuck at 0 every
/// frame would otherwise see `elapsed == 0` and the preview would freeze on
/// its first frame. Such a clock loses the throttle, not the preview.
fn throttleAllows(now_ns: i128) bool {
    if (now_ns <= 0) return true;
    const last = last_request_ns orelse return true;
    const elapsed = now_ns - last;
    return elapsed < 0 or elapsed >= min_capture_interval_ns;
}

/// Resize `front`, `back`, `raw_in` and `raw_work` to `w * h * 4`, and start
/// the conversion worker if it is not running. False (all buffers left empty)
/// on allocation failure.
fn resizeBuffers(w: u32, h: u32) bool {
    const needed: usize = @as(usize, w) * @as(usize, h) * 4;
    {
        lockIdle();
        defer shared_lock.unlock();
        freeBuffersLocked();
        var bufs: [4][]u8 = undefined;
        var n: usize = 0;
        while (n < bufs.len) : (n += 1) {
            bufs[n] = allocator.alloc(u8, needed) catch {
                for (bufs[0..n]) |b| allocator.free(b);
                return false;
            };
        }
        front = bufs[0];
        back = bufs[1];
        raw_in = bufs[2];
        raw_work = bufs[3];
        back_w = w;
        back_h = h;
    }
    startWorker();
    return true;
}

/// Take `shared_lock` once neither the render thread nor the worker is
/// copying or converting, so the buffers can be freed or replaced. The wait is
/// bounded by one copy or conversion, and only happens on a resize or at
/// teardown.
fn lockIdle() void {
    shared_lock.lock();
    while (render_busy or worker_busy) {
        shared_lock.unlock();
        std.atomic.spinLoopHint();
        shared_lock.lock();
    }
}

fn freeBuffersLocked() void {
    for ([_]*[]u8{ &front, &back, &raw_in, &raw_work }) |buf| {
        if (buf.len != 0) allocator.free(buf.*);
        buf.* = &.{};
    }
    back_w = 0;
    back_h = 0;
    back_ready = false;
    raw_full = false;
}

/// The futex the worker sleeps on. Any `Io` reaches the same OS futex; the
/// render thread and the worker have none of their own, so this uses the
/// process-wide one.
fn futexIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}

fn startWorker() void {
    if (comptime !worker_supported) return;
    if (worker != null or inline_conversion) return;
    worker_quit.store(false, .release);
    worker = std.Thread.spawn(.{}, workerMain, .{}) catch null;
}

fn stopWorker() void {
    if (comptime !worker_supported) return;
    const t = worker orelse return;
    worker_quit.store(true, .release);
    wakeWorker();
    t.join();
    worker = null;
}

fn wakeWorker() void {
    if (comptime !worker_supported) return;
    _ = work_seq.fetchAdd(1, .release);
    futexIo().futexWake(u32, &work_seq.raw, 1);
}

fn workerMain() void {
    while (true) {
        const seen = work_seq.load(.acquire);
        if (worker_quit.load(.acquire)) return;
        if (convertPending()) continue;
        futexIo().futexWaitUncancelable(u32, &work_seq.raw, seen);
    }
}

/// Convert the pending raw capture, if there is one, and make it the newest
/// publishable frame. Runs on the worker, or on the main thread when there is
/// no worker. True when it took a capture.
///
/// The conversion happens in place in `raw_work`; `back` is only swapped,
/// under the lock, once the new frame is complete. A finished but unpublished
/// frame therefore stays in `back` (and publishable) for the whole conversion,
/// and is replaced only by a newer finished one.
fn convertPending() bool {
    shared_lock.lock();
    if (!raw_full or worker_busy) {
        shared_lock.unlock();
        return false;
    }
    std.mem.swap([]u8, &raw_in, &raw_work);
    raw_full = false;
    const order = raw_order;
    const yflip = raw_yflip;
    const w = back_w;
    const h = back_h;
    const buf = raw_work;
    worker_busy = true;
    shared_lock.unlock();

    const ok = toRgbaInPlace(buf, w, h, order, yflip);

    shared_lock.lock();
    defer shared_lock.unlock();
    worker_busy = false;
    if (ok) {
        std.mem.swap([]u8, &raw_work, &back);
        back_ready = true;
    }
    return true;
}

/// Consumed by `window.endFrame`: true when this frame should queue a
/// preview capture (`requestScreenShot(backbuffer, capture_path)`).
pub fn takeCaptureRequest() bool {
    const wanted = capture_wanted;
    capture_wanted = false;
    return wanted;
}

/// Render-thread side: take a fulfilled preview capture. It only COPIES the
/// rows into `raw_in`, dropping any pitch padding, and leaves the channel
/// order and row direction for the worker (labelle-bgfx#300). A capture whose
/// size no longer matches the negotiated stream (a resize in flight) is
/// dropped. One that arrives while the worker has not yet taken the previous
/// one REPLACES it: with the async readback, one bgfx poll can deliver two
/// captures back to back, and the preview wants the newest frame, not every
/// frame. A capture the worker is already converting is never touched.
pub fn onCapture(
    width: u32,
    height: u32,
    pitch: u32,
    order: ChannelOrder,
    data: []const u8,
    yflip: bool,
) void {
    shared_lock.lock();
    if (raw_in.len == 0 or width != back_w or height != back_h) {
        shared_lock.unlock();
        return;
    }
    // A pending, not yet taken capture goes back to the render thread: with
    // `raw_full` clear the worker cannot take `raw_in` while it is rewritten.
    const replaced = raw_full;
    raw_full = false;
    render_busy = true;
    const dst = raw_in;
    shared_lock.unlock();

    const ok = packRows(dst, data, width, height, pitch);

    shared_lock.lock();
    render_busy = false;
    if (ok) {
        raw_full = true;
        raw_order = order;
        raw_yflip = yflip;
    } else if (replaced) {
        // packRows leaves `dst` untouched on failure: keep the pending one.
        raw_full = true;
    }
    shared_lock.unlock();
    if (ok) wakeWorker();
}

/// Copy `height` rows of `width * 4` bytes from `src` (rows `pitch` bytes
/// apart) into `dst`, tightly packed and in the same order. A plain row copy:
/// the only work the capture callback does. False, leaving `dst` untouched,
/// when the sizes don't add up.
pub fn packRows(dst: []u8, src: []const u8, width: u32, height: u32, pitch: u32) bool {
    const row_bytes: usize = @as(usize, width) * 4;
    if (width == 0 or height == 0) return false;
    if (dst.len != row_bytes * height) return false;
    if (pitch < row_bytes) return false;
    if (src.len < @as(usize, pitch) * (height - 1) + row_bytes) return false;
    if (pitch == row_bytes) {
        @memcpy(dst, src[0..dst.len]);
        return true;
    }
    var y: usize = 0;
    while (y < height) : (y += 1) {
        @memcpy(dst[y * row_bytes ..][0..row_bytes], src[y * pitch ..][0..row_bytes]);
    }
    return true;
}

/// True the first time it is called: the screenshot callback logs an
/// unsupported capture format (RGB10A2, RGBA16F, ...) once instead of
/// dropping every frame without a word (labelle-bgfx#291).
pub fn noteUnsupportedFormat() bool {
    return !unsupported_reported.swap(true, .monotonic);
}

/// Tear down: free the buffers and close the engine stream. Safe to call when
/// nothing was ever attached or started.
pub fn deinit() void {
    stopWorker();
    lockIdle();
    if (vt != null) freeBuffersLocked();
    shared_lock.unlock();
    if (vt) |v| {
        if (use_iosurface) v.endFrameStreamIOSurface(v.ctx) else v.endFrameStream(v.ctx);
    }
    vt = null;
    stream_w = 0;
    stream_h = 0;
    capture_wanted = false;
    last_request_ns = null;
    unsupported_reported.store(false, .monotonic);
}

// ── Tests ──────────────────────────────────────────────────────────────
const testing = std.testing;

/// The tests' clock: each `tick` is one frame a full throttle interval after
/// the previous one, so the throttle never hides a capture the test expects.
var test_clock_ns: i128 = 0;
fn tick(width: i32, height: i32) void {
    test_clock_ns += min_capture_interval_ns;
    frame(width, height, test_clock_ns);
}

test "toRgbaInPlace leaves RGBA top-down untouched" {
    var buf = [_]u8{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 };
    try testing.expect(toRgbaInPlace(&buf, 2, 2, .rgba, false));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }, &buf);
}

test "toRgbaInPlace swaps R and B for BGRA sources" {
    var buf = [_]u8{ 30, 20, 10, 40 }; // B G R A
    try testing.expect(toRgbaInPlace(&buf, 1, 1, .bgra, false));
    try testing.expectEqualSlices(u8, &.{ 10, 20, 30, 40 }, &buf);
}

test "toRgbaInPlace flips bottom-up sources, odd and even heights" {
    var even = [_]u8{ 1, 1, 1, 1, 2, 2, 2, 2 }; // bottom row first
    try testing.expect(toRgbaInPlace(&even, 1, 2, .rgba, true));
    try testing.expectEqualSlices(u8, &.{ 2, 2, 2, 2, 1, 1, 1, 1 }, &even);

    var odd = [_]u8{ 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3 };
    try testing.expect(toRgbaInPlace(&odd, 1, 3, .rgba, true));
    try testing.expectEqualSlices(u8, &.{ 3, 3, 3, 3, 2, 2, 2, 2, 1, 1, 1, 1 }, &odd);
}

test "toRgbaInPlace flips and swizzles in one pass, middle row included" {
    // 5 pixels per row (one 16-byte block plus a tail), 3 rows, BGRA bottom-up.
    var src: [60]u8 = undefined;
    for (&src, 0..) |*b, i| b.* = @intCast(i);
    var buf = src;
    try testing.expect(toRgbaInPlace(&buf, 5, 3, .bgra, true));
    var y: usize = 0;
    while (y < 3) : (y += 1) {
        const from = src[(2 - y) * 20 ..][0..20];
        var x: usize = 0;
        while (x < 20) : (x += 4) {
            try testing.expectEqualSlices(u8, &.{ from[x + 2], from[x + 1], from[x], from[x + 3] }, buf[y * 20 + x ..][0..4]);
        }
    }
}

test "toRgbaInPlace rejects mismatched sizes" {
    var buf: [16]u8 = @splat(7);
    try testing.expect(!toRgbaInPlace(buf[0..12], 2, 2, .bgra, true)); // too small
    try testing.expect(!toRgbaInPlace(&buf, 0, 0, .rgba, false)); // empty
    try testing.expectEqualSlices(u8, &@as([16]u8, @splat(7)), &buf);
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
    tick(4, 2);
    try testing.expect(!takeCaptureRequest());
    deinit();
}

test "the stream is offered at the backbuffer size and captures wait for accept" {
    var fake: FakePreview = .{};
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.begins);
    try testing.expectEqual(@as(u32, 2), fake.begin_w);
    try testing.expectEqual(@as(u32, 1), fake.begin_h);
    // Not accepted yet: no readback is requested.
    try testing.expect(!takeCaptureRequest());

    fake.accepted = true;
    tick(2, 1);
    // Same size: no second offer.
    try testing.expectEqual(@as(u32, 1), fake.begins);
    try testing.expect(takeCaptureRequest());
    // Consumed once.
    try testing.expect(!takeCaptureRequest());
}

test "a capture is converted off the callback and published on the next frame" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(2, 1);
    try testing.expect(takeCaptureRequest());
    try testing.expectEqual(@as(u32, 0), fake.published);

    // bgfx fulfils it: a BGRA, bottom-up 2x1 capture (one row, so the flip is moot).
    onCapture(2, 1, 8, .bgra, &.{ 3, 2, 1, 4, 30, 20, 10, 40 }, true);
    tick(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 10, 20, 30, 40 }, fake.last[0..fake.last_len]);

    // Nothing new captured: nothing new published.
    tick(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
}

test "a resize re-offers the stream and drops captures of the old size" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(1, 1);
    tick(2, 1); // resized before the 1x1 capture landed
    try testing.expectEqual(@as(u32, 2), fake.begins);
    onCapture(1, 1, 4, .rgba, &.{ 9, 9, 9, 9 }, false);
    tick(2, 1);
    try testing.expectEqual(@as(u32, 0), fake.published);

    onCapture(2, 1, 8, .rgba, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, false);
    tick(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, fake.last[0..fake.last_len]);
}

test "a capture is not published while the editor has not accepted" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(1, 1);
    onCapture(1, 1, 4, .rgba, &.{ 1, 2, 3, 4 }, false);
    fake.accepted = false; // e.g. the editor asked for a resize
    tick(1, 1);
    try testing.expectEqual(@as(u32, 0), fake.published);
    try testing.expect(!takeCaptureRequest());
}

test "deinit closes the stream once and leaves nothing behind" {
    var fake: FakePreview = .{};
    attach(fake.vtable(), testing.allocator);
    tick(2, 2);
    deinit();
    try testing.expectEqual(@as(u32, 1), fake.ends);
    // A late render-thread capture after teardown is dropped, not written.
    const zeros: [16]u8 = @splat(0);
    onCapture(2, 2, 8, .rgba, &zeros, false);
    // A second deinit is harmless and does not close again.
    deinit();
    try testing.expectEqual(@as(u32, 1), fake.ends);
}

test "captures are throttled to max_captures_per_second, whatever the frame rate (#291)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    // A 240 Hz game over one second asks for about 30 captures, not 240.
    const frame_ns: i128 = std.time.ns_per_s / 240;
    var now: i128 = 1_000 * std.time.ns_per_s;
    var requests: u32 = 0;
    var i: u32 = 0;
    while (i < 240) : (i += 1) {
        frame(4, 4, now);
        if (takeCaptureRequest()) requests += 1;
        now += frame_ns;
    }
    try testing.expect(requests >= max_captures_per_second - 1 and requests <= max_captures_per_second + 1);

    // After a pause, one capture, not a burst catching up.
    now += 5 * std.time.ns_per_s;
    var burst: u32 = 0;
    i = 0;
    while (i < 4) : (i += 1) {
        frame(4, 4, now);
        if (takeCaptureRequest()) burst += 1;
        now += frame_ns;
    }
    try testing.expectEqual(@as(u32, 1), burst);

    // A game slower than the cap captures every frame.
    var slow: u32 = 0;
    i = 0;
    while (i < 10) : (i += 1) {
        now += std.time.ns_per_s / 20;
        frame(4, 4, now);
        if (takeCaptureRequest()) slow += 1;
    }
    try testing.expectEqual(@as(u32, 10), slow);
}

test "a resize asks for a capture at once, and a clock that goes back does not stop the preview (#291)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    frame(2, 2, 5_000);
    try testing.expect(takeCaptureRequest());
    frame(2, 2, 5_001); // within the interval
    try testing.expect(!takeCaptureRequest());
    frame(3, 2, 5_002); // resized: the throttle restarts
    try testing.expect(takeCaptureRequest());
    frame(3, 2, 0); // clock read failed (0): still captures
    try testing.expect(takeCaptureRequest());
}

test "a clock stuck at 0 does not freeze the preview on its first frame (#291)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    var i: u32 = 0;
    while (i < 5) : (i += 1) {
        frame(2, 2, 0); // monotonicNs() failed on every frame
        try testing.expect(takeCaptureRequest());
    }
}

test "deinit re-arms the unsupported-format warning (#291)" {
    unsupported_reported.store(false, .monotonic);
    try testing.expect(noteUnsupportedFormat());
    deinit();
    try testing.expect(noteUnsupportedFormat());
    deinit();
}

test "onCapture only copies the rows; the conversion runs off the callback (#300)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(2, 1);
    const back_before = back.ptr;
    // A BGRA capture with 4 bytes of pitch padding.
    onCapture(2, 1, 12, .bgra, &.{ 3, 2, 1, 4, 30, 20, 10, 40, 0xEE, 0xEE, 0xEE, 0xEE }, false);
    // The callback packed the row but did not convert it, nor touch `back`.
    try testing.expect(raw_full);
    try testing.expect(!back_ready);
    try testing.expect(!render_busy);
    try testing.expectEqual(back_before, back.ptr);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4, 30, 20, 10, 40 }, raw_in);

    // The consumer side converts it: same RGBA bytes as before #300.
    tick(2, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 10, 20, 30, 40 }, fake.last[0..fake.last_len]);
}

test "a short source is dropped in the callback and the last frame stays (#291)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(1, 1);
    onCapture(1, 1, 4, .rgba, &.{ 1, 2, 3, 4 }, false);
    tick(1, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);

    onCapture(1, 1, 4, .rgba, &.{ 9, 9 }, false);
    try testing.expect(!raw_full);
    tick(1, 1);
    // Nothing new to publish; the last frame is what the editor still has.
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4 }, fake.last[0..fake.last_len]);
}

test "a capture that arrives before the previous one was taken replaces it (#300)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(1, 1);
    onCapture(1, 1, 4, .rgba, &.{ 1, 1, 1, 1 }, false);
    // Nobody took the first yet (the async readback can deliver two in one
    // poll): the newest frame wins.
    onCapture(1, 1, 4, .rgba, &.{ 2, 2, 2, 2 }, false);
    tick(1, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 2, 2, 2, 2 }, fake.last[0..fake.last_len]);
}

test "a short source does not discard a pending capture (#300)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(1, 1);
    onCapture(1, 1, 4, .rgba, &.{ 1, 1, 1, 1 }, false);
    onCapture(1, 1, 4, .rgba, &.{ 9, 9 }, false); // rejected by packRows
    try testing.expect(raw_full);
    tick(1, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1 }, fake.last[0..fake.last_len]);
}

test "the worker thread converts a capture and stops at deinit (#300)" {
    inline_conversion = false;
    defer inline_conversion = true;
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(2, 2);
    try testing.expect(worker != null);
    // BGRA, bottom-up: the worker must swizzle AND flip.
    onCapture(2, 2, 8, .bgra, &.{
        3, 2, 1, 4, 30, 20, 10, 40, // bottom row
        7, 6, 5, 8, 70, 60, 50, 80, // top row
    }, true);

    // Wait (bounded by a deadline) for the worker to finish the conversion.
    const deadline = testDeadline();
    while (nowNs() < deadline) {
        shared_lock.lock();
        const done = back_ready;
        shared_lock.unlock();
        if (done) break;
        std.atomic.spinLoopHint();
    }
    tick(2, 2);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{
        5, 6, 7, 8, 50, 60, 70, 80,
        1, 2, 3, 4, 10, 20, 30, 40,
    }, fake.last[0..fake.last_len]);

    deinit();
    try testing.expect(worker == null);
}

test "packRows drops pitch padding and rejects mismatched sizes (#300)" {
    const src = [_]u8{ 1, 2, 3, 4, 0xEE, 0xEE, 5, 6, 7, 8, 0xEE, 0xEE };
    var dst: [8]u8 = undefined;
    try testing.expect(packRows(&dst, &src, 1, 2, 6));
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 5, 6, 7, 8 }, &dst);
    try testing.expect(packRows(&dst, src[0..8], 2, 1, 8)); // no padding: one copy
    try testing.expect(!packRows(dst[0..4], &src, 1, 2, 6)); // dst too small
    try testing.expect(!packRows(&dst, &src, 1, 2, 3)); // pitch < row
    try testing.expect(!packRows(&dst, src[0..6], 1, 2, 6)); // src too short
}

test "the vectorised BGRA swizzle matches the per-pixel one, tail included (#300)" {
    var src: [20]u8 = undefined; // 5 pixels: one 16-byte block plus a 1-pixel tail
    for (&src, 0..) |*b, i| b.* = @intCast(i);
    var buf = src;
    try testing.expect(toRgbaInPlace(&buf, 5, 1, .bgra, false));
    var i: usize = 0;
    while (i < 20) : (i += 4) {
        try testing.expectEqualSlices(u8, &.{ src[i + 2], src[i + 1], src[i], src[i + 3] }, buf[i..][0..4]);
    }
}

test "a finished frame stays publishable while the next one converts (#300 review)" {
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(1, 1);
    onCapture(1, 1, 4, .rgba, &.{ 1, 1, 1, 1 }, false);
    try testing.expect(convertPending()); // frame A is finished in `back`

    // The worker takes capture B and is mid-conversion when the main thread
    // polls. A must still be published, not lost to B or skipped.
    onCapture(1, 1, 4, .rgba, &.{ 2, 2, 2, 2 }, false);
    shared_lock.lock();
    std.mem.swap([]u8, &raw_in, &raw_work);
    raw_full = false;
    worker_busy = true;
    shared_lock.unlock();
    tick(1, 1);
    try testing.expectEqual(@as(u32, 1), fake.published);
    try testing.expectEqualSlices(u8, &.{ 1, 1, 1, 1 }, fake.last[0..fake.last_len]);
    shared_lock.lock();
    worker_busy = false;
    shared_lock.unlock();
}

/// Monotonic now, in nanoseconds, for the test waits.
fn nowNs() i96 {
    return std.Io.Clock.awake.now(futexIo()).toNanoseconds();
}

/// How long a test waits for the worker before it gives up and lets the
/// following assertions fail: a monotonic-clock deadline, so the bound does
/// not depend on how fast the machine spins.
fn testDeadline() i96 {
    return nowNs() + 5 * std.time.ns_per_s;
}

/// Wait (bounded by a deadline) until the worker has nothing pending or in
/// flight.
fn waitWorkerIdle() void {
    const deadline = testDeadline();
    while (nowNs() < deadline) {
        shared_lock.lock();
        const idle = !raw_full and !worker_busy;
        shared_lock.unlock();
        if (idle) return;
        std.atomic.spinLoopHint();
    }
}

test "a capture on every frame is published every frame with the real worker (#300 review)" {
    inline_conversion = false;
    defer inline_conversion = true;
    var fake: FakePreview = .{ .accepted = true };
    attach(fake.vtable(), testing.allocator);
    defer deinit();

    tick(2, 2);
    try testing.expect(worker != null);
    const frames: u8 = 40;
    var n: u8 = 1;
    while (n <= frames) : (n += 1) {
        onCapture(2, 2, 8, .bgra, &@as([16]u8, @splat(n)), true);
        waitWorkerIdle();
        tick(2, 2);
        try testing.expectEqual(@as(u32, n), fake.published);
        try testing.expectEqualSlices(u8, &@as([16]u8, @splat(n)), fake.last[0..fake.last_len]);
    }
}

test "noteUnsupportedFormat is true once (#291)" {
    unsupported_reported.store(false, .monotonic);
    try testing.expect(noteUnsupportedFormat());
    try testing.expect(!noteUnsupportedFormat());
    try testing.expect(!noteUnsupportedFormat());
}
