# IPF Scripts

A small, opinionated collection of local automation scripts used by the **Inner Peace Foundation (IPF)**.

The goal of this repo is to provide:

- **Idempotent installs**
- **Predictable local automation**
- **Minimal global system changes**
- **Scripts that work equally well from Terminal, Automator, or CI**

This repository **does not automatically modify your shell environment**. Any environment changes are explicit, reviewable, and opt‑in.

---

## Repository structure

```
.
├─ cli/                # Thin CLI wrappers (entrypoints)
│   ├─ ipf-upload-video
│   └─ ipf-slice-clips
│
├─ scripts/            # Actual implementation scripts
│   ├─ upload_video.py
│   ├─ slice_clips.sh
│   ├─ extract-long-clips-ndjson.sh
│   └─ ...
│
├─ shell/              # Shell snippets (NOT auto-installed)
│   └─ ipf-scripts-env.sh
│
├─ install_requirements.sh
├─ requirements.txt
└─ README.md
```

### Why these names?

- `cli/`  
  Avoids conflicts with tools that assume `bin/` is special (e.g. gitingest, packaging tools).
- `shell/`  
  Makes it explicit that these files **affect shell environment** and must be sourced intentionally.

---

## Installation

From the repository root:

```bash
./install_requirements.sh
```

This installer is **safe to re-run**.

### What the installer DOES

- Installs required tools via Homebrew (if missing)
- Sets up Python + virtualenv (idempotent, marker-based)
- Creates `~/.config/ipf-scripts/` with secure permissions
- Checks for required OAuth files and logs guidance
- Symlinks CLI wrappers into `~/.local/bin`
- Logs *exactly* what manual steps are still required

### What the installer DOES NOT do

- Modify your shell rc files
- Automatically change your PATH
- Create OAuth secrets for you
- Upload any videos

---

## Enabling CLI commands (recommended)

CLI wrappers are symlinked into:

```
~/.local/bin
```

To make these commands available **persistently**, follow these steps **once**.

### 1. Install the environment snippet

```bash
mkdir -p ~/.config/ipf-scripts
cp shell/ipf-scripts-env.sh ~/.config/ipf-scripts/env.sh
```

### 2. Source it from your shell config

**zsh**
```bash
echo 'source "$HOME/.config/ipf-scripts/env.sh"' >> ~/.zshrc
```

**bash**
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
- Idempotent (PATH added once)
- Fully reviewable
- Easy to remove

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
- Recommended permissions: `600`

### Token generation

The token file is created automatically the **first time** you run:

```bash
ipf-upload-video --file <video> --description <text>
```

What happens:

- Browser opens for OAuth
- Log in as the **channel owner**
- Token is saved locally
- Permissions are set to `600`

---

## Automator usage (macOS)

The CLI wrappers are designed to work cleanly with Automator.

### Recommended setup

- Create a **Quick Action**
- Pass selected files as arguments
- Use **Run Shell Script**
- Script:

```bash
ipf-upload-video "$@"
```

or

```bash
ipf-slice-clips "$@"
```

Because wrappers live in `~/.local/bin`, Automator will find them once PATH is enabled via the env snippet.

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
- Verify `ffmpeg`, `jq`, and `pyenv` are available

---

---

## YouTube Upload Pipeline (`upload_scripts/`)

**Branch: `rohan-upload-pipeline`**

Automates the full journey from a recorded satsang to a published YouTube video with thumbnail.

### What it does

```
Google Sheets (Video Production)
  + Google Drive (clip JSONs)
  + PRE-YT sheet (thumbnails)
        ↓
  generate_launch_ndjson.py   → slices clip + builds YouTube metadata
  fetch_thumbnails.py         → downloads selected thumbnail from Drive
  upload_video.py             → uploads to YouTube with thumbnail
        ↓
  YouTube (published video with thumbnail)
```

### Key scripts

| Script | Purpose |
|--------|---------|
| `upload_scripts/generate_launch_ndjson.py` | Reads Video Production sheet + Drive JSONs, outputs NDJSON + meta JSON, optionally triggers thumbnail generation on PRE-YT sheet |
| `upload_scripts/fetch_thumbnails.py` | Reads PRE-YT sheet for selected thumbnail, downloads from Drive, links to clip |
| `upload_scripts/upload_video.py` | Uploads video to YouTube, sets thumbnail |
| `upload_scripts/run_launch_pipeline.sh` | Orchestrates all steps end-to-end |

### Google Drive folders

| Folder | ID | Contents |
|--------|----|----------|
| Backlog clips | `1s2mqvFgHun-rVpoQhclPqrLz38KSVn8H` | 4,847 clip JSONs (backlog) |
| New pipeline clips | `1LSFO1IWmqhhZMBs6kSIXbQgs6bcpTq25` | Live satsang JSONs (growing) |
| Thumbnails | `1sDom3DJ3wFK5BCa38tRP6x9PXuN8wN1M` | Generated thumbnail images |

### Thumbnail system

- Thumbnails generated by n8n flow **#01-E** (`FCr2x0bVkoZBtIke`) via Gemini 2.5 Flash Image
- Flow reads PRE-YT sheet, filters rows where `Create Thumbs = Y`
- Generates 3 thumbnails per clip, writes timestamps back to Thumb 1–6 columns
- `Use Thumb` column (AG) records which thumbnail was selected (e.g. "# 2")
- `fetch_thumbnails.py` converts that selection to a Drive filename and downloads it

### Setup on a new machine

```bash
# 1. Clone and install
git clone https://github.com/Naxxy/ipf-scripts.git
cd ipf-scripts
git checkout rohan-upload-pipeline
./install_requirements.sh

# 2. Credentials (from Bitwarden)
mkdir -p ~/.config/ipf-scripts
cp client_secret.json ~/.config/ipf-scripts/
chmod 600 ~/.config/ipf-scripts/client_secret.json

# 3. First run — browser OAuth opens automatically
python3 upload_scripts/generate_launch_ndjson.py --dry-run --tier A --batch-size 3
```

### Full documentation

- `PROGRESS.md` — architecture, session log, open items, PRE-YT column map
- `BACKLOG_QUALITY_PROCESSING.md` — audio/video quality processing for 4,847 backlog clips (Supertone Clear + FFmpeg)

---

## License

Internal IPF tooling. Not intended as a public library.
