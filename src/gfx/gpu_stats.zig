//! GPU time next to `--profile`'s script rows (labelle-bgfx#217, item 4).
//!
//! `--profile` (`LABELLE_PROFILE=1`) times scripts and plugins on the CPU, so
//! a frame lost to the GPU (a fill-heavy material on a mobile tile renderer)
//! shows up as a slow frame with nothing slow in it. bgfx already measures the
//! other side when its profiler is on: GPU time per frame and per view, and how
//! long the CPU waited on the render thread (`waitRender`) and the render
//! thread on the CPU (`waitSubmit`). This module turns that on and logs it on
//! the same cadence as the script dump.
//!
//! Knobs, read once per bgfx context through `device_knobs` (environment, or a
//! debuggable Android APK's `files/labelle_env`):
//!
//!   * `LABELLE_PROFILE` set and non-empty: on, every `default_period` frames,
//!     the same interval as the engine's per-script dump.
//!   * `LABELLE_BGFX_GPU_STATS=<frames>`: on, every that many frames, with or
//!     without `LABELLE_PROFILE`; `0` turns it off even under `--profile`.
//!
//! Lines are logged under the `profiler` scope, so they sit next to the
//! engine's `[script]` / `[plugin]` rows, at `err` level so a ReleaseFast
//! build, which drops lower levels, still shows them (as
//! `material_diagnostics` does). Off, the per-frame cost is one branch.
//!
//! GPU times need timer queries: a renderer or driver without them (WebGL
//! without `EXT_disjoint_timer_query`, some GLES drivers) reports no GPU time,
//! and the dump says so instead of printing zeros. The wait times are CPU-side
//! and always present.
//!
//! This file is pure (no bgfx import) so it runs as a host test; the bgfx
//! glue that reads `bgfx.getStats()` lives in `gpu_profile.zig`.

const std = @import("std");
const knobs = @import("device_knobs.zig");

const log = std.log.scoped(.profiler);

pub const stats_knob = "LABELLE_BGFX_GPU_STATS";
pub const profile_knob = "LABELLE_PROFILE";
/// Frames between dumps under `--profile`; matches the engine's
/// `profiler.dump_interval_frames`.
pub const default_period: u32 = 120;
/// Views whose worst frame is below this are left out of the dump, as the
/// engine leaves out scripts under 0.1 ms.
const view_threshold_ms: f64 = 0.1;

/// bgfx view ids are `u16`, but this backend's view bands stay well below
/// this; views past it are counted together as "(other views)".
const max_views = 256;

/// One frame's figures, already converted to milliseconds.
pub const ViewSample = struct {
    view: u16,
    gpu_ms: f64,
    /// bgfx's `gpuFrameNum` for this result. While a timer query is pending,
    /// bgfx keeps reporting the last completed result, so the same number
    /// shows up on several presented frames; it is counted once.
    gpu_frame: u32,
};

pub const FrameSample = struct {
    /// Null when the renderer has no GPU timer (or it returned nothing).
    gpu_ms: ?f64,
    /// bgfx's `gpuFrameNum` for `gpu_ms`; see `ViewSample.gpu_frame`.
    gpu_frame: u32 = 0,
    cpu_ms: f64,
    wait_render_ms: f64,
    wait_submit_ms: f64,
    views: []const ViewSample = &.{},
};

const Acc = struct {
    sum: f64 = 0,
    worst: f64 = 0,
    n: u32 = 0,

    fn add(self: *Acc, v: f64) void {
        self.sum += v;
        self.worst = @max(self.worst, v);
        self.n += 1;
    }

    fn avg(self: Acc) f64 {
        return if (self.n == 0) 0 else self.sum / @as(f64, @floatFromInt(self.n));
    }
};

var period: u32 = 0;
var frames: u32 = 0;
var gpu: Acc = .{};
var cpu: Acc = .{};
var wait_render: Acc = .{};
var wait_submit: Acc = .{};
var views: [max_views]Acc = @splat(.{});
var other_views: Acc = .{};
/// Last GPU frame number counted, for the frame and per view. Kept across
/// report windows (a result straddling a window boundary is counted once) and
/// cleared when a context starts, since a new context restarts the numbering.
var last_gpu_frame: ?u32 = null;
var last_view_frame: [max_views]?u32 = @splat(null);
/// The same for views past `max_views`, which share one accumulator but each
/// keep their own GPU frame number. A small table, since this backend never
/// reaches those ids; past `max_other_views` distinct ids the oldest slot is
/// reused.
const max_other_views = 16;
var other_view_ids: [max_other_views]u16 = undefined;
var other_view_frame: [max_other_views]?u32 = @splat(null);
var other_view_len: usize = 0;
var other_view_next: usize = 0;

/// The dump period for these knob values: the explicit knob wins (`0` or
/// junk = off), else `--profile` turns on the default period.
pub fn periodFor(stats_value: ?[]const u8, profile_value: ?[]const u8) u32 {
    if (stats_value) |v| return std.fmt.parseInt(u32, v, 10) catch 0;
    if (profile_value != null) return default_period;
    return 0;
}

/// Read the knobs. Called when a bgfx context starts.
pub fn configure() void {
    knobs.load();
    period = periodFor(knobs.get(stats_knob), knobs.get(profile_knob));
    reset();
    forgetGpuFrames();
    if (period != 0) log.err("GPU stats every {d} frames", .{period});
}

pub fn enabled() bool {
    return period != 0;
}

/// Forget which GPU results were counted, as a new context restarts bgfx's
/// frame numbering.
fn forgetGpuFrames() void {
    last_gpu_frame = null;
    last_view_frame = @splat(null);
    other_view_frame = @splat(null);
    other_view_len = 0;
    other_view_next = 0;
}

fn reset() void {
    frames = 0;
    gpu = .{};
    cpu = .{};
    wait_render = .{};
    wait_submit = .{};
    views = @splat(.{});
    other_views = .{};
}

/// Count one presented frame; report and reset every `period` frames.
pub fn record(s: FrameSample) void {
    if (period == 0) return;
    accumulate(s);
    if (frames < period) return;
    report();
    reset();
}

/// True when `frame` is a GPU result not counted yet; remembers it.
fn fresh(last: *?u32, frame: u32) bool {
    if (last.*) |l| if (l == frame) return false;
    last.* = frame;
    return true;
}

/// `fresh` for a view past `max_views`, keyed by its id.
fn freshOther(view: u16, frame: u32) bool {
    for (other_view_ids[0..other_view_len], 0..) |id, i| {
        if (id == view) return fresh(&other_view_frame[i], frame);
    }
    const slot = if (other_view_len < max_other_views) blk: {
        other_view_len += 1;
        break :blk other_view_len - 1;
    } else blk: {
        const i = other_view_next;
        other_view_next = (other_view_next + 1) % max_other_views;
        break :blk i;
    };
    other_view_ids[slot] = view;
    other_view_frame[slot] = frame;
    return true;
}

fn accumulate(s: FrameSample) void {
    if (s.gpu_ms) |ms| {
        if (fresh(&last_gpu_frame, s.gpu_frame)) gpu.add(ms);
    }
    cpu.add(s.cpu_ms);
    wait_render.add(s.wait_render_ms);
    wait_submit.add(s.wait_submit_ms);
    for (s.views) |v| {
        if (v.view < max_views) {
            if (fresh(&last_view_frame[v.view], v.gpu_frame)) views[v.view].add(v.gpu_ms);
        } else if (freshOther(v.view, v.gpu_frame)) other_views.add(v.gpu_ms);
    }
    frames += 1;
}

fn report() void {
    log.err("[gpu] over {d} frames:", .{frames});
    if (gpu.n == 0) {
        // Also the case for a short window before bgfx's first timer query
        // completes, not only for a renderer without a GPU timer.
        log.err("[gpu] frame (GPU): no timer result in this window", .{});
    } else {
        line("frame (GPU)", gpu);
    }
    line("frame (CPU)", cpu);
    line("wait render", wait_render);
    line("wait submit", wait_submit);
    for (views, 0..) |v, id| {
        if (v.n == 0 or v.worst < view_threshold_ms) continue;
        var buf: [16]u8 = undefined;
        const name = std.fmt.bufPrint(&buf, "view {d}", .{id}) catch "view ?";
        line(name, v);
    }
    if (other_views.n != 0 and other_views.worst >= view_threshold_ms) line("(other views)", other_views);
}

fn line(name: []const u8, a: Acc) void {
    log.err("[gpu] {s}: worst={d:6.2}ms avg={d:6.2}ms", .{ name, a.worst, a.avg() });
}

/// `ticks` of a `freq` Hz timer, in milliseconds; 0 for a missing timer.
pub fn ticksToMs(ticks: i64, freq: i64) f64 {
    if (freq <= 0) return 0;
    return @as(f64, @floatFromInt(ticks)) * 1000.0 / @as(f64, @floatFromInt(freq));
}

/// GPU time between two timer reads, or null when the timer gave nothing
/// (no frequency, or an empty / inverted span).
pub fn gpuSpanMs(begin: i64, end: i64, freq: i64) ?f64 {
    if (freq <= 0 or end <= begin) return null;
    return ticksToMs(end - begin, freq);
}

const testing = std.testing;

test "the explicit knob wins; --profile alone uses the engine's dump interval" {
    try testing.expectEqual(@as(u32, 0), periodFor(null, null));
    try testing.expectEqual(default_period, periodFor(null, "1"));
    try testing.expectEqual(@as(u32, 30), periodFor("30", null));
    try testing.expectEqual(@as(u32, 30), periodFor("30", "1"));
    try testing.expectEqual(@as(u32, 0), periodFor("0", "1"));
    try testing.expectEqual(@as(u32, 0), periodFor("lots", "1"));
}

test "timer ticks convert to milliseconds; a missing GPU timer is null" {
    try testing.expectEqual(@as(f64, 16), ticksToMs(16_000, 1_000_000));
    try testing.expectEqual(@as(f64, 0), ticksToMs(5, 0));
    try testing.expectEqual(@as(?f64, 2), gpuSpanMs(1_000, 3_000, 1_000_000));
    try testing.expectEqual(@as(?f64, null), gpuSpanMs(0, 0, 1_000_000));
    try testing.expectEqual(@as(?f64, null), gpuSpanMs(3, 1, 1_000_000));
    try testing.expectEqual(@as(?f64, null), gpuSpanMs(0, 10, 0));
}

// `report()` logs at `err`, which fails a Zig test, so these drive
// `accumulate` and `reset` directly rather than reaching a period.
test "frames accumulate per view; reset clears the window" {
    reset();
    forgetGpuFrames();
    const v1 = [_]ViewSample{ .{ .view = 1, .gpu_ms = 4, .gpu_frame = 1 }, .{ .view = 2, .gpu_ms = 1, .gpu_frame = 1 } };
    accumulate(.{ .gpu_ms = 6, .gpu_frame = 1, .cpu_ms = 3, .wait_render_ms = 0.5, .wait_submit_ms = 0, .views = &v1 });
    const v2 = [_]ViewSample{ .{ .view = 1, .gpu_ms = 10, .gpu_frame = 2 }, .{ .view = 9999, .gpu_ms = 2, .gpu_frame = 2 } };
    accumulate(.{ .gpu_ms = null, .cpu_ms = 5, .wait_render_ms = 1.5, .wait_submit_ms = 0, .views = &v2 });
    try testing.expectEqual(@as(u32, 2), frames);
    try testing.expectEqual(@as(u32, 1), gpu.n);
    try testing.expectEqual(@as(f64, 6), gpu.worst);
    try testing.expectEqual(@as(f64, 4), cpu.avg());
    try testing.expectEqual(@as(f64, 1.5), wait_render.worst);
    try testing.expectEqual(@as(f64, 10), views[1].worst);
    try testing.expectEqual(@as(f64, 7), views[1].avg());
    try testing.expectEqual(@as(u32, 1), views[2].n);
    try testing.expectEqual(@as(u32, 1), other_views.n);
    reset();
    try testing.expectEqual(@as(u32, 0), frames);
    try testing.expectEqual(@as(u32, 0), views[1].n);
    try testing.expectEqual(@as(u32, 0), gpu.n);
}

test "a GPU result reported again while its query is pending is counted once" {
    reset();
    forgetGpuFrames();
    const a = [_]ViewSample{.{ .view = 3, .gpu_ms = 2, .gpu_frame = 7 }};
    const b = [_]ViewSample{.{ .view = 3, .gpu_ms = 10, .gpu_frame = 8 }};
    // 2 ms, the same 2 ms result again, then a new 10 ms result: the two
    // distinct results average 6 ms (counting the repeat would give 4.67).
    accumulate(.{ .gpu_ms = 2, .gpu_frame = 7, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0, .views = &a });
    accumulate(.{ .gpu_ms = 2, .gpu_frame = 7, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0, .views = &a });
    accumulate(.{ .gpu_ms = 10, .gpu_frame = 8, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0, .views = &b });
    try testing.expectEqual(@as(u32, 2), gpu.n);
    try testing.expectEqual(@as(f64, 6), gpu.avg());
    try testing.expectEqual(@as(u32, 2), views[3].n);
    try testing.expectEqual(@as(f64, 6), views[3].avg());
    // CPU timings and the report window still advance on every frame.
    try testing.expectEqual(@as(u32, 3), cpu.n);
    try testing.expectEqual(@as(u32, 3), frames);
    reset();
}

test "views past max_views each count a repeated GPU result once" {
    reset();
    forgetGpuFrames();
    // Two views past the table share `other_views`, but each keeps its own
    // frame number: both count on frame 7, neither on its repeat.
    const a = [_]ViewSample{ .{ .view = 300, .gpu_ms = 2, .gpu_frame = 7 }, .{ .view = 9999, .gpu_ms = 2, .gpu_frame = 7 } };
    const b = [_]ViewSample{ .{ .view = 300, .gpu_ms = 10, .gpu_frame = 8 }, .{ .view = 9999, .gpu_ms = 10, .gpu_frame = 8 } };
    accumulate(.{ .gpu_ms = null, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0, .views = &a });
    accumulate(.{ .gpu_ms = null, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0, .views = &a });
    accumulate(.{ .gpu_ms = null, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0, .views = &b });
    try testing.expectEqual(@as(u32, 4), other_views.n);
    try testing.expectEqual(@as(f64, 6), other_views.avg());
    try testing.expectEqual(@as(u32, 3), frames);
    reset();
}

test "off records nothing" {
    period = 0;
    reset();
    record(.{ .gpu_ms = 1, .cpu_ms = 1, .wait_render_ms = 0, .wait_submit_ms = 0 });
    try testing.expectEqual(@as(u32, 0), frames);
}
