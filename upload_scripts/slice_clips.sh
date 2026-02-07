#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# slice_clips.sh
# ============================================================
# Slice clip segments from a source video using ffmpeg.
#
# USAGE (new, more ergonomic):
#   A) Stamp-first (recommended for your workflow):
#        slice_clips.sh [--dry-run] [--overwrite] [--source-dir DIR] --stamp "YYYY-MM-DD HHH" [--clips FILE]
#
#      - Finds the *raw* source video for the stamp in --source-dir (or cwd if omitted)
#      - Finds the NDJSON for the stamp in --source-dir (unless --clips is provided)
#
#   B) Video-first:
#        slice_clips.sh [--dry-run] [--overwrite] [--source-dir DIR] [--clips FILE] <source_video>
#
#      - Determines stamp in this order:
#          1) --stamp (if provided)
#          2) parse from filename prefix "YYYY-MM-DD HHH" (if present)
#          3) file creation time via file-created-stamp.sh (fallback)
#      - NDJSON discovery uses --source-dir if provided, else the source video's directory
#
# INPUT (NDJSON):
#   One JSON object per line, required keys:
#     clip_id  (string)
#     start    (HH:MM:SS)
#     end      (HH:MM:SS)
#   Optional:
#     summary  (string)
#
# OUTPUT DIRECTORY:
#   Clips are written into the SAME DIRECTORY as the source video.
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
  # Stamp-first (recommended):
  slice_clips.sh [--dry-run] [--overwrite] [--source-dir DIR] --stamp "YYYY-MM-DD HHH" [--clips FILE]

  # Video-first:
  slice_clips.sh [--dry-run] [--overwrite] [--source-dir DIR] [--clips FILE] [--stamp "YYYY-MM-DD HHH"] <source_video>

Flags:
  --dry-run
    Print ffmpeg commands but do not execute them.
    Env alternative: SLICE_CLIPS_DRY_RUN=1

  --overwrite
    Re-create output clips even if the output file already exists.
    Env alternative: SLICE_CLIPS_OVERWRITE=1

  --source-dir DIR
    Directory used for discovery (raw source video + NDJSON).
    - In stamp-first mode: REQUIRED (unless you want to use current directory).
    - In video-first mode: overrides where we search for NDJSON (source video directory is still used for output).

  --stamp "YYYY-MM-DD HHH"
    Stamp to use for discovery + output filename prefix.

  --clips FILE
    Explicit NDJSON file to use (disables auto-discovery).

NDJSON auto-discovery:
  If --clips is omitted, we find exactly one matching file:
    "<STAMP>*.ndjson"
  in the discovery directory.

Source video auto-discovery (stamp-first mode):
  Finds exactly one raw mp4 matching:
    "<STAMP>*.mp4"
  EXCLUDING clip outputs that contain " {" in the filename.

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
stamp_is_valid() { [[ "$1" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]H[0-9]{2}$ ]]; }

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

# Extract "YYYY-MM-DD HHH" from filename prefix if present.
stamp_from_filename_prefix() {
  local p="$1"
  local b
  b="$(basename -- "$p")"
  if [[ "$b" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]H[0-9]{2}) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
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

# Find exactly one raw source mp4 matching "${stamp}*.mp4" excluding clip outputs containing " {"
auto_find_source_video_for_stamp() {
  local dir=$1
  local stamp=$2

  local matches=()
  while IFS= read -r -d '' f; do
    # Exclude clip outputs like: "STAMP {clip_01} ... .mp4"
    local base
    base="$(basename -- "$f")"
    if [[ "$base" == *" {"* ]]; then
      continue
    fi
    matches+=("$f")
  done < <(
    find "$dir" -maxdepth 1 -type f -name "${stamp}*.mp4" -print0
  )

  if ((${#matches[@]} == 1)); then
    printf '%s\n' "${matches[0]}"
    return 0
  fi

  if ((${#matches[@]} == 0)); then
    die "No source video found matching '${stamp}*.mp4' in: $dir"
  fi

  warn "Multiple possible source videos match '${stamp}*.mp4' in: $dir"
  for m in "${matches[@]}"; do
    warn "  - $(basename -- "$m")"
  done
  die "Ambiguous source video selection (rename files or pass the source_video path explicitly)"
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
# 1/7 Parse arguments
# ============================================================
step "1/7 Parse arguments"

CLI_DRY_RUN=false
CLI_OVERWRITE=false
EXPLICIT_CLIPS=""
EXPLICIT_STAMP=""
SOURCE_DIR=""
SOURCE_VIDEO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run) CLI_DRY_RUN=true; shift ;;
    --overwrite) CLI_OVERWRITE=true; shift ;;

    --source-dir)
      shift
      [[ $# -gt 0 ]] || die "--source-dir requires a value"
      SOURCE_DIR="$1"
      shift
      ;;

    --stamp)
      shift
      [[ $# -gt 0 ]] || die "--stamp requires a value"
      EXPLICIT_STAMP="$1"
      shift
      ;;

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

# Remaining positional args (0 or 1 supported)
if [[ $# -gt 1 ]]; then
  usage
  exit 2
fi
if [[ $# -eq 1 ]]; then
  SOURCE_VIDEO="$1"
fi

# Validate stamp if provided
if [[ -n "$EXPLICIT_STAMP" ]]; then
  stamp_is_valid "$EXPLICIT_STAMP" || die "Invalid --stamp '$EXPLICIT_STAMP' (expected: YYYY-MM-DD HHH)"
fi

# ============================================================
# 2/7 Resolve modes (dry-run + overwrite)
# ============================================================
step "2/7 Resolve modes"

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
# 3/7 Pre-flight checks
# ============================================================
step "3/7 Pre-flight checks"

need_cmd jq
ok "Found dependency: jq"

need_cmd ffmpeg
ok "Found dependency: ffmpeg (required)"

need_cmd find
ok "Found dependency: find"

# Determine discovery directory
DISCOVERY_DIR=""
if [[ -n "$SOURCE_DIR" ]]; then
  [[ -d "$SOURCE_DIR" ]] || die "--source-dir does not exist: $SOURCE_DIR"
  DISCOVERY_DIR="$(
    CDPATH= cd -- "$SOURCE_DIR" && pwd
  )"
else
  DISCOVERY_DIR="$PWD"
fi
ok "Discovery dir: $DISCOVERY_DIR"

# Resolve source video:
# - If positional <source_video> provided: use it
# - Else: require --stamp and auto-discover the raw mp4 in discovery dir
if [[ -n "$SOURCE_VIDEO" ]]; then
  [[ -f "$SOURCE_VIDEO" ]] || die "Source video not found: $SOURCE_VIDEO"
  ok "Source video (explicit): $SOURCE_VIDEO"
else
  [[ -n "$EXPLICIT_STAMP" ]] || die "Missing source video. Provide <source_video> OR use --stamp \"YYYY-MM-DD HHH\" (stamp-first mode)."
  SOURCE_VIDEO="$(auto_find_source_video_for_stamp "$DISCOVERY_DIR" "$EXPLICIT_STAMP")"
  ok "Source video (auto): $SOURCE_VIDEO"
fi

# Output directory is always the source video's directory
INPUT_DIR="$(
  CDPATH= cd -- "$(dirname -- "$SOURCE_VIDEO")" && pwd
)"
ok "Output dir (source video dir): $INPUT_DIR"

# Resolve stamp:
# precedence:
#   1) --stamp
#   2) filename prefix
#   3) creation time stampper
STAMP=""
if [[ -n "$EXPLICIT_STAMP" ]]; then
  STAMP="$EXPLICIT_STAMP"
  ok "Stamp set via --stamp: $STAMP"
else
  if STAMP="$(stamp_from_filename_prefix "$SOURCE_VIDEO")"; then
    ok "Stamp parsed from filename: $STAMP"
  else
    STAMPPER="$(resolve_stampper)" || die "Missing helper: file-created-stamp.sh (expected next to this script or in PATH)"
    ok "Stamp helper: $STAMPPER"
    STAMP="$("$STAMPPER" "$SOURCE_VIDEO")"
    ok "Stamp from creation time: $STAMP"
  fi
fi

# Determine NDJSON path:
# - If --clips: use it
# - Else: search "<STAMP>*.ndjson" in discovery directory (NOT necessarily input_dir)
if [[ -n "$EXPLICIT_CLIPS" ]]; then
  NDJSON_PATH="$EXPLICIT_CLIPS"
  ok "Clips NDJSON (explicit): $NDJSON_PATH"
else
  NDJSON_PATH="$(auto_find_ndjson_for_stamp "$DISCOVERY_DIR" "$STAMP")"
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
# 4/7 Slice clips
# ============================================================
step "4/7 Slice clips"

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
# 5/7 Summary
# ============================================================
step "5/7 Summary"

ok "NDJSON lines read : $line_no"
ok "Clips processed   : $processed"
ok "Succeeded         : $succeeded"
ok "Skipped           : $skipped"
ok "Failed            : $failed"
ok "Dry-run           : $DRY_RUN"
ok "Overwrite         : $OVERWRITE"
ok "Stamp             : $STAMP"
ok "Discovery dir     : $DISCOVERY_DIR"
ok "Output dir        : $INPUT_DIR"
ok "Log file          : $LOG_FILE"

if [[ "$failed" -gt 0 ]]; then
  die "One or more clips failed to render (failed=$failed). See log: $LOG_FILE"
fi

step "6/7 DONE"
log "All done."
