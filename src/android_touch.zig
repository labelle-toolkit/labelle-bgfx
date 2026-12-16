//! Android touch: which motion events feed the touch state, and which finger
//! is the primary pointer (labelle-bgfx#145).
//!
//! `android_input_event.zig` reads the `AMotionEvent` and hands the masked
//! action, the action's pointer index and every pointer (id, x, y) to
//! `Tracker.apply`; the returned `Update` says what to push into `input.zig`.
//! Pure Zig (no NDK calls), so it is tested on the host.
//!
//! * Only touch actions (DOWN, MOVE, UP, CANCEL, POINTER_DOWN, POINTER_UP)
//!   reach the touch feed. A mouse or stylus also reports HOVER_ENTER/MOVE/
//!   EXIT, SCROLL and BUTTON_PRESS/RELEASE; no UP or CANCEL ever follows a
//!   hover, so feeding it left a phantom touch behind.
//! * HOVER_ENTER/MOVE still move the pointer (#249): a mouse or stylus over
//!   the window (Chromebook, desktop mode, emulator) reports its position in
//!   `Update.hover`, which the shell stores as a position only, with no touch
//!   and no button. HOVER_EXIT sets `Update.hover_exit`. While a finger is
//!   down the touch owns the pointer and hover is ignored.
//! * The primary pointer is tracked by pointer ID, not by index 0. Indices
//!   shift as fingers come and go; the ID stays with its finger. When the
//!   primary lifts while another finger stays down (POINTER_UP), the first
//!   remaining finger becomes the primary, so the position and id stored for
//!   the still-down pointer are a finger that is actually on the screen.
const std = @import("std");

// ── AMotionEvent actions (android/input.h), masked ──────────────────
pub const ACTION_DOWN: i32 = 0;
pub const ACTION_UP: i32 = 1;
pub const ACTION_MOVE: i32 = 2;
pub const ACTION_CANCEL: i32 = 3;
pub const ACTION_OUTSIDE: i32 = 4;
pub const ACTION_POINTER_DOWN: i32 = 5;
pub const ACTION_POINTER_UP: i32 = 6;
pub const ACTION_HOVER_MOVE: i32 = 7;
pub const ACTION_SCROLL: i32 = 8;
pub const ACTION_HOVER_ENTER: i32 = 9;
pub const ACTION_HOVER_EXIT: i32 = 10;
pub const ACTION_BUTTON_PRESS: i32 = 11;
pub const ACTION_BUTTON_RELEASE: i32 = 12;

/// Android reports at most this many pointers in one event (`MAX_POINTERS`
/// in the platform's input.h). The shell reads no more than this.
pub const max_pointers = 16;

pub const Pointer = struct { id: i32, x: f32, y: f32 };

pub const Update = struct {
    /// The primary pointer to store (`input.setTouchPointer`), or null to
    /// leave the stored one as it is.
    primary: ?Pointer = null,
    /// The fingers still on the screen (`input.setAndroidTouches`). Only
    /// meaningful when `is_touch`.
    touches: [max_pointers]Pointer = undefined,
    touch_count: usize = 0,
    /// The first finger went down: pointer down, and a tap for the shell.
    pressed: bool = false,
    /// The last finger lifted, or the gesture was cancelled: pointer up and
    /// the touch cleared.
    released: bool = false,
    /// False for actions that are not touch (hover, scroll, mouse buttons,
    /// outside): the touch feed must not change at all.
    is_touch: bool = false,
    /// A mouse or stylus hovering at this position (HOVER_ENTER/MOVE with no
    /// finger down): move the pointer only (`input.setHoverPointer`). Never
    /// set together with `is_touch`.
    hover: ?Pointer = null,
    /// The hovering mouse or stylus left the window (HOVER_EXIT with no
    /// finger down): the pointer is gone (`input.clearHover`).
    hover_exit: bool = false,

    pub fn touchSlice(self: *const Update) []const Pointer {
        return self.touches[0..self.touch_count];
    }
};

pub const Tracker = struct {
    /// ID of the finger that drives the pointer; null while no finger is down.
    primary_id: ?i32 = null,

    /// `action` is the masked action; `action_index` the pointer index packed
    /// into the raw action (the lifting finger for POINTER_UP). `pointers`
    /// holds every pointer in the event, in index order.
    pub fn apply(self: *Tracker, action: i32, action_index: usize, pointers: []const Pointer) Update {
        var u: Update = .{};
        switch (action) {
            ACTION_DOWN, ACTION_MOVE, ACTION_POINTER_DOWN, ACTION_POINTER_UP, ACTION_UP, ACTION_CANCEL => {},
            ACTION_HOVER_ENTER, ACTION_HOVER_MOVE => {
                // A finger on the screen owns the pointer.
                if (self.primary_id == null and pointers.len > 0) u.hover = pointers[0];
                return u;
            },
            ACTION_HOVER_EXIT => {
                u.hover_exit = self.primary_id == null;
                return u;
            },
            else => return u,
        }
        u.is_touch = true;

        const lifting: ?usize = if (action == ACTION_POINTER_UP) action_index else null;

        if (action == ACTION_DOWN) {
            // A new gesture: whatever was tracked before is stale.
            self.primary_id = if (pointers.len > 0) pointers[0].id else null;
            u.pressed = true;
        }

        // Find the primary by ID. If it lifts on POINTER_UP, or the event does
        // not carry it (a gesture that began before we saw its DOWN), promote
        // the first finger that stays down.
        var primary_index: ?usize = null;
        if (self.primary_id) |id| {
            for (pointers, 0..) |p, i| {
                if (p.id == id and (lifting == null or i != lifting.?)) {
                    primary_index = i;
                    break;
                }
            }
        }
        if (primary_index == null) {
            for (pointers, 0..) |_, i| {
                if (lifting == null or i != lifting.?) {
                    primary_index = i;
                    break;
                }
            }
        }
        if (primary_index) |i| {
            self.primary_id = pointers[i].id;
            u.primary = pointers[i];
        }

        if (action == ACTION_UP or action == ACTION_CANCEL) {
            // Every finger is gone. The position just stored stays readable
            // for the release frame, so a tap's final coordinate is observed.
            self.primary_id = null;
            u.released = true;
            return u;
        }

        for (pointers, 0..) |p, i| {
            if (u.touch_count == u.touches.len) break;
            if (lifting != null and i == lifting.?) continue; // this finger is lifting
            u.touches[u.touch_count] = p;
            u.touch_count += 1;
        }
        return u;
    }
};

// ── Tests ───────────────────────────────────────────────────────────

const testing = std.testing;

fn expectPrimary(u: Update, id: i32, x: f32, y: f32) !void {
    try testing.expectEqual(@as(?Pointer, .{ .id = id, .x = x, .y = y }), u.primary);
}

test "hover never reaches the touch feed" {
    var t: Tracker = .{};
    for ([_]i32{ ACTION_HOVER_ENTER, ACTION_HOVER_MOVE, ACTION_HOVER_EXIT }) |action| {
        const u = t.apply(action, 0, &.{.{ .id = 0, .x = 5, .y = 6 }});
        try testing.expect(!u.is_touch);
        try testing.expectEqual(@as(?Pointer, null), u.primary);
        try testing.expectEqual(@as(usize, 0), u.touch_count);
        try testing.expect(!u.pressed and !u.released);
    }
    try testing.expectEqual(@as(?i32, null), t.primary_id);
}

test "hover enter and move report the pointer position (#249)" {
    var t: Tracker = .{};
    var u = t.apply(ACTION_HOVER_ENTER, 0, &.{.{ .id = 0, .x = 5, .y = 6 }});
    try testing.expectEqual(@as(?Pointer, .{ .id = 0, .x = 5, .y = 6 }), u.hover);
    try testing.expect(!u.hover_exit);

    u = t.apply(ACTION_HOVER_MOVE, 0, &.{.{ .id = 0, .x = 7, .y = 8 }});
    try testing.expectEqual(@as(?Pointer, .{ .id = 0, .x = 7, .y = 8 }), u.hover);
    try testing.expect(!u.hover_exit);

    u = t.apply(ACTION_HOVER_EXIT, 0, &.{.{ .id = 0, .x = 7, .y = 8 }});
    try testing.expectEqual(@as(?Pointer, null), u.hover);
    try testing.expect(u.hover_exit);
}

test "a hover event with no pointer reports no position" {
    var t: Tracker = .{};
    const u = t.apply(ACTION_HOVER_MOVE, 0, &.{});
    try testing.expectEqual(@as(?Pointer, null), u.hover);
}

test "touch actions never report a hover" {
    var t: Tracker = .{};
    for ([_]i32{ ACTION_DOWN, ACTION_MOVE, ACTION_UP }) |action| {
        const u = t.apply(action, 0, &.{.{ .id = 0, .x = 1, .y = 2 }});
        try testing.expectEqual(@as(?Pointer, null), u.hover);
        try testing.expect(!u.hover_exit);
    }
}

test "hover resumes after the touch that interrupted it ends" {
    var t: Tracker = .{};
    _ = t.apply(ACTION_DOWN, 0, &.{.{ .id = 0, .x = 1, .y = 1 }});
    _ = t.apply(ACTION_UP, 0, &.{.{ .id = 0, .x = 2, .y = 2 }});
    const u = t.apply(ACTION_HOVER_ENTER, 0, &.{.{ .id = 0, .x = 3, .y = 3 }});
    try testing.expectEqual(@as(?Pointer, .{ .id = 0, .x = 3, .y = 3 }), u.hover);
}

test "scroll, mouse buttons and outside are not touch either" {
    var t: Tracker = .{};
    for ([_]i32{ ACTION_SCROLL, ACTION_BUTTON_PRESS, ACTION_BUTTON_RELEASE, ACTION_OUTSIDE }) |action| {
        const u = t.apply(action, 0, &.{.{ .id = 0, .x = 1, .y = 2 }});
        try testing.expect(!u.is_touch);
        try testing.expectEqual(@as(?Pointer, null), u.primary);
    }
}

test "hover during a touch leaves the touch untouched" {
    var t: Tracker = .{};
    _ = t.apply(ACTION_DOWN, 0, &.{.{ .id = 3, .x = 10, .y = 20 }});
    var u = t.apply(ACTION_HOVER_MOVE, 0, &.{.{ .id = 0, .x = 99, .y = 99 }});
    try testing.expect(!u.is_touch);
    try testing.expectEqual(@as(?Pointer, null), u.hover);
    try testing.expectEqual(@as(?i32, 3), t.primary_id);
    u = t.apply(ACTION_HOVER_EXIT, 0, &.{.{ .id = 0, .x = 99, .y = 99 }});
    try testing.expect(!u.hover_exit);
    try testing.expectEqual(@as(?i32, 3), t.primary_id);
}

test "a single tap presses, moves and releases at the lift point" {
    var t: Tracker = .{};
    var u = t.apply(ACTION_DOWN, 0, &.{.{ .id = 0, .x = 10, .y = 20 }});
    try testing.expect(u.pressed and !u.released);
    try expectPrimary(u, 0, 10, 20);
    try testing.expectEqual(@as(usize, 1), u.touch_count);

    u = t.apply(ACTION_MOVE, 0, &.{.{ .id = 0, .x = 11, .y = 21 }});
    try testing.expect(!u.pressed and !u.released);
    try expectPrimary(u, 0, 11, 21);

    u = t.apply(ACTION_UP, 0, &.{.{ .id = 0, .x = 12, .y = 22 }});
    try testing.expect(u.released);
    try expectPrimary(u, 0, 12, 22);
    try testing.expectEqual(@as(usize, 0), u.touch_count);
    try testing.expectEqual(@as(?i32, null), t.primary_id);
}

test "the primary is followed by id when its index changes" {
    var t: Tracker = .{};
    _ = t.apply(ACTION_DOWN, 0, &.{.{ .id = 7, .x = 10, .y = 10 }});
    // A second finger lands with a lower id and takes index 0.
    var u = t.apply(ACTION_POINTER_DOWN, 0, &.{ .{ .id = 2, .x = 50, .y = 50 }, .{ .id = 7, .x = 11, .y = 11 } });
    try testing.expect(!u.pressed);
    try expectPrimary(u, 7, 11, 11);
    try testing.expectEqual(@as(usize, 2), u.touch_count);

    u = t.apply(ACTION_MOVE, 0, &.{ .{ .id = 2, .x = 51, .y = 51 }, .{ .id = 7, .x = 12, .y = 12 } });
    try expectPrimary(u, 7, 12, 12);
}

test "the primary lifting with a finger still down promotes the remaining one" {
    var t: Tracker = .{};
    _ = t.apply(ACTION_DOWN, 0, &.{.{ .id = 0, .x = 10, .y = 10 }});
    _ = t.apply(ACTION_POINTER_DOWN, 1, &.{ .{ .id = 0, .x = 10, .y = 10 }, .{ .id = 1, .x = 40, .y = 40 } });

    // Finger 0 (index 0) lifts; finger 1 stays.
    var u = t.apply(ACTION_POINTER_UP, 0, &.{ .{ .id = 0, .x = 10, .y = 10 }, .{ .id = 1, .x = 41, .y = 41 } });
    try testing.expect(!u.pressed and !u.released);
    try expectPrimary(u, 1, 41, 41);
    try testing.expectEqual(@as(usize, 1), u.touch_count);
    try testing.expectEqual(@as(i32, 1), u.touchSlice()[0].id);
    try testing.expectEqual(@as(?i32, 1), t.primary_id);

    // The remaining finger, now at index 0, keeps driving the pointer.
    u = t.apply(ACTION_MOVE, 0, &.{.{ .id = 1, .x = 45, .y = 45 }});
    try expectPrimary(u, 1, 45, 45);

    u = t.apply(ACTION_UP, 0, &.{.{ .id = 1, .x = 46, .y = 46 }});
    try testing.expect(u.released);
    try expectPrimary(u, 1, 46, 46);
}

test "a secondary finger lifting keeps the primary" {
    var t: Tracker = .{};
    _ = t.apply(ACTION_DOWN, 0, &.{.{ .id = 0, .x = 10, .y = 10 }});
    _ = t.apply(ACTION_POINTER_DOWN, 1, &.{ .{ .id = 0, .x = 10, .y = 10 }, .{ .id = 1, .x = 40, .y = 40 } });
    const u = t.apply(ACTION_POINTER_UP, 1, &.{ .{ .id = 0, .x = 12, .y = 12 }, .{ .id = 1, .x = 40, .y = 40 } });
    try expectPrimary(u, 0, 12, 12);
    try testing.expectEqual(@as(usize, 1), u.touch_count);
    try testing.expectEqual(@as(i32, 0), u.touchSlice()[0].id);
}

test "cancel releases and forgets the primary" {
    var t: Tracker = .{};
    _ = t.apply(ACTION_DOWN, 0, &.{.{ .id = 4, .x = 1, .y = 1 }});
    const u = t.apply(ACTION_CANCEL, 0, &.{.{ .id = 4, .x = 2, .y = 2 }});
    try testing.expect(u.released);
    try testing.expectEqual(@as(usize, 0), u.touch_count);
    try testing.expectEqual(@as(?i32, null), t.primary_id);
}

test "a move for a gesture whose DOWN was missed adopts the first finger" {
    var t: Tracker = .{};
    const u = t.apply(ACTION_MOVE, 0, &.{ .{ .id = 5, .x = 3, .y = 4 }, .{ .id = 6, .x = 7, .y = 8 } });
    try testing.expect(!u.pressed);
    try expectPrimary(u, 5, 3, 4);
    try testing.expectEqual(@as(?i32, 5), t.primary_id);
}

test "a new DOWN replaces a primary left over from an unfinished gesture" {
    var t: Tracker = .{ .primary_id = 9 };
    const u = t.apply(ACTION_DOWN, 0, &.{.{ .id = 0, .x = 1, .y = 1 }});
    try expectPrimary(u, 0, 1, 1);
    try testing.expectEqual(@as(?i32, 0), t.primary_id);
}
