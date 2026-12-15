/// Shader programs, vertex layout, white-fallback texture, and the
/// `submit*` helpers that every draw path funnels through. All bgfx
/// "engine warmup" state lives here so the draw / texture / font
/// modules don't each carry their own shader-init flags.
const std = @import("std");
const gfx_state = @import("state.zig");
const bgfx = @import("zbgfx").bgfx;
const program_status = @import("zbgfx").program_status;
const core = @import("labelle-core");
const shaders_data = @import("../shaders.zig");
const texture_mod = @import("texture.zig");
const font_mod = @import("font.zig");
const transient_budget = @import("transient_budget.zig");

const MaterialEffect = core.backend_contract.MaterialEffect;
const MaterialUniforms = core.backend_contract.MaterialUniforms;
const PostPassKind = core.backend_contract.PostPassKind;
const PostPassUniforms = core.backend_contract.PostPassUniforms;

// Blend helpers matching bgfx C macros.
// BGFX_STATE_BLEND_FUNC_SEPARATE(_srcRGB, _dstRGB, _srcA, _dstA):
//   (_srcRGB | (_dstRGB << 4)) | ((_srcA | (_dstA << 4)) << 8)
fn stateBlendFuncSeparate(src_rgb: u64, dst_rgb: u64, src_a: u64, dst_a: u64) u64 {
    return (src_rgb | (dst_rgb << 4)) | ((src_a | (dst_a << 4)) << 8);
}

/// Straight-alpha "over": colour blends by the source's alpha, and the ALPHA
/// channel composites as coverage (`One, InvSrcAlpha`), so drawing anything
/// over an opaque pixel leaves it opaque.
///
/// It used to blend alpha like colour (`SrcAlpha, InvSrcAlpha`), which gives
/// srcA² + dstA·(1−srcA): a 50% glow over the opaque sky left alpha at 0.75.
/// Invisible on desktop and Android, where the window ignores alpha, but the
/// web canvas is created with an alpha channel (bgfx: `alpha = backbuffer has
/// alpha bits`, `premultipliedAlpha = false`), so the browser blended the
/// page behind the canvas through every translucent sprite (Flying Platform:
/// the sun's glare halo, HUD panels, the build ghost looked different on the
/// web). Colour factors are unchanged, so every opaque render is identical.
pub const STATE_BLEND_ALPHA: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendSrcAlpha,
    bgfx.StateFlags_BlendInvSrcAlpha,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendInvSrcAlpha,
);

/// Additive light (colour `SrcAlpha, One`) with the same alpha coverage rule as
/// `STATE_BLEND_ALPHA`. Its alpha used to be `SrcAlpha, One`: saturates over an
/// opaque target, but under-reported coverage (srcA²) into a transparent one.
pub const STATE_BLEND_ADD: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendSrcAlpha,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendInvSrcAlpha,
);

/// Modulate 2x (colour `DstColor, SrcColor`): dst * 2 * src per channel, for
/// shader-material overlays that darken AND brighten what is under them (a
/// src of 0.5 leaves the pixel unchanged). Alpha `Zero, One` keeps the
/// destination's coverage, so an overlay never changes it.
pub const STATE_BLEND_MODULATE2X: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendDstColor,
    bgfx.StateFlags_BlendSrcColor,
    bgfx.StateFlags_BlendZero,
    bgfx.StateFlags_BlendOne,
);

/// The blend state a shader material's `blend` asks for.
pub fn materialBlendState(blend: anytype) u64 {
    return switch (blend) {
        .alpha => STATE_BLEND_ALPHA,
        .additive => STATE_BLEND_ADD,
        .modulate2x => STATE_BLEND_MODULATE2X,
    };
}

// ── Premultiplied-alpha blend states for `drawMesh` (labelle-gfx#290) ──
// Spine's default export uses a premultiplied-alpha (PMA) atlas, so the four
// Spine blend modes map to PMA blend funcs (src factor is ONE / DST_COLOR, not
// SRC_ALPHA). These mirror the spine-glfw reference renderer's blend table.
/// PMA "normal": ONE, INV_SRC_ALPHA.
pub const STATE_BLEND_PMA_NORMAL: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendInvSrcAlpha,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendInvSrcAlpha,
);
/// PMA additive: ONE, ONE.
pub const STATE_BLEND_PMA_ADD: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendOne,
);
/// PMA multiply: DST_COLOR, INV_SRC_ALPHA.
pub const STATE_BLEND_PMA_MULTIPLY: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendDstColor,
    bgfx.StateFlags_BlendInvSrcAlpha,
    bgfx.StateFlags_BlendDstColor,
    bgfx.StateFlags_BlendInvSrcAlpha,
);
/// PMA screen: ONE, INV_SRC_COLOR.
pub const STATE_BLEND_PMA_SCREEN: u64 = stateBlendFuncSeparate(
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendInvSrcColor,
    bgfx.StateFlags_BlendOne,
    bgfx.StateFlags_BlendInvSrcColor,
);

// ── Vertex layout ─────────────────────────────────────────────────────

/// Unified 2D vertex: position (x, y) + texcoord (u, v) + ABGR color packed as u32.
/// Matches the v1 sprite shader layout: a_position (vec2), a_texcoord0 (vec2), a_color0 (vec4 normalized).
/// For flat-color rendering, use UV (0,0) with a 1x1 white texture.
pub const PosTexColorVertex = extern struct {
    x: f32,
    y: f32,
    u: f32,
    v: f32,
    abgr: u32,
};

var vertex_layout: bgfx.VertexLayout = undefined;
var layouts_initialized: bool = false;

/// Shader program handle (single program for both flat and textured rendering).
/// The sprite shader samples a texture and multiplies by vertex color.
/// For flat-color rendering, a 1x1 white texture is bound so texture * color = color.
var sprite_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };

/// Sampler uniform handle for texture binding (created via createUniform).
var s_tex_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };

/// u_viewProj uniform handle (4x4 matrix). Set to identity since we compute NDC in Zig.
// u_viewProj is a built-in bgfx uniform set via setViewTransform, not createUniform

/// 1x1 white texture used for flat-color rendering (texture * color = color).
var white_texture: bgfx.TextureHandle = .{ .idx = std.math.maxInt(u16) };

/// Whether embedded shaders have been initialized.
var shaders_initialized: bool = false;

/// Set once the sprite program's GPU build has settled (`.ok` or `.failed`,
/// labelle-bgfx#257), so `ensureShadersInitialized` reads its status, and logs a
/// failure, once per context. Cleared by `shutdownPrograms`.
var sprite_status_settled: bool = false;

// ── YUV video program (GPU-side YUV→RGBA, perf/gpu-yuv-video) ───────────
// A second program built from `vs_sprite` + `fs_yuv`: it samples three R8 plane
// textures (Y full-res, U/V half-res) bound to `s_texY/U/V` and does the BT.601
// limited-range convert in the fragment stage. Lazy-created like the sprite
// program (see `ensureYuvProgram`) and torn down in `shutdownPrograms`, so it
// re-creates cleanly after an Android surface cycle (Phase-4 reset path).
var yuv_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var s_texY_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var s_texU_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var s_texV_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
/// `fs_yuv`'s colour-matrix uniforms (labelle-bgfx#155): `(Y offset, Y gain,
/// chroma offset, 0)` and `(V->R, U->G, V->G, U->B)`, set per draw from the
/// stream's colour metadata (`video/yuv_uniform.zig`).
var u_yuvOffsetGain_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_yuvCoeffs_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var yuv_initialized: bool = false;
/// Set when `initYuvProgram` has tried and failed (e.g. `fs_yuv` won't link on
/// this driver). Latches the failure so `ensureYuvProgram` gives up after ONE
/// attempt instead of re-creating + leaking shader handles every frame (which
/// would exhaust bgfx's handle pool and black-screen the whole game). Cleared
/// by `shutdownPrograms` so a fresh Android surface gets one more honest try.
var yuv_failed: bool = false;

/// Returns true if `handle` is a valid bgfx handle (not the sentinel value).
pub fn isValidHandle(idx: u16) bool {
    return idx != std.math.maxInt(u16);
}

/// Returns true if `prog` is a valid bgfx program handle.
pub fn isValidProgram(prog: bgfx.ProgramHandle) bool {
    return isValidHandle(prog.idx);
}

/// Whether the GPU rejected backend program `prog` (labelle-bgfx#257).
///
/// A valid handle is not enough on GL/GLES: bgfx compiles and links there on
/// the render thread, a frame or two after `createProgram` returned the handle.
/// `bgfx_callback.install` opts into non-fatal GL compile errors (#171), so a
/// driver that rejects one of these prebuilt shaders no longer aborts through
/// `Fatal.InvalidShader`; the program just reads `.failed` and draws nothing.
/// `.pending` (not settled yet) counts as not rejected, as for game materials
/// (`shader_material.programFailed`). Other renderers always report `.ok`.
fn gpuRejected(prog: bgfx.ProgramHandle) bool {
    // `program_status.get` reads an invalid handle as `.failed`, but an unbuilt
    // program is the callers' own "unavailable" case, already logged.
    return statusRejects(prog, program_status.get);
}

/// `gpuRejected` with the status lookup passed in, so the host tests can run it
/// without a bgfx context.
fn statusRejects(prog: bgfx.ProgramHandle, comptime status: fn (bgfx.ProgramHandle) program_status.Status) bool {
    return isValidProgram(prog) and status(prog) == .failed;
}

/// Shared tail of the `err` lines below: where to find the compiler log.
const compiler_log_hint = "a Debug build with LABELLE_BGFX_TRACE=1 prints the compiler log";

/// The primary bgfx view — the backbuffer on a windowed run, or the offscreen
/// capture framebuffer under `window.initHeadless` (labelle-bgfx#36). It is
/// always drawn LAST (see `render_target.sequenceViews`) so any render-target
/// passes that feed it — e.g. a transport mirror sampling an offscreen texture —
/// are already resolved by the time the screen is composited.
pub const PRIMARY_VIEW: u16 = 0;

/// The bgfx view every `submit*` helper below renders into. Defaults to
/// `PRIMARY_VIEW`; `render_target.begin`/`end` retarget it at an offscreen
/// framebuffer's view, so the *same* draw primitives (rects, sprites, text,
/// meshes) fill a texture instead of the screen — the shared basis of both the
/// headless offscreen capture (#36) and the mirror.
var active_view: u16 = PRIMARY_VIEW;

/// The view `submit*` currently targets. `render_target` reads this to save +
/// restore the previous target around a (possibly nested) offscreen pass.
pub fn activeView() u16 {
    return active_view;
}

/// Point every subsequent draw at `id` — a render-target's view, or
/// `PRIMARY_VIEW` to return to the screen. `render_target` owns the begin/end
/// bracketing; callers should not poke this directly.
pub fn setActiveView(id: u16) void {
    active_view = id;
}

/// Initialize embedded shaders, uniforms, and the 1x1 white fallback texture.
/// Called lazily from submit functions. Detects the renderer type and selects
/// the appropriate pre-compiled shader variant (Metal, Vulkan, or GLSL).
fn initShaders() void {
    if (shaders_initialized) return;

    // Select shader variant based on active renderer
    // `.OpenGLES` = WebGL2 (emscripten) / GLES; it needs the essl `#version
    // 300 es` variants — the desktop GLSL arrays are a different profile and
    // render blank on WebGL2. Desktop `.OpenGL` takes the glsl `else` arm.
    //
    // That arm is compiled `-p 330`, NOT the `-p 120` it was through bgfx API
    // 142: the API 161 shader compiler's GLSL profiles start at 330. The
    // RUNTIME floor is higher still. bgfx's config.h clamps
    // BGFX_CONFIG_RENDERER_OPENGL to >= 43, and the GL renderer replaces the
    // blob's #version with `#version 430`. So since the API 161 vendor bump
    // (labelle-bgfx#119) desktop OpenGL needs a **4.3** context: machines
    // limited to GL 3.3-4.2 fail `bgfx.init` on the OpenGL path (Linux GL,
    // the Windows GL fallback). macOS is unaffected (Metal). Metal, Vulkan and
    // GLES are unchanged; essl was already at its own floor of `300_es`.
    const vs_data: []const u8 = switch (bgfx.getRendererType()) {
        .Metal => &shaders_data.vs_sprite_mtl,
        .Vulkan => &shaders_data.vs_sprite_spv,
        .OpenGLES => &shaders_data.vs_sprite_essl,
        else => &shaders_data.vs_sprite_glsl,
    };
    const fs_data: []const u8 = switch (bgfx.getRendererType()) {
        .Metal => &shaders_data.fs_sprite_mtl,
        .Vulkan => &shaders_data.fs_sprite_spv,
        .OpenGLES => &shaders_data.fs_sprite_essl,
        else => &shaders_data.fs_sprite_glsl,
    };

    const vs_handle = bgfx.createShader(bgfx.makeRef(vs_data.ptr, @intCast(vs_data.len)));
    const fs_handle = bgfx.createShader(bgfx.makeRef(fs_data.ptr, @intCast(fs_data.len)));

    if (!isValidHandle(vs_handle.idx) or !isValidHandle(fs_handle.idx)) {
        std.log.err("bgfx: failed to create sprite shaders", .{});
        return;
    }

    // createProgram with destroy_shaders=true so bgfx owns the shader handles
    sprite_program = bgfx.createProgram(vs_handle, fs_handle, true);
    if (!isValidProgram(sprite_program)) {
        std.log.err("bgfx: failed to create sprite shader program", .{});
        return;
    }

    // Create sampler uniform
    s_tex_uniform = bgfx.createUniform("s_tex", .Sampler, 1);

    // Set view transform to identity (we compute NDC positions in Zig)
    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    // Create 1x1 white RGBA8 texture for flat-color rendering
    const white_pixel = [4]u8{ 255, 255, 255, 255 };
    const white_mem = bgfx.copy(&white_pixel, 4);
    white_texture = bgfx.createTexture2D(1, 1, false, 1, .RGBA8, 0, white_mem, 0);

    if (!isValidHandle(white_texture.idx)) {
        std.log.err("bgfx: failed to create 1x1 white texture", .{});
        return;
    }

    shaders_initialized = true;
    std.log.info("bgfx: sprite shaders initialized (renderer: {})", .{bgfx.getRendererType()});
}

/// Ensure shaders are initialized before any rendering. Called from submit paths.
pub fn ensureShadersInitialized() void {
    if (!shaders_initialized) initShaders();
    if (shaders_initialized and !sprite_status_settled) checkSpriteProgramStatus();
}

/// Read the sprite program's GPU build outcome until it settles (#257). There
/// is nothing to fall back to: every sprite, shape, text run and fallback draw
/// uses this program. So a rejected one is logged at `err`, once, instead of
/// the game silently drawing nothing.
fn checkSpriteProgramStatus() void {
    switch (program_status.get(sprite_program)) {
        .pending => return,
        .ok => {},
        .failed => std.log.err("bgfx: the {s} sprite shader failed to compile or link on the GPU; sprites, shapes and text draw nothing ({s})", .{
            @tagName(bgfx.getRendererType()), compiler_log_hint,
        }),
    }
    sprite_status_settled = true;
}

/// Lazily build the YUV video program (`vs_sprite` + `fs_yuv`) and its three
/// plane samplers, selecting the renderer-appropriate bytecode. Called from
/// `submitYuvTriangles`; re-runs after `shutdownPrograms` (surface loss) since
/// it resets `yuv_initialized`. Falls back silently (leaves `yuv_program`
/// invalid) on failure — the video path then degrades to the CPU RGBA fallback.
fn initYuvProgram() void {
    if (yuv_initialized) return;

    const vs_data: []const u8 = switch (bgfx.getRendererType()) {
        .Metal => &shaders_data.vs_sprite_mtl,
        .Vulkan => &shaders_data.vs_sprite_spv,
        .OpenGLES => &shaders_data.vs_sprite_essl,
        else => &shaders_data.vs_sprite_glsl,
    };
    const fs_data: []const u8 = switch (bgfx.getRendererType()) {
        .Metal => &shaders_data.fs_yuv_mtl,
        .Vulkan => &shaders_data.fs_yuv_spv,
        .OpenGLES => &shaders_data.fs_yuv_essl,
        else => &shaders_data.fs_yuv_glsl,
    };

    const vs_handle = bgfx.createShader(bgfx.makeRef(vs_data.ptr, @intCast(vs_data.len)));
    const fs_handle = bgfx.createShader(bgfx.makeRef(fs_data.ptr, @intCast(fs_data.len)));
    if (!isValidHandle(vs_handle.idx) or !isValidHandle(fs_handle.idx)) {
        std.log.err("bgfx: failed to create YUV video shaders", .{});
        // Reclaim whichever handle did get created — neither was consumed.
        if (isValidHandle(vs_handle.idx)) bgfx.destroyShader(vs_handle);
        if (isValidHandle(fs_handle.idx)) bgfx.destroyShader(fs_handle);
        yuv_failed = true;
        return;
    }

    yuv_program = bgfx.createProgram(vs_handle, fs_handle, true);
    if (!isValidProgram(yuv_program)) {
        std.log.err("bgfx: failed to create YUV video program (fs_yuv link failed on this renderer); falling back to CPU YUV path", .{});
        // createProgram does NOT consume the shaders when it fails (the
        // `destroy_shaders=true` hand-off only happens on success), so we own
        // them and MUST destroy them here. Leaking ~2 handles every frame
        // exhausts bgfx's handle pool in seconds and black-screens the game.
        bgfx.destroyShader(vs_handle);
        bgfx.destroyShader(fs_handle);
        yuv_failed = true;
        return;
    }

    s_texY_uniform = bgfx.createUniform("s_texY", .Sampler, 1);
    s_texU_uniform = bgfx.createUniform("s_texU", .Sampler, 1);
    s_texV_uniform = bgfx.createUniform("s_texV", .Sampler, 1);
    u_yuvOffsetGain_uniform = bgfx.createUniform("u_yuvOffsetGain", .Vec4, 1);
    u_yuvCoeffs_uniform = bgfx.createUniform("u_yuvCoeffs", .Vec4, 1);
    if (!isValidHandle(s_texY_uniform.idx) or !isValidHandle(s_texU_uniform.idx) or
        !isValidHandle(s_texV_uniform.idx) or !isValidHandle(u_yuvOffsetGain_uniform.idx) or
        !isValidHandle(u_yuvCoeffs_uniform.idx))
    {
        std.log.err("bgfx: failed to create YUV sampler/matrix uniforms; falling back to CPU YUV path", .{});
        // Tear down the whole group so we never cache a half-initialized program
        // (and never leak the program / the uniforms that DID create). Latch
        // yuv_failed like the other failure paths so we don't retry every frame.
        destroyYuvProgram();
        yuv_failed = true;
        return;
    }

    yuv_initialized = true;
    std.log.info("bgfx: GPU-YUV video program initialized (renderer: {})", .{bgfx.getRendererType()});
}

/// Ensure the YUV video program is ready. Returns true when it can be submitted.
/// Tries to create the program at most ONCE: once `yuv_failed` latches we return
/// false immediately (no per-frame re-create / handle leak). The latch is cleared
/// by `shutdownPrograms`, so a post-surface-loss re-init gets a fresh attempt.
pub fn ensureYuvProgram() bool {
    if (!yuv_initialized) {
        if (yuv_failed) return false;
        initYuvProgram();
    }
    // The handle is valid right after `createProgram`; on GL/GLES the GPU's
    // verdict comes a frame or two later (#257). A rejected program draws
    // nothing, so latch it like a create failure: later clips take the CPU path.
    if (yuv_initialized and gpuRejected(yuv_program)) {
        std.log.err("bgfx: the {s} YUV video shader failed to compile or link on the GPU; new clips use the CPU YUV path ({s})", .{
            @tagName(bgfx.getRendererType()), compiler_log_hint,
        });
        destroyYuvProgram();
        yuv_failed = true;
        return false;
    }
    return yuv_initialized and isValidProgram(yuv_program) and
        isValidHandle(s_texY_uniform.idx) and isValidHandle(s_texU_uniform.idx) and isValidHandle(s_texV_uniform.idx) and
        isValidHandle(u_yuvOffsetGain_uniform.idx) and isValidHandle(u_yuvCoeffs_uniform.idx);
}

/// Destroy the YUV program and its uniforms, resetting them to invalid
/// sentinels. Leaves `yuv_failed` to the caller.
fn destroyYuvProgram() void {
    if (isValidProgram(yuv_program)) bgfx.destroyProgram(yuv_program);
    yuv_program = .{ .idx = std.math.maxInt(u16) };
    inline for (.{ &s_texY_uniform, &s_texU_uniform, &s_texV_uniform, &u_yuvOffsetGain_uniform, &u_yuvCoeffs_uniform }) |u| {
        if (isValidHandle(u.*.idx)) bgfx.destroyUniform(u.*);
        u.* = .{ .idx = std.math.maxInt(u16) };
    }
    yuv_initialized = false;
}

// ── Material programs (curated per-draw effects, labelle-gfx#305) ──────────────
// Four programs built from `vs_sprite` + a material fragment shader, following the
// exact YUV-path pattern above: per-renderer bytecode selected by
// `bgfx.getRendererType()`, lazily `createProgram`d, degrading to the plain sprite
// path (the material draw degrades — no crash). Built PER-EFFECT: a link failure
// in one effect leaves the others valid, and only the failed effect degrades
// (gated by `materialProgramReady` at the draw site) — never the whole seam. One
// program per effect:
//   `flash_program`   ← fs_flash   (mix sprite→flash colour by amount)
//   `palette_program` ← fs_palette (recolour by red-channel index via `s_lut`)
// All four share two `vec4` uniforms (`u_material_color`/`u_material_params`)
// mapping the flat `MaterialUniforms`; palette + dissolve additionally bind an
// aux sampler at unit 1 (`s_lut` — the LUT ramp for palette, the optional noise
// texture for dissolve); outline additionally reads `u_material_texel` (the
// sprite texture's pixel size) to turn a px thickness into a UV offset.
//   `flash_program`    ← fs_flash    (mix sprite→flash colour by amount)
//   `palette_program`  ← fs_palette  (recolour by red-channel index via `s_lut`)
//   `dissolve_program` ← fs_dissolve (noise-gated burn-away + edge glow)
//   `outline_program`  ← fs_outline  (8-tap alpha-dilated silhouette)
var flash_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var palette_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var dissolve_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var outline_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var s_lut_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_material_color_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_material_params_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_material_texel_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
// The sprite's source frame in whole-atlas UV space (u0, v0, u1, v1). dissolve
// remaps the atlas UV to sprite-local for a per-frame-consistent noise scale;
// outline gates its neighbour taps to this rect so it can't dilate an adjacent
// atlas frame's content. (0,0,1,1) for a standalone texture.
var u_material_rect_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var material_initialized: bool = false;
/// Latches a build/link failure so `ensureMaterialPrograms` retries at most once
/// (mirrors `yuv_failed`) — a per-frame re-create would leak + exhaust the handle
/// pool. Cleared by `shutdownPrograms` for a fresh post-surface-loss attempt.
var material_failed: bool = false;

/// Shader-variant name bgfx needs for `renderer` — the suffix of the embedded
/// arrays and the `labelle-core` `ShaderVariants` field (`dx11` for D3D).
/// Used by the named "no variant" log lines (labelle-bgfx#176).
pub fn shaderVariantName(renderer: bgfx.RendererType) []const u8 {
    return switch (renderer) {
        .Metal => "mtl",
        .Vulkan => "spv",
        .OpenGLES => "essl",
        .OpenGL => "glsl",
        .Direct3D11, .Direct3D12 => "dx11",
        .WebGPU => "wgsl",
        .Agc, .Gnm => "pssl",
        .Nvn => "nvn",
        .Noop, .Count => "none",
    };
}

/// Log the named line for a material / post-fx pass that has no shader variant
/// for the active renderer (labelle-bgfx#176). Grep-stable format:
/// `material '<name>': no <variant> variant for <renderer>`.
pub fn logMissingVariant(name: []const u8, renderer: bgfx.RendererType) void {
    std.log.warn("material '{s}': no {s} variant for {s}", .{ name, shaderVariantName(renderer), @tagName(renderer) });
}

/// Select the renderer-appropriate fragment bytecode for a material shader.
/// The embedded set covers Metal/Vulkan/OpenGLES/OpenGL; any other renderer
/// (e.g. Direct3D after a bgfx fallback) gets the named log line and the GLSL
/// bytes as before, which then fail to build (the effect/pass degrades).
fn materialFsData(comptime base: []const u8) []const u8 {
    const renderer = bgfx.getRendererType();
    return switch (renderer) {
        .Metal => &@field(shaders_data, base ++ "_mtl"),
        .Vulkan => &@field(shaders_data, base ++ "_spv"),
        .OpenGLES => &@field(shaders_data, base ++ "_essl"),
        .OpenGL => &@field(shaders_data, base ++ "_glsl"),
        else => blk: {
            logMissingVariant(base, renderer);
            break :blk &@field(shaders_data, base ++ "_glsl");
        },
    };
}

/// Build ONE material program from a fresh `vs_sprite` handle + the given fragment
/// bytecode. Returns an invalid handle (and reclaims any created shader) on
/// failure. Each program gets its OWN vs handle because `createProgram` with
/// `destroy_shaders=true` consumes the handles it is given.
fn buildMaterialProgram(fs_data: []const u8) bgfx.ProgramHandle {
    const invalid = bgfx.ProgramHandle{ .idx = std.math.maxInt(u16) };
    const vs_data: []const u8 = switch (bgfx.getRendererType()) {
        .Metal => &shaders_data.vs_sprite_mtl,
        .Vulkan => &shaders_data.vs_sprite_spv,
        .OpenGLES => &shaders_data.vs_sprite_essl,
        else => &shaders_data.vs_sprite_glsl,
    };
    const vs_handle = bgfx.createShader(bgfx.makeRef(vs_data.ptr, @intCast(vs_data.len)));
    const fs_handle = bgfx.createShader(bgfx.makeRef(fs_data.ptr, @intCast(fs_data.len)));
    if (!isValidHandle(vs_handle.idx) or !isValidHandle(fs_handle.idx)) {
        if (isValidHandle(vs_handle.idx)) bgfx.destroyShader(vs_handle);
        if (isValidHandle(fs_handle.idx)) bgfx.destroyShader(fs_handle);
        return invalid;
    }
    const prog = bgfx.createProgram(vs_handle, fs_handle, true);
    if (!isValidProgram(prog)) {
        // createProgram does NOT consume the shaders on failure — destroy them
        // here or leak two handles per attempt (exhausts the pool; see YUV path).
        bgfx.destroyShader(vs_handle);
        bgfx.destroyShader(fs_handle);
        return invalid;
    }
    return prog;
}

/// The material program backing `effect` (invalid sentinel for `none`/unbuilt).
///
/// Non-exhaustive for the same reason as `texture.materialSupported`: a
/// generated game overrides this module's `labelle-core` with the app's, whose
/// `MaterialEffect` may carry members this pin does not (e.g. the retired
/// `.pixel_water`). `texture.zig`'s comptime tripwire fails the build if core
/// gains a curated effect neither list knows about.
fn programForEffect(effect: MaterialEffect) bgfx.ProgramHandle {
    const slot = programSlotForEffect(effect) orelse return .{ .idx = std.math.maxInt(u16) };
    return slot.*;
}

/// The variable holding `effect`'s program, or null for `none` and effects this
/// backend does not implement (see `programForEffect`).
fn programSlotForEffect(effect: MaterialEffect) ?*bgfx.ProgramHandle {
    return switch (effect) {
        .flash => &flash_program,
        .palette_swap => &palette_program,
        .dissolve => &dissolve_program,
        .outline => &outline_program,
        // `.none`, plus any effect this backend does not implement on the app's
        // core — a stray draw must never pick up an unrelated program.
        else => null,
    };
}

/// Lazily build the four material programs (PER-EFFECT) + their shared uniforms.
/// Each program is built INDEPENDENTLY: a link failure in one effect (e.g. a
/// driver that rejects `fs_outline`) leaves the OTHER three valid — only the
/// failed effect degrades to a plain sprite (gated by `materialProgramReady` at
/// the draw site), never the whole material seam. The shared uniforms are the
/// one hard, latched failure: they feed every material shader, so if they can't
/// be created NO material can run — tear the group down and latch `material_failed`.
fn initMaterialPrograms() void {
    if (material_initialized) return;

    // Build each program on its own; keep whichever succeed. `buildMaterialProgram`
    // already reclaims its shaders on failure, so an invalid handle here is a
    // clean "this effect is unavailable", not a leak.
    flash_program = buildMaterialProgram(materialFsData("fs_flash"));
    palette_program = buildMaterialProgram(materialFsData("fs_palette"));
    dissolve_program = buildMaterialProgram(materialFsData("fs_dissolve"));
    outline_program = buildMaterialProgram(materialFsData("fs_outline"));

    s_lut_uniform = bgfx.createUniform("s_lut", .Sampler, 1);
    u_material_color_uniform = bgfx.createUniform("u_material_color", .Vec4, 1);
    u_material_params_uniform = bgfx.createUniform("u_material_params", .Vec4, 1);
    u_material_texel_uniform = bgfx.createUniform("u_material_texel", .Vec4, 1);
    u_material_rect_uniform = bgfx.createUniform("u_material_rect", .Vec4, 1);
    if (!isValidHandle(s_lut_uniform.idx) or !isValidHandle(u_material_color_uniform.idx) or
        !isValidHandle(u_material_params_uniform.idx) or !isValidHandle(u_material_texel_uniform.idx) or
        !isValidHandle(u_material_rect_uniform.idx))
    {
        std.log.err("bgfx: failed to create material uniforms; ALL materials degrade to plain sprites", .{});
        destroyMaterialPrograms(); // also clears any programs that DID build
        material_failed = true;
        return;
    }

    // A per-effect link failure is a warning (that effect degrades), not fatal.
    if (!isValidProgram(flash_program) or !isValidProgram(palette_program) or
        !isValidProgram(dissolve_program) or !isValidProgram(outline_program))
    {
        std.log.warn("bgfx: some material programs failed to link; those effects degrade to plain sprites (flash={} palette_swap={} dissolve={} outline={})", .{
            isValidProgram(flash_program),    isValidProgram(palette_program),
            isValidProgram(dissolve_program), isValidProgram(outline_program),
        });
    }

    material_initialized = true;
    std.log.info("bgfx: material programs initialized (renderer: {})", .{bgfx.getRendererType()});
}

/// Ensure the material SHARED INFRA (uniforms) is ready. Tries to build at most
/// once (latches `material_failed`); cleared by `shutdownPrograms`. Returns true
/// when the shared uniforms exist — per-EFFECT program availability is checked
/// separately by `materialProgramReady` (one effect failing to link does not
/// disable the others).
pub fn ensureMaterialPrograms() bool {
    if (!material_initialized) {
        if (material_failed) return false;
        initMaterialPrograms();
    }
    return material_initialized;
}

/// True when the material program for `effect` built + linked on this renderer
/// (and the shared uniforms exist). Per-effect: consulted by the draw site so a
/// single failed effect degrades to a plain sprite while the others keep working.
pub fn materialProgramReady(effect: MaterialEffect) bool {
    if (!ensureMaterialPrograms()) return false; // shared uniforms dead → all degrade
    const slot = programSlotForEffect(effect) orelse return false;
    // On GL/GLES the GPU's verdict comes a frame or two after the handle (#257).
    // A rejected program draws nothing, so drop it: the handle goes invalid and
    // this effect draws as a plain sprite until `shutdownPrograms` rebuilds it.
    if (gpuRejected(slot.*)) {
        std.log.err("bgfx: the {s} shader for material effect '{s}' failed to compile or link on the GPU; it draws as a plain sprite ({s})", .{
            @tagName(bgfx.getRendererType()), @tagName(effect), compiler_log_hint,
        });
        bgfx.destroyProgram(slot.*);
        slot.* = .{ .idx = std.math.maxInt(u16) };
    }
    return isValidProgram(slot.*);
}

fn destroyMaterialPrograms() void {
    inline for (.{ &flash_program, &palette_program, &dissolve_program, &outline_program }) |p| {
        if (isValidProgram(p.*)) bgfx.destroyProgram(p.*);
        p.* = .{ .idx = std.math.maxInt(u16) };
    }
    inline for (.{ &s_lut_uniform, &u_material_color_uniform, &u_material_params_uniform, &u_material_texel_uniform, &u_material_rect_uniform }) |u| {
        if (isValidHandle(u.*.idx)) bgfx.destroyUniform(u.*);
        u.* = .{ .idx = std.math.maxInt(u16) };
    }
    material_initialized = false;
}

// ── Program submission — the one place a program handle crosses into C ──────
//
// Every `bgfx.submit` in this file goes through `submitProgram`, and it hands
// the program to C as a plain `u16`, NOT as the binding's `ProgramHandle`
// (`extern struct { idx: c_ushort }`). Zig 0.16.0 lowers a by-value extern
// struct argument as "load the struct's memory as a register-sized integer" —
// on aarch64 an 8-byte `ldr x1, [x19]` from a 2-byte object. When that object
// is a STACK TEMPORARY (the `switch (kind)` in `submitPostPass` materialised
// one per arm) LLVM treats the out-of-bounds load as undefined behaviour and
// deletes the store that fed it, so the C side received an uninitialised
// handle — 130, on the crash that found this. ReleaseFast only: Debug and
// ReleaseSafe do not run that optimisation. The globals every other site
// passed survived by accident (the over-read lands on neighbouring globals).
//
// Symptoms this produced, all with a non-empty `.post_fx` stack, all in
// ReleaseFast (labelle-bgfx#65): desktop Metal SIGSEGV on the render thread
// (`getPipelineState` dereferencing a program whose shaders were never
// created); Android GLES a black slab or passes that drew nothing — the
// garbage handle simply bound no program. Any submit of a non-global handle
// (the shader-material path's `.{ .idx = … }` literal included) was exposed.
//
// A `struct { uint16_t }` and a `uint16_t` have the same calling convention
// on every target this backend builds for: AAPCS64 (composite ≤ 8 bytes → one
// register, low bits), SysV x86-64 (INTEGER class → one GPR), Win64 (1/2/4/8-
// byte aggregates by value in a register) and wasm32 (a single-scalar struct
// is passed as that scalar). So this declaration is not a cast around the
// ABI; it IS the ABI, spelled so the compiler cannot get the load wrong.
extern fn bgfx_submit(_id: bgfx.ViewId, _program: u16, _depth: u32, _flags: u8) void;

/// Submit the current draw state to `view` with `program`, discarding all
/// state afterwards. See the note above for why this exists.
fn submitProgram(view: bgfx.ViewId, program: bgfx.ProgramHandle) void {
    ensureSequential(view);
    bgfx_submit(view, program.idx, 0, @intCast(bgfx.DiscardFlags_All));
}

// Views in submission order. bgfx's `.Default` view mode SORTS a view's draws
// by program/state, so a 2D scene drawn back to front with more than one
// program comes out in the wrong order: a shader-material sprite (its own
// program) landed UNDER plain sprites (the shared sprite program) that were
// submitted before it, whatever their z. Painter's order is the contract for
// every draw here, so every view that receives a submit is `.Sequential`.
//
// The mode is set on a view's first submit of each frame (the set is cleared
// by `resetViewModes` from `window.beginFrame`) rather than once per process:
// that stays correct across `bgfx.reset` and a recreated context (Android
// surface loss, `shutdownPrograms`), and costs one call per view per frame.
var sequential_views: std.bit_set.Static(256) = .empty;

fn ensureSequential(view: bgfx.ViewId) void {
    if (sequential_views.isSet(view)) return;
    bgfx.setViewMode(view, .Sequential);
    sequential_views.set(view);
}

/// Forget which views were put in `.Sequential` mode, so the next submit to
/// each sets it again. Called at every frame start by `window.beginFrame`.
pub fn resetViewModes() void {
    sequential_views = .empty;
}

// The guard for the above that cannot pass by luck. The defect was an
// UNINITIALISED read, so a runtime smoke can hold a plausible handle in the
// stale slot and pass (it did, headless); what must never come back is the
// by-value struct crossing itself. Two checks: the extern really takes the
// handle as a `u16`, and this file has no direct `bgfx.submit(` left — every
// submit goes through `submitProgram`. The file scans its own source; a
// mocked renderer could not see a call site.
test "program handles cross into C as u16, never as a by-value struct (labelle-bgfx#65)" {
    const info = @typeInfo(@TypeOf(bgfx_submit)).@"fn";
    try std.testing.expectEqual(u16, info.param_types[1].?);
    // Count CODE lines that call it — a line whose first non-blank text is a
    // `//` comment (like this one) or a string literal is not a call site.
    const src = @embedFile("programs.zig");
    // Spelled in two pieces so this test's own source never contains the
    // pattern it is looking for.
    const needle = "bgfx." ++ "submit(";
    var sites: usize = 0;
    var lines = std.mem.splitScalar(u8, src, '\n');
    while (lines.next()) |line| {
        const code = std.mem.trimStart(u8, line, " \t");
        if (std.mem.startsWith(u8, code, "//")) continue;
        if (std.mem.indexOf(u8, code, needle) != null) sites += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), sites);
}

/// Submit a material-shaded textured quad — the bgfx impl of labelle-core's
/// optional `drawTextureProMaterial` contract. Mirrors `submitTexturedTriangles`
/// but selects the effect's program, uploads the flat `MaterialUniforms` as two
/// `vec4`s, and (for `palette_swap`) binds the LUT ramp at sampler unit 1.
/// `lut_handle` is the aux texture bound at unit 1 (sampler `s_lut`): the LUT
/// ramp for `palette_swap`, the noise texture for `dissolve`. It is ignored for
/// `flash`/`outline`; the caller guarantees it is valid whenever it is sampled
/// (`palette_swap` with a zero LUT degrades to the plain path upstream; the
/// `dissolve` procedural path binds the sprite's own texture as a harmless dummy
/// so unit 1 is never an unbound-sampler read). `tex_w`/`tex_h` are the sprite
/// texture's pixel dimensions, used to build `u_material_texel` for `outline`
/// (px thickness → UV offset). `rect` is the sprite's source frame in whole-atlas
/// UV space (u0, v0, u1, v1) → `u_material_rect`, driving dissolve's sprite-local
/// noise remap and outline's per-frame tap gating ((0,0,1,1) for a standalone
/// texture). No-ops (leaving the sprite undrawn) only if the programs failed to
/// build; the draw site never falls back here, so the caller must have gated on
/// `ensureMaterialPrograms`/`materialSupported` — see `texture.drawTextureProMaterial`.
pub fn submitMaterialTriangles(
    vertices: []const PosTexColorVertex,
    texture_handle: bgfx.TextureHandle,
    effect: MaterialEffect,
    uniforms: MaterialUniforms,
    lut_handle: bgfx.TextureHandle,
    tex_w: u32,
    tex_h: u32,
    rect: [4]f32,
) void {
    // The material programs reuse the sprite path's `s_tex_uniform`, so the
    // sprite shaders must be up first (they may not be if a material sprite is
    // the very first draw). `ensureShadersInitialized` is idempotent.
    ensureShadersInitialized();
    if (!isValidHandle(s_tex_uniform.idx)) return;
    if (!ensureMaterialPrograms()) return;
    // Per-effect: this specific program may have failed to link even though the
    // shared infra + other effects are fine. The caller gates on
    // `materialProgramReady` and falls back to a plain sprite, so reaching here
    // with a dead program is defensive — no-op rather than submit a null program.
    const program = programForEffect(effect);
    if (!isValidProgram(program)) return;
    ensureLayouts();

    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    // Flat MaterialUniforms → the vec4s the shaders read (see the fs_* sources).
    // params.w carries the `dissolve` use-noise-texture flag (1 when a real noise
    // texture is bound at s_lut, 0 for the built-in procedural noise); it is 0
    // for every other effect. params.z is `palette_swap`'s ramp entry count.
    const color = [4]f32{ uniforms.r, uniforms.g, uniforms.b, uniforms.a };
    const use_noise: f32 = if (effect == .dissolve and uniforms.aux_texture != 0) 1.0 else 0.0;
    const params = [4]f32{ uniforms.scalar0, uniforms.scalar1, @floatFromInt(uniforms.aux_count), use_noise };
    bgfx.setUniform(u_material_color_uniform, &color, 1);
    bgfx.setUniform(u_material_params_uniform, &params, 1);
    // Texel size (1/w, 1/h, w, h) for `outline`'s px→UV thickness. Harmless to
    // set for the other programs (they don't declare it).
    const w_f: f32 = @floatFromInt(@max(tex_w, 1));
    const h_f: f32 = @floatFromInt(@max(tex_h, 1));
    const texel = [4]f32{ 1.0 / w_f, 1.0 / h_f, w_f, h_f };
    bgfx.setUniform(u_material_texel_uniform, &texel, 1);
    // Source frame UV bounds (u0, v0, u1, v1) for dissolve's local-UV noise remap
    // + outline's per-frame tap gate. Harmless for flash/palette (unused there).
    bgfx.setUniform(u_material_rect_uniform, &rect, 1);

    const num: u32 = @intCast(vertices.len);
    // Material sprites are a whole submission, like the other fixed quads.
    // Guard before allocation/copy: bgfx truncates or asserts on exhaustion.
    if (!transient_budget.fits(num, bgfx.getAvailTransientVertexBuffer(num, &vertex_layout))) {
        noteTransientDrop("material triangles", "vertex", num);
        return;
    }
    var tvb: bgfx.TransientVertexBuffer = undefined;
    bgfx.allocTransientVertexBuffer(&tvb, num, &vertex_layout);
    const dest_ptr: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
    @memcpy(dest_ptr[0..vertices.len], vertices);

    bgfx.setTransientVertexBuffer(0, &tvb, 0, num);
    // UINT32_MAX inherits the sampler flags stored when the texture was
    // created. Zero overrides them with linear/wrap, defeating point uploads.
    bgfx.setTexture(0, s_tex_uniform, texture_handle, std.math.maxInt(u32));
    // palette_swap + dissolve sample the aux texture at unit 1 (`s_lut`).
    if (effect == .palette_swap or effect == .dissolve) bgfx.setTexture(1, s_lut_uniform, lut_handle, 0);
    bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA | STATE_BLEND_ALPHA, 0);
    submitProgram(active_view, program);
}

// ── Post-fx programs (full-screen passes, labelle-gfx#305 P2 Slice B) ──────────
// Four programs — one per `PostPassKind` — each `vs_sprite` + a post-fx fragment
// shader (fs_bloom / fs_vignette / fs_color_grade / fs_crt), following the SAME
// lazy-build + latch-fail pattern as the material programs. Where a material draw
// shades a sprite quad, a post pass shades a FULL-SCREEN NDC quad that samples one
// render target's colour texture (`src`) and writes another (`dst`) — the gfx
// ping-pong driver (RFC §2.4) sequences those src→dst hops; the backend only owns
// this single primitive. Three shared `vec4` uniforms carry the flat
// `PostPassUniforms`; `color_grade` additionally binds its LUT strip at unit 1.
//   u_postfx_params = (scalar0, scalar1, scalar2, scalar3)
//   u_postfx_color  = (r, g, b, 0)                       — vignette tint
//   u_postfx_texel  = (1/w, 1/h, w, h)                   — src/dst pixel size
var bloom_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var vignette_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var color_grade_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var crt_program: bgfx.ProgramHandle = .{ .idx = std.math.maxInt(u16) };
var s_postfx_lut_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_postfx_params_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_postfx_color_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var u_postfx_texel_uniform: bgfx.UniformHandle = .{ .idx = std.math.maxInt(u16) };
var postfx_initialized: bool = false;
/// Latches a build/link failure so `ensurePostFxPrograms` retries at most once
/// (mirrors `material_failed` / `yuv_failed`). Cleared by `shutdownPrograms`.
var postfx_failed: bool = false;

/// Lazily build all four post-fx programs + their shared uniforms. On any failure
/// tears the whole group down and latches `postfx_failed`, so the post-fx stack
/// degrades to a no-op (the gfx driver then renders straight to the backbuffer)
/// rather than crashing or leaking a handle per frame.
fn initPostFxPrograms() void {
    if (postfx_initialized) return;

    bloom_program = buildMaterialProgram(materialFsData("fs_bloom"));
    vignette_program = buildMaterialProgram(materialFsData("fs_vignette"));
    color_grade_program = buildMaterialProgram(materialFsData("fs_color_grade"));
    crt_program = buildMaterialProgram(materialFsData("fs_crt"));
    if (!isValidProgram(bloom_program) or !isValidProgram(vignette_program) or
        !isValidProgram(color_grade_program) or !isValidProgram(crt_program))
    {
        std.log.err("bgfx: failed to build post-fx programs (link failed on this renderer); post-fx stack degrades to a no-op", .{});
        destroyPostFxPrograms();
        postfx_failed = true;
        return;
    }

    s_postfx_lut_uniform = bgfx.createUniform("s_lut", .Sampler, 1);
    u_postfx_params_uniform = bgfx.createUniform("u_postfx_params", .Vec4, 1);
    u_postfx_color_uniform = bgfx.createUniform("u_postfx_color", .Vec4, 1);
    u_postfx_texel_uniform = bgfx.createUniform("u_postfx_texel", .Vec4, 1);
    if (!isValidHandle(s_postfx_lut_uniform.idx) or !isValidHandle(u_postfx_params_uniform.idx) or
        !isValidHandle(u_postfx_color_uniform.idx) or !isValidHandle(u_postfx_texel_uniform.idx))
    {
        std.log.err("bgfx: failed to create post-fx uniforms; post-fx stack degrades to a no-op", .{});
        destroyPostFxPrograms();
        postfx_failed = true;
        return;
    }

    postfx_initialized = true;
    std.log.info("bgfx: post-fx programs initialized (renderer: {})", .{bgfx.getRendererType()});
}

/// Ensure the post-fx programs are ready. Tries to build at most once (latches
/// `postfx_failed`); cleared by `shutdownPrograms`. Returns true when all four
/// programs + every uniform are valid.
pub fn ensurePostFxPrograms() bool {
    if (!postfx_initialized) {
        if (postfx_failed) return false;
        initPostFxPrograms();
    }
    // On GL/GLES the GPU's verdict comes a frame or two after the handles
    // (#257). Treat a rejected program like a create failure: tear the group
    // down and latch, so every pass degrades to the passthrough blit.
    if (postfx_initialized) {
        inline for (.{ .{ "bloom", &bloom_program }, .{ "vignette", &vignette_program }, .{ "color_grade", &color_grade_program }, .{ "crt", &crt_program } }) |entry| {
            if (gpuRejected(entry[1].*)) {
                std.log.err("bgfx: the {s} post-fx shader '{s}' failed to compile or link on the GPU; the post-fx stack degrades to a no-op ({s})", .{
                    @tagName(bgfx.getRendererType()), entry[0], compiler_log_hint,
                });
                destroyPostFxPrograms();
                postfx_failed = true;
                return false;
            }
        }
    }
    return postfx_initialized;
}

fn destroyPostFxPrograms() void {
    inline for (.{ &bloom_program, &vignette_program, &color_grade_program, &crt_program }) |p| {
        if (isValidProgram(p.*)) bgfx.destroyProgram(p.*);
        p.* = .{ .idx = std.math.maxInt(u16) };
    }
    inline for (.{ &s_postfx_lut_uniform, &u_postfx_params_uniform, &u_postfx_color_uniform, &u_postfx_texel_uniform }) |u| {
        if (isValidHandle(u.*.idx)) bgfx.destroyUniform(u.*);
        u.* = .{ .idx = std.math.maxInt(u16) };
    }
    postfx_initialized = false;
}

/// True when this renderer stores render-target textures BOTTOM-LEFT origin
/// (OpenGL / OpenGLES). On such backends the full-screen post-fx quad must
/// v-flip its sampled UVs — exactly as `render_target.draw` compensates with a
/// negative-height source rect — otherwise an ODD number of passes writes an
/// upside-down intermediate target. Metal / Vulkan / D3D are top-left origin, so
/// this returns false and the quad samples straight (Metal golden UNCHANGED).
fn postFxFlipV() bool {
    const caps = bgfx.getCaps();
    return caps != null and caps.*.originBottomLeft;
}

/// The two triangles of a full-screen quad in NDC (top = +1, matching
/// `state.toNdcY`) with UV 0..1 (top-left = 0,0, matching `drawTexturePro`'s
/// source→dest mapping) so a plain sample of `src` writes an upright, pixel-
/// aligned copy into `dst`. `flip_v` inverts the sampled V so the copy stays
/// upright on a BOTTOM-LEFT-origin backend (GL/GLES) too — pass `postFxFlipV()`.
/// On a top-left backend (`flip_v == false`) this is the identity copy. Vertex
/// colour is white — the post-fx shaders ignore `v_color0`.
fn fullscreenQuad(flip_v: bool) [6]PosTexColorVertex {
    const white: u32 = 0xFFFFFFFF;
    const vt: f32 = if (flip_v) 1.0 else 0.0; // V at NDC top (+1)
    const vb: f32 = if (flip_v) 0.0 else 1.0; // V at NDC bottom (-1)
    return .{
        .{ .x = -1.0, .y = 1.0, .u = 0.0, .v = vt, .abgr = white }, // top-left
        .{ .x = 1.0, .y = 1.0, .u = 1.0, .v = vt, .abgr = white }, // top-right
        .{ .x = 1.0, .y = -1.0, .u = 1.0, .v = vb, .abgr = white }, // bottom-right
        .{ .x = -1.0, .y = 1.0, .u = 0.0, .v = vt, .abgr = white }, // top-left
        .{ .x = 1.0, .y = -1.0, .u = 1.0, .v = vb, .abgr = white }, // bottom-right
        .{ .x = -1.0, .y = -1.0, .u = 0.0, .v = vb, .abgr = white }, // bottom-left
    };
}

// Pure host-side check of the GL/GLES origin fix (labelle-gfx#305 P2 review):
// the flipped quad must invert V at every vertex while leaving position and U
// untouched, so a bottom-left-origin backend (GL/GLES, `postFxFlipV() == true`)
// samples an intermediate target upright — matching `render_target.draw`'s
// negative-height flip. Compile-checked in the `gfx_mod` test graph. (Only the
// Metal, top-left, `flip_v == false` path is golden-covered on CI — there is no
// display-GL runner — so this pins the flip's INTENT alongside the code comment.)
test "modulate2x multiplies colour by 2*src and keeps destination alpha" {
    const field = STATE_BLEND_MODULATE2X >> bgfx.StateFlags_BlendShift;
    const rgb = (bgfx.StateFlags_BlendDstColor | (bgfx.StateFlags_BlendSrcColor << 4)) >> bgfx.StateFlags_BlendShift;
    const alpha = (bgfx.StateFlags_BlendZero | (bgfx.StateFlags_BlendOne << 4)) >> bgfx.StateFlags_BlendShift;
    try std.testing.expectEqual(rgb, field & 0xff);
    try std.testing.expectEqual(alpha, (field >> 8) & 0xff);
    const Blend = enum { alpha, additive, modulate2x };
    try std.testing.expectEqual(STATE_BLEND_ALPHA, materialBlendState(Blend.alpha));
    try std.testing.expectEqual(STATE_BLEND_ADD, materialBlendState(Blend.additive));
    try std.testing.expectEqual(STATE_BLEND_MODULATE2X, materialBlendState(Blend.modulate2x));
}

test "straight-alpha states composite alpha as coverage, not srcA² (web canvas stays opaque)" {
    // Alpha factors live in bits 8..15 of the blend-func field: src | dst << 4.
    const alpha_bits = struct {
        fn of(state: u64) u64 {
            return (state >> (bgfx.StateFlags_BlendShift + 8)) & 0xff;
        }
    }.of;
    const coverage = bgfx.StateFlags_BlendOne | (bgfx.StateFlags_BlendInvSrcAlpha << 4);
    const want = coverage >> bgfx.StateFlags_BlendShift;
    try std.testing.expectEqual(want, alpha_bits(STATE_BLEND_ALPHA));
    try std.testing.expectEqual(want, alpha_bits(STATE_BLEND_ADD));
    // Colour factors are untouched (opaque renders stay pixel-identical).
    const rgb = (STATE_BLEND_ALPHA >> bgfx.StateFlags_BlendShift) & 0xff;
    const want_rgb = (bgfx.StateFlags_BlendSrcAlpha | (bgfx.StateFlags_BlendInvSrcAlpha << 4)) >> bgfx.StateFlags_BlendShift;
    try std.testing.expectEqual(want_rgb, rgb);
    const add_rgb = (STATE_BLEND_ADD >> bgfx.StateFlags_BlendShift) & 0xff;
    const want_add_rgb = (bgfx.StateFlags_BlendSrcAlpha | (bgfx.StateFlags_BlendOne << 4)) >> bgfx.StateFlags_BlendShift;
    try std.testing.expectEqual(want_add_rgb, add_rgb);
}

test "only a valid program the GPU reported failed counts as rejected (#257)" {
    const Fake = struct {
        fn pending(_: bgfx.ProgramHandle) program_status.Status {
            return .pending;
        }
        fn ok(_: bgfx.ProgramHandle) program_status.Status {
            return .ok;
        }
        fn failed(_: bgfx.ProgramHandle) program_status.Status {
            return .failed;
        }
    };
    const built = bgfx.ProgramHandle{ .idx = 3 };
    const unbuilt = bgfx.ProgramHandle{ .idx = std.math.maxInt(u16) };
    // Not settled yet: keep drawing, as game materials do.
    try std.testing.expect(!statusRejects(built, Fake.pending));
    try std.testing.expect(!statusRejects(built, Fake.ok));
    try std.testing.expect(statusRejects(built, Fake.failed));
    // `program_status.get` reads an invalid handle as `.failed`; that is the
    // already-logged "never built" case, not a GPU rejection.
    try std.testing.expect(!statusRejects(unbuilt, Fake.failed));
}

test "fullscreenQuad flip inverts V, preserving position and U" {
    const straight = fullscreenQuad(false);
    const flipped = fullscreenQuad(true);
    for (straight, flipped) |s, f| {
        try std.testing.expectEqual(s.x, f.x);
        try std.testing.expectEqual(s.y, f.y);
        try std.testing.expectEqual(s.u, f.u);
        try std.testing.expectEqual(@as(f32, 1.0) - s.v, f.v); // V mirrored
    }
}

/// Submit a full-screen post-fx pass into the ACTIVE view (the `dst` render
/// target — `render_target.applyPostPass` has already `begin`d it): sample
/// `src_color` through the pass's program with the flat `PostPassUniforms`
/// marshalled to the three shared `vec4`s, writing a full-screen quad whose RGB
/// carries the effect and whose ALPHA is passed through from `src` (transparent
/// scene regions stay transparent — see the shaders' `src.a` output).
/// `dst_w`/`dst_h` size the texel uniform (src and dst share the design canvas,
/// so they double as the src sample size). `lut_handle` is bound at unit 1 for
/// `color_grade` only (its caller guarantees a valid handle; a zero/dead LUT is
/// blitted straight through upstream). If the programs failed to build/link this
/// degrades to a passthrough `src`→`dst` blit (NOT a no-op) so the ping-pong
/// chain keeps the correct image instead of leaving `dst` stale.
pub fn submitPostPass(
    kind: PostPassKind,
    uniforms: PostPassUniforms,
    src_color: bgfx.TextureHandle,
    dst_w: u16,
    dst_h: u16,
    lut_handle: bgfx.TextureHandle,
) void {
    // Post programs reuse the sprite path's `s_tex_uniform`; make sure it exists
    // even if a post pass is somehow the very first submit of the frame.
    ensureShadersInitialized();
    if (!isValidHandle(s_tex_uniform.idx)) return;
    // If the post-fx programs/uniforms failed to build/link on this renderer,
    // `applyPostPass` has ALREADY begin'd (bound) the `dst` view — returning here
    // would leave `dst` stale/undefined and break the rest of the ping-pong chain.
    // Degrade to a passthrough blit of `src`→`dst` (same fallback as a dead LUT)
    // so the chain continues with the correct image instead of a broken frame.
    if (!ensurePostFxPrograms()) return submitFullscreenBlit(src_color);
    const program = switch (kind) {
        .bloom => bloom_program,
        .vignette => vignette_program,
        .color_grade => color_grade_program,
        .crt => crt_program,
    };
    if (!isValidProgram(program)) return submitFullscreenBlit(src_color);
    ensureLayouts();

    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    const params = [4]f32{ uniforms.scalar0, uniforms.scalar1, uniforms.scalar2, uniforms.scalar3 };
    const color = [4]f32{ uniforms.r, uniforms.g, uniforms.b, 0.0 };
    const w_f: f32 = @floatFromInt(@max(dst_w, 1));
    const h_f: f32 = @floatFromInt(@max(dst_h, 1));
    const texel = [4]f32{ 1.0 / w_f, 1.0 / h_f, w_f, h_f };
    bgfx.setUniform(u_postfx_params_uniform, &params, 1);
    bgfx.setUniform(u_postfx_color_uniform, &color, 1);
    bgfx.setUniform(u_postfx_texel_uniform, &texel, 1);

    const verts = fullscreenQuad(postFxFlipV());
    // A full-screen quad cannot be chunked — it is all six vertices or nothing.
    // Dropping the pass leaves the previous target contents rather than
    // asserting inside bgfx on a starved frame (#648).
    const quad_n: u32 = @intCast(verts.len);
    if (!transient_budget.fits(quad_n, bgfx.getAvailTransientVertexBuffer(quad_n, &vertex_layout))) {
        noteTransientDrop("post-fx pass quad", "vertex", quad_n);
        return;
    }
    var tvb: bgfx.TransientVertexBuffer = undefined;
    bgfx.allocTransientVertexBuffer(&tvb, verts.len, &vertex_layout);
    const dest_ptr: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
    @memcpy(dest_ptr[0..verts.len], &verts);

    bgfx.setTransientVertexBuffer(0, &tvb, 0, @intCast(verts.len));
    bgfx.setTexture(0, s_tex_uniform, src_color, 0);
    if (kind == .color_grade) bgfx.setTexture(1, s_postfx_lut_uniform, lut_handle, 0);
    // Opaque full-screen replace (no blend) — the pass owns every dst texel.
    bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA, 0);
    submitProgram(active_view, program);
}

/// Blit `src_color` full-screen into the ACTIVE view (the already-`begin`d `dst`
/// target) through the plain sprite program — the identity copy the post-fx
/// driver uses to propagate `src`→`dst` when a pass degrades (e.g. `color_grade`
/// with no LUT) so the ping-pong chain stays contiguous instead of black-holing.
pub fn submitFullscreenBlit(src_color: bgfx.TextureHandle) void {
    ensureShadersInitialized();
    if (!isValidProgram(sprite_program)) return;
    if (!isValidHandle(s_tex_uniform.idx)) return;
    ensureLayouts();

    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    const verts = fullscreenQuad(postFxFlipV());
    const quad_n: u32 = @intCast(verts.len);
    if (!transient_budget.fits(quad_n, bgfx.getAvailTransientVertexBuffer(quad_n, &vertex_layout))) {
        noteTransientDrop("full-screen blit quad", "vertex", quad_n);
        return;
    }
    var tvb: bgfx.TransientVertexBuffer = undefined;
    bgfx.allocTransientVertexBuffer(&tvb, verts.len, &vertex_layout);
    const dest_ptr: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
    @memcpy(dest_ptr[0..verts.len], &verts);

    bgfx.setTransientVertexBuffer(0, &tvb, 0, @intCast(verts.len));
    bgfx.setTexture(0, s_tex_uniform, src_color, 0);
    bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA, 0);
    submitProgram(active_view, sprite_program);
}

/// Destroy shader programs, uniforms, and textures, resetting to invalid sentinels.
pub fn shutdownPrograms() void {
    @import("shader_material.zig").shutdown();
    layouts_initialized = false;
    if (isValidProgram(sprite_program)) {
        bgfx.destroyProgram(sprite_program);
        sprite_program = .{ .idx = std.math.maxInt(u16) };
    }
    if (isValidHandle(s_tex_uniform.idx)) {
        bgfx.destroyUniform(s_tex_uniform);
        s_tex_uniform = .{ .idx = std.math.maxInt(u16) };
    }
    // u_viewProj is a built-in bgfx uniform — nothing to destroy
    if (isValidHandle(white_texture.idx)) {
        bgfx.destroyTexture(white_texture);
        white_texture = .{ .idx = std.math.maxInt(u16) };
    }
    shaders_initialized = false;
    sprite_status_settled = false;
    resetViewModes();

    // YUV video program + its plane samplers participate in the same teardown,
    // so an Android surface cycle re-creates them lazily on the next video draw.
    destroyYuvProgram();
    // Give the program one honest re-create attempt after a surface cycle.
    yuv_failed = false;

    // Material programs (labelle-gfx#305) participate in the same teardown so an
    // Android surface cycle re-creates them lazily on the next material draw.
    destroyMaterialPrograms();
    material_failed = false;

    // Post-fx programs (labelle-gfx#305 P2) share the same teardown so an Android
    // surface cycle re-creates them lazily on the next post-fx pass.
    destroyPostFxPrograms();
    postfx_failed = false;

    // Hand off to the sibling modules that own their own bgfx
    // handles. Pre-split this loop and the font-atlas teardown lived
    // inline here; now they live next to the state they walk.
    texture_mod.destroyAllTextures();
    font_mod.destroyFontAtlas();
}

/// Returns true when the shader program is valid and ready for use.
pub fn areProgramsReady() bool {
    return shaders_initialized and isValidProgram(sprite_program);
}

pub fn ensureLayouts() void {
    if (layouts_initialized) return;

    // Unified layout matching the v1 sprite shader:
    //   a_position  (vec2)  — 2 floats
    //   a_texcoord0 (vec2)  — 2 floats
    //   a_color0    (vec4)  — 4 Uint8, normalized
    _ = vertex_layout.begin(.Noop);
    _ = vertex_layout.add(.Position, 2, .Float, false, false);
    _ = vertex_layout.add(.TexCoord0, 2, .Float, false, false);
    _ = vertex_layout.add(.Color0, 4, .Uint8, true, false);
    vertex_layout.end();

    layouts_initialized = true;
}

// ── Internal submit helpers ───────────────────────────────────────────

/// Shared drop bookkeeping for every transient-buffer guard in this file
/// (#648). One reporter, so the "geometry is being dropped" warning fires once
/// per process rather than once per starved path.
var transient_drops: transient_budget.DropLog = .{};

/// Report a dropped submission once, with enough context to act on.
///
/// `dropped_vertices` is always a VERTEX count — the geometry actually lost —
/// even when the shortage was in the index buffer. `which_buffer` names the
/// arena that ran out, because the fix differs: a short index ring is raised
/// with a different init limit than a short vertex ring, and reporting an
/// index count as "vertices" sends the reader at the wrong number.
fn noteTransientDrop(what: []const u8, which_buffer: []const u8, dropped_vertices: u32) void {
    if (transient_drops.note(dropped_vertices)) {
        std.log.warn(
            "bgfx: transient {s} buffer exhausted — dropped {d} vertices from {s}. " ++
                "Geometry is missing from this frame. Raise the transient {s} buffer size in " ++
                "the bgfx init limits, or submit less shape/mesh geometry per frame. " ++
                "(labelle-assembler#648; this warning fires once per process)",
            .{ which_buffer, dropped_vertices, what, which_buffer },
        );
    }
}

/// Diagnostic accessor for the drop counters (tests, probes).
pub fn transientDropStats() transient_budget.DropLog {
    return transient_drops;
}

/// How many vertices of the CURRENT frame's transient arena remain, in this
/// file's vertex layout. Exposed for the exhaustion probe; production paths
/// query bgfx inline at the point of use.
pub fn availTransientVertices(request: u32) u32 {
    ensureLayouts();
    return bgfx.getAvailTransientVertexBuffer(request, &vertex_layout);
}

/// Warn-once for a polygon rejected by `draw.drawPolygon`'s fixed stack budget
/// (#648, "also noted"). Distinct from the transient-ring drops above — this is
/// a compile-time cap, not a capacity shortage — but it shared their silence,
/// which is the actual defect.
var polygon_drops: transient_budget.DropLog = .{};

pub fn notePolygonTooLarge(num_verts: u32, cap: u32) void {
    if (polygon_drops.note(num_verts)) {
        std.log.warn(
            "bgfx: drawPolygon skipped a {d}-vertex polygon — over the {d}-vertex stack cap. " ++
                "Split the polygon or raise MAX_POLYGON_VERTS. " ++
                "(labelle-assembler#648; this warning fires once per process)",
            .{ num_verts, cap },
        );
    }
}

/// Submit a non-indexed triangle list through the sprite program, CHUNKED
/// against the transient ring's real capacity (#648).
///
/// Before this, the batch was handed straight to `allocTransientVertexBuffer`,
/// which asserts in Debug and truncates in release once the per-frame ring is
/// short — the silent-shape-drop this ticket is about. Now each round asks what
/// is available and submits the largest whole-triangle prefix that fits.
/// Submitting does not replenish this frame's arena; the remainder is dropped
/// and reported once if it cannot fit.
///
/// Each chunk re-binds texture and state because bgfx discards both on submit.
pub fn submitFlatTriangles(vertices: []const PosTexColorVertex) void {
    ensureShadersInitialized();
    if (!isValidProgram(sprite_program)) return;
    ensureLayouts();

    // Set u_viewProj to identity each frame (bgfx clears uniforms after submit)
    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    const Sink = struct {
        vertices: []const PosTexColorVertex,
        pub fn avail(_: @This(), remaining: u32) u32 {
            return bgfx.getAvailTransientVertexBuffer(remaining, &vertex_layout);
        }
        pub fn submit(self: @This(), offset: u32, chunk: u32) void {
            var tvb: bgfx.TransientVertexBuffer = undefined;
            bgfx.allocTransientVertexBuffer(&tvb, chunk, &vertex_layout);

            const dest: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
            @memcpy(dest[0..chunk], self.vertices[offset..][0..chunk]);

            bgfx.setTransientVertexBuffer(0, &tvb, 0, chunk);
            // Bind 1x1 white texture so the shader computes: white * vertex_color = vertex_color
            bgfx.setTexture(0, s_tex_uniform, white_texture, 0);
            bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA | STATE_BLEND_ALPHA, 0);
            submitProgram(active_view, sprite_program);
        }
    };
    const dropped = transient_budget.drainTriangles(@intCast(vertices.len), Sink{ .vertices = vertices });
    if (dropped != 0) noteTransientDrop("flat triangles", "vertex", dropped);
}

/// Textured twin of `submitFlatTriangles`, chunked identically (#648).
pub fn submitTexturedTriangles(vertices: []const PosTexColorVertex, texture_handle: bgfx.TextureHandle) void {
    ensureShadersInitialized();
    if (!isValidProgram(sprite_program)) return;
    if (!isValidHandle(s_tex_uniform.idx)) return;
    ensureLayouts();

    // Set u_viewProj to identity each frame (bgfx clears uniforms after submit)
    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    const Sink = struct {
        vertices: []const PosTexColorVertex,
        texture_handle: bgfx.TextureHandle,
        pub fn avail(_: @This(), remaining: u32) u32 {
            return bgfx.getAvailTransientVertexBuffer(remaining, &vertex_layout);
        }
        pub fn submit(self: @This(), offset: u32, chunk: u32) void {
            var tvb: bgfx.TransientVertexBuffer = undefined;
            bgfx.allocTransientVertexBuffer(&tvb, chunk, &vertex_layout);

            const dest_ptr: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
            @memcpy(dest_ptr[0..chunk], self.vertices[offset..][0..chunk]);

            bgfx.setTransientVertexBuffer(0, &tvb, 0, chunk);
            // UINT32_MAX inherits the sampler flags stored when the texture was
            // created. Zero overrides them with linear/wrap, defeating point uploads.
            bgfx.setTexture(0, s_tex_uniform, self.texture_handle, std.math.maxInt(u32));
            bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA | STATE_BLEND_ALPHA, 0);
            submitProgram(active_view, sprite_program);
        }
    };
    const dropped = transient_budget.drainTriangles(
        @intCast(vertices.len),
        Sink{ .vertices = vertices, .texture_handle = texture_handle },
    );
    if (dropped != 0) noteTransientDrop("textured triangles", "vertex", dropped);
}

/// Submit an INDEXED textured triangle mesh through the sprite program — the
/// bgfx impl of labelle-core's optional `drawMesh` contract (skeletal animation,
/// labelle-gfx#290). Reuses the exact sprite pipeline (same `vertex_layout`,
/// `sprite_program`, `s_tex_uniform`) as `submitTexturedTriangles`, but adds a
/// transient INDEX buffer (Spine meshes are indexed) and takes an explicit
/// `blend_state` (Spine attachments request per-command blend modes). The
/// vertices are expected already in NDC (`gfx.drawMesh` applies `toNdcX/Y`).
pub fn submitMesh(
    vertices: []const PosTexColorVertex,
    indices: []const u16,
    texture_handle: bgfx.TextureHandle,
    blend_state: u64,
) void {
    ensureShadersInitialized();
    if (!isValidProgram(sprite_program)) return;
    if (!isValidHandle(s_tex_uniform.idx)) return;
    if (vertices.len == 0 or indices.len == 0) return;
    ensureLayouts();

    // Identity viewProj — vertices are already in NDC (parity with the sprite path).
    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    const num_v: u32 = @intCast(vertices.len);
    const num_i: u32 = @intCast(indices.len);

    var tvb: bgfx.TransientVertexBuffer = undefined;
    var tib: bgfx.TransientIndexBuffer = undefined;

    // Guard against over-allocating the transient ring (bgfx would assert).
    // An indexed mesh cannot be chunked without rewriting its indices, so this
    // stays all-or-nothing — but it now reports instead of vanishing (#648).
    if (!transient_budget.fits(num_v, bgfx.getAvailTransientVertexBuffer(num_v, &vertex_layout))) {
        noteTransientDrop("an indexed mesh", "vertex", num_v);
        return;
    }
    // The shortage is in the INDEX arena, but what is lost is still the whole
    // mesh — so the named buffer is the index one and the reported count is
    // `num_v`, the geometry dropped. Reporting `num_i` here would inflate the
    // vertex tally by the index count and mislabel the arena to raise.
    if (!transient_budget.fits(num_i, bgfx.getAvailTransientIndexBuffer(num_i, false))) {
        noteTransientDrop("an indexed mesh", "index", num_v);
        return;
    }

    bgfx.allocTransientVertexBuffer(&tvb, num_v, &vertex_layout);
    bgfx.allocTransientIndexBuffer(&tib, num_i, false); // 16-bit indices

    const vdest: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
    @memcpy(vdest[0..vertices.len], vertices);
    const idest: [*]u16 = @ptrCast(@alignCast(tib.data));
    @memcpy(idest[0..indices.len], indices);

    bgfx.setTransientVertexBuffer(0, &tvb, 0, num_v);
    bgfx.setTransientIndexBuffer(&tib, 0, num_i);
    // UINT32_MAX inherits the sampler flags stored when the texture was
    // created. Zero overrides them with linear/wrap, defeating point uploads.
    bgfx.setTexture(0, s_tex_uniform, texture_handle, std.math.maxInt(u32));
    bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA | blend_state, 0);
    submitProgram(active_view, sprite_program);
}

/// Submit a textured quad converted from three YUV plane textures via the
/// `yuv_program` (GPU YUV→RGBA). Binds Y/U/V to sampler units 0/1/2. Mirrors
/// `submitTexturedTriangles` but with the video program + three samplers; the
/// vertices carry the same NDC positions + UVs (`drawPlanesPro` builds them).
pub fn submitYuvTriangles(
    vertices: []const PosTexColorVertex,
    y_handle: bgfx.TextureHandle,
    u_handle: bgfx.TextureHandle,
    v_handle: bgfx.TextureHandle,
    /// `fs_yuv`'s matrix: `[0]` = u_yuvOffsetGain, `[1]` = u_yuvCoeffs
    /// (`video/yuv_uniform.Params`; BT.601 limited unless the stream says
    /// otherwise, labelle-bgfx#155).
    yuv_params: *const [2][4]f32,
) void {
    if (!ensureYuvProgram()) return;
    ensureLayouts();

    // Set u_viewProj to identity each frame (bgfx clears uniforms after submit)
    const identity = [16]f32{
        1.0, 0.0, 0.0, 0.0,
        0.0, 1.0, 0.0, 0.0,
        0.0, 0.0, 1.0, 0.0,
        0.0, 0.0, 0.0, 1.0,
    };
    bgfx.setViewTransform(active_view, &identity, &identity);

    const num: u32 = @intCast(vertices.len);
    // The video quad is a fixed pair of triangles bound to three planes;
    // chunking it would tear the frame, so it is all-or-nothing (#648).
    if (!transient_budget.fits(num, bgfx.getAvailTransientVertexBuffer(num, &vertex_layout))) {
        noteTransientDrop("YUV video quad", "vertex", num);
        return;
    }
    var tvb: bgfx.TransientVertexBuffer = undefined;
    bgfx.allocTransientVertexBuffer(&tvb, num, &vertex_layout);
    const dest_ptr: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
    @memcpy(dest_ptr[0..vertices.len], vertices);

    bgfx.setTransientVertexBuffer(0, &tvb, 0, num);
    bgfx.setTexture(0, s_texY_uniform, y_handle, 0);
    bgfx.setTexture(1, s_texU_uniform, u_handle, 0);
    bgfx.setTexture(2, s_texV_uniform, v_handle, 0);
    bgfx.setUniform(u_yuvOffsetGain_uniform, &yuv_params[0], 1);
    bgfx.setUniform(u_yuvCoeffs_uniform, &yuv_params[1], 1);
    bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA | STATE_BLEND_ALPHA, 0);
    submitProgram(active_view, yuv_program);
}

/// Returns false only for an unavailable material, selecting sprite fallback.
/// Transient exhaustion drops the whole quad without leaving uniform state.
pub fn submitShaderMaterialTriangles(vertices: []const PosTexColorVertex, texture_handle: bgfx.TextureHandle, id: core.shader_material.Id, rect: [4]f32) bool {
    const materials = @import("shader_material.zig");
    const diagnostics = @import("material_diagnostics.zig");
    const instance = materials.resolve(id) orelse return false;
    // `LABELLE_BGFX_MATERIAL_SKIP` / `_STATS` (labelle-bgfx#217).
    const label = instance.labelSlice();
    if (diagnostics.skipped(label)) return true;
    ensureLayouts();
    const num: u32 = @intCast(vertices.len);
    if (!transient_budget.fits(num, bgfx.getAvailTransientVertexBuffer(num, &vertex_layout))) {
        noteTransientDrop("shader material quad", "vertex", num);
        return true;
    }
    // Counted only once it is really submitted: a quad dropped above never
    // reaches the GPU (Codex on #220).
    if (diagnostics.enabled()) {
        var ndc: [6][2]f32 = undefined;
        const n = @min(vertices.len, ndc.len);
        for (vertices[0..n], 0..) |v, i| ndc[i] = .{ v.x, v.y };
        const size = gfx_state.physicalSize();
        diagnostics.record(instance.program.serial, label, diagnostics.pixelArea(ndc[0..n], @floatFromInt(size[0]), @floatFromInt(size[1])));
    }
    var tvb: bgfx.TransientVertexBuffer = undefined;
    bgfx.allocTransientVertexBuffer(&tvb, num, &vertex_layout);
    const dest: [*]PosTexColorVertex = @ptrCast(@alignCast(tvb.data));
    @memcpy(dest[0..vertices.len], vertices);
    const identity = [16]f32{ 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1 };
    bgfx.setViewTransform(active_view, &identity, &identity);
    bgfx.setTransientVertexBuffer(0, &tvb, 0, num);
    materials.bind(instance, texture_handle, rect);
    bgfx.setState(bgfx.StateFlags_WriteRgb | bgfx.StateFlags_WriteA | materialBlendState(instance.blend), 0);
    submitProgram(active_view, .{ .idx = instance.program.handle });
    return true;
}
