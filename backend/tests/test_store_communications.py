"""Store communications without the app (NOTIFICATIONS.md, "Store
communications without the app"): order texts and browser notifications
through the outbox (api/core/notification_outbox.py), the two-way
unanswered-message reminders (api/core/conversation_reminders.py), browser
subscriptions and how they end, preferences, and what each delivery status
claims.

Everything runs on real orders, messages, reminders and delivery rows,
through the API. Two things are stood in for: the SMS provider (FakeSMS,
behind the one api.core.sms.get_sms_provider) and the browsers' push
services (an httpx.MockTransport in api.core.web_push) - whose requests are
decrypted here with the browser's own key, so what a notification carries
is checked, not assumed.

"Five minutes later" is the outbox's clock moved forward for one sweep
(sweep_after), always to a daytime moment in Kenya, so quiet hours never
make a test depend on when it runs.
"""
import asyncio
import hashlib
import hmac
import itertools
import json
import re
import uuid
from datetime import datetime, timedelta

import httpx
import pytest
import pytest_asyncio
from cryptography.hazmat.primitives import hashes
from cryptography.hazmat.primitives import hmac as crypto_hmac
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.ciphers.aead import AESGCM
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select, text, update

import api.database as db_module
from api.core import conversation_reminders, notification_outbox as outbox, web_push
from api.core.config import settings
from api.database import NegotiationMessage, RefreshToken, init_db, reset_engine
from api.models.notification import (
    ConversationReminder, NotificationConsentEvent, NotificationDelivery, WebPushSubscription,
)
from api.models.store_order import StoreOrder
from main import app
from tests.legal_payload import legal_payload


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_store_communications.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as ac:
        yield ac


def _set(name, value):
    before = getattr(settings, name)
    object.__setattr__(settings, name, value)
    return before


@pytest.fixture(autouse=True)
def switched_on():
    """Both texts on, as this suite tests them (production keeps reminders
    off until STORE_ORDERS_ENABLED or MESSAGE_REMINDER_SMS_ENABLED says so)."""
    saved = {n: _set(n, True) for n in ("order_sms_enabled", "message_reminder_sms_enabled")}
    yield
    for n, v in saved.items():
        _set(n, v)


# ── People, stores, products ────────────────────────────────────────────────

_phones = itertools.count(1)


def _auth(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


async def _seller(client, *, name=None) -> dict:
    """A store owner who signed up in the app (password) and opened a store."""
    n = next(_phones)
    phone = f"0711{n:06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name or f"Wanjiru Seller{n}",
        "password": "SellerPass123!", "lat": -1.286, "lng": 36.817,
        "account_type": "buyer_seller", "seller_tier": "long_term",
        "business_name": f"Shop {n}", "business_category": "Electronics",
        "business_location": "Nairobi", "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    token = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": f"Mama Comms Store {n}"}, headers=_auth(token))
    assert store.status_code == 201, store.text
    return {"id": reg.json()["user_id"], "token": token, "refresh": reg.json()["refresh_token"],
            "store_id": store.json()["id"], "slug": store.json()["slug"], "phone": reg.json()["phone"]}


async def _buyer(client, name: str = "Amina Wanjiku") -> dict:
    """A buyer who never installed the app: signed up on the web with a code."""
    phone = f"0722{next(_phones):06d}"
    req = await client.post("/auth/otp/sign-in/request", json={"phone": phone})
    verify = await client.post("/auth/otp/sign-in/verify",
                               json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/otp/sign-in/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    return {"id": reg.json()["user_id"], "token": reg.json()["access_token"],
            "refresh": reg.json()["refresh_token"], "phone": reg.json()["phone"]}


async def _sign_in_again(client, person: dict) -> dict:
    """The same account, signed in again (a new session) - e.g. on another browser."""
    req = await client.post("/auth/otp/sign-in/request", json={"phone": person["phone"]})
    ok = await client.post("/auth/otp/sign-in/verify",
                           json={"phone": person["phone"], "code": req.json()["debug_code"]})
    assert ok.status_code == 200, ok.text
    return {**person, "token": ok.json()["access_token"], "refresh": ok.json()["refresh_token"]}


async def _listing(client, seller: dict, *, store=True, name="Samsung A15 phone", price=12500, quantity=5) -> str:
    body = {"name": name, "category": "electronics", "price": price, "lat": -1.286, "lng": 36.817,
            "description": "Brand new in the box, with charger and a one year warranty.",
            "quantity": quantity}
    if store:
        body["store_id"] = seller["store_id"]
    resp = await client.post("/listings/", json=body, headers=_auth(seller["token"]))
    assert resp.status_code == 201, resp.text
    return resp.json()["id"]


async def _order(client, buyer, seller, listing_id, quantity=1, **extra) -> dict:
    body = {"store_id": seller["store_id"], "items": [{"listing_id": listing_id, "quantity": quantity}],
            "fulfilment": "delivery", "delivery_address": "Kilimani, opposite Yaya Centre", **extra}
    resp = await client.post("/orders", json=body,
                             headers={**_auth(buyer["token"]), "X-Idempotency-Key": uuid.uuid4().hex})
    assert resp.status_code == 201, resp.text
    return resp.json()


async def _act(client, person, order_id, action, body=None):
    resp = await client.post(f"/orders/{order_id}/{action}", json=body or {}, headers=_auth(person["token"]))
    assert resp.status_code == 200, (action, resp.text)
    return resp.json()


async def _ask(client, buyer, seller, content="Do you deliver to Thika?", listing_id=None):
    body = {"content": content, "client_msg_id": uuid.uuid4().hex[:16]}
    if listing_id:
        body["listing_id"] = listing_id
    resp = await client.post(f"/stores/{seller['store_id']}/enquiries", json=body, headers=_auth(buyer["token"]))
    assert resp.status_code == 201, resp.text
    return resp.json()["message"]


async def _reply(client, seller, buyer, content="Yes, KES 300 to Thika.", listing_id=None):
    body = {"sender_role": "seller", "sender_id": seller["id"], "content": content, "buyer_id": buyer["id"]}
    body.update({"listing_id": listing_id} if listing_id else {"store_id": seller["store_id"]})
    resp = await client.post("/negotiate/direct-message", json=body, headers=_auth(seller["token"]))
    assert resp.status_code == 200, resp.text
    return resp.json()["message"]


async def _buyer_says(client, buyer, seller, content, listing_id=None):
    """The buyer writes again in the store's conversation, as the website
    sends it: through the store's enquiries (the same chat engine). A web
    buyer is a guest (api/core/guest_scope.py), whose token reaches no other
    way of writing."""
    return await _ask(client, buyer, seller, content, listing_id=listing_id)


async def _app_buyer(client, name: str = "Brian Otieno") -> dict:
    """A buyer who signed up in the app (a password, a location): chats about
    listings outside stores and unsending a message are the app's."""
    phone = f"0700{next(_phones):06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "password": "BuyerPass123!", "lat": -1.286, "lng": 36.817, "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    return {"id": reg.json()["user_id"], "token": reg.json()["access_token"],
            "refresh": reg.json()["refresh_token"], "phone": reg.json()["phone"]}


# ── The clock ───────────────────────────────────────────────────────────────

REAL_QUIET_HOURS = outbox.quiet_hours_until


@pytest.fixture(autouse=True)
def daytime(monkeypatch):
    """Every test runs in Kenya's daytime, whenever it really runs: quiet
    hours are tested on their own (test_quiet_hours_hold_a_text...)."""
    monkeypatch.setattr(outbox, "quiet_hours_until", lambda now: None)


async def sweep_after(minutes: float, *, at: datetime = None) -> dict:
    """One pass of the store-communications sweep, `minutes` from now."""
    from api.core.workers import notification_outbox_pass

    when = at or datetime.utcnow() + timedelta(minutes=minutes)
    real = outbox._now
    outbox._now = lambda: when
    try:
        return await notification_outbox_pass()
    finally:
        outbox._now = real


# ── The SMS provider and the push services ──────────────────────────────────

class FakeSMS:
    """Stands in for TexinSMS: the same send(), last_message_id and
    last_error. `fail_with` queues reasons to fail with before succeeding."""

    def __init__(self):
        self.sent: list[tuple[str, str]] = []
        self.fail_with: list[str] = []
        self.calls = 0
        self.last_message_id = None
        self.last_error = None

    async def send(self, phone, message):
        self.calls += 1
        if self.fail_with:
            self.last_error = self.fail_with.pop(0)
            return False
        self.last_error = None
        self.last_message_id = f"tx-{uuid.uuid4().hex[:12]}"
        self.sent.append((phone, message))
        return True

    def to(self, phone: str) -> list[str]:
        return [m for p, m in self.sent if p == phone]


@pytest.fixture
def sms(monkeypatch):
    fake = FakeSMS()
    monkeypatch.setattr("api.core.sms.get_sms_provider", lambda: fake)
    return fake


def _hmac256(key: bytes, data: bytes) -> bytes:
    h = crypto_hmac.HMAC(key, hashes.SHA256())
    h.update(data)
    return h.finalize()


class Browser:
    """A browser's push subscription: its own P-256 key and auth secret, and
    the receiving half of RFC 8291 to read what was pushed to it."""

    def __init__(self, host="fcm.googleapis.com"):
        self.private = ec.generate_private_key(ec.SECP256R1())
        self.public = self.private.public_key().public_bytes(
            serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
        self.auth = uuid.uuid4().bytes
        self.endpoint = f"https://{host}/fcm/send/{uuid.uuid4().hex}{uuid.uuid4().hex}"

    def subscription(self) -> dict:
        return {"endpoint": self.endpoint,
                "keys": {"p256dh": web_push.b64url(self.public), "auth": web_push.b64url(self.auth)}}

    def read(self, body: bytes) -> dict:
        salt, idlen = body[:16], body[20]
        as_public = body[21:21 + idlen]
        shared = self.private.exchange(
            ec.ECDH(), ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), as_public))
        ikm = _hmac256(_hmac256(self.auth, shared), b"WebPush: info\x00" + self.public + as_public + b"\x01")
        prk = _hmac256(salt, ikm)
        cek = _hmac256(prk, b"Content-Encoding: aes128gcm\x00\x01")[:16]
        nonce = _hmac256(prk, b"Content-Encoding: nonce\x00\x01")[:12]
        plain = AESGCM(cek).decrypt(nonce, body[21 + idlen:], None).rstrip(b"\x00")
        assert plain.endswith(b"\x02")
        return json.loads(plain[:-1])


class PushServices:
    """Every push service at once: records each request and answers with
    `status` (per endpoint, or the default)."""

    def __init__(self):
        self.requests: list[httpx.Request] = []
        self.status: dict = {}
        self.default = 201

    def handle(self, request: httpx.Request) -> httpx.Response:
        self.requests.append(request)
        code = self.status.get(str(request.url), self.default)
        return httpx.Response(code, headers={"Location": f"{request.url}/m/{len(self.requests)}"})

    def to(self, browser: Browser) -> list[dict]:
        return [browser.read(r.content) for r in self.requests if str(r.url) == browser.endpoint]


@pytest.fixture
def push(monkeypatch):
    """Browser notifications configured (a fresh VAPID key pair), and the
    push services stood in for. No debounce, so a message's notification is
    sent as soon as the request that wrote it is answered."""
    public, private = web_push.generate_keys()
    saved = {"web_push_vapid_public_key": _set("web_push_vapid_public_key", public),
             "web_push_vapid_private_key": _set("web_push_vapid_private_key", private)}
    services = PushServices()
    monkeypatch.setattr(web_push, "_transport", httpx.MockTransport(services.handle))
    monkeypatch.setattr(conversation_reminders, "DEBOUNCE_SECONDS", 0.0)
    web_push._jwt_cache.clear()
    web_push._key_checks.clear()
    yield services
    for n, v in saved.items():
        _set(n, v)
    web_push._jwt_cache.clear()
    web_push._key_checks.clear()


_RANDOM_FIELDS = {"d": r"[0-9a-f-]{36}", "t": r"[A-Za-z0-9_-]{16,64}", "r": r"[0-9a-f]{24}"}


def _words(payload: dict) -> str:
    """Everything a pushed notification says, for checking what it must not
    say. Its delivery id, receipt token, recipient tag and timestamp are
    random or numeric - "4471" can turn up inside a UUID - so they are
    checked for their shape instead, and left out of the words."""
    for field, shape in _RANDOM_FIELDS.items():
        assert re.fullmatch(shape, str(payload.get(field, ""))), (field, payload.get(field))
    assert isinstance(payload.get("ts"), int)
    return json.dumps({k: v for k, v in payload.items() if k not in _RANDOM_FIELDS and k != "ts"})


async def _subscribe(client, person, browser: Browser):
    resp = await client.post("/notifications/web-push/subscriptions", json=browser.subscription(),
                             headers={**_auth(person["token"]),
                                      "User-Agent": "Mozilla/5.0 (Linux; Android 14) Chrome/131.0 Mobile Safari/537.36"})
    assert resp.status_code == 201, resp.text
    return resp.json()


# ── Reading the record ──────────────────────────────────────────────────────

async def _deliveries(**where) -> list[NotificationDelivery]:
    async with db_module.AsyncSessionLocal() as db:
        q = select(NotificationDelivery)
        for k, v in where.items():
            q = q.where(getattr(NotificationDelivery, k) == v)
        return list((await db.execute(q.order_by(NotificationDelivery.created_at))).scalars().all())


async def _reminders(conversation: str) -> list[ConversationReminder]:
    async with db_module.AsyncSessionLocal() as db:
        return list((await db.execute(
            select(ConversationReminder).where(ConversationReminder.conversation_key == conversation)
            .order_by(ConversationReminder.created_at))).scalars().all())


async def _subscriptions(user_id) -> list[WebPushSubscription]:
    async with db_module.AsyncSessionLocal() as db:
        return list((await db.execute(select(WebPushSubscription).where(
            WebPushSubscription.user_id == user_id))).scalars().all())


def _store_conv(seller, buyer) -> str:
    return conversation_reminders.conversation_key(None, seller["store_id"], buyer["id"])


# ── 1-3, 7-8: order texts ───────────────────────────────────────────────────

class TestOrderTexts:
    @pytest.mark.asyncio
    async def test_a_store_without_the_app_is_texted_five_minutes_after_a_new_order(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid, quantity=2, note="Gate code 4471",
                             contact_phone="0733999888")
        # No phone of the store's took a push (no app), and nothing is texted yet.
        assert sms.to(seller["phone"]) == []
        [text_row] = await _deliveries(order_id=order["id"], channel="sms")
        assert text_row.status == "pending" and text_row.destination == "account_phone"
        assert text_row.expect_status == "submitted" and text_row.expect_revision == 0
        await sweep_after(2)
        assert sms.to(seller["phone"]) == []
        await sweep_after(6)
        [message] = sms.to(seller["phone"])
        assert order["reference"] in message and "Mama Comms Store" in message
        assert f"https://broka.co.ke/store/order/{order['reference']}" in message
        assert "KES 25,000" in message and "Accept or decline" in message
        # Nothing the buyer typed, and never their number or address.
        for secret in ("4471", "Kilimani", "0733999888", "733999888", "Amina"):
            assert secret not in message
        assert len(message) <= 160
        [text_row] = await _deliveries(order_id=order["id"], channel="sms")
        assert text_row.status == "accepted" and text_row.attempts == 1
        assert text_row.provider == "fakesms" and text_row.provider_ref.startswith("tx-")
        assert text_row.destination_hint.endswith(seller["phone"][-3:]) and seller["phone"] not in text_row.destination_hint
        # One text per event: another sweep sends nothing more.
        await sweep_after(12)
        assert len(sms.to(seller["phone"])) == 1
        assert sms.to(buyer["phone"]) == []

    @pytest.mark.asyncio
    @pytest.mark.parametrize("action,body", [
        ("accept", {}),
        ("decline", {"reason": "Out of stock today"}),
        ("propose", {"items": []}),
    ])
    async def test_the_store_answering_in_time_cancels_its_text(self, client, sms, action, body):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        if action == "propose":
            body = {"items": [{"item_id": order["items"][0]["id"], "quantity": 1,
                               "unit_price_minor": 1_100_000}]}
        await _act(client, seller, order["id"], action, body)
        # Cancelled in the store's own answer's transaction - not at 5 minutes.
        rows = await _deliveries(order_id=order["id"], channel="sms", recipient_id=seller["id"])
        assert [(r.status, r.failure_category) for r in rows] == [("cancelled", "order_moved_on")]
        await sweep_after(6)
        assert sms.to(seller["phone"]) == []
        # The buyer is the one with something to do now.
        [to_buyer] = sms.to(buyer["phone"])
        assert order["reference"] in to_buyer

    @pytest.mark.asyncio
    async def test_the_buyer_is_texted_the_acceptance_and_the_dispatch(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        accepted = await _act(client, seller, order["id"], "accept", {"delivery_fee_minor": 30000})
        await sweep_after(0.5)
        assert sms.to(buyer["phone"]) == []          # the buyer's minute to see it on the page
        await sweep_after(2)
        [first] = sms.to(buyer["phone"])
        assert "accepted order" in first and "KES 12,800" in first and "Confirm" in first
        await _act(client, buyer, order["id"], "confirm", {"revision": accepted["revision"]})
        await _act(client, seller, order["id"], "preparing")
        await _act(client, seller, order["id"], "dispatch", {"dispatch_note": "Rider Otieno, 0700111222"})
        await sweep_after(8)
        texts = sms.to(buyer["phone"])
        assert len(texts) == 2 and "is on its way" in texts[1]
        assert "Otieno" not in texts[1] and "0700111222" not in texts[1]
        # Starting to prepare is in the updates, never a text.
        kinds = [r.source_id for r in await _deliveries(order_id=order["id"], channel="sms",
                                                        recipient_id=buyer["id"])]
        assert len(kinds) == 2
        # The store's text about the buyer's confirmation was cancelled: it
        # started preparing within its five minutes.
        seller_texts = await _deliveries(order_id=order["id"], channel="sms", recipient_id=seller["id"])
        assert [r.status for r in seller_texts] == ["cancelled", "cancelled"]
        assert sms.to(seller["phone"]) == []

    @pytest.mark.asyncio
    async def test_a_store_reporting_delivery_is_not_the_buyer_confirming_it(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        accepted = await _act(client, seller, order["id"], "accept")
        await _act(client, buyer, order["id"], "confirm", {"revision": accepted["revision"]})
        await _act(client, seller, order["id"], "dispatch")
        delivered = await _act(client, seller, order["id"], "delivered")
        assert delivered["status"] == "delivered" and delivered["completed_at"] is None
        await sweep_after(3)
        last = sms.to(buyer["phone"])[-1]
        assert "reports order" in last and "delivered" in last
        assert "Confirm or report a problem" in last
        mine = (await client.get(f"/orders/{order['id']}", headers=_auth(buyer["token"]))).json()
        assert mine["status"] == "delivered" and "confirm_received" in mine["allowed_actions"]

    @pytest.mark.asyncio
    async def test_a_buyer_who_opened_the_update_is_not_texted_it(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        await _act(client, seller, order["id"], "accept")
        # The buyer has the order open (the page marks its updates read).
        await client.post("/orders/notifications/read", json={"order_id": order["id"]},
                          headers=_auth(buyer["token"]))
        await sweep_after(2)
        assert sms.to(buyer["phone"]) == []
        [row] = await _deliveries(order_id=order["id"], channel="sms", recipient_id=buyer["id"])
        assert (row.status, row.failure_category) == ("cancelled", "seen")

    @pytest.mark.asyncio
    async def test_a_store_that_looked_at_a_new_order_and_left_it_is_still_texted(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        # Opened and left: still unanswered, so the escalation still goes.
        await client.post("/orders/notifications/read", json={"order_id": order["id"]},
                          headers=_auth(seller["token"]))
        await sweep_after(6)
        assert len(sms.to(seller["phone"])) == 1

    @pytest.mark.asyncio
    async def test_texts_go_to_the_account_phone_never_to_a_number_typed_into_the_order(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid, contact_phone="0799000111")
        await _act(client, seller, order["id"], "accept")
        await sweep_after(3)
        assert len(sms.to(buyer["phone"])) == 1
        assert [p for p, _ in sms.sent if p.endswith("799000111")] == []

    @pytest.mark.asyncio
    async def test_quiet_hours_hold_a_text_until_the_morning(self, client, sms, monkeypatch):
        monkeypatch.setattr(outbox, "quiet_hours_until", REAL_QUIET_HOURS)
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        # The order came in at 22:24 in Nairobi (19:24 UTC); its text is due at 22:29.
        late = (datetime.utcnow() + timedelta(days=1)).replace(hour=19, minute=30, second=0, microsecond=0)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(NotificationDelivery).where(
                NotificationDelivery.order_id == order["id"], NotificationDelivery.channel == "sms",
            ).values(created_at=late - timedelta(minutes=6), next_attempt_at=late - timedelta(minutes=1)))
            await db.commit()
        await sweep_after(0, at=late)
        assert sms.to(seller["phone"]) == []
        [row] = await _deliveries(recipient_id=seller["id"], channel="sms")
        assert row.status == "pending" and row.failure_category == "quiet_hours"
        assert row.attempts == 0                          # nothing was tried
        # 07:00 in Nairobi the next morning.
        assert row.next_attempt_at == datetime(late.year, late.month, late.day, 4, 0) + timedelta(days=1)
        await sweep_after(0, at=row.next_attempt_at - timedelta(minutes=5))
        assert sms.to(seller["phone"]) == []
        await sweep_after(0, at=row.next_attempt_at + timedelta(minutes=1))
        assert len(sms.to(seller["phone"])) == 1


# ── The buyer's side of an acceptance, channel by channel ───────────────────

class TestTheBuyerHearsTheStoresAnswer:
    @pytest.mark.asyncio
    async def test_the_acceptance_reaches_the_buyer_by_browser_at_once_and_by_text_a_minute_later(
            self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, buyer, browser)
        order = await _order(client, buyer, seller, lid)
        accepted = await _act(client, seller, order["id"], "accept")
        assert accepted["status"] == "awaiting_buyer_confirmation"
        # The browser at once, by its own row; the text waits its minute.
        [web] = await _deliveries(order_id=order["id"], recipient_id=buyer["id"], channel="web_push")
        assert web.status == "accepted" and web.provider == "web_push:fcm"
        [shown] = push.to(browser)
        assert shown["url"].endswith(f"/messages?order={order['id']}") and order["reference"] in shown["body"]
        [text_row] = await _deliveries(order_id=order["id"], recipient_id=buyer["id"], channel="sms")
        assert text_row.status == "pending" and text_row.expect_status == "awaiting_buyer_confirmation"
        await sweep_after(2)
        [message] = sms.to(buyer["phone"])
        assert "accepted order" in message and order["reference"] in message
        [text_row] = await _deliveries(order_id=order["id"], recipient_id=buyer["id"], channel="sms")
        assert text_row.status == "accepted" and text_row.provider_ref.startswith("tx-")

    @pytest.mark.asyncio
    async def test_one_channel_failing_stops_neither_the_other_nor_the_order(self, client, sms, push, monkeypatch):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, buyer, browser)
        order = await _order(client, buyer, seller, lid)

        async def fcm_down(*args, **kwargs):
            raise RuntimeError("FCM unreachable")

        from api.core import push_devices
        monkeypatch.setattr(push_devices, "push_user", fcm_down)
        push.status[browser.endpoint] = 503
        accepted = await _act(client, seller, order["id"], "accept")
        assert accepted["status"] == "awaiting_buyer_confirmation"
        [web] = await _deliveries(order_id=order["id"], recipient_id=buyer["id"], channel="web_push")
        assert (web.status, web.failure_category) == ("pending", "unavailable")
        await sweep_after(2)
        # The text went though FCM raised and the push service refused.
        assert len(sms.to(buyer["phone"])) == 1
        mine = (await client.get(f"/orders/{order['id']}", headers=_auth(buyer["token"]))).json()
        assert mine["status"] == "awaiting_buyer_confirmation"

    @pytest.mark.asyncio
    async def test_a_buyer_is_texted_only_on_a_number_they_proved(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        # An app account that skipped verifying its number at signup.
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(text("UPDATE users SET phone_verified = :f WHERE id = :i"),
                             {"f": False, "i": buyer["id"]})
            await db.commit()
        await _act(client, seller, order["id"], "accept")
        await sweep_after(2)
        assert sms.to(buyer["phone"]) == []
        [row] = await _deliveries(order_id=order["id"], recipient_id=buyer["id"], channel="sms")
        assert (row.status, row.failure_category) == ("skipped", "phone_unverified")


# ── 9-10: failures and duplicate sweeps ─────────────────────────────────────

class TestSmsFailures:
    async def _due_text(self, client):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        return seller, order

    @pytest.mark.asyncio
    async def test_an_outage_is_retried_and_the_text_still_goes_once(self, client, sms):
        seller, order = await self._due_text(client)
        sms.fail_with = ["connect_error"]
        await sweep_after(6)
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.attempts, row.failure_category) == ("pending", 1, "connect_error")
        assert sms.to(seller["phone"]) == []
        await sweep_after(6.5)                            # inside the minute's backoff
        assert sms.to(seller["phone"]) == []
        await sweep_after(8)
        assert len(sms.to(seller["phone"])) == 1
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.attempts, row.failure_category) == ("accepted", 2, None)

    @pytest.mark.asyncio
    @pytest.mark.parametrize("error,category", [
        ("rejected", "provider_rejected"),
        # The answer was lost after the request went: it may be on the phone.
        ("outcome_unknown", "outcome_unknown"),
    ])
    async def test_a_refusal_or_an_unknown_outcome_is_never_sent_again(self, client, sms, error, category):
        seller, order = await self._due_text(client)
        sms.fail_with = [error]
        await sweep_after(6)
        await sweep_after(20)
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.failure_category, row.attempts) == ("failed", category, 1)
        assert sms.to(seller["phone"]) == []

    @pytest.mark.asyncio
    async def test_the_tries_run_out(self, client, sms):
        seller, order = await self._due_text(client)
        sms.fail_with = ["provider_unavailable"] * 10
        for minutes in (6, 8, 12, 25, 60):
            await sweep_after(minutes)
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.failure_category, row.attempts) == ("failed", "retry_exhausted", 4)

    @pytest.mark.asyncio
    async def test_two_sweeps_at_once_send_one_text(self, client, sms, monkeypatch):
        from api.core.workers import notification_outbox_pass

        seller, order = await self._due_text(client)
        when = datetime.utcnow() + timedelta(minutes=6)
        # One clock for all three (each sweep_after would save the other's).
        monkeypatch.setattr(outbox, "_now", lambda: when)
        await asyncio.gather(*(notification_outbox_pass() for _ in range(3)))
        assert len(sms.to(seller["phone"])) == 1
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.attempts) == ("accepted", 1)

    @pytest.mark.asyncio
    async def test_a_text_whose_answer_never_came_back_is_not_resent(self, client, sms):
        seller, order = await self._due_text(client)
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        async with db_module.AsyncSessionLocal() as db:
            # A process died mid-send, after claiming it.
            await db.execute(update(NotificationDelivery).where(NotificationDelivery.id == row.id).values(
                status="sending", claimed_at=datetime.utcnow() - timedelta(minutes=10), attempts=1))
            await db.commit()
        await sweep_after(6)
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.failure_category) == ("failed", "outcome_unknown")
        assert sms.to(seller["phone"]) == []


# ── 3-6: unanswered conversations ───────────────────────────────────────────

class TestConversationReminders:
    @pytest.mark.asyncio
    async def test_a_store_that_ignores_an_enquiry_is_texted_once(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        first = await _ask(client, buyer, seller, "Do you deliver to Thika?")
        await _ask(client, buyer, seller, "Hello?")
        await _ask(client, buyer, seller, "My number is 0722 123 456, call me")
        [r] = await _reminders(_store_conv(seller, buyer))
        # One cycle for the whole burst, timed from its first message.
        assert r.status == "waiting" and r.recipient_role == "seller" and r.first_message_id == first["id"]
        await sweep_after(3)
        assert sms.to(seller["phone"]) == []
        await sweep_after(6)
        [message] = sms.to(seller["phone"])
        assert "a customer is waiting for your reply" in message and "Mama Comms Store" in message
        assert f"https://broka.co.ke/store/account/chat/{r.code}" in message
        for words in ("Thika", "Hello", "0722", "call me"):
            assert words not in message
        # The same unanswered cycle is never texted twice - not by another
        # sweep, not by another message in it.
        await sweep_after(15)
        await _ask(client, buyer, seller, "Still there?")
        await sweep_after(30)
        assert len(sms.to(seller["phone"])) == 1
        [r] = await _reminders(_store_conv(seller, buyer))
        assert r.status == "fired" and r.open_key is not None
        # The store answers: the cycle closes. The buyer's next question is a new one.
        await _reply(client, seller, buyer)
        await _buyer_says(client, buyer, seller, "Great, and to Ruiru?")
        cycles = [x for x in await _reminders(_store_conv(seller, buyer)) if x.recipient_role == "seller"]
        assert [c.status for c in cycles] == ["fired", "waiting"]
        assert cycles[0].open_key is None and cycles[1].open_key is not None

    @pytest.mark.asyncio
    async def test_a_reply_within_five_minutes_cancels_the_reminder(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller)
        await _reply(client, seller, buyer)
        mine = [r for r in await _reminders(_store_conv(seller, buyer)) if r.recipient_role == "seller"]
        assert [(r.status, r.outcome, r.open_key) for r in mine] == [("answered", "replied", None)]
        await sweep_after(6)
        assert sms.to(seller["phone"]) == []

    @pytest.mark.asyncio
    async def test_a_buyer_without_the_app_is_texted_when_the_store_replies(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller)
        await _reply(client, seller, buyer, "Yes we do, KES 300. Send your address.")
        [theirs] = [r for r in await _reminders(_store_conv(seller, buyer)) if r.recipient_role == "buyer"]
        assert theirs.status == "waiting" and theirs.recipient_id == buyer["id"]
        await sweep_after(6)
        [message] = sms.to(buyer["phone"])
        assert "replied to you" in message and "Mama Comms Store" in message
        assert "KES 300" not in message and "address" not in message
        assert f"/store/account/chat/{theirs.code}" in message

    @pytest.mark.asyncio
    async def test_a_buyer_who_answers_in_time_is_not_texted(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller)
        await _reply(client, seller, buyer)
        await _buyer_says(client, buyer, seller, "Perfect, thanks")
        await sweep_after(6)
        assert sms.to(buyer["phone"]) == []

    @pytest.mark.asyncio
    async def test_a_message_the_recipient_has_read_is_not_unanswered(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller)
        reply = await _reply(client, seller, buyer, "We open at 8.")
        read = await client.post(f"/negotiate/store/{seller['store_id']}/mark-read",
                                 json={"up_to_message_id": reply["id"]}, headers=_auth(buyer["token"]))
        assert read.status_code == 200, read.text
        await sweep_after(6)
        assert sms.to(buyer["phone"]) == []
        [theirs] = [r for r in await _reminders(_store_conv(seller, buyer)) if r.recipient_role == "buyer"]
        assert (theirs.status, theirs.open_key) == ("read", None)

    @pytest.mark.asyncio
    async def test_a_reply_after_the_reminder_fired_but_before_the_text_went_cancels_it(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller)
        sms.fail_with = ["connect_error"]                  # the first try does not go
        await sweep_after(6)
        assert sms.to(seller["phone"]) == []
        await _reply(client, seller, buyer)
        await sweep_after(9)
        assert sms.to(seller["phone"]) == []
        [r] = [x for x in await _reminders(_store_conv(seller, buyer)) if x.recipient_role == "seller"]
        [text_row] = await _deliveries(source_id=r.id)
        assert (text_row.status, text_row.failure_category) == ("cancelled", "answered")

    @pytest.mark.asyncio
    async def test_a_product_question_is_texted_once_with_the_availability_nudge(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller, "Is it still available?", listing_id=lid)
        conversation = conversation_reminders.conversation_key(lid, None, buyer["id"])
        await sweep_after(6)
        [r] = await _reminders(conversation)
        # The buyer's first message about a product armed the availability
        # text (core/interest_arming.py): that is this cycle's one text.
        assert (r.status, r.outcome) == ("covered", "availability_nudge")
        assert await _deliveries(source_id=r.id) == []
        await _reply(client, seller, buyer, "Yes it is", listing_id=lid)
        await _buyer_says(client, buyer, seller, "Can you do 11,000?", listing_id=lid)
        await sweep_after(6)
        [message] = sms.to(seller["phone"])
        assert 'about "Samsung A15 phone"' in message and "11,000" not in message

    @pytest.mark.asyncio
    async def test_chats_outside_stores_keep_the_availability_nudge_only(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller, store=False, name="Old bicycle")
        buyer = await _app_buyer(client)
        resp = await client.post("/negotiate/direct-message", json={
            "sender_role": "buyer", "sender_id": buyer["id"], "content": "Is the bicycle available?",
            "listing_id": lid}, headers=_auth(buyer["token"]))
        assert resp.status_code == 200, resp.text
        assert await _reminders(conversation_reminders.conversation_key(lid, None, buyer["id"])) == []

    @pytest.mark.asyncio
    async def test_an_unsent_message_is_no_longer_waiting(self, client, sms):
        seller = await _seller(client)
        buyer = await _app_buyer(client)
        asked = await _ask(client, buyer, seller, "Wrong shop, sorry")
        gone = await client.delete(f"/negotiate/message/{asked['id']}", headers=_auth(buyer["token"]))
        assert gone.status_code == 200, gone.text
        await sweep_after(6)
        assert sms.to(seller["phone"]) == []
        [r] = await _reminders(_store_conv(seller, buyer))
        assert (r.status, r.outcome) == ("skipped", "messages_deleted")

    @pytest.mark.asyncio
    async def test_private_words_to_zeno_start_no_reminder(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        async with db_module.AsyncSessionLocal() as db:
            db.add(NegotiationMessage(listing_id=lid, sender_id=buyer["id"], role="buyer",
                                      recipient_role="broker", content="Is this seller legit?",
                                      buyer_id=buyer["id"], via_ai=True, msg_type="text"))
            db.add(NegotiationMessage(listing_id=lid, sender_id="broker", role="broker",
                                      recipient_role="buyer", content="Here is what I know.",
                                      buyer_id=buyer["id"], msg_type="text"))
            await db.commit()
        assert await _reminders(conversation_reminders.conversation_key(lid, None, buyer["id"])) == []

    @pytest.mark.asyncio
    async def test_the_texts_link_opens_only_for_the_conversations_two_people(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        stranger = await _buyer(client, name="Someone Else")
        await _ask(client, buyer, seller)
        [r] = await _reminders(_store_conv(seller, buyer))
        mine = await client.get(f"/notifications/links/conversation/{r.code}", headers=_auth(seller["token"]))
        assert mine.status_code == 200 and mine.json()["role"] == "seller"
        assert mine.json()["path"] == f"/store/seller/messages?store={seller['store_id']}&buyer={buyer['id']}"
        theirs = await client.get(f"/notifications/links/conversation/{r.code.lower()}", headers=_auth(buyer["token"]))
        assert theirs.json()["role"] == "buyer" and theirs.json()["path"] == f"/store/{seller['slug']}/messages"
        assert (await client.get(f"/notifications/links/conversation/{r.code}",
                                 headers=_auth(stranger["token"]))).status_code == 404
        assert (await client.get(f"/notifications/links/conversation/{r.code}")).status_code == 401

    @pytest.mark.asyncio
    async def test_two_sweeps_at_once_plan_one_text(self, client, sms):
        seller = await _seller(client)
        buyer = await _buyer(client)
        await _ask(client, buyer, seller)
        when = datetime.utcnow() + timedelta(minutes=6)
        real = outbox._now
        outbox._now = lambda: when
        try:
            await asyncio.gather(*(conversation_reminders.process_due() for _ in range(3)))
        finally:
            outbox._now = real
        assert outbox._now is real
        [r] = await _reminders(_store_conv(seller, buyer))
        assert len(await _deliveries(source_id=r.id)) == 1
        assert len(sms.to(seller["phone"])) == 1


# ── 11-13: browser notifications ────────────────────────────────────────────

class TestBrowserNotifications:
    @pytest.mark.asyncio
    async def test_config_says_whether_browsers_can_subscribe(self, client, push):
        cfg = (await client.get("/notifications/web-push/config")).json()
        assert cfg["enabled"] is True and cfg["public_key"] == settings.web_push_vapid_public_key

    @pytest.mark.asyncio
    async def test_an_order_reaches_the_stores_browser_at_once_and_privately(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        made = await _subscribe(client, seller, browser)
        assert made["label"] == "Chrome on Android"
        order = await _order(client, buyer, seller, lid, quantity=2, note="Gate code 4471")
        [payload] = push.to(browser)
        assert payload["title"] == "New order request"
        assert order["reference"] in payload["body"]
        assert payload["url"].startswith("/store/seller/messages?") and f"order={order['id']}" in payload["url"]
        assert payload["tag"] == f"order-{order['reference']}"
        words = _words(payload)
        for private in ("Gate code", "4471", "Kilimani", "Amina", "25,000", "KES"):
            assert private not in words
        request = push.requests[-1]
        assert request.headers["Content-Encoding"] == "aes128gcm"
        assert request.headers["Authorization"].startswith("vapid t=")
        assert request.headers["Urgency"] == "high" and int(request.headers["TTL"]) > 0
        assert len(request.headers["Topic"]) <= 32
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert row.status == "accepted" and row.provider == "web_push:fcm"
        # Accepted by the push service is not shown - the browser says that.
        assert row.delivered_at is None
        shown = await client.post("/notifications/web-push/receipt",
                                  json={"d": payload["d"], "t": payload["t"], "e": "shown"})
        assert shown.json()["recorded"] is True
        tapped = await client.post("/notifications/web-push/receipt",
                                   json={"d": payload["d"], "t": payload["t"], "e": "clicked"})
        assert tapped.json()["recorded"] is True
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert row.status == "opened" and row.delivered_at and row.opened_at
        # The text still waits for the store's five minutes, on its own row.
        [text_row] = await _deliveries(order_id=order["id"], channel="sms")
        assert text_row.status == "pending"

    @pytest.mark.asyncio
    async def test_a_message_reaches_the_buyers_browser_without_its_words(self, client, sms, push):
        seller = await _seller(client)
        buyer = await _buyer(client)
        browser = Browser(host="web.push.apple.com")
        await _subscribe(client, buyer, browser)
        await _ask(client, buyer, seller)
        await _reply(client, seller, buyer, "Yes, KES 300 to Thika. Pay to 0712 000 111.")
        await outbox.drain()
        [payload] = push.to(browser)
        assert payload["title"].startswith("Mama Comms Store")
        assert payload["url"] == f"/store/{seller['slug']}/messages"
        assert payload["tag"].startswith("conv-")
        for words in ("300", "Thika", "0712", "Pay"):
            assert words not in _words(payload)
        [row] = await _deliveries(recipient_id=buyer["id"], channel="web_push")
        assert row.status == "accepted" and row.provider == "web_push:apple"

    @pytest.mark.asyncio
    async def test_a_quick_conversation_is_one_notification_at_a_time(self, client, sms, push):
        seller = await _seller(client)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, seller, browser)
        await _ask(client, buyer, seller, "One")
        await outbox.drain()
        await _ask(client, buyer, seller, "Two")
        await _ask(client, buyer, seller, "Three")
        await outbox.drain()
        # The first went; the two after it are held for the minute, and the
        # older of them is superseded by the newer.
        assert len(push.to(browser)) == 1
        later = datetime.utcnow() + timedelta(minutes=2)
        await sweep_after(0, at=later)
        assert len(push.to(browser)) == 2
        rows = await _deliveries(recipient_id=seller["id"], channel="web_push")
        assert [r.status for r in rows] == ["accepted", "cancelled", "accepted"]
        assert rows[1].failure_category == "superseded"

    @pytest.mark.asyncio
    async def test_turning_a_browser_off_stops_it(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, seller, browser)
        off = await client.post("/notifications/web-push/unsubscribe", json={"endpoint": browser.endpoint},
                                headers=_auth(seller["token"]))
        assert off.json()["removed"] == 1
        await _order(client, buyer, seller, lid)
        assert push.to(browser) == []
        [sub] = await _subscriptions(seller["id"])
        assert sub.revoke_reason == "turned_off"

    @pytest.mark.asyncio
    async def test_an_expired_subscription_is_removed(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, seller, browser)
        push.status[browser.endpoint] = 410
        order = await _order(client, buyer, seller, lid)
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert (row.status, row.failure_category) == ("failed", "subscription_expired")
        [sub] = await _subscriptions(seller["id"])
        assert sub.revoked_at is not None and sub.revoke_reason == "expired"
        await _order(client, buyer, seller, lid)
        # Nothing more is posted to it, and nothing is planned for it.
        assert len([r for r in push.requests if str(r.url) == browser.endpoint]) == 1
        assert len(await _deliveries(recipient_id=seller["id"], channel="web_push")) == 1

    @pytest.mark.asyncio
    async def test_a_push_service_outage_is_retried(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, seller, browser)
        push.status[browser.endpoint] = 503
        order = await _order(client, buyer, seller, lid)
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert (row.status, row.failure_category) == ("pending", "unavailable")
        push.status.pop(browser.endpoint)
        await sweep_after(2)
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert row.status == "accepted" and row.attempts == 2

    @pytest.mark.asyncio
    @pytest.mark.parametrize("endpoint", [
        "http://fcm.googleapis.com/fcm/send/abc",           # not https
        "https://169.254.169.254/latest/meta-data",         # an internal address
        "https://evil.example.com/fcm.googleapis.com/x",    # not a push service
        "https://fcm.googleapis.com:8443/fcm/send/abc",     # another port
    ])
    async def test_only_the_known_push_services_are_accepted(self, client, push, endpoint):
        seller = await _seller(client)
        body = {**Browser().subscription(), "endpoint": endpoint}
        resp = await client.post("/notifications/web-push/subscriptions", json=body, headers=_auth(seller["token"]))
        assert resp.status_code == 400 and resp.json()["detail"]["code"] == "WEB_PUSH_ENDPOINT"
        assert await _subscriptions(seller["id"]) == []

    @pytest.mark.asyncio
    async def test_a_second_account_on_the_same_browser_never_sees_the_firsts(self, client, sms, push):
        seller = await _seller(client)
        first = await _buyer(client, name="First Person")
        second = await _buyer(client, name="Second Person")
        browser = Browser()
        await _subscribe(client, first, browser)
        # The second person signs in on that browser; the page tells the
        # server which endpoint the browser holds.
        synced = await client.post("/notifications/web-push/sync", json={"endpoint": browser.endpoint},
                                   headers=_auth(second["token"]))
        assert synced.json() == {"bound": False, "cleared": True}
        [sub] = await _subscriptions(first["id"])
        assert sub.revoke_reason == "other_account"
        await _ask(client, first, seller)
        await _reply(client, seller, first, "Here is your quote")
        await outbox.drain()
        assert push.to(browser) == []
        # The second person turns notifications on there: the browser is theirs.
        await _subscribe(client, second, browser)
        [sub] = await _subscriptions(second["id"])
        assert sub.revoked_at is None and await _subscriptions(first["id"]) == []
        await _ask(client, second, seller, "Mine now")
        await _reply(client, seller, second, "Hello second")
        await outbox.drain()
        assert len(push.to(browser)) == 1
        assert push.to(browser)[0]["r"] == outbox.recipient_tag(second["id"])

    @pytest.mark.asyncio
    async def test_moving_a_browser_cancels_what_was_on_its_way_to_the_other_account(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        other = await _buyer(client, name="Next User")
        browser = Browser()
        await _subscribe(client, seller, browser)
        push.status[browser.endpoint] = 503                # held for a retry
        await _order(client, buyer, seller, lid)
        [pending] = await _deliveries(recipient_id=seller["id"], channel="web_push")
        assert pending.status == "pending"
        tried = len(push.requests)
        push.status.pop(browser.endpoint)
        await _subscribe(client, other, browser)
        [pending] = await _deliveries(recipient_id=seller["id"], channel="web_push")
        assert (pending.status, pending.failure_category) == ("cancelled", "subscription_reassigned")
        await sweep_after(3)
        # The store's order is never retried to what is now someone else's browser.
        assert len(push.requests) == tried

    @pytest.mark.asyncio
    async def test_signing_out_stops_the_browser(self, client, sms, push):
        seller = await _seller(client)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, buyer, browser)
        out = await client.post("/auth/token/revoke", json={"refresh_token": buyer["refresh"]})
        assert out.status_code == 204
        [sub] = await _subscriptions(buyer["id"])
        assert sub.revoke_reason == "signed_out"
        await _ask(client, buyer, seller)
        await _reply(client, seller, buyer)
        await outbox.drain()
        assert push.to(browser) == []

    @pytest.mark.asyncio
    async def test_a_session_that_ran_out_is_not_notified_and_is_cleaned_up(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, seller, browser)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(RefreshToken).where(RefreshToken.user_id == seller["id"]).values(
                expires_at=datetime.utcnow() - timedelta(minutes=1)))
            await db.commit()
        order = await _order(client, buyer, seller, lid)
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert (row.status, row.failure_category) == ("skipped", "session_ended")
        assert push.to(browser) == []
        [sub] = await _subscriptions(seller["id"])
        assert sub.revoke_reason == "session_ended"
        report = await outbox.cleanup_subscriptions()
        assert report["revoked"] >= 0

    @pytest.mark.asyncio
    async def test_a_receipt_needs_the_notifications_own_token(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        browser = Browser()
        await _subscribe(client, seller, browser)
        order = await _order(client, buyer, seller, lid)
        [payload] = push.to(browser)
        forged = await client.post("/notifications/web-push/receipt",
                                   json={"d": payload["d"], "t": "x" * 32, "e": "clicked"})
        assert forged.json()["recorded"] is False
        [row] = await _deliveries(order_id=order["id"], channel="web_push")
        assert row.status == "accepted" and row.opened_at is None


# ── 14: preferences ─────────────────────────────────────────────────────────

class TestPreferences:
    @pytest.mark.asyncio
    async def test_a_code_sign_in_is_not_consent_to_marketing(self, client):
        buyer = await _buyer(client)
        view = (await client.get("/notifications/preferences", headers=_auth(buyer["token"]))).json()
        p = view["preferences"]
        assert p["marketing_sms"] == {"enabled": False, "chosen": False, "category": "marketing"}
        assert p["order_sms"]["enabled"] is True and p["order_sms"]["chosen"] is False
        assert p["order_sms"]["category"] == "transactional"
        assert view["phone"].startswith("+254 7") and buyer["phone"] not in view["phone"]
        assert view["quiet_hours"] == {"start": "21:00", "end": "07:00", "timezone": "Africa/Nairobi"}

    @pytest.mark.asyncio
    async def test_an_opted_out_buyer_gets_no_texts(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        changed = await client.patch("/notifications/preferences", headers=_auth(buyer["token"]),
                                     json={"order_sms": False, "message_reminder_sms": False, "source": "checkout"})
        assert changed.status_code == 200, changed.text
        assert changed.json()["preferences"]["order_sms"] == {"enabled": False, "chosen": True,
                                                              "category": "transactional"}
        order = await _order(client, buyer, seller, lid)
        await _act(client, seller, order["id"], "accept")
        await _ask(client, buyer, seller)
        await _reply(client, seller, buyer)
        await sweep_after(7)
        assert sms.to(buyer["phone"]) == []
        rows = await _deliveries(recipient_id=buyer["id"], channel="sms")
        assert rows and {(r.status, r.failure_category) for r in rows} == {("skipped", "opted_out")}
        async with db_module.AsyncSessionLocal() as db:
            events = (await db.execute(select(NotificationConsentEvent).where(
                NotificationConsentEvent.user_id == buyer["id"]))).scalars().all()
        assert sorted((e.preference, e.value, e.source) for e in events) == [
            ("message_reminder_sms", False, "checkout"), ("order_sms", False, "checkout")]

    @pytest.mark.asyncio
    async def test_a_store_that_turned_reminders_off_gets_no_availability_text_either(self, client, sms):
        from api.core.workers import task_check_interest_nudges
        from api.database import Interest

        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        await client.patch("/notifications/preferences", headers=_auth(seller["token"]),
                           json={"message_reminder_sms": False})
        await _ask(client, buyer, seller, "Available?", listing_id=lid)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(Interest).where(Interest.listing_id == lid).values(
                nudge_deadline=datetime.utcnow() - timedelta(minutes=1)))
            await db.commit()
        await task_check_interest_nudges({})
        async with db_module.AsyncSessionLocal() as db:
            interest = (await db.execute(select(Interest).where(Interest.listing_id == lid))).scalar_one()
        assert interest.nudge_cancelled_at is not None and interest.nudge_sent_at is None
        assert sms.to(seller["phone"]) == []

    @pytest.mark.asyncio
    async def test_turning_browser_notifications_off_turns_off_every_browser(self, client, push):
        seller = await _seller(client)
        await _subscribe(client, seller, Browser())
        await _subscribe(client, seller, Browser(host="updates.push.services.mozilla.com"))
        resp = await client.patch("/notifications/preferences", json={"browser_push": False},
                                  headers=_auth(seller["token"]))
        assert resp.json()["browsers"] == []
        assert {s.revoke_reason for s in await _subscriptions(seller["id"])} == {"turned_off"}

    @pytest.mark.asyncio
    async def test_a_browser_cannot_quietly_turn_notifications_back_on(self, client, push):
        """Signing in again puts back the browser notifications this person
        turned on in a browser (a `restore`: the page asks nothing, and it
        is no new choice). Not once they turned them off for the account:
        only pressing the button again is a new yes, recorded as one."""
        seller = await _seller(client)
        restore = lambda browser: client.post(  # noqa: E731
            "/notifications/web-push/subscriptions", json={**browser.subscription(), "restore": True},
            headers=_auth(seller["token"]))

        async def consent_sources():
            async with db_module.AsyncSessionLocal() as db:
                return [e.source for e in (await db.execute(
                    select(NotificationConsentEvent).where(
                        NotificationConsentEvent.user_id == seller["id"],
                        NotificationConsentEvent.preference == "browser_push")
                    .order_by(NotificationConsentEvent.created_at))).scalars().all()]

        phone, laptop = Browser(), Browser(host="updates.push.services.mozilla.com")
        await _subscribe(client, seller, phone)
        assert await consent_sources() == ["browser"]
        # Honoured while they are on: and it records nothing of its own.
        assert (await restore(laptop)).status_code == 201
        assert await consent_sources() == ["browser"]

        resp = await client.post("/notifications/web-push/turn-off", headers=_auth(seller["token"]))
        assert resp.status_code == 200 and resp.json()["removed"] == 2

        refused = await restore(phone)
        assert refused.status_code == 409
        assert refused.json()["detail"]["code"] == "WEB_PUSH_TURNED_OFF"
        assert all(s.revoked_at is not None for s in await _subscriptions(seller["id"]))
        prefs = (await client.get("/notifications/preferences", headers=_auth(seller["token"]))).json()
        assert prefs["preferences"]["browser_push"] == {"enabled": False, "chosen": True, "category": "transactional"}

        # Pressing "Enable" again is their new yes.
        await _subscribe(client, seller, phone)
        prefs = (await client.get("/notifications/preferences", headers=_auth(seller["token"]))).json()
        assert prefs["preferences"]["browser_push"]["enabled"] is True
        assert sorted(s.revoked_at is None for s in await _subscriptions(seller["id"])) == [False, True]
        assert await consent_sources() == ["browser", "settings", "browser"]

    @pytest.mark.asyncio
    async def test_unknown_preferences_and_values_are_refused(self, client):
        buyer = await _buyer(client)
        for body in ({"everything": True}, {"order_sms": "yes"}, {"source": "admin"}):
            resp = await client.patch("/notifications/preferences", json=body, headers=_auth(buyer["token"]))
            assert resp.status_code == 422, body


# ── 15: what each status claims ─────────────────────────────────────────────

def _texin_signature(body: bytes, secret: str) -> str:
    return "sha256=" + hmac.new(secret.encode(), body, hashlib.sha256).hexdigest()


class TestTruthfulStatuses:
    @pytest.mark.asyncio
    async def test_a_text_is_delivered_only_when_the_carrier_says_so(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        await sweep_after(6)
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert row.status == "accepted" and row.delivered_at is None
        before = _set("texin_webhook_secret", "dlr-secret-for-tests")
        try:
            for status in ("sent", "delivered"):
                body = json.dumps({"message_id": row.provider_ref, "status": status}).encode()
                resp = await client.post("/sms/texin/dlr", content=body, headers={
                    "X-Texin-Signature": _texin_signature(body, "dlr-secret-for-tests"),
                    "Content-Type": "application/json"})
                assert resp.status_code == 200, resp.text
                [row] = await _deliveries(order_id=order["id"], channel="sms")
                assert row.status == ("accepted" if status == "sent" else "delivered")
        finally:
            _set("texin_webhook_secret", before)
        assert row.delivered_at is not None

    @pytest.mark.asyncio
    async def test_with_no_provider_a_text_is_simulated_never_accepted(self, client):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        order = await _order(client, buyer, seller, lid)
        await sweep_after(6)          # the real provider chain: none configured here
        [row] = await _deliveries(order_id=order["id"], channel="sms")
        assert (row.status, row.provider) == ("simulated", "console")
        assert row.delivered_at is None

    @pytest.mark.asyncio
    async def test_a_person_sees_their_own_deliveries_as_reported(self, client, sms, push):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        await _subscribe(client, seller, Browser())
        order = await _order(client, buyer, seller, lid)
        mine = (await client.get(f"/notifications/deliveries?order_id={order['id']}",
                                 headers=_auth(seller["token"]))).json()["items"]
        assert sorted((d["channel"], d["status"]) for d in mine) == [("sms", "pending"), ("web_push", "accepted")]
        assert all(d["delivered_at"] is None for d in mine)
        theirs = (await client.get(f"/notifications/deliveries?order_id={order['id']}",
                                   headers=_auth(buyer["token"]))).json()["items"]
        assert theirs == []


# ── Links, badges, the store's conversations ────────────────────────────────

class TestWorkspaceReads:
    @pytest.mark.asyncio
    async def test_an_order_link_opens_for_its_two_people_only(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        buyer = await _buyer(client)
        stranger = await _buyer(client, name="Not Them")
        order = await _order(client, buyer, seller, lid)
        ref = order["reference"]
        looked_up = (await client.get(f"/orders/lookup?reference={ref}", headers=_auth(seller["token"]))).json()
        assert {k: looked_up[k] for k in ("id", "reference", "role")} == {
            "id": order["id"], "reference": ref, "role": "seller"}
        assert looked_up["chat_url"] and order["id"] in looked_up["chat_url"]
        assert (await client.get(f"/orders/lookup?reference={ref.lower()}",
                                 headers=_auth(buyer["token"]))).json()["role"] == "buyer"
        for who, value in ((stranger, ref), (buyer, "BK-NOTREAL1"), (buyer, "../orders")):
            r = await client.get(f"/orders/lookup?reference={value}", headers=_auth(who["token"]))
            assert r.status_code == 404, value

    @pytest.mark.asyncio
    async def test_badges_and_the_stores_conversations(self, client, sms):
        seller = await _seller(client)
        lid = await _listing(client, seller)
        waiting = await _buyer(client, name="Waiting Buyer")
        answered = await _buyer(client, name="Answered Buyer")
        await _order(client, waiting, seller, lid)
        await _ask(client, waiting, seller, "Do you have it in blue?", listing_id=lid)
        await _ask(client, answered, seller, "Open on Sunday?")
        await _reply(client, seller, answered, "Yes, 10 to 4")
        summary = (await client.get("/notifications/summary", headers=_auth(seller["token"]))).json()
        assert summary["seller"]["orders_new"] == 1
        assert summary["seller"]["conversations_awaiting_reply"] == 1
        assert summary["order_updates_unread"] == 1
        threads = (await client.get(f"/stores/{seller['store_id']}/conversations",
                                    headers=_auth(seller["token"]))).json()
        assert [t["buyer_name"] for t in threads["items"]] == ["Waiting Buyer", "Answered Buyer"]
        first = threads["items"][0]
        assert first["awaiting_reply"] is True and first["unread"] == 1
        assert first["listing_name"] == "Samsung A15 phone" and first["last"]["text"] == "Do you have it in blue?"
        assert threads["items"][1]["awaiting_reply"] is False
        buyer_view = (await client.get("/notifications/summary", headers=_auth(answered["token"]))).json()
        assert buyer_view["conversations_unread"] == 1 and buyer_view["seller"] is None
        await client.post(f"/negotiate/store/{seller['store_id']}/mark-read", json={},
                          headers=_auth(answered["token"]))
        buyer_view = (await client.get("/notifications/summary", headers=_auth(answered["token"]))).json()
        assert buyer_view["conversations_unread"] == 0
        # Someone else's store is not theirs to read.
        assert (await client.get(f"/stores/{seller['store_id']}/conversations",
                                 headers=_auth(answered["token"]))).status_code in (403, 404)


class TestSchema:
    @pytest.mark.asyncio
    async def test_the_release_records_the_communications_revision(self):
        from api.database import SCHEMA_VERSION, schema_status

        status = await schema_status()
        assert SCHEMA_VERSION >= 23
        assert any(v["version"] == 23 and v["name"] == "store_communications_outbox" for v in status["versions"])
        await init_db()
        assert (await schema_status())["current"] is True
        async with db_module.engine.connect() as conn:
            for table in ("notification_preferences", "notification_consent_events", "web_push_subscriptions",
                          "notification_deliveries", "conversation_reminders"):
                assert (await conn.execute(text(f"SELECT COUNT(*) FROM {table}"))).scalar() is not None


def test_rfc8291_test_vector():
    """The encryption is RFC 8291's own example, byte for byte (Appendix A)."""
    as_private = ec.derive_private_key(int.from_bytes(web_push.b64url_decode(
        "yfWPiYE-n46HLnH0KqZOF1fJJU3MYrct3AELtAQ-oRw"), "big"), ec.SECP256R1())
    body = web_push.encrypt(
        b"When I grow up, I want to be a watermelon",
        "BCVxsr7N_eNgVRqvHtD0zTZsEc6-VV-JvLexhqUzORcxaOzi6-AYWXvTBHm4bjyPjs7Vd8pZGH6SRpkNtoIAiw4",
        "BTBZMqHH6r4Tts7J_aSIgg", _private_key=as_private,
        _salt=web_push.b64url_decode("DGv6ra1nlYgDCS1FRnbzlw"))
    assert web_push.b64url(body) == (
        "DGv6ra1nlYgDCS1FRnbzlwAAEABBBP4z9KsN6nGRTbVYI_c7VJSPQTBtkgcy27mlmlMoZIIgDll6e3vCYLocInmYWAmS6TlzAC8wE"
        "qKK6PBru3jl7A_yl95bQpu6cVPTpK4Mqgkf1CXztLVBSt2Ks3oZwbuwXPXLWyouBWLVWGNWQexSgSxsj_Qulcy4a-fN")


def test_a_vapid_token_is_es256_for_the_push_service(monkeypatch):
    from jose import jwt as jose_jwt

    public, private = web_push.generate_keys()
    saved = {"web_push_vapid_public_key": _set("web_push_vapid_public_key", public),
             "web_push_vapid_private_key": _set("web_push_vapid_private_key", private)}
    web_push._jwt_cache.clear()
    web_push._key_checks.clear()
    try:
        assert web_push.key_problem() is None
        header = web_push.vapid_header("https://fcm.googleapis.com/fcm/send/abc")
        token = header.split("t=")[1].split(",")[0]
        claims = jose_jwt.get_unverified_claims(token)
        assert claims["aud"] == "https://fcm.googleapis.com" and claims["sub"].startswith("mailto:")
        assert jose_jwt.get_unverified_header(token)["alg"] == "ES256"
        assert header.endswith(f"k={public}")
        # The public key must be the private key's own.
        _set("web_push_vapid_public_key", web_push.generate_keys()[0])
        web_push._key_checks.clear()
        assert "public half" in web_push.key_problem()
    finally:
        for n, v in saved.items():
            _set(n, v)
        web_push._jwt_cache.clear()
        web_push._key_checks.clear()
