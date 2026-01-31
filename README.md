# IPF Scripts

A small, opinionated collection of local automation scripts used by the Inner Peace Foundation (IPF).

The goal of this repo is to provide:
- **Idempotent installs**
- **Predictable local automation**
- **Minimal global system changes**
- **Scripts that work equally well from Terminal, Automator, or CI**

This repo intentionally avoids auto-modifying your shell environment. Any required environment changes are explicit and opt-in.

---

## What’s in this repo

### Scripts
Located in `scripts/`:
- Video upload automation (YouTube OAuth)
- NDJSON clip extraction
- Video slicing with ffmpeg
- Audio splitting workflows (Automator-compatible)

### CLI wrappers
Located in `bin/`:
- `ipf-upload-video`
- `ipf-slice-clips`

These wrappers:
- Activate the repo-managed Python virtualenv
- Provide stable entrypoints for Automator, PATH usage, and scripting
- Are symlinked into `~/.local/bin` by the installer

### Installer
- `install_requirements.sh`

Handles:
- Homebrew + required tools
- Python + virtualenv (idempotent)
- IPF config directory creation
- CLI wrapper symlinks
- Logging of any *manual* steps required (PATH, OAuth)

---

## Installation

From the repo root:

```bash
./install_requirements.sh
```

This script is safe to re-run.

It **does not**:
- Modify your shell config
- Modify your PATH
- Create OAuth secrets

Instead, it logs exactly what you need to do next.

---

## Enabling CLI commands (recommended)

The installer will symlink wrappers into:

```
~/.local/bin
```

To make these commands available persistently, follow these steps **once**.

### 1. Install the env script

```bash
mkdir -p ~/.config/ipf-scripts
cp env/ipf-scripts.env.sh ~/.config/ipf-scripts/env.sh
```

### 2. Source it from your shell config

For zsh:

```bash
echo 'source "$HOME/.config/ipf-scripts/env.sh"' >> ~/.zshrc
```

For bash:

```bash
echo 'source "$HOME/.config/ipf-scripts/env.sh"' >> ~/.bashrc
```

### 3. Reload your shell

```bash
source ~/.zshrc   # or ~/.bashrc
```

After this, you can run:

```bash
ipf-upload-video
ipf-slice-clips
```

This approach is:
- Persistent across reboots
- Idempotent (no PATH duplication)
- Fully versioned and reviewable

---

## YouTube OAuth setup

Scripts expect OAuth files at:

```
~/.config/ipf-scripts/
  ├─ youtube-client-secrets.json
  └─ youtube-token.json
```

### Client secrets
- Download from Bitwarden
- Place manually at the path above

### Token generation
The token file is created automatically the first time you run:

```bash
ipf-upload-video --file <video> --description <text>
```

The script will:
- Open a browser for OAuth
- Save the token securely
- Set file permissions to `600`

---

## Automator usage (macOS)

The CLI wrappers are designed to work cleanly with Automator:

- Create a **Quick Action**
- Pass selected files as arguments
- Call:
  ```bash
  ipf-upload-video "$@"
  ```
  or
  ```bash
  ipf-slice-clips "$@"
  ```

Because these wrappers live in `~/.local/bin`, Automator can find them once PATH is enabled via the env script.

---

## Design principles

- Explicit over implicit
- No hidden system mutations
- Re-runnable installers
- Stable CLI entrypoints
- Local-first automation

If something changes your system, it should be:
1. Logged
2. Reviewable
3. Intentional

---

## Troubleshooting

- Re-run `install_requirements.sh` safely at any time
- Check logs in `~/.config/ipf-scripts/`
- Ensure `~/.local/bin` is on PATH
- Verify ffmpeg, jq, and pyenv are available

---

## License

Internal IPF tooling. Not intended as a public library.
