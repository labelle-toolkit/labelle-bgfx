//! Where the desktop pointer is, and which button events a frame carries
//! (labelle-engine#938).
//!
//! GLFW reports the pointer two ways. Polling (`getCursorPos`) reads the
//! operating system's pointer. Events (the cursor-position callback) carry the
//! position the event itself was sent with. For a person at the mouse the two
//! agree. For input sent to the window by a tool they do not: an automation
//! or accessibility tool, or a remote session, moves no OS pointer, so a
//! click it sends would land wherever the person's real pointer happens to
//! rest. The backend only polled, so such clicks hit the wrong widget, or
//! nothing at all.
//!
//! `Pointer` keeps the OS pointer as the truth whenever it moves over the
//! window, so a person at the mouse sees no change. A position that arrives
//! as an event while the OS pointer is not moving over the window is taken as
//! sent, and held until the OS pointer moves over the window again.
//!
//! A click acts where the pointer was when its button event came, not where
//! a later move of the same frame left it: the frame's position is that of
//! its first button event, and a move after it is the next frame's.
//!
//! `Buttons` keeps the button events of a frame in the order they came, with
//! their edges and where each happened, so a press and its release that both
//! arrive between two frames are still one click, and two clicks in different
//! places can be replayed each in its place. Polling the button's level alone
//! misses them (the wasm path's accumulators in `input.zig` exist for the
//! same reason).
const std = @import("std");

pub const Pos = struct { x: f64, y: f64 };

/// The pointer's position, in the window's logical coordinates.
pub const Pointer = struct {
    /// The OS pointer as polled last frame; null before the first frame.
    polled: ?Pos = null,
    /// The latest cursor event no `settle` has taken yet.
    event: ?Pos = null,
    /// A button event came since the last `settle`,
    clicked: bool = false,
    /// with this cursor event pending when the first one did (null: none),
    clicked_at: ?Pos = null,
    /// and a cursor event came after it.
    moved_since: bool = false,
    /// The position in effect.
    pos: Pos = .{ .x = 0, .y = 0 },
    /// `pos` came from an event and holds until the OS pointer moves over
    /// the window.
    held: bool = false,
    /// The OS pointer moved over the window in the frame last settled.
    os_moved: bool = false,
    /// The window's logical size at the last `settle`.
    width: f64 = 0,
    height: f64 = 0,

    /// A cursor-position event (GLFW's callback).
    pub fn moved(self: *Pointer, x: f64, y: f64) void {
        self.event = .{ .x = x, .y = y };
        if (self.clicked) self.moved_since = true;
    }

    /// A button event (GLFW's callback, which carries no position): the
    /// cursor event pending when it came, to keep with it (`Buttons.record`)
    /// and resolve after the frame's `settle` with `at`.
    pub fn buttonEvent(self: *Pointer) ?Pos {
        if (!self.clicked) {
            self.clicked = true;
            self.clicked_at = self.event;
        }
        return self.event;
    }

    /// Once a frame, after the events were pumped: the position in effect,
    /// given the OS pointer `polled` and the window's logical size.
    pub fn settle(self: *Pointer, polled: Pos, width: f64, height: f64) Pos {
        const prev = self.polled;
        self.polled = polled;
        self.width = width;
        self.height = height;

        // The event position this frame acts at: where its first button event
        // happened, else the latest cursor event. A move that came after that
        // button event stays pending: it is the next frame's.
        const taken = if (self.clicked) self.clicked_at else self.event;
        if (!(self.clicked and self.moved_since)) self.event = null;
        self.clicked = false;
        self.clicked_at = null;
        self.moved_since = false;

        // The first frame has no earlier poll to compare with, so nothing
        // says the OS pointer moved: an event pending then is taken as sent.
        self.os_moved = if (prev) |p|
            (p.x != polled.x or p.y != polled.y) and
                (self.inside(p) or self.inside(polled))
        else
            false;

        if (self.os_moved) {
            self.held = false;
            self.event = null;
        } else if (taken) |e| {
            // Only a position over the window is held. One outside it (a drag
            // that left the window) is the OS pointer's own, which polling
            // follows better once the drag ends.
            self.held = self.inside(e);
            if (self.held) self.pos = e;
        }
        if (!self.held) self.pos = polled;
        return self.pos;
    }

    /// Where a button event of the frame just settled happened, given what
    /// `buttonEvent` returned for it: its own position over the window,
    /// unless the OS pointer moved over the window that frame; else the
    /// frame's position.
    pub fn at(self: *const Pointer, event_at: ?Pos) Pos {
        if (self.os_moved) return self.pos;
        const e = event_at orelse return self.pos;
        return if (self.inside(e)) e else self.pos;
    }

    fn inside(self: *const Pointer, p: Pos) bool {
        return p.x >= 0 and p.y >= 0 and p.x < self.width and p.y < self.height;
    }
};

/// The button events of one frame, as GLFW's mouse-button callback sent them.
pub fn Buttons(comptime button_count: usize) type {
    return struct {
        const Self = @This();

        /// `at`: the cursor event pending when it came (`Pointer.buttonEvent`).
        pub const Event = struct { button: u8, down: bool, at: ?Pos = null };
        /// More events than this in one frame keep their edges but are not
        /// replayed one by one.
        pub const max_events = 16;

        events: [max_events]Event = undefined,
        count: usize = 0,
        pressed: [button_count]bool = [_]bool{false} ** button_count,
        released: [button_count]bool = [_]bool{false} ** button_count,

        /// A button went down or up, with `Pointer.buttonEvent`'s answer.
        pub fn record(self: *Self, button: usize, down: bool, at: ?Pos) void {
            if (button >= button_count) return;
            if (down) self.pressed[button] = true else self.released[button] = true;
            if (self.count == max_events) return;
            self.events[self.count] = .{ .button = @intCast(button), .down = down, .at = at };
            self.count += 1;
        }

        /// The events since the last `clear`, in the order they came.
        pub fn ordered(self: *const Self) []const Event {
            return self.events[0..self.count];
        }

        /// The frame took them: start the next one empty.
        pub fn clear(self: *Self) void {
            self.count = 0;
            self.pressed = [_]bool{false} ** button_count;
            self.released = [_]bool{false} ** button_count;
        }
    };
}

/// A button's edges for the frame: what the callback saw since the last
/// frame, or a change of the polled level since then (a release outside the
/// window can arrive with no event).
pub const Edges = struct { pressed: bool, released: bool };

pub fn edges(event_pressed: bool, event_released: bool, down: bool, down_prev: bool) Edges {
    return .{
        .pressed = event_pressed or (down and !down_prev),
        .released = event_released or (!down and down_prev),
    };
}

const W: f64 = 900;
const H: f64 = 768;

test "a person at the mouse: the position follows the OS pointer" {
    var p: Pointer = .{};
    try std.testing.expectEqual(Pos{ .x = 100, .y = 100 }, p.settle(.{ .x = 100, .y = 100 }, W, H));
    // Its own events arrive a little behind the poll: the poll wins.
    p.moved(118, 100);
    try std.testing.expectEqual(Pos{ .x = 120, .y = 100 }, p.settle(.{ .x = 120, .y = 100 }, W, H));
    // Resting, with no event: still the OS pointer.
    try std.testing.expectEqual(Pos{ .x = 120, .y = 100 }, p.settle(.{ .x = 120, .y = 100 }, W, H));
}

test "a position sent to the window is taken while the OS pointer rests" {
    // Measured on macOS (labelle-engine#938): the tool's move said (540,548),
    // the OS pointer rested at (502,558), and the click came 7 frames later.
    var p: Pointer = .{};
    _ = p.settle(.{ .x = 502, .y = 558 }, W, H);
    p.moved(540, 548);
    try std.testing.expectEqual(Pos{ .x = 540, .y = 548 }, p.settle(.{ .x = 502, .y = 558 }, W, H));
    for (0..7) |_| {
        try std.testing.expectEqual(Pos{ .x = 540, .y = 548 }, p.settle(.{ .x = 502, .y = 558 }, W, H));
    }
}

test "a sent position holds while the person works in another window" {
    var p: Pointer = .{};
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    p.moved(330, 558);
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    // Their pointer moves about, never over this window.
    try std.testing.expectEqual(Pos{ .x = 330, .y = 558 }, p.settle(.{ .x = 1620, .y = 340 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 330, .y = 558 }, p.settle(.{ .x = -40, .y = 900 }, W, H));
}

test "the OS pointer moving over the window takes the position back" {
    var p: Pointer = .{};
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    p.moved(330, 558);
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    // In from outside.
    try std.testing.expectEqual(Pos{ .x = 880, .y = 300 }, p.settle(.{ .x = 880, .y = 300 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 700, .y = 310 }, p.settle(.{ .x = 700, .y = 310 }, W, H));
    // And out again: the position leaves with it, so nothing stays hovered.
    try std.testing.expectEqual(Pos{ .x = 950, .y = 310 }, p.settle(.{ .x = 950, .y = 310 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 1200, .y = 310 }, p.settle(.{ .x = 1200, .y = 310 }, W, H));
}

test "the OS pointer moving over the window wins over a position sent the same frame" {
    var p: Pointer = .{};
    _ = p.settle(.{ .x = 100, .y = 100 }, W, H);
    p.moved(540, 548);
    try std.testing.expectEqual(Pos{ .x = 104, .y = 100 }, p.settle(.{ .x = 104, .y = 100 }, W, H));
}

test "a drag that leaves the window is followed by the OS pointer" {
    var p: Pointer = .{};
    _ = p.settle(.{ .x = 890, .y = 300 }, W, H);
    // Out over the edge: the OS pointer moved from inside.
    p.moved(915, 300);
    try std.testing.expectEqual(Pos{ .x = 920, .y = 300 }, p.settle(.{ .x = 920, .y = 300 }, W, H));
    // Dragging on outside: the events' positions are not held.
    p.moved(955, 300);
    try std.testing.expectEqual(Pos{ .x = 960, .y = 300 }, p.settle(.{ .x = 960, .y = 300 }, W, H));
    // Let go, and moved on with no events: still the OS pointer.
    try std.testing.expectEqual(Pos{ .x = 1300, .y = 500 }, p.settle(.{ .x = 1300, .y = 500 }, W, H));
}

test "a press and its release between two frames are still one click" {
    var b: Buttons(8) = .{};
    b.record(0, true, null);
    b.record(0, false, null);
    // The polled level never showed the button down.
    const e = edges(b.pressed[0], b.released[0], false, false);
    try std.testing.expect(e.pressed and e.released);
    try std.testing.expectEqualSlices(Buttons(8).Event, &.{
        .{ .button = 0, .down = true },
        .{ .button = 0, .down = false },
    }, b.ordered());

    b.clear();
    const none = edges(b.pressed[0], b.released[0], false, false);
    try std.testing.expect(!none.pressed and !none.released);
    try std.testing.expectEqual(@as(usize, 0), b.ordered().len);
}

test "a press held over frames is one press edge, then one release edge" {
    var b: Buttons(8) = .{};
    b.record(1, true, null);
    var e = edges(b.pressed[1], b.released[1], true, false);
    try std.testing.expect(e.pressed and !e.released);
    b.clear();
    // Held: no event, the level unchanged.
    e = edges(b.pressed[1], b.released[1], true, true);
    try std.testing.expect(!e.pressed and !e.released);
    b.record(1, false, null);
    e = edges(b.pressed[1], b.released[1], false, true);
    try std.testing.expect(!e.pressed and e.released);
}

test "a level change with no event still gives its edge" {
    // The button came up outside the window, with no event for it.
    const e = edges(false, false, false, true);
    try std.testing.expect(!e.pressed and e.released);
}

test "buttons out of range and events past the cap are not replayed" {
    var b: Buttons(8) = .{};
    b.record(8, true, null);
    try std.testing.expectEqual(@as(usize, 0), b.ordered().len);
    for (0..Buttons(8).max_events + 4) |i| b.record(0, i % 2 == 0, null);
    try std.testing.expectEqual(Buttons(8).max_events, b.ordered().len);
    // Their edges are kept all the same.
    try std.testing.expect(b.pressed[0] and b.released[0]);
}

test "a click acts where it was sent, not where a later move of the same frame went" {
    // One pump: move to A, press, release, move to B. The OS pointer rests.
    var p: Pointer = .{};
    var b: Buttons(8) = .{};
    _ = p.settle(.{ .x = 502, .y = 558 }, W, H);
    p.moved(200, 300);
    b.record(0, true, p.buttonEvent());
    b.record(0, false, p.buttonEvent());
    p.moved(600, 400);
    // The frame with the click's edges is at A,
    try std.testing.expectEqual(Pos{ .x = 200, .y = 300 }, p.settle(.{ .x = 502, .y = 558 }, W, H));
    for (b.ordered()) |e| try std.testing.expectEqual(Pos{ .x = 200, .y = 300 }, p.at(e.at));
    b.clear();
    // and the move to B is the next frame's, where it then holds.
    try std.testing.expectEqual(Pos{ .x = 600, .y = 400 }, p.settle(.{ .x = 502, .y = 558 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 600, .y = 400 }, p.settle(.{ .x = 502, .y = 558 }, W, H));
}

test "two clicks in one frame are replayed each in its place" {
    var p: Pointer = .{};
    var b: Buttons(8) = .{};
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    p.moved(200, 300);
    b.record(0, true, p.buttonEvent());
    b.record(0, false, p.buttonEvent());
    p.moved(600, 400);
    b.record(0, true, p.buttonEvent());
    b.record(0, false, p.buttonEvent());
    // The frame itself is at the first click.
    try std.testing.expectEqual(Pos{ .x = 200, .y = 300 }, p.settle(.{ .x = 1500, .y = 300 }, W, H));
    const events = b.ordered();
    try std.testing.expectEqual(Pos{ .x = 200, .y = 300 }, p.at(events[0].at));
    try std.testing.expectEqual(Pos{ .x = 200, .y = 300 }, p.at(events[1].at));
    try std.testing.expectEqual(Pos{ .x = 600, .y = 400 }, p.at(events[2].at));
    try std.testing.expectEqual(Pos{ .x = 600, .y = 400 }, p.at(events[3].at));
    try std.testing.expectEqual(Pos{ .x = 600, .y = 400 }, p.settle(.{ .x = 1500, .y = 300 }, W, H));
}

test "a click with no move before it acts where the pointer already was" {
    var p: Pointer = .{};
    var b: Buttons(8) = .{};
    // A sent position in effect: the click stays there.
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    p.moved(330, 558);
    _ = p.settle(.{ .x = 1500, .y = 300 }, W, H);
    b.record(0, true, p.buttonEvent());
    try std.testing.expectEqual(Pos{ .x = 330, .y = 558 }, p.settle(.{ .x = 1500, .y = 300 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 330, .y = 558 }, p.at(b.ordered()[0].at));

    // A person's pointer resting over the window: the click is at the OS pointer.
    var q: Pointer = .{};
    _ = q.settle(.{ .x = 100, .y = 100 }, W, H);
    try std.testing.expectEqual(@as(?Pos, null), q.buttonEvent());
    try std.testing.expectEqual(Pos{ .x = 100, .y = 100 }, q.settle(.{ .x = 100, .y = 100 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 100, .y = 100 }, q.at(null));
}

test "a person clicking while moving: every button event is at the OS pointer" {
    var p: Pointer = .{};
    var b: Buttons(8) = .{};
    _ = p.settle(.{ .x = 100, .y = 100 }, W, H);
    p.moved(110, 100);
    b.record(0, true, p.buttonEvent());
    p.moved(118, 100);
    try std.testing.expectEqual(Pos{ .x = 120, .y = 100 }, p.settle(.{ .x = 120, .y = 100 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 120, .y = 100 }, p.at(b.ordered()[0].at));
    // The move after the press is not kept for the next frame.
    try std.testing.expectEqual(Pos{ .x = 120, .y = 100 }, p.settle(.{ .x = 120, .y = 100 }, W, H));
}

test "the first frame: a position sent before it is taken, else the OS pointer" {
    // A tool's move and click arrive before the first frame.
    var p: Pointer = .{};
    var b: Buttons(8) = .{};
    p.moved(540, 548);
    b.record(0, true, p.buttonEvent());
    try std.testing.expectEqual(Pos{ .x = 540, .y = 548 }, p.settle(.{ .x = 502, .y = 558 }, W, H));
    try std.testing.expectEqual(Pos{ .x = 540, .y = 548 }, p.at(b.ordered()[0].at));
    // The OS pointer moving over the window takes it back as ever.
    try std.testing.expectEqual(Pos{ .x = 510, .y = 558 }, p.settle(.{ .x = 510, .y = 558 }, W, H));

    // Nothing sent: the OS pointer.
    var q: Pointer = .{};
    try std.testing.expectEqual(Pos{ .x = 502, .y = 558 }, q.settle(.{ .x = 502, .y = 558 }, W, H));
    // A position sent outside the window is not held on the first frame either.
    var r: Pointer = .{};
    r.moved(-20, 300);
    try std.testing.expectEqual(Pos{ .x = 502, .y = 558 }, r.settle(.{ .x = 502, .y = 558 }, W, H));
}
