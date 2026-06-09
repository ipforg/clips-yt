# YouTube Upload Pipeline — Progress

## Current Status
**Stage: Ready for end-to-end test on the RECORDING COMPUTER (not this Mac)**

Core pipeline is built and dry-run proven on this Mac. Next step is moving to the recording computer and running one real new video all the way through: slice → thumbnail → upload to YouTube → social media out. Backlog processing (audio/video quality, Supertone Clear batch) is secondary — do NOT start that until the live pipeline is proven.

### Priority order:
1. **PRIMARY** — Get one new live recording through the full pipeline end-to-end on the recording computer
2. **SECONDARY** — Backlog processing (4,847 clips, Supertone Clear batch, LUT, quality_process.sh)

### What needs to happen on the recording computer:
- Clone the git repo (or copy scripts across)
- Install: FFmpeg, Python 3, pip dependencies (`install_requirements.sh`)
- Install Reaper + Supertone Clear (Universal build, same steps as this Mac)
- Run OAuth once in browser (Google + YouTube tokens auto-generate)
- Run `run_launch_pipeline.sh` with a real clip

---

## Architecture — How Everything Connects

### Two clip sources, one visual asset layer

```
┌─────────────────────────────────────────────────────────────────┐
│                     CLIP PIPELINE (technical)                   │
│                                                                 │
│  Recording                                                      │
│    → #01-A/B  (transcribe)                                      │
│    → #0-C     (extract quotes → PRE-YT sheet)                   │
│    → #0-D     (quality gate)                                    │
│    → #0-E     (master/trim)                                     │
│    → #0-G     (ingest to VDB + write JSON)                      │
│         ↓                          ↓                            │
│    BACKLOG JSONs              NEW PIPELINE JSONs                │
│    (4,847 clips)              (113 clips, growing)              │
│    already cut, NO hooks      full pipeline, WILL have hooks    │
└─────────────────────────────────────────────────────────────────┘
                    ↘                ↙
              ┌──────────────────────────┐
              │   OUR BRIDGE SCRIPT      │
              │ generate_launch_ndjson.py │
              └──────────┬───────────────┘
                         ↓
               YouTube upload with:
               - sliced video (from JSON timestamps)
               - thumbnail (from PRE-YT via fetch_thumbnails.py)
               - title/description/tags (from Video Production sheet)

┌─────────────────────────────────────────────────────────────────┐
│              PRE-YT (creative — visual assets)                  │
│                                                                 │
│  Populated by #0-C for EVERY recording (9,561 quote rows)      │
│  One row per notable quote, not per clip                        │
│                                                                 │
│  Per row: AI-suggested meme text, thumb text, image prompts     │
│  Create Thumbs = Y → n8n generates 3-6 thumbnails via Gemini 2.5 Flash Image     │
│  Create Memes = Y  → n8n generates 3 meme images via Gemini 2.5 Flash Image      │
│  Use Thumb / Use Meme = pick the winner                         │
│                                                                 │
│  Feeds: YouTube thumbnails, social media memes, other platforms │
└─────────────────────────────────────────────────────────────────┘
```

### The two clip paths

| | Backlog | New Pipeline |
|---|---|---|
| **Source** | Old recordings processed through adapted backlog clipper | Live satsangs through full pipeline |
| **Drive folder** | `1s2mqvFgHun-rVpoQhclPqrLz38KSVn8H` (4,847 JSONs) | `1LSFO1IWmqhhZMBs6kSIXbQgs6bcpTq25` (113 JSONs, growing) |
| **Hooks** | NO — need hooks added before YouTube upload | YES — pipeline includes hook extraction |
| **What's needed** | Feed back through hook extraction step (not re-clip), then prepend hook to video | Ready for upload via our bridge script |
| **PRE-YT rows** | Already exist (written by #0-C when recordings first processed) | Already exist (written by #0-C) |

### Multiple AI passes — overlapping content generation

Three separate AI processes generate titles, descriptions, and metadata for the same clips:

| AI Pass | Where it writes | What it generates |
|---|---|---|
| **#0-C** (Pre-YT Clip Processor) | PRE-YT sheet | `YT Title AI`, `YT Description AI`, `Meme Text AI`, `Thumb Text AI`, `Thumb Img AI`, `YT TAGS`, `YT CTA` |
| **#0-D/E** (quality gate + mastering) | Video Production sheet | `seo_meta_title`, `title`, `search_phrase`, `atomic_summary`, `teaching_keywords` |
| **#0-G** (JSON output) | Clip JSON files | `seo_meta_title_candidate`, `quote_candidates`, `social_media_hook` |

**PRE-YT's AI+override pattern:** Every AI field has a paired manual column next to it:
- `Meme Text AI` (H) → `Meme Text` (I) — human override
- `Thumb Text AI` (V) → `Thumb Text Prompt` (W) — human override
- `YT Title AI` (AH) → `YT Title` (AI) — human override
- `YT Description AI` (AK) → `YT Description` (AL) — human override

**Current title priority in our bridge script:**
```
Video Production seo_meta_title → JSON seo_meta_title_candidate → Video Production title → "Untitled"
```
Note: PRE-YT's `YT Title AI` is currently NOT used by the bridge script.

---

## What's Been Built

### generate_launch_ndjson.py (`upload_scripts/`)
Bridge script: Video Production sheet + Drive/local JSONs → NDJSON for `slice_clips.sh` + YouTube metadata.

**Core flow:**
1. Reads `Video Production` sheet → filters by tier (A/B/C/S-A/S-B/S-C/hold) + priority
2. Matches each clip to its JSON (local `0g_jsons/` first, then BOTH Drive folders)
3. Extracts timestamps, hook quotes, SEO metadata
4. Outputs `.ndjson` (for ffmpeg slicing) + `_meta.json` (for YouTube upload)
5. Optionally triggers thumbnail generation via `--trigger-thumbnails`

### fetch_thumbnails.py (`upload_scripts/`) — NEW
Fetches generated thumbnails from Drive and links them to clips for upload.

**Flow:**
1. Reads PRE-YT columns: IN Filename (A), Thumb 1–6 (AA–AF), Use Thumb (AG)
2. For each clip in meta JSON, finds matching PRE-YT row by recording date
3. Reads `Use Thumb` value (e.g. "# 2") to identify which thumbnail was selected
4. Searches thumbnail Drive folder for matching image file
5. Downloads to local `{clip_id}_thumb.jpg`
6. Writes `thumbnail_path` into the meta JSON entry

**TODO:** Verify Drive filename matching heuristic against actual generated files.

### upload_video.py (`upload_scripts/`) — UPDATED
- Added `--thumbnail` argument (accepts path to local JPG/PNG)
- Added `youtube.force-ssl` scope (required for `thumbnails.set` API)
- Added `set_thumbnail()` function — calls YouTube API after upload
- **Note:** New scope means existing `youtube-token.json` will need re-auth on first run (automatic via browser)

### run_launch_pipeline.sh (`upload_scripts/`) — UPDATED
- Added Step 4: fetch thumbnails via `fetch_thumbnails.py`
- Upload step now passes `--thumbnail` to `upload_video.py` when available
- Thumbnail fetch failure is non-fatal (WARN, not die)
- Added `--thumb-poll-wait N` flag (seconds to wait for n8n to finish generating)

**Key files:**
- Bridge: `upload_scripts/generate_launch_ndjson.py`
- Thumbnail fetcher: `upload_scripts/fetch_thumbnails.py`
- Orchestrator: `upload_scripts/run_launch_pipeline.sh`
- Uploader: `upload_scripts/upload_video.py`

---

## Thumbnail System

### The n8n flow: #01-E "MM+THB" (MEME/THB 16:9 DONE)

**Flow file:** `/Users/Rohan/Documents/N8N/✅ [LIVE] #01-E 🏞️ [MM+THB] (V9_9) MEME_THB 16_9 DONE.json`
**n8n URL:** `https://n8n.premrohan.net/workflow/FCr2x0bVkoZBtIke`
**Flow ID:** `FCr2x0bVkoZBtIke`

**How it works:**
1. **Trigger:** Manual button (also has cron capability)
2. **Reads from:** Sheet `1g_grBz44E6f8j32VKEa-tIcs7lcUWKjnkdfl5__5Zho`, tab **PRE-YT** (gid: `1539533868`)
3. **Filters:** Rows where `Create Thumbs` = "Y" AND any of Thumb 1–6 are empty or "-"
4. **Handles both:** Thumbnails AND memes (has `isMeme` flag to distinguish)
5. **Generates:** Via Google Generative Language API → `gemini-2.5-flash-image:generateContent`
   - Uses native Gemini image generation (NOT Flux/Replicate — that was the old #01-D)
   - "Nano Banana" = prompt template/technique used within the flow
   - Uploads a reference image to Gemini Files API first, then generates with text+image prompt
   - Outputs base64 → converted to PNG
6. **Outputs to:** Drive folder `1sDom3DJ3wFK5BCa38tRP6x9PXuN8wN1M`
7. **Writes back:** Updates Thumb 1–6 / Meme 1–3 columns on PRE-YT via Google Sheets (matched by `Unique ID`)
8. **Starts processing from row 103** (skips already-done rows at top of sheet)

### ✅ Pipeline is correctly connected

Our bridge script sets `Create Thumbs = Y` on PRE-YT → #01-E reads PRE-YT for `Create Thumbs = Y` → generates thumbnails via Gemini 2.5 Flash → writes back to Thumb 1–6 columns. No mismatch.

**Note:** The earlier #01-D flow ("YT FLUX THUMBNAILS") used Flux Kontext Max on Replicate and read from the dead `FLOW #1-D` tab. #01-E replaced it entirely — uses Gemini 2.5 Flash Image and reads PRE-YT directly.

### PRE-YT column layout (verified 2026-06-08):
- `IN Filename` = column A (index 0)
- `OG Quote` = column G (index 6)
- `Create Memes` = column L (index 11) / Meme 1–3 = cols N–S
- `Create Thumbs` = column Z (index 25)
- Thumb 1–6 = columns AA–AF (indices 26–31)
- `Use Thumb` = column AG (index 32)
- `YT Title AI` = column AH (index 33) / `YT Title` = column AI (index 34)
- `YT Description AI` = column AK (index 36) / `YT Description` = column AL (index 37)
- Full header map: A–BP (68 columns total)

---

## Session Log

### Session 1 (2026-06-08, earlier)
- Discovered PRE-YT is the real thumbnail system, not #1-D (DEAD)
- Rewrote `THUMB_SHEET_TAB`: `"#1-D (DEAD)"` → `"PRE-YT"`
- Rewrote `trigger_thumbnail_rows()`:
  - OLD: appended new rows to #1-D
  - NEW: finds existing rows in PRE-YT by recording date + fuzzy quote match, sets `Create Thumbs` from TODO → Y via `batchUpdate`
- Created this PROGRESS.md

### Session 2 (2026-06-08, evening)
- Updated `~/.claude/settings.json`: `defaultMode: "acceptEdits"`, `python3` auto-allowed
- **Verified PRE-YT column names** — all 3 match code expectations exactly
- **Dry-run test (old folder):** 2/20 matched. Bug found: `--dry-run` didn't guard thumbnail writes. Fixed.
- **Dry-run test (correct folder):** 20/20 matched, 0 skipped. All clips got hooks detected.
- **Dual Drive folder support** — `list_drive_folder()` now searches both backlog + new pipeline folders
- **n8n flow investigation** — initially found #01-D (old, reads dead #1-D tab). Then Rohan identified #01-E as the real flow — confirmed it reads PRE-YT directly. Blocker resolved.
- **Thumbnail → upload integration built:**
  - New `fetch_thumbnails.py` — reads PRE-YT, finds selected thumb, downloads from Drive
  - `upload_video.py` — added `--thumbnail` arg + `set_thumbnail()` + `youtube.force-ssl` scope
  - `run_launch_pipeline.sh` — added Step 4 (fetch thumbnails), passes `--thumbnail` to upload
- **Clarified architecture:** two clip paths (backlog vs new), three AI passes, PRE-YT as visual layer

### Drive folders reference:
| Folder | ID | Contents |
|---|---|---|
| !! #0J 4847 CLIPS.BACKLOG.DONE.JSONS | `1s2mqvFgHun-rVpoQhclPqrLz38KSVn8H` | 4,847 clip JSONs — backlog, already cut, NO hooks |
| #0G.INGESTED-CLIPS IN VDB | `1LSFO1IWmqhhZMBs6kSIXbQgs6bcpTq25` | 113 JSONs — new pipeline (live satsangs), HAS hooks |
| !! FLOW #1D FLUX OUT - THUMBS DONE | `1sDom3DJ3wFK5BCa38tRP6x9PXuN8wN1M` | Generated thumbnail images |
| Local `0g_jsons/` | `~/Developer/scripts/ipf-video-pipeline/0g_jsons` | 101 clips across 58 date-hours |

---

## Open Questions / Next Steps

### 1. ✅ DONE: fetch_thumbnails.py Drive filename matching
**Verified and fixed.** Drive filenames are `2025-10-01_16-44-33_THUMB.jpg` (generation timestamp). PRE-YT Thumb columns contain `01 Oct 25 16:44` (same timestamp, different format). Rewrote `find_drive_file_for_thumb()` to convert PRE-YT timestamp → Drive filename prefix. Tested with real data — conversion is correct.

**Note:** Some older rows have all Thumb columns set to `"-"` (cleared after use). The fetcher will skip those correctly.

### 2. RE-AUTH: upload_video.py token refresh
New `youtube.force-ssl` scope means `youtube-token.json` needs re-auth. Will happen automatically on first run via browser — just be aware.

### 3. BACKLOG: hook extraction for 4,847 clips
Backlog clips are already cut but have no hooks. They need:
- Hook extraction (our script already finds hooks from `quote_candidates` in JSON)
- Hook segment prepended to the video file
- This is a separate processing step before YouTube upload

### 4. DECIDE: title selection across AI passes
Three AI processes generate titles. Need to decide:
- Which source wins? (currently: Video Production → JSON → fallback)
- Should PRE-YT's `YT Title AI` be added as an option?

### 5. BUILD: Automated thumbnail selection + retry

**Agreed plan (2026-06-08):**

The thumbnail workflow currently requires manual review (check 3 generated thumbs, pick best, retry if bad). We're automating this:

1. Bridge script sets `Create Thumbs = Y` automatically on PRE-YT
2. #01-E generates 3 thumbnails via Gemini 2.5 Flash Image
3. **NEW: AI vision reviewer** evaluates all 3 thumbnails:
   - Is text readable and correctly rendered?
   - Is composition suitable for YouTube thumbnail?
   - Pick the best one, or flag all as bad
4. If one passes → set `Use Thumb` on PRE-YT → `fetch_thumbnails.py` downloads it → upload with video
5. If all 3 bad → clear Thumb 1–3 columns (triggers #01-E to regenerate on next poll) → retry once
6. If retry also fails → upload video without thumbnail, flag for manual review

**Key assumptions:**
- Current models (Flash 2.5 / Claude) produce better prompt text than a year ago, so AI-suggested thumbnail text should be more accurate
- Gemini 2.5 Flash Image rendering accuracy is the remaining variable — but 1 good out of 3 (or 6 with retry) is reasonable
- The AI vision reviewer is a simple API call (send 3 images, get back selection + reasoning)

**Decisions still needed:**
- Which model for the vision reviewer? (Claude vision / GPT-4V / other)
- What counts as "good enough" for text rendering quality?
- Should we improve the prompt text generation step first (in #0-C) before automating selection?

**Historical context:** The manual review existed because ~1 year ago AI-generated text on thumbnails was often broken (wrong words, cut off, garbled). The manual step compensated for poor rendering. With improved models this may no longer be necessary for most cases.

### 6. BUILD: Audio + Video Quality Processing for Backlog (and new pipeline)

**Status: DESIGN ONLY — not yet tested or built. Ideas to be validated.**

**Problem:** 4,847 backlog clips have varying quality — dark footage (indoor/outdoor/day/night), inconsistent audio levels, background noise, multiple cameras, two recording locations, spanning multiple years. Modern recordings use an OBS LUT filter and Supertone Clear for noise cancellation, but the backlog has none of this.

#### Understanding: LUT vs Auto-Normalize (they do different things)

A **LUT** is a fixed color lookup table — it transforms colors for a creative look. It does NOT fix exposure. If you feed it dark footage, you get dark footage with different colors. A LUT assumes the input is already properly exposed.

**Auto-normalize** analyzes each frame's histogram and stretches brightness/contrast to use the full range. It fixes exposure automatically. It adapts to whatever the input is — dark, bright, overexposed, underexposed.

**For backlog clips, you need BOTH in order:**
1. Auto-normalize FIRST → fixes exposure to a consistent baseline (handles all the variation)
2. LUT SECOND → applies the professional color grade on top of corrected footage

**For new pipeline clips:** LUT only (OBS already handles exposure in real-time)

**One LUT is enough** — no need for separate day/night LUTs. The auto-normalize step handles lighting variation. The LUT applies the creative look on already-corrected footage.

#### Video processing chain:

**Step 1 — Auto-normalize (fix exposure):**
```bash
ffmpeg -i input.mp4 -vf "normalize=strength=0.8:smoothing=10" output.mp4
```
- Auto-corrects brightness/contrast per-frame using histogram stretching
- Like auto-exposure on a camera — adapts to whatever the footage is
- `smoothing=10` prevents flicker between frames

**Step 2 — LUT (professional color grade):**
```bash
ffmpeg -i input.mp4 -vf "lut3d=file=ipf_standard.cube" output.mp4
```
- Applies the `.cube` LUT from the professional photographer
- This is the same LUT used in OBS for current recordings

**Combined (backlog):**
```bash
ffmpeg -i input.mp4 -vf "normalize=strength=0.8:smoothing=10,lut3d=file=ipf_standard.cube" output.mp4
```

#### Audio processing chain:

**Stage 1 — Noise reduction via Supertone Clear (industry leader, we already have it):**

Clear is a VST plugin, not a command-line tool, so it can't be called from FFmpeg directly. Batch processing approach via **Reaper DAW** ($60 license):

- Reaper has a "Full-speed offline" render mode — processes as fast as CPU allows (typically 10–100x faster than real-time)
- Load Clear as an insert on the master bus
- Script Reaper to batch-render all 4,847 clips through Clear automatically
- Walk away, come back to cleaned audio
- **Fallback:** If Clear glitches at full-speed, Reaper has "1x Offline" mode (real-time speed but still fully automated, no manual intervention)

**NOT TESTED YET.** Need to:
- Confirm Clear works correctly in Reaper's full-speed offline mode (some VSTs don't handle faster-than-realtime)
- Test on one sample clip first
- Check if Reaper's batch scripting can handle 4,847 files unattended

**Research findings (2026-06-09):**

Clear and Reaper are NOT alternatives — Clear is a VST plugin that runs INSIDE Reaper as the host. Reaper provides the batch engine.

**Reaper's Batch File/Item Converter** (`File > Batch File/Item Converter` or `Ctrl+Shift+F`):
- Add all audio files → tick "Use FX" → select FX chain containing Clear → Convert All
- Processes faster than realtime — meters bounce as each file completes
- Can handle thousands of files in one batch

**Render mode choice matters for neural-net plugins like Clear:**
- **Full speed offline** (10-100x RT): fastest, but some plugins produce glitches — automated parameters get "discretized" into coarse steps. Clear uses static knobs (Voice/Ambience/Reverb), no automation, so full-speed SHOULD work. Test with 5 clips first.
- **1x Offline** (realtime speed): disables some DAW features, gives plugin full CPU resources. Safest for neural-net plugins. Fallback if full-speed artifacts appear.
- For static-setting plugins like Clear, **offline render quality = realtime quality**. Reaper's 64-bit internal processing is identical regardless of render speed.

**Practical batch workflow:**
1. Install Clear VST in Reaper
2. Create FX chain preset: Clear (Voice=100%, Ambience=0-10%, Reverb=0-20%)
3. Test on 5 clips: good room, bad room, outdoor — verify no artifacts at full speed
4. Batch File/Item Converter → load all 4,847 clips → apply FX chain → render
5. Output: cleaned WAV files ready for FFmpeg video processing

**Time estimate at 1x offline (worst case):** 4,847 clips × ~2 min avg = ~160 hrs unattended. At full speed: ~10-20x faster = 8-16 hrs.

**Supertone Clear quality context (2025 shootout):**
- Won Production Expert 2025 dialogue noise reduction shootout — led "with some margin" on transient/complex noise
- 3-way separation (voice/ambience/reverb) superior to single-threshold competitors
- Beats iZotope VEA on reverb removal, matches Waves Clarity Vx on noise but surpasses on reverb
- CPU usage now ~30% (down from 100%+ in earlier versions)
- Reviewers: "natural even when pushed hard" — no plasticky/phasey artifacts

**Alternative (if Reaper approach proves too complex):** FFmpeg's `arnndn` filter is an RNN-based denoiser built into FFmpeg. Same neural network approach but significantly lower quality than Clear. Last resort only — we have the industry leader, no reason to downgrade.

**Stage 2 — Loudness normalization (YouTube standard, via FFmpeg):**
```bash
ffmpeg -af "loudnorm=I=-14:TP=-1.5:LRA=11"
```
- EBU R128 loudness normalization — the broadcast/YouTube standard
- `I=-14` — target integrated loudness (-14 LUFS, YouTube's recommended level)
- `TP=-1.5` — true peak limit (prevents clipping)
- Every clip comes out at the same perceived volume regardless of source

**Stage 3 — High-pass filter (via FFmpeg, removes rumble):**
```bash
ffmpeg -af "highpass=f=80"
```
- Cuts frequencies below 80Hz (room rumble, AC hum, wind)

#### Full backlog processing pipeline:

```
Raw backlog clip (varying quality — dark, noisy, inconsistent levels)
  → Video: auto-normalize (fix exposure) → LUT (professional color grade)
  → Audio: Supertone Clear via Reaper (noise removal) → loudnorm (consistent volume) → highpass (remove rumble)
  → Output: clean, consistent, professionally graded clip ready for upload
```

**Possible two-pass approach (if Clear needs separate processing):**
```
Pass 1: Reaper batch — run all clips through Supertone Clear (audio cleanup only)
Pass 2: FFmpeg batch — video normalize + LUT + loudnorm + highpass
```

#### Pipeline integration:

**Two-pass approach (Clear needs separate processing from FFmpeg):**
```
Pass 1: Reaper batch — run all clips through Supertone Clear (audio cleanup only)
Pass 2: FFmpeg batch — video normalize + LUT + loudnorm + highpass
```

**Where it fits in the upload pipeline:**
```
slice_clips.sh (cut the clip)
  → quality_process.sh (NEW — video normalize + LUT + audio loudnorm + highpass)
  → trim_silence.sh (existing)
  → upload_video.py (upload to YouTube)
```

**New script: `upload_scripts/quality_process.sh`**
- Takes input clip path, outputs processed clip
- Flags: `--skip-video` (audio only), `--skip-audio` (video only), `--skip-lut` (normalize only)
- For backlog: full processing (normalize + LUT + audio)
- For new pipeline: LUT + loudnorm only (already clean from OBS)
- Non-destructive: writes to a new file, doesn't modify the original

#### Action items before building:
- [ ] Provide the `.cube` LUT file from OBS (copy to `data/ipf_standard.cube`)
- [ ] Test Supertone Clear in Reaper's Batch File/Item Converter on 5 sample clips (full speed offline)
- [ ] Test FFmpeg auto-normalize on a dark backlog clip to verify it improves lighting
- [ ] Test FFmpeg auto-normalize on an already-ok clip to verify it doesn't degrade it
- [ ] Decide: process all 4,847 backlog clips in one batch run, or on-demand per upload batch?

**References:**
- [FFmpeg normalize filter](http://johnriselvato.com/ffmpeg-how-to-add-color-normalization-to-a-video/)
- [Supertone Clear](https://www.supertone.ai/en/clear) — AI voice separator/denoiser (AU/VST3/AAX)
- [Production Expert 2025 Shootout](https://www.production-expert.com/production-expert-1/dialogue-noise-reduction-shootout-2025-the-results) — Clear won for dialogue noise reduction
- [Reaper Batch Converter](https://forum.cockos.com/showthread.php?t=213067) — batch VST processing workflow
- [FFmpeg brightness/contrast](https://ottverse.com/adjust-brightness-and-contrast-using-ffmpeg/)
