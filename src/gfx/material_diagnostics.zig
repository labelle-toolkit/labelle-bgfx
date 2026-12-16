//! Per-material diagnostics for game-owned shader materials (labelle-bgfx#217).
//!
//! A procedural fragment shader's cost is its per-pixel work times the pixels
//! it covers, and on a mobile GPU the second factor decides. Nothing showed
//! either: `--profile` times scripts on the CPU. Finding that Flying
//! Platform's drone blast (~1,300 sin/cos per pixel over a big quad) held a
//! tablet at ~13 fps took a hand-built on-device A/B. Two knobs make that a
//! knob flip instead, both opt-in and read once when bgfx starts
//! (`device_knobs`: environment, or a debuggable Android APK's knob file):
//!
//!   * `LABELLE_BGFX_MATERIAL_STATS=<frames>`: every that many frames, log one
//!     line per material drawn: draws and screen pixels covered per frame
//!     (average, and the worst frame for each). Logged at `err` level so a
//!     ReleaseFast build, which drops lower levels, still shows it; it is off
//!     unless asked for.
//!   * `LABELLE_BGFX_MATERIAL_SKIP=<label>[,<label>...]`: draw nothing for
//!     those materials, so a device run shows what the game costs without
//!     them, with no game change. A value longer than the 256 bytes kept is
//!     rejected with a log line and skips nothing: cutting it would turn its
//!     last label into a prefix that skips the wrong material (#221).
//!
//! Pixels are each draw's screen-space area (its normalized-device quad,
//! clipped to the screen, times the physical backbuffer size): a cost
//! estimate, not a measurement. Two cases it overstates, not handled yet:
//! a draw into a smaller render target, and a draw through a split-screen or
//! picture-in-picture camera, whose NDC is relative to its own viewport, so
//! a quad filling a quarter-screen camera counts as the whole screen (Codex
//! on #220). With one full-screen camera, the usual case, it is exact up to
//! the screen edge.
//!
//! Entries are keyed by the program's never-reused serial, not its bgfx
//! handle (recycled once a program is destroyed), and labelled by the
//! material's own descriptor label: two materials that share a program are
//! counted together under the first label seen. Skipping matches each
//! material's own complete label; only the stats line truncates it, to 32
//! bytes (#221).

const std = @import("std");
const knobs = @import("device_knobs.zig");

const log = std.log.scoped(.material_stats);

pub const stats_knob = "LABELLE_BGFX_MATERIAL_STATS";
pub const skip_knob = "LABELLE_BGFX_MATERIAL_SKIP";

/// Most distinct materials tracked; later ones are counted under "(other)".
const max_tracked = 64;
const max_label = 32;

const Entry = struct {
    program: u32,
    label: [max_label]u8 = undefined,
    label_len: usize = 0,
    draws: u64 = 0,
    frame_draws: u32 = 0,
    worst_frame_draws: u32 = 0,
    pixels: f64 = 0,
    frame_pixels: f64 = 0,
    worst_frame_pixels: f64 = 0,
};

var period: u32 = 0;
var skip_buf: [256]u8 = undefined;
var skip_list: []const u8 = &.{};
var entries: [max_tracked]Entry = undefined;
var entry_count: usize = 0;
var other: Entry = .{ .program = 0 };
var frames: u32 = 0;

/// Read both knobs. Called when a bgfx context starts.
pub fn configure() void {
    knobs.load();
    period = if (knobs.get(stats_knob)) |v| std.fmt.parseInt(u32, v, 10) catch 0 else 0;
    const skip = knobs.get(skip_knob) orelse "";
    skip_list = keep(&skip_buf, skip) orelse blk: {
        log.err("{s} is {d} bytes, over the {d} kept: ignored, no material skipped", .{ skip_knob, skip.len, skip_buf.len });
        break :blk &.{};
    };
    reset();
    if (period != 0) log.err("material stats every {d} frames", .{period});
    if (skip_list.len != 0) log.err("materials skipped: {s}", .{skip_list});
}

/// `value` copied into `buf`, or null when it does not fit. A cut value would
/// match a prefix of its last label instead (`...,firestorm` as `fire`), so
/// an oversized one is refused whole (#221).
fn keep(buf: []u8, value: []const u8) ?[]const u8 {
    if (value.len > buf.len) return null;
    @memcpy(buf[0..value.len], value);
    return buf[0..value.len];
}

fn reset() void {
    entry_count = 0;
    other = .{ .program = 0 };
    frames = 0;
}

pub fn enabled() bool {
    return period != 0;
}

/// Is `label` on the skip list? Decided once per program.
pub fn skipped(label: []const u8) bool {
    return listed(skip_list, label);
}

pub fn listed(list: []const u8, label: []const u8) bool {
    if (label.len == 0) return false;
    var it = std.mem.tokenizeAny(u8, list, ", ");
    while (it.next()) |name| if (std.mem.eql(u8, name, label)) return true;
    return false;
}

/// Screen-space pixels covered by `ndc` triangles (x, y pairs, three per
/// triangle) on a `w` x `h` backbuffer. Each triangle is clipped to the
/// screen's [-1, 1] square first (Sutherland-Hodgman), so a rotated quad
/// hanging off the edges counts what is on screen: clamping its corners
/// instead under-counted it (Codex on #220).
pub fn pixelArea(ndc: []const [2]f32, w: f32, h: f32) f64 {
    var area: f64 = 0;
    var i: usize = 0;
    while (i + 2 < ndc.len) : (i += 3) {
        var poly: [9][2]f64 = undefined;
        poly[0] = widen(ndc[i]);
        poly[1] = widen(ndc[i + 1]);
        poly[2] = widen(ndc[i + 2]);
        var n: usize = 3;
        inline for (.{ .{ 0, -1.0 }, .{ 0, 1.0 }, .{ 1, -1.0 }, .{ 1, 1.0 } }) |edge| {
            n = clipEdge(&poly, n, edge[0], edge[1]);
        }
        area += polygonArea(poly[0..n]);
    }
    // NDC spans 2 units on each axis.
    return area * (w / 2.0) * (h / 2.0);
}

fn widen(p: [2]f32) [2]f64 {
    return .{ p[0], p[1] };
}

/// Keep the part of `poly[0..n]` on the inside of `axis = bound` (inside is
/// towards 0), in place. A triangle clipped by four edges has at most 7
/// corners; the buffer holds 9.
fn clipEdge(poly: *[9][2]f64, n: usize, comptime axis: usize, comptime bound: f64) usize {
    if (n == 0) return 0;
    var out: [9][2]f64 = undefined;
    var m: usize = 0;
    const inside = struct {
        fn f(p: [2]f64) bool {
            return if (bound < 0) p[axis] >= bound else p[axis] <= bound;
        }
    }.f;
    var prev = poly[n - 1];
    for (poly[0..n]) |cur| {
        const cur_in = inside(cur);
        if (cur_in != inside(prev)) {
            const t = (bound - prev[axis]) / (cur[axis] - prev[axis]);
            out[m] = .{ prev[0] + t * (cur[0] - prev[0]), prev[1] + t * (cur[1] - prev[1]) };
            m += 1;
        }
        if (cur_in) {
            out[m] = cur;
            m += 1;
        }
        prev = cur;
    }
    @memcpy(poly[0..m], out[0..m]);
    return m;
}

fn polygonArea(poly: []const [2]f64) f64 {
    if (poly.len < 3) return 0;
    var twice: f64 = 0;
    for (poly, 0..) |a, k| {
        const b = poly[(k + 1) % poly.len];
        twice += a[0] * b[1] - b[0] * a[1];
    }
    return @abs(twice) / 2.0;
}

/// Count one draw of `program` (the store's never-reused program serial)
/// under `label` (its material's own, kept to `max_label` bytes for the stats
/// line) covering `pixels`.
pub fn record(program: u32, label: []const u8, pixels: f64) void {
    if (period == 0) return;
    const e = find(program, label);
    e.draws += 1;
    e.frame_draws += 1;
    e.pixels += pixels;
    e.frame_pixels += pixels;
}

fn find(program: u32, label: []const u8) *Entry {
    for (entries[0..entry_count]) |*e| if (e.program == program) return e;
    if (entry_count == max_tracked) return &other;
    const e = &entries[entry_count];
    entry_count += 1;
    e.* = .{ .program = program };
    e.label_len = @min(label.len, max_label);
    @memcpy(e.label[0..e.label_len], label[0..e.label_len]);
    return e;
}

/// End of a presented frame: close the frame's totals, and report and reset
/// every `period` frames.
pub fn frameEnd() void {
    if (period == 0) return;
    for (entries[0..entry_count]) |*e| closeFrame(e);
    closeFrame(&other);
    frames += 1;
    if (frames < period) return;
    const n: f64 = @floatFromInt(frames);
    log.err("material stats over {d} frames:", .{frames});
    for (entries[0..entry_count]) |*e| report(e.label[0..e.label_len], e, n);
    if (other.draws != 0) report("(other)", &other, n);
    reset();
}

fn closeFrame(e: *Entry) void {
    e.worst_frame_draws = @max(e.worst_frame_draws, e.frame_draws);
    e.frame_draws = 0;
    e.worst_frame_pixels = @max(e.worst_frame_pixels, e.frame_pixels);
    e.frame_pixels = 0;
}

fn report(label: []const u8, e: *const Entry, n: f64) void {
    const draws: f64 = @floatFromInt(e.draws);
    // Each worst is its own frame's: ten draws then an idle frame average 5
    // draws/frame but peak at 10 (#221).
    log.err("  {s}: {d:.1} draws/frame (worst frame {d}), {d:.2} Mpx/frame (worst frame {d:.2} Mpx)", .{
        if (label.len == 0) "<unlabelled>" else label,
        draws / n,
        e.worst_frame_draws,
        e.pixels / n / 1e6,
        e.worst_frame_pixels / 1e6,
    });
}

const testing = std.testing;

test "pixel area of a full-screen quad is the backbuffer, clipped beyond it" {
    const full = [_][2]f32{ .{ -1, -1 }, .{ 1, -1 }, .{ 1, 1 }, .{ -1, -1 }, .{ 1, 1 }, .{ -1, 1 } };
    try testing.expectApproxEqAbs(@as(f64, 2000 * 1200), pixelArea(&full, 2000, 1200), 0.5);
    const big = [_][2]f32{ .{ -3, -3 }, .{ 3, -3 }, .{ 3, 3 }, .{ -3, -3 }, .{ 3, 3 }, .{ -3, 3 } };
    try testing.expectApproxEqAbs(@as(f64, 2000 * 1200), pixelArea(&big, 2000, 1200), 0.5);
    const quarter = [_][2]f32{ .{ 0, 0 }, .{ 1, 0 }, .{ 1, 1 }, .{ 0, 0 }, .{ 1, 1 }, .{ 0, 1 } };
    try testing.expectApproxEqAbs(@as(f64, 1000 * 600), pixelArea(&quarter, 2000, 1200), 0.5);
}

test "a rotated quad hanging off every edge counts the whole screen it covers" {
    // A diamond with corners at (0,-2), (2,0), (0,2), (-2,0) covers all of
    // [-1,1]^2: clamping corners counted half (Codex on #220).
    const diamond = [_][2]f32{ .{ 0, -2 }, .{ 2, 0 }, .{ 0, 2 }, .{ 0, -2 }, .{ 0, 2 }, .{ -2, 0 } };
    try testing.expectApproxEqAbs(@as(f64, 2000 * 1200), pixelArea(&diamond, 2000, 1200), 1.0);
    // Entirely off screen: nothing.
    const off = [_][2]f32{ .{ 2, 2 }, .{ 3, 2 }, .{ 3, 3 } };
    try testing.expectEqual(@as(f64, 0), pixelArea(&off, 2000, 1200));
}

test "the skip list matches whole labels, comma or space separated" {
    try testing.expect(listed("turbine_burn,turbine_fire", "turbine_fire"));
    try testing.expect(listed(" turbine_burn  room_lamp ", "room_lamp"));
    try testing.expect(!listed("turbine_burn", "turbine"));
    try testing.expect(!listed("", "x"));
    try testing.expect(!listed("a", ""));
}

test "stats count per program and report every period" {
    period = 2;
    defer period = 0;
    reset();
    record(5, "smoke", 100);
    record(5, "smoke", 50);
    record(6, "fire", 10);
    frameEnd();
    try testing.expectEqual(@as(usize, 2), entry_count);
    try testing.expectEqual(@as(u64, 2), entries[0].draws);
    try testing.expectEqual(@as(f64, 150), entries[0].worst_frame_pixels);
    try testing.expectEqual(@as(f64, 10), entries[1].worst_frame_pixels);
}

test "the worst frame's draw count is kept next to the average (#221)" {
    period = 3;
    defer period = 0;
    reset();
    for (0..10) |_| record(7, "blast", 1);
    frameEnd();
    frameEnd();
    record(7, "blast", 1);
    try testing.expectEqual(@as(u64, 11), entries[0].draws);
    try testing.expectEqual(@as(u32, 10), entries[0].worst_frame_draws);
    try testing.expectEqual(@as(u32, 1), entries[0].frame_draws);
}

test "an oversized skip list is refused whole, not cut mid-label (#221)" {
    var buf: [16]u8 = undefined;
    try testing.expectEqualStrings("smoke,firestorm", keep(&buf, "smoke,firestorm").?);
    try testing.expect(keep(&buf, "smoke,fire,firestorm") == null);
    try testing.expectEqualStrings("", keep(&buf, "").?);
}

test "a long label is matched whole and only shortened for display (#221)" {
    const long = "a_material_label_well_past_thirty_two_bytes";
    try testing.expect(listed(long, long));
    try testing.expect(!listed(long[0..max_label], long));
    try testing.expect(!listed(long, long[0..max_label]));
    period = 1;
    defer period = 0;
    reset();
    record(9, long, 1);
    try testing.expectEqualStrings(long[0..max_label], entries[0].label[0..entries[0].label_len]);
    reset();
}
