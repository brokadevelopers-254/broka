from __future__ import annotations

import json
import uuid
from dataclasses import replace
from datetime import datetime, timedelta

import httpx
import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, func, select

import api.core.email as email_mod
import api.core.notification_outbox as outbox
import api.domains.auth.service as auth_service
from api.core.config import settings
from api.core.email import ConsoleEmail
from api.core.idempotency import IdempotencyResult
from api.database import (
    AsyncSessionLocal, AuditLog, EmailOtp, PhoneOtp, User, init_db, reset_engine,
)
from api.domains.admin_notifications import router as notification_router
from api.domains.admin_notifications import service as notification_service
from api.models.admin_notification import AdminNotificationBroadcast, AdminNotificationSender
from api.models.notification import NotificationDelivery
from api.security import create_access_token
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / f"test_admin_notifications_{uuid.uuid4().hex}.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    mp.setenv("ENV", "test")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as c:
        yield c


@pytest_asyncio.fixture(autouse=True)
async def clean():
    async with AsyncSessionLocal() as db:
        for model in (
            NotificationDelivery, AdminNotificationBroadcast, AdminNotificationSender,
            AuditLog, EmailOtp, PhoneOtp, User,
        ):
            await db.execute(delete(model))
        await db.commit()
    yield


async def _user(*, admin: bool = False, name: str | None = None, phone: str | None = None,
                email: str | None = None, flagged: bool = False, suspended: bool = False) -> User:
    tag = uuid.uuid4().hex[:10]
    phone_suffix = f"{uuid.uuid4().int % 100000000:08d}"
    user = User(
        name=name or f"User {tag}",
        phone=phone or f"+2547{phone_suffix}",
        email=email or f"{tag}@example.com",
        password_hash="x",
        is_admin=admin,
        trust_score=100,
        is_flagged=flagged,
        account_status="suspended" if suspended else "active",
        phone_verified=True,
        email_verified=True,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


def _auth(user: User) -> dict:
    return {"Authorization": f"Bearer {create_access_token({'sub': user.id})}"}


def _key() -> str:
    return uuid.uuid4().hex


async def _post(client, user: User, path: str, body: dict, key: str | None = None):
    headers = _auth(user)
    headers["X-Idempotency-Key"] = key or _key()
    return await client.post(path, headers=headers, json=body)


class FakeOtpProvider(ConsoleEmail):
    def __init__(self):
        self.calls = []

    async def send(self, to: str, subject: str, html: str, text: str) -> bool:
        self.calls.append({"to": to, "subject": subject})
        return True


@pytest.fixture
def otp_provider(monkeypatch):
    provider = FakeOtpProvider()
    monkeypatch.setattr(auth_service, "get_email_provider", lambda: provider)
    return provider


class FakeResend:
    def __init__(self):
        self.calls = []
        self.answers = [(200, {"id": "re_broadcast_1"})]

    def handler(self, request: httpx.Request) -> httpx.Response:
        self.calls.append({
            "headers": dict(request.headers),
            "json": json.loads(request.content),
        })
        status, body = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        return httpx.Response(status, json=body)


@pytest.fixture
def resend(monkeypatch):
    fake = FakeResend()
    configured = replace(settings, resend_api_key="re_test_key")
    monkeypatch.setattr(email_mod, "settings", configured)
    monkeypatch.setattr(
        email_mod, "_admin_http_client",
        lambda: httpx.AsyncClient(transport=httpx.MockTransport(fake.handler)),
    )

    async def record_usage(**kwargs):
        return None

    monkeypatch.setattr("api.domains.service_costs.service.record_usage", record_usage)
    return fake


async def _verify_sender(client, admin: User, email: str) -> dict:
    requested = await client.post(
        "/admin/notifications/senders/request", headers=_auth(admin), json={"email": email},
    )
    assert requested.status_code == 200, requested.text
    verified = await client.post(
        "/admin/notifications/senders/verify", headers=_auth(admin),
        json={"email": email, "code": requested.json()["debug_code"]},
    )
    assert verified.status_code == 200, verified.text
    return verified.json()


@pytest.mark.asyncio
async def test_sender_otp_verifies_an_arbitrary_domain_and_lists_it(client, otp_provider):
    admin = await _user(admin=True)
    email = "marketing@example.com"
    requested = await client.post(
        "/admin/notifications/senders/request", headers=_auth(admin), json={"email": email},
    )
    assert requested.status_code == 200, requested.text
    assert requested.json()["email"] == email
    code = requested.json()["debug_code"]

    wrong = await client.post(
        "/admin/notifications/senders/verify", headers=_auth(admin),
        json={"email": email, "code": "000000"},
    )
    assert wrong.status_code == 400
    verified = await client.post(
        "/admin/notifications/senders/verify", headers=_auth(admin),
        json={"email": email, "code": code},
    )
    assert verified.status_code == 200, verified.text
    assert verified.json()["email"] == email

    repeated = await client.post(
        "/admin/notifications/senders/verify", headers=_auth(admin),
        json={"email": email, "code": code},
    )
    assert repeated.status_code == 200, repeated.text
    assert repeated.json()["id"] == verified.json()["id"]

    senders = await client.get("/admin/notifications/senders", headers=_auth(admin))
    assert senders.status_code == 200
    assert {item["email"] for item in senders.json()["items"]} == {
        "admin@broka.co.ke", "marketing@example.com",
    }
    async with AsyncSessionLocal() as db:
        assert (await db.execute(select(func.count(AdminNotificationSender.id)))).scalar_one() == 1


@pytest.mark.asyncio
async def test_sender_verification_requires_admin_and_a_matching_purpose(client, otp_provider):
    admin = await _user(admin=True)
    customer = await _user()
    email = "purpose@example.com"
    refused = await client.post(
        "/admin/notifications/senders/request", headers=_auth(customer), json={"email": email},
    )
    assert refused.status_code == 403

    requested = await client.post(
        "/admin/notifications/senders/request", headers=_auth(admin), json={"email": email},
    )
    sender_code = requested.json()["debug_code"]
    registration = await client.post("/auth/email/otp/request", json={"email": email})
    registration_code = registration.json()["debug_code"]
    assert registration_code != sender_code
    wrong_purpose = await client.post(
        "/admin/notifications/senders/verify", headers=_auth(admin),
        json={"email": email, "code": registration_code},
    )
    assert wrong_purpose.status_code == 400


@pytest.mark.asyncio
async def test_contact_filters_preview_without_accepting_user_ids(client):
    admin = await _user(admin=True)
    alice = await _user(name="Alice Wanjiru", phone="+254700000001", email="alice@example.com")
    bob = await _user(name="Bob Otieno", phone="0712345678", email="bob@example.net")
    await _user(name="Flagged Alice", phone="+254700000002", email="flagged@example.com", flagged=True)
    await _user(name="Suspended Alice", phone="+254700000003", email="suspended@example.com", suspended=True)

    by_name = await client.post(
        "/admin/notifications/preview", headers=_auth(admin),
        json={"channel": "sms", "audience": {"kind": "selected", "name": "Alice"}},
    )
    assert by_name.status_code == 200, by_name.text
    assert by_name.json()["count"] == 1

    by_phone = await client.post(
        "/admin/notifications/preview", headers=_auth(admin),
        json={"channel": "sms", "audience": {"kind": "selected", "phone": "+254712345678"}},
    )
    assert by_phone.status_code == 200, by_phone.text
    assert by_phone.json()["count"] == 1

    by_email = await client.post(
        "/admin/notifications/preview", headers=_auth(admin),
        json={"channel": "email", "audience": {"kind": "selected", "email": "BOB@example.net"}},
    )
    assert by_email.status_code == 200, by_email.text
    assert by_email.json()["count"] == 1

    all_users = await client.post(
        "/admin/notifications/preview", headers=_auth(admin),
        json={"channel": "sms", "audience": {"kind": "all"}},
    )
    assert all_users.status_code == 200
    assert all_users.json()["count"] == 3

    rejected = await client.post(
        "/admin/notifications/preview", headers=_auth(admin),
        json={"channel": "sms", "audience": {"kind": "selected", "user_id": alice.id}},
    )
    assert rejected.status_code == 422
    assert bob.id != alice.id


@pytest.mark.asyncio
async def test_sms_broadcast_is_idempotent_and_delivered_once(client, monkeypatch):
    admin = await _user(admin=True)
    bob = await _user(name="Bob Otieno", phone="0712345678", email="bob@example.net")
    calls = []

    async def fake_sms(phone, text):
        calls.append((phone, text))
        return True, "texin", "sms_1", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)
    body = {
        "message": "Your BROKA appointment is confirmed.",
        "audience": {"kind": "selected", "phone": "+254712345678"},
    }
    key = _key()
    first = await _post(client, admin, "/admin/notifications/sms", body, key)
    assert first.status_code == 202, first.text
    assert first.json()["recipient_count"] == 1
    assert first.json()["queue_complete"] is True
    broadcast_id = first.json()["id"]

    repeated = await _post(client, admin, "/admin/notifications/sms", body, key)
    assert repeated.status_code == 202
    assert repeated.json()["id"] == broadcast_id
    changed = await _post(client, admin, "/admin/notifications/sms", {**body, "message": "Changed"}, key)
    assert changed.status_code == 409

    await outbox.process_due()
    assert calls == [("254712345678", body["message"])]
    detail = await client.get(f"/admin/notifications/{broadcast_id}", headers=_auth(admin))
    assert detail.status_code == 200
    assert detail.json()["status"] == "completed"
    assert detail.json()["delivery"]["sent"] == 1
    await outbox.process_due()
    assert len(calls) == 1
    async with AsyncSessionLocal() as db:
        assert (await db.execute(select(func.count(AdminNotificationBroadcast.id)))).scalar_one() == 1
        assert (await db.execute(select(func.count(NotificationDelivery.id)))).scalar_one() == 1
    assert bob.phone == "0712345678"


@pytest.mark.asyncio
async def test_cached_idempotency_replay_validates_the_payload(client):
    admin = await _user(admin=True)
    await _user(name="Bob Otieno", phone="0712345678", email="bob@example.net")
    body = {
        "message": "Your BROKA appointment is confirmed.",
        "audience": {"kind": "selected", "phone": "+254712345678"},
    }
    key = _key()
    first = await _post(client, admin, "/admin/notifications/sms", body, key)
    assert first.status_code == 202, first.text

    guard = notification_router.idempotency_guard
    previous = app.dependency_overrides.get(guard)

    async def cached_guard():
        yield IdempotencyResult(key=key, cached=True, response=first.json())

    app.dependency_overrides[guard] = cached_guard
    try:
        repeated = await _post(client, admin, "/admin/notifications/sms", body, key)
        assert repeated.status_code == 202, repeated.text
        assert repeated.json()["id"] == first.json()["id"]

        changed = await _post(
            client, admin, "/admin/notifications/sms", {**body, "message": "Changed"}, key,
        )
        assert changed.status_code == 409, changed.text
    finally:
        if previous is None:
            app.dependency_overrides.pop(guard, None)
        else:
            app.dependency_overrides[guard] = previous


@pytest.mark.asyncio
async def test_all_sms_audience_uses_every_eligible_contact(client, monkeypatch):
    admin = await _user(admin=True)
    await _user(name="One", phone="+254700000011", email="one@example.com")
    await _user(name="Two", phone="+254700000012", email="two@example.com")
    calls = []

    async def fake_sms(phone, text):
        calls.append(phone)
        return True, "texin", "sms_2", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)
    preview = await client.post(
        "/admin/notifications/preview", headers=_auth(admin),
        json={"channel": "sms", "audience": {"kind": "all"}},
    )
    expected = preview.json()["count"]
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "A platform update", "audience": {"kind": "all"},
    })
    assert response.status_code == 202, response.text
    assert response.json()["recipient_count"] == expected
    await outbox.process_due()
    assert len(calls) == expected


@pytest.mark.asyncio
async def test_email_broadcast_uses_verified_custom_sender(client, resend, otp_provider):
    admin = await _user(admin=True)
    recipient = await _user(name="Alice", phone="+254700000021", email="alice@example.com")
    await _verify_sender(client, admin, "marketing@example.com")
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Marketing update",
        "message": "A message from marketing.",
        "sender": "marketing@example.com",
        "audience": {"kind": "selected", "email": "alice@example.com"},
    })
    assert response.status_code == 202, response.text
    assert response.json()["sender_email"] == "marketing@example.com"
    broadcast_id = response.json()["id"]
    await outbox.process_due()

    assert len(resend.calls) == 1
    call = resend.calls[0]
    assert call["json"]["from"] == "marketing@example.com"
    assert call["json"]["reply_to"] == "marketing@example.com"
    assert call["json"]["to"] == [recipient.email]
    assert call["json"]["subject"] == "Marketing update"
    assert call["headers"]["idempotency-key"]
    detail = await client.get(f"/admin/notifications/{broadcast_id}", headers=_auth(admin))
    assert detail.json()["delivery"]["sent"] == 1


@pytest.mark.asyncio
async def test_email_broadcast_rejects_an_unverified_sender(client, resend):
    admin = await _user(admin=True)
    await _user(name="Alice", phone="+254700000022", email="alice@example.com")
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello",
        "message": "This must not be queued.",
        "sender": "unknown@example.com",
        "audience": {"kind": "all"},
    })
    assert response.status_code == 422
    assert resend.calls == []
    async with AsyncSessionLocal() as db:
        assert (await db.execute(select(func.count(AdminNotificationBroadcast.id)))).scalar_one() == 0


@pytest.mark.asyncio
async def test_large_audience_finishes_expansion_in_the_worker(client, monkeypatch):
    admin = await _user(admin=True)
    for index in range(3):
        await _user(name=f"User {index}", phone=f"+25470000010{index}", email=f"user{index}@example.com")
    monkeypatch.setattr(notification_service, "BATCH_SIZE", 2)

    async def fake_sms(phone, text):
        return True, "texin", f"sms_{phone}", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Batch update", "audience": {"kind": "all"},
    })
    assert response.status_code == 202, response.text
    assert response.json()["queue_complete"] is False
    broadcast_id = response.json()["id"]

    await outbox.process_due()
    detail = await client.get(f"/admin/notifications/{broadcast_id}", headers=_auth(admin))
    assert detail.json()["queue_complete"] is True
    assert detail.json()["delivery"]["total"] == 4
    assert detail.json()["delivery"]["sent"] == 4
    assert detail.json()["status"] == "completed"


@pytest.mark.asyncio
async def test_email_retry_reuses_the_provider_idempotency_key(client, resend):
    admin = await _user(admin=True)
    await _user(name="Alice", phone="+254700000031", email="alice@example.com")
    resend.answers = [(500, {"message": "temporary"}), (200, {"id": "re_retry"})]
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Retry test",
        "message": "This message is retried safely.",
        "audience": {"kind": "selected", "email": "alice@example.com"},
    })
    assert response.status_code == 202, response.text
    broadcast_id = response.json()["id"]

    await outbox.process_due()
    assert len(resend.calls) == 1
    async with AsyncSessionLocal() as db:
        delivery = (await db.execute(select(NotificationDelivery).where(
            NotificationDelivery.source_id == broadcast_id,
        ))).scalar_one()
        delivery.next_attempt_at = datetime.utcnow() - timedelta(seconds=1)
        await db.commit()

    await outbox.process_due()
    assert len(resend.calls) == 2
    first_key = resend.calls[0]["headers"]["idempotency-key"]
    second_key = resend.calls[1]["headers"]["idempotency-key"]
    assert first_key == second_key
    detail = await client.get(f"/admin/notifications/{broadcast_id}", headers=_auth(admin))
    assert detail.json()["delivery"]["sent"] == 1
    assert detail.json()["status"] == "completed"
