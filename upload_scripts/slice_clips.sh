#!/usr/bin/env bash

# NOTE:
# - Intentionally NOT using: set -Eeuo pipefail
# - We still fail fast on normal command errors with `set -e`,
#   but we avoid -u and pipefail to keep behavior less “brittle”.

set -e

# Require bash (arrays + [[ ]] are used)
if [[ -z "${BASH_VERSION:-}" ]]; then
  echo "ERR: This script must be run with bash (not sh/zsh)." >&2
  exit 2
fi

# ============================================================
# slice_clips.sh
# ============================================================
# Orchestrator:
# - Discovers source video + NDJSON
# - Validates NDJSON
# - Computes slice inputs (hook/main bounds)
# - Delegates ALL actual ffmpeg slicing/transforming to:
#     ./slice_clip_render.sh
#
# Output filename:
#   "YYYY-MM-DD HHH {clip_id} VIDEO_TITLE_FROM_NDJSON.mp4"
#
# Hook behavior:
# - If hook_start/hook_end exist, we ALWAYS prepend the hook by delegating:
#     hook_start, hook_end, clip_start, clip_end
#   The helper decides how to render this (currently: concat hook + main).
# ============================================================

TARGET_FPS=25

# ----------------------------
# Minimal .env loader (always from THIS script directory)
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

    # strip simple surrounding quotes
    val="${val%\"}"
    val="${val#\"}"
    val="${val%\'}"
    val="${val#\'}"

    export "$key=$val"
  done <"$env_file"
}

load_dotenv_if_present

# ----------------------------
# Logging redirection (ALL output → console + log)
# ----------------------------
LOG_FILE="${SLICE_CLIPS_LOG_FILE:-slice_clips.log}"
exec > >(tee -a "$LOG_FILE") 2>&1

ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*"; }
step() { printf '\n[%s] %s\n' "$(ts)" "$*"; }
ok() { printf '[%s] OK: %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*"; }
die() {
  printf '[%s] ERR: %s\n' "$(ts)" "$*"
  exit 1
}

# Best-effort error banner (without ERR trap + set -E)
on_exit() {
  local code=$?
  if [[ $code -ne 0 ]]; then
    printf '\n[%s] ERR: Script exited with code %s\n' "$(ts)" "$code"
    printf '[%s] ERR: Log file: %s\n' "$(ts)" "$LOG_FILE"
  fi
}
trap on_exit EXIT

usage() {
  cat <<'EOF'
Usage:
  # Stamp-first (recommended):
  slice_clips.sh [--dry-run] [--overwrite] [--source-dir DIR] --stamp "YYYY-MM-DD HHH" [--clips FILE]

  # Video-first:
  slice_clips.sh [--dry-run] [--overwrite] [--source-dir DIR] [--clips FILE] [--stamp "YYYY-MM-DD HHH"] <source_video>

Flags:
  --dry-run
    Print operations but do not execute the helper’s ffmpeg work.
    Env alternative: SLICE_CLIPS_DRY_RUN=1

  --overwrite
    Re-create output clips even if the output file already exists.
    Env alternative: SLICE_CLIPS_OVERWRITE=1

  --source-dir DIR
    Directory used for discovery (raw source video + NDJSON).
    - In stamp-first mode: uses this directory to find "<STAMP>*.mp4" and "<STAMP>*.ndjson"
    - In video-first mode: overrides where we search for NDJSON

  --stamp "YYYY-MM-DD HHH"
    Stamp to use for discovery + output filename prefix.

  --clips FILE
    Explicit NDJSON file to use (disables auto-discovery).

NDJSON required fields (per line):
  id (string)
  clip_start (HH:MM:SS)
  clip_end (HH:MM:SS)
  hook_start (HH:MM:SS or null)
  hook_end (HH:MM:SS or null)
  video_title (string or null)
EOF
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

normalize_bool() {
  local val
  val="$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')"
  case "$val" in
  1 | true | yes | on) echo "true" ;;
  0 | false | no | off) echo "false" ;;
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

auto_find_ndjson_for_stamp() {
  local dir=$1
  local stamp=$2

  local matches=()
  while IFS= read -r -d '' f; do
    matches+=("$f")
  done < <(find "$dir" -maxdepth 1 -type f -name "${stamp}*.ndjson" -print0)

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

auto_find_source_video_for_stamp() {
  local dir=$1
  local stamp=$2

  local matches=()
  while IFS= read -r -d '' f; do
    local base
    base="$(basename -- "$f")"
    # Exclude outputs like: "STAMP {clip_01} ... .mp4"
    if [[ "$base" == *" {"* ]]; then
      continue
    fi
    matches+=("$f")
  done < <(find "$dir" -maxdepth 1 -type f -name "${stamp}*.mp4" -print0)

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
# 1/6 Parse arguments
# ============================================================
step "1/6 Parse arguments"

CLI_DRY_RUN=false
CLI_OVERWRITE=false
EXPLICIT_CLIPS=""
EXPLICIT_STAMP=""
SOURCE_DIR=""
SOURCE_VIDEO=""

while [[ $# -gt 0 ]]; do
  case "$1" in
  --dry-run)
    CLI_DRY_RUN=true
    shift
    ;;
  --overwrite)
    CLI_OVERWRITE=true
    shift
    ;;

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

  -h | --help)
    usage
    exit 0
    ;;
  --)
    shift
    break
    ;;
  -*)
    usage
    die "Unknown flag: $1"
    ;;
  *) break ;;
  esac
done

if [[ $# -gt 1 ]]; then
  usage
  exit 2
fi
if [[ $# -eq 1 ]]; then
  SOURCE_VIDEO="$1"
fi

if [[ -n "$EXPLICIT_STAMP" ]]; then
  stamp_is_valid "$EXPLICIT_STAMP" || die "Invalid --stamp '$EXPLICIT_STAMP' (expected: YYYY-MM-DD HHH)"
fi

# ============================================================
# 2/6 Resolve modes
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
  ok "Dry-run not enabled"
fi

if [[ -n "${SLICE_CLIPS_OVERWRITE:-}" ]]; then
  OVERWRITE="$(normalize_bool "$SLICE_CLIPS_OVERWRITE")"
  ok "Overwrite set via environment: SLICE_CLIPS_OVERWRITE=$SLICE_CLIPS_OVERWRITE"
elif [[ "$CLI_OVERWRITE" == "true" ]]; then
  OVERWRITE=true
  ok "Overwrite set via CLI flag --overwrite"
else
  OVERWRITE=false
  ok "Overwrite not enabled"
fi

# ============================================================
# 3/6 Pre-flight checks
# ============================================================
step "3/6 Pre-flight checks"

need_cmd jq
ok "Found dependency: jq"

need_cmd find
ok "Found dependency: find"

# Resolve helper (must be next to this script)
SCRIPT_DIR="$(
  CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
)"
RENDER_HELPER="$SCRIPT_DIR/slice_clip_render.sh"
[[ -x "$RENDER_HELPER" ]] || die "Missing helper or not executable: $RENDER_HELPER (chmod +x slice_clip_render.sh)"
ok "Render helper: $RENDER_HELPER"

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

# Resolve source video
if [[ -n "$SOURCE_VIDEO" ]]; then
  [[ -f "$SOURCE_VIDEO" ]] || die "Source video not found: $SOURCE_VIDEO"
  ok "Source video (explicit): $SOURCE_VIDEO"
else
  [[ -n "$EXPLICIT_STAMP" ]] || die "Missing source video. Provide <source_video> OR use --stamp \"YYYY-MM-DD HHH\"."
  SOURCE_VIDEO="$(auto_find_source_video_for_stamp "$DISCOVERY_DIR" "$EXPLICIT_STAMP")"
  ok "Source video (auto): $SOURCE_VIDEO"
fi

# Output dir is source video dir
INPUT_DIR="$(
  CDPATH= cd -- "$(dirname -- "$SOURCE_VIDEO")" && pwd
)"
ok "Output dir (source video dir): $INPUT_DIR"

# Resolve stamp
STAMP=""
if [[ -n "$EXPLICIT_STAMP" ]]; then
  STAMP="$EXPLICIT_STAMP"
  ok "Stamp set via --stamp: $STAMP"
else
  if STAMP="$(stamp_from_filename_prefix "$SOURCE_VIDEO")"; then
    ok "Stamp parsed from filename: $STAMP"
  else
    STAMPPER="$(resolve_stampper)" || die "Missing helper: file-created-stamp.sh"
    ok "Stamp helper: $STAMPPER"
    STAMP="$("$STAMPPER" "$SOURCE_VIDEO")"
    ok "Stamp from creation time: $STAMP"
  fi
fi

# Determine NDJSON path
if [[ -n "$EXPLICIT_CLIPS" ]]; then
  NDJSON_PATH="$EXPLICIT_CLIPS"
  ok "Clips NDJSON (explicit): $NDJSON_PATH"
else
  NDJSON_PATH="$(auto_find_ndjson_for_stamp "$DISCOVERY_DIR" "$STAMP")"
  ok "Clips NDJSON (auto): $NDJSON_PATH"
fi

[[ -f "$NDJSON_PATH" ]] || die "NDJSON file not found: $NDJSON_PATH"
ok "NDJSON file exists"

# Validate NDJSON schema expected by this script
log "Validating NDJSON objects..."
jq -e '
  (type == "object")
  and (.id         | type == "string")
  and (.clip_start | type == "string")
  and (.clip_end   | type == "string")
  and (has("hook_start") and ( (.hook_start == null) or (.hook_start | type == "string") ))
  and (has("hook_end")   and ( (.hook_end   == null) or (.hook_end   | type == "string") ))
  and (has("video_title") and ( (.video_title == null) or (.video_title | type == "string") ))
' "$NDJSON_PATH" >/dev/null ||
  die "Input is not valid NDJSON with id/clip_start/clip_end/hook_start/hook_end/video_title per line."
ok "NDJSON validated"

total="$(jq -nR '
  [inputs | select(length > 0) | fromjson | select(type=="object")] | length
' "$NDJSON_PATH")"
ok "Clips to process: $total"

# ============================================================
# 4/6 Orchestrate slicing (delegate rendering)
# ============================================================
step "4/6 Slice clips (delegate to helper)"

line_no=0
processed=0
succeeded=0
skipped=0
failed=0

while IFS= read -r clip_json || [[ -n "$clip_json" ]]; do
  line_no=$((line_no + 1))

  # skip blank/whitespace-only lines
  if [[ -z "${clip_json//[[:space:]]/}" ]]; then
    continue
  fi

  clip_id="$(jq -er '.id' <<<"$clip_json")"
  clip_start="$(jq -er '.clip_start' <<<"$clip_json")"
  clip_end="$(jq -er '.clip_end' <<<"$clip_json")"

  hook_start="$(jq -r '.hook_start // empty' <<<"$clip_json")"
  hook_end="$(jq -r '.hook_end // empty' <<<"$clip_json")"

  video_title="$(jq -r '.video_title // ""' <<<"$clip_json")"

  processed=$((processed + 1))

  is_hhmmss "$clip_start" || die "Line $line_no: invalid clip_start '$clip_start' (expected HH:MM:SS)"
  is_hhmmss "$clip_end" || die "Line $line_no: invalid clip_end '$clip_end' (expected HH:MM:SS)"

  has_hook=false
  if [[ -n "${hook_start:-}" || -n "${hook_end:-}" ]]; then
    [[ -n "${hook_start:-}" ]] || die "Line $line_no: hook_end present but hook_start is missing"
    [[ -n "${hook_end:-}" ]] || die "Line $line_no: hook_start present but hook_end is missing"
    is_hhmmss "$hook_start" || die "Line $line_no: invalid hook_start '$hook_start' (expected HH:MM:SS)"
    is_hhmmss "$hook_end" || die "Line $line_no: invalid hook_end '$hook_end' (expected HH:MM:SS)"
    has_hook=true
  fi

  safe_clip_id="$(sanitize_filename_keep_spaces "$clip_id")"
  safe_title="$(sanitize_filename_keep_spaces "$video_title")"
  [[ -n "$safe_title" ]] || safe_title="VIDEO"

  out_name="${STAMP} {${safe_clip_id}} ${safe_title}.mp4"
  out_file="$(join_path "$INPUT_DIR" "$out_name")"

  if [[ -e "$out_file" && "$OVERWRITE" != "true" ]]; then
    warn "Clip ${processed}/${total}: output exists, skipping: $out_file"
    skipped=$((skipped + 1))
    continue
  fi

  log "Clip ${processed}/${total} → $out_file"
  [[ -n "$video_title" ]] && log "  title: $video_title"

  # Delegate rendering decisions to helper
  helper_args=(
    "--input" "$SOURCE_VIDEO"
    "--output" "$out_file"
    "--clip-start" "$clip_start"
    "--clip-end" "$clip_end"
    "--fps" "$TARGET_FPS"
  )

  if [[ "$has_hook" == "true" ]]; then
    helper_args+=("--hook-start" "$hook_start" "--hook-end" "$hook_end")
    log "  plan : helper will PREPEND hook [$hook_start→$hook_end] then main [$clip_start→$clip_end]"
  else
    log "  plan : helper will render main [$clip_start→$clip_end]"
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    helper_args+=("--dry-run")
  fi

  if "$RENDER_HELPER" "${helper_args[@]}"; then
    ok "Rendered: $out_file"
    succeeded=$((succeeded + 1))
  else
    warn "Helper failed for: $out_file"
    failed=$((failed + 1))
  fi

done <"$NDJSON_PATH"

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
ok "Stamp             : $STAMP"
ok "Discovery dir     : $DISCOVERY_DIR"
ok "Output dir        : $INPUT_DIR"
ok "Log file          : $LOG_FILE"

if [[ "$failed" -gt 0 ]]; then
  die "One or more clips failed to render (failed=$failed). See log: $LOG_FILE"
fi

step "6/6 DONE"
log "All done."
