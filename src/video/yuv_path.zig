//! Which path a playing clip draws with: GPU-YUV (three R8 planes + `fs_yuv`)
//! or the CPU RGBA fallback (labelle-bgfx#261).
//!
//! The player picks the path when a clip starts. On GL/GLES the `fs_yuv`
//! program's GPU build has not settled yet at that point (bgfx reports it as
//! pending for a frame or two), so a clip can start on the GPU path and only
//! later learn that the driver rejected the shader (`programs.ensureYuvProgram`
//! then latches `yuv_failed`). Drawing on would submit nothing, and the clip
//! would stay black to the end. So the player asks again each update while it
//! is on the GPU path, and moves to the CPU path once the program is gone.
//!
//! The move is one way: a clip on the CPU path never goes back to GPU-YUV,
//! even if the program becomes ready later.
//!
//! Pure Zig, host-tested.

const std = @import("std");

pub const Path = enum { gpu_yuv, cpu_rgba };

/// The path a clip on `current` uses from now on. `program` is anything with a
/// `ready() bool` method (the player passes a wrapper over
/// `texture.yuvProgramReady`). It is only asked while the clip is on the GPU
/// path, so a CPU clip never makes the renderer build the YUV program.
pub fn next(current: Path, program: anytype) Path {
    return switch (current) {
        .cpu_rgba => .cpu_rgba,
        .gpu_yuv => if (program.ready()) .gpu_yuv else .cpu_rgba,
    };
}

/// Test double: replays a scripted sequence of readiness answers (one per
/// `ready()` call) and counts the calls.
const ScriptedProgram = struct {
    answers: []const bool,
    calls: usize = 0,

    pub fn ready(self: *ScriptedProgram) bool {
        const a = self.answers[@min(self.calls, self.answers.len - 1)];
        self.calls += 1;
        return a;
    }
};

test "a GPU clip whose program stays ready stays on the GPU path" {
    var prog: ScriptedProgram = .{ .answers = &.{true} };
    var path: Path = .gpu_yuv;
    for (0..5) |_| path = next(path, &prog);
    try std.testing.expectEqual(Path.gpu_yuv, path);
    try std.testing.expectEqual(@as(usize, 5), prog.calls);
}

test "a GPU clip moves to the CPU path once the program fails mid-clip" {
    // Ready at init (the GL build is still pending), ready for two updates,
    // then the driver's rejection settles and ensureYuvProgram latches.
    var prog: ScriptedProgram = .{ .answers = &.{ true, true, true, false } };
    var path: Path = next(.gpu_yuv, &prog); // the init-time check
    try std.testing.expectEqual(Path.gpu_yuv, path);
    path = next(path, &prog);
    try std.testing.expectEqual(Path.gpu_yuv, path);
    path = next(path, &prog);
    try std.testing.expectEqual(Path.gpu_yuv, path);
    path = next(path, &prog);
    try std.testing.expectEqual(Path.cpu_rgba, path);
}

test "the move to the CPU path is one way and stops asking the program" {
    var prog: ScriptedProgram = .{ .answers = &.{ false, true } };
    var path = next(.gpu_yuv, &prog);
    try std.testing.expectEqual(Path.cpu_rgba, path);
    // The program reports ready again (e.g. rebuilt after a surface loss):
    // the clip already released its planes and stays on the CPU path.
    for (0..3) |_| path = next(path, &prog);
    try std.testing.expectEqual(Path.cpu_rgba, path);
    try std.testing.expectEqual(@as(usize, 1), prog.calls);
}

test "a clip that started on the CPU path never asks for the YUV program" {
    var prog: ScriptedProgram = .{ .answers = &.{true} };
    try std.testing.expectEqual(Path.cpu_rgba, next(.cpu_rgba, &prog));
    try std.testing.expectEqual(@as(usize, 0), prog.calls);
}
