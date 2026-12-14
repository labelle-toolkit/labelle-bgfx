#!/usr/bin/env bash
# Drives `zig build sdl2-link-check` through the real SDL2 wiring
# (sdl2_link.zig) on a Windows host and asserts which path ran
# (labelle-cli#471 S2):
#   1. SDL2 missing (LABELLE_SDL2_LIB -> empty dir, unset, and with a
#      pkg-config that exits 1): the build fails with exactly the one-line
#      message and no linker error.
#   2. `.gamepad = .none` (-Dgamepad_enabled=false) with SDL2 missing: builds.
#   3. SDL2 present (SDL2_PRESENT_LIB = a lib dir holding SDL2.dll): links.
#   4. Native means same OS, arch AND ABI (labelle-bgfx#166): an explicit
#      native-windows-gnu target is still checked, but -Dtarget=native-windows-msvc
#      (a different ABI from the GNU host) is a cross-compile and is not.
#   5. SDL2 found via LABELLE_SDL2_LIB is linked without pkg-config
#      (labelle-bgfx#166): a pkg-config whose sdl2 package points elsewhere
#      must not change the link.
# pkg-config is pointed at a non-existent exe so the result can't depend on
# whatever the runner happens to have installed.
set -uo pipefail

msg='error: SDL2 not found: set LABELLE_SDL2_LIB or use `.gamepad = .none`'
export PKG_CONFIG=labelle-no-pkg-config
empty="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/labelle-no-sdl2"
mkdir -p "$empty"
log="$empty.log"
failures=0

split_args() { # sets envs/zargs from: env assignments [-- zig args]
  envs=(); zargs=()
  while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do envs+=("$1"); shift; done
  [ "${1:-}" = "--" ] && shift
  zargs=("$@")
}

expect_missing() { # $1 = label; remaining = env assignments, then optional `--` zig args
  local label="$1"; shift
  split_args "$@"
  env "${envs[@]}" zig build sdl2-link-check ${zargs[@]+"${zargs[@]}"} >"$log" 2>&1
  local code=$?
  cat "$log"
  if [ "$code" -eq 0 ]; then
    echo "FAIL[$label]: build succeeded but SDL2 is missing"; failures=$((failures + 1)); return
  fi
  if ! grep -qxF -- "$msg" "$log"; then
    echo "FAIL[$label]: missing-SDL2 line not printed"; failures=$((failures + 1)); return
  fi
  if grep -q "unable to find dynamic system library" "$log"; then
    echo "FAIL[$label]: the linker ran (its error was printed)"; failures=$((failures + 1)); return
  fi
  if [ "$(grep -c "SDL2" "$log")" -ne 1 ]; then # two SDL modules in the graph, one line
    echo "FAIL[$label]: expected exactly one line mentioning SDL2"; failures=$((failures + 1)); return
  fi
  echo "ok[$label]"
}

expect_deferred() { # $1 = label; like expect_missing, but the check must NOT fire
  local label="$1"; shift
  split_args "$@"
  env "${envs[@]}" zig build sdl2-link-check ${zargs[@]+"${zargs[@]}"} >"$log" 2>&1
  if grep -qF -- "$msg" "$log"; then
    cat "$log"; echo "FAIL[$label]: missing line printed"; failures=$((failures + 1))
  else
    echo "ok[$label]"
  fi
}

expect_success() { # $1 = label; remaining = env assignments, then `--` zig args
  local label="$1"; shift
  split_args "$@"
  if env "${envs[@]}" zig build sdl2-link-check ${zargs[@]+"${zargs[@]}"} >"$log" 2>&1; then
    echo "ok[$label]"
  else
    cat "$log"; echo "FAIL[$label]: build failed"; failures=$((failures + 1))
  fi
}

empty_w="$(cygpath -w "$empty" 2>/dev/null || echo "$empty")"
expect_missing "env -> empty dir" "LABELLE_SDL2_LIB=$empty_w"
expect_missing "env unset" -u LABELLE_SDL2_LIB
# A pkg-config that runs but doesn't know sdl2 (exit 1) must not count as
# "found": `false` stands in for it. (`type -P`: the executable, not the
# shell builtin, so Zig can spawn it by path.)
false_exe="$(type -P false)"
expect_missing "pkg-config without sdl2" "LABELLE_SDL2_LIB=$empty_w" "PKG_CONFIG=$(cygpath -w "$false_exe" 2>/dev/null || echo "$false_exe")"
# Control for the scenario above: a pkg-config that exits 0 (`true`) must be
# trusted, i.e. the check defers to Zig (whose link then fails its own way).
# Proves the probe really runs pkg-config and reads its exit status.
true_exe="$(type -P true)"
expect_deferred "pkg-config knows sdl2 -> deferred to Zig" "LABELLE_SDL2_LIB=$empty_w" "PKG_CONFIG=$(cygpath -w "$true_exe" 2>/dev/null || echo "$true_exe")"
# Native = same OS, arch AND ABI as the host (whose Zig is windows-gnu). An
# explicit native triple is still checked; a different ABI is a cross-compile,
# so it links SDL2 by name as before (and fails Zig's own way here).
expect_missing "explicit native-windows-gnu target" "LABELLE_SDL2_LIB=$empty_w" -- -Dtarget=native-windows-gnu
expect_deferred "native-windows-msvc target -> cross, not checked" "LABELLE_SDL2_LIB=$empty_w" -- -Dtarget=native-windows-msvc
expect_success "gamepad opt-out, SDL2 missing" "LABELLE_SDL2_LIB=$empty_w" -- -Dgamepad_enabled=false
if [ -n "${SDL2_PRESENT_LIB:-}" ]; then
  expect_success "SDL2 present" "LABELLE_SDL2_LIB=$SDL2_PRESENT_LIB" --
  # A pkg-config that knows sdl2 but points at a library that doesn't exist.
  # Zig's default lookup would take its `-l` flag and fail to link; with SDL2
  # found in LABELLE_SDL2_LIB, pkg-config must not be consulted at all.
  # (A .cmd, so Zig can spawn it on Windows; CRLF line endings for cmd.exe.)
  fake_pc="$empty.pkg-config/pkg-config.cmd"
  mkdir -p "$(dirname "$fake_pc")"
  printf '@echo off\r\nif "%%~1"=="--list-all" goto list\r\necho -lSDL2_labelle_bogus\r\nexit /b 0\r\n:list\r\necho sdl2 SDL2 - labelle fake pkg-config\r\n' >"$fake_pc"
  fake_pc_w="$(cygpath -w "$fake_pc" 2>/dev/null || echo "$fake_pc")"
  # Negative control: with no SDL2 in LABELLE_SDL2_LIB, the probe trusts the
  # fake (`--exists` exits 0) and Zig's default lookup takes its flags, so the
  # link must fail naming the bogus library. Proves the fake really affects
  # default linking, so the success case below means pkg-config was skipped.
  env "LABELLE_SDL2_LIB=$empty_w" "PKG_CONFIG=$fake_pc_w" zig build sdl2-link-check >"$log" 2>&1
  code=$?
  if [ "$code" -ne 0 ] && grep -q "SDL2_labelle_bogus" "$log"; then
    echo "ok[fake pkg-config drives the default link]"
  else
    cat "$log"; echo "FAIL[fake pkg-config drives the default link]: expected a link failure naming SDL2_labelle_bogus"; failures=$((failures + 1))
  fi
  expect_success "SDL2 present, pkg-config points elsewhere" "LABELLE_SDL2_LIB=$SDL2_PRESENT_LIB" "PKG_CONFIG=$fake_pc_w" --
else
  echo "FAIL: SDL2_PRESENT_LIB not set"; failures=$((failures + 1))
fi

[ "$failures" -eq 0 ] || { echo "$failures sdl2-link-check scenario(s) failed"; exit 1; }
echo "all sdl2-link-check scenarios passed"
