"""Flexible payment-deadline lifecycle + review fixes for PR #87.

Covers (and runs on both SQLite and PostgreSQL 16 via `-p tests.postgres_plugin`):

 1. Escrow orders get a 24h deadline on instant accept and legacy confirm.
 2. All four backend config overrides change the deadlines/durations used.
 3. Direct payment never gets an escrow timer.
 4. Escrow chosen AFTER accept starts the timer; switching to direct clears
    it (and is audited); re-picking escrow/provider never resets a live timer.
 5. Missed initial deadline -> resolution grace period, stock still reserved.
 6. Both buyer and seller are notified on deadline-passed and on extension.
 7-9. Seller extension updates deadline/count, writes an audited event with
      actor_id and previous/new deadlines, clears grace, notifies parties,
      respects max extensions (default 2 and configured), and can extend in grace.
10. Buyer can NEVER approve an extension (403), CAN request one (seller notified),
    and request is refused on direct payment / max reached.
11. Buyer reporting escrow initiation stops the timer and keeps stock; view
    labels it external-payment-pending and NEVER verified.
12. Expiry worker never cancels an initiated-report order; pending nudge SMS
    rows are cancelled.
13. Final expiry after resolution releases stock once (idempotent under repeat
    sweeps).
14. Manual cancellation releases stock once and clears clock fields.
15. Concurrent expiry vs extension, duplicate sweeps, and concurrent initiation
    reports leave the database internally consistent (separate sessions).
16. The `payment.deadline` view contract (states/labels/fields) is complete and
    deterministic in view, chat-cards and list summaries (shared by web/Flutter).
17. Legacy rows (new nullable columns NULL, count 0, legacy expires_at NULL or
    past) remain readable on detail, chat-cards and list endpoints, and legacy
    expires_at on CONFIRMED enters resolution rather than instant cancellation.

Plus mandatory review fixes:
 - Fix 1 backend: escrow orders must carry a listed provider with a valid
   official URL (missing/unknown/suspended/rejected refused; nothing created).
 - Fix 3: batched POST /orders/chat-cards replaces per-card GETs, enforces
   per-order party authorization, and uses constant queries as card count grows.
 - Fix 4: idempotency fingerprint binds arrangement and provider id, conflicts
   on mismatch, replays identical requests (also under concurrency), and direct
   payment ignores/normalizes stray provider ids.
"""
from __future__ import annotations

import asyncio
import itertools
import json
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import event, func, insert, select, update

import api.database as db_module
from api.core import notification_outbox as outbox
from api.core.config import Settings, settings, validate_startup
from api.database import Listing, NegotiationMessage, init_db, reset_engine
from api.domains.store_orders import lifecycle as lc
from api.domains.store_orders import messages as msg
from api.domains.store_orders import service
from api.models.notification import NotificationDelivery
from api.models.store_order import (
    StoreOrder,
    StoreOrderEvent,
    StoreOrderItem,
    StoreOrderNotification,
    StoreOrderPayment,
    StoreOrderPaymentReport,
)
from main import app
from tests.legal_payload import legal_payload


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "payment_deadlines.db"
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


_phones = itertools.count(10)


def _auth(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


def _naive(iso: str) -> datetime:
    return datetime.fromisoformat(iso.replace("Z", "").replace("+00:00", ""))


async def _seller(client, name: str = "Deadline Seller") -> tuple[str, str, str]:
    n = next(_phones)
    phone = f"0715{n:06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "password": "SellerPass123!", "lat": -1.286, "lng": 36.817,
        "account_type": "buyer_seller", "seller_tier": "long_term",
        "business_name": "Deadline Store", "business_category": "Electronics",
        "business_location": "Nairobi", "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    token = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": f"Deadline Store {n}"}, headers=_auth(token))
    assert store.status_code == 201, store.text
    return reg.json()["user_id"], token, store.json()["id"]


async def _buyer(client, name: str = "Deadline Buyer") -> tuple[str, str]:
    phone = f"0726{next(_phones):06d}"
    req = await client.post("/auth/otp/sign-in/request", json={"phone": phone})
    verify = await client.post("/auth/otp/sign-in/verify",
                               json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/otp/sign-in/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name,
        "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    return reg.json()["user_id"], reg.json()["access_token"]


async def _listing(client, token: str, store_id: str, *, quantity=10) -> str:
    body = {
        "name": "Router", "category": "electronics", "price": 3500, "lat": -1.08, "lng": 37.01,
        "description": "Brand new router in a sealed box with warranty.", "store_id": store_id,
    }
    if quantity is not None:
        body["quantity"] = quantity
    r = await client.post("/listings/", json=body, headers=_auth(token))
    assert r.status_code == 201, r.text
    return r.json()["id"]


async def _submit(client, token, store_id, lid, *, quantity=1, key=None, **extra):
    body = {"store_id": store_id, "items": [{"listing_id": lid, "quantity": quantity}],
            "fulfilment": "delivery", "delivery_address": "Juja Gate",
            "payment_arrangement": lc.INDEPENDENT_ESCROW, "payment_provider_id": "kenyaescrow"}
    body.update(extra)
    if body.get("payment_arrangement") == lc.DIRECT_TO_SELLER and "payment_provider_id" not in extra:
        body.pop("payment_provider_id", None)
    return await client.post("/orders", json=body, headers={
        **_auth(token), "X-Idempotency-Key": key or uuid.uuid4().hex})


async def _accepted(client, seller_token, buyer_token, store_id, lid, *, quantity=1, **extra):
    r = await _submit(client, buyer_token, store_id, lid, quantity=quantity, **extra)
    assert r.status_code == 201, r.text
    oid = r.json()["id"]
    a = await client.post(f"/orders/{oid}/accept", json={"confirm_immediately": True},
                          headers=_auth(seller_token))
    assert a.status_code == 200, a.text
    return a.json()


async def _stock(lid: str) -> tuple[int, int]:
    async with db_module.AsyncSessionLocal() as db:
        reserved = (await db.execute(
            select(Listing.stock_reserved).where(Listing.id == lid)
        )).scalar_one()
        items = (await db.execute(
            select(StoreOrderItem.reserved_quantity).where(StoreOrderItem.listing_id == lid)
        )).all()
    return int(reserved or 0), sum(int(q or 0) for (q,) in items)


async def _order_row(oid: str) -> StoreOrder:
    async with db_module.AsyncSessionLocal() as db:
        return (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()


# ── 1-2: default 24h window + configuration overrides ─────────────────────────


class TestWindowStartAndConfig:
    @pytest.mark.asyncio
    async def test_default_24h_deadline_on_instant_accept_and_legacy_confirm(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        _, buyer_token = await _buyer(client)

        a1 = await _accepted(client, seller_token, buyer_token, store_id, lid)
        assert a1["status"] == "confirmed"
        assert a1["expires_at"] is None
        dl = a1["payment"]["deadline"]
        assert dl["state"] == "counting_down"
        assert dl["initial_window_minutes"] == 1440
        assert dl["initial_window_label"] == "24 hours"
        assert dl["extension_duration_label"] == "24 hours"
        assert dl["max_extensions"] == 2
        assert dl["extension_count"] == 0
        assert dl["remaining_text"] and "left" in dl["remaining_text"]
        delta = _naive(dl["deadline_at"]) - datetime.utcnow()
        assert timedelta(hours=23, minutes=58) <= delta <= timedelta(hours=24, minutes=2)

        # Submit creates NO timer (only acceptance does).
        _, b2_token = await _buyer(client)
        sub = (await _submit(client, b2_token, store_id, lid)).json()
        assert sub["status"] == "submitted"
        assert sub["payment"]["deadline"]["state"] == "not_applicable"
        # Legacy accept (no confirm_immediately) -> buyer confirms -> 24h window starts.
        a_legacy = await client.post(f"/orders/{sub['id']}/accept", json={}, headers=_auth(seller_token))
        assert a_legacy.json()["status"] == "awaiting_buyer_confirmation"
        c = await client.post(f"/orders/{sub['id']}/confirm",
                              json={"revision": a_legacy.json()["revision"]},
                              headers=_auth(b2_token))
        assert c.status_code == 200, c.text
        d2 = c.json()["payment"]["deadline"]
        assert c.json()["status"] == "confirmed"
        assert d2["state"] == "counting_down"
        assert timedelta(hours=23, minutes=58) <= (_naive(d2["deadline_at"]) - datetime.utcnow()) <= timedelta(hours=24, minutes=2)

    @pytest.mark.asyncio
    async def test_config_overrides_all_four_settings_and_env_bounds(self, client, monkeypatch):
        import dataclasses
        import api.core.config as config_module

        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        patched = dataclasses.replace(
            service.settings,
            store_order_payment_hold_minutes=120,
            store_order_payment_extension_minutes=30,
            store_order_payment_max_extensions=1,
            store_order_payment_resolution_minutes=45,
        )
        monkeypatch.setattr(service, "settings", patched)
        buyer_token = (await _buyer(client))[1]
        body = await _accepted(client, seller_token, buyer_token, store_id, lid)
        dl = body["payment"]["deadline"]
        assert dl["initial_window_minutes"] == 120 and dl["initial_window_label"] == "2 hours"
        assert dl["extension_minutes"] == 30 and dl["extension_duration_label"] == "30 minutes"
        assert dl["resolution_minutes"] == 45 and dl["resolution_duration_label"] == "45 minutes"
        assert dl["max_extensions"] == 1
        assert timedelta(minutes=119) <= (_naive(dl["deadline_at"]) - datetime.utcnow()) <= timedelta(minutes=120)

        # Extension uses configured 30 min once; second is refused (max=1).
        ext = await client.post(f"/orders/{body['id']}/payment-extension", json={},
                                headers=_auth(seller_token))
        assert ext.status_code == 200, ext.text
        assert ext.json()["payment"]["deadline"]["extension_count"] == 1
        second = await client.post(f"/orders/{body['id']}/payment-extension", json={},
                                   headers=_auth(seller_token))
        assert second.status_code == 409
        assert second.json()["detail"]["code"] == "PAYMENT_EXTENSION_LIMIT"

        # Resolution window uses configured 45 min.
        oid = body["id"]
        past = datetime.utcnow() - timedelta(minutes=5)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid)
                             .values(payment_deadline_at=past))
            await db.commit()
            await service.expire_due(db, now=datetime.utcnow())
        row = await _order_row(oid)
        assert row.payment_resolution_until is not None
        assert abs((row.payment_resolution_until - (past + timedelta(minutes=45))).total_seconds()) < 2

        # Env var reading: overrides, clamping and typo fallback.
        monkeypatch.setenv("STORE_ORDER_PAYMENT_HOLD_MINUTES", "600")
        monkeypatch.setenv("STORE_ORDER_PAYMENT_EXTENSION_MINUTES", "45")
        monkeypatch.setenv("STORE_ORDER_PAYMENT_MAX_EXTENSIONS", "3")
        monkeypatch.setenv("STORE_ORDER_PAYMENT_RESOLUTION_MINUTES", "90")
        s = Settings()
        assert (s.store_order_payment_hold_minutes, s.store_order_payment_extension_minutes,
                s.store_order_payment_max_extensions, s.store_order_payment_resolution_minutes) == (600, 45, 3, 90)
        monkeypatch.setenv("STORE_ORDER_PAYMENT_HOLD_MINUTES", "0")
        monkeypatch.setenv("STORE_ORDER_PAYMENT_MAX_EXTENSIONS", "99")
        monkeypatch.setenv("STORE_ORDER_PAYMENT_RESOLUTION_MINUTES", "banana")
        s2 = Settings()
        assert s2.store_order_payment_hold_minutes == 1           # clamped to min 1
        assert s2.store_order_payment_max_extensions == 10       # clamped to max 10
        assert s2.store_order_payment_resolution_minutes == 1440  # typo -> default

        # Programmatic invalid value fails startup validation.
        monkeypatch.setattr(config_module, "settings", dataclasses.replace(
            settings, store_order_payment_hold_minutes=0))
        with pytest.raises(RuntimeError):
            validate_startup()


# ── 3-4: direct payment, choose-later, switching arrangements ─────────────────


class TestArrangementAndClock:
    @pytest.mark.asyncio
    async def test_direct_payment_gets_no_escrow_deadline_on_accept_or_switch(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        buyer_token = (await _buyer(client))[1]
        body = await _accepted(client, seller_token, buyer_token, store_id, lid,
                               payment_arrangement=lc.DIRECT_TO_SELLER)
        assert body["status"] == "confirmed"
        assert body["expires_at"] is None
        assert body["payment"]["deadline"]["state"] == "not_applicable"
        assert body["payment"]["deadline"]["remaining_text"] is None
        row = await _order_row(body["id"])
        assert row.payment_deadline_at is None and row.payment_resolution_until is None

        # Direct order stays clock-free under a far-future sweep.
        async with db_module.AsyncSessionLocal() as db:
            await service.expire_due(db, now=datetime.utcnow() + timedelta(days=365))
        assert (await client.get(f"/orders/{body['id']}", headers=_auth(seller_token))).json()["status"] == "confirmed"

    @pytest.mark.asyncio
    async def test_choose_escrow_after_accept_switch_direct_clears_and_no_timer_reset(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        _, buyer_token = await _buyer(client)
        # Submit with NO payment arrangement -> accept leaves clock not_started.
        r = await _submit(client, buyer_token, store_id, lid,
                          payment_arrangement=None, payment_provider_id=None)
        assert r.status_code == 201, r.text
        body = r.json()
        assert body["payment"]["arrangement"] is None
        oid = body["id"]
        a = (await client.post(f"/orders/{oid}/accept", json={"confirm_immediately": True},
                               headers=_auth(seller_token))).json()
        assert a["status"] == "confirmed"
        assert a["payment"]["deadline"]["state"] == "not_started"
        row = await _order_row(oid)
        assert row.payment_deadline_at is None

        # Select independent_escrow -> starts 24h clock.
        c1 = await client.post(f"/orders/{oid}/payment-arrangement",
                               json={"arrangement": lc.INDEPENDENT_ESCROW, "provider_id": "kenyaescrow"},
                               headers=_auth(buyer_token))
        assert c1.status_code == 200, c1.text
        dl1 = c1.json()["payment"]["deadline"]
        assert dl1["state"] == "counting_down"
        first_deadline = dl1["deadline_at"]
        assert first_deadline is not None

        # Switch escrow provider mid-clock: deadline is NOT reset.
        c2 = await client.post(f"/orders/{oid}/payment-arrangement",
                               json={"arrangement": lc.INDEPENDENT_ESCROW, "provider_id": "aminitrust"},
                               headers=_auth(buyer_token))
        assert c2.status_code == 200, c2.text
        assert c2.json()["payment"]["provider"]["id"] == "aminitrust"
        assert c2.json()["payment"]["deadline"]["deadline_at"] == first_deadline

        # Re-select escrow same provider: still unchanged.
        c3 = await client.post(f"/orders/{oid}/payment-arrangement",
                               json={"arrangement": lc.INDEPENDENT_ESCROW, "provider_id": "aminitrust"},
                               headers=_auth(buyer_token))
        assert c3.json()["payment"]["deadline"]["deadline_at"] == first_deadline

        # Switch to direct: clock cleared + event detail records cleared_escrow_deadline.
        c4 = await client.post(f"/orders/{oid}/payment-arrangement",
                               json={"arrangement": lc.DIRECT_TO_SELLER},
                               headers=_auth(buyer_token))
        assert c4.status_code == 200, c4.text
        assert c4.json()["payment"]["deadline"]["state"] == "not_applicable"
        assert c4.json()["payment"]["deadline"]["remaining_text"] is None
        row = await _order_row(oid)
        assert row.payment_deadline_at is None and row.payment_resolution_until is None
        async with db_module.AsyncSessionLocal() as db:
            ev = (await db.execute(select(StoreOrderEvent).where(
                StoreOrderEvent.order_id == oid,
                StoreOrderEvent.kind == msg.PAYMENT_ARRANGEMENT_SELECTED,
            ).order_by(StoreOrderEvent.created_at.desc()).limit(1))).scalars().all()
            detail = json.loads(ev[0].detail)
            assert detail.get("cleared_escrow_deadline") is True
            assert detail.get("previous_deadline_at")

        # Switching BACK to escrow while still CONFIRMED starts a fresh window (none active).
        c5 = await client.post(f"/orders/{oid}/payment-arrangement",
                               json={"arrangement": lc.INDEPENDENT_ESCROW, "provider_id": "kenyaescrow"},
                               headers=_auth(buyer_token))
        assert c5.json()["payment"]["deadline"]["state"] == "counting_down"
        assert c5.json()["payment"]["deadline"]["deadline_at"] is not None


# ── 5-10: grace period, notifications, extensions, buyer limits ───────────────


class TestGraceAndExtensions:
    @pytest.mark.asyncio
    async def test_missed_deadline_enters_resolution_keeps_stock_and_notifies_both(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        buyer_id, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=2)
        oid = body["id"]
        reserved_before, _ = await _stock(lid)
        assert reserved_before >= 2

        past = datetime.utcnow() - timedelta(minutes=3)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid)
                             .values(payment_deadline_at=past))
            await db.commit()
            # Sweep with `now` explicitly after the deadline: enters resolution, not expired.
            await service.expire_due(db, now=past + timedelta(minutes=1))

        got = (await client.get(f"/orders/{oid}", headers=_auth(buyer_token))).json()
        assert got["status"] == "confirmed"
        dl = got["payment"]["deadline"]
        assert dl["state"] == "deadline_passed" and dl["in_resolution"] is True
        assert dl["remaining_text"] is not None  # counts down the GRACE window
        assert dl["resolution_until"] is not None
        assert _naive(dl["resolution_until"]) > datetime.utcnow()
        reserved_after, item_reserved_after = await _stock(lid)
        assert reserved_after == reserved_before
        assert item_reserved_after >= 2

        # Also visible in batched chat cards and list summary.
        cc = await client.post("/orders/chat-cards", json={"ids": [oid]}, headers=_auth(seller_token))
        assert cc.status_code == 200, cc.text
        card = cc.json()["cards"][oid]
        assert card["payment"]["deadline"]["state"] == "deadline_passed"
        assert "approve_payment_extension" in card["allowed_actions"]

        rows = await client.get("/orders", headers=_auth(buyer_token))
        summary = next(x for x in rows.json()["items"] if x["id"] == oid)
        assert summary["payment_deadline_state"] == "deadline_passed"

        # Both buyer and seller got a deadline_passed notification (push enabled).
        async with db_module.AsyncSessionLocal() as db:
            notes = (await db.execute(select(StoreOrderNotification).where(
                StoreOrderNotification.order_id == oid,
                StoreOrderNotification.kind == msg.PAYMENT_DEADLINE_PASSED,
            ))).scalars().all()
        roles = {n.recipient_role for n in notes}
        assert {lc.BUYER, lc.SELLER} <= roles
        assert all(n.push_state == "pending" for n in notes)

    @pytest.mark.asyncio
    async def test_seller_extension_grants_time_audits_notifies_and_limits_max(self, client):
        seller_id, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        buyer_id, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid)
        oid = body["id"]
        prev_deadline = body["payment"]["deadline"]["deadline_at"]

        # Buyer cannot approve their own extension.
        forbidden = await client.post(f"/orders/{oid}/payment-extension", json={},
                                      headers=_auth(buyer_token))
        assert forbidden.status_code == 403
        assert forbidden.json()["detail"]["code"] == "PAYMENT_EXTENSION_FORBIDDEN"

        # Buyer CAN request more time -> seller notified, deadline unchanged, requested_at set.
        req = await client.post(f"/orders/{oid}/payment-extension-request",
                                json={"note": "M-Pesa reversal pending"}, headers=_auth(buyer_token))
        assert req.status_code == 200, req.text
        assert req.json()["payment"]["deadline"]["extension_requested_at"] is not None
        assert req.json()["payment"]["deadline"]["deadline_at"] == prev_deadline
        async with db_module.AsyncSessionLocal() as db:
            req_notes = (await db.execute(select(StoreOrderNotification).where(
                StoreOrderNotification.order_id == oid,
                StoreOrderNotification.kind == msg.PAYMENT_EXTENSION_REQUESTED,
            ))).scalars().all()
            assert any(n.recipient_role == lc.SELLER for n in req_notes)
        # Seller card shows buyer's request flag + allowed approval.
        scard = (await client.post("/orders/chat-cards", json={"ids": [oid]},
                                   headers=_auth(seller_token))).json()["cards"][oid]
        assert scard["payment"]["deadline"]["extension_requested_at"] is not None
        assert "approve_payment_extension" in scard["allowed_actions"]

        # In grace period -> seller approves during grace, pulling clock back to counting_down.
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
                payment_deadline_at=datetime.utcnow() - timedelta(minutes=2),
                payment_deadline_passed_at=datetime.utcnow() - timedelta(minutes=2),
                payment_resolution_until=datetime.utcnow() + timedelta(minutes=20),
            ))
            await db.commit()
        ext1 = await client.post(f"/orders/{oid}/payment-extension", json={}, headers=_auth(seller_token))
        assert ext1.status_code == 200, ext1.text
        d1 = ext1.json()["payment"]["deadline"]
        assert d1["state"] == "counting_down" and d1["in_resolution"] is False
        assert d1["resolution_until"] is None and d1["deadline_passed_at"] is None
        assert d1["extension_count"] == 1 and d1["extensions_remaining"] == 1
        assert d1["extension_requested_at"] is None
        assert timedelta(hours=23, minutes=58) <= (_naive(d1["deadline_at"]) - datetime.utcnow()) <= timedelta(hours=24, minutes=1)

        async with db_module.AsyncSessionLocal() as db:
            evs = (await db.execute(select(StoreOrderEvent).where(
                StoreOrderEvent.order_id == oid, StoreOrderEvent.kind == msg.PAYMENT_EXTENDED,
            ))).scalars().all()
            assert evs and evs[0].actor_id == seller_id and evs[0].actor_role == lc.SELLER
            detail = json.loads(evs[0].detail)
            assert detail["extension_count"] == 1
            assert detail["previous_deadline_at"] and detail["deadline_at"]
            ext_notes = (await db.execute(select(StoreOrderNotification).where(
                StoreOrderNotification.order_id == oid, StoreOrderNotification.kind == msg.PAYMENT_EXTENDED,
            ))).scalars().all()
            assert {lc.BUYER, lc.SELLER} <= {n.recipient_role for n in ext_notes}

        # Second extension allowed (default max 2), third rejected with 409.
        ext2 = await client.post(f"/orders/{oid}/payment-extension", json={}, headers=_auth(seller_token))
        assert ext2.status_code == 200 and ext2.json()["payment"]["deadline"]["extension_count"] == 2
        assert ext2.json()["payment"]["deadline"]["extensions_remaining"] == 0
        ext3 = await client.post(f"/orders/{oid}/payment-extension", json={}, headers=_auth(seller_token))
        assert ext3.status_code == 409 and ext3.json()["detail"]["code"] == "PAYMENT_EXTENSION_LIMIT"

        # Buyer request also refused once max reached (409).
        req2 = await client.post(f"/orders/{oid}/payment-extension-request", json={}, headers=_auth(buyer_token))
        assert req2.status_code == 409 and req2.json()["detail"]["code"] == "PAYMENT_EXTENSION_LIMIT"

    @pytest.mark.asyncio
    async def test_extension_refused_on_direct_and_after_report_or_cancel(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        direct_buyer_token = (await _buyer(client))[1]
        d2 = await _accepted(client, seller_token, direct_buyer_token, store_id, lid,
                             payment_arrangement=lc.DIRECT_TO_SELLER)
        r1 = await client.post(f"/orders/{d2['id']}/payment-extension", json={}, headers=_auth(seller_token))
        assert r1.status_code == 400 and r1.json()["detail"]["code"] == "PAYMENT_EXTENSION_ARRANGEMENT"
        r2 = await client.post(f"/orders/{d2['id']}/payment-extension-request", json={},
                               headers=_auth(direct_buyer_token))
        assert r2.status_code == 400

        # Escrow order after buyer reports initiation: extension & request both refused.
        _, eb_token = await _buyer(client)
        e = await _accepted(client, seller_token, eb_token, store_id, lid)
        rep = await client.post(f"/orders/{e['id']}/payment-reports",
                                json={"kind": lc.BUYER_REPORTED_ESCROW_INITIATED},
                                headers=_auth(eb_token))
        assert rep.status_code == 201, rep.text
        r3 = await client.post(f"/orders/{e['id']}/payment-extension", json={}, headers=_auth(seller_token))
        assert r3.status_code == 409 and r3.json()["detail"]["code"] == "PAYMENT_EXTENSION_CLOSED"
        r4 = await client.post(f"/orders/{e['id']}/payment-extension-request", json={}, headers=_auth(eb_token))
        assert r4.status_code == 409

        # Cancelled order: extension closed (409).
        _, cb_token = await _buyer(client)
        c = await _accepted(client, seller_token, cb_token, store_id, lid)
        canc = await client.post(f"/orders/{c['id']}/cancel", json={"reason": "Changed mind"},
                                 headers=_auth(cb_token))
        assert canc.status_code == 200, canc.text
        r5 = await client.post(f"/orders/{c['id']}/payment-extension", json={}, headers=_auth(seller_token))
        assert r5.status_code == 409 and r5.json()["detail"]["code"] == "PAYMENT_EXTENSION_CLOSED"


# ── 11-14: initiation report stops clock; final expiry & cancel release stock ─


class TestReportExpiryAndCancel:
    @pytest.mark.asyncio
    async def test_initiation_report_stops_timer_keeps_stock_cancels_sms_and_survives_sweeps(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        buyer_id, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=3)
        oid = body["id"]
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
                payment_resolution_until=datetime.utcnow() + timedelta(hours=1)))
            nid = (await db.execute(select(StoreOrderNotification.id).where(
                StoreOrderNotification.order_id == oid,
                StoreOrderNotification.kind == msg.SELLER_ACCEPTED,
            ).limit(1))).scalar_one()
            now = datetime.utcnow()
            await db.execute(insert(NotificationDelivery).values(
                **outbox.delivery_row(
                    key=f"test-sms-{uuid.uuid4().hex}", recipient_id=buyer_id,
                    source_kind=outbox.SOURCE_ORDER, source_id=nid, channel=outbox.SMS,
                    destination="+254700000000", now=now, order_id=oid,
                )
            ))
            await db.commit()
            reserved_before, _ = await _stock(lid)

        rep = await client.post(f"/orders/{oid}/payment-reports",
                                json={"kind": lc.BUYER_REPORTED_ESCROW_INITIATED, "reference": "ESC123"},
                                headers=_auth(buyer_token))
        assert rep.status_code == 201, rep.text
        v = rep.json()
        dl = v["payment"]["deadline"]
        assert dl["state"] == "external_payment_pending"
        assert dl["external_confirmation_pending"] is True
        assert dl["deadline_at"] is None and dl["resolution_until"] is None
        assert dl["remaining_text"] is None and dl["seconds_remaining"] is None
        assert dl["escrow_initiated_reported_at"] is not None
        assert "verified" not in dl["label"].lower()
        assert v["payment"]["summary"]["verified"] is False

        row = await _order_row(oid)
        assert row.payment_deadline_at is None and row.payment_resolution_until is None
        assert row.escrow_initiated_reported_at is not None
        async with db_module.AsyncSessionLocal() as db:
            sms = (await db.execute(select(NotificationDelivery).where(
                NotificationDelivery.order_id == oid,
                NotificationDelivery.channel == outbox.SMS,
            ))).scalars().all()
            assert sms and all(s.status == outbox.CANCELLED for s in sms)
            for days in (1, 30, 365):
                await service.expire_due(db, now=datetime.utcnow() + timedelta(days=days))
            fresh = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
            await service.expire_if_due(db, fresh)
        assert (await client.get(f"/orders/{oid}", headers=_auth(seller_token))).json()["status"] == "confirmed"
        reserved_after, item_reserved_after = await _stock(lid)
        assert reserved_after >= reserved_before
        assert item_reserved_after >= 3

    @pytest.mark.asyncio
    async def test_final_expiry_after_resolution_releases_stock_once(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        async with db_module.AsyncSessionLocal() as db:
            base_reserved = int((await db.execute(select(Listing.stock_reserved).where(Listing.id == lid))).scalar_one() or 0)

        _, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=4)
        oid = body["id"]
        async with db_module.AsyncSessionLocal() as db:
            res = int((await db.execute(select(Listing.stock_reserved).where(Listing.id == lid))).scalar_one() or 0)
            assert res == base_reserved + 4

        past = datetime.utcnow() - timedelta(minutes=10)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid)
                             .values(payment_deadline_at=past))
            await db.commit()
            await service.expire_due(db, now=datetime.utcnow())
        row = await _order_row(oid)
        assert row.status == "confirmed"
        assert row.payment_resolution_until is not None

        far_future = row.payment_resolution_until + timedelta(minutes=1)
        async with db_module.AsyncSessionLocal() as db:
            await service.expire_due(db, now=far_future)
            await service.expire_due(db, now=far_future + timedelta(hours=1))
            again = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
            assert await service.expire_if_due(db, again) == []

        final = await _order_row(oid)
        assert final.status == lc.EXPIRED
        assert final.payment_deadline_at is None and final.payment_resolution_until is None
        assert final.expires_at is None
        assert (await _stock(lid))[0] == base_reserved
        async with db_module.AsyncSessionLocal() as db:
            items = (await db.execute(select(StoreOrderItem).where(StoreOrderItem.order_id == oid))).scalars().all()
            assert all(i.reserved_quantity == 0 for i in items)
            exp_events = (await db.execute(select(func.count()).select_from(StoreOrderEvent).where(
                StoreOrderEvent.order_id == oid, StoreOrderEvent.kind == msg.EXPIRED,
            ))).scalar_one()
            assert int(exp_events) == 1

    @pytest.mark.asyncio
    async def test_manual_cancel_releases_stock_once_and_clears_clock(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        _, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=3)
        oid = body["id"]
        assert (await _stock(lid))[1] >= 3
        c = await client.post(f"/orders/{oid}/cancel", json={"reason": "Not needed"},
                              headers=_auth(buyer_token))
        assert c.status_code == 200 and c.json()["status"] == "cancelled"
        row = await _order_row(oid)
        assert row.payment_deadline_at is None and row.payment_resolution_until is None
        assert (await _stock(lid))[1] == 0

        _, buyer2_token = await _buyer(client)
        body2 = await _accepted(client, seller_token, buyer2_token, store_id, lid, quantity=2)
        c2 = await client.post(f"/orders/{body2['id']}/cancel",
                               json={"reason": "Store closing early"}, headers=_auth(seller_token))
        assert c2.status_code == 200 and c2.json()["status"] == "cancelled"
        assert (await _order_row(body2["id"])).payment_deadline_at is None
        repeat = await client.post(f"/orders/{oid}/cancel", json={}, headers=_auth(buyer_token))
        assert repeat.status_code == 409
        assert (await _stock(lid))[1] == 0


# ── 15: concurrency — extension vs expiry, duplicate sweeps, reports ──────────


class TestConcurrency:
    @pytest.mark.asyncio
    async def test_concurrent_duplicate_sweeps_release_stock_once(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=20)
        _, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=5)
        oid = body["id"]
        past = datetime.utcnow() - timedelta(hours=30)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
                payment_deadline_at=past,
                payment_deadline_passed_at=past,
                payment_resolution_until=past + timedelta(minutes=1),
            ))
            await db.commit()

        async def sweep():
            async with db_module.AsyncSessionLocal() as db:
                try:
                    return await service.expire_due(db, now=datetime.utcnow())
                except Exception:  # noqa: BLE001 - SQLite lock races must not hide DB invariants
                    await db.rollback()
                    return []

        await asyncio.gather(*(sweep() for _ in range(4)))
        row = await _order_row(oid)
        assert row.status == lc.EXPIRED
        assert (await _stock(lid))[1] == 0
        async with db_module.AsyncSessionLocal() as db:
            cnt = int((await db.execute(select(func.count()).select_from(StoreOrderEvent).where(
                StoreOrderEvent.order_id == oid, StoreOrderEvent.kind == msg.EXPIRED,
            ))).scalar_one())
            assert cnt == 1

    @pytest.mark.asyncio
    async def test_concurrent_expiry_vs_extension_is_internally_consistent(self, client):
        for _ in range(3):
            _, seller_token, store_id = await _seller(client)
            lid = await _listing(client, seller_token, store_id, quantity=20)
            _, buyer_token = await _buyer(client)
            body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=3)
            oid = body["id"]
            past = datetime.utcnow() - timedelta(minutes=1)
            async with db_module.AsyncSessionLocal() as db:
                await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
                    payment_deadline_at=past - timedelta(hours=24),
                    payment_deadline_passed_at=past - timedelta(hours=24),
                    payment_resolution_until=past,
                ))
                await db.commit()

            async def do_extend():
                async with db_module.AsyncSessionLocal() as db:
                    try:
                        sid = (await db.execute(select(StoreOrder.seller_id).where(StoreOrder.id == oid))).scalar_one()
                        await service.approve_payment_extension(db, order_id=oid, user_id=sid)
                    except Exception:  # noqa: BLE001
                        await db.rollback()

            async def do_expire():
                async with db_module.AsyncSessionLocal() as db:
                    try:
                        await service.expire_due(db, now=datetime.utcnow())
                    except Exception:  # noqa: BLE001
                        await db.rollback()

            await asyncio.gather(do_extend(), do_expire(), do_expire())
            row = await _order_row(oid)
            async with db_module.AsyncSessionLocal() as db:
                items = (await db.execute(select(StoreOrderItem).where(StoreOrderItem.order_id == oid))).scalars().all()
                ev_kinds = (await db.execute(select(StoreOrderEvent.kind).where(
                    StoreOrderEvent.order_id == oid))).scalars().all()
                listing_reserved = int((await db.execute(
                    select(Listing.stock_reserved).where(Listing.id == lid))).scalar_one() or 0)
            ext_events = list(ev_kinds).count(msg.PAYMENT_EXTENDED)
            exp_events = list(ev_kinds).count(msg.EXPIRED)
            assert listing_reserved >= 0
            assert sum(int(i.reserved_quantity or 0) for i in items) == (0 if row.status == lc.EXPIRED else 3)
            if row.status == lc.EXPIRED:
                assert row.payment_deadline_at is None and row.payment_resolution_until is None
                assert exp_events == 1 and ext_events == 0  # never extended after final expiry
            else:
                assert row.status == lc.CONFIRMED
                assert ext_events == 1 and exp_events == 0
                assert row.payment_extension_count == 1
                assert row.payment_resolution_until is None
                assert row.payment_deadline_at is not None and row.payment_deadline_at > datetime.utcnow()

    @pytest.mark.asyncio
    async def test_concurrent_initiation_reports_and_extension_leave_clock_stopped(self, client):
        _, seller2_token, store2_id = await _seller(client)
        lid2 = await _listing(client, seller2_token, store2_id, quantity=20)
        buyer_id, buyer_token = await _buyer(client)
        body = await _accepted(client, seller2_token, buyer_token, store2_id, lid2, quantity=2)
        oid = body["id"]

        async def report():
            async with db_module.AsyncSessionLocal() as db:
                try:
                    await service.report_payment(db, oid, buyer_id, lc.BUYER_REPORTED_ESCROW_INITIATED, None, None)
                except Exception:  # noqa: BLE001
                    await db.rollback()

        async def extend():
            async with db_module.AsyncSessionLocal() as db:
                sid = (await db.execute(select(StoreOrder.seller_id).where(StoreOrder.id == oid))).scalar_one()
                try:
                    await service.approve_payment_extension(db, order_id=oid, user_id=sid)
                except Exception:  # noqa: BLE001
                    await db.rollback()

        await asyncio.gather(report(), report(), extend())
        assert (await _order_row(oid)).status == lc.CONFIRMED
        async with db_module.AsyncSessionLocal() as db:
            reports = (await db.execute(select(StoreOrderPaymentReport).where(
                StoreOrderPaymentReport.order_id == oid,
                StoreOrderPaymentReport.kind == lc.BUYER_REPORTED_ESCROW_INITIATED,
            ))).scalars().all()
            assert len(reports) == 1
            # Converge clock through the worker: an order with a report must never carry a timer.
            await service.expire_due(db, now=datetime.utcnow() + timedelta(days=10))
        row = await _order_row(oid)
        assert row.status == lc.CONFIRMED
        assert row.escrow_initiated_reported_at is not None
        assert row.payment_deadline_at is None and row.payment_resolution_until is None


# ── 16-17: shared state contract + legacy rows ────────────────────────────────


class TestDeadlineContractAndLegacy:
    def test_deadline_contract_keys_and_remaining_text_deterministic(self):
        now = datetime(2026, 12, 24, 12, 0, 0)
        order = StoreOrder(status=lc.CONFIRMED,
                           payment_deadline_at=now + timedelta(hours=23, minutes=59, seconds=20),
                           payment_extension_count=None)
        payment = StoreOrderPayment(arrangement=lc.INDEPENDENT_ESCROW)
        v = service._payment_deadline_view(order, payment, [], now)
        required = {
            "state", "label", "deadline_at", "deadline_passed_at", "resolution_until",
            "active_target_at", "seconds_remaining", "remaining_text", "in_resolution",
            "external_confirmation_pending", "escrow_initiated_reported_at", "extension_count",
            "max_extensions", "extensions_remaining", "extension_minutes", "extension_duration_label",
            "initial_window_minutes", "resolution_minutes", "resolution_duration_label",
            "initial_window_label", "extension_requested_at",
        }
        assert set(v.keys()) == required
        assert v["state"] == "counting_down"
        assert v["remaining_text"] == "23h 59m left"
        assert v["extension_count"] == 0
        assert v["seconds_remaining"] == int(timedelta(hours=23, minutes=59, seconds=20).total_seconds())

        direct = service._payment_deadline_view(
            order, StoreOrderPayment(arrangement=lc.DIRECT_TO_SELLER), [], now)
        assert direct["state"] == "not_applicable" and direct["remaining_text"] is None

        order.escrow_initiated_reported_at = now
        pend = service._payment_deadline_view(order, payment, [], now)
        assert pend["state"] == "external_payment_pending" and pend["remaining_text"] is None
        assert pend["seconds_remaining"] is None

    @pytest.mark.asyncio
    async def test_legacy_rows_with_null_new_columns_stay_readable_everywhere(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        _, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid)
        oid = body["id"]

        # Simulate pre-migration / legacy confirmed row: nullable new columns NULL, count 0.
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
                payment_deadline_at=None, payment_deadline_passed_at=None,
                payment_resolution_until=None, payment_extension_count=0,
                payment_extension_requested_at=None, escrow_initiated_reported_at=None,
                expires_at=None,
            ))
            await db.commit()

        got = await client.get(f"/orders/{oid}", headers=_auth(seller_token))
        assert got.status_code == 200, got.text
        assert got.json()["status"] == "confirmed"
        assert got.json()["payment"]["deadline"]["state"] == "not_started"
        assert got.json()["payment"]["deadline"]["extension_count"] == 0

        cc = await client.post("/orders/chat-cards", json={"ids": [oid]}, headers=_auth(buyer_token))
        assert cc.status_code == 200
        assert cc.json()["cards"][oid]["payment"]["deadline"]["state"] == "not_started"

        for url, headers in (("/orders", _auth(buyer_token)), (f"/stores/{store_id}/orders", _auth(seller_token))):
            lst = await client.get(url, headers=headers)
            assert lst.status_code == 200
            items = lst.json()["items"] if isinstance(lst.json(), dict) else lst.json()
            item = next(x for x in items if x["id"] == oid)
            assert item["payment_deadline_state"] == "not_started"

        # Legacy row with old expires_at already past on CONFIRMED: never hard-expires immediately;
        # it is adopted into the resolution grace period instead of instant cancellation.
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == oid)
                             .values(expires_at=datetime.utcnow() - timedelta(hours=2)))
            await db.commit()
            await service.expire_due(db, now=datetime.utcnow())
        after = (await client.get(f"/orders/{oid}", headers=_auth(seller_token))).json()
        assert after["status"] == "confirmed"
        assert after["payment"]["deadline"]["state"] == "deadline_passed"


# ── Mandatory fix 1 backend: provider validation ──────────────────────────────


class TestProviderValidationAndDirectNormalization:
    @pytest.mark.asyncio
    async def test_escrow_requires_listed_provider_and_direct_ignores_stray_provider(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id)
        _, buyer_token = await _buyer(client)

        for extra, expected_status, expected_code in (
            ({"payment_arrangement": "independent_escrow", "payment_provider_id": None}, 400, "PAYMENT_PROVIDER_REQUIRED"),
            ({"payment_arrangement": "independent_escrow", "payment_provider_id": "not-a-provider"}, 400, "PAYMENT_PROVIDER_UNKNOWN"),
            ({"payment_arrangement": "independent_escrow", "payment_provider_id": "escrowkenya"}, 400, "PAYMENT_PROVIDER_UNKNOWN"),
            ({"payment_arrangement": "independent_escrow", "payment_provider_id": "econfirm"}, 400, "PAYMENT_PROVIDER_UNKNOWN"),
        ):
            r = await _submit(client, buyer_token, store_id, lid, **extra)
            assert r.status_code == expected_status, r.text
            assert r.json()["detail"]["code"] == expected_code

        # Direct with junk provider id: normalized away, order created without provider, no timer.
        rd = await _submit(client, buyer_token, store_id, lid,
                           payment_arrangement=lc.DIRECT_TO_SELLER, payment_provider_id="bogus")
        assert rd.status_code == 201, rd.text
        assert rd.json()["payment"]["provider"] is None
        assert rd.json()["payment"]["arrangement"] == lc.DIRECT_TO_SELLER
        a = (await client.post(f"/orders/{rd.json()['id']}/accept", json={"confirm_immediately": True},
                               headers=_auth(seller_token))).json()
        assert a["payment"]["deadline"]["state"] == "not_applicable"


# ── Mandatory fix 3: batched chat cards + constant queries + authorization ────


class TestBatchedChatCards:
    @pytest.mark.asyncio
    async def test_batch_returns_party_cards_and_filters_unauthorized(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=30)
        _, buyer_token = await _buyer(client)
        ids = [(await _submit(client, buyer_token, store_id, lid)).json()["id"] for _ in range(4)]
        await client.post(f"/orders/{ids[0]}/accept", json={"confirm_immediately": True},
                          headers=_auth(seller_token))
        await client.post(f"/orders/{ids[1]}/decline", json={"reason_code": "out_of_stock"},
                          headers=_auth(seller_token))

        rb = await client.post("/orders/chat-cards",
                               json={"ids": [ids[2], ids[0], ids[2]]}, headers=_auth(buyer_token))
        assert rb.status_code == 200, rb.text
        cards = rb.json()["cards"]
        assert list(cards.keys()) == [ids[2], ids[0]]
        assert cards[ids[0]]["role"] == "buyer"
        assert "start_preparing" not in cards[ids[0]]["allowed_actions"]

        rs = await client.post("/orders/chat-cards", json={"ids": ids}, headers=_auth(seller_token))
        scards = rs.json()["cards"]
        assert set(scards.keys()) == set(ids)
        assert scards[ids[0]]["role"] == "seller"
        assert "start_preparing" in scards[ids[0]]["allowed_actions"]

        _, stranger_token = await _buyer(client)
        rt = await client.post("/orders/chat-cards", json={"ids": ids}, headers=_auth(stranger_token))
        assert rt.status_code == 200 and rt.json()["cards"] == {}

        rmax = await client.post("/orders/chat-cards", json={"ids": [uuid.uuid4().hex for _ in range(51)]},
                                 headers=_auth(buyer_token))
        assert rmax.status_code == 422

    @pytest.mark.asyncio
    async def test_query_count_is_constant_as_card_count_grows(self, client, monkeypatch):
        import dataclasses
        monkeypatch.setattr(service, "settings", dataclasses.replace(
            service.settings, store_order_max_open_per_store=50))
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=50)
        _, buyer_token = await _buyer(client)
        ids = [(await _submit(client, buyer_token, store_id, lid)).json()["id"] for _ in range(20)]
        await client.post(f"/orders/{ids[0]}/accept", json={"confirm_immediately": True},
                          headers=_auth(seller_token))
        await client.post(f"/orders/{ids[1]}/payment-reports",
                          json={"kind": lc.BUYER_REPORTED_ESCROW_INITIATED}, headers=_auth(buyer_token))

        async with db_module.AsyncSessionLocal() as db:
            bid = (await db.execute(select(StoreOrder.buyer_id).where(StoreOrder.id == ids[0]))).scalar_one()

        async def run_count(n):
            counter = {"n": 0}

            def before_cursor_execute(conn, cursor, statement, parameters, context, executemany):
                if statement.lstrip().upper().startswith("SELECT"):
                    counter["n"] += 1

            async with db_module.AsyncSessionLocal() as db:
                bind = db.get_bind()
                sync_eng = bind.sync_engine if hasattr(bind, "sync_engine") else bind
                event.listen(sync_eng, "before_cursor_execute", before_cursor_execute)
                try:
                    out = await service.chat_cards_by_ids(db, ids=ids[:n], caller_id=bid)
                    assert len(out) == n
                finally:
                    event.remove(sync_eng, "before_cursor_execute", before_cursor_execute)
            return counter["n"]

        q2 = await run_count(2)
        q20 = await run_count(20)
        assert q2 > 0
        assert q20 <= q2 + 2, f"queries grew with card count: N=2 -> {q2}, N=20 -> {q20}"
        assert q20 < 15


# ── Mandatory fix 4: idempotency fingerprint + concurrency ────────────────────


class TestIdempotencyFingerprintAndConcurrency:
    @pytest.mark.asyncio
    async def test_replay_conflict_on_arrangement_and_provider_and_direct_ignores_stray(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=20)
        buyer_token = (await _buyer(client))[1]
        key = uuid.uuid4().hex
        r1 = await _submit(client, buyer_token, store_id, lid, key=key)
        r2 = await _submit(client, buyer_token, store_id, lid, key=key)
        assert r1.status_code == 201 and r2.status_code == 200
        assert r2.json()["id"] == r1.json()["id"] and r2.json()["replayed"] is True
        oid = r1.json()["id"]
        async with db_module.AsyncSessionLocal() as db:
            n_orders = int((await db.execute(select(func.count()).select_from(StoreOrder).where(
                StoreOrder.id == oid))).scalar_one())
            n_pay = int((await db.execute(select(func.count()).select_from(StoreOrderPayment).where(
                StoreOrderPayment.order_id == oid))).scalar_one())
            n_cards = int((await db.execute(select(func.count()).select_from(NegotiationMessage).where(
                NegotiationMessage.store_order_id == oid,
                NegotiationMessage.msg_type == "order_request",
            ))).scalar_one())
        assert (n_orders, n_pay, n_cards) == (1, 1, 1)

        # Same key, different arrangement -> 409; original unchanged.
        r3 = await _submit(client, buyer_token, store_id, lid, key=key,
                           payment_arrangement=lc.DIRECT_TO_SELLER)
        assert r3.status_code == 409 and r3.json()["detail"]["code"] == "IDEMPOTENCY_KEY_REUSED"
        assert (await client.get(f"/orders/{oid}", headers=_auth(buyer_token))).json()["payment"]["arrangement"] == lc.INDEPENDENT_ESCROW

        # Same key, different provider -> 409.
        key2 = uuid.uuid4().hex
        ra = await _submit(client, buyer_token, store_id, lid, key=key2, payment_provider_id="kenyaescrow")
        assert ra.status_code == 201
        rb = await _submit(client, buyer_token, store_id, lid, key=key2, payment_provider_id="aminitrust")
        assert rb.status_code == 409 and rb.json()["detail"]["code"] == "IDEMPOTENCY_KEY_REUSED"

        # Direct with stray provider then direct without -> same normalized fingerprint replays.
        kd = uuid.uuid4().hex
        d1 = await _submit(client, buyer_token, store_id, lid, key=kd,
                           payment_arrangement=lc.DIRECT_TO_SELLER, payment_provider_id="junk")
        d2 = await _submit(client, buyer_token, store_id, lid, key=kd,
                           payment_arrangement=lc.DIRECT_TO_SELLER)
        assert d1.status_code == 201 and d2.status_code == 200 and d1.json()["id"] == d2.json()["id"]

        # After accept of replayed escrow order, stock reserved once.
        reserved_before, _ = await _stock(lid)
        acc = await client.post(f"/orders/{oid}/accept", json={"confirm_immediately": True},
                                headers=_auth(seller_token))
        assert acc.status_code == 200
        reserved_after, _ = await _stock(lid)
        assert reserved_after == reserved_before + 1

    @pytest.mark.asyncio
    async def test_concurrent_identical_submissions_create_exactly_one_order_and_card(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=20)
        _, buyer_token = await _buyer(client)
        key = uuid.uuid4().hex
        dialect = (await _session_dialect())

        async def post_once():
            async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as ac:
                return await _submit(ac, buyer_token, store_id, lid, key=key, quantity=2)

        results = await asyncio.gather(*(post_once() for _ in range(6)), return_exceptions=True)
        responses = [r for r in results if not isinstance(r, Exception) and hasattr(r, "status_code")]
        ok = [r for r in responses if r.status_code in (200, 201)]
        assert ok, [(type(r).__name__, str(r)[:200]) for r in results]
        if dialect == "postgresql":
            assert len(ok) == 6, [r.status_code for r in responses]
        ids = {r.json()["id"] for r in ok}
        assert len(ids) == 1
        oid = next(iter(ids))
        async with db_module.AsyncSessionLocal() as db:
            n_orders = int((await db.execute(select(func.count()).select_from(StoreOrder).where(
                StoreOrder.store_id == store_id))).scalar_one())
            n_pay = int((await db.execute(select(func.count()).select_from(StoreOrderPayment).where(
                StoreOrderPayment.order_id == oid))).scalar_one())
            n_cards = int((await db.execute(select(func.count()).select_from(NegotiationMessage).where(
                NegotiationMessage.store_order_id == oid,
                NegotiationMessage.msg_type == "order_request",
            ))).scalar_one())
        assert (n_orders, n_pay, n_cards) == (1, 1, 1)


async def _session_dialect() -> str:
    async with db_module.AsyncSessionLocal() as db:
        return db.get_bind().dialect.name


# ── 18: delayed expiry worker — payment endpoints must finalize expiry ────


_PAYMENT_OPS = (
    "switch_direct",
    "switch_provider",
    "report_initiation",
    "request_extension",
    "approve_extension",
)


def _op_request(client, op: str, oid: str, buyer_token: str, seller_token: str):
    if op == "switch_direct":
        return client.post(f"/orders/{oid}/payment-arrangement",
                           json={"arrangement": lc.DIRECT_TO_SELLER},
                           headers=_auth(buyer_token))
    if op == "switch_provider":
        return client.post(f"/orders/{oid}/payment-arrangement",
                           json={"arrangement": lc.INDEPENDENT_ESCROW, "provider_id": "aminitrust"},
                           headers=_auth(buyer_token))
    if op == "report_initiation":
        return client.post(f"/orders/{oid}/payment-reports",
                           json={"kind": lc.BUYER_REPORTED_ESCROW_INITIATED, "reference": "EXT-123"},
                           headers=_auth(buyer_token))
    if op == "request_extension":
        return client.post(f"/orders/{oid}/payment-extension-request",
                           json={"note": "Please give me another day"},
                           headers=_auth(buyer_token))
    if op == "approve_extension":
        return client.post(f"/orders/{oid}/payment-extension",
                           json={}, headers=_auth(seller_token))
    raise AssertionError(op)


async def _set_past_final_resolution(oid: str, *, in_past: bool = True) -> None:
    now = datetime.utcnow()
    async with db_module.AsyncSessionLocal() as db:
        await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
            payment_deadline_at=now - timedelta(hours=3),
            payment_deadline_passed_at=now - timedelta(hours=3),
            payment_resolution_until=(now - timedelta(hours=1)) if in_past else (now + timedelta(hours=20)),
        ))
        await db.commit()


async def _assert_final_expiry_once(oid: str, lid: str, *, qty: int = 3) -> None:
    async with db_module.AsyncSessionLocal() as db:
        order = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
        assert order.status == lc.EXPIRED
        assert order.closed_at is not None
        assert order.expires_at is None
        assert order.payment_deadline_at is None
        assert order.payment_deadline_passed_at is None
        assert order.payment_resolution_until is None
        assert order.payment_extension_requested_at is None
        assert order.escrow_initiated_reported_at is None
        assert int(order.payment_extension_count or 0) == 0

        listing = (await db.execute(select(Listing).where(Listing.id == lid))).scalar_one()
        assert int(listing.stock_reserved or 0) == 0
        items = (await db.execute(select(StoreOrderItem).where(StoreOrderItem.order_id == oid))).scalars().all()
        assert all(int(i.reserved_quantity or 0) == 0 and i.stock_state == "released" for i in items)

        events = (await db.execute(select(StoreOrderEvent).where(StoreOrderEvent.order_id == oid))).scalars().all()
        assert sum(1 for e in events if e.kind == msg.EXPIRED) == 1
        # Rejected operation never wrote its own audit event.
        forbidden_kinds = {
            msg.PAYMENT_ARRANGEMENT_SELECTED, msg.PAYMENT_REPORTED,
            msg.PAYMENT_EXTENSION_REQUESTED, msg.PAYMENT_EXTENDED,
        }
        assert not [e for e in events if e.kind in forbidden_kinds]

        reports = (await db.execute(select(StoreOrderPaymentReport).where(
            StoreOrderPaymentReport.order_id == oid))).scalars().all()
        assert reports == []
        payment = (await db.execute(select(StoreOrderPayment).where(
            StoreOrderPayment.order_id == oid))).scalar_one()
        assert payment.arrangement == lc.INDEPENDENT_ESCROW
        assert payment.provider_id == "kenyaescrow"

        # Expiry notifications persisted & queued in the same committed transaction.
        notes = (await db.execute(select(StoreOrderNotification).where(
            StoreOrderNotification.order_id == oid, StoreOrderNotification.kind == msg.EXPIRED,
        ))).scalars().all()
        assert {lc.BUYER, lc.SELLER} <= {n.recipient_role for n in notes}


class TestDelayedExpiryWorkerGuard:
    @pytest.mark.asyncio
    @pytest.mark.parametrize("op", _PAYMENT_OPS)
    async def test_past_resolution_rejected_and_expiry_committed_once(self, client, op):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=10)
        _, buyer_token = await _buyer(client)
        body = await _accepted(client, seller_token, buyer_token, store_id, lid, quantity=3)
        oid = body["id"]
        assert await _stock(lid) == (3, 3)

        # Simulate a delayed worker: both clocks are in the past directly in
        # the DB, and expire_due() has NEVER been run.
        await _set_past_final_resolution(oid, in_past=True)
        pre = await _order_row(oid)
        assert pre.status == lc.CONFIRMED  # worker still has not touched it
        assert await _stock(lid) == (3, 3)

        r = await _op_request(client, op, oid, buyer_token, seller_token)
        assert r.status_code == 409, r.text
        assert r.json()["detail"]["code"] == "ORDER_EXPIRED"

        # 409 committed the expiry transition rather than rolling it back.
        await _assert_final_expiry_once(oid, lid)

        # Repeating the SAME request (or any other payment op) cannot release
        # stock again, write another event, or record a report/extension.
        repeat = await _op_request(client, op, oid, buyer_token, seller_token)
        assert repeat.status_code == 409 and repeat.json()["detail"]["code"] == "ORDER_EXPIRED"
        other = "switch_direct" if op != "switch_direct" else "request_extension"
        cross = await _op_request(client, other, oid, buyer_token, seller_token)
        assert cross.status_code == 409 and cross.json()["detail"]["code"] == "ORDER_EXPIRED"
        await _assert_final_expiry_once(oid, lid)

        # Once the delayed worker eventually runs, it is a no-op.
        async with db_module.AsyncSessionLocal() as db:
            await service.expire_due(db)
        await _assert_final_expiry_once(oid, lid)
        assert await _stock(lid) == (0, 0)


class TestResolutionBoundaryPreserved:
    @pytest.mark.asyncio
    async def test_actions_during_resolution_still_follow_permitted_rules(self, client):
        _, seller_token, store_id = await _seller(client)
        lid = await _listing(client, seller_token, store_id, quantity=30)

        # 1. Switch to direct during grace -> allowed, keeps stock, clears clock.
        _, b1 = await _buyer(client)
        o1 = (await _accepted(client, seller_token, b1, store_id, lid, quantity=3))["id"]
        await _set_past_final_resolution(o1, in_past=False)
        r1 = await client.post(f"/orders/{o1}/payment-arrangement",
                               json={"arrangement": lc.DIRECT_TO_SELLER}, headers=_auth(b1))
        assert r1.status_code == 200, r1.text
        assert r1.json()["status"] == "confirmed"
        assert r1.json()["payment"]["arrangement"] == lc.DIRECT_TO_SELLER
        assert r1.json()["payment"]["deadline"]["state"] == "not_applicable"
        assert (await _stock(lid))[1] == 3

        # 2. Switch to another listed escrow provider during grace -> allowed.
        _, b2 = await _buyer(client)
        o2 = (await _accepted(client, seller_token, b2, store_id, lid, quantity=3))["id"]
        await _set_past_final_resolution(o2, in_past=False)
        r2 = await client.post(f"/orders/{o2}/payment-arrangement",
                               json={"arrangement": lc.INDEPENDENT_ESCROW, "provider_id": "aminitrust"},
                               headers=_auth(b2))
        assert r2.status_code == 200, r2.text
        assert r2.json()["status"] == "confirmed"
        assert r2.json()["payment"]["provider"]["id"] == "aminitrust"
        assert (await _order_row(o2)).status == lc.CONFIRMED

        # 3. Report escrow initiation during grace -> allowed, timer stops
        #    permanently, stock kept, never marked verified, never auto-expired.
        _, b3 = await _buyer(client)
        o3 = (await _accepted(client, seller_token, b3, store_id, lid, quantity=2))["id"]
        await _set_past_final_resolution(o3, in_past=False)
        r3 = await client.post(f"/orders/{o3}/payment-reports",
                               json={"kind": lc.BUYER_REPORTED_ESCROW_INITIATED}, headers=_auth(b3))
        assert r3.status_code == 201, r3.text
        assert r3.json()["status"] == "confirmed"
        assert r3.json()["payment"]["summary"]["verified"] is False
        assert r3.json()["payment"]["deadline"]["state"] == "external_payment_pending"
        row3 = await _order_row(o3)
        assert row3.escrow_initiated_reported_at is not None
        assert row3.payment_resolution_until is None and row3.payment_deadline_at is None
        async with db_module.AsyncSessionLocal() as db:
            await service.expire_due(db)
        assert (await _order_row(o3)).status == lc.CONFIRMED

        # 4. Buyer extension request during grace -> recorded, does NOT extend
        #    deadline itself; seller approval during grace -> extends normally.
        _, b4 = await _buyer(client)
        o4 = (await _accepted(client, seller_token, b4, store_id, lid, quantity=2))["id"]
        await _set_past_final_resolution(o4, in_past=False)
        row4_before_dl = (await _order_row(o4)).payment_deadline_at
        r4 = await client.post(f"/orders/{o4}/payment-extension-request",
                               json={"note": "M-Pesa pending"}, headers=_auth(b4))
        assert r4.status_code == 200, r4.text
        assert r4.json()["status"] == "confirmed"
        assert r4.json()["payment"]["deadline"]["extension_requested_at"] is not None
        assert r4.json()["payment"]["deadline"]["extension_count"] == 0
        assert (await _order_row(o4)).payment_deadline_at == row4_before_dl
        ext4 = await client.post(f"/orders/{o4}/payment-extension", json={}, headers=_auth(seller_token))
        assert ext4.status_code == 200, ext4.text
        assert ext4.json()["payment"]["deadline"]["extension_count"] == 1
        assert _naive(ext4.json()["payment"]["deadline"]["deadline_at"]) > datetime.utcnow() + timedelta(hours=20)

        # 5. Missed initial deadline with resolution_until still NULL (sweep
        #    never ran): action lazily opens resolution and is permitted.
        _, b5 = await _buyer(client)
        o5 = (await _accepted(client, seller_token, b5, store_id, lid, quantity=2))["id"]
        past = datetime.utcnow() - timedelta(hours=1)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(StoreOrder).where(StoreOrder.id == o5).values(
                payment_deadline_at=past, payment_resolution_until=None,
                payment_deadline_passed_at=None,
            ))
            await db.commit()
        r5 = await client.post(f"/orders/{o5}/payment-arrangement",
                               json={"arrangement": lc.DIRECT_TO_SELLER}, headers=_auth(b5))
        assert r5.status_code == 200, r5.text
        assert r5.json()["status"] == "confirmed"
        row5 = await _order_row(o5)
        assert row5.payment_deadline_at is None and row5.payment_resolution_until is None
        assert (await _stock(lid))[0] >= 10  # none of the 5 orders released stock
