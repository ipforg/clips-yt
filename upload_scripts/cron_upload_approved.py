#!/usr/bin/env python3
"""
Mac cron wrapper: poll Video Production sheet for approved clips, run the
existing upload pipeline, write results back, send Telegram notification.

Designed to be called every 15 minutes by launchd via cron_upload_approved.sh.

Requires:
  - google-api-python-client, google-auth, google-auth-oauthlib (in venv)
  - ffmpeg, jq (on PATH)
  - Source recording MP4s in IPF_RECORDINGS_SOURCE_DIR
  - OAuth tokens: bridge_token.json (sheets/drive read), sheets_token.json (sheets write)
  - YouTube OAuth: ~/.config/ipf-scripts/youtube-token.json
"""

from __future__ import annotations

import json
import logging
import os
import re
import subprocess
import sys
import tempfile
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

SHEET_ID = "1rRVGR_vckaZQrzpmiFn1TuOE2Zg5MTWn-WXV4MOOoZY"
SHEET_TAB = "Video Production"
TELEGRAM_CHAT_ID = "7622697587"

READ_SCOPES = [
    "https://www.googleapis.com/auth/spreadsheets.readonly",
    "https://www.googleapis.com/auth/drive.readonly",
]
WRITE_SCOPES = ["https://www.googleapis.com/auth/spreadsheets"]

# Reuse the same Drive folder IDs and local JSON path as generate_launch_ndjson.py
DRIVE_FOLDER_BACKLOG = "1s2mqvFgHun-rVpoQhclPqrLz38KSVn8H"
DRIVE_FOLDER_NEW = "1LSFO1IWmqhhZMBs6kSIXbQgs6bcpTq25"
DEFAULT_LOCAL_JSONS = PIPELINE_DIR / "0g_jsons"
DEFAULT_TAGS_FILE = REPO_ROOT / "data" / "youtube_default_tags.txt"

DATE_HOUR_RE = re.compile(r"(\d{4}-\d{2}-\d{2})[_ ]H(\d{2})")
VIDEO_ID_RE = re.compile(r"video id: ([A-Za-z0-9_-]+)")

# Slice buffer settings (match run_launch_pipeline.sh)
SLICE_ENV = {
    "SLICE_CLIPS_CLIP_START_BUFFER_SEC": "5",
    "SLICE_CLIPS_CLIP_END_BUFFER_SEC": "5",
    "SLICE_CLIPS_HOOK_START_BUFFER_SEC": "0",
    "SLICE_CLIPS_HOOK_END_BUFFER_SEC": "0",
}

log = logging.getLogger("cron_upload_approved")

# ---------------------------------------------------------------------------
# Auth (mirrors generate_launch_ndjson.py)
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
# Sheet reading
# ---------------------------------------------------------------------------


def find_approved_clips(sheets_svc) -> list[dict]:
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(spreadsheetId=SHEET_ID, range=f"'{SHEET_TAB}'")
        .execute()
    )
    rows = result.get("values", [])
    if not rows:
        return []

    headers = rows[0]
    col = {h: i for i, h in enumerate(headers)}

    required = ("clip_id", "yt_triage_status")
    for r in required:
        if r not in col:
            log.error("Missing required column: %s", r)
            return []

    def g(row: list, name: str) -> str:
        idx = col.get(name)
        if idx is None or idx >= len(row):
            return ""
        return str(row[idx]).strip()

    approved = []
    for row_idx, row in enumerate(rows[1:], start=2):  # 1-indexed, row 1 is header
        if g(row, "yt_triage_status").lower() != "approved":
            continue

        clip_id = g(row, "clip_id")
        if not clip_id:
            continue

        approved.append({
            "clip_id": clip_id,
            "row_number": row_idx,
            "title": g(row, "title"),
            "star_rating": g(row, "star_rating"),
            "duration_seconds": g(row, "duration_seconds"),
            "content_pillar": g(row, "content_pillar"),
            "seo_meta_title": g(row, "seo_meta_title"),
            "search_phrase": g(row, "search_phrase"),
            "atomic_summary": g(row, "atomic_summary"),
            "teaching_keywords": g(row, "teaching_keywords"),
            "launch_tier": g(row, "launch_tier"),
        })

    log.info("Found %d approved clip(s) in sheet", len(approved))
    return approved


# ---------------------------------------------------------------------------
# JSON matching (same logic as generate_launch_ndjson.py)
# ---------------------------------------------------------------------------


def extract_date_hour(text: str) -> Optional[str]:
    m = DATE_HOUR_RE.search(text)
    if not m:
        return None
    return f"{m.group(1)}_H{m.group(2)}"


def normalise_clip_obj(obj: dict) -> dict:
    if "new_start_timestamp" in obj:
        return obj
    meta_clip = obj.get("metadata", {}).get("clip", {})
    meta_video = obj.get("metadata", {}).get("video", {})
    if meta_clip.get("start_time") and meta_clip.get("end_time"):
        return {
            **obj,
            "new_start_timestamp": meta_clip["start_time"],
            "new_end_timestamp": meta_clip["end_time"],
            "file_name": obj.get("file_name", ""),
            "production_filename": obj.get("production_filename", ""),
            "seo_meta_title_candidate": meta_video.get("title_short", ""),
            "star_rating": obj.get("star_rating", meta_clip.get("rating", "")),
        }
    return obj


def normalize_text(text: str) -> str:
    text = text.lower()
    text = re.sub(r"[^\w\s]", "", text)
    return re.sub(r"\s+", " ", text).strip()


def match_clip_in_json(clip_id: str, json_data: list[dict]) -> Optional[dict]:
    for obj in json_data:
        fn = obj.get("file_name", "")
        if fn and clip_id.startswith(fn):
            return normalise_clip_obj(obj)
    parts_id = [s.strip() for s in clip_id.split("~")]
    for obj in json_data:
        fn = obj.get("file_name", "")
        parts_fn = [s.strip() for s in fn.split("~")]
        if (
            len(parts_id) >= 3
            and len(parts_fn) >= 3
            and parts_id[0] == parts_fn[0]
            and parts_id[2].lower() == parts_fn[2].lower()
        ):
            return normalise_clip_obj(obj)
    return None


def index_local_jsons(local_dir: Path) -> dict[str, list[dict]]:
    index: dict[str, list[dict]] = {}
    if not local_dir.is_dir():
        return index
    for fpath in local_dir.iterdir():
        if not fpath.is_file():
            continue
        dh = extract_date_hour(fpath.name)
        if not dh:
            continue
        try:
            data = json.loads(fpath.read_text(encoding="utf-8"))
            if not isinstance(data, list):
                data = [data]
            index.setdefault(dh, []).extend(data)
        except (json.JSONDecodeError, OSError):
            pass
    return index


def list_drive_folder(drive_svc) -> dict[str, list[dict]]:
    index: dict[str, list[dict]] = {}
    for folder_id in (DRIVE_FOLDER_BACKLOG, DRIVE_FOLDER_NEW):
        page_token = None
        while True:
            resp = (
                drive_svc.files()
                .list(
                    q=f"'{folder_id}' in parents and trashed = false",
                    fields="nextPageToken, files(id, name)",
                    pageSize=1000,
                    pageToken=page_token,
                )
                .execute()
            )
            for f in resp.get("files", []):
                dh = extract_date_hour(f["name"])
                if dh:
                    index.setdefault(dh, []).append(f)
            page_token = resp.get("nextPageToken")
            if not page_token:
                break
    return index


def download_json(drive_svc, file_id: str):
    content = drive_svc.files().get_media(fileId=file_id).execute()
    if isinstance(content, bytes):
        content = content.decode("utf-8")
    return json.loads(content)


# ---------------------------------------------------------------------------
# NDJSON / meta builders (same logic as generate_launch_ndjson.py)
# ---------------------------------------------------------------------------

MIN_HOOK_CLIP_SECS = 120
MAX_HOOK_SECS = 20


def ts_to_secs(ts: str) -> float:
    parts = ts.split(":")
    return int(parts[0]) * 3600 + int(parts[1]) * 60 + float(parts[2])


def strip_ms(ts: str) -> str:
    return ts.split(".")[0] if "." in ts else ts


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


def get_best_quote(obj: dict) -> str:
    qc_raw = obj.get("quote_candidates", "")
    if qc_raw:
        try:
            qc = json.loads(qc_raw) if isinstance(qc_raw, str) else qc_raw
            if isinstance(qc, list) and qc:
                return str(qc[0])
        except (json.JSONDecodeError, TypeError):
            pass
    return obj.get("social_media_hook", "")


def find_hook_timestamps(obj: dict) -> tuple[str | None, str | None]:
    corrected_text = obj.get("corrected_text", "")
    if not corrected_text:
        return None, None
    dur = obj.get("duration_seconds", 0)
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
    qc_raw = obj.get("quote_candidates", "")
    if qc_raw:
        try:
            qc = json.loads(qc_raw) if isinstance(qc_raw, str) else qc_raw
            if isinstance(qc, list):
                candidates.extend(str(q) for q in qc if q)
        except (json.JSONDecodeError, TypeError):
            pass
    smh = obj.get("social_media_hook", "")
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
            hook_end = strip_ms(obj.get("new_end_timestamp", transcript[end_idx][0]))
        hook_dur = ts_to_secs(hook_end) - ts_to_secs(hook_start)
        if hook_dur <= MAX_HOOK_SECS:
            return hook_start, hook_end

    for candidate in candidates:
        match = match_quote_in_transcript(candidate, transcript)
        if not match:
            continue
        start_idx, _ = match
        hook_start = strip_ms(transcript[start_idx][0])
        for i in range(start_idx + 1, min(start_idx + 15, len(transcript))):
            ts = strip_ms(transcript[i][0])
            if ts_to_secs(ts) - ts_to_secs(hook_start) >= 10:
                return hook_start, ts
        if start_idx + 1 < len(transcript):
            return hook_start, strip_ms(transcript[start_idx + 1][0])
        return hook_start, hook_start

    return None, None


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


def build_ndjson_line(clip: dict, obj: dict, title: str) -> dict:
    hook_start, hook_end = find_hook_timestamps(obj)
    return {
        "id": obj.get("production_filename") or clip["clip_id"],
        "clip_start": strip_ms(obj["new_start_timestamp"]),
        "clip_end": strip_ms(obj["new_end_timestamp"]),
        "hook_start": hook_start,
        "hook_end": hook_end,
        "video_title": title,
    }


def build_meta_entry(clip: dict, obj: dict, default_tags: list[str]) -> dict:
    title = (
        clip["seo_meta_title"]
        or obj.get("seo_meta_title_candidate", "")
        or clip["title"]
        or "Untitled"
    )
    desc_parts = []
    if clip["search_phrase"]:
        desc_parts.append(clip["search_phrase"])
    summary = clip["atomic_summary"] or obj.get("atomic_summary", "")
    if summary:
        desc_parts.append(summary)
    description_top = "\n\n".join(desc_parts) if desc_parts else title

    tags = list(default_tags)
    if clip["content_pillar"]:
        tags.append(clip["content_pillar"])
    kw = clip["teaching_keywords"] or obj.get("teaching_keywords", "")
    tags.extend(parse_keywords(kw))
    seen: set[str] = set()
    tags = [t for t in tags if not (t in seen or seen.add(t))]  # type: ignore[func-returns-value]

    return {
        "id": obj.get("production_filename", clip["clip_id"]),
        "title": title,
        "description_top": description_top,
        "tags": tags,
        "privacy": "unlisted",
        "hook_text": get_best_quote(obj),
    }


# ---------------------------------------------------------------------------
# Source recording discovery
# ---------------------------------------------------------------------------


def find_source_video(recordings_dir: Path, stamp: str) -> Optional[Path]:
    for f in recordings_dir.iterdir():
        if not f.is_file():
            continue
        if f.name.startswith(stamp) and f.suffix.lower() in (".mp4", ".ts", ".mkv"):
            if "{" not in f.name:
                return f
    return None


# ---------------------------------------------------------------------------
# Pipeline execution
# ---------------------------------------------------------------------------


def run_pipeline_for_clip(
    clip: dict,
    ndjson_line: dict,
    meta_entry: dict,
    recordings_dir: Path,
) -> Optional[str]:
    """Run slice -> trim -> fetch thumb -> upload for one clip.
    Returns YouTube video ID on success, None on failure."""

    clip_id = clip["clip_id"]
    dh = extract_date_hour(clip_id)
    if not dh:
        log.error("Cannot extract date_hour from clip_id: %s", clip_id[:80])
        return None

    stamp = dh.replace("_", " ")  # "2025-10-01_H20" -> "2025-10-01 H20"

    source_video = find_source_video(recordings_dir, stamp)
    if not source_video:
        log.error("No source video for stamp '%s' in %s", stamp, recordings_dir)
        return None

    with tempfile.TemporaryDirectory(prefix="ipf_cron_") as tmpdir:
        tmp = Path(tmpdir)

        # Write NDJSON
        ndjson_path = tmp / "batch.ndjson"
        ndjson_path.write_text(
            json.dumps(ndjson_line, ensure_ascii=False) + "\n", encoding="utf-8"
        )

        # Write meta
        meta_path = tmp / "batch_meta.json"
        meta_path.write_text(
            json.dumps([meta_entry], indent=2, ensure_ascii=False), encoding="utf-8"
        )

        # Step 1: Slice
        log.info("Slicing clip: %s", clip_id[:60])
        env = {**os.environ, **SLICE_ENV}
        result = subprocess.run(
            [
                str(SLICER_SH),
                "--source-dir", str(recordings_dir),
                "--stamp", stamp,
                "--clips", str(ndjson_path),
                str(source_video),
            ],
            capture_output=True, text=True, env=env,
        )
        if result.returncode != 0:
            log.error("Slice failed for %s:\n%s", clip_id[:60], result.stderr[-500:])
            return None

        # Find sliced output file: "STAMP {clip_id} TITLE.mp4"
        prod_id = ndjson_line["id"]
        sliced_file = None
        for f in recordings_dir.iterdir():
            if not f.is_file() or f.suffix.lower() != ".mp4":
                continue
            if not f.name.startswith(stamp):
                continue
            if "{" not in f.name:
                continue
            if prod_id in f.name:
                sliced_file = f
                break
        if not sliced_file:
            # Broader fallback: any clip file matching the stamp
            for f in recordings_dir.iterdir():
                if f.is_file() and f.name.startswith(stamp) and "{" in f.name and f.suffix.lower() == ".mp4":
                    sliced_file = f
                    break
        if not sliced_file:
            log.error("No sliced output found for %s", clip_id[:60])
            return None
        log.info("Sliced: %s", sliced_file.name)

        # Step 2: Trim silence
        log.info("Trimming silence...")
        subprocess.run(
            [str(TRIMMER_SH), str(sliced_file)],
            capture_output=True, text=True,
        )
        # Non-fatal if trim fails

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
        # Re-read meta in case thumbnail_path was added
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

        result = subprocess.run(upload_args, capture_output=True, text=True)
        if result.returncode != 0:
            log.error("Upload failed for %s:\n%s", clip_id[:60], result.stderr[-500:])
            return None

        # Parse video ID from output
        output = result.stdout + result.stderr
        m = VIDEO_ID_RE.search(output)
        if not m:
            log.error("Upload succeeded but could not parse video ID from output")
            return None

        video_id = m.group(1)
        log.info("Upload complete: %s -> https://youtube.com/watch?v=%s", clip_id[:50], video_id)
        return video_id


# ---------------------------------------------------------------------------
# Sheet writeback
# ---------------------------------------------------------------------------


def write_upload_result(sheets_write_svc, row_number: int, video_id: str, headers: list[str]) -> None:
    col = {h: i for i, h in enumerate(headers)}

    updates = []

    # yt_triage_status -> "uploaded"
    if "yt_triage_status" in col:
        col_letter = _col_to_letter(col["yt_triage_status"])
        updates.append({
            "range": f"'{SHEET_TAB}'!{col_letter}{row_number}",
            "values": [["uploaded"]],
        })

    # yt_video_id -> video ID
    if "yt_video_id" in col:
        col_letter = _col_to_letter(col["yt_video_id"])
        updates.append({
            "range": f"'{SHEET_TAB}'!{col_letter}{row_number}",
            "values": [[video_id]],
        })

    # yt_status -> "uploaded" (existing column)
    if "yt_status" in col:
        col_letter = _col_to_letter(col["yt_status"])
        updates.append({
            "range": f"'{SHEET_TAB}'!{col_letter}{row_number}",
            "values": [["uploaded"]],
        })

    if not updates:
        log.warning("No columns to update — check sheet headers")
        return

    sheets_write_svc.spreadsheets().values().batchUpdate(
        spreadsheetId=SHEET_ID,
        body={
            "valueInputOption": "USER_ENTERED",
            "data": updates,
        },
    ).execute()
    log.info("Sheet updated: row %d → uploaded, video_id=%s", row_number, video_id)


def _col_to_letter(idx: int) -> str:
    result = ""
    while True:
        result = chr(65 + idx % 26) + result
        idx = idx // 26 - 1
        if idx < 0:
            break
    return result


def get_sheet_headers(sheets_svc) -> list[str]:
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(spreadsheetId=SHEET_ID, range=f"'{SHEET_TAB}'!1:1")
        .execute()
    )
    rows = result.get("values", [])
    return rows[0] if rows else []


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
    # Check .env in script dir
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

    # Check environment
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

    # Auth
    log.info("Authenticating (read)...")
    read_creds = get_read_credentials()
    sheets_svc = build("sheets", "v4", credentials=read_creds)
    drive_svc = build("drive", "v3", credentials=read_creds)

    # Find approved clips
    approved = find_approved_clips(sheets_svc)
    if not approved:
        log.info("No approved clips — nothing to do")
        return 0

    # Get sheet headers for writeback
    headers = get_sheet_headers(sheets_svc)

    # Index JSON sources
    log.info("Indexing local JSONs...")
    local_index = index_local_jsons(DEFAULT_LOCAL_JSONS)
    log.info("Indexing Drive folders...")
    drive_index = list_drive_folder(drive_svc)

    default_tags = load_default_tags(DEFAULT_TAGS_FILE)
    json_cache: dict[str, list[dict]] = {}

    # Auth for writes (only if we have approved clips)
    log.info("Authenticating (write)...")
    write_creds = get_write_credentials()
    sheets_write_svc = build("sheets", "v4", credentials=write_creds)

    uploaded = 0
    failed = 0

    for i, clip in enumerate(approved, 1):
        clip_id = clip["clip_id"]
        log.info("--- Clip %d/%d: %s ---", i, len(approved), clip_id[:60])

        dh = extract_date_hour(clip_id)
        if not dh:
            log.warning("Cannot extract date_hour from clip_id — skipping")
            failed += 1
            continue

        # Match to JSON
        matched = None
        if dh in local_index:
            matched = match_clip_in_json(clip_id, local_index[dh])

        if not matched:
            drive_files = drive_index.get(dh, [])
            for df in drive_files:
                fid = df["id"]
                if fid not in json_cache:
                    try:
                        data = download_json(drive_svc, fid)
                        json_cache[fid] = data if isinstance(data, list) else [data]
                    except Exception as e:
                        log.warning("Drive download failed %s: %s", df["name"][:60], e)
                        continue
                matched = match_clip_in_json(clip_id, json_cache[fid])
                if matched:
                    break

        if not matched:
            log.warning("No JSON match found — skipping")
            failed += 1
            continue

        ts_start = matched.get("new_start_timestamp", "")
        ts_end = matched.get("new_end_timestamp", "")
        if not ts_start or not ts_end:
            log.warning("Missing timestamps in matched JSON — skipping")
            failed += 1
            continue

        meta = build_meta_entry(clip, matched, default_tags)
        ndjson_line = build_ndjson_line(clip, matched, meta["title"])

        video_id = run_pipeline_for_clip(clip, ndjson_line, meta, recordings_dir)
        if not video_id:
            log.error("Pipeline failed for clip — will retry next run")
            failed += 1
            continue

        # Write back to sheet
        try:
            write_upload_result(sheets_write_svc, clip["row_number"], video_id, headers)
        except Exception as e:
            log.error("Sheet writeback failed: %s", e)

        # Send Telegram notification
        send_telegram(video_id, meta.get("title", clip_id[:50]))

        uploaded += 1

    log.info("=== Cron run complete: %d uploaded, %d failed (of %d) ===", uploaded, failed, len(approved))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
