"""Administrator SMS and email broadcasts (api/domains/admin_notifications).

What these hold to:
  * an audience is all eligible users or people picked by phone number or
    email address - never an account id;
  * consent: offers go only to people who said yes to them, announcement
    emails skip anyone who unsubscribed, and the checks run again at send
    time;
  * only proven contacts are used (an unverified number only when the
    administrator widens an SMS announcement on purpose);
  * a broadcast never stands in front of order texts (the transactional
    sweep leaves it alone) and its lane keeps to its time budget;
  * quiet hours, scheduling, cancellation, personalisation, the one-click
    unsubscribe, verified senders with names, idempotent queuing and
    provider retries that never send twice.
"""
from __future__ import annotations

import json
import uuid
from dataclasses import replace
from datetime import datetime, timedelta

import httpx
import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, func, select, update

import api.core.email as email_mod
import api.core.notification_outbox as outbox
import api.domains.auth.service as auth_service
from api.core.config import settings
from api.core.email import ConsoleEmail
from api.core.idempotency import IdempotencyResult
from api.database import (
    AsyncSessionLocal, AuditLog, EmailOtp, PhoneOtp, User, init_db, reset_engine,
)
from api.domains.admin_notifications import content
from api.domains.admin_notifications import delivery as lane
from api.domains.admin_notifications import router as notification_router
from api.domains.admin_notifications import service as notification_service
from api.models.admin_notification import AdminNotificationBroadcast, AdminNotificationSender
from api.models.notification import NotificationConsentEvent, NotificationDelivery, NotificationPreference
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
        from api.models.admin_governance import (
            AdminSecurityProfile, AdminUserPermission, AdminUserRole,
        )
        from api.models.user_activity import UserSession
        for model in (
            # Session/RBAC/profile rows written by make_admin_session_headers reference users.
            UserSession, AdminUserPermission, AdminUserRole, AdminSecurityProfile,
            NotificationDelivery, AdminNotificationBroadcast, AdminNotificationSender,
            NotificationConsentEvent, NotificationPreference, EmailOtp, PhoneOtp, User,  # audit_logs is append-only
        ):
            await db.execute(delete(model))
        await db.commit()
    email_mod._domain_cache.update({"at": None, "value": None})
    yield


@pytest.fixture(autouse=True)
def fast_lane(monkeypatch):
    """No pacing and no quiet hours unless a test asks for them: the clock
    of the machine running the suite must not decide what is sent."""
    monkeypatch.setattr(lane, "settings", replace(
        settings, admin_broadcast_sms_per_second=10_000, admin_broadcast_email_per_second=10_000,
        admin_broadcast_concurrency=2, admin_broadcast_pass_seconds=20,
    ))
    monkeypatch.setattr(outbox, "quiet_hours_until", lambda now: None)


@pytest.fixture
def texts(monkeypatch):
    calls = []

    async def fake_sms(phone, text):
        calls.append((phone, text))
        return True, "texin", f"sms_{len(calls)}", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)
    return calls


async def _user(*, admin: bool = False, name: str | None = None, nickname: str | None = None,
                phone: str | None = None, email: str | None = None, flagged: bool = False,
                suspended: bool = False, phone_verified: bool = True, email_verified: bool = True,
                trust: int | None = 100) -> User:
    tag = uuid.uuid4().hex[:10]
    phone_suffix = f"{uuid.uuid4().int % 100000000:08d}"
    user = User(
        name=name or f"User {tag}",
        nickname=nickname,
        phone=phone or f"+2547{phone_suffix}",
        email=email if email is not None else f"{tag}@example.com",
        password_hash="x",
        is_admin=admin,
        trust_score=trust,
        is_flagged=flagged,
        account_status="suspended" if suspended else "active",
        phone_verified=phone_verified,
        email_verified=email_verified,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _prefs(user: User, **values) -> None:
    async with AsyncSessionLocal() as db:
        row = await db.get(NotificationPreference, user.id)
        if row is None:
            row = NotificationPreference(user_id=user.id, marketing_sms=False, updated_at=datetime.utcnow())
            db.add(row)
        for key, value in values.items():
            setattr(row, key, value)
        await db.commit()


async def _auth(user) -> dict:
    from tests.admin_support import make_admin_session_headers
    return await make_admin_session_headers(user)


def _key() -> str:
    return uuid.uuid4().hex


async def _post(client, user: User, path: str, body: dict, key: str | None = None):
    headers = await _auth(user)
    headers["X-Idempotency-Key"] = key or _key()
    return await client.post(path, headers=headers, json=body)


async def _deliveries(broadcast_id: str) -> list[NotificationDelivery]:
    async with AsyncSessionLocal() as db:
        return list((await db.execute(
            select(NotificationDelivery).where(NotificationDelivery.source_id == broadcast_id)
        )).scalars().all())


async def _detail(client, admin: User, broadcast_id: str) -> dict:
    response = await client.get(f"/admin/notifications/{broadcast_id}", headers=await _auth(admin))
    assert response.status_code == 200, response.text
    return response.json()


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
        self.answers = [(200, {"id": "re_broadcast_1"}, {})]
        self.domains = [{"name": "example.com", "status": "verified"}]

    def handler(self, request: httpx.Request) -> httpx.Response:
        if request.url.path == "/domains":
            return httpx.Response(200, json={"object": "list", "data": self.domains})
        self.calls.append({"headers": dict(request.headers), "json": json.loads(request.content)})
        status, body, headers = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        return httpx.Response(status, json=body, headers=headers)


@pytest.fixture
def resend(monkeypatch):
    fake = FakeResend()
    configured = replace(settings, resend_api_key="re_test_key",
                         public_api_base_url="https://api.broka.test")
    monkeypatch.setattr(email_mod, "settings", configured)
    monkeypatch.setattr(content, "settings", configured)
    monkeypatch.setattr(
        email_mod, "_admin_http_client",
        lambda: httpx.AsyncClient(transport=httpx.MockTransport(fake.handler)),
    )

    async def record_usage(**kwargs):
        return None

    monkeypatch.setattr("api.domains.service_costs.service.record_usage", record_usage)
    return fake


async def _verify_sender(client, admin: User, email: str, display_name: str | None = None) -> dict:
    requested = await client.post(
        "/admin/notifications/senders/request", headers=await _auth(admin),
        json={"email": email, **({"display_name": display_name} if display_name else {})},
    )
    assert requested.status_code == 200, requested.text
    verified = await client.post(
        "/admin/notifications/senders/verify", headers=await _auth(admin),
        json={"email": email, "code": requested.json()["debug_code"],
              **({"display_name": display_name} if display_name else {})},
    )
    assert verified.status_code == 200, verified.text
    return verified.json()


# ── Senders ──────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_sender_otp_verifies_an_arbitrary_domain_with_a_display_name(client, otp_provider, resend):
    admin = await _user(admin=True, name="Founder Admin")
    email = "marketing@example.com"
    requested = await client.post(
        "/admin/notifications/senders/request", headers=await _auth(admin), json={"email": email},
    )
    assert requested.status_code == 200, requested.text
    assert otp_provider.calls[0]["subject"].endswith("BROKA sender verification code")
    code = requested.json()["debug_code"]

    wrong = await client.post(
        "/admin/notifications/senders/verify", headers=await _auth(admin),
        json={"email": email, "code": "000000"},
    )
    assert wrong.status_code == 400
    verified = await client.post(
        "/admin/notifications/senders/verify", headers=await _auth(admin),
        json={"email": email, "code": code, "display_name": "BROKA Marketing"},
    )
    assert verified.status_code == 200, verified.text
    body = verified.json()
    assert body["from_header"] == "BROKA Marketing <marketing@example.com>"
    assert body["domain_status"] == "verified"
    assert body["added_by"] == "Founder Admin"

    repeated = await client.post(
        "/admin/notifications/senders/verify", headers=await _auth(admin), json={"email": email, "code": code},
    )
    assert repeated.status_code == 200 and repeated.json()["id"] == body["id"]

    senders = await client.get("/admin/notifications/senders", headers=await _auth(admin))
    assert senders.status_code == 200
    items = {item["email"]: item for item in senders.json()["items"]}
    assert set(items) == {"admin@broka.co.ke", "marketing@example.com"}
    assert items["admin@broka.co.ke"]["is_default"] is True
    # broka.co.ke is not one of the team's Resend domains in this fake.
    assert items["admin@broka.co.ke"]["domain_status"] == "not_found"


@pytest.mark.asyncio
async def test_sender_routes_require_an_admin_and_codes_do_not_cross_purposes(client, otp_provider):
    admin = await _user(admin=True)
    customer = await _user()
    email = "purpose@example.com"
    refused = await client.post(
        "/admin/notifications/senders/request", headers=await _auth(customer), json={"email": email},
    )
    assert refused.status_code == 403

    requested = await client.post(
        "/admin/notifications/senders/request", headers=await _auth(admin), json={"email": email},
    )
    sender_code = requested.json()["debug_code"]
    registration = await client.post("/auth/email/otp/request", json={"email": email})
    registration_code = registration.json()["debug_code"]
    assert registration_code != sender_code
    wrong_purpose = await client.post(
        "/admin/notifications/senders/verify", headers=await _auth(admin),
        json={"email": email, "code": registration_code},
    )
    assert wrong_purpose.status_code == 400


@pytest.mark.asyncio
async def test_a_display_name_that_could_forge_a_header_is_refused(client, otp_provider):
    admin = await _user(admin=True)
    response = await client.post(
        "/admin/notifications/senders/request", headers=await _auth(admin),
        json={"email": "x@example.com", "display_name": "Bank <ceo@bank.example>"},
    )
    assert response.status_code == 422


@pytest.mark.asyncio
async def test_rename_and_remove_a_sender(client, otp_provider, resend, texts):
    admin = await _user(admin=True)
    recipient = await _user(email="reader@example.org")
    sender = await _verify_sender(client, admin, "news@example.com", "BROKA News")

    renamed = await client.patch(
        f"/admin/notifications/senders/{sender['id']}", headers=await _auth(admin),
        json={"display_name": "BROKA Weekly"},
    )
    assert renamed.status_code == 200, renamed.text
    assert renamed.json()["from_header"] == "BROKA Weekly <news@example.com>"

    # In use by a broadcast still to send: it cannot be removed.
    queued = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello", "message": "News.", "sender": "news@example.com",
        "audience": {"kind": "selected", "contacts": [recipient.email]},
        "scheduled_for": (datetime.utcnow() + timedelta(hours=2)).isoformat() + "Z",
    })
    assert queued.status_code == 202, queued.text
    blocked = await client.post(f"/admin/notifications/senders/{sender['id']}/remove", headers=await _auth(admin))
    assert blocked.status_code == 409
    cancel = await client.post(f"/admin/notifications/{queued.json()['id']}/cancel", headers=await _auth(admin))
    assert cancel.status_code == 200, cancel.text

    removed = await client.post(f"/admin/notifications/senders/{sender['id']}/remove", headers=await _auth(admin))
    assert removed.status_code == 200, removed.text
    listed = await client.get("/admin/notifications/senders", headers=await _auth(admin))
    assert "news@example.com" not in {item["email"] for item in listed.json()["items"]}
    refused = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello", "message": "News.", "sender": "news@example.com",
        "audience": {"kind": "selected", "contacts": [recipient.email]},
    })
    assert refused.status_code == 422
    # Adding it back takes a new code.
    again = await _verify_sender(client, admin, "news@example.com")
    assert again["id"] == sender["id"]


# ── Audience ─────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_lookup_finds_people_by_name_phone_or_email_and_says_who_is_reachable(client):
    admin = await _user(admin=True)
    await _user(name="Alice Wanjiru", phone="+254700000001", email="alice@example.com")
    await _user(name="Alice Unverified", phone="+254700000002", phone_verified=False)
    await _user(name="Bob Otieno", phone="+254712345678", email="bob@example.net")

    by_name = await client.post("/admin/notifications/recipients/lookup", headers=await _auth(admin),
                                json={"channel": "sms", "query": "alice"})
    assert by_name.status_code == 200, by_name.text
    people = {item["name"]: item for item in by_name.json()["items"]}
    assert people["Alice Wanjiru"]["reachable"] is True
    assert people["Alice Wanjiru"]["key"] == "+254700000001"
    assert people["Alice Unverified"]["reason"] == "phone_unverified"

    by_phone = await client.post("/admin/notifications/recipients/lookup", headers=await _auth(admin),
                                 json={"channel": "sms", "query": "0712 345 678"})
    assert [item["name"] for item in by_phone.json()["items"]] == ["Bob Otieno"]

    marketing = await client.post("/admin/notifications/recipients/lookup", headers=await _auth(admin),
                                  json={"channel": "sms", "purpose": "marketing", "query": "Bob"})
    assert marketing.json()["items"][0]["reason"] == "not_opted_in"

    pasted = await client.post("/admin/notifications/recipients/lookup", headers=await _auth(admin), json={
        "channel": "email",
        "contacts": ["0712345678", "254712345678", "ALICE@example.com", "+254799999999", "not a contact"],
    })
    assert pasted.status_code == 200, pasted.text
    result = pasted.json()
    assert sorted(item["name"] for item in result["items"]) == ["Alice Wanjiru", "Bob Otieno"]
    assert result["unmatched"] == ["+254799999999"]
    assert result["invalid"] == ["not a contact"]


@pytest.mark.asyncio
async def test_preview_counts_only_reachable_people_and_says_why_the_rest_are_not(client):
    admin = await _user(admin=True, phone_verified=True)
    await _user(name="Verified")
    await _user(name="Unverified", phone_verified=False)
    await _user(name="Flagged", flagged=True)
    await _user(name="Suspended", suspended=True)
    await _user(name="Low trust", trust=10)

    preview = await client.post("/admin/notifications/preview", headers=await _auth(admin),
                                json={"channel": "sms", "audience": {"kind": "all"}})
    assert preview.status_code == 200, preview.text
    body = preview.json()
    # The admin and "Verified".
    assert body["count"] == 2
    assert body["matched"] == 6
    assert body["excluded"] == {"restricted": 3, "no_verified_contact": 1, "no_consent": 0}
    assert body["unverified_phones"] == 1
    assert body["allowed"] is True
    assert {person["name"] for person in body["sample"]} >= {"Verified"}

    widened = await client.post("/admin/notifications/preview", headers=await _auth(admin), json={
        "channel": "sms", "audience": {"kind": "all", "include_unverified": True},
    })
    assert widened.json()["count"] == 3

    not_for_offers = await client.post("/admin/notifications/preview", headers=await _auth(admin), json={
        "channel": "sms", "purpose": "marketing", "audience": {"kind": "all", "include_unverified": True},
    })
    assert not_for_offers.status_code == 422


@pytest.mark.asyncio
async def test_offers_reach_only_people_who_said_yes(client):
    admin = await _user(admin=True)
    yes_sms = await _user(name="Yes SMS")
    yes_email = await _user(name="Yes Email")
    await _user(name="No answer")
    await _prefs(yes_sms, marketing_sms=True)
    await _prefs(yes_email, marketing_email=True)

    sms = await client.post("/admin/notifications/preview", headers=await _auth(admin),
                            json={"channel": "sms", "purpose": "marketing", "audience": {"kind": "all"}})
    assert sms.json()["count"] == 1
    assert sms.json()["excluded"]["no_consent"] == 3
    email = await client.post("/admin/notifications/preview", headers=await _auth(admin),
                              json={"channel": "email", "purpose": "marketing", "audience": {"kind": "all"}})
    assert email.json()["count"] == 1


@pytest.mark.asyncio
async def test_announcement_emails_skip_unverified_and_unsubscribed_addresses(client):
    admin = await _user(admin=True)
    gone = await _user(name="Unsubscribed")
    await _prefs(gone, announcement_email=False)
    await _user(name="Unverified email", email_verified=False)
    await _user(name="No email", email="")
    preview = await client.post("/admin/notifications/preview", headers=await _auth(admin),
                                json={"channel": "email", "audience": {"kind": "all"}})
    body = preview.json()
    assert body["count"] == 1  # the admin
    assert body["excluded"]["no_consent"] == 1


@pytest.mark.asyncio
async def test_audiences_never_take_account_ids(client):
    admin = await _user(admin=True)
    alice = await _user(name="Alice")
    rejected = await client.post("/admin/notifications/preview", headers=await _auth(admin), json={
        "channel": "sms", "audience": {"kind": "selected", "user_id": alice.id},
    })
    assert rejected.status_code == 422
    not_a_contact = await client.post("/admin/notifications/preview", headers=await _auth(admin), json={
        "channel": "sms", "audience": {"kind": "selected", "contacts": [alice.id]},
    })
    assert not_a_contact.status_code == 422


# ── SMS broadcasts ───────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_sms_to_picked_people_is_idempotent_and_sent_once(client, texts):
    admin = await _user(admin=True)
    await _user(name="Bob Otieno", phone="+254712345678")
    await _user(name="Not picked")
    body = {
        "message": "Your BROKA appointment is confirmed.",
        "audience": {"kind": "selected", "contacts": ["0712345678", "+254 712 345 678"]},
    }
    key = _key()
    first = await _post(client, admin, "/admin/notifications/sms", body, key)
    assert first.status_code == 202, first.text
    assert first.json()["recipient_count"] == 1
    assert first.json()["queue_complete"] is True
    broadcast_id = first.json()["id"]

    repeated = await _post(client, admin, "/admin/notifications/sms", body, key)
    assert repeated.status_code == 202 and repeated.json()["id"] == broadcast_id
    changed = await _post(client, admin, "/admin/notifications/sms", {**body, "message": "Changed"}, key)
    assert changed.status_code == 409

    await lane.run_broadcast_lane()
    assert texts == [("254712345678", body["message"])]
    detail = await _detail(client, admin, broadcast_id)
    assert detail["status"] == "completed"
    assert detail["delivery"]["sent"] == 1
    await lane.run_broadcast_lane()
    assert len(texts) == 1
    async with AsyncSessionLocal() as db:
        assert (await db.execute(select(func.count(AdminNotificationBroadcast.id)))).scalar_one() == 1


@pytest.mark.asyncio
async def test_cached_idempotency_replay_validates_the_payload(client, texts):
    admin = await _user(admin=True)
    await _user(phone="+254712345678")
    body = {"message": "Confirmed.", "audience": {"kind": "selected", "contacts": ["+254712345678"]}}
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
        changed = await _post(client, admin, "/admin/notifications/sms", {**body, "message": "Other"}, key)
        assert changed.status_code == 409, changed.text
    finally:
        if previous is None:
            app.dependency_overrides.pop(guard, None)
        else:
            app.dependency_overrides[guard] = previous


@pytest.mark.asyncio
async def test_an_all_users_broadcast_is_expanded_in_pages_and_reaches_every_eligible_account(
    client, texts, monkeypatch,
):
    admin = await _user(admin=True)
    for index in range(4):
        await _user(name=f"User {index}")
    await _user(name="Unverified", phone_verified=False)
    await _user(name="Flagged", flagged=True)
    monkeypatch.setattr(notification_service, "BATCH_SIZE", 2)

    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "A platform update", "audience": {"kind": "all"},
    })
    assert response.status_code == 202, response.text
    assert response.json()["queue_complete"] is False
    assert response.json()["recipient_count"] == 5
    broadcast_id = response.json()["id"]

    await lane.run_broadcast_lane()
    detail = await _detail(client, admin, broadcast_id)
    assert detail["queue_complete"] is True
    assert detail["delivery"]["total"] == 5
    assert detail["delivery"]["sent"] == 5
    assert detail["status"] == "completed"
    assert len(texts) == 5


@pytest.mark.asyncio
async def test_the_transactional_sweep_never_sends_a_broadcast(client, texts):
    admin = await _user(admin=True)
    await _user(phone="+254712345678")
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Update", "audience": {"kind": "selected", "contacts": ["+254712345678"]},
    })
    assert response.status_code == 202, response.text
    await outbox.process_due()
    assert texts == []
    [row] = await _deliveries(response.json()["id"])
    assert row.status == "pending"


@pytest.mark.asyncio
async def test_the_lane_keeps_to_its_time_budget(client, texts):
    admin = await _user(admin=True)
    await _user(phone="+254712345678")
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Update", "audience": {"kind": "selected", "contacts": ["+254712345678"]},
    })
    report = await lane.run_broadcast_lane(budget_seconds=0)
    assert report["more"] is True
    assert texts == []
    await lane.run_broadcast_lane()
    assert len(texts) == 1
    assert (await _detail(client, admin, response.json()["id"]))["status"] == "completed"


@pytest.mark.asyncio
async def test_marketing_texts_carry_the_opt_out_line_and_respect_a_later_no(client, texts):
    admin = await _user(admin=True)
    stays = await _user(name="Jane Doe", nickname="Janey", phone="+254700000101")
    leaves = await _user(name="Leaves", phone="+254700000102")
    await _prefs(stays, marketing_sms=True)
    await _prefs(leaves, marketing_sms=True)

    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Hi {first_name}, 10% off this weekend.", "purpose": "marketing",
        "audience": {"kind": "all"},
    })
    assert response.status_code == 202, response.text
    assert response.json()["recipient_count"] == 2
    # Said no after it was queued: not sent.
    await _prefs(leaves, marketing_sms=False)
    await lane.run_broadcast_lane()
    assert texts == [("254700000101",
                      f"Hi Janey, 10% off this weekend.\n{content.sms_opt_out_line()}")]
    detail = await _detail(client, admin, response.json()["id"])
    assert detail["delivery"]["skipped"] == 1
    assert detail["delivery"]["reasons"] == {"opted_out": 1}


@pytest.mark.asyncio
async def test_unknown_placeholders_and_unsendable_texts_are_refused(client, texts):
    admin = await _user(admin=True)
    await _user(phone="+254712345678")
    audience = {"kind": "selected", "contacts": ["+254712345678"]}
    placeholder = await _post(client, admin, "/admin/notifications/sms",
                              {"message": "Hi {name}", "audience": audience})
    assert placeholder.status_code == 422
    emoji = await _post(client, admin, "/admin/notifications/sms", {"message": "🎉🎉", "audience": audience})
    assert emoji.status_code == 422
    assert "SMS" in emoji.json()["detail"]


@pytest.mark.asyncio
async def test_quiet_hours_hold_texts_unless_an_announcement_is_urgent(client, texts, monkeypatch):
    admin = await _user(admin=True)
    await _user(phone="+254712345678")
    wake = datetime.utcnow() + timedelta(hours=6)
    monkeypatch.setattr(outbox, "quiet_hours_until", lambda now: wake)
    audience = {"kind": "selected", "contacts": ["+254712345678"]}

    held = await _post(client, admin, "/admin/notifications/sms", {"message": "Morning news", "audience": audience})
    await lane.run_broadcast_lane()
    assert texts == []
    [row] = await _deliveries(held.json()["id"])
    assert row.status == "pending" and row.next_attempt_at == wake and row.attempts == 0
    # The dashboard can say why it is waiting, and until when.
    detail = await _detail(client, admin, held.json()["id"])
    assert detail["delivery"]["waiting"] == {"quiet_hours": 1}
    assert detail["delivery"]["next_attempt_at"] == wake.isoformat() + "Z"

    urgent = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Outage: payments are paused", "audience": audience, "respect_quiet_hours": False,
    })
    assert urgent.status_code == 202, urgent.text
    await lane.run_broadcast_lane()
    assert [text for _, text in texts] == ["Outage: payments are paused"]

    offers_at_night = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Offer", "purpose": "marketing", "audience": {"kind": "all"}, "respect_quiet_hours": False,
    })
    assert offers_at_night.status_code == 422


@pytest.mark.asyncio
async def test_a_scheduled_broadcast_waits_and_reads_its_audience_when_it_starts(client, texts):
    admin = await _user(admin=True)
    start = datetime.utcnow() + timedelta(hours=3)
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Starts later", "audience": {"kind": "all"},
        "scheduled_for": start.isoformat() + "Z",
    })
    assert response.status_code == 202, response.text
    assert response.json()["status"] == "scheduled"
    broadcast_id = response.json()["id"]
    await lane.run_broadcast_lane()
    assert texts == [] and await _deliveries(broadcast_id) == []

    # Someone joins before it starts, then the start time comes.
    await _user(name="Joined later", phone="+254700000555")
    async with AsyncSessionLocal() as db:
        await db.execute(update(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
                         .values(scheduled_for=datetime.utcnow() - timedelta(seconds=1)))
        await db.commit()
    await lane.run_broadcast_lane()
    assert sorted(phone for phone, _ in texts) == sorted([admin.phone.lstrip("+"), "254700000555"])


@pytest.mark.asyncio
async def test_schedules_in_the_past_or_too_far_ahead_are_refused(client):
    admin = await _user(admin=True)
    for when in (datetime.utcnow() - timedelta(hours=1), datetime.utcnow() + timedelta(days=45)):
        response = await _post(client, admin, "/admin/notifications/sms", {
            "message": "x", "audience": {"kind": "all"}, "scheduled_for": when.isoformat() + "Z",
        })
        assert response.status_code == 422, response.text


@pytest.mark.asyncio
async def test_cancelling_stops_everything_not_yet_sent(client, texts):
    admin = await _user(admin=True)
    await _user(phone="+254700000201")
    await _user(phone="+254700000202")
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Do not send", "audience": {"kind": "selected", "contacts": ["+254700000201", "+254700000202"]},
        "scheduled_for": (datetime.utcnow() + timedelta(hours=1)).isoformat() + "Z",
    })
    broadcast_id = response.json()["id"]
    cancelled = await client.post(f"/admin/notifications/{broadcast_id}/cancel", headers=await _auth(admin))
    assert cancelled.status_code == 200, cancelled.text
    assert cancelled.json()["status"] == "cancelled"
    assert cancelled.json()["delivery"]["cancelled"] == 2
    again = await client.post(f"/admin/notifications/{broadcast_id}/cancel", headers=await _auth(admin))
    assert again.status_code == 200
    async with AsyncSessionLocal() as db:
        await db.execute(update(NotificationDelivery).where(NotificationDelivery.source_id == broadcast_id)
                         .values(next_attempt_at=datetime.utcnow() - timedelta(seconds=1)))
        await db.commit()
    await lane.run_broadcast_lane()
    assert texts == []

    done = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Done", "audience": {"kind": "selected", "contacts": ["+254700000201"]},
    })
    await lane.run_broadcast_lane()
    late = await client.post(f"/admin/notifications/{done.json()['id']}/cancel", headers=await _auth(admin))
    assert late.status_code == 409


@pytest.mark.asyncio
async def test_a_provider_that_accepts_nothing_stops_the_broadcast(client, monkeypatch):
    admin = await _user(admin=True)
    for index in range(5):
        await _user(phone=f"+25470000030{index}")
    monkeypatch.setattr(lane, "FAILURES_BEFORE_STOP", 3)
    monkeypatch.setattr(lane, "DUE_PAGE", 3)

    async def refuse(phone, text):
        return False, "texin", None, "rejected"

    monkeypatch.setattr(outbox, "_send_sms", refuse)
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Broken", "audience": {"kind": "all"},
    })
    await lane.run_broadcast_lane(budget_seconds=5)
    detail = await _detail(client, admin, response.json()["id"])
    assert detail["status"] == "failed"
    assert detail["failure_reason"] == "provider_rejecting"
    assert detail["delivery"]["pending"] == 0
    assert detail["delivery"]["cancelled"] >= 1


# ── Email broadcasts ─────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_email_broadcast_from_a_verified_sender_carries_an_unsubscribe_link(
    client, resend, otp_provider,
):
    admin = await _user(admin=True)
    recipient = await _user(name="Alice Njeri", email="alice@example.com")
    await _verify_sender(client, admin, "marketing@example.com", "BROKA Marketing")
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello {first_name}",
        "message": "Hi {first_name},\n\nSomething new on BROKA.",
        "sender": "marketing@example.com",
        "audience": {"kind": "selected", "contacts": ["ALICE@example.com"]},
    })
    assert response.status_code == 202, response.text
    assert response.json()["sender_email"] == "marketing@example.com"
    await lane.run_broadcast_lane()

    assert len(resend.calls) == 1
    call = resend.calls[0]
    payload = call["json"]
    assert payload["from"] == "BROKA Marketing <marketing@example.com>"
    assert payload["reply_to"] == "marketing@example.com"
    assert payload["to"] == [recipient.email]
    assert payload["subject"] == "Hello Alice"
    assert payload["text"].startswith("Hi Alice,\n\nSomething new on BROKA.")
    link = payload["headers"]["List-Unsubscribe"].strip("<>")
    assert link.startswith("https://api.broka.test/notifications/unsubscribe/")
    assert payload["headers"]["List-Unsubscribe-Post"] == "List-Unsubscribe=One-Click"
    assert link in payload["text"] and link in payload["html"]
    assert call["headers"]["idempotency-key"]
    assert (await _detail(client, admin, response.json()["id"]))["delivery"]["sent"] == 1


@pytest.mark.asyncio
async def test_email_broadcasts_need_a_verified_sender_and_an_unsubscribe_address(client, resend, monkeypatch):
    admin = await _user(admin=True)
    await _user(email="alice@example.com")
    unknown = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello", "message": "x", "sender": "unknown@example.com",
        "audience": {"kind": "all"},
    })
    assert unknown.status_code == 422
    monkeypatch.setattr(content, "settings", replace(settings, public_api_base_url=""))
    no_link = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello", "message": "x", "audience": {"kind": "all"},
    })
    assert no_link.status_code == 503
    assert no_link.headers["x-error-code"] == "unsubscribe_not_configured"
    assert resend.calls == []
    async with AsyncSessionLocal() as db:
        assert (await db.execute(select(func.count(AdminNotificationBroadcast.id)))).scalar_one() == 0


@pytest.mark.asyncio
async def test_email_retry_reuses_the_provider_key_and_a_rate_limit_costs_no_try(client, resend):
    admin = await _user(admin=True)
    await _user(email="alice@example.com")
    resend.answers = [
        (429, {"message": "slow down"}, {"retry-after": "7"}),
        (500, {"message": "temporary"}, {}),
        (200, {"id": "re_retry"}, {}),
    ]
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Retry test", "message": "Retried safely.",
        "audience": {"kind": "selected", "contacts": ["alice@example.com"]},
    })
    broadcast_id = response.json()["id"]

    async def make_due():
        async with AsyncSessionLocal() as db:
            await db.execute(update(NotificationDelivery).where(NotificationDelivery.source_id == broadcast_id)
                             .values(next_attempt_at=datetime.utcnow() - timedelta(seconds=1)))
            await db.commit()

    await lane.run_broadcast_lane()
    [row] = await _deliveries(broadcast_id)
    assert row.status == "pending" and row.failure_category == "provider_limit" and row.attempts == 0
    await make_due()
    await lane.run_broadcast_lane()
    await make_due()
    await lane.run_broadcast_lane()
    assert len(resend.calls) == 3
    assert len({call["headers"]["idempotency-key"] for call in resend.calls}) == 1
    detail = await _detail(client, admin, broadcast_id)
    assert detail["delivery"]["sent"] == 1 and detail["status"] == "completed"


@pytest.mark.asyncio
async def test_a_refused_sender_stops_the_broadcast_instead_of_failing_everyone(client, resend):
    admin = await _user(admin=True)
    for index in range(4):
        await _user(email=f"reader{index}@example.org")
    resend.answers = [(403, {"message": "domain not verified"}, {})]
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "Hello", "message": "x", "audience": {"kind": "all"},
    })
    await lane.run_broadcast_lane()
    detail = await _detail(client, admin, response.json()["id"])
    assert detail["status"] == "failed"
    assert detail["failure_reason"] == "sender_refused"
    assert len(resend.calls) <= 2  # at most the sends already in flight
    assert detail["delivery"]["pending"] == 0


@pytest.mark.asyncio
async def test_one_click_unsubscribe_turns_announcements_off(client, resend):
    admin = await _user(admin=True)
    reader = await _user(email="reader@example.org")
    response = await _post(client, admin, "/admin/notifications/email", {
        "subject": "News", "message": "x", "audience": {"kind": "selected", "contacts": [reader.email]},
    })
    await lane.run_broadcast_lane()
    link = resend.calls[0]["json"]["headers"]["List-Unsubscribe"].strip("<>")
    path = link.replace("https://api.broka.test", "")

    page = await client.get(path)
    assert page.status_code == 200 and "Unsubscribe" in page.text
    async with AsyncSessionLocal() as db:
        assert await db.get(NotificationPreference, reader.id) is None  # a GET changes nothing

    one_click = await client.post(path, data={"List-Unsubscribe": "One-Click"})
    assert one_click.status_code == 200, one_click.text
    async with AsyncSessionLocal() as db:
        row = await db.get(NotificationPreference, reader.id)
        assert row.announcement_email is False
        event = (await db.execute(select(NotificationConsentEvent).where(
            NotificationConsentEvent.user_id == reader.id))).scalar_one()
        assert event.source == "email_link" and event.preference == "announcement_email"

    forged = path[:-4] + "AAAA"
    assert (await client.post(forged, data={"List-Unsubscribe": "One-Click"})).status_code == 404
    assert (await client.get("/notifications/unsubscribe/nonsense")).status_code == 404

    second = await _post(client, admin, "/admin/notifications/email", {
        "subject": "More news", "message": "x", "audience": {"kind": "selected", "contacts": [reader.email]},
    })
    assert second.status_code == 422  # nobody left to reach
    assert response.status_code == 202


@pytest.mark.asyncio
async def test_preferences_api_reads_and_sets_the_email_choices(client):
    user = await _user()
    changed = await client.patch("/notifications/preferences", headers=await _auth(user),
                                 json={"marketing_email": True, "announcement_email": False})
    assert changed.status_code == 200, changed.text
    preferences = changed.json()["preferences"]
    assert preferences["marketing_email"] == {"enabled": True, "chosen": True, "category": "marketing"}
    assert preferences["announcement_email"]["enabled"] is False
    fresh = await _user()
    view = (await client.get("/notifications/preferences", headers=await _auth(fresh))).json()["preferences"]
    assert view["marketing_email"]["enabled"] is False
    assert view["announcement_email"]["enabled"] is True


# ── Tests, history and recipients ────────────────────────────────────────────

@pytest.mark.asyncio
async def test_a_test_send_goes_to_the_administrator_as_a_recipient_would_see_it(client, texts, resend):
    admin = await _user(admin=True, name="Wanjiru Kamau", phone="+254711111111", email="boss@example.com")
    sms = await client.post("/admin/notifications/test", headers=await _auth(admin), json={
        "channel": "sms", "purpose": "marketing", "message": "Hi {first_name}, an offer.",
    })
    assert sms.status_code == 200, sms.text
    assert sms.json()["ok"] is True
    assert texts == [("254711111111", f"Hi Wanjiru, an offer.\n{content.sms_opt_out_line()}")]

    email = await client.post("/admin/notifications/test", headers=await _auth(admin), json={
        "channel": "email", "message": "Hello {first_name}", "subject": "Test",
    })
    assert email.status_code == 200, email.text
    assert resend.calls[0]["json"]["to"] == ["boss@example.com"]
    assert resend.calls[0]["json"]["text"].startswith("Hello Wanjiru")
    async with AsyncSessionLocal() as db:
        audits = (await db.execute(select(AuditLog).where(AuditLog.action == "admin_notification_test_sent"))).scalars().all()
    assert len(audits) == 2
    assert all("Hello" not in (row.detail or "") and "offer" not in (row.detail or "") for row in audits)


@pytest.mark.asyncio
async def test_history_and_recipients_say_what_became_of_each_person(client, texts):
    admin = await _user(admin=True)
    await _user(name="Delivered Dan", phone="+254700000401")
    await _user(name="Unverified Una", phone="+254700000402", phone_verified=False)
    first = await _post(client, admin, "/admin/notifications/sms", {
        "message": "One", "audience": {"kind": "selected", "contacts": ["+254700000401", "+254700000402"]},
    })
    assert first.json()["recipient_count"] == 1
    await lane.run_broadcast_lane()
    await _post(client, admin, "/admin/notifications/sms", {
        "message": "Two", "audience": {"kind": "selected", "contacts": ["+254700000401"]},
        "scheduled_for": (datetime.utcnow() + timedelta(hours=1)).isoformat() + "Z",
    })

    listed = await client.get("/admin/notifications?limit=1&offset=0", headers=await _auth(admin))
    assert listed.status_code == 200, listed.text
    page = listed.json()
    assert page["total"] == 2 and len(page["items"]) == 1
    assert page["items"][0]["status"] == "scheduled"
    assert page["items"][0]["created_by"]["name"]
    assert "body" not in page["items"][0]
    active = await client.get("/admin/notifications?state=active", headers=await _auth(admin))
    assert [item["preview"] for item in active.json()["items"]] == ["Two"]

    recipients = await client.get(f"/admin/notifications/{first.json()['id']}/recipients?state=sent",
                                  headers=await _auth(admin))
    assert recipients.status_code == 200, recipients.text
    assert [(item["name"], item["contact"], item["status"]) for item in recipients.json()["items"]] == [
        ("Delivered Dan", "+254700000401", "accepted"),
    ]


@pytest.mark.asyncio
async def test_finished_totals_survive_the_delivery_rows_being_pruned(client, texts):
    admin = await _user(admin=True)
    await _user(phone="+254700000501")
    response = await _post(client, admin, "/admin/notifications/sms", {
        "message": "Kept", "audience": {"kind": "selected", "contacts": ["+254700000501"]},
    })
    await lane.run_broadcast_lane()
    async with AsyncSessionLocal() as db:
        await db.execute(delete(NotificationDelivery))
        await db.commit()
    detail = await _detail(client, admin, response.json()["id"])
    assert detail["delivery"]["sent"] == 1
    assert detail["status"] == "completed"
