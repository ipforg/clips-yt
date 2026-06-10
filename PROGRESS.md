# YouTube Upload Pipeline — Progress

## Current Status
**Stage: #0-I + #0-J built, both need UI config — next: #01-E schedule trigger + Mac cron wrapper**

Core upload pipeline is built and dry-run proven. Two n8n flows (#0-I, #0-J) + Mac cron wrapper needed for full automation. Architecture reviewed and simplified (see section 10).

### Build order:
1. **DONE** — Build #0-I (Poller: triage + thumbnail watcher) — needs UI config
2. **NEXT** — Build #0-J (Telegram Handler: all callbacks)
3. **THEN** — Add schedule trigger to #01-E (currently manual only)
4. **THEN** — Write Mac cron wrapper script
5. **THEN** — End-to-end test on recording Mac with one real clip
6. **SECONDARY** — Backlog processing (4,847 clips, Supertone Clear batch, LUT, quality_process.sh)

### Code changes already done (2026-06-09):
- ✅ `build_meta_entry()` — `hook_text` field added to `_meta.json` output
- ✅ `read_sheet()` — skips `backup` and `rejected` rows (backwards compatible)
- ✅ Video Production sheet — `yt_triage_status` + `yt_triage_reason` columns added (BK, BL)

### What needs to happen on the recording computer:
- Clone the git repo (or copy scripts across)
- Install: FFmpeg, Python 3, pip dependencies (`install_requirements.sh`)
- Install Reaper + Supertone Clear (Universal build, same steps as this Mac)
- Run OAuth once in browser (Google + YouTube tokens auto-generate)
- Run `run_launch_pipeline.sh` with a real clip

---

## Live Pipeline — Three-Stage Automation

```
0-G writes clip to Video Production sheet (star_rating from 0-E)
  ↓
n8n polling flow detects unprocessed rows (yt_triage_status blank)
  ↓
┌─────────────────────────────────────────────────────┐
│ STAGE 1: TRIAGE                                     │
│                                                     │
│  star_rating ≥ 4.5 → auto-proceed to Stage 2        │
│  star_rating < 4.5 → Telegram triage message:       │
│    [Produce]         → Stage 2                      │
│    [Not for YouTube] → mark backup + optional note  │
│    [Delete]          → mark rejected + required note│
└─────────────────────────────────────────────────────┘
  ↓ (auto-approve OR [Produce])
┌─────────────────────────────────────────────────────┐
│ STAGE 2: THUMBNAIL GENERATION                       │
│                                                     │
│  bridge sets Create Thumbs = Y on PRE-YT            │
│  #01-E generates 3 thumbnails (Gemini 2.5 Flash)    │
│  AI vision reviewer picks best → highlights in msg  │
└─────────────────────────────────────────────────────┘
  ↓
┌─────────────────────────────────────────────────────┐
│ STAGE 3: FULL TELEGRAM APPROVAL                     │
│                                                     │
│  Shows: 3 thumbnails (AI pick highlighted)          │
│         title / hook / description / tags           │
│         edit buttons for each field                 │
│         optional note to sheet                      │
│         [UPLOAD NOW]  [Skip]                        │
└─────────────────────────────────────────────────────┘
  ↓ [UPLOAD NOW]
Recording Mac pipeline runs automatically:
  slice_clips.sh → trim_silence.sh → fetch_thumbnails.py → upload_video.py
  ↓
Telegram: "✅ Uploaded — [YouTube link]" + swap thumbnail option
```

**Key principle:** Both paths (auto-approve ≥4.5★ and manual [Produce]) enter Stage 2 identically. Stage 3 is the same for every clip.

**Implementation:** Two n8n flows (#0-I poller, #0-J Telegram handler) + Mac cron wrapper. See section 10 for full architecture.

**Trigger:** Flow A polls every 15 min for blank `yt_triage_status` rows. Flow C polls every 15 min for completed thumbnails.

**Mac side:** Cron job polls sheet for `yt_triage_status = approved`, runs pipeline, writes `uploaded` + YouTube URL back to sheet.

---

## Architecture — How Everything Connects

### Two clip sources, one visual asset layer

```
┌─────────────────────────────────────────────────────────────────┐
│                     CLIP PIPELINE (technical)                   │
│                                                                 │
│  Recording                                                      │
│    → #01-A/B  (transcribe audio → text)                         │
│    → #0-B     (extract clips/quotes → writes rows to PRE-YT)    │
│    → #0-C     (catalogue clip JSONs → Batch Ledger)             │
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
               Sets Create Thumbs = Y on PRE-YT
                         ↓
               #01-E generates 3 thumbnails (Gemini 2.5 Flash)
                         ↓
               AI vision reviewer picks best → sets Use Thumb
                         ↓
               ┌──────────────────────────────┐
               │   TELEGRAM APPROVAL GATE     │  ← pipeline pauses here
               │  (new — not yet built)       │
               └──────────┬───────────────────┘
                          ↓ tap [UPLOAD NOW]
               YouTube upload with:
               - sliced video (from JSON timestamps)
               - selected thumbnail (downloaded via fetch_thumbnails.py)
               - title/description/tags (reviewed + optionally edited in Telegram)
                         ↓
               Telegram post-upload notification (YouTube link + swap options)

┌─────────────────────────────────────────────────────────────────┐
│              PRE-YT (creative — visual assets)                  │
│                                                                 │
│  Populated by #0-B for EVERY recording (9,561 quote rows)      │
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

### 10. BUILD: Full Live Pipeline — Two n8n Flows + Mac Automation

**Goal:** Fully automatic pipeline from 0-G output to YouTube upload. No manual scripts. Human input only via Telegram taps.

#### Pipeline status tracking

`yt_triage_status` column (BK) tracks each clip through the entire pipeline:

| Status | Set by | Meaning |
|---|---|---|
| blank | 0-G | New clip, not yet seen by pipeline |
| NA | bulk script | Legacy row (pre-system), ignored by pipeline |
| queued | #0-I or #0-J | Passed triage, Create Thumbs = Y set on PRE-YT, waiting for #01-E + approval |
| approval_sent | #0-I | Telegram approval message sent, waiting for tap |
| approved | #0-J | [UPLOAD NOW] tapped, ready for Mac to process |
| uploaded | Mac cron | YouTube upload complete |
| backup | #0-J | [Not for YouTube] — kept but not uploaded |
| rejected | #0-J | [Delete] — marked for removal |

`yt_triage_reason` column (BL): free text. Blank for auto-approve; optional for backup; required for rejected.

**No files are physically deleted or moved.** The sheet row carries the decision.

#### Two-flow architecture (continues pipeline numbering: 0-I, 0-J)

Simplified from original four-flow design. One poller does both triage + thumbnail watching. One Telegram handler routes all callbacks via `callback_data` prefix.

```
#0-I: POLLER (triage + thumbnail watcher)
─────────────────────────────────────────
Schedule (15 min)
  → Read Video Production sheet
  →
  → PASS 1 — TRIAGE (new clips)
  → Filter: yt_triage_status = blank
  → SplitInBatches
  → IF star_rating ≥ 4.5
     YES → write queued + set Create Thumbs = Y on PRE-YT (with pipeline title)
     NO  → Send Telegram triage msg (inline keyboard → #0-J)
  →
  → PASS 2 — THUMBNAIL CHECK (queued clips)
  → Filter: yt_triage_status = queued
  → Cross-ref PRE-YT: is Thumb 1 populated?
  → SplitInBatches (only rows with thumbnails ready)
  → AI vision reviewer picks best thumbnail (Gemini 2.5 Flash)
  → Send Stage 3 Telegram approval msg
    (3 thumbnails + metadata + edit/upload buttons → #0-J)
  → Write approval_sent to sheet

#0-J: TELEGRAM HANDLER (all callbacks)
───────────────────────────────────────
Telegram Trigger (callback_query)
  → Parse callback_data prefix
  → Switch:
     triage_produce    → write queued + set Create Thumbs = Y on PRE-YT
     triage_notforyt   → prompt optional note → write backup
     triage_delete     → require note → write rejected
     approve_upload    → write approved → send "processing..." confirmation
     approve_edit_*    → prompt for new text → update meta → re-send approval msg
     approve_thumb_*   → update Use Thumb on PRE-YT → re-send with new selection
     approve_skip      → write skipped to sheet

Mac Cron Job (every 15 min):
  → Poll Video Production sheet for yt_triage_status = approved
  → For each approved clip: run existing pipeline
    (slice → trim → fetch thumb → upload)
  → Write uploaded to sheet + YouTube URL to yt_video_id
  → Telegram notification: "✅ Uploaded — [link]"
```

**#01-E automation decision (2026-06-09):** Start fully automated. The pipeline already produces strong titles (seo_meta_title from 0-E). #01-E will run on a schedule trigger (to be added). If thumbnail quality is poor, the Stage 3 Telegram approval is the safety net — reject and retry there. No manual title-editing step needed upfront. If results are consistently bad, revert to manual later.

#### Laptop usage & future optimisation

**Current approach (v1):** After satsang, run `caffeinate -t 14400` (4-hour stay-awake timer). Mac cron job picks up approved clips, slices from source recordings on local drive, uploads to YouTube. Laptop can sleep after timer expires. If approval happens after timer, upload runs next time laptop opens.

**Future optimisation (v2):** Slice all clips immediately when 0-G finishes (while laptop is still awake), before triage. Store sliced clips on Drive. Then triage/approval/upload don't need the laptop at all — the small sliced clips are in the cloud. Wastes some slicing on clips that get rejected, but ffmpeg slicing is fast (seconds per clip). This fully decouples the laptop from the approval/upload step, so the laptop can close right after initial processing.

#### Triage Telegram message (Flow A → sends for <4.5★ clips)

```
🎬 New clip — did not reach 4.5★ auto-approve threshold
   (clips rated 4.5★ and above proceed automatically)

📅 Source: 2025-10-01 Satsang
⭐ Rating: 4.2
⏱️  Duration: 3m 44s

📌 Title: "clip title here"
🪝 Hook: "hook quote here"

━━━━━━━━━━━━━━━━━━━━
[✅ Produce]  [📦 Not for YouTube]  [🗑️ Delete]
```

On Produce — bot prompts: "Any note? (tap Skip to leave blank)" → optional, written to `yt_triage_reason`.
On Not for YouTube — bot prompts: "Any note? (tap Skip to leave blank)" → optional, written to `yt_triage_reason`.
On Delete — bot prompts: "Why are you deleting this clip?" → free text reply → required, written to `yt_triage_reason`.

#### Folder behaviour

Clips that go to YouTube will move to a "Published" folder after upload — naturally separating published content from everything else. What remains in the 0G folder over time is lower-rated and backup clips (B/C grade), usable for other purposes. No manual cleanup needed.

#### Resolved decisions

- **#01-E trigger:** Currently manual. Will add schedule trigger so it auto-runs. Titles from pipeline (seo_meta_title) are strong enough — no manual title editing needed. Safety net = Stage 3 Telegram approval.
- **Status simplification:** Dropped `thumb_pending` and `thumb_ready`. #0-I Pass 2 simply checks for `queued` rows where PRE-YT Thumb 1 is populated — fewer states, same logic.
- **Two flows, not four:** Combined triage poller + thumbnail watcher into one flow (#0-I). Combined triage handler + approval handler into one flow (#0-J). `callback_data` prefix routes all Telegram callbacks in a single Switch node. Simpler to maintain, fewer schedule triggers.
- **Laptop strategy:** v1 uses `caffeinate` (4-hour timer after satsang). v2 (future) slices clips upfront before triage so laptop can close immediately after initial processing.

#### Pipeline numbering note

| Flow | Status | Purpose |
|---|---|---|
| #0-F | Reserved | Left blank intentionally for future mid-pipeline step |
| #0-H | Exists | Backlog flow — stored transcripts for 4,600+ clips |
| #0-I | **Built + configured** | Poller (triage + thumbnail watcher) |
| #0-J | **Built + configured** | Telegram Handler (all callbacks) |

#### Build checklist

- [x] `yt_triage_status` + `yt_triage_reason` columns added to Video Production sheet (BK, BL)
- [x] 4,603 legacy rows set to NA
- [x] Bridge script `read_sheet()` filters out backup/rejected
- [x] `hook_text` added to `build_meta_entry()`
- [x] **#0-I** — `[CLAUDE-TESTING] #0-I Poller` — triage + thumbnail watcher (flow ID: `jrdKhsUnJrIztJys`) — **BUILT + UI CONFIG DONE** (Sheets nodes replaced, credentials set)
- [x] **#0-J** — `[CLAUDE-TESTING] #0-J Telegram Handler` — all Telegram callbacks (flow ID: `XWFG3PS1lnBHc5tN`) — **BUILT + UI CONFIG DONE** (Sheets nodes replaced, credentials set, TG confirms wired)
- [x] **#01-E schedule trigger** — enabled existing schedule trigger, changed to every 15 min all days (`0 */15 * * * *`), published
- [x] **Mac cron wrapper** — `cron_upload_approved.py` + `.sh` wrapper + launchd plist — **BUILT** (needs .env config + manual test before installing)
- [ ] **End-to-end test** — one real clip through the full pipeline on the recording Mac

#### Monitoring (build after v1 works)

- **Stuck clip alerter** — schedule flow (every 6 hours), checks for clips stuck in `queued`/`approval_sent` for >2 hours. Sends Telegram nudge.
- **Weekly digest** — Telegram summary: X uploaded, Y pending, Z stuck. Simple sheet aggregation.
- **AI triage auto-learner** — after 50+ manual decisions, predict [Produce] vs [Not for YouTube] from patterns. Low priority.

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

### Session 3 (2026-06-09, earlier)
- **Confirmed: #0-B populates PRE-YT** — via "Add Clips to PRE-YT" and "Add Quotes to PRE-YT" sub-workflows. #0-C writes to Batch Ledger only. Closed question #8.
- **Corrected architecture diagram** — fixed #0-C label, added #0-B to sequence
- **Designed Telegram Approval Gate** (section 9) — full message layout, button logic, technical implementation plan. Pipeline will pause after AI thumbnail selection and wait for Rohan's tap to upload.
- **n8n MCP added to Claude Code at user scope** — available from next session restart (previously was project-scoped to ipf_scripts directory only)
- **n8n safety rules** — condensed critical rules added to `~/.claude/CLAUDE.md`; full technical reference written to `/Users/Rohan/Documents/Claude/n8n-rules.md`
- **File access tightened** — Claude Code permissions changed from `Documents/N8N/**` → `Documents/Claude/**` (broader but controlled); `open` permission similarly tightened
- **n8n MCP verified ready** — user-scope config confirmed in `~/.claude.json`, Docker image present locally (`ghcr.io/czlonkowski/n8n-mcp:latest`). Will load automatically next session — no setup needed.

### Session 3 continued (2026-06-09, later)
- **Tier system clarified** — A/B/C tiers already encode star rating (4.8★ → A/B in batch process). For live clips going forward, `star_rating` used directly as gate. New 0-G clips need tier assigned before bridge picks them up (currently manual).
- **Designed Triage Gate** (section 10) — quality gate for live pipeline clips. 4.5+ star auto-proceeds; below 4.5 gets Telegram triage with [Produce] / [Not for YouTube] / [Delete]. Sheet-only implementation: `yt_triage_status` + `yt_triage_reason` columns. No files deleted or moved.
- **Folder separation** — clips that upload to YouTube move to Published folder naturally; 0G retains lower-rated/backup clips. No manual cleanup needed.
- **AI thumbnail reviewer clarified** — all 3 thumbnails always shown in Telegram; AI pick highlighted. Feedback loop: disagreements logged for future training. Eventually AI can auto-select.
- **Approval gate decisions resolved** — batching = summary list first; schedule visibility = default unlisted; n8n = thin routing flow (not extending existing); hook text needs adding to `build_meta_entry()`.
- **Hook text gap identified** — `_meta.json` currently has no hook text field (only timestamps in `.ndjson`). Need one line in `build_meta_entry()` to add hook text for Telegram display.

### Session 4 (2026-06-09, evening)
- **Built #0-I Poller flow** — n8n flow ID `jrdKhsUnJrIztJys`, URL: https://n8n.premrohan.net/workflow/jrdKhsUnJrIztJys
- **23 nodes total** (16 functional + 7 sticky notes with clickable sheet URLs)
- **Pass 1 (Triage):** Schedule Trigger (15 min) -> Read Video Production -> Filter blank yt_triage_status -> SplitInBatches -> IF star_rating >= 4.5 -> YES: write queued + set Create Thumbs on PRE-YT -> NO: Telegram triage message with inline keyboard (Produce/Not for YouTube/Delete)
- **Pass 2 (Thumb Watch):** Read Video Production -> Filter queued rows -> SplitInBatches -> IF Thumb Ready -> YES: Telegram approval placeholder + write approval_sent -> NO: skip (check next poll)
- **Known limitations:** Google Sheets UPDATE nodes have ghost config from MCP push — must be deleted and rebuilt in UI. Telegram credentials must be set in UI. CLAUDE-TESTING tag must be added in UI (MCP addTag fails).
- **Validation result:** 0 connection errors, 3 "Values required" errors (ghost config on Sheets update nodes — expected), 32 warnings (typeVersion, error handling suggestions)

### Session 5 (2026-06-09, night)
- **Built #0-J Telegram Handler flow** — n8n flow ID `XWFG3PS1lnBHc5tN`, URL: https://n8n.premrohan.net/workflow/XWFG3PS1lnBHc5tN
- **19 nodes total** (15 functional + 4 sticky notes with sheet URLs and build log)
- **Flow:** Telegram Trigger (callback_query) -> Code node (parse callback_data into action + clipId) -> Switch node (5 routes + fallback)
- **Route: triage_produce** -> Sheets Write Queued (VP) -> Sheets Create Thumbs (PRE-YT) -> TG Queued Confirm
- **Route: triage_notforyt** -> Sheets Write Backup (VP) -> TG Backup Confirm
- **Route: triage_delete** -> Sheets Write Rejected (VP) -> TG Rejected Confirm
- **Route: approve_upload** -> Sheets Write Approved (VP) -> TG Approved Confirm
- **Route: approve_skip** -> Sheets Write Skipped (VP) -> TG Skipped Confirm
- **Route: fallback** -> TG Unknown Action
- **Known limitations:** Same as #0-I — Google Sheets UPDATE nodes have ghost config from MCP push, must be deleted and rebuilt in UI. Telegram credentials must be set in UI. CLAUDE-TESTING tag must be added in UI.
- **Validation result:** 0 connection errors, 12 errors (all ghost config on Sheets update nodes — "Range is required" / "Values are required"), 46 warnings (typeVersion, cachedResultName cosmetic, error handling suggestions)
- **MCP note:** `n8n_update_partial_workflow` consistently returned "additionalProperties" validation error on MCP v2.57.1 — worked around by using `n8n_update_full_workflow` instead

### Session 6 (2026-06-10, morning)
- **Simplified architecture from 4 flows to 2** — combined triage poller + thumbnail watcher into #0-I, combined triage handler + approval handler into #0-J. `callback_data` prefix routes all callbacks in a single Switch node.
- **UI config completed for both flows** — replaced all ghost Sheets UPDATE nodes with properly configured ones (pasted from working #0-D node, changed to Update Row operation). Telegram credentials set. Node names verified against actual flow JSON.
- **Sheets node approach:** Map Automatically mode on #0-J (upstream Code node controls values), Define Below mode on #0-I (hardcoded values like `approval_sent`). Both work — auto-map is simpler, define-below is more surgical.
- **Built Mac cron wrapper** — `cron_upload_approved.py` polls sheet for `yt_triage_status = approved`, runs existing pipeline (slice → trim → fetch thumb → upload), writes `uploaded` + video ID back to sheet, sends Telegram notification. Shell wrapper with lock file prevents concurrent runs. launchd plist created (not installed).
- **Laptop strategy documented** — v1: `caffeinate -t 14400` after satsang. v2 (future): slice upfront so laptop can close immediately.
- **Remaining:** #01-E schedule trigger (manual UI task), end-to-end test with real clip.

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

**Agreed plan (2026-06-08, refined 2026-06-09):**

The thumbnail workflow currently requires manual review (check 3 generated thumbs, pick best, retry if bad). We're automating the pre-selection while keeping human oversight.

1. Bridge script sets `Create Thumbs = Y` automatically on PRE-YT
2. #01-E generates 3 thumbnails via Gemini 2.5 Flash Image
3. **AI vision reviewer** evaluates all 3 thumbnails and picks the best one
4. Telegram approval message shows all 3 thumbnails regardless — AI's pick is **highlighted** (e.g. "AI recommends #2")
5. Rohan can accept the AI pick or override to #1 or #3
6. Over time, agree/disagree patterns build a feedback loop → AI selection improves → eventually AI can auto-select without showing all 3
7. If all 3 bad → clear Thumb 1–3 columns → #01-E regenerates on next poll → retry once
8. If retry also fails → upload without thumbnail, flag for manual review

**Why show all 3 always:**
- Lets you verify the AI is making good picks
- Feedback loop: disagreements are visible and can be logged for training
- Low overhead — 3 images in one Telegram media group

**Decisions still needed:**
- Which model for the vision reviewer? (Claude vision recommended — already in the stack)
- What counts as "good enough" for text rendering quality?

**Historical context:** The manual review existed because ~1 year ago AI-generated text on thumbnails was often broken (wrong words, cut off, garbled). With improved models this may no longer be necessary for most cases.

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

### 7. ARCHITECTURE: Three thumbnail pipelines sharing PRE-YT

PRE-YT is a shared asset layer serving three distinct pipelines:

| Pipeline | Status | Correct thumbnail trigger point |
|----------|--------|-------------------------------|
| **1. Live new recordings** | Building now | Our bridge script sets `Create Thumbs = Y` — only after quality gate passed + clip queued for upload |
| **2. Backlog uploads** | Designed, not built | Same — bridge script triggers only for clips selected for upload (4.5+ rating) |
| **3. Refresh existing YouTube thumbnails** | Already running (manual) | Separate trigger — run independently to update thumbnails on already-published videos |

**Key process rule:** Do NOT trigger #01-E thumbnail generation until a clip is confirmed for YouTube upload. Generating thumbnails speculatively (before quality gate) wastes Gemini API calls and clutters PRE-YT with data for clips that will never be uploaded. 1 in 5 to 1 in 10 clips reach upload quality — thumbnail generation should only happen for those.

**Potential future need:** A pipeline source flag on PRE-YT rows to distinguish why `Create Thumbs = Y` was set (new upload vs YouTube refresh). Not needed now but worth noting.

### 8. ✅ RESOLVED: What flow populates PRE-YT?

Confirmed (2026-06-09):
- **#0-B** populates PRE-YT — via two sub-workflows: "Add Clips to PRE-YT" and "Add Quotes to PRE-YT"
- **#0-C** does NOT write to PRE-YT — it writes to the Batch Ledger sheet and catalogues clip JSONs
- **#0-G** does NOT write to PRE-YT — it ingests to Qdrant VDB and moves Drive files between folders
- **#0-D** and **#0-E** do NOT touch PRE-YT — they write to their own review queue tabs only

**Implication:** By the time our bridge script runs (triggered after quality gate), PRE-YT rows already exist (written by #0-B much earlier when the recording was first transcribed). Setting `Create Thumbs = Y` is safe — the row is guaranteed to be there.

---

### 9. BUILD: Telegram Approval Gate (NEW — agreed 2026-06-09)

**Goal:** Replace manual YouTube upload step with a Telegram-based approval gate. Pipeline pauses after thumbnail generation, sends a review message to Telegram, Rohan approves or edits from phone, then upload fires automatically. ~30 seconds of effort per video.

#### How it works

```
Bridge script sets Create Thumbs = Y on PRE-YT
  → #01-E generates 3 thumbnails (Gemini 2.5 Flash Image)
  → AI vision reviewer evaluates all 3 → picks best → sets Use Thumb
  → n8n sends Telegram approval message (pipeline pauses)
  → Rohan reviews + optionally edits → taps [UPLOAD NOW]
  → upload_video.py fires → YouTube upload
  → Telegram post-upload notification with YouTube link
```

#### Telegram approval message — full design

```
🎬 Ready to upload  [2 of 5 in batch]

📅 Source: 2025-10-01 Satsang
⏱️  Duration: 4m 12s  (Standard — not Shorts)

📌 Title: "The Ego Cannot Survive Stillness"
[✏️ Edit Title]

🪝 Hook: "The moment you try to hold on to stillness, it vanishes."
[✏️ Edit Hook]

📝 Description:
"In this clip, Rohan explains why the ego dissolves..."
[✏️ Edit Description]

🏷️  Tags: awakening, ego, stillness, advaita
[✏️ Edit Tags]

👁️  Visibility: Public
[Public] [Unlisted] [Schedule]

🖼️  Selected thumbnail (AI pick):
[thumbnail image]
[Use Thumb 1 ✓] [Use Thumb 2] [Use Thumb 3]

[thumbnail 2 preview] [thumbnail 3 preview]

━━━━━━━━━━━━━━━━━━━━
[✅ UPLOAD NOW]  [⏭️ Skip]
```

After upload fires:

```
✅ Uploaded: "The Ego Cannot Survive Stillness"
🔗 https://youtube.com/watch?v=xxxxx
🖼️  Thumbnail: [image]

Swap thumbnail?
[Use Thumb 2] [Use Thumb 3]
```

#### Field-by-field: how each edit works

| Field | Button action |
|---|---|
| Title | Telegram prompts for text input → updates meta JSON |
| Hook line | Telegram prompts → updates the prepended hook segment metadata |
| Description | Telegram prompts → updates meta JSON |
| Tags | Telegram prompts (comma-separated) → updates meta JSON |
| Visibility | Inline button toggle → Public / Unlisted / Scheduled |
| Thumbnail | Inline button → updates `Use Thumb` on PRE-YT → fetcher uses new pick |
| Upload Now | Fires webhook → triggers `upload_video.py` with final meta |
| Skip | Flags row as skipped, moves to next in batch |

#### Technical implementation

- **n8n flow** — new webhook-based flow that:
  1. Receives trigger from bridge script (clip ready for review)
  2. Downloads thumbnail images from Drive (all 3)
  3. Sends Telegram media group (3 thumbnail images) + approval message with inline keyboard
  4. Waits for callback query (button press)
  5. Handles edit flows (text input back-and-forth)
  6. On [UPLOAD NOW]: calls upload webhook → triggers `upload_video.py`
  7. Monitors upload completion → sends post-upload notification
- **Telegram bot** — uses existing or new bot token; inline keyboard for all buttons
- **State management** — n8n stores pending upload state between messages (clip ID, current meta, selected thumb)

#### Decisions resolved (2026-06-09)

- **n8n flow:** Thin standalone routing flow — not extending an existing flow. Bridge script fires a webhook instead of calling upload directly. The webhook flow sends Telegram message + waits for callback → fires upload on [UPLOAD NOW].
- **Schedule visibility:** Default to `unlisted` (already the code default). Not a blocker — Rohan can change in Telegram if needed.
- **Batching:** Summary list first showing all clips in the batch, then drill into each one for full review.
- **Hook line in meta JSON:** Hook text is NOT currently written to `_meta.json` — only hook timestamps go to `.ndjson`. Need to add hook text to `build_meta_entry()` in `generate_launch_ndjson.py`. Small change — one extra field.
- **AI vision reviewer:** Lives in n8n as an HTTP Request node calling Claude API. Highlights AI pick in the Telegram message — all 3 thumbnails still shown for human override.
