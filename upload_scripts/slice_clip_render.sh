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
# - If hook is present:
#     segment A (hook):   fade IN (video from black, audio from silence) over 1s at segment start
#     segment B (main):   fade OUT (video to black, audio to silence) over 1s at segment end
#     concat A + B
# - Else:
#     main segment only:  fade OUT (video to black, audio to silence) over 1s at segment end
#
# Notes:
# - Fade-out timing is computed as (segment_duration - 1.0s). If a segment is shorter than 1s,
#   fade duration is clamped to the segment duration and start time to 0.
# - If the input has no audio stream, audio fades are skipped automatically.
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
FFPROBE_BIN="${SLICE_CLIPS_FFPROBE:-ffprobe}"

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
need_cmd "$FFPROBE_BIN"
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

# Detect if input has audio (so filters don't fail on silent videos)
HAS_AUDIO=false
if "$FFPROBE_BIN" -v error -select_streams a:0 -show_entries stream=index -of csv=p=0 "$INPUT" >/dev/null 2>&1; then
  HAS_AUDIO=true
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
# Time helpers
# ----------------------------
hhmmss_to_seconds() {
  local t="$1"
  local hh mm ss
  IFS=':' read -r hh mm ss <<<"$t"
  # remove any leading zeros safely
  hh=$((10#$hh))
  mm=$((10#$mm))
  ss=$((10#$ss))
  echo $((hh * 3600 + mm * 60 + ss))
}

# Compute fade-out start and duration (clamp for short segments)
# Args: duration_seconds fade_len_seconds
# Echoes: "<fade_start> <fade_len>"
compute_fadeout_params() {
  local dur="$1"
  local fade_len="$2"

  # If segment shorter than fade_len, clamp
  if ((dur <= 0)); then
    echo "0 0"
    return 0
  fi

  if ((dur < fade_len)); then
    echo "0 $dur"
    return 0
  fi

  echo "$((dur - fade_len)) $fade_len"
}

# ----------------------------
# Render helpers
# ----------------------------
slice_segment_with_fades() {
  local start="$1"
  local end="$2"
  local out="$3"
  local apply_fade_in="$4"  # "true"/"false"
  local apply_fade_out="$5" # "true"/"false"

  local start_s end_s dur_s
  start_s="$(hhmmss_to_seconds "$start")"
  end_s="$(hhmmss_to_seconds "$end")"

  if ((end_s <= start_s)); then
    die "Invalid segment range: $start -> $end (end must be after start)"
  fi

  dur_s=$((end_s - start_s))

  # Fade settings (seconds)
  local FADE_LEN=1

  # Build video filters
  local vf=""
  if [[ "$apply_fade_in" == "true" ]]; then
    vf="${vf}fade=t=in:st=0:d=${FADE_LEN},"
  fi
  if [[ "$apply_fade_out" == "true" ]]; then
    read -r fo_st fo_len < <(compute_fadeout_params "$dur_s" "$FADE_LEN")
    if [[ "$fo_len" != "0" ]]; then
      vf="${vf}fade=t=out:st=${fo_st}:d=${fo_len},"
    fi
  fi
  # remove trailing comma if present
  vf="${vf%,}"

  # Build audio filters (only if audio exists)
  local af=""
  if [[ "$HAS_AUDIO" == "true" ]]; then
    if [[ "$apply_fade_in" == "true" ]]; then
      af="${af}afade=t=in:st=0:d=${FADE_LEN},"
    fi
    if [[ "$apply_fade_out" == "true" ]]; then
      read -r afo_st afo_len < <(compute_fadeout_params "$dur_s" "$FADE_LEN")
      if [[ "$afo_len" != "0" ]]; then
        af="${af}afade=t=out:st=${afo_st}:d=${afo_len},"
      fi
    fi
    af="${af%,}"
  fi

  log "ffmpeg segment: $start → $end (dur=${dur_s}s) fade_in=$apply_fade_in fade_out=$apply_fade_out audio=$HAS_AUDIO"
  if [[ -n "$vf" ]]; then log "  vf: $vf"; fi
  if [[ -n "$af" ]]; then log "  af: $af"; fi

  if [[ "$DRY_RUN" == "true" ]]; then
    log "CMD (dry-run): $FFMPEG_BIN -hide_banner -y -nostdin -ss \"$start\" -to \"$end\" -i \"$INPUT\" [filters...] -> \"$out\""
    return 0
  fi

  if [[ -n "$vf" || -n "$af" ]]; then
    # Use filter_complex so we can safely map filtered streams, and handle optional audio
    if [[ "$HAS_AUDIO" == "true" ]]; then
      "$FFMPEG_BIN" -hide_banner -y -nostdin \
        -ss "$start" -to "$end" -i "$INPUT" \
        -filter_complex "[0:v]${vf}[v];[0:a]${af}[a]" \
        -map "[v]" -map "[a]" \
        -r "$FPS" \
        -c:v libx264 \
        -pix_fmt yuv420p \
        -profile:v main \
        -movflags +faststart \
        -c:a aac -b:a 192k \
        "$out"
    else
      "$FFMPEG_BIN" -hide_banner -y -nostdin \
        -ss "$start" -to "$end" -i "$INPUT" \
        -filter_complex "[0:v]${vf}[v]" \
        -map "[v]" \
        -r "$FPS" \
        -c:v libx264 \
        -pix_fmt yuv420p \
        -profile:v main \
        -movflags +faststart \
        "$out"
    fi
  else
    # No fades requested; still encode consistently for concat
    if [[ "$HAS_AUDIO" == "true" ]]; then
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
    else
      "$FFMPEG_BIN" -hide_banner -y -nostdin \
        -ss "$start" -to "$end" -i "$INPUT" \
        -map 0:v:0 \
        -r "$FPS" \
        -c:v libx264 \
        -pix_fmt yuv420p \
        -profile:v main \
        -movflags +faststart \
        "$out"
    fi
  fi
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

  # Prepend hook (fade IN at start of hook)
  slice_segment_with_fades "$HOOK_START" "$HOOK_END" "$seg_a" "true" "false"

  # Main long clip (fade OUT at end of long clip)
  slice_segment_with_fades "$CLIP_START" "$CLIP_END" "$seg_b" "false" "true"

  # Concat two already-encoded segments
  concat_two_mp4 "$seg_a" "$seg_b" "$OUTPUT" "$list_f"
else
  # No hook: only apply fade OUT at end of long clip
  slice_segment_with_fades "$CLIP_START" "$CLIP_END" "$OUTPUT" "false" "true"
fi

log "OK: Render complete -> $OUTPUT"
