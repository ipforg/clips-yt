#!/usr/bin/env bash
#
# test_slice_segment.sh
#
# Purpose:
#   Manual + semi-automated test harness for slice_segment.sh
#
# Usage:
#   1) Set INPUT_VIDEO to a real file.
#   2) Ensure slice_segment.sh is executable.
#   3) Run this script.
#
# Notes:
#   - Designed for human inspection + validation.
#   - Uses --dry-run first to verify computed times.
#   - Assumes slice_segment.sh exists in same directory.
#

# ============================================================
# REQUIRED CONFIG
# ============================================================

# Set this to a real input file for testing.
INPUT_VIDEO="../mocks/2026-02-19 intro, talking to Nish eagle .mp4"

# Script under test
SLICE_SCRIPT="./slice_segment.sh"

# Output directory (default: current directory)
OUT_DIR="./slice_test_outputs"

# ============================================================
# Pre-flight
# ============================================================

mkdir -p "$OUT_DIR"

if [[ ! -f "$INPUT_VIDEO" ]]; then
  echo "ERROR: INPUT_VIDEO does not exist: $INPUT_VIDEO"
  exit 1
fi

if [[ ! -x "$SLICE_SCRIPT" ]]; then
  echo "ERROR: slice_segment.sh not found or not executable at: $SLICE_SCRIPT"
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
  "$SLICE_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@" \
    --dry-run

  echo
  echo "Real run:"
  "$SLICE_SCRIPT" \
    --input "$INPUT_VIDEO" \
    "$@"

  echo
}

# ============================================================
# TEST CASES (6 required use cases)
# ============================================================

#
# 1) Extend earlier and later
#    start=00:10:00 end=00:10:30
#    start-buffer=2 end-buffer=3
#
run_test "1) Extend earlier and later" \
  --start 00:10:00 \
  --end   00:10:30 \
  --start-buffer 2 \
  --end-buffer 3 \
  --output "$OUT_DIR/test1_extend_both.mp4"


#
# 2) Start would go negative (clamp to 0)
#    start=00:00:01 end=00:00:10
#    start-buffer=2
#
run_test "2) Start buffer causes negative start (clamp to 0)" \
  --start 00:00:01 \
  --end   00:00:10 \
  --start-buffer 2 \
  --end-buffer 0 \
  --output "$OUT_DIR/test2_clamp_start_zero.mp4"


#
# 3) End would exceed file duration (clamp to duration)
#    end=duration-1
#    end-buffer=3
#
# NOTE:
#   We intentionally pick a late time (00:59:59 as placeholder).
#   If your file is shorter, adjust manually.
#
run_test "3) End buffer exceeds duration (clamp to duration)" \
  --start 00:59:30 \
  --end   00:59:59 \
  --start-buffer 0 \
  --end-buffer 3 \
  --output "$OUT_DIR/test3_clamp_end_duration.mp4"


#
# 4) Both sides exceed bounds
#    start near 0 with big start-buffer
#    end near end with big end-buffer
#
run_test "4) Both sides exceed bounds (double clamp)" \
  --start 00:00:01 \
  --end   00:00:05 \
  --start-buffer 5 \
  --end-buffer 5 \
  --output "$OUT_DIR/test4_double_clamp.mp4"


#
# 5) Valid but extreme buffering
#    start=00:00:04 end=00:00:05
#    start-buffer=10 (clamps to 0)
#
run_test "5) Extreme start buffer but still valid segment" \
  --start 00:00:04 \
  --end   00:00:05 \
  --start-buffer 10 \
  --end-buffer 0 \
  --output "$OUT_DIR/test5_extreme_start_buffer.mp4"


#
# 6) Paths with spaces
#    Output filename intentionally contains spaces
#
run_test "6) Output path contains spaces" \
  --start 00:00:10 \
  --end   00:00:20 \
  --start-buffer 2 \
  --end-buffer 2 \
  --output "$OUT_DIR/test 6 output with spaces.mp4"


echo "============================================================"
echo "All tests executed."
echo "Inspect outputs in: $OUT_DIR"
echo "============================================================"