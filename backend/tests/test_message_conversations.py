import asyncio
from io import BytesIO
import os
from datetime import datetime, timezone
import json
from uuid import uuid4

import pymysql
import pytest
from starlette.datastructures import Headers
from starlette.requests import Request
from fastapi.testclient import TestClient

from backend import main


@pytest.fixture
def api_client(monkeypatch):
    host = os.getenv("DENG_LINK_TEST_DB_HOST")
    if not host:
        pytest.skip("Set DENG_LINK_TEST_DB_HOST to run the MySQL integration test")

    database_name = f"deng_link_test_{uuid4().hex}"
    monkeypatch.setenv("DB_HOST", host)
    monkeypatch.setenv("DB_PORT", os.getenv("DENG_LINK_TEST_DB_PORT", "3306"))
    monkeypatch.setenv("DB_USER", os.getenv("DENG_LINK_TEST_DB_USER", "root"))
    monkeypatch.setenv("DB_PASSWORD", os.getenv("DENG_LINK_TEST_DB_PASSWORD", ""))
    monkeypatch.setattr(
        main,
        "DB_PORT",
        int(os.getenv("DENG_LINK_TEST_DB_PORT", "3306")),
    )
    monkeypatch.setattr(main, "DATABASE_NAME", database_name)

    connect_to_mysql = main.connect_to_mysql

    def connect_to_test_database(database=database_name):
        return connect_to_mysql(database)

    monkeypatch.setattr(main, "connect_to_mysql", connect_to_test_database)
    try:
        with TestClient(main.app) as client:
            yield client
    finally:
        connection = connect_to_mysql(database=None)
        try:
            with connection.cursor() as cursor:
                cursor.execute(f"DROP DATABASE IF EXISTS `{database_name}`")
            connection.commit()
        finally:
            connection.close()


def test_message_timestamp_serializes_database_strings_and_datetimes():
    timestamp = datetime(2026, 1, 2, 3, 4, tzinfo=timezone.utc)

    assert main._serialize_message_timestamp(timestamp) == "2026-01-02T03:04:00Z"
    assert main._serialize_message_timestamp("2026-01-02 03:04:00") == (
        "2026-01-02T03:04:00Z"
    )
    assert main._serialize_message_timestamp(None) is None


def test_json_response_normalizes_naive_and_offset_timestamps_to_utc_z():
    normalized = main._normalize_timestamp_fields(
        {
            "created_at": "2026-01-02T03:04:00",
            "updated_at": "2026-01-02T05:04:00+02:00",
            "last_seen_at": datetime(2026, 1, 2, 3, 4),
            "label": "unchanged",
        }
    )

    assert normalized == {
        "created_at": "2026-01-02T03:04:00Z",
        "updated_at": "2026-01-02T03:04:00Z",
        "last_seen_at": "2026-01-02T03:04:00Z",
        "label": "unchanged",
    }

def test_r2_media_upload_uses_configured_public_https_url(monkeypatch):
    for name in (
        "CLOUDINARY_CLOUD_NAME",
        "CLOUDINARY_API_KEY",
        "CLOUDINARY_API_SECRET",
        "R2_ACCOUNT_ID",
        "R2_ACCESS_KEY_ID",
        "R2_SECRET_ACCESS_KEY",
        "R2_BUCKET_NAME",
        "R2_PUBLIC_URL",
        "S3_BUCKET",
        "CDN_BASE_URL",
    ):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("R2_ACCOUNT_ID", "account")
    monkeypatch.setenv("R2_ACCESS_KEY_ID", "access")
    monkeypatch.setenv("R2_SECRET_ACCESS_KEY", "secret")
    monkeypatch.setenv("R2_BUCKET_NAME", "deng-link-media")
    monkeypatch.setenv("R2_PUBLIC_URL", "https://media.example.test")

    class Client:
        def __init__(self):
            self.upload = None

        def put_object(self, **kwargs):
            self.upload = kwargs

    client = Client()
    monkeypatch.setattr(main, "_s3_client", lambda: client)

    url = main._store_uploaded_media("video.mp4", b"video", "video/mp4")

    assert url == "https://media.example.test/video.mp4"
    assert client.upload == {
        "Bucket": "deng-link-media",
        "Key": "video.mp4",
        "Body": b"video",
        "ContentType": "video/mp4",
    }


@pytest.mark.parametrize(
    ("filename", "content_type", "content", "secure_url"),
    [
        (
            "IMG_1234.jpeg",
            "image/jpeg",
            b"\xff\xd8\xffimage-data",
            "https://res.cloudinary.com/test-cloud/image/upload/v1/IMG_1234.jpg",
        ),
        (
            "video.mp4",
            "video/mp4",
            b"mp4-data",
            "https://res.cloudinary.com/test-cloud/video/upload/v1/video.mp4",
        ),
        (
            "video.mov",
            "video/quicktime",
            b"mov-data",
            "https://res.cloudinary.com/test-cloud/video/upload/v1/video.mov",
        ),
    ],
)
def test_cloudinary_media_upload_uses_auto_resource_type_and_secure_url(
    monkeypatch,
    filename,
    content_type,
    content,
    secure_url,
):
    import cloudinary
    import cloudinary.uploader

    for name in (
        "CLOUDINARY_CLOUD_NAME",
        "CLOUDINARY_API_KEY",
        "CLOUDINARY_API_SECRET",
        "R2_ACCOUNT_ID",
        "R2_ACCESS_KEY_ID",
        "R2_SECRET_ACCESS_KEY",
        "R2_BUCKET_NAME",
        "R2_PUBLIC_URL",
        "S3_BUCKET",
        "CDN_BASE_URL",
    ):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("CLOUDINARY_CLOUD_NAME", "test-cloud")
    monkeypatch.setenv("CLOUDINARY_API_KEY", "test-key")
    monkeypatch.setenv("CLOUDINARY_API_SECRET", "test-secret")
    configured = {}
    uploaded = {}

    def configure(**kwargs):
        configured.update(kwargs)

    def upload(file, **options):
        uploaded["content"] = file.read()
        uploaded["options"] = options
        return {"secure_url": secure_url}

    monkeypatch.setattr(cloudinary, "config", configure)
    monkeypatch.setattr(cloudinary.uploader, "upload", upload)

    url = main._store_uploaded_media(filename, content, content_type)

    assert url == secure_url
    assert configured == {
        "cloud_name": "test-cloud",
        "api_key": "test-key",
        "api_secret": "test-secret",
        "secure": True,
    }
    assert uploaded == {
        "content": content,
        "options": {
            "filename": filename,
            "public_id": filename.rsplit(".", 1)[0],
            "resource_type": "auto",
            "overwrite": True,
        },
    }


def test_cloudinary_stream_uses_chunked_upload_for_large_files(monkeypatch):
    import cloudinary
    import cloudinary.uploader

    monkeypatch.setenv("CLOUDINARY_CLOUD_NAME", "test-cloud")
    monkeypatch.setenv("CLOUDINARY_API_KEY", "test-key")
    monkeypatch.setenv("CLOUDINARY_API_SECRET", "test-secret")
    calls = {}

    def upload_large(file, **options):
        calls["content"] = file.read()
        calls["options"] = options
        return {"secure_url": "https://res.cloudinary.com/test-cloud/video/upload/v2/clip.mp4"}

    monkeypatch.setattr(cloudinary, "config", lambda **_: None)
    monkeypatch.setattr(cloudinary.uploader, "upload_large", upload_large)
    upload = main.UploadFile(
        file=BytesIO(b"large video"),
        filename="clip.mp4",
        headers=Headers({"content-type": "video/mp4"}),
    )

    url = main._store_uploaded_file_stream(
        "clip.mp4",
        upload,
        "video/mp4",
        101 * 1024 * 1024,
    )

    assert url.endswith("/video/upload/v2/clip.mp4")
    assert calls == {
        "content": b"large video",
        "options": {
            "chunk_size": 6_000_000,
            "filename": "clip.mp4",
            "public_id": "clip",
            "resource_type": "auto",
            "overwrite": True,
        },
    }


def test_voice_message_duration_is_serialized_from_cached_media_size():
    message = {
        "id": 8,
        "message_type": "voice",
        "media_size": 44 + 44100 * 2 * 3,
    }

    main._serialize_message(message)

    assert message["duration_seconds"] == 3


def test_cloudinary_upload_failure_returns_provider_detail(monkeypatch):
    import cloudinary
    import cloudinary.uploader
    from cloudinary.exceptions import Error as CloudinaryError

    monkeypatch.setenv("CLOUDINARY_CLOUD_NAME", "test-cloud")
    monkeypatch.setenv("CLOUDINARY_API_KEY", "test-key")
    monkeypatch.setenv("CLOUDINARY_API_SECRET", "test-secret")
    monkeypatch.setattr(cloudinary, "config", lambda **_: None)

    def fail_upload(*_, **__):
        raise CloudinaryError("invalid upload credentials")

    monkeypatch.setattr(cloudinary.uploader, "upload", fail_upload)

    with pytest.raises(main.HTTPException) as error:
        main._store_uploaded_media("photo.jpeg", b"image-data", "image/jpeg")

    assert error.value.status_code == 503
    assert "invalid upload credentials" in error.value.detail


def test_partial_cloudinary_configuration_fails_without_local_fallback(monkeypatch):
    for name in (
        "CLOUDINARY_API_KEY",
        "CLOUDINARY_API_SECRET",
        "R2_ACCOUNT_ID",
        "R2_ACCESS_KEY_ID",
        "R2_SECRET_ACCESS_KEY",
        "R2_BUCKET_NAME",
        "R2_PUBLIC_URL",
        "S3_BUCKET",
        "CDN_BASE_URL",
    ):
        monkeypatch.delenv(name, raising=False)
    monkeypatch.setenv("CLOUDINARY_CLOUD_NAME", "test-cloud")

    with pytest.raises(main.HTTPException) as error:
        main._store_uploaded_media("test.jpg", b"image-data", "image/jpeg")

    assert error.value.status_code == 503
    assert "Configure all three Cloudinary" in error.value.detail


def test_cloudinary_media_deletion_uses_public_id_and_resource_type(monkeypatch):
    import cloudinary
    import cloudinary.uploader

    monkeypatch.setenv("CLOUDINARY_CLOUD_NAME", "test-cloud")
    monkeypatch.setenv("CLOUDINARY_API_KEY", "test-key")
    monkeypatch.setenv("CLOUDINARY_API_SECRET", "test-secret")
    configured = []
    deleted = []

    monkeypatch.setattr(cloudinary, "config", lambda **kwargs: configured.append(kwargs))
    monkeypatch.setattr(
        cloudinary.uploader,
        "destroy",
        lambda public_id, **kwargs: deleted.append((public_id, kwargs)),
    )

    main._delete_uploaded_media(
        "https://res.cloudinary.com/test-cloud/video/upload/v17/posts/clip.mp4"
    )

    assert deleted == [
        ("posts/clip", {"resource_type": "video", "invalidate": True})
    ]
    assert configured[0]["cloud_name"] == "test-cloud"


def test_profile_image_upload_limit_allows_images_over_five_megabytes():
    content = b"\xff\xd8\xff" + b"x" * (5 * 1024 * 1024)
    upload = main.UploadFile(
        filename="profile.jpg",
        file=BytesIO(content),
        headers=Headers({"content-type": "image/jpeg"}),
    )

    suffix, stored = main.validate_upload(
        upload,
        max_bytes=main.MAX_PROFILE_IMAGE_UPLOAD_BYTES,
    )

    assert suffix == ".jpg"
    assert stored == content


def test_feed_query_excludes_blocked_and_unfollowed_users():
    class Cursor:
        query = ""

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.query = query
            self.parameters = parameters

        def fetchall(self):
            return []

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

    connection = Connection()

    assert main._feed_records(
        connection,
        7,
        exclude_unfollowed=True,
    ) == []
    assert "deng_link_user_blocks" in connection.fake_cursor.query
    assert "deng_link_user_unfollows" in connection.fake_cursor.query
    assert connection.fake_cursor.query.count("%s") == len(
        connection.fake_cursor.parameters
    )


def test_name_change_cooldown_reports_remaining_days():
    last_changed = datetime(2026, 1, 1, tzinfo=timezone.utc)

    assert main._name_change_days_remaining(
        last_changed,
        now=datetime(2026, 1, 29, 12, tzinfo=timezone.utc),
    ) == 2
    assert main._name_change_days_remaining(
        last_changed,
        now=datetime(2026, 1, 31, tzinfo=timezone.utc),
    ) is None


def test_app_version_returns_github_release_and_fixed_apk_url(monkeypatch):
    persisted_url = (
        "https://github.com/dengdengmadutdiing/deng-link/releases/"
        "latest/download/DengLink.apk"
    )
    release = {
        "latest_version": "1.2.3",
        "release_id": "12345",
        "published_at": "2026-04-04T12:00:00Z",
        "release_notes": "Latest release",
    }
    monkeypatch.setattr(main, "_latest_github_release", lambda: release)

    class Cursor:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, *_):
            return None

        def fetchone(self):
            return {
                "latest_version": "1.0.1",
                "about_text": "Deng Link",
                "download_url": persisted_url,
                "release_notes": None,
            }

    class Connection:
        def cursor(self, *_):
            return Cursor()

        def commit(self):
            pass

        def rollback(self):
            pass

    result = main.get_app_version(connection=Connection())

    assert result["latest_version"] == "1.2.3"
    assert result["release_id"] == "12345"
    assert result["published_at"] == "2026-04-04T12:00:00Z"
    assert result["download_url"] == persisted_url
    assert result["apk_url"] == persisted_url
    assert result["privacy_policy_text"] == ""
    assert result["terms_text"] == ""
    assert main.DEFAULT_APP_DOWNLOAD_URL == persisted_url


def test_latest_github_release_metadata_is_cached_for_60_seconds(monkeypatch):
    class Response:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def read(self):
            return (
                b'{"id": 123, "tag_name": "v1.2.3", '
                b'"published_at": "2026-04-04T12:00:00Z", "body": "Release notes"}'
            )

    times = iter([100.0, 100.0, 159.0, 161.0, 161.0])
    requests = []
    monkeypatch.setattr(main, "_github_release_cache", None)
    monkeypatch.setattr(main.time, "monotonic", lambda: next(times))
    monkeypatch.setattr(
        main,
        "urlopen",
        lambda request, timeout: (requests.append((request, timeout)) or Response()),
    )

    first = main._latest_github_release()
    cached = main._latest_github_release()
    refreshed = main._latest_github_release()

    assert first == {
        "latest_version": "1.2.3",
        "release_id": "123",
        "published_at": "2026-04-04T12:00:00Z",
        "release_notes": "Release notes",
    }
    assert cached == first
    assert refreshed == first
    assert len(requests) == 2
    assert requests[0][1] == 3


def test_app_version_uses_tidb_values_when_github_release_lookup_fails(monkeypatch):
    def fail_github_lookup():
        raise main.HTTPException(status_code=503, detail="Rate limited")

    monkeypatch.setattr(main, "_latest_github_release", fail_github_lookup)

    class Cursor:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, *_):
            return None

        def fetchone(self):
            return {
                "latest_version": "1.5.0",
                "about_text": "About from TiDB",
                "download_url": "https://example.test/old.apk",
                "release_notes": "TiDB notes",
                "privacy_policy_text": "",
                "terms_text": "",
            }

    class Connection:
        def cursor(self, *_):
            return Cursor()

    result = main.get_app_version(connection=Connection())

    assert result["latest_version"] == "1.5.0"
    assert result["about_text"] == "About from TiDB"
    assert result["release_notes"] == "TiDB notes"
    assert result["apk_url"] == main.DEFAULT_APP_DOWNLOAD_URL
    assert result["release_id"] == ""
    assert result["published_at"] == ""


def test_login_session_records_device_metadata(monkeypatch):
    class Cursor:
        statement = ""
        parameters = ()

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, statement, parameters):
            self.statement = statement
            self.parameters = parameters

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            pass

    monkeypatch.setattr(main, "record_security_alert", lambda *_: None)
    request = Request(
        {
            "type": "http",
            "method": "POST",
            "path": "/login",
            "headers": [
                (b"x-device-name", b"Deng Link on Android"),
                (b"x-device-platform", b"android"),
            ],
            "query_string": b"",
            "server": ("testserver", 80),
            "client": ("198.51.100.10", 123),
            "scheme": "http",
            "http_version": "1.1",
            "root_path": "",
        }
    )
    connection = Connection()

    token = main.create_access_token(7, connection, request=request)

    assert token
    assert "device_platform, ip_or_location" in connection.fake_cursor.statement
    assert connection.fake_cursor.parameters[1:] == (
        7,
        "Deng Link on Android",
        "android",
        "198.51.100.10",
    )


def test_logout_others_revokes_only_noncurrent_sessions(monkeypatch):
    class Cursor:
        rowcount = 3

        def __init__(self):
            self.statements = []

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, statement, parameters):
            self.statements.append((statement, parameters))

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            pass

    monkeypatch.setattr(
        main, "decode_access_token_claims", lambda *_: (7, "current-session")
    )
    credentials = main.HTTPAuthorizationCredentials(
        scheme="Bearer",
        credentials="current-token",
    )
    connection = Connection()

    response = main.revoke_other_sessions(
        credentials=credentials,
        user_id=7,
        connection=connection,
    )

    assert response == {"revoked_count": 3}
    update_sql, parameters = connection.fake_cursor.statements[0]
    assert "session_id != %s" in update_sql
    assert parameters == (7, "current-session")


def test_heartbeat_updates_online_presence(monkeypatch):
    class Cursor:
        def __init__(self):
            self.statements = []

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.statements.append((query, parameters))

        def fetchone(self):
            return None

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.commits = 0

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            self.commits += 1

    connection = Connection()

    async def has_connections(user_id):
        return user_id == 7

    monkeypatch.setattr(main.connection_manager, "has_connections", has_connections)

    assert asyncio.run(
        main.heartbeat_current_user(user_id=7, connection=connection)
    ) == {"is_online": True}
    assert "UPDATE users SET is_online = %s, last_seen_at = NOW()" in (
        connection.fake_cursor.statements[2][0]
    )
    assert connection.fake_cursor.statements[2][1] == (True, 7)
    assert connection.commits == 1


def test_invite_page_links_directly_to_release_apk():
    page = main.invite_page()

    assert main.DEFAULT_APP_DOWNLOAD_URL in page.body.decode()
    assert "Download Deng Link APK" in page.body.decode()


def test_app_info_put_persists_apk_url_for_subsequent_get(monkeypatch):
    monkeypatch.setattr(
        main,
        "_latest_github_release",
        lambda: {
            "latest_version": "2.0.0",
            "release_id": "98765",
            "published_at": "2026-04-04T12:00:00Z",
            "privacy_policy_text": "",
            "terms_text": "",
            "release_notes": "",
        },
    )

    class Cursor:
        rowcount = 1

        def __init__(self, connection):
            self.connection = connection

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters=()):
            if query.startswith("UPDATE deng_link_app_info"):
                columns = [
                    assignment.split(" = ")[0].strip("`")
                    for assignment in query.split(" SET ", 1)[1]
                    .split(" WHERE ", 1)[0]
                    .split(", ")
                ]
                self.connection.app_info.update(zip(columns, parameters))

        def fetchone(self):
            return self.connection.app_info.copy()

    class Connection:
        def __init__(self):
            self.app_info = {
                "latest_version": "1.0.0",
                "about_text": "Original about text",
                "download_url": main.DEFAULT_APP_DOWNLOAD_URL,
                "release_notes": "Original release notes",
            }

        def cursor(self, *_):
            return Cursor(self)

        def commit(self):
            pass

        def rollback(self):
            pass

    monkeypatch.setattr(main, "require_founder", lambda *_: None)
    connection = Connection()
    payload = main.AppInfoUpdateRequest(
        latest_version="1.0.2",
        about_text="Updated about text",
        apk_url="https://downloads.example.test/DengLink.apk",
        release_notes="Updated release notes",
        privacy_policy_text="Updated privacy policy",
        terms_text="Updated terms",
    )

    updated = main.update_app_info(payload, user_id=7, connection=connection)
    fetched = main.get_app_version(connection=connection)

    assert updated["apk_url"] == main.DEFAULT_APP_DOWNLOAD_URL
    assert fetched == {
        "latest_version": "2.0.0",
        "about_text": "Updated about text",
        "download_url": "https://downloads.example.test/DengLink.apk",
        "release_notes": "Updated release notes",
        "apk_url": main.DEFAULT_APP_DOWNLOAD_URL,
        "release_id": "98765",
        "published_at": "2026-04-04T12:00:00Z",
        "privacy_policy_text": "Updated privacy policy",
        "terms_text": "Updated terms",
    }


def test_active_users_query_includes_all_connections_and_uses_two_minute_window():
    class Cursor:
        query = ""

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.query = query
            assert query.count("%s") == len(parameters)

        def fetchall(self):
            return []

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

    connection = Connection()

    assert main.get_active_users(user_id=1, connection=connection) == {
        "users": []
    }
    assert "f.status = 'accepted'" in connection.fake_cursor.query
    assert "INTERVAL 2 MINUTE" in connection.fake_cursor.query
    assert "u.is_online = TRUE" not in connection.fake_cursor.query


@pytest.mark.parametrize("raise_database_error", [False, True])
def test_active_live_broadcasts_returns_empty_list_when_unavailable(
    raise_database_error,
):
    class Cursor:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, *_):
            if raise_database_error:
                raise pymysql.err.ProgrammingError(
                    1146,
                    "Table 'deng_link_live_broadcasts' doesn't exist",
                )

        def fetchall(self):
            return []

    class Connection:
        def __init__(self):
            self.rollbacks = 0

        def cursor(self, *_):
            return Cursor()

        def rollback(self):
            self.rollbacks += 1

    connection = Connection()
    previous_overrides = main.app.dependency_overrides.copy()
    main.app.dependency_overrides[main.current_user_id] = lambda: 1
    main.app.dependency_overrides[main.get_db] = lambda: connection
    try:
        response = TestClient(main.app).get("/live/active")
    finally:
        main.app.dependency_overrides.clear()
        main.app.dependency_overrides.update(previous_overrides)

    assert response.status_code == 200
    assert response.json() == {"broadcasts": []}
    assert connection.rollbacks == (1 if raise_database_error else 0)


def test_json_profile_includes_friendship_status():
    class Cursor:
        def __init__(self):
            self.query = ""

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, _):
            self.query = query

        def fetchone(self):
            if "FROM deng_link_user_blocks" in self.query:
                return None
            if "FROM users u" in self.query:
                return {
                    "id": 2,
                    "full_name": "Profile Owner",
                    "phone": "+21190000000",
                    "email": "owner@example.test",
                    "phone_privacy": "friends",
                    "email_privacy": "public",
                    "dob": None,
                    "profile_photo": None,
                    "cover_photo": None,
                    "bio": "",
                    "profile_locked": False,
                    "is_online": False,
                    "is_verified": False,
                }
            return {"requester_id": 2, "status": "pending"}

    class Connection:
        def cursor(self, *_):
            return Cursor()

    request = Request(
        {
            "type": "http",
            "method": "GET",
            "path": "/profiles/2",
            "headers": [(b"accept", b"application/json")],
            "query_string": b"",
            "server": ("testserver", 80),
            "client": ("testclient", 123),
            "scheme": "http",
            "http_version": "1.1",
            "root_path": "",
        }
    )
    response = main.get_shareable_profile(
        profile_id=2,
        request=request,
        current_user=1,
        connection=Connection(),
    )

    assert json.loads(response.body)["friendship_status"] == "request_received"
    profile_data = json.loads(response.body)
    assert profile_data["phone"] is None
    assert profile_data["email"] == "owner@example.test"


def test_global_feed_is_not_scoped_to_the_current_author():
    class Cursor:
        query = ""
        parameters = ()

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.query = query
            self.parameters = parameters

        def fetchall(self):
            return []

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

    connection = Connection()
    assert main._feed_records(connection, user_id=11, limit=20) == []
    assert "p.audience = 'public'" in connection.fake_cursor.query
    assert "AND p.author_id =" not in connection.fake_cursor.query
    assert "ORDER BY p.created_at DESC, p.id DESC LIMIT %s" in (
        connection.fake_cursor.query
    )

    main._feed_records(connection, user_id=11, author_id=42, limit=20)
    assert "AND p.author_id = %s" in connection.fake_cursor.query
    assert connection.fake_cursor.parameters[-2:] == [42, 20]


def test_clips_feed_includes_reels_and_video_posts(monkeypatch):
    observed = {}

    def capture_feed(connection, user_id, **kwargs):
        observed.update(kwargs)
        return []

    monkeypatch.setattr(main, "_expire_stories", lambda connection: None)
    monkeypatch.setattr(main, "_feed_records", capture_feed)
    monkeypatch.setattr(main, "_record_post_views", lambda *args: None)

    result = main.get_clips(user_id=11, connection=object(), limit=25)

    assert result == {"posts": []}
    assert observed == {"clips_only": True, "limit": 25}


def test_birthday_change_request_creates_service_desk_ticket():
    class Cursor:
        lastrowid = 91

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.query = query
            self.parameters = parameters

        def fetchone(self):
            return ("member@example.test",)

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.commits = 0

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            self.commits += 1

        def rollback(self):
            raise AssertionError("Unexpected transaction rollback")

    connection = Connection()
    original_overrides = dict(main.app.dependency_overrides)
    main.app.dependency_overrides[main.current_user_id] = lambda: 1
    main.app.dependency_overrides[main.get_db] = lambda: connection
    try:
        response = TestClient(main.app).post(
            "/me/birthday-change-request",
            json={
                "requested_birthday": "2000-01-02",
                "reason": "My recorded birthday is incorrect.",
                "attachment_url": "https://documents.example.test/id.pdf",
            },
        )
    finally:
        main.app.dependency_overrides.clear()
        main.app.dependency_overrides.update(original_overrides)

    assert response.status_code == 201, response.text
    assert response.json() == {"ticket_id": 91, "status": "open"}
    assert "INSERT INTO support_tickets" in connection.fake_cursor.query
    assert connection.fake_cursor.parameters[-1] == (
        "https://documents.example.test/id.pdf"
    )
    assert connection.commits == 1


def test_conversations_fall_back_when_optional_columns_are_missing(monkeypatch):
    row = {
        "id": 2,
        "full_name": None,
        "phone_or_email": None,
        "profile_photo": None,
        "is_online": None,
        "friendship_id": 3,
        "last_message_preview": None,
        "last_message_at": None,
    }

    class Cursor:
        def __init__(self):
            self.query_count = 0

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            assert query.count("%s") == len(parameters)
            self.query = query
            self.query_count += 1
            if self.query_count == 1:
                raise pymysql.err.OperationalError(1054, "Unknown column")

        def fetchall(self):
            return [row]

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.rollbacks = 0

        def cursor(self, *_):
            return self.fake_cursor

        def rollback(self):
            self.rollbacks += 1

    async def skip_delivery_update(*_):
        return None

    connection = Connection()
    monkeypatch.setattr(main, "_mark_messages_delivered", skip_delivery_update)

    result = asyncio.run(main.get_conversations(user_id=1, connection=connection))

    assert result["conversations"][0]["full_name"] == "Deng Link member"
    assert result["conversations"][0]["phone_or_email"] == ""
    assert result["conversations"][0]["last_message_preview"] == "Start a conversation"
    assert result["conversations"][0]["last_message_at"] is None
    assert result["conversations"][0]["is_online"] is False
    assert connection.rollbacks == 1


def test_conversations_endpoint_returns_200_for_existing_message(monkeypatch):
    row = {
        "id": 2,
        "full_name": "Conversation Recipient",
        "phone_or_email": "recipient@example.test",
        "profile_photo": None,
        "is_online": 0,
        "friendship_id": 3,
        "last_message_preview": "A message",
        "last_message_at": datetime(2026, 1, 2, 3, 4),
        "unread_count": 3,
    }
    newest = {
        **row,
        "id": 4,
        "full_name": "Newest Recipient",
        "last_message_preview": "Newest message",
        "last_message_at": datetime(2026, 1, 3, 3, 4),
    }
    no_timestamp = {
        **row,
        "id": 5,
        "full_name": None,
        "phone_or_email": None,
        "is_online": None,
        "last_message_preview": None,
        "last_message_at": None,
        "unread_count": 0,
    }

    class Cursor:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            assert query.count("%s") == len(parameters)
            self.query = query

        def fetchall(self):
            return [row, no_timestamp, newest]

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

    async def skip_delivery_update(*_):
        return None

    connection = Connection()
    monkeypatch.setattr(main, "_mark_messages_delivered", skip_delivery_update)
    original_overrides = dict(main.app.dependency_overrides)
    main.app.dependency_overrides[main.current_user_id] = lambda: 1
    main.app.dependency_overrides[main.get_db] = lambda: connection
    try:
        response = TestClient(main.app).get("/conversations")
        messages_response = TestClient(main.app).get("/messages")
    finally:
        main.app.dependency_overrides.clear()
        main.app.dependency_overrides.update(original_overrides)

    assert response.status_code == 200, response.text
    conversations = response.json()["conversations"]
    assert [item["id"] for item in conversations] == [4, 2, 5]
    assert conversations[0]["last_message_preview"] == "Newest message"
    assert conversations[0]["peer_id"] == 4
    assert conversations[0]["user_id"] == 4
    assert conversations[0]["peer_name"] == "Newest Recipient"
    assert conversations[0]["last_message"] == "Newest message"
    assert conversations[0]["updated_at"] == "2026-01-03T03:04:00Z"
    assert conversations[0]["unread_count"] == 3
    assert conversations[0]["peer_avatar"] is None
    assert conversations[0]["avatar_url"] is None
    assert conversations[-1]["full_name"] == "Deng Link member"
    assert conversations[-1]["peer_id"] == 5
    assert conversations[-1]["peer_name"] == "Deng Link member"
    assert conversations[-1]["last_message"] == "Start a conversation"
    assert conversations[-1]["updated_at"] is None
    assert conversations[-1]["unread_count"] == 0
    assert conversations[-1]["last_message_at"] is None
    assert "f.status = 'accepted'" in connection.fake_cursor.query
    assert "FROM deng_link_calls" in connection.fake_cursor.query
    assert "WHERE m.id IS NOT NULL" not in connection.fake_cursor.query
    assert messages_response.status_code == 200, messages_response.text
    assert messages_response.json()["conversations"] == conversations


def test_start_call_persists_calling_state_for_offline_user(monkeypatch):
    class Cursor:
        query = ""
        parameters = ()

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.query = query
            self.parameters = parameters

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.commits = 0

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            self.commits += 1

        def rollback(self):
            raise AssertionError("Unexpected call rollback")

    async def offline_user(_connection, _user_id):
        return False

    monkeypatch.setattr(main, "_require_message_user", lambda *_: None)
    monkeypatch.setattr(main, "_require_friendship", lambda *_: None)
    monkeypatch.setattr(main, "_user_is_online", offline_user)
    original_overrides = dict(main.app.dependency_overrides)
    main.app.dependency_overrides[main.current_user_id] = lambda: 1
    connection = Connection()
    main.app.dependency_overrides[main.get_db] = lambda: connection
    try:
        response = TestClient(main.app).post(
            "/calls/start",
            json={"to_user_id": 2, "call_type": "audio"},
        )
    finally:
        main.app.dependency_overrides.clear()
        main.app.dependency_overrides.update(original_overrides)

    assert response.status_code == 200
    assert response.json()["status"] == "calling"
    assert response.json()["call_id"]
    assert "INSERT INTO deng_link_calls" in connection.fake_cursor.query
    assert connection.fake_cursor.parameters[4] == "calling"
    assert connection.commits == 1


def test_persisted_media_round_trips_through_database(monkeypatch):
    class Cursor:
        def __init__(self):
            self.saved_media = None
            self.result = None

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            if query.lstrip().startswith("INSERT"):
                self.saved_media = parameters
            else:
                self.result = (self.saved_media[1], self.saved_media[2])

        def fetchone(self):
            return self.result

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.commits = 0
            self.closed = False

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            self.commits += 1

        def close(self):
            self.closed = True

    connection = Connection()
    monkeypatch.delenv("S3_BUCKET", raising=False)
    monkeypatch.delenv("CDN_BASE_URL", raising=False)
    monkeypatch.setattr(main, "connect_to_mysql", lambda: connection)

    media_url = main._store_uploaded_media(
        "post_test.pdf",
        b"persistent document",
        "application/pdf",
    )
    media_id = media_url.removeprefix("/media/")
    response = main.get_persisted_media(media_id)

    assert response.status_code == 200
    assert response.body == b"persistent document"
    assert response.media_type == "application/pdf"
    assert connection.commits == 1


def test_post_video_upload_streams_to_local_media_and_supports_range(
    monkeypatch,
    tmp_path,
):
    monkeypatch.setattr(main, "UPLOAD_DIR", tmp_path)
    monkeypatch.setattr(main, "_writable_upload_directory", lambda: tmp_path)
    upload = main.UploadFile(
        file=BytesIO(b"video-content"),
        filename="clip.mp4",
        headers=Headers({"content-type": "video/mp4"}),
    )

    media_type, media_url = main._store_post_media_upload(upload, user_id=42)

    assert media_type == "video"
    assert media_url.startswith("/uploads/")
    filename = media_url.removeprefix("/uploads/")
    assert (tmp_path / filename).read_bytes() == b"video-content"

    request = Request(
        {
            "type": "http",
            "asgi": {"version": "3.0"},
            "http_version": "1.1",
            "method": "GET",
            "scheme": "http",
            "path": media_url,
            "raw_path": media_url.encode(),
            "query_string": b"",
            "headers": [(b"range", b"bytes=6-12")],
            "server": ("testserver", 80),
            "client": ("testclient", 50000),
        }
    )
    response = main.get_uploaded_media(filename, request)

    async def read_body():
        return b"".join([chunk async for chunk in response.body_iterator])

    assert response.status_code == 206
    assert response.headers["content-range"] == "bytes 6-12/13"
    assert asyncio.run(read_body()) == b"content"


def test_message_media_accepts_allowlisted_documents():
    upload = main.UploadFile(
        file=BytesIO(b"document"),
        filename="report.pdf",
    )

    media_kind, content_type, content, media_size = main._validate_message_media(
        upload
    )

    assert media_kind == "file"
    assert content_type == "application/pdf"
    assert content is None
    assert media_size == len(b"document")


def test_registered_users_can_exchange_and_read_messages(api_client):
    suffix = uuid4().hex
    first = api_client.post(
        "/register",
        json={
            "full_name": "Conversation Sender",
            "email": f"sender-{suffix}@example.test",
            "password": "test-password-123",
        },
    )
    second = api_client.post(
        "/register",
        json={
            "full_name": "Conversation Recipient",
            "email": f"recipient-{suffix}@example.test",
            "password": "test-password-123",
        },
    )

    assert first.status_code == 201, first.text
    assert second.status_code == 201, second.text
    sender = first.json()
    recipient = second.json()
    sender_headers = {"Authorization": f"Bearer {sender['token']}"}
    recipient_headers = {"Authorization": f"Bearer {recipient['token']}"}

    request = api_client.post(
        f"/friends/request/{recipient['user']['id']}",
        headers=sender_headers,
    )
    assert request.status_code == 201, request.text
    accepted = api_client.post(
        f"/friends/accept/{request.json()['request_id']}",
        headers=recipient_headers,
    )
    assert accepted.status_code == 200, accepted.text

    content = f"Integration message {suffix}"
    sent = api_client.post(
        "/messages",
        headers=sender_headers,
        json={"to_user_id": recipient["user"]["id"], "content": content},
    )
    assert sent.status_code == 200, sent.text

    conversations = api_client.get("/conversations", headers=sender_headers)
    assert conversations.status_code == 200, conversations.text
    conversation = next(
        item
        for item in conversations.json()["conversations"]
        if item["id"] == recipient["user"]["id"]
    )
    assert conversation["last_message_preview"] == content

    messages = api_client.get(
        f"/messages/{sender['user']['id']}",
        headers=recipient_headers,
    )
    assert messages.status_code == 200, messages.text
    assert any(item["content"] == content for item in messages.json()["messages"])


def test_admin_app_info_update_persists_across_app_version_requests(
    api_client, monkeypatch
):
    monkeypatch.setattr(
        main,
        "_latest_github_release",
        lambda: {
            "latest_version": "9.8.8",
            "release_id": "31415",
            "published_at": "2026-04-04T12:00:00Z",
            "release_notes": "",
        },
    )
    registration = api_client.post(
        "/register",
        json={
            "full_name": "App Info Developer",
            "email": main.FOUNDER_EMAIL,
            "password": "test-password-123",
        },
    )
    assert registration.status_code == 201, registration.text
    headers = {"Authorization": f"Bearer {registration.json()['token']}"}
    expected = {
        "latest_version": "9.8.7",
        "about_text": "Persisted TiDB app details",
        "apk_url": "https://downloads.example.test/DengLink.apk",
        "release_notes": "Persisted release notes",
        "privacy_policy_text": "Current privacy policy",
        "terms_text": "Current terms",
    }

    updated = api_client.put("/admin/app-info", headers=headers, json=expected)
    assert updated.status_code == 200, updated.text
    subsequent = api_client.get("/app-version")

    assert subsequent.status_code == 200, subsequent.text
    app_info = subsequent.json()
    assert app_info["latest_version"] == "9.8.8"
    assert app_info["about_text"] == expected["about_text"]
    assert app_info["apk_url"] == main.DEFAULT_APP_DOWNLOAD_URL
    assert app_info["download_url"] == expected["apk_url"]
    assert app_info["release_notes"] == expected["release_notes"]
    assert app_info["release_id"] == "31415"
    assert app_info["published_at"] == "2026-04-04T12:00:00Z"
    assert app_info["privacy_policy_text"] == expected["privacy_policy_text"]
    assert app_info["terms_text"] == expected["terms_text"]


def test_http_call_signal_is_saved_and_broadcast(monkeypatch):
    class Cursor:
        lastrowid = 17

        def __init__(self):
            self.statements = []

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.statements.append((query, parameters))

        def fetchone(self):
            return {
                "call_id": "call-123",
                "caller_id": 1,
                "recipient_id": 2,
                "call_type": "audio",
                "status": "calling",
            }

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.commits = 0

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            self.commits += 1

        def rollback(self):
            raise AssertionError("Unexpected call signaling rollback")

    broadcasts = []

    async def capture_broadcast(signal, recipient_id):
        broadcasts.append((signal, recipient_id))

    async def active_call(_connection, _call_id, _user_id):
        return {
            "call_id": "call-123",
            "caller_id": 1,
            "recipient_id": 2,
            "call_type": "audio",
            "status": "ringing",
        }

    connection = Connection()
    monkeypatch.setattr(main.connection_manager, "broadcast", capture_broadcast)
    monkeypatch.setattr(main, "_refresh_call_state", active_call)

    result = asyncio.run(
        main.send_call_signal(
            "call-123",
            main.CallSignalRequest(action="offer", sdp="offer-sdp"),
            user_id=1,
            connection=connection,
        )
    )

    assert result == {"signal_id": 17, "status": "sent"}
    assert connection.commits == 1
    insert_query, insert_parameters = connection.fake_cursor.statements[0]
    assert "INSERT INTO deng_link_call_signals" in insert_query
    assert insert_parameters == (
        "call-123",
        1,
        2,
        "offer",
        '{"sdp": "offer-sdp"}',
    )
    assert broadcasts[0][0]["signal_id"] == 17
    assert broadcasts[0][0]["sdp"] == "offer-sdp"
    assert broadcasts[0][1] == 2


def test_notifications_exclude_chat_messages_and_count_only_visible_events():
    class Cursor:
        def __init__(self):
            self.queries = []

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.queries.append((query, parameters))

        def fetchall(self):
            return [
                {
                    "id": 1,
                    "actor_id": 2,
                    "event_type": "post_like",
                    "created_at": None,
                    "read_at": None,
                }
            ]

        def fetchone(self):
            return {"unread_count": 1}

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()

        def cursor(self, *_):
            return self.fake_cursor

    connection = Connection()

    result = main.get_notifications(user_id=1, connection=connection)

    assert [item["event_type"] for item in result["notifications"]] == ["post_like"]
    assert result["unread_count"] == 1
    assert len(connection.fake_cursor.queries) == 2
    assert all(
        "event_type IN" in query for query, _ in connection.fake_cursor.queries
    )
    assert all("'message'" not in query for query, _ in connection.fake_cursor.queries)


def test_disabling_chat_read_receipts_skips_read_updates(monkeypatch):
    monkeypatch.setattr(main, "_require_message_user", lambda *_: None)
    monkeypatch.setattr(
        main,
        "_chat_preferences",
        lambda *_: ({"read_receipts": False}, False),
    )

    result = asyncio.run(
        main.mark_messages_read(
            other_id=2,
            user_id=1,
            connection=object(),
        )
    )

    assert result == {"updated_count": 0, "read_receipts_enabled": False}


def test_restricting_chat_disables_read_receipts_and_typing(monkeypatch):
    class Cursor:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            self.query = query
            self.parameters = parameters

    class Connection:
        def __init__(self):
            self.fake_cursor = Cursor()
            self.commits = 0

        def cursor(self, *_):
            return self.fake_cursor

        def commit(self):
            self.commits += 1

    monkeypatch.setattr(main, "_require_friendship", lambda *_: None)
    monkeypatch.setattr(
        main,
        "_chat_preferences",
        lambda *_: (dict(main.CHAT_SETTINGS_DEFAULTS), False),
    )
    connection = Connection()

    result = main.update_chat_settings(
        other_id=2,
        payload=main.ChatSettingsUpdateRequest(restricted=True),
        user_id=1,
        connection=connection,
    )

    assert result["settings"]["restricted"] is True
    assert result["settings"]["read_receipts"] is False
    assert result["settings"]["typing_indicator"] is False
    assert connection.commits == 1
