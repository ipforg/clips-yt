#!/usr/bin/env bash
set -Eeuo pipefail

# ============================================================
# install_requirements.sh
# ============================================================
# Purpose
#   Install required tools (via Homebrew) and set up a Python virtual
#   environment (via pyenv) in an idempotent way.
#
# Installs (if missing)
#   - brew (Homebrew)
#   - jq
#   - ffmpeg (includes ffprobe on most installs, but we still verify)
#   - ffprobe (verified as a required command)
#   - pyenv
#
# Python / venv setup (idempotent)
#   - If venv/.setup_complete exists, the Python/venv setup is skipped.
#   - Otherwise:
#       - Ensure a pyenv-managed Python 3 is available (install latest 3.x if needed)
#       - Ensure virtualenv is installed (via pip from that Python)
#       - Create ./venv
#       - Install ./requirements.txt into ./venv
#       - Write marker file venv/.setup_complete
#
# Update hint
#   If everything is already present and venv is set up, the script prints the
#   command to update packages and exits without changes.
# ============================================================

# ----------------------------
# Logging helpers
# ----------------------------
ts()   { date +'%F %T'; }
hr()   { printf '────────────────────────────────────────────────────────\n' >&2; }
phase(){ hr; printf '[%s] %s\n' "$(ts)" "$*" >&2; hr; }
log()  { printf '[%s] %s\n' "$(ts)" "$*" >&2; }
ok()   { printf '[%s] OK: %s\n' "$(ts)" "$*" >&2; }
warn() { printf '[%s] WARN: %s\n' "$(ts)" "$*" >&2; }
die()  { printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2; exit 1; }

on_err() {
  local code=$?
  local line=$1
  printf '\n[%s] ERR: Unexpected failure (exit %s) at line %s\n' "$(ts)" "$code" "$line" >&2
  exit "$code"
}
trap 'on_err $LINENO' ERR

# ----------------------------
# Data: required tools / packages
# ----------------------------
# Brew packages we want installed.
REQUIRED_BREW_PACKAGES=(
  jq
  ffmpeg
  pyenv
)

# Commands we expect to be available after installs.
# Note: ffprobe is usually bundled with ffmpeg, but we validate it explicitly.
REQUIRED_COMMANDS=(
  jq
  ffmpeg
  ffprobe
  pyenv
)

# Marker file: if present, we do not re-run Python/venv setup.
VENV_DIR="venv"
VENV_MARKER="${VENV_DIR}/.setup_complete"
REQ_FILE="requirements.txt"

# ----------------------------
# Helpers
# ----------------------------
have_cmd() { command -v "$1" >/dev/null 2>&1; }

# Find latest stable CPython 3.x.y from `pyenv install -l`
latest_pyenv_python3() {
  pyenv install -l \
    | sed 's/^[[:space:]]*//' \
    | awk '$0 ~ /^3\.[0-9]+\.[0-9]+$/ { print }' \
    | sort -V \
    | tail -n 1
}

# ============================================================
# Phase: Homebrew
# ============================================================
ensure_brew() {
  phase "PHASE 1: Homebrew"

  if ! have_cmd brew; then
    warn "Homebrew not found"
    log "Installing Homebrew..."
    NONINTERACTIVE=1 /bin/bash -c \
      "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
    ok "Homebrew installed"
  else
    ok "Homebrew found"
  fi

  have_cmd brew || die "brew not available after install"
}

# ============================================================
# Phase: Brew packages
# ============================================================
ensure_brew_packages() {
  phase "PHASE 2: Brew packages"

  local missing=()
  for pkg in "${REQUIRED_BREW_PACKAGES[@]}"; do
    if have_cmd "$pkg"; then
      ok "Found: $pkg"
    else
      warn "Missing: $pkg"
      missing+=("$pkg")
    fi
  done

  if [[ "${#missing[@]}" -gt 0 ]]; then
    log "Installing: ${missing[*]}"
    brew install "${missing[@]}"
    ok "Brew installs complete"
  else
    ok "All required brew packages already installed"
  fi

  # Validate that required commands are now available
  log "Validating required commands are available..."
  local cmd_missing=()
  for cmd in "${REQUIRED_COMMANDS[@]}"; do
    if have_cmd "$cmd"; then
      ok "Command available: $cmd"
    else
      warn "Command missing: $cmd"
      cmd_missing+=("$cmd")
    fi
  done

  if [[ "${#cmd_missing[@]}" -gt 0 ]]; then
    die "Required commands still missing after install: ${cmd_missing[*]}"
  fi
}

# ============================================================
# Phase: Fast exit (already set up)
# ============================================================
maybe_exit_if_already_set_up() {
  phase "PHASE 3: Check existing setup"

  if [[ -f "$VENV_MARKER" ]]; then
    ok "Virtualenv already set up (marker found): $VENV_MARKER"
    printf '\n' >&2
    log "To update installed packages, run:"
    printf '\n  brew update && brew upgrade %s\n\n' "${REQUIRED_BREW_PACKAGES[*]}" >&2
    log "No changes made."
    exit 0
  fi

  ok "No venv marker found; Python/venv setup will run"
}

# ============================================================
# Phase: pyenv initialization
# ============================================================
init_pyenv_for_script() {
  phase "PHASE 4: Initialize pyenv for this script"

  # Make pyenv available without requiring user shell config.
  export PYENV_ROOT="${PYENV_ROOT:-"$HOME/.pyenv"}"
  export PATH="$PYENV_ROOT/bin:$PATH"

  have_cmd pyenv || die "pyenv not found on PATH (expected after brew install pyenv)"

  # Initialize shims for this process.
  # shellcheck disable=SC1091
  eval "$(pyenv init - bash)"

  ok "pyenv initialized for this shell"
}

# ============================================================
# Phase: Python via pyenv
# ============================================================
ensure_pyenv_python3() {
  phase "PHASE 5: Ensure pyenv Python 3"

  local shim_python="${PYENV_ROOT}/shims/python"

  # If shim exists and is Python 3, treat as already OK.
  if [[ -x "$shim_python" ]]; then
    local v
    v="$("$shim_python" -V 2>&1 || true)"
    if [[ "$v" == Python\ 3* ]]; then
      ok "pyenv shim python is already Python 3: $v"
      return 0
    fi
    warn "pyenv shim python exists but is not Python 3 (or not working): $v"
  else
    warn "pyenv shim python not found at: $shim_python"
  fi

  log "Determining latest stable Python 3 from pyenv..."
  local latest
  latest="$(latest_pyenv_python3)"
  [[ -n "$latest" ]] || die "Could not determine latest Python 3 version from pyenv"

  ok "Latest Python 3 (pyenv): $latest"

  log "Installing Python $latest via pyenv (skips if already installed)..."
  pyenv install -s "$latest"
  ok "Python $latest present"

  log "Setting pyenv global to $latest..."
  pyenv global "$latest"
  pyenv rehash

  local vv
  vv="$(python -V 2>&1 || true)"
  [[ "$vv" == Python\ 3* ]] || die "Expected Python 3 after pyenv setup, got: $vv"
  ok "Using: $vv"
}

# ============================================================
# Phase: Python tooling (pip + virtualenv)
# ============================================================
ensure_virtualenv_installed() {
  phase "PHASE 6: Ensure pip + virtualenv"

  # These are safe to rerun.
  log "Upgrading pip..."
  python -m pip install --upgrade pip >/dev/null
  ok "pip upgraded"

  if python -m pip show virtualenv >/dev/null 2>&1; then
    ok "virtualenv already installed"
  else
    log "Installing virtualenv..."
    python -m pip install virtualenv
    ok "virtualenv installed"
  fi
}

# ============================================================
# Phase: Create venv + install requirements (idempotent via marker)
# ============================================================
ensure_venv_and_requirements() {
  phase "PHASE 7: Create venv and install requirements"

  # Idempotency guard: once marker exists, we never do this again.
  if [[ -f "$VENV_MARKER" ]]; then
    ok "venv already set up (marker found): $VENV_MARKER"
    return 0
  fi

  # Create venv if missing
  if [[ -x "${VENV_DIR}/bin/python" ]]; then
    ok "venv exists: ${VENV_DIR}/"
  else
    log "Creating venv at: ${VENV_DIR}/"
    python -m virtualenv "$VENV_DIR"
    ok "venv created"
  fi

  # Install requirements if file exists
  if [[ -f "$REQ_FILE" ]]; then
    log "Installing requirements from: $REQ_FILE"
    "${VENV_DIR}/bin/pip" install -r "$REQ_FILE"
    ok "requirements installed"
  else
    warn "No $REQ_FILE found in $(pwd) — skipping pip install -r"
  fi

  # Write marker only after successful setup steps
  {
    echo "setup_complete=1"
    echo "timestamp=$(ts)"
    echo "python=$("${VENV_DIR}/bin/python" -V 2>&1 || true)"
    echo "pip=$("${VENV_DIR}/bin/pip" -V 2>&1 || true)"
  } > "$VENV_MARKER"

  ok "Wrote marker: $VENV_MARKER"
}

# ============================================================
# Phase: Final summary
# ============================================================
final_summary() {
  phase "DONE"

  ok "Requirements installed and environment ready"
  printf '\n' >&2
  log "To update installed packages, run:"
  printf '\n  brew update && brew upgrade %s\n\n' "${REQUIRED_BREW_PACKAGES[*]}" >&2

  if [[ -f "$VENV_MARKER" ]]; then
    ok "venv marker: $VENV_MARKER"
    ok "activate venv: source ${VENV_DIR}/bin/activate"
  else
    warn "venv marker not found (unexpected)"
  fi
}

# ============================================================
# Main
# ============================================================
ensure_brew
ensure_brew_packages
maybe_exit_if_already_set_up

init_pyenv_for_script
ensure_pyenv_python3
ensure_virtualenv_installed
ensure_venv_and_requirements

final_summary
