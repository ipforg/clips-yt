#!/usr/bin/env bash
#
# test_slice_clip_render.sh
#
# Purpose:
#   Manual + semi-automated test harness for slice_clip_render.sh
#
# What this validates (hard requirements):
#   - Buffers are applied FIRST, then fades, then join/crossfade
#   - Hook fade-in is visible (video + audio)
#   - Main fade-out is visible (video + audio)
#   - Intro (when used) is inserted after hook, then intro crossfades into main
#   - New behaviors:
#       * If intro env is empty: hook transitions directly into main
#       * If intro env is set but file missing: script fails (file not found)
#       * --no-intro skips intro even if env is set
#       * Hook -> Main transition modes (when no intro):
#           - crossfade (overlap blend)
#           - dip (fade-out hook, fade-in main; no overlap)
#
# Usage:
#   1) Set INPUT_VIDEO to a real file
#   2) Set INTRO_CLIP to a real intro clip (optional but recommended)
#   3) Ensure slice_clip_render.sh is executable
#   4) Run this script
#
# Notes:
#   - Designed for human inspection + validation.
#   - Runs --dry-run first, then real runs for outputs.
#   - Assumes slice_clip_render.sh exists in same directory.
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

# For clamp test (adjust if your video doesn’t have content that early)
HOOK_START_NEAR_ZERO="00:00:02"
HOOK_END_NEAR_ZERO="00:00:10"

# ============================================================
# Pre-flight
# ============================================================

mkdir -p "$OUT_DIR"

if [[ ! -f "$INPUT_VIDEO" ]]; then
  echo "ERROR: INPUT_VIDEO does not exist: $INPUT_VIDEO"
  exit 1
fi

if [[ -n "$INTRO_CLIP" && ! -f "$INTRO_CLIP" ]]; then
  echo "ERROR: INTRO_CLIP does not exist: $INTRO_CLIP"
  exit 1
fi

if [[ ! -x "$RENDER_SCRIPT" ]]; then
  echo "ERROR: slice_clip_render.sh not found or not executable at: $RENDER_SCRIPT"
  exit 1
fi

echo "Using input video : $INPUT_VIDEO"
echo "Using intro clip  : $INTRO_CLIP"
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

run_test_with_env() {
  local name="$1"
  local intro_env="$2"
  shift 2

  echo "============================================================"
  echo "TEST: $name"
  echo "------------------------------------------------------------"
  echo "SLICE_CLIPS_INTRO_CLIP=$intro_env"
  echo

  echo "Dry run:"
  SLICE_CLIPS_INTRO_CLIP="$intro_env" \
  "$RENDER_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@" \
    --dry-run
  local dry_rc=$?
  echo "Dry run exit code: $dry_rc"
  echo

  echo "Real run:"
  SLICE_CLIPS_INTRO_CLIP="$intro_env" \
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

  "$RENDER_SCRIPT" \
    "$@"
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

run_expect_fail_with_env() {
  local name="$1"
  local intro_env="$2"
  shift 2

  echo "============================================================"
  echo "TEST (expect fail): $name"
  echo "------------------------------------------------------------"
  echo "SLICE_CLIPS_INTRO_CLIP=$intro_env"
  echo

  SLICE_CLIPS_INTRO_CLIP="$intro_env" \
  "$RENDER_SCRIPT" \
    "$@"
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
# 1) Full pipeline (hook + intro + crossfade intro -> main + main fade-out)
#
run_test_with_env "1) Hook + Intro + Crossfade Intro→Main + Main Fade-out" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test1_full_pipeline_intro.mp4"

#
# 2) Main-only (no hook): should still apply main fade-out
#
run_test_with_env "2) Main-only (fade-out expected)" "$INTRO_CLIP" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test2_main_only.mp4"

#
# 3) Buffers applied before fades (hook start/end + main start)
#
run_test_with_env "3) Buffers applied before fades (hook start/end + main start)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-start-buffer 2 \
  --hook-end-buffer 3 \
  --clip-start-buffer 4 \
  --output "$OUT_DIR/test3_buffers_before_fades.mp4"

#
# 4) Hook start buffer clamps to 0 (still fades from start of sliced hook)
#
run_test_with_env "4) Hook start buffer clamps to 0 (fade still starts at 0 of sliced hook)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START_NEAR_ZERO" \
  --hook-end   "$HOOK_END_NEAR_ZERO" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-start-buffer 5 \
  --hook-end-buffer 0 \
  --clip-start-buffer 0 \
  --output "$OUT_DIR/test4_hook_start_clamp.mp4"

#
# 5) Short intro→main crossfade (0.25s)
#
run_test_with_env "5) Short intro→main crossfade (0.25s)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --intro-xfade-sec 0.25 \
  --output "$OUT_DIR/test5_short_intro_xfade.mp4"

#
# 6) Longer fades (hook fade-in + main fade-out)
#
run_test_with_env "6) Longer fades (hook fade-in + main fade-out)" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-fade-in-sec 2.0 \
  --main-fade-out-sec 2.0 \
  --output "$OUT_DIR/test6_longer_fades.mp4"

#
# 7) Paths with spaces
#
run_test_with_env "7) Output path contains spaces" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test 7 output with spaces.mp4"

#
# 8) keep tmp preserves temp dir
#
run_test_with_env "8) keep tmp preserves temp dir" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --keep-tmp \
  --output "$OUT_DIR/test8_keep_tmp.mp4"

# ============================================================
# NEW REQUIREMENTS: NO INTRO BEHAVIOR
# ============================================================

#
# 9) Intro env empty => hook transitions directly into main (default transition)
#
run_test_with_env "9) Intro empty => Hook transitions directly into Main" "" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test9_no_intro_env_empty.mp4"

#
# 10) Intro env set but --no-intro => hook transitions directly into main
#
run_test_with_env "10) --no-intro skips intro even if env is set" "$INTRO_CLIP" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --no-intro \
  --output "$OUT_DIR/test10_no_intro_flag.mp4"

#
# 11) Intro env set but missing file => error
#
run_expect_fail_with_env "11) Intro env set but file missing => fail" "$OUT_DIR/does_not_exist_intro.mp4" \
  --input "$INPUT_VIDEO" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e11_should_fail.mp4"

# ============================================================
# NEW REQUIREMENTS: HOOK -> MAIN TRANSITION MODES (NO INTRO)
# ============================================================

#
# 12) No intro + hook->main transition = crossfade
#
run_test_with_env "12) No intro + hook->main transition: crossfade" "" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-to-main-transition crossfade \
  --intro-xfade-sec 0.35 \
  --output "$OUT_DIR/test12_no_intro_crossfade.mp4"

#
# 13) No intro + hook->main transition = dip (fade-out then fade-in; no overlap)
#
run_test_with_env "13) No intro + hook->main transition: dip (0.25 out, 0.25 in)" "" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-to-main-transition dip \
  --hook-to-main-dip-out-sec 0.25 \
  --hook-to-main-dip-in-sec 0.25 \
  --output "$OUT_DIR/test13_no_intro_dip.mp4"

#
# 14) Invalid transition mode => fail
#
run_expect_fail_with_env "14) Invalid hook->main transition mode => fail" "" \
  --input "$INPUT_VIDEO" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-to-main-transition wat \
  --output "$OUT_DIR/e14_should_fail.mp4"

# ============================================================
# ERROR HANDLING TEST CASES (existing)
# ============================================================

#
# E1) Missing required args
#
run_expect_fail_with_env "E1) Missing required args (no clip-start/end/output)" "$INTRO_CLIP" \
  --input "$INPUT_VIDEO"

#
# E2) Bad input filepath
#
run_expect_fail_with_env "E2) Bad input filepath" "$INTRO_CLIP" \
  --input "$OUT_DIR/does_not_exist.mp4" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e2_should_fail.mp4"

#
# E3) Hook start/end mismatch
#
run_expect_fail_with_env "E3) Hook start/end mismatch" "$INTRO_CLIP" \
  --input "$INPUT_VIDEO" \
  --hook-start "$HOOK_START" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e3_should_fail.mp4"

#
# E4) Bad time format
#
run_expect_fail_with_env "E4) Bad time format (clip-start)" "$INTRO_CLIP" \
  --input "$INPUT_VIDEO" \
  --clip-start "1:2:3" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e4_should_fail.mp4"

#
# E5) Unknown arg
#
run_expect_fail_with_env "E5) Unknown arg" "$INTRO_CLIP" \
  --input "$INPUT_VIDEO" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e5_should_fail.mp4" \
  --wat

echo "============================================================"
echo "All tests executed."
echo "Inspect outputs in: $OUT_DIR"
echo
echo "Visual validation checklist:"
echo "  - test1_full_pipeline_intro.mp4:"
echo "      * Hook starts from black/silence and ramps up (fade-in)."
echo "      * Hook ends, intro plays, then intro crossfades into main."
echo "      * Main ends by fading out to black/silence."
echo "  - test9_no_intro_env_empty.mp4 / test10_no_intro_flag.mp4:"
echo "      * No intro; hook transitions directly into main."
echo "  - test12_no_intro_crossfade.mp4:"
echo "      * Hook overlaps/blends into main for the crossfade duration."
echo "  - test13_no_intro_dip.mp4:"
echo "      * Hook fades down to black/silence, THEN main fades up (no overlap)."
echo "  - test3_buffers_before_fades.mp4:"
echo "      * Hook and main contain extra lead-in/out before fades start."
echo "      * Fade-in still begins at 0 of the *sliced* hook file."
echo "============================================================"