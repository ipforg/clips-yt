#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# slice_clips.sh
# ============================================================
# Slice clip segments from a source video using ffmpeg.
#
# USAGE:
#   slice_clips.sh [--dry-run] [--overwrite] <clips.ndjson> <source_video>
#
# INPUT (NDJSON):
#   One JSON object per line, required keys:
#     clip_id  (string)
#     start    (HH:MM:SS)
#     end      (HH:MM:SS)
#   Optional:
#     summary  (string)
#
# OUTPUT DIRECTORY (AUTO):
#   A folder is created next to <clips.ndjson>:
#     <clips_dir>/<clips_basename_without_ext>/
#
#   Example:
#     clips file:   /path/to/2026-01-14 session.ndjson
#     outputs:      /path/to/2026-01-14 session/...
#
# OUTPUT FILE NAMES:
#   Each clip is named:
#     "<clip_id> <source_video_basename>.mp4"
#   Example:
#     clip_01 2026-01-12 good intro.mp4
#
# Dry-run precedence:
#   1) SLICE_CLIPS_DRY_RUN env var (or loaded from .env)
#   2) --dry-run flag
#   3) default: execute ffmpeg
#
# Overwrite precedence:
#   1) SLICE_CLIPS_OVERWRITE env var (or loaded from .env)
#   2) --overwrite flag
#   3) default: skip if output exists
#
# Logging:
#   All output (including ffmpeg output) is written to:
#     - console
#     - a log file (default: slice_clips.log)
# ============================================================

# ----------------------------
# Configuration
# ----------------------------
TARGET_FPS=25

# ----------------------------
# Minimal .env loader (must run BEFORE logging redirection)
# ----------------------------
load_dotenv_if_present() {
  local script_dir env_file
  script_dir="$(
    CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
  )"
  env_file="$script_dir/.env"
  [[ -f "$env_file" ]] || return 0

  while IFS= read -r line || [[ -n "$line" ]]; do
    # trim
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    [[ "${line:0:1}" == "#" ]] && continue
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue

    local key="${line%%=*}"
    local val="${line#*=}"

    # strip optional quotes
    val="${val%\"}"; val="${val#\"}"
    val="${val%\'}"; val="${val#\'}"

    export "$key=$val"
  done < "$env_file"
}

load_dotenv_if_present

# ----------------------------
# Global logging redirection (ALL output → console + log)
# ----------------------------
LOG_FILE="${SLICE_CLIPS_LOG_FILE:-slice_clips.log}"
exec > >(tee -a "$LOG_FILE") 2>&1

# ----------------------------
# Logging helpers
# ----------------------------
ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*"; }
step() { printf '\n[%s] %s\n' "$(ts)" "$*"; }
ok() { printf '[%s] OK: %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*"; }
die() { printf '[%s] ERR: %s\n' "$(ts)" "$*"; exit 1; }

on_err() {
  local code=$?
  local line=$1
  printf '\n[%s] ERR: Unexpected failure (exit %s) at line %s\n' "$(ts)" "$code" "$line"
  printf '[%s] ERR: Log file: %s\n' "$(ts)" "$LOG_FILE"
  exit "$code"
}
trap 'on_err $LINENO' ERR

# ----------------------------
# Usage
# ----------------------------
usage() {
  cat <<'EOF'
Usage:
  slice_clips.sh [--dry-run] [--overwrite] <clips.ndjson> <source_video>

Flags:
  --dry-run
    Print ffmpeg commands but do not execute them.
    Env alternative: SLICE_CLIPS_DRY_RUN=1

  --overwrite
    Re-create output clips even if the output file already exists.
    Env alternative: SLICE_CLIPS_OVERWRITE=1

Environment:
  SLICE_CLIPS_DRY_RUN
    Accepted: 1|true|yes|on / 0|false|no|off

  SLICE_CLIPS_OVERWRITE
    Accepted: 1|true|yes|on / 0|false|no|off

  SLICE_CLIPS_LOG_FILE
    Log file path. Default: slice_clips.log

Optional .env:
  A ".env" file next to this script is loaded automatically.

Output directory:
  Created next to the NDJSON file, named after the NDJSON (without .ndjson).

Output filenames:
  "<clip_id> <source_video_basename>.mp4"
  e.g. "clip_01 2026-01-12 good intro.mp4"

Examples:
  slice_clips.sh clips.ndjson source.mp4
  slice_clips.sh --dry-run clips.ndjson source.mp4
  slice_clips.sh --overwrite clips.ndjson source.mp4
  SLICE_CLIPS_DRY_RUN=1 SLICE_CLIPS_OVERWRITE=1 slice_clips.sh clips.ndjson source.mp4
EOF
}

# ----------------------------
# Dependencies
# ----------------------------
need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

# ----------------------------
# Helpers
# ----------------------------
normalize_bool() {
  # Portable lowercasing (macOS bash 3.2 compatible)
  local val
  val="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$val" in
    1|true|yes|on)  echo "true" ;;
    0|false|no|off) echo "false" ;;
    *) die "Invalid boolean value: '$1' (expected 1/0/true/false/yes/no/on/off)" ;;
  esac
}

is_hhmmss() { [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; }

join_path() {
  local dir="$1"
  local file="$2"
  dir="${dir%/}"
  printf '%s/%s' "$dir" "$file"
}

# Sanitise for filenames but KEEP SPACES (so you get: "clip_01 2026-01-12 good intro.mp4")
sanitize_filename_keep_spaces() {
  local s="$1"
  # Replace path separators to avoid nesting/escape issues
  s="${s//\//-}"
  # Keep: letters/numbers/space/underscore/dot/dash
  s="$(printf '%s' "$s" | tr -cd '[:alnum:] _.-')"
  # Trim leading/trailing spaces
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  [[ -n "$s" ]] || s="clip"
  printf '%s' "$s"
}

basename_no_ext() {
  local p="$1"
  local b
  b="$(basename -- "$p")"
  # Remove final extension (".ndjson", ".mp4", etc.)
  printf '%s' "${b%.*}"
}

# ----------------------------
# Script header
# ----------------------------
log "============================================================"
log "slice_clips.sh started"
log "log file   : $LOG_FILE"
log "target fps : $TARGET_FPS"
log "============================================================"

# ============================================================
# 1/6 Parse arguments
# ============================================================
step "1/6 Parse arguments"

CLI_DRY_RUN=false
CLI_OVERWRITE=false

# Flags can be provided in any order before positional args
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) CLI_DRY_RUN=true; shift ;;
    --overwrite) CLI_OVERWRITE=true; shift ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) usage; die "Unknown flag: $1" ;;
    *) break ;;
  esac
done

if [[ $# -ne 2 ]]; then
  usage
  exit 2
fi

NDJSON_PATH="$1"
SOURCE_VIDEO="$2"

ok "Clips NDJSON: $NDJSON_PATH"
ok "Source video: $SOURCE_VIDEO"

# ============================================================
# 2/6 Resolve modes (dry-run + overwrite)
# ============================================================
step "2/6 Resolve modes"

# Dry-run
if [[ -n "${SLICE_CLIPS_DRY_RUN:-}" ]]; then
  DRY_RUN="$(normalize_bool "$SLICE_CLIPS_DRY_RUN")"
  ok "Dry-run set via environment: SLICE_CLIPS_DRY_RUN=$SLICE_CLIPS_DRY_RUN"
elif [[ "$CLI_DRY_RUN" == "true" ]]; then
  DRY_RUN=true
  ok "Dry-run set via CLI flag --dry-run"
else
  DRY_RUN=false
  ok "Dry-run not enabled (ffmpeg will execute)"
fi

# Overwrite
if [[ -n "${SLICE_CLIPS_OVERWRITE:-}" ]]; then
  OVERWRITE="$(normalize_bool "$SLICE_CLIPS_OVERWRITE")"
  ok "Overwrite set via environment: SLICE_CLIPS_OVERWRITE=$SLICE_CLIPS_OVERWRITE"
elif [[ "$CLI_OVERWRITE" == "true" ]]; then
  OVERWRITE=true
  ok "Overwrite set via CLI flag --overwrite"
else
  OVERWRITE=false
  ok "Overwrite not enabled (existing outputs will be skipped)"
fi

# ============================================================
# 3/6 Pre-flight checks
# ============================================================
step "3/6 Pre-flight checks"

need_cmd jq
ok "Found dependency: jq"

need_cmd ffmpeg
ok "Found dependency: ffmpeg (required)"

[[ -f "$NDJSON_PATH" ]] || die "NDJSON file not found: $NDJSON_PATH"
ok "NDJSON file exists"

[[ -f "$SOURCE_VIDEO" ]] || die "Source video not found: $SOURCE_VIDEO"
ok "Source video exists"

# Resolve output directory:
# - same directory as NDJSON
# - directory name = NDJSON filename without extension
NDJSON_DIR="$(
  CDPATH= cd -- "$(dirname -- "$NDJSON_PATH")" && pwd
)"
NDJSON_BASE_NO_EXT="$(basename_no_ext "$NDJSON_PATH")"
OUT_DIR="$(join_path "$NDJSON_DIR" "$NDJSON_BASE_NO_EXT")"

mkdir -p -- "$OUT_DIR"
ok "Output directory ready: $OUT_DIR"

# Prepare output filename base (source video base without extension)
SRC_BASE_NO_EXT="$(basename_no_ext "$SOURCE_VIDEO")"
SAFE_SRC_BASE="$(sanitize_filename_keep_spaces "$SRC_BASE_NO_EXT")"

log "Validating NDJSON objects (clip_id/start/end per line)..."
jq -e '
  (type == "object")
  and (.clip_id | type == "string")
  and (.start   | type == "string")
  and (.end     | type == "string")
' "$NDJSON_PATH" >/dev/null \
  || die "Input is not valid NDJSON with clip_id/start/end per line."
ok "NDJSON validated"

total="$(jq -nR '
  [inputs
    | select(length > 0)
    | fromjson
    | select(type=="object")
  ] | length
' "$NDJSON_PATH")"
ok "Clips to process: $total"

# ============================================================
# 4/6 Slice clips
# ============================================================
step "4/6 Slice clips"

line_no=0
processed=0
succeeded=0
skipped=0
failed=0

# IMPORTANT: `|| [[ -n "$clip_json" ]]` processes last line even without trailing newline.
while IFS= read -r clip_json || [[ -n "$clip_json" ]]; do
  line_no=$((line_no + 1))

  # Skip blank lines
  if [[ -z "${clip_json//[[:space:]]/}" ]]; then
    continue
  fi

  # Parse fields
  clip_id="$(jq -er '.clip_id' <<<"$clip_json")"
  start="$(jq -er '.start' <<<"$clip_json")"
  end="$(jq -er '.end' <<<"$clip_json")"
  summary="$(jq -r '.summary // ""' <<<"$clip_json")"

  processed=$((processed + 1))

  is_hhmmss "$start" || die "Line $line_no: invalid start '$start' (expected HH:MM:SS)"
  is_hhmmss "$end"   || die "Line $line_no: invalid end '$end' (expected HH:MM:SS)"

  safe_clip_id="$(sanitize_filename_keep_spaces "$clip_id")"

  # Output filename: "<clip_id> <source_basename>.mp4"
  out_name="${safe_clip_id} ${SAFE_SRC_BASE}.mp4"
  out_file="$(join_path "$OUT_DIR" "$out_name")"

  if [[ -e "$out_file" && "$OVERWRITE" != "true" ]]; then
    warn "Clip ${processed}/${total}: output exists, skipping: $out_file"
    skipped=$((skipped + 1))
    continue
  fi

  log "Clip ${processed}/${total} → $out_file"
  [[ -n "$summary" ]] && log "  summary: (present)"
  log "  slice: $start → $end"

  # Enforce FPS by re-encoding video. Audio is stream-copied.
  # -nostdin prevents ffmpeg from entering interactive mode.
  cmd=(
    ffmpeg -hide_banner -y -nostdin
    -ss "$start" -to "$end" -i "$SOURCE_VIDEO"
    -map 0:v:0 -map 0:a?
    -r "$TARGET_FPS"
    -c:v libx264
    -pix_fmt yuv420p
    -profile:v main
    -movflags +faststart
    -c:a copy
    "$out_file"
  )

  log "CMD: ${cmd[*]}"

  if [[ "$DRY_RUN" == "true" ]]; then
    ok "Dry-run: not executing ffmpeg"
    succeeded=$((succeeded + 1))
    continue
  fi

  if "${cmd[@]}"; then
    ok "Wrote: $out_file"
    succeeded=$((succeeded + 1))
  else
    warn "ffmpeg failed for: $out_file"
    failed=$((failed + 1))
  fi

done < "$NDJSON_PATH"

# ============================================================
# 5/6 Summary
# ============================================================
step "5/6 Summary"

ok "NDJSON lines read : $line_no"
ok "Clips processed   : $processed"
ok "Succeeded         : $succeeded"
ok "Skipped           : $skipped"
ok "Failed            : $failed"
ok "Dry-run           : $DRY_RUN"
ok "Overwrite         : $OVERWRITE"
ok "Output dir        : $OUT_DIR"
ok "Log file          : $LOG_FILE"

# If any failed, exit non-zero to make breakage obvious in CI/scripts
if [[ "$failed" -gt 0 ]]; then
  die "One or more clips failed to render (failed=$failed). See log: $LOG_FILE"
fi

# ============================================================
# 6/6 DONE
# ============================================================
step "6/6 DONE"
log "All done."
