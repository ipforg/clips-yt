#!/usr/bin/env bash

# ============================================================
# slice_clips.sh
# ============================================================
# Orchestrator:
# - Loads .env (from this script directory)
# - Discovers source video + NDJSON
# - Validates NDJSON
# - Computes slice inputs (hook/main bounds)
# - Delegates ALL actual ffmpeg slicing/transforming to:
#     ./helpers/slice_clip_render.sh
#
# Output filename:
#   "YYYY-MM-DD HHH {clip_id} VIDEO_TITLE_FROM_NDJSON.mp4"
#
# Notes:
# - Intentionally NOT using: set -e / set -u / pipefail
# - We "fail fast" by checking return codes and calling die().
# ============================================================

# ============================================================
# Globals
# ============================================================

TARGET_FPS=25

# CLI / derived globals (set in parse_args + resolve_*)
CLI_DRY_RUN=false
CLI_OVERWRITE=false
EXPLICIT_CLIPS=""
EXPLICIT_STAMP=""
SOURCE_DIR=""
SOURCE_VIDEO=""

DRY_RUN=false
OVERWRITE=false

SCRIPT_DIR=""
RENDER_HELPER=""

DISCOVERY_DIR=""
INPUT_DIR=""
NDJSON_DISCOVERY_DIR=""

STAMP=""
NDJSON_PATH=""

LOG_FILE=""

# Stats
total=0
line_no=0
processed=0
succeeded=0
skipped=0
failed=0

# ============================================================
# Logging + utils
# ============================================================

ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*"; }
step() { printf '\n[%s] %s\n' "$(ts)" "$*"; }
ok() { printf '[%s] OK: %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*"; }
die() {
  printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2
  exit 1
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

# ============================================================
# .env loader (always from THIS script directory)
# - handles spaces (quoted or unquoted)
# - strips inline comments only when unquoted
# ============================================================
load_dotenv_if_present() {
  local env_file
  env_file="$SCRIPT_DIR/.env"
  [[ -f "$env_file" ]] || return 0

  while read -r line || [[ -n "$line" ]]; do
    # Trim leading/trailing whitespace on the whole line
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    [[ -z "$line" ]] && continue
    [[ "${line:0:1}" == "#" ]] && continue
    [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]] || continue

    local key="${line%%=*}"
    local val="${line#*=}"

    # Trim leading whitespace after '=' (common in .env files)
    val="${val#"${val%%[![:space:]]*}"}"

    # If the value is quoted, keep everything inside quotes as-is (including #)
    # and strip ONLY matching surrounding quotes.
    if [[ ("${val:0:1}" == "\"" && "${val: -1}" == "\"") || ("${val:0:1}" == "'" && "${val: -1}" == "'") ]]; then
      val="${val:1:${#val}-2}"
    else
      # Unquoted: strip inline comments that start with whitespace + #
      if [[ "$val" =~ ^(.*[^[:space:]])[[:space:]]+#.*$ ]]; then
        val="${BASH_REMATCH[1]}"
      fi
      # Trim trailing whitespace after comment stripping
      val="${val%"${val##*[![:space:]]}"}"
    fi

    export "$key=$val"
  done <"$env_file"
}

# ============================================================
# Helpers for stamp + discovery
# ============================================================

resolve_stampper() {
  local stampper
  stampper="$SCRIPT_DIR/file-created-stamp.sh"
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
  local dir="$1"
  local stamp="$2"

  local matches=()
  while read -r -d '' f; do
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
  local dir="$1"
  local stamp="$2"

  local matches=()
  while read -r -d '' f; do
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

# ============================================================
# Usage / args
# ============================================================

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

parse_args() {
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

  # IMPORTANT:
  # Support unquoted source video paths with spaces by re-joining any remaining args.
  # Example (works):
  #   ./slice_clips.sh /path/to/My Video File.mp4
  #
  # Shell splits it into multiple args; we join them back into one path.
  if [[ $# -ge 1 ]]; then
    SOURCE_VIDEO="$*"
  fi

  if [[ -n "$EXPLICIT_STAMP" ]]; then
    stamp_is_valid "$EXPLICIT_STAMP" || die "Invalid --stamp '$EXPLICIT_STAMP' (expected: YYYY-MM-DD HHH)"
  fi
}

resolve_modes() {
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
}

# ============================================================
# Init / logging / preflight
# ============================================================

require_bash() {
  if [[ -z "${BASH_VERSION:-}" ]]; then
    echo "ERR: This script must be run with bash (not sh/zsh)." >&2
    exit 2
  fi
}

resolve_script_dir() {
  SCRIPT_DIR="$(
    CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
  )" || die "Failed to resolve script directory"
}

init_logging() {
  LOG_FILE="${SLICE_CLIPS_LOG_FILE:-slice_clips.log}"
  exec > >(tee -a "$LOG_FILE") 2>&1
}

install_exit_banner() {
  on_exit() {
    local code=$?
    if [[ $code -ne 0 ]]; then
      printf '\n[%s] ERR: Script exited with code %s\n' "$(ts)" "$code"
      printf '[%s] ERR: Log file: %s\n' "$(ts)" "$LOG_FILE"
    fi
  }
  trap on_exit EXIT
}

print_header() {
  log "============================================================"
  log "slice_clips.sh started"
  log "log file   : $LOG_FILE"
  log "target fps : $TARGET_FPS"
  log "============================================================"
}

preflight_checks() {
  need_cmd jq
  ok "Found dependency: jq"

  need_cmd find
  ok "Found dependency: find"

  RENDER_HELPER="$SCRIPT_DIR/helpers/slice_clip_render.sh"
  [[ -x "$RENDER_HELPER" ]] || die "Missing helper or not executable: $RENDER_HELPER (chmod +x slice_clip_render.sh)"
  ok "Render helper: $RENDER_HELPER"
}

# ============================================================
# Resolve paths (discovery dir, source video, stamp, ndjson)
# ============================================================

resolve_discovery_dir() {
  # Discovery dir precedence:
  # 1) --source-dir
  # 2) IPF_RECORDINGS_SOURCE_DIR (env/.env)
  # 3) fallback: current working directory
  local base=""

  if [[ -n "$SOURCE_DIR" ]]; then
    base="$SOURCE_DIR"
  elif [[ -n "${IPF_RECORDINGS_SOURCE_DIR:-}" ]]; then
    base="$IPF_RECORDINGS_SOURCE_DIR"
  else
    base="$PWD"
  fi

  [[ -d "$base" ]] || die "Discovery dir does not exist: $base"

  DISCOVERY_DIR="$(
    CDPATH= cd -- "$base" && pwd
  )" || die "Failed to resolve discovery dir: $base"

  ok "Discovery dir: $DISCOVERY_DIR"
}

resolve_source_video() {
  if [[ -n "$SOURCE_VIDEO" ]]; then
    [[ -f "$SOURCE_VIDEO" ]] || die "Source video not found: $SOURCE_VIDEO"
    ok "Source video (explicit): $SOURCE_VIDEO"
    return 0
  fi

  [[ -n "$EXPLICIT_STAMP" ]] || die "Missing source video. Provide <source_video> OR use --stamp \"YYYY-MM-DD HHH\"."
  SOURCE_VIDEO="$(auto_find_source_video_for_stamp "$DISCOVERY_DIR" "$EXPLICIT_STAMP")"
  [[ -n "$SOURCE_VIDEO" ]] || die "Failed to auto-resolve source video"
  ok "Source video (auto): $SOURCE_VIDEO"
}

resolve_input_dir() {
  INPUT_DIR="$(
    CDPATH= cd -- "$(dirname -- "$SOURCE_VIDEO")" && pwd
  )" || die "Failed to resolve input/output dir for: $SOURCE_VIDEO"
  ok "Output dir (source video dir): $INPUT_DIR"
}

resolve_stamp() {
  if [[ -n "$EXPLICIT_STAMP" ]]; then
    STAMP="$EXPLICIT_STAMP"
    ok "Stamp set via --stamp: $STAMP"
    return 0
  fi

  if STAMP="$(stamp_from_filename_prefix "$SOURCE_VIDEO")"; then
    ok "Stamp parsed from filename: $STAMP"
    return 0
  fi

  local stampper
  stampper="$(resolve_stampper)" || die "Missing helper: file-created-stamp.sh"
  ok "Stamp helper: $stampper"

  STAMP="$("$stampper" "$SOURCE_VIDEO")"
  [[ -n "$STAMP" ]] || die "Stamp helper returned empty stamp"
  ok "Stamp from creation time: $STAMP"
}

resolve_ndjson_discovery_dir() {
  # NDJSON discovery precedence:
  # - If --clips FILE is provided, discovery is bypassed (handled in resolve_ndjson_path)
  # - If --source-dir DIR is provided, NDJSON discovery uses that dir
  # - Otherwise, NDJSON MUST be next to the input video
  if [[ -n "$SOURCE_DIR" ]]; then
    NDJSON_DISCOVERY_DIR="$DISCOVERY_DIR"
  else
    NDJSON_DISCOVERY_DIR="$INPUT_DIR"
  fi

  ok "NDJSON discovery dir: $NDJSON_DISCOVERY_DIR"
}

resolve_ndjson_path() {
  if [[ -n "$EXPLICIT_CLIPS" ]]; then
    NDJSON_PATH="$EXPLICIT_CLIPS"
    ok "Clips NDJSON (explicit): $NDJSON_PATH"
  else
    [[ -n "$NDJSON_DISCOVERY_DIR" ]] || die "Internal error: NDJSON_DISCOVERY_DIR is not set"
    NDJSON_PATH="$(auto_find_ndjson_for_stamp "$NDJSON_DISCOVERY_DIR" "$STAMP")"
    ok "Clips NDJSON (auto): $NDJSON_PATH"
  fi

  [[ -f "$NDJSON_PATH" ]] || die "NDJSON file not found: $NDJSON_PATH"
  ok "NDJSON file exists"
}

validate_ndjson_schema() {
  log "Validating NDJSON objects..."
  jq -e '
    (type == "object")
    and (.id         | type == "string")
    and (.clip_start | type == "string")
    and (.clip_end   | type == "string")
    and (has("hook_start") and ( (.hook_start == null) or (.hook_start | type == "string") ))
    and (has("hook_end")   and ( (.hook_end   == null) or (.hook_end   | type == "string") ))
    and (has("video_title") and ( (.video_title == null) or (.video_title | type == "string") ))
  ' "$NDJSON_PATH" >/dev/null 2>&1 || die "Input is not valid NDJSON with id/clip_start/clip_end/hook_start/hook_end/video_title per line."
  ok "NDJSON validated"
}

compute_total_clips() {
  total="$(
    jq -nR '
      [inputs | select(length > 0) | fromjson | select(type=="object")] | length
    ' "$NDJSON_PATH" 2>/dev/null
  )" || die "Failed to compute total clips from NDJSON (is it valid NDJSON?)"

  [[ "$total" =~ ^[0-9]+$ ]] || die "Unexpected total computed from NDJSON: '$total'"
  ok "Clips to process: $total"
}

# ============================================================
# Clip processing
# ============================================================

validate_hook_fields() {
  local ln="$1"
  local hook_start="$2"
  local hook_end="$3"

  if [[ -n "$hook_start" || -n "$hook_end" ]]; then
    [[ -n "$hook_start" ]] || die "Line $ln: hook_end present but hook_start is missing"
    [[ -n "$hook_end" ]] || die "Line $ln: hook_start present but hook_end is missing"
    is_hhmmss "$hook_start" || die "Line $ln: invalid hook_start '$hook_start' (expected HH:MM:SS)"
    is_hhmmss "$hook_end" || die "Line $ln: invalid hook_end '$hook_end' (expected HH:MM:SS)"
    return 0
  fi
  return 1
}

build_output_path() {
  local clip_id="$1"
  local video_title="$2"

  local safe_clip_id safe_title out_name
  safe_clip_id="$(sanitize_filename_keep_spaces "$clip_id")"
  safe_title="$(sanitize_filename_keep_spaces "$video_title")"
  [[ -n "$safe_title" ]] || safe_title="VIDEO"

  out_name="${STAMP} {${safe_clip_id}} ${safe_title}.mp4"
  join_path "$INPUT_DIR" "$out_name"
}

run_render_helper() {
  local clip_start="$1"
  local clip_end="$2"
  local out_file="$3"
  local has_hook="$4"
  local hook_start="$5"
  local hook_end="$6"

  local helper_args=(
    "--input" "$SOURCE_VIDEO"
    "--output" "$out_file"
    "--clip-start" "$clip_start"
    "--clip-end" "$clip_end"
    "--fps" "$TARGET_FPS"
  )

  if [[ "$has_hook" == "true" ]]; then
    helper_args+=("--hook-start" "$hook_start" "--hook-end" "$hook_end")
  fi

  if [[ "$DRY_RUN" == "true" ]]; then
    helper_args+=("--dry-run")
  fi

  "$RENDER_HELPER" "${helper_args[@]}"
}

process_single_clip_line() {
  local ln="$1"
  local clip_json="$2"

  local clip_id clip_start clip_end hook_start hook_end video_title

  clip_id="$(jq -er '.id' <<<"$clip_json" 2>/dev/null)" || die "Line $ln: missing/invalid .id"
  clip_start="$(jq -er '.clip_start' <<<"$clip_json" 2>/dev/null)" || die "Line $ln: missing/invalid .clip_start"
  clip_end="$(jq -er '.clip_end' <<<"$clip_json" 2>/dev/null)" || die "Line $ln: missing/invalid .clip_end"

  hook_start="$(jq -r '.hook_start // empty' <<<"$clip_json" 2>/dev/null)" || die "Line $ln: invalid .hook_start"
  hook_end="$(jq -r '.hook_end // empty' <<<"$clip_json" 2>/dev/null)" || die "Line $ln: invalid .hook_end"

  video_title="$(jq -r '.video_title // ""' <<<"$clip_json" 2>/dev/null)" || die "Line $ln: invalid .video_title"

  is_hhmmss "$clip_start" || die "Line $ln: invalid clip_start '$clip_start' (expected HH:MM:SS)"
  is_hhmmss "$clip_end" || die "Line $ln: invalid clip_end '$clip_end' (expected HH:MM:SS)"

  local has_hook="false"
  if validate_hook_fields "$ln" "$hook_start" "$hook_end"; then
    has_hook="true"
  fi

  local out_file
  out_file="$(build_output_path "$clip_id" "$video_title")"

  if [[ -e "$out_file" && "$OVERWRITE" != "true" ]]; then
    warn "Clip ${processed}/${total}: output exists, skipping: $out_file"
    skipped=$((skipped + 1))
    return 0
  fi

  log "Clip ${processed}/${total} → $out_file"
  [[ -n "$video_title" ]] && log "  title: $video_title"

  if [[ "$has_hook" == "true" ]]; then
    log "  plan : helper will PREPEND hook [$hook_start→$hook_end] then main [$clip_start→$clip_end]"
  else
    log "  plan : helper will render main [$clip_start→$clip_end]"
  fi

  if run_render_helper "$clip_start" "$clip_end" "$out_file" "$has_hook" "$hook_start" "$hook_end"; then
    ok "Rendered: $out_file"
    succeeded=$((succeeded + 1))
    return 0
  fi

  warn "Helper failed for: $out_file"
  failed=$((failed + 1))
  return 0
}

process_clips_loop() {
  line_no=0
  processed=0
  succeeded=0
  skipped=0
  failed=0

  while read -r clip_json || [[ -n "$clip_json" ]]; do
    line_no=$((line_no + 1))

    # skip blank/whitespace-only lines
    if [[ -z "${clip_json//[[:space:]]/}" ]]; then
      continue
    fi

    processed=$((processed + 1))
    process_single_clip_line "$line_no" "$clip_json"
  done <"$NDJSON_PATH"
}

print_summary() {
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
  ok "NDJSON dir        : $NDJSON_DISCOVERY_DIR"
  ok "Log file          : $LOG_FILE"

  if [[ "$failed" -gt 0 ]]; then
    die "One or more clips failed to render (failed=$failed). See log: $LOG_FILE"
  fi
}

# ============================================================
# Main
# ============================================================

main() {
  require_bash

  # 0) Resolve script dir so .env lookup is stable
  resolve_script_dir

  # 0) Load .env before we decide LOG_FILE / flags
  load_dotenv_if_present

  # 0) Logging + exit banner (after .env so SLICE_CLIPS_LOG_FILE works)
  init_logging
  install_exit_banner
  print_header

  # 1) Parse args
  step "1/6 Parse arguments"
  parse_args "$@"

  # 2) Resolve modes
  step "2/6 Resolve modes"
  resolve_modes

  # 3) Pre-flight checks + resolve helper
  step "3/6 Pre-flight checks"
  preflight_checks

  # 3) Resolve all inputs
  resolve_discovery_dir
  resolve_source_video
  resolve_input_dir
  resolve_stamp
  resolve_ndjson_discovery_dir
  resolve_ndjson_path

  # 3) Validate NDJSON + compute total
  validate_ndjson_schema
  compute_total_clips

  # 4) Process clips
  step "4/6 Slice clips (delegate to helper)"
  process_clips_loop

  # 5) Summary + done
  print_summary
  step "6/6 DONE"
  log "All done."
}

main "$@"