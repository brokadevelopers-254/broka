"""Every device catches up on its own (api/core/device_sync.py, 2026-12-16).

Asked for: when a phone loses its connection and gets it back, the app
recovers the messages and notification events it missed - automatically,
for every phone signed in to the account, without duplicates, and without
ever sending an old notification again.

What was missing:

  * The offline sync (GET /negotiate/sync) was per account. The first phone
    to sync took the account's undelivered messages; a second phone was
    never handed them.
  * Order updates had no sync. One whose push never reached a phone was in
    the feed and nowhere else.

The scenarios are the ones asked for: offline recovery, a record that
arrived by push and then by sync, repeated reconnections, a sync cut off
half way, two devices, a shared phone changing accounts, and the existing
notifications left as they were. Then the cases around them: a record that
commits late, an app from before device ids, a database the release step
has not reached, and the bounds.
"""
import asyncio
import itertools
import uuid
from datetime import datetime, timedelta
from unittest.mock import patch

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import func, select, update
from sqlalchemy.exc import OperationalError

from api.core import device_sync, message_push
from api.database import (
    AsyncSessionLocal, Listing, NegotiationMessage, ThreadReadState, User, init_db, reset_engine,
)
from api.models.device_sync import DeviceSyncState
from api.models.message_delivery import MessageDelivery
from api.models.notification import NotificationDelivery
from api.models.store_order import StoreOrderNotification
from api.routers import calls
from api.security import create_access_token
from main import app
from tests.legal_payload import legal_payload


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_device_sync.db"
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
async def _pushes_settled():
    """Every push a test started finishes inside it (as in
    test_offline_delivery.py: a push task left half way kept SQLite locked
    for the next test)."""
    yield
    loop = asyncio.get_running_loop()
    while True:
        pending = [t for t in list(message_push._inflight)
                   if t.get_loop() is loop and not t.done()]
        if not pending:
            return
        await asyncio.gather(*pending, return_exceptions=True)


class FakeFcm:
    """FCM configured on the server, accepting every push."""

    def __init__(self):
        self.sent: list[dict] = []

    async def __call__(self, **kwargs):
        self.sent.append(kwargs)
        return calls.FcmResult(True, message_id=f"projects/broka/messages/{len(self.sent)}")

    def of_type(self, kind: str) -> list[dict]:
        return [p for p in self.sent if p["data"].get("type") == kind]


@pytest_asyncio.fixture
async def fcm():
    fake = FakeFcm()
    with patch.object(calls, "_get_fcm", lambda: object()), \
         patch.object(calls, "_send_fcm", new=fake), \
         patch.object(message_push, "PUSH_DEBOUNCE_SECONDS", 0):
        yield fake
        await message_push.drain()
    message_push._last_pushed.clear()


def _auth(uid: str) -> dict:
    return {"Authorization": f"Bearer {create_access_token({'sub': uid})}"}


def _device() -> str:
    return uuid.uuid4().hex


async def _people():
    async with AsyncSessionLocal() as db:
        seller = User(name="Sam Seller", phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
        buyer = User(name="Bea Buyer", phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
        db.add_all([seller, buyer])
        await db.flush()
        listing = Listing(seller_id=seller.id, name="Samsung A54", category="Electronics",
                          price=25000, lat=-1.28, lng=36.82)
        db.add(listing)
        await db.commit()
        return listing.id, seller.id, buyer.id


async def _direct(client, sender_id, role, listing_id, content, buyer_id=None) -> dict:
    body = {"listing_id": listing_id, "sender_role": role, "sender_id": sender_id,
            "content": content}
    if buyer_id:
        body["buyer_id"] = buyer_id
    r = await client.post("/negotiate/direct-message", json=body, headers=_auth(sender_id))
    assert r.status_code == 200, r.text
    return r.json()["message"]


async def _register(client, uid) -> str:
    token = f"tok-{uuid.uuid4().hex}"
    r = await client.post("/calls/register-token", headers=_auth(uid),
                          json={"fcm_token": token, "token_type": "fcm", "platform": "android"})
    assert r.status_code == 200, r.text
    await message_push.drain()
    return token


async def _sync_page(client, uid, device=None, **params) -> dict:
    if device is not None:
        params["device_id"] = device
    r = await client.get("/negotiate/sync", params=params, headers=_auth(uid))
    assert r.status_code == 200, r.text
    return r.json()


async def _ack(client, uid, ids, device=None, cursor=None, **extra) -> dict:
    body = {"message_ids": ids, **extra}
    if device is not None:
        body["device_id"] = device
    if cursor is not None:
        body["cursor"] = cursor
    r = await client.post("/negotiate/sync/ack", json=body, headers=_auth(uid))
    assert r.status_code == 200, r.text
    return r.json()


async def _pass(client, uid, device, limit=100) -> list[str]:
    """A whole sync pass, the way the app runs one: each page stored, then
    acknowledged with its page_cursor."""
    ids, after, page = [], None, 1
    while True:
        params = {"limit": limit, "page": page}
        if after:
            params["after"] = after
        body = await _sync_page(client, uid, device, **params)
        page_ids = [m["id"] for m in body["messages"]]
        ids.extend(page_ids)
        if page_ids:
            await _ack(client, uid, page_ids, device, cursor=body["page_cursor"],
                       final=not body["has_more"])
        if not body["has_more"]:
            return ids
        after, page = body["next_cursor"], page + 1


async def _statuses(ids) -> dict:
    async with AsyncSessionLocal() as db:
        return dict((await db.execute(
            select(MessageDelivery.message_id, MessageDelivery.status)
            .where(MessageDelivery.message_id.in_(ids))
        )).all())


async def _states(uid) -> list:
    async with AsyncSessionLocal() as db:
        return (await db.execute(
            select(DeviceSyncState).where(DeviceSyncState.user_id == uid)
        )).scalars().all()


# ── Order updates, through the real order flow ──────────────────────────────

_phones = itertools.count(1)


async def _account(client, *, seller: bool) -> tuple[str, str]:
    """(user_id, access token): an app account, with a store when `seller`."""
    n = next(_phones)
    phone = f"0733{n:06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify",
                               json={"phone": phone, "code": req.json()["debug_code"]})
    body = {"phone_verify_token": verify.json()["phone_verify_token"], "name": f"Person {n}",
            "password": "SyncPass123!", "lat": -1.286, "lng": 36.817,
            "legal_acceptance": legal_payload()}
    if seller:
        body.update(account_type="buyer_seller", seller_tier="long_term",
                    business_name=f"Shop {n}", business_category="Electronics",
                    business_location="Nairobi")
    reg = await client.post("/auth/register", json=body)
    assert reg.status_code == 201, reg.text
    return reg.json()["user_id"], reg.json()["access_token"]


def _bearer(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


async def _shop(client) -> tuple[str, str, str, str]:
    """(seller_id, seller_token, store_id, listing_id)."""
    seller_id, token = await _account(client, seller=True)
    store = await client.post("/stores", json={"name": f"Sync Store {uuid.uuid4().hex[:6]}"},
                              headers=_bearer(token))
    assert store.status_code == 201, store.text
    listing = await client.post("/listings/", headers=_bearer(token), json={
        "name": "Samsung A15 phone", "category": "electronics", "price": 12500,
        "lat": -1.286, "lng": 36.817, "store_id": store.json()["id"],
        "description": "Brand new in the box, with charger and a one year warranty.",
    })
    assert listing.status_code == 201, listing.text
    return seller_id, token, store.json()["id"], listing.json()["id"]


async def _order(client, buyer_token, store_id, listing_id) -> str:
    r = await client.post("/orders", headers={**_bearer(buyer_token), "X-Idempotency-Key": uuid.uuid4().hex},
                          json={"store_id": store_id, "fulfilment": "delivery",
                                "delivery_address": "Kilimani, opposite Yaya Centre",
                                "items": [{"listing_id": listing_id, "quantity": 1}]})
    assert r.status_code == 201, r.text
    return r.json()["id"]


async def _events(client, token, device, **params) -> dict:
    r = await client.get("/notifications/sync", params={"device_id": device, **params},
                         headers=_bearer(token))
    assert r.status_code == 200, r.text
    return r.json()


async def _ack_events(client, token, device, ids, cursor=None, **extra) -> dict:
    body = {"device_id": device, "event_ids": ids, **extra}
    if cursor is not None:
        body["cursor"] = cursor
    r = await client.post("/notifications/sync/ack", json=body, headers=_bearer(token))
    assert r.status_code == 200, r.text
    return r.json()


async def _event_pass(client, token, device, limit=50) -> list[dict]:
    out, after, page = [], None, 1
    while True:
        params = {"limit": limit, "page": page}
        if after:
            params["after"] = after
        body = await _events(client, token, device, **params)
        out.extend(body["events"])
        if body["events"]:
            await _ack_events(client, token, device, [e["id"] for e in body["events"]],
                              cursor=body["page_cursor"], final=not body["has_more"])
        if not body["has_more"]:
            return out
        after, page = body["next_cursor"], page + 1


async def _notes(order_id) -> list:
    async with AsyncSessionLocal() as db:
        return (await db.execute(
            select(StoreOrderNotification).where(StoreOrderNotification.order_id == order_id)
            .order_by(StoreOrderNotification.created_at)
        )).scalars().all()


# ── 1: offline recovery ─────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_messages_sent_while_a_device_was_offline_all_reach_it_in_order(client):
    listing_id, seller_id, buyer_id = await _people()
    phone = _device()
    # The seller's phone synced once, then went offline.
    assert await _pass(client, seller_id, phone) == []
    sent = [await _direct(client, buyer_id, "buyer", listing_id, f"Message {i}") for i in range(5)]

    # Back online: one pass brings everything, oldest first.
    body = await _sync_page(client, seller_id, phone)
    assert [m["id"] for m in body["messages"]] == [m["id"] for m in sent]
    assert [m["content"] for m in body["messages"]] == [f"Message {i}" for i in range(5)]
    assert body["device_sync"] is True
    assert body["page_cursor"].endswith("|" + sent[-1]["id"])
    created = [m["created_at"] for m in body["messages"]]
    assert created == sorted(created), "original timestamps, in order"

    ack = await _ack(client, seller_id, [m["id"] for m in sent], phone, cursor=body["page_cursor"],
                     final=True)
    assert ack["delivered"] == [m["id"] for m in sent]
    assert ack["device_cursor"] == body["page_cursor"]
    assert set((await _statuses([m["id"] for m in sent])).values()) == {"DELIVERED"}
    assert (await _sync_page(client, seller_id, phone))["messages"] == []


@pytest.mark.asyncio
async def test_order_updates_a_device_missed_are_handed_to_it(client):
    seller_id, seller_token, store_id, listing_id = await _shop(client)
    buyer_id, buyer_token = await _account(client, seller=False)
    store_phone, buyer_phone = _device(), _device()
    assert await _event_pass(client, seller_token, store_phone) == []
    assert await _event_pass(client, buyer_token, buyer_phone) == []

    # Both phones offline (no push device registered): the order is made
    # and answered.
    order_id = await _order(client, buyer_token, store_id, listing_id)
    r = await client.post(f"/orders/{order_id}/accept", json={}, headers=_bearer(seller_token))
    assert r.status_code == 200, r.text

    store_events = await _event_pass(client, seller_token, store_phone)
    assert [(e["kind"], e["role"], e["order_id"]) for e in store_events] == [
        ("submitted", "seller", order_id)]
    buyer_events = await _event_pass(client, buyer_token, buyer_phone)
    assert [(e["kind"], e["role"]) for e in buyer_events] == [("seller_accepted", "buyer")]
    event = buyer_events[0]
    # The feed's own fields, the type a tap is routed on, and what became of
    # the push: nobody was signed in on a phone, so none is on its way.
    assert event["type"] == "store_order"
    assert event["read"] is False
    assert event["push_state"] == "no_device"
    assert {"id", "title", "body", "created_at"} <= set(event)
    notes = {n.recipient_id: n for n in await _notes(order_id)}
    assert event["id"] == notes[buyer_id].id
    assert store_events[0]["id"] == notes[seller_id].id
    # Stored and acknowledged: nothing more for either phone.
    assert (await _events(client, seller_token, store_phone))["events"] == []
    assert (await _events(client, buyer_token, buyer_phone))["events"] == []


# ── 2: a record that came by push, then by sync ─────────────────────────────

@pytest.mark.asyncio
async def test_a_message_pushed_and_then_synced_is_one_message_and_one_push(client, fcm):
    listing_id, seller_id, buyer_id = await _people()
    phone = _device()
    await _pass(client, seller_id, phone)
    await _register(client, seller_id)
    msg = await _direct(client, buyer_id, "buyer", listing_id, "Still available?")
    await message_push.drain()
    pushes = [p for p in fcm.of_type("new_message") if p["data"]["messageId"] == msg["id"]]
    assert len(pushes) == 1
    # The push handler on the phone says it has the message.
    r = await client.post("/negotiate/notification/delivered", json={
        "thread_token": pushes[0]["data"]["threadToken"], "message_id": msg["id"]})
    assert r.status_code == 200, r.text
    assert (await _statuses([msg["id"]]))[msg["id"]] == "DELIVERED"
    sent_before = len(fcm.sent)

    # The sync still puts it in the phone's own store - once.
    assert await _pass(client, seller_id, phone) == [msg["id"]]
    assert await _pass(client, seller_id, phone) == []
    await message_push.drain()
    assert len(fcm.sent) == sent_before, "a sync never pushes anything again"
    async with AsyncSessionLocal() as db:
        rows = (await db.execute(select(func.count()).select_from(MessageDelivery).where(
            MessageDelivery.message_id == msg["id"]))).scalar_one()
        copies = (await db.execute(select(func.count()).select_from(NegotiationMessage).where(
            NegotiationMessage.id == msg["id"]))).scalar_one()
    assert (rows, copies) == (1, 1)


@pytest.mark.asyncio
async def test_an_order_push_names_the_update_the_sync_hands_out(client, fcm):
    seller_id, seller_token, store_id, listing_id = await _shop(client)
    _, buyer_token = await _account(client, seller=False)
    phone = _device()
    await _event_pass(client, seller_token, phone)
    await _register(client, seller_id)

    order_id = await _order(client, buyer_token, store_id, listing_id)
    for _ in range(50):
        if any(p["data"].get("order_id") == order_id for p in fcm.of_type("store_order")):
            break
        await asyncio.sleep(0.02)
    pushes = [p for p in fcm.of_type("store_order") if p["data"]["order_id"] == order_id]
    assert len(pushes) == 1
    data = pushes[0]["data"]
    # The payload the app already reads is unchanged; the update's id is new.
    for key in ("type", "order_id", "status", "event", "role", "screen", "title", "body"):
        assert key in data
    note = (await _notes(order_id))[0]
    assert data["notification_id"] == note.id
    assert note.push_state == "sent"

    sent_before = len(fcm.sent)
    events = await _event_pass(client, seller_token, phone)
    assert [e["id"] for e in events] == [note.id]
    assert events[0]["push_state"] == "sent", "the app does not draw it again"
    assert len(fcm.sent) == sent_before
    assert len(await _notes(order_id)) == 1


# ── 3: repeated reconnections ────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_reconnecting_again_and_again_creates_no_records_and_no_duplicates(client):
    listing_id, seller_id, buyer_id = await _people()
    phone = _device()
    await _pass(client, seller_id, phone)
    sent = [await _direct(client, buyer_id, "buyer", listing_id, f"Hi {i}") for i in range(3)]
    ids = [m["id"] for m in sent]

    # The network drops before each answer is acknowledged: asked again,
    # the same three, nothing new made on the server.
    for _ in range(4):
        assert [m["id"] for m in (await _sync_page(client, seller_id, phone))["messages"]] == ids
    assert len(await _states(seller_id)) == 1
    async with AsyncSessionLocal() as db:
        count = (await db.execute(select(func.count()).select_from(MessageDelivery).where(
            MessageDelivery.message_id.in_(ids)))).scalar_one()
    assert count == 3

    body = await _sync_page(client, seller_id, phone)
    first = await _ack(client, seller_id, ids, phone, cursor=body["page_cursor"])
    again = await _ack(client, seller_id, ids, phone, cursor=body["page_cursor"])
    assert first["delivered"] == ids
    assert again["delivered"] == [] and again["already_delivered"] == ids
    for _ in range(3):
        assert (await _sync_page(client, seller_id, phone))["messages"] == []


# ── 4: a sync cut off half way ──────────────────────────────────────────────

@pytest.mark.asyncio
async def test_a_sync_cut_off_half_way_resumes_without_losing_or_repeating(client):
    listing_id, seller_id, buyer_id = await _people()
    phone = _device()
    await _pass(client, seller_id, phone)
    ids = [(await _direct(client, buyer_id, "buyer", listing_id, f"Part {i}"))["id"]
           for i in range(5)]

    first = await _sync_page(client, seller_id, phone, limit=2)
    assert [m["id"] for m in first["messages"]] == ids[:2] and first["has_more"]
    await _ack(client, seller_id, ids[:2], phone, cursor=first["page_cursor"])
    second = await _sync_page(client, seller_id, phone, limit=2, after=first["next_cursor"], page=2)
    assert [m["id"] for m in second["messages"]] == ids[2:4]
    # The connection is lost here: page two never acknowledged.

    assert await _pass(client, seller_id, phone) == ids[2:]

    # And a page the phone stored only part of: acknowledged without its
    # cursor, so what it could not store comes back.
    more = [(await _direct(client, buyer_id, "buyer", listing_id, f"More {i}"))["id"]
            for i in range(3)]
    page = await _sync_page(client, seller_id, phone)
    assert [m["id"] for m in page["messages"]] == more
    await _ack(client, seller_id, more[:1], phone)
    assert await _pass(client, seller_id, phone) == more[1:]
    assert await _pass(client, seller_id, phone) == []


@pytest.mark.asyncio
async def test_order_updates_cut_off_half_way_resume(client):
    seller_id, seller_token, store_id, listing_id = await _shop(client)
    _, buyer_token = await _account(client, seller=False)
    phone = _device()
    await _event_pass(client, seller_token, phone)
    orders = [await _order(client, buyer_token, store_id, listing_id) for _ in range(3)]

    first = await _events(client, seller_token, phone, limit=2)
    assert [e["order_id"] for e in first["events"]] == orders[:2] and first["has_more"]
    await _ack_events(client, seller_token, phone, [e["id"] for e in first["events"]],
                      cursor=first["page_cursor"])
    # Cut off before the next page.
    rest = await _event_pass(client, seller_token, phone)
    assert [e["order_id"] for e in rest] == orders[2:]


# ── 5: two devices on one account ───────────────────────────────────────────

@pytest.mark.asyncio
async def test_two_phones_on_one_account_each_recover_what_they_missed(client):
    listing_id, seller_id, buyer_id = await _people()
    first, second = _device(), _device()
    await _pass(client, seller_id, first)
    await _pass(client, seller_id, second)
    ids = [(await _direct(client, buyer_id, "buyer", listing_id, f"Both {i}"))["id"]
           for i in range(3)]

    # The first phone back online takes them: delivered, the sender's tick.
    assert await _pass(client, seller_id, first) == ids
    assert set((await _statuses(ids)).values()) == {"DELIVERED"}
    # The second, back later, is still handed every one of them.
    assert await _pass(client, seller_id, second) == ids
    assert await _pass(client, seller_id, second) == []
    assert await _pass(client, seller_id, first) == []
    assert len(await _states(seller_id)) == 2
    # An app from before device ids sees the account's record, as it did.
    legacy = await _sync_page(client, seller_id)
    assert legacy["messages"] == [] and legacy["device_sync"] is False


@pytest.mark.asyncio
async def test_an_enquiry_from_the_web_store_reaches_each_of_the_owners_phones(client):
    seller_id, _, store_id, _ = await _shop(client)
    _, buyer_token = await _account(client, seller=False)
    first, second = _device(), _device()
    await _pass(client, seller_id, first)
    await _pass(client, seller_id, second)

    r = await client.post(f"/stores/{store_id}/enquiries", headers=_bearer(buyer_token),
                          json={"content": "Do you deliver to Thika?"})
    assert r.status_code == 201, r.text
    enquiry = r.json()["message"]["id"]

    page = await _sync_page(client, seller_id, first)
    synced = {m["id"]: m for m in page["messages"]}
    assert synced[enquiry]["thread_type"] == "store"
    assert synced[enquiry]["store_id"] == store_id
    await _ack(client, seller_id, list(synced), first, cursor=page["page_cursor"])
    assert enquiry in await _pass(client, seller_id, second)
    assert await _pass(client, seller_id, first) == []


@pytest.mark.asyncio
async def test_two_phones_on_one_account_each_get_the_order_update(client):
    seller_id, seller_token, store_id, listing_id = await _shop(client)
    _, buyer_token = await _account(client, seller=False)
    first, second = _device(), _device()
    await _event_pass(client, seller_token, first)
    await _event_pass(client, seller_token, second)
    order_id = await _order(client, buyer_token, store_id, listing_id)

    a = await _event_pass(client, seller_token, first)
    b = await _event_pass(client, seller_token, second)
    assert [e["order_id"] for e in a] == [order_id]
    assert [e["id"] for e in b] == [e["id"] for e in a]


# ── 6: a shared phone changing accounts ─────────────────────────────────────

@pytest.mark.asyncio
async def test_switching_accounts_on_a_phone_never_hands_over_the_other_accounts_records(client):
    listing_id, seller_id, buyer_id = await _people()
    _, other_id, other_buyer = await _people()
    phone = _device()  # one install, two people signing in on it in turn
    await _pass(client, seller_id, phone)
    await _pass(client, other_id, phone)
    mine = (await _direct(client, buyer_id, "buyer", listing_id, "For the seller"))["id"]

    # The seller signs out; the other account signs in on the same phone.
    seen = await _pass(client, other_id, phone)
    assert mine not in seen
    # Acknowledging someone else's message by id does nothing to it.
    ack = await _ack(client, other_id, [mine], phone)
    assert ack["delivered"] == [] and ack["unknown"] == [mine]
    assert (await _statuses([mine]))[mine] == "SAVED"
    # Two separate places, one per account.
    assert {s.user_id for s in await _states(seller_id)} == {seller_id}
    assert len(await _states(other_id)) == 1
    # Back to the seller: theirs is waiting for them, untouched.
    assert await _pass(client, seller_id, phone) == [mine]


@pytest.mark.asyncio
async def test_order_updates_stay_with_their_account_on_a_shared_phone(client):
    seller_id, seller_token, store_id, listing_id = await _shop(client)
    other_id, other_token = await _account(client, seller=False)
    _, buyer_token = await _account(client, seller=False)
    phone = _device()
    await _event_pass(client, seller_token, phone)
    await _event_pass(client, other_token, phone)
    order_id = await _order(client, buyer_token, store_id, listing_id)
    note = (await _notes(order_id))[0]

    assert await _event_pass(client, other_token, phone) == []
    refused = await _ack_events(client, other_token, phone, [note.id])
    assert refused["acknowledged"] == [] and refused["unknown"] == [note.id]
    assert [e["id"] for e in await _event_pass(client, seller_token, phone)] == [note.id]


# ── 7: the existing notifications are left as they were ─────────────────────

@pytest.mark.asyncio
async def test_a_sync_never_reads_announces_or_sends_anything(client, fcm):
    listing_id, seller_id, buyer_id = await _people()
    phone = _device()
    await _pass(client, seller_id, phone)
    ids = [(await _direct(client, buyer_id, "buyer", listing_id, f"Quiet {i}"))["id"]
           for i in range(2)]
    await message_push.drain()
    async with AsyncSessionLocal() as db:
        outbox_before = (await db.execute(select(func.count()).select_from(NotificationDelivery))
                         ).scalar_one()
    sent_before = len(fcm.sent)

    assert await _pass(client, seller_id, phone) == ids
    await message_push.drain()

    statuses = await _statuses(ids)
    assert set(statuses.values()) == {"DELIVERED"}, "received is not read"
    async with AsyncSessionLocal() as db:
        read_at, delivered_at = (await db.execute(
            select(ThreadReadState.last_read_at, ThreadReadState.last_delivered_at).where(
                ThreadReadState.listing_id == listing_id, ThreadReadState.buyer_id == buyer_id,
                ThreadReadState.role == "seller"))).one()
        first_sent = (await db.execute(select(func.min(NegotiationMessage.created_at)).where(
            NegotiationMessage.id.in_(ids)))).scalar_one()
        outbox_after = (await db.execute(select(func.count()).select_from(NotificationDelivery))
                        ).scalar_one()
    # The sender's tick is "Delivered"; the read watermark has not moved
    # onto a single one of them (the row starts at the epoch: nothing read).
    assert delivered_at is not None and delivered_at >= first_sent
    assert read_at is None or read_at < first_sent
    assert len(fcm.sent) == sent_before, "no push is sent again"
    assert outbox_after == outbox_before, "no text or browser notification is planned"


@pytest.mark.asyncio
async def test_syncing_an_order_update_leaves_it_unread_and_unsent(client, fcm):
    seller_id, seller_token, store_id, listing_id = await _shop(client)
    _, buyer_token = await _account(client, seller=False)
    phone = _device()
    await _event_pass(client, seller_token, phone)
    order_id = await _order(client, buyer_token, store_id, listing_id)
    await asyncio.sleep(0.05)
    before = [(n.read_at, n.push_state, n.push_attempts) for n in await _notes(order_id)]
    sent_before = len(fcm.sent)

    assert len(await _event_pass(client, seller_token, phone)) == 1

    assert [(n.read_at, n.push_state, n.push_attempts) for n in await _notes(order_id)] == before
    assert before[0][0] is None
    assert len(fcm.sent) == sent_before
    feed = await client.get("/orders/notifications", headers=_bearer(seller_token))
    assert feed.json()["unread"] >= 1


# ── Around them ──────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_a_message_that_committed_after_a_later_one_still_reaches_the_device(client):
    listing_id, seller_id, buyer_id = await _people()
    phone, other = _device(), _device()
    await _pass(client, seller_id, phone)
    later = (await _direct(client, buyer_id, "buyer", listing_id, "The later one"))["id"]
    assert await _pass(client, seller_id, phone) == [later]

    # A message stamped 30 seconds before the one the phone already has -
    # its transaction committed after - and taken by the account's other
    # phone first, so the account-wide record no longer hands it out.
    late_at = datetime.utcnow() - timedelta(seconds=30)
    async with AsyncSessionLocal() as db:
        m = NegotiationMessage(listing_id=listing_id, buyer_id=buyer_id, sender_id=buyer_id,
                               role="buyer", content="The earlier one", created_at=late_at)
        db.add(m)
        await db.commit()
        late = m.id
    await _ack(client, seller_id, [late], other)
    assert (await _statuses([late]))[late] == "DELIVERED"

    assert await _pass(client, seller_id, phone) == [late]
    assert await _pass(client, seller_id, phone) == []


@pytest.mark.asyncio
async def test_a_weeks_old_undelivered_message_does_not_reopen_a_new_devices_history(client):
    listing_id, seller_id, buyer_id = await _people()
    weeks_ago = datetime.utcnow() - timedelta(days=21)
    async with AsyncSessionLocal() as db:
        never = NegotiationMessage(listing_id=listing_id, buyer_id=buyer_id, sender_id=buyer_id,
                                   role="buyer", content="Nobody's phone ever got this",
                                   created_at=weeks_ago)
        seen = NegotiationMessage(listing_id=listing_id, buyer_id=buyer_id, sender_id=buyer_id,
                                  role="buyer", content="Read on the old phone",
                                  created_at=weeks_ago + timedelta(minutes=1))
        db.add_all([never, seen])
        await db.commit()
        never_id, seen_id = never.id, seen.id
    await _ack(client, seller_id, [seen_id], _device())  # the old phone had this one

    # A new phone: the message no phone ever acknowledged is still handed
    # out - and acknowledging it, three weeks back, must not open the new
    # phone's window onto the account's history since.
    phone = _device()
    assert await _pass(client, seller_id, phone) == [never_id]
    assert await _pass(client, seller_id, phone) == []


@pytest.mark.asyncio
async def test_an_app_without_a_device_id_syncs_exactly_as_before(client):
    listing_id, seller_id, buyer_id = await _people()
    ids = [(await _direct(client, buyer_id, "buyer", listing_id, f"Old app {i}"))["id"]
           for i in range(2)]
    body = await _sync_page(client, seller_id)
    assert [m["id"] for m in body["messages"]] == ids
    assert body["device_sync"] is False
    assert {"messages", "has_more", "next_cursor", "server_time"} <= set(body)
    ack = await _ack(client, seller_id, ids)
    assert ack["delivered"] == ids and ack["device_cursor"] is None
    assert (await _sync_page(client, seller_id))["messages"] == []
    assert await _states(seller_id) == []


@pytest.mark.asyncio
async def test_a_database_without_device_states_still_syncs_per_account(client, monkeypatch):
    listing_id, seller_id, buyer_id = await _people()
    msg = (await _direct(client, buyer_id, "buyer", listing_id, "Before the release step"))["id"]

    async def missing(*args, **kwargs):
        raise OperationalError("SELECT ...", {}, Exception("no such table: device_sync_states"))

    monkeypatch.setattr(device_sync, "_select", missing)
    body = await _sync_page(client, seller_id, _device())
    assert [m["id"] for m in body["messages"]] == [msg]
    assert body["device_sync"] is False
    ack = await _ack(client, seller_id, [msg], _device(), cursor=body["page_cursor"])
    assert ack["delivered"] == [msg] and ack["device_cursor"] is None
    _, token = await _account(client, seller=False)
    r = await client.get("/notifications/sync", params={"device_id": _device()},
                         headers=_bearer(token))
    assert r.status_code == 503
    assert r.headers["X-Error-Code"] == "SYNC_NOT_READY"


@pytest.mark.asyncio
async def test_malformed_device_ids_and_cursors_are_refused_before_anything_is_recorded(client):
    listing_id, seller_id, buyer_id = await _people()
    msg = (await _direct(client, buyer_id, "buyer", listing_id, "Careful"))["id"]
    r = await client.get("/negotiate/sync", params={"device_id": "not ok!"}, headers=_auth(seller_id))
    assert r.status_code == 400
    r = await client.post("/negotiate/sync/ack", headers=_auth(seller_id),
                          json={"message_ids": [msg], "device_id": _device(), "cursor": "nonsense"})
    assert r.status_code == 400
    assert (await _statuses([msg]))[msg] == "SAVED", "refused whole, not half recorded"
    _, token = await _account(client, seller=False)
    assert (await client.get("/notifications/sync", params={"device_id": "short"},
                             headers=_bearer(token))).status_code == 422
    assert (await client.get("/notifications/sync", params={"device_id": "bad id with spaces"},
                             headers=_bearer(token))).status_code == 400
    assert (await client.get("/notifications/sync",
                             params={"device_id": _device(), "after": "nonsense"},
                             headers=_bearer(token))).status_code == 400
    assert (await client.get("/notifications/sync", params={"device_id": _device()})
            ).status_code == 401


@pytest.mark.asyncio
async def test_a_cursor_from_the_future_cannot_make_a_device_skip_what_comes_next(client):
    listing_id, seller_id, buyer_id = await _people()
    phone = _device()
    await _pass(client, seller_id, phone)
    future = device_sync.make_cursor(datetime.utcnow() + timedelta(days=30), "zzz")
    await _ack(client, seller_id, [], phone, cursor=future)
    async with AsyncSessionLocal() as db:
        await db.execute(update(MessageDelivery).values(status="DELIVERED")
                         .where(MessageDelivery.recipient_id == seller_id))
        await db.commit()
    msg = (await _direct(client, buyer_id, "buyer", listing_id, "After the odd cursor"))["id"]
    # Even taken by another phone first, it reaches this one.
    await _ack(client, seller_id, [msg], _device())
    assert await _pass(client, seller_id, phone) == [msg]


@pytest.mark.asyncio
async def test_an_account_keeps_a_bounded_number_of_devices_and_forgets_old_ones(client):
    _, seller_id, _ = await _people()
    phones = [_device() for _ in range(device_sync.MAX_DEVICES_PER_USER + 2)]
    for p in phones:
        await _sync_page(client, seller_id, p)
        await asyncio.sleep(0.002)
    kept = {s.device_id for s in await _states(seller_id)}
    assert len(kept) == device_sync.MAX_DEVICES_PER_USER
    assert phones[-1] in kept and phones[0] not in kept

    async with AsyncSessionLocal() as db:
        await db.execute(update(DeviceSyncState).where(DeviceSyncState.user_id == seller_id)
                         .values(last_seen_at=datetime.utcnow()
                                 - timedelta(days=device_sync.RETENTION_DAYS + 1)))
        await db.commit()
    assert await device_sync.prune() >= device_sync.MAX_DEVICES_PER_USER
    assert await _states(seller_id) == []
