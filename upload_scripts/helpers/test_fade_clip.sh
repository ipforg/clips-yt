#!/usr/bin/env bash
#
# test_fade_clip.sh
#
# Purpose:
#   Manual + semi-automated test harness for fade_clip.sh
#
# Usage:
#   1) Set INPUT_VIDEO to a real file.
#   2) Ensure fade_clip.sh is executable.
#   3) Run this script.
#
# Notes:
#   - Designed for human inspection + validation.
#   - Uses --dry-run first to verify computed filter chains.
#   - Runs a real encode for valid cases to produce outputs you can inspect.
#   - Assumes fade_clip.sh exists in same directory.
#

# ============================================================
# REQUIRED CONFIG
# ============================================================

# Set this to a real input file for testing.
INPUT_VIDEO="../mocks/process_input.mp4"

# Script under test
FADE_SCRIPT="./fade_clip.sh"

# Output directory (default: current directory)
OUT_DIR="./fade_test_outputs"

# ============================================================
# Pre-flight
# ============================================================

mkdir -p "$OUT_DIR"

if [[ ! -f "$INPUT_VIDEO" ]]; then
  echo "ERROR: INPUT_VIDEO does not exist: $INPUT_VIDEO"
  exit 1
fi

if [[ ! -x "$FADE_SCRIPT" ]]; then
  echo "ERROR: fade_clip.sh not found or not executable at: $FADE_SCRIPT"
  exit 1
fi

echo "Using input video: $INPUT_VIDEO"
echo "Output dir: $OUT_DIR"
echo

# ============================================================
# Helper
# ============================================================

run_test() {
  local name="$1"
  shift

  echo "============================================================"
  echo "TEST: $name"
  echo "------------------------------------------------------------"

  echo "Dry run:"
  "$FADE_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@" \
    --dry-run

  local dry_rc=$?
  echo "Dry run exit code: $dry_rc"
  echo

  echo "Real run:"
  "$FADE_SCRIPT" \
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

  "$FADE_SCRIPT" "$@"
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
# 1) Fade IN - short duration (0.25s)
#
run_test "1) Fade IN (0.25s)" \
  --mode in \
  --duration 0.25 \
  --fps 25 \
  --output "$OUT_DIR/test1_fade_in_0.25s.mp4"

#
# 2) Fade IN - longer duration (2.0s)
#
run_test "2) Fade IN (2.0s)" \
  --mode in \
  --duration 2.0 \
  --fps 25 \
  --output "$OUT_DIR/test2_fade_in_2.0s.mp4"

#
# 3) Fade OUT - short duration (0.25s)
#
run_test "3) Fade OUT (0.25s)" \
  --mode out \
  --duration 0.25 \
  --fps 25 \
  --output "$OUT_DIR/test3_fade_out_0.25s.mp4"

#
# 4) Fade OUT - longer duration (2.0s)
#
run_test "4) Fade OUT (2.0s)" \
  --mode out \
  --duration 2.0 \
  --fps 25 \
  --output "$OUT_DIR/test4_fade_out_2.0s.mp4"

#
# 5) Fade OUT duration longer than clip (should clamp start to 0)
#    (visually: effectively fades the whole clip)
#
run_test "5) Fade OUT duration > clip duration (clamp st to 0)" \
  --mode out \
  --duration 9999 \
  --fps 25 \
  --output "$OUT_DIR/test5_fade_out_long_clamp.mp4"

#
# 6) Output path contains spaces
#
run_test "6) Output path contains spaces" \
  --mode in \
  --duration 1.0 \
  --fps 25 \
  --output "$OUT_DIR/test 6 output with spaces.mp4"

#
# 7) Dry-run only (should not create output)
#
echo "============================================================"
echo "TEST: 7) Dry-run only (no output should be created)"
echo "------------------------------------------------------------"
OUT_DRY="$OUT_DIR/test7_dry_run_only.mp4"
rm -f "$OUT_DRY" 2>/dev/null
"$FADE_SCRIPT" \
  --input "$INPUT_VIDEO" \
  --mode in \
  --duration 1.0 \
  --fps 25 \
  --output "$OUT_DRY" \
  --dry-run
rc=$?
echo "Exit code: $rc"
if [[ -f "$OUT_DRY" ]]; then
  echo "ERROR: Output file was created during --dry-run: $OUT_DRY"
  echo
  exit 1
fi
echo "OK: No output created for dry-run"
echo

# ============================================================
# ERROR HANDLING TEST CASES
# ============================================================

#
# E1) Missing required args
#
run_expect_fail "E1) Missing required args (no --mode/--duration/--fps/--output)" \
  --input "$INPUT_VIDEO"

#
# E2) Bad input path
#
run_expect_fail "E2) Bad input filepath" \
  --input "$OUT_DIR/does_not_exist.mp4" \
  --output "$OUT_DIR/e2_should_fail.mp4" \
  --mode in \
  --duration 1.0 \
  --fps 25

#
# E3) Bad mode
#
run_expect_fail "E3) Invalid mode" \
  --input "$INPUT_VIDEO" \
  --output "$OUT_DIR/e3_should_fail.mp4" \
  --mode sideways \
  --duration 1.0 \
  --fps 25

#
# E4) Bad duration (non-number)
#
run_expect_fail "E4) Invalid duration (non-number)" \
  --input "$INPUT_VIDEO" \
  --output "$OUT_DIR/e4_should_fail.mp4" \
  --mode in \
  --duration nope \
  --fps 25

#
# E5) Bad duration (negative; should fail because is_number rejects it)
#
run_expect_fail "E5) Invalid duration (negative)" \
  --input "$INPUT_VIDEO" \
  --output "$OUT_DIR/e5_should_fail.mp4" \
  --mode in \
  --duration -1 \
  --fps 25

#
# E6) Bad fps (non-integer)
#
run_expect_fail "E6) Invalid fps (non-integer)" \
  --input "$INPUT_VIDEO" \
  --output "$OUT_DIR/e6_should_fail.mp4" \
  --mode in \
  --duration 1.0 \
  --fps 25.0

#
# E7) Unknown arg
#
run_expect_fail "E7) Unknown arg" \
  --input "$INPUT_VIDEO" \
  --output "$OUT_DIR/e7_should_fail.mp4" \
  --mode in \
  --duration 1.0 \
  --fps 25 \
  --wat

echo "============================================================"
echo "All tests executed."
echo "Inspect outputs in: $OUT_DIR"
echo "Tip: visually verify fades + audio fade in/out in a player."
echo "============================================================"