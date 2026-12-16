# bgfx-on-Android example (#303)

On-device sibling of [`examples/bgfx`](../bgfx) — the bgfx backend running on
Android as a NativeActivity app. This is the end-to-end vehicle for phase 4 of
the bgfx-on-Android bring-up (#303): assembler `backend_bgfx_android` codegen →
`lib<name>.so` link → APK packaging → deploy + run on-device (packaging and
deploy now through the `android` provider).

## How it works

`labelle-assembler generate --platform android` emits a `build.zig` that:

- fetches the bgfx backend for `aarch64-linux-android` (gfx/input/audio/window
  built Android-capable; zglfw — desktop-only — omitted),
- pulls the `android_app` module (the hand-rolled NativeActivity glue +
  `android_native_app_glue.c`, exported via `backend_app`),
- builds the game as a **shared library** (`libgame.so`) and links the NDK
  libs (`android`, `log`, `EGL`, `GLESv3`, `m`, `dl`).

The generated `main.zig` **owns the `android_main` entry**: it registers a
one-shot engine-init callback (fired once bgfx is live on `INIT_WINDOW`) and a
per-frame tick callback with the bgfx shell, then hands the event/frame loop to
`android_app.run`. (The bgfx desktop template keeps its linear `pub fn main()`
loop — unchanged.)

## Run it on a device: the `android` provider

Use Zig 0.17.1 and labelle-cli 5.0.0 (assembler 0.128.0). The example
already pins [labelle-android 0.8.0](https://github.com/labelle-toolkit/labelle-android)
in `labelle.providers.lock`; `providers/android.json` holds the APK settings.

```sh
export ANDROID_HOME=~/Library/Android/sdk
labelle providers fetch                                 # verify and fetch the pinned provider
labelle android doctor                                  # SDK/NDK/JDK tools, checked
labelle run --platform=android                          # Debug: build → package → install → launch
labelle run --platform=android --optimize=ReleaseFast   # judge performance on this one only
labelle bundle --platform=android --build-number=1      # the release APK
adb logcat -s labelle BGFX      # "bgfx: INIT_WINDOW surface WxH" → "sprite shaders initialized"
```

`labelle build --platform=android` packages `zig-out/apk/game.apk` under
`.labelle/bgfx_android/` (the provider's `package` hook); `labelle run`
installs and launches it (the `deploy` hook). The generated `main` routes
`std.log` to logcat under the tag `labelle` in every optimize mode.

bgfx 0.44.0 pins the same labelle-android release. The provider plugin and
the backend still resolve to two `labelle_android` packages (the plugin is a
`.path` dependency, the backend's is url+hash), so bgfx's build hook points
the backend's imports at the plugin's module and the JNI C links once
(labelle-cli#405 D11). [`test/android-provider`](../../test/android-provider)
is the CI fixture for that.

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

- The bgfx shell exports the running activity (`labelle_bgfx_get_native_activity`)
  and links the gamepad JNI glue (`labelle_android_gamepad_init`/`_shutdown`);
  `src/android.zig` hands both to labelle-core's Android backend seam, which the
  engine/core Android paths go through.
  Gamepad detection is inert on bgfx-Android for now (a separate ticket).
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
