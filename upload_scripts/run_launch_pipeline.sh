#!/usr/bin/env bash
#
# run_launch_pipeline.sh — End-to-end: generate NDJSON → slice → trim silence → upload
#
# Usage:
#   run_launch_pipeline.sh --recordings-dir /path/to/recordings [--tier A,B] [--batch-size 10] [--dry-run]
#
# Requires:
#   - Source recording MP4s in --recordings-dir (named "YYYY-MM-DD HHH ...")
#   - OAuth tokens for Sheets/Drive (bridge script) and YouTube (uploader)
#   - ffmpeg, jq, python3

set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd -- "$SCRIPT_DIR/.." && pwd)"

PYTHON="$REPO_ROOT/venv/bin/python"
BRIDGE_PY="$SCRIPT_DIR/generate_launch_ndjson.py"
SLICER_SH="$SCRIPT_DIR/slice_clips.sh"
TRIMMER_SH="$SCRIPT_DIR/helpers/trim_silence.sh"
THUMB_FETCHER_PY="$SCRIPT_DIR/fetch_thumbnails.py"
UPLOADER_PY="$SCRIPT_DIR/upload_video.py"

ts() { date +'%F %T'; }
log() { printf '[%s] %s\n' "$(ts)" "$*"; }
die() { printf '[%s] ERR: %s\n' "$(ts)" "$*" >&2; exit 1; }

# ============================================================
# Defaults
# ============================================================

RECORDINGS_DIR=""
TIER="A,B"
BATCH_SIZE=10
DRY_RUN=false
SKIP_UPLOADED=true
OUTPUT_DIR=""
THUMB_POLL_WAIT=0

# Clip boundary buffer (5s to avoid cutting speech at timestamp gaps)
export SLICE_CLIPS_CLIP_START_BUFFER_SEC=5
export SLICE_CLIPS_CLIP_END_BUFFER_SEC=5
export SLICE_CLIPS_HOOK_START_BUFFER_SEC=0
export SLICE_CLIPS_HOOK_END_BUFFER_SEC=0

# ============================================================
# Args
# ============================================================

usage() {
  cat <<'EOF'
Usage:
  run_launch_pipeline.sh --recordings-dir DIR [options]

Options:
  --recordings-dir DIR   Directory with source recording MP4s (required)
  --tier TIERS           Comma-separated tiers (default: A,B)
  --batch-size N         Max clips per run (default: 10)
  --dry-run              Preview only — no slicing, no upload
  --no-skip-uploaded     Include clips that already have yt_status set
  --output-dir DIR       NDJSON output dir (default: recordings-dir)
  --thumb-poll-wait N    Seconds to wait for n8n thumbnail generation before fetching (default: 0)
  -h, --help             Show this help
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --recordings-dir) shift; RECORDINGS_DIR="$1"; shift ;;
    --tier) shift; TIER="$1"; shift ;;
    --batch-size) shift; BATCH_SIZE="$1"; shift ;;
    --dry-run) DRY_RUN=true; shift ;;
    --no-skip-uploaded) SKIP_UPLOADED=false; shift ;;
    --output-dir) shift; OUTPUT_DIR="$1"; shift ;;
    --thumb-poll-wait) shift; THUMB_POLL_WAIT="$1"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "Unknown flag: $1" ;;
  esac
done

[[ -n "$RECORDINGS_DIR" ]] || { usage; die "--recordings-dir is required"; }
[[ -d "$RECORDINGS_DIR" ]] || die "Recordings dir not found: $RECORDINGS_DIR"
RECORDINGS_DIR="$(cd -- "$RECORDINGS_DIR" && pwd)"

[[ -z "$OUTPUT_DIR" ]] && OUTPUT_DIR="$RECORDINGS_DIR"

[[ -f "$BRIDGE_PY" ]] || die "Bridge script not found: $BRIDGE_PY"
[[ -f "$SLICER_SH" ]] || die "Slicer not found: $SLICER_SH"
[[ -f "$TRIMMER_SH" ]] || die "Trimmer not found: $TRIMMER_SH"
[[ -f "$THUMB_FETCHER_PY" ]] || die "Thumb fetcher not found: $THUMB_FETCHER_PY"
[[ -f "$UPLOADER_PY" ]] || die "Uploader not found: $UPLOADER_PY"

# ============================================================
# Step 1: Generate NDJSON + meta from sheet
# ============================================================

log "Step 1/5: Generating NDJSON from Video Production sheet..."

BRIDGE_ARGS=(
  --tier "$TIER"
  --batch-size "$BATCH_SIZE"
  --output-dir "$OUTPUT_DIR"
  --output-prefix "launch_batch"
)

if [[ "$SKIP_UPLOADED" == "true" ]]; then
  BRIDGE_ARGS+=(--skip-uploaded)
fi

if [[ "$DRY_RUN" == "true" ]]; then
  BRIDGE_ARGS+=(--dry-run)
  "$PYTHON" "$BRIDGE_PY" "${BRIDGE_ARGS[@]}"
  log "Dry-run complete — no slicing or upload."
  exit 0
fi

"$PYTHON" "$BRIDGE_PY" "${BRIDGE_ARGS[@]}" || die "Bridge script failed"

NDJSON_FILE="$OUTPUT_DIR/launch_batch.ndjson"
META_FILE="$OUTPUT_DIR/launch_batch_meta.json"

[[ -f "$NDJSON_FILE" ]] || { log "No NDJSON produced (no clips matched) — nothing to do."; exit 0; }

CLIP_COUNT=$(wc -l < "$NDJSON_FILE" | tr -d ' ')
log "Generated $CLIP_COUNT clip(s) in NDJSON"

# ============================================================
# Step 2: Slice clips (grouped by source recording stamp)
# ============================================================

log "Step 2/5: Slicing clips..."

# Group NDJSON lines by stamp (YYYY-MM-DD_HNN → "YYYY-MM-DD HHH")
# Each stamp needs its own slicer run with the matching source video.

declare -A stamp_ndjson_files

while IFS= read -r line; do
  clip_id=$(echo "$line" | jq -r '.id')

  # Extract stamp: "2025-12-03_H20" → "2025-12-03 H20"
  stamp_raw=$(echo "$clip_id" | grep -oE '[0-9]{4}-[0-9]{2}-[0-9]{2}_H[0-9]{2}' | head -1)
  if [[ -z "$stamp_raw" ]]; then
    log "WARN: Cannot extract stamp from clip id: $clip_id — skipping"
    continue
  fi
  stamp="${stamp_raw/_/ }"

  # Append line to per-stamp NDJSON file
  stamp_file="$OUTPUT_DIR/.launch_${stamp_raw}.ndjson"
  echo "$line" >> "$stamp_file"
  stamp_ndjson_files["$stamp_raw"]="$stamp_file"
done < "$NDJSON_FILE"

sliced_files=()

for stamp_raw in "${!stamp_ndjson_files[@]}"; do
  stamp="${stamp_raw/_/ }"
  stamp_ndjson="${stamp_ndjson_files[$stamp_raw]}"
  clip_count=$(wc -l < "$stamp_ndjson" | tr -d ' ')

  log "Slicing $clip_count clip(s) for stamp: $stamp"

  # Find source video for this stamp
  source_video=$(find "$RECORDINGS_DIR" -maxdepth 1 -type f -name "${stamp}*" \
    \( -name "*.mp4" -o -name "*.ts" -o -name "*.mkv" \) \
    ! -name "*{*" \
    | head -1)

  if [[ -z "$source_video" ]]; then
    log "WARN: No source video found for stamp '$stamp' in $RECORDINGS_DIR — skipping"
    rm -f "$stamp_ndjson"
    continue
  fi

  log "Source video: $(basename "$source_video")"

  "$SLICER_SH" \
    --source-dir "$RECORDINGS_DIR" \
    --stamp "$stamp" \
    --clips "$stamp_ndjson" \
    "$source_video" || log "WARN: Slicer returned non-zero for stamp $stamp"

  # Collect output files
  while IFS= read -r -d '' f; do
    sliced_files+=("$f")
  done < <(find "$RECORDINGS_DIR" -maxdepth 1 -type f -name "${stamp} {*}*.mp4" -print0 2>/dev/null)

  rm -f "$stamp_ndjson"
done

if [[ ${#sliced_files[@]} -eq 0 ]]; then
  log "No clips were sliced — nothing to trim or upload."
  exit 0
fi

log "Sliced ${#sliced_files[@]} clip(s)"

# ============================================================
# Step 3: Trim silence from each sliced clip
# ============================================================

log "Step 3/5: Trimming silence..."

for f in "${sliced_files[@]}"; do
  log "Trimming: $(basename "$f")"
  "$TRIMMER_SH" "$f" || log "WARN: Trim failed for $(basename "$f") — using untrimmed"
done

log "Silence trimming complete"

# ============================================================
# Step 4: Fetch thumbnails from Drive
# ============================================================

log "Step 4/5: Fetching thumbnails from Drive..."

if [[ -f "$META_FILE" ]]; then
  THUMB_ARGS=(--meta-file "$META_FILE" --thumb-dir "$OUTPUT_DIR")
  [[ "$THUMB_POLL_WAIT" -gt 0 ]] && THUMB_ARGS+=(--poll-wait "$THUMB_POLL_WAIT")
  "$PYTHON" "$THUMB_FETCHER_PY" "${THUMB_ARGS[@]}" \
    || log "WARN: Thumbnail fetch failed — uploads will proceed without thumbnails"
else
  log "WARN: No meta file found at $META_FILE — skipping thumbnail fetch"
fi

# ============================================================
# Step 5: Upload to YouTube
# ============================================================

log "Step 5/5: Uploading to YouTube (unlisted)..."

# Build per-clip upload args from meta JSON
i=0
total=${#sliced_files[@]}

for f in "${sliced_files[@]}"; do
  i=$((i + 1))
  base="$(basename "$f")"
  log "Upload ${i}/${total}: $base"

  # Try to find matching meta entry by clip id
  # Extract clip_id from filename: "STAMP {CLIP_ID} TITLE.mp4"
  clip_id_from_file=$(echo "$base" | sed -n 's/.*{\(.*\)}.*/\1/p')

  upload_args=(--file "$f" --privacy unlisted)

  if [[ -f "$META_FILE" && -n "$clip_id_from_file" ]]; then
    meta_entry=$(jq -r --arg cid "$clip_id_from_file" '.[] | select(.id == $cid)' "$META_FILE" 2>/dev/null || true)
    if [[ -n "$meta_entry" ]]; then
      title=$(echo "$meta_entry" | jq -r '.title // empty')
      desc=$(echo "$meta_entry" | jq -r '.description_top // empty')
      tags=$(echo "$meta_entry" | jq -r '.tags | join(",") // empty' 2>/dev/null || true)
      thumb=$(echo "$meta_entry" | jq -r '.thumbnail_path // empty')

      [[ -n "$title" ]] && upload_args+=(--title "$title")
      [[ -n "$desc" ]] && upload_args+=(--description "$desc")
      [[ -n "$tags" ]] && upload_args+=(--tags "$tags")
      [[ -n "$thumb" && -f "$thumb" ]] && upload_args+=(--thumbnail "$thumb")
    fi
  fi

  "$PYTHON" "$UPLOADER_PY" "${upload_args[@]}" \
    || log "WARN: Upload failed for $base"
done

log "Pipeline complete: $total clip(s) processed"
