import asyncio
from io import BytesIO
import os
from datetime import datetime, timezone
from uuid import uuid4

import pymysql
import pytest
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

    assert main._serialize_message_timestamp(timestamp) == timestamp.isoformat()
    assert main._serialize_message_timestamp("2026-01-02 03:04:00") == (
        "2026-01-02 03:04:00"
    )
    assert main._serialize_message_timestamp(None) is None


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
    }

    class Cursor:
        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, query, parameters):
            assert query.count("%s") == len(parameters)

        def fetchall(self):
            return [row]

    class Connection:
        def cursor(self, *_):
            return Cursor()

    async def skip_delivery_update(*_):
        return None

    connection = Connection()
    monkeypatch.setattr(main, "_mark_messages_delivered", skip_delivery_update)
    original_overrides = dict(main.app.dependency_overrides)
    main.app.dependency_overrides[main.current_user_id] = lambda: 1
    main.app.dependency_overrides[main.get_db] = lambda: connection
    try:
        response = TestClient(main.app).get("/conversations")
    finally:
        main.app.dependency_overrides.clear()
        main.app.dependency_overrides.update(original_overrides)

    assert response.status_code == 200, response.text
    assert response.json()["conversations"][0]["last_message_preview"] == "A message"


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


def test_message_media_accepts_allowlisted_documents():
    upload = main.UploadFile(
        file=BytesIO(b"document"),
        filename="report.pdf",
    )

    media_kind, content_type, content = main._validate_message_media(upload)

    assert media_kind == "file"
    assert content_type == "application/pdf"
    assert content == b"document"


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
