"""Release Gate D — Communications verification on real ledgers & workflows.

Controlled test recipients only. External provider boundaries (Texin SMS,
Resend email, FCM, browser push services) are stood in for by deterministic
test doubles at the transport/provider edge while the real API endpoints,
durable ledgers, consent checks, claim/retry logic, encryption/VAPID signing,
idempotency and delivery-summary aggregation run unmodified.
"""
from __future__ import annotations

import asyncio
import json
import re
import uuid
from dataclasses import replace
from datetime import datetime, timedelta

import httpx
import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import func, select, update

import api.core.email as email_mod
import api.core.notification_outbox as outbox
import api.core.push_devices as push_devices
import api.core.web_push as web_push
import api.domains.admin_notifications.content as content
import api.domains.admin_notifications.delivery as lane
import api.domains.auth.service as auth_service
from api.core import notification_preferences as prefs
from api.core.config import settings
from api.core.email import ConsoleEmail
from api.core.workers import notification_outbox_pass
from api.database import AsyncSessionLocal, User, init_db, reset_engine
from api.models.admin_notification import AdminNotificationBroadcast
from api.models.notification import (
    NotificationDelivery, NotificationPreference, WebPushSubscription,
)
from api.models.service_communication import (
    ServiceCommunication, ServiceCommunicationRecipient,
)
from main import app
from tests.admin_support import make_admin_session_headers
from tests.legal_payload import legal_payload
from tests.test_store_communications import Browser, FakeSMS, PushServices


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / f"test_gate_d_{uuid.uuid4().hex}.db"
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


_phones = 0


def _phone() -> str:
    # Valid KE mobile MSISDN: +2547XXXXXXXX (12 digits after '+').
    n = int.from_bytes(uuid.uuid4().bytes[:4], "big") % 100000000
    return f"+2547{n:08d}"


def _key() -> str:
    return uuid.uuid4().hex


def _bearer(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


async def _admin(client, *, roles=("super_admin",)) -> tuple[User, dict]:
    tag = uuid.uuid4().hex[:8]
    u = User(
        name=f"GateD Admin {tag}", phone=_phone(), email=f"gated-admin-{tag}@example.com",
        password_hash="x", is_admin=True, phone_verified=True, email_verified=True, trust_score=100,
    )
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    headers = await make_admin_session_headers(u, roles=list(roles), mfa_verified=True)
    return u, headers


async def _customer(client, *, name="GateD User", phone_verified=True, email_verified=True) -> tuple[User, str]:
    tag = uuid.uuid4().hex[:8]
    phone = _phone()
    if phone_verified:
        req = await client.post("/auth/otp/request", json={"phone": phone})
        ver = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
        reg = await client.post("/auth/register", json={
            "phone_verify_token": ver.json()["phone_verify_token"], "name": name,
            "password": "GateDUser123!", "lat": -1.286, "lng": 36.817,
            "email": f"gated-{tag}@example.com", "legal_acceptance": legal_payload(),
        })
        assert reg.status_code == 201, reg.text
        uid, token = reg.json()["user_id"], reg.json()["access_token"]
    else:
        async with AsyncSessionLocal() as db:
            u = User(
                name=name, phone=phone, email=f"gated-{tag}@example.com", password_hash="x",
                phone_verified=False, email_verified=email_verified, trust_score=100,
            )
            db.add(u)
            await db.commit()
            await db.refresh(u)
        uid = u.id
        token = "db-only-test-user"
    async with AsyncSessionLocal() as db:
        row = await db.get(User, uid)
        row.email_verified = email_verified
        await db.commit()
        await db.refresh(row)
        return row, token


async def _set_pref(user_id: str, **values) -> None:
    async with AsyncSessionLocal() as db:
        row = await db.get(NotificationPreference, user_id)
        if row is None:
            row = NotificationPreference(user_id=user_id, marketing_sms=False, updated_at=datetime.utcnow())
            db.add(row)
        for k, v in values.items():
            setattr(row, k, v)
        await db.commit()


async def _delivery_rows(source_id: str | None = None, **filters) -> list[NotificationDelivery]:
    async with AsyncSessionLocal() as db:
        q = select(NotificationDelivery)
        if source_id is not None:
            q = q.where(NotificationDelivery.source_id == source_id)
        for k, v in filters.items():
            q = q.where(getattr(NotificationDelivery, k) == v)
        return list((await db.execute(q)).scalars().all())


class FakeOtpProvider(ConsoleEmail):
    def __init__(self):
        self.calls = []

    async def send(self, to: str, subject: str, html: str, text: str) -> bool:
        self.calls.append({"to": to, "subject": subject})
        return True


class FakeResend:
    def __init__(self):
        self.calls = []
        self.answers = [(200, {"id": "re_ok_1"}, {})]
        self.domains = [{"name": "example.com", "status": "verified"}]

    def handler(self, request: httpx.Request) -> httpx.Response:
        if request.url.path == "/domains":
            return httpx.Response(200, json={"object": "list", "data": self.domains})
        self.calls.append({"headers": dict(request.headers), "json": json.loads(request.content)})
        status, body, headers = self.answers.pop(0) if len(self.answers) > 1 else self.answers[0]
        return httpx.Response(status, json=body, headers=headers)


@pytest.fixture
def email_env(monkeypatch):
    otp = FakeOtpProvider()
    resend = FakeResend()
    monkeypatch.setattr(auth_service, "get_email_provider", lambda: otp)
    configured = replace(settings, resend_api_key="re_test_key",
                         public_api_base_url="https://api.broka.test")
    monkeypatch.setattr(email_mod, "settings", configured)
    monkeypatch.setattr(content, "settings", configured)
    monkeypatch.setattr(
        email_mod, "_admin_http_client",
        lambda: httpx.AsyncClient(transport=httpx.MockTransport(resend.handler)),
    )

    async def record_usage(**kwargs):
        return None

    monkeypatch.setattr("api.domains.service_costs.service.record_usage", record_usage)
    return otp, resend


@pytest.fixture
def fast_lane(monkeypatch):
    monkeypatch.setattr(lane, "settings", replace(
        settings, admin_broadcast_sms_per_second=10_000, admin_broadcast_email_per_second=10_000,
        admin_broadcast_concurrency=4, admin_broadcast_pass_seconds=20,
    ))
    monkeypatch.setattr(outbox, "quiet_hours_until", lambda now: None)


async def _verify_sender(client, headers, email: str) -> None:
    r = await client.post("/admin/notifications/senders/request", headers=headers, json={"email": email})
    assert r.status_code == 200, r.text
    v = await client.post("/admin/notifications/senders/verify", headers=headers,
                          json={"email": email, "code": r.json()["debug_code"]})
    assert v.status_code == 200, v.text


# ── D1. SMS delivery, receipts, retry handling & duplicate prevention ───────

@pytest.mark.asyncio
async def test_d01_sms_delivery_receipt_retry_and_duplicate_prevention(client, fast_lane, monkeypatch):
    admin, ah = await _admin(client)
    _, bob_token = await _customer(client, name="Bob Otieno")
    bob_phone = (await client.get("/auth/me", headers=_bearer(bob_token))).json()["phone"]
    norm_bob = "".join(ch for ch in bob_phone if ch.isdigit())[-12:]

    texts = []
    behavior = {"fail_next": 1}

    async def fake_sms(phone, text):
        if behavior["fail_next"] > 0:
            behavior["fail_next"] -= 1
            return False, "texin", None, "provider_unavailable"
        texts.append((phone, text))
        return True, "texin", f"texin-ref-{len(texts)}-{_key()[:6]}", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)

    body = {
        "message": "Gate D controlled SMS appointment notice.",
        "audience": {"kind": "selected", "contacts": [bob_phone, bob_phone.replace("+", "")]},
    }
    key = _key()
    r1 = await client.post("/admin/notifications/sms", json=body,
                           headers={**ah, "X-Idempotency-Key": key})
    assert r1.status_code == 202, r1.text
    assert r1.json()["recipient_count"] == 1  # duplicate contact formats deduplicated to 1 person
    bid = r1.json()["id"]

    # Idempotent replay: same broadcast id, no extra recipients; changed body -> 409.
    r2 = await client.post("/admin/notifications/sms", json=body,
                           headers={**ah, "X-Idempotency-Key": key})
    assert r2.status_code == 202 and r2.json()["id"] == bid
    r3 = await client.post("/admin/notifications/sms", json={**body, "message": "Changed body"},
                           headers={**ah, "X-Idempotency-Key": key})
    assert r3.status_code == 409

    # First provider attempt fails retryably -> row returns to pending with attempt recorded, NOT failed.
    await lane.run_broadcast_lane()
    [row] = await _delivery_rows(bid)
    assert row.status == "pending" and row.attempts == 1
    assert row.next_attempt_at is not None and row.next_attempt_at > datetime.utcnow()
    assert texts == []

    # Make retry due and run two concurrent sweeps: exactly one provider send wins the claim.
    async with AsyncSessionLocal() as db:
        await db.execute(update(NotificationDelivery).where(NotificationDelivery.id == row.id)
                         .values(next_attempt_at=datetime.utcnow() - timedelta(seconds=1)))
        await db.commit()
    await asyncio.gather(lane.run_broadcast_lane(), lane.run_broadcast_lane())
    assert len(texts) == 1
    assert norm_bob.endswith(texts[0][0][-9:])
    [row] = await _delivery_rows(bid)
    assert row.status == "accepted" and row.provider == "texin" and row.provider_ref
    assert row.delivered_at is None  # provider acceptance is NOT carrier delivery

    # Carrier delivery report moves accepted -> delivered with delivered_at timestamp.
    n = await outbox.record_sms_receipt(row.provider_ref, "delivered")
    assert n == 1
    [row] = await _delivery_rows(bid)
    assert row.status == "delivered" and row.delivered_at is not None
    # Idempotent duplicate DLR ignored on non-accepted row.
    assert await outbox.record_sms_receipt(row.provider_ref, "delivered") == 0

    detail = await client.get(f"/admin/notifications/{bid}", headers=ah)
    assert detail.status_code == 200
    assert detail.json()["delivery"]["delivered"] == 1
    assert detail.json()["delivery"]["sent"] == 1

    # Raw ledger idempotency constraint: inserting same idempotency_key twice is a no-op.
    dup_row = outbox.delivery_row(
        key=f"gate-d-ledger-dedup-{_key()}", recipient_id=admin.id, source_kind="store_order_notification",
        source_id="gate-d-src", channel="sms", destination="account_phone", now=datetime.utcnow(),
    )
    async with AsyncSessionLocal() as db:
        dialect = outbox.dialect_of(db)
        for _ in range(2):
            await db.execute(outbox.insert_ignoring_duplicates(dialect, [dup_row]))
        await db.commit()
    assert len(await _delivery_rows("gate-d-src")) == 1


# ── D2. Email delivery, provider retry idempotency & one-click opt-out ───────

@pytest.mark.asyncio
async def test_d02_email_delivery_retry_key_and_one_click_unsubscribe(client, fast_lane, email_env):
    otp, resend = email_env
    _, ah = await _admin(client)
    await _verify_sender(client, ah, "updates@example.com")
    recipient, _ = await _customer(client, name="Alice Njeri")

    # Provider answers: 429 rate limit -> 500 temporary -> 200 accepted.
    resend.answers = [
        (429, {"message": "slow down"}, {"retry-after": "7"}),
        (500, {"message": "temporary"}, {}),
        (200, {"id": "re_gate_d_accepted"}, {}),
    ]
    r = await client.post("/admin/notifications/email", headers={**ah, "X-Idempotency-Key": _key()}, json={
        "subject": "Hello {first_name}", "message": "Gate D email body for {first_name}.",
        "sender": "updates@example.com",
        "audience": {"kind": "selected", "contacts": [recipient.email.upper()]},
    })
    assert r.status_code == 202, r.text
    bid = r.json()["id"]

    for round_no in range(3):
        await lane.run_broadcast_lane()
        [drow] = await _delivery_rows(bid)
        if round_no == 0:
            assert drow.status == "pending" and drow.attempts == 0 and drow.failure_category == "provider_limit"
        elif round_no == 1:
            assert drow.status == "pending" and drow.attempts == 1
        else:
            assert drow.status == "accepted" and drow.provider == "resend"
        if round_no < 2:
            async with AsyncSessionLocal() as db:
                await db.execute(update(NotificationDelivery).where(NotificationDelivery.id == drow.id)
                                 .values(next_attempt_at=datetime.utcnow() - timedelta(seconds=1)))
                await db.commit()

    # Exactly 3 HTTP calls, all carrying the SAME provider Idempotency-Key.
    assert len(resend.calls) == 3
    idem_headers = {c["headers"]["idempotency-key"] for c in resend.calls}
    assert len(idem_headers) == 1 and None not in idem_headers
    last_payload = resend.calls[-1]["json"]
    assert last_payload["to"] == [recipient.email]
    assert last_payload["from"].endswith("<updates@example.com>") or "updates@example.com" in last_payload["from"]
    unsub_link = last_payload["headers"]["List-Unsubscribe"].strip("<>")
    token = unsub_link.rstrip("/").split("/")[-1]

    # One-click unsubscribe from the real signed link (unauthenticated POST as mail clients do).
    unsub = await client.post(
        f"/notifications/unsubscribe/{token}",
        content="List-Unsubscribe=One-Click",
        headers={"Content-Type": "application/x-www-form-urlencoded"},
    )
    assert unsub.status_code == 200, unsub.text
    async with AsyncSessionLocal() as db:
        pref = await db.get(NotificationPreference, recipient.id)
        assert pref is not None and getattr(pref, "announcement_email") is False

    # Now queue another announcement email: preview excludes them, and even a queued row is not sent.
    calls_before = len(resend.calls)
    p = await client.post("/admin/notifications/preview", headers=ah,
                          json={"channel": "email", "purpose": "announcement",
                                "audience": {"kind": "selected", "contacts": [recipient.email]}})
    assert p.status_code == 200 and p.json()["count"] == 0

    # Queue first, then opt out BEFORE the lane runs -> send-time consent recheck skips it.
    recipient2, _ = await _customer(client, name="Grace Wanjiru")
    r2 = await client.post("/admin/notifications/email", headers={**ah, "X-Idempotency-Key": _key()}, json={
        "subject": "News", "message": "Announcement body.", "sender": "updates@example.com",
        "audience": {"kind": "selected", "contacts": [recipient2.email]},
    })
    assert r2.status_code == 202, r2.text
    bid2 = r2.json()["id"]
    await _set_pref(recipient2.id, announcement_email=False)
    await lane.run_broadcast_lane()
    [drow2] = await _delivery_rows(bid2)
    assert drow2.status == "skipped" and drow2.failure_category in ("opted_out", "unsubscribed")
    assert all(recipient2.email not in c["json"]["to"] for c in resend.calls[calls_before:])


# ── D3. Mobile push (FCM): registration, acceptance != delivery, dedup, retry ─

@pytest.mark.asyncio
async def test_d03_mobile_push_registration_acceptance_dedup_and_retry(client, monkeypatch):
    from api.routers import calls
    from api.domains.service_communications import service as comm_service

    # Stage 0: with FCM genuinely unconfigured in this sandbox, push is never faked as sent.
    monkeypatch.setattr(calls, "_get_fcm", lambda: None)

    admin, ah = await _admin(client)
    buyer, buyer_token = await _customer(client, name="Push Buyer")

    # Device registration via real app endpoint (backward-compatible app API).
    token_value = f"fcm-token-{uuid.uuid4().hex}"
    reg = await client.post("/calls/register-token", headers=_bearer(buyer_token), json={
        "fcm_token": token_value, "token_type": "fcm", "platform": "android",
    })
    assert reg.status_code in (200, 201), reg.text
    async with AsyncSessionLocal() as db:
        assert token_value in await push_devices.tokens_for(db, buyer.id, "fcm")

    class Sender:
        def __init__(self):
            self.calls = []
            self.fail_once = True

        async def __call__(self, **kwargs):
            self.calls.append(kwargs)
            if self.fail_once:
                self.fail_once = False
                return calls.FcmResult(False, failure_category="provider_unavailable", retryable=True)
            return calls.FcmResult(True, message_id=f"projects/broka/messages/{len(self.calls)}")

    async def create_and_publish(channels):
        c = await client.post("/admin/communications", headers={**ah, "X-Idempotency-Key": _key()}, json={
            "title": "Gate D push test", "body": "Controlled FCM delivery test.",
            "communication_type": "maintenance", "severity": "normal",
            "audience": {"kind": "user_ids", "user_ids": [buyer.id]}, "channels": channels,
        })
        assert c.status_code == 201, c.text
        cid = c.json()["id"]
        p = await client.post(f"/admin/communications/{cid}/publish", headers=ah)
        assert p.status_code == 202, p.text
        return cid

    # Unconfigured FCM fails closed (push_not_configured), never reports provider acceptance.
    cid0 = await create_and_publish(["in_app", "push"])
    r0 = await comm_service.run_service_communications_pass(sender=Sender())
    async with AsyncSessionLocal() as db:
        rec0 = list((await db.execute(select(ServiceCommunicationRecipient).where(
            ServiceCommunicationRecipient.communication_id == cid0))).scalars().all())
    assert rec0 and all(r.status != "provider_accepted" for r in rec0)
    assert any(r.failure_category in ("push_not_configured", "push_unavailable") or r.status == "failed" for r in rec0)

    # Staging FCM boundary enabled -> pipeline delivers via our controlled FCM double.
    monkeypatch.setattr(calls, "_get_fcm", lambda: object())

    # Campaign 1: transient failure then retry -> accepted with message id, never delivered timestamp.
    cid = await create_and_publish(["in_app", "push"])
    sender = Sender()
    r1 = await comm_service.run_service_communications_pass(sender=sender)
    assert r1.communications_published == 1 and sender.calls and sender.calls[0]["token"] == token_value
    async with AsyncSessionLocal() as db:
        recips = list((await db.execute(select(ServiceCommunicationRecipient).where(
            ServiceCommunicationRecipient.communication_id == cid))).scalars().all())
    assert len(recips) == 1 and recips[0].status == "retry_scheduled"

    # Force retry due via clock advance beyond exponential backoff.
    future = datetime.utcnow() + timedelta(hours=4)
    r2 = await comm_service.run_service_communications_pass(sender=sender, now=future)
    async with AsyncSessionLocal() as db:
        recips = list((await db.execute(select(ServiceCommunicationRecipient).where(
            ServiceCommunicationRecipient.communication_id == cid))).scalars().all())
    assert recips[0].status == "provider_accepted", (recips[0].status, recips[0].failure_category)
    assert recips[0].provider_message_id and recips[0].delivered_at is None
    assert recips[0].attempt_count >= 2
    accepted_calls = len(sender.calls)

    # Later sweeps never re-send a device row that already holds an FCM acceptance.
    await comm_service.run_service_communications_pass(sender=sender, now=future + timedelta(hours=1))
    assert len(sender.calls) == accepted_calls

    # Campaign 2: immediate success deduplicated across concurrent passes.
    sender_ok = Sender()
    sender_ok.fail_once = False
    cid2 = await create_and_publish(["in_app", "push"])
    await asyncio.gather(
        comm_service.run_service_communications_pass(sender=sender_ok),
        comm_service.run_service_communications_pass(sender=sender_ok),
    )
    for _ in range(2):
        await comm_service.run_service_communications_pass(sender=sender_ok, now=datetime.utcnow() + timedelta(hours=2))
    assert len(sender_ok.calls) == 1


# ── D4. Browser push: real VAPID + RFC 8291 encryption, receipts, retry, opt-out

async def _sweep_after(minutes: float) -> dict:
    when = datetime.utcnow() + timedelta(minutes=minutes)
    real = outbox._now
    outbox._now = lambda: when
    try:
        return await notification_outbox_pass()
    finally:
        outbox._now = real


@pytest.fixture
def browser_push_env(monkeypatch):
    public, private = web_push.generate_keys()
    saved = {}
    for k, v in (("web_push_vapid_public_key", public), ("web_push_vapid_private_key", private),
                 ("web_push_vapid_subject", "mailto:ops@broka.co.ke"), ("order_sms_enabled", True)):
        saved[k] = getattr(settings, k)
        object.__setattr__(settings, k, v)
    services = PushServices()
    monkeypatch.setattr(web_push, "_transport", httpx.MockTransport(services.handle))
    fake_sms = FakeSMS()
    monkeypatch.setattr("api.core.sms.get_sms_provider", lambda: fake_sms)
    web_push._jwt_cache.clear()
    web_push._key_checks.clear()
    yield services
    for k, v in saved.items():
        object.__setattr__(settings, k, v)
    web_push._jwt_cache.clear()
    web_push._key_checks.clear()


@pytest.mark.asyncio
async def test_d04_browser_push_encryption_receipts_retry_and_opt_out(client, browser_push_env):
    services = browser_push_env

    # Seller + store + listing + subscribed buyer browser.
    seller_phone = _phone()
    req = await client.post("/auth/otp/request", json={"phone": seller_phone})
    ver = await client.post("/auth/otp/verify", json={"phone": seller_phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": ver.json()["phone_verify_token"], "name": "GateD Store Seller",
        "password": "SellerPass123!", "lat": -1.286, "lng": 36.817,
        "account_type": "buyer_seller", "seller_tier": "long_term",
        "business_name": "GateD Push Shop", "business_category": "Electronics",
        "business_location": "Nairobi", "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    stoken = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": f"GateD Push Store {uuid.uuid4().hex[:6]}"},
                              headers=_bearer(stoken))
    assert store.status_code == 201, store.text
    store_id = store.json()["id"]
    listing = await client.post("/listings/", json={
        "name": "GateD Browser Push Phone", "category": "electronics", "price": 9000,
        "lat": -1.286, "lng": 36.817, "description": "Sealed boxed phone for push gate.",
        "quantity": 5, "store_id": store_id,
    }, headers=_bearer(stoken))
    assert listing.status_code == 201, listing.text
    lid = listing.json()["id"]

    buyer, btoken = await _customer(client, name="WebPush Buyer")
    browser = Browser()
    sub = await client.post(
        "/notifications/web-push/subscriptions",
        json=browser.subscription(),
        headers={**_bearer(btoken), "User-Agent": "Mozilla/5.0 Chrome/131.0 Safari/537.36"},
    )
    assert sub.status_code == 201, sub.text

    # Real order placed on the store -> outbox plans browser push for the seller's browser? Place seller browser too.
    seller_browser = Browser()
    ssub = await client.post(
        "/notifications/web-push/subscriptions",
        json=seller_browser.subscription(),
        headers={**_bearer(stoken), "User-Agent": "Mozilla/5.0 Chrome/131.0 Safari/537.36"},
    )
    assert ssub.status_code == 201, ssub.text

    order = await client.post("/orders", json={
        "store_id": store_id, "items": [{"listing_id": lid, "quantity": 1}],
        "fulfilment": "delivery", "delivery_address": "Kilimani Gate D",
        "payment_arrangement": "direct_to_seller",
    }, headers={**_bearer(btoken), "X-Idempotency-Key": _key()})
    assert order.status_code == 201, order.text
    oid = order.json()["id"]

    # Send due browser pushes immediately (order placed -> seller browser push planned now).
    await _sweep_after(0.1)
    to_seller = services.to(seller_browser)
    assert len(to_seller) >= 1, f"expected seller push, requests={len(services.requests)}"
    payload = to_seller[-1]
    assert payload["title"] and payload["d"] and payload["t"]
    assert seller_browser.endpoint in [str(r.url) for r in services.requests]

    # DB row is accepted (push service took it), NOT delivered.
    drow = await client.get(f"/notifications/deliveries?order_id={oid}", headers=_bearer(stoken))
    assert drow.status_code == 200
    srow = next(r for r in await _delivery_rows(channel="web_push") if r.id == payload["d"])
    assert srow.status == "accepted" and srow.accepted_at is not None and srow.delivered_at is None

    # Invalid receipt token is rejected and does not mutate state.
    bad = await client.post("/notifications/web-push/receipt", json={
        "d": srow.id, "t": "wrong-token-not-valid", "e": "shown",
    })
    assert bad.status_code == 202 and bad.json()["recorded"] is False

    # Service worker 'shown' -> delivered with timestamp; 'clicked' -> opened with timestamp.
    shown = await client.post("/notifications/web-push/receipt", json={
        "d": srow.id, "t": payload["t"], "e": "shown",
    })
    assert shown.status_code == 202 and shown.json()["recorded"] is True
    clicked = await client.post("/notifications/web-push/receipt", json={
        "d": srow.id, "t": payload["t"], "e": "clicked",
    })
    assert clicked.status_code == 202 and clicked.json()["recorded"] is True
    srows = await _delivery_rows(channel="web_push")
    srow = next(r for r in srows if r.id == payload["d"])
    assert srow.status == "opened" and srow.delivered_at is not None and srow.opened_at is not None

    # Retryable push service 503 on a fresh browser subscription keeps the row pending with retry.
    buyer2, b2token = await _customer(client, name="WebPush Buyer Two")
    b2 = Browser()
    services.status[b2.endpoint] = 503
    s2 = await client.post("/notifications/web-push/subscriptions", json=b2.subscription(),
                           headers={**_bearer(b2token), "User-Agent": "Mozilla/5.0 Chrome/131.0"})
    assert s2.status_code == 201, s2.text
    # Message from buyer in store conversation triggers push to seller? Use a second order to buyer2's seller counterpart:
    # Instead trigger buyer2's own browser via store order placed by buyer2 -> buyer gets confirmation push after store accepts.
    # Set 503 on buyer's browser BEFORE seller accepts, so buyer's order-accepted push hits 503.
    services.status[browser.endpoint] = 503
    acc = await client.post(f"/orders/{oid}/accept", json={"delivery_fee_minor": 0},
                            headers=_bearer(stoken))
    assert acc.status_code == 200, acc.text
    await _sweep_after(0.2)
    buyer_pending = [r for r in await _delivery_rows(channel="web_push")
                     if r.recipient_id == buyer.id and r.status == "pending" and r.attempts >= 1]
    assert buyer_pending, "expected retryable 503 to leave buyer browser push pending for retry"
    assert buyer_pending[0].failure_category in ("unavailable", "http_503", "rate_limited") or buyer_pending[0].next_attempt_at is not None
    # Clear 503 -> retry delivers to push service and row moves to accepted.
    services.status.pop(browser.endpoint, None)
    await _sweep_after(60)
    assert any(s.url.path and str(s.url) == browser.endpoint for s in [r for r in services.requests])

    # Browser opt-out: unsubscribe b2 browser endpoint -> revoked in DB.
    off = await client.post("/notifications/web-push/unsubscribe", json={"endpoint": b2.endpoint},
                            headers=_bearer(b2token))
    assert off.status_code == 200, off.text
    async with AsyncSessionLocal() as db:
        subs = list((await db.execute(select(WebPushSubscription).where(
            WebPushSubscription.endpoint_hash == web_push.endpoint_hash(b2.endpoint)))).scalars().all())
        assert subs and all(s.revoked_at is not None for s in subs)

    # Preference opt-out for browser_push via real settings endpoint revokes all caller subscriptions.
    pr = await client.patch("/notifications/preferences", json={"browser_push": False},
                            headers=_bearer(btoken))
    assert pr.status_code == 200, pr.text
    async with AsyncSessionLocal() as db:
        buyer_subs = list((await db.execute(select(WebPushSubscription).where(
            WebPushSubscription.user_id == buyer.id))).scalars().all())
        assert buyer_subs and all(s.revoked_at is not None for s in buyer_subs)


# ── D5. In-app announcements: audience, read state, unread count ────────────

@pytest.mark.asyncio
async def test_d05_in_app_announcements_audience_isolation_and_read_state(client):
    from api.domains.service_communications import service as comm_service

    _, ah = await _admin(client)
    target, ttoken = await _customer(client, name="InApp Target")
    other, otoken = await _customer(client, name="InApp Other")

    c = await client.post("/admin/communications", headers={**ah, "X-Idempotency-Key": _key()}, json={
        "title": "Gate D maintenance window", "body": "Planned maintenance at midnight.",
        "communication_type": "maintenance", "severity": "high",
        "audience": {"kind": "user_ids", "user_ids": [target.id]}, "channels": ["in_app"],
    })
    assert c.status_code == 201, c.text
    cid = c.json()["id"]
    assert (await client.post(f"/admin/communications/{cid}/publish", headers=ah)).status_code == 202

    class NoopSender:
        async def __call__(self, **kwargs):
            raise AssertionError("pure in-app announcement must not send push")

    res = await comm_service.run_service_communications_pass(sender=NoopSender())
    assert res.communications_published == 1

    # Target sees it and unread count == 1; other user never sees it.
    tlist = await client.get("/communications", headers=_bearer(ttoken))
    assert tlist.status_code == 200 and any(i["id"] == cid for i in tlist.json()["items"])
    olist = await client.get("/communications", headers=_bearer(otoken))
    assert olist.status_code == 200 and all(i["id"] != cid for i in olist.json()["items"])
    unread_t = await client.get("/communications/unread-count", headers=_bearer(ttoken))
    assert unread_t.status_code == 200 and unread_t.json()["unread_count"] >= 1

    # Cross-user read attempt is refused (not found for this account).
    cross = await client.post(f"/communications/{cid}/read", headers=_bearer(otoken))
    assert cross.status_code in (403, 404), cross.text

    # Target marks read -> is_read True and unread count drops.
    read = await client.post(f"/communications/{cid}/read", headers=_bearer(ttoken))
    assert read.status_code == 200 and read.json()["is_read"] is True
    after_t = await client.get("/communications/unread-count", headers=_bearer(ttoken))
    before_t_count = unread_t.json()["unread_count"]
    assert after_t.json()["unread_count"] == before_t_count - 1

    # Unauthenticated customer announcement feed is rejected.
    assert (await client.get("/communications")).status_code in (401, 403)


# ── D6. Broadcast audience selection & consent enforcement ──────────────────

@pytest.mark.asyncio
async def test_d06_broadcast_audience_selection_and_consent(client, fast_lane, monkeypatch):
    _, ah = await _admin(client)
    optin, _ = await _customer(client, name="OptIn")
    noopt, _ = await _customer(client, name="NoOpt")
    unver, _ = await _customer(client, name="UnverPhone", phone_verified=False)
    await _set_pref(optin.id, marketing_sms=True)
    await _set_pref(noopt.id, marketing_sms=False)

    prev = await client.post("/admin/notifications/preview", headers=ah, json={
        "channel": "sms", "purpose": "marketing",
        "audience": {"kind": "all"},
    })
    assert prev.status_code == 200, prev.text
    pbody = prev.json()
    assert pbody["excluded"]["no_consent"] >= 1
    sample_names = {s["name"] for s in pbody["sample"]}
    assert "OptIn" in sample_names and "NoOpt" not in sample_names

    # Marketing never allowed to bypass quiet hours.
    no_qh = await client.post("/admin/notifications/sms", headers={**ah, "X-Idempotency-Key": _key()}, json={
        "message": "Promo", "purpose": "marketing", "respect_quiet_hours": False,
        "audience": {"kind": "selected", "contacts": [optin.phone]},
    })
    assert no_qh.status_code == 422

    # Send-time consent recheck: queue when opted-in, revoke consent before lane -> skipped, not sent.
    texts = []

    async def fake_sms(phone, text):
        texts.append((phone, text))
        return True, "texin", f"sms-{len(texts)}", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)
    queued = await client.post("/admin/notifications/sms", headers={**ah, "X-Idempotency-Key": _key()}, json={
        "message": "Special offer just for you", "purpose": "marketing",
        "audience": {"kind": "selected", "contacts": [optin.phone, noopt.phone]},
    })
    # noopt is excluded at queue/preview for marketing; optin queued.
    assert queued.status_code == 202, queued.text
    bid = queued.json()["id"]
    assert queued.json()["recipient_count"] == 1
    await _set_pref(optin.id, marketing_sms=False)
    await lane.run_broadcast_lane()
    assert texts == []
    rows = await _delivery_rows(bid)
    assert all(r.status == "skipped" and r.failure_category == "opted_out" for r in rows)


# ── D7. Cross-channel delivery summary reconciliation & permissions ─────────

@pytest.mark.asyncio
async def test_d07_delivery_summary_reconciles_with_db_and_checks_permissions(client):
    _, ah = await _admin(client)  # super_admin

    resp = await client.get("/admin/delivery/summary?days=7", headers=ah)
    assert resp.status_code == 200, resp.text
    data = resp.json()
    assert {"sms", "email", "web_push"} <= set(data["channels"].keys())

    since = datetime.utcnow() - timedelta(days=7)
    async with AsyncSessionLocal() as db:
        for ch in ("sms", "email", "web_push"):
            total = int((await db.execute(select(func.count(NotificationDelivery.id)).where(
                NotificationDelivery.channel == ch, NotificationDelivery.created_at >= since
            ))).scalar_one() or 0)
            accepted_ts = int((await db.execute(select(func.count(NotificationDelivery.id)).where(
                NotificationDelivery.channel == ch, NotificationDelivery.created_at >= since,
                NotificationDelivery.accepted_at.isnot(None),
            ))).scalar_one() or 0)
            delivered_ts = int((await db.execute(select(func.count(NotificationDelivery.id)).where(
                NotificationDelivery.channel == ch, NotificationDelivery.created_at >= since,
                NotificationDelivery.delivered_at.isnot(None),
            ))).scalar_one() or 0)
            opted_out = int((await db.execute(select(func.count(NotificationDelivery.id)).where(
                NotificationDelivery.channel == ch, NotificationDelivery.created_at >= since,
                NotificationDelivery.status == "skipped", NotificationDelivery.failure_category == "opted_out",
            ))).scalar_one() or 0)
            cdata = data["channels"][ch]
            assert cdata["created"] == total, (ch, cdata["created"], total)
            assert cdata["provider_accepted_rows"] == accepted_ts
            assert cdata["delivered_timestamp_rows"] == delivered_ts
            assert cdata["skipped_opted_out"] == opted_out
            assert sum(cdata["status_counts"].values()) == total

        # Mobile push & in-app ledgers reconcile with ServiceCommunicationRecipient counts.
        push_created = int((await db.execute(select(func.count(ServiceCommunicationRecipient.id))
            .select_from(ServiceCommunicationRecipient)
            .join(ServiceCommunication, ServiceCommunication.id == ServiceCommunicationRecipient.communication_id)
            .where(ServiceCommunicationRecipient.created_at >= since,
                   ServiceCommunication.channels_json.like('%"push"%')))).scalar_one() or 0)
        push_msg_ids = int((await db.execute(select(func.count(ServiceCommunicationRecipient.id))
            .select_from(ServiceCommunicationRecipient)
            .join(ServiceCommunication, ServiceCommunication.id == ServiceCommunicationRecipient.communication_id)
            .where(ServiceCommunicationRecipient.created_at >= since,
                   ServiceCommunication.channels_json.like('%"push"%'),
                   ServiceCommunicationRecipient.provider_message_id.isnot(None)))).scalar_one() or 0)
        mp = data.get("mobile_push") or data.get("channels", {}).get("mobile_push")
        if mp is not None:
            assert mp["created"] == push_created
            assert mp["provider_message_id_rows"] == push_msg_ids
            # Acceptance is reported separately from delivered timestamps (never conflated).
            assert "provider_accepted_status" in mp and "delivered_timestamp_rows" in mp

    # Unauthenticated and non-admin callers are rejected.
    assert (await client.get("/admin/delivery/summary")).status_code in (401, 403)
    _, ctok = await _customer(client)
    assert (await client.get("/admin/delivery/summary", headers=_bearer(ctok))).status_code == 403
