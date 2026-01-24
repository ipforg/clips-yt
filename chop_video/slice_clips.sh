#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# slice_clips.sh
# ============================================================
# Reads NDJSON clip definitions and slices them from a source
# video using ffmpeg.
#
# ------------------------------------------------------------
# Dry-run control (for testing)
# ------------------------------------------------------------
# Precedence:
#   1) SLICE_CLIPS_DRY_RUN environment variable
#   2) --dry-run CLI flag
#   3) default = execute ffmpeg
#
# One-time (non-persistent) dry-run for a single command:
#   SLICE_CLIPS_DRY_RUN=1 ./slice_clips.sh clips.ndjson source.mp4 out/
#
# One-time dry-run for your CURRENT shell session only (until you close it):
#   export SLICE_CLIPS_DRY_RUN=1
#   ./slice_clips.sh clips.ndjson source.mp4 out/
#   unset SLICE_CLIPS_DRY_RUN
#
# .env file support (optional):
#   - Create a file named ".env" in the same directory as this script
#   - Add: SLICE_CLIPS_DRY_RUN=1
#   - The script will load it if present (no persistence beyond the script run)
#
# .env example:
#   SLICE_CLIPS_DRY_RUN=1
#
# Accepted values (case-insensitive):
#   true:  1 | true | yes | on
#   false: 0 | false | no  | off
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
  case "${1,,}" in
    1|true|yes|on)  echo "true" ;;
    0|false|no|off) echo "false" ;;
    *) die "Invalid boolean value: '$1' (expected 1/0/true/false/yes/no/on/off)" ;;
  esac
}

sanitize_filename() {
  local s="$1"
  s="${s// /_}"
  s="${s//\//-}"
  s="${s//\\/ -}"
  s="$(printf '%s' "$s" | tr -cd '[:alnum:]_.-')"
  [[ -n "$s" ]] || s="clip"
  printf '%s' "$s"
}

is_hhmmss() {
  [[ "$1" =~ ^[0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]
}

# ----------------------------
# Optional .env loading
# ----------------------------
# Loads ".env" located next to this script, if present.
# Notes:
# - This is intentionally minimal: KEY=VALUE lines, optional comments.
# - It does not persist beyond this script run.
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

  # Read lines like KEY=VALUE, ignore blanks and comments.
  # This avoids executing arbitrary shell content.
  while IFS= read -r line || [[ -n "$line" ]]; do
    # trim leading/trailing whitespace
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"

    [[ -z "$line" ]] && continue
    [[ "${line:0:1}" == "#" ]] && continue

    # Accept only safe var names
    if [[ "$line" =~ ^[A-Za-z_][A-Za-z0-9_]*= ]]; then
      local key="${line%%=*}"
      local val="${line#*=}"
      # remove surrounding quotes if present
      val="${val%\"}"; val="${val#\"}"
      val="${val%\'}"; val="${val#\'}"

      # export so subsequent code can read it
      export "$key=$val"
    else
      warn "Ignoring unsupported .env line: $line"
    fi
  done < "$env_file"

  ok ".env loaded"
}

# ============================================================
# Parse arguments
# ============================================================
step "1/6 Parse arguments"

# Load optional .env BEFORE resolving dry-run precedence.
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

# ----------------------------
# Resolve dry-run mode
# ----------------------------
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

# ----------------------------
# Pre-flight checks
# ----------------------------
step "3/6 Pre-flight checks"

need_cmd jq
ok "Found dependency: jq"

need_cmd ffmpeg
ok "Found dependency: ffmpeg (required)"

[[ -f "$NDJSON_PATH" ]] || die "NDJSON file not found: $NDJSON_PATH"
[[ -f "$SOURCE_VIDEO" ]] || die "Source video not found: $SOURCE_VIDEO"

mkdir -p -- "$OUT_DIR"
ok "Output directory ready: $OUT_DIR"

log "Validating NDJSON (each line valid JSON)..."
jq -e . < "$NDJSON_PATH" >/dev/null || die "NDJSON contains invalid JSON"
ok "NDJSON validated"

# ----------------------------
# Slice clips
# ----------------------------
step "4/6 Slice clips"

total="$(wc -l < "$NDJSON_PATH" | tr -d ' ')"
ok "Clips to process: $total"

line_no=0
success=0
skipped=0

while IFS= read -r clip_json; do
  line_no=$((line_no + 1))

  [[ -z "${clip_json//[[:space:]]/}" ]] && continue

  clip_id="$(jq -er '.clip_id' <<<"$clip_json")"
  start="$(jq -er '.start' <<<"$clip_json")"
  end="$(jq -er '.end' <<<"$clip_json")"

  is_hhmmss "$start" || die "Line $line_no: invalid start '$start' (expected HH:MM:SS)"
  is_hhmmss "$end"   || die "Line $line_no: invalid end '$end' (expected HH:MM:SS)"

  safe_id="$(sanitize_filename "$clip_id")"
  out_file="$OUT_DIR/${safe_id}.mp4"

  if [[ -e "$out_file" ]]; then
    warn "Line $line_no: output exists, skipping: $out_file"
    skipped=$((skipped + 1))
    continue
  fi

  log "Clip $line_no/$total → $out_file"
  cmd=(
    ffmpeg -hide_banner -y
    -ss "$start" -to "$end" -i "$SOURCE_VIDEO"
    -c copy
    "$out_file"
  )
  log "CMD: ${cmd[*]}"

  if [[ "$DRY_RUN" == "true" ]]; then
    ok "Dry-run: not executing ffmpeg"
  else
    "${cmd[@]}"
    ok "Wrote: $out_file"
  fi

  success=$((success + 1))
done < "$NDJSON_PATH"

# ----------------------------
# Summary
# ----------------------------
step "5/6 Summary"

ok "Processed : $line_no"
ok "Succeeded : $success"
ok "Skipped   : $skipped"
ok "Dry-run   : $DRY_RUN"

step "6/6 DONE"
log "All done."
