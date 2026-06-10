#!/usr/bin/env python3
"""
Bridge: Video Production sheet → NDJSON for slice_clips.sh + YouTube metadata.

Requires: google-api-python-client, google-auth, google-auth-oauthlib
(already in requirements.txt)
"""

from __future__ import annotations

import argparse
import json
import logging
import re
import sys
from pathlib import Path
from typing import Any, Optional

from google.auth.transport.requests import Request
from google.auth.exceptions import RefreshError
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import build

# ---------------------------------------------------------------------------
# Config
# ---------------------------------------------------------------------------

SCOPES = [
    "https://www.googleapis.com/auth/spreadsheets.readonly",
    "https://www.googleapis.com/auth/drive.readonly",
]

PIPELINE_DIR = Path.home() / "Developer" / "scripts" / "ipf-video-pipeline"
CLIENT_SECRETS = PIPELINE_DIR / "client_secret.json"
TOKEN_FILE = PIPELINE_DIR / "bridge_token.json"

SHEET_ID = "1rRVGR_vckaZQrzpmiFn1TuOE2Zg5MTWn-WXV4MOOoZY"
SHEET_TAB = "Video Production"
# Drive folders containing clip JSONs (search both)
DRIVE_FOLDER_BACKLOG = "1s2mqvFgHun-rVpoQhclPqrLz38KSVn8H"  # #0J 4847 CLIPS.BACKLOG.DONE.JSONS (old recordings, no hooks)
DRIVE_FOLDER_NEW     = "1LSFO1IWmqhhZMBs6kSIXbQgs6bcpTq25"  # New live satsang recordings (has hooks)

REPO_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_TAGS_FILE = REPO_ROOT / "data" / "youtube_default_tags.txt"
DEFAULT_LOCAL_JSONS = PIPELINE_DIR / "0g_jsons"

LONG_TIERS = {"A", "B", "C"}
SHORT_TIERS = {"S-A", "S-B", "S-C"}
ALL_TIERS = {"A", "B", "C", "S-A", "S-B", "S-C", "hold"}

DATE_HOUR_RE = re.compile(r"(\d{4}-\d{2}-\d{2})[_ ]H(\d{2})")
TIMESTAMP_RE = re.compile(r"\[(\d{2}:\d{2}:\d{2}(?:\.\d+)?)\]")

MIN_HOOK_CLIP_SECS = 120
MAX_HOOK_SECS = 20

# Thumbnail triggering — PRE-YT tab (populated by #0-C Pre-YT Clip Processor)
THUMB_SHEET_ID = "1g_grBz44E6f8j32VKEa-tIcs7lcUWKjnkdfl5__5Zho"
THUMB_SHEET_TAB = "PRE-YT"
SHEETS_WRITE_TOKEN = PIPELINE_DIR / "sheets_token.json"

THUMB_DRIVE_FOLDER_ID = "1sDom3DJ3wFK5BCa38tRP6x9PXuN8wN1M"

log = logging.getLogger("generate_launch_ndjson")

# ---------------------------------------------------------------------------
# Auth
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


def get_sheets_write_credentials() -> Credentials:
    if not SHEETS_WRITE_TOKEN.exists():
        raise FileNotFoundError(
            f"Missing Sheets write token: {SHEETS_WRITE_TOKEN}\n"
            "Run with spreadsheets (not readonly) scope to create it."
        )
    creds = Credentials.from_authorized_user_file(
        str(SHEETS_WRITE_TOKEN), ["https://www.googleapis.com/auth/spreadsheets"]
    )
    if creds.expired and creds.refresh_token:
        try:
            creds.refresh(Request())
            SHEETS_WRITE_TOKEN.write_text(creds.to_json(), encoding="utf-8")
            SHEETS_WRITE_TOKEN.chmod(0o600)
        except RefreshError:
            raise RuntimeError("Sheets write token refresh failed — re-auth needed")
    return creds


# ---------------------------------------------------------------------------
# Thumbnail triggering — find quote rows in PRE-YT, set Create Thumbs = Y
# ---------------------------------------------------------------------------

RECORDING_DATE_RE = re.compile(r"(\d{4}-\d{2}-\d{2})")


def get_best_quote(obj: dict) -> str:
    qc_raw = obj.get("quote_candidates", "")
    if qc_raw:
        try:
            qc = json.loads(qc_raw) if isinstance(qc_raw, str) else qc_raw
            if isinstance(qc, list) and qc:
                return str(qc[0])
        except (json.JSONDecodeError, TypeError):
            pass
    smh = obj.get("social_media_hook", "")
    if smh:
        return smh
    return ""


def _extract_recording_date(filename: str) -> str:
    m = RECORDING_DATE_RE.search(filename)
    return m.group(1) if m else ""


def _fuzzy_quote_match(quote: str, og_quote: str, threshold: int = 5) -> bool:
    nq = normalize_text(quote)
    no = normalize_text(og_quote)
    if not nq or not no:
        return False
    qw = nq.split()
    ow = no.split()
    if len(qw) < 3 or len(ow) < 3:
        return False
    head = " ".join(qw[:threshold])
    return head in no


def trigger_thumbnail_rows(
    matched_clips: list[tuple[dict, dict]],
    sheets_write_svc,
) -> int:
    # Read only columns we need: IN Filename (A), OG Quote (G), Create Thumbs (Z)
    result = (
        sheets_write_svc.spreadsheets()
        .values()
        .get(
            spreadsheetId=THUMB_SHEET_ID,
            range=f"'{THUMB_SHEET_TAB}'!A:Z",
        )
        .execute()
    )
    rows = result.get("values", [])
    if not rows:
        log.warning("PRE-YT sheet is empty — cannot trigger thumbnails")
        return 0

    headers = rows[0]
    col = {h: i for i, h in enumerate(headers)}

    for rc in ("IN Filename", "OG Quote", "Create Thumbs"):
        if rc not in col:
            log.error("PRE-YT missing required column: %s", rc)
            return 0

    fn_idx = col["IN Filename"]
    quote_idx = col["OG Quote"]
    create_idx = col["Create Thumbs"]

    # Index PRE-YT rows by recording date for fast lookup
    date_rows: dict[str, list[tuple[int, list]]] = {}
    for row_num, row in enumerate(rows[1:], 2):
        fn = row[fn_idx].strip() if fn_idx < len(row) else ""
        rd = _extract_recording_date(fn)
        if rd:
            date_rows.setdefault(rd, []).append((row_num, row))

    triggered = 0
    updates: list[dict] = []

    for clip, obj in matched_clips:
        clip_id = clip["clip_id"]
        clip_date = _extract_recording_date(clip_id)
        if not clip_date:
            log.debug("No date in clip_id for thumbnail match: %s", clip_id[:60])
            continue

        quote = get_best_quote(obj)
        if not quote:
            log.debug("No quote for thumbnail: %s", clip_id[:60])
            continue

        candidates = date_rows.get(clip_date, [])
        if not candidates:
            log.debug("No PRE-YT rows for date %s", clip_date)
            continue

        best_row_num = None
        for row_num, row in candidates:
            og = row[quote_idx].strip() if quote_idx < len(row) else ""
            status = row[create_idx].strip().upper() if create_idx < len(row) else ""
            if status == "Y":
                continue
            if _fuzzy_quote_match(quote, og):
                best_row_num = row_num
                break

        if not best_row_num:
            log.debug("No matching TODO quote in PRE-YT for: %s", clip_id[:60])
            continue

        # Create Thumbs is column Z (index 25, 1-indexed = col 26 = Z)
        cell = f"'{THUMB_SHEET_TAB}'!{chr(65 + create_idx)}{best_row_num}"
        updates.append({
            "range": cell,
            "values": [["Y"]],
        })
        triggered += 1
        log.info("Thumbnail trigger: row %d ← Y  (date=%s, clip=%s)",
                 best_row_num, clip_date, clip_id[:50])

    if not updates:
        log.info("No PRE-YT rows to trigger for thumbnails")
        return 0

    sheets_write_svc.spreadsheets().values().batchUpdate(
        spreadsheetId=THUMB_SHEET_ID,
        body={
            "valueInputOption": "USER_ENTERED",
            "data": updates,
        },
    ).execute()

    log.info("Triggered %d thumbnail row(s) on PRE-YT", triggered)
    return triggered


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def extract_date_hour(text: str) -> Optional[str]:
    m = DATE_HOUR_RE.search(text)
    if not m:
        return None
    return f"{m.group(1)}_H{m.group(2)}"


def load_default_tags(path: Path) -> list[str]:
    if not path.exists():
        return []
    return [
        line.strip()
        for line in path.read_text(encoding="utf-8").splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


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


def dedupe(items: list[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for x in items:
        if x not in seen:
            seen.add(x)
            out.append(x)
    return out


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
    """Split corrected_text into (timestamp, spoken_text) pairs.
    Handles both line-per-segment and single-line-with-embedded-timestamps."""
    parts = re.split(r"(\[\d{2}:\d{2}:\d{2}(?:\.\d+)?\])", corrected_text)
    result: list[tuple[str, str]] = []
    i = 1
    while i < len(parts) - 1:
        m = TIMESTAMP_RE.match(parts[i])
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
            hook_end = strip_ms(
                obj.get("new_end_timestamp", transcript[end_idx][0])
            )
        hook_dur = ts_to_secs(hook_end) - ts_to_secs(hook_start)
        if hook_dur <= MAX_HOOK_SECS:
            return hook_start, hook_end

    # All candidates exceeded MAX_HOOK_SECS — use the first match, cap duration
    for candidate in candidates:
        match = match_quote_in_transcript(candidate, transcript)
        if not match:
            continue
        start_idx, _ = match
        hook_start = strip_ms(transcript[start_idx][0])
        # Walk forward from start to find a natural end within the cap
        for i in range(start_idx + 1, min(start_idx + 15, len(transcript))):
            ts = strip_ms(transcript[i][0])
            if ts_to_secs(ts) - ts_to_secs(hook_start) >= 10:
                return hook_start, ts
        if start_idx + 1 < len(transcript):
            return hook_start, strip_ms(transcript[start_idx + 1][0])
        return hook_start, hook_start

    return None, None


# ---------------------------------------------------------------------------
# Sheet
# ---------------------------------------------------------------------------


def read_sheet(sheets_svc, tiers: set[str], skip_uploaded: bool) -> list[dict]:
    result = (
        sheets_svc.spreadsheets()
        .values()
        .get(spreadsheetId=SHEET_ID, range=f"'{SHEET_TAB}'")
        .execute()
    )
    rows = result.get("values", [])
    if not rows:
        raise RuntimeError("Sheet is empty")

    headers = rows[0]
    col = {h: i for i, h in enumerate(headers)}

    for req in ("clip_id", "launch_tier"):
        if req not in col:
            raise RuntimeError(f"Missing required column: {req}")

    def g(row: list, name: str) -> str:
        idx = col.get(name)
        if idx is None or idx >= len(row):
            return ""
        return str(row[idx]).strip()

    clips = []
    for row in rows[1:]:
        tier = g(row, "launch_tier")
        if tier not in tiers:
            continue

        clip_id = g(row, "clip_id")
        if not clip_id:
            continue

        if skip_uploaded and g(row, "yt_status"):
            continue

        # Skip clips that have been triaged out (backup or rejected)
        # Empty status = not yet triaged = include (backwards compatible)
        triage = g(row, "yt_triage_status").lower()
        if triage in ("backup", "rejected"):
            continue

        if tier in LONG_TIERS:
            pri_raw = g(row, "long_priority")
        elif tier in SHORT_TIERS:
            pri_raw = g(row, "short_priority")
        else:
            pri_raw = g(row, "hold_rank")

        try:
            priority = int(pri_raw)
        except (ValueError, TypeError):
            priority = 999_999

        clips.append(
            {
                "clip_id": clip_id,
                "title": g(row, "title"),
                "launch_tier": tier,
                "priority": priority,
                "content_pillar": g(row, "content_pillar"),
                "seo_meta_title": g(row, "seo_meta_title"),
                "search_phrase": g(row, "search_phrase"),
                "atomic_summary": g(row, "atomic_summary"),
                "teaching_keywords": g(row, "teaching_keywords"),
            }
        )

    clips.sort(key=lambda c: c["priority"])
    return clips


# ---------------------------------------------------------------------------
# Drive
# ---------------------------------------------------------------------------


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

    total = sum(len(v) for v in index.values())
    log.info("Drive index: %d files across %d date-hours", total, len(index))
    return index


def download_json(drive_svc, file_id: str) -> Any:
    content = drive_svc.files().get_media(fileId=file_id).execute()
    if isinstance(content, bytes):
        content = content.decode("utf-8")
    return json.loads(content)


# ---------------------------------------------------------------------------
# Local JSON index
# ---------------------------------------------------------------------------


def index_local_jsons(local_dir: Path) -> dict[str, list[dict]]:
    index: dict[str, list[dict]] = {}
    if not local_dir.is_dir():
        log.warning("Local JSON dir not found: %s", local_dir)
        return index

    count = 0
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
            count += len(data)
        except (json.JSONDecodeError, OSError) as e:
            log.warning("Failed to read local JSON %s: %s", fpath.name[:60], e)

    log.info("Local index: %d clips across %d date-hours", count, len(index))
    return index


# ---------------------------------------------------------------------------
# Normalise JSON formats
# ---------------------------------------------------------------------------


def normalise_clip_obj(obj: dict) -> dict:
    """Handle both mastered (flat) and 0-C (nested) JSON formats."""
    if "new_start_timestamp" in obj:
        return obj

    # 0-C nested format: metadata.clip.start_time / end_time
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


# ---------------------------------------------------------------------------
# Matching
# ---------------------------------------------------------------------------


def match_clip_in_json(clip_id: str, json_data: list[dict]) -> Optional[dict]:
    # Primary: file_name is a prefix of clip_id
    for obj in json_data:
        fn = obj.get("file_name", "")
        if fn and clip_id.startswith(fn):
            return normalise_clip_obj(obj)

    # Fallback: match first 3 tilde-segments (date_HNN ~ file ~ title)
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


# ---------------------------------------------------------------------------
# Output builders
# ---------------------------------------------------------------------------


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


def build_meta_entry(
    clip: dict, obj: dict, default_tags: list[str]
) -> dict:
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
    tags = dedupe(tags)

    return {
        "id": obj.get("production_filename", clip["clip_id"]),
        "title": title,
        "description_top": description_top,
        "tags": tags,
        "privacy": "unlisted",
        "hook_text": get_best_quote(obj),
    }


# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------


def main(argv: list[str] | None = None) -> int:
    p = argparse.ArgumentParser(
        description="Generate NDJSON + meta from Video Production sheet + Drive JSONs",
    )
    p.add_argument("--tier", default="A,B", help="Comma-separated tiers (default: A,B)")
    p.add_argument("--batch-size", type=int, default=10, help="Max clips (default: 10)")
    p.add_argument("--skip-uploaded", action="store_true", help="Skip non-blank yt_status")
    p.add_argument("--output-dir", type=Path, help="Output directory (required unless --dry-run)")
    p.add_argument("--output-prefix", default="launch_batch", help="Filename prefix")
    p.add_argument("--local-jsons", type=Path, default=DEFAULT_LOCAL_JSONS,
                   help=f"Local JSON dir (default: {DEFAULT_LOCAL_JSONS})")
    p.add_argument("--drive-only", action="store_true",
                   help="Skip local JSONs, use Drive folder only")
    p.add_argument("--dry-run", action="store_true", help="Preview only, no file writes")
    p.add_argument("--trigger-thumbnails", action="store_true",
                   help="Set Create Thumbs=Y on matching PRE-YT rows to trigger n8n thumbnail generation")
    p.add_argument("--verbose", action="store_true")
    args = p.parse_args(argv)

    logging.basicConfig(
        level=logging.DEBUG if args.verbose else logging.INFO,
        format="%(asctime)s | %(levelname)s | %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    tiers = {t.strip() for t in args.tier.split(",")}
    bad = tiers - ALL_TIERS
    if bad:
        log.error("Invalid tier(s): %s  (valid: %s)", bad, sorted(ALL_TIERS))
        return 1

    if not args.dry_run and not args.output_dir:
        log.error("--output-dir required when not using --dry-run")
        return 1

    # --- auth ---
    log.info("Authenticating...")
    creds = get_credentials()
    sheets_svc = build("sheets", "v4", credentials=creds)
    drive_svc = build("drive", "v3", credentials=creds)

    # --- read sheet ---
    log.info("Reading Video Production sheet (tiers: %s)...", ", ".join(sorted(tiers)))
    clips = read_sheet(sheets_svc, tiers, args.skip_uploaded)
    log.info("Sheet: %d clips match filters", len(clips))
    if not clips:
        log.warning("No clips found — nothing to do")
        return 0

    clips = clips[: args.batch_size]
    log.info("Batch: %d clips (priority %d → %d)",
             len(clips), clips[0]["priority"], clips[-1]["priority"])

    # --- index sources ---
    local_index: dict[str, list[dict]] = {}
    if not args.drive_only:
        log.info("Indexing local JSONs: %s", args.local_jsons)
        local_index = index_local_jsons(args.local_jsons)

    log.info("Indexing Drive folder...")
    drive_index = list_drive_folder(drive_svc)

    # --- match + build ---
    default_tags = load_default_tags(DEFAULT_TAGS_FILE)
    ndjson_lines: list[dict] = []
    meta_entries: list[dict] = []
    matched_pairs: list[tuple[dict, dict]] = []
    json_cache: dict[str, list[dict]] = {}
    skipped = 0

    for i, clip in enumerate(clips, 1):
        clip_id = clip["clip_id"]
        dh = extract_date_hour(clip_id)

        if not dh:
            log.warning("[%d/%d] SKIP no date+hour: %s", i, len(clips), clip_id[:80])
            skipped += 1
            continue

        # Try local first, then Drive
        matched = None
        source = ""

        if dh in local_index:
            matched = match_clip_in_json(clip_id, local_index[dh])
            if matched:
                source = "local"

        if not matched:
            drive_files = drive_index.get(dh, [])
            for df in drive_files:
                fid = df["id"]
                if fid not in json_cache:
                    try:
                        data = download_json(drive_svc, fid)
                        json_cache[fid] = data if isinstance(data, list) else [data]
                    except Exception as e:
                        log.warning("Download failed %s: %s", df["name"][:60], e)
                        continue
                matched = match_clip_in_json(clip_id, json_cache[fid])
                if matched:
                    source = "drive"
                    break

        if not matched:
            log.warning("[%d/%d] SKIP no match (local+drive): %s",
                        i, len(clips), clip_id[:80])
            skipped += 1
            continue

        ts_start = matched.get("new_start_timestamp", "")
        ts_end = matched.get("new_end_timestamp", "")
        if not ts_start or not ts_end:
            log.warning("[%d/%d] SKIP missing timestamps: %s", i, len(clips), clip_id[:80])
            skipped += 1
            continue

        meta = build_meta_entry(clip, matched, default_tags)
        line = build_ndjson_line(clip, matched, meta["title"])

        ndjson_lines.append(line)
        meta_entries.append(meta)
        matched_pairs.append((clip, matched))

        tag = "DRY" if args.dry_run else "OK"
        hook_info = f"hook={line['hook_start']}→{line['hook_end']}" if line["hook_start"] else "no-hook"
        log.info("[%d/%d] %s pri=%-4d %s [%s]  %s→%s  %s  %s",
                 i, len(clips), tag, clip["priority"], clip["launch_tier"],
                 source, ts_start, ts_end, hook_info, meta["title"][:50])

    log.info("Result: %d matched, %d skipped (of %d)",
             len(ndjson_lines), skipped, len(clips))

    if not ndjson_lines:
        log.warning("No clips matched — nothing to write")
        return 0

    # --- trigger thumbnails (early — before slicing) ---
    if args.trigger_thumbnails and not args.dry_run:
        log.info("Triggering thumbnails on PRE-YT sheet...")
        try:
            write_creds = get_sheets_write_credentials()
            write_svc = build("sheets", "v4", credentials=write_creds)
            triggered = trigger_thumbnail_rows(matched_pairs, write_svc)
            log.info("Thumbnails: %d PRE-YT row(s) set to Y", triggered)
        except Exception as e:
            log.error("Thumbnail trigger failed: %s", e)

    # --- dry-run preview ---
    if args.dry_run:
        print("\n--- Sample NDJSON (line 1) ---")
        print(json.dumps(ndjson_lines[0]))
        print("\n--- Sample meta (entry 1) ---")
        print(json.dumps(meta_entries[0], indent=2, ensure_ascii=False))
        if len(ndjson_lines) > 1:
            print(f"\n(+ {len(ndjson_lines) - 1} more clips)")
        return 0

    # --- write output ---
    args.output_dir.mkdir(parents=True, exist_ok=True)
    ndjson_path = args.output_dir / f"{args.output_prefix}.ndjson"
    meta_path = args.output_dir / f"{args.output_prefix}_meta.json"

    with open(ndjson_path, "w", encoding="utf-8") as f:
        for line in ndjson_lines:
            f.write(json.dumps(line, ensure_ascii=False) + "\n")

    with open(meta_path, "w", encoding="utf-8") as f:
        json.dump(meta_entries, f, indent=2, ensure_ascii=False)

    log.info("Wrote %d clips:", len(ndjson_lines))
    log.info("  NDJSON → %s", ndjson_path)
    log.info("  Meta   → %s", meta_path)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
