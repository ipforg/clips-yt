# RAW RECORDING → CLIPS → YOUTUBE (Simple Guide)

This guide walks you through the full process from a **raw satsang recording** to:

1. Fetching the clips JSON  
2. Extracting NDJSON  
3. Slicing clips  
4. Uploading to YouTube  

You do **not** need to manually find or drag JSON files anymore — everything is automated.

---

# Before You Start

You only need **one file**:

👉 The raw satsang recording `.mp4`

Example:

```
2025-12-13 intro and through out giood satsang over all.mp4
```

**Optional:** you *can* pass a clips `.json` directly to `extract-long-clips-ndjson.sh`, but the recommended flow is to pass the raw `.mp4` and let the script locate the correct JSON automatically.

---

# Step 1 — Open Terminal in the Recording Folder

1. Open **Finder**
2. Navigate to the folder containing the recording
3. Right‑click inside the folder
4. Click:

```
Open Terminal at Folder
```

---

# Step 2 — Fetch the Clips JSON

This command will:

- Detect the recording timestamp automatically
- Request the clips JSON from the server
- Save it into the same folder as the recording

## Command

Type:

```
fetch_clips_json.sh
```

Then drag the `.mp4` file into Terminal.

Example:

```
fetch_clips_json.sh 2025-12-13 intro and through out giood satsang over all.mp4
```

Press **Enter**

## Result

You will see a new JSON file appear:

```
2025-12-13 H08 [CLIPS] intro and through out giood satsang over all.json
```

If the clips file already exists, the script will skip automatically.

---

# Step 3 — Extract NDJSON (Primary: use the raw recording)

This converts the clips JSON into slicing instructions.

**Primary workflow:** pass the raw `.mp4`. The script will:
1) derive the stamp from the recording  
2) locate the matching `[CLIPS].json` in the same folder  
3) output the `.ndjson`

## Command (recommended)

Type:

```
extract-long-clips-ndjson.sh
```

Then drag the raw recording `.mp4` into Terminal.

Example:

```
extract-long-clips-ndjson.sh 2025-12-13 intro and through out giood satsang over all.mp4
```

Press **Enter**

## Result

Creates:

```
2025-12-13 H08 [CLIPS] intro and through out giood satsang over all.ndjson
```

## Alternate command (optional: pass JSON directly)

If you already have the clips JSON and want to pass it explicitly:

```
extract-long-clips-ndjson.sh 2025-12-13 H08 [CLIPS] intro and through out giood satsang over all.json
```

Press **Enter**

---

# Step 4 — Slice Clip Videos

This cuts the clips from the raw recording.

## Dry Run (Preview First — Recommended)

Type:

```
slice_clips.sh --dry-run
```

Then drag the raw recording file in:

```
slice_clips.sh --dry-run 2025-12-13 intro and through out giood satsang over all.mp4
```

This previews what will happen without creating files.

## Real Run

Type:

```
slice_clips.sh
```

Drag the raw recording into Terminal:

```
slice_clips.sh 2025-12-13 intro and through out giood satsang over all.mp4
```

Press **Enter**

## Result

Clip videos will be created:

```
2025-12-13 H08 clip_01 intro and through out giood satsang over all.mp4
2025-12-13 H08 clip_02 intro and through out giood satsang over all.mp4
...
```

---

# Step 5 — Upload Clips to YouTube

Uploads all clips associated with the recording.

## Dry Run (Preview Uploads)

Type:

```
upload_recording_clips.sh --dry-run
```

Drag the raw recording into Terminal:

```
upload_recording_clips.sh --dry-run 2025-12-13 intro and through out giood satsang over all.mp4
```

## Real Upload

Type:

```
upload_recording_clips.sh
```

Drag the raw recording into Terminal:

```
upload_recording_clips.sh 2025-12-13 intro and through out giood satsang over all.mp4
```

Press **Enter**

## Result

- Clips upload to YouTube  
- Files move into the **In Process** folder  

---

# Logs (If Something Goes Wrong)

Check these log files:

### Clip slicing
```
slice_clips.log
```

### Upload script
```
~/.config/ipf-scripts/upload_recording_clips.log
```

### YouTube uploader
```
~/.config/ipf-scripts/upload_video.log
```

---

# Quick Summary

| Step | Command |
|------|---------|
| Fetch JSON | `fetch_clips_json.sh <mp4>` |
| Extract NDJSON (recommended) | `extract-long-clips-ndjson.sh <mp4>` |
| Extract NDJSON (optional) | `extract-long-clips-ndjson.sh <json>` |
| Slice clips | `slice_clips.sh <mp4>` |
| Upload clips | `upload_recording_clips.sh <mp4>` |

---

You’re done
