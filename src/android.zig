//! bgfx Android backend adapter for labelle-core's backend-agnostic JNI seam
//! (labelle-core#310, Stage 4).
//!
//! ## Why this exists
//!
//! The engine's `enableImmersiveMode()` routes its Android JNI calls through
//! an `AndroidBackendContext` vtable that the active backend **registers at
//! startup** (`labelle-core/src/android_backend.zig`). Whichever backend is
//! live must register one, or core does nothing on Android (no immersive
//! mode).
//!
//! This is the bgfx-side adapter. It builds the `AndroidBackendContext`
//! literal from the bgfx Android backend's own symbols:
//!
//!   * `get_native_activity` → a `callconv(.c)` accessor for the running
//!     `ANativeActivity*`. The bgfx NativeActivity shell
//!     (`android_app.zig`) owns that pointer (the native_app_glue hands it
//!     over as `app.activity`); the shell `@export`s it as the C symbol
//!     `labelle_bgfx_get_native_activity`, which this adapter declares
//!     `extern "c"`. A C symbol (rather than a Zig import of `android_app`)
//!     deliberately avoids a module cycle: the shell module imports `input`
//!     (this module's package), so `input` cannot import the shell back.
//!   * `gamepad_init` / `gamepad_shutdown` → no-ops. Gamepads belong to the
//!     labelle-gamepad plugin (labelle-gamepad#1), which finds the activity
//!     through core's `android` module. Core keeps the two fields until its
//!     v4.0.0, so the backend still fills them.
//!
//! ## Wiring
//!
//! The generated bgfx-Android `main.zig` calls
//! `engine.core.registerAndroidBackend(@import("backend_input").android.backendContext())`
//! ONCE at startup, from inside the shell's `init` callback
//! (assembler codegen, `lifecycle/callback.zig`).
//!
//! ## Gating
//!
//! Everything is gated behind `is_android`; the re-export from `input.zig` is
//! Android-only, so non-Android bgfx builds never construct this and reference
//! no Android symbol.

const core = @import("labelle-core");

fn noGamepadInit(_: ?*anyopaque) callconv(.c) void {}
fn noGamepadShutdown() callconv(.c) void {}

// The bgfx NativeActivity shell (`android_app.zig`) exports this C symbol; it
// returns the running `ANativeActivity*` the native_app_glue stashed (or null
// before the activity exists). Declared `extern "c"` to dodge a module cycle
// (the shell imports `input`, so `input` can't import the shell).
extern "c" fn labelle_bgfx_get_native_activity() ?*anyopaque;

/// `callconv(.c)` adapter for the seam's `get_native_activity`. Returns the
/// shell's stored activity. Core only hands this pointer to the engine's
/// immersive helper and to `nativeActivity()` readers, so it is sound. Returns `null` before the glue has handed
/// the shell a running activity (core treats `null` as "nothing to bind").
fn getNativeActivity() callconv(.c) ?*anyopaque {
    return labelle_bgfx_get_native_activity();
}

/// Build the `AndroidBackendContext` the bgfx backend hands to core. Referenced
/// only from the generated bgfx-Android `main.zig` (via
/// `@import("backend_input").android.backendContext()`); core then routes its
/// Android JNI calls (immersive-mode activity lookup)
/// through these pointers. See the module header for the lifecycle contract.
pub fn backendContext() core.AndroidBackendContext {
    return .{
        .get_native_activity = &getNativeActivity,
        .gamepad_init = &noGamepadInit,
        .gamepad_shutdown = &noGamepadShutdown,
    };
}
