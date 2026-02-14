# filepath: file-created-stamp.sh
#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

# ============================================================
# file-created-stamp.sh
# ============================================================
# Prints a recording stamp in the format:
#   YYYY-MM-DD HHH
#
# Default resolution order:
#   1) Filename prefix "YYYY-MM-DD HHH"
#   2) File creation time (birth time)
#
# Options:
#   --strict-filename-only   Only accept filename-derived full stamp; fail otherwise.
#   --creation-only          Only use file creation time; ignore filename.
#   -v, --verbose            Verbose logging to stderr.
#
# Examples:
#   file-created-stamp.sh ./video.mp4
#   file-created-stamp.sh --strict-filename-only ./2026-02-14\ H08\ satsang.mp4
#   file-created-stamp.sh --creation-only -v ./*.mp4
# ============================================================

prog=${0##*/}

usage() {
	cat >&2 <<EOF
Usage:
  $prog [OPTIONS] FILE...

Options:
  --strict-filename-only   Only accept filename-derived full stamp; fail otherwise.
  --creation-only          Only use file creation time (birth time); ignore filename.
  -v, --verbose            Verbose logging to stderr.
  -h, --help               Show help.

Output:
  If one FILE is provided: prints "YYYY-MM-DD HHH"
  If multiple FILEs: prints "STAMP<TAB>FILE" per line.

Examples:
  $prog ./video.mp4
  $prog --strict-filename-only ./2026-02-14\\ H08\\ satsang.mp4
  $prog --creation-only -v ./*.mp4
EOF
	exit 2
}

die() {
	echo "ERR: $*" >&2
	exit 1
}

VERBOSE=0
STRICT_FILENAME_ONLY=0
CREATION_ONLY=0

vlog() {
	((VERBOSE == 1)) || return 0
	echo "INFO: $*" >&2
}

# ------------------------------------------------------------
# Try to extract full stamp from filename
# ------------------------------------------------------------
stamp_from_filename() {
	local file=$1
	local base=${file##*/}

	# Match full stamp only (YYYY-MM-DD HHH)
	if [[ "$base" =~ ^([0-9]{4}-[0-9]{2}-[0-9]{2}\ H[0-9]{2}) ]]; then
		echo "${BASH_REMATCH[1]}"
		return 0
	fi

	return 1
}

validate_stamp() {
	local s=$1
	[[ "$s" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}\ H[0-9]{2}$ ]]
}

# ------------------------------------------------------------
# Convert epoch → stamp
# ------------------------------------------------------------
format_epoch_to_stamp() {
	local epoch=$1
	local stamp

	stamp=$(date -r "$epoch" '+%Y-%m-%d H%H') \
		|| die "failed to format epoch: $epoch"

	echo "$stamp"
}

# ------------------------------------------------------------
# Get birth epoch (macOS + Linux support)
# ------------------------------------------------------------
birth_epoch_for_file() {
	local file=$1
	local epoch=""

	# macOS / BSD
	if stat -f '%SB' -t '%s' "$file" >/dev/null 2>&1; then
		epoch=$(stat -f '%SB' -t '%s' "$file") || return 1
		echo "$epoch"
		return 0
	fi

	# GNU/Linux (if supported)
	if stat -c '%W' "$file" >/dev/null 2>&1; then
		epoch=$(stat -c '%W' "$file") || return 1
		[[ "$epoch" != "-1" ]] || return 1
		echo "$epoch"
		return 0
	fi

	return 1
}

# ------------------------------------------------------------
# Arg parsing
# ------------------------------------------------------------
parse_args() {
	local arg
	while (($# > 0)); do
		arg=$1
		case "$arg" in
			--strict-filename-only)
				STRICT_FILENAME_ONLY=1
				shift
				;;
			--creation-only)
				CREATION_ONLY=1
				shift
				;;
			-v|--verbose)
				VERBOSE=1
				shift
				;;
			-h|--help)
				usage
				;;
			--)
				shift
				break
				;;
			-*)
				die "unknown option: $arg (use --help)"
				;;
			*)
				break
				;;
		esac
	done

	# Remaining are files
	FILES=("$@")

	if ((STRICT_FILENAME_ONLY == 1 && CREATION_ONLY == 1)); then
		die "cannot use --strict-filename-only and --creation-only together"
	fi
}

# ------------------------------------------------------------
# Main
# ------------------------------------------------------------
main() {
	parse_args "$@"
	((${#FILES[@]} > 0)) || usage

	vlog "Options: strict-filename-only=$STRICT_FILENAME_ONLY, creation-only=$CREATION_ONLY, verbose=$VERBOSE"

	local file stamp epoch

	for file in "${FILES[@]}"; do
		[[ -e "$file" ]] || die "not found: $file"

		vlog "Processing: $file"

		stamp=""

		if ((CREATION_ONLY == 1)); then
			vlog "Mode: creation-only (ignoring filename)"
		else
			if stamp=$(stamp_from_filename "$file"); then
				vlog "Derived stamp from filename: $stamp"
			else
				vlog "No full stamp found in filename"
			fi
		fi

		if [[ -n "$stamp" ]]; then
			validate_stamp "$stamp" || die "invalid filename-derived stamp: '$stamp' (expected 'YYYY-MM-DD HHH')"
		else
			if ((STRICT_FILENAME_ONLY == 1)); then
				die "strict mode: filename does not begin with 'YYYY-MM-DD HHH': ${file##*/}"
			fi

			vlog "Falling back to creation time"
			epoch=$(birth_epoch_for_file "$file") || die "failed to read creation time: $file"
			vlog "Birth epoch: $epoch"
			stamp=$(format_epoch_to_stamp "$epoch")
			validate_stamp "$stamp" || die "invalid creation-derived stamp: '$stamp' (expected 'YYYY-MM-DD HHH')"
			vlog "Derived stamp from creation time: $stamp"
		fi

		if ((${#FILES[@]} == 1)); then
			echo "$stamp"
		else
			printf '%s\t%s\n' "$stamp" "$file"
		fi
	done
}

FILES=()
main "$@"
