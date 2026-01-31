#!/usr/bin/env python3
"""
YouTube uploader (local script) using OAuth "Installed App" flow.
"""

from __future__ import annotations

import argparse
import logging
import sys
import time
from dataclasses import dataclass
from enum import Enum
from pathlib import Path
from typing import Any, Optional, Sequence, cast

from google.auth.transport.requests import Request
from google.oauth2.credentials import Credentials
from google_auth_oauthlib.flow import InstalledAppFlow
from googleapiclient.discovery import Resource, build
from googleapiclient.errors import HttpError
from googleapiclient.http import MediaFileUpload

# -----------------------------------------------------------------------------
# USAGE / HELP TEXT
# -----------------------------------------------------------------------------

USAGE = """
Defaults
--------
If not explicitly provided:
- title            → derived from filename
- category         → EDUCATION
- privacy          → unlisted
- audience         → not made for kids

Examples
--------
Dry run (print what would be uploaded, no network calls):

  python chop_video/upload_video.py \\
    --file MOCK_2026-01-14.mp4 \\
    --description "Test upload" \\
    --dry-run

Real upload:

  python chop_video/upload_video.py \\
    --file MOCK_2026-01-14.mp4 \\
    --description "Weekly satsang recording" \\
    --tags "ipf,satsang,meditation"
"""

# -----------------------------------------------------------------------------
# CONSTANTS
# -----------------------------------------------------------------------------

SCOPES: list[str] = ["https://www.googleapis.com/auth/youtube.upload"]

DEFAULT_CLIENT_SECRETS_FILE = Path(
    "client_secret_1059001964114-v4jcp7ac40qjcv4qm88ssv0b6fjfgjh9.apps.googleusercontent.com.json"
)
DEFAULT_TOKEN_FILE = Path("token.json")
DEFAULT_LOG_FILE = Path("upload_video.log")

# Defaults expressed via domain types (no magic strings):
# - Category: Education
# - Privacy: Unlisted
# - Audience: Not made for kids
DEFAULT_VIDEO_CATEGORY: "VideoCategory"  # forward reference (enum defined below)
DEFAULT_PRIVACY_STATUS: "PrivacyStatus"
DEFAULT_MADE_FOR_KIDS: bool = False


def default_title_from_file(file_path: Path) -> str:
    """
    Derive a human-readable title from a filename.

    Example:
        "MOCK_2026-01-14_good_intro.mp4" -> "MOCK 2026-01-14 good intro"
    """
    return file_path.stem.replace("_", " ").strip()


# -----------------------------------------------------------------------------
# ENUMS
# -----------------------------------------------------------------------------


class PrivacyStatus(str, Enum):
    """Valid values for YouTube video privacyStatus."""

    PUBLIC = "public"
    UNLISTED = "unlisted"
    PRIVATE = "private"


class VideoCategory(str, Enum):
    """
    YouTube video category IDs.

    Maps friendly names to the numeric IDs required by the YouTube Data API
    for `snippet.categoryId`.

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


# Now that enums exist, bind typed defaults.
DEFAULT_VIDEO_CATEGORY = VideoCategory.EDUCATION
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

    file_handler = logging.FileHandler(log_file, encoding="utf-8")
    file_handler.setLevel(logging.DEBUG)
    file_handler.setFormatter(fmt)

    logger.addHandler(console)
    logger.addHandler(file_handler)
    return logger


# -----------------------------------------------------------------------------
# AUTH
# -----------------------------------------------------------------------------


def get_credentials(
    paths: OAuthPaths,
    scopes: Sequence[str],
    logger: logging.Logger,
) -> Credentials:
    if not paths.client_secrets_file.exists():
        raise FileNotFoundError(
            f"Missing OAuth client file: {paths.client_secrets_file}"
        )

    creds: Optional[Credentials] = None

    if paths.token_file.exists():
        logger.debug("Loading OAuth token from %s", paths.token_file)
        creds = Credentials.from_authorized_user_file(str(paths.token_file), scopes)

    if not creds or not creds.valid:
        if creds and creds.expired and creds.refresh_token:
            logger.info("Refreshing OAuth token")
            creds.refresh(Request())
        else:
            logger.info("Starting OAuth browser flow")
            flow = InstalledAppFlow.from_client_secrets_file(
                str(paths.client_secrets_file), scopes
            )
            creds = flow.run_local_server(port=0)

        paths.token_file.write_text(creds.to_json(), encoding="utf-8")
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
    # Keyword-only arguments to avoid accidental ordering bugs.
    title: str,
    description: str,
    category: VideoCategory,
    tags: Sequence[str],
    privacy_status: PrivacyStatus,
    made_for_kids: bool,
    dry_run: bool,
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
        logger.info("[DRY RUN] Would upload %s", file_path)
        logger.info("[DRY RUN] title=%r", title)
        logger.info("[DRY RUN] category=%s (%s)", category.name, category.value)
        logger.info("[DRY RUN] privacy=%s", privacy_status.value)
        logger.info("[DRY RUN] made_for_kids=%s", made_for_kids)
        logger.debug("[DRY RUN] request_body=%s", request_body)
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
        "Upload complete in %.1fs (video id: %s)", time.time() - start, video_id
    )
    return video_id


# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Upload a video to YouTube using OAuth (Installed App flow).",
        epilog=USAGE,
        formatter_class=argparse.RawDescriptionHelpFormatter,
    )

    parser.add_argument("--file", required=True, type=Path, help="Video file path")
    parser.add_argument("--description", required=True, help="Video description")

    parser.add_argument(
        "--title",
        help="Video title (default: derived from filename)",
    )

    parser.add_argument(
        "--category",
        choices=[c.name for c in VideoCategory],
        default=DEFAULT_VIDEO_CATEGORY.name,
        help=f"Video category (default: {DEFAULT_VIDEO_CATEGORY.name})",
    )

    parser.add_argument(
        "--privacy",
        choices=[p.value for p in PrivacyStatus],
        default=DEFAULT_PRIVACY_STATUS.value,
        help=f"Privacy status (default: {DEFAULT_PRIVACY_STATUS.value})",
    )

    parser.add_argument("--tags", default="", help="Comma-separated tags")

    parser.add_argument("--dry-run", action="store_true", help="Do not upload")
    parser.add_argument(
        "--verbose", action="store_true", help="Verbose console logging"
    )
    parser.add_argument(
        "--log-file", default=str(DEFAULT_LOG_FILE), help="Log file path"
    )

    parser.add_argument(
        "--client-secrets",
        default=str(DEFAULT_CLIENT_SECRETS_FILE),
        help="OAuth client secrets JSON",
    )
    parser.add_argument(
        "--token-file",
        default=str(DEFAULT_TOKEN_FILE),
        help="OAuth token cache file",
    )

    return parser.parse_args(argv)


# -----------------------------------------------------------------------------
# MAIN
# -----------------------------------------------------------------------------


def main(argv: Sequence[str]) -> int:
    args = parse_args(argv)

    logger = configure_logging(Path(args.log_file), verbose=args.verbose)

    title = args.title or default_title_from_file(args.file)
    category = VideoCategory[args.category]
    privacy = PrivacyStatus(args.privacy)
    tags = [t.strip() for t in args.tags.split(",") if t.strip()]

    paths = OAuthPaths(
        client_secrets_file=Path(args.client_secrets),
        token_file=Path(args.token_file),
    )

    try:
        creds = get_credentials(paths, SCOPES, logger)
        youtube = build_youtube_client(creds)

        upload_video(
            youtube,
            args.file,
            title=title,
            description=args.description,
            category=category,
            tags=tags,
            privacy_status=privacy,
            made_for_kids=DEFAULT_MADE_FOR_KIDS,
            dry_run=args.dry_run,
            logger=logger,
        )

        logger.info("Done.")
        return 0

    except HttpError:
        logger.exception("YouTube API error")
        return 2
    except Exception:
        logger.exception("Upload failed")
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
