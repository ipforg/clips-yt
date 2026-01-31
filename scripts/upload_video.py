#!/usr/bin/env python3
"""
YouTube uploader (local script) using OAuth "Installed App" flow.

Key features:
- Uses a repo-managed description template from: data/youtube_description_template.txt
- Uses default tags (one per line) from: data/youtube_default_tags.txt
- Adds a creation timestamp tag per upload: "YYYY-MM-DD HHH" (e.g. "2025-10-11 H08")
- Final tag list = default tags + creation timestamp tag + CLI tags
- STRICT: tag count must be <= 500, or the script fails with how many to remove
"""

from __future__ import annotations

import argparse
import logging
import sys
import time
from dataclasses import dataclass
from datetime import datetime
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
# REPO DATA FILES
# -----------------------------------------------------------------------------

REPO_DATA_DIRNAME = "data"
DEFAULT_TAGS_FILENAME = "youtube_default_tags.txt"
DESCRIPTION_TEMPLATE_FILENAME = "youtube_description_template.txt"

# -----------------------------------------------------------------------------
# CONSTANTS / DEFAULTS
# -----------------------------------------------------------------------------

SCOPES: list[str] = ["https://www.googleapis.com/auth/youtube.upload"]

DEFAULT_MADE_FOR_KIDS: bool = False

DEFAULT_DESCRIPTION_TEMPLATE = (
    "An excerpt from Enlightened Teacher Rohan's Satsang interactions.\n"
    "Recorded on {HUMAN_READABLE_DATE}."
)

MAX_TAG_ITEMS = 500


def default_title_from_file(file_path: Path) -> str:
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


# 🔁 UPDATED DEFAULT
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

    file_handler = logging.FileHandler(log_file, encoding="utf-8")
    file_handler.setLevel(logging.DEBUG)
    file_handler.setFormatter(fmt)

    logger.addHandler(console)
    logger.addHandler(file_handler)
    return logger


# -----------------------------------------------------------------------------
# FILE TIME HELPERS
# -----------------------------------------------------------------------------


def file_creation_timestamp_local(file_path: Path) -> float:
    st = file_path.stat()
    birthtime = getattr(st, "st_birthtime", None)
    return float(birthtime if birthtime is not None else st.st_ctime)


def ordinal_suffix(n: int) -> str:
    if 10 <= (n % 100) <= 13:
        return "th"
    return {1: "st", 2: "nd", 3: "rd"}.get(n % 10, "th")


def human_readable_date_from_ts(ts_seconds: float) -> str:
    dt = datetime.fromtimestamp(ts_seconds)
    return f"{dt.strftime('%A')} {dt.day}{ordinal_suffix(dt.day)} {dt.strftime('%B')} {dt.year}"


def creation_timestamp_tag(ts_seconds: float) -> str:
    dt = datetime.fromtimestamp(ts_seconds)
    return f"{dt.strftime('%Y-%m-%d')} H{dt.strftime('%H')}"


# -----------------------------------------------------------------------------
# REPO PATH HELPERS
# -----------------------------------------------------------------------------


def repo_root_from_this_file() -> Path:
    return Path(__file__).resolve().parent.parent


def repo_data_path(filename: str) -> Path:
    return repo_root_from_this_file() / REPO_DATA_DIRNAME / filename


def read_text_file_or_fail(path: Path, *, purpose: str) -> str:
    if not path.exists():
        raise FileNotFoundError(f"Missing required {purpose} file: {path}")
    return path.read_text(encoding="utf-8")


# -----------------------------------------------------------------------------
# TAG HANDLING
# -----------------------------------------------------------------------------


def parse_tags_csv(csv: str) -> list[str]:
    return [p.strip() for p in csv.split(",") if p.strip()]


def read_default_tags_one_per_line(path: Path) -> list[str]:
    raw = read_text_file_or_fail(path, purpose="default tags")
    return [
        line.strip()
        for line in raw.splitlines()
        if line.strip() and not line.strip().startswith("#")
    ]


def dedupe_preserve_order(items: Sequence[str]) -> list[str]:
    seen: set[str] = set()
    out: list[str] = []
    for x in items:
        if x not in seen:
            seen.add(x)
            out.append(x)
    return out


def build_final_tags(*, default_tags: Sequence[str], creation_tag: str, cli_tags: Sequence[str]) -> list[str]:
    final = dedupe_preserve_order(
        list(default_tags) + [creation_tag] + list(cli_tags)
    )

    if len(final) > MAX_TAG_ITEMS:
        raise ValueError(
            f"Too many tags: {len(final)} (max {MAX_TAG_ITEMS}). "
            f"Remove at least {len(final) - MAX_TAG_ITEMS} tag(s)."
        )
    return final


# -----------------------------------------------------------------------------
# DESCRIPTION
# -----------------------------------------------------------------------------


def build_final_description(
    *,
    user_description: Optional[str],
    default_description: str,
    template_body: str,
    timestamps: Optional[str],
) -> str:
    parts = [
        (user_description or default_description).strip(),
        template_body.strip(),
    ]
    if timestamps and timestamps.strip():
        parts.append(timestamps.strip())
    return "\n\n".join(parts) + "\n"


# -----------------------------------------------------------------------------
# AUTH
# -----------------------------------------------------------------------------


def get_credentials(paths: OAuthPaths, scopes: Sequence[str], logger: logging.Logger) -> Credentials:
    if not paths.client_secrets_file.exists():
        raise FileNotFoundError(f"Missing OAuth client secrets file: {paths.client_secrets_file}")

    creds: Optional[Credentials] = None

    if paths.token_file.exists():
        creds = Credentials.from_authorized_user_file(str(paths.token_file), scopes)

    if not creds or not creds.valid:
        if creds and creds.expired and creds.refresh_token:
            logger.info("Refreshing OAuth token")
            creds.refresh(Request())
        else:
            logger.info("Starting OAuth browser flow")
            flow = InstalledAppFlow.from_client_secrets_file(str(paths.client_secrets_file), scopes)
            creds = flow.run_local_server(port=0)

        paths.token_file.write_text(creds.to_json(), encoding="utf-8")
        paths.token_file.chmod(0o600)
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
        logger.debug("[DRY RUN] tags=%s", list(tags))
        logger.debug("[DRY RUN] description:\n%s", description)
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
    logger.info("Upload complete in %.1fs (video id: %s)", time.time() - start, video_id)
    return video_id


# -----------------------------------------------------------------------------
# CLI
# -----------------------------------------------------------------------------


def parse_args(argv: Sequence[str]) -> argparse.Namespace:
    parser = argparse.ArgumentParser(description="Upload a video to YouTube using OAuth.")

    parser.add_argument("--file", required=True, type=Path)
    parser.add_argument("--description")
    parser.add_argument("--timestamps")
    parser.add_argument("--title")
    parser.add_argument("--category", choices=[c.name for c in VideoCategory], default=DEFAULT_VIDEO_CATEGORY.name)
    parser.add_argument("--privacy", choices=[p.value for p in PrivacyStatus], default=DEFAULT_PRIVACY_STATUS.value)
    parser.add_argument("--tags", default="")
    parser.add_argument("--dry-run", action="store_true")
    parser.add_argument("--verbose", action="store_true")

    return parser.parse_args(argv)


# -----------------------------------------------------------------------------
# MAIN
# -----------------------------------------------------------------------------


def main(argv: Sequence[str]) -> int:
    CONFIG_DIR.mkdir(parents=True, exist_ok=True)
    args = parse_args(argv)

    logger = configure_logging(DEFAULT_LOG_FILE, args.verbose)

    created_ts = file_creation_timestamp_local(args.file)
    human_date = human_readable_date_from_ts(created_ts)

    template_body = read_text_file_or_fail(
        repo_data_path(DESCRIPTION_TEMPLATE_FILENAME),
        purpose="description template",
    )

    final_description = build_final_description(
        user_description=args.description,
        default_description=DEFAULT_DESCRIPTION_TEMPLATE.format(HUMAN_READABLE_DATE=human_date),
        template_body=template_body,
        timestamps=args.timestamps,
    )

    final_tags = build_final_tags(
        default_tags=read_default_tags_one_per_line(repo_data_path(DEFAULT_TAGS_FILENAME)),
        creation_tag=creation_timestamp_tag(created_ts),
        cli_tags=parse_tags_csv(args.tags),
    )

    creds = get_credentials(
        OAuthPaths(CLIENT_SECRETS_FILE, TOKEN_FILE),
        SCOPES,
        logger,
    )

    upload_video(
        build_youtube_client(creds),
        args.file,
        title=args.title or default_title_from_file(args.file),
        description=final_description,
        category=VideoCategory[args.category],
        tags=final_tags,
        privacy_status=PrivacyStatus(args.privacy),
        made_for_kids=DEFAULT_MADE_FOR_KIDS,
        dry_run=args.dry_run,
        logger=logger,
    )

    logger.info("Done.")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
