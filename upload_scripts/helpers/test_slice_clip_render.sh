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
#   - Intro is inserted after hook, then intro crossfades into main (video + audio)
#   - Main/long clip fade-out is visible (video + audio)
#   - Buffers/extra spacing around:
#       * hook start
#       * hook end
#       * main start
#     can be adjusted (globals or CLI overrides) and behave as "slice-with-buffer THEN fade THEN join/crossfade"
#
# Usage:
#   1) Set INPUT_VIDEO to a real file
#   2) Set INTRO_CLIP to your intro clip
#   3) Ensure slice_clip_render.sh is executable
#   4) Run this script
#
# Notes:
#   - Designed for human inspection + validation.
#   - Runs --dry-run first where available, then real runs for outputs.
#   - Assumes slice_clip_render.sh exists in same directory.
#

# ============================================================
# REQUIRED CONFIG
# ============================================================

# Set this to a real input file for testing.
INPUT_VIDEO="../mocks/2026-02-19 intro, talking to Nish eagle .mp4"

# Your intro clip used by the render script (env var required by slice_clip_render.sh)
INTRO_CLIP="../mocks/intro_clip.mp4"

# Script under test
RENDER_SCRIPT="./slice_clip_render.sh"

# Output directory
OUT_DIR="./slice_clip_render_test_outputs"

# ============================================================
# Time config for test cases (edit as needed)
# ============================================================
#
# Pick timestamps that exist in your input video.
# Keep hook and main reasonably separated so the pipeline is obvious.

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

if [[ ! -f "$INTRO_CLIP" ]]; then
  echo "ERROR: INTRO_CLIP does not exist: $INTRO_CLIP"
  exit 1
fi

if [[ ! -x "$RENDER_SCRIPT" ]]; then
  echo "ERROR: slice_clip_render.sh not found or not executable at: $RENDER_SCRIPT"
  exit 1
fi

export SLICE_CLIPS_INTRO_CLIP="$INTRO_CLIP"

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
  SLICE_CLIPS_INTRO_CLIP="$INTRO_CLIP" \
  "$RENDER_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@" \
    --dry-run
  local dry_rc=$?
  echo "Dry run exit code: $dry_rc"
  echo

  echo "Real run:"
  SLICE_CLIPS_INTRO_CLIP="$INTRO_CLIP" \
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

  SLICE_CLIPS_INTRO_CLIP="$INTRO_CLIP" \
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
# 1) Full pipeline (hook + intro + crossfade into main + main fade-out)
#
# Validates:
#   - Hook slice exists and fades in
#   - Intro inserted
#   - Intro crossfades into main
#   - Main fades out
#
run_test "1) Hook + Intro + Crossfade Intro→Main + Main Fade-out" \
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
# 3) Buffers: expand hook earlier + later, expand main earlier
#
# Hard requirement:
#   - Buffers are applied to slice BEFORE fades / crossfade operations.
#
# NOTE:
#   This assumes your updated slice_clip_render.sh will support these CLI overrides
#   (or you can map them to env vars in your implementation):
#
#     --hook-start-buffer SEC
#     --hook-end-buffer SEC
#     --clip-start-buffer SEC
#
run_test "3) Buffers applied before fades (hook start/end + main start)" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-start-buffer 2 \
  --hook-end-buffer 3 \
  --clip-start-buffer 4 \
  --output "$OUT_DIR/test3_buffers_before_fades.mp4"

#
# 4) Extreme buffer clamping near 0 (hook start buffer clamps)
#
# Choose a hook start very close to 0 for this test if possible.
# If your file doesn't have content that early, adjust HOOK_START to 00:00:02
# and hook-start-buffer to 5 or similar.
#
run_test "4) Hook start buffer clamps to 0 (still fades from start of sliced hook)" \
  --hook-start "00:00:02" \
  --hook-end   "00:00:10" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --hook-start-buffer 5 \
  --hook-end-buffer 0 \
  --clip-start-buffer 0 \
  --output "$OUT_DIR/test4_hook_start_clamp.mp4"

#
# 5) Adjust crossfade duration (intro→main)
#
# Assumes your updated slice_clip_render.sh allows overriding xfade duration:
#   --intro-xfade-sec 0.25
#
run_test "5) Short intro→main crossfade (0.25s)" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --intro-xfade-sec 0.25 \
  --output "$OUT_DIR/test5_short_xfade.mp4"

#
# 6) Adjust hook fade-in duration + main fade-out duration
#
# Assumes your updated slice_clip_render.sh allows:
#   --hook-fade-in-sec 2.0
#   --main-fade-out-sec 2.0
#
run_test "6) Longer fades (hook fade-in + main fade-out)" \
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
run_test "7) Output path contains spaces" \
  --hook-start "$HOOK_START" \
  --hook-end   "$HOOK_END" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/test 7 output with spaces.mp4"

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
# E3) Bad intro env (unset)
#
echo "============================================================"
echo "TEST (expect fail): E3) Missing SLICE_CLIPS_INTRO_CLIP"
echo "------------------------------------------------------------"
SLICE_CLIPS_INTRO_CLIP="" \
"$RENDER_SCRIPT" \
  --input "$INPUT_VIDEO" \
  --clip-start "$MAIN_START" \
  --clip-end   "$MAIN_END" \
  --output "$OUT_DIR/e3_should_fail.mp4"
rc=$?
if [[ $rc -eq 0 ]]; then
  echo "ERROR: Expected failure, but got exit code 0"
  exit 1
fi
echo "OK: Failed as expected (exit code: $rc)"
echo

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
echo "  - test3_buffers_before_fades.mp4:"
echo "      * Hook and main contain extra lead-in/out before fades start."
echo "      * Fade-in still begins at 0 of the *sliced* hook file."
echo "============================================================"