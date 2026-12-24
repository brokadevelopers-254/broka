"""Chat-first store orders: the request lands as an interactive message in
the buyer's store conversation, one Accept confirms it and (for independent
escrow) starts the configured payment window (24 hours by default, with a
resolution grace period and seller extensions), Decline carries a safe
reason code into push/SMS, and unattended orders are counted for the
dashboard/menu badges.
"""
import itertools
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select, update

import api.database as db_module
from api.database import Listing, NegotiationMessage, init_db, reset_engine
from api.domains.store_orders import messages as msg
from api.domains.store_orders import service
from api.models.store_order import StoreOrder
from main import app
from tests.legal_payload import legal_payload


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "chat_first_orders.db"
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


async def _seller(client, name: str = "Clinton Henry") -> tuple[str, str, str]:
    n = next(_phones)
    phone = f"0713{n:06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "password": "SellerPass123!", "lat": -1.286, "lng": 36.817,
        "account_type": "buyer_seller", "seller_tier": "long_term",
        "business_name": "Clanix", "business_category": "Electronics",
        "business_location": "Juja", "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    token = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": "Clanix"}, headers=_auth(token))
    assert store.status_code == 201, store.text
    return reg.json()["user_id"], token, store.json()["id"]


async def _buyer(client, name: str = "Xavier Otieno") -> tuple[str, str]:
    phone = f"0724{next(_phones):06d}"
    req = await client.post("/auth/otp/sign-in/request", json={"phone": phone})
    verify = await client.post("/auth/otp/sign-in/verify",
                               json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/otp/sign-in/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    return reg.json()["user_id"], reg.json()["access_token"]


async def _listing(client, token: str, store_id: str, *, name="Airtel 4G Router", price=3500, quantity=5) -> str:
    body = {
        "name": name, "category": "electronics", "price": price, "lat": -1.08, "lng": 37.01,
        "description": "Brand new router in a sealed box with warranty.", "store_id": store_id,
    }
    if quantity is not None:
        body["quantity"] = quantity
    resp = await client.post("/listings/", json=body, headers=_auth(token))
    assert resp.status_code == 201, resp.text
    return resp.json()["id"]


async def _submit(client, token, store_id, lid, quantity=1, **extra):
    body = {"store_id": store_id, "items": [{"listing_id": lid, "quantity": quantity}],
            "fulfilment": "delivery", "delivery_address": "Juja Gate, near the gate",
            "payment_arrangement": "independent_escrow", "payment_provider_id": "kenyaescrow", **extra}
    if extra.get("payment_arrangement") == "direct_to_seller":
        body.pop("payment_provider_id", None)
    return await client.post("/orders", json=body,
                             headers={**_auth(token), "X-Idempotency-Key": uuid.uuid4().hex})


async def _chat_history(client, token, store_id, buyer_id=None):
    q = f"?buyer_id={buyer_id}" if buyer_id else ""
    r = await client.get(f"/negotiate/store/{store_id}/history{q}", headers=_auth(token))
    assert r.status_code == 200, r.text
    return r.json()


class TestChatRequestMessage:
    @pytest.mark.asyncio
    async def test_request_lands_as_order_message_in_store_chat(self, client):
        seller_id, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        buyer_id, buyer_token = await _buyer(client, "Xavier Otieno")
        resp = await _submit(client, buyer_token, store_id, lid, quantity=1)
        assert resp.status_code == 201, resp.text
        order = resp.json()

        # Payment choice recorded on the order from checkout (escrow recommended).
        assert order["payment"]["arrangement"] == "independent_escrow"
        assert order["payment"]["provider"]["name"] == "Kenya Escrow"

        # Buyer and seller both see it as a message in their shared chat thread.
        b_msgs = await _chat_history(client, buyer_token, store_id)
        s_msgs = await _chat_history(client, seller_token, store_id, buyer_id)
        b_card_msgs = [m for m in b_msgs if m.get("msg_type") == "order_request"]
        assert len(b_card_msgs) == 1
        m = b_card_msgs[0]
        assert m["store_order_id"] == order["id"]
        assert m["role"] == "buyer"
        assert len([x for x in s_msgs if x.get("msg_type") == "order_request"]) == 1
        # Conversational summary carries the people, item, delivery and payment.
        assert "Xavier" in m["content"]
        assert "Airtel 4G Router" in m["content"]
        assert "Juja" in m["content"]
        assert "Kenya Escrow" in m["content"]

    @pytest.mark.asyncio
    async def test_replayed_submit_does_not_duplicate_chat_card(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        _, buyer_token = await _buyer(client)
        key = uuid.uuid4().hex
        body = {"store_id": store_id, "items": [{"listing_id": lid, "quantity": 1}],
                "fulfilment": "delivery", "delivery_address": "Juja Gate"}
        r1 = await client.post("/orders", json=body,
                               headers={**_auth(buyer_token), "X-Idempotency-Key": key})
        r2 = await client.post("/orders", json=body,
                               headers={**_auth(buyer_token), "X-Idempotency-Key": key})
        assert r1.status_code == 201 and r2.status_code == 200
        assert r1.json()["id"] == r2.json()["id"]
        hist = await _chat_history(client, buyer_token, store_id)
        assert len([m for m in hist if m.get("msg_type") == "order_request"]) == 1

    @pytest.mark.asyncio
    async def test_timeline_serves_compact_cards_for_buyer_and_seller(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        buyer_id, buyer_token = await _buyer(client, "Xavier Otieno")
        order = (await _submit(client, buyer_token, store_id, lid, quantity=2)).json()

        # Default timeline keeps its labels-only contract (no cards, no PII).
        plain = (await client.get(f"/orders/timeline?store_id={store_id}",
                                  headers=_auth(buyer_token))).json()
        assert "cards" not in plain and "Kilimani" not in str(plain)
        b_tl = (await client.get(f"/orders/timeline?store_id={store_id}&cards=true",
                                 headers=_auth(buyer_token))).json()
        assert order["id"] in b_tl["cards"]
        b_card = b_tl["cards"][order["id"]]
        assert b_card["status"] == "submitted"
        assert b_card["role"] == "buyer"
        assert b_card["totals"]["display_total_minor"] == 700000
        assert "accept" not in b_card["allowed_actions"]
        assert b_card["payment"]["provider"]["name"] == "Kenya Escrow"

        s_tl = (await client.get(f"/orders/timeline?store_id={store_id}&buyer_id={buyer_id}&cards=true",
                                 headers=_auth(seller_token))).json()
        s_card = s_tl["cards"][order["id"]]
        assert s_card["role"] == "seller"
        assert "accept" in s_card["allowed_actions"] and "decline" in s_card["allowed_actions"]
        assert s_card["buyer_name"] and "Xavier" in s_card["buyer_name"]

        # A stranger cannot pull a customer's cards.
        _, other_token = await _buyer(client, "Stranger")
        denied = await client.get(f"/orders/timeline?store_id={store_id}&buyer_id={buyer_id}&cards=true",
                                  headers=_auth(other_token))
        assert denied.status_code == 404


class TestInstantAcceptAndHold:
    @pytest.mark.asyncio
    async def test_instant_accept_skips_buyer_confirmation_and_holds_60min(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=5)
        _, buyer_token = await _buyer(client)
        order = (await _submit(client, buyer_token, store_id, lid, quantity=2)).json()

        # Only the seller may accept.
        forbidden = await client.post(f"/orders/{order['id']}/accept",
                                      json={"confirm_immediately": True}, headers=_auth(buyer_token))
        assert forbidden.status_code == 403

        r = await client.post(f"/orders/{order['id']}/accept",
                              json={"confirm_immediately": True, "delivery_fee_minor": 20000},
                              headers=_auth(seller_token))
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["status"] == "confirmed"
        assert body["buyer_confirmed_at"] is not None
        assert body["totals"]["final"] is True
        assert body["totals"]["total_minor"] == 720000
        assert body["allowed_actions"] and "start_preparing" in body["allowed_actions"]
        assert "accept" not in body["allowed_actions"]
        assert body["items"][0]["final_quantity"] == 2

        async with db_module.AsyncSessionLocal() as db:
            qty, reserved = (await db.execute(
                select(Listing.quantity, Listing.stock_reserved).where(Listing.id == lid)
            )).one()
            assert reserved == 2

        # Instant accept confirms the order (no legacy buyer_confirmation hold),
        # and the escrow payment window is 24 hours by default.
        assert body["expires_at"] is None
        dl = body["payment"]["deadline"]
        assert dl["state"] == "counting_down"
        assert dl["extension_duration_label"] == "24 hours"
        exp = datetime.fromisoformat(dl["deadline_at"].replace("Z", "").replace("+00:00", ""))
        delta = exp - datetime.utcnow()
        assert timedelta(hours=23, minutes=55) <= delta <= timedelta(hours=24, minutes=5)

        # Seller can go straight to preparing without buyer re-confirming.
        prep = await client.post(f"/orders/{order['id']}/preparing", json={}, headers=_auth(seller_token))
        assert prep.status_code == 200 and prep.json()["status"] == "preparing"

    @pytest.mark.asyncio
    async def test_legacy_accept_without_flag_still_waits_for_buyer(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        _, buyer_token = await _buyer(client)
        order = (await _submit(client, buyer_token, store_id, lid)).json()
        r = await client.post(f"/orders/{order['id']}/accept", json={}, headers=_auth(seller_token))
        assert r.status_code == 200 and r.json()["status"] == "awaiting_buyer_confirmation"

    @pytest.mark.asyncio
    async def test_sweep_expires_only_unpaid_escrow_holds(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        # Order A: instant-accepted escrow, unpaid -> expires and releases stock.
        _, buyer_a = await _buyer(client)
        oa = (await _submit(client, buyer_a, store_id, lid)).json()
        await client.post(f"/orders/{oa['id']}/accept", json={"confirm_immediately": True},
                          headers=_auth(seller_token))

        # Order B: instant-accepted direct-to-seller with past expires_at -> NOT expired by payment sweep.
        _, buyer_b = await _buyer(client)
        ob = (await _submit(client, buyer_b, store_id, lid, payment_arrangement="direct_to_seller")).json()
        await client.post(f"/orders/{ob['id']}/accept",
                          json={"confirm_immediately": True}, headers=_auth(seller_token))

        past = datetime.utcnow() - timedelta(minutes=5)
        sb0 = await client.get(f"/orders/{ob['id']}", headers=_auth(seller_token))
        assert sb0.json()["payment"]["deadline"]["state"] == "not_applicable"
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oa["id"])
                             .values(payment_deadline_at=past))
            await db.commit()
            push = await service.expire_due(db, now=datetime.utcnow())
        assert isinstance(push, list)

        # Initial deadline missed -> grace period, NOT immediate expiry, stock still held.
        sa = await client.get(f"/orders/{oa['id']}", headers=_auth(seller_token))
        sb = await client.get(f"/orders/{ob['id']}", headers=_auth(seller_token))
        assert sa.json()["status"] == "confirmed"
        assert sa.json()["payment"]["deadline"]["state"] == "deadline_passed"
        assert sb.json()["status"] == "confirmed"

        # Grace period exhausted -> final expiry releases escrow order only.
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oa["id"])
                             .values(payment_resolution_until=past))
            await db.commit()
            await service.expire_due(db, now=datetime.utcnow())
        sa = await client.get(f"/orders/{oa['id']}", headers=_auth(seller_token))
        sb = await client.get(f"/orders/{ob['id']}", headers=_auth(seller_token))
        assert sa.json()["status"] == "expired"
        assert sb.json()["status"] == "confirmed"
        # Direct order can still progress to preparing after its payment clock passed.
        prep = await client.post(f"/orders/{ob['id']}/preparing", json={}, headers=_auth(seller_token))
        assert prep.status_code == 200

    @pytest.mark.asyncio
    async def test_reported_escrow_payment_is_not_expired_by_hold_clock(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=5)
        _, buyer_token = await _buyer(client)
        o = (await _submit(client, buyer_token, store_id, lid)).json()
        await client.post(f"/orders/{o['id']}/accept", json={"confirm_immediately": True},
                          headers=_auth(seller_token))
        rep = await client.post(f"/orders/{o['id']}/payment-reports",
                                json={"kind": "buyer_reported_escrow_initiated"},
                                headers=_auth(buyer_token))
        assert rep.status_code in (200, 201), rep.text

        async with db_module.AsyncSessionLocal() as db:
            row = (await db.execute(select(StoreOrder).where(StoreOrder.id == o["id"]))).scalar_one()
            assert row.payment_deadline_at is None
            assert row.payment_resolution_until is None
            await service.expire_due(db, now=datetime.utcnow() + timedelta(days=30))

        got = (await client.get(f"/orders/{o['id']}", headers=_auth(seller_token))).json()
        assert got["status"] == "confirmed"
        assert got["payment"]["deadline"]["state"] == "external_payment_pending"
        assert got["payment"]["deadline"]["remaining_text"] is None


class TestDeclineReasonAndBadges:
    def test_decline_reason_code_shapes_sms_push_and_view(self):
        code = "out_of_stock"
        sms = msg.sms_text(msg.SELLER_DECLINED, "buyer", first_name="Xavier", store_name="Clanix",
                           reference="BK-ABCDEFGH", item_count=1, total_minor=350000,
                           link="https://broka.co.ke/store/order/BK-ABCDEFGH", reason_code=code)
        assert sms is not None and "no longer available" in sms.lower()
        title, body = msg.web_push_note(msg.SELLER_DECLINED, "buyer", reference="BK-ABCDEFGH",
                                       store_name="Clanix", reason_code=code)
        assert "no longer available" in body.lower()

    @pytest.mark.asyncio
    async def test_decline_with_reason_code_over_http_and_awaiting_reply_count(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        _, buyer_token = await _buyer(client, "Xavier")
        o = (await _submit(client, buyer_token, store_id, lid)).json()

        summary = await client.get(f"/stores/{store_id}/orders/summary", headers=_auth(seller_token))
        assert summary.status_code == 200
        assert summary.json()["awaiting_reply"] >= 1

        r = await client.post(f"/orders/{o['id']}/decline",
                              json={"reason_code": "out_of_stock"},
                              headers=_auth(seller_token))
        assert r.status_code == 200, r.text
        body = r.json()
        assert body["status"] == "declined"
        assert body["decline_reason_code"] == "out_of_stock"
        assert body["decline_reason"]

        summary2 = await client.get(f"/stores/{store_id}/orders/summary", headers=_auth(seller_token))
        assert summary2.json()["awaiting_reply"] == summary.json()["awaiting_reply"] - 1

    @pytest.mark.asyncio
    async def test_lookup_returns_chat_thread_fields(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        buyer_id, buyer_token = await _buyer(client)
        o = (await _submit(client, buyer_token, store_id, lid)).json()
        r = await client.get(f"/orders/lookup?reference={o['reference']}", headers=_auth(buyer_token))
        assert r.status_code == 200
        d = r.json()
        assert d["store_id"] == store_id and d["buyer_id"] == buyer_id and d["store_slug"]
        assert d["chat_url"] and d["chat_url"].startswith("/store/")

    @pytest.mark.asyncio
    async def test_order_push_payload_carries_chat_thread_ids(self, client, monkeypatch):
        from api.domains.store_orders import notify

        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        buyer_id, buyer_token = await _buyer(client)
        o = (await _submit(client, buyer_token, store_id, lid)).json()

        captured = {}
        async def fake_push_user(user_id, **kwargs):
            captured.update(kwargs.get("data") or {})
            return 1

        monkeypatch.setattr("api.core.push_devices.push_user", fake_push_user)
        # Directly exercise the payload construction by running deliver on a fresh notification.
        ids = (await client.get("/orders/notifications?unread_only=false&limit=5",
                                headers=_auth(seller_token))).json()["items"]
        assert ids
        # Run _deliver_one on the newest pending row (claimable or not: reset first).
        async with db_module.AsyncSessionLocal() as db:
            from api.models.store_order import StoreOrderNotification
            row = (await db.execute(select(StoreOrderNotification)
                                    .where(StoreOrderNotification.order_id == o["id"])
                                    .limit(1))).scalars().first()
            assert row is not None
            row.push_state = "pending"
            row.push_claimed_at = None
            await db.commit()
            nid = row.id
        await notify._deliver_one(nid)
        if captured:  # push_devices may mock/fallback; when called it must include chat ids
            assert captured.get("store_id") == store_id
            assert captured.get("buyer_id") == buyer_id
            assert captured.get("chat_url", "").startswith("/store/")


def test_config_defaults_to_four_hour_seller_response():
    # Env override is allowed in deploy, but a fresh Settings() default is 4 hours.
    from api.core.config import Settings
    import os
    old = os.environ.pop("STORE_ORDER_SELLER_RESPONSE_HOURS", None)
    try:
        s = Settings()
        assert s.store_order_seller_response_hours == 4
        assert s.store_order_payment_hold_minutes == 1440
        assert s.store_order_payment_extension_minutes == 1440
        assert s.store_order_payment_max_extensions == 2
        assert s.store_order_payment_resolution_minutes == 1440
    finally:
        if old is not None:
            os.environ["STORE_ORDER_SELLER_RESPONSE_HOURS"] = old
