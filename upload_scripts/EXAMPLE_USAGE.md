# Example usage (upload_scripts)

This document shows an end-to-end workflow from a **raw recording** to **YouTube uploads** using the scripts in this directory.

It covers two common entry points:

1) **Stamp-first**: you already know the stamp ("YYYY-MM-DD HHH")
2) **File-first**: you have the raw `.mp4` path and want the scripts to infer everything they can

---

## 0) One-time setup

### A) Ensure repo dependencies are installed

From repo root:

```bash
./install_requirements.sh
```

### B) Ensure OAuth files exist

Scripts expect:

```
~/.config/ipf-scripts/youtube-client-secrets.json
~/.config/ipf-scripts/youtube-token.json
```

The token is created automatically the first time you run an upload (non-dry-run).

### C) Define your recordings folder

Recommended env var name:

```bash
# ~/.zshrc
export IPF_RECORDINGS_SOURCE_DIR="$HOME/path/to/your/Recordings"
```

Reload your shell:

```bash
source ~/.zshrc
```

---

## 1) Raw recording → Long-clip NDJSON

```bash
./upload_scripts/extract-long-clips-ndjson.sh "/path/to/recording.json"
```

Produces:

```
/path/to/recording.ndjson
```

---

## 2) NDJSON → Clip MP4 files

### Stamp-first

```bash
./upload_scripts/slice_clips.sh   --source-dir "$IPF_RECORDINGS_SOURCE_DIR"   --stamp "2026-01-31 H14"
```

Dry-run:

```bash
./upload_scripts/slice_clips.sh   --dry-run   --source-dir "$IPF_RECORDINGS_SOURCE_DIR"   --stamp "2026-01-31 H14"
```

---

### File-first

```bash
./upload_scripts/slice_clips.sh   --source-dir "$IPF_RECORDINGS_SOURCE_DIR"   "/path/to/raw_recording.mp4"
```

Force stamp if needed:

```bash
./upload_scripts/slice_clips.sh   --source-dir "$IPF_RECORDINGS_SOURCE_DIR"   --stamp "2026-01-31 H14"   "/path/to/raw_recording.mp4"
```

---

## 3) Clip MP4 files → YouTube upload

### Dry-run

```bash
./upload_scripts/upload_recording_clips.sh   --dry-run   --source-dir "$IPF_RECORDINGS_SOURCE_DIR"   "2026-01-31 H14"
```

### Real upload

```bash
./upload_scripts/upload_recording_clips.sh   --source-dir "$IPF_RECORDINGS_SOURCE_DIR"   --privacy unlisted   --tags "ipf,rohan,satsang"   "2026-01-31 H14"
```

---

## 4) What happens after upload?

Files are moved to:

```
$SOURCE_DIR/In Process/
```

---

## 5) Troubleshooting

**SOURCE_DIR not set**
→ Pass `--source-dir` or set `IPF_RECORDINGS_SOURCE_DIR`

**NDJSON not found**
→ Ensure it matches the stamp or pass `--clips`

**Multiple source videos**
→ Pass the raw video path explicitly

Logs:

```
~/.config/ipf-scripts/upload_recording_clips.log
```
