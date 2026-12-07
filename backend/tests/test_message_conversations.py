import asyncio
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


def test_conversations_fall_back_when_optional_columns_are_missing(monkeypatch):
    row = {
        "id": 2,
        "full_name": "Conversation Recipient",
        "phone_or_email": "recipient@example.test",
        "profile_photo": None,
        "is_online": 0,
        "friendship_id": 3,
        "last_message_preview": "A message",
        "last_message_at": "2026-01-02 03:04:00",
    }

    class Cursor:
        def __init__(self):
            self.query_count = 0

        def __enter__(self):
            return self

        def __exit__(self, *_):
            return None

        def execute(self, *_):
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

    assert result["conversations"][0]["last_message_at"] == "2026-01-02 03:04:00"
    assert result["conversations"][0]["is_online"] is False
    assert connection.rollbacks == 1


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
