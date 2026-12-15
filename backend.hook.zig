//! bgfx backend build hook (manifest-v2, epic #453 item 3) — the DEDICATED hook
//! file the v2 manifest points at via `.build_hook = "backend.hook.zig"`
//! (design §3/§4). It is NOT bgfx's own `build.zig`: that file carries top-level
//! package-local imports (zbgfx/zglfw and the NDK-wiring helpers) resolvable only
//! inside the labelle_bgfx package build context — absent from the generated ROOT
//! package the assembler imports the hook into. So the hook makes NO package-local
//! import assumptions: it may `@import("std")` (and `@import("builtin")` for the
//! host tag) and take everything else through the hook context.
//!
//! ## Scope — bgfx is DESKTOP + ANDROID + WASM; ANDROID + WASM are hook-bearing
//!
//! DESKTOP has no residual: it is fully declarative (the `bgfx` + `glfw` artifacts
//! are linked by the assembler from the manifest) and `.target = .native` resolves
//! without a hook, so the assembler never invokes this hook on a desktop build.
//! bgfx ships NO ios template, so this hook has NO ios arm.
//!
//! WASM (bgfx-wasm epic labelle-bgfx#8). Its target is the STATIC `.triple`
//! "wasm32-emscripten" (resolved directly in the generated build.zig), so there
//! is NO `resolve_target`. Its `post_wire` .wasm arm supplies the Emscripten
//! `emcc` link step, reconstructed here from ONLY `std.Build` + the emsdk
//! dependency (`b.dependencyLazy("emsdk", .{})`, only without a valid EMSDK —
//! assembler#823). bgfx creates its own
//! WebGL2 context on the emscripten canvas (the canvas selector is handed to bgfx
//! via `PlatformData.nwh` in src/window.zig), so — unlike raylib — there is no
//! GLFW emulation and no asyncify; the flag set is WebGL2 + the GL proc-address
//! helper + memory-growth/stack. The wasm bgfx artifact is the same
//! `zbgfx.artifact("bgfx")` (the apotema/zbgfx fork compiles it for
//! wasm32-emscripten when handed `-Demsdk_sysroot`), and emcc is given bgfx's full
//! transitive lib set (bgfx + bx + bimg).
//!
//! emsdk contract (labelle-bgfx#161/#163): a valid, activated `EMSDK` wins and
//! the emsdk dependency is never activated or installed. On the dependency
//! fallback, INSTALLING the toolchain is the generated build.zig's job (the
//! `ensureEmsdkActivated` preflight, labelle-assembler#492, stops the configure
//! with the exact command); this hook only ACTIVATES an installed-but-inactive
//! dependency before emcc runs (`needsDepActivation`). Either way emcc runs
//! with `EM_CONFIG` pinned to the chosen emsdk's `.emscripten`.
//!
//! ANDROID exercises BOTH hook phases:
//!
//!   * `resolve_target` — runs BEFORE any `b.dependency` and produces the android
//!     `ResolvedTarget` from `-Demulator`/`-Dandroid_arch` + host arch,
//!     reproducing the enum path's `header_android` target-resolution block. Names
//!     no backend, so it matches sokol's android resolver exactly (design §4 — the
//!     resolution logic is backend-agnostic).
//!   * `post_wire` — runs AFTER the generic module/artifact/system-lib wiring and
//!     supplies the bgfx-Android NDK residual (design §2 residual (a), the
//!     "non-declarative NDK ordering" the v1 manifest flagged): NDK sysroot
//!     detection + `addLibraryPath(usr/lib/<triple>/<api>)` on the `.so` root +
//!     `libc.txt` generation. Unlike sokol, the bgfx C++ TUs (bgfx/bx/bimg) are
//!     NDK-sysroot-wired by the backend's OWN build.zig, so this hook does NOT
//!     `addSystemIncludePath` on the `bgfx` artifact — the residual is only the
//!     .so's per-API library path + libc.txt. The generic parts —
//!     `linkLibrary(bgfx)`, `linkSystemLibrary(...)`, `link_libc`, root-module
//!     `.pic` — are emitted declaratively by the assembler from the manifest, NOT
//!     here.
//!
//!     NDK DETECTION IS DUPLICATED HERE ON PURPOSE (labelle-bgfx#149 phase 1e).
//!     bgfx's `build.zig` takes `resolveNdk` / `addAndroidSysroot` from the
//!     `labelle_android` package; this hook keeps its own
//!     `getAndroidNdkSysroot` / `selectGreatestValidNdk` / `libcTxt` because it
//!     is std-only BY CONTRACT (see the first paragraph: the assembler imports
//!     it into the generated root package, where no `labelle_android` module is
//!     resolvable). Both copies apply the same selection rule — `ANDROID_NDK_HOME`,
//!     else the greatest `ANDROID_HOME/ndk/<version>` that HAS a sysroot — so the
//!     .so link and the C compile agree on the NDK. The copy leaves with
//!     labelle-cli#406, when APK packaging (and with it this residual) moves into
//!     labelle-android.
//!
//! The generated v2 android build.zig `@import`s this file (as a sibling
//! `backend_build_hook.zig`) and calls both phases; that import is the design's
//! "assembler imports the hook into the generated root package" (§3). `generate`
//! auto-detects the sibling `backend.manifest.v2.zon` and stages this hook (the
//! manifest-v2 Phase A cutover, #472 P2).

const std = @import("std");
const builtin = @import("builtin");

/// Versioned with the hook ABI (design §4). Asserted `== HOOK_ABI_VERSION` by the
/// assembler before the hook is ever called; matches `manifest_v2.HOOK_ABI_VERSION`.
pub const HOOK_ABI_VERSION: u8 = 2;

/// The platform tag the hook branches on. Mirrors `config.Platform` structurally so
/// the hook needs no assembler import. bgfx supports desktop + android + wasm
/// (labelle-bgfx#8, shipped in 0.4.x); the ios variant exists for `HookContext`
/// shape-compatibility with `manifest_v2` and is never reached (bgfx declares no
/// ios platform entry).
pub const Platform = enum { desktop, ios, android, wasm };

/// Error surface for the pure decision helpers (so they stay unit-testable without a
/// live `*std.Build` and without an uncatchable `@panic`). The `resolve_target` /
/// `post_wire` entry points turn these into a `@panic` at the call site — a
/// misconfiguration is a hard build error, not a recoverable one — but the
/// underlying logic is exercised through the error return in tests.
pub const HookError = error{
    /// `-Dandroid_arch=<v>` was neither arm64/aarch64 nor x86_64/x64.
    InvalidAndroidArch,
    /// `ctx.android_target_sdk` was null on an Android build. The assembler MUST
    /// populate it (from `cfg.android.target_sdk_version`, always a concrete value)
    /// — a null is an assembler bug, and a silent `orelse 34` would emit a wrong
    /// `usr/lib/<triple>/34` path while appearing to honor the user's
    /// `target_sdk_version` (design §4 review-correction #6). Hard error, never a
    /// default.
    AndroidTargetSdkRequired,
};

// ── resolve_target (design §4) — runs BEFORE any b.dependency ──────────────

/// What the pre-dependency `resolve_target` phase returns: the `ResolvedTarget`
/// every subsequent `b.dependency` (backend + plugins) consumes. bgfx has no iOS
/// target, so `ios_sdk_path` is always null (kept for `manifest_v2` shape parity).
pub const ResolvedTargetInfo = struct {
    target: std.Build.ResolvedTarget,
    ios_sdk_path: ?[]const u8 = null,
};

/// Context handed to `resolve_target`. Only the platform is needed today; kept a
/// struct so future fields are additive.
pub const ResolveContext = struct {
    platform: Platform,
};

/// PURE arch selection — the testable core of the android target resolution.
/// `-Dandroid_arch` wins when set (arm64|x86_64); otherwise `-Demulator` picks the
/// host-matching arch (arm64 on Apple Silicon, x86_64 on Intel); otherwise arm64.
/// Backend-agnostic — identical to sokol's.
pub fn selectAndroidArch(
    host_arch: std.Target.Cpu.Arch,
    emulator_mode: bool,
    arch_opt: ?[]const u8,
) HookError!std.Target.Cpu.Arch {
    if (arch_opt) |name| {
        if (std.mem.eql(u8, name, "arm64") or std.mem.eql(u8, name, "aarch64")) return .aarch64;
        if (std.mem.eql(u8, name, "x86_64") or std.mem.eql(u8, name, "x64")) return .x86_64;
        return HookError.InvalidAndroidArch;
    }
    const emulator_arch: std.Target.Cpu.Arch = switch (host_arch) {
        .aarch64 => .aarch64,
        else => .x86_64,
    };
    return if (emulator_mode) emulator_arch else .aarch64;
}

/// PURE NDK triple mapping. The `usr/lib/<triple>/<api>` NDK path is keyed by this.
pub fn ndkArchTriple(arch: std.Target.Cpu.Arch) []const u8 {
    return switch (arch) {
        .aarch64 => "aarch64-linux-android",
        .x86_64 => "x86_64-linux-android",
        // resolve_target only ever produces the two arches above; a third would be
        // an assembler bug, not a user error.
        else => "aarch64-linux-android",
    };
}

/// Produce the android `ResolvedTarget`. Reproduces the enum path's `header_android`
/// target-resolution block. Runs before any `b.dependency`, so it constructs no
/// graph nodes. bgfx has no ios/wasm resolved target, so those platforms never
/// reach this.
pub fn resolve_target(b: *std.Build, ctx: ResolveContext) ResolvedTargetInfo {
    switch (ctx.platform) {
        .android => {
            const emulator_mode = b.option(bool, "emulator", "Build for Android emulator (x86_64 on Intel Mac, arm64 on Apple Silicon)") orelse false;
            const android_arch_opt = b.option([]const u8, "android_arch", "Android target arch (arm64|x86_64). Overrides -Demulator when set.");
            const android_arch = selectAndroidArch(b.graph.host.result.cpu.arch, emulator_mode, android_arch_opt) catch {
                std.debug.print("build.zig: unknown -Dandroid_arch value (expected arm64 or x86_64)\n", .{});
                @panic("invalid android_arch");
            };
            return .{ .target = b.resolveTargetQuery(.{
                .cpu_arch = android_arch,
                .os_tag = .linux,
                .abi = .android,
            }) };
        },
        // desktop=.native resolves without a hook; bgfx has no ios/wasm platform.
        else => @panic("resolve_target: bgfx only resolves an android target"),
    }
}

// ── post_wire (design §4) — runs AFTER generic wiring ──────────────────────

/// `post_wire` context (design §4). Every field is valid because `post_wire` runs
/// strictly AFTER `b.dependency` and after the root lib is created. Kept
/// structurally in sync with `manifest_v2.HookContext`.
pub const HookContext = struct {
    manifest_version: u8,
    backend_dep: *std.Build.Dependency,
    root_module: *std.Build.Module,
    root_artifact: *std.Build.Step.Compile,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    platform: Platform,
    ios_sdk_path: ?[]const u8,
    android_target_sdk: ?u32,
    /// Editor-preview build (labelle-studio Play mode, wasm only): the wasm
    /// arm keeps the `editor_*` exports alive in the emcc link. DEFAULTED so
    /// generated build.zigs that omit the field (every non-preview build)
    /// keep compiling; the assembler emits `.editor_preview = true` only on
    /// an editor-preview generation (assembler ≥ 0.74.0). Mirrors
    /// `manifest_v2.HookContext`.
    editor_preview: bool = false,
    /// Threaded web build (labelle-web#24, wasm only): the wasm arm links with
    /// Emscripten pthreads (`wasm_pthread_args`). DEFAULTED, like
    /// `editor_preview`, so a generated build.zig that omits it (every
    /// single-threaded build) keeps compiling; the assembler emits
    /// `.wasm_threads = true` only on a threaded generation, which also gives
    /// the target `atomics` + `bulk_memory` and marks every module
    /// `single_threaded = false` (emcc can't add those after compilation).
    wasm_threads: bool = false,
};

/// REQUIRED android SDK accessor — the testable enforcement of "no silent 34
/// default" (design §4 review-correction #6). Returns an error on null so the error
/// path is unit-testable; `post_wire` turns it into a `@panic`.
pub fn requireAndroidSdk(ctx: HookContext) HookError!u32 {
    return ctx.android_target_sdk orelse HookError.AndroidTargetSdkRequired;
}

/// PURE libc.txt body builder. Zig does not bundle Android libc, so the generated
/// `.so` build needs a `libc.txt` pointing the compiler at the NDK sysroot. Takes
/// pre-joined paths so it is unit-testable without a `*std.Build`; `post_wire` joins
/// the paths via `b.pathJoin` and calls this. Caller owns the returned slice.
pub fn libcTxt(
    allocator: std.mem.Allocator,
    include_dir: []const u8,
    sys_include_dir: []const u8,
    crt_dir: []const u8,
) ![]u8 {
    // Zig 0.17: `gcc_dir` is now `cc_dir` and may not be empty on a Linux
    // target. It is where crtbegin/crtend are looked up; the NDK keeps those
    // in the per-API lib dir, i.e. `crt_dir`.
    //
    // Zig 0.17.1's parser requires EVERY key to be present, including the new
    // `darwin_sdk_dir`: a file without it fails the compile with
    // `error(libc_installation): missing field: darwin_sdk_dir`, even for an
    // Android target. It may be empty off Darwin (it must be non-empty only
    // on a Darwin target, which this hook never writes a libc.txt for).
    return std.mem.concat(allocator, u8, &.{
        "include_dir=",     include_dir,           "\n",
        "sys_include_dir=", sys_include_dir,       "\n",
        "crt_dir=",         crt_dir,               "\n",
        "cc_dir=",          crt_dir,               "\n",
        "msvc_lib_dir=\n",  "kernel32_lib_dir=\n", "darwin_sdk_dir=\n",
    });
}

/// A candidate `$ANDROID_HOME/ndk/<name>` dir paired with whether its
/// `toolchains/llvm/prebuilt/<host>/sysroot` actually exists.
const NdkCandidate = struct { name: []const u8, has_sysroot: bool };

/// Pick the lexicographically-greatest NDK version dir that HAS a valid sysroot.
/// Validity is part of the selection (not an after-the-fact check on the greatest
/// dir), so a stray/partial install can't shadow an older valid NDK. Returns a
/// borrowed slice from `candidates` or null when none valid.
fn selectGreatestValidNdk(candidates: []const NdkCandidate) ?[]const u8 {
    var best: ?[]const u8 = null;
    for (candidates) |c| {
        if (!c.has_sysroot) continue;
        if (best) |prev| {
            if (std.mem.order(u8, c.name, prev) == .gt) best = c.name;
        } else {
            best = c.name;
        }
    }
    return best;
}

fn ndkHostTag() []const u8 {
    return switch (builtin.target.os.tag) {
        .linux => "linux-x86_64",
        .macos => "darwin-x86_64",
        .windows => "windows-x86_64",
        else => "linux-x86_64",
    };
}

// ── Configure-time host lookups under Zig 0.17 ─────────────────────────────
//
// `zig build` now caches the result of running build(): the configure cache
// key is the `-D` options and the target. The environment is NOT in it, and
// neither is any file build() looks at unless it is declared
// (`b.dependOnFileMetadata` and friends). The declared forms fail the
// configure with `FileSystemFailure` when the path does not exist, so they
// cannot back an "is it there?" probe, and there is no declaration for an
// environment variable at all. Every lookup below therefore poisons the
// configure cache: build() then runs on each `zig build`, as it did on 0.16,
// instead of replaying a graph decided under another environment.

/// An environment variable the configure logic branches on.
fn configureEnv(b: *std.Build, key: []const u8) ?[]const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get(key);
}

/// Whether a host path exists, asked at configure time.
fn configurePathExists(b: *std.Build, path: []const u8) bool {
    b.graph.poisonCache();
    return if (std.Io.Dir.cwd().access(b.graph.io, path, .{})) |_| true else |_| false;
}

/// Absolute path of `sub_path` inside the fetched package `dep`, as a string
/// known at configure time: what `dep.path(sub_path).getPath(b)` gave before
/// Zig 0.17 removed `LazyPath.getPath`. Only for a value that cannot be a
/// `LazyPath` (here: the EM_CONFIG environment variable). A package root is
/// relative to the directory `zig build` runs in (packages live in the
/// project's `zig-pkg/`), so it is made absolute for the child process.
fn depPathString(b: *std.Build, dep: *std.Build.Dependency, sub_path: []const u8) []const u8 {
    const arena = b.graph.arena;
    const joined = dep.builder.root.join(arena, sub_path) catch @panic("OOM");
    const rel = joined.toString(arena) catch @panic("OOM");
    if (std.fs.path.isAbsolute(rel)) return rel;
    const cwd = std.process.currentPathAlloc(b.graph.io, arena) catch |err|
        std.debug.panic("cannot resolve the working directory for '{s}': {t}", .{ rel, err });
    return b.pathResolve(&.{ cwd, rel });
}

/// Detect the Android NDK sysroot. Same rule as the enum path's
/// `header_android`: `ANDROID_NDK_HOME`, else the greatest
/// `ANDROID_HOME/ndk/<version>` that has a sysroot. Environment and filesystem
/// are read at configure time (see the section comment above).
fn getAndroidNdkSysroot(b: *std.Build) ?[]const u8 {
    if (configureEnv(b, "ANDROID_NDK_HOME")) |ndk_home| {
        const sysroot = b.pathJoin(&.{ ndk_home, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
        if (configurePathExists(b, sysroot)) return sysroot;
    }
    if (configureEnv(b, "ANDROID_HOME")) |home| {
        const ndk_dir = b.pathJoin(&.{ home, "ndk" });
        const io = b.graph.io;
        var dir = std.Io.Dir.cwd().openDir(io, ndk_dir, .{ .iterate = true }) catch return null;
        defer dir.close(io);
        var candidates: std.ArrayList(NdkCandidate) = .empty;
        defer {
            for (candidates.items) |c| b.allocator.free(c.name);
            candidates.deinit(b.allocator);
        }
        var iter = dir.iterate();
        while (iter.next(io) catch null) |entry| {
            if (entry.kind != .directory) continue;
            const name = b.allocator.dupe(u8, entry.name) catch continue;
            const sysroot = b.pathJoin(&.{ ndk_dir, name, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
            const has_sysroot = configurePathExists(b, sysroot);
            candidates.append(b.allocator, .{ .name = name, .has_sysroot = has_sysroot }) catch {
                b.allocator.free(name);
                continue;
            };
        }
        if (selectGreatestValidNdk(candidates.items)) |version| {
            return b.pathJoin(&.{ ndk_dir, version, "toolchains", "llvm", "prebuilt", ndkHostTag(), "sysroot" });
        }
    }
    return null;
}

// ── wasm emcc residual — the emLinkStep reconstruction (labelle-bgfx#8) ─────
//
// Shipped (0.4.x, browser-verified); mirrors the proven raylib wasm hook. The
// hook is std-only and cannot import the provider package, so — like raylib —
// the emcc link step is reconstructed from ONLY `std.Build` + the emsdk
// dependency: it locates `emcc` under the resolved emsdk (`emTool`) and shells
// out with the web settings.
//
// The bgfx-specific emcc flag set: WebGL2 (bgfx creates its own context — no GLFW
// emulation, no asyncify) + the GL proc-address helper bgfx needs, plus the
// backend-agnostic memory-growth / stack-size / assertions gating.

/// The C-stack bump the wasm build needs (Emscripten defaults to a 64 KB stack,
/// which the engine's scene-load + atlas-decode path overflows). Mirrors raylib.
pub const wasm_stack_size_arg = "-sSTACK_SIZE=524288";

/// Allow the WASM heap to grow at runtime. Mirrors raylib.
pub const wasm_allow_memory_growth_arg = "-sALLOW_MEMORY_GROWTH=1";

/// bgfx creates its OWN WebGL2 context against the emscripten canvas (the canvas
/// selector is handed to bgfx via `PlatformData.nwh`, see src/window.zig's
/// `initWindowWasm`), so — unlike raylib's web build — there is NO GLFW emulation
/// and NO asyncify: the frame is driven by `emscripten_set_main_loop`. These force
/// a WebGL2 context (bgfx's GL renderer prefers GLES3).
pub const wasm_min_webgl_arg = "-sMIN_WEBGL_VERSION=2";
pub const wasm_max_webgl_arg = "-sMAX_WEBGL_VERSION=2";
/// bgfx loads GL entry points via `emscripten_webgl_get_proc_address`; recent
/// emscripten gates that helper behind this flag (else it is an undefined symbol
/// at link).
pub const wasm_gl_get_proc_address_arg = "-sGL_ENABLE_GET_PROC_ADDRESS=1";

/// Tells the web page that this renderer follows canvas resizes (#130).
/// `framebufferSize()` in src/window.zig reads the live drawing-buffer size
/// every frame, so a page may size the buffer to the viewport ×
/// `devicePixelRatio`. labelle-web's default shell fits the canvas only when
/// it sees this flag; raylib (fixed viewport) never sets it, so its pages keep
/// the CSS-only scaling. The string key survives closure's property renaming.
pub const wasm_canvas_resizable_pre_js = "Module['labelleCanvasResizable'] = true;\n";
pub const wasm_canvas_resizable_pre_js_name = "labelle-canvas-resizable.pre.js";

/// Add the `--pre-js` that sets `Module.labelleCanvasResizable` (#130) to an
/// emcc link. Emscripten runs a pre-js inside game.js, before the wasm is
/// instantiated, on the same `Module` object the page installed.
pub fn addCanvasResizablePreJs(b: *std.Build, emcc: *std.Build.Step.Run) void {
    const files = b.addWriteFiles();
    const pre_js = files.add(wasm_canvas_resizable_pre_js_name, wasm_canvas_resizable_pre_js);
    emcc.addArg("--pre-js");
    emcc.addFileArg2(pre_js, .{});
}

/// Editor-preview exports (labelle-studio Play mode). `-sEXPORTED_FUNCTIONS`
/// REPLACES emcc's default export list, so `_main` MUST be first — dropping it
/// leaves the module without an entry point. `HEAPU8` in the runtime methods is
/// required with ALLOW_MEMORY_GROWTH on emcc 4.x (the view is re-created after
/// growth; without exporting it the editor's JS reads a detached buffer). Added
/// ONLY when `editor_preview` is set: emcc hard-errors on exported symbols that
/// don't exist ("wasm-ld: error: symbol exported via --export not found",
/// verified on emcc 4.0.x), and the `editor_*` symbols only exist when the
/// generated main binds `engine.editor_api` (an editor-preview generation,
/// assembler ≥ 0.74.0 + templates/wasm.txt's `{{editor_*}}` holes).
///
/// Contract v1.1 appends `_editor_set_state` (the engine-side digest gains
/// `"state"`); appended LAST so the v1.0 prefix stays stable.
///
/// Contract v1.2 appends `_editor_load_animation_def` (labelle-studio#24
/// animation hot-reload; the animation analog of `_editor_load_scene`).
/// Same append-last rule. ⚠ Because emcc hard-errors on listed symbols
/// that don't exist, editor-preview builds on this labelle-bgfx version
/// require a labelle-engine whose `editor_api` ships
/// `editor_load_animation_def` (engine > 1.70.0). Non-preview builds are
/// unaffected (the list is only added under `editor_preview`).
///
/// Contract v1.3 appends `_editor_reload_prefab` (labelle-studio#24
/// prefab hot-reload: replace-or-insert the prefab registry entry so
/// future spawns use the pushed source). Same append-last rule, same ⚠:
/// editor-preview builds on this labelle-bgfx version require an engine
/// whose `editor_api` ships `editor_reload_prefab` (engine > 1.71.0).
pub const wasm_editor_exported_functions_arg =
    "-sEXPORTED_FUNCTIONS=_main,_editor_alloc,_editor_free,_editor_pause,_editor_step," ++
    "_editor_set_scene,_editor_load_scene,_editor_set_entity_position,_editor_pick," ++
    "_editor_scene_digest,_editor_set_camera,_editor_release_camera,_editor_set_state," ++
    "_editor_load_animation_def,_editor_reload_prefab";
pub const wasm_editor_exported_runtime_methods_arg =
    "-sEXPORTED_RUNTIME_METHODS=ccall,cwrap,HEAPU8";

/// Emscripten pthreads link args, added ONLY on a threaded build
/// (`wasm_threads`, labelle-web#24). `-pthread` links the threaded runtime
/// (shared memory, the worker bootstrap); `PTHREAD_POOL_SIZE` pre-starts that
/// many workers at page load, so `std.Thread.spawn` never waits on the main
/// loop to create one. 4 covers a job system on phones (an iPhone has 6
/// cores) while bounding load-time cost.
///
/// Heap growth stays on (`wasm_allow_memory_growth_arg`). emcc warns
/// `-Wpthreads-mem-growth` (JS heap views get slower), but the labelle-web#24
/// spike ran it on desktop Chromium, WebKit and a real iPhone; only the
/// iOS 18.7 SIMULATOR crashed. A fixed heap remains an option if the slowdown
/// shows up in measurements.
///
/// The page MUST be cross-origin isolated (COOP `same-origin` + COEP
/// `require-corp`): without it a threaded module fails to start, so the
/// provider ships it next to a single-threaded fallback.
// With imported shared memory, Emscripten defaults INITIAL_MEMORY to 16 MiB
// instead of deriving it from static data. FP's embedded assets alone need
// about 32 MiB, so reserve 64 MiB initially; ALLOW_MEMORY_GROWTH stays enabled.
pub const wasm_pthread_args = [_][]const u8{ "-pthread", "-sPTHREAD_POOL_SIZE=4", "-sINITIAL_MEMORY=67108864" };

/// The pthread args `emLinkStep` adds: all of them on a threaded build,
/// none otherwise (a single-threaded link must never see `-pthread`).
pub fn pthreadArgs(wasm_threads: bool) []const []const u8 {
    return if (wasm_threads) &wasm_pthread_args else &.{};
}

// ── WASM link optimization, independent of Zig's optimize mode (#208) ───────
//
// The emcc link level used to be derived from `-Doptimize` alone (`-O3`, or
// `-Oz` for ReleaseSmall, `-Og` for Debug). At `-O3` emcc runs binaryen's full
// pipeline over the whole module, which dominates a large game's link
// (Flying Platform: ~205 s at -O3 vs ~2 s at -O1 on the same archives, for a
// ~3% bigger .wasm). `WasmLinkOpt` lets CI and preview builds pick a cheaper
// link level WITHOUT changing the Zig optimize/safety mode the objects were
// compiled with.
//
// It changes ONLY the emcc `-O` flag. Everything else the Zig mode decides
// stays as it is: `-sASSERTIONS=1` for ReleaseSafe (`=0` for ReleaseFast/
// ReleaseSmall), `-sSAFE_HEAP`/`-sSTACK_OVERFLOW_CHECK` for Debug, the pthread
// args of a threaded build and the WebGL/memory settings.
//
// Set it with `LABELLE_WASM_LINK_OPT=<level>` in the environment of the
// `labelle build`/`bundle`/`run` (or `zig build`) invocation, or with
// `-Dwasm_link_opt=<level>` on a direct `zig build` of the generated tree (the
// option wins over the environment). Unset or `default` keeps the production
// mapping, so nothing changes unless a build opts in.

/// The emcc link optimization level. `default` is the Zig-mode mapping
/// (`emccOptArg`); every other value is passed to emcc verbatim as `-<tag>`.
pub const WasmLinkOpt = enum { default, O0, O1, O2, O3, Os, Oz };

/// Environment variable carrying the link level. The environment (rather than
/// a generated build option) reaches every zig build of the project with no
/// codegen change, including labelle-web's single-threaded fallback build at
/// export, which also reads it to pick its `wasm-opt` level.
pub const wasm_link_opt_env = "LABELLE_WASM_LINK_OPT";

/// The `zig build` option name (`-Dwasm_link_opt=O1`); overrides the env var.
pub const wasm_link_opt_option = "wasm_link_opt";

/// Parse a `LABELLE_WASM_LINK_OPT` value. Null, empty or whitespace is
/// `default`; anything else must be a `WasmLinkOpt` tag spelled exactly
/// (`O1`, not `-O1` or `o1`), so a typo fails the build instead of silently
/// shipping a different level.
pub fn parseWasmLinkOpt(value: ?[]const u8) error{InvalidWasmLinkOpt}!WasmLinkOpt {
    const raw = value orelse return .default;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return .default;
    return std.meta.stringToEnum(WasmLinkOpt, trimmed) orelse error.InvalidWasmLinkOpt;
}

/// The emcc `-O` flag for a link: `link_opt` verbatim when set, otherwise the
/// production mapping from the Zig mode (Debug `-Og`, ReleaseSmall `-Oz`,
/// ReleaseSafe/ReleaseFast `-O3`).
pub fn emccOptArg(optimize: std.lang.Optimize, link_opt: WasmLinkOpt) []const u8 {
    return switch (link_opt) {
        .default => switch (optimize) {
            .debug => "-Og",
            .small => "-Oz",
            .safe, .fast => "-O3",
        },
        .O0 => "-O0",
        .O1 => "-O1",
        .O2 => "-O2",
        .O3 => "-O3",
        .Os => "-Os",
        .Oz => "-Oz",
    };
}

/// Debug-only emcc link arg (labelle-bgfx#267). zbgfx builds bx with
/// `BX_CONFIG_DEBUG=1` in Debug, which turns on `BX_CONFIG_MEMORY_TRACKING`:
/// every bx/bgfx allocation (first one in `bgfx::init`) records a call stack
/// through `bx::getCallStackFast` → `__builtin_return_address`. On emscripten
/// that needs the offset converter, else the page aborts with
/// "Cannot use convertFrameToPC ... without -sUSE_OFFSET_CONVERTER".
/// Release builds compile bx with `BX_CONFIG_DEBUG=0` and do not need it.
pub const wasm_debug_offset_converter_arg = "-sUSE_OFFSET_CONVERTER=1";

/// The optimization + safety args `emLinkStep` passes, in link-line order.
/// Debug: `<-O> -sSAFE_HEAP=1 -sSTACK_OVERFLOW_CHECK=1 -sUSE_OFFSET_CONVERTER=1`
/// (the last for bx's Debug memory tracking, #267). Otherwise:
/// `-sASSERTIONS=<1 for ReleaseSafe, else 0> <-O>`. Emscripten DEFAULTS
/// assertions off in optimized (-O1+) builds, so keeping them for ReleaseSafe
/// (a safety build) requires `-sASSERTIONS=1` EXPLICITLY; ReleaseFast/
/// ReleaseSmall disable them. With `link_opt == .default` the args (and their
/// order) are exactly the pre-#208 ones, so a production link line, and the
/// zig cache key of its emcc step, is unchanged (Debug also gained the offset
/// converter in #267).
pub fn emccOptimizeArgs(optimize: std.lang.Optimize, link_opt: WasmLinkOpt) EmccOptimizeArgs {
    const o = emccOptArg(optimize, link_opt);
    return switch (optimize) {
        .debug => .{ .buf = .{ o, "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1", wasm_debug_offset_converter_arg }, .len = 4 },
        .safe => .{ .buf = .{ "-sASSERTIONS=1", o, "", "" }, .len = 2 },
        .fast, .small => .{ .buf = .{ "-sASSERTIONS=0", o, "", "" }, .len = 2 },
    };
}

pub const EmccOptimizeArgs = struct {
    buf: [4][]const u8,
    len: usize,
    pub fn slice(self: *const EmccOptimizeArgs) []const []const u8 {
        return self.buf[0..self.len];
    }
};

/// Resolve the link level for a build: `-Dwasm_link_opt` if given, else
/// `LABELLE_WASM_LINK_OPT`, else `default`. Declares the build option on `b`,
/// so call it once per builder (`post_wire` does, for the generated root).
/// A malformed env value is a configure-time panic naming the valid values.
pub fn resolveWasmLinkOpt(b: *std.Build) WasmLinkOpt {
    const from_option = b.option(
        WasmLinkOpt,
        wasm_link_opt_option,
        "emcc link optimization, independent of -Doptimize (default: the -Doptimize mapping; O1 = fast CI/preview link). Overrides " ++ wasm_link_opt_env,
    );
    if (from_option) |v| return v;
    const from_env = configureEnv(b, wasm_link_opt_env);
    return parseWasmLinkOpt(from_env) catch std.debug.panic(
        "{s}='{s}' is not a WASM link level; use one of default, O0, O1, O2, O3, Os, Oz",
        .{ wasm_link_opt_env, from_env.? },
    );
}

/// Options for `emLinkStep` — the subset of emcc options the wasm residual sets.
/// Uses only `std.Build`/`std.builtin` types so the hook stays provider-free.
pub const EmLinkOptions = struct {
    optimize: std.lang.Optimize,
    /// The Zig code compiled to a static lib that emcc links into the module.
    /// `emLinkStep` walks its transitive compile-dependency set (element 0 IS
    /// `lib_main`) so emcc also receives bgfx/bx/bimg AND any sibling archives
    /// in the game's link graph — the GUI bridge (bgfx_imgui_bridge + cimgui_clib)
    /// and plugin C libs — not just bgfx's own subtree.
    lib_main: *std.Build.Step.Compile,
    /// The bgfx C++ archive (`backend_dep.artifact("bgfx")`, compiled for
    /// wasm32-emscripten by the apotema/zbgfx fork). Retained for callers/context;
    /// its subtree is already covered by walking `lib_main`'s graph.
    lib_backend: *std.Build.Step.Compile,
    /// The emsdk dependency, resolved by the caller via
    /// `b.dependencyLazy("emsdk", .{})`. Null when the caller already knows a
    /// valid EMSDK is set (`post_wire` and build.zig's `wasm-example-hook` on the
    /// external path, which never fetch the package, assembler#823); falling
    /// back to the dependency without one is a configure-time panic.
    emsdk: ?*std.Build.Dependency,
    /// Editor-preview build: add the `editor_*` export args (see
    /// `wasm_editor_exported_functions_arg`). Threaded from
    /// `HookContext.editor_preview` by `post_wire`.
    editor_preview: bool = false,
    /// Threaded build: add `wasm_pthread_args`. Threaded from
    /// `HookContext.wasm_threads` by `post_wire`.
    wasm_threads: bool = false,
    /// emcc link optimization (`WasmLinkOpt`, #208). `default` keeps the
    /// `-Doptimize` mapping; `post_wire` resolves it with `resolveWasmLinkOpt`.
    link_opt: WasmLinkOpt = .default,
    /// Unused since assembler#823 (kept so existing callers still compile): the
    /// sysroot is no longer part of the EMSDK test, on either side.
    need_sysroot: bool = true,
};

/// Where `emTool` resolves an emscripten tool from.
const EmToolResolution = union(enum) {
    /// An external `EMSDK` is set AND the tool exists on disk under it — use this
    /// ABSOLUTE tool path directly (a `cwd_relative`/absolute LazyPath, since it
    /// lives OUTSIDE the build graph), run under THAT emsdk's `.emscripten`.
    /// Caller owns both slices (`deinit`).
    managed: Managed,
    /// No usable `EMSDK` override — fall back to the emsdk build dependency (its
    /// tool, run under its `.emscripten`).
    dep,

    const Managed = struct {
        /// `<EMSDK>/upstream/emscripten/<tool>`.
        tool: []const u8,
        /// `<EMSDK>/.emscripten` (exists: `emToolPath` requires an activated
        /// EMSDK): the EM_CONFIG the tool must run under (labelle-bgfx#161).
        /// Pinned so an inherited EM_CONFIG naming ANOTHER SDK can't redirect
        /// this emcc's LLVM/binaryen/node.
        em_config: []const u8,

        fn deinit(self: Managed, gpa: std.mem.Allocator) void {
            gpa.free(self.tool);
            gpa.free(self.em_config);
        }
    };
};

/// Pure decision behind `emTool`: prefer an external `EMSDK` (the studio's
/// managed emsdk, `~/.labelle/emsdk/<ver>/`, layout from cli#283) when it is set
/// AND the tool actually exists at `<EMSDK>/upstream/emscripten/<tool>` on disk
/// AND the emsdk is activated (`<EMSDK>/.emscripten` exists, #161) — the same
/// test as build.zig's `emsdk_source.resolve`; otherwise fall back to the emsdk
/// build dependency. EMSDK-unset (or an empty value, or a missing file) yields
/// `.dep` — byte-identical to the pre-#535 behavior for everyone who doesn't
/// set EMSDK. The sysroot is not part of the test (assembler#823): it may live
/// under `EM_CACHE` and be cold, and build.zig fills it at configure time
/// (`emsdk_source.ensureSysroot`) for the same EMSDK, so the C compiles and
/// this link always agree. Before #823 a missing
/// `<EMSDK>/upstream/emscripten/cache/sysroot/include` sent both to the
/// package, which then installed a second ~1.4 GB emsdk. `fs` is any value
/// exposing `exists(path) bool`, so the branch is testable without a live
/// `*std.Build`.
fn emToolPath(gpa: std.mem.Allocator, env_emsdk: ?[]const u8, tool: []const u8, fs: anytype) EmToolResolution {
    const root = env_emsdk orelse return .dep;
    if (root.len == 0) return .dep;
    // The managed layout (cli#283) mirrors the zig-pkg dep EXACTLY — only the
    // root differs — so the sub-path is the same `upstream/emscripten/<tool>`.
    // Native-separator join (host path, used as an absolute LazyPath below).
    const abs = std.fs.path.join(gpa, &.{ root, "upstream", "emscripten", tool }) catch return .dep;
    if (!fs.exists(abs)) {
        gpa.free(abs);
        return .dep;
    }
    // Activated too (#161): the tool runs under `<root>/.emscripten`, so an
    // installed-but-not-activated EMSDK is not usable here — same rule as
    // `emsdk_source.resolve` in build.zig.
    const em_config = std.fs.path.join(gpa, &.{ root, ".emscripten" }) catch {
        gpa.free(abs);
        return .dep;
    };
    if (!fs.exists(em_config)) {
        gpa.free(abs);
        gpa.free(em_config);
        return .dep;
    }
    return .{ .managed = .{ .tool = abs, .em_config = em_config } };
}

/// An emscripten tool plus the EM_CONFIG it must run under — both from the SAME
/// emsdk (labelle-bgfx#161, same rule as build.zig's link since #160).
const EmTool = struct {
    exe: std.Build.LazyPath,
    /// Absolute path to that emsdk's `.emscripten`.
    em_config: []const u8,
    /// `emsdk activate latest` on the emsdk DEPENDENCY, when the link falls back
    /// to it and it is not activated yet (#163); the emcc step must wait on it.
    /// Always null on the external-EMSDK path. See `needsDepActivation`.
    activate: ?*std.Build.Step.Run = null,
};

/// Which emsdk the link uses, for `needsDepActivation`.
const EmSource = enum { managed, dep };

/// Whether the emcc link must first run `emsdk activate latest` on the emsdk
/// dependency (labelle-bgfx#163). Only on the dependency fallback, and only while
/// it has no `.emscripten`. Never on the external-EMSDK path, so a valid EMSDK
/// never touches the package.
///
/// The hook ACTIVATES but never INSTALLS: `emsdk activate` only writes the
/// config for an already-installed toolchain and fails ("tool is not installed")
/// rather than downloading. Installing the ~1.5 GB toolchain stays with the
/// assembler contract: the generated build.zig's `ensureEmsdkActivated`
/// preflight (labelle-assembler#492) stops the configure, with the exact
/// `emsdk install latest && emsdk activate latest` command, when neither a
/// usable EMSDK nor an installed dependency emcc exists. So after that
/// preflight the dependency is installed, and this step only closes the
/// "installed but not activated" gap, where emcc would otherwise run under a
/// missing EM_CONFIG.
fn needsDepActivation(source: EmSource, dep_activated: bool) bool {
    return source == .dep and !dep_activated;
}

/// `--summary all` name of the hook's activate step. It contains
/// "(zig-pkg emsdk)", which the external-EMSDK CI job requires to be absent.
const dep_activate_step_name = "hook: emsdk activate latest (zig-pkg emsdk)";

/// Pin `run`'s EM_CONFIG to `em_config` (the chosen emsdk's `.emscripten`), so
/// an EM_CONFIG inherited from the environment can't point this emcc at another
/// SDK's tools. Only toolchain-relevant environment enters the cache key.
pub fn pinEmConfig(run: *std.Build.Step.Run, em_config: []const u8) void {
    // Zig hashes the entire explicit environment. Cloning it to set EM_CONFIG
    // would include changing CI job IDs and force every job to relink.
    const b = run.step.owner;
    // The step's environment is fixed here, at configure time, from this
    // process's environment: a cached configuration would replay an old one.
    b.graph.poisonCache();
    const source = &b.graph.environ_map;
    const keys = b.allocator.dupe([]const u8, source.keys()) catch @panic("OOM");
    std.mem.sort([]const u8, keys, {}, struct {
        fn lessThan(_: void, a: []const u8, c: []const u8) bool {
            return std.mem.order(u8, a, c) == .lt;
        }
    }.lessThan);
    run.clearEnvironment();
    for (keys) |key| {
        if (emccEnvironmentKey(key)) run.setEnvironmentVariable(key, source.get(key).?);
    }
    run.setEnvironmentVariable("EM_CONFIG", em_config);
}

fn emccEnvironmentKey(key: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(key, "EM_CONFIG")) return false;
    // Preserve toolchain overrides: changing compiler flags or configuration
    // must still invalidate the output. Never pass unrelated CI credentials.
    for ([_][]const u8{ "EM_", "EMCC_", "EMSDK", "LLVM_", "BINARYEN_", "NODE_", "PYTHON", "LC_" }) |prefix| {
        if (std.mem.startsWith(u8, key, prefix)) return true;
    }
    for ([_][]const u8{
        "PATH",
        "HOME",
        "USERPROFILE",
        "SYSTEMROOT",
        "WINDIR",
        "COMSPEC",
        "PATHEXT",
        "TMP",
        "TEMP",
        "TMPDIR",
        "LANG",
        "LD_LIBRARY_PATH",
        "DYLD_LIBRARY_PATH",
        "DYLD_FALLBACK_LIBRARY_PATH",
        "SOURCE_DATE_EPOCH",
    }) |name| {
        if (std.ascii.eqlIgnoreCase(key, name)) return true;
    }
    return false;
}

/// Show `run`'s stderr only if the emcc link fails (#167). The first emcc run
/// on a fresh emsdk prints `shared:INFO: (Emscripten: Running sanity checks)`
/// to stderr. Zig prints any stderr from a successful Run step under a
/// `failed command:` header, so a green cold link looked like a failure.
/// A Run step with captured stderr still prints it when the process fails.
/// The capture lands next to the emcc outputs; installs of that directory
/// exclude it with `emcc_stderr_basename`.
pub fn quietEmccStderr(run: *std.Build.Step.Run) void {
    _ = run.captureStdErr(.{ .basename = emcc_stderr_basename });
}

/// File name of the captured emcc stderr (#167). Not part of the web output.
pub const emcc_stderr_basename = "emcc.stderr";

/// The filesystem `emToolPath` probes in a real build (configure time).
const BuildFs = struct {
    b: *std.Build,
    fn exists(self: @This(), path: []const u8) bool {
        return configurePathExists(self.b, path);
    }
};

/// Path to an emscripten tool (e.g. `emcc`). Prefers an external `EMSDK` (the
/// studio's managed emsdk — labelle-studio#25 / assembler#535 Option A) when set
/// AND present on disk; otherwise resolves inside the emsdk build dependency via
/// a forward-slash join (NOT `b.pathJoin`) so the emsdk-relative sub-path stays
/// portable — mirrors raylib's hook. The dep stays the default source; env is an
/// override (no HookContext/EmLinkOptions ABI change — the dep is still passed in).
/// Also returns the EM_CONFIG of whichever emsdk was chosen (#161), and on the
/// dependency fallback the activate step the link must wait on, if any (#163).
fn emTool(b: *std.Build, emsdk_opt: ?*std.Build.Dependency, tool: []const u8) EmTool {
    const fs: BuildFs = .{ .b = b };
    // Windows can't execute the extensionless wrapper — emscripten ships `emcc.bat`
    // there. Match the `.bat` suffix build.zig already appends, and use the SAME
    // resolved name for BOTH the managed probe and the dep fallback so they agree.
    const actual_tool = if (builtin.target.os.tag == .windows) b.fmt("{s}.bat", .{tool}) else tool;
    switch (emToolPath(b.allocator, configureEnv(b, "EMSDK"), actual_tool, fs)) {
        // `b.allocator` is the build arena, so the absolute slices outlive config.
        .managed => |m| return .{ .exe = b.graph.cwdRelativePath(m.tool), .em_config = m.em_config },
        .dep => {
            const emsdk = emsdk_opt orelse std.debug.panic(
                "emsdk: no valid EMSDK (needs upstream/emscripten/{s} and .emscripten) and no emsdk dependency was passed to emLinkStep",
                .{actual_tool},
            );
            // An env var needs a string. A dependency's root is known at
            // configure time (it is fetched before build() runs), so this
            // names the same emsdk the lazy `exe` resolves to at make time.
            const em_config = depPathString(b, emsdk, ".emscripten");
            return .{
                .exe = emsdk.path(b.fmt("upstream/emscripten/{s}", .{actual_tool})),
                .em_config = em_config,
                .activate = if (needsDepActivation(.dep, fs.exists(em_config)))
                    depActivateStep(b, emsdk)
                else
                    null,
            };
        },
    }
}

/// Whether `emTool` will take emcc from an external `EMSDK`, i.e. the emsdk
/// dependency is not needed (assembler#823). Same decision, same probe.
fn externalEmsdkValid(b: *std.Build) bool {
    const tool = if (builtin.target.os.tag == .windows) "emcc.bat" else "emcc";
    switch (emToolPath(b.allocator, configureEnv(b, "EMSDK"), tool, BuildFs{ .b = b })) {
        .managed => |m| {
            m.deinit(b.allocator);
            return true;
        },
        .dep => return false,
    }
}

/// `emsdk activate latest` on the emsdk dependency (never `install`; see
/// `needsDepActivation`). Windows runs `emsdk.bat`; elsewhere `bash emsdk`.
/// The script is a LazyPath argument resolved at make time, absolute as
/// before: emsdk locates its install from the path it was started with.
fn depActivateStep(b: *std.Build, emsdk: *std.Build.Dependency) *std.Build.Step.Run {
    const run = std.Build.Step.Run.create(b, dep_activate_step_name);
    if (builtin.target.os.tag == .windows) {
        run.addFileArg2(emsdk.path("emsdk.bat"), .{ .make_absolute = true });
    } else {
        run.addArg("bash");
        run.addFileArg2(emsdk.path("emsdk"), .{ .make_absolute = true });
    }
    run.addArgs(&.{ "activate", "latest" });
    return run;
}

/// Reconstruction of the emcc link step using only `std.Build` + the emsdk
/// dependency (mirrors raylib's hook). Builds the `emcc` shell-out that links
/// `lib_main` + the `bgfx` archive into the `.html`/`.wasm`/`.js` module and
/// installs them under `web/`. Returns the install step so the caller can wire it
/// into `b.getInstallStep()` + the run step.
pub fn emLinkStep(b: *std.Build, options: EmLinkOptions) *std.Build.Step.InstallDir {
    // Pass emcc as a LazyPath via addFileArg so the emsdk path resolves lazily at
    // step-execution time — NOT eagerly at build-configuration time. `Run.create`
    // + `addFileArg` is the lazy-safe form; the step name "emcc" also hides the
    // resolved path in the log. Mirrors raylib's hook.
    const emcc = std.Build.Step.Run.create(b, "emcc");
    const em = emTool(b, options.emsdk, "emcc");
    emcc.addFileArg2(em.exe, .{});
    // Run under the SAME emsdk's `.emscripten` (#161): an inherited EM_CONFIG
    // naming another SDK would otherwise redirect this emcc's tools.
    pinEmConfig(emcc, em.em_config);
    quietEmccStderr(emcc);
    // Dependency fallback, not yet activated (#163): activate it before emcc runs.
    // The activate step itself waits for `lib_main`, so it runs after every
    // compile the game needs, including any other package's own emsdk
    // install/activate on the same emsdk package (e.g. labelle-imgui's bgfx
    // bridge), instead of racing them.
    if (em.activate) |activate| {
        activate.step.dependOn(&options.lib_main.step);
        emcc.step.dependOn(&activate.step);
    }
    // Optimization + safety flags (#208: the `-O` level follows `link_opt`
    // when set; the safety flags always follow the Zig mode).
    const opt_args = emccOptimizeArgs(options.optimize, options.link_opt);
    emcc.addArgs(opt_args.slice());
    // bgfx-specific web settings: force WebGL2, expose the GL proc-address helper
    // bgfx needs, allow heap growth + bump the C stack (backend-agnostic). No GLFW
    // emulation / no asyncify — bgfx owns its WebGL context and the main loop is
    // emscripten_set_main_loop-driven.
    emcc.addArg(wasm_min_webgl_arg);
    emcc.addArg(wasm_max_webgl_arg);
    emcc.addArg(wasm_gl_get_proc_address_arg);
    emcc.addArg(wasm_allow_memory_growth_arg);
    emcc.addArg(wasm_stack_size_arg);
    // Editor preview (labelle-studio Play mode): keep the `editor_*` exports
    // + the ccall/cwrap/HEAPU8 runtime methods alive so the browser editor
    // can drive the running game. Conditional — see the arg docs above for
    // why unconditional emission would hard-fail every non-preview link.
    if (options.editor_preview) {
        emcc.addArg(wasm_editor_exported_functions_arg);
        emcc.addArg(wasm_editor_exported_runtime_methods_arg);
    }
    // Threaded web build (labelle-web#24): link Emscripten pthreads. The
    // objects already carry atomics + bulk_memory (the assembler set the
    // target features on a threaded generation); a single-threaded link
    // never sees these args.
    emcc.addArgs(pthreadArgs(options.wasm_threads));
    // Let labelle-web's default shell fit the canvas to the screen (#130).
    addCanvasResizablePreJs(b, emcc);

    // EVERY static lib reachable from the game's link graph (element 0 IS lib_main
    // itself): the game, bgfx/bx/bimg, AND any GUI bridge (bgfx_imgui_bridge +
    // its cimgui_clib) or plugin C libs the game links. Walking lib_backend would
    // catch only bgfx's subtree and leave siblings (e.g. the imgui bridge)
    // undefined at link. Mirrors the sokol backend's emLinkStep.
    for (options.lib_main.getCompileDependencies(false)) |dep| {
        if (dep.kind == .lib) emcc.addArtifactArg2(dep, .{});
    }
    emcc.addArg("-o");
    const out_file = emcc.addOutputFileArg2(b.fmt("{s}.html", .{options.lib_main.name}), .{});

    // emcc emits 3 files (.html/.wasm/.js) into out_file's dir → install to web/.
    const install = b.addInstallDirectory(.{
        .source_dir = out_file.dirname(),
        .install_dir = .prefix,
        .install_subdir = "web",
        .exclude_extensions = &.{emcc_stderr_basename},
    });
    install.step.dependOn(&emcc.step);
    return install;
}

// ── One `labelle_android` per game (labelle-cli#405 D11) ───────────────────
//
// bgfx depends on labelle-android by url+hash. A project that also lists the
// `android` provider plugin gets that package a second time: the assembler
// wires every plugin as a `.path` dependency (`.labelle/deps/labelle-android`),
// and Zig only reuses a dependency when the build root AND the options match.
// A `.path` root never equals the hash-fetched root, even when both are the
// same labelle-android release, so the build graph holds two `labelle_android`
// modules. Each compiles the package's JNI C (`src/jni/*.c`), and the Android
// `libgame.so` link fails with `duplicate symbol: labelle_android_*`.
//
// `post_wire` runs after the plugin's module is wired into the game, so the
// android arm fixes the graph here: when the game root imports the `android`
// plugin, every `labelle_android` import is pointed at the plugin's module.
// bgfx's own copy is then unreachable from the `.so`, and its C never
// compiles. The project's plugin pin decides the runtime version; it must stay
// API-compatible with the labelle-android release this bgfx pins.

/// The root-module import the assembler gives the provider plugin: a plugin's
/// root alias is its `plugin.labelle` name (`build_files/build_zig.zig`,
/// `.{ .name = "<plugin>", .module = plugin_<plugin>_mod }`), and
/// labelle-android's plugin is named `android`.
pub const android_plugin_alias = "android";

/// A module is a `labelle_android` instance when its owning package exports it
/// under that name (labelle-android's `build.zig`:
/// `b.addModule("labelle_android", …)`). Identity, not a file-path match.
fn isLabelleAndroidModule(m: *std.Build.Module) bool {
    const exported = m.owner.modules.get("labelle_android") orelse return false;
    return exported == m;
}

/// PURE graph rewrite behind `unifyLabelleAndroid`, generic over the module
/// type so it is unit-testable without a `*std.Build` (`M` needs an
/// `import_table: std.StringArrayHashMapUnmanaged(*M)`). The target is chosen
/// explicitly: `root`'s import named `plugin_alias`, and only when that module
/// is an instance. Every instance import reachable from `root` is then
/// redirected to it. Returns the target, or null with the graph untouched when
/// `root` has no such import (no provider plugin): an instance some other
/// dependency happens to export never becomes the target. Only existing keys
/// are rewritten: no import is added or removed.
pub fn unifyOntoPluginInstance(
    comptime M: type,
    gpa: std.mem.Allocator,
    root: *M,
    plugin_alias: []const u8,
    isInstance: *const fn (*M) bool,
) ?*M {
    const one = root.import_table.get(plugin_alias) orelse return null;
    if (!isInstance(one)) return null;

    var order: std.ArrayListUnmanaged(*M) = .empty;
    defer order.deinit(gpa);
    var seen: std.AutoHashMapUnmanaged(*M, void) = .empty;
    defer seen.deinit(gpa);

    seen.put(gpa, root, {}) catch @panic("OOM");
    order.append(gpa, root) catch @panic("OOM");
    var i: usize = 0;
    while (i < order.items.len) : (i += 1) {
        for (order.items[i].import_table.values()) |dep| {
            const gop = seen.getOrPut(gpa, dep) catch @panic("OOM");
            if (!gop.found_existing) order.append(gpa, dep) catch @panic("OOM");
        }
    }
    for (order.items) |m| {
        for (m.import_table.values()) |*dep| {
            if (dep.* != one and isInstance(dep.*)) dep.* = one;
        }
    }
    return one;
}

/// The android arm of `post_wire`: see the section comment above. Without the
/// `android` plugin on the `.so` root nothing changes.
pub fn unifyLabelleAndroid(b: *std.Build, ctx: HookContext) void {
    _ = unifyOntoPluginInstance(std.Build.Module, b.allocator, ctx.root_module, android_plugin_alias, &isLabelleAndroidModule);
}

/// Runs AFTER the generic module/artifact/system-lib wiring, to supply the residual
/// the manifest cannot express statically (design §2 residual (a) — the bgfx-Android
/// NDK ordering). DESKTOP is empty (fully declarative — no residual). ANDROID adds
/// the NDK per-API library path + libc.txt on the `.so` root (the generic parts —
/// `linkLibrary`, `linkSystemLibrary`, `link_libc`, root `.pic` — are emitted
/// declaratively by the assembler from the manifest, NOT here). Unlike sokol there
/// is NO `addSystemIncludePath` on the artifact: the bgfx/bx/bimg C++ TUs are
/// NDK-sysroot-wired by the backend's own build.zig. WASM does the Emscripten emcc
/// link step + install/run wiring (labelle-bgfx#8). bgfx has no ios platform, so
/// that arm is unreachable.
pub fn post_wire(b: *std.Build, ctx: HookContext) void {
    switch (ctx.platform) {
        .desktop => {}, // fully declarative — no residual
        .wasm => {
            // The Emscripten emcc link step + install/run wiring. emsdk is resolved
            // via `b.dependency` — declared as a root build dep by the manifest's
            // `.root_build_deps`. The declarative `linkLibrary(bgfx)` is emitted by
            // the assembler BEFORE this call, so the bgfx archive (compiled for
            // wasm32-emscripten by the apotema/zbgfx fork) is reachable via the
            // backend dep. `emLinkStep` walks the GAME's transitive libs
            // (lib_main + bgfx+bx+bimg + any GUI bridge / plugin C archives) and
            // hands them all to emcc.
            // A valid EMSDK links with its own emcc, so the emsdk package is
            // not even fetched (assembler#823): the root may declare it lazy.
            // `dependencyLazy` also works for an eager declaration (older
            // assemblers). On the fallback its first configure returns null,
            // and the build runner fetches the package and re-runs build().
            // -Dwasm_link_opt / LABELLE_WASM_LINK_OPT (#208); default keeps the
            // -Doptimize mapping. Resolved first: it declares the build option,
            // which must exist on the pass that returns early below too.
            const link_opt = resolveWasmLinkOpt(b);
            const emsdk: ?*std.Build.Dependency = if (externalEmsdkValid(b))
                null
            else
                b.dependencyLazy("emsdk", .{}) catch return;
            const bgfx_artifact = ctx.backend_dep.artifact("bgfx");
            const install = emLinkStep(b, .{
                .optimize = ctx.optimize,
                .lib_main = ctx.root_artifact,
                .lib_backend = bgfx_artifact,
                .emsdk = emsdk,
                .editor_preview = ctx.editor_preview,
                .wasm_threads = ctx.wasm_threads,
                .link_opt = link_opt,
            });
            // `post_wire` is void, so it owns the install/run wiring (mirrors
            // raylib's wasm arm).
            b.getInstallStep().dependOn(&install.step);
            const run_step = b.step("run", "Serve WASM build");
            run_step.dependOn(&install.step);
        },
        .android => {
            const sysroot = getAndroidNdkSysroot(b) orelse
                @panic("Could not find Android NDK. Set ANDROID_NDK_HOME or ANDROID_HOME.");
            // REQUIRED — no `orelse 34` fallback (design §4 review-correction #6).
            const api = requireAndroidSdk(ctx) catch
                @panic("android_target_sdk must be populated for Android builds");
            const triple = ndkArchTriple(ctx.target.result.cpu.arch);
            const api_str = b.fmt("{d}", .{api});

            const include_dir = b.pathJoin(&.{ sysroot, "usr/include" });
            const sys_include_dir = b.pathJoin(&.{ sysroot, "usr/include", triple });
            const crt_dir = b.pathJoin(&.{ sysroot, "usr/lib", triple, api_str });

            // Per-API NDK library path + libc.txt on the .so root. The bgfx
            // artifact's C++ TUs are already NDK-wired by the backend build.zig, so
            // — unlike sokol — no `addSystemIncludePath` on the artifact here.
            ctx.root_artifact.root_module.addLibraryPath(b.graph.cwdRelativePath(crt_dir));
            const libc_content = libcTxt(b.allocator, include_dir, sys_include_dir, crt_dir) catch @panic("OOM");
            const android_libc = b.addWriteFiles();
            ctx.root_artifact.setLibCFile(android_libc.add("android-libc.txt", libc_content));

            // One JNI C copy in the `.so` when the project also lists the
            // `android` provider plugin (labelle-cli#405 D11).
            unifyLabelleAndroid(b, ctx);
        },
        .ios => @panic("bgfx backend has no ios platform"),
    }
}

// ============================================================================
// Tests — the PURE residual/decision helpers (design §7 "run the hook").
//
// These typecheck `resolve_target`/`post_wire` against the real `std.Build` API — a
// compile-level gate that a residual API call (addLibraryPath/setLibCFile/
// resolveTargetQuery/…) stays valid. The pure helpers below then assert the residual
// DECISIONS (arch selection, NDK triple, required-SDK enforcement, libc.txt body)
// without a live `*std.Build`.
// ============================================================================

const testing = std.testing;

test "emLinkStep typechecks against std.Build" {
    // Zig analyzes a function body only when something references it; nothing
    // in this file's tests referenced `emLinkStep`, so an API slip in the wasm
    // link step (e.g. the #161 EM_CONFIG pin) compiled only in a generated game.
    // Taking its address forces full analysis here. (`post_wire` can't be
    // referenced: its `b.dependency` needs the build runner as the root.)
    _ = &emLinkStep;
}

test "HOOK_ABI_VERSION is 2 (matches manifest_v2)" {
    try testing.expectEqual(@as(u8, 2), HOOK_ABI_VERSION);
}

test "selectAndroidArch: explicit -Dandroid_arch wins (both spellings)" {
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.x86_64, false, "arm64"));
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.x86_64, true, "aarch64"));
    try testing.expectEqual(std.Target.Cpu.Arch.x86_64, try selectAndroidArch(.aarch64, false, "x86_64"));
    try testing.expectEqual(std.Target.Cpu.Arch.x86_64, try selectAndroidArch(.aarch64, true, "x64"));
}

test "selectAndroidArch: emulator picks host arch; default is arm64" {
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.aarch64, true, null));
    try testing.expectEqual(std.Target.Cpu.Arch.x86_64, try selectAndroidArch(.x86_64, true, null));
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.aarch64, false, null));
    try testing.expectEqual(std.Target.Cpu.Arch.aarch64, try selectAndroidArch(.x86_64, false, null));
}

test "selectAndroidArch: unknown explicit arch is an error, not a silent default" {
    try testing.expectError(HookError.InvalidAndroidArch, selectAndroidArch(.aarch64, false, "riscv64"));
}

test "ndkArchTriple: the two resolvable arches map to the NDK triples" {
    try testing.expectEqualStrings("aarch64-linux-android", ndkArchTriple(.aarch64));
    try testing.expectEqualStrings("x86_64-linux-android", ndkArchTriple(.x86_64));
}

test "requireAndroidSdk: present value is returned; null is a hard error (no 34 default)" {
    const base: HookContext = .{
        .manifest_version = HOOK_ABI_VERSION,
        .backend_dep = undefined,
        .root_module = undefined,
        .root_artifact = undefined,
        .target = undefined,
        .optimize = .debug,
        .platform = .android,
        .ios_sdk_path = null,
        .android_target_sdk = 30,
    };
    try testing.expectEqual(@as(u32, 30), try requireAndroidSdk(base));

    var missing = base;
    missing.android_target_sdk = null;
    try testing.expectError(HookError.AndroidTargetSdkRequired, requireAndroidSdk(missing));
}

test "libcTxt: body points the compiler at the NDK sysroot (matches the enum block)" {
    const out = try libcTxt(
        testing.allocator,
        "/ndk/sysroot/usr/include",
        "/ndk/sysroot/usr/include/aarch64-linux-android",
        "/ndk/sysroot/usr/lib/aarch64-linux-android/34",
    );
    defer testing.allocator.free(out);
    try testing.expectEqualStrings(
        "include_dir=/ndk/sysroot/usr/include\n" ++
            "sys_include_dir=/ndk/sysroot/usr/include/aarch64-linux-android\n" ++
            "crt_dir=/ndk/sysroot/usr/lib/aarch64-linux-android/34\n" ++
            "cc_dir=/ndk/sysroot/usr/lib/aarch64-linux-android/34\n" ++
            "msvc_lib_dir=\n" ++
            "kernel32_lib_dir=\n" ++
            "darwin_sdk_dir=\n",
        out,
    );
}

test "libcTxt: body parses with this Zig's own libc.txt parser (every key present)" {
    // The generated file is only ever read by the compiler, at build time of an
    // Android cross target no host test reaches. Parsing it here with the same
    // `std.zig.LibCInstallation` catches a key the compiler starts requiring
    // (0.17 added `darwin_sdk_dir` and made `cc_dir` mandatory on Linux): a
    // missing key is `error.ParseError` ("missing field: ...").
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const body = try libcTxt(
        testing.allocator,
        "/ndk/usr/include",
        "/ndk/usr/include/aarch64-linux-android",
        "/ndk/usr/lib/aarch64-linux-android/34",
    );
    defer testing.allocator.free(body);

    try tmp.dir.writeFile(io, .{ .sub_path = "android-libc.txt", .data = body });
    const path = try tmp.dir.realPathFileAlloc(io, "android-libc.txt", testing.allocator);
    defer testing.allocator.free(path);

    const queries = [_]std.Target.Query{
        .{ .cpu_arch = .aarch64, .os_tag = .linux, .abi = .android },
        .{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .android },
    };
    for (queries) |q| {
        const target = try std.zig.system.resolveTargetQuery(io, q);
        var lci = try std.zig.LibCInstallation.parse(testing.allocator, io, path, &target);
        defer lci.deinit(testing.allocator);
        try testing.expectEqualStrings("/ndk/usr/lib/aarch64-linux-android/34", lci.cc_dir.?);
        try testing.expectEqualStrings("/ndk/usr/lib/aarch64-linux-android/34", lci.crt_dir.?);
    }
}

test "wasm emcc args: WebGL2 + proc-address + memory-growth + 512 KB stack (labelle-bgfx#8)" {
    // The bgfx-specific wasm settings are pinned here; `emLinkStep` itself is
    // typechecked against std.Build by compiling this file as a test target. bgfx
    // owns its WebGL2 context (no GLFW emulation / no asyncify), so the flag set is
    // WebGL2 + the GL proc-address helper + the backend-agnostic memory/stack args.
    try testing.expectEqualStrings("-sSTACK_SIZE=524288", wasm_stack_size_arg);
    try testing.expectEqualStrings("-sALLOW_MEMORY_GROWTH=1", wasm_allow_memory_growth_arg);
    try testing.expectEqualStrings("-sMIN_WEBGL_VERSION=2", wasm_min_webgl_arg);
    try testing.expectEqualStrings("-sMAX_WEBGL_VERSION=2", wasm_max_webgl_arg);
    try testing.expectEqualStrings("-sGL_ENABLE_GET_PROC_ADDRESS=1", wasm_gl_get_proc_address_arg);
}

test "wasm canvas-resizable pre-js: sets the flag labelle-web's shell reads (#130)" {
    // labelle-web's loader reads exactly `Module.labelleCanvasResizable === true`.
    try testing.expectEqualStrings("Module['labelleCanvasResizable'] = true;\n", wasm_canvas_resizable_pre_js);
    try testing.expect(std.mem.endsWith(u8, wasm_canvas_resizable_pre_js_name, ".js"));
    _ = &addCanvasResizablePreJs;
}

test "editor-preview exports: _main first (the flag REPLACES the default export list)" {
    // Spike-proven: -sEXPORTED_FUNCTIONS replaces emcc's default exports, so a
    // list without _main strips the entry point from the module.
    try testing.expect(std.mem.startsWith(u8, wasm_editor_exported_functions_arg, "-sEXPORTED_FUNCTIONS=_main,"));
}

test "editor-preview exports: every editor_* contract symbol is in the list" {
    // Contract v1.1: `_editor_set_state` joins the v1.0 set (appended last).
    // Contract v1.2: `_editor_load_animation_def` (studio#24 animation
    // hot-reload) joins, appended last again.
    // Contract v1.3: `_editor_reload_prefab` (studio#24 prefab hot-reload)
    // joins, appended last again.
    const contract = [_][]const u8{
        "_editor_alloc",               "_editor_free",
        "_editor_pause",               "_editor_step",
        "_editor_set_scene",           "_editor_load_scene",
        "_editor_set_entity_position", "_editor_pick",
        "_editor_scene_digest",        "_editor_set_camera",
        "_editor_release_camera",      "_editor_set_state",
        "_editor_load_animation_def",  "_editor_reload_prefab",
    };
    for (contract) |sym| {
        try testing.expect(std.mem.indexOf(u8, wasm_editor_exported_functions_arg, sym) != null);
    }
    // ccall/cwrap for the JS driver; HEAPU8 required with ALLOW_MEMORY_GROWTH
    // on emcc 4.x (view re-created after growth).
    try testing.expectEqualStrings(
        "-sEXPORTED_RUNTIME_METHODS=ccall,cwrap,HEAPU8",
        wasm_editor_exported_runtime_methods_arg,
    );
}

test "editor-preview defaults OFF: a pre-preview HookContext/EmLinkOptions literal still coerces" {
    // Back-compat gate: generated build.zigs that predate the field (every
    // non-preview build, and every build from an assembler < 0.74.0) omit
    // `.editor_preview` — the default must be false in BOTH structs so those
    // literals keep compiling and the exports stay off the link line (emcc
    // errors on missing exported symbols otherwise).
    const ctx: HookContext = .{
        .manifest_version = HOOK_ABI_VERSION,
        .backend_dep = undefined,
        .root_module = undefined,
        .root_artifact = undefined,
        .target = undefined,
        .optimize = .debug,
        .platform = .wasm,
        .ios_sdk_path = null,
        .android_target_sdk = null,
    };
    try testing.expect(!ctx.editor_preview);
    try testing.expect(!ctx.wasm_threads);
    const opts: EmLinkOptions = .{
        .optimize = .debug,
        .lib_main = undefined,
        .lib_backend = undefined,
        .emsdk = undefined,
    };
    try testing.expect(!opts.editor_preview);
    try testing.expect(!opts.wasm_threads);
}

test "wasm link opt: default keeps the pre-#208 production link args, in order" {
    const Case = struct { mode: std.lang.Optimize, want: []const []const u8 };
    const cases = [_]Case{
        .{ .mode = .debug, .want = &.{ "-Og", "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1", "-sUSE_OFFSET_CONVERTER=1" } },
        .{ .mode = .safe, .want = &.{ "-sASSERTIONS=1", "-O3" } },
        .{ .mode = .fast, .want = &.{ "-sASSERTIONS=0", "-O3" } },
        .{ .mode = .small, .want = &.{ "-sASSERTIONS=0", "-Oz" } },
    };
    for (cases) |c| {
        const got = emccOptimizeArgs(c.mode, .default);
        try testing.expectEqualDeep(c.want, got.slice());
    }
}

test "wasm debug link enables the offset converter only in Debug (#267)" {
    // bx's Debug memory tracking calls __builtin_return_address, which aborts
    // at runtime on emscripten without -sUSE_OFFSET_CONVERTER.
    try testing.expectEqualStrings("-sUSE_OFFSET_CONVERTER=1", wasm_debug_offset_converter_arg);
    const has = struct {
        fn f(args: []const []const u8) bool {
            for (args) |a| if (std.mem.eql(u8, a, wasm_debug_offset_converter_arg)) return true;
            return false;
        }
    }.f;
    try testing.expect(has(emccOptimizeArgs(.debug, .default).slice()));
    try testing.expect(has(emccOptimizeArgs(.debug, .O1).slice()));
    try testing.expect(!has(emccOptimizeArgs(.safe, .default).slice()));
    try testing.expect(!has(emccOptimizeArgs(.fast, .default).slice()));
    try testing.expect(!has(emccOptimizeArgs(.small, .default).slice()));
}

test "wasm link opt: an explicit level changes only -O; safety flags follow the Zig mode" {
    // ReleaseSafe at O1 keeps assertions (the CI/preview profile).
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-sASSERTIONS=1", "-O1" }), emccOptimizeArgs(.safe, .O1).slice());
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-sASSERTIONS=0", "-O1" }), emccOptimizeArgs(.fast, .O1).slice());
    // An explicit O3 on ReleaseSmall overrides the -Oz mapping.
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-sASSERTIONS=0", "-O3" }), emccOptimizeArgs(.small, .O3).slice());
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "-O1", "-sSAFE_HEAP=1", "-sSTACK_OVERFLOW_CHECK=1", "-sUSE_OFFSET_CONVERTER=1" }), emccOptimizeArgs(.debug, .O1).slice());
    inline for (@typeInfo(WasmLinkOpt).@"enum".field_names) |name| {
        const lvl = @field(WasmLinkOpt, name);
        if (lvl != .default) try testing.expectEqualStrings("-" ++ name, emccOptArg(.safe, lvl));
    }
}

test "wasm link opt: parse the LABELLE_WASM_LINK_OPT value" {
    try testing.expectEqual(WasmLinkOpt.default, try parseWasmLinkOpt(null));
    try testing.expectEqual(WasmLinkOpt.default, try parseWasmLinkOpt(""));
    try testing.expectEqual(WasmLinkOpt.default, try parseWasmLinkOpt("  "));
    try testing.expectEqual(WasmLinkOpt.default, try parseWasmLinkOpt("default"));
    try testing.expectEqual(WasmLinkOpt.O1, try parseWasmLinkOpt("O1"));
    try testing.expectEqual(WasmLinkOpt.Oz, try parseWasmLinkOpt(" Oz\n"));
    try testing.expectError(error.InvalidWasmLinkOpt, parseWasmLinkOpt("-O1"));
    try testing.expectError(error.InvalidWasmLinkOpt, parseWasmLinkOpt("o1"));
    try testing.expectError(error.InvalidWasmLinkOpt, parseWasmLinkOpt("fast"));
}

test "wasm link opt: an EmLinkOptions literal without the field keeps the default" {
    const opts: EmLinkOptions = .{
        .optimize = .safe,
        .lib_main = undefined,
        .lib_backend = undefined,
        .emsdk = undefined,
    };
    try testing.expectEqual(WasmLinkOpt.default, opts.link_opt);
}

test "wasm threads: the link gets the pthread args only when threaded" {
    // emLinkStep adds exactly `pthreadArgs(options.wasm_threads)`.
    try testing.expectEqual(@as(usize, 0), pthreadArgs(false).len);
    try testing.expectEqualSlices([]const u8, &wasm_pthread_args, pthreadArgs(true));
}

test "wasm threads: -pthread plus a pre-started worker pool (labelle-web#24)" {
    // `-pthread` is what links the threaded runtime; without the pool,
    // `std.Thread.spawn` would wait for the main loop to create a worker.
    try testing.expectEqualStrings("-pthread", wasm_pthread_args[0]);
    try testing.expect(std.mem.startsWith(u8, wasm_pthread_args[1], "-sPTHREAD_POOL_SIZE="));
}

test "emToolPath: EMSDK unset → emsdk dependency (behavior byte-identical to pre-#535)" {
    const Fs = struct {
        fn exists(_: @This(), _: []const u8) bool {
            return true; // even if "everything exists", a null env must NOT go managed
        }
    };
    switch (emToolPath(testing.allocator, null, "emcc", Fs{})) {
        .dep => {}, // no allocation happens on this path — nothing to free
        .managed => |p| {
            p.deinit(testing.allocator);
            return error.TestUnexpectedManaged;
        },
    }
}

test "emToolPath: empty EMSDK → emsdk dependency (treated as unset)" {
    const Fs = struct {
        fn exists(_: @This(), _: []const u8) bool {
            return true;
        }
    };
    switch (emToolPath(testing.allocator, "", "emcc", Fs{})) {
        .dep => {},
        .managed => |p| {
            p.deinit(testing.allocator);
            return error.TestUnexpectedManaged;
        },
    }
}

test "emToolPath: EMSDK set + tool present on disk → managed absolute path" {
    // Fake fs where only the managed emcc under the studio root (and its
    // activation marker) exist — mirrors the cli#283 layout
    // `<EMSDK>/upstream/emscripten/emcc` + `<EMSDK>/.emscripten`.
    const Fs = struct {
        fn exists(_: @This(), path: []const u8) bool {
            return (std.mem.endsWith(u8, path, "emcc") and
                std.mem.indexOf(u8, path, "upstream") != null) or
                std.mem.endsWith(u8, path, ".emscripten") or std.mem.endsWith(u8, path, "include");
        }
    };
    const root = "/home/u/.labelle/emsdk/4.0.0";
    switch (emToolPath(testing.allocator, root, "emcc", Fs{})) {
        .managed => |p| {
            defer p.deinit(testing.allocator);
            const expected = try std.fs.path.join(
                testing.allocator,
                &.{ root, "upstream", "emscripten", "emcc" },
            );
            defer testing.allocator.free(expected);
            try testing.expectEqualStrings(expected, p.tool);
        },
        .dep => return error.TestExpectedManaged,
    }
}

test "emToolPath: Windows tool name (emcc.bat) flows through → managed abs path" {
    // On Windows `emTool` resolves `tool` to `emcc.bat`; the pure helper must
    // probe/return that exact name (Windows can't exec the extensionless wrapper).
    const Fs = struct {
        fn exists(_: @This(), path: []const u8) bool {
            return std.mem.endsWith(u8, path, "emcc.bat") or
                std.mem.endsWith(u8, path, ".emscripten") or std.mem.endsWith(u8, path, "include");
        }
    };
    const root = "C:/Users/u/.labelle/emsdk/4.0.0";
    switch (emToolPath(testing.allocator, root, "emcc.bat", Fs{})) {
        .managed => |p| {
            defer p.deinit(testing.allocator);
            try testing.expect(std.mem.endsWith(u8, p.tool, "emcc.bat"));
        },
        .dep => return error.TestExpectedManaged,
    }
}

test "emToolPath: EMSDK set but tool missing on disk → falls back to dep" {
    // The override is opt-in AND verified: a stale/incomplete EMSDK must not
    // shadow the working dependency.
    const Fs = struct {
        fn exists(_: @This(), _: []const u8) bool {
            return false;
        }
    };
    switch (emToolPath(testing.allocator, "/nonexistent/emsdk", "emcc", Fs{})) {
        .dep => {}, // helper frees the constructed path internally
        .managed => |p| {
            p.deinit(testing.allocator);
            return error.TestUnexpectedManaged;
        },
    }
}

test "emToolPath: managed emcc runs under THAT emsdk's .emscripten (#161)" {
    // An activated external emsdk. The EM_CONFIG must name the same root's
    // `.emscripten`, never some other SDK's (e.g. an inherited EM_CONFIG).
    const Fs = struct {
        fn exists(_: @This(), path: []const u8) bool {
            return std.mem.endsWith(u8, path, "emcc") or std.mem.endsWith(u8, path, ".emscripten") or
                std.mem.endsWith(u8, path, "include");
        }
    };
    const root = "/home/u/.cache/labelle-web/emsdk/v1/x86_64-linux/4.0.9-tag";
    switch (emToolPath(testing.allocator, root, "emcc", Fs{})) {
        .managed => |p| {
            defer p.deinit(testing.allocator);
            const expected = try std.fs.path.join(testing.allocator, &.{ root, ".emscripten" });
            defer testing.allocator.free(expected);
            try testing.expectEqualStrings(expected, p.em_config);
            // Same emsdk for both: the config sits at the root of the emcc's emsdk.
            try testing.expect(std.mem.startsWith(u8, p.tool, root));
        },
        .dep => return error.TestExpectedManaged,
    }
}

test "emToolPath: emcc present but EMSDK not activated (no .emscripten) → dep (#161)" {
    // Installed but not activated: pinning EM_CONFIG to a missing file would run
    // emcc without its config, so this EMSDK is not usable (same rule as
    // build.zig's emsdk_source.resolve).
    const Fs = struct {
        fn exists(_: @This(), path: []const u8) bool {
            return std.mem.endsWith(u8, path, "emcc");
        }
    };
    switch (emToolPath(testing.allocator, "/opt/emsdk", "emcc", Fs{})) {
        .dep => {}, // both constructed paths are freed internally
        .managed => |p| {
            p.deinit(testing.allocator);
            return error.TestUnexpectedManaged;
        },
    }
}

test "emToolPath: emcc + .emscripten without a sysroot under the emsdk is enough (assembler#823)" {
    // The WASM builder image: /opt/emsdk has no upstream/emscripten/cache (its
    // cache is EM_CACHE), and a cold cache has no sysroot yet. build.zig's
    // emsdk_source.resolve takes this EMSDK and fills the sysroot, so the link
    // must take it too. Before #823 both fell back to the package.
    const Fs = struct {
        fn exists(_: @This(), path: []const u8) bool {
            return std.mem.endsWith(u8, path, "emcc") or std.mem.endsWith(u8, path, ".emscripten");
        }
    };
    switch (emToolPath(testing.allocator, "/opt/emsdk", "emcc", Fs{})) {
        .managed => |p| p.deinit(testing.allocator),
        .dep => return error.TestExpectedManaged,
    }
}

test "needsDepActivation: a valid EMSDK never activates (or downloads) the package (#163)" {
    // The whole point of #159/#161: with a usable external EMSDK the package is
    // never touched, whether or not it happens to be activated.
    try testing.expect(!needsDepActivation(.managed, false));
    try testing.expect(!needsDepActivation(.managed, true));
}

test "needsDepActivation: the dependency fallback activates only while unactivated (#163)" {
    try testing.expect(needsDepActivation(.dep, false));
    // Already activated (the assembler preflight's instructions were followed,
    // or a cached package): no step, no extra work.
    try testing.expect(!needsDepActivation(.dep, true));
}

test "the hook's activate step is named for the external-EMSDK CI gate (#163)" {
    // CI's external job fails on any "(zig-pkg emsdk)" step, and the fallback
    // job requires this exact name to have run. Keep both in sync.
    try testing.expect(std.mem.indexOf(u8, dep_activate_step_name, "(zig-pkg emsdk)") != null);
    try testing.expect(std.mem.indexOf(u8, dep_activate_step_name, "activate") != null);
    try testing.expect(std.mem.indexOf(u8, dep_activate_step_name, "install") == null);
}

test "emcc environment excludes CI identity and retains toolchain inputs" {
    for ([_][]const u8{ "CI_JOB_ID", "CI_JOB_TOKEN", "CI_PIPELINE_ID", "GITHUB_RUN_ID", "PWD", "EM_CONFIG" }) |key| {
        try std.testing.expect(!emccEnvironmentKey(key));
    }
    for ([_][]const u8{ "Path", "SystemRoot", "HOME", "TMPDIR", "EMCC_CFLAGS", "EM_CACHE", "LLVM_ROOT", "BINARYEN_ROOT", "NODE_OPTIONS", "PYTHONPATH", "SOURCE_DATE_EPOCH" }) |key| {
        try std.testing.expect(emccEnvironmentKey(key));
    }
}

test "selectGreatestValidNdk: a stray dir doesn't shadow a valid older NDK" {
    const c1 = [_]NdkCandidate{
        .{ .name = "25.2.9519653", .has_sysroot = true },
        .{ .name = "26.1.10909125", .has_sysroot = true },
        .{ .name = "27.0.0", .has_sysroot = false },
    };
    try testing.expectEqualStrings("26.1.10909125", selectGreatestValidNdk(&c1).?);
    try testing.expectEqual(@as(?[]const u8, null), selectGreatestValidNdk(&.{}));
}

// ── unifyOntoPluginInstance (labelle-cli#405 D11) ──────────────────────────

const FakeMod = struct {
    import_table: std.StringArrayHashMapUnmanaged(*FakeMod) = .empty,
    is_instance: bool = false,

    fn isInstance(m: *FakeMod) bool {
        return m.is_instance;
    }

    fn import(m: *FakeMod, name: []const u8, dep: *FakeMod) !void {
        try m.import_table.put(testing.allocator, name, dep);
    }

    fn deinit(m: *FakeMod) void {
        m.import_table.deinit(testing.allocator);
    }
};

fn unifyFake(root: *FakeMod) ?*FakeMod {
    return unifyOntoPluginInstance(FakeMod, testing.allocator, root, android_plugin_alias, &FakeMod.isInstance);
}

test "unifyOntoPluginInstance: the root's `android` plugin replaces the backend's copy everywhere" {
    // The generated android `.so`: root imports the plugin under its plugin
    // name and the backend modules; bgfx's gfx/audio/android_app import bgfx's
    // own `labelle_android`, one of them through a nested module.
    var own: FakeMod = .{ .is_instance = true };
    var plugin: FakeMod = .{ .is_instance = true };
    var gfx: FakeMod = .{};
    var audio: FakeMod = .{};
    var app: FakeMod = .{};
    var nested: FakeMod = .{};
    var root: FakeMod = .{};
    defer for ([_]*FakeMod{ &own, &plugin, &gfx, &audio, &app, &nested, &root }) |m| m.deinit();

    try root.import("backend_gfx", &gfx);
    try root.import("backend_audio", &audio);
    try root.import("backend_app", &app);
    try root.import("android", &plugin);
    try gfx.import("labelle_android", &own);
    try audio.import("labelle_android", &own);
    try app.import("shell", &nested);
    try nested.import("labelle_android", &own);

    try testing.expectEqualStrings("android", android_plugin_alias);
    try testing.expectEqual(@as(?*FakeMod, &plugin), unifyFake(&root));
    try testing.expectEqual(&plugin, gfx.import_table.get("labelle_android").?);
    try testing.expectEqual(&plugin, audio.import_table.get("labelle_android").?);
    try testing.expectEqual(&plugin, nested.import_table.get("labelle_android").?);
    try testing.expectEqual(&plugin, root.import_table.get("android").?);
    // Rewrites only: no import added or dropped.
    try testing.expectEqual(@as(usize, 4), root.import_table.count());
    try testing.expectEqual(@as(usize, 1), gfx.import_table.count());
}

test "unifyOntoPluginInstance: no plugin on root → graph untouched" {
    var own: FakeMod = .{ .is_instance = true };
    var gfx: FakeMod = .{};
    var root: FakeMod = .{};
    defer for ([_]*FakeMod{ &own, &gfx, &root }) |m| m.deinit();

    try root.import("backend_gfx", &gfx);
    try gfx.import("labelle_android", &own);

    try testing.expectEqual(@as(?*FakeMod, null), unifyFake(&root));
    try testing.expectEqual(&own, gfx.import_table.get("labelle_android").?);
}

test "unifyOntoPluginInstance: an unrelated labelle_android elsewhere, no plugin import on root → no-op" {
    // Another dependency exports its own labelle_android copy, reachable from
    // the root, but the root does not import the `android` plugin. Neither
    // copy may become the target.
    var own: FakeMod = .{ .is_instance = true };
    var other: FakeMod = .{ .is_instance = true };
    var gfx: FakeMod = .{};
    var some_plugin: FakeMod = .{};
    var root: FakeMod = .{};
    defer for ([_]*FakeMod{ &own, &other, &gfx, &some_plugin, &root }) |m| m.deinit();

    try root.import("backend_gfx", &gfx);
    try root.import("some_plugin", &some_plugin);
    try gfx.import("labelle_android", &own);
    try some_plugin.import("labelle_android", &other);

    try testing.expectEqual(@as(?*FakeMod, null), unifyFake(&root));
    try testing.expectEqual(&own, gfx.import_table.get("labelle_android").?);
    try testing.expectEqual(&other, some_plugin.import_table.get("labelle_android").?);
}

test "unifyOntoPluginInstance: a root `android` import that is not an instance → no-op" {
    var own: FakeMod = .{ .is_instance = true };
    var not_la: FakeMod = .{};
    var gfx: FakeMod = .{};
    var root: FakeMod = .{};
    defer for ([_]*FakeMod{ &own, &not_la, &gfx, &root }) |m| m.deinit();

    try root.import("backend_gfx", &gfx);
    try root.import("android", &not_la);
    try gfx.import("labelle_android", &own);

    try testing.expectEqual(@as(?*FakeMod, null), unifyFake(&root));
    try testing.expectEqual(&own, gfx.import_table.get("labelle_android").?);
}

test "unifyOntoPluginInstance: a cyclic graph terminates" {
    var own: FakeMod = .{ .is_instance = true };
    var plugin: FakeMod = .{ .is_instance = true };
    var a: FakeMod = .{};
    var b: FakeMod = .{};
    var root: FakeMod = .{};
    defer for ([_]*FakeMod{ &own, &plugin, &a, &b, &root }) |m| m.deinit();

    try root.import("a", &a);
    try root.import("android", &plugin);
    try a.import("b", &b);
    try b.import("a", &a);
    try b.import("labelle_android", &own);

    try testing.expectEqual(@as(?*FakeMod, &plugin), unifyFake(&root));
    try testing.expectEqual(&plugin, b.import_table.get("labelle_android").?);
}
