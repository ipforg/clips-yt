#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# slice_clips.sh
# ============================================================
# Reads NDJSON clip definitions and slices them from a source
# video using ffmpeg.
#
# Input format:
#   NDJSON (one JSON object per line). Required keys per line:
#     clip_id (string), start (HH:MM:SS), end (HH:MM:SS)
#   Optional:
#     summary (string)
#
# Dry-run control precedence:
#   1) SLICE_CLIPS_DRY_RUN environment variable (or loaded from .env)
#   2) --dry-run CLI flag
#   3) default = execute ffmpeg
#
# One-time (non-persistent) dry-run for a single command:
#   SLICE_CLIPS_DRY_RUN=1 ./slice_clips.sh clips.ndjson source.mp4 out/
#
# .env support (optional):
#   Create ".env" next to this script:
#     SLICE_CLIPS_DRY_RUN=1
#
# NOTE (important):
#   This script correctly handles NDJSON files even if the final line
#   has NO trailing newline.
# ============================================================

# ----------------------------
# Logging helpers
# ----------------------------
ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
step() { printf '\n[%s] %s\n' "$(ts)" "$*" >&2; }
ok() { printf '[%s] OK: %s\n' "$(ts)" "$*" >&2; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*" >&2; }
die() { printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2; exit 1; }

on_err() {
  local code=$?
  local line=$1
  printf '\n[%s] ERR: Unexpected failure (exit %s) at line %s\n' "$(ts)" "$code" "$line" >&2
  exit "$code"
}
trap 'on_err $LINENO' ERR

# ----------------------------
# Usage
# ----------------------------
usage() {
  cat >&2 <<'EOF'
Usage:
  slice_clips.sh [--dry-run] <clips.ndjson> <source_video> <out_dir>

Environment:
  SLICE_CLIPS_DRY_RUN
    If set, overrides --dry-run flag.
    Accepted values: 1|true|yes|on / 0|false|no|off

Optional .env:
  If a ".env" file exists alongside this script, it will be loaded.
  Example .env content:
    SLICE_CLIPS_DRY_RUN=1

Description:
  Reads <clips.ndjson> and slices clips from <source_video> into <out_dir>.

Examples:
  slice_clips.sh clips.ndjson source.mp4 out/
  SLICE_CLIPS_DRY_RUN=1 slice_clips.sh clips.ndjson source.mp4 out/
  slice_clips.sh --dry-run clips.ndjson source.mp4 out/
EOF
}

# ----------------------------
# Dependencies
# ----------------------------
need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Missing required command: $1"
}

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

sanitize_filename() {
  local s="$1"
  s="${s// /_}"
  s="${s//\//-}"
  s="$(printf '%s' "$s" | tr -cd '[:alnum:]_.-')"
  [[ -n "$s" ]] || s="clip"
  printf '%s' "$s"
}

is_hhmmss() {
  [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]
}

# Join dir + filename without introducing double slashes
join_path() {
  local dir="$1"
  local file="$2"
  dir="${dir%/}"
  printf '%s/%s' "$dir" "$file"
}

# ----------------------------
# Optional .env loading
# ----------------------------
load_dotenv_if_present() {
  local script_dir env_file
  script_dir="$(
    CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
  )"
  env_file="$script_dir/.env"

  if [[ ! -f "$env_file" ]]; then
    return 0
  fi

  step "0/6 Load .env (optional)"
  ok "Found .env: $env_file"

  # Minimal, safe parser: KEY=VALUE lines only, ignores comments/blanks.
  while IFS= read -r line || [[ -n "$line" ]]; do
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" ]] && continue
    [[ "${line:0:1}" == "#" ]] && continue

    if [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      local key="${line%%=*}"
      local val="${line#*=}"
      val="${val%\"}"; val="${val#\"}"
      val="${val%\'}"; val="${val#\'}"
      export "$key=$val"
    else
      warn "Ignoring unsupported .env line: $line"
    fi
  done < "$env_file"

  ok ".env loaded"
}

# ============================================================
# 1/6 Parse arguments
# ============================================================
step "1/6 Parse arguments"

load_dotenv_if_present

CLI_DRY_RUN=false
if [[ "${1:-}" == "--dry-run" ]]; then
  CLI_DRY_RUN=true
  shift
fi

if [[ $# -ne 3 ]]; then
  usage
  exit 2
fi

NDJSON_PATH="$1"
SOURCE_VIDEO="$2"
OUT_DIR="$3"

ok "Clips NDJSON: $NDJSON_PATH"
ok "Source video: $SOURCE_VIDEO"
ok "Output dir : $OUT_DIR"

# ============================================================
# 2/6 Resolve dry-run mode
# ============================================================
step "2/6 Resolve dry-run mode"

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

mkdir -p -- "$OUT_DIR"
ok "Output directory ready: $OUT_DIR"

# Validate that this is truly NDJSON with required keys per object.
log "Validating NDJSON objects (clip_id/start/end per line)..."
jq -e '
  # Read stream of JSON values from NDJSON lines.
  # Fail if any line is invalid JSON or not an object with required keys.
  (type == "object")
  and (.clip_id | type == "string")
  and (.start   | type == "string")
  and (.end     | type == "string")
' "$NDJSON_PATH" >/dev/null \
  || die "Input is not valid NDJSON with clip_id/start/end per line. Did you pass a normal .json file instead of .ndjson?"
ok "NDJSON validated"

# Count clips accurately (not wc -l)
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

# IMPORTANT: the `|| [[ -n "$clip_json" ]]` ensures the final line is processed
# even if the file does not end with a trailing newline.
while IFS= read -r clip_json || [[ -n "$clip_json" ]]; do
  line_no=$((line_no + 1))

  # Skip blank lines
  if [[ -z "${clip_json//[[:space:]]/}" ]]; then
    continue
  fi

  # Parse fields from this NDJSON object
  clip_id="$(jq -er '.clip_id' <<<"$clip_json")"
  start="$(jq -er '.start' <<<"$clip_json")"
  end="$(jq -er '.end' <<<"$clip_json")"
  summary="$(jq -r '.summary // ""' <<<"$clip_json")"

  processed=$((processed + 1))

  # Validate time formats
  is_hhmmss "$start" || die "Line $line_no: invalid start '$start' (expected HH:MM:SS)"
  is_hhmmss "$end"   || die "Line $line_no: invalid end '$end' (expected HH:MM:SS)"

  safe_id="$(sanitize_filename "$clip_id")"
  out_file="$(join_path "$OUT_DIR" "${safe_id}.mp4")"

  if [[ -e "$out_file" ]]; then
    warn "Clip ${processed}/${total}: output exists, skipping: $out_file"
    skipped=$((skipped + 1))
    continue
  fi

  log "Clip ${processed}/${total} → $out_file"
  [[ -n "$summary" ]] && log "  summary: (present)"

  cmd=(
    ffmpeg -hide_banner -y
    -ss "$start" -to "$end" -i "$SOURCE_VIDEO"
    -c copy
    "$out_file"
  )
  log "CMD: ${cmd[*]}"

  if [[ "$DRY_RUN" == "true" ]]; then
    ok "Dry-run: not executing ffmpeg"
    succeeded=$((succeeded + 1))
  else
    "${cmd[@]}"
    ok "Wrote: $out_file"
    succeeded=$((succeeded + 1))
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
ok "Dry-run           : $DRY_RUN"

# ============================================================
# 6/6 DONE
# ============================================================
step "6/6 DONE"
log "All done."
