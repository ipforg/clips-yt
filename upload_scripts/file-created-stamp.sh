#!/usr/bin/env bash
set -euo pipefail
IFS=$'\n\t'

prog=${0##*/}

usage() {
	cat <<-EOF
	Usage:
	  $prog FILE...

	Print the file creation time (birth time) as a timestamp:
	  YYYY-MM-DD HHH

	Examples:
	  $prog ./video.mp4
	  $prog ./*.mp4
	EOF
}

die() {
	echo "$prog: $*" >&2
	exit 1
}

format_epoch_to_stamp() {
	local epoch=$1
	local stamp

	case $(uname -s) in
	Darwin)
		stamp=$(date -r "$epoch" '+%Y-%m-%d H%H')
		;;
	Linux)
		stamp=$(date -d "@$epoch" '+%Y-%m-%d H%H')
		;;
	*)
		die "unsupported OS: $(uname -s)"
		;;
	esac

	echo "$stamp"
}

birth_epoch_for_file() {
	local file=$1
	local epoch

	case $(uname -s) in
	Darwin)
		# %B: birth time in seconds since epoch
		epoch=$(stat -f '%B' "$file") || return 1
		;;
	Linux)
		# %W: birth time in seconds since epoch, -1 if unknown
		epoch=$(stat -c '%W' "$file") || return 1
		;;
	*)
		return 1
		;;
	esac

	echo "$epoch"
}

main() {
	if (($# == 0)); then
		usage
		exit 2
	fi

	local file epoch stamp

	for file in "$@"; do
		if [[ ! -e "$file" ]]; then
			die "not found: $file"
		fi

		epoch=$(birth_epoch_for_file "$file") || die "failed to read creation time: $file"

		# GNU stat returns -1 when birth time is unavailable (common on some FS).
		if [[ $epoch == "-1" || $epoch == "0" ]]; then
			die "creation time not available for: $file"
		fi
		if ! [[ $epoch =~ ^[0-9]+$ ]]; then
			die "unexpected creation time value '$epoch' for: $file"
		fi

		stamp=$(format_epoch_to_stamp "$epoch")

		if (($# == 1)); then
			echo "$stamp"
		else
			printf '%s\t%s\n' "$stamp" "$file"
		fi
	done
}

main "$@"
