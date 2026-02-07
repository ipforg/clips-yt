#!/usr/bin/env bash

prog=${0##*/}

# ============================================================
# upload_recording_clips.sh
# ============================================================
# Upload ALL clip files for a recording, then move related files to "In Process".
#
# You can call it with EITHER:
#   A) A raw recording file path (recommended):
#        upload_recording_clips.sh [flags...] /path/to/raw_recording.mp4
#
#   B) An explicit stamp:
#        upload_recording_clips.sh [flags...] --stamp "YYYY-MM-DD HHH"
#
# Stamp resolution precedence:
#   1) --stamp "YYYY-MM-DD HHH"
#   2) raw recording filename prefix "YYYY-MM-DD HHH"
#   3) raw recording creation time via file-created-stamp.sh
#
# Clip discovery:
#   Finds files in SOURCE_DIR matching:
#     "<STAMP> {<anything>}*.mp4"
#   (This intentionally avoids uploading the raw recording, which typically has no " { ... }" id.)
#
# SOURCE_DIR precedence:
#   1) --source-dir DIR
#   2) .env file (next to this script)
#   3) IPF_RECORDINGS_DIR env var (recommended)
#   4) SOURCE_DIR env var (fallback / legacy)
#   5) directory of the raw recording (if you passed a raw recording file)
#
# Dry-run UX:
#   --dry-run ALWAYS prints what would happen (commands + file list),
#   even if you do NOT pass --verbose.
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
# Minimal .env loader (same dir as script) — respected regardless of CWD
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
# Prefer a non-generic env var name to avoid collisions
SOURCE_DIR="${IPF_RECORDINGS_DIR:-${SOURCE_DIR:-}}"

DRY_RUN=0
VERBOSE=0

DESCRIPTION=""
TIMESTAMPS=""
TITLE=""
CATEGORY=""
PRIVACY=""
TAGS=""

EXPLICIT_STAMP=""
RAW_RECORDING=""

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

# Extract "YYYY-MM-DD HHH" from filename prefix if present.
stamp_from_filename_prefix() {
  local p=$1
  local b
  b="$(basename -- "$p")"
  if [[ "$b" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]H[0-9]{2}) ]]; then
    printf '%s\n' "${BASH_REMATCH[1]}"
    return 0
  fi
  return 1
}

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

stamp_from_creation_time() {
  local file=$1
  local stampper
  stampper="$(resolve_stampper)" || return 1
  "$stampper" "$file"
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

# Logging:
# - default: concise lines
# - verbose: timestamps + extra detail
log() {
  if (( VERBOSE )); then
    printf '[%s] %s\n' "$(date +'%F %T')" "$*"
  else
    printf '%s\n' "$*"
  fi
}
vlog() { (( VERBOSE )) && log "$@"; }

# Always show the command in dry-run (even without --verbose).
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

  mkdir -p "$CONFIG_DIR" >/dev/null 2>&1 || true
  {
    echo "------------------------------------------------------------"
    echo "$(date +'%F %T') | RUN: $(print_cmd "${cmd[@]}")"
  } >>"$LOG_FILE"

  "${cmd[@]}" >>"$LOG_FILE" 2>&1
}

# Find clip files for stamp (sorted).
# We only match files that contain " {" to avoid uploading the raw recording.
find_clip_files() {
  local dir=$1
  local stamp=$2

  local -a clips=()
  while IFS= read -r -d '' f; do
    clips+=("$f")
  done < <(
    find "$dir" -maxdepth 1 -type f -name "${stamp} {*}*.mp4" -print0 2>/dev/null
  )

  ((${#clips[@]} > 0)) || return 1

  IFS=$'\n' clips=($(printf '%s\n' "${clips[@]}" | sort))
  unset IFS

  printf '%s\0' "${clips[@]}"
}

usage() {
  cat >&2 <<'EOF'
Usage:
  # Preferred: pass the RAW recording file, stamp inferred automatically
  upload_recording_clips.sh [upload_video flags...] [--source-dir DIR] [--stamp "YYYY-MM-DD HHH"] <raw_recording.mp4>

  # Or: pass just a stamp (clip discovery happens in --source-dir / env dir)
  upload_recording_clips.sh [upload_video flags...] [--source-dir DIR] --stamp "YYYY-MM-DD HHH"

Upload flags (forwarded to upload_video.py):
  --description TEXT
  --timestamps  TEXT
  --title       TEXT
  --category    <VideoCategory enum name>
  --privacy     public|unlisted|private
  --tags        "comma,separated,tags"
  --dry-run
  --verbose

Bulk flags:
  --source-dir DIR       Directory containing clips (and typically your raw recording)
  --stamp "YYYY-MM-DD HHH"
                         Use a specific stamp (overrides inference)

Stamp inference (when raw recording is provided and --stamp omitted):
  1) filename prefix "YYYY-MM-DD HHH"
  2) file creation time (file-created-stamp.sh)

Dry-run UX:
  --dry-run prints planned actions even without --verbose.
  Without --verbose, real runs capture uploader output to:
    ~/.config/ipf-scripts/upload_recording_clips.log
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

    --stamp)
      shift
      [[ $# -gt 0 ]] || die "--stamp requires a value"
      EXPLICIT_STAMP="$1"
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

if ((${#args[@]} > 1)); then
  usage
  die "expected at most one positional argument: <raw_recording.mp4>"
fi

if ((${#args[@]} == 1)); then
  RAW_RECORDING="${args[0]}"
fi

# Validate stamp if explicitly provided
if [[ -n "$EXPLICIT_STAMP" ]]; then
  stamp_is_valid "$EXPLICIT_STAMP" || die "invalid --stamp '$EXPLICIT_STAMP' (expected: YYYY-MM-DD HHH)"
fi

# Basic checks on sibling scripts
need_file "$UPLOADER_PY"
need_exe "$MOVER_SH"

# ============================================================
# Resolve STAMP + SOURCE_DIR
# ============================================================
STAMP=""

if [[ -n "$EXPLICIT_STAMP" ]]; then
  STAMP="$EXPLICIT_STAMP"
else
  if [[ -n "$RAW_RECORDING" ]]; then
    [[ -f "$RAW_RECORDING" ]] || die "raw recording not found: $RAW_RECORDING"

    # 1) From filename prefix
    if STAMP="$(stamp_from_filename_prefix "$RAW_RECORDING")"; then
      :
    else
      # 2) From creation time
      STAMP="$(stamp_from_creation_time "$RAW_RECORDING")" \
        || die "could not infer stamp (need file-created-stamp.sh). Provide --stamp \"YYYY-MM-DD HHH\" or rename file with a stamp prefix."
    fi
  else
    usage
    die "missing input: provide <raw_recording.mp4> OR use --stamp \"YYYY-MM-DD HHH\""
  fi
fi

# Resolve SOURCE_DIR if still empty:
# - if raw recording provided: default to its directory
if [[ -z "${SOURCE_DIR:-}" && -n "$RAW_RECORDING" ]]; then
  SOURCE_DIR="$(cd -- "$(dirname -- "$RAW_RECORDING")" && pwd)"
fi

[[ -n "${SOURCE_DIR:-}" ]] || die "SOURCE_DIR is not set (use --source-dir, .env, IPF_RECORDINGS_DIR, or pass a raw recording file)"
[[ -d "$SOURCE_DIR" ]] || die "SOURCE_DIR does not exist: $SOURCE_DIR"

# Canonicalize
SOURCE_DIR="$(cd -- "$SOURCE_DIR" && pwd)"

vlog "STAMP        : $STAMP"
vlog "SOURCE_DIR   : $SOURCE_DIR"
vlog "RAW_RECORDING: ${RAW_RECORDING:-<none>}"
vlog "DRY_RUN      : $DRY_RUN"
vlog "VERBOSE      : $VERBOSE"
if (( ! VERBOSE )) && (( ! DRY_RUN )); then
  vlog "LOG_FILE     : $LOG_FILE"
fi

# ============================================================
# Discover clip files
# ============================================================
clip_files=()
while IFS= read -r -d '' f; do
  clip_files+=("$f")
done < <(find_clip_files "$SOURCE_DIR" "$STAMP" || true)

((${#clip_files[@]} > 0)) || die "no clip files found for stamp '$STAMP' in: $SOURCE_DIR"

log "Found ${#clip_files[@]} clip(s) for stamp: $STAMP"
if (( DRY_RUN )); then
  for f in "${clip_files[@]}"; do
    echo "[DRY-RUN] would upload: $(basename -- "$f")"
  done
fi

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

if (( DRY_RUN )); then
  echo "[DRY-RUN] uploader forward flags: $(print_cmd "${forward[@]}")"
fi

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
    || die "upload failed for: $base (see ${LOG_FILE} for details)"
done

log "Uploads complete → moving recording files to In Process…"

move_args=()
(( DRY_RUN )) && move_args+=(--dry-run)
move_args+=(--source-dir "$SOURCE_DIR" "$STAMP")

run_child "$MOVER_SH" "${move_args[@]}" \
  || die "move script failed (see ${LOG_FILE} for details)"

log "DONE"
