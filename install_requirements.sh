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
#   - If venv/.setup_complete exists, Python/venv setup is skipped.
#   - Otherwise:
#       - Ensure a pyenv-managed Python 3 is available
#       - Ensure virtualenv is installed
#       - Create ./venv
#       - Install ./requirements.txt into ./venv
#       - Write marker file venv/.setup_complete
#
# IPF config directory setup (always runs)
#   - Ensure ~/.config/ipf-scripts exists
#   - Ensure permissions are 700 (owner-only)
#   - Log whether expected OAuth files exist (no file creation)
#
# CLI wrapper setup (always runs)
#   - Ensure ./cli wrappers are executable
#   - Ensure ~/.local/bin exists and is on PATH (logs guidance if not)
#   - Symlink wrappers from repo ./cli into ~/.local/bin so you can run:
#       ipf-upload-video, ipf-slice-clips, etc.
#
# Shell env snippet (PATH enablement)
#   - This repo does NOT auto-edit shell rc files.
#   - A helper snippet lives at: ./shell/ipf-scripts-env.sh
#   - The installer logs instructions to copy it to:
#       ~/.config/ipf-scripts/env.sh
#     and then source that from ~/.zshrc / ~/.bashrc.
#
# Notes
#   - This script should be safe to re-run many times (idempotent).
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
REQUIRED_BREW_PACKAGES=(
  jq
  ffmpeg
  pyenv
)

REQUIRED_COMMANDS=(
  jq
  ffmpeg
  ffprobe
  pyenv
)

VENV_DIR="venv"
VENV_MARKER="${VENV_DIR}/.setup_complete"
REQ_FILE="requirements.txt"

# ----------------------------
# IPF scripts config (YouTube OAuth)
# ----------------------------
IPF_CONFIG_DIR="$HOME/.config/ipf-scripts"
YOUTUBE_CLIENT_SECRETS="$IPF_CONFIG_DIR/youtube-client-secrets.json"
YOUTUBE_TOKEN_FILE="$IPF_CONFIG_DIR/youtube-token.json"

# ----------------------------
# CLI wrappers (repo ./cli -> ~/.local/bin)
# ----------------------------
LOCAL_BIN_DIR="$HOME/.local/bin"
REPO_CLI_DIR="" # computed at runtime

# ----------------------------
# Shell env snippet (repo ./shell -> copy to ~/.config/ipf-scripts/env.sh)
# ----------------------------
REPO_SHELL_ENV_FILE="" # computed at runtime

# ----------------------------
# Helpers
# ----------------------------
have_cmd() { command -v "$1" >/dev/null 2>&1; }

latest_pyenv_python3() {
  pyenv install -l \
    | sed 's/^[[:space:]]*//' \
    | awk '$0 ~ /^3\.[0-9]+\.[0-9]+$/ { print }' \
    | sort -V \
    | tail -n 1
}

dir_mode_macos() {
  stat -f '%Lp' "$1" 2>/dev/null || true
}

# Resolve repo root (directory containing this script).
# Assumes install_requirements.sh lives at repo root (as in your project).
repo_root() {
  local script_dir
  script_dir="$(
    CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd
  )"
  printf '%s\n' "$script_dir"
}

# ----------------------------
# State
# ----------------------------
SKIP_VENV_SETUP=0

# ============================================================
# Phase 1: Homebrew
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
# Phase 2: Brew packages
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
# Phase 3: Check existing venv setup
# ============================================================
check_existing_setup() {
  phase "PHASE 3: Check existing setup"

  if [[ -f "$VENV_MARKER" ]]; then
    ok "Virtualenv already set up (marker found): $VENV_MARKER"
    log "Skipping Python/venv setup."
    SKIP_VENV_SETUP=1
  else
    ok "No venv marker found; Python/venv setup will run"
  fi
}

# ============================================================
# Phase 4: pyenv initialization
# ============================================================
init_pyenv_for_script() {
  phase "PHASE 4: Initialize pyenv for this script"

  export PYENV_ROOT="${PYENV_ROOT:-"$HOME/.pyenv"}"
  export PATH="$PYENV_ROOT/bin:$PATH"

  have_cmd pyenv || die "pyenv not found on PATH"

  eval "$(pyenv init - bash)"
  ok "pyenv initialized for this shell"
}

# ============================================================
# Phase 5: Python via pyenv
# ============================================================
ensure_pyenv_python3() {
  phase "PHASE 5: Ensure pyenv Python 3"

  local shim_python="${PYENV_ROOT}/shims/python"

  if [[ -x "$shim_python" ]]; then
    local v
    v="$("$shim_python" -V 2>&1 || true)"
    if [[ "$v" == Python\ 3* ]]; then
      ok "pyenv shim python is already Python 3: $v"
      return 0
    fi
  fi

  log "Determining latest stable Python 3 from pyenv..."
  local latest
  latest="$(latest_pyenv_python3)"
  [[ -n "$latest" ]] || die "Could not determine latest Python 3 version"

  log "Installing Python $latest via pyenv (if needed)..."
  pyenv install -s "$latest"
  pyenv global "$latest"
  pyenv rehash

  local vv
  vv="$(python -V 2>&1 || true)"
  [[ "$vv" == Python\ 3* ]] || die "Expected Python 3, got: $vv"
  ok "Using: $vv"
}

# ============================================================
# Phase 6: pip + virtualenv
# ============================================================
ensure_virtualenv_installed() {
  phase "PHASE 6: Ensure pip + virtualenv"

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
# Phase 7: venv + requirements
# ============================================================
ensure_venv_and_requirements() {
  phase "PHASE 7: Create venv and install requirements"

  if [[ -x "${VENV_DIR}/bin/python" ]]; then
    ok "venv exists: ${VENV_DIR}/"
  else
    log "Creating venv at: ${VENV_DIR}/"
    python -m virtualenv "$VENV_DIR"
    ok "venv created"
  fi

  if [[ -f "$REQ_FILE" ]]; then
    log "Installing requirements from: $REQ_FILE"
    "${VENV_DIR}/bin/pip" install -r "$REQ_FILE"
    ok "requirements installed"
  else
    warn "No $REQ_FILE found — skipping pip install -r"
  fi

  {
    echo "setup_complete=1"
    echo "timestamp=$(ts)"
    echo "python=$("${VENV_DIR}/bin/python" -V 2>&1 || true)"
    echo "pip=$("${VENV_DIR}/bin/pip" -V 2>&1 || true)"
  } > "$VENV_MARKER"

  ok "Wrote marker: $VENV_MARKER"
}

# ============================================================
# Phase 8: IPF config directory + OAuth file checks
# ============================================================
check_ipf_youtube_config() {
  phase "PHASE 8: IPF YouTube config"

  if [[ -d "$IPF_CONFIG_DIR" ]]; then
    ok "Config directory exists: $IPF_CONFIG_DIR"
  else
    log "Creating config directory: $IPF_CONFIG_DIR"
    mkdir -p "$IPF_CONFIG_DIR"
    ok "Created config directory"
  fi

  local perms
  perms="$(dir_mode_macos "$IPF_CONFIG_DIR")"
  if [[ "$perms" == "700" ]]; then
    ok "Config directory permissions are correct (700)"
  else
    warn "Config directory permissions are ${perms:-unknown} (expected 700)"
    chmod 700 "$IPF_CONFIG_DIR"
    ok "Permissions corrected to 700"
  fi

  if [[ -f "$YOUTUBE_CLIENT_SECRETS" ]]; then
    ok "Found YouTube client secrets"
  else
    warn "Missing YouTube client secrets:"
    warn "  $YOUTUBE_CLIENT_SECRETS"
    log  "Download from Bitwarden and place it at this path."
  fi

  if [[ -f "$YOUTUBE_TOKEN_FILE" ]]; then
    ok "Found YouTube OAuth token"
  else
    warn "YouTube OAuth token not found:"
    warn "  $YOUTUBE_TOKEN_FILE"
    log  "Generate it by running:"
    log  "  ipf-upload-video --file <video> --description <desc> --dry-run"
    log  "Log in as the YouTube channel owner when prompted."
  fi
}

# ============================================================
# Phase 9: CLI wrappers (repo ./cli -> ~/.local/bin)
# ============================================================
setup_cli_wrappers() {
  phase "PHASE 9: CLI wrappers"

  local root
  root="$(repo_root)"

  REPO_CLI_DIR="$root/cli"

  if [[ -d "$REPO_CLI_DIR" ]]; then
    ok "Repo cli directory found: $REPO_CLI_DIR"
  else
    warn "Repo cli directory not found: $REPO_CLI_DIR"
    log  "Create it and add wrappers like: $REPO_CLI_DIR/ipf-upload-video"
    return 0
  fi

  # Ensure local bin exists
  if [[ -d "$LOCAL_BIN_DIR" ]]; then
    ok "Local bin directory exists: $LOCAL_BIN_DIR"
  else
    log "Creating local bin directory: $LOCAL_BIN_DIR"
    mkdir -p "$LOCAL_BIN_DIR"
    ok "Created local bin directory"
  fi

  # Best-effort permission hardening (not fatal)
  chmod 700 "$LOCAL_BIN_DIR" 2>/dev/null || true

  # Ensure wrappers are executable + symlink them into ~/.local/bin
  shopt -s nullglob
  local wrappers=("$REPO_CLI_DIR"/ipf-*)
  shopt -u nullglob

  if [[ "${#wrappers[@]}" -eq 0 ]]; then
    warn "No wrappers found in $REPO_CLI_DIR (expected files named ipf-*)"
    log  "Example: create $REPO_CLI_DIR/ipf-upload-video and $REPO_CLI_DIR/ipf-slice-clips"
    return 0
  fi

  for w in "${wrappers[@]}"; do
    local name
    name="$(basename "$w")"

    # Ensure executable bit (idempotent)
    if [[ -x "$w" ]]; then
      ok "Wrapper is executable: $name"
    else
      log "Marking wrapper executable: $name"
      chmod +x "$w"
      ok "Made executable: $name"
    fi

    # Create/update symlink (idempotent)
    ln -sf "$w" "$LOCAL_BIN_DIR/$name"
    ok "Linked: $LOCAL_BIN_DIR/$name -> $w"
  done

  # Log PATH guidance (we do not edit shell rc files automatically)
  if [[ ":$PATH:" == *":$LOCAL_BIN_DIR:"* ]]; then
    ok "PATH contains $LOCAL_BIN_DIR"
  else
    warn "PATH does not include $LOCAL_BIN_DIR"

    log "To enable IPF command-line tools persistently, run the following ONCE:"
    printf '\n' >&2
    printf '  # 1) Create the env file\n' >&2
    printf '  mkdir -p ~/.config/ipf-scripts\n' >&2
    printf '  cp "%s/shell/ipf-scripts-env.sh" ~/.config/ipf-scripts/env.sh\n' "$(repo_root)" >&2
    printf '\n' >&2
    printf '  # 2) Source it from your shell config (zsh example)\n' >&2
    printf '  echo \'source "$HOME/.config/ipf-scripts/env.sh"\' >> ~/.zshrc\n' >&2
    printf '\n' >&2
    printf '  # 3) Reload your shell\n' >&2
    printf '  source ~/.zshrc\n' >&2
    printf '\n' >&2
    printf 'After this, you can run:\n' >&2
    printf '  ipf-upload-video\n' >&2
    printf '  ipf-slice-clips\n' >&2
  fi
}

# ============================================================
# Phase 10: Final summary
# ============================================================
final_summary() {
  phase "DONE"

  ok "Environment ready"

  if [[ -f "$VENV_MARKER" ]]; then
    ok "venv marker: $VENV_MARKER"
    ok "activate venv: source ${VENV_DIR}/bin/activate"
  else
    warn "venv marker not found"
  fi

  ok "IPF config dir: $IPF_CONFIG_DIR (expected perms 700)"
  ok "CLI wrappers: symlinked into $LOCAL_BIN_DIR (if repo cli wrappers exist)"
}

# ============================================================
# Main
# ============================================================
ensure_brew
ensure_brew_packages
check_existing_setup

if [[ "$SKIP_VENV_SETUP" -eq 0 ]]; then
  init_pyenv_for_script
  ensure_pyenv_python3
  ensure_virtualenv_installed
  ensure_venv_and_requirements
fi

check_ipf_youtube_config
setup_cli_wrappers
final_summary
