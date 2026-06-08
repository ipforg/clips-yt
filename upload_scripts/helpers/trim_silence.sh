#!/usr/bin/env bash
#
# trim_silence.sh — Trim leading/trailing silence from a video file.
#
# Uses ffmpeg silencedetect to find where speech begins and ends,
# then re-cuts the file to remove dead air at both edges.
#
# Usage:
#   ./trim_silence.sh <input.mp4> [output.mp4]
#
# If output is omitted, replaces input in-place.
#
# Env config:
#   SILENCE_THRESHOLD_DB   dB level below which is "silence" (default: -35)
#   SILENCE_MIN_DURATION   minimum silence length in seconds (default: 0.3)
#   SILENCE_PAD_SEC        seconds of silence to keep before/after speech (default: 0.5)

set -euo pipefail

FFMPEG_BIN="${FFMPEG_BIN:-ffmpeg}"
FFPROBE_BIN="${FFPROBE_BIN:-ffprobe}"

THRESHOLD="${SILENCE_THRESHOLD_DB:--35}"
MIN_DUR="${SILENCE_MIN_DURATION:-0.3}"
PAD="${SILENCE_PAD_SEC:-0.5}"

log() { printf '%s | %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

INPUT="${1:?Usage: trim_silence.sh <input.mp4> [output.mp4]}"
OUTPUT="${2:-}"
IN_PLACE=false

[[ -f "$INPUT" ]] || die "Input not found: $INPUT"

if [[ -z "$OUTPUT" ]]; then
  IN_PLACE=true
  OUTPUT="$INPUT"
fi

DURATION=$("$FFPROBE_BIN" -v error -show_entries format=duration \
  -of default=noprint_wrappers=1:nokey=1 "$INPUT") || die "Cannot probe duration"

DETECT=$("$FFMPEG_BIN" -hide_banner -nostdin -i "$INPUT" \
  -af "silencedetect=noise=${THRESHOLD}dB:d=${MIN_DUR}" \
  -f null - 2>&1)

SPEECH_START="0"
SPEECH_END="$DURATION"

FIRST_END=$(echo "$DETECT" | grep -o 'silence_end: [0-9.]*' | head -1 | awk '{print $2}')
if [[ -n "$FIRST_END" ]]; then
  SPEECH_START=$(python3 -c "v=$FIRST_END-$PAD; print(max(0,v))")
fi

LAST_START=$(echo "$DETECT" | grep -o 'silence_start: [0-9.]*' | tail -1 | awk '{print $2}')
if [[ -n "$LAST_START" ]]; then
  CANDIDATE=$(python3 -c "print($LAST_START+$PAD)")
  if python3 -c "exit(0 if $CANDIDATE<$DURATION else 1)"; then
    SPEECH_END="$CANDIDATE"
  fi
fi

TRIM_FRONT=$(python3 -c "print(f'{$SPEECH_START:.2f}')")
TRIM_END=$(python3 -c "print(f'{$SPEECH_END:.2f}')")

FRONT_CUT=$(python3 -c "print(f'{$TRIM_FRONT:.1f}')")
BACK_CUT=$(python3 -c "print(f'{$DURATION-$TRIM_END:.1f}')")

if python3 -c "exit(0 if $TRIM_FRONT<0.1 and $DURATION-$TRIM_END<0.1 else 1)"; then
  log "No significant silence to trim (speech_start=${TRIM_FRONT}s speech_end=${TRIM_END}s duration=${DURATION}s)"
  if [[ "$IN_PLACE" == "false" && "$INPUT" != "$OUTPUT" ]]; then
    cp "$INPUT" "$OUTPUT"
  fi
  exit 0
fi

log "Trimming: ${TRIM_FRONT}s → ${TRIM_END}s (was 0 → ${DURATION}s, removing ${FRONT_CUT}s front + ${BACK_CUT}s back)"

TMPFILE=$(mktemp "${TMPDIR:-/tmp}/trim_silence_XXXXXX.mp4")
trap 'rm -f "$TMPFILE"' EXIT

"$FFMPEG_BIN" -y -hide_banner -nostdin \
  -ss "$TRIM_FRONT" -to "$TRIM_END" -i "$INPUT" \
  -c copy -avoid_negative_ts make_zero \
  "$TMPFILE" || die "ffmpeg trim failed"

if [[ "$IN_PLACE" == "true" ]]; then
  mv -f "$TMPFILE" "$INPUT"
  log "Trimmed in-place: $INPUT"
else
  mv -f "$TMPFILE" "$OUTPUT"
  log "Trimmed output: $OUTPUT"
fi
