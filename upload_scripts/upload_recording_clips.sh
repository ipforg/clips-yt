#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

prog=${0##*/}

# ============================================================
# upload_recording_clips.sh
# ============================================================
# Upload ALL clip files for a given recording stamp, then move
# the related recording files to "In Process".
#
# Required positional:
#   "YYYY-MM-DD HHH"
#
# Clip discovery:
#   Finds files in SOURCE_DIR matching:
#     "YYYY-MM-DD HHH {clip_*}*.mp4"
#   (This intentionally does NOT match the original raw recording.)
#
# Config precedence for SOURCE_DIR:
#   1) --source-dir flag
#   2) .env file (next to this script)
#   3) IPF_RECORDINGS_SOURCE_DIR (preferred)
#   4) SOURCE_DIR (legacy)
#
# Flags (mirrors upload_video.py):
#   --description TEXT
#   --timestamps  TEXT
#   --title       TEXT
#   --category    <VideoCategory name>
#   --privacy     public|unlisted|private
#   --tags        "comma,separated,tags"
#   --dry-run
#   --verbose
#
# Cleaner terminal output:
#   - Default (no --verbose): only prints a few summary lines per clip.
#     Child script output is captured to:
#       ~/.config/ipf-scripts/upload_recording_clips.log
#   - With --verbose: streams child output to the terminal and includes timestamps.
# ============================================================

# ----------------------------
# Resolve repo root + sibling scripts
# ----------------------------
SCRIPT_DIR="$(
  CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
)"
REPO_ROOT="$(
  CDPATH= cd -- "$SCRIPT_DIR/.." && pwd
)"

PYTHON="$REPO_ROOT/venv/bin/python"
UPLOADER_PY="$REPO_ROOT/upload_scripts/upload_video.py"
MOVER_SH="$REPO_ROOT/upload_scripts/move-recording-files-to-in-process.sh"

# ----------------------------
# Minimal .env loader (same dir as script)
# ----------------------------
ENV_FILE="$SCRIPT_DIR/.env"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

# ----------------------------
# Defaults
# ----------------------------
# Prefer namespaced var; keep legacy SOURCE_DIR as fallback.
SOURCE_DIR="${IPF_RECORDINGS_SOURCE_DIR:-${SOURCE_DIR:-}}"

DRY_RUN=0
VERBOSE=0

DESCRIPTION=""
TIMESTAMPS=""
TITLE=""
CATEGORY=""
PRIVACY=""
TAGS=""

# (Accepted for compatibility / future use; not used for discovery today)
EXPLICIT_CLIPS_FILE=""

# Wrapper log (used when NOT streaming child output)
CONFIG_DIR="$HOME/.config/ipf-scripts"
LOG_FILE="$CONFIG_DIR/upload_recording_clips.log"

# ----------------------------
# Helpers
# ----------------------------
die() { echo "$prog: $*" >&2; exit 1; }

need_file() { [[ -f "$1" ]] || die "file not found: $1"; }
need_exe() { [[ -x "$1" ]] || die "not executable: $1"; }

stamp_is_valid() {
  local stamp=$1
  [[ $stamp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]H[0-9]{2}$ ]]
}

# Print a shell-escaped command (single line).
print_cmd() {
  local -a cmd=("$@")
  local out="" t
  for t in "${cmd[@]}"; do
    out+=$(printf '%q ' "$t")
  done
  out="${out% }"
  printf '%s\n' "$out"
}

# Minimal output by default; verbose includes timestamps + extra detail.
log() {
  if (( VERBOSE )); then
    printf '[%s] %s\n' "$(date +'%F %T')" "$*"
  else
    printf '%s\n' "$*"
  fi
}
vlog() { (( VERBOSE )) && log "$@"; }

# Run a command.
# - dry-run: prints the command once (cleanly)
# - verbose: streams output to terminal
# - default: captures stdout/stderr to $LOG_FILE for cleaner terminal output
run_child() {
  local -a cmd=("$@")

  if (( DRY_RUN )); then
    echo "[DRY-RUN] $(print_cmd "${cmd[@]}")"
    return 0
  fi

  if (( VERBOSE )); then
    "${cmd[@]}"
    return $?
  fi

  mkdir -p "$CONFIG_DIR"
  {
    echo "------------------------------------------------------------"
    echo "$(date +'%F %T') | RUN: $(print_cmd "${cmd[@]}")"
  } >>"$LOG_FILE"

  "${cmd[@]}" >>"$LOG_FILE" 2>&1
}

# Find clip files for stamp (sorted)
find_clip_files() {
  local dir=$1
  local stamp=$2

  local -a clips=()
  while IFS= read -r -d '' f; do
    clips+=("$f")
  done < <(
    find "$dir" -maxdepth 1 -type f -name "${stamp} {clip_*}*.mp4" -print0
  )

  # Fallback: accept any brace clip id (not just clip_*)
  if ((${#clips[@]} == 0)); then
    while IFS= read -r -d '' f; do
      clips+=("$f")
    done < <(
      find "$dir" -maxdepth 1 -type f -name "${stamp} {*}*.mp4" -print0
    )
  fi

  ((${#clips[@]} > 0)) || return 1

  IFS=$'\n' clips=($(printf '%s\n' "${clips[@]}" | sort))
  unset IFS

  printf '%s\0' "${clips[@]}"
}

usage() {
  cat >&2 <<'EOF'
Usage:
  upload_recording_clips.sh [upload_video flags...] [--source-dir DIR] [--clips FILE] "YYYY-MM-DD HHH"

Uploads all clip .mp4 files for the given stamp (does NOT upload the raw recording),
then moves matching recording files to "In Process".

Flags (same as upload_video.py):
  --description TEXT     Custom first paragraph
  --timestamps  TEXT     Optional timestamps block appended to description
  --title       TEXT     Video title (default derived from filename by uploader)
  --category    NAME     One of uploader VideoCategory enum names
  --privacy     VALUE    public|unlisted|private
  --tags        CSV      Comma-separated tags (added to defaults)
  --dry-run              Print planned actions without doing uploads or moves
  --verbose              Verbose logging (also forwards --verbose to uploader)

Bulk-specific flags:
  --source-dir DIR       Override recordings folder
  --clips FILE           Accepted for compatibility (currently NOT used for discovery)

SOURCE DIR precedence:
  1) --source-dir
  2) .env (next to this script)
  3) IPF_RECORDINGS_SOURCE_DIR (preferred)
  4) SOURCE_DIR (legacy)

Examples:
  upload_recording_clips.sh --dry-run --source-dir ../mock_data "2026-01-31 H14"
  upload_recording_clips.sh --privacy public --tags "shorts,ipf" "2026-01-31 H14"
EOF
}

# ============================================================
# Argument parsing
# ============================================================
args=()

while (($#)); do
  case "$1" in
    --source-dir)
      shift
      [[ $# -gt 0 ]] || die "--source-dir requires a value"
      SOURCE_DIR="$1"
      shift
      ;;

    --clips)
      shift
      [[ $# -gt 0 ]] || die "--clips requires a value"
      EXPLICIT_CLIPS_FILE="$1"
      shift
      ;;

    --description)
      shift
      [[ $# -gt 0 ]] || die "--description requires a value"
      DESCRIPTION="$1"
      shift
      ;;

    --timestamps)
      shift
      [[ $# -gt 0 ]] || die "--timestamps requires a value"
      TIMESTAMPS="$1"
      shift
      ;;

    --title)
      shift
      [[ $# -gt 0 ]] || die "--title requires a value"
      TITLE="$1"
      shift
      ;;

    --category)
      shift
      [[ $# -gt 0 ]] || die "--category requires a value"
      CATEGORY="$1"
      shift
      ;;

    --privacy)
      shift
      [[ $# -gt 0 ]] || die "--privacy requires a value"
      PRIVACY="$1"
      shift
      ;;

    --tags)
      shift
      [[ $# -gt 0 ]] || die "--tags requires a value"
      TAGS="$1"
      shift
      ;;

    --dry-run)
      DRY_RUN=1
      shift
      ;;

    --verbose)
      VERBOSE=1
      shift
      ;;

    -h|--help)
      usage
      exit 0
      ;;

    --)
      shift
      break
      ;;

    -*)
      usage
      die "unknown flag: $1"
      ;;

    *)
      args+=("$1")
      shift
      ;;
  esac
done

if ((${#args[@]} != 1)); then
  usage
  exit 2
fi

STAMP="${args[0]}"
stamp_is_valid "$STAMP" || die "invalid stamp '$STAMP' (expected: YYYY-MM-DD HHH)"

[[ -n "${SOURCE_DIR:-}" ]] || die "SOURCE_DIR is not set (use --source-dir, or set IPF_RECORDINGS_SOURCE_DIR, or set it in $ENV_FILE)"
[[ -d "$SOURCE_DIR" ]] || die "SOURCE_DIR does not exist: $SOURCE_DIR"

need_file "$UPLOADER_PY"
need_exe "$MOVER_SH"

vlog "STAMP      : $STAMP"
vlog "SOURCE_DIR : $SOURCE_DIR"
vlog "DRY_RUN    : $DRY_RUN"
vlog "VERBOSE    : $VERBOSE"

if [[ -n "$EXPLICIT_CLIPS_FILE" ]]; then
  vlog "NOTE: --clips provided (currently not used for discovery): $EXPLICIT_CLIPS_FILE"
fi

# ============================================================
# Discover clip files
# ============================================================
clip_files=()
while IFS= read -r -d '' f; do
  clip_files+=("$f")
done < <(find_clip_files "$SOURCE_DIR" "$STAMP" || true)

((${#clip_files[@]} > 0)) || die "no clip files found for stamp '$STAMP' in: $SOURCE_DIR"

log "Found ${#clip_files[@]} clip(s)."

# ============================================================
# Build uploader args
# ============================================================
forward=()
[[ -n "$DESCRIPTION" ]] && forward+=(--description "$DESCRIPTION")
[[ -n "$TIMESTAMPS"  ]] && forward+=(--timestamps  "$TIMESTAMPS")
[[ -n "$TITLE"       ]] && forward+=(--title       "$TITLE")
[[ -n "$CATEGORY"    ]] && forward+=(--category    "$CATEGORY")
[[ -n "$PRIVACY"     ]] && forward+=(--privacy     "$PRIVACY")
[[ -n "$TAGS"        ]] && forward+=(--tags        "$TAGS")
(( DRY_RUN )) && forward+=(--dry-run)
(( VERBOSE )) && forward+=(--verbose)

vlog "FORWARD    : $(print_cmd "${forward[@]}")"

# ============================================================
# Upload clips
# ============================================================
i=0
total=${#clip_files[@]}
for f in "${clip_files[@]}"; do
  i=$((i + 1))
  base="$(basename -- "$f")"
  log "Upload ${i}/${total}: $base"

  run_child "$PYTHON" "$UPLOADER_PY" --file "$f" "${forward[@]}" \
    || die "upload failed for: $base (see $LOG_FILE for details)"
done

log "Uploads complete → moving recording files to In Process…"

move_args=()
(( DRY_RUN )) && move_args+=(--dry-run)
move_args+=(--source-dir "$SOURCE_DIR" "$STAMP")

run_child "$MOVER_SH" "${move_args[@]}" \
  || die "move script failed (see $LOG_FILE for details)"

log "DONE"
