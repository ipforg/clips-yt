#!/usr/bin/env bash
set -e

# ============================================================
# slice_clip_render.sh
# ============================================================
# This helper is the ONLY place that knows about ffmpeg commands.
#
# Inputs:
#   --hook-start HH:MM:SS   (optional)
#   --hook-end   HH:MM:SS   (optional; required if hook-start provided)
#   --clip-start HH:MM:SS   (required)
#   --clip-end   HH:MM:SS   (required)
#   --input      FILE       (required)
#   --output     FILE       (required)
#   --fps        INT        (optional; default 25)
#   --dry-run              (optional)
#
# Current behavior:
# - If hook is present: render two segments (hook + main) with consistent encoding,
#   then concat them into output.
# - Else: render single main segment to output.
#
# Future:
# - This is where you’ll add filters, intros, transitions, overlays, etc.
# ============================================================

# ----------------------------
# Logging helpers
# ----------------------------
ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
die() {
  printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

is_hhmmss() { [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; }

# Prefer explicit binary if you ever need it:
#   SLICE_CLIPS_FFMPEG=/opt/homebrew/bin/ffmpeg
FFMPEG_BIN="${SLICE_CLIPS_FFMPEG:-ffmpeg}"

# ----------------------------
# Args
# ----------------------------
HOOK_START=""
HOOK_END=""
CLIP_START=""
CLIP_END=""
INPUT=""
OUTPUT=""
FPS="25"
DRY_RUN=false

usage() {
  cat >&2 <<'EOF'
Usage:
  slice_clip_render.sh --input IN.mp4 --output OUT.mp4 --clip-start HH:MM:SS --clip-end HH:MM:SS \
    [--hook-start HH:MM:SS --hook-end HH:MM:SS] [--fps 25] [--dry-run]
EOF
  exit 2
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --hook-start)
    shift
    [[ $# -gt 0 ]] || usage
    HOOK_START="$1"
    shift
    ;;
  --hook-end)
    shift
    [[ $# -gt 0 ]] || usage
    HOOK_END="$1"
    shift
    ;;
  --clip-start)
    shift
    [[ $# -gt 0 ]] || usage
    CLIP_START="$1"
    shift
    ;;
  --clip-end)
    shift
    [[ $# -gt 0 ]] || usage
    CLIP_END="$1"
    shift
    ;;
  --input)
    shift
    [[ $# -gt 0 ]] || usage
    INPUT="$1"
    shift
    ;;
  --output)
    shift
    [[ $# -gt 0 ]] || usage
    OUTPUT="$1"
    shift
    ;;
  --fps)
    shift
    [[ $# -gt 0 ]] || usage
    FPS="$1"
    shift
    ;;
  --dry-run)
    DRY_RUN=true
    shift
    ;;
  -h | --help) usage ;;
  *) die "Unknown arg: $1" ;;
  esac
done

[[ -n "$CLIP_START" && -n "$CLIP_END" && -n "$INPUT" && -n "$OUTPUT" ]] || usage

# Validate deps + inputs
need_cmd "$FFMPEG_BIN"
[[ -f "$INPUT" ]] || die "Input not found: $INPUT"

is_hhmmss "$CLIP_START" || die "Invalid --clip-start '$CLIP_START' (expected HH:MM:SS)"
is_hhmmss "$CLIP_END" || die "Invalid --clip-end '$CLIP_END' (expected HH:MM:SS)"

has_hook=false
if [[ -n "${HOOK_START:-}" || -n "${HOOK_END:-}" ]]; then
  [[ -n "${HOOK_START:-}" ]] || die "hook_end present but hook_start missing"
  [[ -n "${HOOK_END:-}" ]] || die "hook_start present but hook_end missing"
  is_hhmmss "$HOOK_START" || die "Invalid --hook-start '$HOOK_START' (expected HH:MM:SS)"
  is_hhmmss "$HOOK_END" || die "Invalid --hook-end '$HOOK_END' (expected HH:MM:SS)"
  has_hook=true
fi

# ----------------------------
# Temp files
# ----------------------------
TMP_FILES=()
cleanup() {
  if ((${#TMP_FILES[@]} > 0)); then
    for f in "${TMP_FILES[@]}"; do
      [[ -n "$f" && -e "$f" ]] && rm -f -- "$f" || true
    done
  fi
}
trap cleanup EXIT

# ----------------------------
# Render helpers
# ----------------------------
slice_segment() {
  local start="$1"
  local end="$2"
  local out="$3"

  log "ffmpeg segment: $start → $end"
  log "CMD: $FFMPEG_BIN -hide_banner -y -nostdin -ss \"$start\" -to \"$end\" -i \"$INPUT\" ... -> \"$out\""

  if [[ "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  # Encode consistently so concat works reliably
  "$FFMPEG_BIN" -hide_banner -y -nostdin \
    -ss "$start" -to "$end" -i "$INPUT" \
    -map 0:v:0 -map 0:a? \
    -r "$FPS" \
    -c:v libx264 \
    -pix_fmt yuv420p \
    -profile:v main \
    -movflags +faststart \
    -c:a aac -b:a 192k \
    "$out"
}

concat_two_mp4() {
  local a="$1"
  local b="$2"
  local out="$3"
  local list_file="$4"

  {
    printf "file '%s'\n" "$a"
    printf "file '%s'\n" "$b"
  } >"$list_file"

  log "ffmpeg concat: [$a] + [$b] -> $out"
  log "CMD: $FFMPEG_BIN -hide_banner -y -nostdin -f concat -safe 0 -i \"$list_file\" -c copy \"$out\""

  if [[ "$DRY_RUN" == "true" ]]; then
    return 0
  fi

  "$FFMPEG_BIN" -hide_banner -y -nostdin \
    -f concat -safe 0 -i "$list_file" \
    -c copy \
    "$out"
}

# ----------------------------
# Execute plan
# ----------------------------
if [[ "$has_hook" == "true" ]]; then
  # Create temp segment outputs next to final output (keeps paths simple)
  out_dir="$(cd -- "$(dirname -- "$OUTPUT")" >/dev/null 2>&1 && pwd)"
  base="$(basename -- "$OUTPUT")"

  seg_a="$(mktemp "${out_dir}/.${base}.hook.XXXXXX.mp4")"
  seg_b="$(mktemp "${out_dir}/.${base}.main.XXXXXX.mp4")"
  list_f="$(mktemp "${out_dir}/.${base}.concat.XXXXXX.txt")"
  TMP_FILES+=("$seg_a" "$seg_b" "$list_f")

  # Prepend hook even if it overlaps the main clip range
  slice_segment "$HOOK_START" "$HOOK_END" "$seg_a"
  slice_segment "$CLIP_START" "$CLIP_END" "$seg_b"
  concat_two_mp4 "$seg_a" "$seg_b" "$OUTPUT" "$list_f"
else
  slice_segment "$CLIP_START" "$CLIP_END" "$OUTPUT"
fi

log "OK: Render complete -> $OUTPUT"
