# YouTube Upload Pipeline — Technical Reference

## What this pipeline does

Automatically takes approved clips from Google Sheets, slices the video from source recordings, applies audio/video processing, uploads to YouTube with metadata and thumbnail, and writes the result back to the sheet.

## Data flow

```
0G VDB INGEST (yt_triage_status = "approved")
  + #0-E Polish_AEO_Meta (golden record: timestamps, title, quotes, transcript)
      |
  Find source video on local disk (match by date + hour from file creation metadata)
      |
  Slice clip (hook + main segments from source recording)
      |
  Trim silence (tighten start/end to 0.5s pad before first/after last speech)
      |
  Apply fades + audio normalization (single-pass encode per segment)
      |
  Fetch thumbnail (from PRE-YT sheet -> Drive)
      |
  Upload to YouTube (unlisted, with title/description/tags/thumbnail)
      |
  Write back: 0G VDB INGEST -> "uploaded" + video_id
  Append row: Video Production (64 columns)
  Notify: Telegram message with YouTube link
```

## Scripts involved

| Script | Purpose |
|---|---|
| `cron_upload_approved.py` | Orchestrator. Reads sheets, matches data, calls each step, writes back results. |
| `slice_clips.sh` | Entry point for slicing. Reads NDJSON, resolves source video, delegates to render helper. |
| `helpers/slice_clip_render.sh` | Render pipeline. Slices segments, trims, fades, concatenates hook + main. |
| `helpers/slice_segment.sh` | FFmpeg segment extraction. Stream-copy or re-encode a time range from source. |
| `helpers/fade_clip.sh` | Single-pass fade (in, out, or both) + audio normalization. |
| `helpers/crossfade_clips.sh` | Symmetric crossfade between two clips (used in crossfade transition mode). |
| `helpers/trim_silence.sh` | Detects silence boundaries via ffmpeg silencedetect, trims to 0.5s pad. |
| `fetch_thumbnails.py` | Reads PRE-YT sheet for selected thumbnail, downloads from Drive. |
| `upload_video.py` | YouTube Data API upload. Handles OAuth, metadata, thumbnail set. |

## Encoding philosophy

### Goal: minimize re-encode generations

Every lossy re-encode degrades quality — detail is lost, compression artifacts accumulate, and different block boundary decisions smooth facial features and textures. The pipeline is designed to re-encode each segment **exactly once**, matching the professional standard: source -> one export -> YouTube re-encodes.

### Encoding chain (dip flow — hook + main)

```
Source recording (1920x1080, h264, ~900 kbps, bt709, 25fps CFR)
  |
  +-- Hook segment:
  |     1. slice_segment.sh --copy      -> stream copy (zero loss)
  |     2. trim_silence.sh              -> stream copy (zero loss)
  |     3. fade_clip.sh --mode inout    -> SINGLE RE-ENCODE
  |        (fade-in from black + fade-out to white + compression + loudnorm)
  |
  +-- Main segment:
  |     4. slice_segment.sh --copy      -> stream copy (zero loss)
  |     5. trim_silence.sh              -> stream copy (zero loss)
  |     6. fade_clip.sh --mode inout    -> SINGLE RE-ENCODE
  |        (fade-in from white + fade-out to black + compression + loudnorm)
  |
  +-- hard_concat_two                   -> stream copy (zero loss)
        |
        +-- YouTube upload              -> YouTube re-encodes to VP9/AV1
```

**Total generations: 3** (original OBS encode + our single re-encode + YouTube). This matches what professional YouTubers achieve with NLE software.

### Why not zero re-encodes?

Fades modify pixel values — there's no way to apply a visual fade with stream copy. The audio compression and loudness normalization also require decoding and re-encoding the audio stream. Since we must re-encode for fades anyway, we combine all video and audio processing into that single pass.

### Encoding chain (main-only — no hook)

```
Source -> stream copy extract -> trim (stream copy) -> single re-encode (fade-in + fade-out + normalize) -> upload
```

Same generation count. The fade-in/out are both applied in one FFmpeg pass using `--mode inout`.

## Video encoding settings

All re-encode steps use:

| Setting | Value | Rationale |
|---|---|---|
| Codec | libx264 High profile | YouTube's recommended upload codec. VP9/AV1 uploads actually score worse after YouTube re-encodes (confirmed by independent VMAF testing). |
| CRF | 18 | YouTube's recommended "visually lossless." For our ~900 kbps source, lower CRF would only inflate file size without recovering detail the source already discarded. |
| Preset | slow | Better compression quality per bit. Worth the encode time for 3-minute clips. |
| Pixel format | yuv420p | Required by YouTube. Other subsampling modes cause processing failures. |
| Color metadata | `-colorspace bt709 -color_trc bt709 -color_primaries bt709` | Critical. Without these flags, FFmpeg drops the bt709 tag during re-encoding, causing washed-out colors on YouTube. |
| FPS | 25 CFR | Enforced via `fps` filter (not `-r`). CFR prevents A/V sync drift after YouTube re-encodes. |
| Faststart | `-movflags +faststart` | Moves the moov atom to the start of the file. Speeds up YouTube's initial processing. |

## Audio processing

Applied once per segment during the single re-encode pass (`--normalize` flag):

| Step | Filter | Purpose |
|---|---|---|
| 1. Compression | `acompressor=threshold=-20dB:ratio=3:attack=5:release=50:makeup=2` | Light speech compression. 3:1 ratio is standard for spoken word. Evens out volume from mic distance changes. |
| 2. Loudness normalization | `loudnorm=I=-14:TP=-1.5:LRA=11` | EBU R128 standard. YouTube's recommended target is -14 LUFS. TP=-1.5 prevents clipping. |

**Filter order matters:** compressor runs first to tame dynamic range, then loudnorm normalizes the result. Reversing them would cause loudnorm to adjust levels that the compressor then disrupts.

**Audio bitrate:** 384 kbps AAC stereo at 48 kHz (YouTube's recommended spec).

## Hook selection

`find_hook_timestamps()` in `cron_upload_approved.py`:

1. Reads `quote_candidates` and `social_media_hook` from the golden record
2. Searches the transcript (`corrected_text`) for each quote using fuzzy word matching
3. Returns the timestamp range where the quote appears
4. Minimum hook duration: 10 seconds. If the quote is shorter, extends forward.
5. Maximum hook duration: 20 seconds.
6. **Minimum offset: 25 seconds.** The hook must start at least 25 seconds into the clip. Hooks from the first 25 seconds don't work as teasers — they just replay the beginning of the video after the transition.
7. Clips shorter than 120 seconds don't get a hook.

## Hook-to-main transition

**Mode:** Dip-to-white (configured in SLICE_ENV)

The hook fades out to solid white (0.5s), then the main fades in from white (0.5s). This creates a 1-second white dip between the hook teaser and the main content.

Alternative mode: crossfade (overlapping blend). Set `SLICE_CLIPS_HOOK_TO_MAIN_TRANSITION=crossfade` in SLICE_ENV.

## Silence trimming

`trim_silence.sh` uses ffmpeg's `silencedetect` filter:
- **Threshold:** -35 dB (below this is "silence")
- **Min duration:** 0.3s (ignore brief pauses)
- **Pad:** 0.5s of silence kept before first speech and after last speech
- **Method:** Stream copy (`-c copy`) — zero quality loss

Trimming runs on each segment individually before fading.

## Buffer configuration

Set in `cron_upload_approved.py` -> `SLICE_ENV`:

| Buffer | Value | Purpose |
|---|---|---|
| `CLIP_START_BUFFER_SEC` | 1s | Extra time before clip start timestamp |
| `CLIP_END_BUFFER_SEC` | 1s | Extra time after clip end timestamp |
| `HOOK_START_BUFFER_SEC` | 0s | No buffer before hook (fade-in from black covers the start) |
| `HOOK_END_BUFFER_SEC` | 0.5s | Protects last word of hook from being cut by the fade-out |

## Tag handling

YouTube has a 500-character limit on tags (including description hashtags).

- `upload_video.py` adds 20 default tags from `data/youtube_default_tags.txt` (~351 chars) + creation timestamp tag
- Description template adds hashtags (~53 chars) that count toward the limit
- Custom tags from the golden record (content_pillar, teaching_keywords) are capped at 55 chars total
- `&` is replaced with `and`, `<` and `>` are stripped

## Source video matching

`find_source_video()` in `cron_upload_approved.py`:

OBS recordings don't include the H## hour tag in their filename. The golden record has stamps like `2026-06-06_H09`. Matching works by:
1. First: try direct filename prefix match (e.g., `2026-06-06 H09...`)
2. Fallback: match date prefix, then check file creation timestamp (`st_birthtime`) hour against the H## value

## Credentials

| Credential | Location | Purpose |
|---|---|---|
| Google Sheets (read) | `~/Developer/scripts/ipf-video-pipeline/bridge_token.json` | Read 0G VDB INGEST + #0-E |
| Google Sheets (write) | `~/Developer/scripts/ipf-video-pipeline/sheets_token.json` | Write back upload status |
| Google client secrets | `~/Developer/scripts/ipf-video-pipeline/client_secret.json` | OAuth client ID |
| YouTube OAuth token | `~/.config/ipf-scripts/youtube-token.json` | YouTube upload API |
| YouTube client secrets | `~/.config/ipf-scripts/youtube-client-secrets.json` | YouTube OAuth client |
| Telegram bot token | `~/.config/ipf-scripts/telegram-bot-token.txt` | Post-upload notification |

All credential files should have `600` permissions. Never commit them to git.

## Google Sheets

| Sheet ID | Tabs used | Purpose |
|---|---|---|
| `1rRVGR_vckaZQrzpmiFn1TuOE2Zg5MTWn-WXV4MOOoZY` | `0G VDB INGEST`, `Video Production` | Input (approved clips) and output (upload records) |
| `1g_grBz44E6f8j32VKEa-tIcs7lcUWKjnkdfl5__5Zho` | `#0-E Polish_AEO_Meta` | Golden record metadata (timestamps, titles, quotes, transcript) |

## Running the pipeline

```bash
source venv/bin/activate
python upload_scripts/cron_upload_approved.py
# Logs: ~/.config/ipf-scripts/cron_upload.log
```

Safe to re-run. Already-uploaded clips are marked `uploaded` and skipped.

## Environment

- **Recordings directory:** Set in `upload_scripts/.env` as `IPF_RECORDINGS_SOURCE_DIR`
- **Python:** Uses the repo's venv (`venv/bin/python`)
- **FFmpeg:** System install (Homebrew). Uses `ffmpeg` and `ffprobe` from PATH.

## Best practices reference (YouTube encoding)

These are the standards this pipeline follows, based on YouTube's official documentation and encoding community best practices:

1. **Encode lossy exactly once** before upload. YouTube re-encodes everything — that's unavoidable. Your job is to give YouTube the cleanest possible input.
2. **H.264 High profile** is YouTube's recommended upload codec. VP9/AV1 uploads score worse after YouTube's re-encode in independent testing.
3. **CRF 18** for quality. Don't go lower (e.g., CRF 12) when the source is already compressed — it just inflates file size without recovering lost detail.
4. **384 kbps AAC stereo at 48 kHz** for audio (YouTube's recommendation).
5. **Always tag bt709 color metadata** explicitly. FFmpeg silently drops it during re-encoding otherwise.
6. **Always use CFR** (constant frame rate). VFR causes A/V sync drift after YouTube re-encodes.
7. **Always use `-movflags +faststart`** for MP4 output. Moves the index to the front of the file.
8. **Chain all filters in one `-vf`/`-af`** string. Multiple filters in one command = one encode pass. Separate FFmpeg calls = multiple encode passes = generation loss.
9. **Compressor before loudnorm** in the audio chain. The compressor tames dynamics; loudnorm then targets -14 LUFS on the compressed result.
10. **yuv420p pixel format** is mandatory. Other subsampling modes cause YouTube processing failures.
