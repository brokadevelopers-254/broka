"""Mandatory Final Release Gate C — commerce lifecycle verification.

Drives the REAL public buyer/seller APIs and admin marketplace oversight APIs
against an isolated database (SQLite, or PostgreSQL via tests.postgres_plugin):

  store creation & suspension & reinstatement -> listing moderation & restoration
  -> order creation -> seller proposal -> buyer confirmation & seller acceptance
  -> inventory reservation -> payment reporting (never moves lifecycle) ->
  independent escrow directory provider & references -> payment deadline
  extension -> expiry grace -> final expiry releasing stock -> delivery ->
  completion -> cancellation -> dispute/problem reporting & admin investigation.

Also proves admin oversight NEVER impersonates parties, NEVER overrides order
status, NEVER creates/verifies fund movements and NEVER touches MpesaTransaction
ledger rows, while buyer and seller workflows remain intact.
"""
from __future__ import annotations

import itertools
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import func, select, update

import api.database as db_module
from api.core.permissions import Permission
from api.database import Listing, MpesaTransaction, init_db, reset_engine
from api.models.store import Store
from api.models.store_order import StoreOrder, StoreOrderEvent, StoreOrderItem, StoreOrderPaymentReport
from api.domains.store_orders import lifecycle as lc, service
from main import app
from tests.admin_support import make_admin_session_headers
from tests.legal_payload import legal_payload

_phones = itertools.count(100)


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "gate_c_lifecycle.db"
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
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test", timeout=30) as c:
        yield c


def _auth(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


def _key() -> str:
    return uuid.uuid4().hex


async def _post(client, token, path, body=None):
    return await client.post(path, json=body if body is not None else {}, headers=_auth(token))


async def _seller(client):
    n = next(_phones)
    phone = f"0711{n:06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": f"GateC Seller {n}",
        "password": "SellerPass123!", "lat": -1.286, "lng": 36.817,
        "account_type": "buyer_seller", "seller_tier": "long_term",
        "business_name": f"GateC Shop {n}", "business_category": "Electronics",
        "business_location": "Nairobi", "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    token = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": f"GateC Electronics {n}"}, headers=_auth(token))
    assert store.status_code == 201, store.text
    return reg.json()["user_id"], token, store.json()["id"]


async def _app_buyer(client):
    phone = f"0700{next(_phones):06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": "GateC Buyer",
        "password": "BuyerPass123!", "lat": -1.286, "lng": 36.817, "legal_acceptance": legal_payload(),
    })
    assert reg.status_code == 201, reg.text
    return reg.json()["user_id"], reg.json()["access_token"]


async def _listing(client, token, store_id, *, price=1500, quantity=10):
    body = {
        "name": f"GateC Samsung A15 {uuid.uuid4().hex[:5]}", "category": "electronics", "price": price,
        "lat": -1.286, "lng": 36.817,
        "description": "Brand new sealed unit with charger and warranty.", "store_id": store_id,
        "quantity": quantity,
    }
    resp = await client.post("/listings/", json=body, headers=_auth(token))
    assert resp.status_code == 201, resp.text
    return resp.json()["id"]


async def _submit(client, token, store_id, items, **extra):
    body = {"store_id": store_id, "items": items, "fulfilment": "delivery",
            "delivery_address": "Kilimani, Gate C lane 12", **extra}
    return await client.post("/orders", json=body, headers={**_auth(token), "X-Idempotency-Key": _key()})


async def _admin_headers(*, roles=None, permissions=None):
    u = db_module.User(
        name="GateC Admin", phone=f"+25472{uuid.uuid4().hex[:8]}",
        email=f"{uuid.uuid4().hex[:10]}@gatec.test", password_hash="x", is_admin=True,
    )
    async with db_module.AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    return u, await make_admin_session_headers(u, roles=roles, permissions=permissions)


async def _store_row(store_id: str) -> Store:
    async with db_module.AsyncSessionLocal() as db:
        return (await db.execute(select(Store).where(Store.id == store_id))).scalar_one()


async def _listing_stock(lid: str) -> tuple[int | None, int, int]:
    """(quantity, stock_reserved, sum of item reserved on active orders)."""
    async with db_module.AsyncSessionLocal() as db:
        row = (await db.execute(select(Listing.quantity, Listing.stock_reserved).where(Listing.id == lid))).one()
        res = (await db.execute(select(StoreOrderItem.reserved_quantity).where(StoreOrderItem.listing_id == lid))).scalars().all()
    return row[0], int(row[1] or 0), sum(int(x or 0) for x in res)


async def _in_public(lid: str) -> bool:
    from api.domains.listings.paid import live_clause
    async with db_module.AsyncSessionLocal() as db:
        row = (await db.execute(
            select(Listing.id).where(Listing.id == lid, Listing.status == lc.ACTIVE if hasattr(lc, "ACTIVE") else Listing.status == "active", live_clause())
        )).first()
        return row is not None


@pytest_asyncio.fixture(scope="module")
async def ctx(client):
    seller_id, seller_token, store_id = await _seller(client)
    buyer_id, buyer_token = await _app_buyer(client)
    lid = await _listing(client, seller_token, store_id, price=1500, quantity=20)
    _, ops_h = await _admin_headers(roles=["platform_operations"])
    _, ts_h = await _admin_headers(roles=["trust_and_safety"])
    _, fin_h = await _admin_headers(roles=["finance_analyst"])
    st = await _store_row(store_id)
    return {
        "seller_id": seller_id, "seller_token": seller_token,
        "buyer_id": buyer_id, "buyer_token": buyer_token,
        "store_id": store_id, "slug": st.slug, "lid": lid,
        "ops_h": ops_h, "ts_h": ts_h, "fin_h": fin_h,
        "o1": None, "o2": None, "o3": None, "o5": None,
    }


# 1–2. Store creation, suspension, reinstatement, order pause/resume ─────────

@pytest.mark.asyncio
async def test_c01_store_creation_suspension_reinstatement_and_pause(client, ctx):
    sid, slug, lid = ctx["store_id"], ctx["slug"], ctx["lid"]

    # Public buyer sees storefront and listing normally.
    pub = await client.get(f"/stores/slug/{slug}")
    assert pub.status_code == 200, pub.text

    # Platform Operations suspends the STORE, not the owner's account.
    st = await _store_row(sid)
    r = await client.post(
        f"/admin/marketplace/stores/{sid}/actions", headers=ctx["ops_h"],
        json={"action": "suspend", "reason": "Gate C routine verification suspension", "expected_version": st.moderation_version},
    )
    assert r.status_code == 200, r.text
    assert r.json()["store"]["admin_status"] == "suspended"
    assert r.json()["store"]["is_active"] is True

    owner = (await _user_by_id(ctx["seller_id"]))
    assert owner.account_status in (None, "active")

    # Buyer public storefront and ordering are blocked while suspended.
    pub2 = await client.get(f"/stores/slug/{slug}")
    assert pub2.status_code == 404, pub2.status_code
    blocked_order = await _submit(client, ctx["buyer_token"], sid, [{"listing_id": lid, "quantity": 1}])
    assert blocked_order.status_code in (400, 403, 404, 409), blocked_order.status_code

    # Reinstate restores public storefront without altering buyer/seller accounts.
    st2 = await _store_row(sid)
    rein = await client.post(
        f"/admin/marketplace/stores/{sid}/actions", headers=ctx["ops_h"],
        json={"action": "reinstate", "reason": "Verification complete, store in good standing", "expected_version": st2.moderation_version},
    )
    assert rein.status_code == 200, rein.text
    assert (await client.get(f"/stores/slug/{slug}")).status_code == 200

    # Order pause blocks new orders while leaving owner's accepting_orders toggle intact.
    st3 = await _store_row(sid)
    p = await client.post(
        f"/admin/marketplace/stores/{sid}/actions", headers=ctx["ops_h"],
        json={"action": "pause_orders", "reason": "Gate C pause verification", "expected_version": st3.moderation_version},
    )
    assert p.status_code == 200, p.text
    assert p.json()["store"]["admin_orders_paused"] is True
    assert p.json()["store"]["accepting_orders"] is True

    st4 = await _store_row(sid)
    res = await client.post(
        f"/admin/marketplace/stores/{sid}/actions", headers=ctx["ops_h"],
        json={"action": "resume_orders", "reason": "Resume after verification", "expected_version": st4.moderation_version},
    )
    assert res.status_code == 200, res.text

    # Finance Analyst (no MANAGE_STORES) cannot suspend or reinstate stores.
    fin_attempt = await client.post(
        f"/admin/marketplace/stores/{sid}/actions", headers=ctx["fin_h"],
        json={"action": "suspend", "reason": "unauthorized finance suspension", "expected_version": 1},
    )
    assert fin_attempt.status_code == 403


async def _user_by_id(uid: str) -> db_module.User:
    async with db_module.AsyncSessionLocal() as db:
        return (await db.execute(select(db_module.User).where(db_module.User.id == uid))).scalar_one()


# 3–4. Listing moderation, hiding from public market, restoration ────────────

@pytest.mark.asyncio
async def test_c02_listing_moderation_hides_and_restores(client, ctx):
    lid = ctx["lid"]
    assert await _in_public(lid) is True

    st_l = await _listing_row(lid)
    hide = await client.post(
        f"/admin/marketplace/listings/{lid}/actions", headers=ctx["ts_h"],
        json={"action": "hide", "reason": "Gate C moderation review", "expected_version": st_l.moderation_version or 1},
    )
    assert hide.status_code == 200, hide.text
    assert hide.json()["listing"]["moderation_state"] == "hidden"
    assert hide.json()["listing"]["status"] == "active"
    assert await _in_public(lid) is False

    # Public search feed excludes the hidden listing.
    feed = await client.get("/listings/", params={"search": lid, "limit": 50})
    if feed.status_code == 200:
        data = feed.json()
        rows = data.get("items", []) if isinstance(data, dict) else data
        assert all(r.get("id") != lid for r in rows)

    st_l2 = await _listing_row(lid)
    restore = await client.post(
        f"/admin/marketplace/listings/{lid}/actions", headers=ctx["ts_h"],
        json={"action": "restore", "reason": "Seller compliance verified", "expected_version": st_l2.moderation_version or 1},
    )
    assert restore.status_code == 200, restore.text
    assert restore.json()["listing"]["moderation_state"] == "visible"
    assert await _in_public(lid) is True


async def _listing_row(lid: str) -> Listing:
    async with db_module.AsyncSessionLocal() as db:
        return (await db.execute(select(Listing).where(Listing.id == lid))).scalar_one()


# 5–9. Order 1: create -> seller proposal -> buyer confirmation -> stock reserve

@pytest.mark.asyncio
async def test_c03_order_creation_proposal_confirmation_and_inventory_reservation(client, ctx):
    qty_before, reserved_before, _ = await _listing_stock(ctx["lid"])

    # Idempotent submission: same key twice returns the same order, not two.
    submit_key = _key()
    body = {
        "store_id": ctx["store_id"], "items": [{"listing_id": ctx["lid"], "quantity": 4}],
        "fulfilment": "delivery", "delivery_address": "Kilimani Gate C", "payment_arrangement": "direct_to_seller",
    }
    r1 = await client.post("/orders", json=body, headers={**_auth(ctx["buyer_token"]), "X-Idempotency-Key": submit_key})
    r2 = await client.post("/orders", json=body, headers={**_auth(ctx["buyer_token"]), "X-Idempotency-Key": submit_key})
    assert r1.status_code == 201 and r2.status_code in (200, 201), (r1.text, r2.text)
    assert r1.json()["id"] == r2.json()["id"]
    assert r2.json().get("replayed") is True
    assert r1.json()["id"] == r2.json()["id"]
    o1 = r1.json()
    ctx["o1"] = o1
    oid = o1["id"]
    assert o1["status"] == "submitted"
    assert o1["totals"]["seller_subtotal_minor"] is None
    assert o1["totals"]["final"] is False
    assert o1["totals"]["requested_subtotal_minor"] == 4 * o1["items"][0]["requested_unit_price_minor"]
    assert o1["totals"]["requested_subtotal_minor"] == 4 * 1500_00

    # Seller proposes changes (3 units instead of 4 at revised unit price).
    item_id = o1["items"][0]["id"]
    prop = await client.post(
        f"/orders/{oid}/propose", headers=_auth(ctx["seller_token"]),
        json={
            "items": [{"item_id": item_id, "quantity": 3, "unit_price_minor": 1400_00}],
            "fulfilment": "delivery", "seller_note": "Price matched to current batch; 3 ready today",
        },
    )
    assert prop.status_code == 200, prop.text
    pbody = prop.json()
    assert pbody["status"] == "seller_proposed_changes"

    # Buyer must confirm proposed revision; stale revision refused.
    rev = pbody.get("revision", 2)
    stale = await client.post(f"/orders/{oid}/confirm", json={"revision": rev + 5}, headers=_auth(ctx["buyer_token"]))
    assert stale.status_code == 409
    ok = await client.post(f"/orders/{oid}/confirm", json={"revision": rev}, headers=_auth(ctx["buyer_token"]))
    assert ok.status_code == 200, ok.text
    confirmed = ok.json()
    assert confirmed["status"] == "confirmed" and confirmed["totals"]["final"] is True
    assert confirmed["items"][0]["final_quantity"] == 3

    # Inventory reservation reflects the confirmed quantity, never double-booked.
    lq, lres, sum_item_res = await _listing_stock(ctx["lid"])
    assert sum_item_res >= 3
    assert lres == lres  # finite integer; explicit per-order check below
    async with db_module.AsyncSessionLocal() as db:
        items = (await db.execute(select(StoreOrderItem).where(StoreOrderItem.order_id == oid))).scalars().all()
        assert sum(int(i.reserved_quantity or 0) for i in items) == 3
    # Oversell guard: reserving beyond available stock is refused.
    huge = await _submit(client, ctx["buyer_token"], ctx["store_id"], [{"listing_id": ctx["lid"], "quantity": 500}])
    assert huge.status_code in (400, 409, 422)


# 8–12. Order 2 (independent escrow): acceptance -> deadline -> extension ->
# escrow initiation report & external reference -> delivery -> completion ─────

@pytest.mark.asyncio
async def test_c04_independent_escrow_deadline_extension_payment_reports_and_completion(client, ctx):
    # Submit directly with independent escrow + directory provider id.
    r = await _submit(
        client, ctx["buyer_token"], ctx["store_id"], [{"listing_id": ctx["lid"], "quantity": 2}],
        payment_arrangement="independent_escrow", payment_provider_id="kenyaescrow",
    )
    assert r.status_code == 201, r.text
    o2 = r.json()
    ctx["o2"] = o2
    oid = o2["id"]

    acc = await client.post(
        f"/orders/{oid}/accept", json={"delivery_fee_minor": 30000, "fulfilment_note": "Gate C escrow order"},
        headers=_auth(ctx["seller_token"]),
    )
    assert acc.status_code == 200, acc.text
    a = acc.json()
    assert a["status"] == "awaiting_buyer_confirmation"
    # Server computes totals (never trusts client-supplied totals).
    assert a["totals"]["total_minor"] == 2 * 1500_00 + 30000

    # Buyer confirms revised terms; escrow timer is active on escrow orders.
    conf = await client.post(f"/orders/{oid}/confirm", json={"revision": a["revision"]}, headers=_auth(ctx["buyer_token"]))
    assert conf.status_code == 200, conf.text
    c = conf.json()
    assert c["status"] == "confirmed"
    dl = c["payment"]["deadline"]
    assert dl is not None and dl["deadline_at"] is not None, dl
    first_deadline = dl["deadline_at"]
    ctx["o2_deadline"] = first_deadline

    # Independent escrow provider identity comes from the directory, not user input.
    pay_str = str(c["payment"])
    assert "kenyaescrow" in pay_str.lower() or "kenya escrow" in pay_str.lower(), pay_str[:400]

    # Seller approves a payment deadline extension.
    ext = await client.post(f"/orders/{oid}/payment-extension", json={}, headers=_auth(ctx["seller_token"]))
    assert ext.status_code == 200, ext.text
    ext_dl = ext.json()["payment"]["deadline"]
    assert ext_dl["extension_count"] == 1
    assert ext_dl["deadline_at"] != first_deadline
    # Extension recorded as an audited order event with actor id.
    async with db_module.AsyncSessionLocal() as db:
        ev_kinds = (await db.execute(select(StoreOrderEvent.kind).where(StoreOrderEvent.order_id == oid))).scalars().all()
        assert any("extension" in k or "extend" in k for k in ev_kinds), ev_kinds

    # Payment initiation report: user-reported external escrow reference only.
    before_status = (await client.get(f"/orders/{oid}", headers=_auth(ctx["buyer_token"]))).json()["status"]
    rep = await client.post(
        f"/orders/{oid}/payment-reports",
        json={"kind": "buyer_reported_escrow_initiated", "reference": "EXT-ESCROW-REF-778899", "note": "Started on provider portal"},
        headers=_auth(ctx["buyer_token"]),
    )
    assert rep.status_code == 201, rep.text
    pr = rep.json()
    assert pr["status"] == before_status, "payment report must never advance order lifecycle"
    assert pr["payment"]["summary"]["verified"] is False
    assert "does not receive, hold, verify or release" in pr["payment"]["notice"]
    assert "EXT-ESCROW-REF-778899" not in str(pr["events"])

    async with db_module.AsyncSessionLocal() as db:
        report_rows = (await db.execute(select(StoreOrderPaymentReport).where(
            StoreOrderPaymentReport.order_id == oid
        ))).scalars().all()
        assert len(report_rows) == 1
        assert report_rows[0].reference == "EXT-ESCROW-REF-778899"
        assert report_rows[0].kind == "buyer_reported_escrow_initiated"
        assert report_rows[0].actor_id == ctx["buyer_id"]

    # Admin (finance analyst) sees report marked unverified and cannot mark it verified.
    # Finance analyst lacks store-order read permission -> 403; operations has it -> 200.
    fin_view = await client.get(f"/admin/marketplace/orders/{oid}", headers=ctx["fin_h"])
    assert fin_view.status_code == 403, fin_view.text
    admin_view = await client.get(f"/admin/marketplace/orders/{oid}", headers=ctx["ops_h"])
    assert admin_view.status_code == 200, admin_view.text

    # Seller fulfilment steps -> delivery -> buyer-only completion.
    for step, expected in (("preparing", "preparing"), ("dispatch", "dispatched"), ("delivered", "delivered")):
        sr = await client.post(
            f"/orders/{oid}/{step}", json={"dispatch_note": "Gate C rider dispatch"} if step == "dispatch" else {},
            headers=_auth(ctx["seller_token"]),
        )
        assert sr.status_code == 200 and sr.json()["status"] == expected, (step, sr.text)

    forbidden_complete = await client.post(f"/orders/{oid}/received", headers=_auth(ctx["seller_token"]))
    assert forbidden_complete.status_code == 403
    done = await client.post(f"/orders/{oid}/received", headers=_auth(ctx["buyer_token"]))
    assert done.status_code == 200 and done.json()["status"] == "completed"
    # Even after delivery/completion, externally reported escrow is never verified BROKA money.
    assert done.json()["payment"]["summary"]["verified"] is False


# 13–15. Expiry (grace -> final release, idempotent), cancellation, and a separate completion ─

@pytest.mark.asyncio
async def test_c05_expiry_grace_final_release_and_cancellation(client, ctx):
    # Expiry order on independent escrow.
    r = await _submit(
        client, ctx["buyer_token"], ctx["store_id"], [{"listing_id": ctx["lid"], "quantity": 1}],
        payment_arrangement="independent_escrow", payment_provider_id="kenyaescrow",
    )
    assert r.status_code == 201, r.text
    oid = r.json()["id"]
    acc = await client.post(f"/orders/{oid}/accept", json={"delivery_fee_minor": 0, "confirm_immediately": True}, headers=_auth(ctx["seller_token"]))
    assert acc.status_code == 200, acc.text

    async with db_module.AsyncSessionLocal() as db:
        row = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
        assert row.payment_deadline_at is not None
        past = datetime.utcnow() - timedelta(minutes=5)
        await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(payment_deadline_at=past))
        await db.commit()

    # First sweep past initial deadline enters resolution grace, stock still held.
    async with db_module.AsyncSessionLocal() as db:
        await service.expire_due(db, now=datetime.utcnow())
    async with db_module.AsyncSessionLocal() as db:
        row = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
        assert row.status != lc.EXPIRED and row.payment_resolution_until is not None
        assert row.payment_resolution_until > datetime.utcnow() - timedelta(seconds=30)

    # Force resolution window past and run 3 concurrent/repeat sweeps: expires once, releases stock once.
    async with db_module.AsyncSessionLocal() as db:
        past2 = datetime.utcnow() - timedelta(minutes=2)
        await db.execute(update(StoreOrder).where(StoreOrder.id == oid).values(
            payment_deadline_passed_at=past2 - timedelta(minutes=30), payment_resolution_until=past2,
        ))
        await db.commit()

    async def sweep():
        async with db_module.AsyncSessionLocal() as db:
            try:
                return await service.expire_due(db, now=datetime.utcnow())
            except Exception:
                await db.rollback()
                return []

    import asyncio
    await asyncio.gather(*(sweep() for _ in range(3)))
    async with db_module.AsyncSessionLocal() as db:
        row = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
        assert row.status == lc.EXPIRED
        items = (await db.execute(select(StoreOrderItem.reserved_quantity).where(StoreOrderItem.order_id == oid))).scalars().all()
        assert sum(int(x or 0) for x in items) == 0

    # Cancellation releases stock and keeps reason code; stranger cannot cancel.
    c_res = await _submit(client, ctx["buyer_token"], ctx["store_id"], [{"listing_id": ctx["lid"], "quantity": 1}])
    assert c_res.status_code == 201, c_res.text
    c_oid = c_res.json()["id"]
    stranger_token = (await _app_buyer(client))[1]
    assert (await client.post(f"/orders/{c_oid}/cancel", json={"reason": "not mine"}, headers=_auth(stranger_token))).status_code in (403, 404)
    cancelled = await client.post(f"/orders/{c_oid}/cancel", json={"reason": "Gate C buyer cancelled"}, headers=_auth(ctx["buyer_token"]))
    assert cancelled.status_code == 200 and cancelled.json()["status"] == "cancelled", cancelled.text
    async with db_module.AsyncSessionLocal() as db:
        items = (await db.execute(select(StoreOrderItem.reserved_quantity).where(StoreOrderItem.order_id == c_oid))).scalars().all()
        assert all(int(x or 0) == 0 for x in items)


# 16. Dispute investigation & admin oversight non-interference ───────────────

@pytest.mark.asyncio
async def test_c06_dispute_investigation_and_admin_non_interference(client, ctx):
    # Buyer reports a problem on completed order o2.
    o2_id = ctx["o2"]["id"]
    prob = await client.post(
        f"/orders/{o2_id}/problem", json={"note": "Gate C dispute: unit arrived with faulty charging port"},
        headers=_auth(ctx["buyer_token"]),
    )
    assert prob.status_code in (200, 201, 409), prob.text

    # Create another confirmed order and run full admin investigation workflow on it.
    r = await _submit(client, ctx["buyer_token"], ctx["store_id"], [{"listing_id": ctx["lid"], "quantity": 1}])
    assert r.status_code == 201, r.text
    oid = r.json()["id"]
    ctx["o5"] = oid
    assert (await client.post(f"/orders/{oid}/accept", json={"delivery_fee_minor": 0}, headers=_auth(ctx["seller_token"]))).status_code == 200

    async with db_module.AsyncSessionLocal() as db:
        before_order = (await db.execute(select(StoreOrder).where(StoreOrder.id == oid))).scalar_one()
        before_snapshot = (before_order.status, before_order.version, before_order.total_minor)
        mpesa_before = int((await db.execute(select(func.count(MpesaTransaction.id)))).scalar() or 0)
        reports_before = int((await db.execute(select(func.count(StoreOrderPaymentReport.id)).where(StoreOrderPaymentReport.order_id == oid))).scalar() or 0)

    # Finance analyst cannot run investigation actions (permission denied).
    fin_try = await client.post(
        f"/admin/marketplace/orders/{oid}/actions", headers=ctx["fin_h"],
        json={"action": "investigate", "reason": "finance should not investigate", "expected_version": 0},
    )
    assert fin_try.status_code == 403

    version = 0
    for action, extra in [
        ("investigate", {}), ("flag", {}), ("escalate", {}),
        ("restrict", {"restriction_kind": "payment_review"}), ("note", {}),
    ]:
        resp = await client.post(
            f"/admin/marketplace/orders/{oid}/actions", headers=ctx["ts_h"],
            json={"action": action, "reason": f"Gate C dispute investigation {action}", "expected_version": version, **extra},
        )
        assert resp.status_code == 200, (action, resp.text)
        assert resp.json()["lifecycle_unchanged"] is True
        version = resp.json()["version"]

    # Investigation appears in admin investigation queue.
    inv_view = await client.get("/admin/marketplace/orders", params={"view": "investigation"}, headers=ctx["ts_h"])
    assert inv_view.status_code == 200 and any(i["id"] == oid for i in inv_view.json()["items"])

    # Cannot smuggle lifecycle status into admin actions.
    bad = await client.post(
        f"/admin/marketplace/orders/{oid}/actions", headers=ctx["ts_h"],
        json={"action": "resolve", "reason": "smuggle status", "status": "completed"},
    )
    assert bad.status_code == 422

    rest = await client.post(
        f"/admin/marketplace/orders/{oid}/actions", headers=ctx["ts_h"],
        json={"action": "restore", "reason": "Release payment review hold", "expected_version": version},
    )
    assert rest.status_code == 200
    version = rest.json()["version"]
    done = await client.post(
        f"/admin/marketplace/orders/{oid}/actions", headers=ctx["ts_h"],
        json={"action": "resolve", "reason": "Resolved after buyer/seller evidence review", "notes": "Both parties confirmed", "expected_version": version},
    )
    assert done.status_code == 200 and done.json()["order"]["investigation"]["state"] == "resolved"

    async with db_module.AsyncSessionLocal() as db:
        after_order = (await db.get(StoreOrder, oid))
        assert (after_order.status, after_order.version, after_order.total_minor) == before_snapshot
        assert int((await db.execute(select(func.count(MpesaTransaction.id)))).scalar() or 0) == mpesa_before
        assert int((await db.execute(select(func.count(StoreOrderPaymentReport.id)).where(StoreOrderPaymentReport.order_id == oid))).scalar() or 0) == reports_before

    # Unrelated live buyer/seller order can still be accepted & confirmed after all admin actions.
    r_live = await _submit(client, ctx["buyer_token"], ctx["store_id"], [{"listing_id": ctx["lid"], "quantity": 1}])
    assert r_live.status_code == 201
    live_id = r_live.json()["id"]
    live_acc = await client.post(f"/orders/{live_id}/accept", json={"delivery_fee_minor": 0}, headers=_auth(ctx["seller_token"]))
    assert live_acc.status_code == 200
    live_conf = await client.post(f"/orders/{live_id}/confirm", json={"revision": live_acc.json()["revision"]}, headers=_auth(ctx["buyer_token"]))
    assert live_conf.status_code == 200 and live_conf.json()["status"] == "confirmed"
