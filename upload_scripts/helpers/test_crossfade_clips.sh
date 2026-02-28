#!/usr/bin/env bash
#
# test_crossfade_clips.sh
#
# Purpose:
#   Manual + semi-automated test harness for crossfade_clips.sh
#
# Assumptions about crossfade_clips.sh (script under test):
#   - Takes two inputs and produces one output with a symmetric crossfade:
#       clip A fades out while clip B fades in (same duration, same overlap window)
#   - Crossfades BOTH video + audio.
#   - Supports --dry-run to print computed filter/timing without writing output.
#
# Expected CLI (adjust here if your script differs):
#   crossfade_clips.sh --a A.mp4 --b B.mp4 --output out.mp4 --duration 1.0 --fps 25 [options]
#
# Optional (if supported by your script):
#   --ffmpeg PATH, --ffprobe PATH
#   --pix-fmt yuv420p, --vcodec libx264, --acodec aac, --ab 192k, --ar 48000
#
# Notes:
#   - Designed for human inspection + validation.
#   - Runs --dry-run first for every valid test case.
#   - Produces outputs you can scrub in a player to confirm the overlap window.
#

# ============================================================
# REQUIRED CONFIG
# ============================================================

# Two real inputs for testing.
# Pick clips that have:
#   - clear audio (speech/music) AND visible motion, so fades are obvious
#   - sufficient duration (at least a few seconds; longer is better)
CLIP_A="../mocks/process_input.mp4"
CLIP_B="../mocks/process_xfade.mp4"

# Script under test
XFADE_SCRIPT="./crossfade_clips.sh"

# Output directory
OUT_DIR="./crossfade_test_outputs"

# Default settings for tests
FPS="25"

# ============================================================
# Pre-flight
# ============================================================

mkdir -p "$OUT_DIR"

if [[ ! -f "$CLIP_A" ]]; then
  echo "ERROR: CLIP_A does not exist: $CLIP_A"
  exit 1
fi

if [[ ! -f "$CLIP_B" ]]; then
  echo "ERROR: CLIP_B does not exist: $CLIP_B"
  exit 1
fi

if [[ ! -x "$XFADE_SCRIPT" ]]; then
  echo "ERROR: crossfade_clips.sh not found or not executable at: $XFADE_SCRIPT"
  exit 1
fi

echo "Using clip A: $CLIP_A"
echo "Using clip B: $CLIP_B"
echo "Output dir : $OUT_DIR"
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
  "$XFADE_SCRIPT" \
    --a "$CLIP_A" \
    --b "$CLIP_B" \
    --fps "$FPS" \
    "$@" \
    --dry-run
  local dry_rc=$?
  echo "Dry run exit code: $dry_rc"
  echo

  echo "Real run:"
  "$XFADE_SCRIPT" \
    --a "$CLIP_A" \
    --b "$CLIP_B" \
    --fps "$FPS" \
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

  "$XFADE_SCRIPT" "$@"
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

assert_not_created_on_dry_run() {
  local out="$1"
  if [[ -f "$out" ]]; then
    echo "ERROR: Output file was created during --dry-run: $out"
    echo
    exit 1
  fi
}

# ============================================================
# VALID TEST CASES
# ============================================================

#
# 1) Crossfade (0.25s) - very quick transition
#
run_test "1) Crossfade 0.25s (video+audio)" \
  --duration 0.25 \
  --output "$OUT_DIR/test1_xfade_0.25s.mp4"

#
# 2) Crossfade (1.0s) - normal transition
#
run_test "2) Crossfade 1.0s (video+audio)" \
  --duration 1.0 \
  --output "$OUT_DIR/test2_xfade_1.0s.mp4"

#
# 3) Crossfade (2.0s) - long, very noticeable
#
run_test "3) Crossfade 2.0s (video+audio)" \
  --duration 2.0 \
  --output "$OUT_DIR/test3_xfade_2.0s.mp4"

#
# 4) Output path contains spaces
#
run_test "4) Output path contains spaces" \
  --duration 1.0 \
  --output "$OUT_DIR/test 4 output with spaces.mp4"

#
# 5) Dry-run only: ensure no output created
#
echo "============================================================"
echo "TEST: 5) Dry-run only (no output should be created)"
echo "------------------------------------------------------------"
OUT_DRY="$OUT_DIR/test5_dry_run_only.mp4"
rm -f "$OUT_DRY" 2>/dev/null

"$XFADE_SCRIPT" \
  --a "$CLIP_A" \
  --b "$CLIP_B" \
  --fps "$FPS" \
  --duration 1.0 \
  --output "$OUT_DRY" \
  --dry-run

rc=$?
echo "Exit code: $rc"
assert_not_created_on_dry_run "$OUT_DRY"
echo "OK: No output created for dry-run"
echo

#
# 6) Asymmetric content check (swap A/B)
#    (Should still work; lets you verify symmetry and the "feel" of transition)
#
run_test "6) Swap A and B (same duration) to validate symmetry" \
  --duration 1.0 \
  --output "$OUT_DIR/test6_swap_a_b.mp4" \
  --swap

# NOTE:
#   Test 6 assumes your script supports --swap.
#   If it doesn't, delete this test OR manually swap CLIP_A/CLIP_B at top and re-run.

# ============================================================
# ERROR HANDLING TEST CASES
# ============================================================

#
# E1) Missing required args
#
run_expect_fail "E1) Missing required args (no inputs/duration/output)" \
  --duration 1.0

#
# E2) Bad input path A
#
run_expect_fail "E2) Bad input path A" \
  --a "$OUT_DIR/does_not_exist_a.mp4" \
  --b "$CLIP_B" \
  --fps "$FPS" \
  --duration 1.0 \
  --output "$OUT_DIR/e2_should_fail.mp4"

#
# E3) Bad input path B
#
run_expect_fail "E3) Bad input path B" \
  --a "$CLIP_A" \
  --b "$OUT_DIR/does_not_exist_b.mp4" \
  --fps "$FPS" \
  --duration 1.0 \
  --output "$OUT_DIR/e3_should_fail.mp4"

#
# E4) Invalid duration (non-number)
#
run_expect_fail "E4) Invalid duration (non-number)" \
  --a "$CLIP_A" \
  --b "$CLIP_B" \
  --fps "$FPS" \
  --duration nope \
  --output "$OUT_DIR/e4_should_fail.mp4"

#
# E5) Invalid duration (negative)
#
run_expect_fail "E5) Invalid duration (negative)" \
  --a "$CLIP_A" \
  --b "$CLIP_B" \
  --fps "$FPS" \
  --duration -1 \
  --output "$OUT_DIR/e5_should_fail.mp4"

#
# E6) Invalid fps (non-integer)
#
run_expect_fail "E6) Invalid fps (non-integer)" \
  --a "$CLIP_A" \
  --b "$CLIP_B" \
  --fps 25.0 \
  --duration 1.0 \
  --output "$OUT_DIR/e6_should_fail.mp4"

#
# E7) Unknown arg
#
run_expect_fail "E7) Unknown arg" \
  --a "$CLIP_A" \
  --b "$CLIP_B" \
  --fps "$FPS" \
  --duration 1.0 \
  --output "$OUT_DIR/e7_should_fail.mp4" \
  --wat

echo "============================================================"
echo "All tests executed."
echo "Inspect outputs in: $OUT_DIR"
echo
echo "Visual validation tips:"
echo "  - Scrub around the transition point: A should fade out while B fades in."
echo "  - Listen: A audio should dip to 0 as B ramps up (no sudden jumps)."
echo "============================================================"