#!/usr/bin/env bash
#
# fade_clip.sh
#
# Purpose:
#   Apply a fade-in or fade-out to a VIDEO CLIP, and (if present) its AUDIO.
#
# Notes:
#   - Intentionally NOT using: set -e / set -u / pipefail
#   - Enforces CFR via fps filter (NOT -r).
#   - Resets timestamps (PTS-STARTPTS) for stable downstream concat/xfade.
#   - If the input has no audio, it generates silent audio so output always has audio.
#
# Exit Codes:
#   0  Success
#   1  Failure / invalid arguments
#
# Usage:
#   fade_clip.sh --input in.mp4 --output out.mp4 --mode in|out|inout --duration 1.0 --fps 25
#
# For --mode inout (single-pass dual fade):
#   fade_clip.sh --input in.mp4 --output out.mp4 --mode inout \
#     --in-duration 1.0 --in-color black --out-duration 0.5 --out-color white --fps 25
#
# Optional:
#   --ffmpeg  /path/to/ffmpeg    (or env SLICE_CLIPS_FFMPEG)
#   --ffprobe /path/to/ffprobe   (or env SLICE_CLIPS_FFPROBE)
#   --pix-fmt yuv420p            (default yuv420p)
#   --vcodec  libx264            (default libx264)
#   --acodec  aac                (default aac)
#   --ab      384k               (default 384k)
#   --ar      48000              (default 48000)
#   --dry-run
#

# ----------------------------
# Globals / defaults
# ----------------------------
FFMPEG_BIN="${SLICE_CLIPS_FFMPEG:-ffmpeg}"
FFPROBE_BIN="${SLICE_CLIPS_FFPROBE:-ffprobe}"

INPUT=""
OUTPUT=""
MODE=""
DURATION=""
FPS="25"
FADE_COLOR="black"
NORMALIZE=false
DRY_RUN=false

# inout mode dual-fade params
IN_DURATION=""
IN_COLOR="black"
OUT_DURATION=""
OUT_COLOR="black"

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
fade_clip.sh --input IN --output OUT --mode in|out|inout [options]

Mode in|out (single fade):
  --duration SECONDS    Fade duration
  --color COLOR         Fade color (default: black)

Mode inout (dual fade, single encode pass):
  --in-duration SECONDS
  --in-color COLOR      (default: black)
  --out-duration SECONDS
  --out-color COLOR     (default: black)

Required:
  --input IN
  --output OUT
  --mode in|out|inout
  --fps FPS

Options:
  --normalize           Apply acompressor + loudnorm
  --ffmpeg PATH
  --ffprobe PATH
  --pix-fmt yuv420p
  --vcodec libx264
  --acodec aac
  --ab 384k
  --ar 48000
  --dry-run
EOF
}

is_number() {
  # Accepts ints or decimals (e.g. 1, 1.5, 0.25)
  [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

file_has_audio() {
  "$FFPROBE_BIN" -v error -select_streams a:0 \
    -show_entries stream=index -of csv=p=0 "$1" >/dev/null 2>&1
}

probe_duration_seconds() {
  "$FFPROBE_BIN" -v error \
    -show_entries format=duration \
    -of default=nw=1:nk=1 "$1" 2>/dev/null
}

# ----------------------------
# Parse args
# ----------------------------
parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --input)    shift; INPUT="$1"; shift ;;
      --output)   shift; OUTPUT="$1"; shift ;;
      --mode)     shift; MODE="$1"; shift ;;
      --duration) shift; DURATION="$1"; shift ;;
      --fps)      shift; FPS="$1"; shift ;;

      --ffmpeg)   shift; FFMPEG_BIN="$1"; shift ;;
      --ffprobe)  shift; FFPROBE_BIN="$1"; shift ;;
      --pix-fmt)  shift; PIX_FMT="$1"; shift ;;
      --vcodec)   shift; VCODEC="$1"; shift ;;
      --acodec)   shift; ACODEC="$1"; shift ;;
      --ab)       shift; ABITRATE="$1"; shift ;;
      --ar)       shift; ARATE="$1"; shift ;;
      --color)    shift; FADE_COLOR="$1"; shift ;;
      --in-duration) shift; IN_DURATION="$1"; shift ;;
      --in-color)    shift; IN_COLOR="$1"; shift ;;
      --out-duration) shift; OUT_DURATION="$1"; shift ;;
      --out-color)    shift; OUT_COLOR="$1"; shift ;;
      --normalize) NORMALIZE=true; shift ;;
      --dry-run)  DRY_RUN=true; shift ;;

      -h|--help) usage; exit 0 ;;
      *) usage; die "Unknown arg: $1" ;;
    esac
  done
}

validate_inputs() {
  [[ -n "$INPUT" && -n "$OUTPUT" && -n "$MODE" && -n "$FPS" ]] || {
    usage
    die "Missing required args"
  }

  [[ -f "$INPUT" ]] || die "Input not found: $INPUT"
  [[ "$FPS" =~ ^[0-9]+$ ]] || die "Invalid --fps '$FPS' (expected integer)"

  case "$MODE" in
    in|out)
      [[ -n "$DURATION" ]] || die "Missing --duration for mode $MODE"
      is_number "$DURATION" || die "Invalid --duration '$DURATION' (expected number, e.g. 1.5)"
      ;;
    inout)
      [[ -n "$IN_DURATION" && -n "$OUT_DURATION" ]] || die "Mode inout requires --in-duration and --out-duration"
      is_number "$IN_DURATION" || die "Invalid --in-duration '$IN_DURATION'"
      is_number "$OUT_DURATION" || die "Invalid --out-duration '$OUT_DURATION'"
      ;;
    *) die "Invalid --mode '$MODE' (expected: in|out|inout)" ;;
  esac
}

# ----------------------------
# Build filter chains
# ----------------------------
build_filters() {
  local clip_dur fade_out_st

  clip_dur="$(probe_duration_seconds "$INPUT")"
  [[ -n "$clip_dur" ]] || die "Unable to probe duration for: $INPUT"

  local vf="setpts=PTS-STARTPTS"
  local af="asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0"

  case "$MODE" in
    in)
      vf+=",fade=t=in:st=0:d=${DURATION}:color=${FADE_COLOR}"
      af+=",afade=t=in:st=0:d=${DURATION}"
      ;;
    out)
      fade_out_st="$(awk -v dur="$clip_dur" -v d="$DURATION" 'BEGIN {s=dur-d; if(s<0)s=0; printf("%.6f", s)}')"
      vf+=",fade=t=out:st=${fade_out_st}:d=${DURATION}:color=${FADE_COLOR}"
      af+=",afade=t=out:st=${fade_out_st}:d=${DURATION}"
      ;;
    inout)
      fade_out_st="$(awk -v dur="$clip_dur" -v d="$OUT_DURATION" 'BEGIN {s=dur-d; if(s<0)s=0; printf("%.6f", s)}')"
      vf+=",fade=t=in:st=0:d=${IN_DURATION}:color=${IN_COLOR}"
      vf+=",fade=t=out:st=${fade_out_st}:d=${OUT_DURATION}:color=${OUT_COLOR}"
      af+=",afade=t=in:st=0:d=${IN_DURATION}"
      af+=",afade=t=out:st=${fade_out_st}:d=${OUT_DURATION}"
      ;;
  esac

  if [[ "$NORMALIZE" == "true" ]]; then
    af+=",acompressor=threshold=-20dB:ratio=3:attack=5:release=50:makeup=2"
    af+=",loudnorm=I=-14:TP=-1.5:LRA=11"
  fi

  vf+=",fps=${FPS}"

  printf '%s\n%s\n' "$vf" "$af"
}

# ----------------------------
# Main
# ----------------------------
main() {
  parse_args "$@"
  validate_inputs
  need_cmd "$FFMPEG_BIN"
  need_cmd "$FFPROBE_BIN"

  local vf af
  vf="$(build_filters | sed -n '1p')"
  af="$(build_filters | sed -n '2p')"

  log "input    : $INPUT"
  log "output   : $OUTPUT"
  log "mode     : $MODE"
  log "duration : $DURATION"
  log "fps      : $FPS"
  log "dry-run  : $DRY_RUN"

  if [[ "$DRY_RUN" == "true" ]]; then
    log "vf: $vf"
    log "af: $af"
    exit 0
  fi

  if file_has_audio "$INPUT"; then
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -i "$INPUT" \
      -filter_complex "[0:v]${vf}[v];[0:a]${af}[a]" \
      -map "[v]" -map "[a]" \
      -c:v "$VCODEC" -crf "$VCRF" -preset "$VPRESET" -pix_fmt "$PIX_FMT" \
      -colorspace bt709 -color_trc bt709 -color_primaries bt709 \
      -c:a "$ACODEC" -b:a "$ABITRATE" -ar "$ARATE" \
      -movflags +faststart \
      -f mp4 \
      "$OUTPUT" || exit 1
  else
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -i "$INPUT" \
      -f lavfi -i "anullsrc=channel_layout=stereo:sample_rate=${ARATE}" \
      -filter_complex "[0:v]${vf}[v];[1:a]${af}[a]" \
      -map "[v]" -map "[a]" \
      -c:v "$VCODEC" -crf "$VCRF" -preset "$VPRESET" -pix_fmt "$PIX_FMT" \
      -colorspace bt709 -color_trc bt709 -color_primaries bt709 \
      -c:a "$ACODEC" -b:a "$ABITRATE" -ar "$ARATE" \
      -movflags +faststart \
      -f mp4 \
      "$OUTPUT" || exit 1
  fi

  log "OK: wrote $OUTPUT"
}

main "$@"