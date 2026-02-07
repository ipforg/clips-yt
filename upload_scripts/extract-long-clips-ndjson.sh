#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# extract_long_clips_ndjson.sh
# ============================================================
# Extract clips where:
#   .media_type == "long_video"
# Output as NDJSON (one JSON object per line) with fields:
#   clip_id, start, end, summary
#
# Output is written into the SAME DIRECTORY as the input file.
# Script refuses to overwrite an existing output file.
#
# Default output filename:
#   <input filename>.ndjson
#   e.g. /path/to/video.json -> /path/to/video.ndjson
#
# Notes:
# - Output is written via a temp file first, then moved into place.
# - The output is guaranteed to end with a trailing newline.
# ============================================================

# ----------------------------
# Logging helpers
# ----------------------------
ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
step() { printf '\n[%s] %s\n' "$(ts)" "$*" >&2; }
ok() { printf '[%s] OK: %s\n' "$(ts)" "$*" >&2; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*" >&2; }
die() { printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2; exit 1; }

# Print a helpful error if anything unexpected fails
on_err() {
  local exit_code=$?
  local line_no=$1
  printf '\n[%s] ERR: Unexpected failure (exit %s) at line %s\n' "$(ts)" "$exit_code" "$line_no" >&2
  printf '[%s] ERR: If you ran with a JSON file, check it parses with: jq -e . <file>\n' "$(ts)" >&2
  exit "$exit_code"
}
trap 'on_err $LINENO' ERR

# ----------------------------
# Usage
# ----------------------------
usage() {
  cat >&2 <<'EOF'
Usage:
  extract_long_clips_ndjson.sh <input.json> [output_filename]

Description:
  Reads <input.json>, selects clips where .media_type == "long_video",
  and writes NDJSON containing:
    clip_id, start, end, summary

Arguments:
  input.json        Path to input JSON file (must exist)
  output_filename   Optional output filename (written in same directory as input)
                   Default: <input filename>.ndjson

Examples:
  extract_long_clips_ndjson.sh input.json
  # writes ./input.ndjson

  extract_long_clips_ndjson.sh /path/to/input.json
  # writes /path/to/input.ndjson

  extract_long_clips_ndjson.sh /path/to/input.json my_long_clips.ndjson
  # writes /path/to/my_long_clips.ndjson
EOF
}

# ----------------------------
# Dependency checks
# ----------------------------
need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

# ----------------------------
# Cleanup (temp file)
# ----------------------------
TMP_OUT=""
cleanup() {
  if [[ -n "${TMP_OUT:-}" && -f "$TMP_OUT" ]]; then
    rm -f -- "$TMP_OUT" || true
  fi
}
trap cleanup EXIT

# Ensure file ends with a trailing newline (helps NDJSON tooling + bash read loops)
ensure_trailing_newline() {
  local f="$1"
  [[ -f "$f" ]] || return 0
  # If file is non-empty and last byte is not '\n', append one.
  if [[ -s "$f" ]]; then
    # `tail -c 1` prints last byte (may be empty for 0 bytes)
    if [[ "$(tail -c 1 -- "$f" 2>/dev/null || true)" != $'\n' ]]; then
      printf '\n' >> "$f"
    fi
  fi
}

# ============================================================
# Argument parsing
# ============================================================
step "1/5 Parse arguments"

if [[ $# -lt 1 || $# -gt 2 ]]; then
  usage
  exit 2
fi

INPUT_JSON="$1"
[[ -n "$INPUT_JSON" ]] || { usage; exit 2; }

# Default output basename: "<input filename without extension>.ndjson"
# Example: foo.json -> foo.ndjson
DEFAULT_OUT_BASENAME="$(basename -- "$INPUT_JSON")"
DEFAULT_OUT_BASENAME="${DEFAULT_OUT_BASENAME%.*}.ndjson"

OUT_BASENAME="${2:-$DEFAULT_OUT_BASENAME}"
[[ -n "$OUT_BASENAME" ]] || { usage; exit 2; }

ok "Input:  $INPUT_JSON"
ok "Output: (same dir as input) / $OUT_BASENAME"

# ============================================================
# Pre-flight validations
# ============================================================
step "2/5 Pre-flight checks"

need_cmd jq
ok "Found dependency: jq ($(jq --version 2>/dev/null || echo 'unknown version'))"

[[ -f "$INPUT_JSON" ]] || die "Input file not found: $INPUT_JSON"
ok "Input file exists"

# Resolve input directory robustly (works with relative paths)
INPUT_DIR="$(
  cd -- "$(dirname -- "$INPUT_JSON")" && pwd
)"
OUTPUT_PATH="$INPUT_DIR/$OUT_BASENAME"
ok "Resolved output path: $OUTPUT_PATH"

[[ ! -e "$OUTPUT_PATH" ]] || die "Output already exists (refusing to overwrite): $OUTPUT_PATH"
ok "Output does not already exist"

# Validate JSON parses
log "Validating input JSON parses..."
jq -e . "$INPUT_JSON" >/dev/null || die "Input is not valid JSON (jq parse failed): $INPUT_JSON"
ok "Input JSON parses"

# Validate expected shape
log "Validating input shape (.clips is an array)..."
jq -e '(.clips | type) == "array"' "$INPUT_JSON" >/dev/null \
  || die "Input JSON must contain .clips as an array"
ok "Input JSON contains .clips[]"

# ============================================================
# Extraction
# ============================================================
step "3/5 Extract long_video clips (NDJSON)"

TMP_OUT="$(mktemp "${OUTPUT_PATH}.tmp.XXXXXX")"
ok "Using temp file: $TMP_OUT"

log "Running jq extraction..."
jq -c '
  .clips[]
  | select(.media_type == "long_video")
  | {
      clip_id: .id,
      start: .start.time,
      end: .end.time,
      summary: .summary
    }
' "$INPUT_JSON" > "$TMP_OUT"
ok "Extraction complete"

# Guarantee a trailing newline so the last NDJSON object is always read correctly.
ensure_trailing_newline "$TMP_OUT"
ok "Ensured output ends with a trailing newline"

# Optional: report count (number of JSON objects written)
count="$(jq -nR '
  [inputs | select(length > 0) | fromjson] | length
' "$TMP_OUT")"
ok "Extracted ${count} clip(s)"

# ============================================================
# Post-write validation
# ============================================================
step "4/5 Validate generated NDJSON"

log "Validating each NDJSON line is valid JSON..."
jq -e '
  (type == "object")
  and (.clip_id | type == "string")
  and (.start   | type == "string")
  and (.end     | type == "string")
' "$TMP_OUT" >/dev/null \
  || die "Generated NDJSON failed validation (unexpected). Temp output: $TMP_OUT"
ok "Generated NDJSON is valid"

if [[ "$count" -eq 0 ]]; then
  warn "No long_video clips found (output will be an empty file)"
fi

# ============================================================
# Commit output (atomic move)
# ============================================================
step "5/5 Write output (atomic move)"

mv -- "$TMP_OUT" "$OUTPUT_PATH"
TMP_OUT="" # prevent cleanup from removing the final file
ok "Wrote output file: $OUTPUT_PATH"

# Clear, final summary
printf '\n[%s] DONE\n' "$(ts)" >&2
printf '[%s] Output: %s\n' "$(ts)" "$OUTPUT_PATH" >&2
printf '[%s] Clips : %s\n' "$(ts)" "$count" >&2
