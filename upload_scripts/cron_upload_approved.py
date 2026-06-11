#!/usr/bin/env python3
"""
Mac cron wrapper: poll 0G VDB INGEST for approved clips, read golden record
metadata from #0-E sheet, run the upload pipeline, write results back.

Data flow:
  0G VDB INGEST (yt_triage_status=approved) → #0-E (golden record metadata)
  → slice video → fetch thumbnail → upload to YouTube
  → write uploaded status to 0G VDB INGEST
  → append row to Video Production sheet
  → Telegram notification

Designed to be called every 15 minutes by launchd via cron_upload_approved.sh.
"""

from __future__ import annotations

import json
import logging
import os
import re
import subprocess
import sys
import tempfile
from datetime import datetime, timezone
from pathlib import Path
from typing import Optional
from urllib.request import Request, urlopen
from urllib.error import URLError

from google.auth.transport.requests import Request as GoogleRequest
from google.auth.exceptions import RefreshError
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import build

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

PIPELINE_DIR = Path.home() / "Developer" / "scripts" / "ipf-video-pipeline"
CLIENT_SECRETS = PIPELINE_DIR / "client_secret.json"
READ_TOKEN = PIPELINE_DIR / "bridge_token.json"
WRITE_TOKEN = PIPELINE_DIR / "sheets_token.json"

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent
PYTHON = REPO_ROOT / "venv" / "bin" / "python"
SLICER_SH = SCRIPT_DIR / "slice_clips.sh"
TRIMMER_SH = SCRIPT_DIR / "helpers" / "trim_silence.sh"
THUMB_FETCHER_PY = SCRIPT_DIR / "fetch_thumbnails.py"
UPLOADER_PY = SCRIPT_DIR / "upload_video.py"

IPF_CONFIG_DIR = Path.home() / ".config" / "ipf-scripts"
TELEGRAM_TOKEN_FILE = IPF_CONFIG_DIR / "telegram-bot-token.txt"
LOG_FILE = IPF_CONFIG_DIR / "cron_upload.log"

# 0G VDB INGEST + Video Production live in the same workbook
OG_SHEET_ID = "1rRVGR_vckaZQrzpmiFn1TuOE2Zg5MTWn-WXV4MOOoZY"
OG_TAB = "0G VDB INGEST"
VP_TAB = "Video Production"

# #0-E golden record lives in the YT TS Flow Tracking workbook (same as PRE-YT)
MASTERING_SHEET_ID = "1g_grBz44E6f8j32VKEa-tIcs7lcUWKjnkdfl5__5Zho"
MASTERING_TAB = "#0-E Polish_AEO_Meta"

TELEGRAM_CHAT_ID = "7622697587"
DEFAULT_TAGS_FILE = REPO_ROOT / "data" / "youtube_default_tags.txt"

READ_SCOPES = [
    "https://www.googleapis.com/auth/spreadsheets.readonly",
    "https://www.googleapis.com/auth/drive.readonly",
]
WRITE_SCOPES = ["https://www.googleapis.com/auth/spreadsheets"]

DATE_HOUR_RE = re.compile(r"(\d{4}-\d{2}-\d{2})[_ ]H(\d{2})")
VIDEO_ID_RE = re.compile(r"video id: ([A-Za-z0-9_-]+)")

SLICE_ENV = {
    "SLICE_CLIPS_CLIP_START_BUFFER_SEC": "1",
    "SLICE_CLIPS_CLIP_END_BUFFER_SEC": "1",
    "SLICE_CLIPS_HOOK_START_BUFFER_SEC": "0",
    "SLICE_CLIPS_HOOK_END_BUFFER_SEC": "0.5",
    "SLICE_CLIPS_HOOK_TO_MAIN_TRANSITION": "dip",
    "SLICE_CLIPS_HOOK_TO_MAIN_DIP_OUT_SEC": "0.5",
    "SLICE_CLIPS_HOOK_TO_MAIN_DIP_IN_SEC": "0.5",
    "SLICE_CLIPS_HOOK_TO_MAIN_DIP_COLOR": "white",
}

log = logging.getLogger("cron_upload_approved")

# ---------------------------------------------------------------------------
# Auth
# ---------------------------------------------------------------------------


def _load_or_refresh(token_path: Path, secrets_path: Path, scopes: list[str]) -> Credentials:
    if not secrets_path.exists():
        raise FileNotFoundError(f"Missing OAuth client secrets: {secrets_path}")

    creds = None
    if token_path.exists():
        creds = Credentials.from_authorized_user_file(str(token_path), scopes)

    if creds and creds.expired and creds.refresh_token:
        try:
            creds.refresh(GoogleRequest())
        except RefreshError:
            log.warning("Token refresh failed for %s — will re-auth via browser", token_path.name)
            creds = None

    if not creds or not creds.valid:
        log.info("Opening browser for OAuth consent (%s)...", token_path.name)
        flow = InstalledAppFlow.from_client_secrets_file(str(secrets_path), scopes)
        creds = flow.run_local_server(port=0, access_type="offline", prompt="consent")

    token_path.write_text(creds.to_json(), encoding="utf-8")
    token_path.chmod(0o600)
    return creds


def get_read_credentials() -> Credentials:
    return _load_or_refresh(READ_TOKEN, CLIENT_SECRETS, READ_SCOPES)


def get_write_credentials() -> Credentials:
    return _load_or_refresh(WRITE_TOKEN, CLIENT_SECRETS, WRITE_SCOPES)


# ---------------------------------------------------------------------------
# Sheet reading — 0G VDB INGEST
# ---------------------------------------------------------------------------


def _row_getter(headers: list[str], row: list):
    col = {h: i for i, h in enumerate(headers)}

    def g(name: str) -> str:
        idx = col.get(name)
        if idx is None or idx >= len(row):
            return ""
        return str(row[idx]).strip()

    return g


def find_approved_clips(sheets_svc) -> list[dict]:
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(spreadsheetId=OG_SHEET_ID, range=f"'{OG_TAB}'")
        .execute()
    )
    rows = result.get("values", [])
    if not rows:
        return []

    headers = rows[0]
    col = {h: i for i, h in enumerate(headers)}

    if "yt_triage_status" not in col:
        log.error("Column 'yt_triage_status' not found on '%s' — add it to the sheet first", OG_TAB)
        return []

    approved = []
    for row_idx, row in enumerate(rows[1:], start=2):
        g = _row_getter(headers, row)

        if g("yt_triage_status").lower() != "approved":
            continue

        filename = g("filename")
        if not filename:
            continue

        approved.append({
            "og_row": row_idx,
            "filename": filename,
            "drive_file_id": g("drive_file_id"),
            "recording_date": g("recording_date"),
            "status": g("status"),
        })

    log.info("Found %d approved clip(s) in %s", len(approved), OG_TAB)
    return approved


def get_og_headers(sheets_svc) -> list[str]:
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(spreadsheetId=OG_SHEET_ID, range=f"'{OG_TAB}'!1:1")
        .execute()
    )
    rows = result.get("values", [])
    return rows[0] if rows else []


# ---------------------------------------------------------------------------
# Sheet reading — #0-E golden record
# ---------------------------------------------------------------------------


def load_mastering_data(sheets_svc) -> dict[str, dict]:
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(spreadsheetId=MASTERING_SHEET_ID, range=f"'{MASTERING_TAB}'")
        .execute()
    )
    rows = result.get("values", [])
    if not rows:
        log.warning("No data in %s — cannot get golden record metadata", MASTERING_TAB)
        return {}

    headers = rows[0]
    index: dict[str, dict] = {}

    for row in rows[1:]:
        g = _row_getter(headers, row)
        file_name = g("file_name")
        if not file_name:
            continue
        entry = {h: g(h) for h in headers}
        index[file_name] = entry

    log.info("Loaded %d golden record rows from %s", len(index), MASTERING_TAB)
    return index


def match_to_golden_record(og_filename: str, mastering_index: dict[str, dict]) -> Optional[dict]:
    """Match 0G filename to #0-E row.

    0G format:  2026-06-06_H09 ~ pre-yt.ts ~ Title ~ NO_YT_ID ~ 4.5 ~ 3m24s
    0E format:  2026-06-06_H09 ~ pre-yt.ts ~ Title ~ NO_YT_ID
    The 0E file_name is a prefix of the 0G filename (minus rating + duration).
    """
    # Exact match
    if og_filename in mastering_index:
        return mastering_index[og_filename]

    # 0E file_name is prefix of 0G filename
    for fn_0e, data in mastering_index.items():
        if og_filename.startswith(fn_0e):
            return data

    # Fallback: match session_id + title (first 3 tilde-segments)
    og_parts = [s.strip() for s in og_filename.split(" ~ ")]
    if len(og_parts) >= 3:
        og_key = (og_parts[0], og_parts[2].lower())
        for fn_0e, data in mastering_index.items():
            parts_0e = [s.strip() for s in fn_0e.split(" ~ ")]
            if len(parts_0e) >= 3:
                key_0e = (parts_0e[0], parts_0e[2].lower())
                if og_key == key_0e:
                    return data

    return None


# ---------------------------------------------------------------------------
# Hook timestamp matching (from corrected_text in #0-E)
# ---------------------------------------------------------------------------

MIN_HOOK_CLIP_SECS = 120
MIN_HOOK_SECS = 10
MAX_HOOK_SECS = 20
MIN_HOOK_OFFSET_SECS = 25


def ts_to_secs(ts: str) -> float:
    parts = ts.split(":")
    return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])


def strip_ms(ts: str) -> str:
    return ts.split(".")[0] if "." in ts else ts


def normalize_text(text: str) -> str:
    text = text.lower()
    text = re.sub(r"[^\w\s]", "", text)
    return re.sub(r"\s+", " ", text).strip()


def parse_transcript(corrected_text: str) -> list[tuple[str, str]]:
    ts_re = re.compile(r"\[(\d{2}:\d{2}:\d{2}(?:\.\d+)?)\]")
    parts = re.split(r"(\[\d{2}:\d{2}:\d{2}(?:\.\d+)?\])", corrected_text)
    result: list[tuple[str, str]] = []
    i = 1
    while i < len(parts) - 1:
        m = ts_re.match(parts[i])
        if m:
            ts = m.group(1)
            text = parts[i + 1] if i + 1 < len(parts) else ""
            text = re.sub(r"\[[^\]]*\]", "", text).strip()
            text = re.sub(r"^:\s*", "", text).strip()
            if text:
                result.append((ts, text))
            i += 2
        else:
            i += 1
    return result


def match_quote_in_transcript(
    quote: str, transcript: list[tuple[str, str]]
) -> tuple[int, int] | None:
    norm = normalize_text(quote)
    words = norm.split()
    if len(words) < 3:
        return None
    start_idx = None
    for n in [7, 5, 3]:
        if len(words) < n:
            continue
        phrase = " ".join(words[:n])
        for i, (_, text) in enumerate(transcript):
            if phrase in normalize_text(text):
                start_idx = i
                break
        if start_idx is not None:
            break
    if start_idx is None:
        return None
    end_idx = start_idx
    last_words = words[-4:] if len(words) >= 4 else words[-3:]
    last_phrase = " ".join(last_words)
    for i in range(start_idx, min(start_idx + 15, len(transcript))):
        if last_phrase in normalize_text(transcript[i][1]):
            end_idx = i
            break
    return (start_idx, end_idx)


def get_best_quote(gr: dict) -> str:
    qc_raw = gr.get("quote_candidates", "")
    if qc_raw:
        try:
            qc = json.loads(qc_raw) if isinstance(qc_raw, str) else qc_raw
            if isinstance(qc, list) and qc:
                return str(qc[0])
        except (json.JSONDecodeError, TypeError):
            pass
    return gr.get("social_media_hook", "")


def find_hook_timestamps(gr: dict) -> tuple[str | None, str | None]:
    corrected_text = gr.get("corrected_text", "")
    if not corrected_text:
        return None, None
    dur = gr.get("duration_seconds", 0)
    if isinstance(dur, str):
        try:
            dur = int(dur)
        except (ValueError, TypeError):
            dur = 0
    if dur < MIN_HOOK_CLIP_SECS:
        return None, None
    transcript = parse_transcript(corrected_text)
    if not transcript:
        return None, None

    candidates: list[str] = []
    qc_raw = gr.get("quote_candidates", "")
    if qc_raw:
        try:
            qc = json.loads(qc_raw) if isinstance(qc_raw, str) else qc_raw
            if isinstance(qc, list):
                candidates.extend(str(q) for q in qc if q)
        except (json.JSONDecodeError, TypeError):
            pass
    smh = gr.get("social_media_hook", "")
    if smh:
        candidates.append(smh)
    if not candidates:
        return None, None

    for candidate in candidates:
        match = match_quote_in_transcript(candidate, transcript)
        if not match:
            continue
        start_idx, end_idx = match
        hook_start = strip_ms(transcript[start_idx][0])
        if end_idx + 1 < len(transcript):
            hook_end = strip_ms(transcript[end_idx + 1][0])
        else:
            hook_end = strip_ms(gr.get("new_end_timestamp", transcript[end_idx][0]))
        hook_dur = ts_to_secs(hook_end) - ts_to_secs(hook_start)
        if hook_dur < MIN_HOOK_SECS:
            for i in range(end_idx + 2, min(end_idx + 20, len(transcript))):
                hook_end = strip_ms(transcript[i][0])
                if ts_to_secs(hook_end) - ts_to_secs(hook_start) >= MIN_HOOK_SECS:
                    break
        hook_dur = ts_to_secs(hook_end) - ts_to_secs(hook_start)
        if hook_dur <= MAX_HOOK_SECS:
            clip_start_secs = ts_to_secs(strip_ms(gr["new_start_timestamp"]))
            if ts_to_secs(hook_start) - clip_start_secs < MIN_HOOK_OFFSET_SECS:
                continue
            return hook_start, hook_end

    return None, None


# ---------------------------------------------------------------------------
# Build NDJSON + meta from golden record
# ---------------------------------------------------------------------------


def parse_keywords(raw: str) -> list[str]:
    if not raw:
        return []
    try:
        parsed = json.loads(raw)
        if isinstance(parsed, list):
            return [str(k) for k in parsed]
    except (json.JSONDecodeError, TypeError):
        pass
    return [k.strip() for k in raw.split(",") if k.strip()]


def load_default_tags(path: Path) -> list[str]:
    if not path.exists():
        return []
    return [
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def build_ndjson_line(gr: dict, title: str) -> dict:
    hook_start, hook_end = find_hook_timestamps(gr)
    return {
        "id": gr.get("production_filename") or gr.get("file_name", ""),
        "clip_start": strip_ms(gr["new_start_timestamp"]),
        "clip_end": strip_ms(gr["new_end_timestamp"]),
        "hook_start": hook_start,
        "hook_end": hook_end,
        "video_title": title,
    }


def build_meta_entry(gr: dict, default_tags: list[str]) -> dict:
    fn_parts = gr.get("file_name", "").split(" ~ ")
    fn_title = fn_parts[2] if len(fn_parts) > 2 else ""
    title = gr.get("seo_meta_title_candidate", "") or fn_title or "Untitled"

    desc_parts = []
    if gr.get("search_phrase"):
        desc_parts.append(gr["search_phrase"])
    if gr.get("atomic_summary"):
        desc_parts.append(gr["atomic_summary"])
    description_top = "\n\n".join(desc_parts) if desc_parts else title

    tags: list[str] = []
    if gr.get("content_pillar"):
        tags.append(gr["content_pillar"])
    tags.extend(parse_keywords(gr.get("teaching_keywords", "")))
    seen: set[str] = set()
    tags = [t for t in tags if not (t in seen or seen.add(t))]  # type: ignore[func-returns-value]
    tags = [t.replace("&", "and").replace("<", "").replace(">", "") for t in tags]

    MAX_CUSTOM_TAG_CHARS = 55
    trimmed: list[str] = []
    chars = 0
    for t in tags:
        add = len(t) + (1 if trimmed else 0)
        if chars + add > MAX_CUSTOM_TAG_CHARS:
            break
        trimmed.append(t)
        chars += add
    tags = trimmed

    return {
        "id": gr.get("production_filename") or gr.get("file_name", ""),
        "title": title,
        "description_top": description_top,
        "tags": tags,
        "privacy": "unlisted",
        "hook_text": get_best_quote(gr),
    }


# ---------------------------------------------------------------------------
# Source recording discovery
# ---------------------------------------------------------------------------


def extract_date_hour(text: str) -> Optional[str]:
    m = DATE_HOUR_RE.search(text)
    if not m:
        return None
    return f"{m.group(1)}_H{m.group(2)}"


def find_source_video(recordings_dir: Path, stamp: str) -> Optional[Path]:
    video_exts = (".mp4", ".ts", ".mkv")
    # Try exact prefix match first (e.g. file starts with "2026-06-06 H09")
    for f in recordings_dir.iterdir():
        if not f.is_file():
            continue
        if f.name.startswith(stamp) and f.suffix.lower() in video_exts:
            if "{" not in f.name:
                return f

    # Fallback: match date from filename + hour from file creation metadata
    parts = stamp.split(" H")
    if len(parts) != 2:
        return None
    date_part, hour_part = parts[0], parts[1]

    for f in recordings_dir.iterdir():
        if not f.is_file():
            continue
        if not f.name.startswith(date_part):
            continue
        if f.suffix.lower() not in video_exts:
            continue
        if "{" in f.name:
            continue
        created = datetime.fromtimestamp(f.stat().st_birthtime)
        if f"{created.hour:02d}" == hour_part:
            return f
    return None


# ---------------------------------------------------------------------------
# Pipeline execution
# ---------------------------------------------------------------------------


def run_pipeline_for_clip(
    og_clip: dict,
    gr: dict,
    ndjson_line: dict,
    meta_entry: dict,
    recordings_dir: Path,
) -> Optional[str]:
    og_filename = og_clip["filename"]
    dh = extract_date_hour(og_filename)
    if not dh:
        log.error("Cannot extract date_hour from filename: %s", og_filename[:80])
        return None

    stamp = dh.replace("_", " ")

    source_video = find_source_video(recordings_dir, stamp)
    if not source_video:
        log.error("No source video for stamp '%s' in %s", stamp, recordings_dir)
        return None

    with tempfile.TemporaryDirectory(prefix="ipf_cron_") as tmpdir:
        tmp = Path(tmpdir)

        ndjson_path = tmp / "batch.ndjson"
        ndjson_path.write_text(
            json.dumps(ndjson_line, ensure_ascii=False) + "\n", encoding="utf-8"
        )

        meta_path = tmp / "batch_meta.json"
        meta_path.write_text(
            json.dumps([meta_entry], indent=2, ensure_ascii=False), encoding="utf-8"
        )

        # Step 1: Slice
        log.info("Slicing clip...")
        env = {**os.environ, **SLICE_ENV}
        result = subprocess.run(
            [
                str(SLICER_SH),
                "--source-dir", str(recordings_dir),
                "--stamp", stamp,
                "--clips", str(ndjson_path),
                str(source_video),
            ],
            capture_output=True, text=True, encoding="utf-8", errors="replace", env=env,
        )
        if result.returncode != 0:
            log.error("Slice failed:\n%s", result.stderr[-500:])
            return None

        prod_id = ndjson_line["id"]
        sliced_file = None
        for f in recordings_dir.iterdir():
            if not f.is_file() or f.suffix.lower() != ".mp4":
                continue
            if not f.name.startswith(stamp):
                continue
            if "{" in f.name and prod_id in f.name:
                sliced_file = f
                break
        if not sliced_file:
            for f in recordings_dir.iterdir():
                if f.is_file() and f.name.startswith(stamp) and "{" in f.name and f.suffix.lower() == ".mp4":
                    sliced_file = f
                    break
        if not sliced_file:
            log.error("No sliced output found")
            return None
        log.info("Sliced: %s", sliced_file.name)

        # Step 2: Trim silence
        log.info("Trimming silence...")
        subprocess.run(
            [str(TRIMMER_SH), str(sliced_file)],
            capture_output=True, text=True, encoding="utf-8", errors="replace",
        )

        # Step 3: Fetch thumbnail
        log.info("Fetching thumbnail...")
        subprocess.run(
            [
                str(PYTHON), str(THUMB_FETCHER_PY),
                "--meta-file", str(meta_path),
                "--thumb-dir", str(recordings_dir),
            ],
            capture_output=True, text=True,
        )
        meta_updated = json.loads(meta_path.read_text(encoding="utf-8"))
        thumb_path = meta_updated[0].get("thumbnail_path", "") if meta_updated else ""

        # Step 4: Upload to YouTube
        log.info("Uploading to YouTube...")
        upload_args = [
            str(PYTHON), str(UPLOADER_PY),
            "--file", str(sliced_file),
            "--privacy", "unlisted",
        ]
        title = meta_entry.get("title", "")
        if title:
            upload_args += ["--title", title]
        desc = meta_entry.get("description_top", "")
        if desc:
            upload_args += ["--description", desc]
        tags = meta_entry.get("tags", [])
        if tags:
            upload_args += ["--tags", ",".join(tags)]
        if thumb_path and Path(thumb_path).exists():
            upload_args += ["--thumbnail", thumb_path]

        result = subprocess.run(upload_args, capture_output=True, text=True, encoding="utf-8", errors="replace")
        if result.returncode != 0:
            log.error("Upload failed (rc=%d):\nstdout: %s\nstderr: %s", result.returncode, result.stdout[-500:], result.stderr[-500:])
            return None

        output = result.stdout + result.stderr
        m = VIDEO_ID_RE.search(output)
        if not m:
            log.error("Upload succeeded but could not parse video ID from output")
            return None

        video_id = m.group(1)
        log.info("Upload complete: https://youtube.com/watch?v=%s", video_id)
        return video_id


# ---------------------------------------------------------------------------
# Sheet writeback
# ---------------------------------------------------------------------------


def _col_to_letter(idx: int) -> str:
    result = ""
    while True:
        result = chr(65 + idx % 26) + result
        idx = idx // 26 - 1
        if idx < 0:
            break
    return result


def update_og_status(sheets_write_svc, og_row: int, og_headers: list[str], video_id: str) -> None:
    col = {h: i for i, h in enumerate(og_headers)}
    updates = []

    if "yt_triage_status" in col:
        letter = _col_to_letter(col["yt_triage_status"])
        updates.append({
            "range": f"'{OG_TAB}'!{letter}{og_row}",
            "values": [["uploaded"]],
        })

    if "yt_video_id" in col:
        letter = _col_to_letter(col["yt_video_id"])
        updates.append({
            "range": f"'{OG_TAB}'!{letter}{og_row}",
            "values": [[video_id]],
        })

    if updates:
        sheets_write_svc.spreadsheets().values().batchUpdate(
            spreadsheetId=OG_SHEET_ID,
            body={"valueInputOption": "USER_ENTERED", "data": updates},
        ).execute()
        log.info("0G VDB INGEST row %d → uploaded, video_id=%s", og_row, video_id)


def append_to_video_production(sheets_write_svc, gr: dict, video_id: str) -> None:
    """Append a row to Video Production with available golden record fields."""
    now = datetime.now(timezone.utc).strftime("%Y-%m-%d %H:%M:%S")

    # Build clip_id from 0E file_name (matches the format Video Production expects)
    file_name = gr.get("file_name", "")
    star = gr.get("star_rating", "")
    dur_s = gr.get("duration_seconds", "")
    dur_display = ""
    if dur_s:
        try:
            secs = int(dur_s)
            dur_display = f"{secs // 60}m{secs % 60:02d}s"
        except (ValueError, TypeError):
            pass
    clip_id = f"{file_name} ~ {star} ~ {dur_display}" if star else file_name

    # Map #0-E fields to Video Production columns (64 columns, exact order)
    row = [
        now,                                          # cut_date (A)
        clip_id,                                      # clip_id (B)
        gr.get("seo_meta_title_candidate", ""),        # title (C)
        star,                                         # star_rating (D)
        dur_s,                                        # duration_seconds (E)
        "",                                           # destination (F) — computed
        "",                                           # editorial_tier (G) — computed
        gr.get("content_pillar", ""),                   # content_pillar (H)
        gr.get("quote_candidates", ""),                # quote_candidates (I)
        gr.get("personal_narrative", ""),               # personal_narrative (J)
        gr.get("narrative_theme", ""),                  # narrative_theme (K)
        "",                                           # long_priority (L) — computed
        "",                                           # short_priority (M) — computed
        gr.get("trigger_warning", ""),                  # trigger_warning (N)
        gr.get("dharma_density", ""),                   # dharma_density (O)
        "",                                           # launch_tier (P) — computed
        "",                                           # is_hero (Q) — computed
        "",                                           # cluster_id (R) — computed
        "",                                           # quality_flag (S) — computed
        "",                                           # quality_note (T) — computed
        "",                                           # warnings (U)
        "",                                           # audio_clipping (V)
        "",                                           # video_quality_grade (W)
        "",                                           # video_resolution (X)
        "",                                           # dup_flag (Y) — computed
        gr.get("mastered_at", now).split(" ")[0] if gr.get("mastered_at") else "",  # source_date (Z)
        gr.get("teaching_type", ""),                   # teaching_type (AA)
        gr.get("seeker_level", ""),                     # seeker_level (AB)
        gr.get("thematic_anchor", ""),                  # thematic_anchor (AC)
        gr.get("atomic_summary", ""),                   # atomic_summary (AD)
        gr.get("search_phrase", ""),                    # search_phrase (AE)
        gr.get("aeo_snippet_question", ""),             # aeo_snippet_question (AF)
        gr.get("seo_meta_title_candidate", ""),         # seo_meta_title (AG)
        gr.get("teaching_keywords", ""),                # teaching_keywords (AH)
        gr.get("audience_question_text", ""),           # audience_question_text (AI)
        gr.get("social_media_hook", ""),                # social_media_hook (AJ)
        "",                                           # audio_quality_grade (AK) — broken
        "",                                           # stitch_viable (AL)
        "",                                           # stitch_priority (AM)
        "",                                           # stitch_note (AN)
        gr.get("production_vibe", ""),                  # production_vibe_intensity (AO)
        "",                                           # 0d_reason (AP)
        "",                                           # cut_status (AQ)
        "",                                           # cut_file_size_mb (AR)
        "",                                           # resolve_batch (AS)
        "",                                           # resolve_status (AT)
        "",                                           # render_date (AU)
        "uploaded",                                   # yt_status (AV)
        video_id,                                     # yt_video_id (AW)
        "",                                           # blog_status (AX)
        "",                                           # book_candidate (AY)
        "",                                           # audio_lufs (AZ)
        "",                                           # audio_snr_db (BA)
        "",                                           # video_fps (BB)
        "",                                           # video_codec (BC)
        "",                                           # video_bitrate_kbps (BD)
        "",                                           # video_blockiness (BE)
        "",                                           # audio_codec (BF)
        "",                                           # audio_sample_rate (BG)
        "",                                           # audio_channels (BH)
        "",                                           # notes (BI)
        "",                                           # hold_rank (BJ) — computed
        "uploaded",                                   # yt_triage_status (BK)
        "",                                           # yt_triage_reason (BL)
    ]

    sheets_write_svc.spreadsheets().values().append(
        spreadsheetId=OG_SHEET_ID,
        range=f"'{VP_TAB}'!A:A",
        valueInputOption="USER_ENTERED",
        insertDataOption="INSERT_ROWS",
        body={"values": [row]},
    ).execute()
    log.info("Appended row to Video Production for %s", video_id)


# ---------------------------------------------------------------------------
# Telegram notification
# ---------------------------------------------------------------------------


def send_telegram(video_id: str, title: str) -> None:
    if not TELEGRAM_TOKEN_FILE.exists():
        log.warning("Telegram token not found at %s — skipping notification", TELEGRAM_TOKEN_FILE)
        return

    token = TELEGRAM_TOKEN_FILE.read_text(encoding="utf-8").strip()
    if not token:
        log.warning("Telegram token file is empty — skipping notification")
        return

    yt_url = f"https://youtube.com/watch?v={video_id}"
    text = f"Uploaded: {title}\n{yt_url}"

    url = f"https://api.telegram.org/bot{token}/sendMessage"
    payload = json.dumps({
        "chat_id": TELEGRAM_CHAT_ID,
        "text": text,
        "parse_mode": "HTML",
        "disable_web_page_preview": False,
    }).encode("utf-8")

    req = Request(url, data=payload, headers={"Content-Type": "application/json"})
    try:
        urlopen(req, timeout=10)
        log.info("Telegram notification sent for %s", video_id)
    except URLError as e:
        log.warning("Telegram notification failed: %s", e)


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def resolve_recordings_dir() -> Optional[Path]:
    env_file = SCRIPT_DIR / ".env"
    if env_file.exists():
        for line in env_file.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if line.startswith("#") or "=" not in line:
                continue
            key, _, val = line.partition("=")
            key = key.strip()
            val = val.strip().strip("'\"")
            if key == "IPF_RECORDINGS_SOURCE_DIR" and val and val != "/path/to/your/source":
                return Path(val)

    env_val = os.environ.get("IPF_RECORDINGS_SOURCE_DIR", "")
    if env_val:
        return Path(env_val)

    return None


def main() -> int:
    IPF_CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s | %(levelname)s | %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
        handlers=[
            logging.StreamHandler(sys.stdout),
            logging.FileHandler(LOG_FILE, encoding="utf-8"),
        ],
    )

    recordings_dir = resolve_recordings_dir()
    if not recordings_dir or not recordings_dir.is_dir():
        log.error(
            "Recordings dir not found. Set IPF_RECORDINGS_SOURCE_DIR in .env or environment. "
            "Got: %s", recordings_dir
        )
        return 1

    log.info("=== Cron upload run starting ===")
    log.info("Recordings dir: %s", recordings_dir)

    # Auth (read)
    log.info("Authenticating (read)...")
    read_creds = get_read_credentials()
    sheets_svc = build("sheets", "v4", credentials=read_creds)

    # Find approved clips in 0G VDB INGEST
    approved = find_approved_clips(sheets_svc)
    if not approved:
        log.info("No approved clips — nothing to do")
        return 0

    # Get 0G headers for writeback
    og_headers = get_og_headers(sheets_svc)

    # Load #0-E golden record
    log.info("Loading golden record from %s...", MASTERING_TAB)
    mastering_index = load_mastering_data(sheets_svc)
    if not mastering_index:
        log.error("Cannot proceed without golden record data")
        return 1

    default_tags = load_default_tags(DEFAULT_TAGS_FILE)

    # Auth (write)
    log.info("Authenticating (write)...")
    write_creds = get_write_credentials()
    sheets_write_svc = build("sheets", "v4", credentials=write_creds)

    uploaded = 0
    failed = 0

    for i, og_clip in enumerate(approved, 1):
        og_filename = og_clip["filename"]
        log.info("--- Clip %d/%d: %s ---", i, len(approved), og_filename[:80])

        # Match to golden record
        gr = match_to_golden_record(og_filename, mastering_index)
        if not gr:
            log.warning("No golden record match in %s — skipping", MASTERING_TAB)
            failed += 1
            continue

        ts_start = gr.get("new_start_timestamp", "")
        ts_end = gr.get("new_end_timestamp", "")
        if not ts_start or not ts_end:
            log.warning("Missing timestamps in golden record — skipping")
            failed += 1
            continue

        meta = build_meta_entry(gr, default_tags)
        ndjson_line = build_ndjson_line(gr, meta["title"])

        video_id = run_pipeline_for_clip(og_clip, gr, ndjson_line, meta, recordings_dir)
        if not video_id:
            log.error("Pipeline failed — will retry next run")
            failed += 1
            continue

        # Write uploaded status to 0G VDB INGEST
        try:
            update_og_status(sheets_write_svc, og_clip["og_row"], og_headers, video_id)
        except Exception as e:
            log.error("0G status writeback failed: %s", e)

        # Append row to Video Production
        try:
            append_to_video_production(sheets_write_svc, gr, video_id)
        except Exception as e:
            log.error("Video Production append failed: %s", e)

        # Telegram notification
        send_telegram(video_id, meta.get("title", og_filename[:50]))

        uploaded += 1

    log.info("=== Cron run complete: %d uploaded, %d failed (of %d) ===", uploaded, failed, len(approved))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
