#!/usr/bin/env bash
#
# slice_clip_render.sh
#
# Simplified render pipeline using helper scripts:
#   - slice_segment.sh
#   - fade_clip.sh
#   - crossfade_clips.sh
#
# Pipelines:
#
# A) Main-only (no hook):
#   1) Slice main (with buffers)
#   2) Fade-out main
#
# B) Hook + (optional intro) + main:
#   1) Slice hook (with buffers)
#   2) Slice main (with buffers)
#   3) Fade-in hook
#   4) Fade-out main
#   5) If intro included:
#        - Normalize intro
#        - Concat (hook_faded + intro_norm)
#        - Crossfade (hook_intro -> main_faded)
#      Else:
#        - Crossfade (hook_faded -> main_faded)
#
# Temp file strategy:
#   - Default: mktemp -d under /tmp (cleaned up by this script on exit)
#   - --keep-tmp: write temps to a folder next to this script (preserved for inspection)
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
CLIP_END_BUFFER_SEC="0"

HOOK_START=""
HOOK_END=""
CLIP_START=""
CLIP_END=""
INPUT=""
OUTPUT=""

KEEP_TMP=false
TMP_DIR=""

NO_INTRO=false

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

create_tmp_dir() {
  if [[ "$KEEP_TMP" == "true" ]]; then
    local stamp
    stamp="$(date +'%Y%m%d_%H%M%S')"
    TMP_DIR="${SCRIPT_DIR}/.slice_clip_render_tmp_${stamp}"
    mkdir -p "$TMP_DIR" || die "Failed to create temp dir: $TMP_DIR"
    log "KEEP_TMP enabled — writing temp files to: $TMP_DIR"
  else
    TMP_DIR="$(mktemp -d)" || die "Failed to create temp dir"
  fi
}

cleanup() {
  if [[ "$KEEP_TMP" == "false" ]]; then
    [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]] && rm -rf -- "$TMP_DIR"
  else
    [[ -n "$TMP_DIR" ]] && log "Temp dir preserved at: $TMP_DIR"
  fi
}

tmp_mp4() {
  # tmp_mp4 tag -> $TMP_DIR/tag.mp4
  local tag="$1"
  printf '%s/%s.mp4\n' "$TMP_DIR" "$tag"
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
  --keep-tmp
  --no-intro                 (skip intro even if SLICE_CLIPS_INTRO_CLIP is set)

  --hook-fade-in-sec SECONDS
  --main-fade-out-sec SECONDS
  --intro-xfade-sec SECONDS

  --hook-start-buffer SECONDS
  --hook-end-buffer SECONDS
  --clip-start-buffer SECONDS
  --clip-end-buffer SECONDS

Env:
  SLICE_CLIPS_INTRO_CLIP
    - If empty: no intro; hook crossfades directly into main
    - If non-empty and file missing: error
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
      --keep-tmp) KEEP_TMP=true; shift ;;
      --no-intro) NO_INTRO=true; shift ;;

      --hook-fade-in-sec) shift; HOOK_FADE_IN_SEC="$1"; shift ;;
      --main-fade-out-sec) shift; MAIN_FADE_OUT_SEC="$1"; shift ;;
      --intro-xfade-sec) shift; INTRO_TO_MAIN_XFADE_SEC="$1"; shift ;;

      --hook-start-buffer) shift; HOOK_START_BUFFER_SEC="$1"; shift ;;
      --hook-end-buffer) shift; HOOK_END_BUFFER_SEC="$1"; shift ;;
      --clip-start-buffer) shift; CLIP_START_BUFFER_SEC="$1"; shift ;;
      --clip-end-buffer) shift; CLIP_END_BUFFER_SEC="$1"; shift ;;

      -h|--help) usage; exit 0 ;;
      *) usage; die "Unknown arg: $1" ;;
    esac
  done
}

should_include_intro() {
  # true iff:
  # - hook flow is active
  # - NO_INTRO=false
  # - INTRO_CLIP_PATH is non-empty
  # - and file exists
  [[ "$NO_INTRO" == "false" ]] || return 1
  [[ -n "$INTRO_CLIP_PATH" ]] || return 1
  [[ -f "$INTRO_CLIP_PATH" ]] || die "Intro clip not found: $INTRO_CLIP_PATH"
  return 0
}

validate_inputs() {
  [[ -n "$CLIP_START" && -n "$CLIP_END" && -n "$INPUT" && -n "$OUTPUT" ]] ||
    die "Missing required arguments"

  [[ -f "$INPUT" ]] || die "Input not found: $INPUT"

  is_hhmmss "$CLIP_START" || die "Invalid clip-start"
  is_hhmmss "$CLIP_END" || die "Invalid clip-end"
  is_int "$FPS" || die "Invalid fps"

  is_number "$HOOK_FADE_IN_SEC" || die "Invalid hook-fade-in-sec"
  is_number "$MAIN_FADE_OUT_SEC" || die "Invalid main-fade-out-sec"
  is_number "$INTRO_TO_MAIN_XFADE_SEC" || die "Invalid intro-xfade-sec"

  is_number "$HOOK_START_BUFFER_SEC" || die "Invalid hook-start-buffer"
  is_number "$HOOK_END_BUFFER_SEC" || die "Invalid hook-end-buffer"
  is_number "$CLIP_START_BUFFER_SEC" || die "Invalid clip-start-buffer"
  is_number "$CLIP_END_BUFFER_SEC" || die "Invalid clip-end-buffer"

  if [[ -n "$HOOK_START" || -n "$HOOK_END" ]]; then
    [[ -n "$HOOK_START" && -n "$HOOK_END" ]] || die "Hook start/end mismatch"
    is_hhmmss "$HOOK_START" || die "Invalid hook-start"
    is_hhmmss "$HOOK_END" || die "Invalid hook-end"

    # New requirement:
    # - Empty intro is allowed (hook crossfades directly into main)
    # - Non-empty but missing is an error (even if --no-intro isn't set, because env points to a file)
    if [[ -n "$INTRO_CLIP_PATH" && ! -f "$INTRO_CLIP_PATH" ]]; then
      die "Intro clip not found: $INTRO_CLIP_PATH"
    fi
  fi

  [[ -x "$SLICE_SCRIPT" ]] || die "slice_segment.sh missing"
  [[ -x "$FADE_SCRIPT" ]] || die "fade_clip.sh missing"
  [[ -x "$XFADE_SCRIPT" ]] || die "crossfade_clips.sh missing"

  need_cmd "$FFMPEG_BIN"
  need_cmd "$FFPROBE_BIN"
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
  local a="$1" b="$2" out="$3"
  local list="$TMP_DIR/concat_list.txt"

  printf "file '%s'\nfile '%s'\n" "$a" "$b" >"$list"

  [[ "$DRY_RUN" == "true" ]] && return 0

  "$FFMPEG_BIN" -y -hide_banner -nostdin \
    -f concat -safe 0 -i "$list" \
    -c:v libx264 -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ar 48000 \
    "$out" || return 1
}

crossfade_two() {
  # Crossfade A -> B (symmetric xfade/acrossfade), duration = INTRO_TO_MAIN_XFADE_SEC
  "$XFADE_SCRIPT" \
    --a "$1" \
    --b "$2" \
    --output "$3" \
    --duration "$INTRO_TO_MAIN_XFADE_SEC" \
    --fps "$FPS" \
    $([[ "$DRY_RUN" == "true" ]] && echo "--dry-run") || return 1
}

normalize_intro() {
  local out="$1"

  [[ "$DRY_RUN" == "true" ]] && return 0

  "$FFMPEG_BIN" -y -hide_banner -nostdin \
    -i "$INTRO_CLIP_PATH" \
    -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=48000" \
    -filter_complex \
      "[0:v]setpts=PTS-STARTPTS,fps=${FPS}[v];[1:a]asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0[a]" \
    -map "[v]" -map "[a]" -shortest \
    -c:v libx264 -pix_fmt yuv420p \
    -c:a aac -b:a 192k -ar 48000 \
    "$out" || return 1
}

# ============================================================
# Flows
# ============================================================

render_main_only() {
  local main_raw main_faded
  main_raw="$(tmp_mp4 main_raw)"
  main_faded="$(tmp_mp4 main_faded)"

  slice_with_buffers "$CLIP_START" "$CLIP_END" "$CLIP_START_BUFFER_SEC" "$CLIP_END_BUFFER_SEC" "$main_raw" || die "Main slice failed"
  fade_out_clip "$main_raw" "$main_faded" "$MAIN_FADE_OUT_SEC" || die "Main fade-out failed"

  [[ "$DRY_RUN" == "false" ]] && mv -f -- "$main_faded" "$OUTPUT"
}

render_hook_and_main_only() {
  # Hook + Main format:
  # - Slice hook with buffers
  # - Slice main with buffers
  # - Fade in sliced hook
  # - Fade out sliced main
  # - Crossfade hook -> main
  local hook_raw hook_faded main_raw main_faded final_tmp
  hook_raw="$(tmp_mp4 hook_raw)"
  hook_faded="$(tmp_mp4 hook_faded)"
  main_raw="$(tmp_mp4 main_raw)"
  main_faded="$(tmp_mp4 main_faded)"
  final_tmp="$(tmp_mp4 final)"

  slice_with_buffers "$HOOK_START" "$HOOK_END" "$HOOK_START_BUFFER_SEC" "$HOOK_END_BUFFER_SEC" "$hook_raw" || die "Hook slice failed"
  slice_with_buffers "$CLIP_START" "$CLIP_END" "$CLIP_START_BUFFER_SEC" "$CLIP_END_BUFFER_SEC" "$main_raw" || die "Main slice failed"

  fade_in_clip "$hook_raw" "$hook_faded" "$HOOK_FADE_IN_SEC" || die "Hook fade-in failed"
  fade_out_clip "$main_raw" "$main_faded" "$MAIN_FADE_OUT_SEC" || die "Main fade-out failed"

  crossfade_two "$hook_faded" "$main_faded" "$final_tmp" || die "Crossfade failed"

  [[ "$DRY_RUN" == "false" ]] && mv -f -- "$final_tmp" "$OUTPUT"
}

render_hook_intro_main() {
  local hook_raw hook_faded intro_norm main_raw main_faded hook_intro final_tmp
  hook_raw="$(tmp_mp4 hook_raw)"
  hook_faded="$(tmp_mp4 hook_faded)"
  intro_norm="$(tmp_mp4 intro_norm)"
  main_raw="$(tmp_mp4 main_raw)"
  main_faded="$(tmp_mp4 main_faded)"
  hook_intro="$(tmp_mp4 hook_intro)"
  final_tmp="$(tmp_mp4 final)"

  slice_with_buffers "$HOOK_START" "$HOOK_END" "$HOOK_START_BUFFER_SEC" "$HOOK_END_BUFFER_SEC" "$hook_raw" || die "Hook slice failed"
  slice_with_buffers "$CLIP_START" "$CLIP_END" "$CLIP_START_BUFFER_SEC" "$CLIP_END_BUFFER_SEC" "$main_raw" || die "Main slice failed"

  fade_in_clip "$hook_raw" "$hook_faded" "$HOOK_FADE_IN_SEC" || die "Hook fade-in failed"
  fade_out_clip "$main_raw" "$main_faded" "$MAIN_FADE_OUT_SEC" || die "Main fade-out failed"

  normalize_intro "$intro_norm" || die "Intro normalize failed"
  hard_concat_two "$hook_faded" "$intro_norm" "$hook_intro" || die "Concat failed"
  crossfade_two "$hook_intro" "$main_faded" "$final_tmp" || die "Crossfade failed"

  [[ "$DRY_RUN" == "false" ]] && mv -f -- "$final_tmp" "$OUTPUT"
}

# ============================================================
# Main
# ============================================================

main() {
  parse_args "$@"
  validate_inputs

  trap cleanup EXIT
  create_tmp_dir

  log "input=$INPUT"
  log "output=$OUTPUT"
  log "dry-run=$DRY_RUN keep-tmp=$KEEP_TMP no-intro=$NO_INTRO"
  log "clip buffers: start=$CLIP_START_BUFFER_SEC end=$CLIP_END_BUFFER_SEC"

  if [[ -n "$HOOK_START" ]]; then
    if should_include_intro; then
      render_hook_intro_main
    else
      render_hook_and_main_only
    fi
  else
    render_main_only
  fi

  log "OK: Render complete -> $OUTPUT"
}

main "$@"