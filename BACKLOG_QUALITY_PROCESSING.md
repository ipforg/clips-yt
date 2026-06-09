# Backlog Quality Processing — Module

**Status: DESIGN ONLY — not yet tested or built**
**Priority: Do this AFTER the live upload pipeline is proven end-to-end**

---

## The Problem

4,847 backlog clips have varying quality:
- Dark footage (indoor/outdoor/day/night, multiple cameras, multiple years)
- Inconsistent audio levels
- Background noise, room hum, hiss
- No OBS LUT or noise cancellation applied (that only exists on modern recordings)

---

## What Needs Installing (one-time setup)

| Tool | Cost | Where |
|------|------|-------|
| Reaper DAW | $60 one-time (non-profit licence) or free 60-day trial | [reaper.fm](https://www.reaper.fm/) |
| Supertone Clear VST | Already owned | [supertone.ai/en/clear-download](https://www.supertone.ai/en/clear-download) — download **Universal** build (M1/M2/M3) |
| FFmpeg | Free, already installed | — |

**Reaper FX chain already saved on this Mac:**
`~/Library/Application Support/REAPER/FXChains/IPF_Clear_Denoise.RfxChain`
- Voice: 100%, Ambience: ~0-10%, Voice Reverb: ~0-20%
- Copy this file to the recording computer once Reaper is installed there

---

## Understanding: LUT vs Auto-Normalize

These do different things — you need both:

| | What it does | When to use |
|---|---|---|
| **Auto-normalize** | Fixes exposure — stretches brightness/contrast to correct range. Adapts to whatever the input is. | Backlog only (OBS already handles exposure on modern recordings) |
| **LUT** | Applies a fixed professional colour grade. Does NOT fix exposure — assumes input is already correctly exposed. | All clips (backlog + new pipeline) |

**Order matters:** normalize first, then LUT. Never LUT first on dark footage.

---

## Full Processing Pipeline

```
Raw backlog clip (dark, noisy, inconsistent)
  ↓
Pass 1 — Reaper/Clear (audio only):
  Supertone Clear → cleaned WAV (noise/reverb removed)

Pass 2 — FFmpeg (video + audio recombine):
  Video: auto-normalize → LUT
  Audio: replace with cleaned WAV → loudnorm → highpass
  Output: final clean MP4
```

---

## Pass 1: Supertone Clear via Reaper

Clear is a VST plugin — it runs inside Reaper. Not a command-line tool.

**Batch workflow in Reaper:**
1. Open Reaper → `File > Batch File/Item Converter` (Ctrl+Shift+F)
2. Add all MP4/WAV files
3. Tick **"Use FX"** → load `IPF_Clear_Denoise` FX chain
4. Set output directory
5. Output format: WAV 48kHz 24-bit
6. Click **"Convert All"** → walk away

**Speed:** ~8x faster than realtime on M1 Pro. 27-min file = ~3.5 min processing.
**Full backlog estimate:** ~50 hrs unattended at 8x (assuming ~5 min avg clip length).

**Render mode:**
- Try **full speed offline** first (fastest)
- If artifacts appear → fall back to **1x offline** (safe, still fully automated)

**Output:** WAV audio files (video stripped — FFmpeg recombines in Pass 2)

**Supertone Clear quality (2025 shootout):**
- Won Production Expert 2025 dialogue noise reduction shootout
- 3-way separation: voice / ambience / voice reverb — each controllable independently
- Beats iZotope VEA on reverb, matches Waves Clarity Vx on noise + surpasses on reverb
- Natural sound even when pushed hard — no plasticky artifacts

---

## Pass 2: FFmpeg Processing

**Full backlog command (normalize + LUT + recombine cleaned audio + loudnorm + highpass):**
```bash
ffmpeg -i original.mp4 -i cleaned.wav \
  -vf "normalize=strength=0.8:smoothing=10,lut3d=file=data/ipf_standard.cube" \
  -af "loudnorm=I=-14:TP=-1.5:LRA=11,highpass=f=80" \
  -c:v libx264 -c:a aac \
  -map 0:v:0 -map 1:a:0 \
  output.mp4
```

**New pipeline only (LUT + loudnorm, no normalize — OBS handles exposure):**
```bash
ffmpeg -i original.mp4 -i cleaned.wav \
  -vf "lut3d=file=data/ipf_standard.cube" \
  -af "loudnorm=I=-14:TP=-1.5:LRA=11,highpass=f=80" \
  -c:v libx264 -c:a aac \
  -map 0:v:0 -map 1:a:0 \
  output.mp4
```

**Audio filters explained:**
- `loudnorm=I=-14:TP=-1.5:LRA=11` — EBU R128 standard, targets -14 LUFS (YouTube recommended)
- `highpass=f=80` — removes room rumble, AC hum, wind below 80Hz

**Video filters explained:**
- `normalize=strength=0.8:smoothing=10` — auto-exposure correction, smoothing prevents flicker
- `lut3d=file=...` — applies professional .cube LUT (same as OBS uses on live recordings)

---

## Script to Build: `upload_scripts/quality_process.sh`

Not built yet. Design:
- Input: clip path
- Output: processed clip (non-destructive — new file, original untouched)
- Flags:
  - `--skip-video` — audio processing only
  - `--skip-audio` — video processing only
  - `--skip-lut` — normalize only, skip LUT
  - `--backlog` — full processing (normalize + LUT + audio)
  - `--new-pipeline` — LUT + loudnorm only

**Where it fits in the upload pipeline:**
```
slice_clips.sh (cut the clip)
  → quality_process.sh (NEW)
  → trim_silence.sh (existing)
  → upload_video.py (upload to YouTube)
```

---

## Action Items Before Building

- [ ] Get the `.cube` LUT file from OBS → copy to `upload_scripts/data/ipf_standard.cube`
- [ ] Test Clear on 5 raw (unprocessed) backlog clips — verify audible noise reduction
- [ ] Test FFmpeg auto-normalize on a dark backlog clip — verify exposure improves
- [ ] Test FFmpeg auto-normalize on an already-ok clip — verify it doesn't degrade it
- [ ] Decide: process all 4,847 in one batch run, or on-demand per upload batch?
- [ ] Build `quality_process.sh`

---

## Notes from Testing (2026-06-09)

- Tested Reaper + Clear batch converter on mock file (synthetic, no real noise) — workflow confirmed working but no audible difference expected on clean test data
- The 2020 recording used for comparison was already a processed YouTube export — not a valid raw test
- **Real test still needed:** raw unprocessed satsang recording with actual room noise
- Processing speed measured: 27-min file processed in ~3.5 min on M1 Pro = ~8x realtime

---

## Key File Locations

| File | Path |
|------|------|
| This document | `ipf_scripts/BACKLOG_QUALITY_PROCESSING.md` |
| Reaper FX chain | `~/Library/Application Support/REAPER/FXChains/IPF_Clear_Denoise.RfxChain` |
| LUT file (not yet copied) | `ipf_scripts/data/ipf_standard.cube` (target location) |
| Main progress tracker | `ipf_scripts/PROGRESS.md` |
