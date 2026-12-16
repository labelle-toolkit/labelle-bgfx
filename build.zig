const std = @import("std");
const builtin = @import("builtin");
// Build-time helpers from the labelle-android package (labelle-bgfx#149
// phase 1e): NDK sysroot detection (`resolveNdk` / `addAndroidSysroot`) and
// the native_app_glue locator (`nativeAppGlueDir`). This is the reason the
// `labelle_android` dependency is EAGER (`b.dependency`, never
// `lazyDependency`): a `build.zig`-level `@import` of a dependency's build
// script resolves on every build, desktop and wasm included.
const labelle_android = @import("labelle_android");
// Which emsdk a wasm build uses (external EMSDK vs the emsdk package, #159).
const emsdk_source = @import("emsdk_source.zig");
// The manifest-v2 build hook (std-only). build.zig uses its `emLinkStep` for the
// `wasm-example-hook` step, so CI links through the SAME code a generated game
// does (#161 EM_CONFIG pin, #163 dependency activation).
const build_hook = @import("backend.hook.zig");
// SDL2 link + the one-line "SDL2 not found" failure (labelle-cli#471 S2).
const sdl2_link = @import("sdl2_link.zig");
// Whether `LABELLE_SDL2_LIB` is honoured: Windows target + host, same arch.
const sdl2_env = @import("sdl2_env.zig");
// C header → Zig bindings. Zig 0.17 removed `@cImport`; translate-c is the
// `translate_c` package now (Aro-based), driven from the build graph.
const Translator = @import("translate_c").Translator;

/// Zig bindings for a C header, wired onto `mod` as the import `import_name`.
/// This is what `@cImport(@cInclude(...))` did inside the Zig source before
/// Zig 0.17; the source now does `@import(import_name)`.
///
/// `@cImport` took its include paths and macros from the module that
/// contained it. A translate-c run does not: it gets its own, so every path
/// and macro the header needs is repeated here. `system_includes` is the
/// target's libc headers where Zig ships none (NDK sysroot on Android,
/// emscripten sysroot on wasm); empty on desktop.
const CBindings = struct {
    import_name: []const u8,
    header: std.Build.LazyPath,
    include_dir: std.Build.LazyPath,
    system_includes: []const std.Build.LazyPath = &.{},
    macros: []const []const u8 = &.{},
    /// Steps that must run before the header is translated (the emsdk setup
    /// that populates the emscripten sysroot).
    wait_for: ?*std.Build.Step = null,
};

fn addCBindings(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    c: CBindings,
) void {
    const t: Translator = .init(b.dependency("translate_c", .{}), .{
        .name = c.import_name,
        .c_source_file = c.header,
        .target = target,
        .optimize = optimize,
    });
    t.addIncludePath(c.include_dir);
    for (c.system_includes) |p| t.addSystemIncludePath(p);
    for (c.macros) |m| t.defineCMacro(m, null);
    if (c.wait_for) |step| t.run.step.dependOn(step);
    mod.addImport(c.import_name, t.mod);
}

/// `stb_c`: stb_image + stb_truetype declarations (`src/stb_shim.h`), imported
/// by `src/gfx/texture.zig`. The implementations are the `stb_*_impl.c` TUs.
fn addStbBindings(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    system_includes: []const std.Build.LazyPath,
    wait_for: ?*std.Build.Step,
) void {
    addCBindings(b, mod, target, optimize, .{
        .import_name = "stb_c",
        .header = b.path("src/stb_shim.h"),
        .include_dir = b.path("src"),
        .system_includes = system_includes,
        .wait_for = wait_for,
    });
}

/// `miniaudio_c`: miniaudio's declarations, imported by `src/audio_device.zig`.
/// `macros` must be the ones `miniaudio.c` is compiled with: they select the
/// backends, and with them the layout of `ma_device`.
fn addMiniaudioBindings(
    b: *std.Build,
    mod: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    system_includes: []const std.Build.LazyPath,
    macros: []const []const u8,
    wait_for: ?*std.Build.Step,
) void {
    addCBindings(b, mod, target, optimize, .{
        .import_name = "miniaudio_c",
        .header = b.path("libs/miniaudio/miniaudio.h"),
        .include_dir = b.path("libs/miniaudio"),
        .system_includes = system_includes,
        .macros = macros,
        .wait_for = wait_for,
    });
}

/// True when `t` is a native desktop OS (matches the shared sdl_gamepad source's
/// comptime `is_desktop`): only there are the SDL `extern`s referenced and SDL
/// must be linked. Android/iOS/wasm are excluded. Same as `targetIsDesktop` in
/// labelle-wgpu's build.zig.
fn targetIsDesktop(t: std.Target) bool {
    if (t.abi == .android or t.abi == .androideabi) return false;
    if (t.cpu.arch.isWasm()) return false;
    return switch (t.os.tag) {
        .macos, .windows, .linux => true,
        else => false,
    };
}

/// macOS Homebrew SDL2 library path for a NATIVE macOS host build (Zig does
/// not search Homebrew by default). Returns null when cross-compiling or on
/// Linux/Windows (system search resolves SDL2). No include path is needed —
/// sdl_gamepad uses `extern fn`. Same as labelle-wgpu's `sdlLibPath`.
fn sdlLibPath(b: *std.Build, target_os: std.Target.Os.Tag, host_os: std.Target.Os.Tag) ?[]const u8 {
    if (target_os != .macos or host_os != .macos) return null;
    if (dirExists(b, "/opt/homebrew/lib")) return "/opt/homebrew/lib";
    if (dirExists(b, "/usr/local/lib")) return "/usr/local/lib";
    return null;
}

/// Host filesystem probe at configure time. Zig 0.17 caches the configure
/// result, so a probe whose answer shapes the graph has to be declared. The
/// declared form (`b.dependOnDirectoryMetadata`) fails the configure with
/// `FileSystemFailure` when the path does not exist, which is exactly the
/// case being asked about, so the probe poisons the configure cache instead:
/// build() runs again on the next `zig build`, as it did on every 0.16 build.
fn dirExists(b: *std.Build, path: []const u8) bool {
    b.graph.poisonCache();
    // Reuse the build graph's `Io` rather than spinning up a fresh
    // `std.Io.Threaded` (thread pool) per probe.
    std.Io.Dir.accessAbsolute(b.graph.io, path, .{}) catch return false;
    return true;
}

/// An environment variable the configure logic branches on. The configure
/// cache key (Zig 0.17) holds the `-D` options and the target, NOT the
/// environment, so a cached configuration would keep answering with the
/// value from the run that produced it. There is no "depend on this
/// variable" declaration, so reading one poisons the configure cache.
fn configureEnv(b: *std.Build, key: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(key);
}

/// Absolute path of `sub_path` inside the fetched package `dep`, as a string
/// known at configure time. This is what `dep.path(sub_path).getPath(b)` gave
/// before Zig 0.17 removed `LazyPath.getPath`. Only for a place that cannot
/// take a `LazyPath`: an environment variable's value (EM_CONFIG). Everything
/// else passes `dep.path(...)` to the step, which resolves it at make time.
///
/// A package root is relative to the directory `zig build` runs in (packages
/// live in the project's `zig-pkg/`), so it is made absolute here: the value
/// is read by child processes whose working directory is not ours to assume.
fn depPathString(b: *std.Build, dep: *std.Build.Dependency, sub_path: []const u8) []const u8 {
    const arena = b.graph.arena;
    const joined = dep.builder.root.join(arena, sub_path) catch @panic("OOM");
    const rel = joined.toString(arena) catch @panic("OOM");
    if (std.fs.path.isAbsolute(rel)) return rel;
    const cwd = std.process.currentPathAlloc(b.graph.io, arena) catch |err|
        std.debug.panic("cannot resolve the working directory for '{s}': {t}", .{ rel, err });
    return b.pathResolve(&.{ cwd, rel });
}

/// Whether `LABELLE_SDL2_LIB` is honoured for `target`: a Windows target on
/// a Windows host of the same CPU arch (see `sdl2_env.honoursEnv`).
fn honorSdl2Env(target: std.Target) bool {
    return sdl2_env.honoursEnv(sdl2_env.Platform.of(target), sdl2_env.Platform.of(builtin.target));
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const is_android = target.result.os.tag == .linux and
        (target.result.abi == .android or target.result.abi == .androideabi);

    // ── WASM (Emscripten / WebGL2) — SHIPPED, browser-verified (bgfx-wasm
    // epic labelle-bgfx#8, released in 0.4.x) ────────────────────────────────
    // Self-contained early branch so the DESKTOP + ANDROID graph below is
    // byte-unchanged (they never reach `buildWasm`; `is_wasm` is false for
    // them). `buildWasm` mirrors the `is_android` carve-outs (no zglfw, no
    // sdl_gamepad — both desktop-only — emsdk sysroot for the C compile) and
    // wires the full chain: the wasm/WebGL-capable zbgfx fork → a static Zig
    // lib → an `emcc` link that emits `zig-out/web/wasm_demo.{html,js,wasm}`.
    // A full labelle game builds+runs on bgfx/WebGL2 via the assembler's
    // v2-manifest path. Desktop/android are unaffected.
    const is_wasm = target.result.cpu.arch.isWasm();
    if (is_wasm) {
        buildWasm(b, target, optimize);
        return;
    }

    // Desktop gamepad source toggle (core#28 slice 5); labelle-wgpu uses the
    // same option names and defaults.
    // When true (default, `.gamepad = .auto`), the shared windowless-SDL desktop
    // gamepad source is wired into `input` and SDL2 is linked on desktop, so the
    // input getters route through SDL's HIDAPI drivers (which decode Switch-mode
    // Nintendo pads GLFW can't). When false (`.gamepad = .none`), the
    // `sdl_gamepad` import is absent, no SDL2 is linked, and input.zig falls back
    // to the GLFW desktop path (#315). The assembler forwards this from the
    // generated build.zig via `b.dependency(..., .{ .gamepad_enabled = ... })`.
    const gamepad_enabled = b.option(bool, "gamepad_enabled", "Wire the shared SDL desktop gamepad source + link SDL2 (default true; false = opt out, GLFW fallback)") orelse true;
    const gamepad_hidapi = b.option(bool, "gamepad_hidapi", "Opt the SDL gamepad source into HIDAPI raw-HID decode (Switch/8BitDo); default false — HIDAPI per-connect init stalls the render thread for seconds on some platforms") orelse false;
    // When true, `input.zig` forwards the per-frame mouse/touch state to the
    // labelle-imgui bgfx bridge's `imgui_bridge_mouse_*` externs so Dear ImGui
    // widgets are interactive. OFF by default: those externs are only defined
    // when the imgui bridge artifact is linked into the final game exe, so a
    // non-imgui build must NOT reference them (it would fail to link with an
    // undefined symbol). The assembler forwards `.gui_enabled = true` from the
    // generated build.zig only when the project's gui plugin is imgui.
    const gui_enabled = b.option(bool, "gui_enabled", "Forward mouse/touch input to the imgui bridge (default false; true only when the imgui bridge is linked)") orelse false;

    const zbgfx_dep = b.dependency("zbgfx", .{ .target = target, .optimize = optimize });
    const zbgfx_mod = zbgfx_dep.module("zbgfx");
    const bgfx_artifact = zbgfx_dep.artifact("bgfx");

    // Shared audio engine (pluggable-backends RFC, Phase 2). `src/audio.zig`
    // now forwards to `labelle_audio.Mixer(device_backend)`; the device modules
    // (`audio_device.zig` on desktop, `labelle_android.aaudio` on Android)
    // satisfy its `DeviceSink` contract. Wired into the `audio` module (and the host audio test module)
    // under the `labelle-audio` import key. Resolved on every target — the
    // mixer/decoder are pure Zig and compile for Android unchanged.
    const labelle_audio_dep = b.dependency("labelle_audio", .{ .target = target, .optimize = optimize });
    const labelle_audio_mod = labelle_audio_dep.module("labelle-audio");
    // The opt-in decoder (MP3 via dr_mp3, OGG via stb_vorbis, WAV) + resampler
    // from the SAME dependency instance, so its by-name `labelle-audio` import
    // is the module above (one root per file). Wired onto the audio module on
    // desktop only (#213): Android decodes with MediaCodec and wasm in the
    // browser, so neither compiles the decoder's C.
    const labelle_audio_decode_mod = labelle_audio_dep.module("labelle-audio-decode");

    // zglfw is desktop-only — it doesn't build for Android. Only fetch
    // the zglfw dependency (and its artifact) off the Android path so the
    // Android build graph never pulls it in. The window/input modules are
    // wired without the `zglfw` import for Android (they comptime-gate it
    // out; see src/window.zig + src/input.zig).
    const zglfw_dep = if (is_android) null else b.dependency("zglfw", .{ .target = target, .optimize = optimize });
    const zglfw_mod = if (zglfw_dep) |d| d.module("root") else null;
    const glfw_artifact = if (zglfw_dep) |d| d.artifact("glfw") else null;

    // ── Android: feed bgfx's C/C++ the NDK sysroot headers ──────────
    // Zig's bundled libc++ `stdlib.h` pulls in `ldiv_t`/`lldiv` from the
    // *system* C `stdlib.h`, which lives in the Android NDK sysroot — not
    // in Zig's tree. Without these include paths bx/bgfx/bimg fail to
    // compile for Android (`unknown type name 'ldiv_t'`). Gated on the
    // Android ABI so desktop/cross builds are untouched.
    //
    // The same `usr/include` path also exposes `android/native_window.h`
    // (for `ANativeWindow`) — phase 3 will compile the NativeActivity
    // glue against it. Phase 2 only needs the Zig modules to compile, and
    // they hand the surface across as an opaque `*anyopaque` (see
    // src/window.zig), so no C header is pulled in yet.
    //
    // `ndk` is non-null only for Android. It is resolved ONCE, up front, so a
    // missing NDK fails the build here with the package's actionable message
    // before any module is wired; the per-module sysroot wiring below goes
    // through `labelle_android.addAndroidSysroot` (labelle-bgfx#149 phase
    // 1e — the helper bodies that used to live at the bottom of this file
    // are the package's now). NDK selection rule: `ANDROID_NDK_HOME`, else
    // the greatest `ANDROID_HOME/ndk/<version>` that HAS a sysroot (the
    // `backend.hook.zig` rule; this file used to take the greatest dir and
    // only then check it, so a stray/partial install could shadow a valid
    // older NDK).
    //
    // `resolveNdk` reads ANDROID_NDK_HOME / ANDROID_HOME and probes the NDK on
    // disk. Neither is part of Zig 0.17's configure cache key, so an Android
    // configure is never cached (see `configureEnv`).
    if (is_android) b.graph.poisonCache();
    const ndk: ?labelle_android.NdkPaths = if (is_android) labelle_android.resolveNdk(b, target, .{}) else null;
    if (ndk != null) {
        // zbgfx builds three separate static libs — `bx`, `bimg`, and
        // `bgfx` — each its own `*Compile` with its own `root_module`.
        // The consumer can only fetch the top-level `bgfx` artifact, but
        // bx/bimg are linked into it as `other_step` link objects. Walk
        // bgfx's link_objects to reach them, then apply the NDK sysroot
        // paths to every C/C++ module so all three find the Bionic
        // headers. (Include paths don't propagate across linkLibrary.)
        _ = labelle_android.addAndroidSysroot(b, bgfx_artifact.root_module, target);
        for (bgfx_artifact.root_module.link_objects.items) |lo| {
            if (lo == .other_step) {
                _ = labelle_android.addAndroidSysroot(b, lo.other_step.root_module, target);
            }
        }
    }

    // ── Gfx backend module ──────────────────────────────────────────
    // `link_libc = true` is required by `src/gfx/texture.zig`'s
    // libc-based file loader (post-0.16 swap from `std.fs.cwd()`) AND by
    // stb_image (malloc/free/memcpy), which is compiled in below for PNG/
    // JPG/BMP/TGA decode.
    const gfx_mod = b.addModule("gfx", .{
        .root_source_file = b.path("src/gfx.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gfx_mod.addImport("zbgfx", zbgfx_mod);
    // The stb C TUs below include stb_image.h / stb_truetype.h from src/.
    gfx_mod.addIncludePath(b.path("src"));
    // `stb_c` for gfx/texture.zig: stb_shim.h translated to Zig. On Android
    // the translation needs the NDK sysroot for Bionic's headers.
    const ndk_includes: []const std.Build.LazyPath = if (ndk) |n|
        &.{ b.graph.cwdRelativePath(n.inc_common), b.graph.cwdRelativePath(n.inc_arch) }
    else
        &.{};
    addStbBindings(b, gfx_mod, target, optimize, b.graph.arena.dupe(std.Build.LazyPath, ndk_includes) catch @panic("OOM"), null);

    // Android: stb_image_impl.c (like the translation of
    // stb_shim.h above) needs the NDK sysroot system-includes
    // to find Bionic's <stdlib.h>/<string.h> etc., exactly like the
    // bgfx/bx/bimg C++ compile above. Apply the SAME `addAndroidSysroot`
    // helper. This MUST run BEFORE `addCSourceFile` so the include paths
    // are attached when the consuming Compile step collects translation
    // units. On desktop the system libc headers resolve without extra
    // wiring. (The wasm build wires its emsdk sysroot in `buildWasm`.)
    if (ndk != null) _ = labelle_android.addAndroidSysroot(b, gfx_mod, target);

    // stb_image implementation TU — defines STB_IMAGE_IMPLEMENTATION +
    // STBI_NO_STDIO and includes stb_image.h. This is what gives the bgfx
    // backend its PNG decoding.
    gfx_mod.addCSourceFile(.{ .file = b.path("src/stb_image_impl.c"), .flags = &.{} });
    // stb_truetype implementation TU — the TTF/OTF baker behind
    // `gfx/font.zig`'s `decodeFont`. Same shape as stb_image above: a
    // single-header C lib with its implementation macro in a dedicated
    // `_impl.c`, while `stb_shim.h` pulls the declarations into the
    // `stb_c` bindings.
    gfx_mod.addCSourceFile(.{ .file = b.path("src/stb_truetype_impl.c"), .flags = &.{} });

    // Shared windowless-SDL desktop gamepad source (core#28). One copy lives
    // in `backends/sdl_gamepad/`; the desktop backends (bgfx, wgpu)
    // route their gamepad state/hotplug through it so the Switch/8BitDo raw-HID
    // handshake GLFW can't decode is handled once. Imported under the
    // `sdl_gamepad` key by `input.zig`. We unify labelle-core onto it (it
    // imports core under the `labelle_core` key) so the `GamepadEvent` types it
    // returns are the SAME instance `input.zig` and the engine see — without
    // this the `[]GamepadEvent` crossing the seam would not type-check.
    // Gated on `gamepad_enabled` AND a desktop target: when opted out OR on a
    // non-desktop target (Android/iOS/wasm), the sub-package is not resolved as
    // a dependency, so nothing pulls SDL into the graph and we don't require
    // `labelle_sdl_gamepad` to be staged where it's never used. (bgfx
    // routes Linux desktop through SDL too — it has no
    // labelle-core udev/evdev route wired into `input`; the GLFW path is the
    // only non-SDL fallback, used on `.gamepad = .none`.)
    const sdl_gp_mod: ?*std.Build.Module = if (gamepad_enabled and !is_android and targetIsDesktop(target.result)) blk: {
        const sdl_gp_dep = b.dependency("labelle_sdl_gamepad", .{ .target = target, .optimize = optimize });
        const m = sdl_gp_dep.module("sdl_gamepad");
        // Standalone the backend's own core pin unifies; the generated build
        // overrideImports the app's unified core onto this module (see the
        // `.backend_bgfx` template section).
        const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
        m.addImport("labelle_core", core_dep.module("labelle-core"));
        break :blk m;
    } else null;

    // `build_options` carried into `input.zig` so its comptime gamepad routing
    // knows whether `sdl_gamepad` was wired. When false, input.zig does NOT
    // `@import("sdl_gamepad")` (the module is absent) and uses the GLFW path.
    // Mirrored on the host test module below.
    const input_opts = b.addOptions();
    input_opts.addOption(bool, "gamepad_enabled", gamepad_enabled);
    input_opts.addOption(bool, "gamepad_hidapi", gamepad_hidapi);
    input_opts.addOption(bool, "gui_enabled", gui_enabled);

    // ── Input backend module ────────────────────────────────────────
    // Desktop wires the `zglfw` import for GLFW polling; Android omits it
    // (zglfw is desktop-only) and `src/input.zig` comptime-gates every
    // zglfw reference behind `is_android`.
    const input_mod = b.addModule("input", .{
        .root_source_file = b.path("src/input.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (zglfw_mod) |m| input_mod.addImport("zglfw", m);
    // ONE module instance, shared with `window_mod` below: two
    // `createModule()` calls on the same `Options` root the same generated
    // file in two modules, which Zig rejects ("file exists in modules
    // 'build_options' and 'build_options0'").
    const input_opts_mod = input_opts.createModule();
    input_mod.addImport("build_options", input_opts_mod);
    if (sdl_gp_mod) |m| input_mod.addImport("sdl_gamepad", m);

    // Link SDL2 for the shared desktop gamepad source — DESKTOP targets only,
    // and only when the gamepad source is wired (`gamepad_enabled`). The source
    // gates every SDL `extern` behind a comptime desktop check, so
    // Android/iOS/wasm builds reference no SDL symbols and pull no SDL. No
    // `@cImport`/include path is needed (the source uses `extern fn`); only the
    // link + (on macOS Homebrew) the library path matters. labelle-wgpu
    // wires it the same way.
    if (sdl_gp_mod != null) {
        input_mod.link_libc = true;
        if (sdlLibPath(b, target.result.os.tag, builtin.target.os.tag)) |p| {
            input_mod.addLibraryPath(b.graph.cwdRelativePath(p));
        }
        // Windows: Zig has no default SDL2 search path for the MinGW
        // (`windows-gnu`) toolchain, so honor `LABELLE_SDL2_LIB` — the dir
        // holding the import lib (`libSDL2.dll.a`). `SDL2.dll` must be on PATH
        // (or beside the exe) at runtime. Honoured only on a Windows host of
        // the same CPU arch (`honorSdl2Env`); a cross-compile to Windows, to
        // another OS or another arch, keeps Zig's default lookup.
        // When SDL2 is missing there, the build fails with one line
        // (`sdl2_link.missing_message`) instead of a linker error.
        sdl2_link.link(b, input_mod, .{ .honor_env = honorSdl2Env(target.result) });
    }

    // Shared Android gamepad source (#310 Stage 4): the per-device STATE
    // machine (`android_gamepad_state.zig`, #250) and the InputManager JNI
    // DETECTION glue (`android_gamepad_jni.c`, #248), from the shared
    // `../android_gamepad` sub-package. `input.zig` imports the
    // state module under `android_gamepad` (mapping + quirk + per-device button/
    // axis state) on every target — its Android-only `extern`/`@export` symbols
    // are gated internally, so off Android nothing is referenced. On Android we
    // also compile the JNI glue into THIS module (where the NDK sysroot/libc is
    // wired by `addAndroidSysroot` below). The .c is `#ifdef __ANDROID__`-gated,
    // so it emits an empty object off Android. We pull its source via
    // `dep.path(...)` because cross-package `b.path("..")` is rejected by Zig
    // 0.16.
    const android_gp_dep = b.dependency("labelle_android_gamepad", .{ .target = target, .optimize = optimize });
    input_mod.addImport("android_gamepad", android_gp_dep.module("android_gamepad"));

    // Shared Android platform services (labelle-bgfx#149 phase 1): launch
    // intent extras → env, the `android:debuggable` query, the #127 window
    // relayout, the AAudio output device (#306) and the MediaCodec video +
    // audio-track decoders (FP#549) with the pure `yuv`/`planes` helpers the
    // desktop decoder shares, as the ONE named module `labelle_android`. The
    // package compiles its own JNI C against the NDK sysroot it resolves
    // itself and links `libaaudio` + `libmediandk`, so nothing here
    // `addCSourceFile`s or links for it. Eager dependency: fetched on every
    // target (tiny), imported by `gfx` (video), `audio` and `android_app`.
    const android_dep = b.dependency("labelle_android", .{ .target = target, .optimize = optimize });
    const labelle_android_mod = android_dep.module("labelle_android");
    // `gfx.zig`'s `AndroidVideoDecoder` + `video/{backend,desktop,player}.zig`
    // reach `labelle_android.video` on every non-wasm target (the desktop
    // decoder uses its `yuv`/`planes`; the Android one is comptime-gated).
    gfx_mod.addImport("labelle_android", labelle_android_mod);

    // labelle-core, imported on EVERY target so `src/input.zig` can prove it
    // satisfies the engine input contract at comptime (`core.assertInput`) and
    // `src/window.zig` the window contract (`core.assertWindow`, #386 Phase 3).
    // Both asserts are comptime-only — no core type crosses the engine seam
    // through these modules on desktop — so the backend's own pin resolves them
    // standalone and the generated build needs no extra unification beyond the
    // existing Android `input` override (which exists for `AndroidBackendContext`,
    // a real type-crossing case). The single `core_mod` is shared by `input_mod`
    // and `window_mod` so they reference one module instance.
    const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
    const core_mod = if (b.option([]const u8, "core-source", "Path to labelle-core src/root.zig for unreleased contract integration")) |path|
        b.createModule(.{ .root_source_file = b.graph.cwdRelativePath(path), .target = target, .optimize = optimize })
    else
        core_dep.module("labelle-core");
    if (sdl_gp_mod) |m| m.addImport("labelle_core", core_mod);
    input_mod.addImport("labelle-core", core_mod);
    // gfx.zig asserts the render contract (`core.assertBackend`) at comptime.
    gfx_mod.addImport("labelle-core", core_mod);

    // ── labelle-gfx (TEST/GOLDEN-ONLY) — the real backend-agnostic gfx library,
    // pulled in ONLY to drive its `PostFxDriver` over THIS bgfx backend in the
    // post-fx integration golden (labelle-gfx#305 P2, the gfx×bgfx integration
    // proof). No production code depends on it: gfx deps `labelle-core`, bgfx deps
    // `labelle-core`, and labelle-gfx is BACKEND-AGNOSTIC (deps core, NOT bgfx), so
    // there is no dependency cycle. We MUST override labelle-gfx's own
    // `labelle-core` onto bgfx's `core_mod` (their own pins need not match) so
    // the diamond unifies at the SOURCE level — otherwise `PostPass`/`RenderTargetId`
    // from gfx's core instance would not type-check against the bgfx backend's core
    // instance and `PostFxDriver(gfx_backend)` wouldn't compile. Desktop only (the
    // golden is a GPU + surfaceless test); skipped on the Android build graph.
    const gfx_lib_mod: ?*std.Build.Module = if (is_android) null else blk: {
        const gfx_lib_dep = b.dependency("labelle_gfx", .{ .target = target, .optimize = optimize });
        const m = gfx_lib_dep.module("labelle-gfx");
        m.addImport("labelle-core", core_mod); // unify the core diamond onto bgfx's pin
        // labelle-gfx's sub-packages that import core by name (camera) must
        // follow, or the compile holds two `labelle-core` modules. With two
        // different core releases that only cost a second copy; when both
        // resolve to the same source tree (`zig build --fork=<core checkout>`,
        // which replaces every core version in the graph) Zig rejects it:
        // "file exists in modules 'labelle_core' and 'labelle-core'".
        for (m.import_table.values()) |sub| {
            if (sub.import_table.contains("labelle-core")) sub.addImport("labelle-core", core_mod);
        }
        break :blk m;
    };

    if (is_android) {
        // The Android seam adapter (`src/android.zig`, surfaced as
        // `input.android`) also uses labelle-core for the `AndroidBackendContext`
        // type the generated bgfx-Android main registers with core. That import
        // is wired unconditionally above (shared `core_mod`); the generated build
        // unifies the app's core onto it (guarded overrideImport in the build_zig
        // `backend_bgfx_android` section) so the registered vtable's type matches
        // the engine's `engine.core.AndroidBackendContext`.
        input_mod.link_libc = true;
        // NDK sysroot for the JNI glue's jni.h / android/*.h. Reuse the same
        // sysroot wiring bgfx/bx/bimg use; safe because `ndk` is non-null on
        // Android. Must precede the C source add (see addAndroidSysroot).
        if (ndk != null) _ = labelle_android.addAndroidSysroot(b, input_mod, target);
        input_mod.addCSourceFile(.{
            .file = android_gp_dep.path("src/android_gamepad_jni.c"),
            .flags = &.{},
        });
    }

    // ── Audio backend module ────────────────────────────────────────
    // `link_libc = true` is required by `src/audio.zig`'s libc-based
    // WAV file loader (post-0.16 swap from `std.fs.cwd()`) AND, on
    // desktop, by miniaudio (its CoreAudio/ALSA/WASAPI backends are C and
    // need the C runtime).
    //
    // The audio module is registered on EVERY target — the backend's
    // module contract must hold for Android consumers (#306):
    // `backend_dep.module("audio")` is fetched by the generated
    // `backend_bgfx_android` build (phase 4, #303). On Android it's a
    // *device-less* mixer: `src/audio.zig` comptime-selects a no-op
    // device backend (`is_android`), so NO miniaudio C TU and NO audio
    // frameworks are compiled in. On desktop we additionally compile
    // miniaudio + its per-OS system libs via `wireMiniaudio`; the real
    // playback device (in `src/audio_device.zig`) drives the PCM mixer
    // from its data callback. Those links propagate to any consumer that
    // imports the `audio` module (e.g. the example exe).
    const audio_mod = b.addModule("audio", .{
        .root_source_file = b.path("src/audio.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Shared WAV decode + PCM mixer (Phase 2). `audio.zig` instantiates
    // `labelle_audio.Mixer(device_backend)` and forwards every public fn to it.
    audio_mod.addImport("labelle-audio", labelle_audio_mod);
    // The Android output device (`labelle_android.aaudio`, #306 → #149 phase
    // 1c). Wired on EVERY target: `audio.zig` reaches it only inside a dead
    // comptime branch off Android (the `zglfw` pattern), and the package
    // module itself links `libaaudio` on Android, so nothing here does.
    audio_mod.addImport("labelle_android", labelle_android_mod);
    if (!is_android) {
        // ── miniaudio playback device (#297) — desktop only ─────────
        wireMiniaudio(b, audio_mod, target, optimize);
        // Desktop `loadMusicAsset` decodes MP3/OGG/WAV and resamples to the
        // device rate in-process (#213).
        audio_mod.addImport("labelle-audio-decode", labelle_audio_decode_mod);
    } else if (ndk != null) {
        // On Android the mixer is AAudio-backed via `labelle_android.aaudio`.
        // This module's own Zig source has no `@cInclude`, so the device-less
        // compile-check below emits its object without sysroot headers — but
        // apply the SAME NDK sysroot the other Android modules use so the lib
        // path / API level / PIC are wired for any consumer that actually
        // *links* it (e.g. the libgame.so app link). Desktop never reaches
        // this branch.
        _ = labelle_android.addAndroidSysroot(b, audio_mod, target);
    }

    // ── Window backend module ───────────────────────────────────────
    // Desktop gets the `zglfw` import (GLFW lifecycle + native handle).
    // Android omits it: `src/window.zig` comptime-gates the GLFW path out
    // and instead reads an `ANativeWindow*` (handed over via
    // `setAndroidNativeWindow`) into `PlatformData.nwh` at bgfx init.
    const window_mod = b.addModule("window", .{
        .root_source_file = b.path("src/window.zig"),
        .target = target,
        .optimize = optimize,
    });
    if (zglfw_mod) |m| window_mod.addImport("zglfw", m);
    window_mod.addImport("zbgfx", zbgfx_mod);
    window_mod.addImport("input", input_mod);
    // labelle-core for the comptime `core.assertWindow(@This())` conformance
    // gate in `src/window.zig` (#386 Phase 3). Comptime-only, so the backend's
    // own pin (shared `core_mod`) resolves it on every target; no core type
    // crosses the engine seam through the window module.
    window_mod.addImport("labelle-core", core_mod);
    // closeWindow() calls gfx.shutdownPrograms() to release the sprite
    // program/uniform/textures before bgfx.shutdown() (#384).
    window_mod.addImport("gfx", gfx_mod);
    // Same options module input.zig gets (shared instance, see above), for
    // window.zig's `gui_enabled` gate on the imgui bridge's device-loss
    // notification in `teardownSurface`.
    window_mod.addImport("build_options", input_opts_mod);
    // `systemLocale()` reads the device language: getenv on Linux, and
    // CoreFoundation's preferred-languages list on macOS.
    window_mod.link_libc = true;
    if (target.result.os.tag == .macos) window_mod.linkFramework("CoreFoundation", .{});

    // ── Re-export native artifacts so consumers can link them ───────
    // bgfx is always re-exported. glfw is desktop-only (Android has no
    // zglfw artifact), so only install it off the Android path.
    b.installArtifact(bgfx_artifact);
    if (glfw_artifact) |a| b.installArtifact(a);

    // Shared software-cursor example; the wasm smoke example uses the same overlay.
    const cursor_example = b.addExecutable(.{
        .name = "cursor_demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("example/cursor_demo.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    cursor_example.root_module.addImport("window", window_mod);
    cursor_example.root_module.addImport("backend_gfx", gfx_mod);
    cursor_example.root_module.addImport("backend_input", input_mod);
    cursor_example.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| cursor_example.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        cursor_example.root_module.linkSystemLibrary("gdi32", .{});
        cursor_example.root_module.linkSystemLibrary("user32", .{});
    }
    b.step("cursor-example", "Run the custom pointer example (C toggles)").dependOn(&b.addRunArtifact(cursor_example).step);
    b.step("cursor-example-build", "Compile the custom pointer example").dependOn(&cursor_example.step);

    // ── Headless feasibility probe (labelle-bgfx#36, option B) ──────
    // `zig build headless-probe` — inits bgfx with nwh=null (Vulkan), renders
    // into an offscreen framebuffer, and reads a pixel back with NO window.
    // Proves whether true surfaceless capture is viable on this backend before
    // building the real offscreen/headless path.
    const probe = b.addExecutable(.{
        .name = "headless_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/headless_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    probe.root_module.addImport("zbgfx", zbgfx_mod);
    probe.root_module.linkLibrary(bgfx_artifact);
    // bgfx compiles ALL backends; its GL/WGL code pulls gdi32 (pixel-format +
    // SwapBuffers) even when we force Vulkan. A real game's generated build
    // links these; the probe must too.
    if (target.result.os.tag == .windows) {
        probe.root_module.linkSystemLibrary("gdi32", .{});
        probe.root_module.linkSystemLibrary("user32", .{});
    }
    // NOT installed by default: these probes need Vulkan/Metal + glfw and would
    // break a plain `zig build` on cross targets (wasm/android). They build +
    // run only via their dedicated steps below (`headless-probe`/`mirror-probe`).

    // ── Headless + mirror validation probe (labelle-bgfx#36 + mirror) ──
    // `zig build mirror-probe` — the productized path end to end, through the
    // real `gfx`/`window` modules: `initHeadless`, render into a RenderTarget,
    // composite it back with `drawRenderTarget` (the mirror), and read both the
    // target and the primary framebuffer back to assert the colors landed. No
    // window/display server, so it runs on a bare Vulkan/Metal CI box.
    const mprobe = b.addExecutable(.{
        .name = "mirror_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/mirror_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    mprobe.root_module.addImport("zbgfx", zbgfx_mod);
    mprobe.root_module.addImport("gfx", gfx_mod);
    mprobe.root_module.addImport("window", window_mod);
    mprobe.root_module.linkLibrary(bgfx_artifact);
    // The window module pulls input → zglfw (desktop), so link glfw too.
    if (glfw_artifact) |a| mprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        mprobe.root_module.linkSystemLibrary("gdi32", .{});
        mprobe.root_module.linkSystemLibrary("user32", .{});
    }
    // Same as the feasibility probe: build + run only on demand via its step, not
    // installed on a plain `zig build` (keeps cross targets + GPU-less CI green).
    const shader_probe = b.addExecutable(.{
        .name = "shader_material_probe",
        .root_module = b.createModule(.{ .root_source_file = b.path("src/shader_material_probe.zig"), .target = target, .optimize = optimize, .link_libc = true }),
    });
    shader_probe.root_module.addImport("gfx", gfx_mod);
    shader_probe.root_module.addImport("window", window_mod);
    shader_probe.root_module.addImport("labelle-core", core_mod);
    shader_probe.root_module.addImport("zbgfx", zbgfx_mod);
    shader_probe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| shader_probe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        shader_probe.root_module.linkSystemLibrary("gdi32", .{});
        shader_probe.root_module.linkSystemLibrary("user32", .{});
    }
    b.step("shader-material-probe", "Verify generic shader material pixels, reflection, fallback and context recreation on a GPU").dependOn(&b.addRunArtifact(shader_probe).step);

    const mprobe_step = b.step("mirror-probe", "Run the headless + mirror validation probe (#36 + mirror)");
    mprobe_step.dependOn(&b.addRunArtifact(mprobe).step);

    // ── Headless screenshot-to-file probe (labelle-bgfx#36) ─────────
    // `zig build screenshot-probe` — drives window.captureHeadless headlessly
    // (blit + readTexture on the offscreen framebuffer → write a TGA), then reads
    // the .tga back and validates its header + a pixel. Proves the capture-to-file
    // path the readback probes don't cover. On demand only.
    const sprobe = b.addExecutable(.{
        .name = "screenshot_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/screenshot_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    sprobe.root_module.addImport("zbgfx", zbgfx_mod);
    sprobe.root_module.addImport("window", window_mod);
    sprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| sprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        sprobe.root_module.linkSystemLibrary("gdi32", .{});
        sprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const sprobe_step = b.step("screenshot-probe", "Run the headless screenshot-to-file validation probe (#36)");
    sprobe_step.dependOn(&b.addRunArtifact(sprobe).step);

    // ── Windowed screenshot + overlay-view probe (labelle-bgfx#68) ──
    // `zig build windowed-screenshot-probe` — the WINDOWED `--screenshot` path
    // (`takeScreenshot` → async `requestScreenShot` on the backbuffer), which
    // `screenshot-probe` (surfaceless `captureHeadless`) does not touch. Paints
    // the scene on view 0 and the imgui bridge's unbound view 200 on the capture
    // frame, then reads the `.tga` back and asserts both are in it. Opens an
    // invisible GLFW window, so it needs a display server (macOS CI, a desktop).
    const wsprobe = b.addExecutable(.{
        .name = "windowed_screenshot_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/windowed_screenshot_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    wsprobe.root_module.addImport("zbgfx", zbgfx_mod);
    wsprobe.root_module.addImport("window", window_mod);
    wsprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| wsprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        wsprobe.root_module.linkSystemLibrary("gdi32", .{});
        wsprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const wsprobe_step = b.step("windowed-screenshot-probe", "Run the windowed screenshot + imgui-overlay-view probe (#68)");
    wsprobe_step.dependOn(&b.addRunArtifact(wsprobe).step);

    // Exercise real per-frame exhaustion on demand; no GPU needed by unit tests.
    const transient_probe = b.addExecutable(.{
        .name = "transient_exhaustion_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/transient_exhaustion_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    transient_probe.root_module.addImport("zbgfx", zbgfx_mod);
    transient_probe.root_module.addImport("gfx", gfx_mod);
    transient_probe.root_module.addImport("labelle-core", core_mod);
    transient_probe.root_module.addImport("window", window_mod);
    transient_probe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| transient_probe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        transient_probe.root_module.linkSystemLibrary("gdi32", .{});
        transient_probe.root_module.linkSystemLibrary("user32", .{});
    }
    const transient_probe_build = b.step("transient-exhaustion-probe-build", "Compile the transient exhaustion probe without running it");
    transient_probe_build.dependOn(&transient_probe.step);
    const transient_probe_step = b.step("transient-exhaustion-probe", "Verify transient exhaustion against a real GPU (#648)");
    transient_probe_step.dependOn(&b.addRunArtifact(transient_probe).step);

    const probe_step = b.step("headless-probe", "Run the headless bgfx feasibility probe (#36)");
    probe_step.dependOn(&b.addRunArtifact(probe).step);

    // ── Surfaceless scale + unbound-view probe (labelle-bgfx#61) ────
    // `zig build surfaceless-scale-probe` — the probe that would have CAUGHT
    // #61. The three probes above render a tiny fixed scene through view 0 and a
    // render target, and were all green while a real game reliably died under
    // `initHeadless`. This one adds the two properties they lack: a many-quad
    // frame (transient buffer traffic at world scale) and a draw on a bgfx view
    // this backend does not own — the imgui-overlay shape that was the actual
    // root cause. Same on-demand wiring as its siblings: Vulkan/Metal + glfw, so
    // not installed by a plain `zig build`.
    const scprobe = b.addExecutable(.{
        .name = "surfaceless_scale_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/surfaceless_scale_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    scprobe.root_module.addImport("zbgfx", zbgfx_mod);
    scprobe.root_module.addImport("gfx", gfx_mod);
    scprobe.root_module.addImport("window", window_mod);
    scprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| scprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        scprobe.root_module.linkSystemLibrary("gdi32", .{});
        scprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const scprobe_step = b.step("surfaceless-scale-probe", "Run the surfaceless scale + unbound-view probe (#61)");
    scprobe_step.dependOn(&b.addRunArtifact(scprobe).step);

    // ── screen_fill coverage probe (labelle-bgfx#42) ────────────────
    // `zig build screen-fill-cover-probe` — renders a design-canvas-sized
    // backdrop into a WIDER framebuffer with the fit disabled and reads the
    // edges back, so the reported gap is measured rather than reasoned about.
    const sfprobe = b.addExecutable(.{
        .name = "screen_fill_cover_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/screen_fill_cover_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    sfprobe.root_module.addImport("zbgfx", zbgfx_mod);
    sfprobe.root_module.addImport("gfx", gfx_mod);
    sfprobe.root_module.addImport("window", window_mod);
    sfprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| sfprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        sfprobe.root_module.linkSystemLibrary("gdi32", .{});
        sfprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const sfprobe_step = b.step("screen-fill-cover-probe", "Run the screen_fill coverage probe (#42)");
    sfprobe_step.dependOn(&b.addRunArtifact(sfprobe).step);

    // `zig build rotated-rect-probe` — rotated filled rectangles really fill
    // (#98): readback proves fill vs outline, rotation direction vs
    // labelle-core's shim, and rotation 0 == drawRectangleRec. Surfaceless.
    const rrprobe = b.addExecutable(.{
        .name = "rotated_rect_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/rotated_rect_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    rrprobe.root_module.addImport("zbgfx", zbgfx_mod);
    rrprobe.root_module.addImport("gfx", gfx_mod);
    rrprobe.root_module.addImport("window", window_mod);
    rrprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| rrprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        rrprobe.root_module.linkSystemLibrary("gdi32", .{});
        rrprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const rrprobe_step = b.step("rotated-rect-probe", "Run the rotated filled-rectangle probe (#98)");
    rrprobe_step.dependOn(&b.addRunArtifact(rrprobe).step);

    // `zig build postfx-fit-probe` — a render-target (post-fx) pass keeps the
    // scene's shape on a framebuffer that isn't the design size (#120).
    const pfprobe = b.addExecutable(.{
        .name = "postfx_fit_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/postfx_fit_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    pfprobe.root_module.addImport("zbgfx", zbgfx_mod);
    pfprobe.root_module.addImport("gfx", gfx_mod);
    pfprobe.root_module.addImport("window", window_mod);
    pfprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| pfprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        pfprobe.root_module.linkSystemLibrary("gdi32", .{});
        pfprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const pfprobe_step = b.step("postfx-fit-probe", "Run the post-fx letterbox probe (#120)");
    pfprobe_step.dependOn(&b.addRunArtifact(pfprobe).step);

    // `zig build compressed-support-probe` — compressedSupported agrees with
    // uploadCompressed on the running GPU (#134: the web ASTC/PNG pick).
    const csprobe = b.addExecutable(.{
        .name = "compressed_support_probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/compressed_support_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    csprobe.root_module.addImport("zbgfx", zbgfx_mod);
    csprobe.root_module.addImport("gfx", gfx_mod);
    csprobe.root_module.addImport("window", window_mod);
    csprobe.root_module.linkLibrary(bgfx_artifact);
    if (glfw_artifact) |a| csprobe.root_module.linkLibrary(a);
    if (target.result.os.tag == .windows) {
        csprobe.root_module.linkSystemLibrary("gdi32", .{});
        csprobe.root_module.linkSystemLibrary("user32", .{});
    }
    const csprobe_step = b.step("compressed-support-probe", "Run the compressedSupported/uploadCompressed agreement probe (#134)");
    csprobe_step.dependOn(&b.addRunArtifact(csprobe).step);

    // ── Material golden harness (labelle-gfx#305 Slice B, RFC §6) ────────────
    // `zig build material-golden`       — render the fixed flash + palette_swap
    //     scene headless and DIFF it against the committed golden TGA (CI gate).
    // `zig build material-golden-bless` — regenerate + overwrite the golden.
    // Runs surfaceless (Metal/Vulkan offscreen FB) exactly like the probes, so it
    // needs a GPU device but NO window/display server. See src/material_golden.zig.
    const GoldenBuild = struct {
        fn make(
            bb: *std.Build,
            tgt: std.Build.ResolvedTarget,
            opt: std.lang.Optimize,
            zbgfx_m: *std.Build.Module,
            gfx_m: *std.Build.Module,
            window_m: *std.Build.Module,
            bgfx_a: *std.Build.Step.Compile,
            glfw_a: ?*std.Build.Step.Compile,
            name_base: []const u8,
            src_rel: []const u8,
            bless: bool,
        ) *std.Build.Step.Run {
            const opts = bb.addOptions();
            opts.addOption(bool, "bless", bless);
            const exe = bb.addExecutable(.{
                .name = bb.fmt("{s}{s}", .{ name_base, if (bless) "_bless" else "" }),
                .root_module = bb.createModule(.{
                    .root_source_file = bb.path(src_rel),
                    .target = tgt,
                    .optimize = opt,
                    .link_libc = true,
                }),
            });
            exe.root_module.addImport("zbgfx", zbgfx_m);
            exe.root_module.addImport("gfx", gfx_m);
            exe.root_module.addImport("window", window_m);
            exe.root_module.addOptions("golden_options", opts);
            exe.root_module.linkLibrary(bgfx_a);
            if (glfw_a) |a| exe.root_module.linkLibrary(a);
            if (tgt.result.os.tag == .windows) {
                exe.root_module.linkSystemLibrary("gdi32", .{});
                exe.root_module.linkSystemLibrary("user32", .{});
            }
            return bb.addRunArtifact(exe);
        }
    };
    const sampling_probe = GoldenBuild.make(b, target, optimize, zbgfx_mod, gfx_mod, window_mod, bgfx_artifact, glfw_artifact, "texture_sampling_probe", "src/texture_sampling_probe.zig", false);
    b.step("texture-sampling-probe", "Verify point and linear filtering through real sprite/material draws").dependOn(&sampling_probe.step);

    const golden_check = GoldenBuild.make(b, target, optimize, zbgfx_mod, gfx_mod, window_mod, bgfx_artifact, glfw_artifact, "material_golden", "src/material_golden.zig", false);
    const golden_step = b.step("material-golden", "Diff the material flash + palette_swap + dissolve + outline scene against the committed golden (#305)");
    golden_step.dependOn(&golden_check.step);

    const golden_bless_run = GoldenBuild.make(b, target, optimize, zbgfx_mod, gfx_mod, window_mod, bgfx_artifact, glfw_artifact, "material_golden", "src/material_golden.zig", true);
    const golden_bless_step = b.step("material-golden-bless", "Regenerate the material golden TGA (#305)");
    golden_bless_step.dependOn(&golden_bless_run.step);

    // ── Post-fx golden harness (labelle-gfx#305 P2 Slice B, RFC §2.4 / §6) ────
    // `zig build post-fx-golden`       — render the fixed scene, run a bloom→crt
    //     stack through applyPostPass (render-target ping-pong), and DIFF the
    //     composited primary against the committed golden TGA (CI gate).
    // `zig build post-fx-golden-bless` — regenerate + overwrite the golden.
    // Same surfaceless offscreen path as the material golden. See src/post_fx_golden.zig.
    const post_fx_golden_check = GoldenBuild.make(b, target, optimize, zbgfx_mod, gfx_mod, window_mod, bgfx_artifact, glfw_artifact, "post_fx_golden", "src/post_fx_golden.zig", false);
    const post_fx_golden_step = b.step("post-fx-golden", "Diff the bloom+crt post-fx stack against the committed golden (#305)");
    post_fx_golden_step.dependOn(&post_fx_golden_check.step);

    const post_fx_golden_bless_run = GoldenBuild.make(b, target, optimize, zbgfx_mod, gfx_mod, window_mod, bgfx_artifact, glfw_artifact, "post_fx_golden", "src/post_fx_golden.zig", true);
    const post_fx_golden_bless_step = b.step("post-fx-golden-bless", "Regenerate the post-fx golden TGA (#305)");
    post_fx_golden_bless_step.dependOn(&post_fx_golden_bless_run.step);

    // ── Post-fx INTEGRATION golden (gfx×bgfx, labelle-gfx#305 P2) ─────────────
    // Drives the REAL gfx `PostFxDriver` (its two-buffer ping-pong composition —
    // the exact logic the engine runs) over THIS bgfx backend, surfaceless. This
    // is the integration proof that the post_fx_golden harness (one target per
    // pass, bypassing the driver) could not give. Three variants:
    //   post-fx-integration-golden        — variant 2 (EVEN bloom→crt), the bug
    //       case; diffed against the reference `post_fx_bloom_crt.tga`.
    //   post-fx-integration-golden-single — variant 1 (odd, bloom only).
    //   post-fx-integration-golden-triple — variant 3 (odd, bloom→vignette→crt).
    // Desktop only (needs labelle-gfx + a GPU); skipped on Android.
    const IntegrationGolden = struct {
        fn make(
            bb: *std.Build,
            tgt: std.Build.ResolvedTarget,
            opt: std.lang.Optimize,
            zbgfx_m: *std.Build.Module,
            gfx_m: *std.Build.Module,
            gfx_lib_m: *std.Build.Module,
            window_m: *std.Build.Module,
            bgfx_a: *std.Build.Step.Compile,
            glfw_a: ?*std.Build.Step.Compile,
            variant: u8,
            bless: bool,
        ) *std.Build.Step.Run {
            const opts = bb.addOptions();
            opts.addOption(bool, "bless", bless);
            opts.addOption(u8, "variant", variant);
            const exe = bb.addExecutable(.{
                .name = bb.fmt("post_fx_integration_golden_v{d}{s}", .{ variant, if (bless) "_bless" else "" }),
                .root_module = bb.createModule(.{
                    .root_source_file = bb.path("src/post_fx_integration_golden.zig"),
                    .target = tgt,
                    .optimize = opt,
                    .link_libc = true,
                }),
            });
            exe.root_module.addImport("zbgfx", zbgfx_m);
            exe.root_module.addImport("gfx", gfx_m);
            exe.root_module.addImport("labelle-gfx", gfx_lib_m);
            exe.root_module.addImport("window", window_m);
            exe.root_module.addOptions("golden_options", opts);
            exe.root_module.linkLibrary(bgfx_a);
            if (glfw_a) |a| exe.root_module.linkLibrary(a);
            if (tgt.result.os.tag == .windows) {
                exe.root_module.linkSystemLibrary("gdi32", .{});
                exe.root_module.linkSystemLibrary("user32", .{});
            }
            return bb.addRunArtifact(exe);
        }
    };
    if (gfx_lib_mod) |gfx_lib_m| {
        const variants = [_]struct { v: u8, suffix: []const u8, desc: []const u8 }{
            .{ .v = 2, .suffix = "", .desc = "EVEN bloom→crt (the bug case) vs the reference golden" },
            .{ .v = 1, .suffix = "-single", .desc = "odd length-1 (bloom only) — no-regression" },
            .{ .v = 3, .suffix = "-triple", .desc = "odd length-3 (bloom→vignette→crt) — no-regression" },
            .{ .v = 4, .suffix = "-reset", .desc = "bloom→crt across a bgfx.reset — views re-bound (#125)" },
        };
        inline for (variants) |vv| {
            const check = IntegrationGolden.make(b, target, optimize, zbgfx_mod, gfx_mod, gfx_lib_m, window_mod, bgfx_artifact, glfw_artifact, vv.v, false);
            const check_step = b.step(b.fmt("post-fx-integration-golden{s}", .{vv.suffix}), b.fmt("Drive the REAL gfx PostFxDriver over bgfx: {s} (#305)", .{vv.desc}));
            check_step.dependOn(&check.step);

            const bless_run = IntegrationGolden.make(b, target, optimize, zbgfx_mod, gfx_mod, gfx_lib_m, window_mod, bgfx_artifact, glfw_artifact, vv.v, true);
            const bless_step = b.step(b.fmt("post-fx-integration-golden{s}-bless", .{vv.suffix}), b.fmt("Regenerate the integration golden: {s} (#305)", .{vv.desc}));
            bless_step.dependOn(&bless_run.step);
        }
    }

    // ── Unit tests for the platform-dispatch helper ─────────────────
    // Always build + run on the host — platform.zig is pure Zig with
    // no native deps, and pinning to the host keeps the tests
    // executable under `-Dtarget=...` cross-compilation of the rest
    // of the backend.
    const host_target = b.resolveTargetQuery(.{});
    const platform_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/platform.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    const test_step = b.step("test", "Run bgfx backend unit tests");
    const web_command_keys = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/web_command_keys.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    const web_command_keys_run = b.addRunArtifact(web_command_keys);
    test_step.dependOn(&web_command_keys_run.step);
    b.step("test-web-command-keys", "Test browser save/load shortcut routing").dependOn(&web_command_keys_run.step);
    const android_text_keys = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/android_text_keys.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(android_text_keys).step);

    const shader_material_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/shader_material_tests.zig"),
        .target = b.graph.host,
        .optimize = optimize,
        .imports = &.{.{ .name = "labelle-core", .module = core_mod }},
    }) });
    const shader_material_run = b.addRunArtifact(shader_material_tests);
    test_step.dependOn(&shader_material_run.step);
    // The material store does not need bgfx to compile. Type-check the same
    // tests on a 32-bit WASM target even when CI runs on a 64-bit host.
    // The WebGL example doesn't instantiate every material lifecycle path.
    const material_wasm_target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .wasi });
    const material_wasm_core = b.createModule(.{
        .root_source_file = core_mod.root_source_file,
        .target = material_wasm_target,
        .optimize = optimize,
    });
    const material_wasm_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/shader_material_tests.zig"),
        .target = material_wasm_target,
        .optimize = optimize,
        .imports = &.{.{ .name = "labelle-core", .module = material_wasm_core }},
    }) });
    test_step.dependOn(&material_wasm_tests.step);
    b.step("test-shader-material-wasm32", "Compile material lifecycle tests for 32-bit WASM").dependOn(&material_wasm_tests.step);

    b.step("test-shader-material", "Run generic shader material ownership, validation and lifecycle tests").dependOn(&shader_material_run.step);

    test_step.dependOn(&b.addRunArtifact(platform_tests).step);

    // ── Unit tests for the LABELLE_BGFX_RENDERER table + D4 verdict (#176) ──
    // `src/renderer_select.zig` references only zbgfx's `RendererType` enum
    // (a pure Zig binding module), so it EXECUTES on the host with no bgfx
    // library linked, like platform.zig.
    const renderer_select_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/renderer_select.zig"),
            .target = host_target,
            .optimize = optimize,
            .imports = &.{.{ .name = "zbgfx", .module = zbgfx_mod }},
        }),
    });
    const renderer_select_run = b.addRunArtifact(renderer_select_tests);
    test_step.dependOn(&renderer_select_run.step);
    b.step("test-renderer-select", "Test the LABELLE_BGFX_RENDERER table and init diagnostics (#176)").dependOn(&renderer_select_run.step);

    // ── Unit tests for the presented-frame counter (#182) ──
    // `src/frame_counter.zig` is pure Zig (an atomic `usize` counter + its C-ABI `u64` export
    // `labelle_bgfx_frames_presented`), so it executes on the host.
    const frame_counter_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/frame_counter.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    const frame_counter_run = b.addRunArtifact(frame_counter_tests);
    test_step.dependOn(&frame_counter_run.step);
    b.step("test-frame-counter", "Test the labelle_bgfx_frames_presented counter (#182)").dependOn(&frame_counter_run.step);

    // ── Unit tests for the socket-preview frame readback (#288) ──
    // `src/preview_readback.zig` is pure Zig (no bgfx import): the capture
    // conversion and the attach/frame/capture/publish state machine run on
    // the host against a fake `engine.Preview` vtable.
    const preview_readback_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/preview_readback.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    const preview_readback_run = b.addRunArtifact(preview_readback_tests);
    test_step.dependOn(&preview_readback_run.step);
    b.step("test-preview-readback", "Test the socket-preview frame readback (#288)").dependOn(&preview_readback_run.step);

    // ── Unit tests for browser touch-identifier keys (#187) ──
    // `src/touch_key.zig` is pure Zig; input.zig only reaches it on wasm, so
    // test it as its own root on the host rather than through input.zig.
    const touch_key_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/touch_key.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    const touch_key_run = b.addRunArtifact(touch_key_tests);
    test_step.dependOn(&touch_key_run.step);
    b.step("test-touch-key", "Test browser touch-identifier keys, incl. iOS negative ids (#187)").dependOn(&touch_key_run.step);

    // ── Unit tests for the touch pointer ImGui sees (#202) ──
    // `src/gui_pointer.zig` is pure Zig; input.zig reaches it on Android and
    // wasm only, so test it as its own root on the host.
    const gui_pointer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gui_pointer.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(gui_pointer_tests).step);

    // ── Unit tests for the Android touch feed (#145) ──
    // `src/android_touch.zig` is pure Zig: which motion actions reach the
    // touch state (hover does not) and which finger is the primary pointer
    // (by id). android_input_event.zig only builds for Android, so test the
    // logic as its own root on the host.
    const android_touch_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/android_touch.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    const android_touch_run = b.addRunArtifact(android_touch_tests);
    test_step.dependOn(&android_touch_run.step);
    b.step("test-android-touch", "Test the Android touch feed: hover ignored, primary pointer by id (#145)").dependOn(&android_touch_run.step);

    // ── Unit tests for the desktop pointer and button events (labelle-engine#938) ──
    // `src/desktop_pointer.zig` is pure Zig: which position is in effect (the
    // OS pointer, or one sent to the window as an event) and a frame's button
    // edges. input.zig's GLFW path needs a window, so test it as its own root.
    const desktop_pointer_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/desktop_pointer.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(desktop_pointer_tests).step);

    // ── Unit tests for the browser touch callbacks (#202) ──
    // `src/web_touch.zig` is the touch state machine input.zig's wasm-only
    // callbacks hand each event to, with ImGui passed in, so the callbacks'
    // logic runs on the host.
    const web_touch_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/web_touch.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(web_touch_tests).step);

    // ── Unit tests for the window-icon frame builder (labelle-cli#359) ──
    // `src/window_icon.zig` is pure Zig (size table + box downscale, no
    // zglfw/stb/bgfx), so it EXECUTES on the host like platform.zig. The
    // GLFW call + stb decode sit in window.zig and are covered by the
    // native `window_run` below (decode of the embedded PNG fixture).
    const window_icon_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/window_icon.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(window_icon_tests).step);

    const screenshot_path_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/screenshot_path.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(screenshot_path_tests).step);

    // Persistent shader cache behind bgfx's cache callbacks (labelle-bgfx#217).
    // Plain libc file I/O, no bgfx: it EXECUTES on the host against a temp dir.
    const shader_cache_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/shader_cache.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    const shader_cache_run = b.addRunArtifact(shader_cache_tests);
    test_step.dependOn(&shader_cache_run.step);
    b.step("test-shader-cache", "Run the persistent shader cache tests").dependOn(&shader_cache_run.step);

    // Per-material draw/pixel diagnostics, GPU stats for `--profile`, and
    // their device knobs (#217).
    const material_diag_step = b.step("test-material-diagnostics", "Run the material diagnostics tests");
    inline for (.{ "src/gfx/material_diagnostics.zig", "src/gfx/device_knobs.zig", "src/gfx/gpu_stats.zig" }) |path| {
        const t = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path(path),
                .target = b.graph.host,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const run = b.addRunArtifact(t);
        test_step.dependOn(&run.step);
        material_diag_step.dependOn(&run.step);
    }

    // Android activity-instance bgfx ownership (labelle-bgfx#143). Pure
    // bookkeeping the NativeActivity shell drives, so it EXECUTES on the host;
    // the shell itself only gets the Android compile-check below.
    const android_owner_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/android_bgfx_owner.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(android_owner_tests).step);

    // The Android launch-intent → env mapping (#139) moved to labelle-android
    // (#149); its allow-list / decision tests run in THAT package's suite.

    addHeapGuard(b, test_step, optimize);

    // ── Unit tests for the shipped build hook ───────────────────────
    // `backend.hook.zig` is std-only (it's the file the assembler stages
    // and `@import`s into a generated build.zig — see build.zig.zon's
    // `paths`), so its pure residual/decision helpers (Android arch/NDK
    // selection, the emcc arg set, and the `emToolPath` EMSDK-override
    // branch, #535) run RIGHT here on the host — otherwise those tests
    // ship dead, never executed by CI's `zig build test`.
    const hook_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("backend.hook.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(hook_tests).step);

    // The wasm emsdk-source decision (#159): external EMSDK vs the package.
    const emsdk_source_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("emsdk_source.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(emsdk_source_tests).step);

    // SDL2 resolution + the one-line missing-SDL2 message (cli#471 S2);
    // `sdl2-link-check` drives the real wiring (CI forces the missing case).
    const sdl2_link_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("sdl2_link.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(sdl2_link_tests).step);
    const sdl2_env_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("sdl2_env.zig"),
        .target = host_target,
        .optimize = optimize,
    }) });
    test_step.dependOn(&b.addRunArtifact(sdl2_env_tests).step);
    sdl2_link.addCheckStep(b, target, sdl_gp_mod != null, .{ .honor_env = honorSdl2Env(target.result) });

    // Run the gfx coordinate-math tests (#331). `gfx/state.zig` imports only
    // `types.zig` (pure), so it runs on the host independent of zbgfx — and
    // unlike the compile-only `gfx_tests` below, this EXECUTES the
    // screenToDesign/designToPhysical inverse + round-trip assertions.
    const state_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gfx/state.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(state_run).step);

    // Rotated-rectangle corner math (#98): pure, so it EXECUTES on the host
    // and pins the convention shared with labelle-core's outline fallback.
    const rotated_rect_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gfx/rotated_rect.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(rotated_rect_run).step);

    // Run the transient-buffer budgeting tests (labelle-assembler#648).
    // `gfx/transient_budget.zig` is std-only arithmetic (no zbgfx), so the
    // chunk planner EXECUTES on the host: whole-triangle chunking, the
    // exhaustion path, and the loop-termination invariant that keeps the
    // guarded submit paths in `programs.zig` from spinning on a starved ring.
    const transient_budget_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gfx/transient_budget.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(transient_budget_run).step);

    // Run the ASTC container-parsing tests (#341). `gfx/astc.zig` is pure byte
    // parsing with no zbgfx dependency, so it EXECUTES on the host (magic
    // detection, block/image dims, ceil-to-block payload sizing, truncation).
    const astc_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/gfx/astc.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(astc_run).step);

    // Run the font tests (TTF/OTF surface, labelle-gfx#258).
    //
    // These need their OWN artifact rather than riding on `gfx_run`
    // below: Zig collects tests from the ROOT source file of a test
    // module, so a `test` block written inside `src/gfx/font.zig` is
    // invisible to a test rooted at `src/gfx.zig` — the same trap the
    // sampler-filter test in gfx.zig documents (it lives there
    // specifically to be collected). Hence `src/font_tests.zig`, which
    // is the root of this artifact and holds the blocks themselves.
    //
    // It is rooted at `src/`, not at `src/gfx/`, on purpose: a module
    // rooted at `src/gfx/font.zig` puts the module path at `src/gfx/`,
    // and `gfx/programs.zig`'s `@import("../shaders.zig")` then reaches
    // outside it and fails to compile.
    //
    // The module mirrors `gfx_mod`'s wiring because font.zig pulls in
    // texture.zig (labelle-core + the `stb_c` bindings) and
    // programs.zig (zbgfx). Native-only, and linked against the bgfx
    // artifact, for the same reason as `gfx_run`: the tests drive pure
    // CPU code, but the module carries bgfx symbols that have to
    // resolve at link time.
    if (target.query.isNative()) {
        const font_test_mod = b.createModule(.{
            .root_source_file = b.path("src/font_tests.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        font_test_mod.addImport("zbgfx", zbgfx_mod);
        font_test_mod.addImport("labelle-core", core_mod);
        // gfx.zig's test probes analyse `video/player.zig`, whose GPU state
        // now carries the `labelle_android` colour matrix (#155).
        font_test_mod.addImport("labelle_android", labelle_android_mod);
        font_test_mod.addIncludePath(b.path("src"));
        addStbBindings(b, font_test_mod, target, optimize, &.{}, null);
        font_test_mod.addCSourceFile(.{ .file = b.path("src/stb_image_impl.c"), .flags = &.{} });
        font_test_mod.addCSourceFile(.{ .file = b.path("src/stb_truetype_impl.c"), .flags = &.{} });

        const font_run = b.addTest(.{ .root_module = font_test_mod });
        font_run.root_module.linkLibrary(bgfx_artifact);
        if (target.result.os.tag == .windows) {
            font_run.root_module.linkSystemLibrary("gdi32", .{});
            font_run.root_module.linkSystemLibrary("user32", .{});
        }
        test_step.dependOn(&b.addRunArtifact(font_run).step);
    }

    // The video colour-conversion (`yuv`) + plane-prep (`planes`) host tests
    // moved to the labelle-android package with the files (#149 phase 1d);
    // they run in that package's `zig build test`.

    // Browser video geometry (`video/web.zig`) plus the fit-rect math it shares
    // (`video/fit.zig`): pure Zig, host-run. The EM_JS externs are never
    // referenced by these tests, so nothing needs the browser to link.
    const web_video_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/video/web.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(web_video_run).step);

    // Desktop video decode (`video/desktop.zig`) — the ffmpeg-over-`popen`
    // decoder — needs its OWN host artifact (labelle-bgfx#102).
    //
    // It had none, and it is NOT reachable as a test from anywhere else:
    // `gfx.zig` re-exports it as
    //   `pub const DesktopVideoDecoder = if (is_wasm) struct {} else @import("video/desktop.zig")…`
    // and a comptime-gated re-export like that references a DECL, not the file
    // container — so Zig never collects the file's `test` blocks into
    // `gfx_run`. Proof the gap was real: making the one test in that file
    // return an error left `zig build test` green at exit 0. Same trap the
    // `font_tests.zig` comment above describes, hit from the other side.
    //
    // Host-only and libc-linked: the decoder is libc `popen`/`system`/`fread`
    // externs plus pure Zig; no zbgfx, no NDK, nothing to link from bgfx. The
    // test itself SKIPS (`error.SkipZigTest`) when no `ffmpeg` is on PATH — CI
    // installs one and asserts the run does not skip, so "green" cannot mean
    // "skipped everywhere".
    //
    // `desktop.zig` imports `labelle_android.video.{yuv,planes}` (#149 phase
    // 1d), so this host-pinned root needs a HOST-resolved instance of the
    // package (the main `labelle_android_mod` is resolved for the build
    // target; mixing them into one root would be two module instances).
    const labelle_android_host_dep = b.dependency("labelle_android", .{ .target = host_target, .optimize = optimize });
    const desktop_video_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/video/desktop.zig"),
            .target = host_target,
            .optimize = optimize,
            .link_libc = true,
        }),
    });
    desktop_video_run.root_module.addImport("labelle_android", labelle_android_host_dep.module("labelle_android"));
    const desktop_video_run_step = b.addRunArtifact(desktop_video_run);
    // The outcome depends on an input the build cache cannot see: whether an
    // `ffmpeg` is on PATH (the test skips itself without one). Zig 0.17 caches
    // a test run whose binary and arguments are unchanged, so without this a
    // second `zig build test-video-desktop` (CI runs it right after
    // `zig build test`) reports `run test cached` with no test count, and
    // would keep replaying a skip after ffmpeg is installed. Always re-run.
    desktop_video_run_step.has_side_effects = true;
    test_step.dependOn(&desktop_video_run_step.step);

    // GPU-YUV matrix selection (`video/yuv_uniform.zig`, labelle-bgfx#155):
    // pure ColorSpace → `fs_yuv` uniform math, host-run against the same
    // host-resolved `labelle_android` instance. Its own root because the
    // player/gfx re-exports never collect this file's tests.
    const yuv_uniform_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/video/yuv_uniform.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    yuv_uniform_run.root_module.addImport("labelle_android", labelle_android_host_dep.module("labelle_android"));
    test_step.dependOn(&b.addRunArtifact(yuv_uniform_run).step);

    // Mid-clip GPU-YUV → CPU path decision (`video/yuv_path.zig`,
    // labelle-bgfx#261): pure Zig, host-run. Its own root for the same reason.
    const yuv_path_run = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/video/yuv_path.zig"),
            .target = host_target,
            .optimize = optimize,
        }),
    });
    test_step.dependOn(&b.addRunArtifact(yuv_path_run).step);
    // Standalone step so CI can run JUST this and assert on its summary
    // (passed, not skipped) without reading the whole suite's totals.
    b.step(
        "test-video-desktop",
        "Run the desktop (ffmpeg) video decoder tests (labelle-bgfx#102)",
    ).dependOn(&desktop_video_run_step.step);

    // ── Compile-check window.zig (+ input.zig via its import) ───────
    // window.zig does the real comptime dispatch on builtin.target — both
    // the per-OS desktop branches and the Android `is_android` path — so
    // compiling it with `-Dtarget=<os>` is the only way to catch branches
    // that don't build for a given target. Forcing a test binary off
    // window_mod pulls the full module graph (zbgfx + input, plus zglfw on
    // desktop) into the build and errors on any per-target breakage. For
    // `-Dtarget=aarch64-linux-android` this is the vehicle that proves
    // window/input compile with NO zglfw in the graph.
    //
    // Depend on the *compile* step, not a run step — we want this to
    // work under cross-compilation (`-Dtarget=x86_64-windows-gnu`,
    // `-Dtarget=aarch64-linux-android`, etc.) where the host can't
    // execute the produced binary.
    const window_tests = b.addTest(.{ .root_module = window_mod });
    test_step.dependOn(&window_tests.step);
    // …and on a NATIVE build, actually RUN those tests (labelle-bgfx#61).
    //
    // Compile-checking alone shipped every `test` block in window.zig — and in
    // the files it imports, now including `bgfx_callback.zig` — as dead weight:
    // they type-checked and were never executed, so an assertion could be plain
    // wrong and nothing would say so.
    //
    // This is a SECOND artifact rather than a run step on `window_tests` above,
    // because executing means LINKING: the module carries no native artifacts of
    // its own, so bgfx/glfw (+ the gdi32/user32 that bgfx's GL code pulls on
    // Windows) have to be attached here exactly as the probes do. Keeping them
    // off `window_tests` leaves the cross-compilation contract above untouched —
    // a foreign target still only ever gets the link-free compile-check, which
    // is the whole point of that step for `-Dtarget=aarch64-linux-android`.
    //
    // None of these tests touch GLFW or a GPU; they drive pure policy helpers
    // and module globals. The linked libraries are a load-time requirement, not
    // a runtime one — the same shape as the golden harnesses CI already runs.
    if (target.query.isNative()) {
        const window_run = b.addTest(.{ .root_module = window_mod });
        window_run.root_module.linkLibrary(bgfx_artifact);
        if (glfw_artifact) |a| window_run.root_module.linkLibrary(a);
        if (target.result.os.tag == .windows) {
            window_run.root_module.linkSystemLibrary("gdi32", .{});
            window_run.root_module.linkSystemLibrary("user32", .{});
        }
        test_step.dependOn(&b.addRunArtifact(window_run).step);
    }

    // ── Compile-check gfx.zig for the build target ──────────────────
    // gfx.zig imports only zbgfx (no zglfw), so it already compiled for
    // Android in phase 1 implicitly — but nothing in the test graph
    // forced it. Add an explicit compile-check so `zig build test
    // -Dtarget=aarch64-linux-android` covers all three Android modules
    // (gfx/window/input) as required by phase 2.
    const gfx_tests = b.addTest(.{ .root_module = gfx_mod });
    test_step.dependOn(&gfx_tests.step);
    // And RUN it natively, for the same reason (and with the same link-only-when-
    // native shape) as `window_run` above: `gfx/render_target.zig`'s view-band
    // bookkeeping tests — the ids that must never collide, and #61's
    // backbuffer-substitute teardown guard — were compile-checked and never
    // executed. gfx pulls no zglfw, so only the bgfx artifact is needed to link.
    if (target.query.isNative()) {
        const gfx_run = b.addTest(.{ .root_module = gfx_mod });
        gfx_run.root_module.linkLibrary(bgfx_artifact);
        if (target.result.os.tag == .windows) {
            gfx_run.root_module.linkSystemLibrary("gdi32", .{});
            gfx_run.root_module.linkSystemLibrary("user32", .{});
        }
        test_step.dependOn(&b.addRunArtifact(gfx_run).step);
    }

    // ── Compile-check audio.zig for the build target (Android) ──────
    // On the host, the audio tests below RUN against the real miniaudio
    // device backend (pinned to `host_target`). That run-test can't cover
    // `-Dtarget=aarch64-linux-android`: the host can't execute a foreign
    // binary, and the device-less Android path selects a different
    // `device_backend`. So for Android we add an explicit compile-check
    // off `audio_mod` (the build-target module, no miniaudio wired) that
    // emits objects for aarch64-linux-android — proving the device-less
    // mixer (#306) compiles for the target the generated
    // `backend_bgfx_android` build will fetch. Depend on the *compile*
    // step, never a run step (same reasoning as window/input above).
    if (is_android) {
        const audio_android_tests = b.addTest(.{ .root_module = audio_mod });
        test_step.dependOn(&audio_android_tests.step);
    }

    // ── Android app-shell module (NativeActivity glue) ──────────────
    // Phase 3 (#302): the hand-rolled NativeActivity entry (bgfx has no
    // app shell of its own). Built ONLY for Android — it's the runtime
    // glue that drives the ANativeWindow surface (phases 1–2 plumbed) and
    // feeds touch into `input`. It compiles the NDK's
    // `android_native_app_glue.c` (which provides the app thread + looper
    // + `ANativeActivity_onCreate`) and exports our `android_main`.
    //
    // We build it as its OWN object compile-check rather than wiring it
    // into the gfx/window/input modules: the full `.so` link (EGL /
    // GLESv3 / libandroid / liblog) is phase 4 (#303), so here we only
    // prove the module + glue + touch wiring COMPILE for
    // aarch64-linux-android. The android libs the shell references
    // (`android`, `log`) are declared on the module so they're recorded
    // for the eventual link, but we depend on the *compile* step (object
    // emission), never a run/link step that would demand those libs be
    // present on the host.
    if (ndk != null) {
        const android_app_mod = b.addModule("android_app", .{
            .root_source_file = b.path("src/android_app.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        });
        // android_app drives window + input directly.
        android_app_mod.addImport("window", window_mod);
        android_app_mod.addImport("input", input_mod);
        android_app_mod.addImport("zbgfx", zbgfx_mod);
        // Intent extras → env, `isDebuggable`, window relayout (#149).
        android_app_mod.addImport("labelle_android", labelle_android_mod);
        // `core.android` input-event listeners (#293). The same `core_mod` as
        // `input`, which the generated Android build unifies the app's core
        // onto, so a plugin's listeners and this dispatch share one list.
        android_app_mod.addImport("labelle-core", core_mod);

        // Vendor the NDK's native_app_glue: its include dir (for
        // <android_native_app_glue.h>) and its single C TU. The glue needs
        // the Bionic headers (android/native_window.h, looper.h, input.h),
        // which the NDK sysroot supplies — apply the same sysroot wiring
        // bgfx/bx/bimg use. The glue dir is resolved from the SAME NDK the
        // sysroot came from (both go through the package's NDK root).
        _ = labelle_android.addAndroidSysroot(b, android_app_mod, target);
        const glue_dir = labelle_android.nativeAppGlueDir(b) orelse
            @panic("Could not find native_app_glue in the NDK (sources/android/native_app_glue).");
        android_app_mod.addIncludePath(b.graph.cwdRelativePath(glue_dir));
        android_app_mod.addCSourceFile(.{
            .file = b.graph.cwdRelativePath(b.pathJoin(&.{ glue_dir, "android_native_app_glue.c" })),
            .flags = &.{ "-std=c11", "-Wall" },
        });

        // The JNI helpers this shell used to compile here — the debuggable
        // query (labelle-assembler#737), the #127 window relayout and the
        // #139 intent-extras read — live in labelle-android now (#149), which
        // compiles them into `labelle_android_mod` against its own sysroot.

        // Declare the android libs the shell references for the eventual
        // (phase-4) link. These are recorded on the module's link inputs;
        // the compile-check below depends only on object emission, so a
        // missing lib on the host can't break the build here.
        android_app_mod.linkSystemLibrary("android", .{});
        android_app_mod.linkSystemLibrary("log", .{});

        // Compile-check: a test binary off the android_app module pulls
        // the full graph (android_app + native_app_glue C + window/input,
        // no zglfw) and emits objects for aarch64-linux-android. We depend
        // on the *compile* step (`&t.step`), NOT a run step — the host
        // can't execute an aarch64-linux-android binary, and we explicitly
        // avoid a link that would need EGL/GLESv3 (phase 4).
        const android_app_tests = b.addTest(.{ .root_module = android_app_mod });
        test_step.dependOn(&android_app_tests.step);

        // ── No `android-app` step here (REMOVED) ────────────────────────
        // There used to be a `zig build android-app` step that linked a
        // standalone `libgame.so` from `example/android_video.zig`. That file
        // was NEVER committed — `git log --all -- example/android_video.zig`
        // returns nothing — so the step could not build on any checkout since
        // the day it was written, and nothing in CI exercised it.
        //
        // It is not being repaired, because it should not exist: an Android app
        // in this toolkit is built by the labelle CLI, which drives the
        // assembler's generate → build → package flow over a `project.labelle`
        // (see `examples/bgfx-android`, which CI's `android-example` job DOES
        // cross-build). A backend repo carrying its own bespoke Android app
        // target duplicates that pipeline and drifts from it.
        //
        // What stays is the Android COMPILE-CHECK above (`android_app_tests`):
        // it proves this backend's Android module graph — shell +
        // native_app_glue + window/input — still compiles for
        // aarch64-linux-android on every `zig build test`, which is the part
        // that genuinely belongs to the backend. The link, package and deploy
        // belong to the CLI.
    }

    // ── Audio backend tests ─────────────────────────────────────────
    // Build + run the audio module's unit tests (spinlock, mixer, WAV
    // decode, unload ordering). These RUN (they exercise the spinlock /
    // mixer logic), so the test module is pinned to `host_target` rather
    // than the build's `-Dtarget` — otherwise `zig build test
    // -Dtarget=<foreign>` would try to execute a foreign binary and fail
    // (same reasoning as `platform_tests`). It carries the same miniaudio
    // C source + host system libs so it links the real device backend,
    // even though the tests never open a device.
    const audio_test_mod = b.createModule(.{
        .root_source_file = b.path("src/audio.zig"),
        .target = host_target,
        .optimize = optimize,
        .link_libc = true,
    });
    // Wire the shared mixer into the host test module too (resolved for the
    // host target so the run-test executes natively).
    const labelle_audio_host_dep = b.dependency("labelle_audio", .{ .target = host_target, .optimize = optimize });
    audio_test_mod.addImport("labelle-audio", labelle_audio_host_dep.module("labelle-audio"));
    audio_test_mod.addImport("labelle-audio-decode", labelle_audio_host_dep.module("labelle-audio-decode"));
    // No `labelle_android` import here: `audio.zig` names it only inside its
    // dead `is_android` comptime branch, which Sema never reaches on the host.
    wireMiniaudio(b, audio_test_mod, host_target, optimize);
    const audio_tests = b.addTest(.{ .root_module = audio_test_mod });
    const run_audio_tests = b.addRunArtifact(audio_tests);
    // `loadMusicAsset` reads `assets/<name>` relative to the working
    // directory, as a game does; run from the fixture root so the tests
    // exercise that real path (test/audio_fixtures/assets/music/*).
    run_audio_tests.setCwd(b.path("test/audio_fixtures"));
    test_step.dependOn(&run_audio_tests.step);
}

/// WASM (Emscripten / WebGL2) build — SHIPPED + browser-verified (bgfx-wasm
/// epic labelle-bgfx#8, released in 0.4.x).
///
/// Follows the standard labelle wasm pattern (labelle-wgpu uses it too):
///   * emsdk sysroot plumbed into the C compile so `stb_image_impl.c` finds
///     `<stdlib.h>`/`<stdio.h>` — Zig ships no libc headers for
///     wasm32-emscripten; they live in emsdk's sysroot. Taken from a valid `EMSDK` when one is set, else from the
///     `emsdk` Zig package (#159, emsdk_source.zig); override with
///     `-Demsdk_sysroot`.
///   * no zglfw and no sdl_gamepad (both desktop-only), matching the is_android
///     carve-outs in `build()`.
///
/// The load-bearing seam — resolving the zbgfx wasm/WebGL bgfx artifact + the
/// bgfx WebGL2 context init — is handled by the apotema/zbgfx fork: bgfx creates
/// its own WebGL2 context on `#canvas`, runs single-threaded, and drives the
/// frame from `emscripten_set_main_loop`. This branch builds the wasm/WebGL
/// zbgfx, compiles the Zig side to a static lib, and links it with the `emcc`
/// of the same emsdk the sysroot came from
/// into `zig-out/web/wasm_demo.{html,js,wasm}` (`zig build wasm-example`). The
/// assembler-generated app takes the same shape via templates/wasm.txt +
/// backend.hook.zig's emcc arm.
///
/// Known caveats (not build blockers): video traps on wasm (labelle-bgfx#13)
/// and the main-loop rAF integration (labelle-bgfx#14).
fn buildWasm(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    // ── emscripten sysroot + tools: external EMSDK, else the emsdk PACKAGE ──
    // bgfx/bx/bimg (C++) and stb_image (C) need emscripten's libc/libc++/EGL/GLES
    // headers, which the Zig toolchain does NOT ship for wasm32-emscripten. The
    // proven spike recipe threads a `-Demsdk_sysroot` path into zbgfx (which
    // `addSystemIncludePath`s it onto bx/bimg/bgfx) and reuses it for our own
    // stb C compile.
    //
    // Source (labelle-bgfx#159, see emsdk_source.zig):
    //   * `EMSDK` set and valid (has `upstream/emscripten/emcc` + `.emscripten`,
    //     as labelle-web 0.3's provider exports it): sysroot + emcc come from
    //     it, and the `emsdk` package is never fetched or run. Before #159 the
    //     package was activated anyway, a second ~1.5 GB download per runner.
    //     The sysroot is under `EM_CACHE` when that is set, and a cold one is
    //     filled at configure time (`embuilder build sysroot`, assembler#823).
    //   * otherwise: the `emsdk` Zig package, activated on first use by
    //     `emSdkSetupStep` (`emsdk install/activate latest`), with every C/C++
    //     compile depending on it so the sysroot is populated first.
    // `-Demsdk_sysroot` remains an explicit sysroot override for unusual setups.
    // `-Demsdk_expect=external|package` fails the build unless that source was
    // chosen, so CI can assert the mechanism, not just a green build.
    const emsdk_expect = b.option(
        emsdk_source.Expect,
        "emsdk_expect",
        "Fail unless the wasm build takes emscripten from this source (external = a valid EMSDK, package = the emsdk Zig package)",
    );
    const emsdk_sysroot_override = b.option(
        []const u8,
        "emsdk_sysroot",
        "Path to the emscripten sysroot 'include' dir for the wasm C/C++ compiles (defaults to EMSDK's, else the emsdk package's)",
    );
    const emcc_name = if (builtin.target.os.tag == .windows) "emcc.bat" else "emcc";

    const BuildFs = struct {
        b: *std.Build,
        pub fn exists(self: @This(), path: []const u8) bool {
            std.Io.Dir.cwd().access(self.b.graph.io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => return false,
                // Anything else (permissions, I/O) is not "missing": report it
                // rather than silently falling back to installing the package.
                else => std.debug.panic("emsdk: cannot check EMSDK path '{s}': {s}", .{ path, @errorName(err) }),
            };
            return true;
        }
    };
    // Which emsdk is used depends on the environment (EMSDK, EM_CACHE), on
    // files under it, and (cold cache) on running embuilder right here. None
    // of that is in the configure cache key, so `configureEnv` poisons the
    // cache and the wasm configure runs on every `zig build`, as on 0.16.
    const source = emsdk_source.resolve(b.allocator, configureEnv(b, "EMSDK"), .{
        .emcc_name = emcc_name,
        .em_cache = configureEnv(b, "EM_CACHE"),
    }, BuildFs{ .b = b });
    if (emsdk_source.mismatch(source, emsdk_expect)) |msg| std.debug.panic("emsdk: {s}", .{msg});

    // The default sysroot (LazyPath), the emcc to link with plus the EM_CONFIG
    // it must run under (the SAME emsdk's `.emscripten`, so an inherited
    // EM_CONFIG naming another SDK can't redirect its tool paths), and the
    // one-time setup step every C/C++ compile + the link wait on (null =
    // nothing to run).
    //
    // `emcc_exe` is a LazyPath handed to the Run step, which resolves it at
    // make time, and so is the sysroot (zbgfx's `emsdk_sysroot` is a LazyPath
    // option). Only `em_config` stays a string: it is an environment
    // variable's value, which cannot carry a LazyPath (see `depPathString`).
    var default_sysroot: std.Build.LazyPath = undefined;
    var emcc_exe: std.Build.LazyPath = undefined;
    var em_config: []const u8 = undefined;
    var emsdk_setup: ?*std.Build.Step.Run = null;
    // The emsdk package, only when it is the source (never fetched otherwise).
    var package_emsdk: ?*std.Build.Dependency = null;
    // The package path on the configure pass before it is fetched (see below).
    var emsdk_pending = false;
    emsdk: switch (source) {
        .external => |ext| {
            // With `-Demsdk_sysroot` the default sysroot dir is not needed, so
            // a cold one is left alone; otherwise fill it now (#823).
            if (emsdk_sysroot_override == null) emsdk_source.ensureSysroot(b, ext);
            default_sysroot = b.graph.cwdRelativePath(ext.sysroot);
            emcc_exe = b.graph.cwdRelativePath(emsdk_source.toolPath(b.allocator, ext.root, emcc_name) catch @panic("OOM"));
            em_config = b.pathJoin(&.{ ext.root, ".emscripten" });
        },
        .package => {
            // Lazy: only fetched when no valid EMSDK is set. On the first
            // configure it may be missing; the build runner then fetches it and
            // re-runs build(). That pass must still declare the backend's
            // modules and the `bgfx` artifact: a consumer's build() (the
            // generated game) runs on in the same pass and looks them up, and
            // a missing artifact panics before the runner gets to fetch.
            // Before labelle-assembler#823 the root's eager emsdk entry (same
            // hash) meant the package was always present here. So placeholder
            // paths, never used by any step, and only the example steps are
            // skipped below.
            const emsdk_dep = b.dependencyLazy("emsdk", .{}) catch {
                emsdk_pending = true;
                default_sysroot = b.path("emsdk-not-fetched-yet");
                emcc_exe = b.path("emsdk-not-fetched-yet");
                em_config = "";
                break :emsdk;
            };
            package_emsdk = emsdk_dep;
            // One-time emsdk setup (install + activate). A no-op (null) when the
            // `.emscripten` marker is already present (shared package cache
            // already activated).
            emsdk_setup = emSdkSetupStep(b, emsdk_dep);
            default_sysroot = emsdk_dep.path("upstream/emscripten/cache/sysroot/include");
            emcc_exe = emsdk_dep.path(b.fmt("upstream/emscripten/{s}", .{emcc_name}));
            em_config = depPathString(b, emsdk_dep, ".emscripten");
        },
    }

    // The sysroot for zbgfx's `.emsdk_sysroot` option and our own
    // `addSystemIncludePath`, unless `-Demsdk_sysroot` overrides it.
    const emsdk_sysroot_lp: std.Build.LazyPath = if (emsdk_sysroot_override) |p|
        b.graph.cwdRelativePath(p)
    else
        default_sysroot;

    // ── wasm/WebGL-capable zbgfx (apotema/zbgfx fork, #8) ────────────
    // Force `with_shaderc = false` (the host codegen tool can't build for wasm)
    // and thread the sysroot so bx/bimg/bgfx find emscripten's headers. The fork
    // also force-disables BGFX_CONFIG_MULTITHREADED for emscripten, so bgfx runs
    // single-threaded and `bgfx.frame` renders in-thread from the main-loop cb.
    const zbgfx_dep = b.dependency("zbgfx", .{
        .target = target,
        .optimize = optimize,
        .with_shaderc = false,
        .emsdk_sysroot = emsdk_sysroot_lp,
    });
    const zbgfx_mod = zbgfx_dep.module("zbgfx");
    const bgfx_artifact = zbgfx_dep.artifact("bgfx");

    // Ensure the emsdk sysroot is populated before bx/bimg/bgfx compile. Walk
    // bgfx's transitive compile deps (bgfx + bx + bimg) so every C/C++ TU that
    // consumes the `-isystem .../sysroot/include` waits on the setup step. On
    // the old Homebrew path this ordering was implicit (brew pre-populated the
    // sysroot); the package path needs explicit population.
    if (emsdk_setup) |setup| {
        bgfx_artifact.step.dependOn(&setup.step);
        for (bgfx_artifact.getCompileDependencies(false)) |dep| {
            if (dep.kind == .lib) dep.step.dependOn(&setup.step);
        }
    }

    // labelle-core — comptime contract conformance for gfx/window/input (same as
    // desktop/android). No core type crosses the engine seam through these
    // modules, so the backend's own pin resolves it.
    const core_dep = b.dependency("labelle_core", .{ .target = target, .optimize = optimize });
    const core_mod = if (b.option([]const u8, "core-source", "Path to labelle-core src/root.zig for unreleased contract integration")) |path|
        b.createModule(.{ .root_source_file = b.graph.cwdRelativePath(path), .target = target, .optimize = optimize })
    else
        core_dep.module("labelle-core");

    // ── Gfx backend module ──────────────────────────────────────────
    // `link_libc = true` for stb_image (malloc/free/memcpy) + gfx/texture.zig's
    // libc file loader. The emscripten sysroot MUST be attached BEFORE
    // `addCSourceFile` so the C TU finds <stdlib.h>/<stdio.h> (setting it
    // after made emcc bail with 'stdio.h' not found).
    const gfx_mod = b.addModule("gfx", .{
        .root_source_file = b.path("src/gfx.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    gfx_mod.addImport("zbgfx", zbgfx_mod);
    gfx_mod.addImport("labelle-core", core_mod);
    // labelle-android (#149 phase 1d): gfx.zig's video aliases are `struct {}`
    // on wasm, so the import is never analyzed here — wired anyway so the
    // module graph is uniform with the desktop/Android `build()` above.
    const android_dep = b.dependency("labelle_android", .{ .target = target, .optimize = optimize });
    gfx_mod.addImport("labelle_android", android_dep.module("labelle_android"));
    gfx_mod.addIncludePath(b.path("src"));
    // Package (or overridden) emscripten sysroot for stb_image's `<stdlib.h>` etc.
    gfx_mod.addSystemIncludePath(emsdk_sysroot_lp);
    // `stb_c` for gfx/texture.zig, translated against the same sysroot (and
    // after the emsdk setup that fills it).
    const emsdk_setup_step: ?*std.Build.Step = if (emsdk_setup) |setup| &setup.step else null;
    const sysroot_includes = b.graph.arena.dupe(std.Build.LazyPath, &.{emsdk_sysroot_lp}) catch @panic("OOM");
    addStbBindings(b, gfx_mod, target, optimize, sysroot_includes, emsdk_setup_step);
    gfx_mod.addCSourceFile(.{ .file = b.path("src/stb_image_impl.c"), .flags = &.{} });
    // stb_truetype baker, same as the desktop/Android graph above — the
    // wasm build needs it too, since `gfx/font.zig` is part of gfx_mod on
    // every target.
    gfx_mod.addCSourceFile(.{ .file = b.path("src/stb_truetype_impl.c"), .flags = &.{} });
    // Browser video (`video/web_backend.zig`): the EM_JS half that drives a
    // muted `<video>` element. wasm-only; emcc links the JS bodies at the end.
    gfx_mod.addCSourceFile(.{ .file = b.path("src/video/web_video.c"), .flags = &.{} });
    // Browser fullscreen (`window.zig` wasm `setFullscreen`/`isFullscreen`,
    // labelle-bgfx#99): the EM_JS half driving the DOM Fullscreen API.
    gfx_mod.addCSourceFile(.{ .file = b.path("src/web_fullscreen.c"), .flags = &.{} });
    gfx_mod.addCSourceFile(.{ .file = b.path("src/web_cursor.c"), .flags = &.{} });
    if (b.dependencyLazy("labelle_web", .{ .target = target, .optimize = optimize })) |web_storage| {
        gfx_mod.addImport("persistent_storage", web_storage.module("storage"));
        gfx_mod.addCSourceFile(.{ .file = web_storage.path("src/web_storage.c"), .flags = &.{} });
    } else |_| {}

    // ── Input backend module ────────────────────────────────────────
    // No zglfw / no sdl_gamepad (both desktop-only) — src/input.zig comptime-gates
    // every zglfw reference behind `no_glfw` (Android OR wasm) and stubs the
    // getters, so the wasm example needs no input wiring. `android_gamepad` is
    // imported on every target (its Android symbols are internally gated).
    // The manifest forwards `gui_enabled` on EVERY platform (base dep_option), so
    // the assembler-generated build.zig passes `-Dgui_enabled` even on wasm.
    // Declare it (defaults false) so the option resolves; forward it into the
    // input module's imgui-bridge gate exactly as desktop/android do. gamepad_*
    // stays desktop-only (no browser gamepad wiring yet). Note: imgui-on-wasm is
    // not wired yet — this accepts + threads the option so the graph builds with
    // gui_enabled=false; gui_enabled=true needs a follow-up imgui-on-emcc bridge.
    const gui_enabled = b.option(bool, "gui_enabled", "Forward mouse/touch input to the imgui bridge (default false)") orelse false;

    const input_opts = b.addOptions();
    input_opts.addOption(bool, "gamepad_enabled", false);
    input_opts.addOption(bool, "gamepad_hidapi", false);
    input_opts.addOption(bool, "gui_enabled", gui_enabled);
    const input_mod = b.addModule("input", .{
        .root_source_file = b.path("src/input.zig"),
        .target = target,
        .optimize = optimize,
    });
    // One instance, shared with `window_mod` below (see the desktop/android
    // path for why a second `createModule()` fails).
    const input_opts_mod = input_opts.createModule();
    input_mod.addImport("build_options", input_opts_mod);
    input_mod.addImport("labelle-core", core_mod);
    const android_gp_dep = b.dependency("labelle_android_gamepad", .{ .target = target, .optimize = optimize });
    input_mod.addImport("android_gamepad", android_gp_dep.module("android_gamepad"));

    // ── Audio backend module (Web Audio on wasm) ────────────────────────
    // The manifest lists `audio` as a base module on EVERY platform, so the
    // assembler-generated build.zig does `backend_dep.module("audio")`. Create
    // it here (mirroring desktop/android). `src/audio.zig` drives the same
    // miniaudio device as desktop (`audio_device.zig`); miniaudio is compiled
    // with ONLY its Web Audio backend (a ScriptProcessorNode, so no
    // AudioWorklet, SharedArrayBuffer or COOP/COEP headers), and `web_audio.c`
    // fetches + decodes music assets in the browser. The same macros go to
    // the `miniaudio_c` bindings, so they describe what miniaudio.c is built with.
    const labelle_audio_dep = b.dependency("labelle_audio", .{ .target = target, .optimize = optimize });
    const audio_mod = b.addModule("audio", .{
        .root_source_file = b.path("src/audio.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    audio_mod.addImport("labelle-audio", labelle_audio_dep.module("labelle-audio"));
    // Sysroot before the C sources, as for gfx_mod above.
    audio_mod.addSystemIncludePath(emsdk_sysroot_lp);
    audio_mod.addIncludePath(b.path("libs/miniaudio"));
    audio_mod.addCMacro("MA_ENABLE_ONLY_SPECIFIC_BACKENDS", "1");
    audio_mod.addCMacro("MA_ENABLE_WEBAUDIO", "1");
    addMiniaudioBindings(b, audio_mod, target, optimize, sysroot_includes, &.{
        "MA_ENABLE_ONLY_SPECIFIC_BACKENDS",
        "MA_ENABLE_WEBAUDIO",
    }, emsdk_setup_step);
    // gnu99, not desktop's c99: miniaudio's Web Audio backend uses EM_ASM,
    // which emscripten refuses in strict -std=c* modes. No UBSan: zig adds it
    // to C in Debug, and emcc's link has no zig UBSan runtime to resolve
    // `__ubsan_handle_*` against.
    audio_mod.addCSourceFile(.{ .file = b.path("libs/miniaudio/miniaudio.c"), .flags = &.{ "-std=gnu99", "-fno-sanitize=undefined" } });
    audio_mod.addCSourceFile(.{ .file = b.path("src/web_audio.c"), .flags = &.{"-fno-sanitize=undefined"} });

    // ── Window backend module ───────────────────────────────────────
    // No zglfw; src/window.zig comptime-selects `initWindowWasm`, which hands
    // bgfx the `#canvas` selector via `PlatformData.nwh`.
    const window_mod = b.addModule("window", .{
        .root_source_file = b.path("src/window.zig"),
        .target = target,
        .optimize = optimize,
    });
    window_mod.addImport("zbgfx", zbgfx_mod);
    window_mod.addImport("input", input_mod);
    window_mod.addImport("labelle-core", core_mod);
    window_mod.addImport("gfx", gfx_mod);
    // `gui_enabled` for window.zig's imgui device-loss gate. Always false in
    // practice here (imgui-on-wasm isn't wired yet), so the call is
    // comptime-eliminated — but the option must resolve for the graph to build.
    window_mod.addImport("build_options", input_opts_mod);

    // Re-export the bgfx artifact (parity with the desktop/android installs).
    // Before the early return below: consumers look it up on every pass.
    b.installArtifact(bgfx_artifact);

    // The emsdk package is still being fetched: the backend's modules and the
    // `bgfx` artifact are declared (above), the emcc examples need the package's
    // emcc and come on the re-run.
    // emcc link optimization (#208): `-Dwasm_link_opt` / LABELLE_WASM_LINK_OPT
    // override only the `-O` level; unset keeps the -Doptimize mapping. Both
    // example links (this one and `wasm-example-hook`) use the same level.
    // Declared before the early return below, so the option is known on the
    // pass that fetches the emsdk package too (labelle-assembler#823).
    const link_opt = build_hook.resolveWasmLinkOpt(b);

    if (emsdk_pending) return;

    // ── Self-contained wasm/WebGL example → static lib → emcc link ───
    // Built directly by the backend (no assembler/engine) so the whole wasm
    // build+link chain is verifiable in-repo (`zig build wasm-example`). The
    // assembler-generated app takes the same shape via templates/wasm.txt +
    // backend.hook.zig's emcc arm.
    const example_mod = b.createModule(.{
        .root_source_file = b.path("example/wasm_demo.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    example_mod.addImport("window", window_mod);
    example_mod.addImport("backend_gfx", gfx_mod);
    example_mod.addImport("backend_input", input_mod);
    example_mod.addImport("backend_audio", audio_mod);

    // Compile the Zig side to a static lib; emcc links it + the bgfx C++ archive
    // into the final .wasm/.js/.html.
    const example_lib = b.addLibrary(.{
        .name = "wasm_demo",
        .linkage = .static,
        .root_module = example_mod,
    });
    // gfx_mod's stb_image C TU is compiled into this artifact and consumes the
    // emsdk sysroot include path — wait on the setup step so the sysroot is
    // populated first.
    if (emsdk_setup) |setup| example_lib.step.dependOn(&setup.step);

    // emcc link step. Use the emcc from the SAME emsdk whose sysroot the C/C++
    // TUs above include (external EMSDK or the package, `emcc_exe` above), so
    // the example links on any host with no risk of a PATH `emcc` mismatching
    // the sysroot. bgfx creates its own WebGL2 context on `#canvas`, so there
    // is NO GLFW emulation and NO asyncify; the frame is driven by
    // emscripten_set_main_loop.
    const emcc = std.Build.Step.Run.create(b, "emcc");
    emcc.addFileArg2(emcc_exe, .{});
    build_hook.pinEmConfig(emcc, em_config);
    build_hook.quietEmccStderr(emcc);
    if (emsdk_setup) |setup| emcc.step.dependOn(&setup.step);
    const opt_flag = build_hook.emccOptArg(optimize, link_opt);
    if (optimize == .debug) {
        // bx's Debug memory tracking takes return addresses (#267).
        emcc.addArgs(&.{ opt_flag, "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1", "-sASSERTIONS=1", build_hook.wasm_debug_offset_converter_arg });
    } else if (optimize == .safe) {
        emcc.addArgs(&.{ opt_flag, "-sASSERTIONS=1" });
    } else {
        emcc.addArgs(&.{ opt_flag, "-sASSERTIONS=0" });
    }
    emcc.addArgs(&.{
        "-sMIN_WEBGL_VERSION=2",
        "-sMAX_WEBGL_VERSION=2",
        // bgfx loads GL entry points via emscripten_webgl_get_proc_address; recent
        // emscripten gates that helper behind this flag (else it's a link error).
        "-sGL_ENABLE_GET_PROC_ADDRESS=1",
        "-sALLOW_MEMORY_GROWTH=1",
        "-sSTACK_SIZE=524288",
    });
    // Same flag as the hook's link (#130): this renderer follows canvas resizes.
    build_hook.addCanvasResizablePreJs(b, emcc);
    // A page that acts on that flag (#247): emcc's stock shell keeps a fixed
    // 1024x768 buffer; this one fits it to the viewport like labelle-web's.
    emcc.addArg("--shell-file");
    emcc.addFileArg2(b.path("example/wasm_shell.html"), .{});
    emcc.addArtifactArg2(example_lib, .{});
    // zbgfx builds THREE static libs — bgfx, bx, bimg — where bx/bimg are linked
    // into bgfx as `other_step` link objects. `addArtifactArg(bgfx)` alone only
    // hands emcc `libbgfx.a`, leaving bx/bimg's symbols undefined at link. Walk
    // bgfx's transitive compile dependencies and hand emcc every static lib
    // (bgfx + bx + bimg). The set
    // includes bgfx itself, so we don't add it separately.
    for (bgfx_artifact.getCompileDependencies(false)) |dep| {
        if (dep.kind == .lib) emcc.addArtifactArg2(dep, .{});
    }
    emcc.addArg("-o");
    const html = emcc.addOutputFileArg2("wasm_demo.html", .{});

    // emcc emits wasm_demo.{html,js,wasm} into html's dir → install to web/.
    const install_web = b.addInstallDirectory(.{
        .source_dir = html.dirname(),
        .install_dir = .prefix,
        .install_subdir = "web",
        .exclude_extensions = &.{build_hook.emcc_stderr_basename},
    });
    const install_demo_music = b.addInstallFile(b.path("example/assets/music/demo.mp3"), "web/assets/music/demo.mp3");
    install_web.step.dependOn(&install_demo_music.step);
    b.getInstallStep().dependOn(&install_web.step);

    const wasm_step = b.step("wasm-example", "Build the bgfx WebGL/wasm smoke example (emcc → zig-out/web/wasm_demo.html)");
    wasm_step.dependOn(&install_web.step);

    // The same example, linked by `backend.hook.zig`'s `emLinkStep` (the code a
    // generated game's `post_wire` runs) instead of the emcc step above. Lets CI
    // assert the hook's own emsdk handling: the EM_CONFIG pin (#161) and, on
    // the dependency fallback, its activate step (#163). Installs to the same
    // `web/` dir as `wasm_demo_hook.{html,js,wasm}`.
    //
    // The hook links `lib_main`'s transitive libs, the way a game's lib_main
    // reaches bgfx through the assembler's `linkLibrary(bgfx)`. `example_lib`
    // doesn't link bgfx (the emcc step above adds bgfx's libs itself), so the
    // hook gets its own lib (and module, so `example_lib` stays as it was) that does.
    const hook_example_mod = b.createModule(.{
        .root_source_file = b.path("example/wasm_demo.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    hook_example_mod.addImport("window", window_mod);
    hook_example_mod.addImport("backend_gfx", gfx_mod);
    hook_example_mod.addImport("backend_input", input_mod);
    hook_example_mod.addImport("backend_audio", audio_mod);
    const hook_example_lib = b.addLibrary(.{
        .name = "wasm_demo_hook",
        .linkage = .static,
        .root_module = hook_example_mod,
    });
    if (emsdk_setup) |setup| hook_example_lib.step.dependOn(&setup.step);
    hook_example_lib.root_module.linkLibrary(bgfx_artifact);
    const hook_install = build_hook.emLinkStep(b, .{
        .optimize = optimize,
        .lib_main = hook_example_lib,
        .lib_backend = bgfx_artifact,
        // Null on the external path: the package is not fetched there.
        .emsdk = package_emsdk,
        // The hook applies the same EMSDK test as emsdk_source.resolve above
        // (emcc + .emscripten), so it never picks a different emsdk than the C
        // compiles (and never falls back to a package that wasn't fetched).
        .link_opt = link_opt,
    });
    const wasm_hook_step = b.step("wasm-example-hook", "Build the wasm example, linked by backend.hook.zig's emLinkStep (same code as a generated game)");
    wasm_hook_step.dependOn(&hook_install.step);
    wasm_hook_step.dependOn(&install_demo_music.step);

    // A `test` step is expected by CI even on wasm; wire a no-op so `zig build
    // test -Dtarget=wasm32-emscripten` succeeds (the real unit tests run on the
    // host target in the desktop/android graph).
    // The heap guard is the one host test that also runs here: it exists
    // for the wasm build (page_allocator corrupts emscripten's heap).
    const test_step = b.step("test", "(wasm target: unit tests run on the host graph; the heap guard runs here too)");
    addHeapGuard(b, test_step, optimize);
}

/// Guard: no direct page_allocator in production code. On wasm it corrupts
/// emscripten's malloc heap (see src/gfx/heap.zig). The test walks src/, so
/// it always runs on the HOST, from the repo root, in both build graphs.
fn addHeapGuard(b: *std.Build, test_step: *std.Build.Step, optimize: std.lang.Optimize) void {
    const heap_guard_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/heap_guard_test.zig"),
            .target = b.graph.host,
            .optimize = optimize,
        }),
    });
    const heap_guard_run = b.addRunArtifact(heap_guard_tests);
    heap_guard_run.setCwd(b.path("."));
    test_step.dependOn(&heap_guard_run.step);
}

/// Attach miniaudio's implementation TU + include path, and link the
/// per-OS system libraries its native backends need, to `mod`. Gated on
/// `os_tag` so the backend still builds for Linux / Windows (and
/// cross-compiles) instead of hard-linking macOS-only frameworks.
fn wireMiniaudio(b: *std.Build, mod: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize) void {
    const os_tag = target.result.os.tag;
    mod.addIncludePath(b.path("libs/miniaudio"));
    addMiniaudioBindings(b, mod, target, optimize, &.{}, &.{}, null);
    mod.addCSourceFile(.{
        .file = b.path("libs/miniaudio/miniaudio.c"),
        .flags = &.{"-std=c99"},
    });
    switch (os_tag) {
        .macos => {
            mod.linkFramework("CoreAudio", .{});
            mod.linkFramework("AudioToolbox", .{});
            mod.linkFramework("CoreFoundation", .{});
        },
        .linux => {
            // miniaudio dlopen()s the ALSA/PulseAudio shared libs at
            // runtime, so only libdl/pthread/m are needed at link time.
            mod.linkSystemLibrary("dl", .{});
            mod.linkSystemLibrary("pthread", .{});
            mod.linkSystemLibrary("m", .{});
        },
        .windows => {
            // WASAPI/DirectSound are reached via Ole32 + the standard
            // Win32 libs; miniaudio loads the rest at runtime.
            mod.linkSystemLibrary("ole32", .{});
            mod.linkSystemLibrary("user32", .{});
        },
        else => {},
    }
}

// ── emsdk one-time setup (ported from sokol-zig) ───────────────────────
//
// Follows sokol-zig's private `emSdkSetupStep` / `createEmsdkStep` helpers
// (ported to Zig 0.17's lazy paths) so the wasm build can populate + activate the
// emsdk sysroot from the `emsdk` PACKAGE without a pre-installed local
// emscripten. Mirrors the labelle-imgui bgfx bridge (`bridges/bgfx/build.zig`).
// Uses the same `.emscripten` marker-file gate as the other backends/bridges,
// so it shares the emsdk package cache without stepping on them.

fn createEmsdkStep(b: *std.Build, emsdk: *std.Build.Dependency) *std.Build.Step.Run {
    // The script is a LazyPath argument, resolved at make time (Zig 0.17 has
    // no configure-time `getPath`). Absolute, as before: emsdk locates its own
    // install from the path it was started with.
    const step = std.Build.Step.Run.create(b, "emsdk");
    if (builtin.target.os.tag == .windows) {
        step.addFileArg2(emsdk.path("emsdk.bat"), .{ .make_absolute = true });
    } else {
        step.addArg("bash");
        step.addFileArg2(emsdk.path("emsdk"), .{ .make_absolute = true });
    }
    return step;
}

/// One-time setup of the Emscripten SDK (runs `emsdk install + activate`).
/// If the SDK had to be set up, a run step is returned that should be added
/// as a dependency of anything needing the sysroot; if the emsdk was already
/// set up (`.emscripten` marker present), null is returned.
///
/// The marker is probed at configure time through the package's root
/// directory. It may not exist, so it cannot be declared with
/// `b.dependOnFileMetadata` (a missing file fails the configure); the wasm
/// configure is already uncached (`configureEnv`), which keeps this probe
/// fresh.
fn emSdkSetupStep(b: *std.Build, emsdk: *std.Build.Dependency) ?*std.Build.Step.Run {
    b.graph.poisonCache();
    const dot_emsc_exists = if (emsdk.builder.root.access(b.graph.io, ".emscripten", .{})) |_| true else |_| false;
    if (!dot_emsc_exists) {
        const emsdk_install = createEmsdkStep(b, emsdk);
        emsdk_install.addArgs(&.{ "install", "latest" });
        // Named so `--summary all` shows it: CI greps for these names to
        // assert a build with a valid EMSDK never ran them (#159).
        emsdk_install.setName("emsdk install latest (zig-pkg emsdk)");
        const emsdk_activate = createEmsdkStep(b, emsdk);
        emsdk_activate.addArgs(&.{ "activate", "latest" });
        emsdk_activate.setName("emsdk activate latest (zig-pkg emsdk)");
        emsdk_activate.step.dependOn(&emsdk_install.step);
        return emsdk_activate;
    } else {
        return null;
    }
}
