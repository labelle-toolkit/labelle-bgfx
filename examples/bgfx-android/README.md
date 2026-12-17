# bgfx-on-Android example (#303)

On-device sibling of [`examples/bgfx`](../bgfx) — the bgfx backend running on
Android as a NativeActivity app. This is the end-to-end vehicle for phase 4 of
the bgfx-on-Android bring-up (#303): assembler `backend_bgfx_android` codegen →
`lib<name>.so` link → APK packaging → deploy + run on-device (packaging and
deploy now through the `android` provider).

## How it works

The project declares the `android` platform provider, labelle-android 0.11.0
(#303). `labelle-assembler generate --platform android` (0.144.0 or newer)
emits a `build.zig` that:

- runs the provider's `configure` (NDK sysroot, API level, native_app_glue)
  and forwards the result to the bgfx backend's build,
- fetches the bgfx backend for `aarch64-linux-android` (gfx/input/audio/window
  built Android-capable; zglfw — desktop-only — omitted; the NDK's
  `android_native_app_glue.c` compiled into `window`),
- injects labelle-android's module into bgfx's Android modules and the game
  root as `platform_provider`,
- builds the game as a **shared library** (`libgame.so`) and links the NDK
  libs (`android`, `log`, `EGL`, `GLESv3`, `m`, `dl`).

The generated `main.zig` **owns the `android_main` entry**: it registers
bgfx's `core.platform` surface hooks and touch listener, the game's init,
frame and surface-loss callbacks, and the keyboard and quit seams with
labelle-android's runtime, then hands it the loop (`android_app.run`).
(The bgfx desktop template keeps its linear `pub fn main()` loop — unchanged.)

## Run it on a device: the `android` provider

Use Zig 0.17.1 and labelle-cli 5.3.2 (assembler 0.144.0). The example
already pins [labelle-android 0.11.0](https://github.com/labelle-toolkit/labelle-android)
in `labelle.providers.lock`; `providers/android.json` holds the APK settings.

```sh
export ANDROID_HOME=~/Library/Android/sdk
labelle providers fetch                                 # verify and fetch the pinned provider
labelle android doctor                                  # SDK/NDK/JDK tools, checked
labelle run --platform=android                          # Debug: build → package → install → launch
labelle run --platform=android --optimize=ReleaseFast   # judge performance on this one only
labelle bundle --platform=android --build-number=1      # the release APK
adb logcat -s labelle BGFX      # "bgfx: surface created WxH" → "sprite shaders initialized"
```

`labelle build --platform=android` packages `zig-out/apk/game.apk` under
`.labelle/bgfx_android/` (the provider's `package` hook); `labelle run`
installs and launches it (the `deploy` hook). The generated `main` routes
`std.log` to logcat under the tag `labelle` in every optimize mode.

bgfx pins no labelle-android of its own (#303): the provider plugin is the
one copy in the build. [`test/android-provider`](../../test/android-provider)
is the CI fixture that checks the link.

## Build libgame.so by hand (what CI runs)

```sh
export ANDROID_HOME=~/Library/Android/sdk          # the NDK

# 1. Fetch the pinned provider and generate the Android build
labelle providers fetch
labelle generate --platform=android

# 2. Build libgame.so (aarch64 ELF shared object)
cd .labelle/bgfx_android && zig build
```

There is no standalone packaging script any more: the provider owns APK
packaging (`aapt2`, `zipalign`, `apksigner`, the generated
`AndroidManifest.xml`).

## Notes

- The bgfx shell exports the running activity (`labelle_bgfx_get_native_activity`);
  `src/android.zig` hands it to labelle-core's Android backend seam, which the
  engine/core Android paths go through. Gamepads come from the labelle-gamepad
  plugin.
- Run with the device **awake and unlocked** — a dozing screen never creates
  the foreground surface, so `INIT_WINDOW`/bgfx-init never fires: the activity
  gets `Resume` → `Pause` → `Stop` within ~150 ms and then just sits there, alive
  and blank. It is easy to cause by accident: a cold build takes longer than the
  default 30 s screen-off timeout, so the screen is off again by the time the CLI
  launches the app, and `svc power stayon usb` alone does not prevent it on
  Samsung. For a test session:
  `adb shell settings put system screen_off_timeout 1800000` (restore it after),
  then `adb shell input keyevent KEYCODE_WAKEUP && adb shell wm dismiss-keyguard`.
- A scene the engine rejects **aborts in `gameInit`** (SIGABRT ~2 s after launch,
  "app has a bug" dialog). The reason is one `E/labelle` line above the
  tombstone — e.g. `[unified-format] legacy "entities" key is no longer accepted`
  (labelle-bgfx#104 / #114). Read `adb logcat -b crash` for the backtrace.
