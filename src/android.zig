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
//! This is the bgfx-side adapter. Its one real field, `get_native_activity`,
//! reads the running `ANativeActivity*` from labelle-android's NativeActivity
//! runtime (>= 0.11.0, labelle-bgfx#303) through the runtime's C export
//! `labelle_platform_get_native_activity`. `gamepad_init` /
//! `gamepad_shutdown` are no-ops: gamepads belong to the labelle-gamepad
//! plugin (labelle-gamepad#1), and core keeps the two fields until v4.0.0.
//!
//! ## Wiring
//!
//! Generated bgfx-Android code calls `backendContext()` before the runtime's
//! loop starts: through labelle-assembler 0.144.x as
//! `engine.core.registerAndroidBackend(...)`, and from labelle-assembler#1002
//! on as `core.android.setNativeActivityProvider(...)`, gated on `@hasDecl`.
//! The runtime installs its own provider once `run` starts, which answers
//! the same pointer. Kept until bgfx can require an assembler that no longer
//! calls it.
//!
//! ## Gating
//!
//! Everything is gated behind `is_android`; the re-export from `input.zig` is
//! Android-only, so non-Android bgfx builds never construct this and reference
//! no Android symbol.

const core = @import("labelle-core");

fn noGamepadInit(_: ?*anyopaque) callconv(.c) void {}
fn noGamepadShutdown() callconv(.c) void {}

// labelle-android's runtime exports this C symbol; it returns the running
// `ANativeActivity*` (or null before the activity exists).
extern "c" fn labelle_platform_get_native_activity() ?*anyopaque;

/// `callconv(.c)` adapter for the seam's `get_native_activity`. Returns the
/// runtime's current activity. Core only hands this pointer to the engine's
/// immersive helper and to `nativeActivity()` readers, so it is sound. Returns
/// `null` before the runtime has an activity (core treats `null` as "nothing
/// to bind").
fn getNativeActivity() callconv(.c) ?*anyopaque {
    return labelle_platform_get_native_activity();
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
