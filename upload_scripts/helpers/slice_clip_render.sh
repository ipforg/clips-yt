#!/usr/bin/env bash
#
# slice_clip_render.sh
#
# Simplified render pipeline using helper scripts:
#   - slice_segment.sh
#   - fade_clip.sh
#   - crossfade_clips.sh
#
# Hard pipeline order:
#   1) Slice (with buffers)
#   2) Fade (hook in / main out)
#   3) Concat hook + intro
#   4) Crossfade intro -> main
#

# ============================================================
# Globals / defaults
# ============================================================

FFMPEG_BIN="${SLICE_CLIPS_FFMPEG:-ffmpeg}"
FFPROBE_BIN="${SLICE_CLIPS_FFPROBE:-ffprobe}"
INTRO_CLIP_PATH="${SLICE_CLIPS_INTRO_CLIP:-}"

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
SLICE_SCRIPT="${SLICE_CLIPS_SLICE_SEGMENT_SH:-$SCRIPT_DIR/slice_segment.sh}"
FADE_SCRIPT="${SLICE_CLIPS_FADE_CLIP_SH:-$SCRIPT_DIR/fade_clip.sh}"
XFADE_SCRIPT="${SLICE_CLIPS_CROSSFADE_SH:-$SCRIPT_DIR/crossfade_clips.sh}"

FPS="25"
DRY_RUN=false

HOOK_FADE_IN_SEC="1.0"
MAIN_FADE_OUT_SEC="1.0"
INTRO_TO_MAIN_XFADE_SEC="1.5"

HOOK_START_BUFFER_SEC="0"
HOOK_END_BUFFER_SEC="0"
CLIP_START_BUFFER_SEC="0"
CLIP_END_BUFFER_SEC="0"   # ✅ NEW

HOOK_START=""
HOOK_END=""
CLIP_START=""
CLIP_END=""
INPUT=""
OUTPUT=""

TMP_FILES=()

# ============================================================
# Logging / utils
# ============================================================

ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
die() { printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2; exit 1; }

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

is_hhmmss() { [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; }
is_int() { [[ "$1" =~ ^[0-9]+$ ]]; }
is_number() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; }

cleanup() {
  for f in "${TMP_FILES[@]}"; do
    [[ -n "$f" && -e "$f" ]] && rm -f -- "$f"
  done
}

mk_tmp_mp4() {
  local out_dir="$1"
  local base="$2"
  local tag="$3"
  mktemp "${out_dir}/.${base}.${tag}.XXXXXX.mp4"
}

# ============================================================
# Usage / args
# ============================================================

usage() {
  cat <<'EOF'
Required:
  --input IN
  --output OUT
  --clip-start HH:MM:SS
  --clip-end HH:MM:SS

Optional hook:
  --hook-start HH:MM:SS
  --hook-end HH:MM:SS

Options:
  --fps INT
  --dry-run

  --hook-fade-in-sec SECONDS
  --main-fade-out-sec SECONDS
  --intro-xfade-sec SECONDS

  --hook-start-buffer SECONDS
  --hook-end-buffer SECONDS
  --clip-start-buffer SECONDS
  --clip-end-buffer SECONDS   # ✅ NEW

Env:
  SLICE_CLIPS_INTRO_CLIP required if hook is used
EOF
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --hook-start) shift; HOOK_START="$1"; shift ;;
      --hook-end) shift; HOOK_END="$1"; shift ;;
      --clip-start) shift; CLIP_START="$1"; shift ;;
      --clip-end) shift; CLIP_END="$1"; shift ;;
      --input) shift; INPUT="$1"; shift ;;
      --output) shift; OUTPUT="$1"; shift ;;
      --fps) shift; FPS="$1"; shift ;;
      --dry-run) DRY_RUN=true; shift ;;

      --hook-fade-in-sec) shift; HOOK_FADE_IN_SEC="$1"; shift ;;
      --main-fade-out-sec) shift; MAIN_FADE_OUT_SEC="$1"; shift ;;
      --intro-xfade-sec) shift; INTRO_TO_MAIN_XFADE_SEC="$1"; shift ;;

      --hook-start-buffer) shift; HOOK_START_BUFFER_SEC="$1"; shift ;;
      --hook-end-buffer) shift; HOOK_END_BUFFER_SEC="$1"; shift ;;
      --clip-start-buffer) shift; CLIP_START_BUFFER_SEC="$1"; shift ;;
      --clip-end-buffer) shift; CLIP_END_BUFFER_SEC="$1"; shift ;;   # ✅ NEW

      -h|--help) usage; exit 0 ;;
      *) usage; die "Unknown arg: $1" ;;
    esac
  done
}

validate_inputs() {
  [[ -n "$CLIP_START" && -n "$CLIP_END" && -n "$INPUT" && -n "$OUTPUT" ]] ||
    die "Missing required arguments"

  [[ -f "$INPUT" ]] || die "Input not found: $INPUT"

  is_hhmmss "$CLIP_START" || die "Invalid clip-start"
  is_hhmmss "$CLIP_END" || die "Invalid clip-end"
  is_int "$FPS" || die "Invalid fps"

  is_number "$HOOK_START_BUFFER_SEC" || die "Invalid hook-start-buffer"
  is_number "$HOOK_END_BUFFER_SEC" || die "Invalid hook-end-buffer"
  is_number "$CLIP_START_BUFFER_SEC" || die "Invalid clip-start-buffer"
  is_number "$CLIP_END_BUFFER_SEC" || die "Invalid clip-end-buffer"   # ✅ NEW

  if [[ -n "$HOOK_START" || -n "$HOOK_END" ]]; then
    [[ -n "$HOOK_START" && -n "$HOOK_END" ]] || die "Hook start/end mismatch"
    [[ -n "$INTRO_CLIP_PATH" ]] || die "SLICE_CLIPS_INTRO_CLIP required"
    [[ -f "$INTRO_CLIP_PATH" ]] || die "Intro clip not found"
  fi

  [[ -x "$SLICE_SCRIPT" ]] || die "slice_segment.sh missing"
  [[ -x "$FADE_SCRIPT" ]] || die "fade_clip.sh missing"
  [[ -x "$XFADE_SCRIPT" ]] || die "crossfade_clips.sh missing"
}

# ============================================================
# Delegated helpers
# ============================================================

slice_with_buffers() {
  local start="$1" end="$2" sb="$3" eb="$4" out="$5"

  "$SLICE_SCRIPT" \
    --input "$INPUT" \
    --start "$start" --end "$end" \
    --start-buffer "$sb" --end-buffer "$eb" \
    --output "$out" \
    $([[ "$DRY_RUN" == "true" ]] && echo "--dry-run") || return 1
}

fade_in_clip() {
  "$FADE_SCRIPT" --input "$1" --output "$2" --mode in \
    --duration "$3" --fps "$FPS" \
    $([[ "$DRY_RUN" == "true" ]] && echo "--dry-run") || return 1
}

fade_out_clip() {
  "$FADE_SCRIPT" --input "$1" --output "$2" --mode out \
    --duration "$3" --fps "$FPS" \
    $([[ "$DRY_RUN" == "true" ]] && echo "--dry-run") || return 1
}

hard_concat_two() {
  local list
  list="$(mktemp)" || return 1
  TMP_FILES+=("$list")

  printf "file '%s'\nfile '%s'\n" "$1" "$2" >"$list"

  [[ "$DRY_RUN" == "true" ]] && return 0

  "$FFMPEG_BIN" -y -hide_banner -nostdin \
    -f concat -safe 0 -i "$list" \
    -c:v libx264 -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ar 48000 \
    "$3" || return 1
}

crossfade_intro_to_main() {
  "$XFADE_SCRIPT" \
    --a "$1" \
    --b "$2" \
    --output "$3" \
    --duration "$INTRO_TO_MAIN_XFADE_SEC" \
    --fps "$FPS" \
    $([[ "$DRY_RUN" == "true" ]] && echo "--dry-run") || return 1
}

# ============================================================
# Flows
# ============================================================

render_main_only() {
  local out_dir base
  out_dir="$(cd -- "$(dirname -- "$OUTPUT")" && pwd)" || die "Bad output dir"
  base="$(basename -- "$OUTPUT")"

  local main_raw main_faded
  main_raw="$(mk_tmp_mp4 "$out_dir" "$base" "main_raw")"
  main_faded="$(mk_tmp_mp4 "$out_dir" "$base" "main_faded")"
  TMP_FILES+=("$main_raw" "$main_faded")

  # ✅ clip-end-buffer applied here
  slice_with_buffers "$CLIP_START" "$CLIP_END" "$CLIP_START_BUFFER_SEC" "$CLIP_END_BUFFER_SEC" "$main_raw" || die "Main slice failed"

  fade_out_clip "$main_raw" "$main_faded" "$MAIN_FADE_OUT_SEC" || die "Main fade-out failed"

  [[ "$DRY_RUN" == "false" ]] && mv -f "$main_faded" "$OUTPUT"
}

render_hook_intro_main() {
  local out_dir base
  out_dir="$(cd -- "$(dirname -- "$OUTPUT")" && pwd)" || die "Bad output dir"
  base="$(basename -- "$OUTPUT")"

  local hook_raw hook_faded intro_norm main_raw main_faded hook_intro final_tmp
  hook_raw="$(mk_tmp_mp4 "$out_dir" "$base" "hook_raw")"
  hook_faded="$(mk_tmp_mp4 "$out_dir" "$base" "hook_faded")"
  intro_norm="$(mk_tmp_mp4 "$out_dir" "$base" "intro_norm")"
  main_raw="$(mk_tmp_mp4 "$out_dir" "$base" "main_raw")"
  main_faded="$(mk_tmp_mp4 "$out_dir" "$base" "main_faded")"
  hook_intro="$(mk_tmp_mp4 "$out_dir" "$base" "hook_intro")"
  final_tmp="$(mk_tmp_mp4 "$out_dir" "$base" "final")"

  TMP_FILES+=("$hook_raw" "$hook_faded" "$intro_norm" "$main_raw" "$main_faded" "$hook_intro" "$final_tmp")

  # Slice FIRST (buffers)
  slice_with_buffers "$HOOK_START" "$HOOK_END" "$HOOK_START_BUFFER_SEC" "$HOOK_END_BUFFER_SEC" "$hook_raw" || die "Hook slice failed"
  slice_with_buffers "$CLIP_START" "$CLIP_END" "$CLIP_START_BUFFER_SEC" "$CLIP_END_BUFFER_SEC" "$main_raw" || die "Main slice failed"

  # Then fade
  fade_in_clip "$hook_raw" "$hook_faded" "$HOOK_FADE_IN_SEC" || die "Hook fade-in failed"
  fade_out_clip "$main_raw" "$main_faded" "$MAIN_FADE_OUT_SEC" || die "Main fade-out failed"

  # Normalize intro (simple silent normalize)
  if [[ "$DRY_RUN" == "false" ]]; then
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -i "$INTRO_CLIP_PATH" \
      -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=48000" \
      -filter_complex \
      "[0:v]setpts=PTS-STARTPTS,fps=${FPS}[v];[1:a]asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0[a]" \
      -map "[v]" -map "[a]" -shortest \
      -c:v libx264 -pix_fmt yuv420p \
      -c:a aac -b:a 192k -ar 48000 \
      "$intro_norm" || die "Intro normalize failed"
  fi

  hard_concat_two "$hook_faded" "$intro_norm" "$hook_intro" || die "Concat failed"
  crossfade_intro_to_main "$hook_intro" "$main_faded" "$final_tmp" || die "Crossfade failed"

  [[ "$DRY_RUN" == "false" ]] && mv -f "$final_tmp" "$OUTPUT"
}

# ============================================================
# Main
# ============================================================

main() {
  trap cleanup EXIT
  parse_args "$@"
  validate_inputs

  log "input=$INPUT"
  log "output=$OUTPUT"
  log "clip buffers: start=$CLIP_START_BUFFER_SEC end=$CLIP_END_BUFFER_SEC"

  if [[ -n "$HOOK_START" ]]; then
    render_hook_intro_main
  else
    render_main_only
  fi

  log "OK: Render complete -> $OUTPUT"
}

main "$@"