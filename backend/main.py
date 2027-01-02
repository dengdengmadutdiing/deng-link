from __future__ import annotations

import asyncio
import base64
import hashlib
import html
import hmac
import io
import json
import logging
import mimetypes
import os
import re
import secrets
import smtplib
import shutil
import threading
import time
import tempfile
from collections import defaultdict, deque
from contextlib import asynccontextmanager
from datetime import date, datetime, timedelta, timezone
from decimal import Decimal, InvalidOperation
from email.message import EmailMessage
from pathlib import Path
from typing import Any, Literal
from urllib.parse import unquote, urlsplit
from urllib.error import URLError
from urllib.request import Request as UrlRequest, urlopen
from uuid import uuid4

if __package__:
    from .app.config import FOUNDER_EMAILS, FOUNDER_PHONES
else:
    from app.config import FOUNDER_EMAILS, FOUNDER_PHONES

import jwt
import pymysql
from fastapi import (
    Depends,
    FastAPI,
    File,
    Form,
    HTTPException,
    Query,
    Request,
    UploadFile,
    WebSocket,
    WebSocketDisconnect,
    status,
)
from fastapi.exceptions import RequestValidationError
from fastapi.encoders import jsonable_encoder
from fastapi.middleware.cors import CORSMiddleware
from fastapi.responses import HTMLResponse, JSONResponse, Response, StreamingResponse
from fastapi.security import HTTPAuthorizationCredentials, HTTPBearer
from fastapi.staticfiles import StaticFiles
from passlib.context import CryptContext
from pydantic import BaseModel, Field, ValidationError


DATABASE_NAME = os.getenv("DB_NAME", "deng_link_db")
DB_PORT = int(os.getenv("DB_PORT", "3306"))
if not re.fullmatch(r"[A-Za-z0-9_]+", DATABASE_NAME):
    raise RuntimeError("DB_NAME must contain only letters, numbers, and underscores")
if not 1 <= DB_PORT <= 65535:
    raise RuntimeError("DB_PORT must be between 1 and 65535")
_CONFIGURED_UPLOAD_DIR = Path(
    os.getenv("MEDIA_DIR", str(Path(__file__).resolve().parent / "uploads"))
).expanduser()


def _writable_upload_directory() -> Path:
    candidates = (
        _CONFIGURED_UPLOAD_DIR,
        Path(__file__).resolve().parent / "uploads",
        Path.home() / ".deng_link" / "uploads",
        Path(tempfile.gettempdir()) / "deng_link_uploads",
    )
    for candidate in dict.fromkeys(path.resolve() for path in candidates):
        try:
            candidate.mkdir(parents=True, exist_ok=True)
            probe = candidate / f".write_test_{uuid4().hex}"
            probe.write_bytes(b"")
            probe.unlink()
            return candidate
        except OSError:
            logging.getLogger(__name__).warning(
                "Media directory is unavailable: %s", candidate
            )
    raise RuntimeError("No writable media directory is available")


UPLOAD_DIR = _writable_upload_directory()
JWT_SECRET = (
    os.getenv("JWT_SECRET")
    or os.getenv("DENG_LINK_JWT_SECRET")
    or secrets.token_urlsafe(32)
)
JWT_ALGORITHM = "HS256"
ACCESS_TOKEN_EXPIRE_MINUTES = 60 * 24 * 90
ACCESS_TOKEN_REFRESH_GRACE = timedelta(days=7)
FOUNDER_EMAIL = os.getenv(
    "FOUNDER_EMAIL",
    "dengdengmadutdiing@gmail.com",
).strip().lower()
FOUNDER_IDENTIFIERS = tuple(
    sorted(
        {
            FOUNDER_EMAIL,
            *(email.strip().lower() for email in FOUNDER_EMAILS),
            *(phone.strip().lower() for phone in FOUNDER_PHONES),
        }
    )
)
FOUNDER_BOOTSTRAP_SECRET = os.getenv("FOUNDER_BOOTSTRAP_SECRET")
MAX_UPLOAD_BYTES = 150 * 1024 * 1024
MAX_PROFILE_IMAGE_UPLOAD_BYTES = 150 * 1024 * 1024
MAX_POST_MEDIA_BYTES = 150 * 1024 * 1024
MAX_MESSAGE_MEDIA_BYTES = 150 * 1024 * 1024
MAX_MESSAGE_VIDEO_BYTES = 150 * 1024 * 1024
ALLOWED_IMAGE_EXTENSIONS = {".jpg", ".jpeg", ".png", ".webp", ".gif"}
ALLOWED_VIDEO_EXTENSIONS = {".mp4", ".m4v", ".mov", ".webm"}
ALLOWED_AUDIO_EXTENSIONS = {".aac", ".m4a", ".mp3", ".ogg", ".opus", ".wav"}
ALLOWED_MESSAGE_FILE_EXTENSIONS = {
    ".csv",
    ".doc",
    ".docx",
    ".pdf",
    ".ppt",
    ".pptx",
    ".txt",
    ".xls",
    ".xlsx",
    ".zip",
}
MESSAGE_AUDIO_CONTENT_TYPES = {
    ".aac": "audio/aac",
    ".m4a": "audio/mp4",
    ".mp3": "audio/mpeg",
    ".ogg": "audio/ogg",
    ".opus": "audio/opus",
    ".wav": "audio/wav",
}
MESSAGE_FILE_CONTENT_TYPES = {
    ".csv": "text/csv",
    ".doc": "application/msword",
    ".docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
    ".pdf": "application/pdf",
    ".ppt": "application/vnd.ms-powerpoint",
    ".pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ".txt": "text/plain",
    ".xls": "application/vnd.ms-excel",
    ".xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
    ".zip": "application/zip",
}

password_context = CryptContext(schemes=["bcrypt"], deprecated="auto")
bearer_scheme = HTTPBearer(auto_error=False)
logger = logging.getLogger(__name__)
DEFAULT_APP_DOWNLOAD_URL = (
    "https://github.com/dengdengmadutdiing/deng-link/releases/latest/"
    "download/DengLink.apk"
)
GITHUB_LATEST_RELEASE_URL = (
    "https://api.github.com/repos/dengdengmadutdiing/deng-link/releases/latest"
)
_github_release_cache_lock = threading.Lock()
_github_release_cache: tuple[float, dict[str, str]] | None = None


def _utc_timestamp_string(value: Any) -> Any:
    if isinstance(value, datetime):
        timestamp = value
    elif isinstance(value, str):
        try:
            timestamp = datetime.fromisoformat(value.replace("Z", "+00:00"))
        except ValueError:
            return value
    else:
        return value
    if timestamp.tzinfo is None:
        timestamp = timestamp.replace(tzinfo=timezone.utc)
    return timestamp.astimezone(timezone.utc).isoformat().replace("+00:00", "Z")


def _normalize_timestamp_fields(value: Any) -> Any:
    if isinstance(value, dict):
        return {
            key: (
                _utc_timestamp_string(item)
                if key.endswith("_at")
                else _normalize_timestamp_fields(item)
            )
            for key, item in value.items()
        }
    if isinstance(value, list):
        return [_normalize_timestamp_fields(item) for item in value]
    return value


class UTCJSONResponse(JSONResponse):
    def render(self, content: Any) -> bytes:
        return super().render(_normalize_timestamp_fields(content))


def connect_to_mysql(database: str | None = DATABASE_NAME) -> pymysql.Connection:
    options: dict[str, Any] = {
        "host": os.getenv("DB_HOST", "127.0.0.1"),
        "port": DB_PORT,
        "user": os.getenv("DB_USER", "root"),
        "password": os.getenv("DB_PASSWORD", ""),
        "charset": "utf8mb4",
        "autocommit": False,
    }
    if DB_PORT == 4000:
        options["ssl"] = {}
    if database:
        options["database"] = database
    return pymysql.connect(**options)


def add_column_if_missing(
    cursor: Any,
    table_name: str,
    column_name: str,
    definition: str,
) -> None:
    try:
        cursor.execute(
            f"ALTER TABLE `{table_name}` ADD COLUMN `{column_name}` {definition}"
        )
    except pymysql.err.OperationalError as exc:
        if exc.args and exc.args[0] == 1060:
            logger.info("Column %s.%s already exists", table_name, column_name)
            return
        raise


def synchronize_admin_roles(cursor: Any) -> None:
    identifiers = FOUNDER_IDENTIFIERS
    placeholders = ", ".join(["%s"] * len(identifiers))
    cursor.execute(
        f"""
        UPDATE users AS u
        SET u.is_admin = FALSE
        WHERE LOWER(TRIM(u.phone_or_email)) NOT IN ({placeholders})
        AND NOT EXISTS (
            SELECT 1
            FROM deng_link_admin_actions AS a
            WHERE a.target_user_id = u.id
              AND a.action_type = 'admin_role'
              AND a.id = (
                  SELECT MAX(latest.id)
                  FROM deng_link_admin_actions AS latest
                  WHERE latest.target_user_id = u.id
                    AND latest.action_type = 'admin_role'
              )
              AND a.detail = 'is_admin=True'
        )
        """,
        identifiers,
    )
    promote_founder_accounts(cursor)


def promote_founder_accounts(cursor: Any, user_id: int | None = None) -> int:
    identifiers = FOUNDER_IDENTIFIERS
    placeholders = ", ".join(["%s"] * len(identifiers))
    user_filter = " AND id = %s" if user_id is not None else ""
    founder_match = " OR ".join(
        f"LOWER(TRIM({column_name})) IN ({placeholders})"
        for column_name in ("phone_or_email", "email", "phone")
    )
    parameters: tuple[Any, ...] = identifiers * 3
    if user_id is not None:
        parameters += (user_id,)
    cursor.execute(
        f"""
        UPDATE users
        SET role = 'founder', is_founder = TRUE,
            is_admin = TRUE, is_verified = TRUE
        WHERE ({founder_match}){user_filter}
        """,
        parameters,
    )
    return cursor.rowcount


def ensure_user_contact_columns(cursor: Any) -> None:
    cursor.execute("SHOW COLUMNS FROM `users`")
    columns = {row[0] for row in cursor.fetchall()}
    for column_name in ("email", "phone"):
        if column_name not in columns:
            add_column_if_missing(
                cursor,
                "users",
                column_name,
                "VARCHAR(255) NULL",
            )
            columns.add(column_name)

    cursor.execute(
        """
        UPDATE users
        SET email = LOWER(TRIM(phone_or_email))
        WHERE email IS NULL AND phone_or_email LIKE '%@%'
        """
    )
    cursor.execute(
        """
        UPDATE users
        SET phone = TRIM(phone_or_email)
        WHERE phone IS NULL AND phone_or_email NOT LIKE '%@%'
        """
    )

    for column_name, index_name in (
        ("email", "uq_users_email"),
        ("phone", "uq_users_phone"),
    ):
        cursor.execute("SHOW INDEX FROM `users`")
        unique_columns = {
            row[4]
            for row in cursor.fetchall()
            if row[2] == index_name and row[1] == 0
        }
        if column_name not in unique_columns:
            cursor.execute(
                f"CREATE UNIQUE INDEX `{index_name}` ON `users` (`{column_name}`)"
            )


def ensure_message_columns(cursor: Any) -> None:
    cursor.execute("SHOW COLUMNS FROM `deng_link_messages`")
    columns = {row[0] for row in cursor.fetchall()}
    for column_name, definition in (
        ("content", "TEXT NULL"),
        ("media_url", "VARCHAR(512) NULL"),
        ("message_type", "ENUM('text', 'voice', 'media') NOT NULL DEFAULT 'text'"),
        ("media_type", "VARCHAR(255) NULL"),
        ("media_size", "BIGINT UNSIGNED NULL"),
        ("call_metadata", "JSON NULL"),
        ("created_at", "TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP"),
        ("delivered_at", "DATETIME NULL DEFAULT NULL"),
        ("read_at", "DATETIME NULL DEFAULT NULL"),
        ("expires_at", "TIMESTAMP NULL DEFAULT NULL"),
        ("is_deleted_by_user", "BOOLEAN NOT NULL DEFAULT FALSE"),
        ("unsent_after_window", "BOOLEAN NOT NULL DEFAULT FALSE"),
        ("deleted_for_sender", "BOOLEAN NOT NULL DEFAULT FALSE"),
        ("deleted_for_recipient", "BOOLEAN NOT NULL DEFAULT FALSE"),
    ):
        if column_name not in columns:
            add_column_if_missing(
                cursor,
                "deng_link_messages",
                column_name,
                definition,
            )
            columns.add(column_name)

    cursor.execute(
        """
        SELECT COLUMN_TYPE FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'deng_link_messages'
          AND COLUMN_NAME = 'message_type'
        """,
        (DATABASE_NAME,),
    )
    message_type_column = cursor.fetchone()
    if message_type_column and "'media'" not in message_type_column[0]:
        cursor.execute(
            """
            ALTER TABLE deng_link_messages
            MODIFY COLUMN message_type
                ENUM('text', 'voice', 'media') NOT NULL DEFAULT 'text'
            """
        )

    for column_name in ("delivered_at", "read_at"):
        cursor.execute(
            """
            SELECT DATA_TYPE FROM information_schema.COLUMNS
            WHERE TABLE_SCHEMA = %s
              AND TABLE_NAME = 'deng_link_messages'
              AND COLUMN_NAME = %s
            """,
            (DATABASE_NAME, column_name),
        )
        column_type = cursor.fetchone()[0]
        if column_type.lower() != "datetime":
            cursor.execute(
                f"ALTER TABLE `deng_link_messages` "
                f"MODIFY COLUMN `{column_name}` DATETIME NULL DEFAULT NULL"
            )


def ensure_notification_columns(cursor: Any) -> None:
    cursor.execute("SHOW COLUMNS FROM `deng_link_notifications`")
    columns = {row[0] for row in cursor.fetchall()}
    for column_name, definition in (
        ("id", "BIGINT UNSIGNED NOT NULL AUTO_INCREMENT UNIQUE"),
        ("recipient_id", "BIGINT UNSIGNED NOT NULL DEFAULT 0"),
        ("actor_id", "BIGINT UNSIGNED NOT NULL DEFAULT 0"),
        ("event_type", "VARCHAR(40) NOT NULL DEFAULT 'notification'"),
        ("target_id", "BIGINT UNSIGNED NOT NULL DEFAULT 0"),
        ("detail", "VARCHAR(500) NULL"),
        ("created_at", "TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP"),
        ("read_at", "DATETIME NULL DEFAULT NULL"),
    ):
        if column_name not in columns:
            add_column_if_missing(
                cursor,
                "deng_link_notifications",
                column_name,
                definition,
            )
            columns.add(column_name)


def ensure_call_status_values(cursor: Any) -> None:
    cursor.execute(
        """
        SELECT COLUMN_TYPE FROM information_schema.COLUMNS
        WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'deng_link_calls'
          AND COLUMN_NAME = 'status'
        """,
        (DATABASE_NAME,),
    )
    column = cursor.fetchone()
    if column is None:
        return
    column_type = column[0].lower()
    if all(
        value in column_type
        for value in (
            "'calling'",
            "'ringing'",
            "'accepted'",
            "'declined'",
            "'answered'",
            "'cancelled'",
            "'no_answer'",
            "'not_picked'",
            "'user_offline'",
            "'ended'",
        )
    ) and "'starting'" not in column_type:
        return

    cursor.execute(
        """
        ALTER TABLE deng_link_calls
        MODIFY COLUMN status ENUM(
            'starting', 'calling', 'ringing', 'accepted', 'declined',
            'answered', 'ended', 'cancelled', 'no_answer', 'not_picked',
            'user_offline'
        ) NOT NULL DEFAULT 'calling'
        """
    )
    cursor.execute(
        "UPDATE deng_link_calls SET status = 'calling' WHERE status = 'starting'"
    )
    cursor.execute(
        """
        ALTER TABLE deng_link_calls
        MODIFY COLUMN status ENUM(
            'calling', 'ringing', 'accepted', 'declined', 'answered',
            'cancelled', 'no_answer', 'not_picked', 'user_offline', 'ended'
        ) NOT NULL DEFAULT 'calling'
        """
    )


def ensure_call_timestamp_columns(cursor: Any) -> None:
    cursor.execute("SHOW COLUMNS FROM `deng_link_calls`")
    columns = {row[0] for row in cursor.fetchall()}
    for column_name, definition in (
        ("answered_at", "TIMESTAMP NULL DEFAULT NULL"),
    ):
        if column_name not in columns:
            add_column_if_missing(
                cursor,
                "deng_link_calls",
                column_name,
                definition,
            )
            columns.add(column_name)
def cleanup_demo_accounts(cursor: Any) -> None:
    migration_key = "remove_seeded_demo_accounts_v1"
    cursor.execute(
        "SELECT migration_key FROM deng_link_migrations WHERE migration_key = %s",
        (migration_key,),
    )
    if cursor.fetchone() is not None:
        return

    founder_placeholders = ", ".join(["%s"] * len(FOUNDER_IDENTIFIERS))
    cursor.execute(
        f"""
        SELECT id FROM users
        WHERE LOWER(TRIM(phone_or_email)) LIKE %s
          AND LOWER(TRIM(phone_or_email)) NOT IN ({founder_placeholders})
        """,
        ("%@denglink.demo", *FOUNDER_IDENTIFIERS),
    )
    demo_user_ids = [int(row[0]) for row in cursor.fetchall()]

    def delete_by_ids(table_name: str, column_name: str, ids: list[int]) -> None:
        if not ids:
            return
        placeholders = ", ".join(["%s"] * len(ids))
        cursor.execute(
            f"DELETE FROM `{table_name}` WHERE `{column_name}` IN ({placeholders})",
            ids,
        )

    if demo_user_ids:
        user_placeholders = ", ".join(["%s"] * len(demo_user_ids))
        cursor.execute(
            f"SELECT id FROM deng_link_posts WHERE author_id IN ({user_placeholders})",
            demo_user_ids,
        )
        demo_post_ids = [int(row[0]) for row in cursor.fetchall()]
        for table_name in (
            "deng_link_post_likes",
            "deng_link_post_comments",
            "deng_link_saved_posts",
            "deng_link_post_tags",
            "deng_link_post_views",
            "deng_link_post_shares",
        ):
            delete_by_ids(table_name, "post_id", demo_post_ids)
        delete_by_ids("deng_link_posts", "id", demo_post_ids)

        cursor.execute(
            f"""
            SELECT id FROM deng_link_live_broadcasts
            WHERE host_id IN ({user_placeholders})
            """,
            demo_user_ids,
        )
        demo_broadcast_ids = [int(row[0]) for row in cursor.fetchall()]
        delete_by_ids("deng_link_live_comments", "broadcast_id", demo_broadcast_ids)
        delete_by_ids("deng_link_live_broadcasts", "id", demo_broadcast_ids)

        cursor.execute(
            f"""
            SELECT id FROM deng_link_community_events
            WHERE host_id IN ({user_placeholders})
            """,
            demo_user_ids,
        )
        demo_event_ids = [int(row[0]) for row in cursor.fetchall()]
        delete_by_ids("deng_link_event_rsvps", "event_id", demo_event_ids)
        delete_by_ids("deng_link_community_events", "id", demo_event_ids)

        cursor.execute(
            f"""
            SELECT id FROM deng_link_community_polls
            WHERE creator_id IN ({user_placeholders})
            """,
            demo_user_ids,
        )
        demo_poll_ids = [int(row[0]) for row in cursor.fetchall()]
        delete_by_ids("deng_link_poll_votes", "poll_id", demo_poll_ids)
        delete_by_ids("deng_link_poll_options", "poll_id", demo_poll_ids)
        delete_by_ids("deng_link_community_polls", "id", demo_poll_ids)

        for table_name, column_name in (
            ("deng_link_post_likes", "user_id"),
            ("deng_link_post_comments", "author_id"),
            ("deng_link_saved_posts", "user_id"),
            ("deng_link_friendships", "requester_id"),
            ("deng_link_friendships", "addressee_id"),
            ("deng_link_user_blocks", "blocker_id"),
            ("deng_link_user_blocks", "blocked_id"),
            ("deng_link_user_unfollows", "user_id"),
            ("deng_link_user_unfollows", "target_user_id"),
            ("deng_link_messages", "sender_id"),
            ("deng_link_messages", "recipient_id"),
            ("deng_link_notifications", "recipient_id"),
            ("deng_link_notifications", "actor_id"),
            ("deng_link_conversation_settings", "user_low_id"),
            ("deng_link_conversation_settings", "user_high_id"),
            ("deng_link_conversation_settings", "updated_by"),
            ("deng_link_post_tags", "tagged_user_id"),
            ("deng_link_user_preferences", "user_id"),
            ("deng_link_user_settings", "user_id"),
            ("deng_link_verification_requests", "user_id"),
            ("deng_link_admin_actions", "admin_id"),
            ("deng_link_admin_actions", "target_user_id"),
            ("deng_link_content_reports", "reporter_id"),
            ("deng_link_sessions", "user_id"),
            ("deng_link_password_resets", "user_id"),
            ("deng_link_activity_history", "user_id"),
            ("deng_link_security_alerts", "user_id"),
            ("deng_link_support_messages", "user_id"),
            ("support_tickets", "user_id"),
            ("support_tickets", "replied_by"),
            ("deng_link_post_views", "viewer_id"),
            ("deng_link_post_shares", "user_id"),
            ("deng_link_wallet_transactions", "user_id"),
            ("deng_link_event_rsvps", "user_id"),
            ("deng_link_market_listings", "author_id"),
            ("deng_link_poll_votes", "user_id"),
            ("deng_link_live_comments", "author_id"),
        ):
            delete_by_ids(table_name, column_name, demo_user_ids)
        delete_by_ids("users", "id", demo_user_ids)
        logger.info("Removed %s seeded demo accounts", len(demo_user_ids))

    cursor.execute(
        "INSERT IGNORE INTO deng_link_migrations (migration_key) VALUES (%s)",
        (migration_key,),
    )


def initialize_database() -> None:
    connection = connect_to_mysql(database=None)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                f"CREATE DATABASE IF NOT EXISTS `{DATABASE_NAME}` "
                "CHARACTER SET utf8mb4 COLLATE utf8mb4_unicode_ci"
            )
        connection.commit()
    finally:
        connection.close()

    connection = connect_to_mysql()
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS users (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    full_name VARCHAR(255) NOT NULL,
                    phone_or_email VARCHAR(255) NOT NULL UNIQUE,
                    password_hash VARCHAR(255) NOT NULL,
                    dob DATE NULL,
                    address VARCHAR(500) NULL,
                    city VARCHAR(255) NULL,
                    country VARCHAR(255) NULL,
                    residence VARCHAR(255) NULL,
                    education VARCHAR(255) NULL,
                    workplace VARCHAR(255) NULL,
                    profile_photo VARCHAR(512) NULL,
                    cover_photo VARCHAR(512) NULL,
                    is_online BOOLEAN NOT NULL DEFAULT FALSE,
                    is_verified BOOLEAN NOT NULL DEFAULT FALSE,
                    verification_expires_at DATETIME NULL DEFAULT NULL,
                    is_suspended BOOLEAN NOT NULL DEFAULT FALSE,
                    is_admin BOOLEAN NOT NULL DEFAULT FALSE,
                    is_founder BOOLEAN NOT NULL DEFAULT FALSE,
                    role VARCHAR(32) NOT NULL DEFAULT 'member',
                    phone_privacy ENUM('only_me', 'friends', 'public')
                        NOT NULL DEFAULT 'only_me',
                    email_privacy ENUM('only_me', 'friends', 'public')
                        NOT NULL DEFAULT 'only_me',
                    last_name_changed_at DATETIME NULL DEFAULT NULL,
                    last_seen_at DATETIME NULL DEFAULT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            add_column_if_missing(
                cursor,
                "users",
                "phone_privacy",
                "ENUM('only_me', 'friends', 'public') NOT NULL DEFAULT 'only_me'",
            )
            add_column_if_missing(
                cursor,
                "users",
                "email_privacy",
                "ENUM('only_me', 'friends', 'public') NOT NULL DEFAULT 'only_me'",
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_posts (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    author_id BIGINT UNSIGNED NOT NULL,
                    headline VARCHAR(1000) NULL,
                    content MEDIUMTEXT NULL,
                    media_url VARCHAR(512) NULL,
                    media_type ENUM('image', 'video') NULL,
                    mood VARCHAR(100) NULL,
                    post_type ENUM('post', 'story', 'reel', 'event') NOT NULL DEFAULT 'post',
                    audience ENUM('public', 'connections', 'only_me') NULL,
                    is_pinned BOOLEAN NOT NULL DEFAULT FALSE,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    edited_at TIMESTAMP NULL DEFAULT NULL,
                    INDEX idx_posts_created_at (created_at),
                    INDEX idx_posts_type_created_at (post_type, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_post_likes (
                    post_id BIGINT UNSIGNED NOT NULL,
                    user_id BIGINT UNSIGNED NOT NULL,
                    reaction VARCHAR(20) NOT NULL DEFAULT 'like',
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (post_id, user_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_post_comments (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    post_id BIGINT UNSIGNED NOT NULL,
                    author_id BIGINT UNSIGNED NOT NULL,
                    parent_id BIGINT UNSIGNED NULL,
                    media_url VARCHAR(512) NULL,
                    content TEXT NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    edited_at TIMESTAMP NULL DEFAULT NULL,
                    INDEX idx_deng_link_post_comments_post_created (post_id, created_at),
                    INDEX idx_deng_link_post_comments_parent (parent_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_comment_reactions (
                    comment_id BIGINT UNSIGNED NOT NULL,
                    user_id BIGINT UNSIGNED NOT NULL,
                    reaction ENUM('cheer', 'love', 'support') NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (comment_id, user_id),
                    INDEX idx_deng_link_comment_reactions_comment (comment_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_saved_posts (
                    user_id BIGINT UNSIGNED NOT NULL,
                    post_id BIGINT UNSIGNED NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (user_id, post_id),
                    INDEX idx_deng_link_saved_posts_user_created (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_friendships (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    requester_id BIGINT UNSIGNED NOT NULL,
                    addressee_id BIGINT UNSIGNED NOT NULL,
                    status ENUM('pending', 'accepted') NOT NULL DEFAULT 'pending',
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    UNIQUE KEY uq_deng_link_friendship_pair (requester_id, addressee_id),
                    INDEX idx_deng_link_friendship_addressee (addressee_id, status)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_user_blocks (
                    blocker_id BIGINT UNSIGNED NOT NULL,
                    blocked_id BIGINT UNSIGNED NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (blocker_id, blocked_id),
                    INDEX idx_deng_link_user_blocks_blocked (blocked_id, blocker_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_user_unfollows (
                    user_id BIGINT UNSIGNED NOT NULL,
                    target_user_id BIGINT UNSIGNED NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (user_id, target_user_id),
                    INDEX idx_deng_link_user_unfollows_target (target_user_id, user_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_messages (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    sender_id BIGINT UNSIGNED NOT NULL,
                    recipient_id BIGINT UNSIGNED NOT NULL,
                    content TEXT NULL,
                    media_url VARCHAR(512) NULL,
                    message_type ENUM('text', 'voice', 'media') NOT NULL DEFAULT 'text',
                    media_type VARCHAR(255) NULL,
                    media_size BIGINT UNSIGNED NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    delivered_at DATETIME NULL DEFAULT NULL,
                    read_at DATETIME NULL DEFAULT NULL,
                    expires_at TIMESTAMP NULL DEFAULT NULL,
                    is_deleted_by_user BOOLEAN NOT NULL DEFAULT FALSE,
                    unsent_after_window BOOLEAN NOT NULL DEFAULT FALSE,
                    deleted_for_sender BOOLEAN NOT NULL DEFAULT FALSE,
                    deleted_for_recipient BOOLEAN NOT NULL DEFAULT FALSE,
                    INDEX idx_deng_link_messages_sent (sender_id, recipient_id, created_at),
                    INDEX idx_deng_link_messages_received (recipient_id, sender_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_calls (
                    call_id VARCHAR(64) NOT NULL PRIMARY KEY,
                    caller_id BIGINT UNSIGNED NOT NULL,
                    recipient_id BIGINT UNSIGNED NOT NULL,
                    call_type ENUM('audio', 'video') NOT NULL,
                    status ENUM('calling', 'ringing', 'accepted', 'declined',
                                'answered', 'cancelled', 'no_answer', 'not_picked',
                                'user_offline', 'ended')
                        NOT NULL DEFAULT 'calling',
                    incoming_notified_at DATETIME NULL DEFAULT NULL,
                    answered_at TIMESTAMP NULL DEFAULT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP,
                    expires_at TIMESTAMP NOT NULL,
                    INDEX idx_deng_link_calls_incoming
                        (recipient_id, status, incoming_notified_at, expires_at),
                    INDEX idx_deng_link_calls_caller
                        (caller_id, status, expires_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            ensure_call_status_values(cursor)
            ensure_call_timestamp_columns(cursor)
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_call_signals (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    call_id VARCHAR(64) NOT NULL,
                    sender_id BIGINT UNSIGNED NOT NULL,
                    recipient_id BIGINT UNSIGNED NOT NULL,
                    action ENUM('offer', 'answer', 'ice_candidate',
                                'reject', 'busy', 'hangup') NOT NULL,
                    payload JSON NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_call_signals_recipient
                        (call_id, recipient_id, id),
                    INDEX idx_deng_link_call_signals_sender
                        (call_id, sender_id, id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_notifications (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    recipient_id BIGINT UNSIGNED NOT NULL,
                    actor_id BIGINT UNSIGNED NOT NULL,
                    event_type VARCHAR(40) NOT NULL,
                    target_id BIGINT UNSIGNED NOT NULL,
                    detail VARCHAR(500) NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    read_at DATETIME NULL DEFAULT NULL,
                    INDEX idx_deng_link_notifications_recipient
                        (recipient_id, read_at, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_migrations (
                    migration_key VARCHAR(120) NOT NULL PRIMARY KEY,
                    applied_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_conversation_settings (
                    user_low_id BIGINT UNSIGNED NOT NULL,
                    user_high_id BIGINT UNSIGNED NOT NULL,
                    duration_seconds INT UNSIGNED NULL,
                    updated_by BIGINT UNSIGNED NOT NULL,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP,
                    PRIMARY KEY (user_low_id, user_high_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_chat_preferences (
                    user_id BIGINT UNSIGNED NOT NULL,
                    peer_id BIGINT UNSIGNED NOT NULL,
                    preferences_json TEXT NOT NULL,
                    chat_lock_hash VARCHAR(255) NULL,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP,
                    PRIMARY KEY (user_id, peer_id),
                    INDEX idx_deng_link_chat_preferences_peer (peer_id, user_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_post_tags (
                    post_id BIGINT UNSIGNED NOT NULL,
                    tagged_user_id BIGINT UNSIGNED NOT NULL,
                    PRIMARY KEY (post_id, tagged_user_id),
                    INDEX idx_deng_link_post_tags_user (tagged_user_id, post_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_user_preferences (
                    user_id BIGINT UNSIGNED NOT NULL PRIMARY KEY,
                    bio VARCHAR(500) NULL,
                    post_visibility ENUM('public', 'friends') NOT NULL DEFAULT 'public',
                    show_online BOOLEAN NOT NULL DEFAULT TRUE,
                    dark_mode BOOLEAN NOT NULL DEFAULT FALSE,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_user_settings (
                    user_id BIGINT UNSIGNED NOT NULL,
                    setting_key VARCHAR(100) NOT NULL,
                    setting_value TEXT NOT NULL,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP,
                    PRIMARY KEY (user_id, setting_key)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_verification_requests (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    reason VARCHAR(1000) NOT NULL,
                    status ENUM('pending', 'approved', 'declined')
                        NOT NULL DEFAULT 'pending',
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_verification_user (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_verification_subscription_config (
                    id TINYINT UNSIGNED NOT NULL PRIMARY KEY,
                    usd_price DECIMAL(18, 2) NOT NULL,
                    ssp_price DECIMAL(18, 2) NOT NULL,
                    founder_share_percent TINYINT UNSIGNED NOT NULL DEFAULT 100,
                    checkout_links TEXT NOT NULL,
                    minimum_connections INT UNSIGNED NOT NULL DEFAULT 0,
                    payment_instructions LONGTEXT NULL,
                    updated_by BIGINT UNSIGNED NULL,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            add_column_if_missing(
                cursor,
                "deng_link_verification_subscription_config",
                "minimum_connections",
                "INT UNSIGNED NOT NULL DEFAULT 0",
            )
            add_column_if_missing(
                cursor,
                "deng_link_verification_subscription_config",
                "payment_instructions",
                "LONGTEXT NULL",
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_verification_instruction_messages (
                    message_id BIGINT UNSIGNED NOT NULL PRIMARY KEY,
                    request_id BIGINT UNSIGNED NOT NULL,
                    admin_id BIGINT UNSIGNED NOT NULL,
                    user_id BIGINT UNSIGNED NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_verification_instruction_pair (user_id, admin_id),
                    INDEX idx_verification_instruction_request (request_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                INSERT IGNORE INTO deng_link_verification_subscription_config
                    (id, usd_price, ssp_price, founder_share_percent,
                     checkout_links, minimum_connections, payment_instructions)
                VALUES (1, %s, %s, 100, '{}', %s, '{}')
                """,
                (
                    os.getenv("VERIFICATION_PRICE_USD", "12.00"),
                    os.getenv("VERIFICATION_PRICE_SSP", "180000.00"),
                    os.getenv("VERIFICATION_MIN_CONNECTIONS", "0"),
                ),
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_verification_payments (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    provider VARCHAR(80) NOT NULL,
                    amount DECIMAL(18, 2) NOT NULL,
                    currency ENUM('USD', 'SSP') NOT NULL,
                    reference VARCHAR(255) NOT NULL,
                    proof_url VARCHAR(512) NULL,
                    founder_share_percent TINYINT UNSIGNED NOT NULL,
                    founder_amount DECIMAL(18, 2) NOT NULL,
                    status ENUM('pending', 'approved', 'declined')
                        NOT NULL DEFAULT 'pending',
                    reviewed_by BIGINT UNSIGNED NULL,
                    reviewed_at TIMESTAMP NULL DEFAULT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    UNIQUE KEY uq_verification_payment_provider_reference
                        (provider, reference),
                    INDEX idx_verification_payment_user_created
                        (user_id, created_at),
                    INDEX idx_verification_payment_status_created
                        (status, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_wallet_payout_requests (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    amount DECIMAL(18, 2) NOT NULL,
                    currency ENUM('USD', 'SSP') NOT NULL,
                    payout_method TEXT NOT NULL,
                    status ENUM('pending', 'approved', 'declined')
                        NOT NULL DEFAULT 'pending',
                    reviewed_by BIGINT UNSIGNED NULL,
                    reviewed_at TIMESTAMP NULL DEFAULT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_wallet_payout_requests_user_created
                        (user_id, created_at),
                    INDEX idx_wallet_payout_requests_status_created
                        (status, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_admin_actions (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    admin_id BIGINT UNSIGNED NOT NULL,
                    target_user_id BIGINT UNSIGNED NOT NULL,
                    action_type VARCHAR(40) NOT NULL,
                    detail VARCHAR(500) NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_admin_actions_target
                        (target_user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_content_reports (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    reporter_id BIGINT UNSIGNED NOT NULL,
                    content_type VARCHAR(40) NOT NULL,
                    content_id VARCHAR(100) NOT NULL,
                    reason VARCHAR(100) NOT NULL,
                    details VARCHAR(2000) NULL,
                    status ENUM('received', 'reviewing', 'resolved')
                        NOT NULL DEFAULT 'received',
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_reports_reporter (reporter_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_sessions (
                    session_id CHAR(36) NOT NULL PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    device_label VARCHAR(255) NOT NULL,
                    device_platform VARCHAR(40) NOT NULL DEFAULT 'unknown',
                    ip_or_location VARCHAR(255) NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    last_active_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    revoked_at TIMESTAMP NULL,
                    INDEX idx_deng_link_sessions_user_active (user_id, revoked_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            for column_name, definition in (
                ("device_platform", "VARCHAR(40) NOT NULL DEFAULT 'unknown'"),
                ("ip_or_location", "VARCHAR(255) NULL"),
                ("last_active_at", "TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP"),
            ):
                add_column_if_missing(
                    cursor, "deng_link_sessions", column_name, definition
                )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_password_resets (
                    user_id BIGINT UNSIGNED NOT NULL PRIMARY KEY,
                    verification_code_hash VARCHAR(255) NOT NULL,
                    expires_at DATETIME NOT NULL,
                    attempt_count TINYINT UNSIGNED NOT NULL DEFAULT 0,
                    reset_token_hash CHAR(64) NULL,
                    reset_token_expires_at DATETIME NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_password_resets_expiry (expires_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_activity_history (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    activity_type VARCHAR(30) NOT NULL,
                    detail VARCHAR(255) NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_history_user_created (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_security_alerts (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    alert_type VARCHAR(40) NOT NULL,
                    detail VARCHAR(500) NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_security_user_created (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_support_messages (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    contact VARCHAR(255) NOT NULL,
                    subject VARCHAR(200) NOT NULL,
                    message TEXT NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_support_user_created (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS support_tickets (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    contact VARCHAR(255) NULL,
                    subject VARCHAR(200) NOT NULL,
                    message TEXT NOT NULL,
                    ticket_type VARCHAR(32) NOT NULL DEFAULT 'support',
                    requested_birthday DATE NULL,
                    reason TEXT NULL,
                    id_document_url VARCHAR(2000) NULL,
                    status ENUM('open', 'resolved') NOT NULL DEFAULT 'open',
                    reply TEXT NULL,
                    replied_by BIGINT UNSIGNED NULL,
                    replied_at DATETIME NULL,
                    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_support_tickets_status_created (status, created_at),
                    INDEX idx_support_tickets_user_created (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_ticket_attachments (
                    attachment_id CHAR(32) NOT NULL PRIMARY KEY,
                    ticket_id BIGINT UNSIGNED NULL,
                    uploaded_by BIGINT UNSIGNED NOT NULL,
                    file_name VARCHAR(255) NOT NULL,
                    content_type VARCHAR(255) NOT NULL,
                    content LONGBLOB NOT NULL,
                    INDEX idx_ticket_attachments_ticket (ticket_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_media (
                    media_id CHAR(32) NOT NULL PRIMARY KEY,
                    content_type VARCHAR(255) NOT NULL,
                    content LONGBLOB NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_app_info (
                    id TINYINT UNSIGNED NOT NULL PRIMARY KEY,
                    latest_version VARCHAR(40) NOT NULL,
                    about_text TEXT NOT NULL,
                    download_url VARCHAR(2000) NOT NULL,
                    release_notes TEXT NULL,
                    privacy_policy_text MEDIUMTEXT NULL,
                    terms_text MEDIUMTEXT NULL,
                    release_id VARCHAR(100) NOT NULL DEFAULT '',
                    published_at VARCHAR(64) NOT NULL DEFAULT '',
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            add_column_if_missing(
                cursor,
                "deng_link_app_info",
                "release_notes",
                "TEXT NULL",
            )
            for column_name, definition in (
                ("privacy_policy_text", "MEDIUMTEXT NULL"),
                ("terms_text", "MEDIUMTEXT NULL"),
                ("release_id", "VARCHAR(100) NOT NULL DEFAULT ''"),
                ("published_at", "VARCHAR(64) NOT NULL DEFAULT ''"),
            ):
                add_column_if_missing(
                    cursor, "deng_link_app_info", column_name, definition
                )
            cursor.execute(
                """
                INSERT IGNORE INTO deng_link_app_info
                    (id, latest_version, about_text, download_url, release_notes,
                     privacy_policy_text, terms_text)
                VALUES (1, %s, %s, %s, %s, %s, %s)
                """,
                (
                    os.getenv("DENG_LINK_LATEST_VERSION", "1.0.0"),
                    os.getenv(
                        "DENG_LINK_ABOUT_TEXT",
                        "Deng Link connects people, families, and communities.",
                    ),
                    os.getenv(
                        "DENG_LINK_APP_DOWNLOAD_URL",
                        DEFAULT_APP_DOWNLOAD_URL,
                    ),
                    os.getenv(
                        "DENG_LINK_RELEASE_NOTES",
                        "Official Deng Link release 1.0.0.",
                    ),
                    os.getenv("DENG_LINK_PRIVACY_POLICY_TEXT", ""),
                    os.getenv("DENG_LINK_TERMS_TEXT", ""),
                ),
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_post_views (
                    post_id BIGINT UNSIGNED NOT NULL,
                    viewer_id BIGINT UNSIGNED NOT NULL,
                    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (post_id, viewer_id),
                    INDEX idx_deng_link_post_views_created (created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_post_shares (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    post_id BIGINT UNSIGNED NOT NULL,
                    user_id BIGINT UNSIGNED NOT NULL,
                    created_at DATETIME NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_post_shares_post_created (post_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_wallet_transactions (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    user_id BIGINT UNSIGNED NOT NULL,
                    amount DECIMAL(18, 2) NOT NULL,
                    currency ENUM('USD', 'SSP') NOT NULL,
                    transaction_type ENUM('earning', 'payout') NOT NULL,
                    status ENUM('pending', 'completed', 'failed')
                        NOT NULL DEFAULT 'completed',
                    description VARCHAR(255) NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_wallet_user_created (user_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_community_events (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    host_id BIGINT UNSIGNED NOT NULL,
                    title VARCHAR(200) NOT NULL,
                    description TEXT NOT NULL,
                    location VARCHAR(255) NOT NULL,
                    starts_at DATETIME NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_events_starts (starts_at, id),
                    INDEX idx_deng_link_events_host (host_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_event_rsvps (
                    event_id BIGINT UNSIGNED NOT NULL,
                    user_id BIGINT UNSIGNED NOT NULL,
                    status ENUM('attending', 'interested') NOT NULL,
                    updated_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP
                        ON UPDATE CURRENT_TIMESTAMP,
                    PRIMARY KEY (event_id, user_id),
                    INDEX idx_deng_link_event_rsvps_user (user_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_market_listings (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    author_id BIGINT UNSIGNED NOT NULL,
                    title VARCHAR(200) NOT NULL,
                    description TEXT NOT NULL,
                    category ENUM('item', 'service', 'job') NOT NULL,
                    price DECIMAL(18, 2) NOT NULL,
                    currency ENUM('SSP', 'USD') NOT NULL,
                    location VARCHAR(255) NOT NULL,
                    status ENUM('active', 'closed') NOT NULL DEFAULT 'active',
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_market_status_created (status, created_at),
                    INDEX idx_deng_link_market_author (author_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_community_polls (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    creator_id BIGINT UNSIGNED NOT NULL,
                    question VARCHAR(300) NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_polls_created (created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_poll_options (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    poll_id BIGINT UNSIGNED NOT NULL,
                    option_text VARCHAR(100) NOT NULL,
                    INDEX idx_deng_link_poll_options_poll (poll_id, id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_poll_votes (
                    poll_id BIGINT UNSIGNED NOT NULL,
                    option_id BIGINT UNSIGNED NOT NULL,
                    user_id BIGINT UNSIGNED NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    PRIMARY KEY (poll_id, user_id),
                    INDEX idx_deng_link_poll_votes_option (option_id)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_live_broadcasts (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    host_id BIGINT UNSIGNED NOT NULL,
                    title VARCHAR(255) NOT NULL,
                    status ENUM('live', 'ended') NOT NULL DEFAULT 'live',
                    replay_post_id BIGINT UNSIGNED NULL,
                    started_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    last_heartbeat_at TIMESTAMP NULL DEFAULT CURRENT_TIMESTAMP,
                    ended_at TIMESTAMP NULL,
                    INDEX idx_deng_link_live_status_started (status, started_at),
                    INDEX idx_deng_link_live_status_heartbeat
                        (status, last_heartbeat_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute("SHOW COLUMNS FROM `deng_link_live_broadcasts`")
            live_broadcast_columns = {row[0] for row in cursor.fetchall()}
            for column_name, definition in (
                ("host_id", "BIGINT UNSIGNED NOT NULL DEFAULT 0"),
                ("title", "VARCHAR(255) NOT NULL DEFAULT ''"),
                (
                    "status",
                    "ENUM('live', 'ended') NOT NULL DEFAULT 'live'",
                ),
                (
                    "replay_post_id",
                    "BIGINT UNSIGNED NULL",
                ),
                (
                    "started_at",
                    "TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP",
                ),
                ("ended_at", "TIMESTAMP NULL"),
                ("last_heartbeat_at", "TIMESTAMP NULL"),
            ):
                if column_name not in live_broadcast_columns:
                    add_column_if_missing(
                        cursor,
                        "deng_link_live_broadcasts",
                        column_name,
                        definition,
                    )
            if "last_heartbeat_at" not in live_broadcast_columns:
                cursor.execute(
                    """
                    UPDATE deng_link_live_broadcasts
                    SET last_heartbeat_at = started_at
                    WHERE last_heartbeat_at IS NULL
                    """
                )
            cursor.execute(
                """
                CREATE TABLE IF NOT EXISTS deng_link_live_comments (
                    id BIGINT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
                    broadcast_id BIGINT UNSIGNED NOT NULL,
                    author_id BIGINT UNSIGNED NOT NULL,
                    content VARCHAR(2000) NOT NULL,
                    created_at TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP,
                    INDEX idx_deng_link_live_comments_broadcast
                        (broadcast_id, created_at)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4
                """
            )
            cursor.execute("SHOW COLUMNS FROM `deng_link_live_comments`")
            live_comment_columns = {row[0] for row in cursor.fetchall()}
            for column_name, definition in (
                ("broadcast_id", "BIGINT UNSIGNED NOT NULL DEFAULT 0"),
                ("author_id", "BIGINT UNSIGNED NOT NULL DEFAULT 0"),
                ("content", "VARCHAR(2000) NOT NULL DEFAULT ''"),
                (
                    "created_at",
                    "TIMESTAMP NOT NULL DEFAULT CURRENT_TIMESTAMP",
                ),
            ):
                if column_name not in live_comment_columns:
                    add_column_if_missing(
                        cursor,
                        "deng_link_live_comments",
                        column_name,
                        definition,
                    )
            cursor.execute(
                """
                SELECT COUNT(*) FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = %s
                  AND TABLE_NAME = 'deng_link_user_preferences'
                  AND COLUMN_NAME = 'bio'
                """,
                (DATABASE_NAME,),
            )
            if cursor.fetchone()[0] == 0:
                cursor.execute(
                    "ALTER TABLE deng_link_user_preferences ADD COLUMN bio VARCHAR(500) NULL"
                )
            cursor.execute(
                """
                SELECT COUNT(*) FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = %s
                  AND TABLE_NAME = 'deng_link_user_preferences'
                  AND COLUMN_NAME = 'dark_mode'
                """,
                (DATABASE_NAME,),
            )
            if cursor.fetchone()[0] == 0:
                cursor.execute(
                    """
                    ALTER TABLE deng_link_user_preferences
                    ADD COLUMN dark_mode BOOLEAN NOT NULL DEFAULT FALSE
                    """
                )
            for table_name, column_name, definition in (
                ("deng_link_posts", "mood", "VARCHAR(100) NULL"),
                ("deng_link_posts", "edited_at", "TIMESTAMP NULL DEFAULT NULL"),
                (
                    "deng_link_posts",
                    "audience",
                    "ENUM('public', 'connections', 'only_me') NULL",
                ),
                (
                    "deng_link_posts",
                    "is_pinned",
                    "BOOLEAN NOT NULL DEFAULT FALSE",
                ),
                ("deng_link_post_likes", "reaction", "VARCHAR(20) NOT NULL DEFAULT 'like'"),
                ("deng_link_post_comments", "edited_at", "TIMESTAMP NULL DEFAULT NULL"),
                ("deng_link_post_comments", "parent_id", "BIGINT UNSIGNED NULL"),
                ("deng_link_post_comments", "media_url", "VARCHAR(512) NULL"),
            ):
                cursor.execute(
                    """
                    SELECT COUNT(*) FROM information_schema.COLUMNS
                    WHERE TABLE_SCHEMA = %s AND TABLE_NAME = %s
                      AND COLUMN_NAME = %s
                    """,
                    (DATABASE_NAME, table_name, column_name),
                )
                if cursor.fetchone()[0] == 0:
                    cursor.execute(
                        f"ALTER TABLE `{table_name}` ADD COLUMN `{column_name}` {definition}"
                    )
            for column_name, definition in (
                ("is_verified", "BOOLEAN NOT NULL DEFAULT FALSE"),
                ("verification_expires_at", "DATETIME NULL DEFAULT NULL"),
                ("is_suspended", "BOOLEAN NOT NULL DEFAULT FALSE"),
                ("is_admin", "BOOLEAN NOT NULL DEFAULT FALSE"),
                ("is_founder", "BOOLEAN NOT NULL DEFAULT FALSE"),
                ("role", "VARCHAR(32) NOT NULL DEFAULT 'member'"),
                ("last_name_changed_at", "DATETIME NULL DEFAULT NULL"),
                ("last_seen_at", "DATETIME NULL DEFAULT NULL"),
            ):
                cursor.execute(
                    """
                    SELECT COUNT(*) FROM information_schema.COLUMNS
                    WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'users'
                      AND COLUMN_NAME = %s
                    """,
                    (DATABASE_NAME, column_name),
                )
                if cursor.fetchone()[0] == 0:
                    cursor.execute(
                        f"ALTER TABLE users ADD COLUMN `{column_name}` "
                        f"{definition}"
                    )
            for column_name, definition in (
                ("ticket_type", "VARCHAR(32) NOT NULL DEFAULT 'support'"),
                ("requested_birthday", "DATE NULL"),
                ("reason", "TEXT NULL"),
                ("id_document_url", "VARCHAR(2000) NULL"),
            ):
                add_column_if_missing(
                    cursor,
                    "support_tickets",
                    column_name,
                    definition,
                )
            for column_name, definition in (
                ("address", "VARCHAR(500) NULL"),
                ("city", "VARCHAR(255) NULL"),
                ("country", "VARCHAR(255) NULL"),
            ):
                add_column_if_missing(cursor, "users", column_name, definition)
            ensure_user_contact_columns(cursor)
            ensure_message_columns(cursor)
            ensure_notification_columns(cursor)
            cursor.execute(
                """
                UPDATE deng_link_messages
                SET deleted_for_sender = TRUE, deleted_for_recipient = TRUE
                WHERE is_deleted_by_user = TRUE
                  AND unsent_after_window = FALSE
                  AND deleted_for_sender = FALSE
                  AND deleted_for_recipient = FALSE
                """
            )
            cursor.execute(
                """
                SELECT COUNT(*) FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'deng_link_posts'
                  AND COLUMN_NAME = 'headline'
                """,
                (DATABASE_NAME,),
            )
            if cursor.fetchone()[0] == 0:
                cursor.execute(
                    "ALTER TABLE deng_link_posts ADD COLUMN headline VARCHAR(1000) NULL"
                )
            cursor.execute(
                """
                SELECT COLUMN_TYPE FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'deng_link_posts'
                  AND COLUMN_NAME = 'post_type'
                """,
                (DATABASE_NAME,),
            )
            post_type_column = cursor.fetchone()
            if post_type_column and "'event'" not in post_type_column[0]:
                cursor.execute(
                    """
                    ALTER TABLE deng_link_posts
                    MODIFY COLUMN post_type
                        ENUM('post', 'story', 'reel', 'event')
                        NOT NULL DEFAULT 'post'
                    """
                )
            cursor.execute(
                """
                SELECT DATA_TYPE FROM information_schema.COLUMNS
                WHERE TABLE_SCHEMA = %s AND TABLE_NAME = 'deng_link_posts'
                  AND COLUMN_NAME = 'content'
                """,
                (DATABASE_NAME,),
            )
            content_column = cursor.fetchone()
            if content_column and content_column[0].lower() != "mediumtext":
                cursor.execute(
                    "ALTER TABLE deng_link_posts MODIFY COLUMN content MEDIUMTEXT NULL"
                )
            cursor.execute(
                """
                DELETE FROM deng_link_messages
                WHERE content LIKE 'Welcome to Deng Link,%'
                   OR content LIKE 'Hello %, welcome to Link Chat! This is % from Juba.'
                """
            )
        with connection.cursor() as cursor:
            cleanup_demo_accounts(cursor)
            synchronize_admin_roles(cursor)
        connection.commit()
    finally:
        connection.close()


@asynccontextmanager
async def lifespan(_: FastAPI):
    initialize_database()
    yield


app = FastAPI(
    title="Deng Link API",
    version="1.0.0",
    lifespan=lifespan,
    default_response_class=UTCJSONResponse,
)
allowed_origins = [
    origin.strip()
    for origin in os.getenv("ALLOWED_ORIGINS", "*").split(",")
    if origin.strip()
]
app.add_middleware(
    CORSMiddleware,
    allow_origins=allowed_origins,
    allow_credentials=False,
    allow_methods=["*"],
    allow_headers=["*"],
)
@app.get("/uploads/{filename}")
def get_uploaded_media(filename: str, request: Request) -> Response:
    if not re.fullmatch(r"[A-Za-z0-9_.-]{1,255}", filename):
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Media not found")
    media_path = (UPLOAD_DIR / filename).resolve()
    if media_path.parent != UPLOAD_DIR.resolve() or not media_path.is_file():
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Media not found")
    size = media_path.stat().st_size
    range_header = request.headers.get("range")
    start, end = 0, size - 1
    status_code = status.HTTP_200_OK
    headers = {
        "Accept-Ranges": "bytes",
        "Cache-Control": "public, max-age=31536000, immutable",
        "X-Content-Type-Options": "nosniff",
    }
    if range_header:
        match = re.fullmatch(r"bytes=(\d*)-(\d*)", range_header.strip())
        if match is None or size == 0:
            return Response(status_code=status.HTTP_416_REQUESTED_RANGE_NOT_SATISFIABLE,
                            headers={"Content-Range": f"bytes */{size}"})
        first, last = match.groups()
        if not first:
            suffix_length = int(last or 0)
            if suffix_length <= 0:
                return Response(status_code=status.HTTP_416_REQUESTED_RANGE_NOT_SATISFIABLE,
                                headers={"Content-Range": f"bytes */{size}"})
            start = max(size - suffix_length, 0)
        else:
            start = int(first)
            end = min(int(last), size - 1) if last else size - 1
        if start >= size or end < start:
            return Response(status_code=status.HTTP_416_REQUESTED_RANGE_NOT_SATISFIABLE,
                            headers={"Content-Range": f"bytes */{size}"})
        status_code = status.HTTP_206_PARTIAL_CONTENT
        headers["Content-Range"] = f"bytes {start}-{end}/{size}"
    content_length = end - start + 1
    headers["Content-Length"] = str(content_length)
    headers["Content-Type"] = (
        mimetypes.guess_type(media_path.name)[0] or "application/octet-stream"
    )

    def stream_file():
        with media_path.open("rb") as media_file:
            media_file.seek(start)
            remaining = content_length
            while remaining:
                chunk = media_file.read(min(1024 * 1024, remaining))
                if not chunk:
                    break
                remaining -= len(chunk)
                yield chunk

    return StreamingResponse(stream_file(), status_code=status_code, headers=headers)


@app.get("/media/{media_id}")
def get_persisted_media(media_id: str, request: Request = None) -> Response:
    if not re.fullmatch(r"[0-9a-f]{32}", media_id):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Media not found",
        )
    try:
        connection = connect_to_mysql()
    except pymysql.MySQLError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load media",
        ) from exc
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT content_type, content
                FROM deng_link_media WHERE media_id = %s
                """,
                (media_id,),
            )
            media = cursor.fetchone()
    except pymysql.MySQLError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load media",
        ) from exc
    finally:
        connection.close()
    if media is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Media not found",
        )
    content = media[1]
    headers = {
        "Accept-Ranges": "bytes",
        "Cache-Control": "public, max-age=31536000, immutable",
        "X-Content-Type-Options": "nosniff",
    }
    range_header = request.headers.get("range") if request is not None else None
    if range_header:
        match = re.fullmatch(r"bytes=(\d*)-(\d*)", range_header.strip())
        if match is None or not content:
            return Response(status_code=status.HTTP_416_REQUESTED_RANGE_NOT_SATISFIABLE,
                            headers={"Content-Range": f"bytes */{len(content)}"})
        first, last = match.groups()
        if first:
            start = int(first)
            end = min(int(last), len(content) - 1) if last else len(content) - 1
        else:
            suffix_length = int(last or 0)
            start = max(len(content) - suffix_length, 0)
            end = len(content) - 1
        if start >= len(content) or end < start:
            return Response(status_code=status.HTTP_416_REQUESTED_RANGE_NOT_SATISFIABLE,
                            headers={"Content-Range": f"bytes */{len(content)}"})
        headers.update({
            "Content-Range": f"bytes {start}-{end}/{len(content)}",
            "Content-Length": str(end - start + 1),
        })
        return Response(
            content=content[start:end + 1],
            status_code=status.HTTP_206_PARTIAL_CONTENT,
            media_type=media[0],
            headers=headers,
        )
    return Response(content=content, media_type=media[0], headers=headers)


def _cors_exception_response(
    status_code: int,
    detail: Any,
    headers: dict[str, str] | None = None,
) -> JSONResponse:
    response_headers = dict(headers or {})
    response_headers["Access-Control-Allow-Origin"] = "*"
    return JSONResponse(
        status_code=status_code,
        content={"detail": jsonable_encoder(detail)},
        headers=response_headers,
    )


@app.exception_handler(HTTPException)
async def handle_http_exception(_: Request, exc: HTTPException) -> JSONResponse:
    return _cors_exception_response(exc.status_code, exc.detail, exc.headers)


@app.exception_handler(RequestValidationError)
async def handle_request_validation_error(
    _: Request, exc: RequestValidationError
) -> JSONResponse:
    return _cors_exception_response(
        status.HTTP_422_UNPROCESSABLE_ENTITY,
        exc.errors(),
    )


@app.exception_handler(Exception)
async def handle_unexpected_exception(_: Request, exc: Exception) -> JSONResponse:
    logger.error(
        "Unhandled API exception",
        exc_info=(type(exc), exc, exc.__traceback__),
    )
    return _cors_exception_response(
        status.HTTP_500_INTERNAL_SERVER_ERROR,
        "Internal server error",
    )


_auth_rate_limit_lock = threading.Lock()
_auth_attempts: dict[tuple[str, str], deque[float]] = defaultdict(deque)
_AUTH_RATE_LIMITS = {
    "/login": (10, 600),
    "/register": (5, 3600),
    "/reset-password/request": (5, 3600),
}


@app.middleware("http")
async def limit_auth_attempts(request: Request, call_next):
    limit = _AUTH_RATE_LIMITS.get(request.url.path)
    if limit is not None and request.method == "POST":
        client_ip = request.client.host if request.client is not None else "unknown"
        maximum, period = limit
        now = time.monotonic()
        key = (request.url.path, client_ip)
        with _auth_rate_limit_lock:
            if len(_auth_attempts) > 10000:
                for stale_key, bucket in list(_auth_attempts.items()):
                    while bucket and bucket[0] <= now - _AUTH_RATE_LIMITS[stale_key[0]][1]:
                        bucket.popleft()
                    if not bucket:
                        _auth_attempts.pop(stale_key, None)
            attempts = _auth_attempts[key]
            while attempts and attempts[0] <= now - period:
                attempts.popleft()
            if len(attempts) >= maximum:
                return JSONResponse(
                    status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                    content={"detail": "Too many attempts. Please try again later."},
                    headers={"Retry-After": str(max(1, int(period - (now - attempts[0]))))},
                )
            attempts.append(now)
    return await call_next(request)


class RegisterRequest(BaseModel):
    full_name: str = Field(min_length=1, max_length=255)
    phone_or_email: str | None = Field(default=None, max_length=255)
    phone: str | None = Field(default=None, max_length=255)
    email: str | None = Field(default=None, max_length=255)
    password: str = Field(min_length=8, max_length=128)
    dob: date | None = None
    address: str | None = Field(default=None, max_length=500)
    city: str | None = Field(default=None, max_length=255)
    country: str | None = Field(default=None, max_length=255)


def resolve_registration_contacts(
    payload: RegisterRequest,
) -> tuple[str, str | None, str | None]:
    phone_or_email = (payload.phone_or_email or "").strip()
    phone = (payload.phone or "").strip()
    email = (payload.email or "").strip().lower()
    if phone_or_email:
        if "@" in phone_or_email:
            email = email or phone_or_email.lower()
        else:
            phone = phone or phone_or_email
    if not phone and not email:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Provide a phone number or email address.",
        )
    identifier = phone_or_email or email or phone
    return identifier, email or None, phone or None


class SupportTicketReplyRequest(BaseModel):
    reply: str | None = Field(default=None, max_length=5000)
    resolved: bool = False


class BirthdayChangeRequest(BaseModel):
    requested_birthday: date
    reason: str = Field(min_length=10, max_length=2000)
    attachment_url: str | None = Field(default=None, max_length=2000)
    id_document_url: str | None = Field(default=None, max_length=2000)


class BirthdayChangeDecisionRequest(BaseModel):
    approved: bool
    reply: str | None = Field(default=None, max_length=5000)


class AppInfoUpdateRequest(BaseModel):
    latest_version: str | None = Field(default=None, min_length=1, max_length=40)
    about_text: str | None = Field(default=None, min_length=1, max_length=10000)
    download_url: str | None = Field(default=None, min_length=1, max_length=2000)
    apk_url: str | None = Field(default=None, min_length=1, max_length=2000)
    release_notes: str | None = Field(default=None, max_length=10000)
    privacy_policy_text: str | None = Field(default=None, max_length=20000)
    terms_text: str | None = Field(default=None, max_length=20000)


class LoginRequest(BaseModel):
    phone_or_email: str = Field(min_length=1, max_length=255)
    password: str = Field(min_length=1, max_length=128)


class AdminLoginRequest(BaseModel):
    phone_or_email: str = Field(min_length=1, max_length=255)
    password: str = Field(min_length=1, max_length=128)
    developer_secret_key: str = Field(min_length=1, max_length=256)


class PasswordResetCodeRequest(BaseModel):
    phone_or_email: str = Field(min_length=1, max_length=255)


class PasswordResetCodeVerifyRequest(BaseModel):
    phone_or_email: str = Field(min_length=1, max_length=255)
    code: str = Field(min_length=6, max_length=6, pattern=r"^\d{6}$")


class ResetPasswordRequest(BaseModel):
    phone_or_email: str = Field(min_length=1, max_length=255)
    new_password: str = Field(min_length=8, max_length=128)
    reset_token: str = Field(min_length=1, max_length=128)


class DeleteAccountRequest(BaseModel):
    password: str = Field(min_length=1, max_length=128)


class PayoutMethodRequest(BaseModel):
    provider: Literal["m-Gurush", "MTN MoMo", "Zain Cash", "Bank Transfer"]
    account_name: str = Field(min_length=1, max_length=100)
    account_reference: str = Field(min_length=3, max_length=100)


class CommunityEventCreateRequest(BaseModel):
    title: str = Field(min_length=3, max_length=200)
    description: str = Field(default="", max_length=3000)
    location: str = Field(min_length=2, max_length=255)
    starts_at: datetime


class CommunityEventRsvpRequest(BaseModel):
    status: Literal["attending", "interested"]


class MarketplaceListingCreateRequest(BaseModel):
    title: str = Field(min_length=3, max_length=200)
    description: str = Field(min_length=5, max_length=3000)
    category: Literal["item", "service", "job"]
    price: Decimal = Field(ge=0, le=9999999999999999)
    currency: Literal["SSP", "USD"]
    location: str = Field(min_length=2, max_length=255)


class CommunityPollCreateRequest(BaseModel):
    question: str = Field(min_length=5, max_length=300)
    options: list[str]


class CommunityPollVoteRequest(BaseModel):
    option_id: int = Field(gt=0)


class UserSettingsRequest(BaseModel):
    settings: dict[str, Any] = Field(min_length=1, max_length=50)


class VerificationRequest(BaseModel):
    reason: str = Field(min_length=10, max_length=1000)


class VerificationDecisionRequest(BaseModel):
    status: Literal["approved", "declined"]


class VerificationSubscriptionConfigRequest(BaseModel):
    usd_price: Decimal = Field(gt=0, le=9999999999999999)
    ssp_price: Decimal = Field(gt=0, le=9999999999999999)
    founder_share_percent: int = Field(default=100, ge=0, le=100)
    minimum_connections: int = Field(default=0, ge=0, le=1_000_000)
    checkout_links: dict[str, str] = Field(default_factory=dict, max_length=20)
    payment_instructions: dict[str, str] = Field(default_factory=dict, max_length=20)


class VerificationPaymentInstructionsRequest(BaseModel):
    provider: str = Field(min_length=2, max_length=80)


class VerificationPaymentRequest(BaseModel):
    provider: Literal[
        "m-Gurush",
        "MTN MoMo",
        "Zain Cash",
        "Equity Bank South Sudan",
        "KCB South Sudan",
        "Cooperative Bank",
        "Ivory Bank",
        "Nile Commercial Bank",
        "Visa / Mastercard",
        "Stripe",
        "Flutterwave",
    ]
    currency: Literal["USD", "SSP"]
    reference: str = Field(min_length=3, max_length=255)


class WalletPayoutRequest(BaseModel):
    amount: Decimal = Field(gt=0, le=9999999999999999)
    currency: Literal["USD", "SSP"]


class WalletPayoutDecisionRequest(BaseModel):
    status: Literal["approved", "declined"]


VERIFICATION_PAYMENT_PROVIDERS = (
    "m-Gurush",
    "MTN MoMo",
    "Zain Cash",
    "Equity Bank South Sudan",
    "KCB South Sudan",
    "Cooperative Bank",
    "Ivory Bank",
    "Nile Commercial Bank",
    "Visa / Mastercard",
    "Stripe",
    "Flutterwave",
)


class AdminAccountStatusRequest(BaseModel):
    is_verified: bool | None = None
    is_suspended: bool | None = None
    is_admin: bool | None = None
    role: Literal["member", "moderator"] | None = None


class ConversationTimerRequest(BaseModel):
    duration_seconds: int | None = Field(default=None, ge=30, le=604800)


class ChatSettingsUpdateRequest(BaseModel):
    read_receipts: bool | None = None
    typing_indicator: bool | None = None
    pin_messages: bool | None = None
    auto_save_photos: bool | None = None
    restricted: bool | None = None
    biometric_unlock: bool | None = None
    pinned_message_ids: list[int] | None = Field(default=None, max_length=100)


class ChatLockRequest(BaseModel):
    passcode: str = Field(min_length=4, max_length=72)


class ContentReportRequest(BaseModel):
    content_type: Literal["post", "profile", "comment", "story", "reel", "page"]
    content_id: str = Field(min_length=1, max_length=100)
    reason: str = Field(min_length=3, max_length=100)
    details: str | None = Field(default=None, max_length=2000)


class ContentReportDecisionRequest(BaseModel):
    status: Literal["reviewing", "resolved"]


class GlobalAlertRequest(BaseModel):
    message: str = Field(min_length=1, max_length=500)


class ActivityRequest(BaseModel):
    activity_type: Literal["search", "profile", "settings", "report"]
    detail: str = Field(min_length=1, max_length=255)


USER_SETTING_KEYS = {
    "language",
    "profile_locked",
    "active_status",
    "two_factor_enabled",
    "saved_login",
    "security_alerts",
    "secure_storage",
    "daily_limit_minutes",
    "break_reminders",
    "block_list",
    "profile_tagging",
    "posts_audience",
    "stories_audience",
    "pages_audience",
    "reels_audience",
    "followers_public",
    "professional_mode",
    "notifications_enabled",
    "media_autoplay",
    "data_saver",
    "large_text",
    "reduced_motion",
    "family_center",
    "ad_personalization",
    "browser_history",
    "creator_dashboard",
    "muted_post_alerts",
    "hidden_post_ids",
    "archived_post_ids",
    "binned_post_ids",
    "reply_audience",
}


def get_db():
    try:
        connection = connect_to_mysql()
    except pymysql.MySQLError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database connection failed",
        ) from exc
    try:
        yield connection
    finally:
        connection.close()


def require_admin(connection: pymysql.Connection, user_id: int) -> None:
    with connection.cursor() as cursor:
        cursor.execute("SELECT is_admin FROM users WHERE id = %s", (user_id,))
        account = cursor.fetchone()
    if account is None or not account[0]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="This action is restricted to the Admin / Developer Center.",
        )


def require_founder(connection: pymysql.Connection, user_id: int) -> None:
    with connection.cursor() as cursor:
        cursor.execute(
            "SELECT is_founder, role FROM users WHERE id = %s",
            (user_id,),
        )
        account = cursor.fetchone()
    if account is None or not account[0] or account[1] != "founder":
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Only the Developer can manage administrator roles.",
        )


def get_user_by_id(connection: pymysql.Connection, user_id: int) -> dict[str, Any] | None:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, full_name, phone_or_email, email, phone,
                   phone_privacy, email_privacy,
                   dob, address, city, country,
                   residence, education,
                   workplace, profile_photo, cover_photo,
                   (COALESCE(is_online, FALSE) AND
                    last_seen_at >= NOW() - INTERVAL 30 SECOND) AS is_online,
                   last_seen_at AS last_active_at,
                   is_verified, verification_expires_at, is_suspended,
                   is_admin, is_founder, role,
                   last_name_changed_at, created_at,
                   COALESCE((
                       SELECT post_visibility FROM deng_link_user_preferences
                       WHERE user_id = users.id
                   ), 'public') AS post_visibility,
                   COALESCE((
                       SELECT show_online FROM deng_link_user_preferences
                       WHERE user_id = users.id
                   ), TRUE) AS show_online,
                   COALESCE((
                       SELECT dark_mode FROM deng_link_user_preferences
                       WHERE user_id = users.id
                   ), FALSE) AS dark_mode,
                   (
                       SELECT bio FROM deng_link_user_preferences
                       WHERE user_id = users.id
                   ) AS bio
            FROM users WHERE id = %s
            """,
            (user_id,),
        )
        return cursor.fetchone()


def profile_response(user: dict[str, Any]) -> dict[str, Any]:
    profile = dict(user)
    profile["profile_pic"] = profile.get("profile_photo")
    profile["avatar_url"] = profile.get("profile_photo")
    if profile.get("dob") is not None:
        profile["dob"] = profile["dob"].isoformat()
    if profile.get("created_at") is not None:
        profile["created_at"] = profile["created_at"].isoformat()
    if profile.get("last_name_changed_at") is not None:
        profile["last_name_changed_at"] = _serialize_message_timestamp(
            profile["last_name_changed_at"]
        )
    expiry = profile.get("verification_expires_at")
    if expiry is not None:
        if isinstance(expiry, str):
            expiry = datetime.fromisoformat(expiry)
        profile["verification_expires_at"] = expiry.isoformat()
        if expiry <= datetime.now(expiry.tzinfo):
            profile["is_verified"] = False
    profile["is_online"] = bool(profile["is_online"])
    profile["show_online"] = bool(profile["show_online"])
    profile["dark_mode"] = bool(profile["dark_mode"])
    profile["is_verified"] = bool(profile["is_verified"])
    profile["is_suspended"] = bool(profile["is_suspended"])
    profile["is_admin"] = bool(profile["is_admin"])
    profile["is_founder"] = bool(profile["is_founder"])
    profile["name_change_days_remaining"] = _name_change_days_remaining(
        profile.get("last_name_changed_at")
    )
    return profile


def create_access_token(
    user_id: int,
    connection: pymysql.Connection,
    device_label: str = "Deng Link mobile app",
    request: Request | None = None,
) -> str:
    now = datetime.now(timezone.utc)
    session_id = str(uuid4())
    platform = "unknown"
    ip_address = None
    if request is not None:
        user_agent = request.headers.get("user-agent", "")
        platform = request.headers.get("x-device-platform", "").strip().lower()
        if not platform:
            platform = (
                "ios" if "iphone" in user_agent.lower() or "ipad" in user_agent.lower()
                else "android" if "android" in user_agent.lower()
                else "web" if "mozilla" in user_agent.lower()
                else "unknown"
            )
        device_label = (
            request.headers.get("x-device-name", "").strip()
            or user_agent[:255].strip()
            or device_label
        )
        ip_address = request.client.host if request.client is not None else None
    device_label = device_label[:255]
    with connection.cursor() as cursor:
        cursor.execute(
            """
            INSERT INTO deng_link_sessions
                (session_id, user_id, device_label, device_platform, ip_or_location)
            VALUES (%s, %s, %s, %s, %s)
            """,
            (session_id, user_id, device_label, platform[:40], ip_address),
        )
    record_security_alert(
        connection,
        user_id,
        "new_login",
        f"New sign-in session created: {device_label}",
    )
    connection.commit()
    return jwt.encode(
        {
            "sub": str(user_id),
            "sid": session_id,
            "iat": now,
            "exp": now + timedelta(minutes=ACCESS_TOKEN_EXPIRE_MINUTES),
        },
        JWT_SECRET,
        algorithm=JWT_ALGORITHM,
    )


def record_security_alert(
    connection: pymysql.Connection,
    user_id: int,
    alert_type: str,
    detail: str,
) -> None:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT setting_value FROM deng_link_user_settings
            WHERE user_id = %s AND setting_key = 'security_alerts'
            """,
            (user_id,),
        )
        preference = cursor.fetchone()
        if preference is not None and preference[0] == "false":
            return
        cursor.execute(
            """
            INSERT INTO deng_link_security_alerts (user_id, alert_type, detail)
            VALUES (%s, %s, %s)
            """,
            (user_id, alert_type, detail[:500]),
        )


def decode_access_token_claims(token: str) -> tuple[int, str]:
    try:
        payload = jwt.decode(token, JWT_SECRET, algorithms=[JWT_ALGORITHM])
        subject = payload.get("sub")
        session_id = payload.get("sid")
        if (
            not isinstance(subject, str)
            or not subject.isdigit()
            or not isinstance(session_id, str)
        ):
            raise ValueError("Invalid token subject")
        return int(subject), session_id
    except (jwt.PyJWTError, ValueError) as exc:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
            headers={"WWW-Authenticate": "Bearer"},
        ) from exc


def refresh_access_token(token: str, connection: pymysql.Connection) -> str:
    try:
        payload = jwt.decode(
            token,
            JWT_SECRET,
            algorithms=[JWT_ALGORITHM],
            options={"verify_exp": False},
        )
        subject = payload.get("sub")
        session_id = payload.get("sid")
        expiration = payload.get("exp")
        issued_at = payload.get("iat")
        now = datetime.now(timezone.utc)
        now_timestamp = now.timestamp()
        if (
            not isinstance(subject, str)
            or not subject.isdigit()
            or not isinstance(session_id, str)
            or not isinstance(expiration, (int, float))
            or not isinstance(issued_at, (int, float))
            or issued_at > now_timestamp
            or expiration > now_timestamp + ACCESS_TOKEN_EXPIRE_MINUTES * 60
            or expiration < now_timestamp - ACCESS_TOKEN_REFRESH_GRACE.total_seconds()
        ):
            raise ValueError("Invalid token claims")
        user_id = int(subject)
    except (jwt.PyJWTError, ValueError, TypeError) as exc:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid or expired token",
            headers={"WWW-Authenticate": "Bearer"},
        ) from exc

    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT u.is_suspended
            FROM deng_link_sessions s
            JOIN users u ON u.id = s.user_id
            WHERE s.session_id = %s AND s.user_id = %s AND s.revoked_at IS NULL
            """,
            (session_id, user_id),
        )
        session = cursor.fetchone()
        if session is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="This login session has been revoked. Please sign in again.",
                headers={"WWW-Authenticate": "Bearer"},
            )
        if session[0]:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="This account is suspended for a Community Standards "
                "violation. Contact Help & Support to appeal.",
            )
        cursor.execute(
            """
            UPDATE deng_link_sessions SET last_active_at = NOW()
            WHERE session_id = %s AND user_id = %s
            """,
            (session_id, user_id),
        )
    connection.commit()
    now = datetime.now(timezone.utc)
    return jwt.encode(
        {
            "sub": str(user_id),
            "sid": session_id,
            "iat": now,
            "exp": now + timedelta(minutes=ACCESS_TOKEN_EXPIRE_MINUTES),
        },
        JWT_SECRET,
        algorithm=JWT_ALGORITHM,
    )


def current_user_id(
    credentials: HTTPAuthorizationCredentials | None = Depends(bearer_scheme),
    connection: pymysql.Connection = Depends(get_db),
) -> int:
    if credentials is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Bearer token required",
            headers={"WWW-Authenticate": "Bearer"},
        )
    user_id, session_id = decode_access_token_claims(credentials.credentials)
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT u.is_suspended
            FROM deng_link_sessions s
            JOIN users u ON u.id = s.user_id
            WHERE s.session_id = %s AND s.user_id = %s AND s.revoked_at IS NULL
            """,
            (session_id, user_id),
        )
        session = cursor.fetchone()
        if session is None:
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail="This login session has been revoked. Please sign in again.",
                headers={"WWW-Authenticate": "Bearer"},
            )
        if session[0]:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="This account is suspended for a Community Standards "
                "violation. Contact Help & Support to appeal.",
            )
        cursor.execute(
            """
            UPDATE deng_link_sessions SET last_active_at = NOW()
            WHERE session_id = %s AND user_id = %s
            """,
            (session_id, user_id),
        )
        cursor.execute(
            "UPDATE users SET last_seen_at = NOW() WHERE id = %s",
            (user_id,),
        )
    connection.commit()
    return user_id


def optional_current_user_id(
    credentials: HTTPAuthorizationCredentials | None = Depends(bearer_scheme),
    connection: pymysql.Connection = Depends(get_db),
) -> int | None:
    if credentials is None:
        return None
    return current_user_id(credentials, connection)


@app.get("/")
def health_check() -> dict[str, str]:
    return {"status": "ok"}


def _configured_apk_url(value: Any) -> str:
    download_url = str(value or "").strip()
    if not download_url:
        return DEFAULT_APP_DOWNLOAD_URL
    return download_url


def _latest_github_release() -> dict[str, str]:
    global _github_release_cache
    with _github_release_cache_lock:
        now = time.monotonic()
        if (
            _github_release_cache is not None
            and now - _github_release_cache[0] < 60
        ):
            return dict(_github_release_cache[1])

        request = UrlRequest(
            GITHUB_LATEST_RELEASE_URL,
            headers={
                "Accept": "application/vnd.github+json",
                "User-Agent": "Deng-Link-Mobile-App",
            },
        )
        try:
            with urlopen(request, timeout=3) as response:
                release = json.loads(response.read().decode("utf-8"))
        except (
            OSError,
            TimeoutError,
            json.JSONDecodeError,
            UnicodeDecodeError,
        ) as exc:
            logger.exception("Unable to load the latest GitHub release")
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to check for the latest Deng Link release",
            ) from exc

        if not isinstance(release, dict):
            raise HTTPException(
                status_code=status.HTTP_502_BAD_GATEWAY,
                detail="GitHub returned invalid release metadata",
            )
        tag_name = release.get("tag_name")
        release_id = release.get("id")
        if not isinstance(tag_name, str) or not tag_name.strip() or release_id is None:
            raise HTTPException(
                status_code=status.HTTP_502_BAD_GATEWAY,
                detail="GitHub release metadata is incomplete",
            )
        metadata = {
            "latest_version": tag_name.strip().lstrip("vV"),
            "release_id": str(release_id),
            "published_at": str(release.get("published_at") or ""),
            "release_notes": str(release.get("body") or ""),
        }
        _github_release_cache = (time.monotonic(), metadata)
        return dict(metadata)


@app.get("/app-version")
def get_app_version(
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT latest_version, about_text, download_url, release_notes,
                       COALESCE(privacy_policy_text, '') AS privacy_policy_text,
                       COALESCE(terms_text, '') AS terms_text,
                       release_id, published_at
                FROM deng_link_app_info WHERE id = 1
                """
            )
            app_info = cursor.fetchone()
    except pymysql.MySQLError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load app information",
        ) from exc
    if app_info is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="App information has not been configured",
        )
    release: dict[str, str] | None = None
    try:
        release = _latest_github_release()
    except Exception as exc:
        logger.warning("GitHub release lookup failed; using TiDB app info: %s", exc)
    if release is not None:
        app_info["latest_version"] = release["latest_version"]
        app_info["release_id"] = release.get("release_id", "")
        app_info["published_at"] = release.get("published_at", "")
        app_info["release_notes"] = (
            release.get("release_notes") or app_info.get("release_notes") or ""
        )
        try:
            with connection.cursor() as cursor:
                cursor.execute(
                    """
                    UPDATE deng_link_app_info
                    SET latest_version = %s, release_id = %s, published_at = %s,
                        release_notes = %s
                    WHERE id = 1
                    """,
                    (
                        app_info["latest_version"],
                        app_info["release_id"],
                        app_info["published_at"],
                        app_info["release_notes"],
                    ),
                )
            connection.commit()
        except pymysql.MySQLError as exc:
            connection.rollback()
            logger.warning("Could not sync GitHub release metadata to TiDB: %s", exc)
    else:
        app_info["release_id"] = app_info.get("release_id") or ""
        app_info["published_at"] = app_info.get("published_at") or ""
        app_info["release_notes"] = app_info.get("release_notes") or ""
    download_url = _configured_apk_url(app_info.get("download_url"))
    app_info["download_url"] = download_url
    app_info["apk_url"] = DEFAULT_APP_DOWNLOAD_URL
    app_info["privacy_policy_text"] = app_info.get("privacy_policy_text") or ""
    app_info["terms_text"] = app_info.get("terms_text") or ""
    return app_info


@app.put("/admin/app-info")
def update_app_info(
    payload: AppInfoUpdateRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    require_founder(connection, user_id)
    updates = {
        field: value.strip()
        for field, value in payload.model_dump(exclude_unset=True).items()
        if value is not None
    }
    if "apk_url" in updates:
        if "download_url" in updates and updates["download_url"] != updates["apk_url"]:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Provide either apk_url or download_url, not both",
            )
        updates["download_url"] = updates.pop("apk_url")
    if not updates or any(
        not value for field, value in updates.items()
        if field not in {
            "release_notes",
            "privacy_policy_text",
            "terms_text",
        }
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Provide at least one non-empty app information field",
        )
    assignments = ", ".join(f"`{field}` = %s" for field in updates)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                f"UPDATE deng_link_app_info SET {assignments} WHERE id = 1",
                tuple(updates.values()),
            )
            if cursor.rowcount == 0:
                cursor.execute(
                    """
                    SELECT id FROM deng_link_app_info WHERE id = 1
                    """
                )
                if cursor.fetchone() is None:
                    raise HTTPException(
                        status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                        detail="App information has not been configured",
                    )
        connection.commit()
        return get_app_version(connection)
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update app information",
        ) from exc


@app.get("/invite", response_class=HTMLResponse)
def invite_page() -> HTMLResponse:
    download_url = DEFAULT_APP_DOWNLOAD_URL
    call_to_action = (
        f'<a href="{html.escape(download_url, quote=True)}">'
        "Download Deng Link APK</a>"
    )
    return HTMLResponse(
        "<!doctype html><html lang=\"en\"><meta charset=\"utf-8\">"
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        "<title>Join Deng Link</title>"
        "<body style=\"font:16px Arial,sans-serif;max-width:560px;margin:12vh auto;"
        "padding:24px;color:#172033\"><h1 style=\"color:#0B62F3\">You’re invited "
        "to Deng Link</h1><p>Connect with friends, family, and communities in "
        "South Sudan and around the world.</p><p>"
        f"{call_to_action}</p></body></html>"
    )


@app.get("/health")
async def detailed_health_check() -> dict[str, Any]:
    connection: pymysql.Connection | None = None
    try:
        connection = connect_to_mysql()
        with connection.cursor() as cursor:
            cursor.execute("SELECT 1")
            cursor.fetchone()
    except pymysql.MySQLError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database connection failed",
        ) from exc
    finally:
        if connection is not None:
            connection.close()
    return {
        "status": "ok",
        "database": "connected",
        "websocket_clients": await connection_manager.client_count(),
        "version": "1.0.0",
    }


def _configured_ice_servers() -> list[dict[str, Any]]:
    stun_urls = [
        value.strip()
        for value in os.getenv(
            "STUN_URL",
            "stun:stun.l.google.com:19302,stun:stun1.l.google.com:19302",
        ).split(",")
        if value.strip()
    ]
    servers: list[dict[str, Any]] = [{"urls": url} for url in stun_urls]
    turn_url = os.getenv("TURN_URL")
    turn_username = os.getenv("TURN_USERNAME")
    turn_credential = os.getenv("TURN_CREDENTIAL")
    if any((turn_url, turn_username, turn_credential)):
        if not all((turn_url, turn_username, turn_credential)):
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Configure TURN_URL, TURN_USERNAME, and TURN_CREDENTIAL together",
            )
        servers.append(
            {
                "urls": [url.strip() for url in turn_url.split(",") if url.strip()],
                "username": turn_username,
                "credential": turn_credential,
            }
        )
    return servers


@app.get("/rtc/ice-servers")
def get_rtc_ice_servers(
    user_id: int = Depends(current_user_id),
) -> dict[str, Any]:
    return {"ice_servers": _configured_ice_servers()}


@app.get("/calls/ice-servers")
def get_call_ice_servers(user_id: int = Depends(current_user_id)) -> dict[str, Any]:
    ice_servers = _configured_ice_servers()
    turn_url = os.getenv("DENG_LINK_TURN_URL")
    turn_secret = os.getenv("DENG_LINK_TURN_SECRET")
    if bool(turn_url) != bool(turn_secret):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Configure both DENG_LINK_TURN_URL and DENG_LINK_TURN_SECRET",
        )
    if turn_url and turn_secret:
        expires_at = int(datetime.now(timezone.utc).timestamp()) + 600
        username = f"{expires_at}:{user_id}"
        credential = base64.b64encode(
            hmac.new(
                turn_secret.encode("utf-8"),
                username.encode("utf-8"),
                hashlib.sha1,
            ).digest()
        ).decode("ascii")
        ice_servers.append(
            {
                "urls": [url.strip() for url in turn_url.split(",") if url.strip()],
                "username": username,
                "credential": credential,
            }
        )
    return {"ice_servers": ice_servers, "expires_in": 600}


class CallStartRequest(BaseModel):
    to_user_id: int = Field(gt=0)
    call_type: Literal["audio", "video"]


class CallSignalRequest(BaseModel):
    action: Literal["offer", "ice_candidate"]
    sdp: str | None = Field(default=None, max_length=200_000)
    candidate: str | None = Field(default=None, max_length=8_000)
    sdp_mid: str | None = Field(default=None, max_length=255)
    sdp_mline_index: int | None = Field(default=None, ge=0, le=255)


class CallAnswerRequest(BaseModel):
    sdp: str = Field(min_length=1, max_length=200_000)


class CallRespondRequest(BaseModel):
    action: Literal["answer", "decline", "cancel", "no_answer"] = "answer"
    sdp: str | None = Field(default=None, min_length=1, max_length=200_000)


class CallEndRequest(BaseModel):
    action: Literal["reject", "busy", "hangup"] = "hangup"


def _is_user_online(connection: pymysql.Connection, user_id: int) -> bool:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT last_seen_at >= NOW() - INTERVAL 30 SECOND
            FROM users WHERE id = %s
            """,
            (user_id,),
        )
        result = cursor.fetchone()
    return result is not None and bool(result[0])


def _call_for_participant(
    connection: pymysql.Connection,
    call_id: str,
    user_id: int,
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT call_id, caller_id, recipient_id, call_type, status,
                   expires_at, created_at, answered_at
            FROM deng_link_calls
            WHERE call_id = %s AND (caller_id = %s OR recipient_id = %s)
            """,
            (call_id, user_id, user_id),
        )
        call = cursor.fetchone()
    if call is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Call not found",
        )
    return call


def _format_call_duration(seconds: int) -> str:
    minutes, remaining_seconds = divmod(max(seconds, 0), 60)
    if minutes:
        return f"{minutes}m {remaining_seconds}s"
    return f"{remaining_seconds}s"


def _record_call_log(
    cursor: Any,
    call: dict[str, Any],
    outcome: str,
) -> int:
    call_type = str(call["call_type"])
    duration_seconds = 0
    answered_at = call.get("answered_at")
    if outcome == "completed" and isinstance(answered_at, datetime):
        if answered_at.tzinfo is None:
            answered_at = answered_at.replace(tzinfo=timezone.utc)
        duration_seconds = max(
            0,
            int((datetime.now(timezone.utc) - answered_at).total_seconds()),
        )
        content = (
            f"{call_type.title()} Call · "
            f"{_format_call_duration(duration_seconds)}"
        )
    elif outcome == "missed":
        content = f"Missed {call_type.title()} Call"
    else:
        content = f"{call_type.title()} Call cancelled"
    metadata = {
        "call_type": call_type,
        "outcome": outcome,
        "duration_seconds": duration_seconds,
    }
    cursor.execute(
        """
        INSERT INTO deng_link_messages
            (sender_id, recipient_id, content, message_type, call_metadata)
        VALUES (%s, %s, %s, 'text', %s)
        """,
        (
            call["caller_id"],
            call["recipient_id"],
            content,
            json.dumps(metadata),
        ),
    )
    return int(cursor.lastrowid)


async def _broadcast_call_log(
    connection: pymysql.Connection,
    message_id: int,
    caller_id: int,
    recipient_id: int,
) -> None:
    message = _message_record(connection, message_id)
    if message is None:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Call ended but its Link Chat log could not be loaded",
        )
    await connection_manager.broadcast(
        {"type": "message", "message": message},
        recipient_id={caller_id, recipient_id},
    )


async def _refresh_call_state(
    connection: pymysql.Connection,
    call_id: str,
    user_id: int,
) -> dict[str, Any]:
    call = _call_for_participant(connection, call_id, user_id)
    if call["status"] not in {"calling", "ringing"}:
        return call
    call_log_id: int | None = None
    with connection.cursor() as cursor:
        cursor.execute(
            """
            UPDATE deng_link_calls SET status = 'not_picked'
            WHERE call_id = %s AND status IN ('calling', 'ringing')
              AND expires_at <= NOW()
            """,
            (call_id,),
        )
        expired = cursor.rowcount > 0
    if expired:
        with connection.cursor() as cursor:
            call_log_id = _record_call_log(cursor, call, "missed")
        connection.commit()
        await _broadcast_call_log(
            connection,
            call_log_id,
            int(call["caller_id"]),
            int(call["recipient_id"]),
        )
        return _call_for_participant(connection, call_id, user_id)
    return _call_for_participant(connection, call_id, user_id)


def _insert_call_signal(
    cursor: Any,
    call_id: str,
    sender_id: int,
    recipient_id: int,
    action: str,
    payload: dict[str, Any],
) -> int:
    cursor.execute(
        """
        INSERT INTO deng_link_call_signals
            (call_id, sender_id, recipient_id, action, payload)
        VALUES (%s, %s, %s, %s, %s)
        """,
        (call_id, sender_id, recipient_id, action, json.dumps(payload)),
    )
    return int(cursor.lastrowid)


async def _broadcast_call_signal(
    signal_id: int,
    call: dict[str, Any],
    sender_id: int,
    recipient_id: int,
    action: str,
    payload: dict[str, Any],
) -> None:
    await connection_manager.broadcast(
        {
            "type": "call_signal",
            "signal_id": signal_id,
            "action": action,
            "call_id": call["call_id"],
            "call_type": call["call_type"],
            "sender_id": sender_id,
            "created_at": datetime.now(timezone.utc).isoformat(),
            **payload,
        },
        recipient_id=recipient_id,
    )


@app.post("/calls/start", response_model=None)
async def start_call(
    request: CallStartRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any] | JSONResponse:
    _require_message_user(connection, user_id, request.to_user_id)
    _require_friendship(connection, user_id, request.to_user_id)
    call_id = uuid4().hex
    recipient_online = _is_user_online(connection, request.to_user_id)
    initial_status = "ringing" if recipient_online else "user_offline"
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_calls
                    (call_id, caller_id, recipient_id, call_type, status,
                     expires_at)
                VALUES (%s, %s, %s, %s, %s,
                        TIMESTAMPADD(SECOND, %s, NOW()))
                """,
                (
                    call_id,
                    user_id,
                    request.to_user_id,
                    request.call_type,
                    initial_status,
                    35,
                ),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to start a call")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to start this call. Please try again.",
        ) from exc
    return {
        "call_id": call_id,
        "call_type": request.call_type,
        "status": initial_status,
    }


@app.get("/calls/incoming")
async def get_incoming_calls(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT c.call_id, c.caller_id, c.call_type, c.status,
                       c.created_at, u.full_name
                FROM deng_link_calls c
                LEFT JOIN users u ON u.id = c.caller_id
                WHERE c.recipient_id = %s
                  AND c.status = 'ringing'
                  AND c.created_at >= NOW() - INTERVAL 45 SECOND
                  AND c.expires_at > NOW()
                ORDER BY c.created_at DESC
                """,
                (user_id,),
            )
            incoming = list(cursor.fetchall())
        calls = []
        for call in incoming:
            with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                cursor.execute(
                    """
                    SELECT id, payload FROM deng_link_call_signals
                    WHERE call_id = %s AND sender_id = %s AND action = 'offer'
                    ORDER BY id ASC LIMIT 1
                    """,
                    (call["call_id"], call["caller_id"]),
                )
                offer = cursor.fetchone()
            call["sender_id"] = int(call.pop("caller_id"))
            call["recipient_id"] = int(user_id)
            call["status"] = "ringing"
            call["created_at"] = _serialize_message_timestamp(call["created_at"])
            if offer is not None:
                payload = offer["payload"]
                if isinstance(payload, str):
                    payload = json.loads(payload)
                call["signal_id"] = int(offer["id"])
                call["sdp"] = payload.get("sdp")
            calls.append(call)
        connection.commit()
    except (pymysql.MySQLError, json.JSONDecodeError) as exc:
        connection.rollback()
        logger.exception("Unable to load incoming calls")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load incoming calls",
        ) from exc
    return {"calls": calls}


@app.get("/calls/{call_id}")
async def get_call_status(
    call_id: str,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    call = await _refresh_call_state(connection, call_id, user_id)
    return {
        "call_id": call["call_id"],
        "caller_id": int(call["caller_id"]),
        "recipient_id": int(call["recipient_id"]),
        "call_type": call["call_type"],
        "status": call["status"],
        "expires_at": _serialize_message_timestamp(call.get("expires_at")),
    }


@app.post("/calls/{call_id}/accept")
async def accept_call(
    call_id: str,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    call = await _refresh_call_state(connection, call_id, user_id)
    if user_id != int(call["recipient_id"]):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Only the recipient can accept this call",
        )
    if call["status"] == "accepted":
        return {"call_id": call_id, "status": "accepted"}
    if call["status"] not in {"calling", "ringing"}:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="This call can no longer be accepted",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE deng_link_calls
                SET status = 'accepted', answered_at = NOW()
                WHERE call_id = %s AND status IN ('calling', 'ringing')
                  AND expires_at > NOW()
                """,
                (call_id,),
            )
            updated = cursor.rowcount > 0
        if not updated:
            connection.rollback()
            current_call = await _refresh_call_state(
                connection,
                call_id,
                user_id,
            )
            if current_call["status"] == "accepted":
                return {"call_id": call_id, "status": "accepted"}
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail="This call can no longer be accepted",
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to accept call")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to accept this call",
        ) from exc
    return {"call_id": call_id, "status": "accepted"}


@app.post("/calls/{call_id}/signal", status_code=status.HTTP_201_CREATED)
async def send_call_signal(
    call_id: str,
    request: CallSignalRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    call = await _refresh_call_state(connection, call_id, user_id)
    if call["status"] in {
        "declined",
        "cancelled",
        "no_answer",
        "not_picked",
        "user_offline",
        "ended",
    }:
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="This call has already ended",
        )
    if request.action == "offer" and user_id != call["caller_id"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Only the caller can send the offer",
        )
    if request.action == "offer" and not request.sdp:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="The call offer is missing media data",
        )
    if request.action == "ice_candidate" and not request.candidate:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="The ICE candidate is empty",
        )
    recipient_id = (
        call["recipient_id"] if user_id == call["caller_id"] else call["caller_id"]
    )
    payload = request.model_dump(exclude={"action"}, exclude_none=True)
    try:
        with connection.cursor() as cursor:
            signal_id = _insert_call_signal(
                cursor,
                call_id,
                user_id,
                recipient_id,
                request.action,
                payload,
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to save call signaling data")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send call signaling data",
        ) from exc
    await _broadcast_call_signal(
        signal_id, call, user_id, recipient_id, request.action, payload
    )
    return {"signal_id": signal_id, "status": "sent"}


@app.post("/calls/{call_id}/answer", include_in_schema=False)
@app.post("/calls/{call_id}/respond")
async def respond_to_call(
    call_id: str,
    request: CallRespondRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    call = await _refresh_call_state(connection, call_id, user_id)
    if call["status"] in {
        "declined",
        "cancelled",
        "no_answer",
        "not_picked",
        "user_offline",
        "ended",
    }:
        return {"status": call["status"]}

    action = request.action
    if action == "answer":
        if user_id != call["recipient_id"]:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Only the recipient can answer this call",
            )
        if call["status"] not in {"ringing", "calling", "accepted"}:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail="This call cannot be answered",
            )
        if request.sdp is None:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="The call answer is missing media data",
            )
        next_status = "accepted"
        signal_action = "answer"
        payload = {"sdp": request.sdp}
        allowed_status = "'calling', 'ringing', 'accepted'"
        expiry_condition = "(status = 'accepted' OR expires_at > NOW())"
    elif action == "decline":
        if user_id != call["recipient_id"]:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Only the recipient can decline this call",
            )
        next_status = "declined"
        signal_action = "reject"
        payload = {}
        allowed_status = "'calling', 'ringing'"
        expiry_condition = "expires_at > NOW()"
    elif action == "cancel":
        if user_id != call["caller_id"]:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Only the caller can cancel this call",
            )
        next_status = "ended"
        signal_action = "hangup"
        payload = {}
        allowed_status = "'calling', 'ringing'"
        expiry_condition = "expires_at > NOW()"
    else:
        if user_id != call["caller_id"]:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Only the caller can report a missed call",
            )
        next_status = "not_picked"
        signal_action = "hangup"
        payload = {}
        allowed_status = "'calling', 'ringing'"
        expiry_condition = "expires_at <= NOW()"

    recipient_id = (
        call["recipient_id"]
        if user_id == call["caller_id"]
        else call["caller_id"]
    )
    call_log_id: int | None = None
    try:
        updated = False
        with connection.cursor() as cursor:
            cursor.execute(
                f"""
                UPDATE deng_link_calls
                SET status = %s
                    {" , answered_at = NOW()" if action == "answer" else ""}
                WHERE call_id = %s AND status IN ({allowed_status})
                  AND {expiry_condition}
                """,
                (next_status, call_id),
            )
            updated = cursor.rowcount > 0 or (
                action == "answer" and call["status"] == "accepted"
            )
            if updated:
                if next_status in {"declined", "not_picked"}:
                    call_log_id = _record_call_log(
                        cursor,
                        call,
                        "missed" if next_status == "not_picked" else "cancelled",
                    )
                signal_id = _insert_call_signal(
                    cursor,
                    call_id,
                    user_id,
                    recipient_id,
                    signal_action,
                    payload,
                )
        if not updated:
            connection.rollback()
            current_call = await _refresh_call_state(
                connection,
                call_id,
                user_id,
            )
            if current_call["status"] == next_status:
                return {"status": next_status}
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail="This call can no longer be updated",
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to respond to call")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to respond to this call",
        ) from exc
    if call_log_id is not None:
        await _broadcast_call_log(
            connection,
            call_log_id,
            int(call["caller_id"]),
            int(call["recipient_id"]),
        )
    await _broadcast_call_signal(
        signal_id, call, user_id, recipient_id, signal_action, payload
    )
    return {"signal_id": signal_id, "status": next_status}


@app.post("/calls/{call_id}/end")
async def end_call(
    call_id: str,
    request: CallEndRequest = CallEndRequest(),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    call = await _refresh_call_state(connection, call_id, user_id)
    if call["status"] in {
        "declined",
        "cancelled",
        "no_answer",
        "not_picked",
        "user_offline",
        "ended",
    }:
        return {"status": call["status"]}
    if request.action in {"reject", "busy"} and user_id != call["recipient_id"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Only the recipient can decline this call",
        )
    recipient_id = (
        call["recipient_id"] if user_id == call["caller_id"] else call["caller_id"]
    )
    next_status = "declined" if request.action == "reject" else "ended"
    call_log_id: int | None = None
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE deng_link_calls SET status = %s
                WHERE call_id = %s AND status NOT IN
                    ('declined', 'cancelled', 'no_answer', 'not_picked',
                     'user_offline', 'ended')
                """,
                (next_status, call_id),
            )
            if cursor.rowcount == 0:
                connection.rollback()
                current_call = _call_for_participant(
                    connection,
                    call_id,
                    user_id,
                )
                return {"status": current_call["status"]}
            signal_id = _insert_call_signal(
                cursor,
                call_id,
                user_id,
                recipient_id,
                request.action,
                {},
            )
            call_log_id = _record_call_log(
                cursor,
                call,
                "completed"
                if call["status"] in {"accepted", "answered"}
                and next_status == "ended"
                else "cancelled",
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to end call")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to end this call",
        ) from exc
    if call_log_id is not None:
        await _broadcast_call_log(
            connection,
            call_log_id,
            int(call["caller_id"]),
            int(call["recipient_id"]),
        )
    await _broadcast_call_signal(
        signal_id, call, user_id, recipient_id, request.action, {}
    )
    return {"signal_id": signal_id, "status": next_status}


@app.get("/calls/{call_id}/signals")
def get_call_signals(
    call_id: str,
    after_id: int = Query(default=0, ge=0),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    call = _call_for_participant(connection, call_id, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, sender_id, action, payload, created_at
                FROM deng_link_call_signals
                WHERE call_id = %s AND recipient_id = %s AND id > %s
                ORDER BY id ASC LIMIT 200
                """,
                (call_id, user_id, after_id),
            )
            signals = list(cursor.fetchall())
    except pymysql.MySQLError as exc:
        logger.exception("Unable to load call signaling data")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load call signaling data",
        ) from exc

    result = []
    for signal in signals:
        payload = signal["payload"]
        if isinstance(payload, str):
            payload = json.loads(payload)
        created_at = signal["created_at"]
        result.append(
            {
                "type": "call_signal",
                "signal_id": int(signal["id"]),
                "call_id": call_id,
                "call_type": call["call_type"],
                "sender_id": int(signal["sender_id"]),
                "action": signal["action"],
                "created_at": (
                    created_at.isoformat()
                    if isinstance(created_at, datetime)
                    else str(created_at)
                ),
                **payload,
            }
        )
    return {"signals": result}


@app.post("/register", status_code=status.HTTP_201_CREATED)
def register(
    payload: RegisterRequest,
    request: Request,
    connection: pymysql.Connection = Depends(get_db),
):
    identifier, email, phone = resolve_registration_contacts(payload)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO users (
                    full_name, phone_or_email, email, phone, password_hash, dob,
                    address, city, country, is_admin, is_verified
                )
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    payload.full_name.strip(),
                    identifier,
                    email,
                    phone,
                    password_context.hash(payload.password),
                    payload.dob,
                    (payload.address or "").strip() or None,
                    (payload.city or "").strip() or None,
                    (payload.country or "").strip() or None,
                    False,
                    False,
                ),
            )
            user_id = cursor.lastrowid
            promote_founder_accounts(cursor, user_id)
        connection.commit()
    except pymysql.err.IntegrityError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_409_CONFLICT,
            detail="An account with that phone or email already exists",
        ) from exc
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Database operation failed",
        ) from exc

    user = get_user_by_id(connection, user_id)
    return {
        "token": create_access_token(user_id, connection, request=request),
        "user": profile_response(user),
    }


def _insert_notification(
    cursor: Any,
    recipient_id: int,
    actor_id: int,
    event_type: str,
    target_id: int,
    detail: str | None = None,
) -> None:
    if recipient_id == actor_id:
        return
    if event_type in {"post_like", "post_comment", "post_share"}:
        cursor.execute(
            """
            SELECT setting_value FROM deng_link_user_settings
            WHERE user_id = %s AND setting_key = 'muted_post_alerts'
            """,
            (recipient_id,),
        )
        muted_posts = cursor.fetchone()
        if muted_posts is not None:
            muted_ids = json.loads(muted_posts[0])
            if target_id in muted_ids:
                return
    cursor.execute(
        """
        INSERT INTO deng_link_notifications
            (recipient_id, actor_id, event_type, target_id, detail)
        VALUES (%s, %s, %s, %s, %s)
        """,
        (recipient_id, actor_id, event_type, target_id, detail),
    )


@app.post("/login")
def login(
    payload: LoginRequest,
    request: Request,
    connection: pymysql.Connection = Depends(get_db),
):
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, password_hash, is_suspended
            FROM users
            WHERE LOWER(TRIM(phone_or_email)) = LOWER(TRIM(%s))
               OR LOWER(TRIM(email)) = LOWER(TRIM(%s))
               OR LOWER(TRIM(phone)) = LOWER(TRIM(%s))
            """,
            (
                payload.phone_or_email.strip(),
                payload.phone_or_email.strip(),
                payload.phone_or_email.strip(),
            ),
        )
        account = cursor.fetchone()
    if account is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid phone/email or password",
            headers={"WWW-Authenticate": "Bearer"},
        )
    if not password_context.verify(payload.password, account["password_hash"]):
        try:
            record_security_alert(
                connection,
                account["id"],
                "failed_login",
                "A failed sign-in attempt was made for this account.",
            )
            connection.commit()
        except HTTPException:
            connection.rollback()
            raise
        except pymysql.MySQLError as exc:
            connection.rollback()
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to record the sign-in security alert",
            ) from exc
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid phone/email or password",
            headers={"WWW-Authenticate": "Bearer"},
        )
    if account["is_suspended"]:
        record_security_alert(
            connection,
            account["id"],
            "suspended_login",
            "A sign-in was blocked because this account is suspended.",
        )
        connection.commit()
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="This account is suspended for a Community Standards violation. "
            "Contact Help & Support to appeal.",
        )

    user_id = account["id"]
    user = get_user_by_id(connection, user_id)
    return {
        "token": create_access_token(user_id, connection, request=request),
        "user": profile_response(user),
    }


@app.post("/auth/refresh")
def auth_refresh(
    credentials: HTTPAuthorizationCredentials | None = Depends(bearer_scheme),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    if credentials is None:
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Bearer token required",
            headers={"WWW-Authenticate": "Bearer"},
        )
    return {
        "token": refresh_access_token(credentials.credentials, connection),
        "token_type": "bearer",
    }


@app.post("/admin/login")
def admin_login(
    payload: AdminLoginRequest,
    connection: pymysql.Connection = Depends(get_db),
):
    developer_secret = (
        FOUNDER_BOOTSTRAP_SECRET or os.getenv("DENG_LINK_DEVELOPER_SECRET")
    )
    if developer_secret is None or len(developer_secret) < 32:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Admin login is not configured with a strong server-side secret",
        )
    if not hmac.compare_digest(payload.developer_secret_key, developer_secret):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid admin credentials",
        )

    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, full_name, password_hash, is_suspended, is_admin
            FROM users
            WHERE LOWER(TRIM(phone_or_email)) = LOWER(TRIM(%s))
               OR LOWER(TRIM(email)) = LOWER(TRIM(%s))
               OR phone = %s
            """,
            (
                payload.phone_or_email.strip(),
                payload.phone_or_email.strip(),
                payload.phone_or_email.strip(),
            ),
        )
        account = cursor.fetchone()
    if (
        account is None
        or not password_context.verify(payload.password, account["password_hash"])
        or not account["is_admin"]
    ):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid admin credentials",
        )
    if account["is_suspended"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="This account is suspended.",
        )

    user_id = account["id"]
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "UPDATE users SET is_admin = TRUE WHERE id = %s AND is_admin = TRUE",
                (user_id,),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to confirm administrator access",
        ) from exc

    user = get_user_by_id(connection, user_id)
    if user is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    return {
        "token": create_access_token(user_id, connection),
        "user": profile_response(user),
    }


def _password_reset_email_settings() -> (
    tuple[str, int, str, str | None, str | None] | None
):
    host = os.getenv("SMTP_HOST") or os.getenv("DENG_LINK_SMTP_HOST")
    username = os.getenv("SMTP_USER") or os.getenv("DENG_LINK_SMTP_USER")
    password = os.getenv("SMTP_PASS") or os.getenv("DENG_LINK_SMTP_PASSWORD")
    sender = (
        os.getenv("SMTP_FROM")
        or os.getenv("DENG_LINK_SMTP_FROM")
        or username
    )
    if not host and not username and not password:
        return None
    if not host or not sender or not username or not password:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Configure SMTP_HOST, SMTP_USER, and SMTP_PASS to enable email delivery.",
        )
    try:
        port = int(os.getenv("SMTP_PORT", os.getenv("DENG_LINK_SMTP_PORT", "587")))
    except ValueError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Email password reset is not configured correctly.",
        ) from exc
    if not 1 <= port <= 65535:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Email password reset is not configured correctly.",
        )
    return (
        host,
        port,
        sender,
        username,
        password,
    )


def _send_password_reset_email(
    recipient: str,
    code: str,
    settings: tuple[str, int, str, str | None, str | None],
) -> None:
    host, port, sender, username, password = settings
    message = EmailMessage()
    message["Subject"] = "Deng Link password reset code"
    message["From"] = sender
    message["To"] = recipient
    message.set_content(
        "Use this code to reset your Deng Link password: "
        f"{code}\n\nThe code expires in 10 minutes. If you did not request "
        "this change, ignore this message."
    )
    try:
        smtp_class = smtplib.SMTP_SSL if port == 465 else smtplib.SMTP
        with smtp_class(host, port, timeout=10) as server:
            if port != 465:
                server.starttls()
            if username and password:
                server.login(username, password)
            server.send_message(message)
    except (OSError, smtplib.SMTPException) as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to deliver the password reset code.",
        ) from exc


def _send_password_reset_sms(recipient: str, code: str) -> bool:
    gateway_url = os.getenv("SMS_GATEWAY_URL")
    gateway_token = os.getenv("SMS_GATEWAY_TOKEN")
    if not gateway_url and not gateway_token:
        return False
    if not gateway_url or not gateway_token:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Configure both SMS_GATEWAY_URL and SMS_GATEWAY_TOKEN.",
        )
    request = UrlRequest(
        gateway_url,
        data=json.dumps(
            {
                "to": recipient,
                "message": f"Your Deng Link password reset code is {code}. "
                "It expires in 10 minutes.",
            }
        ).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {gateway_token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    try:
        with urlopen(request, timeout=10) as response:
            if not 200 <= response.status < 300:
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Unable to deliver the password reset SMS.",
                )
    except URLError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to deliver the password reset SMS.",
        ) from exc
    return True


@app.post("/reset-password/request")
def request_password_reset_code(
    payload: PasswordResetCodeRequest,
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    phone_or_email = payload.phone_or_email.strip()
    if any(character.isspace() for character in phone_or_email):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Enter a valid registered email address.",
        )
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, phone_or_email, email, phone FROM users
            WHERE LOWER(TRIM(phone_or_email)) = LOWER(TRIM(%s))
               OR LOWER(TRIM(email)) = LOWER(TRIM(%s))
               OR phone = %s
            LIMIT 1
            """,
            (phone_or_email, phone_or_email, phone_or_email),
        )
        account = cursor.fetchone()
    if account is None:
        return {
            "message": "If an account matches, a verification code has been sent."
        }

    user_id = account["id"]
    is_email = "@" in phone_or_email
    email_settings = _password_reset_email_settings() if is_email else None
    code = f"{secrets.randbelow(1_000_000):06d}"
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT created_at > DATE_SUB(NOW(), INTERVAL 1 MINUTE)
                FROM deng_link_password_resets
                WHERE user_id = %s
                FOR UPDATE
                """,
                (user_id,),
            )
            previous = cursor.fetchone()
            if previous is not None and previous[0]:
                raise HTTPException(
                    status_code=status.HTTP_429_TOO_MANY_REQUESTS,
                    detail="Wait one minute before requesting another code.",
                )
            cursor.execute(
                """
                INSERT INTO deng_link_password_resets
                    (user_id, verification_code_hash, expires_at, attempt_count,
                     reset_token_hash, reset_token_expires_at, created_at)
                VALUES (%s, %s, DATE_ADD(NOW(), INTERVAL 10 MINUTE), 0, NULL, NULL, NOW())
                ON DUPLICATE KEY UPDATE
                    verification_code_hash = VALUES(verification_code_hash),
                    expires_at = VALUES(expires_at),
                    attempt_count = 0,
                    reset_token_hash = NULL,
                    reset_token_expires_at = NULL,
                    created_at = NOW()
                """,
                (user_id, password_context.hash(code)),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to create a password reset code.",
        ) from exc

    if is_email and email_settings is not None:
        _send_password_reset_email(phone_or_email, code, email_settings)
        code_delivered = True
    elif not is_email:
        code_delivered = _send_password_reset_sms(phone_or_email, code)
    else:
        code_delivered = False

    response = {
        "status": "sent",
        "message": "Verification code sent",
    }
    if not code_delivered:
        response["dev_code"] = code
    return response


@app.post("/reset-password/verify")
def verify_password_reset_code(
    payload: PasswordResetCodeVerifyRequest,
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    phone_or_email = payload.phone_or_email.strip()
    reset_token = secrets.token_urlsafe(32)
    reset_token_hash = hashlib.sha256(reset_token.encode("utf-8")).hexdigest()

    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT u.id, r.verification_code_hash, r.attempt_count,
                       r.expires_at > NOW() AS code_is_valid
                FROM users u
                JOIN deng_link_password_resets r ON r.user_id = u.id
                WHERE LOWER(TRIM(u.phone_or_email)) = LOWER(TRIM(%s))
                   OR LOWER(TRIM(u.email)) = LOWER(TRIM(%s))
                   OR u.phone = %s
                FOR UPDATE
                """,
                (phone_or_email, phone_or_email, phone_or_email),
            )
            account = cursor.fetchone()
            if (
                account is None
                or not account["code_is_valid"]
                or account["attempt_count"] >= 5
            ):
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="Invalid or expired verification code.",
                )
            if not password_context.verify(
                payload.code,
                account["verification_code_hash"],
            ):
                cursor.execute(
                    """
                    UPDATE deng_link_password_resets
                    SET attempt_count = attempt_count + 1
                    WHERE user_id = %s
                    """,
                    (account["id"],),
                )
                connection.commit()
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="Invalid or expired verification code.",
                )
            cursor.execute(
                """
                UPDATE deng_link_password_resets
                SET reset_token_hash = %s,
                    reset_token_expires_at = DATE_ADD(NOW(), INTERVAL 10 MINUTE)
                WHERE user_id = %s
                """,
                (reset_token_hash, account["id"]),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to verify the password reset code.",
        ) from exc

    return {"reset_token": reset_token}


@app.post("/reset-password")
def reset_password(
    payload: ResetPasswordRequest,
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    phone_or_email = payload.phone_or_email.strip()
    supplied_token_hash = hashlib.sha256(
        payload.reset_token.encode("utf-8")
    ).hexdigest()

    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, is_suspended FROM users
                WHERE LOWER(TRIM(phone_or_email)) = LOWER(TRIM(%s))
                   OR LOWER(TRIM(email)) = LOWER(TRIM(%s))
                   OR phone = %s
                LIMIT 1
                FOR UPDATE
                """,
                (phone_or_email, phone_or_email, phone_or_email),
            )
            account = cursor.fetchone()
            if account is None:
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="Invalid or expired password reset token.",
                )
            cursor.execute(
                """
                SELECT reset_token_hash, reset_token_expires_at > NOW() AS token_is_valid
                FROM deng_link_password_resets
                WHERE user_id = %s
                FOR UPDATE
                """,
                (account["id"],),
            )
            reset = cursor.fetchone()
            if (
                reset is None
                or not reset["token_is_valid"]
                or not hmac.compare_digest(
                    reset["reset_token_hash"] or "",
                    supplied_token_hash,
                )
            ):
                raise HTTPException(
                    status_code=status.HTTP_401_UNAUTHORIZED,
                    detail="Invalid or expired password reset token.",
                )
            if account["is_suspended"]:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="This account is suspended for a Community Standards "
                    "violation. Contact Help & Support to appeal.",
                )
            user_id = account["id"]
            cursor.execute(
                "UPDATE users SET password_hash = %s WHERE id = %s",
                (password_context.hash(payload.new_password), user_id),
            )
            cursor.execute(
                """
                UPDATE deng_link_sessions
                SET revoked_at = NOW()
                WHERE user_id = %s AND revoked_at IS NULL
                """,
                (user_id,),
            )
            cursor.execute(
                "DELETE FROM deng_link_password_resets WHERE user_id = %s",
                (user_id,),
            )
            record_security_alert(
                connection,
                user_id,
                "password_reset",
                "The account password was changed after email verification.",
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to reset password",
        ) from exc

    return {"message": "Password reset successfully. Please sign in again."}


@app.get("/me")
def get_me(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    with connection.cursor() as cursor:
        if promote_founder_accounts(cursor, user_id):
            connection.commit()
    user = get_user_by_id(connection, user_id)
    if user is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    return profile_response(user)


@app.post("/me/birthday-change-request", status_code=status.HTTP_201_CREATED)
async def request_birthday_change(
    request: Request,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    attachment_content: bytes | None = None
    attachment_name: str | None = None
    attachment_type: str | None = None
    if request.headers.get("content-type", "").startswith("multipart/form-data"):
        form = await request.form()
        payload_data = {
            "requested_birthday": form.get("requested_birthday"),
            "reason": form.get("reason"),
            "attachment_url": form.get("attachment_url"),
            "id_document_url": form.get("id_document_url"),
        }
        uploaded = form.get("attachment")
        if uploaded is not None and hasattr(uploaded, "read"):
            attachment_name = re.sub(
                r"[^A-Za-z0-9._-]",
                "_",
                Path(str(getattr(uploaded, "filename", ""))).name,
            )[:255] or "identity-document"
            suffix = Path(attachment_name).suffix.lower()
            content_types = {
                ".jpg": ("image/jpeg", b"\xff\xd8\xff"),
                ".jpeg": ("image/jpeg", b"\xff\xd8\xff"),
                ".png": ("image/png", b"\x89PNG\r\n\x1a\n"),
                ".webp": ("image/webp", b"RIFF"),
                ".pdf": ("application/pdf", b"%PDF-"),
            }
            if suffix not in content_types:
                raise HTTPException(
                    status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                    detail="Choose a JPG, PNG, WebP, or PDF ID document.",
                )
            attachment_content = await uploaded.read(10 * 1024 * 1024 + 1)
            if not attachment_content or len(attachment_content) > 10 * 1024 * 1024:
                raise HTTPException(
                    status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                    detail="The ID document must be smaller than 10 MB.",
                )
            expected_type, signature = content_types[suffix]
            if not attachment_content.startswith(signature):
                raise HTTPException(
                    status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                    detail="The selected ID document is not a valid file.",
                )
            if suffix == ".webp" and attachment_content[8:12] != b"WEBP":
                raise HTTPException(
                    status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                    detail="The selected ID document is not a valid WebP file.",
                )
            attachment_type = expected_type
    else:
        try:
            payload_data = await request.json()
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Provide birthday change request details.",
            ) from exc
    try:
        payload = BirthdayChangeRequest.model_validate(payload_data)
    except ValidationError as exc:
        raise RequestValidationError(exc.errors()) from exc
    attachment_url = (
        payload.attachment_url or payload.id_document_url or ""
    ).strip()
    if attachment_content is None and not attachment_url:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Upload an ID document or provide an attachment_url.",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT phone_or_email FROM users WHERE id = %s",
                (user_id,),
            )
            account = cursor.fetchone()
            if account is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="User not found",
                )
            cursor.execute(
                """
                INSERT INTO support_tickets
                    (user_id, contact, subject, message, ticket_type,
                     requested_birthday, reason, id_document_url)
                VALUES (%s, %s, %s, %s, 'birthday_change', %s, %s, %s)
                """,
                (
                    user_id,
                    account[0],
                    "Birthday change request",
                    payload.reason.strip(),
                    payload.requested_birthday,
                    payload.reason.strip(),
                    attachment_url or None,
                ),
            )
            ticket_id = cursor.lastrowid
            if attachment_content is not None:
                attachment_id = uuid4().hex
                attachment_url = (
                    f"/admin/support-tickets/{ticket_id}/attachment"
                )
                cursor.execute(
                    """
                    INSERT INTO deng_link_ticket_attachments
                        (attachment_id, ticket_id, uploaded_by, file_name,
                         content_type, content)
                    VALUES (%s, %s, %s, %s, %s, %s)
                    """,
                    (
                        attachment_id,
                        ticket_id,
                        user_id,
                        attachment_name,
                        attachment_type,
                        attachment_content,
                    ),
                )
                cursor.execute(
                    """
                    UPDATE support_tickets SET id_document_url = %s
                    WHERE id = %s
                    """,
                    (attachment_url, ticket_id),
                )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to submit birthday change request",
        ) from exc
    return {"ticket_id": ticket_id, "status": "open"}


@app.get("/wallet")
def get_wallet(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT currency,
                   SUM(CASE WHEN transaction_type = 'earning'
                            THEN amount ELSE -amount END) AS balance
            FROM deng_link_wallet_transactions
            WHERE user_id = %s AND status IN ('pending', 'completed')
            GROUP BY currency
            """,
            (user_id,),
        )
        balances = {"USD": 0.0, "SSP": 0.0}
        for row in cursor.fetchall():
            balances[row["currency"]] = float(row["balance"] or 0)
        cursor.execute(
            """
            SELECT setting_value FROM deng_link_user_settings
            WHERE user_id = %s AND setting_key = 'wallet_payout_method'
            """,
            (user_id,),
        )
        saved_method = cursor.fetchone()
        cursor.execute(
            """
            SELECT id, amount, currency, transaction_type, status,
                   description, created_at
            FROM deng_link_wallet_transactions
            WHERE user_id = %s
            ORDER BY created_at DESC, id DESC
            LIMIT 100
            """,
            (user_id,),
        )
        transactions = cursor.fetchall()
        cursor.execute(
            """
            SELECT id, amount, currency, status, created_at
            FROM deng_link_wallet_payout_requests
            WHERE user_id = %s ORDER BY created_at DESC, id DESC LIMIT 50
            """,
            (user_id,),
        )
        payout_requests = cursor.fetchall()
        cursor.execute(
            """
            SELECT currency, SUM(amount) AS reserved
            FROM deng_link_wallet_payout_requests
            WHERE user_id = %s AND status = 'pending'
            GROUP BY currency
            """,
            (user_id,),
        )
        reserved_balances = {
            row["currency"]: float(row["reserved"] or 0)
            for row in cursor.fetchall()
        }
        for currency, reserved in reserved_balances.items():
            balances[currency] = max(0.0, balances[currency] - reserved)
        cursor.execute("SELECT is_founder FROM users WHERE id = %s", (user_id,))
        is_founder = bool(cursor.fetchone()["is_founder"])
        developer_earnings = {"USD": 0.0, "SSP": 0.0}
        if is_founder:
            cursor.execute(
                """
                SELECT currency, SUM(founder_amount) AS amount
                FROM deng_link_verification_payments
                WHERE status = 'approved'
                GROUP BY currency
                """
            )
            developer_earnings.update({
                row["currency"]: float(row["amount"] or 0)
                for row in cursor.fetchall()
            })
    for transaction in transactions:
        transaction["amount"] = float(transaction["amount"])
        transaction["created_at"] = transaction["created_at"].isoformat()
    for payout in payout_requests:
        payout["amount"] = float(payout["amount"])
        payout["created_at"] = payout["created_at"].isoformat()
    try:
        payout_method = (
            json.loads(saved_method["setting_value"]) if saved_method else None
        )
    except (TypeError, json.JSONDecodeError):
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Saved payout method is invalid",
        )
    return {
        "balances": balances,
        "thresholds": {
            "USD": float(os.getenv("PAYOUT_MIN_USD", "20")),
            "SSP": float(os.getenv("PAYOUT_MIN_SSP", "100000")),
        },
        "payout_method": payout_method,
        "transactions": transactions,
        "payout_requests": payout_requests,
        "developer_earnings": developer_earnings if is_founder else None,
    }


@app.put("/wallet/payout-method")
def save_wallet_payout_method(
    payload: PayoutMethodRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    payout_method = {
        "provider": payload.provider,
        "account_name": payload.account_name.strip(),
        "account_reference": payload.account_reference.strip(),
    }
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_user_settings
                    (user_id, setting_key, setting_value)
                VALUES (%s, 'wallet_payout_method', %s)
                ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                """,
                (user_id, json.dumps(payout_method)),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save payout details",
        ) from exc
    return {"payout_method": payout_method}


@app.post("/wallet/payout-requests", status_code=status.HTTP_201_CREATED)
def request_wallet_payout(
    payload: WalletPayoutRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute("SELECT id FROM users WHERE id = %s FOR UPDATE", (user_id,))
            if cursor.fetchone() is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="User not found",
                )
            cursor.execute(
                """
                SELECT setting_value FROM deng_link_user_settings
                WHERE user_id = %s AND setting_key = 'wallet_payout_method'
                """,
                (user_id,),
            )
            saved_method = cursor.fetchone()
            if saved_method is None:
                raise HTTPException(
                    status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                    detail="Save a payout method before requesting a withdrawal",
                )
            cursor.execute(
                """
                SELECT
                    COALESCE(SUM(CASE WHEN transaction_type = 'earning'
                                      THEN amount ELSE -amount END), 0) AS balance
                FROM deng_link_wallet_transactions
                WHERE user_id = %s AND currency = %s
                  AND status IN ('pending', 'completed')
                """,
                (user_id, payload.currency),
            )
            balance = Decimal(str(cursor.fetchone()["balance"] or 0))
            cursor.execute(
                """
                SELECT COALESCE(SUM(amount), 0) AS reserved
                FROM deng_link_wallet_payout_requests
                WHERE user_id = %s AND currency = %s AND status = 'pending'
                """,
                (user_id, payload.currency),
            )
            available = balance - Decimal(str(cursor.fetchone()["reserved"] or 0))
            if payload.amount > available:
                raise HTTPException(
                    status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                    detail="The payout amount exceeds your available balance",
                )
            cursor.execute(
                """
                INSERT INTO deng_link_wallet_payout_requests
                    (user_id, amount, currency, payout_method)
                VALUES (%s, %s, %s, %s)
                """,
                (
                    user_id,
                    payload.amount,
                    payload.currency,
                    saved_method["setting_value"],
                ),
            )
            request_id = cursor.lastrowid
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to submit payout request",
        ) from exc
    return {"request_id": request_id, "status": "pending"}


@app.get("/admin/wallet/payout-requests")
def get_admin_wallet_payout_requests(
    request_status: Literal["pending", "approved", "declined"] = Query(
        default="pending", alias="status"
    ),
    limit: int = Query(default=100, ge=1, le=250),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT r.id, r.user_id, u.full_name, r.amount, r.currency,
                   r.payout_method, r.status, r.created_at
            FROM deng_link_wallet_payout_requests r
            JOIN users u ON u.id = r.user_id
            WHERE r.status = %s ORDER BY r.created_at ASC LIMIT %s
            """,
            (request_status, limit),
        )
        requests = cursor.fetchall()
    for payout in requests:
        payout["amount"] = float(payout["amount"])
        payout["created_at"] = payout["created_at"].isoformat()
        payout["payout_method"] = json.loads(payout["payout_method"])
    return {"requests": requests}


@app.put("/admin/wallet/payout-requests/{request_id}")
def decide_wallet_payout(
    request_id: int,
    payload: WalletPayoutDecisionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT user_id, amount, currency, status
                FROM deng_link_wallet_payout_requests
                WHERE id = %s FOR UPDATE
                """,
                (request_id,),
            )
            payout = cursor.fetchone()
            if payout is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Payout request not found",
                )
            if payout["status"] != "pending":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="This payout request has already been reviewed",
                )
            if payload.status == "approved":
                cursor.execute(
                    """
                    INSERT INTO deng_link_wallet_transactions
                        (user_id, amount, currency, transaction_type,
                         status, description)
                    VALUES (%s, %s, %s, 'payout', 'pending',
                            'Approved wallet withdrawal request')
                    """,
                    (payout["user_id"], payout["amount"], payout["currency"]),
                )
            cursor.execute(
                """
                UPDATE deng_link_wallet_payout_requests
                SET status = %s, reviewed_by = %s, reviewed_at = NOW()
                WHERE id = %s
                """,
                (payload.status, user_id, request_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to review payout request",
        ) from exc
    return {"request_id": request_id, "status": payload.status}


def _export_records(
    connection: pymysql.Connection,
    query: str,
    parameters: tuple[Any, ...],
) -> list[dict[str, Any]]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(query, parameters)
        records = cursor.fetchall()
    return [
        {
            key: value.isoformat() if isinstance(value, (date, datetime)) else value
            for key, value in record.items()
        }
        for record in records
    ]


@app.get("/account/export")
def export_account_data(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> JSONResponse:
    user = _export_records(
        connection,
        """
        SELECT id, full_name, phone_or_email, dob, residence, education,
               workplace, profile_photo, cover_photo, created_at
        FROM users WHERE id = %s
        """,
        (user_id,),
    )
    if not user:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    export = {
        "version": "1.0.0",
        "exported_at": datetime.now(timezone.utc).isoformat(),
        "account": user[0],
        "posts": _export_records(
            connection,
            "SELECT id, headline, content, media_url, media_type, mood, post_type, "
            "audience, created_at, edited_at FROM deng_link_posts "
            "WHERE author_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "messages": _export_records(
            connection,
            "SELECT id, sender_id, recipient_id, content, media_url, message_type, "
            "created_at, delivered_at, read_at, expires_at "
            "FROM deng_link_messages WHERE sender_id = %s OR recipient_id = %s "
            "ORDER BY created_at",
            (user_id, user_id),
        ),
        "comments": _export_records(
            connection,
            "SELECT id, post_id, content, created_at, edited_at "
            "FROM deng_link_post_comments WHERE author_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "reactions": _export_records(
            connection,
            "SELECT post_id, reaction, created_at FROM deng_link_post_likes "
            "WHERE user_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "saved_posts": _export_records(
            connection,
            "SELECT post_id, created_at FROM deng_link_saved_posts "
            "WHERE user_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "friendships": _export_records(
            connection,
            "SELECT requester_id, addressee_id, status, created_at "
            "FROM deng_link_friendships WHERE requester_id = %s OR addressee_id = %s",
            (user_id, user_id),
        ),
        "preferences": _export_records(
            connection,
            "SELECT * FROM deng_link_user_preferences WHERE user_id = %s",
            (user_id,),
        ),
        "settings": _export_records(
            connection,
            "SELECT setting_key, setting_value, updated_at "
            "FROM deng_link_user_settings WHERE user_id = %s",
            (user_id,),
        ),
        "wallet_transactions": _export_records(
            connection,
            "SELECT amount, currency, transaction_type, status, description, created_at "
            "FROM deng_link_wallet_transactions WHERE user_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "activity_history": _export_records(
            connection,
            "SELECT activity_type, detail, created_at "
            "FROM deng_link_activity_history WHERE user_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "security_alerts": _export_records(
            connection,
            "SELECT alert_type, detail, created_at "
            "FROM deng_link_security_alerts WHERE user_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "support_tickets": _export_records(
            connection,
            "SELECT contact, subject, message, status, reply, created_at "
            "FROM support_tickets WHERE user_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "community_events": _export_records(
            connection,
            "SELECT id, title, description, location, starts_at, created_at "
            "FROM deng_link_community_events WHERE host_id = %s ORDER BY starts_at",
            (user_id,),
        ),
        "event_rsvps": _export_records(
            connection,
            "SELECT event_id, status, updated_at FROM deng_link_event_rsvps "
            "WHERE user_id = %s OR event_id IN "
            "(SELECT id FROM deng_link_community_events WHERE host_id = %s)",
            (user_id, user_id),
        ),
        "marketplace_listings": _export_records(
            connection,
            "SELECT id, title, description, category, price, currency, location, "
            "status, created_at FROM deng_link_market_listings "
            "WHERE author_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "community_polls": _export_records(
            connection,
            "SELECT id, question, created_at FROM deng_link_community_polls "
            "WHERE creator_id = %s ORDER BY created_at",
            (user_id,),
        ),
        "poll_votes": _export_records(
            connection,
            "SELECT poll_id, option_id, created_at FROM deng_link_poll_votes "
            "WHERE user_id = %s OR poll_id IN "
            "(SELECT id FROM deng_link_community_polls WHERE creator_id = %s)",
            (user_id, user_id),
        ),
    }
    return UTCJSONResponse(
        content=export,
        headers={
            "Content-Disposition": 'attachment; filename="deng-link-account-export.json"'
        },
    )


@app.delete("/account/me")
async def delete_account(
    payload: DeleteAccountRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, bool]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            "SELECT password_hash, profile_photo, cover_photo FROM users WHERE id = %s",
            (user_id,),
        )
        account = cursor.fetchone()
    if account is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    if not password_context.verify(payload.password, account["password_hash"]):
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Password confirmation failed",
        )

    media_urls = [account["profile_photo"], account["cover_photo"]]
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            "SELECT media_url FROM deng_link_posts WHERE author_id = %s",
            (user_id,),
        )
        media_urls.extend(row["media_url"] for row in cursor.fetchall())
        cursor.execute(
            """
            SELECT media_url FROM deng_link_post_comments
            WHERE author_id = %s OR post_id IN (
                SELECT id FROM deng_link_posts WHERE author_id = %s
            )
            """,
            (user_id, user_id),
        )
        media_urls.extend(row["media_url"] for row in cursor.fetchall())
        cursor.execute(
            "SELECT media_url FROM deng_link_messages "
            "WHERE sender_id = %s OR recipient_id = %s",
            (user_id, user_id),
        )
        media_urls.extend(row["media_url"] for row in cursor.fetchall())

    deletions = [
        (
            "DELETE FROM deng_link_event_rsvps WHERE user_id = %s OR event_id IN "
            "(SELECT id FROM deng_link_community_events WHERE host_id = %s)",
            (user_id, user_id),
        ),
        ("DELETE FROM deng_link_community_events WHERE host_id = %s", (user_id,)),
        (
            "DELETE FROM deng_link_poll_votes WHERE user_id = %s OR poll_id IN "
            "(SELECT id FROM deng_link_community_polls WHERE creator_id = %s)",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_poll_options WHERE poll_id IN "
            "(SELECT id FROM deng_link_community_polls WHERE creator_id = %s)",
            (user_id,),
        ),
        ("DELETE FROM deng_link_community_polls WHERE creator_id = %s", (user_id,)),
        ("DELETE FROM deng_link_market_listings WHERE author_id = %s", (user_id,)),
        ("DELETE FROM deng_link_live_comments WHERE author_id = %s", (user_id,)),
        ("DELETE FROM deng_link_live_broadcasts WHERE host_id = %s", (user_id,)),
        (
            "DELETE FROM deng_link_comment_reactions WHERE user_id = %s OR comment_id IN "
            "(SELECT id FROM deng_link_post_comments WHERE author_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s))",
            (user_id, user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_post_comments WHERE author_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s)",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_post_likes WHERE user_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s)",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_saved_posts WHERE user_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s)",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_post_tags WHERE tagged_user_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s)",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_post_views WHERE viewer_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s)",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_post_shares WHERE user_id = %s OR post_id IN "
            "(SELECT id FROM deng_link_posts WHERE author_id = %s)",
            (user_id, user_id),
        ),
        ("DELETE FROM deng_link_messages WHERE sender_id = %s OR recipient_id = %s", (user_id, user_id)),
        (
            "DELETE FROM deng_link_notifications "
            "WHERE recipient_id = %s OR actor_id = %s",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_friendships WHERE requester_id = %s OR addressee_id = %s",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_user_blocks "
            "WHERE blocker_id = %s OR blocked_id = %s",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_user_unfollows "
            "WHERE user_id = %s OR target_user_id = %s",
            (user_id, user_id),
        ),
        (
            "DELETE FROM deng_link_conversation_settings "
            "WHERE user_low_id = %s OR user_high_id = %s",
            (user_id, user_id),
        ),
        ("DELETE FROM deng_link_user_preferences WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_user_settings WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_wallet_transactions WHERE user_id = %s", (user_id,)),
        (
            "DELETE FROM deng_link_wallet_payout_requests WHERE user_id = %s",
            (user_id,),
        ),
        (
            "DELETE FROM deng_link_verification_payments WHERE user_id = %s",
            (user_id,),
        ),
        ("DELETE FROM deng_link_verification_requests WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_sessions WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_password_resets WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_activity_history WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_security_alerts WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_support_messages WHERE user_id = %s", (user_id,)),
        ("DELETE FROM support_tickets WHERE user_id = %s", (user_id,)),
        ("DELETE FROM deng_link_content_reports WHERE reporter_id = %s", (user_id,)),
        (
            "DELETE FROM deng_link_admin_actions WHERE admin_id = %s OR target_user_id = %s",
            (user_id, user_id),
        ),
        ("DELETE FROM deng_link_posts WHERE author_id = %s", (user_id,)),
        ("DELETE FROM users WHERE id = %s", (user_id,)),
    ]
    try:
        with connection.cursor() as cursor:
            for query, parameters in deletions:
                cursor.execute(query, parameters)
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to permanently delete account data",
        ) from exc
    for media_url in media_urls:
        try:
            _delete_uploaded_media(media_url)
        except OSError as exc:
            raise HTTPException(
                status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
                detail="Account was deleted, but some media could not be removed",
            ) from exc
    await connection_manager.broadcast(
        {"type": "account_deleted", "user_id": user_id},
        recipient_id=user_id,
    )
    return {"deleted": True}


@app.get("/me/settings")
def get_user_settings(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT setting_key, setting_value FROM deng_link_user_settings
            WHERE user_id = %s
            """,
            (user_id,),
        )
        settings = {
            key: json.loads(value)
            for key, value in cursor.fetchall()
        }
        cursor.execute(
            "SELECT COALESCE(show_online, TRUE) FROM deng_link_user_preferences "
            "WHERE user_id = %s",
            (user_id,),
        )
        online_preference = cursor.fetchone()
        settings.setdefault(
            "active_status",
            True if online_preference is None else bool(online_preference[0]),
        )
        return settings


@app.put("/me/settings")
def update_user_settings(
    payload: UserSettingsRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    invalid_keys = set(payload.settings) - USER_SETTING_KEYS
    if invalid_keys:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail=f"Unsupported settings: {', '.join(sorted(invalid_keys))}",
        )
    for key, value in payload.settings.items():
        if key == "language":
            valid = isinstance(value, str) and value in SUPPORTED_LANGUAGES
        elif key == "daily_limit_minutes":
            valid = type(value) is int and 15 <= value <= 360
        elif key == "block_list":
            valid = (
                isinstance(value, list)
                and len(value) <= 500
                and all(isinstance(item, str) and len(item) <= 255 for item in value)
            )
        elif key in {
            "muted_post_alerts",
            "hidden_post_ids",
            "archived_post_ids",
            "binned_post_ids",
        }:
            valid = (
                isinstance(value, list)
                and len(value) <= 1000
                and all(type(item) is int and item > 0 for item in value)
            )
        elif key == "reply_audience":
            valid = (
                isinstance(value, dict)
                and len(value) <= 500
                and all(
                    key.isdigit()
                    and choice in {"everyone", "connections", "only_me"}
                    for key, choice in value.items()
                )
            )
        else:
            valid = isinstance(value, bool)
        if not valid:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail=f"Invalid value for setting: {key}",
            )
    try:
        with connection.cursor() as cursor:
            for key, value in payload.settings.items():
                cursor.execute(
                    """
                    INSERT INTO deng_link_user_settings
                        (user_id, setting_key, setting_value)
                    VALUES (%s, %s, %s)
                    ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                    """,
                    (user_id, key, json.dumps(value)),
                )
                if key == "active_status":
                    cursor.execute(
                        """
                        INSERT INTO deng_link_user_preferences
                            (user_id, show_online)
                        VALUES (%s, %s)
                        ON DUPLICATE KEY UPDATE show_online = VALUES(show_online)
                        """,
                        (user_id, value),
                    )
                cursor.execute(
                    """
                    INSERT INTO deng_link_activity_history
                        (user_id, activity_type, detail)
                    VALUES (%s, 'settings', %s)
                    """,
                    (user_id, f"Updated setting: {key.replace('_', ' ')}"),
                )
        connection.commit()
    except (TypeError, ValueError) as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Settings must contain JSON-compatible values",
        ) from exc
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save settings",
        ) from exc
    return {"settings": payload.settings}


@app.post("/me/verification", status_code=status.HTTP_201_CREATED)
def request_verification(
    payload: VerificationRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT (is_verified AND (verification_expires_at IS NULL
                                         OR verification_expires_at > NOW()))
                           AS is_verified
                FROM users WHERE id = %s
                """,
                (user_id,),
            )
            user = cursor.fetchone()
            if user is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="User not found",
                )
            if user["is_verified"]:
                return {"status": "approved", "is_verified": True}
            eligibility = _verification_eligibility(connection, user_id)
            if not eligibility["eligible"]:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail=(
                        f"Verification requires "
                        f"{eligibility['minimum_connections']} accepted "
                        f"connections; you currently have "
                        f"{eligibility['connection_count']}."
                    ),
                )
            cursor.execute(
                """
                SELECT id FROM deng_link_verification_requests
                WHERE user_id = %s AND status = 'pending'
                ORDER BY created_at DESC LIMIT 1
                """,
                (user_id,),
            )
            pending = cursor.fetchone()
            if pending is None:
                cursor.execute(
                    """
                    INSERT INTO deng_link_verification_requests (user_id, reason)
                    VALUES (%s, %s)
                    """,
                    (user_id, payload.reason.strip()),
                )
                request_id = cursor.lastrowid
                cursor.execute(
                    """
                    INSERT INTO deng_link_activity_history
                        (user_id, activity_type, detail)
                    VALUES (%s, 'settings', 'Requested account verification')
                    """,
                    (user_id,),
                )
            else:
                request_id = pending["id"]
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to submit verification request",
        ) from exc
    return {"request_id": request_id, "status": "pending", "is_verified": False}


def _verification_subscription_config(
    connection: pymysql.Connection,
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT usd_price, ssp_price, founder_share_percent, checkout_links,
                   minimum_connections, payment_instructions
            FROM deng_link_verification_subscription_config WHERE id = 1
            """
        )
        config = cursor.fetchone()
    if config is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Verification subscription pricing is not configured",
        )
    try:
        checkout_links = json.loads(config["checkout_links"])
        payment_instructions = json.loads(config["payment_instructions"] or "{}")
    except (TypeError, json.JSONDecodeError) as exc:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Verification payment configuration is invalid",
        ) from exc
    if not isinstance(checkout_links, dict) or not isinstance(
        payment_instructions, dict
    ):
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Verification payment configuration is invalid",
        )
    return {
        "usd_price": float(config["usd_price"]),
        "ssp_price": float(config["ssp_price"]),
        "founder_share_percent": int(config["founder_share_percent"]),
        "minimum_connections": int(config["minimum_connections"] or 0),
        "checkout_links": checkout_links,
        "payment_instructions": payment_instructions,
        "providers": list(VERIFICATION_PAYMENT_PROVIDERS),
    }


def _verification_connection_count(
    connection: pymysql.Connection,
    user_id: int,
) -> int:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT COUNT(*) FROM deng_link_friendships
            WHERE status = 'accepted'
              AND (requester_id = %s OR addressee_id = %s)
            """,
            (user_id, user_id),
        )
        return int(cursor.fetchone()[0])


def _verification_eligibility(
    connection: pymysql.Connection,
    user_id: int,
) -> dict[str, Any]:
    config = _verification_subscription_config(connection)
    connection_count = _verification_connection_count(connection, user_id)
    minimum_connections = config["minimum_connections"]
    return {
        "connection_count": connection_count,
        "minimum_connections": minimum_connections,
        "eligible": connection_count >= minimum_connections,
    }


def _render_verification_instructions(
    template: str,
    provider: str,
    config: dict[str, Any],
    user_name: str,
    request_id: int | str,
) -> str:
    checkout_links = config["checkout_links"]
    replacements = {
        "usd_price": f"{config['usd_price']:.2f}",
        "ssp_price": f"{config['ssp_price']:,.0f}",
        "provider": provider,
        "user_name": user_name,
        "request_id": str(request_id),
        "checkout_link": str(checkout_links.get(provider) or ""),
    }
    rendered = template
    for key, value in replacements.items():
        rendered = rendered.replace("{" + key + "}", value)
    return rendered.strip()


@app.get("/verification/subscription")
def get_verification_subscription(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    config = _verification_subscription_config(connection)
    config["eligibility"] = _verification_eligibility(connection, user_id)
    config["display_payment_instructions"] = {
        provider: _render_verification_instructions(
            instructions,
            provider,
            config,
            "your name",
            "your request",
        )
        for provider, instructions in config["payment_instructions"].items()
    }
    return config


@app.put("/admin/verification-subscription")
def update_verification_subscription(
    payload: VerificationSubscriptionConfigRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    if any(
        provider not in VERIFICATION_PAYMENT_PROVIDERS
        or not urlsplit(url).scheme == "https"
        or not urlsplit(url).netloc
        for provider, url in payload.checkout_links.items()
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Checkout links must use HTTPS and a supported payment provider",
        )
    if any(
        provider not in VERIFICATION_PAYMENT_PROVIDERS
        or len(instructions.strip()) > 5000
        for provider, instructions in payload.payment_instructions.items()
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Payment instructions must use a supported method and fit within 5,000 characters",
        )
    payment_instructions = {
        provider: instructions.strip()
        for provider, instructions in payload.payment_instructions.items()
        if instructions.strip()
    }
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE deng_link_verification_subscription_config
                SET usd_price = %s, ssp_price = %s,
                    founder_share_percent = %s, checkout_links = %s,
                    minimum_connections = %s, payment_instructions = %s,
                    updated_by = %s
                WHERE id = 1
                """,
                (
                    payload.usd_price,
                    payload.ssp_price,
                    payload.founder_share_percent,
                    json.dumps(payload.checkout_links),
                    payload.minimum_connections,
                    json.dumps(payment_instructions),
                    user_id,
                ),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update verification subscription pricing",
        ) from exc
    return _verification_subscription_config(connection)


@app.post("/me/verification/payments", status_code=status.HTTP_201_CREATED)
async def submit_verification_payment(
    provider: str = Form(...),
    currency: Literal["USD", "SSP"] = Form(...),
    reference: str = Form(..., min_length=3, max_length=255),
    proof: UploadFile | None = File(default=None),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    provider = provider.strip()
    reference = reference.strip()
    if provider not in VERIFICATION_PAYMENT_PROVIDERS:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Choose a supported verification payment provider",
        )
    if len(reference) < 3:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Enter a payment reference of at least 3 characters",
        )
    config = _verification_subscription_config(connection)
    eligibility = _verification_eligibility(connection, user_id)
    if not eligibility["eligible"]:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail=(
                f"Verification payment requires "
                f"{eligibility['minimum_connections']} accepted connections; "
                f"you currently have {eligibility['connection_count']}."
            ),
        )
    amount = Decimal(
        str(config["usd_price"] if currency == "USD" else config["ssp_price"])
    )
    proof_url = None
    if proof is not None:
        suffix, content = validate_upload(proof)
        if not content:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Payment proof cannot be empty",
            )
        filename = f"verification_payment_{user_id}_{uuid4().hex}{suffix}"
        proof_url = _store_uploaded_media(
            filename,
            content,
            proof.content_type or "image/jpeg",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_verification_payments
                    (user_id, provider, amount, currency, reference, proof_url,
                     founder_share_percent, founder_amount)
                VALUES (%s, %s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    user_id,
                    provider,
                    amount,
                    currency,
                    reference,
                    proof_url,
                    config["founder_share_percent"],
                    (amount * Decimal(config["founder_share_percent"]) / 100).quantize(
                        Decimal("0.01")
                    ),
                ),
            )
            payment_id = cursor.lastrowid
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(proof_url)
        if exc.args and exc.args[0] == 1062:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail="This provider reference has already been submitted",
            ) from exc
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to record verification payment",
        ) from exc
    return {
        "payment_id": payment_id,
        "amount": float(amount),
        "currency": currency,
        "provider": provider,
        "reference": reference,
        "checkout_url": config["checkout_links"].get(provider),
        "eligibility": eligibility,
        "status": "pending",
        "message": "Payment proof submitted for administrator review.",
    }


@app.get("/me/verification/payments")
def get_my_verification_payments(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, provider, amount, currency, reference, proof_url,
                   status, created_at, reviewed_at
            FROM deng_link_verification_payments
            WHERE user_id = %s ORDER BY created_at DESC, id DESC LIMIT 50
            """,
            (user_id,),
        )
        payments = cursor.fetchall()
    for payment in payments:
        payment["amount"] = float(payment["amount"])
        payment["created_at"] = payment["created_at"].isoformat()
        payment["reviewed_at"] = (
            payment["reviewed_at"].isoformat()
            if payment["reviewed_at"] is not None
            else None
        )
    return {"payments": payments}


@app.get("/admin/verification-payments")
def get_admin_verification_payments(
    request_status: Literal["pending", "approved", "declined"] = Query(
        default="pending", alias="status"
    ),
    limit: int = Query(default=100, ge=1, le=250),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT p.id, p.user_id, u.full_name, p.provider, p.amount,
                   p.currency, p.reference, p.proof_url, p.status,
                   p.founder_share_percent, p.founder_amount, p.created_at
            FROM deng_link_verification_payments p
            JOIN users u ON u.id = p.user_id
            WHERE p.status = %s ORDER BY p.created_at ASC LIMIT %s
            """,
            (request_status, limit),
        )
        payments = cursor.fetchall()
    for payment in payments:
        for key in ("amount", "founder_amount"):
            payment[key] = float(payment[key])
        payment["created_at"] = payment["created_at"].isoformat()
    return {"payments": payments}


@app.put("/admin/verification-payments/{payment_id}")
def decide_verification_payment(
    payment_id: int,
    payload: VerificationDecisionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT user_id, amount, currency, founder_amount, status
                FROM deng_link_verification_payments
                WHERE id = %s FOR UPDATE
                """,
                (payment_id,),
            )
            payment = cursor.fetchone()
            if payment is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Verification payment not found",
                )
            if payment["status"] != "pending":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="This payment has already been reviewed",
                )
            founder_id = None
            if payload.status == "approved":
                cursor.execute(
                    """
                    SELECT id FROM users WHERE is_founder = TRUE
                    ORDER BY id LIMIT 1
                    """
                )
                founder = cursor.fetchone()
                if founder is None:
                    raise HTTPException(
                        status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                        detail="Founder wallet account is not configured",
                    )
                founder_id = founder["id"]
                if payment["founder_amount"] > 0:
                    cursor.execute(
                        """
                        INSERT INTO deng_link_wallet_transactions
                            (user_id, amount, currency, transaction_type,
                             status, description)
                        VALUES (%s, %s, %s, 'earning', 'completed',
                                'Annual Blue Tick subscription')
                        """,
                        (
                            founder_id,
                            payment["founder_amount"],
                            payment["currency"],
                        ),
                    )
                cursor.execute(
                    """
                    UPDATE users
                    SET is_verified = TRUE,
                        verification_expires_at = DATE_ADD(
                            GREATEST(COALESCE(verification_expires_at, NOW()), NOW()),
                            INTERVAL 1 YEAR
                        )
                    WHERE id = %s
                    """,
                    (payment["user_id"],),
                )
            cursor.execute(
                """
                UPDATE deng_link_verification_payments
                SET status = %s, reviewed_by = %s, reviewed_at = NOW()
                WHERE id = %s
                """,
                (payload.status, user_id, payment_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to review verification payment",
        ) from exc
    return {
        "payment_id": payment_id,
        "status": payload.status,
        "is_verified": payload.status == "approved",
        "founder_user_id": founder_id,
    }


@app.get("/admin/verification-requests")
def get_verification_requests(
    request_status: Literal["pending", "approved", "declined"] = Query(
        default="pending", alias="status"
    ),
    limit: int = Query(default=100, ge=1, le=250),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    minimum_connections = _verification_subscription_config(connection)[
        "minimum_connections"
    ]
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT r.id, r.user_id, u.full_name, u.phone_or_email,
                   r.reason, r.status, r.created_at,
                   (SELECT COUNT(*) FROM deng_link_friendships f
                    WHERE f.status = 'accepted'
                      AND (f.requester_id = r.user_id
                           OR f.addressee_id = r.user_id)) AS connection_count
            FROM deng_link_verification_requests r
            JOIN users u ON u.id = r.user_id
            WHERE r.status = %s
            ORDER BY r.created_at ASC, r.id ASC
            LIMIT %s
            """,
            (request_status, limit),
        )
        requests = cursor.fetchall()
    for request in requests:
        request["created_at"] = request["created_at"].isoformat()
        request["connection_count"] = int(request["connection_count"])
        request["minimum_connections"] = minimum_connections
        request["eligible"] = request["connection_count"] >= minimum_connections
    return {"requests": requests, "minimum_connections": minimum_connections}


@app.post("/admin/verification-requests/{request_id}/payment-instructions")
async def send_verification_payment_instructions(
    request_id: int,
    payload: VerificationPaymentInstructionsRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    if payload.provider not in VERIFICATION_PAYMENT_PROVIDERS:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Choose a supported verification payment provider",
        )
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT r.user_id, r.status, u.full_name
                FROM deng_link_verification_requests r
                JOIN users u ON u.id = r.user_id
                WHERE r.id = %s
                FOR UPDATE
                """,
                (request_id,),
            )
            request = cursor.fetchone()
            if request is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Verification request not found",
                )
            if request["status"] != "pending":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="Payment instructions can only be sent to a pending request",
                )
            eligibility = _verification_eligibility(
                connection,
                int(request["user_id"]),
            )
            if not eligibility["eligible"]:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="The applicant does not meet the configured connection requirement",
                )

        config = _verification_subscription_config(connection)
        template = str(config["payment_instructions"].get(payload.provider, "")).strip()
        if not template and config["checkout_links"].get(payload.provider):
            template = (
                "Complete the payment using the secure checkout link: "
                "{checkout_link}"
            )
        if not template:
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail=f"No payment instructions are configured for {payload.provider}",
            )
        instructions = _render_verification_instructions(
            template,
            payload.provider,
            config,
            str(request["full_name"]),
            request_id,
        )
        if re.search(r"\{[^{}]+\}", instructions):
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Payment template contains an unsupported placeholder",
            )
        detail = (
            "Annual Deng Link Blue Tick payment details\n"
            f"Fee: ${config['usd_price']:.2f} USD or "
            f"{config['ssp_price']:,.0f} SSP\n"
            f"Selected method: {payload.provider}\n"
            f"{instructions}\n"
            "After payment, submit your payment reference in Settings > "
            "Verification."
        )
        _require_message_user(connection, user_id, int(request["user_id"]))
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_messages
                    (sender_id, recipient_id, content, message_type)
                VALUES (%s, %s, %s, 'text')
                """,
                (user_id, request["user_id"], detail),
            )
            message_id = cursor.lastrowid
            cursor.execute(
                """
                INSERT INTO deng_link_verification_instruction_messages
                    (message_id, request_id, admin_id, user_id)
                VALUES (%s, %s, %s, %s)
                """,
                (message_id, request_id, user_id, request["user_id"]),
            )
            _insert_notification(
                cursor,
                int(request["user_id"]),
                user_id,
                "verification_payment_details",
                message_id,
                detail,
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send verification payment instructions",
        ) from exc

    message = _message_record(connection, message_id)
    if message is None:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Payment instructions were sent but could not be loaded",
        )
    await connection_manager.broadcast(
        {"type": "message", "message": message},
        recipient_id={user_id, int(request["user_id"])},
    )
    await connection_manager.broadcast(
        {
            "type": "notification",
            "notification": {
                "event_type": "verification_payment_details",
                "target_id": message_id,
                "detail": detail,
            },
        },
        recipient_id=int(request["user_id"]),
    )
    return {"message": message, "request_id": request_id}


@app.put("/admin/verification-requests/{request_id}")
async def decide_verification_request(
    request_id: int,
    payload: VerificationDecisionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT user_id, status FROM deng_link_verification_requests
                WHERE id = %s FOR UPDATE
                """,
                (request_id,),
            )
            request = cursor.fetchone()
            if request is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Verification request not found",
                )
            if request["status"] != "pending":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="This verification request has already been reviewed",
                )
            verified = payload.status == "approved"
            cursor.execute(
                """
                UPDATE deng_link_verification_requests
                SET status = %s WHERE id = %s
                """,
                (payload.status, request_id),
            )
            cursor.execute(
                """
                UPDATE users
                SET is_verified = %s, verification_expires_at = NULL
                WHERE id = %s
                """,
                (verified, request["user_id"]),
            )
            recipient_id = request["user_id"]
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update verification request",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "notification",
            "notification": {
                "title": "Verification request reviewed",
                "body": (
                    "Your account is now verified."
                    if verified
                    else "Your verification request was declined."
                ),
                "request_id": request_id,
                "status": payload.status,
            },
        },
        recipient_id=recipient_id,
    )
    return {
        "request_id": request_id,
        "user_id": recipient_id,
        "status": payload.status,
        "is_verified": verified,
    }


@app.get("/admin/users")
def get_admin_users(
    search: str | None = Query(default=None, max_length=100),
    limit: int = Query(default=100, ge=1, le=250),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    query = """
        SELECT id, full_name, phone_or_email,
               (is_verified AND (verification_expires_at IS NULL
                                 OR verification_expires_at > NOW())) AS is_verified,
               verification_expires_at, is_suspended,
               is_admin, is_founder, role, created_at
        FROM users
        WHERE 1 = 1
    """
    parameters: list[Any] = []
    if search and search.strip():
        query += " AND (full_name LIKE %s OR phone_or_email LIKE %s)"
        pattern = f"%{search.strip()}%"
        parameters.extend((pattern, pattern))
    query += " ORDER BY created_at DESC, id DESC LIMIT %s"
    parameters.append(limit)
    try:
        require_admin(connection, user_id)
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(query, parameters)
            users = cursor.fetchall()
            user_ids = [int(account["id"]) for account in users]
            active_sessions: dict[int, int] = {}
            security_alerts: dict[int, int] = {}
            if user_ids:
                placeholders = ", ".join(["%s"] * len(user_ids))
                cursor.execute(
                    f"""
                    SELECT user_id, COUNT(*) AS active_sessions
                    FROM deng_link_sessions
                    WHERE user_id IN ({placeholders})
                      AND revoked_at IS NULL
                      AND created_at > DATE_SUB(NOW(), INTERVAL 24 HOUR)
                    GROUP BY user_id
                    """,
                    user_ids,
                )
                active_sessions = {
                    int(row["user_id"]): int(row["active_sessions"])
                    for row in cursor.fetchall()
                }
                cursor.execute(
                    f"""
                    SELECT user_id, COUNT(*) AS security_alerts_count
                    FROM deng_link_security_alerts
                    WHERE user_id IN ({placeholders})
                    GROUP BY user_id
                    """,
                    user_ids,
                )
                security_alerts = {
                    int(row["user_id"]): int(row["security_alerts_count"])
                    for row in cursor.fetchall()
                }
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to load admin user management list")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load admin users. Please retry.",
        ) from exc
    for account in users:
        account["is_verified"] = bool(account["is_verified"])
        account["is_suspended"] = bool(account["is_suspended"])
        account["is_admin"] = bool(account["is_admin"])
        account["is_founder"] = bool(account["is_founder"])
        account["role"] = str(account.get("role") or "member")
        account_id = int(account["id"])
        account["active_sessions"] = active_sessions.get(account_id, 0)
        account["security_alerts_count"] = security_alerts.get(account_id, 0)
        created_at = account.get("created_at")
        account["created_at"] = (
            created_at.isoformat()
            if hasattr(created_at, "isoformat")
            else created_at
        )
    return {"users": users}


@app.get("/admin/support-tickets")
def get_admin_support_tickets(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT t.id, t.user_id, u.full_name, t.contact, t.subject,
                   t.message, t.ticket_type, t.requested_birthday, t.reason,
                   t.id_document_url, t.id_document_url AS attachment_url,
                   t.status, t.reply, t.created_at,
                   t.replied_at
            FROM support_tickets t
            JOIN users u ON u.id = t.user_id
            ORDER BY (t.status = 'open') DESC, t.created_at DESC, t.id DESC
            """
        )
        tickets = cursor.fetchall()
    for ticket in tickets:
        if ticket["requested_birthday"] is not None:
            ticket["requested_birthday"] = ticket["requested_birthday"].isoformat()
        for field in ("created_at", "replied_at"):
            if ticket[field] is not None:
                ticket[field] = _serialize_message_timestamp(ticket[field])
    return {"tickets": tickets}


@app.get("/admin/support-tickets/{ticket_id}/attachment")
def get_birthday_change_attachment(
    ticket_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> Response:
    require_admin(connection, user_id)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT file_name, content_type, content
            FROM deng_link_ticket_attachments
            WHERE ticket_id = %s
            """,
            (ticket_id,),
        )
        attachment = cursor.fetchone()
    if attachment is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Birthday change attachment not found",
        )
    return Response(
        content=attachment["content"],
        media_type=attachment["content_type"],
        headers={
            "Cache-Control": "private, no-store",
            "Content-Disposition": (
                f'attachment; filename="{Path(attachment["file_name"]).name}"'
            ),
            "X-Content-Type-Options": "nosniff",
        },
    )


@app.post("/admin/support-tickets/{ticket_id}/birthday-decision")
def decide_birthday_change(
    ticket_id: int,
    payload: BirthdayChangeDecisionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, user_id, requested_birthday, status
                FROM support_tickets
                WHERE id = %s AND ticket_type = 'birthday_change'
                FOR UPDATE
                """,
                (ticket_id,),
            )
            ticket = cursor.fetchone()
            if ticket is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Birthday change request not found",
                )
            if ticket["status"] != "open":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="This birthday change request has already been reviewed",
                )
            if payload.approved:
                cursor.execute(
                    "SELECT id FROM users WHERE id = %s",
                    (ticket["user_id"],),
                )
                if cursor.fetchone() is None:
                    raise HTTPException(
                        status_code=status.HTTP_404_NOT_FOUND,
                        detail="Requesting user no longer exists",
                    )
                cursor.execute(
                    "UPDATE users SET dob = %s WHERE id = %s",
                    (ticket["requested_birthday"], ticket["user_id"]),
                )
            reply = (payload.reply or "").strip() or (
                "Birthday change approved."
                if payload.approved
                else "Birthday change request declined."
            )
            cursor.execute(
                """
                UPDATE support_tickets
                SET status = 'resolved', reply = %s, replied_by = %s,
                    replied_at = NOW()
                WHERE id = %s
                """,
                (reply, user_id, ticket_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to review birthday change request",
        ) from exc
    return {
        "ticket_id": ticket_id,
        "status": "resolved",
        "approved": payload.approved,
        "birthday": (
            ticket["requested_birthday"].isoformat()
            if payload.approved and ticket["requested_birthday"] is not None
            else None
        ),
    }


@app.post("/admin/support-tickets/{ticket_id}/reply")
def reply_to_support_ticket(
    ticket_id: int,
    payload: SupportTicketReplyRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    reply = (payload.reply or "").strip() or None
    if reply is None and not payload.resolved:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Add a reply or mark the ticket as resolved",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE support_tickets
                SET reply = COALESCE(%s, reply),
                    replied_by = CASE WHEN %s IS NULL THEN replied_by ELSE %s END,
                    replied_at = CASE WHEN %s IS NULL THEN replied_at ELSE NOW() END,
                    status = %s
                WHERE id = %s
                """,
                (
                    reply,
                    reply,
                    user_id,
                    reply,
                    "resolved" if payload.resolved else "open",
                    ticket_id,
                ),
            )
            if cursor.rowcount == 0:
                cursor.execute(
                    "SELECT id FROM support_tickets WHERE id = %s",
                    (ticket_id,),
                )
                if cursor.fetchone() is None:
                    raise HTTPException(
                        status_code=status.HTTP_404_NOT_FOUND,
                        detail="Support ticket not found",
                    )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update support ticket",
        ) from exc
    return {
        "ticket_id": ticket_id,
        "status": "resolved" if payload.resolved else "open",
        "reply": reply,
    }


@app.put("/admin/users/{target_user_id}/status")
def update_admin_user_status(
    target_user_id: int,
    payload: AdminAccountStatusRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    if payload.is_admin is not None:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Use the founder-only administrator toggle",
        )
    if (
        payload.is_verified is None
        and payload.is_suspended is None
        and payload.role is None
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Provide a verification, suspension, or moderator role to change",
        )
    if target_user_id == user_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Administrators cannot change their own account status",
        )
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT is_admin, is_founder, is_verified, is_suspended, role
                FROM users WHERE id = %s FOR UPDATE
                """,
                (target_user_id,),
            )
            target = cursor.fetchone()
            if target is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Account not found",
                )
            if target["is_admin"] or target["is_founder"]:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="Administrator and Developer accounts are managed out of band",
                )
            if payload.is_verified is not None:
                cursor.execute(
                    """
                    UPDATE users
                    SET is_verified = %s, verification_expires_at = NULL
                    WHERE id = %s
                    """,
                    (payload.is_verified, target_user_id),
                )
                decision = "approved" if payload.is_verified else "declined"
                cursor.execute(
                    """
                    UPDATE deng_link_verification_requests
                    SET status = %s
                    WHERE user_id = %s AND status = 'pending'
                    """,
                    (decision, target_user_id),
                )
                cursor.execute(
                    """
                    INSERT INTO deng_link_admin_actions
                        (admin_id, target_user_id, action_type, detail)
                    VALUES (%s, %s, 'verification', %s)
                    """,
                    (user_id, target_user_id, f"is_verified={payload.is_verified}"),
                )
            if payload.is_suspended is not None:
                cursor.execute(
                    "UPDATE users SET is_suspended = %s WHERE id = %s",
                    (payload.is_suspended, target_user_id),
                )
                if payload.is_suspended:
                    cursor.execute(
                        """
                        UPDATE deng_link_sessions SET revoked_at = NOW()
                        WHERE user_id = %s AND revoked_at IS NULL
                        """,
                        (target_user_id,),
                    )
                cursor.execute(
                    """
                    INSERT INTO deng_link_admin_actions
                        (admin_id, target_user_id, action_type, detail)
                    VALUES (%s, %s, 'suspension', %s)
                    """,
                    (user_id, target_user_id, f"is_suspended={payload.is_suspended}"),
                )
            if payload.role is not None and payload.role != target["role"]:
                cursor.execute(
                    "UPDATE users SET role = %s WHERE id = %s",
                    (payload.role, target_user_id),
                )
                cursor.execute(
                    """
                    INSERT INTO deng_link_admin_actions
                        (admin_id, target_user_id, action_type, detail)
                    VALUES (%s, %s, 'moderator_role', %s)
                    """,
                    (user_id, target_user_id, f"role={payload.role}"),
                )
            cursor.execute(
                "SELECT is_verified, is_suspended, is_admin, role "
                "FROM users WHERE id = %s",
                (target_user_id,),
            )
            updated = cursor.fetchone()
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update account status",
        ) from exc
    return {
        "user_id": target_user_id,
        "is_verified": bool(updated["is_verified"]),
        "is_suspended": bool(updated["is_suspended"]),
        "is_admin": bool(updated["is_admin"]),
        "role": updated["role"],
    }


@app.post("/admin/users/{target_user_id}/toggle-admin")
def toggle_admin_role(
    target_user_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    require_founder(connection, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, is_admin, is_founder, role, phone_or_email
                FROM users WHERE id = %s FOR UPDATE
                """,
                (target_user_id,),
            )
            target = cursor.fetchone()
            if target is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Account not found",
                )
            if target["is_founder"] or target["role"] == "founder":
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="The founder account cannot be demoted",
                )
            is_admin = not bool(target["is_admin"])
            cursor.execute(
                "UPDATE users SET is_admin = %s WHERE id = %s",
                (is_admin, target_user_id),
            )
            cursor.execute(
                """
                INSERT INTO deng_link_admin_actions
                    (admin_id, target_user_id, action_type, detail)
                VALUES (%s, %s, 'admin_role', %s)
                """,
                (user_id, target_user_id, f"is_admin={is_admin}"),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update administrator role",
        ) from exc
    return {"user_id": target_user_id, "is_admin": is_admin}


@app.post("/reports", status_code=status.HTTP_201_CREATED)
def report_content(
    payload: ContentReportRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_content_reports
                    (reporter_id, content_type, content_id, reason, details)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (
                    user_id,
                    payload.content_type,
                    payload.content_id.strip(),
                    payload.reason.strip(),
                    payload.details.strip() if payload.details else None,
                ),
            )
            report_id = cursor.lastrowid
            cursor.execute(
                """
                INSERT INTO deng_link_activity_history
                    (user_id, activity_type, detail)
                VALUES (%s, 'report', %s)
                """,
                (user_id, f"Reported {payload.content_type} {payload.content_id.strip()}"),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to submit content report",
        ) from exc
    return {"report_id": report_id, "status": "received"}


@app.get("/admin/content-reports")
def get_admin_content_reports(
    request_status: Literal["received", "reviewing", "resolved"] | None = Query(
        default=None,
        alias="status",
    ),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, list[dict[str, Any]]]:
    require_admin(connection, user_id)
    query = """
        SELECT r.id, r.reporter_id, reporter.full_name AS reporter_name,
               r.content_type, r.content_id, r.reason, r.details,
               r.status, r.created_at
        FROM deng_link_content_reports r
        JOIN users reporter ON reporter.id = r.reporter_id
    """
    parameters: tuple[Any, ...] = ()
    if request_status is not None:
        query += " WHERE r.status = %s"
        parameters = (request_status,)
    query += " ORDER BY r.created_at DESC, r.id DESC LIMIT 250"
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(query, parameters)
        reports = cursor.fetchall() or []
    for report in reports:
        report["created_at"] = _serialize_message_timestamp(
            report.get("created_at")
        )
    return {"reports": reports}


@app.put("/admin/content-reports/{report_id}")
def decide_admin_content_report(
    report_id: int,
    payload: ContentReportDecisionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    with connection.cursor() as cursor:
        cursor.execute(
            """
            UPDATE deng_link_content_reports SET status = %s
            WHERE id = %s AND status != 'resolved'
            """,
            (payload.status, report_id),
        )
        if cursor.rowcount == 0:
            cursor.execute(
                "SELECT status FROM deng_link_content_reports WHERE id = %s",
                (report_id,),
            )
            report = cursor.fetchone()
            if report is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Content report not found",
                )
            if report[0] == "resolved":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="This content report has already been resolved",
                )
    connection.commit()
    return {"report_id": report_id, "status": payload.status}


@app.post("/admin/global-alerts")
async def send_admin_global_alert(
    payload: GlobalAlertRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    message = payload.message.strip()
    if not message:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Alert message cannot be empty",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_notifications
                    (recipient_id, actor_id, event_type, target_id, detail)
                SELECT id, %s, 'global_alert', 0, %s
                FROM users
                WHERE is_suspended = FALSE
                """,
                (user_id, message),
            )
            recipient_count = cursor.rowcount
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send global alert",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "notification",
            "notification": {
                "event_type": "global_alert",
                "actor_id": user_id,
                "target_id": 0,
                "detail": message,
            },
        }
    )
    return {"sent": True, "recipient_count": recipient_count}


@app.get("/me/sessions")
def get_user_sessions(
    user_id: int = Depends(current_user_id),
    credentials: HTTPAuthorizationCredentials = Depends(bearer_scheme),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, list[dict[str, Any]]]:
    _, current_session_id = decode_access_token_claims(credentials.credentials)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT session_id, device_label, device_platform, ip_or_location,
                   created_at, last_active_at
            FROM deng_link_sessions
            WHERE user_id = %s AND revoked_at IS NULL
            ORDER BY created_at DESC
            """,
            (user_id,),
        )
        sessions = cursor.fetchall()
    for session in sessions:
        session["is_current"] = session["session_id"] == current_session_id
        session["created_at"] = _utc_timestamp_string(session["created_at"])
        session["last_active_at"] = _utc_timestamp_string(
            session["last_active_at"]
        )
    return {"sessions": sessions}


@app.delete("/me/sessions/{session_id}")
def revoke_user_session(
    session_id: str,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            UPDATE deng_link_sessions SET revoked_at = CURRENT_TIMESTAMP
            WHERE session_id = %s AND user_id = %s AND revoked_at IS NULL
            """,
            (session_id, user_id),
        )
        if cursor.rowcount == 0:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="Active session not found",
            )
        cursor.execute(
            """
            INSERT INTO deng_link_activity_history
                (user_id, activity_type, detail)
            VALUES (%s, 'settings', 'Revoked an active device session')
            """,
            (user_id,),
        )
    connection.commit()
    return {"session_id": session_id, "status": "revoked"}


@app.post("/me/sessions/logout-others")
def revoke_other_sessions(
    credentials: HTTPAuthorizationCredentials = Depends(bearer_scheme),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    _, current_session_id = decode_access_token_claims(credentials.credentials)
    with connection.cursor() as cursor:
        cursor.execute(
            """
            UPDATE deng_link_sessions SET revoked_at = CURRENT_TIMESTAMP
            WHERE user_id = %s AND session_id != %s AND revoked_at IS NULL
            """,
            (user_id, current_session_id),
        )
        revoked_count = cursor.rowcount
        cursor.execute(
            """
            INSERT INTO deng_link_activity_history
                (user_id, activity_type, detail)
            VALUES (%s, 'settings', 'Logged out other active device sessions')
            """,
            (user_id,),
        )
    connection.commit()
    return {"revoked_count": revoked_count}


@app.post("/me/logout")
def logout_current_session(
    credentials: HTTPAuthorizationCredentials = Depends(bearer_scheme),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    _, session_id = decode_access_token_claims(credentials.credentials)
    with connection.cursor() as cursor:
        cursor.execute(
            "UPDATE users SET is_online = FALSE, last_seen_at = NOW() WHERE id = %s",
            (user_id,),
        )
        cursor.execute(
            """
            UPDATE deng_link_sessions SET revoked_at = CURRENT_TIMESTAMP
            WHERE session_id = %s AND user_id = %s AND revoked_at IS NULL
            """,
            (session_id, user_id),
        )
    connection.commit()
    return {"status": "logged_out"}


@app.post("/me/heartbeat")
async def heartbeat_current_user(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, bool]:
    has_websocket = await connection_manager.has_connections(user_id)
    previous_online = False
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT COALESCE(is_online, FALSE) FROM users WHERE id = %s",
                (user_id,),
            )
            previous = cursor.fetchone()
            previous_online = bool(previous and previous[0])
            cursor.execute(
                """
                SELECT COALESCE(show_online, TRUE)
                FROM deng_link_user_preferences WHERE user_id = %s
                """,
                (user_id,),
            )
            preference = cursor.fetchone()
            is_online = has_websocket and (
                preference is None or bool(preference[0])
            )
            cursor.execute(
                """
                UPDATE users SET is_online = %s, last_seen_at = NOW()
                WHERE id = %s
                """,
                (is_online, user_id),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to update user heartbeat")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update online status",
        ) from exc
    if previous_online != is_online:
        event = {
            "type": "presence",
            "user_id": user_id,
            "is_online": is_online,
        }
        if not is_online:
            event["last_active_at"] = datetime.now(timezone.utc).isoformat()
        await connection_manager.broadcast(event)
    return {"is_online": is_online}


@app.post("/me/offline")
async def mark_current_user_offline(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, bool]:
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE users SET is_online = FALSE, last_seen_at = NOW()
                WHERE id = %s
                """,
                (user_id,),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to mark user offline")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update online status",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "presence",
            "user_id": user_id,
            "is_online": False,
            "last_active_at": datetime.now(timezone.utc).isoformat(),
        }
    )
    return {"is_online": False}


@app.get("/me/history")
def get_user_history(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, list[dict[str, Any]]]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT activity_type, detail, created_at
            FROM deng_link_activity_history WHERE user_id = %s
            ORDER BY created_at DESC LIMIT 100
            """,
            (user_id,),
        )
        history = cursor.fetchall()
    for record in history:
        record["created_at"] = record["created_at"].isoformat()
    return {"history": history}


@app.get("/me/security-alerts")
def get_security_alerts(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, list[dict[str, Any]]]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT alert_type, detail, created_at
            FROM deng_link_security_alerts WHERE user_id = %s
            ORDER BY created_at DESC LIMIT 50
            """,
            (user_id,),
        )
        alerts = cursor.fetchall()
    for alert in alerts:
        alert["created_at"] = alert["created_at"].isoformat()
    return {"alerts": alerts}


@app.post("/me/history", status_code=status.HTTP_201_CREATED)
def record_user_activity(
    payload: ActivityRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, str]:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            INSERT INTO deng_link_activity_history (user_id, activity_type, detail)
            VALUES (%s, %s, %s)
            """,
            (user_id, payload.activity_type, payload.detail.strip()),
        )
    connection.commit()
    return {"status": "recorded"}


@app.get("/me/creator-dashboard")
def get_creator_dashboard(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            "SELECT COUNT(*) AS post_count FROM deng_link_posts WHERE author_id = %s",
            (user_id,),
        )
        post_count = cursor.fetchone()["post_count"]
        cursor.execute(
            """
            SELECT COUNT(DISTINCT viewer_id) AS reach, COUNT(*) AS views
            FROM deng_link_post_views v
            JOIN deng_link_posts p ON p.id = v.post_id
            WHERE p.author_id = %s
            """,
            (user_id,),
        )
        reach_result = cursor.fetchone()
        cursor.execute(
            """
            SELECT COUNT(*) AS followers FROM deng_link_friendships
            WHERE status = 'accepted' AND (requester_id = %s OR addressee_id = %s)
            """,
            (user_id, user_id),
        )
        follower_count = cursor.fetchone()["followers"]
        cursor.execute(
            """
            SELECT u.id, u.full_name, u.profile_photo, f.created_at
            FROM deng_link_friendships f
            JOIN users u ON u.id = CASE
                WHEN f.requester_id = %s THEN f.addressee_id
                ELSE f.requester_id
            END
            WHERE f.status = 'accepted'
              AND (f.requester_id = %s OR f.addressee_id = %s)
            ORDER BY f.created_at DESC, u.full_name
            """,
            (user_id, user_id, user_id),
        )
        followers = cursor.fetchall()
        cursor.execute(
            """
            SELECT DATE_FORMAT(f.created_at, '%%Y-%%m') AS period,
                   COUNT(*) AS count
            FROM deng_link_friendships f
            WHERE f.status = 'accepted'
              AND (f.requester_id = %s OR f.addressee_id = %s)
              AND f.created_at >= DATE_SUB(CURRENT_DATE, INTERVAL 6 MONTH)
            GROUP BY DATE_FORMAT(f.created_at, '%%Y-%%m')
            ORDER BY period
            """,
            (user_id, user_id),
        )
        follower_growth = cursor.fetchall()
        cursor.execute(
            """
            SELECT p.id, p.headline, p.created_at,
                   (SELECT COUNT(*) FROM deng_link_post_views v
                    WHERE v.post_id = p.id) AS views_count,
                   (SELECT COUNT(*) FROM deng_link_post_likes l
                    WHERE l.post_id = p.id) AS likes_count,
                   (SELECT COUNT(*) FROM deng_link_post_comments c
                    WHERE c.post_id = p.id) AS replies_count,
                   (SELECT COUNT(*) FROM deng_link_post_shares s
                    WHERE s.post_id = p.id) AS spreads_count
            FROM deng_link_posts p
            WHERE p.author_id = %s
            ORDER BY p.created_at DESC, p.id DESC
            LIMIT 30
            """,
            (user_id,),
        )
        post_metrics = cursor.fetchall()
        cursor.execute(
            """
            SELECT COUNT(*) AS likes_count
            FROM deng_link_post_likes l
            JOIN deng_link_posts p ON p.id = l.post_id
            WHERE p.author_id = %s
            """,
            (user_id,),
        )
        likes_count = cursor.fetchone()["likes_count"]
        cursor.execute(
            """
            SELECT COUNT(*) AS replies_count
            FROM deng_link_post_comments c
            JOIN deng_link_posts p ON p.id = c.post_id
            WHERE p.author_id = %s
            """,
            (user_id,),
        )
        replies_count = cursor.fetchone()["replies_count"]
        cursor.execute(
            """
            SELECT COUNT(*) AS spreads_count
            FROM deng_link_post_shares s
            JOIN deng_link_posts p ON p.id = s.post_id
            WHERE p.author_id = %s
            """,
            (user_id,),
        )
        spreads_count = cursor.fetchone()["spreads_count"]
    for follower in followers:
        follower["profile_pic"] = follower["profile_photo"]
        follower["created_at"] = follower["created_at"].isoformat()
    for metric in post_metrics:
        metric["created_at"] = metric["created_at"].isoformat()
        for field in ("views_count", "likes_count", "replies_count", "spreads_count"):
            metric[field] = int(metric[field])
    for period in follower_growth:
        period["count"] = int(period["count"])
    return {
        "reach": int(reach_result["reach"]),
        "views": int(reach_result["views"]),
        "post_count": int(post_count),
        "followers": int(follower_count),
        "followers_list": followers,
        "follower_growth": follower_growth,
        "post_metrics": post_metrics,
        "likes": int(likes_count),
        "replies": int(replies_count),
        "spreads": int(spreads_count),
        "engagement": int(likes_count + replies_count + spreads_count),
    }


def validate_upload(
    upload: UploadFile,
    *,
    max_bytes: int = MAX_UPLOAD_BYTES,
) -> tuple[str, bytes]:
    suffix = Path(upload.filename or "").suffix.lower()
    if suffix not in ALLOWED_IMAGE_EXTENSIONS or not (upload.content_type or "").startswith("image/"):
        raise HTTPException(status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE, detail="Unsupported image type")
    content = upload.file.read(max_bytes + 1)
    if len(content) > max_bytes:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail=f"Image exceeds {max_bytes // (1024 * 1024)} MB",
        )
    valid_signature = {
        ".jpg": content.startswith(b"\xff\xd8\xff"),
        ".jpeg": content.startswith(b"\xff\xd8\xff"),
        ".png": content.startswith(b"\x89PNG\r\n\x1a\n"),
        ".gif": content.startswith((b"GIF87a", b"GIF89a")),
        ".webp": content.startswith(b"RIFF") and content[8:12] == b"WEBP",
    }
    if not valid_signature[suffix]:
        raise HTTPException(status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE, detail="Invalid image file")
    return suffix, content


def _s3_client():
    storage = _configured_object_storage()
    if storage is None:
        return None
    try:
        import boto3
    except ImportError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="boto3 is required for configured object storage.",
        ) from exc
    if all(
        os.getenv(name)
        for name in (
            "R2_ACCOUNT_ID",
            "R2_ACCESS_KEY_ID",
            "R2_SECRET_ACCESS_KEY",
            "R2_BUCKET_NAME",
            "R2_PUBLIC_URL",
        )
    ):
        return boto3.client(
            "s3",
            endpoint_url=(
                f"https://{os.environ['R2_ACCOUNT_ID']}.r2.cloudflarestorage.com"
            ),
            aws_access_key_id=os.environ["R2_ACCESS_KEY_ID"],
            aws_secret_access_key=os.environ["R2_SECRET_ACCESS_KEY"],
            region_name="auto",
        )
    return boto3.client("s3", endpoint_url=os.getenv("S3_ENDPOINT") or None)


def _configured_cloudinary_storage() -> dict[str, str] | None:
    names = (
        "CLOUDINARY_CLOUD_NAME",
        "CLOUDINARY_API_KEY",
        "CLOUDINARY_API_SECRET",
    )
    values = {name: os.getenv(name, "").strip() for name in names}
    if not any(values.values()):
        return None
    if not all(values.values()):
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Configure all three Cloudinary environment variables.",
        )
    return values


def _store_cloudinary_upload(
    filename: str,
    file: Any,
    size: int | None = None,
) -> str:
    credentials = _configured_cloudinary_storage()
    if credentials is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Cloudinary storage is not configured.",
        )
    try:
        import cloudinary
        import cloudinary.uploader
        from cloudinary.exceptions import Error as CloudinaryError
    except ImportError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="cloudinary is required for configured media storage.",
        ) from exc

    cloudinary.config(
        cloud_name=credentials["CLOUDINARY_CLOUD_NAME"],
        api_key=credentials["CLOUDINARY_API_KEY"],
        api_secret=credentials["CLOUDINARY_API_SECRET"],
        secure=True,
    )
    options = {
        "public_id": Path(filename).stem,
        "filename": filename,
        "resource_type": "auto",
        "overwrite": True,
    }
    try:
        file.seek(0)
        if size is not None and size > 6_000_000:
            result = cloudinary.uploader.upload_large(
                file,
                chunk_size=6_000_000,
                **options,
            )
        else:
            result = cloudinary.uploader.upload(file, **options)
    except CloudinaryError as exc:
        logger.exception("Cloudinary media upload failed")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail=f"Cloudinary upload failed: {exc}",
        ) from exc

    secure_url = result.get("secure_url") if isinstance(result, dict) else None
    parsed_url = urlsplit(secure_url or "")
    if parsed_url.scheme != "https" or not parsed_url.netloc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Cloudinary did not return a valid HTTPS media URL.",
        )
    return secure_url


def _configured_object_storage() -> tuple[str, str] | None:
    r2_names = (
        "R2_ACCOUNT_ID",
        "R2_ACCESS_KEY_ID",
        "R2_SECRET_ACCESS_KEY",
        "R2_BUCKET_NAME",
        "R2_PUBLIC_URL",
    )
    r2_values = {name: os.getenv(name, "").strip() for name in r2_names}
    if any(r2_values.values()):
        if not all(r2_values.values()):
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Configure all five R2 storage environment variables.",
            )
        public_url = urlsplit(r2_values["R2_PUBLIC_URL"])
        if public_url.scheme != "https" or not public_url.netloc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="R2_PUBLIC_URL must be an HTTPS URL.",
            )
        return r2_values["R2_BUCKET_NAME"], r2_values["R2_PUBLIC_URL"].rstrip("/")

    bucket = os.getenv("S3_BUCKET", "").strip()
    public_url = os.getenv("CDN_BASE_URL", "").strip().rstrip("/")
    if bucket and public_url:
        return bucket, public_url
    return None


def _store_object_storage_file(
    filename: str,
    upload: UploadFile,
    content_type: str,
) -> str:
    storage = _configured_object_storage()
    if storage is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Object storage is not configured.",
        )
    bucket, public_url = storage
    try:
        from botocore.exceptions import BotoCoreError, ClientError
        client = _s3_client()
        if client is None:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Object storage client is unavailable.",
            )
        upload.file.seek(0)
        client.upload_fileobj(
            upload.file,
            bucket,
            filename,
            ExtraArgs={"ContentType": content_type},
        )
    except ImportError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="boto3 is required for configured object storage.",
        ) from exc
    except HTTPException:
        raise
    except (BotoCoreError, ClientError) as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to store media in object storage.",
        ) from exc
    return f"{public_url}/{filename}"


def _store_uploaded_media(
    filename: str,
    content: bytes,
    content_type: str,
) -> str:
    if _configured_cloudinary_storage() is not None:
        return _store_cloudinary_upload(filename, io.BytesIO(content), len(content))
    storage = _configured_object_storage()
    if storage is not None:
        bucket, public_url = storage
        try:
            from botocore.exceptions import BotoCoreError, ClientError

            client = _s3_client()
            if client is None:
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Object storage client is unavailable.",
                )
            client.put_object(
                Bucket=bucket,
                Key=filename,
                Body=content,
                ContentType=content_type,
            )
        except HTTPException:
            raise
        except ImportError as exc:
            if os.getenv("MEDIA_DIR"):
                logger.warning(
                    "Object storage client unavailable; using MEDIA_DIR fallback: %s",
                    exc,
                )
                return _store_local_media(filename, content)
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="boto3 is required for configured object storage.",
            ) from exc
        except (BotoCoreError, ClientError) as exc:
            if os.getenv("MEDIA_DIR"):
                logger.warning(
                    "Object storage upload failed; using MEDIA_DIR fallback: %s",
                    exc,
                )
                return _store_local_media(filename, content)
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to store media in object storage",
            ) from exc
        return f"{public_url}/{filename}"

    try:
        connection = connect_to_mysql()
    except pymysql.MySQLError:
        return _store_local_media(filename, content)
    media_id = uuid4().hex
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_media (media_id, content_type, content)
                VALUES (%s, %s, %s)
                """,
                (media_id, content_type, content),
            )
        connection.commit()
        return f"/media/{media_id}"
    except pymysql.MySQLError:
        connection.rollback()
        return _store_local_media(filename, content)
    finally:
        connection.close()


def _store_uploaded_file_stream(
    filename: str,
    upload: UploadFile,
    content_type: str,
    size: int,
) -> str:
    global UPLOAD_DIR
    if _configured_cloudinary_storage() is not None:
        return _store_cloudinary_upload(filename, upload.file, size)
    if _configured_object_storage() is not None:
        try:
            return _store_object_storage_file(filename, upload, content_type)
        except HTTPException:
            if not os.getenv("MEDIA_DIR"):
                raise
            logger.exception("Object storage upload failed; using MEDIA_DIR fallback.")
            upload.file.seek(0)

    try:
        UPLOAD_DIR = _writable_upload_directory()
        media_path = (UPLOAD_DIR / filename).resolve()
        if media_path.parent != UPLOAD_DIR.resolve():
            raise OSError("Invalid media filename")
        upload.file.seek(0)
        with media_path.open("wb") as destination:
            shutil.copyfileobj(upload.file, destination, length=1024 * 1024)
        if media_path.stat().st_size != size:
            media_path.unlink(missing_ok=True)
            raise OSError("Uploaded attachment was not fully saved")
    except OSError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to store media in a writable local directory",
        ) from exc
    return f"/uploads/{filename}"


def _store_local_media(filename: str, content: bytes) -> str:
    global UPLOAD_DIR
    try:
        UPLOAD_DIR = _writable_upload_directory()
        media_path = (UPLOAD_DIR / filename).resolve()
        if media_path.parent != UPLOAD_DIR.resolve():
            raise OSError("Invalid media filename")
        media_path.write_bytes(content)
    except OSError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to store media in a writable local directory",
        ) from exc
    return f"/uploads/{filename}"


def _store_post_media_upload(upload: UploadFile, user_id: int) -> tuple[str, str]:
    suffix = Path(upload.filename or "").suffix.lower()
    content_type = upload.content_type or ""
    if suffix in ALLOWED_IMAGE_EXTENSIONS:
        media_type, suffix, content = _validate_post_media(upload)
        filename = f"post_{user_id}_{uuid4().hex}{suffix}"
        media_url = _store_uploaded_media(
            filename,
            content,
            content_type or f"image/{suffix.lstrip('.')}",
        )
        return media_type, media_url
    if suffix not in ALLOWED_VIDEO_EXTENSIONS or not content_type.startswith("video/"):
        raise HTTPException(
            status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            detail="Use a supported image or video file",
        )
    try:
        upload.file.seek(0, os.SEEK_END)
        size = upload.file.tell()
        upload.file.seek(0)
    except (OSError, AttributeError) as exc:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Unable to read the uploaded video",
        ) from exc
    if size > MAX_POST_MEDIA_BYTES:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Video exceeds 150 MB",
        )
    if size == 0:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Uploaded media cannot be empty",
        )

    global UPLOAD_DIR
    filename = f"post_{user_id}_{uuid4().hex}{suffix}"
    if _configured_cloudinary_storage() is not None:
        return "video", _store_cloudinary_upload(filename, upload.file, size)
    if _configured_object_storage() is not None:
        try:
            return "video", _store_object_storage_file(
                filename,
                upload,
                content_type,
            )
        except HTTPException:
            if not os.getenv("MEDIA_DIR"):
                raise
            logger.exception("Object storage upload failed; using MEDIA_DIR fallback.")
            upload.file.seek(0)
    try:
        UPLOAD_DIR = _writable_upload_directory()
        media_path = (UPLOAD_DIR / filename).resolve()
        if media_path.parent != UPLOAD_DIR.resolve():
            raise OSError("Invalid media filename")
        with media_path.open("wb") as destination:
            shutil.copyfileobj(upload.file, destination, length=1024 * 1024)
        if media_path.stat().st_size != size:
            media_path.unlink(missing_ok=True)
            raise OSError("Uploaded video was not fully saved")
    except OSError as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to store media in a writable local directory",
        ) from exc
    return "video", f"/uploads/{filename}"


def _name_change_days_remaining(
    last_changed: datetime | str | None,
    now: datetime | None = None,
) -> int | None:
    if last_changed is None:
        return None
    if isinstance(last_changed, str):
        last_changed = datetime.fromisoformat(last_changed)
    current_time = now or datetime.now(last_changed.tzinfo)
    remaining = last_changed + timedelta(days=30) - current_time
    if remaining.total_seconds() <= 0:
        return None
    return max(
        1,
        remaining.days + int(bool(remaining.seconds or remaining.microseconds)),
    )


@app.put("/me")
async def update_me(
    full_name: str | None = Form(default=None, max_length=255),
    phone_or_email: str | None = Form(default=None, max_length=255),
    phone: str | None = Form(default=None, max_length=255),
    email: str | None = Form(default=None, max_length=255),
    residence: str | None = Form(default=None, max_length=255),
    education: str | None = Form(default=None, max_length=255),
    workplace: str | None = Form(default=None, max_length=255),
    dob: str | None = Form(default=None),
    current_password: str | None = Form(default=None, max_length=128),
    password: str | None = Form(default=None, min_length=8, max_length=128),
    post_visibility: Literal["public", "friends"] | None = Form(default=None),
    phone_privacy: Literal["only_me", "friends", "public"] | None = Form(
        default=None
    ),
    email_privacy: Literal["only_me", "friends", "public"] | None = Form(
        default=None
    ),
    show_online: bool | None = Form(default=None),
    dark_mode: bool | None = Form(default=None),
    bio: str | None = Form(default=None, max_length=500),
    profile_photo: UploadFile | None = File(default=None),
    cover_photo: UploadFile | None = File(default=None),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    updates: dict[str, Any] = {}
    if phone_privacy is not None:
        updates["phone_privacy"] = phone_privacy
    if email_privacy is not None:
        updates["email_privacy"] = email_privacy
    requested_full_name: str | None = None
    requested_dob: date | None = None
    if full_name is not None:
        if not full_name.strip():
            raise HTTPException(status_code=status.HTTP_422_UNPROCESSABLE_ENTITY, detail="full_name cannot be empty")
        requested_full_name = full_name.strip()
    if phone_or_email is not None:
        if not phone_or_email.strip():
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="phone_or_email cannot be empty",
            )
        identifier = phone_or_email.strip()
        updates["phone_or_email"] = identifier
        if "@" in identifier and email is None:
            updates["email"] = identifier.lower()
        elif "@" not in identifier and phone is None:
            updates["phone"] = identifier
    if email is not None:
        if not email.strip():
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="email cannot be empty",
            )
        updates["email"] = email.strip().lower()
        updates["phone_or_email"] = updates.get("phone_or_email", email.strip().lower())
    if phone is not None:
        if not phone.strip():
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="phone cannot be empty",
            )
        updates["phone"] = phone.strip()
        if email is None:
            updates["phone_or_email"] = updates.get(
                "phone_or_email",
                phone.strip(),
            )
    for field, value in (
        ("residence", residence),
        ("education", education),
        ("workplace", workplace),
    ):
        if value is not None:
            updates[field] = value.strip() or None
    if dob is not None:
        try:
            requested_dob = date.fromisoformat(dob) if dob else None
        except ValueError as exc:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="dob must use YYYY-MM-DD format",
            ) from exc
    name_changed = False
    if requested_full_name is not None or dob is not None:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT full_name, last_name_changed_at, dob
                FROM users WHERE id = %s FOR UPDATE
                """,
                (user_id,),
            )
            current_account = cursor.fetchone()
        if current_account is None:
            raise HTTPException(
                status_code=status.HTTP_404_NOT_FOUND,
                detail="User not found",
            )
        if (
            requested_full_name is not None
            and requested_full_name != current_account["full_name"]
        ):
            days_remaining = _name_change_days_remaining(
                current_account["last_name_changed_at"]
            )
            if days_remaining is not None:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail=(
                        "You can change your name again in "
                        f"{days_remaining} day(s)."
                    ),
                )
            updates["full_name"] = requested_full_name
            name_changed = True
        if dob is not None:
            current_dob = current_account["dob"]
            if isinstance(current_dob, str):
                current_dob = date.fromisoformat(current_dob)
            if requested_dob != current_dob:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail=(
                        "Birthday changes require approval. Submit a birthday "
                        "change request."
                    ),
                )
    if password:
        if not current_password:
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Current password is required to change your password",
            )
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                "SELECT password_hash FROM users WHERE id = %s",
                (user_id,),
            )
            account = cursor.fetchone()
        if account is None or not password_context.verify(
            current_password,
            account["password_hash"],
        ):
            raise HTTPException(
                status_code=status.HTTP_400_BAD_REQUEST,
                detail="Current password is incorrect",
            )
        updates["password_hash"] = password_context.hash(password)

    preference_updates: dict[str, Any] = {}
    if post_visibility is not None:
        preference_updates["post_visibility"] = post_visibility
    if show_online is not None:
        preference_updates["show_online"] = show_online
    if dark_mode is not None:
        preference_updates["dark_mode"] = dark_mode
    if bio is not None:
        preference_updates["bio"] = bio.strip() or None

    new_media_urls: list[str] = []
    try:
        for field, upload in (("profile_photo", profile_photo), ("cover_photo", cover_photo)):
            if upload is not None:
                suffix, content = validate_upload(
                    upload,
                    max_bytes=MAX_PROFILE_IMAGE_UPLOAD_BYTES,
                )
                filename = f"{user_id}_{field}_{uuid4().hex}{suffix}"
                media_url = _store_uploaded_media(
                    filename,
                    content,
                    "image/jpeg" if suffix in {".jpg", ".jpeg"} else f"image/{suffix[1:]}",
                )
                updates[field] = media_url
                new_media_urls.append(media_url)
    except HTTPException:
        for media_url in new_media_urls:
            _delete_uploaded_media(media_url)
        raise

    if updates or preference_updates:
        assignments = ", ".join(f"`{field}` = %s" for field in updates)
        if name_changed:
            assignments += ", `last_name_changed_at` = NOW()"
        try:
            with connection.cursor() as cursor:
                if updates:
                    cursor.execute(
                        f"UPDATE users SET {assignments} WHERE id = %s",
                        (*updates.values(), user_id),
                    )
                if preference_updates:
                    fields = ", ".join(f"`{field}`" for field in preference_updates)
                    placeholders = ", ".join(["%s"] * len(preference_updates))
                    on_duplicate = ", ".join(
                        f"`{field}` = VALUES(`{field}`)"
                        for field in preference_updates
                    )
                    cursor.execute(
                        f"""
                        INSERT INTO deng_link_user_preferences
                            (user_id, {fields})
                        VALUES (%s, {placeholders})
                        ON DUPLICATE KEY UPDATE {on_duplicate}
                        """,
                        (user_id, *preference_updates.values()),
                    )
                if show_online is not None:
                    cursor.execute(
                        """
                        INSERT INTO deng_link_user_settings
                            (user_id, setting_key, setting_value)
                        VALUES (%s, 'active_status', %s)
                        ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
                        """,
                        (user_id, json.dumps(show_online)),
                    )
                cursor.execute(
                    """
                    INSERT INTO deng_link_activity_history
                        (user_id, activity_type, detail)
                    VALUES (%s, 'settings', 'Updated account information')
                    """,
                    (user_id,),
                )
            connection.commit()
        except pymysql.err.IntegrityError as exc:
            connection.rollback()
            for media_url in new_media_urls:
                _delete_uploaded_media(media_url)
            raise HTTPException(
                status_code=status.HTTP_409_CONFLICT,
                detail="An account with that phone or email already exists",
            ) from exc
        except pymysql.MySQLError as exc:
            connection.rollback()
            for media_url in new_media_urls:
                _delete_uploaded_media(media_url)
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Database operation failed",
            ) from exc

    if show_online is not None:
        is_connected = await connection_manager.has_connections(user_id)
        online = set_online_status(user_id, is_connected and show_online)
        await connection_manager.broadcast(
            {"type": "presence", "user_id": user_id, "is_online": online}
        )

    user = get_user_by_id(connection, user_id)
    if user is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    return profile_response(user)


@app.post("/me/photos")
@app.post("/me/avatar")
async def upload_profile_photos(
    profile_photo: UploadFile | None = File(default=None),
    cover_photo: UploadFile | None = File(default=None),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if profile_photo is None and cover_photo is None:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Select a profile photo or cover photo to upload",
        )
    if get_user_by_id(connection, user_id) is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")

    uploads: dict[str, tuple[str, bytes]] = {}
    for field, upload in (
        ("profile_photo", profile_photo),
        ("cover_photo", cover_photo),
    ):
        if upload is not None:
            uploads[field] = validate_upload(
                upload,
                max_bytes=MAX_PROFILE_IMAGE_UPLOAD_BYTES,
            )

    updates: dict[str, str] = {}
    saved_media_urls: list[str] = []
    try:
        for field, (suffix, content) in uploads.items():
            filename = f"{user_id}_{field}_{uuid4().hex}{suffix}"
            media_url = _store_uploaded_media(
                filename,
                content,
                "image/jpeg" if suffix in {".jpg", ".jpeg"} else f"image/{suffix[1:]}",
            )
            updates[field] = media_url
            saved_media_urls.append(media_url)

        assignments = ", ".join(f"`{field}` = %s" for field in updates)
        with connection.cursor() as cursor:
            cursor.execute(
                f"UPDATE users SET {assignments} WHERE id = %s",
                (*updates.values(), user_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        for media_url in saved_media_urls:
            _delete_uploaded_media(media_url)
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        for media_url in saved_media_urls:
            _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save profile photos",
        ) from exc
    except OSError as exc:
        connection.rollback()
        for media_url in saved_media_urls:
            _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Unable to store uploaded photo",
        ) from exc

    user = get_user_by_id(connection, user_id)
    if user is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    return profile_response(user)


class ConnectionManager:
    def __init__(self) -> None:
        self.active: dict[int, set[WebSocket]] = {}
        self.live_viewers: dict[int, set[int]] = {}
        self.lock = asyncio.Lock()

    async def connect(self, user_id: int, websocket: WebSocket) -> None:
        await websocket.accept()
        async with self.lock:
            self.active.setdefault(user_id, set()).add(websocket)

    async def disconnect(self, user_id: int, websocket: WebSocket) -> bool:
        async with self.lock:
            sockets = self.active.get(user_id)
            if sockets is not None:
                sockets.discard(websocket)
                if not sockets:
                    self.active.pop(user_id, None)
            return user_id not in self.active

    async def has_connections(self, user_id: int) -> bool:
        async with self.lock:
            return bool(self.active.get(user_id))

    async def client_count(self) -> int:
        async with self.lock:
            return sum(len(sockets) for sockets in self.active.values())

    async def join_live(self, broadcast_id: int, user_id: int) -> int:
        async with self.lock:
            viewers = self.live_viewers.setdefault(broadcast_id, set())
            viewers.add(user_id)
            return len(viewers)

    async def leave_live(self, broadcast_id: int, user_id: int) -> int:
        async with self.lock:
            viewers = self.live_viewers.get(broadcast_id)
            if viewers is not None:
                viewers.discard(user_id)
                if not viewers:
                    self.live_viewers.pop(broadcast_id, None)
            return len(viewers or ())

    async def clear_live_viewers(self, broadcast_id: int) -> int:
        async with self.lock:
            return len(self.live_viewers.pop(broadcast_id, set()))

    async def remove_live_viewers(self, user_id: int) -> dict[int, int]:
        async with self.lock:
            counts: dict[int, int] = {}
            for broadcast_id, viewers in list(self.live_viewers.items()):
                if user_id in viewers:
                    viewers.discard(user_id)
                    counts[broadcast_id] = len(viewers)
                    if not viewers:
                        self.live_viewers.pop(broadcast_id, None)
            return counts

    async def viewer_count(self, broadcast_id: int) -> int:
        async with self.lock:
            return len(self.live_viewers.get(broadcast_id, set()))

    async def live_viewer_ids(self, broadcast_id: int) -> set[int]:
        async with self.lock:
            return set(self.live_viewers.get(broadcast_id, set()))

    async def broadcast(
        self,
        event: dict[str, Any],
        recipient_id: int | set[int] | None = None,
    ) -> bool:
        async with self.lock:
            if recipient_id is None:
                sockets = [socket for group in self.active.values() for socket in group]
            elif isinstance(recipient_id, set):
                sockets = [
                    socket
                    for target_id in recipient_id
                    for socket in self.active.get(target_id, set())
                ]
            else:
                sockets = list(self.active.get(recipient_id, set()))
        delivered = False
        for socket in sockets:
            try:
                await socket.send_json(event)
                delivered = True
            except (OSError, RuntimeError, WebSocketDisconnect):
                continue
        return delivered


connection_manager = ConnectionManager()


class CommentRequest(BaseModel):
    content: str = Field(min_length=1, max_length=2000)
    parent_comment_id: int | None = Field(default=None, gt=0)


class CommentReactionRequest(BaseModel):
    reaction: Literal["cheer", "love", "support"]


class ReactionRequest(BaseModel):
    reaction: Literal["like", "love", "haha", "wow", "sad", "fire"]


SUPPORTED_LANGUAGES = {
    "English",
    "Juba Arabic (عربي جوبا)",
    "Arabic (العربية)",
    "Dinka (Thuɔŋjäŋ / Thong Muonyjang)",
    "Nuer (Thok Naath)",
    "Bari (Kutuk na Bari)",
    "Zande (Pazande)",
    "Shilluk (Dhøg Cøllø)",
    "Lotuko (Otuho)",
    "Toposa",
    "Murle",
    "Madi",
    "Acholi",
    "Kiswahili",
    "French (Français)",
    "Spanish (Español)",
    "Portuguese (Português)",
    "Chinese (中文)",
    "Hindi (हिन्दी)",
    "German (Deutsch)",
    "Turkish (Türkçe)",
    "Amharic (አማርኛ)",
    "Italiano (Italian)",
    "日本語 (Japanese)",
    "한국어 (Korean)",
    "Русский (Russian)",
}


class SupportRequest(BaseModel):
    contact: str | None = Field(default=None, max_length=255)
    subject: str = Field(min_length=3, max_length=200)
    message: str = Field(min_length=10, max_length=5000)


class PostAudienceRequest(BaseModel):
    audience: Literal["public", "connections", "only_me"]


class PostPinnedRequest(BaseModel):
    pinned: bool


class LiveBroadcastRequest(BaseModel):
    title: str = Field(default="Deng Link Live", min_length=1, max_length=255)


def _feed_records(
    connection: pymysql.Connection,
    user_id: int,
    *,
    post_id: int | None = None,
    post_type: str | None = None,
    author_id: int | None = None,
    saved_by_user_id: int | None = None,
    clips_only: bool = False,
    exclude_unfollowed: bool = False,
    limit: int = 50,
) -> list[dict[str, Any]]:
    query = """
        SELECT p.id, p.author_id, p.headline, u.full_name AS author_name,
               u.profile_photo AS author_profile_photo,
               u.profile_photo AS avatar_url,
               u.profile_photo AS profile_pic,
               u.is_online AS author_is_online,
               (u.is_verified AND (u.verification_expires_at IS NULL
                                   OR u.verification_expires_at > NOW()))
                   AS author_is_verified,
               p.content, p.media_url,
               p.media_type, p.mood, p.post_type, p.audience, p.is_pinned,
               p.created_at,
               p.edited_at,
               (SELECT COUNT(*) FROM deng_link_post_views v
                WHERE v.post_id = p.id) AS views_count,
               p.created_at >= NOW() - INTERVAL 30 MINUTE AS can_edit,
               (SELECT COUNT(*) FROM deng_link_post_likes l WHERE l.post_id = p.id) AS likes_count,
               (SELECT COUNT(*) FROM deng_link_post_comments c WHERE c.post_id = p.id) AS comments_count,
               EXISTS(
                   SELECT 1 FROM deng_link_post_likes mine
                   WHERE mine.post_id = p.id AND mine.user_id = %s
               ) AS liked_by_me,
               EXISTS(
                   SELECT 1 FROM deng_link_saved_posts saved
                   WHERE saved.post_id = p.id AND saved.user_id = %s
               ) AS saved_by_me
        FROM deng_link_posts p
        JOIN users u ON u.id = p.author_id
        LEFT JOIN deng_link_user_preferences pref ON pref.user_id = p.author_id
        WHERE 1 = 1
          AND (p.post_type <> 'story'
               OR p.created_at >= NOW() - INTERVAL 24 HOUR)
          AND NOT EXISTS (
              SELECT 1 FROM deng_link_user_settings hidden
              WHERE hidden.user_id = %s
                AND hidden.setting_key = 'hidden_post_ids'
                AND JSON_CONTAINS(hidden.setting_value, CAST(p.id AS CHAR))
          )
          AND NOT EXISTS (
              SELECT 1 FROM deng_link_user_blocks blocked
              WHERE (blocked.blocker_id = %s AND blocked.blocked_id = p.author_id)
                 OR (blocked.blocker_id = p.author_id AND blocked.blocked_id = %s)
          )
          AND (
              p.author_id = %s
              OR (
                  p.audience = 'public'
                  AND NOT EXISTS (
                      SELECT 1 FROM deng_link_user_settings locked
                      WHERE locked.user_id = p.author_id
                        AND locked.setting_key = 'profile_locked'
                        AND locked.setting_value = 'true'
                  )
                  AND CASE p.post_type
                      WHEN 'story' THEN COALESCE((
                          SELECT audience.setting_value
                          FROM deng_link_user_settings audience
                          WHERE audience.user_id = p.author_id
                            AND audience.setting_key = 'stories_audience'
                      ), 'true')
                      WHEN 'reel' THEN COALESCE((
                          SELECT audience.setting_value
                          FROM deng_link_user_settings audience
                          WHERE audience.user_id = p.author_id
                            AND audience.setting_key = 'reels_audience'
                      ), 'true')
                      ELSE COALESCE((
                          SELECT audience.setting_value
                          FROM deng_link_user_settings audience
                          WHERE audience.user_id = p.author_id
                            AND audience.setting_key = 'posts_audience'
                      ), 'true')
                  END = 'true'
              )
              OR (
                  p.audience IS NULL
                  AND COALESCE(pref.post_visibility, 'public') = 'public'
                  AND NOT EXISTS (
                      SELECT 1 FROM deng_link_user_settings locked
                      WHERE locked.user_id = p.author_id
                        AND locked.setting_key = 'profile_locked'
                        AND locked.setting_value = 'true'
                    )
                  AND CASE p.post_type
                      WHEN 'story' THEN COALESCE((
                          SELECT audience.setting_value
                          FROM deng_link_user_settings audience
                          WHERE audience.user_id = p.author_id
                            AND audience.setting_key = 'stories_audience'
                      ), 'true')
                      WHEN 'reel' THEN COALESCE((
                          SELECT audience.setting_value
                          FROM deng_link_user_settings audience
                          WHERE audience.user_id = p.author_id
                            AND audience.setting_key = 'reels_audience'
                      ), 'true')
                      ELSE COALESCE((
                          SELECT audience.setting_value
                          FROM deng_link_user_settings audience
                          WHERE audience.user_id = p.author_id
                            AND audience.setting_key = 'posts_audience'
                      ), 'true')
                  END = 'true'
              )
              OR (
                  p.audience IS NULL OR p.audience IN ('public', 'connections')
              ) AND (
                  EXISTS (
                      SELECT 1 FROM deng_link_friendships f
                      WHERE f.status = 'accepted'
                        AND (
                            (f.requester_id = %s AND f.addressee_id = p.author_id)
                            OR (f.addressee_id = %s AND f.requester_id = p.author_id)
                        )
                  )
                  OR EXISTS (
                      SELECT 1 FROM deng_link_post_tags tags
                      WHERE tags.post_id = p.id AND tags.tagged_user_id = %s
                  )
              )
          )
    """
    parameters: list[Any] = [
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
    ]
    if exclude_unfollowed:
        query += """
            AND NOT EXISTS (
                SELECT 1 FROM deng_link_user_unfollows unfollowed
                WHERE unfollowed.user_id = %s
                  AND unfollowed.target_user_id = p.author_id
            )
        """
        parameters.append(user_id)
    if post_id is not None:
        query += " AND p.id = %s"
        parameters.append(post_id)
    if post_type is not None:
        query += " AND p.post_type = %s"
        parameters.append(post_type)
    if clips_only:
        query += " AND (p.post_type = 'reel' OR p.media_type = 'video')"
    if author_id is not None:
        query += " AND p.author_id = %s"
        parameters.append(author_id)
    if saved_by_user_id is not None:
        query += """
            AND EXISTS (
                SELECT 1 FROM deng_link_saved_posts saved
                WHERE saved.post_id = p.id AND saved.user_id = %s
            )
        """
        parameters.append(saved_by_user_id)
    order_by = (
        "p.is_pinned DESC, p.created_at DESC, p.id DESC"
        if author_id is not None
        else "p.created_at DESC, p.id DESC"
    )
    query += f" ORDER BY {order_by} LIMIT %s"
    parameters.append(limit)

    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(query, parameters)
        records = cursor.fetchall()
    for record in records:
        record["created_at"] = record["created_at"].isoformat()
        record["views_count"] = int(record["views_count"])
        record["edited"] = record["edited_at"] is not None
        if record["edited_at"] is not None:
            record["edited_at"] = record["edited_at"].isoformat()
        record["author_is_online"] = bool(record["author_is_online"])
        record["author_is_verified"] = bool(record["author_is_verified"])
        record["likes_count"] = int(record["likes_count"])
        record["comments_count"] = int(record["comments_count"])
        record["liked_by_me"] = bool(record["liked_by_me"])
        record["saved_by_me"] = bool(record["saved_by_me"])
        record["can_edit"] = bool(record["can_edit"])
        record["is_pinned"] = bool(record["is_pinned"])
        record["reactions"] = {}
        record["my_reaction"] = None
        record["tagged_people"] = []
    if records:
        post_ids = [record["id"] for record in records]
        by_id = {record["id"]: record for record in records}
        placeholders = ", ".join(["%s"] * len(post_ids))
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                f"""
                SELECT post_id, reaction, COUNT(*) AS reaction_count
                FROM deng_link_post_likes
                WHERE post_id IN ({placeholders})
                GROUP BY post_id, reaction
                """,
                post_ids,
            )
            for item in cursor.fetchall():
                record = by_id[item["post_id"]]
                record["reactions"][item["reaction"]] = int(item["reaction_count"])
            cursor.execute(
                f"""
                SELECT post_id, reaction FROM deng_link_post_likes
                WHERE user_id = %s AND post_id IN ({placeholders})
                """,
                [user_id, *post_ids],
            )
            for item in cursor.fetchall():
                by_id[item["post_id"]]["my_reaction"] = item["reaction"]
            cursor.execute(
                f"""
                SELECT t.post_id, u.id, u.full_name, u.profile_photo
                FROM deng_link_post_tags t
                JOIN users u ON u.id = t.tagged_user_id
                WHERE t.post_id IN ({placeholders})
                ORDER BY u.full_name
                """,
                post_ids,
            )
            for person in cursor.fetchall():
                by_id[person["post_id"]]["tagged_people"].append(
                    {
                        "id": person["id"],
                        "full_name": person["full_name"],
                        "profile_photo": person["profile_photo"],
                    }
                )
    return records


def _parse_tagged_user_ids(raw: str | None) -> list[int] | None:
    if raw is None:
        return None
    try:
        parsed = json.loads(raw)
    except json.JSONDecodeError as exc:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Tagged people must be a JSON array of user IDs",
        ) from exc
    if (
        not isinstance(parsed, list)
        or len(parsed) > 20
        or any(type(user_id) is not int or user_id < 1 for user_id in parsed)
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Choose up to 20 valid people to tag",
        )
    return list(dict.fromkeys(parsed))


def _sync_post_tags(
    connection: pymysql.Connection,
    post_id: int,
    author_id: int,
    tagged_user_ids: list[int],
) -> list[int]:
    tagged_user_ids = [person_id for person_id in tagged_user_ids if person_id != author_id]
    if tagged_user_ids:
        placeholders = ", ".join(["%s"] * len(tagged_user_ids))
        with connection.cursor() as cursor:
            cursor.execute(
                f"""
                SELECT CASE
                    WHEN requester_id = %s THEN addressee_id
                    ELSE requester_id
                END AS friend_id
                FROM deng_link_friendships
                WHERE status = 'accepted'
                  AND (requester_id = %s OR addressee_id = %s)
                  AND CASE
                      WHEN requester_id = %s THEN addressee_id
                      ELSE requester_id
                  END IN ({placeholders})
                """,
                [
                    author_id,
                    author_id,
                    author_id,
                    author_id,
                    *tagged_user_ids,
                ],
            )
            accepted = {record[0] for record in cursor.fetchall()}
        if accepted != set(tagged_user_ids):
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="You can tag accepted connections only",
            )
    with connection.cursor() as cursor:
        cursor.execute(
            "SELECT tagged_user_id FROM deng_link_post_tags WHERE post_id = %s",
            (post_id,),
        )
        previous_ids = {record[0] for record in cursor.fetchall()}
        cursor.execute("DELETE FROM deng_link_post_tags WHERE post_id = %s", (post_id,))
        if tagged_user_ids:
            cursor.executemany(
                """
                INSERT INTO deng_link_post_tags (post_id, tagged_user_id)
                VALUES (%s, %s)
                """,
                [(post_id, tagged_id) for tagged_id in tagged_user_ids],
            )
    return [tagged_id for tagged_id in tagged_user_ids if tagged_id not in previous_ids]


def _cloudinary_asset_details(
    media_url: str,
    cloud_name: str,
) -> tuple[str, str] | None:
    parsed_url = urlsplit(media_url)
    if (
        parsed_url.scheme != "https"
        or parsed_url.netloc.lower() != "res.cloudinary.com"
    ):
        return None
    parts = [unquote(part) for part in parsed_url.path.split("/") if part]
    if len(parts) < 5 or parts[0] != cloud_name:
        return None
    try:
        upload_index = parts.index("upload")
    except ValueError:
        return None
    if upload_index < 2:
        return None
    resource_type = parts[upload_index - 1]
    if resource_type not in {"image", "video", "raw"}:
        return None
    public_id_parts = parts[upload_index + 1 :]
    if public_id_parts and re.fullmatch(r"v\d+", public_id_parts[0]):
        public_id_parts = public_id_parts[1:]
    public_id = "/".join(public_id_parts)
    if not public_id:
        return None
    suffix = Path(public_id).suffix
    if suffix:
        public_id = public_id[: -len(suffix)]
    return public_id, resource_type


def _delete_uploaded_media(media_url: str | None) -> None:
    if not media_url:
        return
    if media_url.startswith("/media/"):
        media_id = media_url.removeprefix("/media/")
        if not re.fullmatch(r"[0-9a-f]{32}", media_id):
            return
        try:
            connection = connect_to_mysql()
        except pymysql.MySQLError as exc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to remove media from persistent storage",
            ) from exc
        try:
            with connection.cursor() as cursor:
                cursor.execute(
                    "DELETE FROM deng_link_media WHERE media_id = %s",
                    (media_id,),
                )
            connection.commit()
        except pymysql.MySQLError as exc:
            connection.rollback()
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to remove media from persistent storage",
            ) from exc
        finally:
            connection.close()
        return
    cloudinary_storage = _configured_cloudinary_storage()
    if cloudinary_storage is not None:
        asset = _cloudinary_asset_details(
            media_url,
            cloudinary_storage["CLOUDINARY_CLOUD_NAME"],
        )
        if asset is not None:
            public_id, resource_type = asset
            try:
                import cloudinary
                import cloudinary.uploader
                from cloudinary.exceptions import Error as CloudinaryError
            except ImportError as exc:
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="cloudinary is required for configured media storage.",
                ) from exc
            cloudinary.config(
                cloud_name=cloudinary_storage["CLOUDINARY_CLOUD_NAME"],
                api_key=cloudinary_storage["CLOUDINARY_API_KEY"],
                api_secret=cloudinary_storage["CLOUDINARY_API_SECRET"],
                secure=True,
            )
            try:
                cloudinary.uploader.destroy(
                    public_id,
                    resource_type=resource_type,
                    invalidate=True,
                )
            except CloudinaryError as exc:
                logger.exception("Cloudinary media deletion failed")
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Unable to remove media from Cloudinary.",
                ) from exc
            return
    storage = _configured_object_storage()
    public_base = storage[1] if storage is not None else ""
    is_local_media = media_url.startswith("/uploads/")
    if is_local_media:
        filename = Path(media_url).name
    elif public_base and media_url.startswith(f"{public_base}/"):
        filename = Path(unquote(urlsplit(media_url).path)).name
    else:
        return
    if not filename:
        return
    if not is_local_media and storage is not None:
        try:
            from botocore.exceptions import BotoCoreError, ClientError
        except ImportError as exc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="boto3 is required for configured object storage.",
            ) from exc
        client = _s3_client()
        try:
            client.delete_object(Bucket=storage[0], Key=filename)
        except (BotoCoreError, ClientError) as exc:
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to remove media from object storage",
            ) from exc
    if is_local_media:
        upload_root = UPLOAD_DIR.resolve()
        media_path = (upload_root / filename).resolve()
        if media_path.parent == upload_root:
            media_path.unlink(missing_ok=True)


def _expire_stories(connection: pymysql.Connection) -> None:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, media_url FROM deng_link_posts
            WHERE post_type = 'story'
              AND created_at < NOW() - INTERVAL 24 HOUR
            """
        )
        expired = cursor.fetchall()
        if not expired:
            return
        story_ids = [record["id"] for record in expired]
        placeholders = ", ".join(["%s"] * len(story_ids))
        cursor.execute(
            f"DELETE FROM deng_link_post_comments WHERE post_id IN ({placeholders})",
            story_ids,
        )
        cursor.execute(
            f"DELETE FROM deng_link_post_likes WHERE post_id IN ({placeholders})",
            story_ids,
        )
        cursor.execute(
            f"DELETE FROM deng_link_post_tags WHERE post_id IN ({placeholders})",
            story_ids,
        )
        cursor.execute(
            f"DELETE FROM deng_link_saved_posts WHERE post_id IN ({placeholders})",
            story_ids,
        )
        cursor.execute(
            f"DELETE FROM deng_link_posts WHERE id IN ({placeholders})",
            story_ids,
        )
    connection.commit()
    for record in expired:
        _delete_uploaded_media(record["media_url"])


def _post_audience(
    connection: pymysql.Connection,
    post_id: int,
) -> set[int] | None:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT p.author_id, p.audience,
                   COALESCE(pref.post_visibility, 'public') AS post_visibility,
                   EXISTS(
                       SELECT 1 FROM deng_link_user_settings locked
                       WHERE locked.user_id = p.author_id
                         AND locked.setting_key = 'profile_locked'
                         AND locked.setting_value = 'true'
                   ) AS profile_locked,
                   CASE p.post_type
                       WHEN 'story' THEN COALESCE((
                           SELECT audience.setting_value
                           FROM deng_link_user_settings audience
                           WHERE audience.user_id = p.author_id
                             AND audience.setting_key = 'stories_audience'
                       ), 'true')
                       WHEN 'reel' THEN COALESCE((
                           SELECT audience.setting_value
                           FROM deng_link_user_settings audience
                           WHERE audience.user_id = p.author_id
                             AND audience.setting_key = 'reels_audience'
                       ), 'true')
                       ELSE COALESCE((
                           SELECT audience.setting_value
                           FROM deng_link_user_settings audience
                           WHERE audience.user_id = p.author_id
                             AND audience.setting_key = 'posts_audience'
                       ), 'true')
                   END = 'true' AS public_enabled
            FROM deng_link_posts p
            LEFT JOIN deng_link_user_preferences pref
              ON pref.user_id = p.author_id
            WHERE p.id = %s
            """,
            (post_id,),
        )
        post = cursor.fetchone()
        if post is None:
            return set()
        if post["audience"] == "only_me":
            return {post["author_id"]}
        audience_is_public = post["audience"] == "public" or (
            post["audience"] is None and post["post_visibility"] == "public"
        )
        if (
            audience_is_public
            and not bool(post["profile_locked"])
            and bool(post["public_enabled"])
        ):
            return None
        cursor.execute(
            """
            SELECT CASE
                WHEN f.requester_id = %s THEN f.addressee_id
                ELSE f.requester_id
            END AS friend_id
            FROM deng_link_friendships f
            WHERE f.status = 'accepted'
              AND (f.requester_id = %s OR f.addressee_id = %s)
            """,
            (post["author_id"], post["author_id"], post["author_id"]),
        )
        recipients = {record["friend_id"] for record in cursor.fetchall()}
        cursor.execute(
            "SELECT tagged_user_id FROM deng_link_post_tags WHERE post_id = %s",
            (post_id,),
        )
        recipients.update(record[0] for record in cursor.fetchall())
    recipients.add(post["author_id"])
    return recipients


def _comment_record(
    connection: pymysql.Connection,
    comment_id: int,
) -> dict[str, Any] | None:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT c.id, c.post_id, c.author_id AS user_id,
                   c.parent_id AS parent_comment_id, c.media_url,
                   u.full_name AS author_name,
                   u.profile_photo AS author_profile_photo,
                   c.content, c.created_at, c.edited_at
            FROM deng_link_post_comments c
            JOIN users u ON u.id = c.author_id
            WHERE c.id = %s
            """,
            (comment_id,),
        )
        comment = cursor.fetchone()
    if comment is not None:
        comment["created_at"] = comment["created_at"].isoformat()
        comment["edited"] = comment["edited_at"] is not None
        if comment["edited_at"] is not None:
            comment["edited_at"] = comment["edited_at"].isoformat()
    return comment


def _validate_post_media(upload: UploadFile) -> tuple[str, str, bytes]:
    suffix = Path(upload.filename or "").suffix.lower()
    content_type = upload.content_type or ""
    if suffix in ALLOWED_IMAGE_EXTENSIONS:
        suffix, content = validate_upload(upload)
        if not content:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Uploaded media cannot be empty",
            )
        return "image", suffix, content

    if suffix not in ALLOWED_VIDEO_EXTENSIONS or not content_type.startswith("video/"):
        raise HTTPException(
            status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            detail="Use a supported image or video file",
        )
    content = upload.file.read(MAX_POST_MEDIA_BYTES + 1)
    if len(content) > MAX_POST_MEDIA_BYTES:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Video exceeds 150 MB",
        )
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Uploaded media cannot be empty",
        )
    return "video", suffix, content


def _upload_size(upload: UploadFile) -> int:
    try:
        upload.file.seek(0, os.SEEK_END)
        size = upload.file.tell()
        upload.file.seek(0)
    except (OSError, AttributeError) as exc:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Unable to read the uploaded attachment",
        ) from exc
    if size <= 0:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Attachment cannot be empty",
        )
    return size


def _validate_message_media(
    upload: UploadFile,
) -> tuple[str, str, bytes | None, int]:
    suffix = Path(upload.filename or "").suffix.lower()
    if suffix in ALLOWED_IMAGE_EXTENSIONS:
        image_suffix, content = validate_upload(upload)
        if not content:
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Attachment cannot be empty",
            )
        image_types = {
            ".jpg": "image/jpeg",
            ".jpeg": "image/jpeg",
            ".png": "image/png",
            ".webp": "image/webp",
            ".gif": "image/gif",
        }
        return "image", image_types[image_suffix], content, len(content)

    if suffix in ALLOWED_VIDEO_EXTENSIONS:
        if not (upload.content_type or "").startswith("video/"):
            raise HTTPException(
                status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                detail="Unsupported video type",
            )
        attachment_size = _upload_size(upload)
        if attachment_size > MAX_MESSAGE_VIDEO_BYTES:
            raise HTTPException(
                status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                detail="Video attachments cannot exceed 150 MB",
            )
        video_types = {
            ".mp4": "video/mp4",
            ".m4v": "video/mp4",
            ".mov": "video/quicktime",
            ".webm": "video/webm",
        }
        return "video", video_types[suffix], None, attachment_size

    if suffix in ALLOWED_AUDIO_EXTENSIONS:
        if not (upload.content_type or "").startswith("audio/"):
            raise HTTPException(
                status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                detail="Unsupported audio type",
            )
        attachment_size = _upload_size(upload)
        if attachment_size > MAX_MESSAGE_MEDIA_BYTES:
            raise HTTPException(
                status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
                detail="Audio attachments cannot exceed 150 MB",
            )
        return (
            "audio",
            MESSAGE_AUDIO_CONTENT_TYPES[suffix],
            None,
            attachment_size,
        )

    if suffix not in ALLOWED_MESSAGE_FILE_EXTENSIONS:
        raise HTTPException(
            status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            detail="Use a supported image, video, audio, or document file",
        )
    attachment_size = _upload_size(upload)
    if attachment_size > MAX_MESSAGE_MEDIA_BYTES:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Documents cannot exceed 150 MB",
        )
    return "file", MESSAGE_FILE_CONTENT_TYPES[suffix], None, attachment_size


def _live_comment_records(
    connection: pymysql.Connection,
    broadcast_id: int,
) -> list[dict[str, Any]]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT c.id, c.broadcast_id, c.author_id AS user_id,
                       u.full_name AS author_name,
                       u.profile_photo AS author_profile_photo,
                       c.content, c.created_at
                FROM deng_link_live_comments c
                JOIN users u ON u.id = c.author_id
                WHERE c.broadcast_id = %s
                ORDER BY c.created_at DESC, c.id DESC
                LIMIT 200
                """,
                (broadcast_id,),
            )
            comments = list(reversed(cursor.fetchall()))
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to load live comments")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load live comments",
        ) from exc
    for comment in comments:
        comment["created_at"] = comment["created_at"].isoformat()
    return comments


@app.post("/live/start", status_code=status.HTTP_201_CREATED)
async def start_live_broadcast(
    payload: LiveBroadcastRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    title = payload.title.strip()
    if not title:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Live broadcast title cannot be empty",
        )
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute("SELECT id FROM users WHERE id = %s", (user_id,))
            if cursor.fetchone() is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="User not found",
                )
            cursor.execute(
                """
                INSERT INTO deng_link_live_broadcasts
                    (host_id, title, last_heartbeat_at)
                VALUES (%s, %s, CURRENT_TIMESTAMP)
                """,
                (user_id, title),
            )
            broadcast_id = cursor.lastrowid
            cursor.execute(
                """
                SELECT started_at FROM deng_link_live_broadcasts
                WHERE id = %s
                """,
                (broadcast_id,),
            )
            started_at = cursor.fetchone()["started_at"]
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to start live broadcast",
        ) from exc

    broadcast = {
        "id": broadcast_id,
        "host_id": user_id,
        "title": title,
        "status": "live",
        "started_at": started_at.isoformat(),
        "viewer_count": 0,
    }
    await connection_manager.broadcast(
        {"type": "live_started", "broadcast": broadcast}
    )
    return broadcast


@app.get("/live/active")
async def get_active_live_broadcasts(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    stale_broadcasts: list[dict[str, Any]] = []
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, host_id
                FROM deng_link_live_broadcasts
                WHERE status = 'live'
                  AND COALESCE(last_heartbeat_at, started_at) <
                      CURRENT_TIMESTAMP - INTERVAL 2 MINUTE
                FOR UPDATE
                """
            )
            stale_broadcasts = cursor.fetchall()
            if stale_broadcasts:
                cursor.execute(
                    """
                    UPDATE deng_link_live_broadcasts
                    SET status = 'ended', ended_at = CURRENT_TIMESTAMP
                    WHERE status = 'live'
                      AND COALESCE(last_heartbeat_at, started_at) <
                          CURRENT_TIMESTAMP - INTERVAL 2 MINUTE
                    """
                )
            cursor.execute(
                """
                SELECT b.id, b.host_id, u.full_name AS host_name,
                       u.profile_photo AS host_profile_photo, b.title,
                       b.started_at
                FROM deng_link_live_broadcasts b
                JOIN users u ON u.id = b.host_id
                WHERE b.status = 'live'
                ORDER BY b.started_at DESC
                LIMIT 100
                """
            )
            broadcasts = cursor.fetchall()
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to load active live broadcasts")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load active live broadcasts",
        ) from exc
    for stale_broadcast in stale_broadcasts:
        broadcast_id = stale_broadcast["id"]
        viewer_count = await connection_manager.clear_live_viewers(broadcast_id)
        await connection_manager.broadcast(
            {
                "type": "live_ended",
                "broadcast_id": broadcast_id,
                "host_id": stale_broadcast["host_id"],
                "viewer_count": viewer_count,
            }
        )
    for broadcast in broadcasts:
        broadcast["started_at"] = broadcast["started_at"].isoformat()
        broadcast["viewer_count"] = await connection_manager.viewer_count(
            broadcast["id"]
        )
    return {"broadcasts": broadcasts}


@app.post("/live/{broadcast_id}/heartbeat")
def heartbeat_live_broadcast(
    broadcast_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT host_id, status FROM deng_link_live_broadcasts
                WHERE id = %s FOR UPDATE
                """,
                (broadcast_id,),
            )
            broadcast = cursor.fetchone()
            if broadcast is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Live broadcast not found",
                )
            if broadcast["host_id"] != user_id:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="Only the host can update this live broadcast",
                )
            if broadcast["status"] != "live":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="Live broadcast has already ended",
                )
            cursor.execute(
                """
                UPDATE deng_link_live_broadcasts
                SET last_heartbeat_at = CURRENT_TIMESTAMP
                WHERE id = %s AND status = 'live'
                """,
                (broadcast_id,),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to update live broadcast heartbeat")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update live broadcast heartbeat",
        ) from exc
    return {"broadcast_id": broadcast_id, "status": "live"}


@app.delete("/live/{broadcast_id}")
async def delete_live_broadcast(
    broadcast_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    was_live = False
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT host_id, status FROM deng_link_live_broadcasts
                WHERE id = %s FOR UPDATE
                """,
                (broadcast_id,),
            )
            broadcast = cursor.fetchone()
            if broadcast is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Live broadcast not found",
                )
            if broadcast["host_id"] != user_id:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="Only the host can delete this live broadcast",
                )
            was_live = broadcast["status"] == "live"
            if was_live:
                cursor.execute(
                    """
                    UPDATE deng_link_live_broadcasts
                    SET status = 'ended', ended_at = CURRENT_TIMESTAMP
                    WHERE id = %s AND status = 'live'
                    """,
                    (broadcast_id,),
                )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to delete live broadcast")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to delete live broadcast",
        ) from exc

    viewer_count = 0
    if was_live:
        viewer_count = await connection_manager.clear_live_viewers(broadcast_id)
        await connection_manager.broadcast(
            {
                "type": "live_ended",
                "broadcast_id": broadcast_id,
                "host_id": user_id,
                "viewer_count": viewer_count,
            }
        )
    return {
        "broadcast_id": broadcast_id,
        "status": "ended",
        "viewer_count": viewer_count,
    }


@app.post("/admin/live/{broadcast_id}/end")
async def admin_end_live_broadcast(
    broadcast_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_admin(connection, user_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT host_id, status FROM deng_link_live_broadcasts
                WHERE id = %s FOR UPDATE
                """,
                (broadcast_id,),
            )
            broadcast = cursor.fetchone()
            if broadcast is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Live broadcast not found",
                )
            if broadcast["status"] != "live":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="Live broadcast has already ended",
                )
            cursor.execute(
                """
                UPDATE deng_link_live_broadcasts
                SET status = 'ended', ended_at = CURRENT_TIMESTAMP
                WHERE id = %s AND status = 'live'
                """,
                (broadcast_id,),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to end live broadcast",
        ) from exc
    viewer_count = await connection_manager.clear_live_viewers(broadcast_id)
    await connection_manager.broadcast(
        {
            "type": "live_ended",
            "broadcast_id": broadcast_id,
            "host_id": broadcast["host_id"],
            "moderated_by": user_id,
            "viewer_count": viewer_count,
        }
    )
    return {
        "broadcast_id": broadcast_id,
        "status": "ended",
        "viewer_count": viewer_count,
    }


@app.get("/live/{broadcast_id}/comments")
def get_live_comments(
    broadcast_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT id FROM deng_link_live_broadcasts WHERE id = %s",
                (broadcast_id,),
            )
            if cursor.fetchone() is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Live broadcast not found",
                )
    except pymysql.MySQLError as exc:
        connection.rollback()
        logger.exception("Unable to check live broadcast comments")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load live comments",
        ) from exc
    return {"comments": _live_comment_records(connection, broadcast_id)}


@app.post("/live/{broadcast_id}/comments", status_code=status.HTTP_201_CREATED)
async def add_live_comment(
    broadcast_id: int,
    payload: CommentRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    content = payload.content.strip()
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Comment cannot be empty",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT id FROM deng_link_live_broadcasts
                WHERE id = %s AND status = 'live'
                FOR UPDATE
                """,
                (broadcast_id,),
            )
            if cursor.fetchone() is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Live broadcast is not active",
                )
            cursor.execute(
                """
                INSERT INTO deng_link_live_comments
                    (broadcast_id, author_id, content)
                VALUES (%s, %s, %s)
                """,
                (broadcast_id, user_id, content),
            )
            comment_id = cursor.lastrowid
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save live comment",
        ) from exc

    comment = next(
        (
            item
            for item in _live_comment_records(connection, broadcast_id)
            if item["id"] == comment_id
        ),
        None,
    )
    if comment is None:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Comment was saved but could not be loaded",
        )
    await connection_manager.broadcast(
        {
            "type": "live_comment",
            "broadcast_id": broadcast_id,
            "comment": comment,
        }
    )
    return comment


@app.post("/live/{broadcast_id}/end")
async def end_live_broadcast(
    broadcast_id: int,
    content: str | None = Form(default=None, max_length=5000),
    replay: UploadFile | None = File(default=None),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    media_url: str | None = None
    media_type: str | None = None
    media_content: bytes | None = None
    suffix: str | None = None

    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, host_id, title, status
                FROM deng_link_live_broadcasts
                WHERE id = %s
                FOR UPDATE
                """,
                (broadcast_id,),
            )
            broadcast = cursor.fetchone()
            if broadcast is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Live broadcast not found",
                )
            if broadcast["host_id"] != user_id:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="Only the host can end this live broadcast",
                )
            if broadcast["status"] != "live":
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="Live broadcast has already ended",
                )

            if replay is not None:
                if (
                    Path(replay.filename or "").suffix.lower()
                    not in ALLOWED_VIDEO_EXTENSIONS
                    or not (replay.content_type or "").startswith("video/")
                ):
                    raise HTTPException(
                        status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                        detail="A live replay must be a video",
                    )
                media_type, media_url = _store_post_media_upload(replay, user_id)
                if media_type != "video":
                    raise HTTPException(
                        status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
                        detail="A live replay must be a video",
                    )

            post_content = (content or "").strip()
            if not post_content:
                post_content = (
                    f"Live broadcast replay: {broadcast['title']}"
                    if media_url
                    else f"{broadcast['title']} has ended."
                )
            cursor.execute(
                """
                INSERT INTO deng_link_posts
                    (author_id, content, media_url, media_type, post_type)
                VALUES (%s, %s, %s, %s, 'post')
                """,
                (user_id, post_content, media_url, media_type),
            )
            post_id = cursor.lastrowid
            cursor.execute(
                """
                UPDATE deng_link_live_broadcasts
                SET status = 'ended', replay_post_id = %s, ended_at = CURRENT_TIMESTAMP
                WHERE id = %s AND status = 'live'
                """,
                (post_id, broadcast_id),
            )
            if cursor.rowcount != 1:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="Live broadcast has already ended",
                )
        connection.commit()
    except HTTPException:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise
    except OSError as exc:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Unable to store live replay",
        ) from exc
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save live broadcast",
        ) from exc

    posts = _feed_records(connection, user_id, post_id=post_id, limit=1)
    if not posts:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Live replay was saved but could not be loaded",
        )
    viewer_count = await connection_manager.clear_live_viewers(broadcast_id)
    await connection_manager.broadcast(
        {
            "type": "live_ended",
            "broadcast_id": broadcast_id,
            "host_id": user_id,
            "viewer_count": viewer_count,
            "replay_post_id": post_id,
        }
    )
    await connection_manager.broadcast(
        {"type": "new_post", "post": posts[0]},
        recipient_id=_post_audience(connection, post_id),
    )
    return {"broadcast_id": broadcast_id, "post": posts[0]}


@app.post("/posts", status_code=status.HTTP_201_CREATED)
async def create_post(
    content: str | None = Form(default=None, max_length=50000),
    headline: str | None = Form(default=None, max_length=1000),
    mood: str | None = Form(default=None, max_length=100),
    tagged_user_ids: str = Form(default="[]", max_length=1000),
    media: UploadFile | None = File(default=None),
    post_type: Literal["post", "story", "reel", "event"] = Form(default="post"),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    text = content.strip() if content is not None else ""
    if not text and media is None:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Add text or attach a photo/video",
        )
    tags = _parse_tagged_user_ids(tagged_user_ids) or []

    media_type = None
    media_url = None
    if media is not None:
        media_type, media_url = _store_post_media_upload(media, user_id)

    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_posts
                    (author_id, headline, content, media_url, media_type, mood, post_type)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    user_id,
                    headline.strip() or None if headline else None,
                    text or None,
                    media_url,
                    media_type,
                    mood or None,
                    post_type,
                ),
            )
            post_id = cursor.lastrowid
            newly_tagged = _sync_post_tags(connection, post_id, user_id, tags)
            for tagged_user_id in newly_tagged:
                _insert_notification(
                    cursor,
                    tagged_user_id,
                    user_id,
                    "post_tag",
                    post_id,
                    "You were tagged in a post.",
                )
        connection.commit()
    except HTTPException:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to create post",
        ) from exc

    post = _feed_records(connection, user_id, post_id=post_id, limit=1)
    if not post:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Post was created but could not be loaded",
        )
    audience = _post_audience(connection, post_id)
    await connection_manager.broadcast(
        {"type": "new_post", "post": post[0]},
        recipient_id=audience,
    )
    for tagged_user_id in newly_tagged:
        await connection_manager.broadcast(
            {
                "type": "notification",
                "notification": {
                    "title": "You were tagged",
                    "body": f"{post[0]['author_name']} tagged you in a post.",
                    "post_id": post_id,
                },
            },
            recipient_id=tagged_user_id,
        )
    return post[0]


def _record_post_views(
    connection: pymysql.Connection,
    user_id: int,
    posts: list[dict[str, Any]],
) -> None:
    post_ids = [int(post["id"]) for post in posts]
    if not post_ids:
        return
    view_rows = [
        (post_id, user_id)
        for post_id, post in zip(post_ids, posts)
        if int(post["author_id"]) != user_id
    ]
    try:
        if view_rows:
            with connection.cursor() as cursor:
                cursor.executemany(
                    """
                    INSERT IGNORE INTO deng_link_post_views (post_id, viewer_id)
                    VALUES (%s, %s)
                    """,
                    view_rows,
                )
            connection.commit()
        placeholders = ", ".join(["%s"] * len(post_ids))
        with connection.cursor() as cursor:
            cursor.execute(
                f"""
                SELECT post_id, COUNT(*) FROM deng_link_post_views
                WHERE post_id IN ({placeholders})
                GROUP BY post_id
                """,
                post_ids,
            )
            counts = {int(post_id): int(count) for post_id, count in cursor.fetchall()}
        for post in posts:
            post["views_count"] = counts.get(int(post["id"]), 0)
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update post view metrics",
        ) from exc


@app.get("/posts")
def get_posts(
    post_type: Literal["post", "story", "reel", "event"] | None = Query(default=None),
    author_id: int | None = Query(default=None, gt=0),
    limit: int = Query(default=50, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    _expire_stories(connection)
    posts = _feed_records(
        connection,
        user_id,
        post_type=post_type,
        author_id=author_id,
        exclude_unfollowed=author_id is None,
        limit=limit,
    )
    _record_post_views(connection, user_id, posts)
    return {"posts": posts}


@app.get("/users/{profile_id}/posts")
def get_user_posts(
    profile_id: int,
    post_type: Literal["post", "story", "reel", "event"] | None = Query(default=None),
    limit: int = Query(default=50, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    _expire_stories(connection)
    posts = _feed_records(
        connection,
        user_id,
        post_type=post_type,
        author_id=profile_id,
        limit=limit,
    )
    _record_post_views(connection, user_id, posts)
    return {"posts": posts}


@app.get("/clips")
def get_clips(
    limit: int = Query(default=50, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    _expire_stories(connection)
    posts = _feed_records(
        connection,
        user_id,
        clips_only=True,
        limit=limit,
    )
    _record_post_views(connection, user_id, posts)
    return {"posts": posts}


@app.post("/posts/{post_id}/share", status_code=status.HTTP_201_CREATED)
async def record_post_share(
    post_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    if not _feed_records(connection, user_id, post_id=post_id, limit=1):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Post not found",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Post not found",
                )
            post_author_id = post[0]
            cursor.execute(
                "INSERT INTO deng_link_post_shares (post_id, user_id) VALUES (%s, %s)",
                (post_id, user_id),
            )
            _insert_notification(
                cursor,
                post_author_id,
                user_id,
                "post_share",
                post_id,
                "Someone spread your post.",
            )
            cursor.execute(
                "SELECT COUNT(*) FROM deng_link_post_shares WHERE post_id = %s",
                (post_id,),
            )
            spreads_count = int(cursor.fetchone()[0])
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to record post spread",
        ) from exc
    await connection_manager.broadcast(
        {"type": "post_shared", "post_id": post_id, "user_id": user_id},
        recipient_id=post_author_id,
    )
    return {"post_id": post_id, "spreads_count": spreads_count}


@app.get("/profiles/{profile_id}", response_class=HTMLResponse)
def get_shareable_profile(
    profile_id: int,
    request: Request,
    current_user: int | None = Depends(optional_current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT u.id, u.full_name, u.phone, u.email,
                   u.phone_privacy, u.email_privacy,
                   u.dob, u.residence, u.education,
                   u.workplace, u.profile_photo,
                   u.cover_photo, u.is_online,
                   (u.is_verified AND (u.verification_expires_at IS NULL
                                       OR u.verification_expires_at > NOW()))
                       AS is_verified,
                   u.verification_expires_at,
                   COALESCE((
                       SELECT bio FROM deng_link_user_preferences
                       WHERE user_id = u.id
                   ), '') AS bio,
                   EXISTS(
                       SELECT 1 FROM deng_link_user_settings locked
                       WHERE locked.user_id = u.id
                         AND locked.setting_key = 'profile_locked'
                         AND locked.setting_value = 'true'
                   ) AS profile_locked
            FROM users u
            WHERE u.id = %s AND u.is_suspended = FALSE
            """,
            (profile_id,),
        )
        profile = cursor.fetchone()
    if profile is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Profile not found",
        )
    if current_user is not None:
        _require_not_blocked(connection, current_user, profile_id)
    profile.setdefault("phone_privacy", "only_me")
    profile.setdefault("email_privacy", "only_me")

    if "application/json" in request.headers.get("accept", ""):
        friendship_status = "none"
        if current_user is not None and current_user != profile_id:
            with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                cursor.execute(
                    """
                    SELECT requester_id, status
                    FROM deng_link_friendships
                    WHERE (requester_id = %s AND addressee_id = %s)
                       OR (requester_id = %s AND addressee_id = %s)
                    LIMIT 1
                    """,
                    (current_user, profile_id, profile_id, current_user),
                )
                friendship = cursor.fetchone()
            if friendship is not None:
                if friendship["status"] == "accepted":
                    friendship_status = "friends"
                elif friendship["requester_id"] == current_user:
                    friendship_status = "request_sent"
                else:
                    friendship_status = "request_received"
        profile["friendship_status"] = friendship_status
        is_owner = current_user == profile_id
        is_friend = friendship_status == "friends"
        if not is_owner and not (
            profile.get("phone_privacy") == "public"
            or (profile.get("phone_privacy") == "friends" and is_friend)
        ):
            profile["phone"] = None
        if not is_owner and not (
            profile.get("email_privacy") == "public"
            or (profile.get("email_privacy") == "friends" and is_friend)
        ):
            profile["email"] = None
        profile["bio"] = profile.get("bio") or ""
        profile["is_online"] = bool(profile.get("is_online"))
        profile["is_verified"] = bool(profile.get("is_verified"))
        if profile.get("dob") is not None:
            profile["dob"] = profile["dob"].isoformat()
        profile["profile_pic"] = profile.get("profile_photo")
        profile["avatar_url"] = profile.get("profile_photo")
        return UTCJSONResponse(content=profile)

    name = html.escape(str(profile["full_name"]), quote=True)
    is_locked = bool(profile["profile_locked"])
    description = (
        "This profile is protected by its owner."
        if is_locked
        else html.escape(str(profile["bio"] or ""), quote=True)
        or "Connect with this member on Deng Link."
    )
    photo_path = None if is_locked else profile["profile_photo"]
    photo_url = ""
    if isinstance(photo_path, str) and photo_path:
        photo_url = (
            photo_path
            if photo_path.startswith(("http://", "https://"))
            else f"{request.base_url}{photo_path.lstrip('/')}"
        )
    image_meta = (
        f'<meta property="og:image" content="{html.escape(photo_url, quote=True)}">'
        if photo_url
        else ""
    )
    image = (
        f'<img src="{html.escape(photo_url, quote=True)}" alt="">'
        if photo_url
        else ""
    )
    return HTMLResponse(
        f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{name} · Deng Link</title>
  <meta name="description" content="{description}">
  <meta property="og:title" content="{name} · Deng Link">
  <meta property="og:description" content="{description}">
  <meta property="og:url" content="{html.escape(str(request.url), quote=True)}">
  {image_meta}
  <style>
    body {{ margin: 0; background: #f0f2f5; color: #172033; font: 16px Arial, sans-serif; }}
    main {{ box-sizing: border-box; max-width: 520px; margin: 8vh auto; padding: 28px; background: white; border-radius: 20px; text-align: center; }}
    img {{ width: 112px; height: 112px; border-radius: 50%; object-fit: cover; }}
    .badge {{ display: inline-grid; place-items: center; width: 64px; height: 64px; border-radius: 50%; background: #1877f2; color: white; font-weight: 800; font-size: 22px; }}
    h1 {{ color: #1877f2; }}
  </style>
</head>
<body>
  <main>
    {image or '<div class="badge" aria-label="Deng Link">DL</div>'}
    <h1>{name}</h1>
    <p>{description}</p>
    <p>Find this member on Deng Link.</p>
  </main>
</body>
</html>"""
    )


@app.put("/posts/{post_id}")
async def update_post(
    post_id: int,
    content: str | None = Form(default=None, max_length=50000),
    headline: str | None = Form(default=None, max_length=1000),
    mood: str | None = Form(default=None, max_length=100),
    tagged_user_ids: str | None = Form(default=None, max_length=1000),
    media: UploadFile | None = File(default=None),
    remove_media: bool = Form(default=False),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if (
        content is None
        and headline is None
        and mood is None
        and tagged_user_ids is None
        and media is None
        and not remove_media
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Provide at least one post change",
        )
    tags = _parse_tagged_user_ids(tagged_user_ids)
    if media is not None and remove_media:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Choose a new media file or remove the current one",
        )
    new_media_url = None
    new_media_type = None
    if media is not None:
        new_media_type, new_media_url = _store_post_media_upload(media, user_id)

    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT author_id, headline, content, mood, media_url, media_type,
                       created_at >= NOW() - INTERVAL 30 MINUTE AS can_edit
                FROM deng_link_posts WHERE id = %s FOR UPDATE
                """,
                (post_id,),
            )
            current = cursor.fetchone()
            if current is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Post not found")
            if current["author_id"] != user_id:
                raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="You can only edit your own posts")
            if not current["can_edit"]:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="The 30-minute edit window has expired. You can still delete this post.",
                )

            next_content = current["content"] if content is None else content.strip() or None
            next_headline = (
                current["headline"]
                if headline is None
                else headline.strip() or None
            )
            next_mood = current["mood"] if mood is None else mood.strip() or None
            next_media_url = current["media_url"]
            next_media_type = current["media_type"]
            if remove_media:
                next_media_url = None
                next_media_type = None
            elif media is not None:
                next_media_url = new_media_url
                next_media_type = new_media_type
            if not next_content and not next_media_url:
                raise HTTPException(
                    status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                    detail="A post must contain text or media",
                )
            cursor.execute(
                """
                UPDATE deng_link_posts
                SET headline = %s, content = %s, mood = %s,
                    media_url = %s, media_type = %s,
                    edited_at = NOW()
                WHERE id = %s AND author_id = %s
                  AND created_at >= NOW() - INTERVAL 30 MINUTE
                """,
                (
                    next_headline,
                    next_content,
                    next_mood,
                    next_media_url,
                    next_media_type,
                    post_id,
                    user_id,
                ),
            )
            if cursor.rowcount != 1:
                raise HTTPException(
                    status_code=status.HTTP_409_CONFLICT,
                    detail="The 30-minute edit window has expired. You can still delete this post.",
                )
            newly_tagged = (
                _sync_post_tags(connection, post_id, user_id, tags)
                if tags is not None
                else []
            )
            for tagged_user_id in newly_tagged:
                _insert_notification(
                    cursor,
                    tagged_user_id,
                    user_id,
                    "post_tag",
                    post_id,
                    "You were tagged in a post.",
                )
        connection.commit()
    except HTTPException:
        connection.rollback()
        _delete_uploaded_media(new_media_url)
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(new_media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update post",
        ) from exc

    if (remove_media or media is not None) and current["media_url"] != next_media_url:
        _delete_uploaded_media(current["media_url"])
    post = _feed_records(connection, user_id, post_id=post_id, limit=1)
    if not post:
        raise HTTPException(status_code=status.HTTP_500_INTERNAL_SERVER_ERROR, detail="Updated post could not be loaded")
    await connection_manager.broadcast(
        {"type": "post_updated", "post": post[0]},
        recipient_id=_post_audience(connection, post_id),
    )
    for tagged_user_id in newly_tagged:
        await connection_manager.broadcast(
            {
                "type": "notification",
                "notification": {
                    "title": "You were tagged",
                    "body": f"{post[0]['author_name']} tagged you in a post.",
                    "post_id": post_id,
                },
            },
            recipient_id=tagged_user_id,
        )
    return post[0]


@app.delete("/posts/{post_id}")
async def delete_post(
    post_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    audience = _post_audience(connection, post_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                "SELECT author_id, media_url FROM deng_link_posts WHERE id = %s FOR UPDATE",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Post not found")
            if post["author_id"] != user_id:
                raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="You can only delete your own posts")
            cursor.execute("DELETE FROM deng_link_post_comments WHERE post_id = %s", (post_id,))
            cursor.execute("DELETE FROM deng_link_post_likes WHERE post_id = %s", (post_id,))
            cursor.execute("DELETE FROM deng_link_post_tags WHERE post_id = %s", (post_id,))
            cursor.execute("DELETE FROM deng_link_saved_posts WHERE post_id = %s", (post_id,))
            cursor.execute("DELETE FROM deng_link_post_views WHERE post_id = %s", (post_id,))
            cursor.execute("DELETE FROM deng_link_post_shares WHERE post_id = %s", (post_id,))
            cursor.execute("DELETE FROM deng_link_posts WHERE id = %s AND author_id = %s", (post_id, user_id))
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to delete post",
        ) from exc
    _delete_uploaded_media(post["media_url"])
    await connection_manager.broadcast(
        {"type": "post_deleted", "post_id": post_id},
        recipient_id=audience,
    )
    return {"deleted": True, "post_id": post_id}


@app.put("/posts/{post_id}/audience")
async def update_post_audience(
    post_id: int,
    payload: PostAudienceRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    previous_audience = _post_audience(connection, post_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s FOR UPDATE",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Post not found",
                )
            if post["author_id"] != user_id:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="You can only change the audience of your own posts",
                )
            cursor.execute(
                "UPDATE deng_link_posts SET audience = %s WHERE id = %s",
                (payload.audience, post_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to change post audience",
        ) from exc

    updated = _feed_records(connection, user_id, post_id=post_id, limit=1)
    if not updated:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Post audience changed but the post could not be loaded",
        )
    next_audience = _post_audience(connection, post_id)
    if previous_audience is None:
        await connection_manager.broadcast(
            {"type": "post_audience_changed", "post_id": post_id}
        )
    elif next_audience is not None:
        removed = previous_audience - next_audience
        if removed:
            await connection_manager.broadcast(
                {"type": "post_audience_changed", "post_id": post_id},
                recipient_id=removed,
            )
    await connection_manager.broadcast(
        {"type": "post_updated", "post": updated[0]},
        recipient_id=next_audience,
    )
    return updated[0]


@app.put("/posts/{post_id}/pin")
async def update_post_pin(
    post_id: int,
    payload: PostPinnedRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    audience = _post_audience(connection, post_id)
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s FOR UPDATE",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Post not found",
                )
            if post["author_id"] != user_id:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="You can only pin your own posts",
                )
            cursor.execute(
                "UPDATE deng_link_posts SET is_pinned = %s WHERE id = %s",
                (payload.pinned, post_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update Chronicle pin",
        ) from exc

    updated = _feed_records(connection, user_id, post_id=post_id, limit=1)
    if not updated:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Pin changed but the post could not be loaded",
        )
    await connection_manager.broadcast(
        {"type": "post_updated", "post": updated[0]},
        recipient_id=audience,
    )
    return updated[0]


@app.post("/posts/{post_id}/like")
async def toggle_post_like(
    post_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if not _feed_records(connection, user_id, post_id=post_id, limit=1):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Post not found",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s FOR UPDATE",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Post not found")
            post_author_id = post[0]
            cursor.execute(
                "DELETE FROM deng_link_post_likes WHERE post_id = %s AND user_id = %s",
                (post_id, user_id),
            )
            liked = cursor.rowcount == 0
            if liked:
                cursor.execute(
                    "INSERT INTO deng_link_post_likes (post_id, user_id) VALUES (%s, %s)",
                    (post_id, user_id),
                )
                _insert_notification(
                    cursor,
                    post_author_id,
                    user_id,
                    "post_like",
                    post_id,
                    "Someone cheered on your post.",
                )
            cursor.execute(
                "SELECT COUNT(*) FROM deng_link_post_likes WHERE post_id = %s",
                (post_id,),
            )
            likes_count = cursor.fetchone()[0]
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update post like",
        ) from exc

    result = {"post_id": post_id, "user_id": user_id, "liked": liked, "likes_count": likes_count}
    await connection_manager.broadcast(
        {"type": "post_liked", **result},
        recipient_id=_post_audience(connection, post_id),
    )
    return result


@app.post("/posts/{post_id}/reaction")
async def set_post_reaction(
    post_id: int,
    payload: ReactionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if not _feed_records(connection, user_id, post_id=post_id, limit=1):
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Post not found")
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s FOR UPDATE",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Post not found")
            post_author_id = post["author_id"]
            cursor.execute(
                "SELECT reaction FROM deng_link_post_likes WHERE post_id = %s AND user_id = %s FOR UPDATE",
                (post_id, user_id),
            )
            current = cursor.fetchone()
            if current is not None and current["reaction"] == payload.reaction:
                cursor.execute(
                    "DELETE FROM deng_link_post_likes WHERE post_id = %s AND user_id = %s",
                    (post_id, user_id),
                )
                reaction = None
            elif current is None:
                cursor.execute(
                    """
                    INSERT INTO deng_link_post_likes (post_id, user_id, reaction)
                    VALUES (%s, %s, %s)
                    """,
                    (post_id, user_id, payload.reaction),
                )
                reaction = payload.reaction
            else:
                cursor.execute(
                    """
                    UPDATE deng_link_post_likes SET reaction = %s
                    WHERE post_id = %s AND user_id = %s
                    """,
                    (payload.reaction, post_id, user_id),
                )
                reaction = payload.reaction
            if reaction is not None:
                _insert_notification(
                    cursor,
                    post_author_id,
                    user_id,
                    "post_like",
                    post_id,
                    "Someone cheered on your post.",
                )
            cursor.execute(
                "SELECT COUNT(*) AS likes_count FROM deng_link_post_likes WHERE post_id = %s",
                (post_id,),
            )
            likes_count = cursor.fetchone()["likes_count"]
            cursor.execute(
                """
                SELECT reaction, COUNT(*) AS reaction_count
                FROM deng_link_post_likes WHERE post_id = %s GROUP BY reaction
                """,
                (post_id,),
            )
            reactions = {
                row["reaction"]: int(row["reaction_count"])
                for row in cursor.fetchall()
            }
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update post reaction",
        ) from exc
    result = {
        "post_id": post_id,
        "user_id": user_id,
        "reaction": reaction,
        "likes_count": int(likes_count),
        "reactions": reactions,
    }
    await connection_manager.broadcast(
        {"type": "post_reaction", **result},
        recipient_id=_post_audience(connection, post_id),
    )
    return result


@app.post("/posts/{post_id}/save")
def toggle_saved_post(
    post_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if not _feed_records(connection, user_id, post_id=post_id, limit=1):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Post not found",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT post_id FROM deng_link_saved_posts
                WHERE user_id = %s AND post_id = %s
                FOR UPDATE
                """,
                (user_id, post_id),
            )
            saved = cursor.fetchone() is not None
            if saved:
                cursor.execute(
                    """
                    DELETE FROM deng_link_saved_posts
                    WHERE user_id = %s AND post_id = %s
                    """,
                    (user_id, post_id),
                )
            else:
                cursor.execute(
                    """
                    INSERT INTO deng_link_saved_posts (user_id, post_id)
                    VALUES (%s, %s)
                    """,
                    (user_id, post_id),
                )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update saved link",
        ) from exc
    return {"post_id": post_id, "saved": not saved}


@app.get("/saved-posts")
def get_saved_posts(
    limit: int = Query(default=100, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    return {
        "posts": _feed_records(
            connection,
            user_id,
            saved_by_user_id=user_id,
            limit=limit,
        )
    }


@app.get("/community/events")
def get_community_events(
    limit: int = Query(default=50, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT e.id, e.host_id, u.full_name AS host_name, e.title,
                   e.description, e.location, e.starts_at, e.created_at,
                   (SELECT COUNT(*) FROM deng_link_event_rsvps r
                    WHERE r.event_id = e.id AND r.status = 'attending')
                       AS attending_count,
                   (SELECT r.status FROM deng_link_event_rsvps r
                    WHERE r.event_id = e.id AND r.user_id = %s)
                       AS my_rsvp
            FROM deng_link_community_events e
            JOIN users u ON u.id = e.host_id
            WHERE e.starts_at >= UTC_TIMESTAMP()
            ORDER BY e.starts_at ASC
            LIMIT %s
            """,
            (user_id, limit),
        )
        events = cursor.fetchall()
    for event in events:
        event["starts_at"] = event["starts_at"].isoformat()
        event["created_at"] = event["created_at"].isoformat()
        event["attending_count"] = int(event["attending_count"])
    return {"events": events}


@app.post("/community/events", status_code=status.HTTP_201_CREATED)
def create_community_event(
    payload: CommunityEventCreateRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    starts_at = payload.starts_at
    if starts_at.tzinfo is None:
        starts_at = starts_at.replace(tzinfo=timezone.utc)
    if starts_at <= datetime.now(timezone.utc):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Event start time must be in the future",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_community_events
                    (host_id, title, description, location, starts_at)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (
                    user_id,
                    payload.title.strip(),
                    payload.description.strip(),
                    payload.location.strip(),
                    starts_at.astimezone(timezone.utc).replace(tzinfo=None),
                ),
            )
            event_id = cursor.lastrowid
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to create community event",
        ) from exc
    return {"event_id": event_id}


@app.post("/community/events/{event_id}/rsvp")
def rsvp_to_community_event(
    event_id: int,
    payload: CommunityEventRsvpRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT id FROM deng_link_community_events WHERE id = %s",
                (event_id,),
            )
            if cursor.fetchone() is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Community event not found",
                )
            cursor.execute(
                """
                INSERT INTO deng_link_event_rsvps (event_id, user_id, status)
                VALUES (%s, %s, %s)
                ON DUPLICATE KEY UPDATE status = VALUES(status)
                """,
                (event_id, user_id, payload.status),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save event RSVP",
        ) from exc
    return {"event_id": event_id, "status": payload.status}


@app.get("/community/listings")
def get_marketplace_listings(
    limit: int = Query(default=50, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT l.id, l.author_id, u.full_name AS author_name, l.title,
                   l.description, l.category, l.price, l.currency, l.location,
                   l.created_at
            FROM deng_link_market_listings l
            JOIN users u ON u.id = l.author_id
            WHERE l.status = 'active'
            ORDER BY l.created_at DESC, l.id DESC
            LIMIT %s
            """,
            (limit,),
        )
        listings = cursor.fetchall()
    for listing in listings:
        listing["price"] = float(listing["price"])
        listing["created_at"] = listing["created_at"].isoformat()
    return {"listings": listings}


@app.post("/community/listings", status_code=status.HTTP_201_CREATED)
def create_marketplace_listing(
    payload: MarketplaceListingCreateRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_market_listings
                    (author_id, title, description, category, price, currency, location)
                VALUES (%s, %s, %s, %s, %s, %s, %s)
                """,
                (
                    user_id,
                    payload.title.strip(),
                    payload.description.strip(),
                    payload.category,
                    payload.price,
                    payload.currency,
                    payload.location.strip(),
                ),
            )
            listing_id = cursor.lastrowid
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to publish marketplace listing",
        ) from exc
    return {"listing_id": listing_id}


def _community_poll_records(
    connection: pymysql.Connection,
    user_id: int,
) -> list[dict[str, Any]]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT p.id, p.creator_id, u.full_name AS creator_name, p.question,
                   p.created_at,
                   (SELECT option_id FROM deng_link_poll_votes v
                    WHERE v.poll_id = p.id AND v.user_id = %s) AS my_vote
            FROM deng_link_community_polls p
            JOIN users u ON u.id = p.creator_id
            ORDER BY p.created_at DESC, p.id DESC
            LIMIT 100
            """,
            (user_id,),
        )
        polls = cursor.fetchall()
        if not polls:
            return []
        poll_ids = [poll["id"] for poll in polls]
        placeholders = ", ".join(["%s"] * len(poll_ids))
        cursor.execute(
            f"""
            SELECT o.id AS option_id, o.poll_id, o.option_text,
                   COUNT(v.user_id) AS votes
            FROM deng_link_poll_options o
            LEFT JOIN deng_link_poll_votes v ON v.option_id = o.id
            WHERE o.poll_id IN ({placeholders})
            GROUP BY o.id, o.poll_id, o.option_text
            ORDER BY o.id
            """,
            poll_ids,
        )
        options = cursor.fetchall()
    options_by_poll: dict[int, list[dict[str, Any]]] = defaultdict(list)
    for option in options:
        options_by_poll[option["poll_id"]].append(
            {
                "option_id": option["option_id"],
                "text": option["option_text"],
                "votes": int(option["votes"]),
            }
        )
    for poll in polls:
        poll["created_at"] = poll["created_at"].isoformat()
        poll["my_vote"] = (
            int(poll["my_vote"]) if poll["my_vote"] is not None else None
        )
        poll["options"] = options_by_poll[poll["id"]]
    return polls


@app.get("/community/polls")
def get_community_polls(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    return {"polls": _community_poll_records(connection, user_id)}


@app.post("/community/polls", status_code=status.HTTP_201_CREATED)
def create_community_poll(
    payload: CommunityPollCreateRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    options = [option.strip() for option in payload.options]
    if (
        not 2 <= len(options) <= 6
        or any(not option or len(option) > 100 for option in options)
        or len({option.casefold() for option in options}) != len(options)
    ):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Polls need 2–6 unique options, each 1–100 characters",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "INSERT INTO deng_link_community_polls (creator_id, question) "
                "VALUES (%s, %s)",
                (user_id, payload.question.strip()),
            )
            poll_id = cursor.lastrowid
            cursor.executemany(
                "INSERT INTO deng_link_poll_options (poll_id, option_text) "
                "VALUES (%s, %s)",
                [(poll_id, option) for option in options],
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to create community poll",
        ) from exc
    return {"poll_id": poll_id}


@app.post("/community/polls/{poll_id}/vote")
def vote_on_community_poll(
    poll_id: int,
    payload: CommunityPollVoteRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT id FROM deng_link_poll_options "
                "WHERE id = %s AND poll_id = %s",
                (payload.option_id, poll_id),
            )
            if cursor.fetchone() is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Poll option not found",
                )
            cursor.execute(
                """
                INSERT INTO deng_link_poll_votes (poll_id, option_id, user_id)
                VALUES (%s, %s, %s)
                ON DUPLICATE KEY UPDATE option_id = VALUES(option_id)
                """,
                (poll_id, payload.option_id, user_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save poll vote",
        ) from exc
    return {"poll_id": poll_id, "option_id": payload.option_id}


@app.get("/community/exchange-rate")
def get_configured_exchange_rate(
    user_id: int = Depends(current_user_id),
) -> dict[str, Any]:
    rate = os.getenv("SSP_PER_USD")
    updated_at = os.getenv("SSP_RATE_UPDATED_AT")
    if not rate or not updated_at:
        return {
            "configured": False,
            "ssp_per_usd": None,
            "updated_at": None,
        }
    try:
        numeric_rate = Decimal(rate)
        parsed_date = datetime.fromisoformat(updated_at.replace("Z", "+00:00"))
        if not numeric_rate.is_finite() or numeric_rate <= 0:
            raise InvalidOperation
    except (InvalidOperation, ValueError) as exc:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Configure a positive SSP_PER_USD and ISO-8601 SSP_RATE_UPDATED_AT",
        ) from exc
    if parsed_date.tzinfo is None:
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="SSP_RATE_UPDATED_AT must include a timezone",
        )
    return {
        "configured": True,
        "ssp_per_usd": str(numeric_rate),
        "updated_at": parsed_date.astimezone(timezone.utc).isoformat(),
    }


@app.get("/posts/{post_id}/comments")
def get_post_comments(
    post_id: int,
    limit: int = Query(default=100, ge=1, le=200),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if not _feed_records(connection, user_id, post_id=post_id, limit=1):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Post not found",
        )
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
                "SELECT id FROM deng_link_posts WHERE id = %s",
            (post_id,),
        )
        post = cursor.fetchone()
        if post is None:
            raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Post not found")
        cursor.execute(
            """
            SELECT c.id, c.post_id, c.author_id AS user_id,
                   c.parent_id AS parent_comment_id, c.media_url,
                   u.full_name AS author_name,
                   u.profile_photo AS author_profile_photo,
                   c.content, c.created_at, c.edited_at
            FROM deng_link_post_comments c
            JOIN users u ON u.id = c.author_id
            WHERE c.post_id = %s
            ORDER BY c.created_at ASC, c.id ASC
            LIMIT %s
            """,
            (post_id, limit),
        )
        comments = cursor.fetchall()
        cursor.execute(
            "SELECT COUNT(*) AS comments_count FROM deng_link_post_comments WHERE post_id = %s",
            (post_id,),
        )
        comments_count = cursor.fetchone()["comments_count"]
        reaction_rows = []
        if comments:
            placeholders = ", ".join(["%s"] * len(comments))
            cursor.execute(
                f"""
                SELECT comment_id, reaction, COUNT(*) AS reaction_count,
                       SUM(user_id = %s) AS reacted_by_me
                FROM deng_link_comment_reactions
                WHERE comment_id IN ({placeholders})
                GROUP BY comment_id, reaction
                """,
                (user_id, *(comment["id"] for comment in comments)),
            )
            reaction_rows = cursor.fetchall()
    reaction_summaries: dict[int, dict[str, Any]] = {}
    for row in reaction_rows:
        summary = reaction_summaries.setdefault(
            int(row["comment_id"]),
            {"reactions": {}, "my_reaction": None},
        )
        summary["reactions"][row["reaction"]] = int(row["reaction_count"])
        if row["reacted_by_me"]:
            summary["my_reaction"] = row["reaction"]
    for comment in comments:
        comment["created_at"] = comment["created_at"].isoformat()
        comment["edited"] = comment["edited_at"] is not None
        comment.update(
            reaction_summaries.get(
                int(comment["id"]),
                {"reactions": {}, "my_reaction": None},
            )
        )
        if comment["edited_at"] is not None:
            comment["edited_at"] = comment["edited_at"].isoformat()
    return {"comments": comments, "comments_count": comments_count}


@app.post("/posts/{post_id}/comments", status_code=status.HTTP_201_CREATED)
async def add_post_comment(
    post_id: int,
    payload: CommentRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    content = payload.content.strip()
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Comment cannot be empty",
        )
    if not _feed_records(connection, user_id, post_id=post_id, limit=1):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Post not found",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Post not found",
                )
            post_author_id = post[0]
            parent_id = payload.parent_comment_id
            if parent_id is not None:
                cursor.execute(
                    """
                    SELECT id FROM deng_link_post_comments
                    WHERE id = %s AND post_id = %s
                    """,
                    (parent_id, post_id),
                )
                if cursor.fetchone() is None:
                    raise HTTPException(
                        status_code=status.HTTP_404_NOT_FOUND,
                        detail="Parent comment not found on this post",
                    )
            cursor.execute(
                """
                INSERT INTO deng_link_post_comments
                    (post_id, author_id, parent_id, content)
                VALUES (%s, %s, %s, %s)
                """,
                (post_id, user_id, parent_id, content),
            )
            comment_id = cursor.lastrowid
            _insert_notification(
                cursor,
                post_author_id,
                user_id,
                "post_comment",
                post_id,
                content[:500],
            )
            cursor.execute(
                "SELECT COUNT(*) FROM deng_link_post_comments WHERE post_id = %s",
                (post_id,),
            )
            comments_count = cursor.fetchone()[0]
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to add comment",
        ) from exc

    comment = _comment_record(connection, comment_id)
    result = {"comment": comment, "comments_count": comments_count}
    await connection_manager.broadcast(
        {"type": "new_comment", "post_id": post_id, **result},
        recipient_id=_post_audience(connection, post_id),
    )
    return result


@app.post(
    "/posts/{post_id}/comments/media",
    status_code=status.HTTP_201_CREATED,
)
async def add_post_comment_media(
    post_id: int,
    content: str = Form(min_length=1, max_length=2000),
    parent_comment_id: int | None = Form(default=None),
    media: UploadFile = File(...),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    content = content.strip()
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Comment cannot be empty",
        )
    suffix, image_content = validate_upload(media)
    if not image_content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Comment image cannot be empty",
        )
    filename = f"comment_{user_id}_{uuid4().hex}{suffix}"
    media_url = _store_uploaded_media(
        filename,
        image_content,
        media.content_type or f"image/{suffix.lstrip('.')}",
    )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT author_id FROM deng_link_posts WHERE id = %s",
                (post_id,),
            )
            post = cursor.fetchone()
            if post is None or not _feed_records(
                connection, user_id, post_id=post_id, limit=1
            ):
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Post not found",
                )
            if parent_comment_id is not None:
                cursor.execute(
                    """
                    SELECT id FROM deng_link_post_comments
                    WHERE id = %s AND post_id = %s
                    """,
                    (parent_comment_id, post_id),
                )
                if cursor.fetchone() is None:
                    raise HTTPException(
                        status_code=status.HTTP_404_NOT_FOUND,
                        detail="Parent comment not found on this post",
                    )
            cursor.execute(
                """
                INSERT INTO deng_link_post_comments
                    (post_id, author_id, parent_id, media_url, content)
                VALUES (%s, %s, %s, %s, %s)
                """,
                (post_id, user_id, parent_comment_id, media_url, content),
            )
            comment_id = cursor.lastrowid
            cursor.execute(
                "SELECT COUNT(*) FROM deng_link_post_comments WHERE post_id = %s",
                (post_id,),
            )
            comments_count = cursor.fetchone()[0]
        connection.commit()
    except HTTPException:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to add comment",
        ) from exc
    comment = _comment_record(connection, comment_id)
    result = {"comment": comment, "comments_count": comments_count}
    await connection_manager.broadcast(
        {"type": "new_comment", "post_id": post_id, **result},
        recipient_id=_post_audience(connection, post_id),
    )
    return result


@app.post("/comments/{comment_id}/reaction")
async def set_comment_reaction(
    comment_id: int,
    payload: CommentReactionRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT post_id FROM deng_link_post_comments
                WHERE id = %s FOR UPDATE
                """,
                (comment_id,),
            )
            comment = cursor.fetchone()
            if comment is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Comment not found",
                )
            cursor.execute(
                """
                SELECT reaction FROM deng_link_comment_reactions
                WHERE comment_id = %s AND user_id = %s FOR UPDATE
                """,
                (comment_id, user_id),
            )
            current = cursor.fetchone()
            if current is not None and current["reaction"] == payload.reaction:
                cursor.execute(
                    """
                    DELETE FROM deng_link_comment_reactions
                    WHERE comment_id = %s AND user_id = %s
                    """,
                    (comment_id, user_id),
                )
                reaction = None
            else:
                cursor.execute(
                    """
                    INSERT INTO deng_link_comment_reactions
                        (comment_id, user_id, reaction)
                    VALUES (%s, %s, %s)
                    ON DUPLICATE KEY UPDATE reaction = VALUES(reaction)
                    """,
                    (comment_id, user_id, payload.reaction),
                )
                reaction = payload.reaction
            cursor.execute(
                """
                SELECT reaction, COUNT(*) AS reaction_count
                FROM deng_link_comment_reactions
                WHERE comment_id = %s GROUP BY reaction
                """,
                (comment_id,),
            )
            reactions = {
                row["reaction"]: int(row["reaction_count"])
                for row in cursor.fetchall()
            }
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update comment reaction",
        ) from exc
    result = {
        "comment_id": comment_id,
        "user_id": user_id,
        "reaction": reaction,
        "reactions": reactions,
    }
    await connection_manager.broadcast(
        {
            "type": "comment_reaction",
            "post_id": comment["post_id"],
            **result,
        },
        recipient_id=_post_audience(connection, comment["post_id"]),
    )
    return result


@app.put("/comments/{comment_id}")
async def update_post_comment(
    comment_id: int,
    payload: CommentRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    content = payload.content.strip()
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Comment cannot be empty",
        )
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT c.post_id, c.author_id, p.author_id AS post_author_id
                FROM deng_link_post_comments c
                JOIN deng_link_posts p ON p.id = c.post_id
                WHERE c.id = %s FOR UPDATE
                """,
                (comment_id,),
            )
            comment = cursor.fetchone()
            if comment is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Comment not found")
            if comment["author_id"] != user_id:
                raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="You can only edit your own comments")
            post_id = comment["post_id"]
            audience = _post_audience(connection, post_id)
            cursor.execute(
                "UPDATE deng_link_post_comments SET content = %s, edited_at = NOW() WHERE id = %s",
                (content, comment_id),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update comment",
        ) from exc
    updated_comment = _comment_record(connection, comment_id)
    if updated_comment is None:
        raise HTTPException(status_code=status.HTTP_500_INTERNAL_SERVER_ERROR, detail="Updated comment could not be loaded")
    await connection_manager.broadcast(
        {"type": "comment_updated", "post_id": post_id, "comment": updated_comment},
        recipient_id=audience,
    )
    return updated_comment


@app.delete("/comments/{comment_id}")
async def delete_post_comment(
    comment_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT c.post_id, c.author_id, c.media_url
                FROM deng_link_post_comments c
                JOIN deng_link_posts p ON p.id = c.post_id
                WHERE c.id = %s FOR UPDATE
                """,
                (comment_id,),
            )
            comment = cursor.fetchone()
            if comment is None:
                raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="Comment not found")
            if comment["author_id"] != user_id:
                raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="You can only delete your own comments")
            post_id = comment["post_id"]
            audience = _post_audience(connection, post_id)
            cursor.execute(
                """
                UPDATE deng_link_post_comments SET parent_id = NULL
                WHERE parent_id = %s
                """,
                (comment_id,),
            )
            cursor.execute(
                "DELETE FROM deng_link_comment_reactions WHERE comment_id = %s",
                (comment_id,),
            )
            cursor.execute("DELETE FROM deng_link_post_comments WHERE id = %s", (comment_id,))
            cursor.execute(
                "SELECT COUNT(*) AS comments_count FROM deng_link_post_comments WHERE post_id = %s",
                (post_id,),
            )
            comments_count = cursor.fetchone()["comments_count"]
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to delete comment",
        ) from exc
    _delete_uploaded_media(comment["media_url"])
    await connection_manager.broadcast(
        {
            "type": "comment_deleted",
            "post_id": post_id,
            "comment_id": comment_id,
            "comments_count": comments_count,
        },
        recipient_id=audience,
    )
    return {"deleted": True, "comment_id": comment_id, "comments_count": comments_count}


class MessageRequest(BaseModel):
    to_user_id: int = Field(gt=0)
    content: str = Field(min_length=1, max_length=5000)


def _users_are_blocked(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> bool:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT 1 FROM deng_link_user_blocks
            WHERE (blocker_id = %s AND blocked_id = %s)
               OR (blocker_id = %s AND blocked_id = %s)
            LIMIT 1
            """,
            (user_id, other_id, other_id, user_id),
        )
        return cursor.fetchone() is not None


def _require_not_blocked(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> None:
    if user_id != other_id and _users_are_blocked(connection, user_id, other_id):
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="User not found",
        )


def _require_friendship(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> None:
    _require_not_blocked(connection, user_id, other_id)
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT id FROM deng_link_friendships
            WHERE status = 'accepted'
              AND ((requester_id = %s AND addressee_id = %s)
                   OR (requester_id = %s AND addressee_id = %s))
            LIMIT 1
            """,
            (user_id, other_id, other_id, user_id),
        )
        if cursor.fetchone() is None:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Messaging and calls are available to friends",
            )


def _is_verification_chat(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> bool:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT 1 FROM deng_link_verification_instruction_messages
            WHERE (user_id = %s AND admin_id = %s)
               OR (user_id = %s AND admin_id = %s)
            LIMIT 1
            """,
            (user_id, other_id, other_id, user_id),
        )
        return cursor.fetchone() is not None


def _require_friendship_or_verification_chat(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> None:
    try:
        _require_friendship(connection, user_id, other_id)
    except HTTPException as exc:
        if exc.status_code != status.HTTP_403_FORBIDDEN or not _is_verification_chat(
            connection,
            user_id,
            other_id,
        ):
            raise


def _require_message_user(
    connection: pymysql.Connection,
    current_user: int,
    other_user: int,
) -> None:
    if current_user == other_user:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="You cannot message yourself",
        )
    with connection.cursor() as cursor:
        cursor.execute("SELECT id FROM users WHERE id = %s", (other_user,))
        user = cursor.fetchone()
    if user is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="User not found",
        )
    _require_not_blocked(connection, current_user, other_user)


def _is_missing_column_error(error: pymysql.MySQLError) -> bool:
    return bool(error.args) and error.args[0] == 1054


def _serialize_message_timestamp(value: Any) -> str | None:
    if value is None:
        return None
    if isinstance(value, datetime):
        return _utc_timestamp_string(value)
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, str):
        return _utc_timestamp_string(value)
    return str(value)


def _database_bool(value: Any) -> bool:
    if isinstance(value, str):
        return value.strip().lower() in {"1", "true", "yes"}
    return bool(value)


def _serialize_message(message: dict[str, Any]) -> dict[str, Any]:
    for field in ("created_at", "delivered_at", "read_at", "expires_at"):
        message[field] = _serialize_message_timestamp(message.get(field))
    media_size = message.get("media_size")
    if (
        message.get("message_type") == "voice"
        and message.get("duration_seconds") is None
        and isinstance(media_size, int)
        and media_size > 44
    ):
        message["duration_seconds"] = max(
            0,
            round((media_size - 44) / (44_100 * 2)),
        )
    metadata = message.get("call_metadata")
    if isinstance(metadata, str):
        try:
            metadata = json.loads(metadata)
        except json.JSONDecodeError:
            logger.warning("Ignoring malformed call metadata on message %s", message.get("id"))
            metadata = None
    if isinstance(metadata, dict):
        message["call_metadata"] = metadata
        message["message_type"] = "call_log"
    message["is_deleted_by_user"] = bool(message.get("is_deleted_by_user", False))
    message["unsent_after_window"] = bool(message.get("unsent_after_window", False))
    message["deleted_for_sender"] = bool(message.get("deleted_for_sender", False))
    message["deleted_for_recipient"] = bool(
        message.get("deleted_for_recipient", False)
    )
    if message["unsent_after_window"]:
        message["content"] = None
    return message


def _message_record(
    connection: pymysql.Connection,
    message_id: int,
) -> dict[str, Any] | None:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
            SELECT m.id, m.sender_id, m.recipient_id, m.content, m.media_url,
                   m.message_type, m.media_type, m.media_size, m.call_metadata,
                   m.created_at, m.delivered_at, m.read_at,
                   m.expires_at,
                   m.is_deleted_by_user, m.unsent_after_window,
                   m.deleted_for_sender, m.deleted_for_recipient,
                   COALESCE(u.full_name, 'Deng Link member') AS sender_name,
                   u.profile_photo AS sender_profile_photo
            FROM deng_link_messages m
            LEFT JOIN users u ON u.id = m.sender_id
            WHERE m.id = %s
            """,
                (message_id,),
            )
            message = cursor.fetchone()
    except pymysql.MySQLError as exc:
        if not _is_missing_column_error(exc):
            raise
        logger.warning(
            "Loading message %s without optional receipt and expiry columns: %s",
            message_id,
            exc,
        )
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT m.id, m.sender_id, m.recipient_id, m.content, m.media_url,
                       CASE WHEN m.media_url IS NULL THEN 'text' ELSE 'media' END
                           AS message_type,
                       NULL AS media_type, NULL AS media_size,
                       NULL AS call_metadata, m.created_at,
                       NULL AS delivered_at, NULL AS read_at, NULL AS expires_at,
                       FALSE AS is_deleted_by_user,
                       FALSE AS unsent_after_window,
                       FALSE AS deleted_for_sender,
                       FALSE AS deleted_for_recipient,
                       COALESCE(u.full_name, 'Deng Link member') AS sender_name,
                       u.profile_photo AS sender_profile_photo
                FROM deng_link_messages m
                LEFT JOIN users u ON u.id = m.sender_id
                WHERE m.id = %s
                """,
                (message_id,),
            )
            message = cursor.fetchone()
    if message is not None:
        _serialize_message(message)
    return message


def _conversation_pair(user_id: int, other_id: int) -> tuple[int, int]:
    return (user_id, other_id) if user_id < other_id else (other_id, user_id)


CHAT_SETTINGS_DEFAULTS: dict[str, Any] = {
    "read_receipts": True,
    "typing_indicator": True,
    "pin_messages": True,
    "auto_save_photos": False,
    "restricted": False,
    "biometric_unlock": False,
    "pinned_message_ids": [],
}


def _chat_preferences(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> tuple[dict[str, Any], bool]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT preferences_json, chat_lock_hash
            FROM deng_link_chat_preferences
            WHERE user_id = %s AND peer_id = %s
            """,
            (user_id, other_id),
        )
        row = cursor.fetchone()
    if row is None:
        return dict(CHAT_SETTINGS_DEFAULTS), False
    try:
        stored = json.loads(row["preferences_json"])
    except (TypeError, json.JSONDecodeError) as exc:
        logger.exception("Stored chat preferences are invalid")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Chat settings could not be loaded",
        ) from exc
    if not isinstance(stored, dict):
        logger.error("Stored chat preferences are not a JSON object")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Chat settings could not be loaded",
        )
    settings = dict(CHAT_SETTINGS_DEFAULTS)
    settings.update(
        {key: value for key, value in stored.items() if key in CHAT_SETTINGS_DEFAULTS}
    )
    return settings, row.get("chat_lock_hash") is not None


def _conversation_duration(
    connection: pymysql.Connection,
    user_id: int,
    other_id: int,
) -> int | None:
    low_id, high_id = _conversation_pair(user_id, other_id)
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT duration_seconds FROM deng_link_conversation_settings
            WHERE user_low_id = %s AND user_high_id = %s
            """,
            (low_id, high_id),
        )
        setting = cursor.fetchone()
    return setting[0] if setting is not None else None


@app.get("/messages/{other_id}/settings")
def get_chat_settings(
    other_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    _require_friendship_or_verification_chat(connection, user_id, other_id)
    settings, has_chat_lock = _chat_preferences(connection, user_id, other_id)
    return {"settings": settings, "has_chat_lock": has_chat_lock}


@app.put("/messages/{other_id}/settings")
def update_chat_settings(
    other_id: int,
    payload: ChatSettingsUpdateRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    _require_friendship(connection, user_id, other_id)
    updates = payload.model_dump(exclude_unset=True)
    if not updates or any(value is None for value in updates.values()):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Provide at least one valid chat setting",
        )
    pinned_ids = updates.get("pinned_message_ids")
    if pinned_ids is not None and any(message_id <= 0 for message_id in pinned_ids):
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Pinned message IDs must be positive",
        )
    if pinned_ids:
        placeholders = ", ".join(["%s"] * len(pinned_ids))
        with connection.cursor() as cursor:
            cursor.execute(
                f"""
                SELECT id FROM deng_link_messages
                WHERE id IN ({placeholders})
                  AND ((sender_id = %s AND recipient_id = %s)
                       OR (sender_id = %s AND recipient_id = %s))
                """,
                (*pinned_ids, user_id, other_id, other_id, user_id),
            )
            matching_ids = {row[0] for row in cursor.fetchall()}
        if matching_ids != set(pinned_ids):
            raise HTTPException(
                status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
                detail="Pinned messages must belong to this conversation",
            )
    settings, _ = _chat_preferences(connection, user_id, other_id)
    settings.update(updates)
    if settings["restricted"]:
        settings["read_receipts"] = False
        settings["typing_indicator"] = False
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_chat_preferences
                    (user_id, peer_id, preferences_json)
                VALUES (%s, %s, %s)
                ON DUPLICATE KEY UPDATE
                    preferences_json = VALUES(preferences_json)
                """,
                (user_id, other_id, json.dumps(settings)),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update chat settings",
        ) from exc
    return {"settings": settings}


@app.put("/messages/{other_id}/lock")
def set_chat_lock(
    other_id: int,
    payload: ChatLockRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, bool]:
    _require_friendship(connection, user_id, other_id)
    if not payload.passcode.strip() or len(payload.passcode.encode("utf-8")) > 72:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Chat lock passcode must contain 4 to 72 bytes",
        )
    preferences, _ = _chat_preferences(connection, user_id, other_id)
    preferences["biometric_unlock"] = False
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_chat_preferences
                    (user_id, peer_id, preferences_json, chat_lock_hash)
                VALUES (%s, %s, %s, %s)
                ON DUPLICATE KEY UPDATE
                    preferences_json = VALUES(preferences_json),
                    chat_lock_hash = VALUES(chat_lock_hash)
                """,
                (
                    user_id,
                    other_id,
                    json.dumps(preferences),
                    password_context.hash(payload.passcode),
                ),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to enable chat lock",
        ) from exc
    return {"has_chat_lock": True}


@app.post("/messages/{other_id}/unlock")
def verify_chat_lock(
    other_id: int,
    payload: ChatLockRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, bool]:
    _require_friendship(connection, user_id, other_id)
    if len(payload.passcode.encode("utf-8")) > 72:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Chat lock passcode must contain 4 to 72 bytes",
        )
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT chat_lock_hash FROM deng_link_chat_preferences
            WHERE user_id = %s AND peer_id = %s
            """,
            (user_id, other_id),
        )
        row = cursor.fetchone()
    if row is None or not row[0]:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="Chat lock is not enabled",
        )
    if not password_context.verify(payload.passcode, row[0]):
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Incorrect chat lock passcode",
        )
    return {"unlocked": True}


@app.delete("/messages/{other_id}/lock")
def remove_chat_lock(
    other_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, bool]:
    _require_friendship(connection, user_id, other_id)
    try:
        preferences, _ = _chat_preferences(connection, user_id, other_id)
        preferences["biometric_unlock"] = False
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE deng_link_chat_preferences
                SET chat_lock_hash = NULL, preferences_json = %s
                WHERE user_id = %s AND peer_id = %s
                """,
                (json.dumps(preferences), user_id, other_id),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to remove chat lock",
        ) from exc
    return {"has_chat_lock": False}


@app.delete("/messages/{other_id}/conversation")
def delete_conversation(
    other_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    _require_message_user(connection, user_id, other_id)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE deng_link_messages SET deleted_for_sender = TRUE
                WHERE sender_id = %s AND recipient_id = %s
                """,
                (user_id, other_id),
            )
            deleted_count = cursor.rowcount
            cursor.execute(
                """
                UPDATE deng_link_messages SET deleted_for_recipient = TRUE
                WHERE sender_id = %s AND recipient_id = %s
                """,
                (other_id, user_id),
            )
            deleted_count += cursor.rowcount
            cursor.execute(
                """
                DELETE FROM deng_link_chat_preferences
                WHERE user_id = %s AND peer_id = %s
                """,
                (user_id, other_id),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to delete conversation",
        ) from exc
    return {"deleted_count": deleted_count}


@app.get("/users")
@app.get("/connections/suggestions")
def get_users(
    search: str | None = Query(default=None, max_length=100),
    limit: int = Query(default=100, ge=1, le=100),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    query = """
        SELECT u.id, u.full_name, u.phone_or_email, u.profile_photo,
               (COALESCE(u.is_online, FALSE) AND
                u.last_seen_at >= NOW() - INTERVAL 30 SECOND) AS is_online,
               u.last_seen_at AS last_active_at,
               f.id AS request_id, f.status AS friendship_status,
               CASE WHEN f.requester_id = %s THEN 'sent' ELSE 'received' END
                   AS request_direction
        FROM users u
        LEFT JOIN deng_link_friendships f
          ON (f.requester_id = %s AND f.addressee_id = u.id)
          OR (f.requester_id = u.id AND f.addressee_id = %s)
        WHERE u.id != %s
          AND NOT EXISTS (
              SELECT 1 FROM deng_link_user_blocks blocked
              WHERE (blocked.blocker_id = %s AND blocked.blocked_id = u.id)
                 OR (blocked.blocker_id = u.id AND blocked.blocked_id = %s)
          )
    """
    parameters: list[Any] = [
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
        user_id,
    ]
    if search and search.strip():
        query += " AND (u.full_name LIKE %s OR u.phone_or_email LIKE %s)"
        pattern = f"%{search.strip()}%"
        parameters.extend((pattern, pattern))
    query += " ORDER BY u.created_at DESC, u.is_online DESC, u.full_name ASC LIMIT %s"
    parameters.append(limit)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(query, parameters)
        users = cursor.fetchall()
    for user in users:
        user["is_online"] = bool(user["is_online"])
    return {"users": users}


@app.get("/active-users")
def get_active_users(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, list[dict[str, Any]]]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT u.id, u.full_name, u.profile_photo,
                   (COALESCE(u.is_online, FALSE)
                    AND u.last_seen_at >= NOW() - INTERVAL 2 MINUTE)
                       AS is_online,
                   u.last_seen_at AS last_active_at
            FROM users u
            JOIN deng_link_friendships f
              ON (f.requester_id = %s AND f.addressee_id = u.id)
              OR (f.addressee_id = %s AND f.requester_id = u.id)
            WHERE f.status = 'accepted'
              AND u.is_suspended = FALSE
              AND NOT EXISTS (
                  SELECT 1 FROM deng_link_user_blocks blocked
                  WHERE (blocked.blocker_id = %s AND blocked.blocked_id = u.id)
                     OR (blocked.blocker_id = u.id AND blocked.blocked_id = %s)
              )
            ORDER BY is_online DESC, u.full_name ASC, u.id ASC
            """,
            (user_id, user_id, user_id, user_id),
        )
        users = cursor.fetchall() or []
    for user in users:
        user["is_online"] = bool(user.get("is_online"))
        user["last_active_at"] = _serialize_message_timestamp(
            user.get("last_active_at")
        )
    return {"users": users}


@app.get("/friends")
def get_friends(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT u.id, u.full_name, u.phone_or_email, u.profile_photo,
                   (COALESCE(u.is_online, FALSE) AND
                    u.last_seen_at >= NOW() - INTERVAL 2 MINUTE) AS is_online,
                   u.last_seen_at AS last_active_at,
                   f.id AS friendship_id
            FROM deng_link_friendships f
            JOIN users u ON u.id = CASE
                WHEN f.requester_id = %s THEN f.addressee_id
                ELSE f.requester_id
            END
            WHERE f.status = 'accepted'
              AND (f.requester_id = %s OR f.addressee_id = %s)
              AND NOT EXISTS (
                  SELECT 1 FROM deng_link_user_blocks blocked
                  WHERE (blocked.blocker_id = %s AND blocked.blocked_id = u.id)
                     OR (blocked.blocker_id = u.id AND blocked.blocked_id = %s)
              )
            ORDER BY u.is_online DESC, u.full_name ASC
            """,
            (user_id, user_id, user_id, user_id, user_id),
        )
        friends = cursor.fetchall()
    for friend in friends:
        friend["is_online"] = bool(friend["is_online"])
        friend["last_active_at"] = _serialize_message_timestamp(
            friend.get("last_active_at")
        )
    return {"friends": friends}


def _update_block_list_setting(
    cursor: Any,
    user_id: int,
    target_user_id: int,
    *,
    blocked: bool,
) -> None:
    cursor.execute(
        """
        SELECT setting_value FROM deng_link_user_settings
        WHERE user_id = %s AND setting_key = 'block_list'
        FOR UPDATE
        """,
        (user_id,),
    )
    row = cursor.fetchone()
    value = row[0] if row is not None else []
    values = json.loads(value) if isinstance(value, str) else value
    if not isinstance(values, list):
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Blocked user settings are invalid",
        )
    target = str(target_user_id)
    if blocked and target not in values:
        values.append(target)
    elif not blocked:
        values = [entry for entry in values if entry != target]
    cursor.execute(
        """
        INSERT INTO deng_link_user_settings (user_id, setting_key, setting_value)
        VALUES (%s, 'block_list', %s)
        ON DUPLICATE KEY UPDATE setting_value = VALUES(setting_value)
        """,
        (user_id, json.dumps(values)),
    )


@app.get("/users/blocked")
def get_blocked_users(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, list[dict[str, Any]]]:
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT u.id, u.full_name, u.profile_photo, b.created_at
            FROM deng_link_user_blocks b
            JOIN users u ON u.id = b.blocked_id
            WHERE b.blocker_id = %s
            ORDER BY b.created_at DESC, u.full_name ASC
            """,
            (user_id,),
        )
        users = cursor.fetchall()
    for user in users:
        user["created_at"] = user["created_at"].isoformat()
    return {"users": users}


@app.post("/users/{target_user_id}/unfollow")
def unfollow_user(
    target_user_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    if target_user_id == user_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="You cannot unfollow yourself",
        )
    _require_friendship(connection, user_id, target_user_id)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_user_unfollows (user_id, target_user_id)
                VALUES (%s, %s)
                ON DUPLICATE KEY UPDATE user_id = VALUES(user_id)
                """,
                (user_id, target_user_id),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to unfollow user",
        ) from exc
    return {"unfollowed": True, "user_id": target_user_id}


@app.post("/users/{target_user_id}/block")
async def block_user(
    target_user_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    if target_user_id == user_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="You cannot block yourself",
        )
    if get_user_by_id(connection, target_user_id) is None:
        raise HTTPException(
            status_code=status.HTTP_404_NOT_FOUND,
            detail="User not found",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT IGNORE INTO deng_link_user_blocks (blocker_id, blocked_id)
                VALUES (%s, %s)
                """,
                (user_id, target_user_id),
            )
            cursor.execute(
                """
                DELETE FROM deng_link_friendships
                WHERE (requester_id = %s AND addressee_id = %s)
                   OR (requester_id = %s AND addressee_id = %s)
                """,
                (user_id, target_user_id, target_user_id, user_id),
            )
            cursor.execute(
                """
                DELETE FROM deng_link_user_unfollows
                WHERE (user_id = %s AND target_user_id = %s)
                   OR (user_id = %s AND target_user_id = %s)
                """,
                (user_id, target_user_id, target_user_id, user_id),
            )
            _update_block_list_setting(
                cursor,
                user_id,
                target_user_id,
                blocked=True,
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to block user",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "user_blocked",
            "user_id": user_id,
            "blocked_user_id": target_user_id,
        },
        recipient_id={user_id, target_user_id},
    )
    return {"blocked": True, "user_id": target_user_id}


@app.delete("/users/{target_user_id}/block")
def unblock_user(
    target_user_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    if target_user_id == user_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="You cannot unblock yourself",
        )
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                DELETE FROM deng_link_user_blocks
                WHERE blocker_id = %s AND blocked_id = %s
                """,
                (user_id, target_user_id),
            )
            _update_block_list_setting(
                cursor,
                user_id,
                target_user_id,
                blocked=False,
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to unblock user",
        ) from exc
    return {"unblocked": True, "user_id": target_user_id}


async def _mark_messages_delivered(
    connection: pymysql.Connection,
    recipient_id: int,
    sender_id: int | None = None,
) -> None:
    query = """
        SELECT id, sender_id FROM deng_link_messages
        WHERE recipient_id = %s AND delivered_at IS NULL
          AND COALESCE(deleted_for_recipient, FALSE) = FALSE
          AND COALESCE(unsent_after_window, FALSE) = FALSE
          AND NOT EXISTS (
              SELECT 1 FROM deng_link_user_blocks blocked
              WHERE (blocked.blocker_id = deng_link_messages.recipient_id
                     AND blocked.blocked_id = deng_link_messages.sender_id)
                 OR (blocked.blocker_id = deng_link_messages.sender_id
                     AND blocked.blocked_id = deng_link_messages.recipient_id)
          )
    """
    parameters: list[int] = [recipient_id]
    if sender_id is not None:
        query += " AND sender_id = %s"
        parameters.append(sender_id)
    query += " FOR UPDATE"
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(query, parameters)
            pending = cursor.fetchall()
            if not pending:
                connection.commit()
                return
            cursor.execute(
                """
                UPDATE deng_link_messages SET delivered_at = NOW()
                WHERE id IN (""" + ", ".join(["%s"] * len(pending)) + """)
                """,
                [item["id"] for item in pending],
            )
            cursor.execute(
                """
                SELECT sender_id, MAX(delivered_at) AS delivered_at
                FROM deng_link_messages
                WHERE id IN (""" + ", ".join(["%s"] * len(pending)) + """)
                GROUP BY sender_id
                """,
                [item["id"] for item in pending],
            )
            updated = cursor.fetchall()
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        if _is_missing_column_error(exc):
            logger.warning(
                "Skipping message delivery receipt update; optional column is missing: %s",
                exc,
            )
            return
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update message delivery receipts",
        ) from exc
    message_ids: dict[int, list[int]] = defaultdict(list)
    for item in pending:
        message_ids[item["sender_id"]].append(item["id"])
    timestamps = {
        item["sender_id"]: _serialize_message_timestamp(item["delivered_at"])
        for item in updated
    }
    for message_sender, ids in message_ids.items():
        await connection_manager.broadcast(
            {
                "type": "message_receipts",
                "status": "delivered",
                "message_ids": ids,
                "delivered_at": timestamps.get(message_sender),
            },
            recipient_id=message_sender,
        )


@app.get("/conversations", include_in_schema=False)
@app.get("/messages", include_in_schema=False)
@app.get("/messages/conversations")
async def get_conversations(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        await _mark_messages_delivered(connection, user_id)
    except HTTPException as exc:
        connection.rollback()
        logger.warning(
            "Unable to update delivery receipts while loading conversations: %s",
            exc.detail,
        )
    except Exception as exc:
        connection.rollback()
        logger.warning(
            "Unable to update delivery receipts while loading conversations: %s",
            exc,
        )
    conversation_queries = (
        """
        SELECT peers.peer_id AS id,
               peers.peer_id AS peer_id,
               COALESCE(u.full_name, 'Deng Link member') AS full_name,
               u.phone_or_email, u.profile_photo,
               (COALESCE(u.is_online, FALSE) AND
                u.last_seen_at >= NOW() - INTERVAL 2 MINUTE) AS is_online,
               u.last_seen_at AS last_active_at,
               m.id AS last_message_id,
               EXISTS (
                   SELECT 1 FROM deng_link_verification_instruction_messages vi
                   WHERE (vi.user_id = m.sender_id AND vi.admin_id = m.recipient_id)
                      OR (vi.user_id = m.recipient_id AND vi.admin_id = m.sender_id)
               ) AS is_verification_contact,
               (SELECT COUNT(*) FROM deng_link_messages unread
                WHERE unread.sender_id = peers.peer_id
                  AND unread.recipient_id = %s
                  AND unread.read_at IS NULL
                  AND COALESCE(unread.deleted_for_recipient, FALSE) = FALSE
                  AND COALESCE(unread.unsent_after_window, FALSE) = FALSE
                  AND (unread.expires_at IS NULL OR unread.expires_at > NOW())
               ) AS unread_count,
               CASE
                   WHEN COALESCE(m.unsent_after_window, FALSE) = TRUE
                       THEN 'Message unsent'
                   WHEN m.message_type = 'voice' THEN 'Voice note'
                   WHEN m.message_type = 'media'
                       THEN COALESCE(m.content, 'Attachment')
                   ELSE COALESCE(m.content, 'Start a conversation')
               END AS last_message_preview,
               m.created_at AS last_message_at
        FROM (
            SELECT recipient_id AS peer_id
            FROM deng_link_messages WHERE sender_id = %s
            UNION
            SELECT sender_id AS peer_id
            FROM deng_link_messages WHERE recipient_id = %s
            UNION
            SELECT addressee_id AS peer_id
            FROM deng_link_friendships
            WHERE requester_id = %s AND status = 'accepted'
            UNION
            SELECT requester_id AS peer_id
            FROM deng_link_friendships
            WHERE addressee_id = %s AND status = 'accepted'
            UNION
            SELECT CASE WHEN caller_id = %s THEN recipient_id ELSE caller_id END
                AS peer_id
            FROM deng_link_calls
            WHERE caller_id = %s OR recipient_id = %s
        ) peers
        JOIN users u ON u.id = peers.peer_id AND u.is_suspended = FALSE
        LEFT JOIN deng_link_messages m ON m.id = (
            SELECT latest.id
            FROM deng_link_messages latest
            WHERE ((latest.sender_id = %s AND latest.recipient_id = peers.peer_id)
                OR (latest.sender_id = peers.peer_id AND latest.recipient_id = %s))
              AND (
                  (latest.sender_id = %s
                   AND COALESCE(latest.deleted_for_sender, FALSE) = FALSE)
                  OR (latest.recipient_id = %s
                      AND COALESCE(latest.deleted_for_recipient, FALSE) = FALSE)
                  OR COALESCE(latest.unsent_after_window, FALSE) = TRUE
              )
              AND (latest.expires_at IS NULL OR latest.expires_at > NOW()
                   OR COALESCE(latest.unsent_after_window, FALSE) = TRUE)
            ORDER BY latest.created_at DESC, latest.id DESC
            LIMIT 1
        )
        WHERE NOT EXISTS (
            SELECT 1 FROM deng_link_user_blocks blocked
            WHERE (blocked.blocker_id = %s AND blocked.blocked_id = peers.peer_id)
               OR (blocked.blocker_id = peers.peer_id AND blocked.blocked_id = %s)
        )
        ORDER BY m.created_at DESC, m.id DESC
        """,
        """
        SELECT peers.peer_id AS id,
               peers.peer_id AS peer_id,
               COALESCE(u.full_name, 'Deng Link member') AS full_name,
               u.phone_or_email, u.profile_photo,
               (COALESCE(u.is_online, FALSE) AND
                u.last_seen_at >= NOW() - INTERVAL 2 MINUTE) AS is_online,
               u.last_seen_at AS last_active_at,
               m.id AS last_message_id,
               EXISTS (
                   SELECT 1 FROM deng_link_verification_instruction_messages vi
                   WHERE (vi.user_id = m.sender_id AND vi.admin_id = m.recipient_id)
                      OR (vi.user_id = m.recipient_id AND vi.admin_id = m.sender_id)
               ) AS is_verification_contact,
               (SELECT COUNT(*) FROM deng_link_messages unread
                WHERE unread.sender_id = peers.peer_id
                  AND unread.recipient_id = %s
                  AND unread.read_at IS NULL
               ) AS unread_count,
               COALESCE(m.content, 'Start a conversation')
                   AS last_message_preview,
               m.created_at AS last_message_at
        FROM (
            SELECT recipient_id AS peer_id
            FROM deng_link_messages WHERE sender_id = %s
            UNION
            SELECT sender_id AS peer_id
            FROM deng_link_messages WHERE recipient_id = %s
            UNION
            SELECT addressee_id AS peer_id
            FROM deng_link_friendships
            WHERE requester_id = %s AND status = 'accepted'
            UNION
            SELECT requester_id AS peer_id
            FROM deng_link_friendships
            WHERE addressee_id = %s AND status = 'accepted'
            UNION
            SELECT CASE WHEN caller_id = %s THEN recipient_id ELSE caller_id END
                AS peer_id
            FROM deng_link_calls
            WHERE caller_id = %s OR recipient_id = %s
        ) peers
        JOIN users u ON u.id = peers.peer_id AND u.is_suspended = FALSE
        LEFT JOIN deng_link_messages m ON m.id = (
            SELECT latest.id
            FROM deng_link_messages latest
            WHERE ((latest.sender_id = %s AND latest.recipient_id = peers.peer_id)
                OR (latest.sender_id = peers.peer_id AND latest.recipient_id = %s))
            ORDER BY latest.created_at DESC, latest.id DESC
            LIMIT 1
        )
        WHERE NOT EXISTS (
            SELECT 1 FROM deng_link_user_blocks blocked
            WHERE (blocked.blocker_id = %s AND blocked.blocked_id = peers.peer_id)
               OR (blocked.blocker_id = peers.peer_id AND blocked.blocked_id = %s)
        )
        ORDER BY m.created_at DESC, m.id DESC
        """,
    )
    parameters = ((user_id,) * 14, (user_id,) * 12)
    conversations: list[dict[str, Any]] = []
    for query_index, query in enumerate(conversation_queries):
        try:
            with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                cursor.execute(query, parameters[query_index])
                conversations = cursor.fetchall() or []
            break
        except pymysql.MySQLError as exc:
            connection.rollback()
            if not _is_missing_column_error(exc) or query_index == len(
                conversation_queries
            ) - 1:
                logger.exception("Unable to load conversations")
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Unable to load conversations",
                ) from exc
            logger.warning(
                "Retrying conversation query without optional message columns: %s",
                exc,
            )
        except Exception as exc:
            connection.rollback()
            logger.exception("Unexpected error loading conversations")
            raise HTTPException(
                status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                detail="Unable to load conversations",
            ) from exc
    for conversation in conversations:
        conversation["peer_id"] = conversation.get(
            "peer_id", conversation.get("id")
        )
        conversation["user_id"] = conversation.get(
            "user_id", conversation["peer_id"]
        )
        conversation["peer_name"] = (
            str(conversation.get("full_name") or "Deng Link member")
        )
        conversation["peer_avatar"] = conversation.get("profile_photo")
        conversation["avatar_url"] = conversation.get(
            "avatar_url", conversation["peer_avatar"]
        )
        conversation["last_message"] = (
            conversation.get("last_message_preview") or "Start a conversation"
        )
        conversation["unread_count"] = int(conversation.get("unread_count") or 0)
        conversation["updated_at"] = _serialize_message_timestamp(
            conversation.get("last_message_at")
        )
        conversation["full_name"] = (
            str(conversation.get("full_name") or "Deng Link member")
        )
        conversation["phone_or_email"] = conversation.get("phone_or_email") or ""
        conversation["profile_photo"] = conversation.get("profile_photo")
        conversation["is_online"] = _database_bool(
            conversation.get("is_online")
        )
        conversation["last_active_at"] = _serialize_message_timestamp(
            conversation.get("last_active_at")
        )
        conversation["is_verification_contact"] = _database_bool(
            conversation.get("is_verification_contact")
        )
        conversation["last_message_preview"] = (
            conversation.get("last_message_preview") or "Start a conversation"
        )
        conversation["last_message_at"] = _serialize_message_timestamp(
            conversation.get("last_message_at")
        )
    conversations.sort(
        key=lambda item: (
            item["last_message_at"] is not None,
            item["last_message_at"] or "",
        ),
        reverse=True,
    )
    return {"conversations": conversations}


@app.get("/messages/unread-count")
def get_unread_message_count(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    with connection.cursor() as cursor:
        cursor.execute(
            """
            SELECT COUNT(*) FROM deng_link_messages
            WHERE recipient_id = %s AND read_at IS NULL
              AND deleted_for_recipient = FALSE
              AND unsent_after_window = FALSE
              AND (expires_at IS NULL OR expires_at > NOW())
              AND NOT EXISTS (
                  SELECT 1 FROM deng_link_user_blocks blocked
                  WHERE (blocked.blocker_id = deng_link_messages.recipient_id
                         AND blocked.blocked_id = deng_link_messages.sender_id)
                     OR (blocked.blocker_id = deng_link_messages.sender_id
                         AND blocked.blocked_id = deng_link_messages.recipient_id)
              )
            """,
            (user_id,),
        )
        unread_count = int(cursor.fetchone()[0])
    return {"unread_count": unread_count}


@app.get("/notifications")
def get_notifications(
    limit: int = Query(default=100, ge=1, le=200),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT n.id, n.actor_id, n.event_type, n.target_id, n.detail,
                       n.created_at, n.read_at, u.full_name AS actor_name
                FROM deng_link_notifications n
                LEFT JOIN users u ON u.id = n.actor_id
                WHERE n.recipient_id = %s
                  AND n.event_type IN (
                      'post_like', 'post_comment', 'post_mention', 'post_tag',
                      'friend_accepted', 'verification_payment_details'
                  )
                ORDER BY n.created_at IS NULL ASC, n.created_at DESC, n.id DESC
                LIMIT %s
                """,
                (user_id, limit),
            )
            notifications = cursor.fetchall() or []
            cursor.execute(
                """
                SELECT COUNT(*) AS unread_count FROM deng_link_notifications
                WHERE recipient_id = %s AND read_at IS NULL
                  AND event_type IN (
                      'post_like', 'post_comment', 'post_mention', 'post_tag',
                      'friend_accepted', 'verification_payment_details'
                  )
                """,
                (user_id,),
            )
            unread_row = cursor.fetchone()
            unread_count = int((unread_row or {}).get("unread_count") or 0)
    except pymysql.MySQLError as exc:
        if exc.args and exc.args[0] in {1054, 1146}:
            logger.warning(
                "Notifications schema is unavailable; returning an empty list: %s",
                exc,
            )
            return {"notifications": [], "unread_count": 0}
        logger.exception("Unable to load notifications")
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load notifications",
        ) from exc
    for notification in notifications:
        created_at = notification.get("created_at")
        read_at = notification.get("read_at")
        notification["created_at"] = (
            created_at.isoformat() if hasattr(created_at, "isoformat") else created_at
        )
        notification["read_at"] = (
            read_at.isoformat() if hasattr(read_at, "isoformat") else read_at
        )
    return {"notifications": notifications, "unread_count": unread_count}


@app.post("/notifications/read")
def mark_notifications_read(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, int]:
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                UPDATE deng_link_notifications
                SET read_at = NOW()
                WHERE recipient_id = %s AND read_at IS NULL
                  AND event_type IN (
                      'post_like', 'post_comment', 'post_mention', 'post_tag',
                      'friend_accepted', 'verification_payment_details'
                  )
                """,
                (user_id,),
            )
            read_count = cursor.rowcount
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update notifications",
        ) from exc
    return {"read_count": read_count}


@app.get("/messages/{other_id}/timer")
def get_conversation_timer(
    other_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    _require_message_user(connection, user_id, other_id)
    return {"duration_seconds": _conversation_duration(connection, user_id, other_id)}


@app.put("/messages/{other_id}/timer")
async def update_conversation_timer(
    other_id: int,
    payload: ConversationTimerRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    _require_friendship(connection, user_id, other_id)
    low_id, high_id = _conversation_pair(user_id, other_id)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_conversation_settings
                    (user_low_id, user_high_id, duration_seconds, updated_by)
                VALUES (%s, %s, %s, %s)
                ON DUPLICATE KEY UPDATE
                    duration_seconds = VALUES(duration_seconds),
                    updated_by = VALUES(updated_by)
                """,
                (low_id, high_id, payload.duration_seconds, user_id),
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update disappearing message settings",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "conversation_timer_updated",
            "user_low_id": low_id,
            "user_high_id": high_id,
            "duration_seconds": payload.duration_seconds,
        },
        recipient_id={user_id, other_id},
    )
    return {"duration_seconds": payload.duration_seconds}


@app.get("/admin/audit-messages")
def get_audit_messages(
    limit: int = Query(default=500, ge=1, le=500),
    before_id: int | None = Query(default=None, gt=0),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    require_founder(connection, user_id)
    message_query = """
        SELECT m.id, 'message' AS record_type,
               m.sender_id, COALESCE(sender.full_name,
                   CONCAT('Deleted user #', m.sender_id)) AS sender_name,
               m.recipient_id, COALESCE(recipient.full_name,
                   CONCAT('Deleted user #', m.recipient_id)) AS recipient_name,
               m.content, m.media_url, m.message_type, m.created_at,
               m.expires_at, m.delivered_at, m.read_at,
               m.is_deleted_by_user, m.unsent_after_window,
               CASE
                   WHEN m.unsent_after_window = TRUE THEN 'unsent'
                   WHEN m.is_deleted_by_user = TRUE THEN 'deleted'
                   WHEN m.expires_at IS NOT NULL AND m.expires_at <= NOW()
                       THEN 'expired'
                   WHEN m.read_at IS NOT NULL THEN 'read'
                   WHEN m.delivered_at IS NOT NULL THEN 'delivered'
                   ELSE 'sent'
               END AS status,
               NULL AS alert_type
        FROM deng_link_messages m
        LEFT JOIN users sender ON sender.id = m.sender_id
        LEFT JOIN users recipient ON recipient.id = m.recipient_id
    """
    alert_query = """
        SELECT a.id, 'security_alert' AS record_type,
               a.user_id AS sender_id,
               COALESCE(account.full_name,
                   CONCAT('Deleted user #', a.user_id)) AS sender_name,
               NULL AS recipient_id, 'Deng Link Security' AS recipient_name,
               a.detail AS content, NULL AS media_url,
               'security_alert' AS message_type, a.created_at,
               NULL AS expires_at, NULL AS delivered_at, NULL AS read_at,
               FALSE AS is_deleted_by_user, FALSE AS unsent_after_window,
               'alert' AS status, a.alert_type
        FROM deng_link_security_alerts a
        LEFT JOIN users account ON account.id = a.user_id
    """
    message_parameters: list[Any] = []
    alert_parameters: list[Any] = []
    if before_id is not None:
        message_query += " WHERE m.id < %s"
        alert_query += " WHERE a.id < %s"
        message_parameters.append(before_id)
        alert_parameters.append(before_id)
    query = f"""
        SELECT * FROM (
            {message_query}
            UNION ALL
            {alert_query}
        ) AS audit_records
        ORDER BY created_at DESC, id DESC
        LIMIT %s
    """
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(query, [*message_parameters, *alert_parameters, limit])
        messages = cursor.fetchall()
    for message in messages:
        message["created_at"] = message["created_at"].isoformat()
        message["expires_at"] = (
            message["expires_at"].isoformat()
            if message["expires_at"] is not None
            else None
        )
        message["delivered_at"] = (
            message["delivered_at"].isoformat()
            if message["delivered_at"] is not None
            else None
        )
        message["read_at"] = (
            message["read_at"].isoformat()
            if message["read_at"] is not None
            else None
        )
        message["media_preview"] = message["media_url"]
        message["is_deleted_by_user"] = bool(message["is_deleted_by_user"])
        message["unsent_after_window"] = bool(message["unsent_after_window"])
    return {"messages": messages}


@app.get("/friends/requests")
@app.get("/connections/requests")
def get_friend_requests(
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT f.id AS request_id, u.id AS user_id, u.full_name,
                   u.phone_or_email, u.profile_photo,
                   (COALESCE(u.is_online, FALSE) AND
                    u.last_seen_at >= NOW() - INTERVAL 30 SECOND) AS is_online,
                   u.last_seen_at AS last_active_at, f.created_at
            FROM deng_link_friendships f
            JOIN users u ON u.id = f.requester_id
            WHERE f.addressee_id = %s AND f.status = 'pending'
            ORDER BY f.created_at DESC
            """,
            (user_id,),
        )
        requests = cursor.fetchall()
    for request in requests:
        request["created_at"] = request["created_at"].isoformat()
        request["is_online"] = bool(request["is_online"])
    return {"requests": requests}


@app.post("/friends/request/{user_id}", status_code=status.HTTP_201_CREATED)
@app.post("/connections/request/{user_id}", status_code=status.HTTP_201_CREATED)
async def send_friend_request(
    user_id: int,
    current_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if user_id == current_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="You cannot send a friend request to yourself",
        )
    if get_user_by_id(connection, user_id) is None:
        raise HTTPException(status_code=status.HTTP_404_NOT_FOUND, detail="User not found")
    _require_not_blocked(connection, current_id, user_id)
    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
        cursor.execute(
            """
            SELECT id, status FROM deng_link_friendships
            WHERE (requester_id = %s AND addressee_id = %s)
               OR (requester_id = %s AND addressee_id = %s)
            LIMIT 1
            """,
            (current_id, user_id, user_id, current_id),
        )
        existing = cursor.fetchone()
    if existing is not None:
        detail = "You are already friends" if existing["status"] == "accepted" else "Request already exists"
        raise HTTPException(status_code=status.HTTP_409_CONFLICT, detail=detail)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_friendships (requester_id, addressee_id)
                VALUES (%s, %s)
                """,
                (current_id, user_id),
            )
            request_id = cursor.lastrowid
            _insert_notification(
                cursor,
                user_id,
                current_id,
                "friend_request",
                request_id,
                "You received a connection request.",
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send friend request",
        ) from exc

    await connection_manager.broadcast(
        {
            "type": "friend_request",
            "request_id": request_id,
            "user_id": current_id,
        },
        recipient_id=user_id,
    )
    return {"request_id": request_id, "status": "pending"}


@app.post("/friends/accept/{request_id}")
@app.post("/connections/accept/{request_id}")
async def accept_friend_request(
    request_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT requester_id, addressee_id
                FROM deng_link_friendships
                WHERE id = %s AND addressee_id = %s AND status = 'pending'
                FOR UPDATE
                """,
                (request_id, user_id),
            )
            request = cursor.fetchone()
            if request is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Friend request not found",
                )
            cursor.execute(
                "UPDATE deng_link_friendships SET status = 'accepted' WHERE id = %s",
                (request_id,),
            )
            _insert_notification(
                cursor,
                request["requester_id"],
                user_id,
                "friend_accepted",
                request_id,
                "Your connection request was accepted.",
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to accept friend request",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "friend_accepted",
            "request_id": request_id,
            "user_id": user_id,
        },
        recipient_id={request["requester_id"], user_id},
    )
    return {"request_id": request_id, "status": "accepted"}


@app.post("/friends/decline/{req_id}")
@app.post("/connections/decline/{req_id}")
async def decline_friend_request(
    req_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT requester_id FROM deng_link_friendships
                WHERE id = %s AND addressee_id = %s AND status = 'pending'
                FOR UPDATE
                """,
                (req_id, user_id),
            )
            request = cursor.fetchone()
            if request is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Link request not found",
                )
            requester_id = request[0]
            cursor.execute(
                "DELETE FROM deng_link_friendships WHERE id = %s",
                (req_id,),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to decline Link request",
        ) from exc
    await connection_manager.broadcast(
        {"type": "friend_declined", "request_id": req_id, "user_id": user_id},
        recipient_id={requester_id, user_id},
    )
    return {"request_id": req_id, "status": "declined"}


@app.delete("/friends/{friend_id}")
async def remove_friend(
    friend_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if friend_id == user_id:
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="You cannot remove yourself",
        )
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id FROM deng_link_friendships
                WHERE status = 'accepted'
                  AND ((requester_id = %s AND addressee_id = %s)
                    OR (requester_id = %s AND addressee_id = %s))
                FOR UPDATE
                """,
                (user_id, friend_id, friend_id, user_id),
            )
            friendship = cursor.fetchone()
            if friendship is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Friendship not found",
                )
            cursor.execute(
                "DELETE FROM deng_link_friendships WHERE id = %s",
                (friendship["id"],),
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to remove friend",
        ) from exc
    await connection_manager.broadcast(
        {"type": "friend_removed", "user_id": user_id, "friend_id": friend_id},
        recipient_id={user_id, friend_id},
    )
    return {"removed": True, "friend_id": friend_id}


async def _get_messages(
    other_id: int,
    limit: int = Query(default=200, ge=1, le=500),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    _require_message_user(connection, user_id, other_id)
    await _mark_messages_delivered(connection, user_id, other_id)
    conversation_filter = """
        WHERE ((m.sender_id = %s AND m.recipient_id = %s)
           OR (m.sender_id = %s AND m.recipient_id = %s))
    """
    visible_filter = """
        AND (
            (m.sender_id = %s
             AND COALESCE(m.deleted_for_sender, FALSE) = FALSE)
            OR (m.recipient_id = %s
                AND COALESCE(m.deleted_for_recipient, FALSE) = FALSE)
            OR COALESCE(m.unsent_after_window, FALSE) = TRUE
        )
        AND (
            m.expires_at IS NULL OR m.expires_at > NOW()
            OR COALESCE(m.unsent_after_window, FALSE) = TRUE
        )
    """
    query_variants = (
        (
            """
                SELECT m.id, m.sender_id, m.recipient_id, m.content, m.media_url,
                       m.message_type, m.media_type, m.media_size, m.call_metadata,
                       m.created_at, m.delivered_at, m.read_at,
                       m.expires_at, m.is_deleted_by_user,
                       m.unsent_after_window, m.deleted_for_sender,
                       m.deleted_for_recipient,
                       COALESCE(u.full_name, 'Deng Link member') AS sender_name,
                       u.profile_photo AS sender_profile_photo
                FROM deng_link_messages m
                LEFT JOIN users u ON u.id = m.sender_id
            """ + conversation_filter + visible_filter + """
                ORDER BY m.created_at DESC, m.id DESC
                LIMIT %s
            """,
            (user_id, other_id, other_id, user_id, user_id, user_id, limit),
        ),
        (
            """
                SELECT m.id, m.sender_id, m.recipient_id, m.content, m.media_url,
                       m.message_type, m.media_type, m.media_size,
                       NULL AS call_metadata,
                       m.created_at, NULL AS delivered_at,
                       NULL AS read_at, m.expires_at, m.is_deleted_by_user,
                       m.unsent_after_window, m.deleted_for_sender,
                       m.deleted_for_recipient,
                       COALESCE(u.full_name, 'Deng Link member') AS sender_name,
                       u.profile_photo AS sender_profile_photo
                FROM deng_link_messages m
                LEFT JOIN users u ON u.id = m.sender_id
            """ + conversation_filter + visible_filter + """
                ORDER BY m.created_at DESC, m.id DESC
                LIMIT %s
            """,
            (user_id, other_id, other_id, user_id, user_id, user_id, limit),
        ),
        (
            """
                SELECT m.id, m.sender_id, m.recipient_id, m.content, m.media_url,
                       CASE WHEN m.media_url IS NULL THEN 'text' ELSE 'media' END
                           AS message_type,
                       NULL AS media_type, NULL AS media_size,
                       NULL AS call_metadata, m.created_at,
                       NULL AS delivered_at, NULL AS read_at, NULL AS expires_at,
                       FALSE AS is_deleted_by_user,
                       FALSE AS unsent_after_window,
                       FALSE AS deleted_for_sender,
                       FALSE AS deleted_for_recipient,
                       COALESCE(u.full_name, 'Deng Link member') AS sender_name,
                       u.profile_photo AS sender_profile_photo
                FROM deng_link_messages m
                LEFT JOIN users u ON u.id = m.sender_id
            """ + conversation_filter + """
            ORDER BY m.created_at DESC, m.id DESC
                LIMIT %s
            """,
            (user_id, other_id, other_id, user_id, limit),
        ),
    )
    messages: list[dict[str, Any]] = []
    for query_index, (query, parameters) in enumerate(query_variants):
        try:
            with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                cursor.execute(query, parameters)
                messages = list(cursor.fetchall())
            break
        except pymysql.MySQLError as exc:
            connection.rollback()
            if not _is_missing_column_error(exc):
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Unable to load messages",
                ) from exc
            if query_index == len(query_variants) - 1:
                raise HTTPException(
                    status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
                    detail="Message table is missing required columns",
                ) from exc
            logger.warning(
                "Retrying conversation query without optional columns: %s", exc
            )
    messages.reverse()
    for message in messages:
        _serialize_message(message)
    return {"messages": messages}


@app.get("/messages/{other_id}")
async def get_messages(
    other_id: int,
    limit: int = Query(default=200, ge=1, le=500),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        return await _get_messages(other_id, limit, user_id, connection)
    except HTTPException:
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to load messages",
        ) from exc
    except Exception as exc:
        connection.rollback()
        logger.exception("Unexpected error loading messages")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Unable to load messages",
        ) from exc


@app.post("/messages/{other_id}/read")
async def mark_messages_read(
    other_id: int,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    _require_message_user(connection, user_id, other_id)
    preferences, _ = _chat_preferences(connection, user_id, other_id)
    if not preferences["read_receipts"]:
        return {"updated_count": 0, "read_receipts_enabled": False}
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT id FROM deng_link_messages
                WHERE sender_id = %s AND recipient_id = %s AND read_at IS NULL
                  AND deleted_for_recipient = FALSE
                  AND unsent_after_window = FALSE
                FOR UPDATE
                """,
                (other_id, user_id),
            )
            message_ids = [row[0] for row in cursor.fetchall()]
            if message_ids:
                cursor.execute(
                    """
                    UPDATE deng_link_messages
                    SET delivered_at = COALESCE(delivered_at, NOW()), read_at = NOW()
                    WHERE sender_id = %s AND recipient_id = %s AND read_at IS NULL
                      AND deleted_for_recipient = FALSE
                      AND unsent_after_window = FALSE
                    """,
                    (other_id, user_id),
                )
                cursor.execute(
                    """
                    SELECT MAX(read_at) FROM deng_link_messages
                    WHERE id IN (""" + ", ".join(["%s"] * len(message_ids)) + """)
                    """,
                    message_ids,
                )
                read_at = cursor.fetchone()[0].isoformat()
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to update message read receipts",
        ) from exc
    if message_ids:
        await connection_manager.broadcast(
            {
                "type": "message_receipts",
                "status": "read",
                "message_ids": message_ids,
                "read_at": read_at,
            },
            recipient_id=other_id,
        )
    return {"read_count": len(message_ids)}


@app.delete("/messages/{message_id}")
async def delete_message(
    message_id: int,
    action: Literal["unsend", "delete_for_me"] = Query(default="unsend"),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    try:
        with connection.cursor(pymysql.cursors.DictCursor) as cursor:
            cursor.execute(
                """
                SELECT id, sender_id, recipient_id, is_deleted_by_user,
                       unsent_after_window, deleted_for_sender,
                       deleted_for_recipient
                FROM deng_link_messages WHERE id = %s FOR UPDATE
                """,
                (message_id,),
            )
            message = cursor.fetchone()
            if message is None:
                raise HTTPException(
                    status_code=status.HTTP_404_NOT_FOUND,
                    detail="Message not found",
                )
            is_sender = message["sender_id"] == user_id
            if action == "unsend" and not is_sender:
                raise HTTPException(
                    status_code=status.HTTP_403_FORBIDDEN,
                    detail="Only the sender can unsend a message for everyone",
                )
            if action == "unsend":
                cursor.execute(
                    """
                    UPDATE deng_link_messages
                    SET is_deleted_by_user = TRUE, unsent_after_window = TRUE
                    WHERE id = %s AND sender_id = %s
                    """,
                    (message_id, user_id),
                )
                unsent_after_window = True
            else:
                deleted_column = (
                    "deleted_for_sender" if is_sender else "deleted_for_recipient"
                )
                cursor.execute(
                    f"""
                    UPDATE deng_link_messages
                    SET is_deleted_by_user = TRUE, `{deleted_column}` = TRUE
                    WHERE id = %s
                    """,
                    (message_id,),
                )
                unsent_after_window = False
            recipient_id = message["recipient_id"]
        connection.commit()
    except HTTPException:
        connection.rollback()
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to delete message",
        ) from exc
    await connection_manager.broadcast(
        {
            "type": "message_deleted",
            "message_id": message_id,
            "action": action,
            "unsent_after_window": unsent_after_window,
        },
        recipient_id=(
            {user_id, recipient_id} if action == "unsend" else user_id
        ),
    )
    return {
        "deleted": True,
        "message_id": message_id,
        "action": action,
        "unsent_after_window": unsent_after_window,
    }


async def _send_message(
    payload: MessageRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    _require_message_user(connection, user_id, payload.to_user_id)
    content = payload.content.strip()
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Message cannot be empty",
        )
    duration = _conversation_duration(connection, user_id, payload.to_user_id)
    try:
        with connection.cursor() as cursor:
            try:
                cursor.execute(
                    """
                    INSERT INTO deng_link_messages
                        (sender_id, recipient_id, content, message_type, expires_at)
                    VALUES (%s, %s, %s, 'text', TIMESTAMPADD(SECOND, %s, NOW()))
                    """,
                    (user_id, payload.to_user_id, content, duration),
                )
            except pymysql.MySQLError as exc:
                if not _is_missing_column_error(exc):
                    raise
                logger.warning(
                    "Sending message without optional type and expiry columns: %s",
                    exc,
                )
                cursor.execute(
                    """
                    INSERT INTO deng_link_messages
                        (sender_id, recipient_id, content)
                    VALUES (%s, %s, %s)
                    """,
                    (user_id, payload.to_user_id, content),
                )
            message_id = cursor.lastrowid
            _insert_notification(
                cursor,
                payload.to_user_id,
                user_id,
                "message",
                message_id,
                content[:500],
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send message",
        ) from exc
    message = _message_record(connection, message_id)
    if message is None:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Message was sent but could not be loaded",
        )
    await connection_manager.broadcast(
        {"type": "message", "message": message},
        recipient_id={user_id, payload.to_user_id},
    )
    return message


@app.post("/messages")
async def send_message(
    payload: MessageRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        return await _send_message(payload, user_id, connection)
    except HTTPException:
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send message",
        ) from exc
    except Exception as exc:
        connection.rollback()
        logger.exception("Unexpected error sending message")
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Unable to send message",
        ) from exc


@app.post("/messages/media", status_code=status.HTTP_201_CREATED)
async def send_media_message(
    to_user_id: int = Form(..., gt=0),
    media: UploadFile = File(...),
    content: str | None = Form(default=None, max_length=5000),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
) -> dict[str, Any]:
    _require_message_user(connection, user_id, to_user_id)
    _require_friendship(connection, user_id, to_user_id)
    media_kind, media_content_type, media_content, media_size = (
        _validate_message_media(media)
    )
    filename = f"message_{user_id}_{uuid4().hex}{Path(media.filename or '').suffix.lower()}"
    media_url = (
        _store_uploaded_media(filename, media_content, media_content_type)
        if media_content is not None
        else _store_uploaded_file_stream(
            filename,
            media,
            media_content_type,
            media_size,
        )
    )
    caption = (content or "").strip()
    message_content = caption or {
        "image": "Photo",
        "video": "Video",
        "audio": "Audio",
        "file": "File",
    }[media_kind]
    try:
        duration = _conversation_duration(connection, user_id, to_user_id)
        with connection.cursor() as cursor:
            try:
                cursor.execute(
                    """
                    INSERT INTO deng_link_messages
                        (sender_id, recipient_id, content, media_url, media_type,
                         media_size, message_type, expires_at)
                    VALUES (%s, %s, %s, %s, %s, %s, 'media',
                            TIMESTAMPADD(SECOND, %s, NOW()))
                    """,
                    (
                        user_id,
                        to_user_id,
                        message_content,
                        media_url,
                        media_content_type,
                        media_size,
                        duration,
                    ),
                )
            except pymysql.MySQLError as exc:
                if not _is_missing_column_error(exc):
                    raise
                logger.warning(
                    "Sending attachment without optional message metadata: %s",
                    exc,
                )
                cursor.execute(
                    """
                    INSERT INTO deng_link_messages
                        (sender_id, recipient_id, content, media_url)
                    VALUES (%s, %s, %s, %s)
                    """,
                    (user_id, to_user_id, message_content, media_url),
                )
            message_id = cursor.lastrowid
            _insert_notification(
                cursor,
                to_user_id,
                user_id,
                "message",
                message_id,
                message_content[:500],
            )
        connection.commit()
    except HTTPException:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send message attachment",
        ) from exc

    message = _message_record(connection, message_id)
    if message is None:
        raise HTTPException(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            detail="Attachment was sent but could not be loaded",
        )
    await connection_manager.broadcast(
        {"type": "message", "message": message},
        recipient_id={user_id, to_user_id},
    )
    return message


@app.post("/messages/voice", status_code=status.HTTP_201_CREATED)
async def send_voice_message(
    to_user_id: int = Form(..., gt=0),
    audio: UploadFile = File(...),
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    if to_user_id == user_id:
        raise HTTPException(status_code=status.HTTP_400_BAD_REQUEST, detail="Cannot message yourself")
    _require_friendship(connection, user_id, to_user_id)
    suffix = Path(audio.filename or "").suffix.lower()
    allowed_extensions = {".m4a", ".mp3", ".wav", ".ogg", ".webm", ".aac"}
    if suffix not in allowed_extensions or not (audio.content_type or "").startswith("audio/"):
        raise HTTPException(
            status_code=status.HTTP_415_UNSUPPORTED_MEDIA_TYPE,
            detail="Unsupported voice note format",
        )
    content = audio.file.read(15 * 1024 * 1024 + 1)
    if not content:
        raise HTTPException(
            status_code=status.HTTP_422_UNPROCESSABLE_ENTITY,
            detail="Voice note cannot be empty",
        )
    if len(content) > 15 * 1024 * 1024:
        raise HTTPException(
            status_code=status.HTTP_413_REQUEST_ENTITY_TOO_LARGE,
            detail="Voice note exceeds 15 MB",
        )
    filename = f"voice_{user_id}_{uuid4().hex}{suffix}"
    media_url = _store_uploaded_media(
        filename,
        content,
        audio.content_type or "audio/wav",
    )
    duration = _conversation_duration(connection, user_id, to_user_id)
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO deng_link_messages
                    (sender_id, recipient_id, media_url, message_type,
                     media_type, media_size, expires_at)
                VALUES (%s, %s, %s, 'voice', %s, %s,
                        TIMESTAMPADD(SECOND, %s, NOW()))
                """,
                (
                    user_id,
                    to_user_id,
                    media_url,
                    audio.content_type or "audio/wav",
                    len(content),
                    duration,
                ),
            )
            message_id = cursor.lastrowid
            _insert_notification(
                cursor,
                to_user_id,
                user_id,
                "message",
                message_id,
                "Sent a voice note.",
            )
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        _delete_uploaded_media(media_url)
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to send voice note",
        ) from exc
    message = _message_record(connection, message_id)
    await connection_manager.broadcast(
        {"type": "message", "message": message},
        recipient_id={user_id, to_user_id},
    )
    return message


@app.post("/support/tickets", status_code=status.HTTP_201_CREATED)
@app.post("/support", status_code=status.HTTP_201_CREATED, include_in_schema=False)
def submit_support_request(
    payload: SupportRequest,
    user_id: int = Depends(current_user_id),
    connection: pymysql.Connection = Depends(get_db),
):
    try:
        with connection.cursor() as cursor:
            cursor.execute(
                """
                INSERT INTO support_tickets
                    (user_id, contact, subject, message)
                VALUES (%s, %s, %s, %s)
                """,
                (
                    user_id,
                    (payload.contact or "").strip() or None,
                    payload.subject.strip(),
                    payload.message.strip(),
                ),
            )
            ticket_id = cursor.lastrowid
        connection.commit()
    except pymysql.MySQLError as exc:
        connection.rollback()
        raise HTTPException(
            status_code=status.HTTP_503_SERVICE_UNAVAILABLE,
            detail="Unable to save support request",
        ) from exc
    return {"ticket_id": ticket_id, "status": "received"}


def set_online_status(user_id: int, is_online: bool) -> bool:
    connection = connect_to_mysql()
    try:
        visible_online = is_online
        if is_online:
            with connection.cursor() as cursor:
                cursor.execute(
                    """
                    SELECT COALESCE(show_online, TRUE)
                    FROM deng_link_user_preferences
                    WHERE user_id = %s
                    """,
                    (user_id,),
                )
                preference = cursor.fetchone()
            visible_online = preference is None or bool(preference[0])
        with connection.cursor() as cursor:
            cursor.execute(
                "UPDATE users SET is_online = %s WHERE id = %s",
                (visible_online, user_id),
            )
        connection.commit()
        return visible_online
    finally:
        connection.close()


@app.websocket("/ws/{user_id}")
async def websocket_endpoint(websocket: WebSocket, user_id: int):
    token = websocket.query_params.get("token")
    if not token:
        await websocket.close(code=1008, reason="Bearer token required in token query parameter")
        return
    try:
        authenticated_user_id, session_id = decode_access_token_claims(token)
    except HTTPException:
        await websocket.close(code=1008, reason="Invalid or expired token")
        return
    if authenticated_user_id != user_id:
        await websocket.close(code=1008, reason="Token does not match user_id")
        return

    connection = None
    registered = False
    try:
        connection = connect_to_mysql()
        with connection.cursor() as cursor:
            cursor.execute(
                """
                SELECT u.is_suspended
                FROM deng_link_sessions s
                JOIN users u ON u.id = s.user_id
                WHERE s.session_id = %s AND s.user_id = %s
                  AND s.revoked_at IS NULL
                """,
                (session_id, user_id),
            )
            session = cursor.fetchone()
        if session is None:
            await websocket.close(code=1008, reason="Login session revoked")
            return
        if session[0]:
            await websocket.close(
                code=1008,
                reason="Account suspended for Community Standards violation",
            )
            return
        if get_user_by_id(connection, user_id) is None:
            await websocket.close(code=1008, reason="User not found")
            return
        with connection.cursor() as cursor:
            cursor.execute(
                "UPDATE users SET last_seen_at = NOW() WHERE id = %s",
                (user_id,),
            )
        connection.commit()
        await connection_manager.connect(user_id, websocket)
        registered = True
        online = set_online_status(user_id, True)
        await connection_manager.broadcast(
            {"type": "presence", "user_id": user_id, "is_online": online}
        )
        while True:
            try:
                event = await asyncio.wait_for(
                    websocket.receive_json(),
                    timeout=30,
                )
            except asyncio.TimeoutError:
                break
            if not isinstance(event, dict):
                await websocket.send_json({"type": "error", "detail": "Unsupported event type"})
                continue

            if event.get("type") == "ping":
                with connection.cursor() as cursor:
                    cursor.execute(
                        "UPDATE users SET last_seen_at = NOW() WHERE id = %s",
                        (user_id,),
                    )
                connection.commit()
                await websocket.send_json({"type": "pong"})
                continue

            if event.get("type") in {"live_viewer_join", "live_viewer_leave"}:
                try:
                    broadcast_id = int(event.get("broadcast_id"))
                except (TypeError, ValueError):
                    await websocket.send_json(
                        {"type": "error", "detail": "broadcast_id must be an integer"}
                    )
                    continue
                with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                    cursor.execute(
                        """
                        SELECT host_id FROM deng_link_live_broadcasts
                        WHERE id = %s AND status = 'live'
                        """,
                        (broadcast_id,),
                    )
                    live_broadcast = cursor.fetchone()
                if live_broadcast is None:
                    await websocket.send_json(
                        {"type": "error", "detail": "Live broadcast is not active"}
                    )
                    continue
                if live_broadcast["host_id"] == user_id:
                    continue
                if event["type"] == "live_viewer_join":
                    viewer_count = await connection_manager.join_live(
                        broadcast_id,
                        user_id,
                    )
                else:
                    viewer_count = await connection_manager.leave_live(
                        broadcast_id,
                        user_id,
                    )
                await connection_manager.broadcast(
                    {
                        "type": "live_viewer_count",
                        "broadcast_id": broadcast_id,
                        "viewer_count": viewer_count,
                    }
                )
                await connection_manager.broadcast(
                    {
                        "type": (
                            "live_viewer_joined"
                            if event["type"] == "live_viewer_join"
                            else "live_viewer_left"
                        ),
                        "broadcast_id": broadcast_id,
                        "viewer_id": user_id,
                    },
                    recipient_id=live_broadcast["host_id"],
                )
                continue

            if event.get("type") == "live_signal":
                try:
                    broadcast_id = int(event.get("broadcast_id"))
                except (TypeError, ValueError):
                    await websocket.send_json(
                        {"type": "error", "detail": "broadcast_id must be an integer"}
                    )
                    continue
                action = event.get("action")
                if action not in {"offer", "answer", "ice_candidate"}:
                    await websocket.send_json(
                        {"type": "error", "detail": "Invalid live room signaling event"}
                    )
                    continue
                sdp = event.get("sdp")
                candidate = event.get("candidate")
                sdp_mid = event.get("sdp_mid")
                sdp_mline_index = event.get("sdp_mline_index")
                if (
                    (sdp is not None and (not isinstance(sdp, str) or len(sdp) > 100_000))
                    or (
                        candidate is not None
                        and (not isinstance(candidate, str) or len(candidate) > 4096)
                    )
                    or (sdp_mid is not None and (not isinstance(sdp_mid, str) or len(sdp_mid) > 256))
                    or (
                        sdp_mline_index is not None
                        and (
                            not isinstance(sdp_mline_index, int)
                            or sdp_mline_index < 0
                        )
                    )
                    or (
                        action in {"offer", "answer"}
                        and (not isinstance(sdp, str) or not sdp)
                    )
                    or (
                        action == "ice_candidate"
                        and (not isinstance(candidate, str) or not candidate)
                    )
                ):
                    await websocket.send_json(
                        {"type": "error", "detail": "Invalid live signaling payload"}
                    )
                    continue
                with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                    cursor.execute(
                        """
                        SELECT host_id FROM deng_link_live_broadcasts
                        WHERE id = %s AND status = 'live'
                        """,
                        (broadcast_id,),
                    )
                    broadcast = cursor.fetchone()
                if broadcast is None:
                    await websocket.send_json(
                        {"type": "error", "detail": "Live broadcast is not active"}
                    )
                    continue
                host_id = broadcast["host_id"]
                viewers = await connection_manager.live_viewer_ids(broadcast_id)
                try:
                    target_id = int(event.get("to_user_id"))
                except (TypeError, ValueError):
                    target_id = host_id if user_id in viewers else -1
                if user_id == host_id:
                    if target_id not in viewers:
                        await websocket.send_json(
                            {"type": "error", "detail": "Target is not a viewer in this room"}
                        )
                        continue
                elif user_id in viewers:
                    if target_id != host_id:
                        await websocket.send_json(
                            {"type": "error", "detail": "Viewers may signal only the host"}
                        )
                        continue
                    if action == "offer":
                        await websocket.send_json(
                            {"type": "error", "detail": "Viewers cannot create room offers"}
                        )
                        continue
                else:
                    await websocket.send_json(
                        {"type": "error", "detail": "Join the live room before signaling"}
                    )
                    continue
                if user_id == host_id and action == "answer":
                    await websocket.send_json(
                        {"type": "error", "detail": "The host cannot answer its own offer"}
                    )
                    continue
                outgoing = {
                    "type": "live_signal",
                    "broadcast_id": broadcast_id,
                    "action": action,
                    "sender_id": user_id,
                    "created_at": datetime.now(timezone.utc).isoformat(),
                }
                for key in ("sdp", "candidate", "sdp_mid", "sdp_mline_index"):
                    if key in event:
                        outgoing[key] = event[key]
                delivered = await connection_manager.broadcast(
                    outgoing,
                    recipient_id=target_id,
                )
                if not delivered:
                    await websocket.send_json(
                        {
                            "type": "error",
                            "broadcast_id": broadcast_id,
                            "detail": "The live participant is unavailable.",
                        }
                    )
                continue

            if (
                event.get("type") == "call_signal"
                or event.get("type") == "call_offer"
            ):
                try:
                    recipient_id = int(event.get("to_user_id"))
                except (TypeError, ValueError):
                    await websocket.send_json(
                        {"type": "error", "detail": "to_user_id must be an integer"}
                    )
                    continue
                action = (
                    "offer"
                    if event.get("type") == "call_offer"
                    else event.get("action")
                )
                call_id = event.get("call_id")
                call_type = event.get("call_type")
                if (
                    recipient_id == user_id
                    or not isinstance(call_id, str)
                    or not call_id.strip()
                    or len(call_id) > 64
                    or not isinstance(action, str)
                    or action
                    not in {
                        "offer",
                        "answer",
                        "ice_candidate",
                        "reject",
                        "busy",
                        "hangup",
                    }
                    or not isinstance(call_type, str)
                    or call_type not in {"audio", "video"}
                ):
                    await websocket.send_json(
                        {"type": "error", "detail": "Invalid call signaling event"}
                    )
                    continue
                call_id = call_id.strip()
                try:
                    _require_friendship(connection, user_id, recipient_id)
                except HTTPException as exc:
                    await websocket.send_json(
                        {"type": "error", "detail": str(exc.detail)}
                    )
                    continue
                sdp = event.get("sdp")
                candidate = event.get("candidate")
                sdp_mid = event.get("sdp_mid")
                sdp_mline_index = event.get("sdp_mline_index")
                if (
                    (sdp is not None and (not isinstance(sdp, str) or len(sdp) > 200_000))
                    or (
                        candidate is not None
                        and (
                            not isinstance(candidate, str)
                            or len(candidate) > 8_000
                        )
                    )
                    or (
                        sdp_mid is not None
                        and (not isinstance(sdp_mid, str) or len(sdp_mid) > 255)
                    )
                    or (
                        sdp_mline_index is not None
                        and (
                            not isinstance(sdp_mline_index, int)
                            or not 0 <= sdp_mline_index <= 255
                        )
                    )
                    or (action in {"offer", "answer"} and not sdp)
                    or (action == "ice_candidate" and not candidate)
                ):
                    await websocket.send_json(
                        {
                            "type": "error",
                            "detail": "Invalid call signaling payload",
                        }
                    )
                    continue
                call_log_id: int | None = None
                signal_id: int
                offline_recipient = False
                try:
                    with connection.cursor(pymysql.cursors.DictCursor) as cursor:
                        cursor.execute(
                            """
                            SELECT call_id, caller_id, recipient_id, call_type,
                                   status, expires_at, answered_at
                            FROM deng_link_calls
                            WHERE call_id = %s
                            FOR UPDATE
                            """,
                            (call_id,),
                        )
                        call = cursor.fetchone()
                        if call is None:
                            if action != "offer":
                                raise HTTPException(
                                    status_code=status.HTTP_404_NOT_FOUND,
                                    detail="Call not found",
                                )
                            recipient_online = _is_user_online(
                                connection,
                                recipient_id,
                            )
                            call_status = (
                                "ringing" if recipient_online else "user_offline"
                            )
                            offline_recipient = not recipient_online
                            cursor.execute(
                                """
                                INSERT INTO deng_link_calls
                                    (call_id, caller_id, recipient_id, call_type,
                                     status, expires_at)
                                VALUES (%s, %s, %s, %s, %s,
                                        TIMESTAMPADD(SECOND, 35, NOW()))
                                """,
                                (
                                    call_id,
                                    user_id,
                                    recipient_id,
                                    call_type,
                                    call_status,
                                ),
                            )
                            call = {
                                "call_id": call_id,
                                "caller_id": user_id,
                                "recipient_id": recipient_id,
                                "call_type": call_type,
                                "status": call_status,
                                "answered_at": None,
                            }
                        elif (
                            int(call["caller_id"]) != user_id
                            or int(call["recipient_id"]) != recipient_id
                            or call["call_type"] != call_type
                        ):
                            raise HTTPException(
                                status_code=status.HTTP_403_FORBIDDEN,
                                detail="Call participants do not match",
                            )
                        if offline_recipient:
                            connection.commit()
                            await websocket.send_json(
                                {
                                    "type": "call_signal",
                                    "call_id": call_id,
                                    "call_type": call_type,
                                    "sender_id": recipient_id,
                                    "action": "unavailable",
                                    "status": "user_offline",
                                }
                            )
                            continue
                        if call["status"] not in {
                            "calling",
                            "ringing",
                            "accepted",
                            "answered",
                        }:
                            raise HTTPException(
                                status_code=status.HTTP_409_CONFLICT,
                                detail="This call has already ended",
                            )
                        if action == "offer" and int(call["caller_id"]) != user_id:
                            raise HTTPException(
                                status_code=status.HTTP_403_FORBIDDEN,
                                detail="Only the caller can send the offer",
                            )
                        if action == "answer":
                            if int(call["recipient_id"]) != user_id:
                                raise HTTPException(
                                    status_code=status.HTTP_403_FORBIDDEN,
                                    detail="Only the recipient can answer this call",
                                )
                            cursor.execute(
                                """
                                UPDATE deng_link_calls
                                SET status = 'accepted',
                                    answered_at = COALESCE(answered_at, NOW())
                                WHERE call_id = %s
                                  AND status IN ('calling', 'ringing', 'accepted')
                                  AND (status = 'accepted' OR expires_at > NOW())
                                """,
                                (call_id,),
                            )
                            if cursor.rowcount == 0 and call["status"] != "accepted":
                                raise HTTPException(
                                    status_code=status.HTTP_409_CONFLICT,
                                    detail="This call can no longer be answered",
                                )
                            call["status"] = "accepted"
                            if call.get("answered_at") is None:
                                call["answered_at"] = datetime.now(timezone.utc)
                        elif action in {"reject", "busy"}:
                            if int(call["recipient_id"]) != user_id:
                                raise HTTPException(
                                    status_code=status.HTTP_403_FORBIDDEN,
                                    detail="Only the recipient can decline this call",
                                )
                            response_status = (
                                "declined" if action == "reject" else "ended"
                            )
                            cursor.execute(
                                """
                                UPDATE deng_link_calls SET status = %s
                                WHERE call_id = %s
                                  AND status IN ('calling', 'ringing')
                                  AND expires_at > NOW()
                                """,
                                (response_status, call_id),
                            )
                            if cursor.rowcount == 0:
                                raise HTTPException(
                                    status_code=status.HTTP_409_CONFLICT,
                                    detail="This call can no longer be declined",
                                )
                            call["status"] = response_status
                            call_log_id = _record_call_log(
                                cursor,
                                call,
                                "cancelled",
                            )
                        elif action == "hangup":
                            cursor.execute(
                                """
                                UPDATE deng_link_calls SET status = 'ended'
                                WHERE call_id = %s
                                  AND status IN
                                      ('calling', 'ringing', 'accepted', 'answered')
                                """,
                                (call_id,),
                            )
                            if cursor.rowcount == 0:
                                raise HTTPException(
                                    status_code=status.HTTP_409_CONFLICT,
                                    detail="This call has already ended",
                                )
                            call_log_id = _record_call_log(
                                cursor,
                                call,
                                "completed"
                                if call["status"] in {"accepted", "answered"}
                                else "cancelled",
                            )
                            call["status"] = "ended"
                        payload = {
                            key: value
                            for key, value in (
                                ("sdp", sdp),
                                ("candidate", candidate),
                                ("sdp_mid", sdp_mid),
                                ("sdp_mline_index", sdp_mline_index),
                            )
                            if value is not None
                        }
                        signal_id = _insert_call_signal(
                            cursor,
                            call_id,
                            user_id,
                            recipient_id,
                            action,
                            payload,
                        )
                    connection.commit()
                except HTTPException as exc:
                    connection.rollback()
                    await websocket.send_json(
                        {"type": "error", "detail": str(exc.detail)}
                    )
                    continue
                except pymysql.MySQLError:
                    connection.rollback()
                    logger.exception("Unable to persist WebSocket call signaling")
                    await websocket.send_json(
                        {
                            "type": "error",
                            "detail": "Unable to persist call signaling",
                        }
                    )
                    continue
                if call_log_id is not None:
                    await _broadcast_call_log(
                        connection,
                        call_log_id,
                        int(call["caller_id"]),
                        int(call["recipient_id"]),
                    )
                await _broadcast_call_signal(
                    signal_id,
                    call,
                    user_id,
                    recipient_id,
                    action,
                    payload,
                )
                continue

            if event.get("type") == "typing":
                try:
                    recipient_id = int(event.get("to_user_id"))
                except (TypeError, ValueError):
                    await websocket.send_json(
                        {"type": "error", "detail": "to_user_id must be an integer"}
                    )
                    continue
                is_typing = event.get("is_typing")
                if recipient_id == user_id or not isinstance(is_typing, bool):
                    await websocket.send_json(
                        {"type": "error", "detail": "Invalid typing event"}
                    )
                    continue
                try:
                    _require_friendship(connection, user_id, recipient_id)
                    recipient_preferences, _ = _chat_preferences(
                        connection,
                        recipient_id,
                        user_id,
                    )
                except HTTPException as exc:
                    await websocket.send_json(
                        {"type": "error", "detail": str(exc.detail)}
                    )
                    continue
                if recipient_preferences["typing_indicator"]:
                    await connection_manager.broadcast(
                        {
                            "type": "typing",
                            "sender_id": user_id,
                            "is_typing": is_typing,
                        },
                        recipient_id=recipient_id,
                    )
                continue

            if event.get("type") not in {"chat_message", "notification"}:
                await websocket.send_json({"type": "error", "detail": "Unsupported event type"})
                continue

            recipient_id = event.get("to_user_id")
            if recipient_id is not None:
                try:
                    recipient_id = int(recipient_id)
                except (TypeError, ValueError):
                    await websocket.send_json({"type": "error", "detail": "to_user_id must be an integer"})
                    continue
            outgoing = {
                **event,
                "sender_id": user_id,
                "created_at": datetime.now(timezone.utc).isoformat(),
            }
            await connection_manager.broadcast(outgoing, recipient_id)
    except WebSocketDisconnect:
        pass
    except pymysql.MySQLError:
        await websocket.close(code=1011, reason="Database operation failed")
    finally:
        if connection is not None:
            connection.close()
        if registered:
            became_offline = await connection_manager.disconnect(user_id, websocket)
            if became_offline:
                live_viewer_counts = await connection_manager.remove_live_viewers(user_id)
                for broadcast_id, viewer_count in live_viewer_counts.items():
                    await connection_manager.broadcast(
                        {
                            "type": "live_viewer_count",
                            "broadcast_id": broadcast_id,
                            "viewer_count": viewer_count,
                        }
                    )
                set_online_status(user_id, False)
                await connection_manager.broadcast(
                    {
                        "type": "presence",
                        "user_id": user_id,
                        "is_online": False,
                        "last_active_at": datetime.now(timezone.utc).isoformat(),
                    }
                )
