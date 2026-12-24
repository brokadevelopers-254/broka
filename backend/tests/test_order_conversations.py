"""An order's conversation is the buyer's store conversation (negotiate's
store threads), not a second chat system: "Message the buyer" and "Message
the store" open that thread, and the thread shows each of the buyer's orders
with the store step by step (GET /orders/timeline).

Checked through the API:
  - the store can write to a buyer who ordered from it before the buyer
    wrote anything - an order is the buyer speaking to the shop - and the
    buyer (a guest) reads it in the same thread and is told about it;
  - a store still cannot open a thread to someone who neither wrote nor
    ordered;
  - the timeline names acceptance, changes, dispatch and completion in each
    side's own words, for the order's two people only, and each buyer sees
    only their own orders' steps.
"""
import itertools
import uuid

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

import api.database as db_module
from api.core import conversation_reminders
from api.database import init_db, reset_engine
from api.models.notification import ConversationReminder
from main import app
from tests.legal_payload import legal_payload


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_order_conversations.db"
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


_phones = itertools.count(1)


def _auth(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


async def _store(client) -> dict:
    phone = f"0712{next(_phones):06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": "Wanjiru Seller",
        "password": "SellerPass123!", "lat": -1.286, "lng": 36.817, "account_type": "buyer_seller",
        "seller_tier": "long_term", "business_name": "Clanix", "business_category": "Electronics",
        "business_location": "Nairobi", "legal_acceptance": legal_payload()})
    assert reg.status_code == 201, reg.text
    token = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": f"Conversation Store {phone[-4:]}"}, headers=_auth(token))
    listing = await client.post("/listings/", json={
        "name": "Samsung A15", "category": "electronics", "price": 12500, "lat": -1.286, "lng": 36.817,
        "description": "Brand new in the box, with charger and a one year warranty.", "quantity": 9,
        "store_id": store.json()["id"]}, headers=_auth(token))
    return {"id": reg.json()["user_id"], "token": token, "store_id": store.json()["id"],
            "listing_id": listing.json()["id"]}


async def _guest(client, name="Amina Wanjiku") -> dict:
    phone = f"0733{next(_phones):06d}"
    req = await client.post("/auth/otp/sign-in/request", json={"phone": phone})
    verify = await client.post("/auth/otp/sign-in/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/otp/sign-in/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "legal_acceptance": legal_payload()})
    assert reg.status_code == 201, reg.text
    return {"id": reg.json()["user_id"], "token": reg.json()["access_token"]}


async def _order(client, buyer, store, quantity=1) -> dict:
    resp = await client.post("/orders", json={
        "store_id": store["store_id"], "items": [{"listing_id": store["listing_id"], "quantity": quantity}],
        "fulfilment": "delivery", "delivery_address": "Kilimani, opposite Yaya Centre"},
        headers={**_auth(buyer["token"]), "X-Idempotency-Key": uuid.uuid4().hex})
    assert resp.status_code == 201, resp.text
    return resp.json()


async def _act(client, person, order_id, action, body=None) -> dict:
    resp = await client.post(f"/orders/{order_id}/{action}", json=body or {}, headers=_auth(person["token"]))
    assert resp.status_code == 200, (action, resp.text)
    return resp.json()


async def _store_writes(client, store, buyer_id, content):
    return await client.post("/negotiate/direct-message", json={
        "sender_role": "seller", "sender_id": store["id"], "store_id": store["store_id"],
        "buyer_id": buyer_id, "content": content}, headers=_auth(store["token"]))


class TestMessagingFromTheOrder:
    async def test_the_store_can_message_a_buyer_who_ordered_before_they_wrote(self, client):
        store = await _store(client)
        guest = await _guest(client)
        await _order(client, guest, store)
        sent = await _store_writes(client, store, guest["id"], "Hi Amina, which colour would you like?")
        assert sent.status_code == 200, sent.text
        thread = await client.get(f"/negotiate/store/{store['store_id']}/history", headers=_auth(guest["token"]))
        rows = thread.json()
        # The order's summary bubble (order_request) sits above the store's reply.
        assert [m["content"] for m in rows if m["msg_type"] != "order_request"] == [
            "Hi Amina, which colour would you like?"]
        summaries = [m for m in rows if m["msg_type"] == "order_request"]
        assert len(summaries) == 1 and summaries[0]["store_order_id"]
        # The buyer is told: the unanswered-message timer is theirs now.
        key = conversation_reminders.conversation_key(None, store["store_id"], guest["id"])
        async with db_module.AsyncSessionLocal() as db:
            reminders = (await db.execute(select(ConversationReminder).where(
                ConversationReminder.conversation_key == key))).scalars().all()
        open_reminders = [r for r in reminders if r.open_key is not None]
        assert [(r.recipient_role, r.recipient_id, r.status) for r in open_reminders] == [
            ("buyer", guest["id"], "waiting")]
        # And answers in the same thread, from the website.
        answered = await client.post(f"/stores/{store['store_id']}/enquiries",
                                     json={"content": "Black please", "client_msg_id": uuid.uuid4().hex[:16]},
                                     headers=_auth(guest["token"]))
        assert answered.status_code == 201, answered.text
        seller_view = await client.get(f"/negotiate/store/{store['store_id']}/history?buyer_id={guest['id']}",
                                       headers=_auth(store["token"]))
        assert [m["content"] for m in seller_view.json() if m["msg_type"] != "order_request"] == [
            "Hi Amina, which colour would you like?", "Black please"]

    async def test_a_store_cannot_open_a_thread_to_someone_who_neither_wrote_nor_ordered(self, client):
        store = await _store(client)
        stranger = await _guest(client, name="Not A Customer")
        refused = await _store_writes(client, store, stranger["id"], "Special offer just for you!")
        assert refused.status_code == 403
        # An order with another store is no relationship with this one.
        other = await _store(client)
        await _order(client, stranger, other)
        assert (await _store_writes(client, store, stranger["id"], "Hello?")).status_code == 403


class TestTheOrderInsideTheConversation:
    async def test_each_step_is_shown_in_each_sides_words(self, client):
        store = await _store(client)
        guest = await _guest(client)
        first = await _order(client, guest, store)
        accepted = await _act(client, store, first["id"], "accept")
        await _act(client, guest, first["id"], "confirm", {"revision": accepted["revision"]})
        await _act(client, store, first["id"], "dispatch", {"dispatch_note": "Rider Otieno, 0700111222"})
        await _act(client, store, first["id"], "delivered")
        await _act(client, guest, first["id"], "received")
        second = await _order(client, guest, store, quantity=2)
        await _act(client, store, second["id"], "propose", {
            "items": [{"item_id": second["items"][0]["id"], "quantity": 1}]})

        mine = await client.get(f"/orders/timeline?store_id={store['store_id']}", headers=_auth(guest["token"]))
        assert mine.status_code == 200, mine.text
        steps = [(i["reference"], i["label"]) for i in mine.json()["items"]]
        assert steps == [
            (first["reference"], "You sent an order request"),
            (first["reference"], "The store accepted your order"),
            (first["reference"], "You confirmed the order"),
            (first["reference"], "On the way"),
            (first["reference"], "The store reports it delivered"),
            (first["reference"], "You confirmed you received it"),
            (second["reference"], "You sent an order request"),
            (second["reference"], "The store proposed changes"),
        ]
        # Labels, references and times: nothing anyone typed.
        assert "Otieno" not in mine.text and "0700111222" not in mine.text and "Kilimani" not in mine.text
        assert {o["reference"]: o["status"] for o in mine.json()["orders"]} == {
            first["reference"]: "completed", second["reference"]: "seller_proposed_changes"}

        theirs = await client.get(f"/orders/timeline?store_id={store['store_id']}&buyer_id={guest['id']}",
                                  headers=_auth(store["token"]))
        assert [i["label"] for i in theirs.json()["items"]][:2] == ["New order request", "You accepted the order"]
        assert theirs.json()["items"][-1]["label"] == "You proposed changes"

    async def test_only_the_orders_two_people_see_its_steps_and_each_buyer_only_their_own(self, client):
        store = await _store(client)
        amina, brian = await _guest(client), await _guest(client, name="Brian Otieno")
        a = await _order(client, amina, store)
        b = await _order(client, brian, store)
        amina_view = (await client.get(f"/orders/timeline?store_id={store['store_id']}",
                                       headers=_auth(amina["token"]))).json()
        assert {i["reference"] for i in amina_view["items"]} == {a["reference"]}
        brian_view = (await client.get(f"/orders/timeline?store_id={store['store_id']}",
                                       headers=_auth(brian["token"]))).json()
        assert {i["reference"] for i in brian_view["items"]} == {b["reference"]}
        # Naming someone else's id is not a way into their orders.
        peek = await client.get(f"/orders/timeline?store_id={store['store_id']}&buyer_id={amina['id']}",
                                headers=_auth(brian["token"]))
        assert peek.status_code == 404
        other_store = await _store(client)
        outsider = await client.get(f"/orders/timeline?store_id={store['store_id']}&buyer_id={amina['id']}",
                                    headers=_auth(other_store["token"]))
        assert outsider.status_code == 404
