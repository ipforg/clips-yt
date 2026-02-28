#!/usr/bin/env bash
#
# test_slice_clip_render.sh
#
# Purpose:
#   Manual + semi-automated test harness for slice_clip_render.sh
#
# What this validates (hard requirements):
#   - Hook slice uses buffers FIRST, then fade-in is applied (fade starts at t=0 of the sliced hook output)
#   - Hook fade-in is visible (video + audio)
#   - Main/long clip fade-out is visible (video + audio)
#   - When intro is used: intro crossfades into main (video + audio)
#   - Buffers/extra spacing around:
#       * hook start
#       * hook end
#       * main start
#       * main end
#     can be adjusted (CLI overrides) and behave as "slice-with-buffer THEN fade THEN join/crossfade"
#
# NEW requirements validated:
#   - If SLICE_CLIPS_INTRO_CLIP is empty: crossfade hook -> main (no intro inserted)
#   - If SLICE_CLIPS_INTRO_CLIP is non-empty but file missing: error + exit
#   - Flag to not include intro clip: hook + main only
#     Pipeline for hook+main-only:
#       1) Slice hook (buffers)
#       2) Slice main (buffers)
#       3) Fade-in hook
#       4) Crossfade hook -> main
#       5) Fade-out main
#
# Usage:
#   1) Set INPUT_VIDEO to a real file
#   2) Set INTRO_CLIP to your intro clip (optional for new tests)
#   3) Ensure slice_clip_render.sh is executable
#   4) Run this script
#

# ============================================================
# REQUIRED CONFIG
# ============================================================

INPUT_VIDEO="../mocks/2026-02-19 intro, talking to Nish eagle .mp4"
INTRO_CLIP="../mocks/intro_clip.mp4"

RENDER_SCRIPT="./slice_clip_render.sh"
OUT_DIR="./slice_clip_render_test_outputs"

# ============================================================
# Time config for test cases (edit as needed)
# ============================================================

HOOK_START="00:00:10"
HOOK_END="00:00:20"

MAIN_START="00:00:30"
MAIN_END="00:01:10"

# ============================================================
# Pre-flight
# ============================================================

mkdir -p "$OUT_DIR"

if [[ ! -f "$INPUT_VIDEO" ]]; then
  echo "ERROR: INPUT_VIDEO does not exist: $INPUT_VIDEO"
  exit 1
fi

# INTRO_CLIP is used by tests that include intro. We validate per-test.
if [[ ! -x "$RENDER_SCRIPT" ]]; then
  echo "ERROR: slice_clip_render.sh not found or not executable at: $RENDER_SCRIPT"
  exit 1
fi

echo "Using input video : $INPUT_VIDEO"
echo "Default intro clip: $INTRO_CLIP"
echo "Output dir        : $OUT_DIR"
echo

# ============================================================
# Helpers
# ============================================================

run_test() {
  local name="$1"
  shift

  echo "============================================================"
  echo "TEST: $name"
  echo "------------------------------------------------------------"

  echo "Dry run:"
  "$RENDER_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@" \
    --dry-run
  local dry_rc=$?
  echo "Dry run exit code: $dry_rc"
  echo

  echo "Real run:"
  "$RENDER_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@"
  local real_rc=$?
  echo "Real run exit code: $real_rc"
  echo
}

run_test_env_intro() {
  # run_test_env_intro "Name" "INTRO_VALUE" <args...>
  local name="$1"
  local intro_value="$2"
  shift 2

  echo "============================================================"
  echo "TEST: $name"
  echo "------------------------------------------------------------"
  echo "SLICE_CLIPS_INTRO_CLIP='${intro_value}'"
  echo

  echo "Dry run:"
  SLICE_CLIPS_INTRO_CLIP="$intro_value" \
  "$RENDER_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@" \
    --dry-run
  local dry_rc=$?
  echo "Dry run exit code: $dry_rc"
  echo

  echo "Real run:"
  SLICE_CLIPS_INTRO_CLIP="$intro_value" \
  "$RENDER_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@"
  local real_rc=$?
  echo "Real run exit code: $real_rc"
  echo
}

run_expect_fail() {
  local name="$1"
  shift

  echo "============================================================"
  echo "TEST (expect fail): $name"
  echo "------------------------------------------------------------"

  "$RENDER_SCRIPT" "$@"
  local rc=$?

  if [[ $rc -eq 0 ]]; then
    echo "ERROR: Expected failure, but got exit code 0"
    echo
    return 1
  fi

  echo "OK: Failed as expected (exit code: $rc)"
  echo
  return 0
}

run_expect_fail_env_intro() {
  # run_expect_fail_env_intro "Name" "INTRO_VALUE" <args...>
  local name="$1"
  local intro_value="$2"
  shift 2

  echo "============================================================"
  echo "TEST (expect fail): $name"
  echo "------------------------------------------------------------"
  echo "SLICE_CLIPS_INTRO_CLIP='${intro_value}'"
  echo

  SLICE_CLIPS_INTRO_CLIP="$intro_value" \
  "$RENDER_SCRIPT" "$@"
  local rc=$?

  if [[ $rc -eq 0 ]]; then
    echo "ERROR: Expected failure, but got exit code 0"
    echo
    return 1
  fi

  echo "OK: Failed as expected (exit code: $rc)"
  echo
  return 0
}

# ============================================================
# TEST CASES
# ============================================================

#
# 1) Full pipeline (hook + intro + crossfade into main + main fade-out)
#
# Requires intro clip to exist.
#
if [[ ! -f "$INTRO_CLIP" ]]; then
  echo "ERROR: INTRO_CLIP does not exist but is required for test 1: $INTRO_CLIP"
  exit 1
fi

run_test_env_intro "1) Hook + Intro + Crossfade Intro→Main + Main Fade-out" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test1_full_pipeline.mp4"

#
# 2) Main-only (no hook): should still apply main fade-out
#
run_test "2) Main-only (fade-out expected)" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test2_main_only.mp4"

#
# 3) Buffers applied before fades (hook + main start/end)
#
run_test_env_intro "3) Buffers applied before fades (hook + main start/end)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-start-buffer 2 \
  --hook-end-buffer 3 \
  --clip-start-buffer 4 \
  --clip-end-buffer 5 \
  --output "$OUT_DIR/test3_buffers_before_fades.mp4"

#
# 4) Hook start buffer clamps to 0
#
run_test_env_intro "4) Hook start buffer clamps to 0 (fade from start of sliced hook)" "$INTRO_CLIP" \
  --hook-start "00:00:02" \
  --hook-end   "00:00:10" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-start-buffer 5 \
  --hook-end-buffer 0 \
  --clip-start-buffer 0 \
  --clip-end-buffer 0 \
  --output "$OUT_DIR/test4_hook_start_clamp.mp4"

#
# 5) Short intro→main crossfade (0.25s)
#
run_test_env_intro "5) Short intro→main crossfade (0.25s)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --intro-xfade-sec 0.25 \
  --output "$OUT_DIR/test5_short_xfade.mp4"

#
# 6) Longer fades (hook fade-in + main fade-out)
#
run_test_env_intro "6) Longer fades (hook fade-in + main fade-out)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-fade-in-sec 2.0 \
  --main-fade-out-sec 2.0 \
  --output "$OUT_DIR/test6_longer_fades.mp4"

#
# 7) Output path contains spaces
#
run_test_env_intro "7) Output path contains spaces" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test 7 output with spaces.mp4"

#
# X) keep tmp preserves temp dir
#
run_test_env_intro "X) keep tmp preserves temp dir" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --keep-tmp \
  --output "$OUT_DIR/test_keep_tmp.mp4"

# ============================================================
# NEW REQUIREMENT TEST CASES
# ============================================================

#
# NR1) If intro clip value is empty then crossfade hook -> main (no intro inserted)
#
# Assumes slice_clip_render.sh behavior:
#   - hook path still valid
#   - empty SLICE_CLIPS_INTRO_CLIP means "skip intro"
#
run_test_env_intro "NR1) Empty intro env => Hook crossfades directly into Main" "" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test_nr1_empty_intro_hook_to_main.mp4"

#
# NR2) If intro clip value is non-empty and file doesn't exist => error + exit
#
run_expect_fail_env_intro "NR2) Non-empty intro env but missing file => error" "$OUT_DIR/does_not_exist_intro.mp4" \
  --input "$INPUT_VIDEO" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test_nr2_should_fail.mp4"

#
# NR3) Flag to not include intro clip: hook + main only
#
# Assumes slice_clip_render.sh supports:
#   --no-intro
#
run_test_env_intro "NR3) --no-intro => Hook crossfades directly into Main (even if intro set)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --no-intro \
  --output "$OUT_DIR/test_nr3_no_intro_flag_hook_to_main.mp4"

# ============================================================
# ERROR HANDLING TEST CASES
# ============================================================

#
# E1) Missing required args
#
run_expect_fail "E1) Missing required args (no clip-start/end/output)" \
  --input "$INPUT_VIDEO"

#
# E2) Bad input filepath
#
run_expect_fail "E2) Bad input filepath" \
  --input "$OUT_DIR/does_not_exist.mp4" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e2_should_fail.mp4"

#
# E3) Bad intro env (unset) for intro-required mode
#
# Here we interpret "unset/empty intro" as allowed only for NR1/NR3-style behavior.
# For the classic "intro-required" pipeline, we explicitly set a missing intro to validate failure.
#
run_expect_fail_env_intro "E3) Intro required but missing => fail (legacy behavior check)" "" \
  --input "$INPUT_VIDEO" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e3_should_fail.mp4"

#
# E4) Hook start/end mismatch
#
run_expect_fail "E4) Hook start/end mismatch" \
  --input "$INPUT_VIDEO" \
  --hook-start "$HOOK_START" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e4_should_fail.mp4"

#
# E5) Bad time format
#
run_expect_fail "E5) Bad time format (clip-start)" \
  --input "$INPUT_VIDEO" \
  --clip-start "1:2:3" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e5_should_fail.mp4"

#
# E6) Unknown arg
#
run_expect_fail "E6) Unknown arg" \
  --input "$INPUT_VIDEO" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e6_should_fail.mp4" \
  --wat

echo "============================================================"
echo "All tests executed."
echo "Inspect outputs in: $OUT_DIR"
echo
echo "Visual validation checklist:"
echo "  - test1_full_pipeline.mp4:"
echo "      * Hook starts from black/silence and ramps up (fade-in)."
echo "      * Hook ends, intro plays, then intro crossfades into main."
echo "      * Main ends by fading out to black/silence."
echo "  - test_nr1_empty_intro_hook_to_main.mp4:"
echo "      * Hook fades in, then directly crossfades into main (no intro segment)."
echo "      * Main still fades out."
echo "  - test_nr3_no_intro_flag_hook_to_main.mp4:"
echo "      * Even though intro is set, intro is skipped; hook crossfades into main."
echo "============================================================"