# Raw recording → clips → YouTube upload (end-to-end)

This is the **full pipeline** from a generated **clips JSON** to NDJSON, then slicing clips from a **raw recording**, then uploading those clips to YouTube.

> This guide shows the exact commands you run.
> It assumes you are running these scripts from **inside** the `upload_scripts/` directory (or that `upload_scripts/` is on your PATH).

---

## 0) Pick your two inputs

You will need:

1) **Clips JSON input** (the file that contains `.clips[]` objects):
- Example: `./some_recording_clips.json`

2) **Raw recording video** (the original recording you want to slice + upload clips from):
- Example:
  - `../mock_data/2025-12-13 intro and through out giood satsang over all.mp4`
  - (or any other raw recording file path)

---

## 1) Extract NDJSON from the clips JSON

This converts:
- `input.json` (with `.clips[]`)  
into
- `input.ndjson` (one JSON object per line, containing `clip_id`, `start`, `end`, `summary`)

### Dry-run
There is no explicit dry-run flag here. To “dry-run”, just run the command and inspect the output file.

### Command
```bash
extract-long-clips-ndjson.sh ./some_recording_clips.json
```

### Output
This writes an `.ndjson` file **next to the input JSON**:
- `./some_recording_clips.ndjson`

---

## 2) Slice clip MP4s from the raw recording (slice_clips.sh)

You can run this with a **raw filename** (recommended), and it will:
- infer the stamp from filename prefix if present (`YYYY-MM-DD HHH ...`)
- otherwise fall back to file creation time (via `file-created-stamp.sh`)
- auto-discover the NDJSON for the inferred stamp in the discovery directory (defaults to current directory, or `--source-dir`)

### 2A) Dry-run (recommended first)
```bash
slice_clips.sh --dry-run --source-dir ../mock_data "../mock_data/2025-12-13 intro and through out giood satsang over all.mp4"
```

### 2B) Real run (creates the clip files)
```bash
slice_clips.sh --source-dir ../mock_data "../mock_data/2025-12-13 intro and through out giood satsang over all.mp4"
```

### Output
Clip files are written into the **same directory as the raw recording**, named like:
- `YYYY-MM-DD HHH {clip_id} <raw recording name>.mp4`

### Log file for debugging
`slice_clips.sh` appends logs to:
- `slice_clips.log` (in the directory you ran it from)

If anything fails, open that file first.

---

## 3) Upload clip files to YouTube (upload_recording_clips.sh)

This uploads **all clips for the recording**, then moves related files into **“In Process”**.

You can call it with:
- a raw recording file path (preferred), OR
- `--stamp "YYYY-MM-DD HHH"`

### 3A) Dry-run (single flag, still prints planned actions)
```bash
upload_recording_clips.sh --dry-run "../mock_data/2025-12-13 intro and through out giood satsang over all.mp4"
```

### 3B) Real run (uploads + moves to In Process)
```bash
upload_recording_clips.sh "../mock_data/2025-12-13 intro and through out giood satsang over all.mp4"
```

### Optional: specify stamp explicitly
```bash
upload_recording_clips.sh --dry-run --stamp "2025-12-13 H08"
upload_recording_clips.sh --stamp "2025-12-13 H08"
```

### Log files for debugging
When NOT running with verbose output, this script captures child output to:
- `~/.config/ipf-scripts/upload_recording_clips.log`

The underlying Python uploader also logs to:
- `~/.config/ipf-scripts/upload_video.log`

If uploads fail, check both logs.

---

## Debug checklist (quick)

If something doesn’t work:

1) **Check the log files**
- `slice_clips.log`
- `~/.config/ipf-scripts/upload_recording_clips.log`
- `~/.config/ipf-scripts/upload_video.log`

2) **Confirm files exist where the scripts expect**
- Raw recording file path is correct
- NDJSON exists for the stamp (or pass it explicitly if needed)

3) **Try the dry-run versions first**
- `slice_clips.sh --dry-run ...`
- `upload_recording_clips.sh --dry-run ...`
