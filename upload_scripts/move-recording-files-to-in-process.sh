#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

prog=${0##*/}

# ============================================================
# CONFIGURATION
# ============================================================

# Prefer a namespaced env var to avoid collisions:
#   IPF_RECORDINGS_SOURCE_DIR
#
# Backwards-compat (optional): if old SOURCE_DIR is set, we still accept it.
SOURCE_DIR="${IPF_RECORDINGS_SOURCE_DIR:-${SOURCE_DIR:-}}"

# Absolute path to this script's directory (stable, even via symlinks)
SCRIPT_DIR="$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Optional .env override (same dir as script)
ENV_FILE="$SCRIPT_DIR/.env"
if [[ -f "$ENV_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$ENV_FILE"
  set +a
fi

# Re-apply env precedence after .env load (so .env can set either var)
SOURCE_DIR="${SOURCE_DIR:-${IPF_RECORDINGS_SOURCE_DIR:-}}"

# Prefer helper script next to this script, else fall back to PATH
STAMPPER="$SCRIPT_DIR/file-created-stamp.sh"
if [[ -x "$STAMPPER" ]]; then
  :
elif command -v file-created-stamp.sh >/dev/null 2>&1; then
  STAMPPER="$(command -v file-created-stamp.sh)"
else
  STAMPPER=""
fi

# ============================================================
# USAGE
# ============================================================

usage() {
  cat <<-EOF
Usage:
  $prog [--dry-run] [--source-dir DIR] "YYYY-MM-DD HHH"

Moves matching files into:
  "\$SOURCE_DIR/In Process"

Config precedence for SOURCE_DIR:
  1) --source-dir flag
  2) .env file (next to this script)
  3) IPF_RECORDINGS_SOURCE_DIR (preferred)
  4) SOURCE_DIR (legacy)

Flags:
  --dry-run           Show actions without executing
  --source-dir DIR    Override SOURCE_DIR explicitly
EOF
}

die() {
  echo "$prog: $*" >&2
  exit 1
}

need_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "missing required command: $1"
}

stamp_is_valid() {
  local stamp=$1
  [[ $stamp =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}[[:space:]]H[0-9]{2}$ ]]
}

created_stamp_for_file() {
  local file=$1
  "$STAMPPER" "$file"
}

is_mp4_type() {
  local file=$1
  local mime

  if command -v file >/dev/null 2>&1; then
    mime=$(file -b --mime-type -- "$file" || true)
    [[ $mime == "video/mp4" ]]
  else
    [[ ${file,,} == *.mp4 ]]
  fi
}

DRY_RUN=0

log_cmd() {
  if ((DRY_RUN)); then
    printf '[DRY-RUN] %s\n' "$*"
  else
    printf '%s\n' "$*"
  fi
}

safe_mkdir() {
  local dir=$1
  if [[ -d "$dir" ]]; then
    return
  fi

  log_cmd "mkdir -p $dir"
  ((DRY_RUN)) || mkdir -p -- "$dir"
}

safe_move() {
  local src=$1
  local dest_dir=$2
  local base target i

  base=$(basename "$src")
  target="$dest_dir/$base"

  if [[ ! -e "$target" ]]; then
    log_cmd "mv -- $src $target"
    ((DRY_RUN)) || mv -- "$src" "$target"
    return
  fi

  i=1
  while [[ -e "$dest_dir/$base.$i" ]]; do
    i=$((i + 1))
  done

  target="$dest_dir/$base.$i"
  log_cmd "mv -- $src $target"
  ((DRY_RUN)) || mv -- "$src" "$target"
}

# ============================================================
# MAIN
# ============================================================

main() {
  local args=()

  while (($#)); do
    case $1 in
      --dry-run)
        DRY_RUN=1
        shift
        ;;

      --source-dir)
        shift
        [[ $# -gt 0 ]] || die "--source-dir requires a value"
        SOURCE_DIR=$1
        shift
        ;;

      -h|--help)
        usage
        exit 0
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

  [[ -n ${STAMPPER:-} ]] || die "cannot find helper: file-created-stamp.sh (expected in $SCRIPT_DIR or in PATH)"

  local input_stamp=${args[0]}
  stamp_is_valid "$input_stamp" || die "invalid stamp '$input_stamp'"

  [[ -n "${SOURCE_DIR:-}" ]] || die "SOURCE_DIR is not set (use --source-dir, or set IPF_RECORDINGS_SOURCE_DIR, or set it in $ENV_FILE)"
  [[ -d "$SOURCE_DIR" ]] || die "SOURCE_DIR does not exist: $SOURCE_DIR"

  local in_process_dir="$SOURCE_DIR/In Process"
  safe_mkdir "$in_process_dir"

  need_cmd find
  need_cmd mv
  need_cmd uname
  need_cmd stat
  need_cmd date

  local input_date=${input_stamp%% *}
  local moved_any=0

  # --------------------------------------------------------
  # 1) Hour-stamped files where creation stamp != input
  # --------------------------------------------------------

  local p1_datehour="$input_date H??*"

  while IFS= read -r -d '' f; do
    local cstamp
    cstamp=$(created_stamp_for_file "$f") || die "stamp read failed: $f"

    if [[ $cstamp != "$input_stamp" ]]; then
      safe_move "$f" "$in_process_dir"
      moved_any=1
    fi
  done < <(
    find "$SOURCE_DIR" -maxdepth 1 -type f \
      \( -name "$p1_datehour.mp4" -o -name "$p1_datehour.ndjson" -o -name "$p1_datehour.json" \) \
      -print0
  )

  # --------------------------------------------------------
  # 2) Date-only MP4-type files where stamp == input
  # --------------------------------------------------------

  while IFS= read -r -d '' f; do
    local base cstamp

    base=$(basename "$f")
    if [[ $base == "$input_date H"??* ]]; then
      continue
    fi

    if ! is_mp4_type "$f"; then
      continue
    fi

    cstamp=$(created_stamp_for_file "$f") || die "stamp read failed: $f"

    if [[ $cstamp == "$input_stamp" ]]; then
      safe_move "$f" "$in_process_dir"
      moved_any=1
    fi
  done < <(
    find "$SOURCE_DIR" -maxdepth 1 -type f -name "$input_date*" -print0
  )

  if ((moved_any == 0)); then
    ((DRY_RUN)) && echo "[DRY-RUN] No files would be moved."
    exit 3
  fi
}

main "$@"
