/// NativeActivity input: the `AInputEvent` handler the bgfx Android shell
/// (`android_app.zig`) installs as `app.onInputEvent`. Split out of the shell
/// so the lifecycle file stays readable; it is part of the same `android_app`
/// module, so the `input` named import resolves here too.
const input = @import("input");
const core = @import("labelle-core");
const shell = @import("android_app.zig");
const android_touch = @import("android_touch.zig");

const android_app = shell.android_app;
const AInputEvent = shell.AInputEvent;

// ── AInputEvent types (android/input.h) ─────────────────────────────
const AINPUT_EVENT_TYPE_KEY: i32 = 1;
const AINPUT_EVENT_TYPE_MOTION: i32 = 2;

// ── AKeyEvent actions (android/input.h) ─────────────────────────────
const AKEY_EVENT_ACTION_DOWN: i32 = 0;
const AKEY_EVENT_ACTION_UP: i32 = 1;

// `AKEYCODE_BACK` — many controllers map the B / "circle" / select button to
// the system BACK key. If we leave that unconsumed, Android performs back
// navigation (the activity finishes — the game quits) the moment the player
// presses B. We consume BACK only when it originates from a gamepad source
// (so the real system BACK gesture/button is untouched). The B->BACK guard
// comes from assembler#248.
const AKEYCODE_BACK: i32 = 4;

// ── AInputEvent source classes/sources (android/input.h) ────────────
// A device's source is a bitmask; controllers expose GAMEPAD and/or
// JOYSTICK. Controller input itself belongs to the labelle-gamepad plugin,
// which takes it through the `core.android` listeners below; these masks only
// keep controller events out of text input and touch.
const AINPUT_SOURCE_GAMEPAD: i32 = 0x00000401;
const AINPUT_SOURCE_JOYSTICK: i32 = 0x01000010;

// ── AMotionEvent actions (android/input.h), masked ──────────────────
// The action values themselves live in `android_touch.zig`, with the logic
// that interprets them.
const AMOTION_EVENT_ACTION_MASK: i32 = 0xff;
// The pointer index an action refers to (the lifting finger for POINTER_UP) is
// packed into the high byte of the raw (unmasked) action.
const AMOTION_EVENT_ACTION_POINTER_INDEX_MASK: i32 = 0xff00;
const AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT: u5 = 8;

// ── NDK input functions (libandroid) ────────────────────────────────
extern fn AInputEvent_getType(event: *AInputEvent) i32;
extern fn AInputEvent_getSource(event: *AInputEvent) i32;
extern fn AMotionEvent_getAction(event: *AInputEvent) i32;
extern fn AMotionEvent_getX(event: *AInputEvent, pointer_index: usize) f32;
extern fn AMotionEvent_getY(event: *AInputEvent, pointer_index: usize) f32;
extern fn AMotionEvent_getPointerCount(event: *AInputEvent) usize;
extern fn AMotionEvent_getPointerId(event: *AInputEvent, pointer_index: usize) i32;
extern fn AKeyEvent_getAction(event: *AInputEvent) i32;
extern fn AKeyEvent_getKeyCode(event: *AInputEvent) i32;
extern fn AKeyEvent_getMetaState(event: *AInputEvent) i32;

// ── Input: AInputEvent handler (touch + text) ─────────────
// Returns 1 ("handled") for events we consume, 0 otherwise so the glue lets
// the system process them. Keyboard KEY events go to a focused imgui text
// field first (`input.applyAndroidTextKey`); otherwise two paths:
//
//   * Touch (motion events from a touchscreen / mouse-like source) is mapped
//     to the backend's pointer model: the primary finger's (x, y) becomes
//     the mouse position and down/up drives mouse button 0, exactly how
//     `input.zig` reports the desktop mouse — so the engine's existing
//     mouse-driven UI/hit-testing sees touch with no engine-side changes.
//     Hover and other non-touch pointer actions are consumed but never reach
//     the touch state (`android_touch.zig`, #145); a hovering mouse or
//     stylus still moves the pointer position (#249).
//   * Controllers: the labelle-gamepad plugin reads them through the
//     `core.android` listeners. What it leaves unconsumed is kept away from
//     text input and touch here.
/// A finger went down since the shell last looked (`takeTap`). The shell
/// re-shows the on-screen keyboard on a tap while a text field still has
/// focus, after the player hid it with BACK or the keyboard's own button.
var tapped: bool = false;

/// Which finger is the primary pointer, across motion events (#145).
var touch_tracker: android_touch.Tracker = .{};

pub fn takeTap() bool {
    defer tapped = false;
    return tapped;
}

pub fn onInputEvent(app: *android_app, event: *AInputEvent) callconv(.c) c_int {
    _ = app;
    // Listeners registered with `core.android` (a plugin's input source,
    // labelle-bgfx#293) see every event first. One that consumes it ends
    // here: the event is reported handled and skips the paths below. With no
    // listener, or none consuming, this changes nothing. The generated build
    // swaps in the project's `.core_version`, which may predate
    // `core.android` (v3.1.0); with such a core this step is compiled out.
    if (comptime @hasDecl(core, "android")) {
        if (core.android.dispatchInputEvent(@ptrCast(event))) return 1;
    }
    const etype = AInputEvent_getType(event);
    const source = AInputEvent_getSource(event);

    if (etype == AINPUT_EVENT_TYPE_KEY) {
        const keycode = AKeyEvent_getKeyCode(event);
        const action = AKeyEvent_getAction(event);
        const from_pad = (source & AINPUT_SOURCE_GAMEPAD) == AINPUT_SOURCE_GAMEPAD or
            (source & AINPUT_SOURCE_JOYSTICK) == AINPUT_SOURCE_JOYSTICK;
        // The on-screen keyboard (or a hardware one) typing into a focused
        // imgui text field. A controller's DPAD/buttons never type.
        if (!from_pad and (action == AKEY_EVENT_ACTION_DOWN or action == AKEY_EVENT_ACTION_UP)) {
            if (input.applyAndroidTextKey(keycode, AKeyEvent_getMetaState(event), action == AKEY_EVENT_ACTION_DOWN)) return 1;
        }
        // Consume BACK when it comes from a gamepad/joystick (controllers map
        // B/select to AKEYCODE_BACK) so it doesn't quit the activity; leave
        // the genuine system BACK (touchscreen/system source) unhandled so it
        // still navigates. Other gamepad keys stay unconsumed (return 0) —
        // the system does nothing useful with BUTTON_*/DPAD_*, and consuming
        // them all would swallow HOME/volume on odd devices.
        if (keycode == AKEYCODE_BACK and from_pad) return 1;
        return 0;
    }

    if (etype != AINPUT_EVENT_TYPE_MOTION) return 0;

    // Joystick-source motion (sticks, triggers, hat) is a controller's, not a
    // pointer's: consume it so it never reaches touch.
    if ((source & AINPUT_SOURCE_JOYSTICK) == AINPUT_SOURCE_JOYSTICK) {
        return 1;
    }

    const raw_action = AMotionEvent_getAction(event);
    const action = raw_action & AMOTION_EVENT_ACTION_MASK;
    const action_index: usize = @intCast((raw_action & AMOTION_EVENT_ACTION_POINTER_INDEX_MASK) >> AMOTION_EVENT_ACTION_POINTER_INDEX_SHIFT);

    var pointers: [android_touch.max_pointers]android_touch.Pointer = undefined;
    const count = @min(AMotionEvent_getPointerCount(event), pointers.len);
    for (pointers[0..count], 0..) |*p, i| {
        p.* = .{
            .id = AMotionEvent_getPointerId(event, i),
            .x = AMotionEvent_getX(event, i),
            .y = AMotionEvent_getY(event, i),
        };
    }

    // `touch_tracker` decides what reaches the touch feed: hover / scroll /
    // mouse-button actions leave it alone (no UP or CANCEL would ever clear
    // them), and the primary pointer follows its finger by pointer id, with a
    // remaining finger promoted when it lifts (#145).
    const u = touch_tracker.apply(action, action_index, pointers[0..count]);
    // A hovering mouse or stylus moves the pointer, with no touch (#249).
    if (u.hover) |p| input.setHoverPointer(p.x, p.y);
    if (u.hover_exit) input.clearHover();
    if (!u.is_touch) return 1;

    // The primary pointer's position drives the pointer location.
    if (u.primary) |p| input.setTouchPointer(0, p.x, p.y, p.id);

    // Feed the FULL multi-touch set for the camera's pinch-zoom / two-finger /
    // one-finger-pan gestures (additive to the single-pointer mouse emulation
    // below). Empty on UP/CANCEL; on POINTER_UP the lifting finger is left out.
    var xs: [android_touch.max_pointers]f32 = undefined;
    var ys: [android_touch.max_pointers]f32 = undefined;
    for (u.touchSlice(), 0..) |p, i| {
        xs[i] = p.x;
        ys[i] = p.y;
    }
    input.setAndroidTouches(xs[0..u.touch_count], ys[0..u.touch_count]);

    // We model a single pointer (the primary finger). Only the FIRST finger
    // going down (ACTION_DOWN) and the LAST finger coming up (ACTION_UP /
    // CANCEL) change the down-state. POINTER_DOWN/POINTER_UP are secondary
    // fingers in a multi-touch gesture — a finger is still down, so they must
    // NOT release it; they only refresh the primary's position (done above).
    if (u.pressed) {
        input.setPointerDown(true);
        tapped = true;
    }
    if (u.released) {
        input.setPointerDown(false);
        input.clearTouch();
    }
    return 1;
}
