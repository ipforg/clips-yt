#!/usr/bin/env python3
"""
Fetch selected thumbnails from Google Drive for a batch of clips.

Reads the PRE-YT sheet to find which thumbnail was picked (Use Thumb column),
downloads that image from the thumbnail Drive folder, and writes the local
path into the meta JSON under a "thumbnail_path" key.

Designed to run between generate_launch_ndjson.py and upload_video.py in the
launch pipeline. Requires thumbnails to already be generated (Create Thumbs=Y
was set earlier and n8n has run).
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import time
from pathlib import Path
from typing import Optional

from google.auth.transport.requests import Request
from google.auth.exceptions import RefreshError
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import build

# ---------------------------------------------------------------------------
# Config — must match generate_launch_ndjson.py
# ---------------------------------------------------------------------------

PIPELINE_DIR = Path.home() / "Developer" / "scripts" / "ipf-video-pipeline"
CLIENT_SECRETS = PIPELINE_DIR / "client_secret.json"
TOKEN_FILE = PIPELINE_DIR / "bridge_token.json"

SCOPES = [
    "https://www.googleapis.com/auth/spreadsheets.readonly",
    "https://www.googleapis.com/auth/drive.readonly",
]

THUMB_SHEET_ID = "1g_grBz44E6f8j32VKEa-tIcs7lcUWKjnkdfl5__5Zho"
THUMB_SHEET_TAB = "PRE-YT"

THUMB_DRIVE_FOLDER_ID = "1sDom3DJ3wFK5BCa38tRP6x9PXuN8wN1M"

# PRE-YT column names we rely on
COL_IN_FILENAME = "IN Filename"
COL_USE_THUMB   = "Use Thumb"
# "Thumb 1" … "Thumb 6" are expected to contain timestamps or file identifiers
THUMB_COLS = ["Thumb 1", "Thumb 2", "Thumb 3", "Thumb 4", "Thumb 5", "Thumb 6"]

# "# 1" → 1,  "# 2" → 2, etc.
USE_THUMB_RE = re.compile(r"#\s*(\d+)")

RECORDING_DATE_RE = re.compile(r"(\d{4}-\d{2}-\d{2})")
RECORDING_HOUR_RE = re.compile(r"H(\d{2})")

log = logging.getLogger("fetch_thumbnails")


# ---------------------------------------------------------------------------
# Auth (mirrors generate_launch_ndjson.py)
# ---------------------------------------------------------------------------


def get_credentials() -> Credentials:
    if not CLIENT_SECRETS.exists():
        raise FileNotFoundError(f"Missing OAuth client secrets: {CLIENT_SECRETS}")

    creds = None
    if TOKEN_FILE.exists():
        creds = Credentials.from_authorized_user_file(str(TOKEN_FILE), SCOPES)

    if creds and creds.expired and creds.refresh_token:
        try:
            creds.refresh(Request())
        except RefreshError:
            log.warning("Token refresh failed — will re-auth via browser")
            creds = None

    if not creds or not creds.valid:
        log.info("Opening browser for OAuth consent (Sheets + Drive readonly)...")
        flow = InstalledAppFlow.from_client_secrets_file(str(CLIENT_SECRETS), SCOPES)
        creds = flow.run_local_server(
            port=0, access_type="offline", prompt="consent"
        )

    TOKEN_FILE.write_text(creds.to_json(), encoding="utf-8")
    TOKEN_FILE.chmod(0o600)
    return creds


# ---------------------------------------------------------------------------
# PRE-YT sheet reader
# ---------------------------------------------------------------------------


def read_preyt_sheet(sheets_svc) -> list[dict]:
    """
    Returns a list of dicts for rows that have Use Thumb populated.
    Each dict has: recording_date, in_filename, use_thumb_num, thumb_timestamps (list[str])
    """
    # Columns A through AG (cols 1–33).  AG = col index 32 (0-based).
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(
            spreadsheetId=THUMB_SHEET_ID,
            range=f"'{THUMB_SHEET_TAB}'!A:AG",
        )
        .execute()
    )
    rows = result.get("values", [])
    if not rows:
        log.warning("PRE-YT sheet returned no rows")
        return []

    headers = rows[0]
    col = {h: i for i, h in enumerate(headers)}

    missing = [c for c in [COL_IN_FILENAME, COL_USE_THUMB] + THUMB_COLS if c not in col]
    if missing:
        log.error("PRE-YT missing columns: %s", missing)
        return []

    fn_idx       = col[COL_IN_FILENAME]
    use_idx      = col[COL_USE_THUMB]
    thumb_idxs   = [col[c] for c in THUMB_COLS]

    entries = []
    for row in rows[1:]:
        def g(idx: int) -> str:
            return row[idx].strip() if idx < len(row) else ""

        use_raw = g(use_idx)
        if not use_raw:
            continue  # thumbnail not yet picked

        m = USE_THUMB_RE.search(use_raw)
        if not m:
            log.debug("Unrecognised Use Thumb value: %r", use_raw)
            continue

        thumb_num = int(m.group(1))  # 1-based
        fn        = g(fn_idx)
        rd        = RECORDING_DATE_RE.search(fn)
        if not rd:
            continue

        thumb_timestamps = [g(idx) for idx in thumb_idxs]

        hour_m = RECORDING_HOUR_RE.search(fn)
        entries.append({
            "recording_date": rd.group(1),
            "recording_hour": hour_m.group(1) if hour_m else "",
            "in_filename": fn,
            "use_thumb_num": thumb_num,
            "selected_timestamp": thumb_timestamps[thumb_num - 1] if thumb_num <= len(thumb_timestamps) else "",
            "all_timestamps": thumb_timestamps,
        })

    log.info("PRE-YT: %d rows with Use Thumb set", len(entries))
    return entries


# ---------------------------------------------------------------------------
# Drive thumbnail listing
# ---------------------------------------------------------------------------


def list_thumb_folder(drive_svc) -> list[dict]:
    """List all files in the thumbnail Drive folder."""
    files = []
    page_token = None
    while True:
        resp = (
            drive_svc.files()
            .list(
                q=f"'{THUMB_DRIVE_FOLDER_ID}' in parents and trashed = false",
                fields="nextPageToken, files(id, name, mimeType)",
                pageSize=1000,
                pageToken=page_token,
            )
            .execute()
        )
        files.extend(resp.get("files", []))
        page_token = resp.get("nextPageToken")
        if not page_token:
            break

    log.info("Thumbnail Drive folder: %d file(s)", len(files))
    return files


def download_drive_file(drive_svc, file_id: str, dest: Path) -> None:
    content = drive_svc.files().get_media(fileId=file_id).execute()
    if isinstance(content, bytes):
        dest.write_bytes(content)
    else:
        dest.write_bytes(content.encode("utf-8"))


# ---------------------------------------------------------------------------
# Matching: clip → PRE-YT row → Drive file
# ---------------------------------------------------------------------------


def _extract_recording_date(text: str) -> str:
    m = RECORDING_DATE_RE.search(text)
    return m.group(1) if m else ""


def _extract_recording_hour(text: str) -> str:
    m = RECORDING_HOUR_RE.search(text)
    return m.group(1) if m else ""


def find_preyt_row_for_clip(
    clip_id: str,
    clip_title: str,
    preyt_entries: list[dict],
) -> Optional[dict]:
    """
    Match a clip to a PRE-YT row using date + hour (H##).

    PRE-YT IN Filename: "2025-07-23 H08 [SM] sitas report..."
    0G clip_id:          "2026-06-06_H09 ~ pre-yt.ts ~ Title ~ ..."

    Matches on date+hour first. Falls back to date-only when neither
    the clip nor the PRE-YT row has an hour tag.
    """
    clip_date = _extract_recording_date(clip_id)
    if not clip_date:
        return None

    clip_hour = _extract_recording_hour(clip_id)

    date_hour_matches = []
    date_only_matches = []

    for entry in preyt_entries:
        if entry["recording_date"] != clip_date:
            continue
        entry_hour = entry.get("recording_hour", "")
        if clip_hour and entry_hour and clip_hour == entry_hour:
            date_hour_matches.append(entry)
        elif not clip_hour and not entry_hour:
            date_only_matches.append(entry)
        elif not entry_hour:
            date_only_matches.append(entry)

    if date_hour_matches:
        return date_hour_matches[0]
    if date_only_matches:
        return date_only_matches[0]
    return None


THUMB_TS_RE = re.compile(r"(\d{2}) (\w{3}) (\d{2}) (\d{2}):(\d{2})")
MONTH_MAP = {
    "jan": "01", "feb": "02", "mar": "03", "apr": "04",
    "may": "05", "jun": "06", "jul": "07", "aug": "08",
    "sep": "09", "oct": "10", "nov": "11", "dec": "12",
}


def _thumb_ts_to_drive_prefix(ts: str) -> str:
    """
    Convert PRE-YT Thumb timestamp to Drive filename prefix.

    PRE-YT format:  "01 Oct 25 16:44" or "01 Oct 25 16:44 ✓"
    Drive format:   "2025-10-01_16-44-"
    """
    ts = ts.replace("✓", "").strip()
    m = THUMB_TS_RE.match(ts)
    if not m:
        return ""
    day, mon_str, yr2, hour, minute = m.groups()
    mon = MONTH_MAP.get(mon_str.lower(), "")
    if not mon:
        return ""
    year = f"20{yr2}"
    return f"{year}-{mon}-{day}_{hour}-{minute}-"


def find_drive_file_for_thumb(
    entry: dict,
    drive_files: list[dict],
) -> Optional[dict]:
    """
    Find the Drive image file for the selected thumbnail.

    PRE-YT Thumb columns contain generation timestamps like "01 Oct 25 16:44".
    Drive filenames are "2025-10-01_16-44-33_THUMB.jpg" (generation timestamp).
    We match by converting the Thumb timestamp to a Drive filename prefix.
    """
    num = entry["use_thumb_num"]
    selected_ts = entry.get("selected_timestamp", "")
    if not selected_ts or selected_ts == "-":
        log.debug("No timestamp for selected thumb %d", num)
        return None

    prefix = _thumb_ts_to_drive_prefix(selected_ts)
    if not prefix:
        log.warning("Could not parse Thumb timestamp: %r", selected_ts)
        return None

    image_exts = {".jpg", ".jpeg", ".png", ".webp"}
    for f in drive_files:
        name = f["name"]
        ext = Path(name).suffix.lower()
        if ext not in image_exts:
            continue
        if name.startswith(prefix):
            return f

    # No exact match — log for debugging
    date_part = prefix[:10]  # "2025-10-01"
    available = [f["name"] for f in drive_files if date_part in f["name"]]
    log.warning(
        "No Drive thumbnail matching prefix %r. Files with date %s: %s",
        prefix, date_part, available[:10] or "(none)",
    )
    return None


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(
        description="Download selected thumbnails from Drive and annotate meta JSON",
    )
    p.add_argument(
        "--meta-file",
        type=Path,
        required=True,
        help="Path to launch_batch_meta.json (modified in place)",
    )
    p.add_argument(
        "--thumb-dir",
        type=Path,
        help="Local directory to save thumbnail images (default: same dir as meta file)",
    )
    p.add_argument(
        "--poll-wait",
        type=int,
        default=0,
        metavar="SECONDS",
        help=(
            "If >0, wait this many seconds before reading PRE-YT "
            "(give n8n time to finish generating thumbnails)"
        ),
    )
    p.add_argument("--dry-run", action="store_true", help="Show matches without downloading")
    p.add_argument("--verbose", action="store_true")
    args = p.parse_args(argv)

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s | %(levelname)s | %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    if not args.meta_file.exists():
        log.error("Meta file not found: %s", args.meta_file)
        return 1

    thumb_dir = args.thumb_dir or args.meta_file.parent
    if not args.dry_run:
        thumb_dir.mkdir(parents=True, exist_ok=True)

    meta: list[dict] = json.loads(args.meta_file.read_text(encoding="utf-8"))
    if not meta:
        log.warning("Meta file is empty — nothing to do")
        return 0

    if args.poll_wait > 0:
        log.info("Waiting %ds for n8n thumbnail generation...", args.poll_wait)
        time.sleep(args.poll_wait)

    log.info("Authenticating...")
    creds = get_credentials()
    sheets_svc = build("sheets", "v4", credentials=creds)
    drive_svc  = build("drive", "v3", credentials=creds)

    preyt_entries = read_preyt_sheet(sheets_svc)
    drive_files   = list_thumb_folder(drive_svc)

    matched = 0
    for entry in meta:
        clip_id    = entry.get("id", "")
        clip_title = entry.get("title", "")

        preyt_row = find_preyt_row_for_clip(clip_id, clip_title, preyt_entries)
        if not preyt_row:
            log.debug("No PRE-YT row for clip: %s", clip_id[:60])
            continue

        drive_file = find_drive_file_for_thumb(preyt_row, drive_files)
        if not drive_file:
            log.warning("No thumbnail Drive file for clip: %s", clip_id[:60])
            continue

        ext        = Path(drive_file["name"]).suffix.lower() or ".jpg"
        safe_id    = re.sub(r"[^\w\-]", "_", clip_id)[:80]
        local_path = thumb_dir / f"{safe_id}_thumb{ext}"

        if args.dry_run:
            log.info("[DRY RUN] %s → %s → %s", clip_id[:50], drive_file["name"], local_path.name)
            continue

        log.info("Downloading thumbnail for %s ← %s", clip_id[:50], drive_file["name"])
        download_drive_file(drive_svc, drive_file["id"], local_path)
        entry["thumbnail_path"] = str(local_path)
        matched += 1

    if not args.dry_run:
        args.meta_file.write_text(
            json.dumps(meta, indent=2, ensure_ascii=False), encoding="utf-8"
        )
        log.info("Updated meta file: %d thumbnail(s) resolved", matched)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
