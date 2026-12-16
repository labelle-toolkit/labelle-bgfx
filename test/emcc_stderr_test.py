"""A successful emcc link prints no `failed command:` (labelle-bgfx#167; no SDK needed).

A fake emcc writes Emscripten's cold-start sanity-check line to stderr, the way
the first link on a fresh emsdk does, and the real Zig Run step links through
the hook's `quietEmccStderr`.
"""
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SANITY_LINE = "shared:INFO: (Emscripten: Running sanity checks)"


class EmccStderrTest(unittest.TestCase):
    def build(self, fail):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            shutil.copyfile(Path(__file__).resolve().parents[1] / "backend.hook.zig", root / "hook.zig")
            (root / "build.zig").write_text('''
const std = @import("std");
const hook = @import("hook.zig");
pub fn build(b: *std.Build) void {
    const run = std.Build.Step.Run.create(b, "emcc");
    run.addArg(b.option([]const u8, "python", "Python").?);
    run.addFileArg(b.path("emcc.py"));
    hook.pinEmConfig(run, "sdk-config");
    hook.quietEmccStderr(run);
    run.addArg("-o");
    const html = run.addOutputFileArg("game.html");
    const install = b.addInstallDirectory(.{
        .source_dir = html.dirname(),
        .install_dir = .prefix,
        .install_subdir = "web",
        .exclude_extensions = &.{hook.emcc_stderr_basename},
    });
    b.default_step.dependOn(&install.step);
}
''')
            (root / "emcc.py").write_text(f'''
import pathlib, sys
print({SANITY_LINE!r}, file=sys.stderr)
if {fail!r}:
    print("emcc: error: undefined symbol: missing_fn", file=sys.stderr)
    sys.exit(1)
pathlib.Path(sys.argv[-1]).write_text("module")
''')
            result = subprocess.run(
                [os.environ.get("ZIG", "zig"), "build", "--summary", "all", f"-Dpython={sys.executable}"],
                cwd=root, capture_output=True, text=True,
            )
            web = root / "zig-out" / "web"
            installed = sorted(p.name for p in web.iterdir()) if web.is_dir() else []
            return result, installed

    def test_cold_link_success_prints_no_failed_command(self):
        result, installed = self.build(fail=False)
        output = result.stdout + result.stderr
        self.assertEqual(result.returncode, 0, output)
        self.assertNotIn("failed command:", output)
        self.assertNotIn(SANITY_LINE, output)
        # The captured stderr is not shipped with the web build.
        self.assertEqual(installed, ["game.html"])

    def test_failed_link_still_shows_emcc_stderr(self):
        result, _ = self.build(fail=True)
        output = result.stdout + result.stderr
        self.assertNotEqual(result.returncode, 0, output)
        self.assertIn("emcc: error: undefined symbol: missing_fn", output)
        self.assertIn(SANITY_LINE, output)


if __name__ == "__main__":
    unittest.main()
