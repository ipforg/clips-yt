#!/usr/bin/env python3
"""
YouTube uploader (local script) using OAuth "Installed App" flow.

What this script does
---------------------
- Uses a Google OAuth *Desktop / Installed App* client secret JSON file to prompt the user once in a browser.
- Stores the resulting OAuth tokens in `token.json` so subsequent runs don't require re-consent.
- Uploads a video to YouTube via the YouTube Data API v3.

Project layout assumptions
--------------------------
This repository uses a virtual environment and requirements file at the project root:

    $PROJ_ROOT/
    ├── venv/
    ├── requirements.txt
    └── chop_video/
        └── upload_video.py

Run from the project root so relative paths resolve as expected:

    cd $PROJ_ROOT
    source venv/bin/activate
    pip install -r requirements.txt
    python chop_video/upload_video.py --file MOCK_2026-01-14.mp4 --title "..." --description "..." --category PEOPLE_AND_BLOGS

Python dependencies
-------------------
Add these to `$PROJ_ROOT/requirements.txt`:

    google-api-python-client
    google-auth
    google-auth-oauthlib
    google-auth-httplib2

Security
--------
- Treat `token.json` like a secret. It grants upload access for the authenticated account/channel.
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

# OAuth scope required for uploads.
SCOPES: list[str] = ["https://www.googleapis.com/auth/youtube.upload"]

DEFAULT_CLIENT_SECRETS_FILE = Path(
    "client_secret_1059001964114-v4jcp7ac40qjcv4qm88ssv0b6fjfgjh9.apps.googleusercontent.com.json"
)
DEFAULT_TOKEN_FILE = Path("token.json")
DEFAULT_LOG_FILE = Path("upload_video.log")


class PrivacyStatus(str, Enum):
    """Valid values for YouTube video privacyStatus."""

    PUBLIC = "public"
    UNLISTED = "unlisted"
    PRIVATE = "private"


class VideoCategory(str, Enum):
    """
    YouTube video category IDs.

    These map friendly names to the numeric IDs expected by the YouTube Data API v3
    for the `snippet.categoryId` field.

    Reference:
        https://developers.google.com/youtube/v3/docs/videoCategories/list

    Notes:
    - Category availability can vary by region (the API lists categories per `regionCode`).
    - These are the common global categories most channels use.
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


@dataclass(frozen=True)
class OAuthPaths:
    """
    Files used for OAuth:

    - client_secrets_file:
        The downloaded OAuth Desktop/Installed App client JSON.
        This is *not* a service account key.
    - token_file:
        Where this script persists OAuth access/refresh tokens after consent.
    """

    client_secrets_file: Path
    token_file: Path


def configure_logging(log_file: Path, verbose: bool) -> logging.Logger:
    """
    Configure logging to console + file.

    - Console: INFO by default, DEBUG if `verbose=True`
    - File: DEBUG always

    Returns:
        A module-level logger.
    """
    logger = logging.getLogger("youtube_uploader")
    logger.setLevel(logging.DEBUG)  # handlers will filter appropriately
    logger.propagate = False

    # Avoid duplicate handlers if someone imports/runs multiple times.
    if logger.handlers:
        return logger

    fmt = logging.Formatter(
        fmt="%(asctime)s | %(levelname)s | %(message)s",
        datefmt="%Y-%m-%d %H:%M:%S",
    )

    # Console handler
    ch = logging.StreamHandler(sys.stdout)
    ch.setLevel(logging.DEBUG if verbose else logging.INFO)
    ch.setFormatter(fmt)

    # File handler
    fh = logging.FileHandler(log_file, encoding="utf-8")
    fh.setLevel(logging.DEBUG)
    fh.setFormatter(fmt)

    logger.addHandler(ch)
    logger.addHandler(fh)

    return logger


def get_credentials(
    paths: OAuthPaths, scopes: Sequence[str], logger: logging.Logger
) -> Credentials:
    """
    Load OAuth credentials from disk, refreshing or performing the browser auth flow as needed.
    """
    if not paths.client_secrets_file.exists():
        raise FileNotFoundError(
            f"OAuth client secrets file not found: {paths.client_secrets_file}"
        )

    creds: Optional[Credentials] = None

    if paths.token_file.exists():
        logger.debug("Loading cached OAuth token from %s", paths.token_file)
        creds = Credentials.from_authorized_user_file(str(paths.token_file), scopes)
    else:
        logger.info(
            "No token cache found at %s; OAuth consent will be required.",
            paths.token_file,
        )

    if not creds or not creds.valid:
        if creds and creds.expired and creds.refresh_token:
            logger.info("Refreshing expired OAuth token...")
            creds.refresh(Request())
        else:
            logger.info("Starting OAuth flow (browser consent)...")
            flow = InstalledAppFlow.from_client_secrets_file(
                str(paths.client_secrets_file), scopes
            )
            creds = flow.run_local_server(port=0)

        paths.token_file.write_text(creds.to_json(), encoding="utf-8")
        logger.info("Saved OAuth token to %s", paths.token_file)
    else:
        logger.debug("Cached OAuth token is valid; no consent required.")

    return creds


def build_youtube_client(credentials: Credentials) -> Resource:
    """Build the Google API client for YouTube Data API v3."""
    return build("youtube", "v3", credentials=credentials)


def _build_request_body(
    *,
    title: str,
    description: str,
    category: VideoCategory,
    tags: Sequence[str],
    privacy_status: PrivacyStatus,
) -> dict[str, Any]:
    return {
        "snippet": {
            "title": title,
            "description": description,
            "categoryId": category.value,
            "tags": list(tags),
        },
        "status": {"privacyStatus": privacy_status.value},
    }


def upload_video(
    youtube: Resource,
    file_path: Path,
    *,
    # NOTE ABOUT `*`:
    # All parameters after `*` are **keyword-only**. This prevents accidental argument
    # mixups (title/description/category/tags/privacy) at the call site, and makes
    # each upload call self-documenting and safer to maintain.
    title: str,
    description: str,
    category: VideoCategory,
    tags: Sequence[str],
    privacy_status: PrivacyStatus = PrivacyStatus.PUBLIC,
    dry_run: bool = False,
    logger: logging.Logger,
) -> Optional[str]:
    """
    Upload a video file to YouTube (or print what would happen if `dry_run=True`).

    Dry run behavior
    ----------------
    If `dry_run=True`, this function logs the planned request payload and exits without
    making any network calls. Returns None.

    Upload progress
    ---------------
    Uses resumable upload and logs progress from the server as chunks are sent.

    Returns:
        - Video ID on success
        - None when `dry_run=True`
    """
    if not file_path.exists():
        raise FileNotFoundError(f"Video file not found: {file_path}")

    request_body = _build_request_body(
        title=title,
        description=description,
        category=category,
        tags=tags,
        privacy_status=privacy_status,
    )

    if dry_run:
        logger.info("[DRY RUN] Would upload video: %s", file_path)
        logger.info("[DRY RUN] title=%r", title)
        logger.info("[DRY RUN] description_len=%d", len(description))
        logger.info("[DRY RUN] category=%s (%s)", category.name, category.value)
        logger.info("[DRY RUN] tags=%s", list(tags))
        logger.info("[DRY RUN] privacy_status=%s", privacy_status.value)
        logger.debug("[DRY RUN] request_body=%s", request_body)
        return None

    logger.info("Starting upload: %s", file_path)
    logger.debug("Upload request body: %s", request_body)

    media = MediaFileUpload(
        str(file_path),
        mimetype="video/*",
        resumable=True,
    )

    request = youtube.videos().insert(
        part="snippet,status",
        body=request_body,
        media_body=media,
    )

    # Resumable upload loop with progress.
    response: Optional[dict[str, Any]] = None
    last_progress: float = -1.0
    start_ts = time.time()

    while response is None:
        status, response = request.next_chunk()

        if status is not None:
            # status.progress() is 0.0..1.0
            progress = float(status.progress())
            # Log on progress change (~1% increments) to avoid log spam.
            if progress - last_progress >= 0.01 or progress == 1.0:
                last_progress = progress
                logger.info("Upload progress: %.0f%%", progress * 100)

    elapsed = time.time() - start_ts
    video_id = cast(str, response["id"])
    logger.info("Upload complete in %.1fs. Video ID: %s", elapsed, video_id)
    return video_id


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="Upload a video to YouTube using OAuth (Installed App flow)."
    )

    parser.add_argument(
        "--file",
        required=True,
        type=Path,
        help="Path to the video file to upload (relative to current working directory).",
    )
    parser.add_argument("--title", required=True, help="Video title.")
    parser.add_argument("--description", required=True, help="Video description.")
    parser.add_argument(
        "--category",
        required=True,
        choices=[c.name for c in VideoCategory],
        help="Video category enum name (e.g. PEOPLE_AND_BLOGS, EDUCATION).",
    )
    parser.add_argument(
        "--tags",
        default="",
        help="Comma-separated tags (e.g. 'meditation,retreat,satsang').",
    )
    parser.add_argument(
        "--privacy",
        default=PrivacyStatus.PUBLIC.value,
        choices=[p.value for p in PrivacyStatus],
        help="Privacy status (public, unlisted, private). Default: public",
    )

    parser.add_argument(
        "--client-secrets",
        default=str(DEFAULT_CLIENT_SECRETS_FILE),
        help="Path to OAuth client secrets JSON (Desktop app).",
    )
    parser.add_argument(
        "--token-file",
        default=str(DEFAULT_TOKEN_FILE),
        help="Path to token cache JSON (will be created if missing).",
    )

    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print what would be uploaded without performing the upload.",
    )
    parser.add_argument(
        "--log-file",
        default=str(DEFAULT_LOG_FILE),
        help="Log file path. Default: upload_video.log",
    )
    parser.add_argument(
        "--verbose",
        action="store_true",
        help="Enable debug logging to console.",
    )

    return parser.parse_args(list(argv))


def main(argv: Sequence[str]) -> int:
    args = parse_args(argv)

    logger = configure_logging(Path(args.log_file), verbose=bool(args.verbose))
    logger.debug("Args: %s", args)

    paths = OAuthPaths(
        client_secrets_file=Path(args.client_secrets),
        token_file=Path(args.token_file),
    )

    # Parse enums from CLI args.
    category = VideoCategory[str(args.category)]
    privacy = PrivacyStatus(str(args.privacy))

    tags: list[str] = [t.strip() for t in str(args.tags).split(",") if t.strip()]

    try:
        creds = get_credentials(paths, SCOPES, logger)
        youtube = build_youtube_client(creds)

        video_id = upload_video(
            youtube,
            Path(args.file),
            title=str(args.title),
            description=str(args.description),
            category=category,
            tags=tags,
            privacy_status=privacy,
            dry_run=bool(args.dry_run),
            logger=logger,
        )

        if args.dry_run:
            logger.info("[DRY RUN] Complete.")
        else:
            logger.info("Done. Uploaded video id: %s", video_id)

        return 0

    except HttpError as e:
        logger.exception("YouTube API request failed: %s", e)
        return 2
    except Exception as e:
        logger.exception("Upload failed: %s", e)
        return 1


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
