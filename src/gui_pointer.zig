//! Where Dear ImGui should see a touch pointer (labelle-bgfx#202).
//!
//! On touch the pointer only exists while a finger is down. Once it lifts,
//! ImGui must be told the mouse is gone — its convention is a position of
//! `-FLT_MAX` — or it keeps hovering the lift point: tooltips stay open and
//! the last-tapped button stays highlighted until the next touch elsewhere.
//! The frame that carries the release must still report the real position,
//! or ImGui would not register the click on the item under the finger, so the
//! pointer goes away only from the frame after the release.
const std = @import("std");

/// ImGui's "no mouse" coordinate (`-FLT_MAX`).
pub const absent: f32 = -std.math.floatMax(f32);

pub const Pos = struct { x: f32, y: f32 };

/// The position to feed ImGui for a touch pointer at (`x`, `y`) that is
/// `down` this frame and was `down_prev` the frame before.
pub fn touchPos(down: bool, down_prev: bool, x: f32, y: f32) Pos {
    if (!down and !down_prev) return .{ .x = absent, .y = absent };
    return .{ .x = x, .y = y };
}

/// Like `touchPos`, for a pointer that may also be a hovering mouse or stylus
/// (Android, #249). While it `hovering`, the pointer is over the window with
/// no button down, so ImGui sees it where it is.
pub fn pointerPos(down: bool, down_prev: bool, hovering: bool, x: f32, y: f32) Pos {
    if (hovering) return .{ .x = x, .y = y };
    return touchPos(down, down_prev, x, y);
}

/// Whether a pending hover position may move the pointer this frame. Not on
/// the frame that carries a release: a stylus or mouse that lifts and hovers
/// before the next frame would otherwise move the release away from where it
/// lifted, and the click would miss the item under it (#249). The hover then
/// lands on the next frame.
pub fn hoverMovesPointer(down: bool, down_prev: bool, hovering: bool) bool {
    return hovering and !down and !down_prev;
}

/// Whether a touch end with `fingers_left` still down removes the pointer.
/// A pinch whose fingers all lift together ends with no tracked pointer, yet
/// the hover must still go; while a finger stays, ImGui keeps tracking it.
pub fn clearsOnTouchEnd(fingers_left: usize) bool {
    return fingers_left == 0;
}

test "a finger on the screen is reported where it is" {
    try std.testing.expectEqual(Pos{ .x = 10, .y = 20 }, touchPos(true, false, 10, 20));
    try std.testing.expectEqual(Pos{ .x = 10, .y = 20 }, touchPos(true, true, 10, 20));
}

test "the release frame keeps the lift point so the tap still clicks" {
    try std.testing.expectEqual(Pos{ .x = 10, .y = 20 }, touchPos(false, true, 10, 20));
}

test "after the release frame the pointer is gone" {
    try std.testing.expectEqual(Pos{ .x = absent, .y = absent }, touchPos(false, false, 10, 20));
}

test "a hovering mouse or stylus is reported where it is (#249)" {
    try std.testing.expectEqual(Pos{ .x = 10, .y = 20 }, pointerPos(false, false, true, 10, 20));
}

test "without hover the pointer follows the touch rules" {
    try std.testing.expectEqual(Pos{ .x = absent, .y = absent }, pointerPos(false, false, false, 10, 20));
    try std.testing.expectEqual(Pos{ .x = 10, .y = 20 }, pointerPos(false, true, false, 10, 20));
    try std.testing.expectEqual(Pos{ .x = 10, .y = 20 }, pointerPos(true, false, false, 10, 20));
}

test "a hover after a release waits until the release frame is done (#249)" {
    // Release frame: the lift position stays.
    try std.testing.expect(!hoverMovesPointer(false, true, true));
    // The frame after: the hover moves the pointer.
    try std.testing.expect(hoverMovesPointer(false, false, true));
    try std.testing.expect(!hoverMovesPointer(false, false, false));
}

test "a touch end that leaves no finger down clears the pointer (pinch end)" {
    try std.testing.expect(clearsOnTouchEnd(0));
}

test "a touch end with a finger still down keeps the pointer" {
    try std.testing.expect(!clearsOnTouchEnd(1));
    try std.testing.expect(!clearsOnTouchEnd(2));
}
