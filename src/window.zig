/// bgfx window backend — windowing lifecycle via GLFW + bgfx frame management.
const std = @import("std");
const heap = @import("gfx").heap;
const builtin = @import("builtin");
const zbgfx = @import("zbgfx");
const bgfx = zbgfx.bgfx;
const gfx = @import("gfx");
const platform = @import("platform.zig");
/// bgfx's fatal/assert/trace callback (labelle-bgfx#61). Installed on EVERY
/// `bgfx.init` below so a failed `BX_ASSERT` prints to stderr instead of
/// `debugBreak()`ing the process with nothing on either stream — the symptom
/// that made #61 undiagnosable.
const bgfx_callback = @import("bgfx_callback.zig");
/// `LABELLE_BGFX_RENDERER` table + D4 requested/actual verdict (labelle-bgfx#176).
const renderer_select = @import("renderer_select.zig");
/// Presented-frame counter behind the exported `labelle_renderer_frames_presented`
/// (labelle-bgfx#182). Reset on every successful init and after every
/// shutdown; bumped after each per-frame `bgfx.frame()` in `endFrame`.
const frame_counter = @import("frame_counter.zig");
/// Socket-preview frame readback (labelle-bgfx#288), exposed as `preview_pbo`.
const preview_readback = @import("preview_readback.zig");
/// labelle-core, for the comptime window-contract conformance gate below.
const core = @import("labelle-core");

/// When true the labelle-imgui bgfx bridge is linked into the final game
/// exe, so its exports are defined and we may call them. OFF by default —
/// a non-imgui build must not reference them or it fails to link with an
/// undefined symbol. Mirrors the identical gate in `input.zig`.
const gui_enabled = @import("build_options").gui_enabled;

/// labelle-imgui bgfx-bridge device-loss notification. The bridge owns GPU
/// objects (its program, sampler uniform, and the font-atlas texture) that
/// `bgfx.shutdown` destroys out from under it; without this call it keeps
/// `initialized = true` and a stale `TexID`, so ImGui never re-requests the
/// upload and every glyph samples a dead handle (garbled text after an
/// Android background/resume). Declared inside the comptime gate so a
/// non-imgui build never references the (then-undefined) symbol.
const imgui = if (gui_enabled) struct {
    extern fn imgui_bridge_invalidate_textures() void;
    // The bridge's display-override setter. Zero `w`/`h` leave the bridge on its
    // own backbuffer stats; the `dpi` slot carries `displayScale()` so scripts
    // can size UI density-aware (labelle-bgfx#93). Every pinned bridge already
    // exports this symbol, so the call links against older labelle-imgui
    // too — it just ignored the value.
    extern fn imgui_bridge_set_dims(w: i32, h: i32, dpi: f32) void;
} else struct {};

/// Android has no GLFW (zglfw is desktop-only). The Android windowing
/// path is fed an `ANativeWindow*` by the NativeActivity glue at runtime
/// (phase 3, #302) via `setAndroidNativeWindow`; on desktop we keep the
/// full GLFW lifecycle below. Every zglfw reference is comptime-gated on
/// this flag so the module compiles for `aarch64-linux-android` with no
/// zglfw import in the graph.
const is_android = builtin.target.os.tag == .linux and
    (builtin.target.abi == .android or builtin.target.abi == .androideabi);

/// wasm/WebGL (emscripten) target (bgfx-wasm epic #8). Like Android, there is no
/// GLFW: the browser owns the canvas + event loop. bgfx creates a WebGL2 context
/// against an emscripten canvas selector (`#canvas`), fed through
/// `PlatformData.nwh` at init, and the frame is driven per-`emscripten_set_main_loop`
/// callback (see templates/wasm.txt). Every zglfw reference below is comptime-gated
/// on `no_glfw` so the module compiles for wasm32-emscripten with no zglfw import.
const is_wasm = builtin.target.cpu.arch.isWasm();

/// True on the two GLFW-less targets (Android + wasm). Used to gate the zglfw
/// import + every desktop-only GLFW reference so those code paths are
/// comptime-eliminated on the surface-handed-over platforms.
const no_glfw = is_android or is_wasm;

/// zglfw is only imported on desktop targets. On Android/wasm `glfw` resolves
/// to an empty namespace so any accidental desktop-only reference fails
/// at compile time rather than dragging in the zglfw module.
const glfw = if (no_glfw) struct {} else @import("zglfw");

/// bgfx's HTML5 (emscripten) backend takes `PlatformData.nwh` as a
/// `const char*` CSS selector naming the target `<canvas>` element. The default
/// emcc HTML shell ships a `<canvas id="canvas">`, so `#canvas` is the selector
/// bgfx's own entry examples use.
const wasm_canvas_selector: [:0]const u8 = "#canvas";

// Prove this module satisfies labelle-core's canonical window contract (#386
// Phase 3): `width`/`height`/`frameDuration`/`requestQuit` (required) plus the
// loop-model `shouldQuit` and optional display/screenshot toggles. Fails the
// build with a named-decl list if any required method is missing or misnamed —
// the formal replacement for the prior backend-specific names. bgfx IS a loop
// backend: it declares `shouldQuit`, so `core.Window(@This()).ownsLoop()` is
// true and the shared run-loop templates gate on it.
comptime {
    core.assertWindow(@This());
}

// Contract-version tag (labelle-assembler#453 item 1). The assembler emits a
// directional `@compileError` version assert in the generated game's main.zig
// comparing this against labelle-core's `WINDOW_CONTRACT_VERSION`. v1 is the
// initial revision of the window contract.
/// Window contract (lifecycle: width/height/frameDuration/shouldQuit) revision this backend targets.
pub const targets_window_contract: u32 = 1;

pub const ConfigFlags = struct {
    window_hidden: bool = false,
};

var glfw_window: if (no_glfw) ?*anyopaque else ?*glfw.Window = null;
var native_cursor: if (no_glfw) ?*anyopaque else ?*glfw.Cursor = null;
var target_fps_val: i32 = 60;
var screen_w: i32 = 800;
var screen_h: i32 = 600;
/// Windowed-mode geometry, captured the moment we go fullscreen so
/// `setFullscreen(false)` restores the window to the same place + size
/// (GLFW's `setMonitor` needs explicit windowed coords on the way back).
var windowed_x: i32 = 0;
var windowed_y: i32 = 0;
var windowed_w: i32 = 800;
var windowed_h: i32 = 600;
/// VSYNC reset flag (`BGFX_RESET_VSYNC`) — OR'd into the reset flags when
/// vsync is enabled. `setVsync` toggles it in/out of `current_reset`.
const RESET_VSYNC: u32 = 0x00000080;
/// The reset flags currently in effect, reused by `ensureSurface` and
/// seeded into `init.reset` at window creation. Starts with
/// vsync ON to match every backend's prior hardcoded behaviour; flipped
/// live by `setVsync`. (Toggling vsync is just adding/removing
/// `RESET_VSYNC` and re-issuing `bgfx.reset` — the standard bgfx
/// mechanism, works on every bgfx platform.)
var current_reset: u32 = RESET_VSYNC;
var window_hidden: bool = false;
var clear_color: u32 = 0x1e1e2eff; // dark background RGBA

/// Under `initHeadless` (labelle-bgfx#36) the primary view renders into this
/// offscreen framebuffer instead of a swapchain backbuffer — there is none, as
/// there is no window. Its color attachment is what the capture path
/// (`takeScreenshot` → `endFrame`) reads back. INVALID on every windowed run, so
/// its `.idx != INVALID` doubles as the "truly surfaceless" flag.
var headless_fb: bgfx.FrameBufferHandle = .{ .idx = std.math.maxInt(u16) };

/// Whether the GPU surface is currently LIVE (labelle-core #53 window-contract
/// surface-loss hooks, epic #386 Phase 4). Starts true (a fresh init means a
/// live surface) and is flipped by `surfaceLost`/`surfaceRestored`. Guards
/// `ensureSurface` so a `bgfx.reset` never fires against a surface that has
/// been torn down (Android `APP_CMD_TERM_WINDOW`). On desktop/wasm — and on the
/// Android path still driven by the NativeActivity glue — nothing calls the
/// hooks, so this stays true and the guard is a no-op (desktop unaffected).
var surface_valid: bool = true;

/// The current surface dimensions, in PHYSICAL framebuffer pixels.
///
/// On desktop (GLFW) `screen_w/h` are seeded from `getFramebufferSize()` at
/// window creation and reconciled every frame by `ensureSurface()`, so on a
/// HiDPI/Retina display they hold the physical drawable size (e.g. 1600x1200
/// for a logical 800x600 window at 2x) — NOT the logical window size. That is
/// exactly what the engine's `setScreenSize` needs: the gfx renderer maps the
/// design resolution onto the physical framebuffer, so the GPU renders at full
/// Retina sharpness and screen-space NDC stays correct.
///
/// On Android `screen_w/h` are seeded from the `ANativeWindow` surface size
/// handed over at `INIT_WINDOW` — already physical — which can differ from the
/// project's configured default (e.g. a 2000x1200 tablet surface vs. an 800x600
/// config), and reconciled every frame against the LIVE window size exactly
/// like desktop (see `androidSurfaceSize`). The generated Android entry feeds
/// `width()`/`height()` to `setScreenSize` each frame so the engine's
/// coordinate mapping tracks the actual surface rather than the config.
// Return the LIVE framebuffer size, not the cached `screen_w/h`. The
// generated frame loop calls `setScreenSize(width(), ...)` at the
// top of the frame, before `beginFrame`'s `ensureSurface()` reconciles
// the cache — so reading the cache here would feed gfx the *previous*
// physical size on the frame a resize/DPI/fullscreen change lands, while
// the bgfx viewport already matched the new framebuffer (one-frame
// aspect-fit mismatch). Querying live keeps gfx and the surface in step.
// On Android `framebufferSize()` queries the live `ANativeWindow` size
// (labelle-bgfx#66), falling back to the cache only before/after a surface.
pub fn width() i32 {
    return framebufferSize()[0];
}
pub fn height() i32 {
    return framebufferSize()[1];
}

/// Normalized display scale — the OS "UI scale" where 1.0 == a standard-density
/// screen — for density-aware UI sizing (labelle-bgfx#93). A control sized
/// against a 1.0 reference renders at a consistent PHYSICAL size on every
/// device, unlike `framebufferSize()`, where two screens with the same pixel
/// count but different DPI would drive very different UI. Per platform:
///   * Desktop — GLFW window content scale (1.0 / 1.5 / 2.0…), the OS setting.
///   * Android — the display density bucket / 160 (Android's `dp` baseline).
///   * Wasm    — `window.devicePixelRatio`.
/// Always returns a sane factor: 1.0 whenever the platform value is missing or
/// nonsensical (no window yet, unknown density, etc.).
pub fn displayScale() f32 {
    if (is_wasm) {
        const r = em.emscripten_get_device_pixel_ratio();
        return if (r > 0) @floatCast(r) else 1.0;
    }
    if (is_android) {
        const s = labelle_platform_display_scale();
        return if (s > 0) s else 1.0;
    }
    if (glfw_window) |win| {
        // x and y content scale match on every real display; use y.
        const cs = win.getContentScale();
        return if (cs[1] > 0) cs[1] else 1.0;
    }
    return 1.0;
}

/// The device's preferred language as a BCP-47-ish tag (`pt-BR`, `en`,
/// `pt_BR.UTF-8` on Linux), written into `buf` — the input the generated
/// i18n module's `applySystemLocale` resolves against the shipped locales
/// (it normalizes separators/suffixes and falls back to the language
/// subtag). Null when the platform reports nothing usable, which leaves the
/// project's `.i18n.default` active. Per platform:
///   * Android — the activity configuration's language + country
///     (`AConfiguration_getLanguage/getCountry`), which also reflects a
///     per-app language picked in system settings.
///   * Wasm    — `navigator.language`.
///   * macOS   — the first of the user's preferred languages (CoreFoundation),
///     which is set for Finder-launched apps that have no `LANG`.
///   * Windows — `GetUserDefaultLocaleName`.
///   * Linux   — `LC_ALL` → `LC_MESSAGES` → `LANG`, skipping `C`/`POSIX`.
pub fn systemLocale(buf: []u8) ?[]const u8 {
    if (comptime is_android) return nonEmpty(buf[0..labelle_platform_system_locale(buf.ptr, buf.len)]);
    if (comptime is_wasm) return copyTag(buf, std.mem.span(em.emscripten_run_script_string("navigator.language||''")));
    switch (comptime builtin.target.os.tag) {
        .macos => return macosPreferredLanguage(buf),
        .windows => {
            var wide: [85]u16 = undefined; // LOCALE_NAME_MAX_LENGTH
            const n = GetUserDefaultLocaleName(&wide, wide.len);
            if (n <= 1) return null; // count includes the terminating NUL
            const len = @min(@as(usize, @intCast(n - 1)), buf.len);
            // Locale names are ASCII (`pt-BR`, `zh-Hant-TW`).
            for (wide[0..len], 0..) |c, i| buf[i] = if (c < 0x80) @intCast(c) else '?';
            return buf[0..len];
        },
        else => {
            for ([_][*:0]const u8{ "LC_ALL", "LC_MESSAGES", "LANG" }) |name| {
                const raw = std.mem.span(std.c.getenv(name) orelse continue);
                if (raw.len == 0) continue;
                // The first variable that is set decides; `C`/`POSIX` means
                // "no language", not "try the next one".
                if (std.mem.eql(u8, raw, "C") or std.mem.eql(u8, raw, "POSIX")) return null;
                return copyTag(buf, raw);
            }
            return null;
        },
    }
}

fn copyTag(buf: []u8, tag: []const u8) ?[]const u8 {
    const n = @min(tag.len, buf.len);
    @memcpy(buf[0..n], tag[0..n]);
    return nonEmpty(buf[0..n]);
}

fn nonEmpty(s: []const u8) ?[]const u8 {
    return if (s.len == 0) null else s;
}

// CoreFoundation, for `systemLocale` on macOS (linked by the window module on
// macOS targets). Hand-declared like the other platform externs here.
const CFTypeRef = *const anyopaque;
extern "c" fn CFLocaleCopyPreferredLanguages() ?CFTypeRef;
extern "c" fn CFArrayGetCount(array: CFTypeRef) isize;
extern "c" fn CFArrayGetValueAtIndex(array: CFTypeRef, idx: isize) ?CFTypeRef;
extern "c" fn CFStringGetCString(str: CFTypeRef, buf: [*]u8, size: isize, encoding: u32) u8;
extern "c" fn CFRelease(cf: CFTypeRef) void;
const kCFStringEncodingUTF8: u32 = 0x08000100;

fn macosPreferredLanguage(buf: []u8) ?[]const u8 {
    const langs = CFLocaleCopyPreferredLanguages() orelse return null;
    defer CFRelease(langs);
    if (CFArrayGetCount(langs) < 1) return null;
    const first = CFArrayGetValueAtIndex(langs, 0) orelse return null;
    if (CFStringGetCString(first, buf.ptr, @intCast(buf.len), kCFStringEncodingUTF8) == 0) return null;
    return nonEmpty(std.mem.sliceTo(buf, 0));
}

extern "kernel32" fn GetUserDefaultLocaleName(name: [*]u16, len: c_int) callconv(.winapi) c_int;

/// The physical framebuffer size of the render surface.
///
/// On Android there's no GLFW; query the live `ANativeWindow` size (physical)
/// — see `androidSurfaceSize` for why this must be live rather than the cached
/// `screen_w/h`. On desktop query GLFW's framebuffer size — on a Retina/HiDPI
/// display this is larger than the logical window size (e.g. 2x), and it's the
/// size the GPU swapchain must match for crisp rendering.
fn framebufferSize() [2]i32 {
    if (is_wasm) {
        // Query the live drawing-buffer size of the emscripten canvas so a CSS
        // resize (or a canvas sized by the shell) is reflected in the bgfx
        // swapchain via `ensureSurface`. On any failure fall back to the cached
        // dims (seeded from the config at init).
        var w: c_int = screen_w;
        var h: c_int = screen_h;
        if (em.emscripten_get_canvas_element_size(wasm_canvas_selector.ptr, &w, &h) == 0 and w > 0 and h > 0) {
            return .{ @intCast(w), @intCast(h) };
        }
        return .{ screen_w, screen_h };
    }
    if (is_android) return androidSurfaceSize();
    if (glfw_window) |win| {
        const fb = win.getFramebufferSize();
        return .{ @intCast(fb[0]), @intCast(fb[1]) };
    }
    return .{ screen_w, screen_h };
}

/// Hand-rolled emscripten HTML5 externs (bgfx-wasm #8). We avoid
/// `@cImport(<emscripten.h>)` because Zig 0.16's translate-c rejects recent emsdk
/// headers (multi-arg `__attribute__((deprecated))`, translate-c issue #306);
/// emcc resolves these symbols at link time. Only referenced on wasm.
const em = struct {
    extern "c" fn emscripten_get_canvas_element_size(target: [*:0]const u8, width: *c_int, height: *c_int) c_int;
    // `window.devicePixelRatio` — the browser's CSS-px-to-physical ratio, which
    // encodes DPI and page zoom (the wasm analogue of the OS UI scale).
    extern "c" fn emscripten_get_device_pixel_ratio() f64;
    // Evaluates JS and returns the string result (emscripten-owned buffer,
    // valid until the next call) — `systemLocale` reads `navigator.language`.
    extern "c" fn emscripten_run_script_string(script: [*:0]const u8) [*:0]const u8;
};

/// NDK `ANativeWindow` size queries (libandroid, which the Android build links
/// for the NativeActivity shell already). Hand-declared like the shell's own
/// externs rather than `@cImport`-ing `<android/native_window.h>`; only
/// referenced from the `is_android` arm of `framebufferSize`, so no other
/// target ever names the symbols.
const android_nw = struct {
    extern fn ANativeWindow_getWidth(window: *anyopaque) i32;
    extern fn ANativeWindow_getHeight(window: *anyopaque) i32;
};

/// The LIVE physical size of the Android surface (labelle-bgfx#66).
///
/// Android can resize the `ANativeWindow` in place — a rotation under
/// `sensorLandscape`, a resume that comes back in the other orientation, a
/// multi-window/foldable geometry change — WITHOUT a `TERM_WINDOW`/`INIT_WINDOW`
/// pair, and the glue does not reliably deliver `APP_CMD_WINDOW_RESIZED` for
/// it (NativeActivity fires `onConfigurationChanged`; `onNativeWindowResized`
/// often never comes). Serving the size cached at `INIT_WINDOW` therefore left
/// the bgfx backbuffer (and the design→physical fit fed from `width()`/
/// `height()`) at the OLD geometry while the compositor scaled that buffer onto
/// the new surface — the best-supported explanation of the "stretched after
/// resume + 180° flip" symptom (on-device confirmation pending). Polling
/// the window each frame is the same reconcile the desktop path does through
/// `getFramebufferSize`.
///
/// Falls back to the cached dims when there is no window (between `TERM_WINDOW`
/// and the next `INIT_WINDOW`, or before the first surface) or when the query
/// reports a non-positive size (a window mid-teardown), so `ensureSurface`'s
/// `> 0` guard sees the cache rather than a 0 that would skip forever.
fn androidSurfaceSize() [2]i32 {
    const nwh = android_native_window orelse return .{ screen_w, screen_h };
    const live = [2]i32{
        android_nw.ANativeWindow_getWidth(nwh),
        android_nw.ANativeWindow_getHeight(nwh),
    };
    return liveOrCached(live, .{ screen_w, screen_h });
}

/// A surface too small to be a real window: Android's placeholder for a
/// restored window whose resize never arrived (labelle-bgfx#127, seen as 1x1).
/// No real display surface is under 8 px on either side.
pub fn isDegenerateSurface(size: [2]i32) bool {
    return size[0] < 8 or size[1] < 8;
}

test "isDegenerateSurface: the 1x1 restore placeholder, not real surfaces (#127)" {
    try std.testing.expect(isDegenerateSurface(.{ 1, 1 }));
    try std.testing.expect(isDegenerateSurface(.{ 2000, 1 }));
    try std.testing.expect(isDegenerateSurface(.{ 0, 0 }));
    try std.testing.expect(!isDegenerateSurface(.{ 2000, 1200 }));
    try std.testing.expect(!isDegenerateSurface(.{ 1200, 2000 }));
    try std.testing.expect(!isDegenerateSurface(.{ 8, 8 }));
}

/// Pure half of `androidSurfaceSize`: a live query is authoritative only when
/// both dimensions are positive; otherwise keep the cache.
fn liveOrCached(live: [2]i32, cached: [2]i32) [2]i32 {
    return if (live[0] > 0 and live[1] > 0) live else cached;
}

// The Android density scale, exported by labelle-android's NativeActivity
// runtime (>= 0.11.0, labelle-bgfx#303) as a C symbol. Only referenced in the
// `is_android` branch of `displayScale`, so desktop/wasm never link it.
extern fn labelle_platform_display_scale() f32;
// The Android device locale, same C-symbol bridge as the density above; only
// referenced in `systemLocale`'s Android branch.
extern fn labelle_platform_system_locale(buf: [*]u8, len: usize) usize;

/// Reconcile the bgfx backbuffer with the current physical framebuffer size.
///
/// Called once per frame from `beginFrame`. If the framebuffer changed since
/// the last reconcile (a DPI move between monitors, a resize, or a
/// fullscreen/windowed switch) and is non-zero, update the cached `screen_w/h`
/// and `bgfx.reset` the swapchain to the new physical size. The `> 0` guard
/// skips minimized windows (a 0-size reset is invalid). The viewport rect is
/// set by `beginFrame` right after this, so we don't touch `setViewRect` here.
fn ensureSurface() void {
    // A torn-down surface (post-`surfaceLost`, pre-`surfaceRestored`) has no
    // valid swapchain to reset — resetting a dead context is UB. Skip until the
    // surface is restored. No-op on every path that never loses its surface
    // (desktop/wasm), where `surface_valid` is permanently true.
    if (!surface_valid) return;
    const target = surfaceResetTarget(framebufferSize(), .{ screen_w, screen_h }) orelse return;
    // Android surface geometry changes are rare, lifecycle-driven events
    // (rotation, resume in the other orientation), and the on-device
    // diagnosis of #66 hinged on seeing them — log at info there. Desktop
    // resizes fire per frame while a window edge is dragged, so stay quiet.
    if (is_android) {
        std.log.info("bgfx: surface {d}x{d} -> {d}x{d}, backbuffer reset", .{ screen_w, screen_h, target[0], target[1] });
    }
    screen_w = target[0];
    screen_h = target[1];
    // bgfx API 161 moved size onto an explicit swap chain (#119): `reset`
    // takes the device/frame-global flags plus a main-window description.
    // Width and height are NOT inherited when left zero — they are clamped to
    // `[1, maxTextureSize]` — so a resize must always supply real dimensions.
    // Everything else stays neutral and keeps its current value: `.Count`
    // formats inherit (the old `.Count` "no format change" argument), and
    // `nwh`/`ndt` are ignored for the main window because bgfx owns them.
    resetBackbuffer(current_reset, &mainSwapChain(screen_w, screen_h));
}

/// The ONLY place this backend calls `bgfx.reset` (labelle-bgfx#125; a test
/// pins that). bgfx's reset unbinds every view's framebuffer, so each reset
/// must be followed by `gfx.rebindViewsAfterReset`, or live render targets
/// (the post-fx ping-pong pair, mirrors) silently stop receiving draws.
pub fn resetBackbuffer(flags: u32, swap_chain: ?*const bgfx.SwapChain) void {
    bgfx.reset(flags, swap_chain);
    gfx.rebindViewsAfterReset();
}

/// A main-window swap-chain description carrying ONLY a new size.
///
/// Every other field is deliberately neutral so bgfx inherits it from the one
/// `init` established: `.Count` formats inherit, a zero `depth` handle leaves
/// bgfx owning its depth surface, and zero `numBackBuffers`/`maxFrameLatency`
/// inherit too. `flags` carries `BGFX_SWAP_CHAIN_*` (MSAA and friends), which
/// this backend never sets at init, so zero is correct rather than merely
/// convenient — if init ever sets them, it must set them here too, because
/// swap-chain flags are NOT inherited on reset.
fn mainSwapChain(w: i32, h: i32) bgfx.SwapChain {
    return .{
        .nwh = null,
        .ndt = null,
        .width = @intCast(w),
        .height = @intCast(h),
        .flags = 0,
        .formatColor = .Count,
        // API 175 (labelle-bgfx#124): `.Count` leaves the color space to
        // `formatColor` and the HDR10 flag, i.e. the platform default (sRGB).
        .colorSpace = .Count,
        .formatDepthStencil = .Count,
        .depth = .{ .idx = std.math.maxInt(u16) },
        .numBackBuffers = 0,
        .maxFrameLatency = 0,
    };
}

/// Pure decision half of `ensureSurface`: the size the backbuffer must be
/// `bgfx.reset` to given the LIVE framebuffer size and the cached one, or
/// `null` when nothing is to be done. A non-positive live size (minimized
/// window / surface mid-teardown) is never a reset target, and an unchanged
/// size is a no-op — which is why `surfaceLost` zeroes the cache: a surface
/// that comes back at the SAME size must still trigger one reset.
fn surfaceResetTarget(live: [2]i32, cached: [2]i32) ?[2]i32 {
    if (live[0] <= 0 or live[1] <= 0) return null;
    if (live[0] == cached[0] and live[1] == cached[1]) return null;
    return live;
}

/// Android shell entry for the in-place geometry commands
/// (`APP_CMD_WINDOW_RESIZED` / `APP_CMD_CONFIG_CHANGED` /
/// `APP_CMD_CONTENT_RECT_CHANGED`, labelle-bgfx#66). Reconciles the backbuffer
/// against the live `ANativeWindow` size RIGHT NOW, through the very same
/// `ensureSurface` the per-frame `beginFrame` runs — so the fix has one code
/// path, not two. This is a fast path plus a diagnostic marker (`reason` is
/// logged), not the mechanism: `CONFIG_CHANGED` usually arrives BEFORE the
/// window has actually been resized, so this call is frequently a no-op and the
/// per-frame poll in `framebufferSize` is what catches the change a frame or two
/// later. Harmless with no live surface (`ensureSurface` guards on
/// `surface_valid`; with no window the size query falls back to the cache).
pub fn reconcileSurface(reason: []const u8) void {
    const live = framebufferSize();
    std.log.info("bgfx: {s} — surface now {d}x{d} (was {d}x{d})", .{ reason, live[0], live[1], screen_w, screen_h });
    ensureSurface();
}

/// The native `ANativeWindow*` surface handed over by the NativeActivity
/// glue. bgfx's `PlatformData.nwh` is a `void*`, so we hold it as an
/// opaque pointer here and pass it straight through at init time. Set by
/// `setAndroidNativeWindow` before `initWindow` runs (phase 3 wires the
/// actual surfaceCreated/surfaceDestroyed lifecycle).
var android_native_window: ?*anyopaque = null;

/// Hand the bgfx backend the native `ANativeWindow*` for the current
/// surface. Called from the NativeActivity glue (phase 3, #302). No-op
/// builds that never call this leave `nwh` null, matching desktop's
/// pre-window-creation state.
pub fn setAndroidNativeWindow(handle: ?*anyopaque) void {
    android_native_window = handle;
}

// ── core.platform renderer hooks (labelle-bgfx#303) ────────────────────
// labelle-android's NativeActivity runtime owns the loop and decides which
// activity instance holds the surface (#143). It reports the surface through
// `core.platform`, and these hooks bring bgfx up and down on the app thread.
// The game's init / surface-lost / surface-restored callbacks are the
// runtime's to order around them.

/// Used when the provider reports a surface without a positive size.
const android_default_width: i32 = 800;
const android_default_height: i32 = 600;

/// Bring bgfx up against the new `ANativeWindow`. Always the new window's
/// size, never one cached before a loss: a resume can come back in the other
/// orientation (#66).
fn androidSurfaceCreated(surface: core.platform.NativeSurface) void {
    setAndroidNativeWindow(surface.handle);
    const w = if (surface.width > 0) surface.width else android_default_width;
    const h = if (surface.height > 0) surface.height else android_default_height;
    initWindow(w, h, "labelle");
    std.log.info("bgfx: surface created {d}x{d}", .{ w, h });
    androidResumed();
}

/// Tear bgfx down (programs first, then `bgfx.shutdown`) and forget the
/// window before the provider frees it.
fn androidSurfaceDestroyed() void {
    androidPaused();
    teardownSurface();
    setAndroidNativeWindow(null);
    std.log.info("bgfx: shutdownPrograms + bgfx.shutdown (surface lost)", .{});
}

/// In-place geometry change (rotation, multi-window, fold): re-read the live
/// size through the one reconcile path desktop resizes take (#66).
fn androidSurfaceResized(new_width: i32, new_height: i32) void {
    _ = new_width;
    _ = new_height;
    reconcileSurface("surface_resized");
}

/// The audio output follows the app (labelle-bgfx#315): it stops when the app
/// leaves the foreground and starts again when it comes back, so music and
/// sounds do not keep playing in the background.
///
/// The surface lifecycle drives it as well as `paused`/`resumed`. labelle-
/// android 0.11 drops a resume that arrives before the surface is up (the
/// usual order when returning from Home), so `core.platform` stays paused and
/// then ignores every later pause too. The surface going away and coming back
/// is reported every time.
fn androidPaused() void {
    @import("audio").pauseOutput();
}

fn androidResumed() void {
    @import("audio").resumeOutput();
}

/// What the generated bgfx-Android `android_main` registers with
/// `core.platform.setRendererHooks` before handing the loop to the runtime.
pub const android_renderer_hooks: core.platform.RendererHooks = .{
    .surface_created = &androidSurfaceCreated,
    .surface_destroyed = &androidSurfaceDestroyed,
    .surface_resized = &androidSurfaceResized,
    .paused = &androidPaused,
    .resumed = &androidResumed,
};

pub fn setConfigFlags(flags: ConfigFlags) void {
    window_hidden = flags.window_hidden;
}

pub fn initWindow(w: i32, h: i32, title: [:0]const u8) void {
    screen_w = w;
    screen_h = h;
    // A successful (re-)init means the surface is live again — covers the
    // Android glue's `APP_CMD_INIT_WINDOW` restore path, which re-inits bgfx
    // directly, so the `ensureSurface` guard resumes even if only
    // `surfaceLost` (not `surfaceRestored`) drove the loss.
    surface_valid = true;

    if (is_wasm) {
        initWindowWasm(w, h);
    } else if (is_android) {
        initWindowAndroid(w, h);
    } else {
        initWindowDesktop(w, h, title);
    }
}

/// wasm/WebGL init path (bgfx-wasm #8): no GLFW. bgfx creates its own WebGL2
/// context against the emscripten canvas named by `wasm_canvas_selector`
/// (`#canvas`), handed over as the `const char*` selector in `PlatformData.nwh`
/// per bgfx's HTML5 backend. The zbgfx wasm build forces BGFX_CONFIG_MULTITHREADED
/// off, so `bgfx.init` + `bgfx.frame` run in-thread and the render frame is driven
/// synchronously from the `emscripten_set_main_loop` callback — no `renderFrame`
/// pump is needed. `RendererType.Count` auto-selects OpenGLES (WebGL) on
/// emscripten. `LABELLE_BGFX_RENDERER` is honoured here too (RFC #172 D1), like
/// every other init path; emscripten's environment is empty unless the page sets
/// it, so unset keeps `.Count`.
fn initWindowWasm(w: i32, h: i32) void {
    var init: bgfx.Init = undefined;
    bgfx.initCtor(&init);

    init.type = requestedRenderer(.Count); // unset → auto (OpenGLES/WebGL on emscripten)
    init.swapChain.width = @intCast(w);
    init.swapChain.height = @intCast(h);
    init.reset = current_reset;

    // On emscripten `nwh` is a CSS selector C-string for the target canvas; bgfx
    // creates the WebGL context against it. `ndt`/`context`/`queue` are unused.
    init.swapChain.ndt = null;
    init.swapChain.nwh = @ptrCast(@constCast(wasm_canvas_selector.ptr));
    init.platformData.context = null;
    init.platformData.queue = null;
    init.platformData.type = .Default;
    bgfx_callback.install(&init);

    if (!bgfx.init(&init)) return;
    if (!acceptInitRenderer(init.type)) return;
    gfx.shaderMaterialContextStarted();
    gfx.gpuProfileContextStarted();

    bgfx.setViewClear(0, 0x0001 | 0x0002, clear_color, 1.0, 0);
    bgfx.setViewRect(0, 0, 0, @intCast(w), @intCast(h), 0.0, 1.0);

    // Register the HTML5 canvas mouse callbacks so Dear ImGui (and the engine)
    // receive pointer input on the web (#24). No GLFW window on wasm, so this
    // replaces the desktop `input.setWindow` call.
    const input = @import("input");
    input.initWasmInput();
}

/// Android init path: no GLFW. The `ANativeWindow*` surface must have
/// been handed over via `setAndroidNativeWindow` (phase 3); without it
/// `nwh` is null and bgfx init will fail gracefully — phase 2 only proves
/// the plumbing compiles. The renderer is the generic `requestedRenderer`
/// (`LABELLE_BGFX_RENDERER`, labelle-bgfx#176) over the `.Count` (auto →
/// GLES) default; this runs on EVERY `INIT_WINDOW`, surface restores included,
/// so each re-init re-reads the variable and logs its own D4 line.
fn initWindowAndroid(w: i32, h: i32) void {
    var init: bgfx.Init = undefined;
    bgfx.initCtor(&init);

    init.type = requestedRenderer(.Count);
    init.swapChain.width = @intCast(w);
    init.swapChain.height = @intCast(h);
    init.reset = current_reset;

    // On Android the native window handle is the `ANativeWindow*` handed
    // over by the NativeActivity glue. `ndt` is unused (no display
    // connection like X11), and the handle type is the platform default.
    init.swapChain.ndt = null;
    init.swapChain.nwh = android_native_window;
    init.platformData.context = null;
    init.platformData.queue = null;
    init.platformData.type = .Default;
    bgfx_callback.install(&init);
    // `init.fallback` is deliberately left at bgfx's default (`true`, set by
    // `Init::Init` in bgfx.cpp): when the requested renderer fails to create,
    // `rendererCreate` walks the remaining supported backends, with OpenGLES
    // ranked first on Android. That internal fallback IS Android's recovery
    // (labelle-android's crash guard relies on it); unlike the desktop policy
    // (`renderer_select.bgfxFallback`), there is no retry of our own here.
    // `acceptInitRenderer` still rejects a Noop / shader-less actual renderer.

    if (!bgfx.init(&init)) {
        std.log.err("bgfx: renderer init failed (requested={s})", .{renderer_select.rendererName(init.type)});
        return;
    }
    if (!acceptInitRenderer(init.type)) return;
    gfx.shaderMaterialContextStarted();
    gfx.gpuProfileContextStarted();

    bgfx.setViewClear(0, 0x0001 | 0x0002, clear_color, 1.0, 0);
    bgfx.setViewRect(0, 0, 0, @intCast(w), @intCast(h), 0.0, 1.0);
}

/// The windowed desktop init's renderer policy for this build's OS: the
/// default (Vulkan on Windows and Linux; bgfx auto elsewhere, so macOS gets
/// Metal, which is the deliberate macOS choice by owner decision, not a
/// missing feature) and the one-shot OpenGL init-failure retry. The per-OS table and its
/// reasons (Windows has no Direct3D shader variants, labelle-bgfx#30; Linux is
/// the owner's Vulkan-by-default decision, #193) live in
/// `renderer_select.desktopPolicy`, host-tested. `LABELLE_BGFX_RENDERER`
/// (#176) is applied on top by `requestedRenderer`. Android (os tag `.linux`)
/// never reads this: `initWindowAndroid` requests `.Count` and labelle-android
/// sets the variable.
const desktop_policy = renderer_select.desktopPolicy(builtin.target.os.tag);

/// The renderer to hand `bgfx.init`: `LABELLE_BGFX_RENDERER` when it names one
/// (table in `renderer_select.zig`), else `default` — the calling init path's
/// per-platform choice. Generic: every init path (desktop, headless, Android)
/// goes through this, so a platform's policy is only ever "set the variable
/// before bgfx starts" (labelle-bgfx#176, RFC #172 D1).
fn requestedRenderer(default: bgfx.RendererType) bgfx.RendererType {
    const raw: ?[]const u8 = if (getenv(renderer_select.env_name)) |p| std.mem.span(p) else null;
    return renderer_select.rendererFromEnv(raw) orelse default;
}

/// D4 (RFC #172): after a `bgfx.init` that returned true, log
/// `requested=<X> actual=<Y>` (warning when bgfx's fallback changed it), and
/// reject `Noop` — bgfx's last-resort fallback that renders nothing — and any
/// actual renderer this backend ships no shader variants for (Direct3D after
/// bgfx's internal fallback on Windows, PR #194; `hasShaderVariants`). On a
/// rejection the context is shut down and `false` returned, so the caller
/// takes its ordinary init-failure path (the desktop OpenGL retry included).
fn acceptInitRenderer(requested: bgfx.RendererType) bool {
    const verdict = renderer_select.reportInit(requested, bgfx.getRendererType());
    // Every init path (desktop, headless, wasm, Android incl. surface-restore
    // re-inits) funnels a successful `bgfx.init` through here, so this is the
    // single reset point for the presented-frame counter (#182) — on both
    // outcomes: a fresh context, or a `Noop` one we just shut down.
    frame_counter.global.reset();
    if (!renderer_select.accepted(verdict)) {
        bgfx.shutdown();
        return false;
    }
    return true;
}

/// Desktop init path: GLFW window + bgfx, native handle per OS.
fn initWindowDesktop(w: i32, h: i32, title: [:0]const u8) void {
    glfw.init() catch return;

    // Tell GLFW not to create an OpenGL context — bgfx manages its own
    glfw.windowHint(.client_api, .no_api);

    // Headless / `--headless` runs (set via `setConfigFlags`) create the
    // GLFW window UNMAPPED. bgfx still needs a real native surface to init
    // its swapchain and to read the backbuffer back for `--screenshot`, so
    // true surfaceless rendering isn't viable cross-platform here; an
    // invisible window gives the same "no window pops up" CI behaviour while
    // keeping the render + readback path intact. The matching
    // exit-after-N-ticks loop lives in `templates/desktop.txt`.
    if (window_hidden) glfw.windowHint(.visible, false);

    glfw_window = glfw.createWindow(
        @intCast(w),
        @intCast(h),
        title,
        null,
        null,
    ) catch return;

    const win = glfw_window orelse return;

    // The window was requested at the LOGICAL `width/height`, but on a
    // HiDPI/Retina display the backing framebuffer is larger (e.g. 2x). Render
    // bgfx at the PHYSICAL framebuffer size from frame 0 so the drawable is
    // sharp instead of a logical-res image stretched onto a Retina surface.
    const fb = win.getFramebufferSize();
    screen_w = @intCast(fb[0]);
    screen_h = @intCast(fb[1]);

    // Initialize bgfx
    var init: bgfx.Init = undefined;
    bgfx.initCtor(&init);

    // Renderer: `LABELLE_BGFX_RENDERER` if set (#176); else the OS default —
    // Vulkan on Windows (#30) and Linux (#193); auto (Metal) on macOS, the
    // deliberate macOS choice (owner decision).
    init.type = requestedRenderer(desktop_policy.default);
    // Windows/Linux own the retry below, so bgfx's internal fallback is off:
    // otherwise a failed Vulkan "succeeds" on Direct3D11 on Windows (no D3D
    // shader variants) and the OpenGL retry never runs (PR #194). macOS keeps
    // bgfx's default. See `renderer_select.bgfxFallback`.
    init.fallback = renderer_select.bgfxFallback(desktop_policy, .initial);
    init.swapChain.width = @intCast(screen_w);
    init.swapChain.height = @intCast(screen_h);
    init.reset = current_reset;

    // Fill in bgfx's native display type (ndt) and native window handle
    // (nwh) for the build target. See src/platform.zig for the source
    // mapping and its unit tests.
    switch (comptime platform.windowHandleSourceFor(builtin.target.os.tag)) {
        .cocoa => {
            init.swapChain.ndt = null;
            init.swapChain.nwh = glfw.getCocoaWindow(win);
        },
        .win32 => {
            init.swapChain.ndt = null;
            init.swapChain.nwh = glfw.getWin32Window(win);
        },
        .x11 => {
            init.swapChain.ndt = glfw.getX11Display();
            const xid: u32 = glfw.getX11Window(win);
            init.swapChain.nwh = @ptrFromInt(@as(usize, xid));
        },
        .wayland => {
            // Not currently selected — Linux/BSD map to .x11 in
            // platform.zig. Kept here so adding Wayland support in a
            // follow-up is a platform.zig change, not a window.zig one.
            init.swapChain.ndt = glfw.getWaylandDisplay();
            init.swapChain.nwh = glfw.getWaylandWindow(win);
        },
        .unsupported => @compileError("bgfx backend: unsupported OS for window handle"),
    }
    init.platformData.context = null;
    init.platformData.queue = null;
    init.platformData.type = .Default;
    bgfx_callback.install(&init);

    // A `Noop` or shader-less (e.g. Direct3D) start counts as a failed init
    // (D4, #176, #194): `acceptInitRenderer` has already shut it down, so the
    // retry below starts from a clean slate.
    if (!(bgfx.init(&init) and acceptInitRenderer(init.type))) {
        // The requested renderer was unavailable. Where the OS policy has an
        // init fallback (Windows and Linux: OpenGL, the last renderer with
        // valid shader variants), retry once, so a box without a working
        // Vulkan driver still renders; D4 logs requested vs actual. This also
        // covers an explicit `LABELLE_BGFX_RENDERER=vulkan` that fails. A
        // failed OpenGL request, and macOS (auto already tried Metal), have
        // nothing to retry.
        var initialized = false;
        if (renderer_select.initRetryRenderer(desktop_policy, init.type)) |retry| {
            std.log.warn("bgfx: renderer {s} init failed; retrying with {s}", .{
                renderer_select.rendererName(init.type), renderer_select.rendererName(retry),
            });
            init.type = retry;
            // Never let the retry fall through to another backend: a failed
            // OpenGL must fail here, not land on Direct3D.
            init.fallback = renderer_select.bgfxFallback(desktop_policy, .retry);
            initialized = bgfx.init(&init) and acceptInitRenderer(init.type);
        }
        // If bgfx is still not up — the fallback also failed, or there was no
        // fallback to try — do NOT continue: `setViewClear`/`setViewRect` and
        // every later bgfx call would run against a dead context (guaranteed
        // crash / UB). Fail the same way the earlier GLFW steps do — tear the
        // window/GLFW down and return, so `glfw_window` is null and
        // `shouldQuit()` reports done on the first frame, exiting the loop
        // cleanly instead of crashing.
        if (!initialized) {
            std.log.err("bgfx: renderer init failed (no usable graphics backend); aborting window init", .{});
            win.destroy();
            glfw.terminate();
            glfw_window = null;
            return;
        }
    }

    gfx.shaderMaterialContextStarted();

    gfx.gpuProfileContextStarted();
    bgfx.setViewClear(0, 0x0001 | 0x0002, clear_color, 1.0, 0);
    bgfx.setViewRect(0, 0, 0, @intCast(screen_w), @intCast(screen_h), 0.0, 1.0);

    const input = @import("input");
    input.setWindow(win);
}

/// Renderer for a TRUE surfaceless init: Vulkan (Windows/Linux) or Metal
/// (macOS/iOS) — the only bgfx desktop backends that init with no surface.
/// This already matches the windowed default on Windows/Linux (Vulkan, #193).
/// OpenGL has no surfaceless path, so — unlike the windowed `desktop_policy`
/// — there is NO GL fallback here: without a Vulkan/Metal device, `initHeadless`
/// fails rather than degrading.
fn headlessDefaultRenderer() bgfx.RendererType {
    return switch (builtin.target.os.tag) {
        .macos, .ios, .watchos, .tvos => .Metal,
        else => .Vulkan,
    };
}

/// TRUE headless init (labelle-bgfx#36): bring bgfx up with NO window and no
/// display server — `nwh = null`, resolution 0×0 (bgfx requires 0×0 when there
/// is no backbuffer) — and render the primary view into an offscreen `w`×`h`
/// RGBA framebuffer. Returns `false` if no Vulkan/Metal device is available.
///
/// This differs from the existing `--headless` knob (`setConfigFlags` +
/// `initWindow`), which creates an INVISIBLE GLFW window and so still needs a
/// display server. `initHeadless` needs neither, so it renders + captures on a
/// bare CI box (no Xvfb). Feasibility proven by `src/headless_probe.zig`.
///
/// Drive it with a tick-counted loop (there is no window close event —
/// `shouldQuit` returns false while headless) and read the result back with
/// `takeScreenshot`, which targets this framebuffer instead of a backbuffer.
pub fn initHeadless(w: i32, h: i32) bool {
    // ESCAPE HATCH (labelle-bgfx#61): `LABELLE_HEADLESS_SURFACELESS=0` declines
    // the surfaceless path entirely, so the generated loop's existing
    // `if (!initHeadless(...))` fallback takes the INVISIBLE-WINDOW branch —
    // the pre-0.9.0 behaviour, which needs a display server but has a real
    // swapchain and every windowed code path behind it.
    //
    // Why the knob lives HERE rather than in `templates/desktop.txt`: an
    // already-generated game only picks up a new template by re-running the
    // assembler, but it picks up a new BACKEND by bumping `backend_package`.
    // Failing the attempt from inside `initHeadless` therefore gives the escape
    // hatch to every game that consumes this release, template or not.
    //
    // Before #61 there was no way back at all: the fallback only fired when
    // `initHeadless` RETURNED false, so a game that initialised surfaceless and
    // then died mid-render (as #61's did) had no working configuration.
    if (!surfacelessEnabled()) {
        std.log.info(
            "bgfx: LABELLE_HEADLESS_SURFACELESS opted out — using the invisible-window headless path",
            .{},
        );
        return false;
    }
    // Guard before the `@intCast(w/h)` below: a non-positive size is invalid for
    // a framebuffer and would panic the cast to u16 (safe builds) rather than
    // fail gracefully. bgfx also caps textures at 16384, but createFrameBuffer
    // rejects an over-size request itself; the floor is the one that panics.
    if (w <= 0 or h <= 0) {
        std.log.err("bgfx: initHeadless needs positive dimensions (got {d}x{d})", .{ w, h });
        return false;
    }
    // NB: global state (screen_w/h, surface_valid) is committed only AFTER both
    // bgfx.init and the offscreen framebuffer succeed — so a failed init leaves
    // the window globals untouched for a caller that falls back to windowed init.

    // `LABELLE_BGFX_RENDERER` (#176) applies here too. OpenGL/GLES have no
    // surfaceless path, so an explicit request for one declines the surfaceless
    // attempt: the caller's invisible-window fallback then honours it.
    const requested = requestedRenderer(headlessDefaultRenderer());
    if (requested == .OpenGL or requested == .OpenGLES) {
        std.log.info(
            "bgfx: " ++ renderer_select.env_name ++ " requests {s}, which has no surfaceless path — using the invisible-window headless path",
            .{@tagName(requested)},
        );
        return false;
    }

    var init: bgfx.Init = undefined;
    bgfx.initCtor(&init);
    init.type = requested;
    // Same rule as the windowed path: on Windows/Linux bgfx must not swap the
    // failed Vulkan for Direct3D (it can init surfaceless too). A failure
    // returns false and the caller's invisible-window path applies the
    // windowed policy (Vulkan, then OpenGL). macOS keeps bgfx's default.
    init.fallback = renderer_select.bgfxFallback(desktop_policy, .initial);
    // No backbuffer/swapchain exists, so the resolution MUST be 0×0 (bgfx:
    // "resolution of non-existing backbuffer can't be larger than 0x0!"). The
    // real render size lives on the offscreen framebuffer created below.
    init.swapChain.width = 0;
    init.swapChain.height = 0;
    init.reset = bgfx.ResetFlags_None;
    init.swapChain.ndt = null;
    init.swapChain.nwh = null; // ← surfaceless
    init.platformData.context = null;
    init.platformData.queue = null;
    init.platformData.type = .Default;
    bgfx_callback.install(&init);

    if (!bgfx.init(&init)) {
        std.log.err("bgfx: headless init failed (no {s} device available?)", .{@tagName(init.type)});
        return false;
    }
    // D4 (#176): log requested/actual; a `Noop` or shader-less start is a
    // failed init (the caller falls back to the invisible window).
    if (!acceptInitRenderer(init.type)) return false;

    // The primary view has no swapchain to present to — bind it to an offscreen
    // RGBA framebuffer instead. Clamp-sampled so the capture path reads a clean
    // image. `getViewClear`/rect are set here exactly as the windowed paths do.
    const flags: u64 = bgfx.SamplerFlags_UClamp | bgfx.SamplerFlags_VClamp;
    headless_fb = bgfx.createFrameBuffer(@intCast(w), @intCast(h), .RGBA8, flags);
    // `bgfx.init` succeeding only proves the surfaceless DEVICE came up — the
    // offscreen framebuffer can still fail (driver/VRAM limits). Guard it: every
    // "is headless active" check keys off `headless_fb.idx != INVALID`, so
    // returning true here would bind view 0 to an invalid FB and silently capture
    // garbage. Tear the context down (don't leak it) and fail honestly.
    if (headless_fb.idx == std.math.maxInt(u16)) {
        std.log.err("bgfx: headless offscreen framebuffer creation failed ({d}x{d})", .{ w, h });
        bgfx.shutdown();
        frame_counter.global.reset();
        return false;
    }

    gfx.shaderMaterialContextStarted();

    gfx.gpuProfileContextStarted();

    // Both init and the framebuffer succeeded — commit the window globals now.
    screen_w = w;
    screen_h = h;
    surface_valid = true;
    // Keep `current_reset` truthful: init was given `ResetFlags_None` above
    // (there is no swapchain for the vsync bit to mean anything), but the
    // module default carries `RESET_VSYNC`. Without this sync, the first
    // `setVsync(false)` — which the generated loop issues on every
    // `--uncapped` run — saw a stale "vsync on" and re-issued `bgfx.reset`
    // (#54). With it, `setVsync(false)` is an early-return no-op.
    current_reset = bgfx.ResetFlags_None;

    // EVERY bgfx view — all 256 of them — defaults to the BACKBUFFER, and a
    // surfaceless run has none. The first draw submitted into a view still on
    // that default trips, in the Vulkan backend:
    //
    //     renderer_vk.cpp: BX_ASSERT(isValid(_fbh) || NULL != m_backBuffer.m_nwh
    //                              , "Rendering to backbuffer in headless mode.")
    //
    // which `bx::debugBreak()`s the process. That is the labelle-bgfx#61 crash:
    // a real game died ~2 frames into gameplay with `STATUS_BREAKPOINT` and a
    // silent stderr, because its Dear ImGui overlay submits on its OWN
    // dedicated view (200) that nothing here binds — the imgui bridge lives in
    // labelle-imgui and has no idea a run may be surfaceless. It only draws
    // once the overlay has content, which is exactly why the crash landed two
    // frames into gameplay rather than at startup, and why the fixed-scene
    // probes never caught it.
    //
    // So make the offscreen framebuffer this run's BACKBUFFER STAND-IN for the
    // whole view range: any view this backend does not own — the imgui overlay,
    // a plugin's own view — now lands in the captured image instead of asserting.
    // This is a DEFAULT, not an override: every view this backend does own
    // re-binds itself at use (`render_target.create`, `applyPostPass`,
    // `openCameraSegment`), and a windowed run never calls this at all.
    //
    // It also subsumes the older, narrower #51 fix (point just the per-camera
    // viewport band at the capture framebuffer) — `setBackbufferSubstitute`
    // records the handle for the camera band AND sweeps the range.
    gfx.setBackbufferSubstitute(headless_fb);
    bgfx.setViewClear(0, 0x0001 | 0x0002, clear_color, 1.0, 0);
    bgfx.setViewRect(0, 0, 0, @intCast(w), @intCast(h), 0.0, 1.0);
    return true;
}

/// Whether the TRUE-surfaceless headless path (`initHeadless`, #36) may be
/// attempted at all, per `LABELLE_HEADLESS_SURFACELESS` (labelle-bgfx#61).
///
/// Default (unset) is `true` — surfaceless stays the preferred `--headless`
/// path, since it is the only one that works with no display server. Setting
/// the var to any falsy spelling (`0`, `false`, `no`, `off`, or empty) declines
/// it, and the caller falls back to the invisible GLFW window.
///
/// Split out from `initHeadless` so the accept/reject policy is unit-testable
/// (see `parseSurfacelessOptOut`) without a process environment or a GPU.
pub fn surfacelessEnabled() bool {
    if (is_android) return true; // env vars are never set for an Android activity
    const raw = getenv("LABELLE_HEADLESS_SURFACELESS") orelse return true;
    return !parseSurfacelessOptOut(std.mem.span(raw));
}

/// Pure half of `surfacelessEnabled`: true when `raw` spells "off".
///
/// The falsy set is deliberately generous. This knob is reached for by someone
/// whose headless run is already broken, often from a CI YAML or a shell they
/// don't control the conventions of; having `LABELLE_HEADLESS_SURFACELESS=false`
/// silently mean "yes, stay surfaceless" would be a cruel second failure. An
/// EMPTY value counts as off too, matching `envTruthy`'s "set but empty is not
/// set" rule for the other `LABELLE_*` flags.
fn parseSurfacelessOptOut(raw: []const u8) bool {
    if (raw.len == 0) return true;
    inline for (.{ "0", "false", "no", "off" }) |falsy| {
        if (std.ascii.eqlIgnoreCase(raw, falsy)) return true;
    }
    return false;
}

/// The color attachment of the headless offscreen framebuffer (#36) — for a
/// capture harness that reads pixels back directly (blit + `readTexture`) rather
/// than through the async `takeScreenshot`/`.tga` path. Returns an INVALID
/// handle when not running headless.
pub fn headlessColorTexture() bgfx.TextureHandle {
    if (headless_fb.idx == std.math.maxInt(u16)) return .{ .idx = std.math.maxInt(u16) };
    return bgfx.getTexture(headless_fb, 0);
}

extern "c" fn fwrite(ptr: [*]const u8, size: usize, nmemb: usize, stream: *std.c.FILE) usize;

/// True when running under `initHeadless` (#36) — a surfaceless run with no
/// window, rendering into an offscreen framebuffer. The generated loop uses this
/// to choose the headless capture path (`captureHeadless`) over `takeScreenshot`.
pub fn isSurfaceless() bool {
    return headless_fb.idx != INVALID_HANDLE;
}

/// Capture the headless offscreen framebuffer (#36) to an uncompressed 32-bit
/// TGA. Like bgfx's windowed `takeScreenshot` (which lets bgfx append the
/// extension), a `.tga` suffix is appended to `path` only if absent, so the same `--screenshot`
/// value yields the same filename windowed or headless. Returns false if not
/// headless, the GPU→CPU readback never lands, the path is too long, or the file
/// can't be written.
///
/// This is the headless counterpart to `takeScreenshot`: bgfx's
/// `requestScreenShot` only captures WINDOW/backbuffer framebuffers, so the
/// offscreen FB is read back with the blit + `readTexture` path (the one the
/// mirror/headless probes prove) and the file is written here. Advances a few
/// frames of its own to let the readback complete, so call it at a frame
/// boundary — typically once at the end of a headless run.
///
/// Only the Vulkan/Metal renderers `initHeadless` forces are top-left origin, so
/// the TGA is written top-down (descriptor 0x28) and comes out upright.
pub fn captureHeadless(path: [:0]const u8) bool {
    if (headless_fb.idx == INVALID_HANDLE) return false;
    if (screen_w <= 0 or screen_h <= 0) return false;
    const w: u16 = @intCast(screen_w);
    const h: u16 = @intCast(screen_h);

    const src = bgfx.getTexture(headless_fb, 0);
    const rb = bgfx.createTexture2D(w, h, false, 1, .RGBA8, bgfx.TextureFlags_BlitDst | bgfx.TextureFlags_ReadBack, null, 0);
    if (rb.idx == INVALID_HANDLE) return false;

    const px = heap.allocator.alloc(u8, @as(usize, w) * @as(usize, h) * 4) catch {
        bgfx.destroyTexture(rb);
        return false;
    };

    // Reclaim `px` (the readback DESTINATION) and `rb` (the SOURCE) only once the
    // GPU→CPU copy has completed. If `readTexture` times out, bgfx still holds
    // both for a pending async copy — freeing/destroying them would let a late
    // GPU write hit freed memory (use-after-free). A timeout means a severe GPU
    // stall, so leaking these two on that path is the safe trade.
    var readback_done = false;
    defer if (readback_done) {
        heap.allocator.free(px);
        bgfx.destroyTexture(rb);
    };

    // bgfx API 161 reworked blit to take regions instead of 14 positional
    // args. `TextureRegion.init` is the 2D helper: it leaves `mip`, `z` and
    // `depth` zero, which addresses mip 0 of the only slice a 2D texture has —
    // the same thing the old call spelled out as `0, 0, 0, ... , 1`.
    var dst_region: bgfx.TextureRegion = undefined;
    dst_region.init(rb, 0, 0, @intCast(w), @intCast(h));
    var src_region: bgfx.TextureRegion = undefined;
    src_region.init(src, 0, 0, @intCast(w), @intCast(h));
    bgfx.blit(0, &dst_region, &src_region);
    const ready = bgfx.readTexture(&dst_region, px.ptr);
    var f = bgfx.frame(0);
    var guard: u32 = 0;
    while (f < ready and guard < 64) : (guard += 1) f = bgfx.frame(0);
    if (f < ready) {
        std.log.err("bgfx: headless capture readback never became ready (leaking buffers to avoid a use-after-free)", .{});
        return false;
    }
    readback_done = true;

    // Use the same idempotent TGA suffix handling as the windowed callback.
    var path_buf: [1024:0]u8 = undefined;
    const out_path = @import("screenshot_path.zig").tgaPath(&path_buf, path) catch {
        std.log.err("bgfx: headless capture path too long: {s}", .{path});
        return false;
    };

    const file = std.c.fopen(out_path.ptr, "wb") orelse {
        std.log.err("bgfx: headless capture could not open {s} for writing", .{out_path});
        return false;
    };
    defer _ = std.c.fclose(file);

    // 18-byte TGA header: uncompressed true-color (2), matching dims, 32bpp,
    // descriptor 0x28 = top-down origin + 8 alpha bits.
    var hdr: [18]u8 = @splat(0);
    hdr[2] = 2;
    hdr[12] = @truncate(w);
    hdr[13] = @truncate(w >> 8);
    hdr[14] = @truncate(h);
    hdr[15] = @truncate(h >> 8);
    hdr[16] = 32;
    hdr[17] = 0x28;
    if (fwrite(&hdr, 1, hdr.len, file) != hdr.len) {
        std.log.err("bgfx: headless capture failed writing the TGA header to {s}", .{out_path});
        return false;
    }

    // Readback is RGBA; TGA stores BGRA — swap R/B in place before writing.
    var i: usize = 0;
    while (i < px.len) : (i += 4) {
        const r = px[i];
        px[i] = px[i + 2];
        px[i + 2] = r;
    }
    if (fwrite(px.ptr, 1, px.len, file) != px.len) {
        std.log.err("bgfx: headless capture failed writing {d} pixel bytes to {s}", .{ px.len, out_path });
        return false;
    }
    return true;
}

/// Tear down the gfx-level bgfx resources, then the bgfx context itself.
///
/// Ordering is LOAD-BEARING: `gfx.shutdownPrograms()` destroys the
/// individual resources (sprite program + shaders, the `s_tex` sampler
/// uniform, the 1x1 white texture, the bitmap font atlas, and every
/// uploaded texture in the `texture_handles[]` pool) BEFORE `bgfx.shutdown()`
/// destroys the context. Reversing this double-frees / asserts inside bgfx —
/// `bgfx.shutdown()` invalidates the handles, so a later `destroyTexture`
/// would operate on freed handles. `shutdownPrograms` ALSO resets the
/// lazy-init flags it owns — `shaders_initialized`, `font_atlas_initialized`
/// (via `font.destroyFontAtlas`), and the white-texture / sampler sentinels —
/// so on an Android surface RESTORE the `ensure*` paths re-create everything
/// against the new context. Without that reset the lazy guards would think
/// the resources still exist and the screen would render black/garbage after
/// `APP_CMD_INIT_WINDOW` re-inits bgfx.
///
/// Used both by `closeWindow()` (final teardown) and the Android
/// surface-lost path (`APP_CMD_TERM_WINDOW`), where the context is torn down
/// but the engine state survives for a later restore.
pub fn teardownSurface() void {
    gfx.shutdownPrograms();
    // The imgui bridge owns GPU objects too, and `shutdownPrograms` only
    // covers OUR programs — so tell the bridge to drop its program, sampler
    // uniform and font-atlas texture while this context is still current.
    // This is what makes the Android surface-restore path whole: the engine
    // rebuilds its sprite catalog via `surface_restored_fn`, but nothing
    // told ImGui its atlas had died, so text came back garbled while every
    // sprite rendered correctly (flying-platform-labelle#737).
    //
    // Invalidate, not shut down: the ImGui context (and any font the host
    // added to the atlas) survives, and the bridge's lazy re-init rebuilds
    // the rest on the next render.
    if (comptime gui_enabled) imgui.imgui_bridge_invalidate_textures();
    // Free + forget any pooled render targets before the context dies, so their
    // framebuffers don't leak and no stale id survives into a restored context
    // (Android surface loss; labelle-bgfx#41 review).
    gfx.resetRenderTargets();
    // Release the headless offscreen framebuffer (if any) before the context
    // goes — bgfx.shutdown would otherwise report it as a leaked handle (#384).
    if (headless_fb.idx != INVALID_HANDLE) {
        bgfx.destroyFrameBuffer(headless_fb);
        headless_fb = .{ .idx = INVALID_HANDLE };
    }
    bgfx.shutdown();
    frame_counter.global.reset();
}

pub fn closeWindow() void {
    clearCursorImage();
    _ = setCursorVisible(true);
    // Release the sprite program (+ its shaders), the s_tex sampler
    // uniform, the 1x1 white texture, the font atlas, and any uploaded
    // textures BEFORE bgfx tears down — otherwise bgfx reports these live
    // handles as leaks on clean shutdown (#384). `teardownSurface` enforces
    // the shutdownPrograms-then-shutdown order; it is idempotent
    // (valid-handle guarded), so it is a safe no-op if rendering never
    // initialized. Runs on both the desktop and Android paths.
    teardownSurface();
    if (no_glfw) {
        // No GLFW to tear down; the surface lifecycle is owned by the host
        // (Android NativeActivity glue / the browser canvas). Clear the
        // native-window handle so state is consistent after teardown.
        android_native_window = null;
        glfw_window = null;
        return;
    }
    if (glfw_window) |win| win.destroy();
    glfw.terminate();
    glfw_window = null;
}

pub fn shouldQuit() bool {
    if (is_wasm) {
        // The browser owns the event loop (emscripten_set_main_loop); there is
        // no per-frame close flag. Never request close.
        return false;
    }
    if (is_android) {
        // The Android activity lifecycle (onDestroy) drives shutdown, not
        // a per-frame close flag. Phase 3 (#302) wires the real signal;
        // until then never request close — returning a "should close" here
        // (e.g. before the surface is handed over at startup, when the
        // handle is still null) would exit the main loop immediately.
        return false;
    }
    // Surfaceless (#36): no window means no close event — the run is bounded by
    // a tick count (the capture harness), so never self-terminate here.
    if (headless_fb.idx != INVALID_HANDLE) return false;
    if (glfw_window) |win| return win.shouldClose();
    return true;
}

/// Forwarded from the desktop loop when `game.quit()` flips the engine's
/// `running` flag (e.g. the menu Exit button). Sets GLFW's close flag so the
/// next `shouldQuit()` exits the loop — the engine keeps `quit()`
/// backend-agnostic (it only flips `running`), so without this the bgfx loop
/// only ever exited on the window's own close button and Exit did nothing.
///
/// Every call also records the request (`quitRequested`). That is how the
/// platform shells without a GLFW window see it: on Android the generated
/// `gameFrame` forwards `game.quit()` here, and labelle-android's runtime
/// polls `quitRequested()` after each frame (`setQuitQuery`, registered by the
/// generated `android_main`) and asks the platform to close the app.
/// `shouldQuit` stays false there — the loop ends when the platform destroys
/// the app, not on this flag (FP#979).
pub fn requestQuit() void {
    quit_requested.store(true, .release);
    if (no_glfw) return;
    if (glfw_window) |win| win.setShouldClose(true);
}

/// Process-wide: once the game has quit it never un-quits (the engine has no
/// "resume after quit"). Atomic only for safety; the writer (the game's frame)
/// and the reader (the shell's loop) are the same thread on Android.
var quit_requested = std.atomic.Value(bool).init(false);

/// Has the game asked to quit (`requestQuit`)? Polled by platform shells that
/// own the loop but have no GLFW close flag (the Android shell).
pub fn quitRequested() bool {
    return quit_requested.load(.acquire);
}

test "requestQuit records the request for shells without a GLFW window" {
    // No window exists in the unit test (`glfw_window == null`), so this also
    // proves the GLFW half is skipped safely.
    try std.testing.expect(!quitRequested());
    requestQuit();
    try std.testing.expect(quitRequested());
    quit_requested.store(false, .release);
}

pub fn setTargetFPS(fps: i32) void {
    target_fps_val = fps;
}

// ── `labelle run` automation knobs (assembler#361) ─────────────────────
// The CLI surfaces `--headless` / `--uncapped` / `--ticks=N` as the env
// vars below (set by labelle-cli; `--uncapped` and `--ticks` both imply
// `--headless`). The generated desktop loop reads these via the helpers
// here to: run the GLFW window unmapped (headless — see `initWindowDesktop`),
// disable vsync so the loop runs flat-out (uncapped), and break after N
// frames (ticks). bgfx keeps the real GLFW/bgfx loop (it needs a native
// surface to render + read the backbuffer for `--screenshot`), so
// "headless" here means an
// invisible window rather than a truly windowless run. libc `getenv` keeps
// the helpers self-contained (Zig 0.16 dropped `std.posix.getenv`); on
// Android these env vars are never set, so all three fold to their defaults.
extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

fn envTruthy(name: [*:0]const u8) bool {
    if (is_android) return false;
    if (getenv(name)) |raw| return std.mem.span(raw).len > 0;
    return false;
}

/// True when `labelle run --headless` (or `--uncapped`/`--ticks`, which
/// imply it) was passed. The desktop loop uses this to create the window
/// hidden via `setConfigFlags`.
pub fn isHeadless() bool {
    return envTruthy("LABELLE_HEADLESS");
}

/// True when `--uncapped` was passed (only honoured under `--headless`).
/// The desktop loop turns vsync off so the loop is not display-paced.
pub fn isUncapped() bool {
    return isHeadless() and envTruthy("LABELLE_HEADLESS_UNCAPPED");
}

/// Frame count after which the desktop loop should exit cleanly, or 0 for
/// "run until closed" (the default / non-headless case). Parsed from
/// `LABELLE_HEADLESS_TICKS`; a malformed value degrades to 0 (run forever)
/// rather than crashing the game.
pub fn headlessTicks() u64 {
    if (!isHeadless()) return 0;
    if (is_android) return 0;
    const raw = getenv("LABELLE_HEADLESS_TICKS") orelse return 0;
    return std.fmt.parseInt(u64, std.mem.span(raw), 10) catch 0;
}

/// Fixed simulation timestep in seconds (`LABELLE_FIXED_DT=0.0166667`), or
/// `null` for "measure the real frame period" — today's default, which is
/// what every normal run keeps (labelle-bgfx#59).
///
/// Why: the measured `dt` below is CORRECT for gameplay (see the
/// `frameDuration` comment — a hardcoded 0.016 tied game speed to the frame
/// rate), but it makes a run non-reproducible frame-for-frame: tick N covers
/// a different slice of simulated time on every run, so anything that indexes
/// state by tick (golden-snapshot regression testing, the capability
/// `--headless` + `--screenshot` otherwise unlocks) can never match run to
/// run. Pinning `dt` plus a bounded `--ticks` gives a run that is
/// reproducible by construction.
///
/// Deliberately NOT gated on `isHeadless()`, unlike `isUncapped()`: a
/// developer regenerating golden files locally has a window open, and a
/// deterministic windowed run must reproduce the headless one exactly.
///
/// An absent, malformed, non-positive, or non-finite value all degrade to
/// `null` (= today's behaviour) rather than crashing the game, the same way
/// `headlessTicks` degrades a malformed count to 0. The optional means
/// "unset" is representable without stealing a sentinel from the value space.
pub fn fixedDt() ?f32 {
    // Android is NOT excluded (labelle-assembler#737). An activity launched
    // normally inherits zygote's environment, so this is `null` there for the
    // same reason it is on a desktop run with the knob unset — but a
    // `debuggable` APK can be given a real environment by the platform's
    // `wrap.<package>` property, which is the supported way to hand a device
    // build the same `LABELLE_*` knobs the desktop path already honours.
    // Hard-wiring `null` here made on-device verification fall back to
    // `adb screencap` at wall-clock times, which can pin neither the frame nor
    // the colour. `getenv` on bionic is the same libc call as everywhere else.
    const raw = getenv("LABELLE_FIXED_DT") orelse return null;
    return parseFixedDt(std.mem.span(raw));
}

/// Look up a `LABELLE_*` knob in the text of a device knob file
/// (labelle-assembler#737).
///
/// The generated Android `main.zig` reads an optional `labelle_env` file from
/// the activity's own internal data dir and asks this for each knob. That file
/// exists because the ENVIRONMENT channel is not always available on Android:
/// an activity launched normally inherits zygote's environment, and the one
/// property that can replace it (`wrap.<package>`) is refused by SELinux on
/// some devices and caps its value at 92 bytes where it is allowed. Writing the
/// app's private dir needs `run-as`, which the platform grants only for a
/// `debuggable` APK — so the channel is gated on the same opt-in.
///
/// Format: one `KEY=VALUE` per line; `#` starts a comment line; surrounding
/// whitespace is trimmed from both key and value. First match wins. Lives here
/// rather than in the template so the parse is unit-testable without a device.
pub fn knobFromText(text: []const u8, name: []const u8) ?[]const u8 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        if (!std.mem.eql(u8, std.mem.trim(u8, line[0..eq], " \t"), name)) continue;
        return std.mem.trim(u8, line[eq + 1 ..], " \t");
    }
    return null;
}

/// `parseFixedDt` for callers outside this file (the generated Android main
/// applies the SAME accept/reject policy to a knob-file value as `fixedDt`
/// applies to the environment, so the two channels cannot disagree).
pub fn parseFixedDtKnob(raw: []const u8) ?f32 {
    return parseFixedDt(raw);
}

/// Read ONE `LABELLE_*` knob from the process environment
/// (labelle-assembler#737).
///
/// The Android main resolves each knob independently — environment first
/// (desktop parity), then the device knob file — because a path delivered by
/// one channel and a delay delivered by the other is a legitimate
/// combination. Resolving the whole screenshot request from whichever channel
/// happened to carry the PATH silently drops the other channel's delay.
///
/// An empty value is reported as UNSET, matching `screenshot_request.parse`
/// (which treats `LABELLE_SCREENSHOT_PATH=` as "no request") — otherwise an
/// exported-but-empty variable would mask a perfectly good file knob.
pub fn knobFromEnv(name: [*:0]const u8) ?[]const u8 {
    const raw = getenv(name) orelse return null;
    const value = std.mem.span(raw);
    if (value.len == 0) return null;
    return value;
}

/// `LABELLE_SCREENSHOT_AFTER_SEC`'s accept/reject policy, shared by the
/// environment channel and the device knob file (labelle-assembler#737).
///
/// Rejects — rather than clamping — anything that cannot schedule a capture:
///
///   * unparseable text,
///   * negatives (the engine's own env parser clamps these to 0; we agree by
///     returning null, and the caller's default is 0),
///   * NaN, and
///   * **infinity**, which is the dangerous one. `inf` parses cleanly and is
///     not negative, so a naive `>= 0` check lets it through — and then the
///     gate `elapsed_sec >= after_sec` can never be true, so the run captures
///     NOTHING and the harness waits out its timeout with no diagnostic. Same
///     trap `parseFixedDt` guards with `isFinite`.
pub fn parseAfterSecKnob(raw: []const u8) ?f32 {
    const secs = std.fmt.parseFloat(f32, raw) catch return null;
    // `secs >= 0` is already false for NaN; `isFinite` adds the `inf` reject.
    if (!(secs >= 0.0) or !std.math.isFinite(secs)) return null;
    return secs;
}

/// Does a RELATIVE knob path escape the directory it is resolved against?
/// (labelle-assembler#737)
///
/// `LABELLE_SCREENSHOT_PATH=shot` is resolved against the activity's own
/// internal data dir, so the raw value is concatenated onto a directory the
/// app can write. Without this check `../shared_prefs/state` resolves to a
/// real, writable file OUTSIDE the capture area and the screenshot clobbers
/// it. The knob is a verification aid; it must not be a way to overwrite an
/// arbitrary app-private file.
///
/// Reported as escaping:
///   * empty, or absolute (`/...`) — an absolute path is a different case and
///     is handled by the caller, not here;
///   * any path whose `..` components walk at or above the base dir;
///   * a path that resolves to the base dir itself (`.`, `a/..`) — it names a
///     directory, not a capture file.
///
/// `.` and empty components (`a//b`) are ignored, as the kernel ignores them.
pub fn relativeKnobPathEscapes(rel: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return true;
    var depth: usize = 0;
    var parts = std.mem.splitScalar(u8, rel, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (depth == 0) return true;
            depth -= 1;
            continue;
        }
        depth += 1;
    }
    // depth 0 means the path resolved back to the base directory itself.
    return depth == 0;
}

/// Pure half of `fixedDt` — split out so the accept/reject policy is testable
/// without a process environment (the tests below drive it directly).
fn parseFixedDt(raw: []const u8) ?f32 {
    const secs = std.fmt.parseFloat(f32, raw) catch return null;
    // `secs > 0` is already false for NaN, so this rejects NaN, 0 and
    // negatives (all of which would freeze or reverse the sim); `isFinite`
    // additionally rejects `inf`, which parses fine but would blow up physics
    // on the first tick.
    if (!(secs > 0.0) or !std.math.isFinite(secs)) return null;
    return secs;
}

/// 1-based frame index on which a delayed screenshot (`--screenshot
/// --after=<sec>`, labelle-cli#227) must fire when the run is on a FIXED
/// timestep (labelle-bgfx#59).
///
/// Why this exists: pinning `dt` makes per-tick world state reproducible, but
/// the generated loop's capture gate schedules off WALL CLOCK (`engine.nowNs`
/// since the loop started). A fast machine therefore reaches a different tick
/// than a slow one before the delay expires, so the captured image still
/// differs run to run — deterministic state, non-deterministic capture point,
/// and the golden-image regression testing #59 set out to unlock still
/// doesn't work. Translating the delay into a frame index removes the last
/// wall-clock dependency from the capture path. Only used when `fixedDt()`
/// returned a value; the measured-dt default keeps the wall-clock gate.
///
/// Rounding is CEIL. `after_sec` rarely divides evenly by `dt`, and which
/// frame lands in the golden has to be decided by a stated rule rather than
/// by luck: ceil means "the first frame whose accumulated simulated time has
/// REACHED after_sec", so the capture is never EARLIER than the instant asked
/// for. The result is clamped to >= 1 because the caller tests it AFTER that
/// frame's `g.tick`, so frame 1 has already simulated one `dt` — which also
/// makes `--after=0` capture on frame 1, exactly like the wall-clock gate.
///
/// Degenerate inputs saturate to `maxInt(u64)` — "never fires" — which is
/// precisely what the wall-clock gate does with them (`elapsed >= inf` and
/// `elapsed >= nan` are both never true). Saturating also keeps the absurd
/// cases away from `@intFromFloat`, whose out-of-range conversion is illegal
/// behaviour in safe builds. `fixed_dt_sec` comes from `fixedDt()` and is
/// therefore already positive and finite; the guard covers a direct caller.
pub fn captureFrameFor(after_sec: f32, fixed_dt_sec: f32) u64 {
    if (!std.math.isFinite(after_sec)) return std.math.maxInt(u64);
    if (!(fixed_dt_sec > 0.0) or !std.math.isFinite(fixed_dt_sec)) return std.math.maxInt(u64);
    // A negative delay is nonsense but harmless — floor it at 0 so it means
    // "capture immediately" (frame 1) rather than producing a 0th frame.
    const frames = @ceil(@max(after_sec, 0.0) / fixed_dt_sec);
    // 1e18 is far past any real run and well inside f32's exactly-representable
    // integer range; the negated comparison also catches a `frames` that came
    // out infinite from a tiny `dt`.
    if (!(frames < 1.0e18)) return std.math.maxInt(u64);
    return @max(@as(u64, @intFromFloat(frames)), 1);
}

// ── Frame timing ───────────────────────────────────────────────────────
// bgfx has no built-in frame timer, so we measure the real frame period
// with a monotonic clock. The generated frame loop derives `dt` from this so the sim is
// frame-rate-INDEPENDENT. Previously the bgfx templates hardcoded
// `dt = 0.016`, which tied game speed to the frame rate — vsync-off at
// e.g. 300 FPS ran the sim ~3x too fast (workers walked too quickly).
// `std.time.nanoTimestamp`/`Instant` were removed in Zig 0.16; libc
// `clock_gettime(CLOCK_MONOTONIC)` is the portable replacement (same
// approach as the engine's `nowNs`).
var last_frame_ns: i128 = 0;
// Cross-platform monotonic clock. Each OS's externs live INSIDE its
// `comptime`-folded `switch` arm so the other platform's symbols are never
// referenced — bare libc `clock_gettime` would otherwise fail to link a
// Windows game exe (Cursor Bugbot flagged this; `std.time.Timer`/`Instant`
// aren't available in Zig 0.16 to replace it).
fn monotonicNs() i128 {
    switch (builtin.target.os.tag) {
        .windows => {
            const k32 = struct {
                extern "kernel32" fn QueryPerformanceCounter(c: *u64) callconv(.winapi) c_int;
                extern "kernel32" fn QueryPerformanceFrequency(f: *u64) callconv(.winapi) c_int;
            };
            var counter: u64 = 0;
            var freq: u64 = 0;
            _ = k32.QueryPerformanceCounter(&counter);
            _ = k32.QueryPerformanceFrequency(&freq);
            if (freq == 0) return 0;
            return @divTrunc(@as(i128, counter) * std.time.ns_per_s, @as(i128, freq));
        },
        else => {
            const Timespec = extern struct { sec: i64, nsec: i64 };
            const libc = struct {
                extern "c" fn clock_gettime(clk: c_int, tp: *Timespec) c_int;
            };
            const clk_id: c_int = switch (builtin.target.os.tag) {
                .macos, .ios, .watchos, .tvos => 6, // _CLOCK_MONOTONIC
                else => 1, // CLOCK_MONOTONIC (Linux/Android)
            };
            var ts: Timespec = .{ .sec = 0, .nsec = 0 };
            if (libc.clock_gettime(clk_id, &ts) != 0) return 0;
            return @as(i128, ts.sec) * std.time.ns_per_s + @as(i128, ts.nsec);
        },
    }
}

/// Real elapsed seconds since the previous `frameDuration` call. Returns a
/// sane 1/60 on the first call (no baseline yet). The generated loop
/// clamps this (e.g. `min(dt, 4/target_fps)`) to avoid a post-stall spike.
pub fn frameDuration() f64 {
    const now = monotonicNs();
    // A failed reading (0) must not become the new baseline — keep the last
    // good one so the next frame measures a real delta rather than a giant
    // since-epoch span.
    if (now == 0) return 1.0 / 60.0;
    defer last_frame_ns = now;
    if (last_frame_ns == 0 or now <= last_frame_ns) return 1.0 / 60.0;
    return @as(f64, @floatFromInt(now - last_frame_ns)) / @as(f64, std.time.ns_per_s);
}

// Canvas-scoped browser cursor controls; linked only on wasm.
extern "c" fn labelle_web_cursor_visible(visible: c_int) c_int;
extern "c" fn labelle_web_cursor_over() c_int;

/// Show/restore the system pointer, or hide it for a game-drawn cursor.
/// Returns false without a desktop window/browser canvas (including Android
/// and surfaceless runs). Calls before init are not queued. Hiding does NOT
/// lock or warp the pointer, so input coordinates and click targeting stay
/// unchanged. Call on the window thread, after init. Restore before removing
/// the game's overlay; closeWindow also restores the browser's prior style.
pub fn setCursorVisible(visible: bool) bool {
    if (is_android) return false;
    if (is_wasm) return labelle_web_cursor_visible(@intFromBool(visible)) != 0;
    const win = glfw_window orelse return false;
    win.setInputMode(.cursor, if (visible) .normal else .hidden) catch return false;
    return true;
}

/// Install a desktop cursor from tightly packed RGBA8 pixels, with a
/// top-left origin and a hotspot inside the image. GLFW copies the pixels.
/// Call on the window thread. A failed replacement leaves the old cursor
/// in place. Returns false when the surface has no native cursor.
pub fn setCursorImage(image_width: i32, image_height: i32, rgba: []const u8, hotspot_x: i32, hotspot_y: i32) bool {
    if (no_glfw) return false;
    const win = glfw_window orelse return false;
    if (image_width <= 0 or image_height <= 0 or hotspot_x < 0 or hotspot_y < 0 or
        hotspot_x >= image_width or hotspot_y >= image_height) return false;
    // zglfw calculates the same byte count using signed 32-bit arithmetic.
    const stride = std.math.mul(i32, image_width, 4) catch return false;
    const size = std.math.mul(i32, stride, image_height) catch return false;
    if (rgba.len != @as(usize, @intCast(size))) return false;

    const cursor = glfw.Cursor.create(image_width, image_height, rgba, hotspot_x, hotspot_y) catch return false;
    win.setCursor(cursor);
    if (native_cursor) |old| old.destroy();
    native_cursor = cursor;
    return true;
}

/// Restore the system's default cursor and release the installed image.
pub fn clearCursorImage() void {
    if (no_glfw) return;
    const cursor = native_cursor orelse return;
    if (glfw_window) |win| win.setCursor(null);
    cursor.destroy();
    native_cursor = null;
}

/// Whether a custom pointer should be drawn: the pointer is over the focused
/// game window/canvas. False on touch-only Android and without a window.
/// Use this each draw frame to restore the system pointer when focus is lost.
/// Browser touch events are excluded (CSS :hover can remain stuck after taps).
pub fn isCursorOverWindow() bool {
    if (is_android) return false;
    if (is_wasm) return labelle_web_cursor_over() != 0;
    const win = glfw_window orelse return false;
    return win.getAttribute(.hovered) and win.getAttribute(.focused);
}

// Browser Fullscreen API shim (`src/web_fullscreen.c`, wasm graph only). Only
// referenced from `is_wasm` branches, so the other targets never analyze them.
extern "c" fn labelle_web_fullscreen_set(on: c_int) void;
extern "c" fn labelle_web_fullscreen_is() c_int;
extern "c" fn labelle_web_fullscreen_available() c_int;

/// Can the fullscreen switch do anything here? Desktop can when there is a
/// window: a surfaceless/headless run has none, so `setFullscreen` would be
/// ignored. Android is permanently fullscreen, so there is nothing to switch. The web asks the
/// browser (`document.fullscreenEnabled`), which says no on iPhone Safari and
/// in an iframe without `allowfullscreen` (labelle-bgfx#99). The frame loop
/// reports this to the engine so a settings UI can grey its option out.
pub fn fullscreenAvailable() bool {
    if (is_android) return false;
    if (is_wasm) return labelle_web_fullscreen_available() != 0;
    return glfw_window != null;
}

/// Query whether the window is currently fullscreen. Android is always
/// fullscreen; desktop asks GLFW whether the window is bound to a monitor; the
/// web asks the DOM, reporting an in-flight request as its target
/// (`web_fullscreen.c`).
pub fn isFullscreen() bool {
    if (is_android) return true;
    if (is_wasm) return labelle_web_fullscreen_is() != 0;
    const win = glfw_window orelse return false;
    return win.getMonitor() != null;
}

/// Switch to fullscreen (`on=true`) or windowed (`on=false`). Android is
/// permanently fullscreen, so this is a no-op there; the web asks the browser
/// (`web_fullscreen.c` — asynchronous, and it needs recent user activation).
/// GLFW has no toggle primitive: going fullscreen binds the window to the
/// active monitor at its current video mode (saving the windowed
/// geometry first); going windowed restores the saved geometry.
///
/// The saved windowed geometry uses GLFW's LOGICAL screen coordinates
/// (`getSize`/`getPos`), and `setMonitor` takes the monitor's video `mode`
/// dimensions — both correct in GLFW's coordinate space. The resulting
/// PHYSICAL framebuffer change is picked up by `ensureSurface()` on the next
/// `beginFrame` (the frame loop drains this fullscreen request before
/// `beginFrame` in the same frame), which resets the bgfx swapchain to the
/// new framebuffer size — so no resize is done here.
pub fn setFullscreen(on: bool) void {
    // The web goes through the browser's Fullscreen API on the whole page
    // (labelle-bgfx#99); the page's sizing script refits the canvas.
    if (is_wasm) return labelle_web_fullscreen_set(@intFromBool(on));
    if (no_glfw) return; // Android is permanently fullscreen
    const win = glfw_window orelse return;
    const already = win.getMonitor() != null;
    if (already == on) return;
    if (on) {
        // Remember where the window was so we can come back to it.
        const pos = win.getPos();
        const size = win.getSize();
        windowed_x = pos[0];
        windowed_y = pos[1];
        windowed_w = size[0];
        windowed_h = size[1];
        const monitor = activeMonitor() orelse return;
        const mode = glfw.getVideoMode(monitor) catch return;
        win.setMonitor(monitor, 0, 0, mode.width, mode.height, mode.refresh_rate);
    } else {
        win.setMonitor(null, windowed_x, windowed_y, windowed_w, windowed_h, 0);
    }
}

/// Desktop window content size in GLFW screen coordinates (points on Retina).
pub fn windowedSize() ?[2]i32 {
    if (no_glfw) return null;
    const win = glfw_window orelse return null;
    if (win.getMonitor() != null) return null;
    return win.getSize();
}

pub const Resolution = struct { width: i32, height: i32 };

const DesktopMonitor = if (no_glfw) anyopaque else glfw.Monitor;

/// In fullscreen GLFW owns the monitor association. In windowed mode use
/// the monitor containing the largest portion of the window.
fn activeMonitor() ?*DesktopMonitor {
    if (no_glfw) return null;
    const win = glfw_window orelse return null;
    if (win.getMonitor()) |monitor| return monitor;
    const pos = win.getPos();
    const size = win.getSize();
    var best = glfw.getPrimaryMonitor();
    var best_overlap: i64 = 0;
    for (glfw.getMonitors()) |monitor| {
        const origin = monitor.getPos();
        const mode = glfw.getVideoMode(monitor) catch continue;
        const w = @max(0, @min(pos[0] + size[0], origin[0] + mode.width) - @max(pos[0], origin[0]));
        const h = @max(0, @min(pos[1] + size[1], origin[1] + mode.height) - @max(pos[1], origin[1]));
        const overlap = @as(i64, w) * h;
        if (overlap > best_overlap) {
            best_overlap = overlap;
            best = monitor;
        }
    }
    return best;
}

fn distinctResolutions(allocator: std.mem.Allocator, modes: anytype) ![]Resolution {
    var result: std.ArrayList(Resolution) = .empty;
    defer result.deinit(allocator);
    for (modes) |mode| {
        const size: Resolution = .{ .width = mode.width, .height = mode.height };
        for (result.items) |old| {
            if (std.meta.eql(old, size)) break;
        } else try result.append(allocator, size);
    }
    return result.toOwnedSlice(allocator);
}

/// Fullscreen sizes advertised by the active monitor, in GLFW screen
/// coordinates. Refresh rates and color depths sharing a size appear once.
/// Caller owns the slice. Empty on web, Android or without a desktop window.
pub fn monitorResolutions(allocator: std.mem.Allocator) ![]Resolution {
    if (no_glfw) return &.{};
    const monitor = activeMonitor() orelse return &.{};
    return distinctResolutions(allocator, try glfw.getVideoModes(monitor));
}

/// Select an advertised mode while fullscreen. Keep the windowed geometry
/// saved by setFullscreen, so exiting restores the original window.
pub fn setFullscreenResolution(size: Resolution) bool {
    if (no_glfw) return false;
    const win = glfw_window orelse return false;
    const monitor = win.getMonitor() orelse return false;
    const modes = glfw.getVideoModes(monitor) catch return false;
    for (modes) |mode| {
        if (mode.width == size.width and mode.height == size.height) {
            win.setMonitor(monitor, 0, 0, size.width, size.height, -1); // GLFW_DONT_CARE refresh rate
            const actual = glfw.getVideoMode(monitor) catch return false;
            return actual.width == size.width and actual.height == size.height;
        }
    }
    return false;
}

extern "c" fn glfwGetMonitorWorkarea(monitor: *DesktopMonitor, x: *i32, y: *i32, w: *i32, h: *i32) void;

/// Largest window content rectangle on the active monitor, excluding OS
/// bars and window decorations. Independent of its fullscreen mode list.
pub fn windowedWorkArea() ?[4]i32 {
    if (no_glfw) return null;
    const win = glfw_window orelse return null;
    if (win.getMonitor() != null) return null;
    const monitor = activeMonitor() orelse return null;
    var area: [4]i32 = undefined;
    glfwGetMonitorWorkarea(monitor, &area[0], &area[1], &area[2], &area[3]);
    const frame = win.getFrameSize();
    return .{ area[0] + frame[0], area[1] + frame[1], area[2] - frame[0] - frame[2], area[3] - frame[1] - frame[3] };
}

pub fn setWindowedSize(w: i32, h: i32) bool {
    if (no_glfw) return false;
    const area = windowedWorkArea() orelse return false;
    if (w <= 0 or h <= 0 or w > area[2] or h > area[3]) return false;
    const win = glfw_window orelse return false;
    const pos = win.getPos();
    win.setPos(std.math.clamp(pos[0], area[0], area[0] + area[2] - w), std.math.clamp(pos[1], area[1], area[1] + area[3] - h));
    win.setSize(w, h);
    return true;
}

/// Enable/disable vsync at runtime. The generated frame loop drains the
/// engine's `takeVsyncRequest()` and forwards the value here (mirrors
/// `setFullscreen`). Vsync is just the `BGFX_RESET_VSYNC` bit in the reset
/// flags — flip it and re-issue `bgfx.reset` at the current size. Works on
/// every bgfx platform (desktop Metal/GL/D3D, Android GLES). `.Count`
/// keeps the current backbuffer format.
pub fn setVsync(on: bool) void {
    const want: u32 = if (on) RESET_VSYNC else 0;
    if ((current_reset & RESET_VSYNC) == want) return; // already in that mode
    current_reset = (current_reset & ~RESET_VSYNC) | want;
    // TRUE-surfaceless runs (`initHeadless`, #36) have NO swapchain: bgfx is in
    // headless mode (`nwh == null` ⇒ `m_headless`) and a `bgfx.reset` with a
    // non-zero size trips its Debug assert — "Running in headless mode,
    // resolution of non-existing backbuffer can't be larger than 0x0!"
    // (bgfx_p.h, #54; ReleaseFast compiled the assert out, which is why only
    // Debug headless runs died). Vsync paces presentation and there is nothing
    // to present, so record the flag above and skip the reset. `screen_w/h`
    // hold the OFFSCREEN framebuffer size here, so the `> 0` guard alone does
    // not cover this. Windowed runs (including the invisible-window
    // `--headless` fallback, which has a real swapchain) are unchanged.
    if (isSurfaceless()) {
        std.log.debug("bgfx: setVsync({}) ignored — surfaceless headless run has no swapchain", .{on});
        return;
    }
    // A null swap chain means "leave the main window alone, apply only the
    // device/frame globals" — which is exactly what a vsync toggle wants. The
    // old signature forced us to re-pass `screen_w/h` here even though neither
    // changed, and that redundancy is what tripped #54's headless assert.
    resetBackbuffer(current_reset, null);
}

// ── Window icon (labelle-cli#359) ────────────────────────────────────────
//
// The runtime half of the app-icon story: the assembler embeds the project's
// `app_icon` (or its bundled default) into the generated `main.zig` and, after
// `initWindow`, calls `setWindowIconPng` behind `@hasDecl(window, ...)` — so a
// game generated against an older bgfx (no decl) still builds, and a backend
// without GLFW pays nothing. Per target:
//   - Windows / X11: `glfwSetWindowIcon` sets the title-bar + taskbar icon.
//   - macOS: a NO-OP. GLFW documents that Cocoa ignores window icons — the
//     Dock/Finder icon comes from the `.app` bundle (`labelle bundle`, cli#362).
//   - Android / wasm: NO-OP — no GLFW; the launcher icon (APK mipmaps) and the
//     page favicon are packaging concerns, not the window's.
//   - Wayland: GLFW has no protocol for it and reports
//     GLFW_FEATURE_UNAVAILABLE; harmless, and Linux maps to X11 here anyway
//     (see platform.zig).
// Frame preparation (size table + box downscale) lives in `window_icon.zig`,
// pure Zig, so it is unit-tested on the host without a window or a GPU.

const window_icon = @import("window_icon.zig");

/// True where `glfwSetWindowIcon` actually does something: a GLFW desktop
/// target other than macOS. Everything below folds to a no-op elsewhere.
const window_icon_supported = !no_glfw and builtin.target.os.tag != .macos;

/// Set the window icon from tightly packed RGBA8 pixels (`w*h*4` bytes).
/// Emits the native frame plus 32×32 and 16×16 box-downscales (see
/// `window_icon.frameSizes`) so the window system has a crisp small size for
/// the taskbar instead of nearest-scaling one big image. GLFW copies the
/// pixel data, so nothing is retained here. A no-op — never an error — when
/// there is no window yet (call it AFTER `initWindow`), on macOS, Android and
/// wasm, and on malformed input (a wrong icon must not take the game down).
pub fn setWindowIconRgba(w: u32, h: u32, pixels: []const u8) void {
    if (comptime !window_icon_supported) return;
    const win = glfw_window orelse return;
    // Short-lived scratch: three small buffers freed on the way out. The
    // backend allocator (`heap.zig`) keeps this independent of the game's
    // allocator, which the backend never sees.
    const allocator = heap.allocator;
    var set = window_icon.buildFrames(allocator, pixels, w, h) catch |err| {
        std.log.warn("bgfx: window icon ignored — {s} ({d}x{d}, {d} bytes)", .{ @errorName(err), w, h, pixels.len });
        return;
    };
    defer set.deinit();
    var images: [window_icon.max_frames]glfw.Image = undefined;
    for (set.slice(), 0..) |f, i| {
        images[i] = .{ .width = @intCast(f.size), .height = @intCast(f.size), .pixels = f.pixels.ptr };
    }
    glfw.setWindowIcon(win, images[0..set.count]);
}

/// Set the window icon from encoded image bytes (PNG — the `app_icon`
/// contract — but anything the in-tree stb_image decodes works). Decodes to
/// RGBA8 via the same `gfx.decodeImage` path sprites use, then hands off to
/// `setWindowIconRgba`. Same no-op rules: no window, macOS, Android, wasm, or
/// undecodable bytes all return quietly (the last with a warning).
pub fn setWindowIconPng(png_bytes: []const u8) void {
    if (comptime !window_icon_supported) return;
    if (glfw_window == null) return;
    const allocator = heap.allocator;
    const img = gfx.decodeImage("", png_bytes, allocator) catch |err| {
        std.log.warn("bgfx: window icon ignored — could not decode icon bytes ({s}, {d} bytes)", .{ @errorName(err), png_bytes.len });
        return;
    };
    defer allocator.free(img.pixels);
    setWindowIconRgba(img.width, img.height, img.pixels);
}

// ── GPU surface loss (labelle-core #53 window contract, epic #386 Phase 4) ──
//
// bgfx CAN lose its GPU surface at runtime, so this backend declares the paired
// surface-loss hooks and advertises the capability. On Android
// `APP_CMD_TERM_WINDOW` (pause/background) destroys the swapchain and every GPU
// texture/shader while the CPU game state + allocator survive;
// `APP_CMD_INIT_WINDOW` recreates the surface. A lost WebGL/GL context is the
// same shape. Desktop GLFW never loses its surface, but the capability is a
// backend-wide property (one module serves every target), so the hooks are
// declared uniformly and no-op where no loss occurs.
//
// LIVE vs contract seam: on-device the actual bgfx teardown + re-init is driven
// by the NativeActivity glue's TERM_WINDOW/INIT_WINDOW handlers
// (`teardownSurface` / `initWindow`, which also fire the engine's
// `surface_lost_fn` / `surface_restored_fn`). These contract hooks are the
// canonical pluggable-backend seam (`core.Window(@This())`) that ADVERTISE the
// capability and carry the forget-then-restore state; routing the glue through
// them as the sole driver is a follow-up that needs on-device verification.

/// `true` — bgfx can lose and restore its GPU surface (Android context loss on
/// pause/resume; a lost WebGL/GL context). The core `Window(Impl)` wrapper also
/// derives this from the presence of BOTH hooks (`@hasDecl`), so the paired
/// decls below and this probe agree; declaring it here states the intent
/// explicitly at the backend.
pub fn supportsSurfaceLoss() bool {
    return true;
}

/// The GPU surface died (Android `APP_CMD_TERM_WINDOW`; a lost WebGL/GL
/// context). Per the contract every GPU handle is ALREADY DEAD — we FORGET the
/// surface here and must NEVER free/destroy handles against the dead context
/// (that is UB). Concretely we only mark the swapchain invalid so no
/// `bgfx.reset`/draw touches it until `surfaceRestored`. (The actual bgfx
/// context + program/texture teardown on Android remains owned by the glue's
/// `teardownSurface`, which fires the engine's `surface_lost_fn` first.)
pub fn surfaceLost() void {
    surface_valid = false;
    // Invalidate the cached size so restore ALWAYS rebinds. If `surfaceRestored`
    // runs while the framebuffer is transiently 0 (minimized / early OS init) it
    // skips its `bgfx.reset`; the next `ensureSurface` must then reset even when
    // the surface comes back at the SAME size as before the loss — its guard is
    // `fb != screen_w/h`, which would be false at the unchanged size. Zeroing
    // here guarantees that mismatch, so the surface can't stay unbound.
    screen_w = 0;
    screen_h = 0;
}

/// A fresh GPU surface exists again (Android `APP_CMD_INIT_WINDOW`; a restored
/// context). The native handle was handed back via `setAndroidNativeWindow`
/// before this runs. Re-establish the bgfx backbuffer against the current
/// physical framebuffer size using the existing `bgfx.reset` primitive (the
/// same one `ensureSurface`/`setVsync` use) and mark the surface live so the
/// frame loop resumes. Safe on a still-live surface (an idempotent reset).
pub fn surfaceRestored() void {
    surface_valid = true;
    const fb = framebufferSize();
    if (fb[0] > 0 and fb[1] > 0) {
        screen_w = fb[0];
        screen_h = fb[1];
        // `nwh`/`ndt` are ignored for the main window (bgfx owns them), so the
        // restored ANativeWindow still arrives via `setAndroidNativeWindow`
        // before this runs — the swap chain carries geometry only.
        resetBackbuffer(current_reset, &mainSwapChain(screen_w, screen_h));
    }
}

pub fn beginFrame() void {
    // Skip input polling in TRUE-headless mode (`initHeadless`, #36): there is no
    // GLFW window and GLFW was never initialized, so `input.newFrame()`'s
    // `glfw.pollEvents()` would run against an uninitialized GLFW. A surfaceless
    // run has no input anyway. `headless_fb` set ⇔ surfaceless. Windowed / the
    // invisible-window `--headless` path (which DOES init GLFW) still poll.
    if (!isSurfaceless()) {
        const input = @import("input");
        input.newFrame();
    }
    // Reconcile the swapchain with the current physical framebuffer size
    // (DPI move, resize, fullscreen toggle) before sizing the viewport. This
    // runs every frame uniformly so HiDPI changes are picked up without a
    // dedicated resize callback.
    ensureSurface();
    // Hand the bridge this frame's display scale (density can change at runtime:
    // window dragged to another monitor, fold, external display). Cheap: two
    // stores on the bridge side.
    if (comptime gui_enabled) imgui.imgui_bridge_set_dims(0, 0, displayScale());
    // Reset the per-frame transient post-fx view cursor (labelle-gfx#305) at the
    // frame boundary, so each frame's post-fx passes reuse the same small view band
    // (submit order == bgfx execution order) and it never exhausts across frames.
    gfx.resetPostFxFrame();
    // Same for the per-camera viewport segment band (#51): rewind the cursor and
    // return draws to the primary view, so each frame's split-screen passes reuse
    // the same band.
    gfx.resetCameraFrame();
    // Re-arm submission-order views for this frame (programs.zig: a shader
    // material's own program must not be sorted under plain sprites).
    gfx.resetViewModes();
    bgfx.setViewRect(0, 0, 0, @intCast(screen_w), @intCast(screen_h), 0.0, 1.0);
    // Touch view 0 so bgfx ALWAYS clears + presents it, even on a frame
    // with zero draw calls. `setViewRect` alone does NOT do this — bgfx
    // only processes a view that has submitted draws or an explicit
    // `touch`. Without this, any frame that submits nothing to view 0
    // (e.g. a scene whose only content is still loading, or an empty
    // scene) is dropped entirely by bgfx: the clear never runs and the
    // back buffer is presented black. This was the real cause of the
    // "atlas blacks the screen" bug (#317) — loading an atlas left a
    // window of draw-less frames, and those frames went black instead of
    // showing the clear color. (The original comment here claimed to
    // touch the view but only set the rect.)
    bgfx.touch(0);
}

// ── Per-camera viewport (labelle-bgfx#51) — moved to the GFX backend ────
// `setViewport`/`clearViewport` are OPTIONAL DRAW-backend hooks the gfx
// renderer probes on its `BackendImpl` (the gfx module) — `@hasDecl(gfx,
// "setViewport")`. They previously lived HERE (window.zig, added for #761
// Phase 2 / bgfx#50), where the renderer could never see them — so per-camera
// viewports (minimap / PiP / split-screen) silently never engaged on any
// backend. They now live in `src/gfx.zig` (`gfx.setViewport`/`clearViewport`),
// which forwards to the per-camera view-id band here in `render_target`.

const INVALID_HANDLE: u16 = std.math.maxInt(u16);

/// Pending screenshot path, set by `takeScreenshot` and consumed by the
/// next `endFrame`. We COPY the caller's path into this static buffer
/// rather than stash the slice: `endFrame` runs a frame later, so a
/// caller passing a stack/arena-temporary string would otherwise leave a
/// dangling pointer.
var pending_screenshot_buf: [1024:0]u8 = undefined;
var has_pending_screenshot: bool = false;

pub fn endFrame() void {
    // Read (and clear) the preview's capture request every frame, even when a
    // `--screenshot` takes this frame's slot below.
    const preview_capture = preview_readback.takeCaptureRequest();
    // Queue the backbuffer capture (if requested) BEFORE the frame swap so
    // bgfx fulfils it for THIS frame's content — the scene + imgui overlay
    // just submitted. Requesting after `bgfx.frame()` (a separate empty
    // frame) would capture a cleared backbuffer with no draws.
    if (has_pending_screenshot) {
        // bgfx's requestScreenShot only works on a WINDOW/backbuffer framebuffer
        // ("Frame buffer handle must be created with OS' target native window
        // handle"), so this async path is the windowed one — capture the
        // backbuffer via the default callback → `<path>.tga`. Headless capture
        // does NOT go through here: the offscreen framebuffer isn't a window FB,
        // so requestScreenShot silently no-ops on it. Headless callers use
        // `captureHeadless`, which reads the offscreen FB back and writes it.
        const invalid_fb = bgfx.FrameBufferHandle{ .idx = INVALID_HANDLE };
        bgfx.requestScreenShot(invalid_fb, &pending_screenshot_buf);
        has_pending_screenshot = false;
    } else if (preview_capture and !isSurfaceless()) {
        // Socket-preview frame capture (labelle-bgfx#288), the same queued
        // request. On Metal, Vulkan and GL 3.2+/ES 3.0+ the zbgfx fork reads it
        // back asynchronously (labelle-bgfx#300): the callback arrives one to
        // two frames later and the render thread does not wait for the GPU.
        // bgfx keeps ONE screenshot request per framebuffer per frame, so a
        // user `--screenshot` above wins and the preview skips this frame.
        // `bgfx_callback.screenShot` routes it to `preview_readback.onCapture`
        // by its path instead of writing a file.
        const invalid_fb = bgfx.FrameBufferHandle{ .idx = INVALID_HANDLE };
        bgfx.requestScreenShot(invalid_fb, preview_readback.capture_path.ptr);
    }
    _ = bgfx.frame(0);
    gfx.shaderMaterialFrameEnd();
    gfx.gpuProfileFrameEnd();
    // The real per-frame submit (every platform's game loop ends here). The
    // extra `bgfx.frame` pumps in `captureHeadless` are readback waits, not
    // presented frames, so they are deliberately not counted (#182).
    frame_counter.global.presented();
}

/// Capture the current backbuffer to a file (labelle-cli#227 screenshot
/// support, the same `window.takeScreenshot` labelle-wgpu exposes).
///
/// bgfx has no synchronous readback: `requestScreenShot` queues a capture
/// that bgfx reads back on the NEXT `bgfx.frame()`. On Metal, Vulkan and GL
/// 3.2+/ES 3.0+ the pinned zbgfx fork does it asynchronously
/// (labelle-bgfx#300), so the active callback's `screenShot` runs one to two
/// frames after that, or at shutdown at the latest (pending captures are
/// delivered before bgfx shuts down). We pass `BGFX_INVALID_HANDLE` (the backbuffer);
/// the capture is written to `<path>.tga` by `bgfx_callback.screenShot` — this
/// backend's own callback since #61, which reproduces byte-for-byte what bgfx's
/// built-in stub used to do here (`bimg::imageWriteTga` + the `.tga` suffix).
///
/// IMPORTANT: the request must be queued before the frame swap that
/// presents the content. The frame loop calls `takeScreenshot` after
/// `g.render()` + the GUI draw but on the SAME iteration whose `endFrame`
/// then does the swap — so we just stash the path and let `endFrame`
/// issue the request right before `bgfx.frame()`. (Calling
/// `requestScreenShot` here followed by our own `bgfx.frame()` would swap
/// an empty, content-less frame and capture that instead — the cause of
/// the initial blank-screenshot bug.)
///
/// The capture callback appends `.tga` unless that extension is already present, so a path like `/tmp/shot`
/// yields `/tmp/shot.tga`.
///
/// The path is COPIED into a static buffer (consumed a frame later in
/// `endFrame`), so a caller may pass a temporary string safely.
pub fn takeScreenshot(path: [:0]const u8) void {
    if (path.len >= pending_screenshot_buf.len) {
        std.log.err("bgfx screenshot path too long (max {d} bytes): {s}", .{ pending_screenshot_buf.len - 1, path });
        return;
    }
    // Copy including the null terminator so the buffer is a valid C string.
    @memcpy(pending_screenshot_buf[0 .. path.len + 1], path[0 .. path.len + 1]);
    has_pending_screenshot = true;
}

/// Socket-preview frame readback (labelle-bgfx#288). The generated `main.zig`
/// drives this exactly as it drives labelle-raylib's `window.preview_pbo`: it
/// `attach`es the `engine.Preview` vtable when `LABELLE_PREVIEW` connects,
/// calls `frame()` once per frame before `endFrame`, and `deinit`s on exit.
/// The name is kept for that shared codegen; bgfx reads the backbuffer back
/// through `requestScreenShot`, not a GL PBO. See `preview_readback.zig`.
pub const preview_pbo = struct {
    pub const PreviewPboVtable = preview_readback.PreviewPboVtable;
    pub const attach = preview_readback.attach;
    pub const deinit = preview_readback.deinit;

    /// Publish the newest finished capture and ask for the next one, at the
    /// current backbuffer size in pixels (throttled, labelle-bgfx#291).
    pub fn frame() void {
        const fb = framebufferSize();
        preview_readback.frame(fb[0], fb[1], monotonicNs());
    }
};

pub fn clearBackground(r: u8, g: u8, b: u8, a: u8) void {
    clear_color = @as(u32, r) << 24 | @as(u32, g) << 16 | @as(u32, b) << 8 | @as(u32, a);
    bgfx.setViewClear(0, 0x0001 | 0x0002, clear_color, 1.0, 0);
}

pub fn drawText(text: [:0]const u8, x: i32, y: i32, font_size: i32, r: u8, g: u8, b: u8, a: u8) void {
    _ = text;
    _ = x;
    _ = y;
    _ = font_size;
    _ = r;
    _ = g;
    _ = b;
    _ = a;
    // bgfx debug text could be used here but requires setDebug(BGFX_DEBUG_TEXT)
}

// ── Tests ────────────────────────────────────────────────────────────────
const testing = std.testing;

test {
    // Pull the tests of the files this module owns into the same test binary.
    // Zig only collects `test` blocks from a test artifact's ROOT source file
    // unless an imported file is referenced from a test block like this — so
    // without it, `bgfx_callback.zig`'s C-ABI assertions (the ones that pin the
    // `screen_shot` arity a stale zbgfx binding got wrong, labelle-bgfx#61)
    // would compile and never run.
    _ = bgfx_callback;
}

test "displayScale always yields a positive factor, 1.0 with no window (labelle-bgfx#93)" {
    // Referenced from a test so every target's compile-check (desktop, the
    // aarch64-linux-android object check) analyzes the platform branches.
    // On the host with no GLFW window open the fallback must be exactly 1.0.
    const s = displayScale();
    try testing.expect(s > 0);
    if (!is_android and !is_wasm and glfw_window == null) try testing.expectEqual(@as(f32, 1.0), s);
}

test "systemLocale yields a non-empty tag within the buffer, or null" {
    // Referenced from a test for the same reason as displayScale: every
    // target's compile-check analyzes its platform branch. On a macOS host
    // this really calls CoreFoundation; the host's language is unknown, so
    // only the shape is asserted.
    var buf: [64]u8 = undefined;
    if (systemLocale(&buf)) |tag| {
        try testing.expect(tag.len > 0 and tag.len <= buf.len);
        try testing.expect(std.mem.indexOfScalar(u8, tag, 0) == null);
    }
    // A too-small buffer truncates instead of overrunning.
    var tiny: [2]u8 = undefined;
    if (systemLocale(&tiny)) |tag| try testing.expect(tag.len <= tiny.len);
}

test "window advertises the surface-loss capability via the paired contract hooks" {
    // The surface-loss capability (labelle-core #53) is a PAIRED unit: a backend
    // must declare BOTH `surfaceLost` and `surfaceRestored` or neither. Pin the
    // both-present shape and that the explicit probe agrees. Once this repo's
    // labelle-core pin advances to the #53 release, the core `Window(Impl)`
    // wrapper derives the same `supportsSurfaceLoss()` from these two `@hasDecl`s
    // and its conformance suite asserts the probe-truthfulness; we check the
    // backend decls directly here so the test is independent of the core pin.
    try testing.expect(supportsSurfaceLoss());
    try testing.expect(@hasDecl(@This(), "surfaceLost") and @hasDecl(@This(), "surfaceRestored"));
}

test "bgfx.reset is only ever called through resetBackbuffer (labelle-bgfx#125)" {
    // bgfx's reset unbinds every view's framebuffer; `resetBackbuffer` re-binds
    // them. A direct call anywhere else would silently break live render
    // targets (post-fx, mirrors) again. Needle built from two pieces so this
    // test does not count itself.
    const src = @embedFile("window.zig");
    const needle = "bgfx." ++ "reset(";
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, src, needle));
}

test "setVsync under a surfaceless run records the flag but never resets bgfx (#54)" {
    // Simulate the `initHeadless` end-state: a "valid" offscreen framebuffer
    // handle, positive cached dims, and `current_reset` synced to None. Both
    // toggles must flip ONLY the recorded flag — a `bgfx.reset` here would
    // crash this host test (no bgfx context), and on a real surfaceless run it
    // trips bgfx's Debug assert "Running in headless mode, resolution of
    // non-existing backbuffer can't be larger than 0x0!". All globals restored.
    const saved_fb = headless_fb;
    const saved_reset = current_reset;
    const saved_w = screen_w;
    const saved_h = screen_h;
    defer {
        headless_fb = saved_fb;
        current_reset = saved_reset;
        screen_w = saved_w;
        screen_h = saved_h;
    }
    headless_fb = .{ .idx = 0 };
    screen_w = 800;
    screen_h = 600;
    current_reset = bgfx.ResetFlags_None;

    setVsync(true); // the engine vsync drain (Options → vsync) headless
    try testing.expect((current_reset & RESET_VSYNC) != 0);
    setVsync(false); // the `--uncapped` loop-setup call
    try testing.expect((current_reset & RESET_VSYNC) == 0);
}

test "the surfaceless opt-out recognises every falsy spelling and nothing else (#61)" {
    // The escape hatch is only useful if it engages when someone reaches for it,
    // so the falsy set is broad and case-insensitive — and an EMPTY value counts
    // as off, matching `envTruthy`'s "set but empty is not set" rule.
    inline for (.{ "0", "false", "FALSE", "no", "No", "off", "OFF", "" }) |off| {
        try testing.expect(parseSurfacelessOptOut(off));
    }
    // Anything else keeps the surfaceless default — including the values a
    // caller would use to ASK for it, which must never read as "off".
    inline for (.{ "1", "true", "yes", "on", "00", "falsey", " 0" }) |on| {
        try testing.expect(!parseSurfacelessOptOut(on));
    }
}

test "an Android activity always keeps the surfaceless path (#61)" {
    // `surfacelessEnabled` short-circuits on Android before touching libc
    // `getenv`: an activity has no environment to read a `LABELLE_*` knob from,
    // and the invisible-GLFW-window fallback the opt-out selects does not exist
    // there at all (no zglfw in the Android graph). Pin the short-circuit so the
    // escape hatch can never strand an Android build with no path to take.
    if (is_android) try testing.expect(surfacelessEnabled());
    try testing.expect(!is_android or surfacelessEnabled());
}

test "parseFixedDt accepts a positive timestep and rejects everything else (#59)" {
    // The accept path: the canonical 60 Hz value the issue quotes, plus a
    // plain integer-ish and an exponent form (parseFloat handles all three).
    try testing.expectApproxEqAbs(@as(f32, 0.0166667), parseFixedDt("0.0166667").?, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0.02), parseFixedDt(".02").?, 1e-7);
    try testing.expectApproxEqAbs(@as(f32, 0.016), parseFixedDt("1.6e-2").?, 1e-7);

    // Everything below must degrade to "unset" (= keep the measured default)
    // rather than crash the game or hand the sim a timestep that freezes it
    // (0), runs it backwards (negative), or explodes it (inf/NaN).
    try testing.expect(parseFixedDt("") == null); // env var set but empty
    try testing.expect(parseFixedDt("frames") == null); // not a number at all
    try testing.expect(parseFixedDt("0.016x") == null); // trailing junk
    try testing.expect(parseFixedDt("0") == null);
    try testing.expect(parseFixedDt("0.0") == null);
    try testing.expect(parseFixedDt("-0.016") == null);
    try testing.expect(parseFixedDt("inf") == null);
    try testing.expect(parseFixedDt("nan") == null);
}

test "knobFromText parses the device knob file the Android main reads (#737)" {
    const file =
        "# device verification knobs\n" ++
        "\n" ++
        "LABELLE_FIXED_DT = 0.02\n" ++
        "LABELLE_SCREENSHOT_PATH=shot\r\n" ++
        "  LABELLE_SCREENSHOT_AFTER_SEC=2  \n" ++
        "#LABELLE_FIXED_DT=999\n" ++
        "malformed line with no equals\n";
    try testing.expectEqualStrings("0.02", knobFromText(file, "LABELLE_FIXED_DT").?);
    // `\r` from a CRLF write must not leak into the value — it would make the
    // resolved screenshot path name a file nothing can then `adb pull`.
    try testing.expectEqualStrings("shot", knobFromText(file, "LABELLE_SCREENSHOT_PATH").?);
    try testing.expectEqualStrings("2", knobFromText(file, "LABELLE_SCREENSHOT_AFTER_SEC").?);
    // A commented-out knob is not a knob, and an absent one is null (not "").
    try testing.expect(knobFromText(file, "LABELLE_HEADLESS") == null);
    try testing.expect(knobFromText("", "LABELLE_FIXED_DT") == null);
    // A key that is a PREFIX of a present key must not match it.
    try testing.expect(knobFromText(file, "LABELLE_FIXED") == null);
}

test "parseFixedDtKnob applies the SAME policy as the env channel (#737)" {
    // The file channel and the environment channel must not disagree about
    // what a valid timestep is, or a run would behave differently depending on
    // which one delivered the knob.
    inline for (.{ "0.02", "0.0166667", "abc", "0", "-1", "inf", "nan", "" }) |raw| {
        try testing.expectEqual(parseFixedDt(raw), parseFixedDtKnob(raw));
    }
    try testing.expectEqual(@as(?f32, 0.02), parseFixedDtKnob("0.02"));
    try testing.expect(parseFixedDtKnob("0") == null);
    try testing.expect(parseFixedDtKnob("-1") == null);
}

test "parseAfterSecKnob rejects infinity, which would never fire the capture (#737)" {
    // The regression: `inf` parses, is >= 0, and then `elapsed >= after_sec`
    // is false forever — the run captures nothing and looks like a hang.
    try testing.expect(parseAfterSecKnob("inf") == null);
    try testing.expect(parseAfterSecKnob("-inf") == null);
    try testing.expect(parseAfterSecKnob("Infinity") == null);
    try testing.expect(parseAfterSecKnob("nan") == null);
    // …and the ordinary policy still holds.
    try testing.expect(parseAfterSecKnob("abc") == null);
    try testing.expect(parseAfterSecKnob("") == null);
    try testing.expect(parseAfterSecKnob("-1") == null);
    try testing.expectEqual(@as(?f32, 0.0), parseAfterSecKnob("0"));
    try testing.expectEqual(@as(?f32, 2.5), parseAfterSecKnob("2.5"));
}

test "relativeKnobPathEscapes confines a relative screenshot knob to its base dir (#737)" {
    // The regression: a relative path was concatenated onto the app's private
    // dir with no normalization, so `..` walked out of the capture area and
    // the screenshot overwrote an unrelated app-private file.
    try testing.expect(relativeKnobPathEscapes("../shared_prefs/state"));
    try testing.expect(relativeKnobPathEscapes(".."));
    try testing.expect(relativeKnobPathEscapes("a/../../b"));
    try testing.expect(relativeKnobPathEscapes("./.././x"));
    // Absolute and empty are not this function's business — reported as
    // escaping so no caller can treat them as a safe relative path.
    try testing.expect(relativeKnobPathEscapes("/data/local/tmp/shot.tga"));
    try testing.expect(relativeKnobPathEscapes(""));
    // Resolving back to the base dir names a DIRECTORY, not a capture file.
    try testing.expect(relativeKnobPathEscapes("."));
    try testing.expect(relativeKnobPathEscapes("a/.."));
    // Contained paths stay usable, `.` and `//` included.
    try testing.expect(!relativeKnobPathEscapes("shot"));
    try testing.expect(!relativeKnobPathEscapes("shot.tga"));
    try testing.expect(!relativeKnobPathEscapes("sub/dir/shot.tga"));
    try testing.expect(!relativeKnobPathEscapes("./shot.tga"));
    try testing.expect(!relativeKnobPathEscapes("a//b"));
    try testing.expect(!relativeKnobPathEscapes("a/../b"));
    // A name that merely STARTS with dots is a normal name, not a walk.
    try testing.expect(!relativeKnobPathEscapes("..shot"));
    try testing.expect(!relativeKnobPathEscapes("...."));
}

test "knobFromEnv reports an unset knob as null (#737)" {
    // No portable way to set an env var from a Zig 0.16 test, so this pins the
    // half that is observable: an absent variable is null, never an empty
    // slice — the Android main relies on that to fall through to the file
    // channel instead of resolving the knob to "".
    try testing.expect(knobFromEnv("LABELLE_BGFX_KNOB_THAT_IS_NEVER_SET_737") == null);
}

test "fixedDt is null when LABELLE_FIXED_DT is unset — the default is untouched (#59)" {
    // The whole point of #59 is that this is OPT-IN: with no env var set (the
    // state of every test process here, and of every normal run) the accessor
    // must report "unset" so the generated loop falls through to the measured
    // frame period. Guard the assertion on the env var actually being absent
    // so a developer who exports it in their shell doesn't get a bogus failure.
    if (getenv("LABELLE_FIXED_DT") == null) {
        try testing.expect(fixedDt() == null);
    }
}

test "captureFrameFor pins the delayed-screenshot frame by ceil (#59)" {
    const dt60: f32 = 0.0166667; // the value #59 quotes for 60 Hz

    // The everyday cases: `--after=<sec>` at 60 Hz becomes the obvious frame.
    // (1/0.0166667 is 59.99988, so ceil is what lands these on 60/30/120
    // rather than one frame early — the whole reason the rule is ceil.)
    try testing.expectEqual(@as(u64, 60), captureFrameFor(1.0, dt60));
    try testing.expectEqual(@as(u64, 30), captureFrameFor(0.5, dt60));
    try testing.expectEqual(@as(u64, 120), captureFrameFor(2.0, dt60));

    // Ceil, stated: a delay that does NOT divide evenly rounds UP, so the
    // capture is never earlier than the simulated instant that was asked for.
    try testing.expectEqual(@as(u64, 3), captureFrameFor(0.05, 0.02)); // 2.5 → 3
    // ...and one that divides exactly is NOT pushed to the next frame. Both
    // operands are exact in binary, so this pins the boundary, not a rounding
    // artefact.
    try testing.expectEqual(@as(u64, 2), captureFrameFor(0.5, 0.25));

    // Frames are 1-based (the loop tests this AFTER the frame's `g.tick`), so
    // "no delay" is frame 1 — matching what the wall-clock gate does today.
    // A negative delay is floored to the same thing rather than producing 0.
    try testing.expectEqual(@as(u64, 1), captureFrameFor(0.0, dt60));
    try testing.expectEqual(@as(u64, 1), captureFrameFor(-3.0, dt60));

    // Degenerate inputs saturate to "never fires", which is exactly what the
    // wall-clock gate does with them (`elapsed >= inf` / `>= nan` never trip)
    // — and keeps them away from an out-of-range `@intFromFloat`.
    const never = std.math.maxInt(u64);
    try testing.expectEqual(never, captureFrameFor(std.math.inf(f32), dt60));
    try testing.expectEqual(never, captureFrameFor(std.math.nan(f32), dt60));
    try testing.expectEqual(never, captureFrameFor(1.0e30, 1.0e-6)); // 1e36 frames
    try testing.expectEqual(never, captureFrameFor(1.0, 0.0)); // dt fixedDt() can't return
}

test "surfaceResetTarget: only a positive, CHANGED live size resets the backbuffer (#66)" {
    // The everyday no-ops: a stable surface, and a minimized/mid-teardown one.
    try testing.expect(surfaceResetTarget(.{ 2000, 1200 }, .{ 2000, 1200 }) == null);
    try testing.expect(surfaceResetTarget(.{ 0, 0 }, .{ 2000, 1200 }) == null);
    try testing.expect(surfaceResetTarget(.{ 2000, 0 }, .{ 2000, 1200 }) == null);
    try testing.expect(surfaceResetTarget(.{ -1, 1200 }, .{ 2000, 1200 }) == null);

    // A resume that comes back in the other orientation (landscape → portrait
    // window) is a reset to the NEW size — the #66 "stretched viewport" case,
    // where the cache kept the old geometry and the compositor scaled it.
    try testing.expectEqual([2]i32{ 1200, 2000 }, surfaceResetTarget(.{ 1200, 2000 }, .{ 2000, 1200 }).?);
    // A 180° flip under sensorLandscape keeps WxH: nothing to reset — the
    // compositor handles the transform, and a same-size reset is known to
    // produce display artefacts.
    try testing.expect(surfaceResetTarget(.{ 2000, 1200 }, .{ 2000, 1200 }) == null);
    // `surfaceLost` zeroes the cache precisely so a surface restored at the
    // SAME size still binds once.
    try testing.expectEqual([2]i32{ 2000, 1200 }, surfaceResetTarget(.{ 2000, 1200 }, .{ 0, 0 }).?);
}

test "liveOrCached: a live ANativeWindow size wins only when both dims are positive (#66)" {
    const cached = [2]i32{ 2000, 1200 };
    try testing.expectEqual([2]i32{ 1200, 2000 }, liveOrCached(.{ 1200, 2000 }, cached));
    // A window mid-teardown can report 0 — keep the cache so `ensureSurface`
    // isn't fed a 0 it would skip (and `width()`/`height()` never hand the
    // engine a 0x0 design fit).
    try testing.expectEqual(cached, liveOrCached(.{ 0, 0 }, cached));
    try testing.expectEqual(cached, liveOrCached(.{ 2000, 0 }, cached));
    try testing.expectEqual(cached, liveOrCached(.{ 0, 1200 }, cached));
}

test "reconcileSurface off-Android with no window is a pure no-op on the cache (#66)" {
    // On the host there is no GLFW window and no ANativeWindow, so
    // `framebufferSize()` returns the cache: the live == cached comparison makes
    // this a no-op and, crucially, never reaches `bgfx.reset` (no context here).
    // Also pins that a torn-down surface is respected by the fast path.
    const saved_w = screen_w;
    const saved_h = screen_h;
    defer {
        screen_w = saved_w;
        screen_h = saved_h;
        surface_valid = true;
    }
    screen_w = 2000;
    screen_h = 1200;
    surface_valid = true;
    reconcileSurface("test");
    try testing.expectEqual(@as(i32, 2000), screen_w);
    try testing.expectEqual(@as(i32, 1200), screen_h);
    surface_valid = false;
    reconcileSurface("test (surface lost)");
    try testing.expectEqual(@as(i32, 2000), screen_w);
    try testing.expect(!surface_valid);
}

test "surfaceLost forgets the surface, surfaceRestored marks it live again" {
    // `surfaceLost` must only FORGET (flip the guard) — never free — so a later
    // `ensureSurface` won't reset a dead context. `surfaceRestored` clears the
    // guard. To keep this host-safe with no live bgfx context, zero the cached
    // dims first: without a GLFW window `framebufferSize()` returns the cached
    // `screen_w/h`, so 0×0 makes `surfaceRestored`'s `bgfx.reset` guard skip the
    // GPU call while still exercising the state flip. All mutated globals are
    // restored on the way out.
    const saved_w = screen_w;
    const saved_h = screen_h;
    defer {
        screen_w = saved_w;
        screen_h = saved_h;
        surface_valid = true;
    }
    screen_w = 0;
    screen_h = 0;
    surface_valid = true;

    surfaceLost();
    try testing.expect(!surface_valid);
    surfaceRestored();
    try testing.expect(surface_valid);
}

test "window icon: setters are a quiet no-op with no window (every target)" {
    // The generated main calls these right after `initWindow`; a headless test
    // process has no window, so both must return without touching GLFW — and
    // without failing on garbage bytes, since a bad icon must never take a
    // game down. On macOS/Android/wasm the comptime gate folds them to nothing.
    try testing.expect(glfw_window == null);
    setWindowIconPng("not a png");
    setWindowIconRgba(2, 2, &@as([16]u8, @splat(0)));
    setWindowIconRgba(4, 4, &@as([4]u8, @splat(0))); // short buffer: rejected, not read past
}

test "window icon: the embedded PNG fixture decodes and yields 32 + 16 frames" {
    // End-to-end minus the GLFW call: the same `gfx.decodeImage` (stb_image)
    // path `setWindowIconPng` takes, then the frame build. The fixture is a
    // 32×32 RGBA with solid quadrants (red / green / blue / transparent white),
    // so the 16×16 box downscale must reproduce each quadrant colour exactly
    // at its centre pixel — proving decode, size table and filter agree.
    const fixture = @embedFile("fixtures/icon_quadrants_32.png");
    const img = try gfx.decodeImage("", fixture, testing.allocator);
    defer testing.allocator.free(img.pixels);
    try testing.expectEqual(@as(u32, 32), img.width);
    try testing.expectEqual(@as(u32, 32), img.height);

    var set = try window_icon.buildFrames(testing.allocator, img.pixels, img.width, img.height);
    defer set.deinit();
    const frames = set.slice();
    try testing.expectEqual(@as(usize, 2), frames.len);
    try testing.expectEqual(@as(u32, 32), frames[0].size);
    try testing.expectEqual(@as(u32, 16), frames[1].size);

    const small = frames[1].pixels;
    const at = struct {
        fn px(p: []const u8, x: usize, y: usize) []const u8 {
            return p[(y * 16 + x) * 4 ..][0..4];
        }
    };
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 255 }, at.px(small, 4, 4));
    try testing.expectEqualSlices(u8, &.{ 0, 255, 0, 255 }, at.px(small, 12, 4));
    try testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255 }, at.px(small, 4, 12));
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0 }, at.px(small, 12, 12));
}

test "cursor controls without a window are safe and unsupported" {
    try std.testing.expect(!setCursorVisible(false));
    try std.testing.expect(!setCursorVisible(true));
    try std.testing.expect(!isCursorOverWindow());
}

test "desktop cursor visibility changes GLFW mode without locking the pointer" {
    if (no_glfw) return error.SkipZigTest;
    // Opt-in real-window integration check, including on display-less CI hosts.
    if (std.c.getenv("LABELLE_TEST_CURSOR_WINDOW") == null) return error.SkipZigTest;
    try glfw.init();
    defer glfw.terminate();
    glfw.windowHint(.client_api, .no_api);
    glfw.windowHint(.visible, false);
    const win = try glfw.createWindow(100, 100, "cursor test", null, null);
    glfw_window = win;
    defer {
        win.destroy();
        glfw_window = null;
    }
    try std.testing.expect(setCursorVisible(false));
    try std.testing.expectEqual(glfw.Cursor.Mode.hidden, try win.getInputMode(.cursor));
    try std.testing.expect(setCursorVisible(false));
    try std.testing.expect(setCursorVisible(true));
    try std.testing.expectEqual(glfw.Cursor.Mode.normal, try win.getInputMode(.cursor));
    defer clearCursorImage();
    try std.testing.expect(setCursorImage(2, 2, &@as([16]u8, @splat(255)), 0, 0));
    const first = native_cursor.?;
    try std.testing.expect(!setCursorImage(2, 2, &.{255}, 0, 0));
    try std.testing.expect(!setCursorImage(2, 2, &@as([16]u8, @splat(255)), 2, 0));
    try std.testing.expectEqual(first, native_cursor.?);
    try std.testing.expect(setCursorImage(1, 1, &.{ 0, 0, 0, 255 }, 0, 0));
    clearCursorImage();
    try std.testing.expect(native_cursor == null);
    clearCursorImage();
    try std.testing.expect(!isCursorOverWindow()); // hidden test window
}

test "monitor resolutions retain ultrawide modes and fold nonadjacent refresh variants" {
    const Mode = struct { width: i32, height: i32, refresh: i32 };
    const modes = [_]Mode{
        .{ .width = 3440, .height = 1440, .refresh = 60 },
        .{ .width = 1920, .height = 1080, .refresh = 60 },
        .{ .width = 3440, .height = 1440, .refresh = 100 },
    };
    const sizes = try distinctResolutions(std.testing.allocator, &modes);
    defer std.testing.allocator.free(sizes);
    try std.testing.expectEqualSlices(Resolution, &.{ .{ .width = 3440, .height = 1440 }, .{ .width = 1920, .height = 1080 } }, sizes);
}

test "desktop monitor accepts an advertised fullscreen size and restores the selected window size" {
    if (no_glfw) return error.SkipZigTest;
    if (std.c.getenv("LABELLE_TEST_RESOLUTION_WINDOW") == null) return error.SkipZigTest;
    try glfw.init();
    defer glfw.terminate();
    glfw.windowHint(.client_api, .no_api);
    const win = try glfw.createWindow(320, 240, "Resolution test", null, null);
    glfw_window = win;
    defer {
        win.destroy();
        glfw_window = null;
    }
    const monitor = activeMonitor() orelse return error.MissingMonitor;
    const mode = try glfw.getVideoMode(monitor);
    const current: Resolution = .{ .width = mode.width, .height = mode.height };
    const sizes = try monitorResolutions(std.testing.allocator);
    defer std.testing.allocator.free(sizes);
    try std.testing.expect(sizes.len > 0);
    const selected = for (sizes) |size| {
        if (std.meta.eql(size, current)) break size;
    } else sizes[sizes.len - 1];
    try std.testing.expect(setWindowedSize(400, 300));
    setFullscreen(true);
    defer setFullscreen(false);
    try std.testing.expect(isFullscreen());
    try std.testing.expect(!setFullscreenResolution(.{ .width = 1, .height = 1 }));
    try std.testing.expect(setFullscreenResolution(selected));
    setFullscreen(false);
    try std.testing.expectEqual([2]i32{ 400, 300 }, windowedSize().?);
}
