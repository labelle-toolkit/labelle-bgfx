//! When this backend honours `LABELLE_SDL2_LIB` (passed to
//! `sdl2_link.link` as `honor_env`). Kept out of `sdl2_link.zig`, which is
//! shared with other backends (e.g. labelle-wgpu), because each backend keeps
//! its own gating rule.
const std = @import("std");

/// The OS + CPU architecture of a build target or of the build host.
pub const Platform = struct {
    os: std.Target.Os.Tag,
    arch: std.Target.Cpu.Arch,

    pub fn of(t: std.Target) Platform {
        return .{ .os = t.os.tag, .arch = t.cpu.arch };
    }
};

/// Whether `LABELLE_SDL2_LIB` is in play: a Windows target built on a
/// Windows host of the same CPU architecture. The value names a host
/// directory (what `labelle` provisions is the host's x86_64 SDL2), so an
/// x86_64 host building for `aarch64-windows-gnu` (or x86) must not link
/// against it, just as a cross-OS build doesn't (labelle-sdl#8).
pub fn honoursEnv(target: Platform, host: Platform) bool {
    return target.os == .windows and host.os == .windows and target.arch == host.arch;
}

// ── Tests ────────────────────────────────────────────────────────────

const win64: Platform = .{ .os = .windows, .arch = .x86_64 };

test "honoursEnv: Windows target on a Windows host of the same arch" {
    try std.testing.expect(honoursEnv(win64, win64));
    const win_arm: Platform = .{ .os = .windows, .arch = .aarch64 };
    try std.testing.expect(honoursEnv(win_arm, win_arm));
}

test "honoursEnv: non-Windows host or target ignores the env var" {
    const linux64: Platform = .{ .os = .linux, .arch = .x86_64 };
    const mac_arm: Platform = .{ .os = .macos, .arch = .aarch64 };
    try std.testing.expect(!honoursEnv(linux64, linux64));
    try std.testing.expect(!honoursEnv(mac_arm, mac_arm));
    // Cross-OS: the host path means nothing for the target.
    try std.testing.expect(!honoursEnv(win64, linux64));
    try std.testing.expect(!honoursEnv(linux64, win64));
}

test "honoursEnv: same-OS cross-arch Windows builds ignore the env var" {
    const win_arm: Platform = .{ .os = .windows, .arch = .aarch64 };
    const win32: Platform = .{ .os = .windows, .arch = .x86 };
    // An x86_64 host's MinGW lib dir would hand the linker an x86_64 import
    // lib for an aarch64 (or x86) target.
    try std.testing.expect(!honoursEnv(win_arm, win64));
    try std.testing.expect(!honoursEnv(win32, win64));
    try std.testing.expect(!honoursEnv(win64, win_arm));
}
