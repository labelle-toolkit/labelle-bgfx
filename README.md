# labelle-bgfx

The **bgfx** rendering backend for [labelle](https://github.com/labelle-toolkit),
extracted out-of-tree as a pluggable provider package (labelle-assembler epic #386).

bgfx is the first real backend to leave the assembler monorepo. It is
contract-conformed (`labelle-core`'s `assertBackend` / `assertWindow` /
`assertInput`) and manifest-driven (`backend.manifest.zon`), so the assembler
fetches it into its package cache and drives codegen entirely from the manifest
— no built-in enum branch required.

## Using it

Opt in explicitly via `backend_package`:

```zig
.{
    .name = "my_game",
    .backend_package = .{
        .name = "bgfx",
        .repo = "github.com/labelle-toolkit/labelle-bgfx",
        .version = "0.62.2",
    },
    // ...
}
```

**Zig 0.17.1 is required since v0.43.0.** Zig 0.16 is no longer supported; the
last 0.16 line (v0.42.x) stays on the
[`zig-0.16`](https://github.com/labelle-toolkit/labelle-bgfx/tree/zig-0.16) branch.

With labelle-assembler 0.154.0 or newer, a `.backend = .bgfx` line is not needed
next to it. Older assemblers need the line for games with their own shader
materials. On its own, the line gives you the version the assembler defaults to,
not this one.

### Platform requirements

Since the bgfx API 161 vendor (#119):

- **x86 / x86_64 CPUs need SSE4.2.** The vendored bx/bimg/bgfx C libraries are
  compiled with SSE4.2 enabled (bx's SIMD code requires it), whatever `-Dcpu`
  the game uses. A build for a generic x86 target still succeeds, but the
  binary dies with an illegal-instruction fault on a CPU without SSE4.2
  (pre-2008 Intel, pre-2011 AMD). ARM (Android, Apple Silicon) and wasm are
  unaffected.
- **Desktop OpenGL needs 4.3.** This matters only on the GL fallback: Windows
  or Linux when Vulkan fails to init, or an explicit `LABELLE_BGFX_RENDERER=opengl`.
  macOS uses Metal; Android and WebGL2 use GLES 3.0 and are unaffected.

## Custom mouse pointers

The window module exposes these optional backend APIs:

- `setCursorVisible(visible: bool) bool`: hide the system pointer for a
  game-drawn overlay, or restore it. Returns false when unsupported or no window
  exists. Calls before window creation are not queued.
- `isCursorOverWindow() bool`: true while a mouse/pen is over the focused
  desktop window or browser canvas. Browser touch input is excluded.
- `setCursorImage(width, height, rgba, hotspot_x, hotspot_y) bool`: desktop
  only. Install a native cursor from tightly packed RGBA8 pixels (top-left
  origin, hotspot inside the image). GLFW copies the pixels, so the native
  pointer avoids the render/display delay of a game-drawn overlay. Invalid
  input keeps the installed cursor. Returns false on web, Android or without a
  window.
- `clearCursorImage()`: restore the default cursor shape and free the image.
  Visibility is separate: call `setCursorVisible(true)` too if it was hidden.
  `closeWindow()` frees the image.

Game scripts should use the shared engine API, `game.setCursorVisible(...)`
and `game.isCursorOverWindow()`. The assembler binds these to the window after
initialization; core supplies safe false-returning defaults for older backends.
This requires the companion shared-cursor core, engine and assembler changes.

The `window` declarations here implement that optional core interface. Backend
standalone applications (including the examples below) may call them directly;
game scripts do not need a backend import.

Call from the window/draw thread, after initialization. Each frame, compute
`show = custom_cursor_enabled and window.isCursorOverWindow()`, then call
`window.setCursorVisible(!show)`. Draw the custom artwork **only if** the call
succeeds and `show` is true. Restore visibility before disabling/removing the
overlay; `closeWindow()` also restores it. This does not lock, warp or remap
input coordinates.

Draw last in screen space (e.g. ImGui's foreground draw list), outside the world
camera. Backend input coordinates are framebuffer pixels. Position the image at
`mouse_position - hotspot * scale`, scaling the artwork and hotspot equally;
never apply the world camera/letterbox transform to those coordinates. Keep
ImGui's built-in `MouseDrawCursor` disabled so it does not add a second pointer.
The game owns cursor art and scaling. On desktop, `setCursorImage` is the
native alternative to this overlay.

Desktop uses GLFW's hidden/normal modes. Web styles only `Module.canvas`, keeps
the surrounding page untouched, and restores the previous inline cursor value
and CSS priority. Resize does not replace this style. Android and surfaceless
runs return false without modifying input.

Examples (C toggles the custom pointer, mouse press turns it red):

```sh
zig build cursor-example
zig build -Dtarget=wasm32-emscripten wasm-example
```

The examples share `example/cursor_overlay.zig`, a triangle with its tip exactly
at the click hotspot. The web example must be served over HTTP and opened in a
WebGL2-capable browser. Try moving out of the canvas, switching focus, resizing,
and changing display scale; the default pointer should return outside the game
and when C disables the overlay.

Validation:

```sh
node --test test/web_cursor_test.js
# Real GLFW mode changes under an X11 display (no GPU needed by this test):
LABELLE_TEST_CURSOR_WINDOW=1 xvfb-run -a zig build test cursor-example-build
```

## WASM link optimization

The emcc link level is a separate setting from Zig's `-Doptimize` (#208).
Large games spend most of a release web build in emcc's `-O3` link (binaryen
over the whole module); CI and preview builds can link at `-O1` instead while
keeping the objects, assertions and pthread setup of the chosen Zig mode.

| `LABELLE_WASM_LINK_OPT` / `-Dwasm_link_opt` | emcc `-O` flag |
|---|---|
| unset, empty or `default` (production) | Debug `-Og`, ReleaseSmall `-Oz`, ReleaseSafe/ReleaseFast `-O3` (unchanged) |
| `O0`, `O1`, `O2`, `O3`, `Os`, `Oz` | that level, whatever the Zig mode |

- Set `LABELLE_WASM_LINK_OPT` in the environment of `labelle build`/`bundle`/
  `run` (or of `zig build` in the generated tree). The environment reaches the
  game's build, labelle-web's single-threaded fallback build at export, and
  labelle-web's `wasm-opt` pass, which uses the same level.
- `-Dwasm_link_opt=<level>` does the same on a direct `zig build` and wins
  over the environment.
- A value outside the table fails the build at configure time.
- Only the `-O` flag changes. ReleaseSafe still links with `-sASSERTIONS=1`
  (ReleaseFast/ReleaseSmall with `=0`), Debug keeps `-sSAFE_HEAP=1
  -sSTACK_OVERFLOW_CHECK=1`, and a threaded build keeps its pthread args.
- With the setting unset the link line is byte-for-byte the previous one, so
  production builds and their link cache are unaffected.

Recommended use: `LABELLE_WASM_LINK_OPT=O1` for CI and preview builds; leave it
unset for production/release bundles (or set `O3` to make that explicit).

```sh
LABELLE_WASM_LINK_OPT=O1 labelle bundle --platform=wasm --optimize=ReleaseSafe --output dist
zig build -Dtarget=wasm32-emscripten wasm-example -Dwasm_link_opt=O1
```

## Default renderer per platform

Windowed desktop policy lives in `src/renderer_select.zig` (`desktopPolicy`,
host-tested). `LABELLE_BGFX_RENDERER` (below) overrides the default everywhere.

| Platform | Default | If init fails |
|---|---|---|
| Windows | Vulkan (no Direct3D shader variants, #30) | retry OpenGL once |
| Linux | Vulkan (owner decision, #193) | retry OpenGL once |
| macOS | bgfx auto → Metal, by owner decision (the best renderer on macOS; never Vulkan) | fail |
| Headless / surfaceless | Vulkan (Windows/Linux), Metal (macOS) | fall back to the invisible-window path (then the windowed policy above) |
| Android | set by labelle-android (`LABELLE_BGFX_RENDERER`) | bgfx's internal fallback (`Init.fallback`, default on; GLES ranked first) |
| Web | bgfx auto → WebGL2 (OpenGLES) | fail |

The OpenGL retry is per platform, not per request: an explicit
`LABELLE_BGFX_RENDERER=vulkan` that fails on Windows or Linux also retries
OpenGL. Every init logs `requested=<X> actual=<Y>` (D4).

On Windows and Linux (windowed and surfaceless) bgfx's own `Init.fallback` is
turned off, for the first attempt and the OpenGL retry alike, so a failed
renderer returns to labelle's policy instead of bgfx silently starting another
backend (on Windows that would be Direct3D11, #194). As a second guard, every
init path treats an actual renderer without shipped shader variants as an init
failure: only Metal, Vulkan, OpenGLES and OpenGL have them. macOS, Android and
web keep bgfx's internal fallback.

## Gamepads

This backend has no gamepad code. A game that wants controllers declares the
[`labelle-gamepad`](https://github.com/labelle-toolkit/labelle-gamepad) plugin.
On Android every `AInputEvent` goes to the listeners registered with
`core.android`, which is how the plugin reads controllers. bgfx's own touch and
text listener stays last (#303), so the plugin sees controller events,
including BACK, before bgfx does.

## Web: browser storage comes from the provider

From 0.59.0, bgfx carries no browser persistence (#304). It no longer pins
[`labelle-web`](https://github.com/labelle-toolkit/labelle-web) or compiles its
IndexedDB bridge (`web_storage.c`). A wasm build of bgfx therefore never
fetches labelle-web.

A game that saves in the browser selects the Web platform provider instead:

- labelle-web >= 0.8.1 as a project plugin. Its `wire` compiles the bridge
  into the game once. 0.8.0 puts its bindings file in two modules of the
  game, which then does not compile.
- labelle-assembler with #998 and #1007 (after 0.145.0). The generated
  `main.zig` declares `DefaultStorage` and hands it the provider's bindings.
  0.144.0 and 0.145.0 forward this package's Android options to the wasm
  provider, and the build does not configure.
- labelle-engine >= 6.3.0 (`storage.DefaultWith`, engine#977).

**Migrating a wasm game that saves.** Before 0.59.0, the engine found the
bindings in `gfx.PersistentStorage`. A game that still relies on that (no Web
provider, an assembler without #998, or a direct
`engine.storage.Default(backend)` call) now fails to compile on wasm. The error
names the fix, and saves are never dropped silently:

1. Add `.{ .name = "web", .repo = "github.com/labelle-toolkit/labelle-web", .version = "0.8.1" }`
   to `.plugins`.
2. Use a labelle-assembler with #998 and #1007, and labelle-engine >= 6.3.0.
3. Open storage through `@import("root").DefaultStorage.init(allocator, .{ .app_id = ... })`.
   Keep the same `app_id`: the IndexedDB database name derives from it, so
   existing browser saves stay readable.

Games that do not save compile unchanged. Desktop and Android keep the engine's
file storage. Older bgfx releases still work with an older assembler, and
labelle-web skips its own bridge when such a bgfx already links one.

## Android: the platform provider

From 0.57.0, bgfx builds for Android only through the `android` platform
provider, [`labelle-android`](https://github.com/labelle-toolkit/labelle-android)
>= 0.11.0, with labelle-assembler >= 0.144.0 (platform provider contract v1,
labelle-assembler#996) and labelle-core >= 3.2.0 (`core.platform` and
`core.android`; an older core stops the Android build with that message). bgfx itself no longer depends on labelle-android, so
desktop and wasm builds never fetch it (#303).

- **NDK.** The provider resolves the NDK. The assembler forwards what it found
  to this package as `-Dandroid_ndk_sysroot`, `-Dandroid_api` and
  `-Dandroid_native_app_glue` (`.platform_options` in
  `backend.manifest.v2.zon`). Without them an Android build stops with a
  message naming the provider and the versions.
- **Runtime.** labelle-android's NativeActivity runtime owns `android_main`'s
  loop, surface ownership across activity instances (#143), launch-intent
  extras, the on-screen keyboard and quitting. bgfx registers
  `window.android_renderer_hooks` with `core.platform` and brings the surface
  up and down from them. The generated `main.zig` (`templates/android.txt`)
  wires both and checks the runtime's shape at comptime.
- **Services.** The AAudio output device, APK assets and the MediaCodec video
  and audio-track decoders come from the provider module, which the assembler
  injects into bgfx's Android modules as `platform_provider`
  (`src/platform_provider_stub.zig` stands in until then).
- **Symbols.** bgfx reads the runtime's `labelle_platform_*` accessors and
  exports its frame counter as `labelle_renderer_frames_presented` (it was
  `labelle_bgfx_frames_presented`).

| Path | Role |
|------|------|
| `backend.manifest.zon` | Codegen contract the assembler reads (run-loop style, templates, build fragments). |
| `build_fragments/`, `templates/` | build.zig fragments + main-loop templates spliced at codegen time. |
| `src/` | gfx / window / input / audio modules + the bgfx/glfw/Android glue. |
| `libs/miniaudio/` | desktop audio device backend. |

## Game-owned shader materials

`gfx.createShaderMaterial(core.shader_material.Descriptor)` creates an instance
from game-supplied **fragment** shader binaries. The backend supplies its existing
sprite vertex shader/layout. Assign the returned `Id` to `Material.shader`; a
non-`none` shader takes precedence over the curated effect field.

The renderer selects `glsl`, `essl`, `spv`, or `mtl`. Empty selected variants return
`error.Unsupported`; no other renderer's binary is substituted. Direct3D is not
advertised: this backend has no matching sprite vertex binary for it yet. The
binaries must come from the pinned bgfx shaderc (v14 container, bgfx API 175). Metal uses its
normal source-containing output, not an opaque precompiled metallib.

```zig
const sm = core.shader_material;
const id = try gfx.createShaderMaterial(.{
    .label = "color-mix",
    .shaders = .{ .spv = @embedFile("fs_color_mix.spv.bin") },
    .parameters = &.{
        .{ .name = "u_mix", .kind = .scalar, .defaults = &.{0.5} },
        .{ .name = "u_tint", .kind = .vec4, .defaults = &.{1, 0, 0, 1} },
    },
});
defer gfx.destroyShaderMaterial(id);
try gfx.setShaderParameter(id, "u_mix", &.{0.8});
// Render with Material{ .shader = id }.
```

Descriptor slices are borrowed only during creation. Each instance copies names,
parameter defaults and texture bindings; cached programs own their selected binary.
The label is diagnostic input and is not retained. Program cache identity includes
binary bytes, ordered parameter/texture schema, sampler modes and blend mode;
parameter values and texture IDs remain per-instance. Last-instance destruction
releases the program. All operations, including destruction, run on the render
thread.

Parameter `count` is an array-element count. Values are tightly packed:
`count * channels(kind)` floats. Scalar/vec2/vec3 values are zero-padded into vec4
registers for bgfx; declare corresponding shader uniforms as `vec4` arrays and
read the appropriate channels. Mat4 uses 16 column-major floats per element.
Defaults may be empty (all zeros); updates must have the exact shape and finite
values. Binding names, duplicate names, counts, capacity and reserved bgfx names
are checked by the core contract. There are at most 4096 live instances, 16 named
parameters, 4 auxiliary textures, and 64 uniform registers including the automatic
rect. Exhausted generations retire their slot rather than wrapping.

Creation also checks shader metadata and `getShaderUniforms`/`getUniformInfo`.
Every descriptor binding must survive shader compilation with matching type and
count. Misspelled, optimized-out, undeclared and incompatible bindings fail;
incompatible global bgfx uniform names are rejected across instances and against
the remaining curated programs. Do not declare unused parameters in a descriptor.

The shader may use these automatic bindings without listing them in the descriptor:

- `SAMPLER2D(s_tex, 0)` receives the sprite's texture and inherits its filter.
- `uniform vec4 u_material_rect` receives atlas UV bounds `{u0,v0,u1,v1}`.
  It may be absent or optimized out. Source flips retain positive atlas bounds.
- Auxiliary texture descriptors are ordered: entry 0 uses stage 1, entry 1 stage 2,
  and so on. Author `SAMPLER2D` declarations with those ordinals. Vulkan register
  metadata and Metal texture/sampler annotations are checked for agreement;
  reordered descriptors fail instead of silently sampling different images.
  GLSL/ESSL use bgfx's dynamic named sampler mapping. Point and linear modes both
  clamp at texture edges.

Texture IDs are borrowed backend IDs. Unloading a texture invalidates every
material binding to it before its pool slot is reused. Explicitly set a replacement
with `setShaderTexture`; an old binding never starts sampling a new occupant.
A stale material ID or invalidated texture draws the ordinary sprite. A missing
variant or failed synchronous shader/program creation returns an error. bgfx's
asynchronous renderer/driver compilation errors are reported through its callback;
a valid API handle is not a guarantee of successful later driver compilation.

`shutdownPrograms` destroys all instances and invalidates their IDs. Generation
counters survive shutdown, so old IDs cannot alias new instances after context
recreation. The window lifecycle enables `shaderMaterialSupported` only after a
successful context initialization. Hosts managing bgfx directly must call
`shaderMaterialContextStarted` after successful init and `shutdownPrograms` before
bgfx shutdown, then recreate their materials.

### Validation

`zig build test` includes the CPU ownership, validation, caching and lifecycle
suite; `zig build test-shader-material` runs it separately. The GPU-dependent
`zig build shader-material-probe` checks rendered independent instances, named
reflection, texture-unload/reuse fallback, state isolation and context recreation.
CI runs this probe in addition to the remaining curated-effect goldens. Visual
coverage for game-authored effects belongs in the game integration suite.

This branch needs the new core contract. Until a release containing it is pinned
in `build.zig.zon`, pass `-Dcore-source=/path/to/labelle-core/src/root.zig` for local
builds, or supply the generated game's unified core module.

## Material seam (curated per-draw effects, labelle-gfx#305)

bgfx implements the whole curated material set — `flash`, `palette_swap`,
`dissolve` and `outline` through the optional `drawTextureProMaterial` /
`materialSupported` contract decls in labelle-core. Every one is authored the same way as the GPU-YUV video one-off: a `.sc`
fragment shader (`src/shaders/fs_flash.sc`, `fs_palette.sc`, `fs_dissolve.sc`,
`fs_outline.sc`) compiled by bgfx `shaderc` to per-renderer
bytecode (Metal / SPIR-V / GLSL / ESSL) embedded in `src/shaders.zig`, built into
a program alongside the sprite program (`src/gfx/programs.zig`). Nothing here is
unimplemented; the only degrade-to-a-plain-sprite path left is a RENDERER-SPECIFIC
program failure (or a missing required input, below), and it degrades ONLY the
affected effect. See `RFC-MATERIAL-POSTFX.md` (labelle-gfx).

- **flash** — mixes the sprite texel toward an rgba colour by `amount`
  (`MaterialUniforms.scalar0`), preserving alpha (the GPU hit-flash).
- **palette_swap** — recolours a shared atlas: the texel's red channel is a
  palette index looked up in a LUT ramp bound from `MaterialUniforms.aux_texture`
  (`aux_count` entries). A zero/dead LUT handle degrades to a plain sprite.
- **dissolve** — threshold-based burn-away. Its noise texture is optional: no
  `aux_texture` (or a dead handle) falls back to built-in procedural noise, so
  this effect never degrades to a plain sprite.
- **outline** — composites a coloured border around the sprite's alpha edge.
### Regenerating the material shaders

The embedded bytecode in `src/shaders.zig` is produced offline (there is no
in-tree shader-compile build step; the sprite/YUV arrays are hand-committed the
same way). Build `shaderc` from the pinned zbgfx, then compile each shader for
`{linux/330, android/300_es, osx/metal, linux/spirv}` (shaderc since API 161 rejects GLSL profiles below 330):

```shell
# in the resolved zbgfx package dir:
zig build -Dwith_shaderc=true            # → zig-out/bin/shaderc
shaderc -f src/shaders/fs_flash.sc --type fragment --platform osx -p metal \
        --varyingdef src/shaders/varying.def.sc -i <zbgfx>/shaders -O 3 -o out.bin
# → convert each .bin to a `pub const fs_flash_<variant> = [_]u8{ … };` array.
```

### Headless golden (`zig build material-golden`)

`src/material_golden.zig` renders a fixed scene — a `flash` sprite (amount 0.6
toward red) + a `palette_swap` sprite (a 4-band index atlas recoloured through a
LUT) — **fully surfaceless** (Metal/Vulkan offscreen framebuffer, no window / no
display server, the `initHeadless` path) and captures a TGA. `zig build
material-golden` diffs it against the committed golden
(`test/golden/material_flash_palette.tga`) with a per-channel tolerance; CI runs
it on the macOS runner. After an intentional shader change, regenerate the golden
on a machine with a Metal/Vulkan device:

```shell
zig build material-golden-bless   # overwrites test/golden/material_flash_palette.tga
```

## Texture filtering seam (point/nearest sampling, #77)

Game textures upload with `SamplerFlags_UClamp | SamplerFlags_VClamp` and no
filter bits, which leaves bgfx on its default **bilinear** filter. That is
wrong for pixel art: a 16 px tile drawn at 2x out of a tightly packed atlas
blends its atlas neighbours along every edge, painting a seam grid over the
map. The fix is one flag pair — `SamplerFlags_MinPoint | SamplerFlags_MagPoint`,
the same ones `src/gfx/font.zig` has always used for the font atlas.

`src/gfx.zig` exposes that choice as `TextureFilter` (`.linear` / `.point`),
in two shapes:

| decl | scope |
|------|-------|
| `uploadTextureFiltered(decoded, .point)` | one texture, no global state |
| `setTextureFilter(.point)` / `textureFilter()` | the filter for subsequent unqualified creations — reaches `loadTexture` and `uploadCompressed`, whose signatures core's contract fixes |

**The default is `.linear`**, i.e. byte-identical sampler flags to before this
seam existed, so no existing game changes appearance. Only the two immutable
upload paths (`uploadTexture` / `uploadCompressed`) consult the filter; the
dynamic/YUV plane textures are the video sink and stay bilinear.

Reaching this from game code (`.filter = .point` on an atlas resource) needs a
matching field on labelle-core's texture-load seam — see #77.

## Headless runs (`LABELLE_HEADLESS=1`)

`--headless` (and `--uncapped` / `--ticks`, which imply it) has two
implementations, and the generated loop picks the first that works:

1. **surfaceless** (`window.initHeadless`, #36) — bgfx comes up with `nwh = null`
   and renders into an offscreen framebuffer. No window, **no display server**,
   so it is the one that works on a bare CI box. Needs a Vulkan/Metal device.
2. **invisible window** — an unmapped GLFW window with a real swapchain. Still
   needs a display server; used when (1) is unavailable or declined.

### Env knobs

| variable | effect |
|---|---|
| `LABELLE_HEADLESS_SURFACELESS=0` | Skip the surfaceless attempt and go straight to the invisible window (#61). Also accepts `false` / `no` / `off` / empty. |
| `LABELLE_BGFX_ASSERT=continue` | Log a failed bgfx debug assert and keep running instead of breaking. Default is to log **and** break — bgfx's own behaviour, minus the silence. |
| `LABELLE_BGFX_TRACE=1` | Mirror bgfx's internal trace stream to stderr. Very chatty; off by default. **Debug builds only** — bgfx gates `BX_TRACE` on `BGFX_CONFIG_DEBUG`, so it emits nothing to mirror in ReleaseSafe/ReleaseFast. |
| `LABELLE_BGFX_RENDERER=vulkan\|vk\|gles\|opengles\|opengl\|gl\|metal` | Request a renderer on every platform, read before each `bgfx.init` (#30, #176). Case-insensitive. Unset/empty keeps the platform default (Windows and Linux: Vulkan with an OpenGL retry; elsewhere bgfx auto-select; headless: Metal/Vulkan). An unknown value logs a warning and uses the default. Every init logs `bgfx: renderer requested=<X> actual=<Y>` and warns if bgfx fell back; a `Noop` start, or one on a renderer with no shipped shader variants (e.g. Direct3D), is treated as an init failure. `opengl`/`gles` skip the surfaceless headless attempt (no surfaceless GL path). |

### If a headless run dies with no output

It used to be possible for a bgfx assert to kill the process with
`STATUS_BREAKPOINT` (`0x80000003`, shown by the shell as `-2147483645`) and
**nothing on stdout or stderr**: bgfx's built-in callback routes its diagnostics
through `OutputDebugString`/`syslog` — invisible without a debugger — and then
calls `bx::debugBreak()`. Since #61 this backend installs its own callback
(`src/bgfx_callback.zig`), so the assert's file, line and message land on stderr
as `error(bgfx): FATAL …` first. If you see one, that message names the bug.

### Surfaceless probes

```shell
zig build headless-probe            # bgfx inits + reads back with no window (#36)
zig build mirror-probe              # render target → composite → capture (#36)
zig build screenshot-probe          # captureHeadless writes a valid TGA, overlay view included (#36, #68)
zig build surfaceless-scale-probe   # 512 quads + a view this backend doesn't own (#61)
```

All four run surfaceless and are wired into the display-less CI job.
`zig build windowed-screenshot-probe` is their windowed counterpart for #68: it
opens an invisible window, so it needs a display server and runs in the macOS
job. It checks that the windowed `--screenshot` (`requestScreenShot` on the
backbuffer) contains the Dear ImGui overlay's view as well as the scene.
`surfaceless-scale-probe` is the one that covers **scale** and **third-party
views** (Dear ImGui's overlay submits on its own bgfx view): the other three
render a small fixed scene and were green while a real game crashed two frames
into gameplay.

## Writing tests here: where a `test` block actually runs

**A `test` block in a file that is only ever `@import`ed does not run.** Zig
collects tests from the **root source file** of a test module, so a block
written in, say, `src/gfx/texture.zig` or `src/gfx/font.zig` compiles, is
reported by nothing, and passes forever — including when its assertion is
false. This has already produced dead tests in this repo; `src/gfx.zig`'s
sampler-filter test carries a comment explaining that it lives there, rather
than in `gfx/texture.zig`, precisely to be collected.

So, before writing a test, check `build.zig` for a `b.addTest` whose
`root_source_file` **is the file you are writing in**. If there isn't one:

- **Pure, dependency-free file?** Give it its own test artifact, the way
  `src/gfx/state.zig`, `src/gfx/astc.zig` and `src/video/web.zig` each
  have one.
- **File that pulls the module graph (zbgfx, the stb `@cImport`, shaders)?**
  Add a dedicated root file under `src/` that imports it and holds the blocks,
  then wire that as the artifact — `src/font_tests.zig` is the worked example.
  Note it is rooted at `src/`, not `src/gfx/`: a module rooted at
  `src/gfx/<file>.zig` puts the module path at `src/gfx/`, and
  `gfx/programs.zig`'s `@import("../shaders.zig")` then fails with *"import of
  file outside module path"*.

To confirm your tests are collected, put a deliberately failing block in the
file and run `zig build test`. If it passes, your tests are dead.

### Non-looping music / playlists

The exported `audio` module provides `setMusicLooping(id, false)` for music
loaded from disk, PCM, or `loadMusicAssetAsync`. Default looping is unchanged.
After `playMusic`, a non-looping track stops at EOF and `isMusicPlaying` reports
false. Track user pause/stop separately, since paused music also reports false.
Unload a finished track before loading the next to bound decoded PCM memory.
This is a backend audio extension, alongside the asset-loading API; it does not
require changing the portable core AudioInterface or the graphics dependency pair.
