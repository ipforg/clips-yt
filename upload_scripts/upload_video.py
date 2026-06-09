#!/usr/bin/env python3
"""
YouTube uploader (local script) using OAuth "Installed App" flow.

Adds IPF-specific defaults:
- Default tags loaded from: data/youtube_default_tags.txt (one tag per line)
- Automatic creation-timestamp tag: "YYYY-MM-DD HHH" (file creation time)
- Description template loaded from: data/youtube_description_template.txt
- Enforces max tag count (<= 500), and description validation

Dry-run behavior:
- Still validates inputs (file exists, template/tag files exist, tag limit, description sanitization/length).
- Skips OAuth and network calls (no token refresh, no API client creation).
"""

from __future__ import annotations

import argparse
import logging
import re
import sys
import time
from dataclasses import dataclass
from datetime import datetime
from enum import Enum
from pathlib import Path
from typing import Any, Optional, Sequence, cast

from google.auth.transport.requests import Request
from google.auth.exceptions import RefreshError
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import Resource, build
from googleapiclient.errors import HttpError
from googleapiclient.http import MediaFileUpload

# -----------------------------------------------------------------------------
# CONFIG DIRECTORY (FIXED, NON-RELATIVE)
# -----------------------------------------------------------------------------

def ipf_config_dir() -> Path:
    """
    Fixed config directory for IPF automation scripts.

    Location:
        ~/.config/ipf-scripts/
    """
    return Path.home() / ".config" / "ipf-scripts"


CONFIG_DIR = ipf_config_dir()

CLIENT_SECRETS_FILE = CONFIG_DIR / "youtube-client-secrets.json"
TOKEN_FILE = CONFIG_DIR / "youtube-token.json"
DEFAULT_LOG_FILE = CONFIG_DIR / "upload_video.log"

# -----------------------------------------------------------------------------
# REPO FILE LOCATIONS
# -----------------------------------------------------------------------------


def repo_root() -> Path:
    """
    Resolve repo root based on this file's location.

    Assumes this script lives at: <repo>/scripts/upload_video.py
    """
    return Path(__file__).resolve().parents[1]


DEFAULT_TAGS_FILE = repo_root() / "data" / "youtube_default_tags.txt"
DESCRIPTION_TEMPLATE_FILE = repo_root() / "data" / "youtube_description_template.txt"

# -----------------------------------------------------------------------------
# CONSTANTS / DEFAULTS
# -----------------------------------------------------------------------------

SCOPES: list[str] = [
    "https://www.googleapis.com/auth/youtube.upload",
    "https://www.googleapis.com/auth/youtube.force-ssl",  # required for thumbnails.set
]

DEFAULT_MADE_FOR_KIDS: bool = False

# YouTube description limit is commonly documented as 5,000 characters.
# We enforce it strictly to avoid API 400 invalidDescription failures.
MAX_DESCRIPTION_CHARS: int = 5000

# Your strict requirement:
MAX_TAGS: int = 500  # STRICT

# Guard against accidentally uploading placeholders.
PLACEHOLDER_MARKERS: tuple[str, ...] = ("<<<", ">>>")

DEFAULT_DESCRIPTION_TEMPLATE: str = (
    "An excerpt from Enlightened Teacher Rohan's Satsang interactions. "
    "Recorded on {human_date}."
)


def default_title_from_file(file_path: Path) -> str:
    """Derive a human-readable title from a filename."""
    return file_path.stem.replace("_", " ").strip()


# -----------------------------------------------------------------------------
# ENUMS
# -----------------------------------------------------------------------------


class PrivacyStatus(str, Enum):
    PUBLIC = "public"
    UNLISTED = "unlisted"
    PRIVATE = "private"


class VideoCategory(str, Enum):
    """
    YouTube video category IDs.

    Reference:
        https://developers.google.com/youtube/v3/docs/videoCategories/list
    """

    FILM_AND_ANIMATION = "1"
    AUTOS_AND_VEHICLES = "2"
    MUSIC = "10"
    PETS_AND_ANIMALS = "15"
    SPORTS = "17"
    TRAVEL_AND_EVENTS = "19"
    GAMING = "20"
    PEOPLE_AND_BLOGS = "22"
    COMEDY = "23"
    ENTERTAINMENT = "24"
    NEWS_AND_POLITICS = "25"
    HOWTO_AND_STYLE = "26"
    EDUCATION = "27"
    SCIENCE_AND_TECHNOLOGY = "28"
    NONPROFITS_AND_ACTIVISM = "29"


DEFAULT_VIDEO_CATEGORY = VideoCategory.NONPROFITS_AND_ACTIVISM
DEFAULT_PRIVACY_STATUS = PrivacyStatus.UNLISTED

# -----------------------------------------------------------------------------
# DATA STRUCTURES
# -----------------------------------------------------------------------------


@dataclass(frozen=True)
class OAuthPaths:
    client_secrets_file: Path
    token_file: Path


# -----------------------------------------------------------------------------
# LOGGING
# -----------------------------------------------------------------------------


def configure_logging(log_file: Path, verbose: bool) -> logging.Logger:
    logger = logging.getLogger("youtube_uploader")
    logger.setLevel(logging.DEBUG)
    logger.propagate = False

    if logger.handlers:
        return logger

    fmt = logging.Formatter(
        "%(asctime)s | %(levelname)s | %(message)s",
        "%Y-%m-%d %H:%M:%S",
    )

    console = logging.StreamHandler(sys.stdout)
    console.setLevel(logging.DEBUG if verbose else logging.INFO)
    console.setFormatter(fmt)

    log_file.parent.mkdir(parents=True, exist_ok=True)
    file_handler = logging.FileHandler(log_file, encoding="utf-8")
    file_handler.setLevel(logging.DEBUG)
    file_handler.setFormatter(fmt)

    logger.addHandler(console)
    logger.addHandler(file_handler)
    return logger


# -----------------------------------------------------------------------------
# FILE TIME + FORMATTING
# -----------------------------------------------------------------------------


def file_creation_timestamp(file_path: Path) -> float:
    """
    Best-effort "creation time" (epoch seconds).

    On macOS, st_birthtime is true creation time.
    On other platforms, we fall back to mtime.
    """
    st = file_path.stat()

    birth = getattr(st, "st_birthtime", None)
    if isinstance(birth, (int, float)) and birth > 0:
        return float(birth)

    return float(st.st_mtime)


def creation_timestamp_tag(file_path: Path) -> str:
    """
    Format: YYYY-MM-DD HHH (hour in 24h with 'H' prefix)
    Example: 2025-10-11 H08
    """
    ts = file_creation_timestamp(file_path)
    dt = datetime.fromtimestamp(ts)
    return dt.strftime("%Y-%m-%d H%H")


def _ordinal(n: int) -> str:
    if 10 <= (n % 100) <= 20:
        suffix = "th"
    else:
        suffix = {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th")
    return f"{n}{suffix}"


def human_readable_date(file_path: Path) -> str:
    """
    Example: Saturday 23rd January 2024
    """
    ts = file_creation_timestamp(file_path)
    dt = datetime.fromtimestamp(ts)
    weekday = dt.strftime("%A")
    day = _ordinal(dt.day)
    month = dt.strftime("%B")
    year = dt.strftime("%Y")
    return f"{weekday} {day} {month} {year}"


# -----------------------------------------------------------------------------
# DEFAULT TAGS
# -----------------------------------------------------------------------------


def load_default_tags(path: Path) -> list[str]:
    """
    One tag per line.
    - Whitespace trimmed
    - Empty lines ignored
    - Lines starting with # ignored
    """
    if not path.exists():
        raise FileNotFoundError(f"Missing default tags file: {path}")

    tags: list[str] = []
    for raw in path.read_text(encoding="utf-8").splitlines():
        line = raw.strip()
        if not line:
            continue
        if line.startswith("#"):
            continue
        tags.append(line)

    return tags


def parse_cli_tags(raw: str) -> list[str]:
    """
    CLI tags are comma-separated.
    Whitespace trimmed; empty entries ignored.
    """
    if not raw:
        return []
    return [t.strip() for t in raw.split(",") if t.strip()]


def dedupe_preserve_order(items: Sequence[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for x in items:
        if x in seen:
            continue
        seen.add(x)
        out.append(x)
    return out


def validate_tag_count(tags: Sequence[str]) -> None:
    if len(tags) <= MAX_TAGS:
        return

    over = len(tags) - MAX_TAGS
    raise ValueError(
        f"Too many tags: {len(tags)} (max {MAX_TAGS}). "
        f"Remove at least {over} tag(s) and try again."
    )


# -----------------------------------------------------------------------------
# DESCRIPTION TEMPLATE
# -----------------------------------------------------------------------------

_CONTROL_CHARS_RE = re.compile(r"[\x00-\x08\x0B\x0C\x0E-\x1F\x7F]")


def load_description_template(path: Path) -> str:
    if not path.exists():
        raise FileNotFoundError(f"Missing description template file: {path}")
    return path.read_text(encoding="utf-8").strip("\n")


def sanitize_and_validate_description(desc: str) -> str:
    """
    YouTube may reject certain control characters and over-long descriptions.
    We also normalize newlines to '\n' to keep the payload consistent.

    Additionally:
    - Fail if placeholder markers remain (e.g. <<< >>>).
      This makes --dry-run fail in the same way your real run *should* fail,
      before sending invalid metadata to the API.
    """
    desc = desc.replace("\r\n", "\n").replace("\r", "\n")
    desc = _CONTROL_CHARS_RE.sub("", desc)
    desc = desc.strip()

    if not desc:
        raise ValueError("Video description is empty after sanitization.")

    for marker in PLACEHOLDER_MARKERS:
        if marker in desc:
            raise ValueError(
                "Video description appears to contain placeholder markers "
                f"({', '.join(PLACEHOLDER_MARKERS)}). Replace placeholders before uploading."
            )

    if len(desc) > MAX_DESCRIPTION_CHARS:
        over = len(desc) - MAX_DESCRIPTION_CHARS
        raise ValueError(
            f"Video description is too long: {len(desc)} chars (max {MAX_DESCRIPTION_CHARS}). "
            f"Remove at least {over} character(s)."
        )

    return desc


def build_description(
    *,
    file_path: Path,
    template: str,
    description_top: Optional[str],
    timestamps: Optional[str],
) -> str:
    """
    Final description format:

      <description_top_or_default>
      <blank line>
      <template>
      <blank line?>
      <timestamps?>
    """
    human_date = human_readable_date(file_path)
    top = (description_top or DEFAULT_DESCRIPTION_TEMPLATE.format(human_date=human_date)).strip()

    parts: list[str] = [top, template]

    if timestamps is not None:
        ts_block = timestamps.strip()
        if ts_block:
            parts.append(ts_block)

    final = "\n\n".join(parts)
    return sanitize_and_validate_description(final)


# -----------------------------------------------------------------------------
# AUTH
# -----------------------------------------------------------------------------


def get_credentials(
    paths: OAuthPaths,
    scopes: Sequence[str],
    logger: logging.Logger,
) -> Credentials:
    """
    Load credentials from disk and ensure we have a valid access token.

    Notes:
    - Access tokens *always* expire.
    - Long-lived access is achieved by storing a refresh token and refreshing
      the access token as needed.
    """
    if not paths.client_secrets_file.exists():
        raise FileNotFoundError(
            f"Missing OAuth client secrets file: {paths.client_secrets_file}"
        )

    creds: Optional[Credentials] = None

    if paths.token_file.exists():
        logger.debug("Loading OAuth token from %s", paths.token_file)
        creds = Credentials.from_authorized_user_file(str(paths.token_file), scopes)

    # If we have a refresh token, try to refresh when needed.
    if creds and creds.expired and creds.refresh_token:
        logger.info("Refreshing OAuth access token")
        try:
            creds.refresh(Request())
        except RefreshError:
            # Token may have been revoked/expired server-side; fall back to re-auth.
            logger.warning("Refresh failed; will re-run OAuth flow", exc_info=True)
            creds = None

    # If no creds, or they are invalid, run the browser flow.
    # IMPORTANT: we explicitly request offline access so we receive a refresh token.
    if not creds or not creds.valid:
        logger.info("Starting OAuth browser flow")
        flow = InstalledAppFlow.from_client_secrets_file(
            str(paths.client_secrets_file), scopes
        )

        # If we do not yet have a refresh token, force consent so Google issues one.
        # (Google often returns a refresh token only on the first consent.)
        creds = flow.run_local_server(
            port=0,
            access_type="offline",
            prompt="consent",
            include_granted_scopes="true",
        )

    # Persist updated credentials (including refreshed access token).
    paths.token_file.write_text(creds.to_json(), encoding="utf-8")

    # 🔐 Secure the token immediately
    try:
        paths.token_file.chmod(0o600)
        logger.debug("Set permissions 600 on %s", paths.token_file)
    except PermissionError:
        logger.warning(
            "Could not chmod token file; please ensure it is not world-readable."
        )

    logger.info("Saved OAuth token to %s", paths.token_file)
    return creds


def build_youtube_client(credentials: Credentials) -> Resource:
    return build("youtube", "v3", credentials=credentials)


# -----------------------------------------------------------------------------
# UPLOAD
# -----------------------------------------------------------------------------


def upload_video(
    youtube: Resource,
    file_path: Path,
    *,
    title: str,
    description: str,
    category: VideoCategory,
    tags: Sequence[str],
    privacy_status: PrivacyStatus,
    made_for_kids: bool,
    dry_run: bool,
    verbose: bool,
    logger: logging.Logger,
) -> Optional[str]:
    if not file_path.exists():
        raise FileNotFoundError(f"Video file not found: {file_path}")

    request_body: dict[str, Any] = {
        "snippet": {
            "title": title,
            "description": description,
            "categoryId": category.value,
            "tags": list(tags),
        },
        "status": {
            "privacyStatus": privacy_status.value,
            "madeForKids": made_for_kids,
            "selfDeclaredMadeForKids": made_for_kids,
        },
    }

    if dry_run:
        logger.info("[DRY RUN] UPLOAD DATA:")
        logger.info("[DRY RUN] file=%s", file_path)
        logger.info("[DRY RUN] title=%r", title)
        logger.info("[DRY RUN] category=%s", category.name)
        logger.info("[DRY RUN] privacy=%s", privacy_status.value)
        logger.info("[DRY RUN] made_for_kids=%s", made_for_kids)
        logger.info("[DRY RUN] tags_count=%s", len(tags))
        logger.info("[DRY RUN] description_chars=%s", len(description))

        if verbose:
            logger.debug("[DRY RUN] tags=%s", list(tags))
            logger.debug("[DRY RUN] description:\n%s", description)
        else:
            first_line = description.splitlines()[0] if description else ""
            logger.info("[DRY RUN] description_first_line=%r", first_line)

        return None

    logger.info("Starting upload: %s", file_path)

    media = MediaFileUpload(str(file_path), mimetype="video/*", resumable=True)
    request = youtube.videos().insert(
        part="snippet,status",
        body=request_body,
        media_body=media,
    )

    response: Optional[dict[str, Any]] = None
    last_progress = -1.0
    start = time.time()

    while response is None:
        status, response = request.next_chunk()
        if status:
            progress = status.progress()
            if progress - last_progress >= 0.01 or progress == 1.0:
                last_progress = progress
                logger.info("Upload progress: %.0f%%", progress * 100)

    video_id = cast(str, response["id"])
    logger.info(
        "Upload complete in %.1fs (video id: %s)",
        time.time() - start,
        video_id,
    )
    return video_id


# -----------------------------------------------------------------------------
# THUMBNAIL
# -----------------------------------------------------------------------------


def set_thumbnail(
    youtube: Resource,
    video_id: str,
    thumbnail_path: Path,
    *,
    logger: logging.Logger,
) -> None:
    """Upload a custom thumbnail for an already-uploaded video."""
    if not thumbnail_path.exists():
        raise FileNotFoundError(f"Thumbnail not found: {thumbnail_path}")

    suffix = thumbnail_path.suffix.lower()
    mime = "image/jpeg" if suffix in (".jpg", ".jpeg") else "image/png"

    media = MediaFileUpload(str(thumbnail_path), mimetype=mime, resumable=False)
    youtube.thumbnails().set(
        videoId=video_id,
        media_body=media,
    ).execute()
    logger.info("Thumbnail set for video %s ← %s", video_id, thumbnail_path.name)


# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Upload a video to YouTube using OAuth (Installed App flow).",
    )

    parser.add_argument("--file", required=True, type=Path, help="Video file path")

    parser.add_argument(
        "--description",
        help="Custom first paragraph. If omitted, a default is generated from file creation date.",
    )
    parser.add_argument(
        "--timestamps",
        help="Optional timestamps block appended to the end of the description.",
    )

    parser.add_argument(
        "--title",
        help="Video title (default: derived from filename)",
    )

    parser.add_argument(
        "--category",
        choices=[c.name for c in VideoCategory],
        default=DEFAULT_VIDEO_CATEGORY.name,
    )

    parser.add_argument(
        "--privacy",
        choices=[p.value for p in PrivacyStatus],
        default=DEFAULT_PRIVACY_STATUS.value,
    )

    parser.add_argument("--tags", default="", help="Comma-separated tags (added to defaults)")
    parser.add_argument("--thumbnail", type=Path, help="Path to thumbnail image (JPG/PNG)")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--verbose", action="store_true")

    return parser.parse_args(argv)


# -----------------------------------------------------------------------------
# MAIN
# -----------------------------------------------------------------------------


def main(argv: Sequence[str]) -> int:
    # Ensure config directory exists early
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    args = parse_args(argv)
    logger = configure_logging(DEFAULT_LOG_FILE, verbose=args.verbose)

    try:
        file_path: Path = args.file

        # Validate video file path early (dry-run should validate too)
        if not file_path.exists():
            raise FileNotFoundError(f"Video file not found: {file_path}")

        title = args.title or default_title_from_file(file_path)
        category = VideoCategory[args.category]
        privacy = PrivacyStatus(args.privacy)

        # Validate + build tags (dry-run should validate too)
        default_tags = load_default_tags(DEFAULT_TAGS_FILE)
        timestamp_tag = creation_timestamp_tag(file_path)
        cli_tags = parse_cli_tags(args.tags)

        final_tags = dedupe_preserve_order(default_tags + [timestamp_tag] + cli_tags)
        validate_tag_count(final_tags)

        # Validate + build description (dry-run should validate too)
        template = load_description_template(DESCRIPTION_TEMPLATE_FILE)
        description = build_description(
            file_path=file_path,
            template=template,
            description_top=args.description,
            timestamps=args.timestamps,
        )

        # Validate thumbnail path early if provided (dry-run should catch missing file too)
        thumbnail: Optional[Path] = args.thumbnail
        if thumbnail is not None and not thumbnail.exists():
            raise FileNotFoundError(f"Thumbnail file not found: {thumbnail}")

        # IMPORTANT: Dry-run still validates inputs, but does NOT touch OAuth/network.
        if args.dry_run:
            upload_video(
                youtube=cast(Resource, None),  # unused in dry-run
                file_path=file_path,
                title=title,
                description=description,
                category=category,
                tags=final_tags,
                privacy_status=privacy,
                made_for_kids=DEFAULT_MADE_FOR_KIDS,
                dry_run=True,
                verbose=args.verbose,
                logger=logger,
            )
            if thumbnail:
                logger.info("[DRY RUN] thumbnail=%s", thumbnail)
            logger.info("Done.")
            return 0

        # Non-dry-run: proceed with OAuth + upload
        paths = OAuthPaths(
            client_secrets_file=CLIENT_SECRETS_FILE,
            token_file=TOKEN_FILE,
        )

        creds = get_credentials(paths, SCOPES, logger)
        youtube = build_youtube_client(creds)

        video_id = upload_video(
            youtube,
            file_path,
            title=title,
            description=description,
            category=category,
            tags=final_tags,
            privacy_status=privacy,
            made_for_kids=DEFAULT_MADE_FOR_KIDS,
            dry_run=False,
            verbose=args.verbose,
            logger=logger,
        )

        if video_id and thumbnail:
            set_thumbnail(youtube, video_id, thumbnail, logger=logger)

        logger.info("Done.")
        return 0

    except HttpError:
        logger.exception("YouTube API error")
        return 2
    except Exception as e:
        logger.exception("Upload failed: %s", e)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
