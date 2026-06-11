#!/usr/bin/env bash
#
# crossfade_clips.sh
#
# Purpose:
#   Symmetric crossfade between TWO VIDEO CLIPS, including AUDIO (if present).
#
# Symmetry:
#   - Clip A fades out while clip B fades in over the same duration.
#   - Overlap duration is controllable via --duration.
#
# Notes:
#   - Intentionally NOT using: set -e / set -u / pipefail (caller controls strictness).
#   - Enforces CFR via fps filter (NOT -r).
#   - Resets timestamps (PTS-STARTPTS) for stable downstream concat.
#   - If either input has no audio, generates silent audio so output always has audio.
#
# Exit Codes:
#   0  Success
#   1  Failure / invalid arguments / ffmpeg failure
#
# Usage:
#   crossfade_clips.sh --a a.mp4 --b b.mp4 --output out.mp4 --duration 1.0 --fps 25
#
# Optional:
#   --ffmpeg  /path/to/ffmpeg    (or env SLICE_CLIPS_FFMPEG)
#   --ffprobe /path/to/ffprobe   (or env SLICE_CLIPS_FFPROBE)
#   --pix-fmt yuv420p            (default yuv420p)
#   --vcodec  libx264            (default libx264)
#   --acodec  aac                (default aac)
#   --ab      192k               (default 192k)
#   --ar      48000              (default 48000)
#   --dry-run
#

# ----------------------------
# Globals / defaults
# ----------------------------
FFMPEG_BIN="${SLICE_CLIPS_FFMPEG:-ffmpeg}"
FFPROBE_BIN="${SLICE_CLIPS_FFPROBE:-ffprobe}"

A_INPUT=""
B_INPUT=""
OUTPUT=""
DURATION=""
FPS="25"
DRY_RUN=false

PIX_FMT="yuv420p"
VCODEC="libx264"
VCRF="18"
VPRESET="slow"
ACODEC="aac"
ABITRATE="384k"
ARATE="48000"

# ----------------------------
# Logging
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

usage() {
  cat <<'EOF'
crossfade_clips.sh --a A --b B --output OUT --duration SECONDS --fps FPS [options]

Required:
  --a A
  --b B
  --output OUT
  --duration SECONDS
  --fps FPS

Options:
  --ffmpeg PATH
  --ffprobe PATH
  --pix-fmt yuv420p
  --vcodec libx264
  --acodec aac
  --ab 192k
  --ar 48000
  --dry-run

Notes:
  - Crossfades video + audio symmetrically.
  - If an input has no audio, silent audio is generated so output always has audio.
EOF
}

# ----------------------------
# Small helpers
# ----------------------------
is_number() { [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]; }

file_has_audio() {
  "$FFPROBE_BIN" -v error -select_streams a:0 \
    -show_entries stream=index -of csv=p=0 "$1" >/dev/null 2>&1
}

probe_duration_seconds() {
  "$FFPROBE_BIN" -v error \
    -show_entries format=duration \
    -of default=nw=1:nk=1 "$1" 2>/dev/null
}

min_float() {
  # min_float a b -> min(a,b) as %.6f
  awk -v a="$1" -v b="$2" 'BEGIN {m=(a<b)?a:b; printf("%.6f", m)}'
}

gt_zero() {
  # returns 0 if $1 > 0
  awk -v d="$1" 'BEGIN { exit !(d>0) }' >/dev/null 2>&1
}

# ----------------------------
# Parse args
# ----------------------------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --a)        shift; A_INPUT="$1"; shift ;;
      --b)        shift; B_INPUT="$1"; shift ;;
      --output)   shift; OUTPUT="$1"; shift ;;
      --duration) shift; DURATION="$1"; shift ;;
      --fps)      shift; FPS="$1"; shift ;;

      --ffmpeg)   shift; FFMPEG_BIN="$1"; shift ;;
      --ffprobe)  shift; FFPROBE_BIN="$1"; shift ;;
      --pix-fmt)  shift; PIX_FMT="$1"; shift ;;
      --vcodec)   shift; VCODEC="$1"; shift ;;
      --acodec)   shift; ACODEC="$1"; shift ;;
      --ab)       shift; ABITRATE="$1"; shift ;;
      --ar)       shift; ARATE="$1"; shift ;;
      --dry-run)  DRY_RUN=true; shift ;;

      -h|--help) usage; exit 0 ;;
      *) usage; die "Unknown arg: $1" ;;
    esac
  done
}

validate_inputs() {
  [[ -n "$A_INPUT" && -n "$B_INPUT" && -n "$OUTPUT" && -n "$DURATION" && -n "$FPS" ]] || {
    usage
    die "Missing required args"
  }

  [[ -f "$A_INPUT" ]] || die "Input A not found: $A_INPUT"
  [[ -f "$B_INPUT" ]] || die "Input B not found: $B_INPUT"

  is_number "$DURATION" || die "Invalid --duration '$DURATION' (expected number, e.g. 1.5)"
  gt_zero "$DURATION" || die "--duration must be > 0"
  [[ "$FPS" =~ ^[0-9]+$ ]] || die "Invalid --fps '$FPS' (expected integer)"

  need_cmd "$FFMPEG_BIN"
  need_cmd "$FFPROBE_BIN"
}

# ----------------------------
# Compute crossfade timing
# ----------------------------
compute_effective_duration() {
  # prints effective duration (clamped) as %.6f
  local durA durB
  durA="$(probe_duration_seconds "$A_INPUT")" || true
  durB="$(probe_duration_seconds "$B_INPUT")" || true
  [[ -n "$durA" ]] || die "Unable to probe duration for A: $A_INPUT"
  [[ -n "$durB" ]] || die "Unable to probe duration for B: $B_INPUT"
  min_float "$DURATION" "$(min_float "$durA" "$durB")"
}

compute_offset() {
  # offset = durA - eff, clamped to >=0, prints %.6f
  local durA eff
  durA="$(probe_duration_seconds "$A_INPUT")" || true
  [[ -n "$durA" ]] || die "Unable to probe duration for A: $A_INPUT"
  eff="$1"
  awk -v a="$durA" -v e="$eff" 'BEGIN {o=a-e; if(o<0)o=0; printf("%.6f", o)}'
}

# ----------------------------
# Audio source planning (real vs silence)
# ----------------------------
get_audio_flags() {
  # prints: "<a_has_audio> <b_has_audio>"
  local a=false b=false
  if file_has_audio "$A_INPUT"; then a=true; fi
  if file_has_audio "$B_INPUT"; then b=true; fi
  printf '%s %s\n' "$a" "$b"
}

build_lavfi_inputs() {
  # prints extra ffmpeg args (one per line) for missing audio inputs
  # order: A silence (if needed), then B silence (if needed)
  local a_has="$1" b_has="$2"
  local durA durB
  durA="$(probe_duration_seconds "$A_INPUT")"
  durB="$(probe_duration_seconds "$B_INPUT")"
  [[ -n "$durA" && -n "$durB" ]] || die "Unable to probe durations"

  if [[ "$a_has" != "true" ]]; then
    printf '%s\n' "-f" "lavfi" "-i" "anullsrc=channel_layout=stereo:sample_rate=${ARATE},atrim=0:${durA}"
  fi
  if [[ "$b_has" != "true" ]]; then
    printf '%s\n' "-f" "lavfi" "-i" "anullsrc=channel_layout=stereo:sample_rate=${ARATE},atrim=0:${durB}"
  fi
}

compute_silence_indexes() {
  # Determines which ffmpeg input index corresponds to A-silence and B-silence.
  # Base inputs: 0=A, 1=B. Extras start at 2.
  # prints: "<a_sil_idx_or_empty> <b_sil_idx_or_empty>"
  local a_has="$1" b_has="$2"
  local next=2
  local a_idx="" b_idx=""
  if [[ "$a_has" != "true" ]]; then a_idx="$next"; next=$((next+1)); fi
  if [[ "$b_has" != "true" ]]; then b_idx="$next"; next=$((next+1)); fi
  printf '%s %s\n' "$a_idx" "$b_idx"
}

audio_label_for() {
  # audio_label_for which a_has b_has a_sil_idx b_sil_idx
  # which: "a" or "b"
  local which="$1" a_has="$2" b_has="$3" a_idx="$4" b_idx="$5"
  if [[ "$which" == "a" ]]; then
    if [[ "$a_has" == "true" ]]; then printf '[0:a]\n'; else printf '[%s:a]\n' "$a_idx"; fi
  else
    if [[ "$b_has" == "true" ]]; then printf '[1:a]\n'; else printf '[%s:a]\n' "$b_idx"; fi
  fi
}

# ----------------------------
# Build filter_complex
# ----------------------------
build_filter_complex() {
  local eff="$1"
  local offset="$2"
  local a_src="$3"
  local b_src="$4"

  local af_base="asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0"

  # Keep it single-line for ffmpeg, but easy to read here.
  printf '%s' \
"[0:v]setpts=PTS-STARTPTS,fps=${FPS}[v0];"\
"[1:v]setpts=PTS-STARTPTS,fps=${FPS}[v1];"\
"[v0][v1]xfade=transition=fade:duration=${eff}:offset=${offset},format=${PIX_FMT}[v];"\
"${a_src}${af_base}[a0];"\
"${b_src}${af_base}[a1];"\
"[a0][a1]acrossfade=d=${eff}[a]"
}

# ----------------------------
# Build ffmpeg argv + run
# ----------------------------
build_ffmpeg_args() {
  # Writes argv, one token per line (safe to read into array).
  local a_has="$1" b_has="$2" fc="$3"

  printf '%s\n' -y -hide_banner -nostdin
  printf '%s\n' -i "$A_INPUT"
  printf '%s\n' -i "$B_INPUT"

  build_lavfi_inputs "$a_has" "$b_has"

  printf '%s\n' -filter_complex "$fc"
  printf '%s\n' -map "[v]" -map "[a]"
  printf '%s\n' -c:v "$VCODEC" -crf "$VCRF" -preset "$VPRESET" -pix_fmt "$PIX_FMT"
  printf '%s\n' -colorspace bt709 -color_trc bt709 -color_primaries bt709
  printf '%s\n' -c:a "$ACODEC" -b:a "$ABITRATE" -ar "$ARATE"
  printf '%s\n' -movflags +faststart
  printf '%s\n' -f mp4 "$OUTPUT"
}

run_ffmpeg() {
  local a_has="$1" b_has="$2" fc="$3"
  local -a argv=()
  while IFS= read -r tok; do
    argv+=( "$tok" )
  done < <(build_ffmpeg_args "$a_has" "$b_has" "$fc")

  "$FFMPEG_BIN" "${argv[@]}" || exit 1
}

# ----------------------------
# Reporting / dry-run
# ----------------------------
print_plan() {
  local a_has="$1" b_has="$2" eff="$3" offset="$4" fc="$5"
  log "a        : $A_INPUT (audio: $a_has)"
  log "b        : $B_INPUT (audio: $b_has)"
  log "output   : $OUTPUT"
  log "duration : $DURATION (effective: $eff)"
  log "offset   : $offset"
  log "fps      : $FPS"
  log "dry-run  : $DRY_RUN"
  log "filter_complex:"
  printf '%s\n' "$fc" >&2
}

# ----------------------------
# Main
# ----------------------------
main() {
  parse_args "$@"
  validate_inputs

  local a_has b_has
  read -r a_has b_has < <(get_audio_flags)

  local eff offset
  eff="$(compute_effective_duration)"
  offset="$(compute_offset "$eff")"

  local a_sil b_sil
  read -r a_sil b_sil < <(compute_silence_indexes "$a_has" "$b_has")

  local a_src b_src
  a_src="$(audio_label_for a "$a_has" "$b_has" "$a_sil" "$b_sil")"
  b_src="$(audio_label_for b "$a_has" "$b_has" "$a_sil" "$b_sil")"

  local fc
  fc="$(build_filter_complex "$eff" "$offset" "$a_src" "$b_src")"

  print_plan "$a_has" "$b_has" "$eff" "$offset" "$fc"

  if [[ "$DRY_RUN" == "true" ]]; then
    exit 0
  fi

  run_ffmpeg "$a_has" "$b_has" "$fc"
  log "OK: wrote $OUTPUT"
}

main "$@"