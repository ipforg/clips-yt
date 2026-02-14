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
# Resolution order:
#   1) If filename begins with "YYYY-MM-DD HHH", use that.
#   2) Otherwise, derive from file creation time (birth time).
#
# Examples:
#   file-created-stamp.sh ./video.mp4
#   file-created-stamp.sh ./*.mp4
# ============================================================

prog=${0##*/}

usage() {
	cat >&2 <<EOF
Usage:
  $prog FILE...

Print the recording stamp (YYYY-MM-DD HHH) for each file.

Resolution order:
  1) Filename prefix "YYYY-MM-DD HHH"
  2) File creation time (birth time)

Examples:
  $prog ./video.mp4
  $prog ./*.mp4
EOF
	exit 2
}

die() {
	echo "ERR: $*" >&2
	exit 1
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
# Main
# ------------------------------------------------------------
main() {
	(($# > 0)) || usage

	local file stamp epoch

	for file in "$@"; do
		[[ -e "$file" ]] || die "not found: $file"

		# ----------------------------------------------------
		# 1) Filename-derived stamp (preferred)
		# ----------------------------------------------------
		if stamp=$(stamp_from_filename "$file"); then
			if (($# == 1)); then
				echo "$stamp"
			else
				printf '%s\t%s\n' "$stamp" "$file"
			fi
			continue
		fi

		# ----------------------------------------------------
		# 2) Creation-time fallback
		# ----------------------------------------------------
		epoch=$(birth_epoch_for_file "$file") \
			|| die "failed to read creation time: $file"

		stamp=$(format_epoch_to_stamp "$epoch")

		if (($# == 1)); then
			echo "$stamp"
		else
			printf '%s\t%s\n' "$stamp" "$file"
		fi
	done
}

main "$@"
