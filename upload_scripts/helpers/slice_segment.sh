#!/usr/bin/env bash
#
# slice_segment.sh
#
# Purpose:
#   Slice a segment from a media file using an absolute start/end time,
#   with optional buffers that extend the segment earlier/later.
#
# Required behavior:
#   - start-buffer extends earlier (start = start - buffer), clamped at 0
#   - end-buffer extends later (end = end + buffer), clamped at file duration
#   - never produces negative start or end past duration
#   - errors if the final effective range is empty/invalid
#   - works with paths containing spaces
#
# Notes:
#   - Intentionally NOT using: set -e / set -u / pipefail
#   - No IFS= usage
#   - Default is "accurate seek" (places -ss/-to after -i). This is slower but reliable.
#     You can opt into faster seeking with --fast-seek.
#   - Enforces CFR via fps filter (NOT -r).
#   - Resets timestamps (PTS-STARTPTS) for stable downstream processing.
#   - Ensures output always has an audio stream (silent if input has none).
#
# Exit Codes:
#   0  Success
#   1  Failure / invalid arguments
#
# Usage:
#   slice_segment.sh --input in.mp4 --output out.mp4 --start 00:10:00 --end 00:10:30
#   slice_segment.sh --input in.mp4 --output out.mp4 --start 00:10:00 --end 00:10:30 --start-buffer 2 --end-buffer 3
#   slice_segment.sh --dry-run ...
#

# ============================================================
# Defaults / globals
# ============================================================

FFMPEG_BIN="${SLICE_CLIPS_FFMPEG:-ffmpeg}"
FFPROBE_BIN="${SLICE_CLIPS_FFPROBE:-ffprobe}"

INPUT=""
OUTPUT=""
START_HHMMSS=""
END_HHMMSS=""
START_BUFFER="0"
END_BUFFER="0"
FPS="25"
DRY_RUN=false
FAST_SEEK=false
STREAM_COPY=false

PIX_FMT="yuv420p"
VCODEC="libx264"
VCRF="18"
VPRESET="slow"
ACODEC="aac"
ABITRATE="384k"
ARATE="48000"

# ============================================================
# Logging + utils
# ============================================================

ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
die() { printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2; exit 1; }

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

usage() {
  cat <<'EOF'
slice_segment.sh --input IN --output OUT --start HH:MM:SS --end HH:MM:SS [options]

Required:
  --input IN
  --output OUT
  --start HH:MM:SS
  --end   HH:MM:SS

Options:
  --start-buffer SECONDS   (default 0)  subtract from start, clamp to 0
  --end-buffer SECONDS     (default 0)  add to end, clamp to duration
  --fps FPS                (default 25)

  --fast-seek              place -ss/-to before -i (faster, potentially less accurate)
  --dry-run                print computed times + command, do not execute

  --ffmpeg PATH            override ffmpeg (or env SLICE_CLIPS_FFMPEG)
  --ffprobe PATH           override ffprobe (or env SLICE_CLIPS_FFPROBE)

  --pix-fmt yuv420p        (default yuv420p)
  --vcodec libx264         (default libx264)
  --acodec aac             (default aac)
  --ab 192k                (default 192k)
  --ar 48000               (default 48000)
EOF
}

is_hhmmss() {
  [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]
}

is_number() {
  # int or decimal (e.g. 1, 1.5, 0.25)
  [[ "$1" =~ ^[0-9]+([.][0-9]+)?$ ]]
}

hhmmss_to_seconds() {
  # No IFS= usage.
  local t="$1"
  local hh rest mm ss
  hh="${t%%:*}"
  rest="${t#*:}"
  mm="${rest%%:*}"
  ss="${rest#*:}"
  echo $((10#$hh * 3600 + 10#$mm * 60 + 10#$ss))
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

clamp_range() {
  # Args: start_sec end_sec duration_sec
  # Prints: effective_start effective_end
  local s="$1"
  local e="$2"
  local dur="$3"

  # clamp start to [0, dur]
  s="$(awk -v x="$s" -v d="$dur" 'BEGIN { if(x<0) x=0; if(x>d) x=d; printf("%.6f", x) }')"
  # clamp end to [0, dur]
  e="$(awk -v x="$e" -v d="$dur" 'BEGIN { if(x<0) x=0; if(x>d) x=d; printf("%.6f", x) }')"

  printf '%s\n%s\n' "$s" "$e"
}

# ============================================================
# Arg parsing
# ============================================================

parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
      --input)        shift; INPUT="$1"; shift ;;
      --output)       shift; OUTPUT="$1"; shift ;;
      --start)        shift; START_HHMMSS="$1"; shift ;;
      --end)          shift; END_HHMMSS="$1"; shift ;;
      --start-buffer) shift; START_BUFFER="$1"; shift ;;
      --end-buffer)   shift; END_BUFFER="$1"; shift ;;
      --fps)          shift; FPS="$1"; shift ;;

      --fast-seek)    FAST_SEEK=true; shift ;;
      --copy)         STREAM_COPY=true; shift ;;
      --dry-run)      DRY_RUN=true; shift ;;

      --ffmpeg)       shift; FFMPEG_BIN="$1"; shift ;;
      --ffprobe)      shift; FFPROBE_BIN="$1"; shift ;;
      --pix-fmt)      shift; PIX_FMT="$1"; shift ;;
      --vcodec)       shift; VCODEC="$1"; shift ;;
      --acodec)       shift; ACODEC="$1"; shift ;;
      --ab)           shift; ABITRATE="$1"; shift ;;
      --ar)           shift; ARATE="$1"; shift ;;

      -h|--help) usage; exit 0 ;;
      *) usage; die "Unknown arg: $1" ;;
    esac
  done
}

validate_inputs() {
  [[ -n "$INPUT" && -n "$OUTPUT" && -n "$START_HHMMSS" && -n "$END_HHMMSS" ]] || {
    usage
    die "Missing required args"
  }

  [[ -f "$INPUT" ]] || die "Input not found: $INPUT"
  is_hhmmss "$START_HHMMSS" || die "Invalid --start '$START_HHMMSS' (expected HH:MM:SS)"
  is_hhmmss "$END_HHMMSS" || die "Invalid --end '$END_HHMMSS' (expected HH:MM:SS)"
  is_number "$START_BUFFER" || die "Invalid --start-buffer '$START_BUFFER' (expected number)"
  is_number "$END_BUFFER" || die "Invalid --end-buffer '$END_BUFFER' (expected number)"
  [[ "$FPS" =~ ^[0-9]+$ ]] || die "Invalid --fps '$FPS' (expected integer)"

  local start_s end_s
  start_s="$(hhmmss_to_seconds "$START_HHMMSS")"
  end_s="$(hhmmss_to_seconds "$END_HHMMSS")"
  if (( end_s <= start_s )); then
    die "Invalid logical range: end must be > start (start=$START_HHMMSS end=$END_HHMMSS)"
  fi
}

# ============================================================
# Main logic
# ============================================================

main() {
  parse_args "$@"
  validate_inputs
  need_cmd "$FFMPEG_BIN"
  need_cmd "$FFPROBE_BIN"

  local dur
  dur="$(probe_duration_seconds "$INPUT")"
  [[ -n "$dur" ]] || die "Unable to probe duration for input: $INPUT"

  local start_s end_s
  start_s="$(hhmmss_to_seconds "$START_HHMMSS")"
  end_s="$(hhmmss_to_seconds "$END_HHMMSS")"

  # Apply buffers (start-buffer subtracts, end-buffer adds)
  local raw_start raw_end
  raw_start="$(awk -v s="$start_s" -v b="$START_BUFFER" 'BEGIN { printf("%.6f", s - b) }')"
  raw_end="$(awk -v e="$end_s" -v b="$END_BUFFER" 'BEGIN { printf("%.6f", e + b) }')"

  local eff_start eff_end
  eff_start="$(clamp_range "$raw_start" "$raw_end" "$dur" | sed -n '1p')"
  eff_end="$(clamp_range "$raw_start" "$raw_end" "$dur" | sed -n '2p')"

  # Ensure effective range is valid
  local ok_range
  ok_range="$(awk -v s="$eff_start" -v e="$eff_end" 'BEGIN { if(e > s) print "yes"; else print "no" }')"
  [[ "$ok_range" == "yes" ]] || die "Invalid effective range after clamping: start=${eff_start}s end=${eff_end}s (duration=${dur}s)"

  log "input         : $INPUT"
  log "output        : $OUTPUT"
  log "duration      : ${dur}s"
  log "start/end     : $START_HHMMSS -> $END_HHMMSS"
  log "buffers       : start-buffer=${START_BUFFER}s end-buffer=${END_BUFFER}s"
  log "effective     : start=${eff_start}s end=${eff_end}s"
  log "fps           : $FPS"
  log "fast-seek     : $FAST_SEEK"
  log "dry-run       : $DRY_RUN"

  if [[ "$DRY_RUN" == "true" ]]; then
    exit 0
  fi

  if [[ "$STREAM_COPY" == "true" ]]; then
    "$FFMPEG_BIN" -y -hide_banner -nostdin \
      -ss "$eff_start" -to "$eff_end" \
      -i "$INPUT" \
      -c copy -avoid_negative_ts make_zero \
      -f mp4 \
      "$OUTPUT" || exit 1
  elif file_has_audio "$INPUT"; then
    local vf="setpts=PTS-STARTPTS,fps=${FPS}"
    local af="asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0"
    if [[ "$FAST_SEEK" == "true" ]]; then
      "$FFMPEG_BIN" -y -hide_banner -nostdin \
        -ss "$eff_start" -to "$eff_end" \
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
        -ss "$eff_start" -to "$eff_end" \
        -filter_complex "[0:v]${vf}[v];[0:a]${af}[a]" \
        -map "[v]" -map "[a]" \
        -c:v "$VCODEC" -crf "$VCRF" -preset "$VPRESET" -pix_fmt "$PIX_FMT" \
        -colorspace bt709 -color_trc bt709 -color_primaries bt709 \
        -c:a "$ACODEC" -b:a "$ABITRATE" -ar "$ARATE" \
        -movflags +faststart \
        -f mp4 \
        "$OUTPUT" || exit 1
    fi
  else
    local vf="setpts=PTS-STARTPTS,fps=${FPS}"
    local af="asetpts=PTS-STARTPTS,aresample=async=1:first_pts=0"
    if [[ "$FAST_SEEK" == "true" ]]; then
      "$FFMPEG_BIN" -y -hide_banner -nostdin \
        -ss "$eff_start" -to "$eff_end" \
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
    else
      "$FFMPEG_BIN" -y -hide_banner -nostdin \
        -i "$INPUT" \
        -ss "$eff_start" -to "$eff_end" \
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
  fi

  log "OK: wrote $OUTPUT"
}

main "$@"