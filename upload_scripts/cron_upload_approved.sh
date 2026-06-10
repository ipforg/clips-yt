#!/usr/bin/env bash
#
# cron_upload_approved.sh — Lock + log wrapper for cron_upload_approved.py
#
# Called by launchd every 15 minutes. Prevents concurrent runs via lock file.
# All real work happens in the Python script.

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"
PYTHON="$REPO_ROOT/venv/bin/python"
CRON_PY="$SCRIPT_DIR/cron_upload_approved.py"

CONFIG_DIR="$HOME/.config/ipf-scripts"
LOCK_FILE="/tmp/ipf-cron-upload.lock"
LOG_FILE="$CONFIG_DIR/cron_upload.log"

mkdir -p "$CONFIG_DIR"

ts() { date +'%F %T'; }

# Lock file guard — prevent concurrent runs
if [ -f "$LOCK_FILE" ]; then
  lock_pid=$(cat "$LOCK_FILE" 2>/dev/null || true)
  if [ -n "$lock_pid" ] && kill -0 "$lock_pid" 2>/dev/null; then
    echo "[$(ts)] Another cron run is active (pid $lock_pid) — exiting" >> "$LOG_FILE"
    exit 0
  fi
  # Stale lock — previous run crashed
  echo "[$(ts)] Removing stale lock (pid $lock_pid)" >> "$LOG_FILE"
  rm -f "$LOCK_FILE"
fi

echo $$ > "$LOCK_FILE"

cleanup() {
  rm -f "$LOCK_FILE"
}
trap cleanup EXIT

# Load .env (same as other scripts in this dir)
if [ -f "$SCRIPT_DIR/.env" ]; then
  set -a
  # shellcheck disable=SC1091
  source "$SCRIPT_DIR/.env"
  set +a
fi

"$PYTHON" "$CRON_PY" 2>&1 | tee -a "$LOG_FILE"
