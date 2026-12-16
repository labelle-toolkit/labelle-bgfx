//! Offscreen render targets for the bgfx backend — the shared basis of two
//! features that both need "render the scene into a texture instead of the
//! screen":
//!
//!   * Headless offscreen capture (labelle-bgfx#36): render the whole frame into
//!     a texture with NO window and no display server, then read it back (see
//!     `window.initHeadless`). Proven viable by `src/headless_probe.zig`.
//!   * The transport mirror: render a scene (e.g. the player) into a texture and
//!     sample it back onto the screen somewhere else.
//!
//! A `RenderTarget` wraps a bgfx framebuffer (one RGBA8 color attachment) bound
//! to its own bgfx view. `begin`/`end` retarget every draw primitive
//! (`gfx.drawRectangleRec`, sprites, text, meshes …) at that framebuffer by
//! flipping `programs`' active view — so the SAME draw code fills a texture
//! instead of the screen. `draw` composites a finished target back into the
//! current view (the mirror).
//!
//! View ordering: render-target views are drawn BEFORE the primary view (see
//! `sequenceViews`) so a target that feeds the screen — a mirror — is resolved
//! in the same frame it is displayed, not one frame stale.

const std = @import("std");
const bgfx = @import("zbgfx").bgfx;
const core = @import("labelle-core");
const programs = @import("programs.zig");
const state = @import("state.zig");
const texture = @import("texture.zig");
const types = @import("types.zig");

const PostPass = core.backend_contract.PostPass;
const PostPassKind = core.backend_contract.PostPassKind;
/// Opaque render-target handle shape (matches the contract + `gfx.RenderTargetId`).
const RenderTargetId = core.backend_contract.RenderTargetId;

const INVALID: u16 = std.math.maxInt(u16);

/// Fresh targets clear to transparent black, so an unwritten mirror texel
/// composites as nothing rather than an opaque block.
const DEFAULT_CLEAR: u32 = 0x00000000;

/// A handle to an offscreen framebuffer + its sampleable color texture.
pub const RenderTarget = struct {
    fb: bgfx.FrameBufferHandle,
    /// The framebuffer's color attachment — sample it (mirror) or read it back (#36).
    color: bgfx.TextureHandle,
    /// The bgfx view whose draws land in `fb` (allocated 1..MAX_VIEW).
    view: u16,
    width: u16,
    height: u16,

    pub fn isValid(self: RenderTarget) bool {
        return self.fb.idx != INVALID;
    }
};

fn invalidTarget() RenderTarget {
    return invalid_rt;
}

/// bgfx's default cap is 256 views. View 0 is the primary (`programs.PRIMARY_VIEW`);
/// persistent render targets take ids 1..RT_VIEW_MAX. Occupancy is tracked so ids
/// RECYCLE on `destroy` — the cap is CONCURRENT, not lifetime, so a game that
/// churns targets across level loads / resizes never permanently exhausts it.
const MAX_VIEW: u16 = 255;

/// The TOP of the view range is reserved for PER-FRAME TRANSIENT post-fx views
/// (`allocPostFxView`). A post-fx pass submits into a transient view whose id
/// increases with pass order, so bgfx's ascending-view-id execution == the
/// driver's SUBMISSION order regardless of which physical target is the pass's
/// `dst`. This is the fix for labelle-gfx#305: the gfx `PostFxDriver`'s two-buffer
/// ping-pong (scene→a, bloom a→b, crt b→a) mis-orders on an EVEN stack when a
/// pass's submit view id is tied to its dst's IDENTITY (crt writes `a`, the LOWER
/// id, so bgfx runs it before bloom writes `b`). Decoupling the submit view id
/// from dst identity — a monotonic transient band — makes v1.28.0's efficient
/// 2-buffer model correct on bgfx with NO driver change.
const POSTFX_VIEW_BASE: u16 = 224;
/// PER-FRAME TRANSIENT CAMERA-SEGMENT views (labelle-bgfx#51): the band right
/// below the post-fx band. Each per-camera viewport pass of a frame (a
/// `setViewport` scope from the gfx renderer's layer×camera loop) submits into
/// its own view here, so N cameras render their own screen rects SIMULTANEOUSLY
/// — with a single shared view, the last camera's rect won. See the
/// "Per-camera viewport views" section below.
const CAMERA_VIEW_BASE: u16 = 192;
const CAMERA_VIEW_MAX: u16 = POSTFX_VIEW_BASE - 1; // 32 ids; usable segments = CAMERA_SEGMENT_CAP (foreign ids excluded)
/// Persistent render-target views live BELOW the camera band.
const RT_VIEW_MAX: u16 = CAMERA_VIEW_BASE - 1; // 191 concurrent RTs — ample

// ── View-id partition (the whole 0..MAX_VIEW space, labelle-bgfx#63) ──
//
//   0                              PRIMARY_VIEW (frame clear, pre-viewport draws)
//   1   .. RT_VIEW_MAX      (191)  persistent render targets (`allocView`)
//   CAMERA_VIEW_BASE (192)
//       .. CAMERA_VIEW_MAX  (223)  per-frame camera segments (`nextCameraView`),
//                                  MINUS the FOREIGN ids below
//   POSTFX_VIEW_BASE (224)
//       .. MAX_VIEW         (255)  per-frame post-fx passes (`allocPostFxView`)
//
// FOREIGN view ids: ids that another allocator — outside this file, possibly
// outside this repo — submits into without asking this backend. No allocator
// here may hand them out: the camera band skips them at runtime
// (`nextCameraView`), and the RT / post-fx bands cannot reach them because a
// comptime check rejects a foreign id inside those bands. Today there is
// exactly one:
//
//   IMGUI_VIEW (200)  the Dear ImGui overlay. The labelle-imgui bridge submits
//                     on a HARDCODED view 200 (see `UNBOUND_VIEW` in
//                     `surfaceless_scale_probe.zig` and `OVERLAY_VIEW` in
//                     `windowed_screenshot_probe.zig`). It sits inside the
//                     camera band, so without the carve-out the 9th camera
//                     segment of a frame would land on it and two unrelated
//                     renderers would fight over its framebuffer/rect/clear.
//
// The id stays in the camera band's slot of `sequenceViews` (ascending), so
// imgui runs after the primary and after camera segments 192..199. With 9 or
// more segments in a frame, segments 201..223 are sequenced AFTER imgui and
// draw over the overlay. Moving imgui past the band (or having the bridge ask
// this backend for an id) is a cross-repo change tracked on #63; until then,
// this list is the record.

/// The Dear ImGui overlay view, hardcoded in the labelle-imgui bridge. Never
/// handed out by any allocator in this file.
pub const IMGUI_VIEW: u16 = 200;
/// Every view id owned by a foreign allocator (see the partition above).
const FOREIGN_VIEWS = [_]u16{IMGUI_VIEW};

/// True when `v` belongs to a foreign allocator and must never be handed out.
fn isForeignView(v: u16) bool {
    inline for (FOREIGN_VIEWS) |f| {
        if (v == f) return true;
    }
    return false;
}

/// How many foreign ids fall inside [lo, hi].
fn foreignViewsIn(lo: u16, hi: u16) u16 {
    var n: u16 = 0;
    inline for (FOREIGN_VIEWS) |f| {
        if (f >= lo and f <= hi) n += 1;
    }
    return n;
}

/// Camera segments available per frame: the band minus the foreign ids in it.
const CAMERA_SEGMENT_CAP: u16 = CAMERA_VIEW_MAX - CAMERA_VIEW_BASE + 1 -
    foreignViewsIn(CAMERA_VIEW_BASE, CAMERA_VIEW_MAX);

comptime {
    // The camera cursor starts at the base and clamps at the top, so neither
    // end may be foreign (otherwise the reset or the overflow reuse would hand
    // the foreign id out). Foreign ids must also stay out of the RT band — the
    // persistent allocator does not skip them — and off the primary.
    for (FOREIGN_VIEWS) |f| {
        if (f == CAMERA_VIEW_BASE or f == CAMERA_VIEW_MAX)
            @compileError("a foreign view id may not sit on a camera-band boundary");
        if (f <= RT_VIEW_MAX)
            @compileError("a foreign view id may not sit in the primary/RT band");
        if (f >= POSTFX_VIEW_BASE)
            @compileError("a foreign view id may not sit in the post-fx band");
    }
}
var view_in_use: [MAX_VIEW + 1]bool = @splat(false);
/// The framebuffer each live render-target view is bound to, so the binding can
/// be RE-APPLIED after a `bgfx.reset` (labelle-bgfx#125). bgfx's `reset` sets
/// EVERY view's framebuffer back to the backbuffer, and a target's view is bound
/// only once, in `create`. Without re-binding, a resize or vsync toggle sends
/// the post-fx scene pass to the backbuffer while the chain samples a target
/// that was only cleared.
var view_fb: [MAX_VIEW + 1]bgfx.FrameBufferHandle = @splat(.{ .idx = INVALID });

/// First free render-target view id (1..RT_VIEW_MAX), or null when all are taken.
/// Never returns `PRIMARY_VIEW` (0) or a post-fx-band id. Split out so the
/// bookkeeping is unit-testable without a live bgfx device.
fn allocView() ?u16 {
    var id: u16 = 1;
    while (id <= RT_VIEW_MAX) : (id += 1) {
        if (!view_in_use[id]) return id;
    }
    return null;
}

/// Per-frame cursor for transient post-fx view ids (POSTFX_VIEW_BASE..MAX_VIEW).
/// Reset every frame by `resetPostFxFrame` (called from `window.beginFrame`) so
/// the small band is reused frame-to-frame and never exhausts across frames.
var postfx_next_view: u16 = POSTFX_VIEW_BASE;

/// Reset the transient post-fx view cursor to the base of the band. Called once
/// per frame at frame start; zero-cost (a single store) and harmless on frames
/// with no post-fx. Keeping the reset at the frame boundary — not inside the
/// pass chain — is what bounds the band to `#passes` ids per frame.
pub fn resetPostFxFrame() void {
    postfx_next_view = POSTFX_VIEW_BASE;
}

/// Hand out the next transient post-fx view id for THIS frame. Monotonic within a
/// frame (so submit order == bgfx execution order), reset each frame. Clamps at
/// the top of the band: an absurdly long stack (> band size) reuses the last id
/// (a degraded pixel, never an out-of-range view or an RT-band collision) rather
/// than wrapping into the persistent RT range.
fn allocPostFxView() u16 {
    const v = postfx_next_view;
    if (postfx_next_view < MAX_VIEW) postfx_next_view += 1;
    return v;
}

// ── Per-camera viewport views (N-camera split-screen, labelle-bgfx#51) ──
// bgfx view state (rect/scissor) is PER-VIEW, not per-draw, and a view's rect
// is whatever was set LAST when the frame executes. All gfx draws used to share
// the primary view, so with N active cameras (the gfx renderer's layer-outer /
// camera-inner loop calling `setViewport` once per camera pass) only the LAST
// camera's rect survived — every camera's sprites rendered into one rect.
//
// Fix: each viewport SEGMENT of a frame — a maximal run of draws under one
// `setViewport` rect (or one full-window `clearViewport` stretch after the
// band is engaged) — gets its OWN transient view from this band, carrying its
// own rect + scissor. Segments are handed out monotonically, so bgfx's
// ascending-id execution == submission order and the frame composites exactly
// as the renderer emitted it (world halves, then pinned UI on top, then imgui).
// Consecutive requests with the SAME state collapse into the current segment,
// so a single-camera letterboxed frame costs exactly one band view.
//
// The band engages LAZILY: until the first real `applyCameraViewport` of a
// frame, `clearCameraViewport` keeps the legacy behaviour (rect + scissor-off
// on the PRIMARY view) — a game with no authored viewports (every golden/probe)
// takes the primary-only path, byte-identical to the pre-#51 renderer.
//
// Ordering vs the other bands: with no live render target bgfx's default
// ascending order runs PRIMARY (0, the frame clear) first, then the camera
// band — clear first, segments over it, correct. With live targets
// `sequenceViews` pins the same relative order explicitly (scene RT views →
// post-fx band → primary → camera band).
//
// Post-fx interaction (v1, documented): whole-frame COLLAPSE. While a
// render-target pass is open (`renderTargetActive()` — the post-fx driver
// renders the whole scene into its design-sized ping-pong target) the gfx
// facade's `applyCameraViewport`/`clearCameraViewport` are a NO-OP, so this
// band never engages mid-RT-pass. The scene renders into the RT with the full
// design canvas (a single fullscreen camera — the common post-fx case —
// composes correctly), post-fx processes the whole RT, then composites to the
// backbuffer. This avoids BOTH mis-mapping a physical rect into the RT's design
// space AND reusing one RT view across N camera segments (round-1 review). True
// per-camera post-fx (distinct RT-bound band views in target space, ordered
// before the post-fx band) is the deliberate follow-up.

/// Per-frame cursor for transient camera-segment views. Reset each frame by
/// `resetCameraFrame` (called from `window.beginFrame`).
var camera_next_view: u16 = CAMERA_VIEW_BASE;
/// Whether any real viewport rect engaged the band THIS frame. Until then the
/// full-window path stays on the primary view (legacy, golden-identical).
var camera_band_engaged: bool = false;
/// The current segment's state, for collapsing identical consecutive requests:
/// rect (x, y, w, h) and whether it is scissored (false = full-window segment).
var camera_seg_rect: [4]u16 = .{ 0, 0, 0, 0 };
var camera_seg_scissored: bool = false;
/// True when the current segment is the degenerate EMPTY-clip segment (a
/// zero-area camera viewport, review r3) — kept distinct from a normal rect so
/// consecutive degenerate viewports collapse into one band view.
var camera_seg_empty: bool = false;
/// Warn once per process when a frame overflows the band's
/// `CAMERA_SEGMENT_CAP` segments (the overflow segments share the last view —
/// degraded rects, never a crash).
var camera_band_overflow_warned: bool = false;

/// The framebuffer that STANDS IN for the backbuffer on this run: INVALID means
/// "bgfx's real backbuffer" (every windowed run), and `window.initHeadless`
/// points it at the offscreen capture framebuffer so a surfaceless run
/// composites into the SAME image the capture reads back; cleared on teardown.
/// Consulted by every binding here that would otherwise mean "the backbuffer" —
/// the camera-segment band and a destroyed target's freed view.
var backbuffer_fb: bgfx.FrameBufferHandle = .{ .idx = INVALID };

/// Substitute `fb` for the backbuffer across the WHOLE bgfx view range, and
/// record it as the default for the views this module binds later.
///
/// Called by `window.initHeadless` (labelle-bgfx#61). A surfaceless bgfx has no
/// backbuffer, yet every one of bgfx's 256 views defaults to it — so ANY view
/// that receives a draw without an explicit framebuffer binding trips the
/// Vulkan backend's `"Rendering to backbuffer in headless mode."` assert and
/// `debugBreak()`s the process. Views this backend owns rebind themselves at
/// use; views it does NOT own — most importantly Dear ImGui's dedicated overlay
/// view, which lives in the labelle-imgui bridge and knows nothing about
/// surfaceless runs — would otherwise be left pointing at nothing. Sweeping the
/// range makes "unbound" mean "the capture framebuffer" instead of "crash", for
/// this backend's own views and any third-party one alike.
///
/// This SUBSUMES the narrower #51 binding it replaces (which pointed only the
/// per-camera viewport band at the capture framebuffer).
///
/// Pass an INVALID handle to restore the real-backbuffer default (teardown).
/// The sweep is deliberately one-directional: `reset` unbinds the specific
/// bands it owns immediately before `bgfx.shutdown`, and re-pointing all 256
/// views at a backbuffer that may not exist is exactly the state being avoided.
pub fn setBackbufferSubstitute(fb: bgfx.FrameBufferHandle) void {
    backbuffer_fb = fb;
    if (fb.idx == INVALID) return;
    var view: u16 = 0;
    while (view <= MAX_VIEW) : (view += 1) {
        bgfx.setViewFrameBuffer(view, fb);
    }
}

/// Re-apply every view's framebuffer binding after a `bgfx.reset`
/// (labelle-bgfx#125). bgfx's `Context::reset` resets EVERY view's framebuffer
/// to the backbuffer (`m_view[ii].setFrameBuffer(BGFX_INVALID_HANDLE)`), but
/// this backend binds views once: a render target's view in `create`, and on a
/// surfaceless run every view to the capture framebuffer in
/// `setBackbufferSubstitute`. So after a resize, rotation or vsync toggle the
/// post-fx scene pass drew to the backbuffer while the chain sampled a target
/// that was only cleared: a dark frame with a smeared blob. Must run after
/// EVERY `bgfx.reset`; `window.resetBackbuffer` is the only caller of
/// `bgfx.reset` and does this. View rects and clears survive a reset, so only
/// the framebuffer is re-applied.
pub fn rebindViewsAfterReset() void {
    if (backbuffer_fb.idx != INVALID) {
        var view: u16 = 0;
        while (view <= MAX_VIEW) : (view += 1) bgfx.setViewFrameBuffer(view, backbuffer_fb);
    }
    var id: u16 = 1;
    while (id <= RT_VIEW_MAX) : (id += 1) {
        if (view_in_use[id] and view_fb[id].idx != INVALID) bgfx.setViewFrameBuffer(id, view_fb[id]);
    }
}

/// Reset the per-frame camera-segment cursor and drop back to the primary view.
/// Called once per frame from `window.beginFrame` (alongside `resetPostFxFrame`)
/// so the band is reused frame-to-frame; also restores the active view when the
/// previous frame ended inside a band segment (e.g. imgui drew into the last
/// full-window segment). The active-view restore keys ONLY off the view id
/// being in the band — not the engagement flag — so a stale band view can never
/// leak into the new frame's primary-view draws (gemini review).
pub fn resetCameraFrame() void {
    if (programs.activeView() >= CAMERA_VIEW_BASE and programs.activeView() <= CAMERA_VIEW_MAX) {
        programs.setActiveView(programs.PRIMARY_VIEW);
    }
    camera_next_view = CAMERA_VIEW_BASE;
    camera_band_engaged = false;
    camera_seg_scissored = false;
    camera_seg_empty = false;
    camera_seg_rect = .{ 0, 0, 0, 0 };
}

/// True while a render-target pass is open (post-fx scene capture / mirror). The
/// gfx facade consults this to COLLAPSE per-camera viewports to whole-frame
/// under post-fx (the documented v1) — see `gfx.applyCameraViewport`.
pub fn renderTargetActive() bool {
    return stack_depth > 0;
}

/// Hand out the next transient camera-segment view id for THIS frame.
/// Monotonic within a frame (submit order == bgfx execution order); clamps at
/// the band top — an absurd segment count reuses the last id (degraded rects
/// for the overflow, never an out-of-band view id). Skips FOREIGN ids (the
/// imgui overlay view, #63), so the band holds `CAMERA_SEGMENT_CAP` segments.
fn nextCameraView() u16 {
    const v = camera_next_view;
    if (camera_next_view < CAMERA_VIEW_MAX) {
        camera_next_view += 1;
        // The comptime check guarantees CAMERA_VIEW_MAX is not foreign, so
        // this skip always stops inside the band.
        while (isForeignView(camera_next_view)) camera_next_view += 1;
    } else if (!camera_band_overflow_warned) {
        camera_band_overflow_warned = true;
        std.log.warn(
            "bgfx: >{d} viewport segments in one frame — overflow segments share the last view (labelle-bgfx#51)",
            .{CAMERA_SEGMENT_CAP},
        );
    }
    guardForeignView(v);
    return v;
}

/// Last line of defence (#63): a camera segment must never be handed a view id
/// another allocator owns. Unreachable by construction (`nextCameraView` skips
/// them), so this only fires if the partition is edited inconsistently — and
/// then loudly and by name, instead of as a silent rendering corruption.
fn guardForeignView(v: u16) void {
    if (isForeignView(v)) {
        std.log.err(
            "bgfx: camera segment was about to use foreign view {d} (FOREIGN_VIEWS={any}) — view-id partition broken (labelle-bgfx#63)",
            .{ v, FOREIGN_VIEWS },
        );
        std.debug.assert(false);
    }
}

/// Open (or reuse) a band segment with the given rect/scissor state and route
/// subsequent draws at it. Shared tail of `applyCameraViewport` /
/// `clearCameraViewport`; `scissored` selects rect-scissor vs scissor-off.
fn openCameraSegment(x: u16, y: u16, w: u16, h: u16, scissored: bool) void {
    if (camera_band_engaged and camera_seg_scissored == scissored and
        camera_seg_rect[0] == x and camera_seg_rect[1] == y and
        camera_seg_rect[2] == w and camera_seg_rect[3] == h)
    {
        return; // identical consecutive request — stay in the current segment
    }
    const v = nextCameraView();
    // Segments composite over the primary's frame clear — never clear here.
    bgfx.setViewFrameBuffer(v, backbuffer_fb);
    bgfx.setViewClear(v, bgfx.ClearFlags_None, 0, 1.0, 0);
    // `setViewRect` takes x/y as i16 since bgfx API 161 (upstream "Allow
    // negative x/y in bgfx::setViewRect"); this segment's are u16. Note
    // `setViewScissor` below still takes u16 — only the rect moved. Clamp
    // rather than `@intCast`: an origin past 32767 (a >32k-pixel framebuffer)
    // would panic in safe builds and wrap negative in unchecked ones.
    const max_i16: u16 = std.math.maxInt(i16);
    bgfx.setViewRect(v, @intCast(@min(x, max_i16)), @intCast(@min(y, max_i16)), w, h, 0.0, 1.0);
    if (scissored) {
        bgfx.setViewScissor(v, x, y, w, h);
    } else {
        bgfx.setViewScissor(v, 0, 0, 0, 0); // bgfx's "scissor off" sentinel
    }
    programs.setActiveView(v);
    camera_band_engaged = true;
    camera_seg_scissored = scissored;
    camera_seg_empty = false;
    camera_seg_rect = .{ x, y, w, h };
}

/// Open a band segment that renders NOTHING — a degenerate (zero-area) camera
/// viewport (labelle-bgfx#51, round-3 review). The view rect stays the full
/// framebuffer (a VALID viewport — a 0-size bgfx view rect risks driver
/// validation errors, notably on Metal), but an EMPTY, non-sentinel scissor
/// `(1, 1, 0, 0)` clips every fragment: origin ≠ 0 so it is NOT bgfx's all-zero
/// "scissor off" sentinel, and 0 area passes no pixels. So a degenerate camera's
/// draws land in their OWN clipped-empty band view — they draw nothing AND
/// cannot leak into the previous camera's segment (the round-2 full-window
/// fallback was the wrong semantic: a zero-area viewport must output zero).
/// Consecutive degenerate viewports collapse into one band view.
pub fn applyCameraViewportEmpty(full_w: u16, full_h: u16) void {
    if (camera_band_engaged and camera_seg_empty) return; // collapse consecutive
    const v = nextCameraView();
    bgfx.setViewFrameBuffer(v, backbuffer_fb);
    bgfx.setViewClear(v, bgfx.ClearFlags_None, 0, 1.0, 0);
    bgfx.setViewRect(v, 0, 0, full_w, full_h, 0.0, 1.0);
    bgfx.setViewScissor(v, 1, 1, 0, 0); // empty, non-sentinel → clips all
    programs.setActiveView(v);
    camera_band_engaged = true;
    camera_seg_scissored = true;
    camera_seg_empty = true;
    camera_seg_rect = .{ 1, 1, 0, 0 };
}

/// Apply a per-camera screen viewport in PHYSICAL framebuffer pixels (the
/// backend half of the gfx renderer's `applyViewport`, labelle-bgfx#51). Routes
/// subsequent draws into a band segment carrying this rect + scissor, so each
/// camera of a split-screen frame renders into its own screen region
/// simultaneously. Backbuffer-only: the RT-pass collapse (whole-frame post-fx)
/// is decided one level up in `gfx.applyCameraViewport`, which no-ops when
/// `renderTargetActive()`, so this never runs mid-RT-pass.
pub fn applyCameraViewport(x: u16, y: u16, w: u16, h: u16) void {
    openCameraSegment(x, y, w, h, true);
}

/// Restore full-window rendering (`full_w`×`full_h` = the framebuffer size) —
/// the backend half of the gfx renderer's `clearViewport`. Before any camera
/// rect engaged the band this frame, this keeps the LEGACY primary-view path
/// (rect + scissor-off on view 0) so viewport-less games are byte-identical to
/// the pre-#51 renderer; after engagement it opens a full-window band segment
/// so pinned/UI passes keep executing in submission order over the camera rects.
/// Backbuffer-only (see `applyCameraViewport`).
pub fn clearCameraViewport(full_w: u16, full_h: u16) void {
    if (!camera_band_engaged) {
        bgfx.setViewRect(programs.PRIMARY_VIEW, 0, 0, full_w, full_h, 0.0, 1.0);
        bgfx.setViewScissor(programs.PRIMARY_VIEW, 0, 0, 0, 0);
        return;
    }
    openCameraSegment(0, 0, full_w, full_h, false);
}

/// Create an offscreen render target sized `w`×`h`. Returns an INVALID target
/// (`.isValid() == false`) when the view budget is exhausted, the size is zero,
/// or bgfx fails to allocate the framebuffer — callers must check before use.
/// The color attachment is created sampleable (implicit `BGFX_TEXTURE_RT`) and
/// clamped, so it composites back cleanly with `draw` (no edge wrap on a mirror).
pub fn create(w: u16, h: u16) RenderTarget {
    if (w == 0 or h == 0) {
        std.log.warn("bgfx: render target needs positive dimensions (got {d}x{d})", .{ w, h });
        return invalidTarget();
    }
    const view = allocView() orelse {
        std.log.warn("bgfx: render-target view budget exhausted (>{d} live) — offscreen/mirror create failed", .{MAX_VIEW});
        return invalidTarget();
    };

    // `createFrameBuffer` implies BGFX_TEXTURE_RT; add clamp so sampling a
    // mirror's edge doesn't wrap. Filtering stays at bgfx's default (bilinear).
    const flags: u64 = bgfx.SamplerFlags_UClamp | bgfx.SamplerFlags_VClamp;
    const fb = bgfx.createFrameBuffer(w, h, .RGBA8, flags);
    if (fb.idx == INVALID) {
        // Leave the view free (no leak) and say why — a mirror silently going
        // blank is otherwise painful to diagnose.
        std.log.warn("bgfx: render-target framebuffer creation failed ({d}x{d})", .{ w, h });
        return invalidTarget();
    }

    view_in_use[view] = true;
    view_fb[view] = fb;

    bgfx.setViewFrameBuffer(view, fb);
    bgfx.setViewRect(view, 0, 0, w, h, 0.0, 1.0);
    bgfx.setViewClear(view, bgfx.ClearFlags_Color | bgfx.ClearFlags_Depth, DEFAULT_CLEAR, 1.0, 0);
    // A new target extends the view range, so re-assert "primary composites
    // last". No-op-cheap and keeps mirror ordering correct as targets appear.
    sequenceViews();

    return .{
        .fb = fb,
        .color = bgfx.getTexture(fb, 0),
        .view = view,
        .width = w,
        .height = h,
    };
}

/// Free a render target's GPU resources and invalidate the handle. Because
/// `createFrameBuffer` owns its color texture, destroying the framebuffer frees
/// the texture too. The view's framebuffer binding is cleared first so a stale
/// view id can never draw into freed memory.
pub fn destroy(rt: *RenderTarget) void {
    if (!rt.isValid()) return;
    // Hand the freed view back to the run's BACKBUFFER STAND-IN, not to a hard
    // INVALID (labelle-bgfx#61): on a surfaceless run INVALID means "the
    // backbuffer that does not exist", so a recycled id that ever received a
    // draw before `create` rebound it would assert inside bgfx. On a windowed
    // run `backbuffer_fb` IS invalid, so this is byte-identical to the old line.
    bgfx.setViewFrameBuffer(rt.view, backbuffer_fb);
    bgfx.destroyFrameBuffer(rt.fb);
    if (rt.view <= MAX_VIEW) {
        view_in_use[rt.view] = false; // recycle the id
        view_fb[rt.view] = .{ .idx = INVALID };
    }
    // Re-sequence so the freed view drops out of the "render targets before
    // primary" order (harmless if it was the last one — becomes the default).
    sequenceViews();
    rt.fb = .{ .idx = INVALID };
    rt.color = .{ .idx = INVALID };
    rt.view = INVALID;
}

/// Saved active views for nested `begin`/`end` (a target rendered while another
/// is already active). Fixed shallow depth — offscreen passes don't nest deeply.
var view_stack: [8]u16 = undefined;
/// Count of open `begin`s. Incremented on EVERY `begin` (even past the stack
/// capacity) so `begin`/`end` always balance: the saved view is only stored for
/// the first `view_stack.len` levels; deeper levels restore to the primary
/// (acceptable degradation for absurd nesting) but never desync the counter.
var stack_depth: usize = 0;
/// The letterbox surface each open `begin` replaced, restored by `end`
/// (#120): null = the framebuffer, else an enclosing target's size.
var size_stack: [8]?[2]i32 = undefined;

/// Point every subsequent draw at `rt`'s framebuffer. Balance with `end`.
/// `touch` guarantees bgfx clears/processes the view even if the pass submits no
/// draws — the same reason `window.beginFrame` touches the primary view.
pub fn begin(rt: RenderTarget) void {
    if (!rt.isValid()) return;
    if (stack_depth < view_stack.len) {
        view_stack[stack_depth] = programs.activeView();
        size_stack[stack_depth] = state.targetSize();
    }
    stack_depth += 1; // always, so `end` stays balanced even past capacity
    programs.setActiveView(rt.view);
    // Draws now land in `rt`: letterbox into IT, not the framebuffer (#120).
    state.setTargetSize(.{ rt.width, rt.height });
    bgfx.touch(rt.view);
}

/// Restore the draw target to whatever was active before the matching `begin`
/// (the primary view, or an enclosing target). Safe to call unbalanced — with no
/// open `begin` it falls back to the primary view.
pub fn end() void {
    if (stack_depth == 0) {
        programs.setActiveView(programs.PRIMARY_VIEW);
        state.setTargetSize(null);
        return;
    }
    stack_depth -= 1;
    const restore: u16 = if (stack_depth < view_stack.len)
        view_stack[stack_depth]
    else
        programs.PRIMARY_VIEW; // beyond the saved depth — best-effort
    programs.setActiveView(restore);
    // Beyond the saved depth, fall back to the framebuffer, like the view.
    state.setTargetSize(if (stack_depth < size_stack.len) size_stack[stack_depth] else null);
}

/// Composite a finished render target into the CURRENT view (call this OUTSIDE
/// the target's own `begin`/`end`) at `dest`, modulated by `tint` — the mirror.
///
/// Handles the backend Y convention: OpenGL render-target textures are
/// bottom-left origin, so the source is v-flipped there (via `buildQuadVertices`'
/// negative-height flip convention) to keep the mirrored image upright. Vulkan /
/// Metal / D3D are top-left origin and sample straight.
pub fn draw(rt: RenderTarget, dest: types.Rectangle, tint: types.Color) void {
    if (!rt.isValid()) return;

    const caps = bgfx.getCaps();
    const flip = caps != null and caps.*.originBottomLeft;
    const w_f: f32 = @floatFromInt(rt.width);
    const h_f: f32 = @floatFromInt(rt.height);
    const source: types.Rectangle = .{
        .x = 0,
        .y = 0,
        .width = w_f,
        .height = if (flip) -h_f else h_f, // negative height ⇒ flip_y
    };
    texture.drawExternalTexture(rt.color, rt.width, rt.height, source, dest, .{ .x = 0, .y = 0 }, 0, tint);
}

// ── Opaque u32-handle API (engine / game facing) ───────────────────────
// The engine and game code only ever see a `u32` id — never the `RenderTarget`
// struct or any bgfx handle — exactly like a texture handle (`texture_id`). This
// is what the labelle-gfx/labelle-engine optional-capability seam forwards to.
//
// The id IS the target's bgfx view (1..MAX_VIEW). View 0 is the primary, so it
// can never be a target — which makes `0` a natural INVALID sentinel.

/// Returned by `createId` on failure; never a valid target id.
pub const INVALID_ID: u32 = 0;

/// id → live target, indexed by the target's view id. Initialised to invalid so
/// a stale/never-allocated id is rejected by `validId` without reading garbage.
const invalid_rt: RenderTarget = .{ .fb = .{ .idx = INVALID }, .color = .{ .idx = INVALID }, .view = INVALID, .width = 0, .height = 0 };
var targets: [MAX_VIEW + 1]RenderTarget = @splat(invalid_rt);

fn validId(id: u32) bool {
    return id >= 1 and id <= MAX_VIEW and targets[id].isValid() and targets[id].view == id;
}

/// Create an offscreen target `w`×`h`, returning an opaque id, or `INVALID_ID`
/// on failure (view budget exhausted / bad size / framebuffer failure — each
/// logged by `create`). The engine hands this id straight back to `beginId` /
/// `drawId` / `destroyId`.
pub fn createId(w: u16, h: u16) u32 {
    const rt = create(w, h);
    if (!rt.isValid()) return INVALID_ID;
    targets[rt.view] = rt;
    return rt.view;
}

/// Point subsequent draws at target `id` (no-op on an unknown id). Balance with
/// `end` — the same `end` the struct API uses, since the active-view stack is
/// shared.
pub fn beginId(id: u32) void {
    if (!validId(id)) return;
    begin(targets[id]);
}

/// Composite finished target `id` into the current view at `dest` (the mirror).
pub fn drawId(id: u32, dest: types.Rectangle, tint: types.Color) void {
    if (!validId(id)) return;
    draw(targets[id], dest, tint);
}

/// Free target `id` and invalidate it (no-op on an unknown id). The id (its view)
/// recycles for a future `createId`.
pub fn destroyId(id: u32) void {
    if (!validId(id)) return;
    destroy(&targets[id]);
}

/// Free + forget EVERY pooled render target. Called from the window teardown
/// path (`window.teardownSurface`) BEFORE `bgfx.shutdown`, on both clean shutdown
/// and Android surface loss (`APP_CMD_TERM_WINDOW`, where engine state survives a
/// context teardown). Two jobs:
///   1. destroy the framebuffers while the context is still alive, so bgfx
///      doesn't report them as leaks (#384); and
///   2. invalidate the pool + view occupancy, so no stale id survives as
///      `validId` into a RESTORED context — otherwise a resumed game could
///      `beginRenderTarget`/`drawRenderTarget` with handles from the dead context.
pub fn reset() void {
    var id: u16 = 1;
    while (id <= RT_VIEW_MAX) : (id += 1) {
        if (view_in_use[id] and targets[id].fb.idx != INVALID) {
            bgfx.setViewFrameBuffer(id, .{ .idx = INVALID });
            bgfx.destroyFrameBuffer(targets[id].fb);
        }
        view_in_use[id] = false;
        view_fb[id] = .{ .idx = INVALID };
        targets[id] = invalid_rt;
    }
    // Unbind the transient post-fx band too: `applyPostPass` binds a destroyed
    // target's framebuffer to a band view for a single submit, and though a band
    // view never draws until rebound, dropping the binding here keeps no stale
    // framebuffer handle referenced into a torn-down (Android surface-loss) context.
    id = POSTFX_VIEW_BASE;
    while (id <= MAX_VIEW) : (id += 1) {
        bgfx.setViewFrameBuffer(id, .{ .idx = INVALID });
    }
    postfx_next_view = POSTFX_VIEW_BASE;
    // And every remaining view — the camera band (#51) plus, since #61, the
    // whole range, because `setBackbufferSubstitute` bound ALL 256 views to the
    // headless capture framebuffer that `window.teardownSurface` is about to
    // destroy. Sweeping the lot is what guarantees no stale handle survives into
    // a restored context (Android surface loss), and it is a handful of cheap
    // state writes on a teardown path.
    id = 0;
    while (id <= MAX_VIEW) : (id += 1) {
        bgfx.setViewFrameBuffer(id, .{ .idx = INVALID });
    }
    backbuffer_fb = .{ .idx = INVALID };
    resetCameraFrame();
}

// ── Post-fx sub-surface (full-screen pass stack, labelle-gfx#305 P2 Slice B) ──
// The backend half of the post-fx seam: `applyPostPass` renders ONE full-screen
// pass reading render target `src` and writing render target `dst`; the gfx
// `PostFxDriver` (RFC §2.4) allocates the two ping-pong targets (via the opaque
// `createId` above) and sequences the src→dst hops. `postPassSupported` advertises
// which curated passes bgfx implements — all four, here. Both are optional,
// `@hasDecl`-gated contract decls; forwarded out through `gfx.zig`.

/// Which curated post-fx passes this bgfx backend implements (labelle-gfx#305).
/// bgfx does all four built-ins (fs_bloom / fs_vignette / fs_color_grade /
/// fs_crt). The gfx driver consults this before every pass; a `false` here would
/// make the driver skip that pass (warn-once) and run the rest.
pub fn postPassSupported(kind: PostPassKind) bool {
    return switch (kind) {
        .bloom, .vignette, .color_grade, .crt => true,
    };
}

/// Apply ONE full-screen post-fx pass: sample render target `src`, write render
/// target `dst`, under `pass`. No-ops on an unknown/identical id pair (the driver
/// never passes those, but a stale id must not scribble). `color_grade` with a
/// zero/dead LUT handle degrades to a straight `src`→`dst` blit (RFC §3) so the
/// ping-pong chain stays contiguous — never a black frame.
///
/// Ordering (labelle-gfx#305 fix): the pass does NOT submit into `dst`'s OWN view
/// (whose id is tied to `dst`'s identity — the source of the ping-pong mis-order
/// on an even stack). It submits into a fresh MONOTONIC transient post-fx view
/// (`allocPostFxView`) bound to `dst`'s framebuffer for this submit. bgfx executes
/// views in ascending id order and `sequenceViews` sorts the whole post-fx band
/// AFTER the scene's RT views and BEFORE the primary, so submit order == execution
/// order and every pass reads a target only after the earlier pass has written it.
pub fn applyPostPass(pass: PostPass, src: RenderTargetId, dst: RenderTargetId) void {
    if (!validId(src) or !validId(dst) or src == dst) return;
    const s = targets[src];
    const d = targets[dst];

    // Bind dst's framebuffer to a fresh transient view for THIS submit. The view
    // id — not dst's identity — drives execution order. A full-screen opaque
    // replace owns every dst texel, so no clear is needed (ClearFlags_None).
    const view = allocPostFxView();
    bgfx.setViewFrameBuffer(view, d.fb);
    bgfx.setViewRect(view, 0, 0, d.width, d.height, 0.0, 1.0);
    bgfx.setViewClear(view, bgfx.ClearFlags_None, 0, 1.0, 0);

    const saved = programs.activeView();
    programs.setActiveView(view);
    defer programs.setActiveView(saved);

    // Resolve the LUT strip for color_grade (a plain texture-pool handle). A
    // zero/dead handle degrades to a passthrough blit rather than a black quad.
    if (pass.kind == .color_grade) {
        // `MaterialUniforms.aux_texture` / `PostPassUniforms.aux_texture` are
        // still bare `u32` in the core contract, and they carry a BACKEND
        // texture id (this is fed straight to `handleForId`). Retag at the
        // boundary until that surface is typed too — see labelle-gfx#328.
        const lut_id = pass.uniforms.aux_texture;
        const lut = texture.handleForId(@fromBackingInt(@intCast(lut_id)));
        if (lut_id == 0 or lut.idx == INVALID) {
            programs.submitFullscreenBlit(s.color);
            return;
        }
        programs.submitPostPass(pass.kind, pass.uniforms, s.color, d.width, d.height, lut);
        return;
    }

    programs.submitPostPass(pass.kind, pass.uniforms, s.color, d.width, d.height, .{ .idx = INVALID });
}

/// Make bgfx draw the scene's render-target views, THEN the transient post-fx
/// band, THEN the primary — regardless of bgfx's default ascending-id order.
/// Without this the primary (view 0) composites first and a mirror / post-fx
/// resolve samples last frame's target. Idempotent; re-issued by `create`
/// whenever the view range grows.
///
/// Order emitted (covers the full [0, MAX_VIEW] range exactly once):
///   1. live persistent RT views (1..RT_VIEW_MAX), ascending — the scene targets;
///      they feed both mirrors and the post-fx passes, so they run first;
///   2. the ENTIRE post-fx band (POSTFX_VIEW_BASE..MAX_VIEW), ascending — a pass
///      submits into a monotonic transient view here (`applyPostPass`), so this
///      band runs AFTER the scene targets and BEFORE the primary, and within it
///      pass order == id order == execution order (the #305 fix);
///   3. the PRIMARY (0) — the frame clear + any pre-viewport draws;
///   4. the CAMERA band (CAMERA_VIEW_BASE..CAMERA_VIEW_MAX), ascending — the
///      per-camera viewport segments (#51) composite OVER the primary's clear
///      into the backbuffer, in submission order (matching bgfx's default
///      ascending order on the no-render-target path);
///   5. the free RT-band ids — inert (no draws), slot position irrelevant.
///
/// Only ever called once at least one target exists, so a game that uses no
/// render targets keeps bgfx's untouched default order (primary first, camera
/// band after by ascending id) — zero behavioural change on the common path.
fn sequenceViews() void {
    var order: [MAX_VIEW + 1]bgfx.ViewId = undefined;
    var n: u16 = 0;
    // 1. live persistent RT views (scene targets), ascending.
    var id: u16 = 1;
    while (id <= RT_VIEW_MAX) : (id += 1) {
        if (view_in_use[id]) {
            order[n] = id;
            n += 1;
        }
    }
    // 2. the whole post-fx transient band, ascending — after the scene targets,
    //    before the primary. Included unconditionally: an unused band view carries
    //    no draws, so its slot is harmless, and this keeps the relative order fixed.
    id = POSTFX_VIEW_BASE;
    while (id <= MAX_VIEW) : (id += 1) {
        order[n] = id;
        n += 1;
    }
    // 3. PRIMARY: the frame clear + pre-viewport draws.
    order[n] = programs.PRIMARY_VIEW; // 0
    n += 1;
    // 4. the camera-segment band (#51), ascending — composites over the primary.
    id = CAMERA_VIEW_BASE;
    while (id <= CAMERA_VIEW_MAX) : (id += 1) {
        order[n] = id;
        n += 1;
    }
    // 5. free RT-band ids (inert).
    id = 1;
    while (id <= RT_VIEW_MAX) : (id += 1) {
        if (!view_in_use[id]) {
            order[n] = id;
            n += 1;
        }
    }
    bgfx.setViewOrder(0, n, &order);
}

// ── Tests ──────────────────────────────────────────────────────────────
// The GPU-touching paths (create/begin/draw) need a live bgfx device and are
// exercised by the build's mirror probe on-device. What runs host-side here is
// the pure view-id bookkeeping, which must never hand out the primary view or
// exceed the bgfx view cap.
const testing = std.testing;

test "view-id allocation recycles, skips the primary, and reports exhaustion" {
    const saved = view_in_use;
    defer view_in_use = saved;
    view_in_use = @splat(false);

    // First alloc is a valid RT id — never the primary — and within the cap.
    const a = allocView().?;
    try testing.expect(a != programs.PRIMARY_VIEW);
    try testing.expect(a >= 1 and a <= MAX_VIEW);
    view_in_use[a] = true;

    // A second alloc is distinct.
    const b = allocView().?;
    try testing.expect(b != a);
    view_in_use[b] = true;

    // Freeing `a` RECYCLES it (lowest free id) — the whole point of the fix.
    view_in_use[a] = false;
    try testing.expectEqual(a, allocView().?);

    // Fully occupied ⇒ exhaustion is reported, not a collision.
    view_in_use = @splat(true);
    try testing.expect(allocView() == null);
}

test "persistent RT views never collide with the camera or post-fx bands" {
    // The three bands partition [0, MAX_VIEW]: primary (0), persistent RTs
    // (1..RT_VIEW_MAX), camera segments (CAMERA_VIEW_BASE..CAMERA_VIEW_MAX,
    // #51), post-fx passes (POSTFX_VIEW_BASE..MAX_VIEW). Pin the boundaries so
    // a future band resize can't silently overlap them.
    try testing.expect(RT_VIEW_MAX < CAMERA_VIEW_BASE);
    try testing.expect(CAMERA_VIEW_MAX < POSTFX_VIEW_BASE);
    try testing.expect(POSTFX_VIEW_BASE <= MAX_VIEW);

    const saved = view_in_use;
    defer view_in_use = saved;
    view_in_use = @splat(false);
    // Even with every RT slot taken, allocView must stop BELOW the camera band.
    var id: u16 = 1;
    while (id <= RT_VIEW_MAX) : (id += 1) view_in_use[id] = true;
    try testing.expect(allocView() == null);
}

test "clearing the backbuffer substitute records the handle and issues no bgfx call (#61)" {
    // Only the INVALID direction is host-testable: the SUBSTITUTE direction
    // sweeps all 256 views through `bgfx.setViewFrameBuffer`, which needs a live
    // device (`surfaceless-scale-probe` covers it on-device, and would fail
    // without it — verified by reverting the sweep). What matters here is the
    // early return: teardown passes INVALID, and if that fell through to the
    // sweep it would re-point every view at a backbuffer a surfaceless run does
    // not have — reintroducing the very state #61 is about — as well as crashing
    // this host test outright.
    const saved = backbuffer_fb;
    defer backbuffer_fb = saved;
    backbuffer_fb = .{ .idx = 7 };
    setBackbufferSubstitute(.{ .idx = INVALID });
    try testing.expectEqual(INVALID, backbuffer_fb.idx);
}

test "camera-segment views are monotonic per frame, clamp at the band top, and reset (#51)" {
    const saved_cursor = camera_next_view;
    const saved_engaged = camera_band_engaged;
    const saved_warned = camera_band_overflow_warned;
    defer {
        camera_next_view = saved_cursor;
        camera_band_engaged = saved_engaged;
        camera_band_overflow_warned = saved_warned;
    }
    camera_next_view = CAMERA_VIEW_BASE;
    camera_band_engaged = false;
    camera_band_overflow_warned = true; // silence the overflow warn in the test

    // Monotonic within a frame — segment order == bgfx execution order.
    const a = nextCameraView();
    const b = nextCameraView();
    try testing.expectEqual(CAMERA_VIEW_BASE, a);
    try testing.expectEqual(CAMERA_VIEW_BASE + 1, b);

    // Clamps at the band top: never a post-fx or RT id.
    camera_next_view = CAMERA_VIEW_MAX;
    try testing.expectEqual(CAMERA_VIEW_MAX, nextCameraView());
    try testing.expectEqual(CAMERA_VIEW_MAX, nextCameraView()); // reuse, no overflow

    // Frame reset returns the cursor to the base and disengages the band.
    camera_band_engaged = true;
    resetCameraFrame();
    try testing.expectEqual(CAMERA_VIEW_BASE, camera_next_view);
    try testing.expect(!camera_band_engaged);
}

test "camera segments never land on the imgui view, even at 9+ per frame (#63)" {
    const saved_cursor = camera_next_view;
    const saved_engaged = camera_band_engaged;
    const saved_warned = camera_band_overflow_warned;
    defer {
        camera_next_view = saved_cursor;
        camera_band_engaged = saved_engaged;
        camera_band_overflow_warned = saved_warned;
    }
    // The imgui view really is inside the camera band — the case being guarded.
    try testing.expect(IMGUI_VIEW >= CAMERA_VIEW_BASE and IMGUI_VIEW <= CAMERA_VIEW_MAX);
    try testing.expect(isForeignView(IMGUI_VIEW));
    try testing.expectEqual(@as(u16, CAMERA_VIEW_MAX - CAMERA_VIEW_BASE), CAMERA_SEGMENT_CAP);

    resetCameraFrame();
    camera_band_overflow_warned = true; // silence the overflow warn in the test

    // Fill the whole band in one frame (well past the 9th segment, which used
    // to be view 200): every id is distinct, in-band, ascending and not imgui's.
    var seen: [MAX_VIEW + 1]bool = @splat(false);
    var prev: u16 = 0;
    var i: u16 = 0;
    while (i < CAMERA_SEGMENT_CAP) : (i += 1) {
        const v = nextCameraView();
        try testing.expect(v != IMGUI_VIEW);
        try testing.expect(v >= CAMERA_VIEW_BASE and v <= CAMERA_VIEW_MAX);
        try testing.expect(v > prev);
        try testing.expect(!seen[v]);
        seen[v] = true;
        prev = v;
    }
    // The 8th and 9th segments straddle the reserved id.
    try testing.expect(seen[IMGUI_VIEW - 1] and seen[IMGUI_VIEW + 1]);
    // Band cap: the last segment is the band top, and overflow reuses it.
    try testing.expectEqual(CAMERA_VIEW_MAX, prev);
    try testing.expectEqual(CAMERA_VIEW_MAX, nextCameraView());
    try testing.expectEqual(CAMERA_VIEW_MAX, nextCameraView());

    // Next frame starts over at the base.
    resetCameraFrame();
    try testing.expectEqual(CAMERA_VIEW_BASE, nextCameraView());
}
