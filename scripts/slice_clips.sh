#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# slice_clips.sh
# ============================================================
# Slice clip segments from a source video using ffmpeg.
#
# USAGE:
#   slice_clips.sh [--dry-run] [--overwrite] [--clips FILE] <source_video>
#
# INPUT (NDJSON):
#   One JSON object per line, required keys:
#     clip_id  (string)
#     start    (HH:MM:SS)
#     end      (HH:MM:SS)
#   Optional:
#     summary  (string)
#
# NDJSON auto-discovery:
#   If --clips is NOT provided, we:
#     1) compute the stamp from the source video creation time (YYYY-MM-DD HHH)
#     2) search in the source video's directory for:
#          "YYYY-MM-DD HHH*.ndjson"
#     3) require exactly one match, else error
#
# OUTPUT DIRECTORY:
#   Clips are written into the SAME DIRECTORY as the input video:
#     <input_dir>/
#
# OUTPUT FILE NAMES:
#   "YYYY-MM-DD HHH {clip_id} <filename_hint>.mp4"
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
# ============================================================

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
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    [[ "${line:0:1}" == "#" ]] && continue
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue

    local key="${line%%=*}"
    local val="${line#*=}"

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

usage() {
  cat <<'EOF'
Usage:
  slice_clips.sh [--dry-run] [--overwrite] [--clips FILE] <source_video>

Flags:
  --dry-run
    Print ffmpeg commands but do not execute them.
    Env alternative: SLICE_CLIPS_DRY_RUN=1

  --overwrite
    Re-create output clips even if the output file already exists.
    Env alternative: SLICE_CLIPS_OVERWRITE=1

  --clips FILE
    Explicit NDJSON file to use (disables auto-discovery).

NDJSON auto-discovery (default):
  If --clips is omitted, the script:
    - computes the source stamp (YYYY-MM-DD HHH) from creation time
    - finds exactly one matching file in the same dir:
        "YYYY-MM-DD HHH*.ndjson"

Output filenames:
  "YYYY-MM-DD HHH {clip_id} <source_video_filename_without_ext>.mp4"
EOF
}

need_cmd() { command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"; }

normalize_bool() {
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

sanitize_filename_keep_spaces() {
  local s="$1"
  s="${s//\//-}"
  s="$(printf '%s' "$s" | tr -cd '[:alnum:] _.-')"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  [[ -n "$s" ]] || s="clip"
  printf '%s' "$s"
}

basename_no_ext() {
  local p="$1"
  local b
  b="$(basename -- "$p")"
  printf '%s' "${b%.*}"
}

resolve_stampper() {
  local script_dir stampper
  script_dir="$(
    CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
  )"

  stampper="$script_dir/file-created-stamp.sh"
  if [[ -x "$stampper" ]]; then
    printf '%s\n' "$stampper"
    return 0
  fi

  if command -v file-created-stamp.sh >/dev/null 2>&1; then
    command -v file-created-stamp.sh
    return 0
  fi

  return 1
}

# Find exactly one "${stamp}*.ndjson" in $dir
auto_find_ndjson_for_stamp() {
  local dir=$1
  local stamp=$2

  local matches=()
  while IFS= read -r -d '' f; do
    matches+=("$f")
  done < <(
    find "$dir" -maxdepth 1 -type f -name "${stamp}*.ndjson" -print0
  )

  if ((${#matches[@]} == 1)); then
    printf '%s\n' "${matches[0]}"
    return 0
  fi

  if ((${#matches[@]} == 0)); then
    die "No NDJSON found matching '${stamp}*.ndjson' in: $dir (use --clips FILE to specify explicitly)"
  fi

  warn "Multiple NDJSON files match '${stamp}*.ndjson' in: $dir"
  for m in "${matches[@]}"; do
    warn "  - $(basename -- "$m")"
  done
  die "Ambiguous NDJSON selection (use --clips FILE to choose one)"
}

# ----------------------------
# Header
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
EXPLICIT_CLIPS=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) CLI_DRY_RUN=true; shift ;;
    --overwrite) CLI_OVERWRITE=true; shift ;;
    --clips)
      shift
      [[ $# -gt 0 ]] || die "--clips requires a value"
      EXPLICIT_CLIPS="$1"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    --) shift; break ;;
    -*) usage; die "Unknown flag: $1" ;;
    *) break ;;
  esac
done

# Positional: now only <source_video> is required
if [[ $# -ne 1 ]]; then
  usage
  exit 2
fi

SOURCE_VIDEO="$1"
ok "Source video: $SOURCE_VIDEO"

# ============================================================
# 2/6 Resolve modes (dry-run + overwrite)
# ============================================================
step "2/6 Resolve modes"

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

need_cmd find
ok "Found dependency: find"

[[ -f "$SOURCE_VIDEO" ]] || die "Source video not found: $SOURCE_VIDEO"
ok "Source video exists"

STAMPPER="$(resolve_stampper)" || die "Missing helper: file-created-stamp.sh (expected next to this script or in PATH)"
ok "Stamp helper: $STAMPPER"

INPUT_DIR="$(
  CDPATH= cd -- "$(dirname -- "$SOURCE_VIDEO")" && pwd
)"
ok "Input dir: $INPUT_DIR"

STAMP="$("$STAMPPER" "$SOURCE_VIDEO")"
ok "Input stamp (creation time): $STAMP"

# Determine NDJSON path
if [[ -n "$EXPLICIT_CLIPS" ]]; then
  NDJSON_PATH="$EXPLICIT_CLIPS"
  ok "Clips NDJSON (explicit): $NDJSON_PATH"
else
  NDJSON_PATH="$(auto_find_ndjson_for_stamp "$INPUT_DIR" "$STAMP")"
  ok "Clips NDJSON (auto): $NDJSON_PATH"
fi

[[ -f "$NDJSON_PATH" ]] || die "NDJSON file not found: $NDJSON_PATH"
ok "NDJSON file exists"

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

while IFS= read -r clip_json || [[ -n "$clip_json" ]]; do
  line_no=$((line_no + 1))

  if [[ -z "${clip_json//[[:space:]]/}" ]]; then
    continue
  fi

  clip_id="$(jq -er '.clip_id' <<<"$clip_json")"
  start="$(jq -er '.start' <<<"$clip_json")"
  end="$(jq -er '.end' <<<"$clip_json")"
  summary="$(jq -r '.summary // ""' <<<"$clip_json")"

  processed=$((processed + 1))

  is_hhmmss "$start" || die "Line $line_no: invalid start '$start' (expected HH:MM:SS)"
  is_hhmmss "$end"   || die "Line $line_no: invalid end '$end' (expected HH:MM:SS)"

  safe_clip_id="$(sanitize_filename_keep_spaces "$clip_id")"

  out_name="${STAMP} {${safe_clip_id}} ${SAFE_SRC_BASE}.mp4"
  out_file="$(join_path "$INPUT_DIR" "$out_name")"

  if [[ -e "$out_file" && "$OVERWRITE" != "true" ]]; then
    warn "Clip ${processed}/${total}: output exists, skipping: $out_file"
    skipped=$((skipped + 1))
    continue
  fi

  log "Clip ${processed}/${total} → $out_file"
  [[ -n "$summary" ]] && log "  summary: (present)"
  log "  slice: $start → $end"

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
ok "Output dir        : $INPUT_DIR"
ok "Log file          : $LOG_FILE"

if [[ "$failed" -gt 0 ]]; then
  die "One or more clips failed to render (failed=$failed). See log: $LOG_FILE"
fi

step "6/6 DONE"
log "All done."
