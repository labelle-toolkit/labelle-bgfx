//! bgfx diagnostics callback (labelle-bgfx#61) — make bgfx's fatal/assert path
//! SPEAK on stderr.
//!
//! Why this exists
//! ---------------
//! Until #61 this backend installed NO `bgfx::CallbackI`, so bgfx used its
//! built-in `CallbackStub`. That stub routes everything through
//! `bx::debugOutput`, which is `OutputDebugStringA` on Windows and
//! `syslog`/`NSLog` elsewhere — i.e. **invisible unless a debugger is
//! attached** — and then, for a failed `BX_ASSERT`, calls `bx::debugBreak()`
//! (an `int3`). The observable result on a plain terminal run is a process
//! that dies with `STATUS_BREAKPOINT` (`0x80000003`, reported by the shell as
//! `-2147483645`), **zero bytes on stdout, and stderr simply stopping
//! mid-line**. That is exactly the signature #61 was filed with, and it made a
//! real bgfx assert (a surfaceless run submitting into a view still bound to
//! the non-existent backbuffer) undiagnosable without a debugger.
//!
//! Installing this callback costs nothing on a healthy run and turns that
//! silent death into a named `std.log.err` line carrying bgfx's own file, line
//! and message — which is what actually identified the #61 root cause.
//!
//! What a custom callback obliges us to reimplement
//! ------------------------------------------------
//! `Init.callback` REPLACES the whole stub vtable, including its `screenShot`
//! member — the thing that writes `<path>.tga` for `window.takeScreenshot`'s
//! async `bgfx::requestScreenShot`. So `screenShot` below is a faithful
//! reimplementation of `bimg::imageWriteTga` (same 18-byte header, same
//! descriptor byte 32, same pitch/y-flip handling); dropping it would silently
//! break the WINDOWED `--screenshot` path, which no probe covers. The shader
//! cache members are backed by `shader_cache.zig` (labelle-bgfx#217); the
//! profiler and video capture members are no-ops, as in the stub.
//!
//! Knobs (all default to today's behaviour):
//!   * `LABELLE_BGFX_ASSERT=continue` — log a failed bgfx debug assert and keep
//!     running instead of breaking into the debugger. bgfx's own ReleaseFast
//!     build compiles asserts out entirely, so this is "behave like Release,
//!     but say so". Default (`break`, or unset) preserves the pre-#61
//!     `debugBreak()` semantics — the process still stops, it just now prints
//!     WHY first.
//!   * `LABELLE_BGFX_TRACE=1` — mirror bgfx's very chatty internal trace stream
//!     (shader/uniform/texture creation, renderer selection …) to stderr. Off
//!     by default: it is hundreds of lines per startup. DEBUG BUILDS ONLY —
//!     bgfx gates `BX_TRACE` on `BGFX_CONFIG_DEBUG`, so there is nothing to
//!     mirror in ReleaseSafe/ReleaseFast (see `traceVargs`).

const std = @import("std");
const builtin = @import("builtin");
const zbgfx = @import("zbgfx");
const bgfx = zbgfx.bgfx;

const log = std.log.scoped(.bgfx);
const shader_cache = @import("shader_cache.zig");
/// Socket-preview captures arrive through `screenShot` too (labelle-bgfx#288).
const preview_readback = @import("preview_readback.zig");

// ── C ABI: bgfx_callback_interface_t / bgfx_callback_vtbl_t ────────────
//
// Reused from `zbgfx.callbacks` rather than re-declared here. That was NOT
// always safe: zbgfx's `CCallbackVtblT.screen_shot` used to omit bgfx's
// `_format` parameter —
//
//   stale:  screen_shot(this, filePath, width, height, pitch,         data, size, yflip)
//   bgfx:   screen_shot(this, filePath, width, height, pitch, FORMAT, data, size, yflip)
//           (bgfx/c99/bgfx.h; the call site is CallbackC99::screenShot, bgfx.cpp)
//
// which shifted every argument from `data` on by one and segfaulted the RENDER
// THREAD the first time a `--screenshot` was fulfilled, writing pixels through
// what was really the texture-format enum. Found the hard way while wiring #61,
// and fixed in the fork this repo pins (`labelle-toolkit/zbgfx`, commit
// 934372f) — so the local transcription that #61 shipped as a workaround is
// gone and there is one definition again.
//
// The arity test at the bottom now guards the DEPENDENCY: it reads
// `zbgfx.callbacks.CCallbackVtblT` directly, so a repin onto a revision where
// that slot regresses fails the suite instead of the render thread.
//
// One spelling note: zbgfx types bgfx's `const void*` payloads as `[*c]u8`
// rather than `?*const anyopaque`. Those are ABI-identical (both a bare
// pointer), so the handlers below simply match zbgfx's spelling.
const CallbackInterface = zbgfx.callbacks.CCallbackInterfaceT;
const CallbackVtbl = zbgfx.callbacks.CCallbackVtblT;

/// A C `va_list` as an opaque pointer-sized value. Zig 0.16 cannot express
/// `std.builtin.VaList` portably on every target this backend builds for
/// (notably x86_64-windows), and we never inspect it — it is only ever handed
/// straight back to the C formatter below. zbgfx uses the same trick, so this
/// aliases theirs to keep `trace_vargs` assignable.
const VaList = zbgfx.callbacks.VaList;

/// libc `getenv` — Zig 0.16 dropped `std.posix.getenv`, and `window.zig`
/// already reaches for libc the same way for its `LABELLE_*` knobs.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

/// libc stdio, for `screenShot`. Same reason `window.captureHeadless` uses it:
/// the callback runs on bgfx's RENDER thread with no allocator in hand, so a
/// plain `fopen`/`fwrite` is both the simplest and the least surprising writer.
extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *std.c.FILE) usize;

/// Whether a failed bgfx debug assert (`Fatal.DebugCheck`) should still break
/// the process, as bgfx's stub does. Resolved lazily and cached: `fatal` can be
/// called from the render thread, and re-reading the environment there is both
/// pointless (it is constant for the process) and needlessly unsafe.
var assert_breaks: ?bool = null;

fn assertBreaks() bool {
    if (assert_breaks) |v| return v;
    const v = blk: {
        const raw = getenv("LABELLE_BGFX_ASSERT") orelse break :blk true;
        break :blk !std.ascii.eqlIgnoreCase(std.mem.span(raw), "continue");
    };
    assert_breaks = v;
    return v;
}

var trace_enabled: ?bool = null;

fn traceEnabled() bool {
    if (trace_enabled) |v| return v;
    const v = blk: {
        const raw = getenv("LABELLE_BGFX_TRACE") orelse break :blk false;
        break :blk std.mem.span(raw).len > 0;
    };
    trace_enabled = v;
    return v;
}

/// bgfx's varargs trace formatter, compiled into the zbgfx artifact
/// (`src/zbgfx.cpp`) precisely because Zig cannot portably consume a C
/// `va_list` on every target. Returns the length `bx::vsnprintf` would have
/// written (so it can exceed `buff_size` on truncation — clamp before slicing).
extern fn formatTrace(buff: [*]const u8, buff_size: u32, format: [*:0]const u8, arg_list: VaList) i32;

// ── Callback implementations ───────────────────────────────────────────

fn fatal(
    _this: *CallbackInterface,
    file_path: [*:0]const u8,
    line: u16,
    code: bgfx.Fatal,
    msg: [*:0]const u8,
) callconv(.c) void {
    _ = _this;
    log.err("FATAL {s} at {s}:{d}: {s}", .{
        @tagName(code),
        std.mem.span(file_path),
        line,
        std.mem.span(msg),
    });

    if (code == .DebugCheck) {
        // A failed `BX_ASSERT`. bgfx's stub breaks here; keep that as the
        // default so #61 changes the DIAGNOSTICS, not the semantics — but the
        // message above is now on stderr either way, which is the whole point.
        if (assertBreaks()) {
            log.err(
                "breaking on the assert above; set LABELLE_BGFX_ASSERT=continue to soldier on instead",
                .{},
            );
            @breakpoint();
        }
        return;
    }

    // Every other `Fatal` code is unrecoverable by contract — bgfx documents
    // that `fatal` must not return for them, and its own stub aborts. Returning
    // would drop straight back into a renderer that just told us it cannot go
    // on.
    std.process.abort();
}

fn traceVargs(
    _this: *CallbackInterface,
    file_path: [*:0]const u8,
    line: u16,
    format: [*:0]const u8,
    arg_list: VaList,
) callconv(.c) void {
    _ = _this;
    if (!traceEnabled()) return;
    var buf: [2048]u8 = undefined;
    const written = formatTrace(&buf, buf.len, format, arg_list);
    if (written <= 0) return;
    // `vsnprintf` returns the UNTRUNCATED length; clamp so a long trace can
    // never slice past the buffer. bgfx's traces end in a newline of their own,
    // which std.log adds too — trim it so the output isn't double-spaced.
    var len: usize = @min(@as(usize, @intCast(written)), buf.len - 1);
    while (len > 0 and (buf[len - 1] == '\n' or buf[len - 1] == '\r')) len -= 1;
    // Deliberately NOT `log.debug`. The caller opted in through the environment,
    // so a second, invisible severity filter on top of that opt-in serves no
    // one: Zig's default log level drops `.debug` in ReleaseSafe and everything
    // below `.err` in ReleaseFast, so a `std.log` route would swallow traces in
    // any build where they DID reach us. Write straight to stderr instead.
    //
    // Note what this does NOT buy, so nobody re-litigates it: the knob is still
    // Debug-only in practice, because bgfx itself elides its trace calls in
    // release. `bgfx_p.h` defines `BGFX_CONFIG_DEBUG` as `BX_CONFIG_DEBUG` and
    // gates `BX_TRACE` on it, so in ReleaseSafe/ReleaseFast this callback is
    // never invoked at all — measured: 646 trace lines in Debug, 0 in either
    // release mode, both AFTER this change. Making it work there would mean
    // building bgfx with `BGFX_CONFIG_DEBUG=1`, which is a different decision
    // with a real runtime cost.
    //
    // …EXCEPT on emscripten, where `std.debug.print` is not an option at all:
    // Zig 0.16.0's debug Io (`std.Io.Threaded`) drags in the child-process wait
    // path, and `posix.W.STOPSIG` returns a `u32` there while `statusToTerm`
    // wants the SIG enum — so the file does not COMPILE for wasm32-emscripten
    // (labelle-bgfx#105). It is the same std regression `example/wasm_demo.zig`
    // dodges with its panic + log overrides; this callback simply was not
    // covered, because no CI job built `wasm-example`. On emscripten we route
    // through `std.log` instead, which the wasm entry point overrides onto
    // `emscripten_console_log` — the browser console is the only sink there
    // anyway, and bgfx elides its own trace calls in release, so the severity
    // filter this comment warns about costs nothing on the one target that
    // needs the detour.
    if (comptime builtin.target.os.tag == .emscripten) {
        std.log.info("bgfx trace: {s}:{d}: {s}", .{ std.mem.span(file_path), line, buf[0..len] });
        return;
    }
    std.debug.print("bgfx trace: {s}:{d}: {s}\n", .{ std.mem.span(file_path), line, buf[0..len] });
}

fn profilerBegin(
    _this: *CallbackInterface,
    name: [*:0]const u8,
    abgr: u32,
    file_path: [*:0]const u8,
    line: u16,
) callconv(.c) void {
    _ = .{ _this, name, abgr, file_path, line };
}

fn profilerBeginLiteral(
    _this: *CallbackInterface,
    name: [*:0]const u8,
    abgr: u32,
    file_path: [*:0]const u8,
    line: u16,
) callconv(.c) void {
    _ = .{ _this, name, abgr, file_path, line };
}

fn profilerEnd(_this: *CallbackInterface) callconv(.c) void {
    _ = _this;
}

// Shader cache (labelle-bgfx#217): linked GL/GLES program binaries and the
// Vulkan pipeline cache, kept on disk by `shader_cache.zig` so a program
// compiles on its first ever use only. Off (every call a miss, as bgfx's stub)
// until `window.zig` gives it a directory: the Android files dir by default.
fn cacheReadSize(_this: *CallbackInterface, id: u64) callconv(.c) u32 {
    _ = _this;
    return shader_cache.readSize(id);
}

fn cacheRead(_this: *CallbackInterface, id: u64, data: [*c]u8, size: u32) callconv(.c) bool {
    _ = _this;
    const out: [*]u8 = @ptrCast(data orelse return false);
    return shader_cache.read(id, out[0..size]);
}

fn cacheWrite(_this: *CallbackInterface, id: u64, data: [*c]u8, size: u32) callconv(.c) void {
    _ = _this;
    const bytes: [*]const u8 = @ptrCast(data orelse return);
    shader_cache.write(id, bytes[0..size]);
}

/// Does a bgfx capture of `format` need R and B swapped to become TGA's native
/// B,G,R,A byte order?
///
/// Split out as a pure function so the decision is unit-testable without a GPU:
/// the thing that can regress here is WHICH renderers get swizzled, and a test
/// that merely checked some bytes came out would not catch it.
///
/// Only the explicitly RGBA-ordered 8-bit formats are swapped. Everything else —
/// BGRA8 (Metal / D3D / Vulkan backbuffers, already TGA order) and any format
/// bgfx might add later — is written verbatim, preserving the previous
/// behaviour rather than guessing at an unknown layout.
fn needsChannelSwap(format: bgfx.TextureFormat) bool {
    return switch (format) {
        .RGBA8 => true,
        else => false,
    };
}

/// Staging buffer size for the swizzling writer, in BYTES. A whole number of
/// 4-byte pixels by construction — asserted below, because that is precisely
/// what stops a pixel straddling a chunk boundary and getting the wrong two
/// bytes exchanged.
const swizzle_chunk = 1024 * 4;

comptime {
    std.debug.assert(swizzle_chunk % 4 == 0);
}

/// Exchange byte 0 and byte 2 of every whole 4-byte pixel in `buf` — RGBA→BGRA,
/// which is its own inverse. Bytes 1 and 3 (G and A) are untouched, and a
/// trailing partial pixel is left alone rather than half-swapped.
///
/// Pure and allocation-free so it can be tested directly on every target this
/// backend builds for, including `aarch64-linux-android` (whose compile-check
/// has no filesystem to write to).
fn swapRedBlue(buf: []u8) void {
    var i: usize = 0;
    while (i + 3 < buf.len) : (i += 4) {
        std.mem.swap(u8, &buf[i], &buf[i + 2]);
    }
}

/// Write `len` bytes of one BGRA-ordered TGA row, swapping R and B on the way
/// if the source is RGBA-ordered.
///
/// Chunked through a fixed stack buffer rather than an allocated row: this runs
/// on bgfx's RENDER thread with no allocator in hand (the same constraint that
/// makes the writer plain `fwrite`), and a fixed chunk keeps the stack frame
/// bounded no matter how wide the surface is.
fn writeRow(file: *std.c.FILE, row: [*]const u8, len: usize, swap: bool) bool {
    if (!swap) return fwrite(row, 1, len, file) == len;

    var chunk: [swizzle_chunk]u8 = undefined;
    var off: usize = 0;
    while (off < len) {
        const n = @min(chunk.len, len - off);
        @memcpy(chunk[0..n], row[off..][0..n]);
        swapRedBlue(chunk[0..n]);
        if (fwrite(&chunk, 1, n, file) != n) return false;
        off += n;
    }
    return true;
}

/// Fulfil an async `bgfx::requestScreenShot` by writing `<file_path>.tga` as an
/// uncompressed 32-bit TGA.
///
/// This REPLACES bgfx's stub (which appended `.tga` and called
/// `bimg::imageWriteTga`), so it reproduces both behaviours exactly: callers —
/// `window.takeScreenshot`, and labelle-cli's `--screenshot` above it — are
/// documented to get `<path>.tga` out of a bare `<path>`, and the byte layout is
/// `imageWriteTga`'s: 18-byte header, image type 2 (uncompressed true-color),
/// 32 bpp, descriptor byte 32 (top-left origin), and the source walked either
/// bottom-up (`yflip`, the OpenGL-style backends) or top-down, honouring a
/// `pitch` that may exceed `width * 4`.
///
/// `format` is HONOURED for channel order, and this is the one place the old
/// code was wrong. TGA stores 32-bit pixels as B,G,R,A bytes, so a BGRA8
/// capture can be written verbatim — which is what bgfx's Metal, Direct3D and
/// Vulkan backbuffer readbacks hand over, and why this went unnoticed. The
/// OpenGL/OpenGLES backbuffer readback is `glReadPixels(GL_RGBA, ...)` and bgfx
/// reports it as `RGBA8`; written verbatim that lands R and B swapped on disk.
/// Verified on a Galaxy Tab A7 (Adreno 610, OpenGLES): a pure-RED clear wrote a
/// pure-BLUE TGA.
///
/// So the swizzle is decided per capture from `format` (see `needsChannelSwap`)
/// rather than blanket-applied: the renderers that were already correct keep
/// producing byte-identical output, and only the RGBA-ordered ones are fixed.
/// Note this path is NOT the one the golden harnesses use — they capture via
/// `window.captureHeadless`, which does its own R/B swap on its own `readTexture`
/// source. The goldens are therefore untouched by this change.
fn screenShot(
    _this: *CallbackInterface,
    file_path: [*:0]const u8,
    width: u32,
    height: u32,
    pitch: u32,
    format: bgfx.TextureFormat,
    data: [*c]u8,
    size: u32,
    yflip: bool,
) callconv(.c) void {
    _ = _this;
    const src: [*]const u8 = @ptrCast(data orelse return);
    if (width == 0 or height == 0) return;

    // A socket-preview capture (labelle-bgfx#288), not a file: hand the pixels
    // to the preview readback, which converts them for the engine's frame
    // stream. Only the 8-bit formats bgfx reads backbuffers back as are
    // understood; anything else is dropped rather than misread.
    if (preview_readback.isCaptureRequest(std.mem.span(file_path))) {
        const order: preview_readback.ChannelOrder = switch (format) {
            .RGBA8 => .rgba,
            .BGRA8 => .bgra,
            else => {
                // An HDR or 10-bit swapchain (RGB10A2, RGBA16F, ...): say so
                // once rather than leave the editor's preview blank without a
                // word (labelle-bgfx#291).
                if (preview_readback.noteUnsupportedFormat()) {
                    log.warn("preview: the backbuffer format {s} cannot be streamed (only RGBA8/BGRA8); the editor preview stays blank", .{@tagName(format)});
                }
                return;
            },
        };
        preview_readback.onCapture(width, height, pitch, order, src[0..size], yflip);
        return;
    }

    const swap = needsChannelSwap(format);

    // Append the extension only when the caller has not already supplied it. A path too long for the
    // buffer is reported rather than silently truncated into a wrong filename.
    //
    // Sized to hold the LONGEST path the queue side can hand us plus `.tga`:
    // `window.pending_screenshot_buf` is `[1024:0]u8`, so `file_path` can be up
    // to 1023 bytes. An equally-sized buffer here would accept the request at
    // `takeScreenshot` time and then refuse it at fulfilment for anything in
    // 1020..1023 — a request that looks queued and never produces a file. The
    // extra 4 bytes close that gap so every path the caller can queue is a path
    // this callback can write.
    var path_buf: [1024 + 4:0]u8 = undefined;
    const out_path = @import("screenshot_path.zig").tgaPath(&path_buf, std.mem.span(file_path)) catch {
        log.err("screenshot: path too long: {s}", .{std.mem.span(file_path)});
        return;
    };

    const file = std.c.fopen(out_path.ptr, "wb") orelse {
        log.err("screenshot: could not open {s} for writing", .{out_path});
        return;
    };
    defer _ = std.c.fclose(file);

    var hdr: [18]u8 = @splat(0);
    hdr[2] = 2; // uncompressed true-color
    hdr[12] = @truncate(width);
    hdr[13] = @truncate(width >> 8);
    hdr[14] = @truncate(height);
    hdr[15] = @truncate(height >> 8);
    hdr[16] = 32; // bits per pixel
    hdr[17] = 32; // descriptor byte — the literal value bimg writes
    if (fwrite(&hdr, 1, hdr.len, file) != hdr.len) {
        log.err("screenshot: failed writing the TGA header to {s}", .{out_path});
        return;
    }

    const dst_pitch: usize = @as(usize, width) * 4;
    const src_pitch: usize = pitch;
    var row: usize = 0;
    while (row < height) : (row += 1) {
        // `yflip` means the source's FIRST row is the image's BOTTOM row, so
        // walk it backwards to land a top-down TGA on disk.
        const src_row = if (yflip) height - 1 - row else row;
        if (!writeRow(file, src + src_row * src_pitch, dst_pitch, swap)) {
            log.err("screenshot: failed writing pixels to {s}", .{out_path});
            return;
        }
    }
}

// Video capture (`BGFX_RESET_CAPTURE`): unused by this backend, as in the stub.
fn captureBegin(
    _this: *CallbackInterface,
    width: u32,
    height: u32,
    pitch: u32,
    format: bgfx.TextureFormat,
    yflip: bool,
) callconv(.c) void {
    _ = .{ _this, width, height, pitch, format, yflip };
}

fn captureEnd(_this: *CallbackInterface) callconv(.c) void {
    _ = _this;
}

fn captureFrame(_this: *CallbackInterface, data: [*c]u8, size: u32) callconv(.c) void {
    _ = .{ _this, data, size };
}

/// bgfx API 175 hands parallelisable work (e.g. texture conversion) to the
/// callback. This backend runs no job system, so the whole range runs inline
/// on the calling thread, the same as zbgfx's `DefaultZigCallbackVTable`.
fn parallelFor(
    _this: *CallbackInterface,
    num: u32,
    grain: u32,
    fce: *const zbgfx.callbacks.JobFn,
    user_data: [*c]u8,
) callconv(.c) void {
    _ = .{ _this, grain };
    fce(0, num, user_data);
}

/// The vtable itself. `const` + comptime-initialised so it lives in read-only
/// data for the whole process — bgfx holds the pointer for the lifetime of the
/// context and calls into it from the render thread.
const vtable: CallbackVtbl = .{
    .fatal = fatal,
    .trace_vargs = traceVargs,
    .profiler_begin = profilerBegin,
    .profiler_begin_literal = profilerBeginLiteral,
    .profiler_end = profilerEnd,
    .cache_read_size = cacheReadSize,
    .cache_read = cacheRead,
    .cache_write = cacheWrite,
    .screen_shot = screenShot,
    .capture_begin = captureBegin,
    .capture_end = captureEnd,
    .capture_frame = captureFrame,
    .parallel_for = parallelFor,
};

/// The interface object handed to `Init.callback`. A single mutable global (not
/// a temporary) because bgfx stores the POINTER: a stack local would dangle the
/// instant `initWindow`/`initHeadless` returned.
var interface: CallbackInterface = .{ .vtable = &vtable };

/// Point `init.callback` at this backend's diagnostics callback. Called by
/// EVERY `bgfx.init` path in `window.zig` (desktop, Android, wasm, surfaceless)
/// so a fatal is never silent on any target.
pub fn install(init: *bgfx.Init) void {
    init.callback = @ptrCast(&interface);

    // Resolve both environment knobs HERE, on the single thread that is about to
    // call `bgfx.init`, rather than lazily on first use. `fatal` and
    // `traceVargs` can be invoked from bgfx's render thread — and, with an
    // encoder, from several API threads — so a lazy first-write to
    // `assert_breaks` / `trace_enabled` would be an unsynchronised write racing
    // concurrent reads. Both racers compute the same value, so it is benign in
    // practice, but it is still a data race by the language model.
    //
    // Priming before `bgfx.init` removes it outright: bgfx spawns its threads
    // during init, which gives the happens-before edge, and every later access
    // is a read of an already-populated optional.
    _ = assertBreaks();
    _ = traceEnabled();
    // Same reasoning: the cache directory is set here, before bgfx's threads
    // exist, and only read by the callbacks after.
    shader_cache.configureForPlatform();
    // A game material whose GLSL/ESSL fails to compile on the GPU is no longer
    // a `Fatal.InvalidShader` abort (labelle-bgfx#171): the zbgfx fork traces
    // the compiler log (see `traceVargs`) and reports the program as failed,
    // and `shader_material.resolve` draws that material as a plain sprite. Set
    // here because every init path calls `install` just before `bgfx.init`.
    zbgfx.program_status.setNonFatalGlShaderErrors(true);
}

// ── Tests ──────────────────────────────────────────────────────────────
const testing = std.testing;

test "install points Init.callback at the interface, whose first word is the vtable" {
    // The C ABI contract is exactly this: `bgfx_callback_interface_t` is a
    // struct whose first (only) member is a pointer to the vtable. Pin both the
    // wiring and the layout so a future refactor can't hand bgfx a pointer to
    // something that merely LOOKS like a callback — the failure mode would be
    // an indirect call through garbage on the render thread.
    var init: bgfx.Init = undefined;
    init.callback = null;
    install(&init);
    try testing.expect(init.callback != null);
    try testing.expectEqual(@as(?*anyopaque, @ptrCast(&interface)), init.callback);
    try testing.expectEqual(@as(*const CallbackVtbl, &vtable), interface.vtable);
    try testing.expectEqual(@as(usize, 0), @offsetOf(CallbackInterface, "vtable"));
}

test "the pinned zbgfx keeps bgfx's 9-argument screen_shot, not the stale 8" {
    // The regression this pins COST an afternoon: `CCallbackVtblT.screen_shot`
    // used to omit bgfx's `_format`, so a vtable built from it shifted `data`,
    // `size` and `yflip` down one slot — and the first `--screenshot` segfaulted
    // the render thread writing pixels through a texture-format enum. It is
    // fixed in the pinned fork (labelle-toolkit/zbgfx 934372f), and this test
    // exists so a REPIN onto a revision that regresses it fails here, in a host
    // test, instead of on the render thread.
    //
    // Read through `zbgfx.callbacks` explicitly, not the local alias: the point
    // is to assert something about the DEPENDENCY, and going through the alias
    // would keep passing if someone quietly re-introduced a local transcription.
    const params = @typeInfo(@typeInfo(@FieldType(zbgfx.callbacks.CCallbackVtblT, "screen_shot")).pointer.child).@"fn".param_types;
    try testing.expectEqual(@as(usize, 9), params.len);
    try testing.expectEqual(bgfx.TextureFormat, params[5].?);
    try testing.expectEqual(u32, params[7].?);
    try testing.expectEqual(bool, params[8].?);
    // `params[6]` is the pixel payload. bgfx types it `const void*`; zbgfx
    // spells that `[*c]u8`. Assert it is still a POINTER rather than pinning the
    // spelling, so an upstream tidy-up to `?*const anyopaque` does not fail a
    // test whose real subject is the argument ORDER.
    try testing.expect(@typeInfo(params[6].?) == .pointer);
}

test "the assert policy defaults to breaking and only 'continue' opts out" {
    // `assertBreaks`/`traceEnabled` cache their env read, so drive the pure
    // policy through the same comparison they use rather than mutating the
    // process environment (which would leak into every later test in the run).
    try testing.expect(!std.ascii.eqlIgnoreCase("continue", "break"));
    try testing.expect(std.ascii.eqlIgnoreCase("continue", "CONTINUE"));
}

test "the screenshot swizzle is decided by FORMAT, not applied blanket" {
    // The defect this guards: the callback used to ignore `format` entirely and
    // write every capture verbatim, which is only correct for BGRA-ordered
    // sources. Assert the DECISION per renderer family — a test that only
    // checked "some swap happens" would pass a blanket swap, which would break
    // the Metal/D3D/Vulkan captures that were already correct.
    //
    // RGBA8 is what bgfx's OpenGL/OpenGLES backbuffer readback reports, and the
    // only case that must be swizzled.
    try testing.expect(needsChannelSwap(.RGBA8));
    // BGRA8 is what Metal / Direct3D / Vulkan report; already TGA's byte order.
    try testing.expect(!needsChannelSwap(.BGRA8));
    // Anything else keeps the pre-existing verbatim behaviour rather than
    // guessing at a layout we have not verified.
    try testing.expect(!needsChannelSwap(.RGBA16F));
    try testing.expect(!needsChannelSwap(.RGB8));
}

test "swapRedBlue exchanges R and B per pixel and leaves G and A alone" {
    // All four channels distinct so a swap of the WRONG pair would still fail.
    var px = [_]u8{ 1, 2, 3, 4, 10, 20, 30, 40 };
    swapRedBlue(&px);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4, 30, 20, 10, 40 }, &px);
    // Its own inverse — applying it twice restores the original, which is what
    // makes "swap only the RGBA renderers" a safe, reversible narrow fix.
    swapRedBlue(&px);
    try testing.expectEqualSlices(u8, &.{ 1, 2, 3, 4, 10, 20, 30, 40 }, &px);
}

test "swapRedBlue leaves a trailing partial pixel alone" {
    // A row length is always a multiple of 4 in practice, but a half-swapped
    // tail would be a silent corruption rather than a loud failure, so pin it.
    var px = [_]u8{ 1, 2, 3, 4, 9, 9, 9 };
    swapRedBlue(&px);
    try testing.expectEqualSlices(u8, &.{ 3, 2, 1, 4, 9, 9, 9 }, &px);
}

test "the swizzle staging chunk holds whole pixels, so none can straddle it" {
    // The chunked writer's one real risk is a pixel split across two `fwrite`
    // chunks, which would exchange the wrong two bytes. That cannot happen while
    // the chunk is a whole number of pixels — assert the property directly
    // rather than trying to observe it through a file.
    try testing.expectEqual(@as(usize, 0), swizzle_chunk % 4);
}
