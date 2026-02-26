#!/usr/bin/env bash

# ============================================================
# slice_clip_render.sh
# ============================================================
# Renders a clip from an input video, optionally:
# - slicing a hook segment
# - inserting an intro clip
# - crossfading intro -> main
#
# Key sync principles:
# - Always reset timestamps with setpts/asetpts (PTS-STARTPTS)
# - Use fps filter (NOT -r) to enforce CFR safely
# - Use aresample async to prevent audio drift
# - Always ensure output has an audio track (silent if needed)
#
# Note:
# - Intentionally NOT using: set -e / set -u / pipefail
# ============================================================

# ============================================================
# Globals
# ============================================================

FFMPEG_BIN="${SLICE_CLIPS_FFMPEG:-ffmpeg}"
FFPROBE_BIN="${SLICE_CLIPS_FFPROBE:-ffprobe}"
INTRO_CLIP_PATH="${SLICE_CLIPS_INTRO_CLIP:-}"

HOOK_FADE_IN_SEC="1"
MAIN_FADE_OUT_SEC="1"
INTRO_TO_MAIN_XFADE_SEC="1.5"

HOOK_START=""
HOOK_END=""
CLIP_START=""
CLIP_END=""
INPUT=""
OUTPUT=""
FPS="25"
DRY_RUN=false
HAS_AUDIO=false

TMP_FILES=()

# ============================================================
# Logging + utils
# ============================================================

ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
die() {
  printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

is_hhmmss() {
  [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] || return 1
}

cleanup() {
  for f in "${TMP_FILES[@]}"; do
    [[ -n "$f" && -e "$f" ]] && rm -f -- "$f"
  done
}

hhmmss_to_seconds() {
  local t="$1"
  local hh rest mm ss

  hh="${t%%:*}"
  rest="${t#*:}"
  mm="${rest%%:*}"
  ss="${rest#*:}"

  echo $((10#$hh * 3600 + 10#$mm * 60 + 10#$ss))
}

compute_fadeout_params() {
  local dur="$1"
  local fade_len="$2"
  if ((dur <= 0)); then
    echo "0 0"
    return
  fi
  if ((dur < fade_len)); then
    echo "0 $dur"
    return
  fi
  echo "$((dur - fade_len)) $fade_len"
}

probe_duration_seconds() {
  "$FFPROBE_BIN" -v error \
    -show_entries format=duration \
    -of default=nw=1:nk=1 "$1" 2>/dev/null
}

file_has_audio() {
  "$FFPROBE_BIN" -v error -select_streams a:0 \
    -show_entries stream=index -of csv=p=0 "$1" >/dev/null 2>&1
}

# ============================================================
# Argument parsing
# ============================================================

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    --hook-start)
      shift
      HOOK_START="$1"
      shift
      ;;
    --hook-end)
      shift
      HOOK_END="$1"
      shift
      ;;
    --clip-start)
      shift
      CLIP_START="$1"
      shift
      ;;
    --clip-end)
      shift
      CLIP_END="$1"
      shift
      ;;
    --input)
      shift
      INPUT="$1"
      shift
      ;;
    --output)
      shift
      OUTPUT="$1"
      shift
      ;;
    --fps)
      shift
      FPS="$1"
      shift
      ;;
    --dry-run)
      DRY_RUN=true
      shift
      ;;
    *) die "Unknown arg: $1" ;;
    esac
  done
}

validate_inputs() {
  [[ -n "$CLIP_START" && -n "$CLIP_END" && -n "$INPUT" && -n "$OUTPUT" ]] ||
    die "Missing required arguments"

  [[ -n "$INTRO_CLIP_PATH" ]] ||
    die "SLICE_CLIPS_INTRO_CLIP is required but not set"

  [[ -f "$INTRO_CLIP_PATH" ]] ||
    die "SLICE_CLIPS_INTRO_CLIP file not found: $INTRO_CLIP_PATH"

  [[ -f "$INPUT" ]] || die "Input not found: $INPUT"

  is_hhmmss "$CLIP_START" || die "Invalid clip-start"
  is_hhmmss "$CLIP_END" || die "Invalid clip-end"

  if [[ -n "$HOOK_START" || -n "$HOOK_END" ]]; then
    [[ -n "$HOOK_START" && -n "$HOOK_END" ]] || die "Hook start/end mismatch"
    is_hhmmss "$HOOK_START" || die "Invalid hook-start"
    is_hhmmss "$HOOK_END" || die "Invalid hook-end"
  fi

  [[ "$FPS" =~ ^[0-9]+$ ]] || die "Invalid fps: $FPS"
}

detect_audio() {
  if "$FFPROBE_BIN" -v error -select_streams a:0 \
    -show_entries stream=index -of csv=p=0 "$INPUT" >/dev/null 2>&1; then
    HAS_AUDIO=true
  else
    HAS_AUDIO=false
  fi
}

# ============================================================
# Rendering primitives
# ============================================================

slice_segment_with_fades() {
  local start="$1"
  local end="$2"
  local out="$3"
  local fade_in="$4"
  local fade_out="$5"

  local start_s end_s dur_s
  start_s=$(hhmmss_to_seconds "$start")
  end_s=$(hhmmss_to_seconds "$end")
  dur_s=$((end_s - start_s))
  ((dur_s > 0)) || die "Invalid segment duration (start=$start end=$end)"

  # Build per-stream filters.
  # Always:
  # - reset timestamps (PTS-STARTPTS)
  # - enforce CFR via fps filter
  local vf="setpts=PTS-STARTPTS"
  local af="asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0"

  if [[ "$fade_in" == "true" ]]; then
    vf+=",fade=t=in:st=0:d=${HOOK_FADE_IN_SEC}"
    af+=",afade=t=in:st=0:d=${HOOK_FADE_IN_SEC}"
  fi

  if [[ "$fade_out" == "true" ]]; then
    local st len
    read -r st len < <(compute_fadeout_params "$dur_s" "$MAIN_FADE_OUT_SEC")
    if [[ "$len" != "0" ]]; then
      vf+=",fade=t=out:st=${st}:d=${len}"
      af+=",afade=t=out:st=${st}:d=${len}"
    fi
  fi

  # Apply fps conversion at the end of the video chain
  vf+=",fps=${FPS}"

  [[ "$DRY_RUN" == "true" ]] && return 0

  # Always ensure an audio stream exists:
  # - if input has audio: filter it
  # - else: generate silent audio and filter it
  if [[ "$HAS_AUDIO" == "true" ]]; then
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -ss "$start" -to "$end" -i "$INPUT" \
      -filter_complex "[0:v]${vf}[v];[0:a]${af}[a]" \
      -map "[v]" -map "[a]" \
      -c:v libx264 -pix_fmt yuv420p \
      -c:a aac -b:a 192k -ar 48000 \
      "$out" || return 1
  else
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -ss "$start" -to "$end" -i "$INPUT" \
      -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=48000" \
      -filter_complex "[0:v]${vf}[v];[1:a]${af}[a]" \
      -map "[v]" -map "[a]" \
      -c:v libx264 -pix_fmt yuv420p \
      -c:a aac -b:a 192k -ar 48000 \
      "$out" || return 1
  fi
}

render_intro_silent() {
  local out="$1"

  [[ "$DRY_RUN" == "true" ]] && return 0

  # Normalize intro to:
  # - CFR video
  # - stable silent audio starting at t=0
  "$FFMPEG_BIN" -y -hide_banner -nostdin \
    -i "$INTRO_CLIP_PATH" \
    -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=48000" \
    -filter_complex \
    "[0:v]setpts=PTS-STARTPTS,fps=${FPS}[v]; \
       [1:a]asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0[a]" \
    -map "[v]" -map "[a]" \
    -shortest \
    -c:v libx264 -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ar 48000 \
    "$out" || return 1
}

hard_concat_two() {
  local a="$1"
  local b="$2"
  local out="$3"

  local list
  list="$(mktemp)" || return 1
  TMP_FILES+=("$list")

  printf "file '%s'\nfile '%s'\n" "$a" "$b" >"$list"

  [[ "$DRY_RUN" == "true" ]] && return 0

  # Re-encode to avoid concat demuxer edge cases (timestamp discontinuities)
  "$FFMPEG_BIN" -y -hide_banner -nostdin \
    -f concat -safe 0 -i "$list" \
    -c:v libx264 -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ar 48000 \
    "$out" || return 1
}

crossfade_two() {
  local a="$1"
  local b="$2"
  local out="$3"

  local dur_a
  dur_a=$(probe_duration_seconds "$a") || return 1

  local offset
  offset=$(awk -v da="$dur_a" -v d="$INTRO_TO_MAIN_XFADE_SEC" \
    'BEGIN {o=da-d; if(o<0)o=0; printf("%.6f", o)}')

  [[ "$DRY_RUN" == "true" ]] && return 0

  local a_has_audio=false
  local b_has_audio=false
  if file_has_audio "$a"; then a_has_audio=true; fi
  if file_has_audio "$b"; then b_has_audio=true; fi

  if [[ "$a_has_audio" == "true" && "$b_has_audio" == "true" ]]; then
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -i "$a" -i "$b" \
      -filter_complex \
      "[0:v]setpts=PTS-STARTPTS[v0]; \
         [1:v]setpts=PTS-STARTPTS[v1]; \
         [0:a]asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0[a0]; \
         [1:a]asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0[a1]; \
         [v0][v1]xfade=transition=fade:duration=${INTRO_TO_MAIN_XFADE_SEC}:offset=${offset},fps=${FPS}[v]; \
         [a0][a1]acrossfade=d=${INTRO_TO_MAIN_XFADE_SEC}[a]" \
      -map "[v]" -map "[a]" \
      -c:v libx264 -pix_fmt yuv420p \
      -c:a aac -b:a 192k -ar 48000 \
      "$out" || return 1
  else
    # Video-only fallback (shouldn't happen with our pipeline, but keep it safe)
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -i "$a" -i "$b" \
      -filter_complex \
      "[0:v]setpts=PTS-STARTPTS[v0]; \
         [1:v]setpts=PTS-STARTPTS[v1]; \
         [v0][v1]xfade=transition=fade:duration=${INTRO_TO_MAIN_XFADE_SEC}:offset=${offset},fps=${FPS}[v]" \
      -map "[v]" \
      -c:v libx264 -pix_fmt yuv420p \
      "$out" || return 1
  fi
}

# ============================================================
# Main
# ============================================================

main() {
  trap cleanup EXIT

  parse_args "$@"
  validate_inputs
  need_cmd "$FFMPEG_BIN"
  need_cmd "$FFPROBE_BIN"
  detect_audio

  local out_dir base
  out_dir="$(cd -- "$(dirname -- "$OUTPUT")" && pwd)" || die "Failed to resolve output dir"
  base="$(basename -- "$OUTPUT")"

  if [[ -n "$HOOK_START" ]]; then
    local hook_tmp intro_tmp main_tmp hi_tmp final_tmp
    hook_tmp="$(mktemp "${out_dir}/.${base}.hook.XXXXXX.mp4")" || die "mktemp failed"
    intro_tmp="$(mktemp "${out_dir}/.${base}.intro.XXXXXX.mp4")" || die "mktemp failed"
    main_tmp="$(mktemp "${out_dir}/.${base}.main.XXXXXX.mp4")" || die "mktemp failed"
    hi_tmp="$(mktemp "${out_dir}/.${base}.hook_intro.XXXXXX.mp4")" || die "mktemp failed"
    final_tmp="$(mktemp "${out_dir}/.${base}.final.XXXXXX.mp4")" || die "mktemp failed"
    TMP_FILES+=("$hook_tmp" "$intro_tmp" "$main_tmp" "$hi_tmp" "$final_tmp")

    slice_segment_with_fades "$HOOK_START" "$HOOK_END" "$hook_tmp" "true" "false" || die "Hook slice failed"
    render_intro_silent "$intro_tmp" || die "Intro render failed"
    slice_segment_with_fades "$CLIP_START" "$CLIP_END" "$main_tmp" "false" "true" || die "Main slice failed"

    hard_concat_two "$hook_tmp" "$intro_tmp" "$hi_tmp" || die "Hook→Intro concat failed"
    crossfade_two "$hi_tmp" "$main_tmp" "$final_tmp" || die "Intro→Main crossfade failed"

    if [[ "$DRY_RUN" == "false" ]]; then
      mv -f -- "$final_tmp" "$OUTPUT" || die "Failed to move final output into place"
    fi
  else
    # No hook path: just slice main (with fades and stable audio)
    slice_segment_with_fades "$CLIP_START" "$CLIP_END" "$OUTPUT" "false" "true" ||
      die "Main slice failed"
  fi

  log "OK: Render complete -> $OUTPUT"
}

main "$@"
