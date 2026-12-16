//! bgfx side of the GPU stats (labelle-bgfx#217, item 4): turns bgfx's
//! profiler on when `gpu_stats` is enabled and feeds it `bgfx.getStats()`
//! after every presented frame. Runs on the render thread.
const bgfx = @import("zbgfx").bgfx;
const stats = @import("gpu_stats.zig");

/// Read the knobs and, when on, enable bgfx's profiler: without
/// `BGFX_DEBUG_PROFILER` bgfx fills no per-view times. Called after every
/// `bgfx.init`, since a new context starts with the debug flags cleared.
pub fn contextStarted() void {
    stats.configure();
    if (!stats.enabled()) return;
    bgfx.setDebug(bgfx.DebugFlags_Profiler, .{ .idx = 0xffff }, 0);
}

/// After `bgfx.frame()`: the stats of the frame bgfx last rendered.
pub fn frameEnd() void {
    if (!stats.enabled()) return;
    const ptr = bgfx.getStats();
    if (ptr == null) return;
    const s: *const bgfx.Stats = ptr;
    var buf: [512]stats.ViewSample = undefined;
    var n: usize = 0;
    if (s.viewStats != null) {
        for (s.viewStats[0..@min(s.numViewStats, buf.len)]) |v| {
            const ms = stats.gpuSpanMs(v.gpuTimeBegin, v.gpuTimeEnd, s.gpuTimerFreq) orelse continue;
            buf[n] = .{ .view = v.view, .gpu_ms = ms, .gpu_frame = v.gpuFrameNum };
            n += 1;
        }
    }
    stats.record(.{
        .gpu_ms = stats.gpuSpanMs(s.gpuTimeBegin, s.gpuTimeEnd, s.gpuTimerFreq),
        .gpu_frame = s.gpuFrameNum,
        .cpu_ms = stats.ticksToMs(s.cpuTimeFrame, s.cpuTimerFreq),
        .wait_render_ms = stats.ticksToMs(s.waitRender, s.cpuTimerFreq),
        .wait_submit_ms = stats.ticksToMs(s.waitSubmit, s.cpuTimerFreq),
        .views = buf[0..n],
    });
}
