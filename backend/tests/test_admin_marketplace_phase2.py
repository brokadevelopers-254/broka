"""Phase 2 - marketplace administration (stores, listings, orders, featured).

Runs against the real FastAPI app on an isolated SQLite database and verifies:
  * store suspension / order pause / reinstatement are distinct from the
    owner's account status and from the owner's own store toggles, and that
    buyers stop seeing a suspended store and cannot submit orders to it;
  * listing visibility controls / temporary restrictions / restoration work
    through `live_clause()` and keep a history, never rewriting Listing.status;
  * editorial featured placements have dates, reasons and history and never
    touch popularity metrics (views);
  * order control-centre views, full detail and investigation actions, with
    hard proof that lifecycle status, stock and payment state never change;
  * unified investigation search and existing escrow-provider admin routes.
"""
from __future__ import annotations

import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from fastapi import HTTPException
from httpx import ASGITransport, AsyncClient
from sqlalchemy import func, select

from api.core.guest_scope import access_claims
from api.core.permissions import Permission
from api.database import (
    AuditLog, AsyncSessionLocal, Listing, ListingStatus, User, init_db, reset_engine,
)
from api.models.account_moderation import AccountModerationEvent
from api.models.admin_governance import (
    AdminSecurityProfile, AdminUserPermission, AdminUserRole, AdminRole,
)
from api.models.store import Store
from api.models.store_order import (
    StoreOrder, StoreOrderItem, StoreOrderPayment, StoreOrderPaymentReport,
)
from api.models.user_activity import UserSession
from api.security import create_access_token, hash_password
from main import app

PASSWORD = "correct-horse-battery-9"


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_admin_marketplace_phase2.db"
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


async def _user(*, admin: bool = False) -> User:
    tag = uuid.uuid4().hex[:12]
    user = User(
        name=f"Trader {tag}",
        phone=f"+2547{tag[:9]}",
        email=f"{tag}@phase2.test",
        password_hash=hash_password(PASSWORD),
        is_admin=admin,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _admin_headers(user: User, *, roles: tuple[str, ...] = ("super_admin",), permissions: tuple[Permission, ...] = (), reauth: bool = True) -> dict[str, str]:
    async with AsyncSessionLocal() as db:
        for slug in roles:
            role = (await db.execute(select(AdminRole).where(AdminRole.slug == slug))).scalar_one()
            existing = (await db.execute(
                select(AdminUserRole).where(AdminUserRole.user_id == user.id, AdminUserRole.role_id == role.id)
            )).scalar_one_or_none()
            if existing is None:
                db.add(AdminUserRole(user_id=user.id, role_id=role.id, assigned_by="test", assigned_at=datetime.utcnow()))
        for p in permissions:
            db.add(AdminUserPermission(user_id=user.id, permission=p.value, granted_by="test", granted_at=datetime.utcnow()))
        prof = (await db.execute(select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id))).scalar_one_or_none()
        if prof is None:
            prof = AdminSecurityProfile(user_id=user.id)
            db.add(prof)
        prof.mfa_enabled = True
        from api.core.secrets_crypto import encrypt_secret
        from api.core.totp import generate_totp_secret
        if not prof.totp_secret_enc:
            prof.totp_secret_enc = encrypt_secret(generate_totp_secret())
        now = datetime.utcnow()
        session = UserSession(
            id=str(uuid.uuid4()), user_id=user.id, started_at=now, last_active_at=now,
            mfa_verified_at=now, reauthenticated_at=(now if reauth else None),
            device_label="pytest", ip_address="127.0.0.1",
        )
        db.add(session)
        await db.commit()
        return {"Authorization": f"Bearer {create_access_token(access_claims(user.id, session.id, is_guest=False))}"}


async def _store(owner: User, *, name: str | None = None, slug: str | None = None, accepting_orders: bool = True) -> Store:
    tag = uuid.uuid4().hex[:8]
    store = Store(
        owner_id=owner.id, name=name or f"Shop {tag}", slug=slug or f"shop-{tag}",
        category="Electronics", county="Nairobi", subcounty="Westlands",
        store_type="physical", is_active=True, accepting_orders=accepting_orders,
        moderation_version=1,
    )
    async with AsyncSessionLocal() as db:
        db.add(store)
        await db.commit()
        await db.refresh(store)
    return store


async def _listing(seller: User, *, store_id: str | None = None, name: str | None = None) -> Listing:
    listing = Listing(
        seller_id=seller.id, name=name or f"Phone {uuid.uuid4().hex[:6]}",
        description="A clean phone", category="Electronics", price=15000,
        lat=-1.29, lng=36.82, location_name="Westlands, Nairobi",
        listing_type="direct", status=ListingStatus.active, views=42,
        store_id=store_id, moderation_version=1,
    )
    async with AsyncSessionLocal() as db:
        db.add(listing)
        await db.commit()
        await db.refresh(listing)
    return listing


async def _order(store: Store, seller: User, buyer: User, *, status: str = "submitted") -> StoreOrder:
    order = StoreOrder(
        reference=f"BK-{uuid.uuid4().hex[:8].upper()}", store_id=store.id,
        seller_id=seller.id, buyer_id=buyer.id, status=status, currency="KES",
        requested_subtotal_minor=1500000, total_minor=1500000 if status != "submitted" else None,
        requested_fulfilment="delivery", fulfilment="delivery",
        idempotency_key=uuid.uuid4().hex, request_fingerprint="fp" + uuid.uuid4().hex[:10],
        version=1, revision=1,
    )
    async with AsyncSessionLocal() as db:
        db.add(order)
        await db.flush()
        db.add(StoreOrderItem(
            order_id=order.id, listing_id=(await db.scalar(select(Listing.id).where(Listing.store_id == store.id).limit(1))) or (await _new_listing_id(db, seller, store)),
            name="Phone", price_unit="piece", position=0,
            requested_quantity=1, requested_unit_price_minor=1500000,
            reserved_quantity=0, deducted_quantity=0, stock_state="none",
        ))
        await db.commit()
        await db.refresh(order)
    return order


async def _new_listing_id(db, seller: User, store: Store) -> str:
    l = Listing(
        seller_id=seller.id, name="Order item phone", category="Electronics", price=15000,
        lat=-1.29, lng=36.82, listing_type="direct", status=ListingStatus.active,
    )
    db.add(l)
    await db.flush()
    return l.id


# ── Stores ──────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_store_suspension_distinct_from_owner_account(client):
    owner = await _user()
    store = await _store(owner, name="Sunbird Electronics")
    admin = await _user(admin=True)
    headers = await _admin_headers(admin)

    r = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=headers,
        json={"action": "suspend", "reason": "Repeated counterfeit complaints", "expected_version": 1},
    )
    assert r.status_code == 200, r.text
    assert r.json()["store"]["admin_status"] == "suspended"
    assert r.json()["store"]["is_active"] is True

    async with AsyncSessionLocal() as db:
        fresh_owner = await db.get(User, owner.id)
        fresh_store = await db.get(Store, store.id)
        assert fresh_owner.account_status in (None, "active")
        assert fresh_store.is_active is True
        assert (fresh_store.moderation_version or 1) >= 2

    # Public storefront is gone for buyers; owner's own link still works.
    public = await client.get(f"/stores/slug/{store.slug}")
    assert public.status_code == 404, public.text
    directory = await client.get("/stores", params={"search": "Sunbird Electronics"})
    if directory.status_code == 200:
        body = directory.json()
        rows = body if isinstance(body, list) else body.get("items", [])
        assert "Sunbird Electronics" not in [s.get("name") for s in rows]

    # Account moderation history has no row for the owner: store suspension is not an account sanction.
    async with AsyncSessionLocal() as db:
        count = int((await db.execute(
            select(func.count(AccountModerationEvent.id)).where(AccountModerationEvent.user_id == owner.id)
        )).scalar() or 0)
        assert count == 0

    # Store-level suspension never auto-resolves on its own when it has no expiry.
    listed = await client.get("/admin/marketplace/stores", params={"status": "suspended", "search": "Sunbird"}, headers=headers)
    assert listed.status_code == 200
    assert any(i["id"] == store.id for i in listed.json()["items"])

    # Stale version refused.
    stale = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=headers,
        json={"action": "reinstate", "reason": "Should fail stale", "expected_version": 1},
    )
    assert stale.status_code == 409

    reinstate = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=headers,
        json={"action": "reinstate", "reason": "Owner resolved complaints", "expected_version": r.json()["version"]},
    )
    assert reinstate.status_code == 200, reinstate.text
    assert reinstate.json()["store"]["admin_status"] == "active"
    assert reinstate.json()["detail"]["moderation_history"]

    # Owner account status never moved.
    async with AsyncSessionLocal() as db:
        assert (await db.get(User, owner.id)).account_status in (None, "active")


@pytest.mark.asyncio
async def test_store_order_pause_blocks_orders_and_resume_restores(client):
    owner = await _user()
    store = await _store(owner)
    admin = await _user(admin=True)
    headers = await _admin_headers(admin)

    pause = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=headers,
        json={"action": "pause_orders", "reason": "Owner requested temporary closure for audit", "expected_version": 1},
    )
    assert pause.status_code == 200, pause.text
    assert pause.json()["store"]["admin_orders_paused"] is True
    assert pause.json()["store"]["accepting_orders"] is True  # owner's own toggle untouched

    from api.domains.store_orders.service import _orderable_store
    async with AsyncSessionLocal() as db:
        with pytest.raises(HTTPException) as exc:
            await _orderable_store(db, store.id)
        assert exc.value.status_code == 409

    detail = await client.get(f"/admin/marketplace/stores/{store.id}", headers=headers)
    assert detail.status_code == 200
    assert "orders_paused" in detail.json()["store"]["signals"]

    resume = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=headers,
        json={"action": "resume_orders", "reason": "Resuming normal operations", "expected_version": pause.json()["version"]},
    )
    assert resume.status_code == 200
    async with AsyncSessionLocal() as db:
        s = await _orderable_store(db, store.id)
        assert s.id == store.id


@pytest.mark.asyncio
async def test_store_mutations_require_reauth_and_permission(client):
    owner = await _user()
    store = await _store(owner)
    admin = await _user(admin=True)
    stale_reauth = await _admin_headers(admin, reauth=False)
    r = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=stale_reauth,
        json={"action": "suspend", "reason": "Needs reauth", "expected_version": 1},
    )
    assert r.status_code == 403
    assert r.headers.get("x-error-code") == "REAUTH_REQUIRED"

    # View-only admin cannot suspend.
    viewer = await _user(admin=True)
    vh = await _admin_headers(viewer, roles=(), permissions=(Permission.VIEW_STORES,))
    denied = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=vh,
        json={"action": "pause_orders", "reason": "Should be refused", "expected_version": 1},
    )
    assert denied.status_code == 403


# ── Listings ────────────────────────────────────────────────────────────────

async def _in_public_clause(listing_id: str) -> bool:
    from api.domains.listings.paid import live_clause
    async with AsyncSessionLocal() as db:
        row = (await db.execute(
            select(Listing.id).where(Listing.id == listing_id, Listing.status == ListingStatus.active, live_clause())
        )).first()
        return row is not None


@pytest.mark.asyncio
async def test_listing_visibility_restriction_restore_and_history(client):
    seller = await _user()
    listing = await _listing(seller)
    admin = await _user(admin=True)
    headers = await _admin_headers(admin)

    assert await _in_public_clause(listing.id) is True

    hide = await client.post(
        f"/admin/marketplace/listings/{listing.id}/actions", headers=headers,
        json={"action": "hide", "reason": "Misleading product images", "expected_version": 1},
    )
    assert hide.status_code == 200, hide.text
    assert hide.json()["listing"]["moderation_state"] == "hidden"
    assert hide.json()["listing"]["status"] == "active"  # lifecycle untouched
    assert await _in_public_clause(listing.id) is False

    restore = await client.post(
        f"/admin/marketplace/listings/{listing.id}/actions", headers=headers,
        json={"action": "restore", "reason": "Seller supplied corrected photos", "expected_version": 2},
    )
    assert restore.status_code == 200, restore.text
    assert restore.json()["listing"]["moderation_state"] == "visible"
    assert await _in_public_clause(listing.id) is True

    until = (datetime.utcnow() + timedelta(hours=6)).isoformat() + "Z"
    restrict = await client.post(
        f"/admin/marketplace/listings/{listing.id}/actions", headers=headers,
        json={"action": "restrict", "reason": "Pending category audit", "expected_version": 3, "restricted_until": until},
    )
    assert restrict.status_code == 200, restrict.text
    assert restrict.json()["listing"]["moderation_state"] == "restricted"
    assert await _in_public_clause(listing.id) is False

    # Past its clock it lifts itself via sync_state.
    async with AsyncSessionLocal() as db:
        l = await db.get(Listing, listing.id)
        l.restricted_until = datetime.utcnow() - timedelta(minutes=1)
        await db.commit()
    assert await _in_public_clause(listing.id) is True

    detail = await client.get(f"/admin/marketplace/listings/{listing.id}", headers=headers)
    assert detail.status_code == 200
    actions = [h["action"] for h in detail.json()["moderation_history"]]
    assert {"hide", "restore", "restrict", "restriction_expired"}.issubset(set(actions))

    # Repeat-offender listing for the seller.
    l2 = await _listing(seller)
    await client.post(
        f"/admin/marketplace/listings/{l2.id}/actions", headers=headers,
        json={"action": "hide", "reason": "Repeat misleading listing", "expected_version": 1},
    )
    offenders = await client.get("/admin/marketplace/listings/repeat-offenders", headers=headers, params={"window_days": 365})
    assert offenders.status_code == 200
    assert any(o["seller"]["id"] == seller.id for o in offenders.json()["items"])


@pytest.mark.asyncio
async def test_featured_placement_never_alters_popularity_metrics(client):
    seller = await _user()
    listing = await _listing(seller)
    admin = await _user(admin=True)
    headers = await _admin_headers(admin)

    expiry = (datetime.utcnow() + timedelta(days=3)).isoformat() + "Z"
    create = await client.post(
        "/admin/marketplace/featured", headers=headers,
        json={"listing_id": listing.id, "expires_at": expiry, "reason": "Editorial feature of new arrivals"},
    )
    assert create.status_code == 201, create.text
    pid = create.json()["placement"]["id"]
    assert create.json()["placement"]["status"] == "active"

    async with AsyncSessionLocal() as db:
        l = await db.get(Listing, listing.id)
        assert l.is_featured is True
        assert l.featured_until is not None
        assert l.views == 42  # popularity metrics untouched
        # Regression: audit row must reference the real placement PK, not "None".
        audit_row = (await db.execute(
            select(AuditLog).where(
                AuditLog.action == "featured_placement_created",
                AuditLog.resource_id == pid,
            )
        )).scalars().first()
        assert audit_row is not None

    listed = await client.get("/admin/marketplace/featured", headers=headers)
    assert listed.status_code == 200
    assert any(i["id"] == pid for i in listed.json()["items"])
    assert "Organic ranking" in listed.json()["policy"]

    removal = await client.post(
        f"/admin/marketplace/featured/{pid}/remove", headers=headers,
        json={"reason": "No longer part of editorial focus"},
    )
    assert removal.status_code == 200, removal.text
    assert removal.json()["placement"]["status"] == "removed"
    async with AsyncSessionLocal() as db:
        l = await db.get(Listing, listing.id)
        assert l.is_featured is False
        assert l.views == 42

    # Scheduled future placement does not feature immediately.
    future_start = (datetime.utcnow() + timedelta(days=1)).isoformat() + "Z"
    future_end = (datetime.utcnow() + timedelta(days=2)).isoformat() + "Z"
    sched = await client.post(
        "/admin/marketplace/featured", headers=headers,
        json={"listing_id": listing.id, "starts_at": future_start, "expires_at": future_end, "reason": "Weekend campaign"},
    )
    assert sched.status_code == 201, sched.text
    assert sched.json()["placement"]["status"] == "scheduled"
    async with AsyncSessionLocal() as db:
        l = await db.get(Listing, listing.id)
        assert l.is_featured is False


# ── Orders control centre ───────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_order_views_detail_actions_and_invariants(client):
    owner = await _user()
    buyer = await _user()
    store = await _store(owner)
    listing = await _listing(owner, store_id=store.id)
    order = await _order(store, owner, buyer, status="submitted")
    async with AsyncSessionLocal() as db:
        db.add(StoreOrderPayment(
            order_id=order.id, arrangement="independent_escrow", provider_id="e-confirm",
            provider_name="E-Confirm", provider_url="https://e-confirm.example",
            provider_domain="e-confirm.example", selected_by=buyer.id, selected_by_role="buyer",
            selected_at=datetime.utcnow(),
        ))
        db.add(StoreOrderPaymentReport(
            order_id=order.id, kind="buyer_reported_payment_sent", actor_id=buyer.id,
            actor_role="buyer", arrangement="direct_to_seller", reference="QGH123",
            note="Sent via M-Pesa", created_at=datetime.utcnow(),
        ))
        await db.commit()

    admin = await _user(admin=True)
    headers = await _admin_headers(admin)

    v1 = await client.get("/admin/marketplace/orders", params={"view": "pending_seller_response", "search": order.reference}, headers=headers)
    assert v1.status_code == 200, v1.text
    assert any(i["id"] == order.id for i in v1.json()["items"])
    assert v1.json()["view_counts"]["pending_seller_response"] >= 1

    detail = await client.get(f"/admin/marketplace/orders/{order.id}", headers=headers)
    assert detail.status_code == 200, detail.text
    d = detail.json()
    assert d["reference"] == order.reference
    assert d["store"]["id"] == store.id
    assert d["buyer"]["id"] == buyer.id
    assert d["seller"]["id"] == owner.id
    assert len(d["items"]) >= 1
    assert d["payment"]["arrangement"] == "independent_escrow"
    assert d["payment"]["reports"][0]["reference"] == "QGH123"
    assert d["conversation"]["available"] is True  # super_admin has VIEW_ORDER_CONVERSATIONS

    # Restricted conversation view for an admin without VIEW_ORDER_CONVERSATIONS.
    limited = await _user(admin=True)
    lh = await _admin_headers(limited, roles=(), permissions=(Permission.VIEW_ORDERS, Permission.INVESTIGATE_ORDERS))
    ld = await client.get(f"/admin/marketplace/orders/{order.id}", headers=lh)
    assert ld.status_code == 200
    assert ld.json()["conversation"]["available"] is False

    async with AsyncSessionLocal() as db:
        before = await db.get(StoreOrder, order.id)
        before_snapshot = (before.status, before.version, before.total_minor)

    seq = [
        ("investigate", {}),
        ("flag", {}),
        ("escalate", {}),
        ("restrict", {"restriction_kind": "payment_review"}),
        ("note", {}),
    ]
    version = 0
    for action, extra in seq:
        payload = {"action": action, "reason": f"Phase 2 test {action}", "expected_version": version, **extra}
        resp = await client.post(f"/admin/marketplace/orders/{order.id}/actions", headers=headers, json=payload)
        assert resp.status_code == 200, (action, resp.text)
        version = resp.json()["version"]
        assert resp.json()["lifecycle_unchanged"] is True

    inv_view = await client.get("/admin/marketplace/orders", params={"view": "investigation"}, headers=headers)
    assert inv_view.status_code == 200
    assert any(i["id"] == order.id for i in inv_view.json()["items"])

    pay_view = await client.get("/admin/marketplace/orders", params={"view": "payment_problems"}, headers=headers)
    assert pay_view.status_code == 200
    assert any(i["id"] == order.id for i in pay_view.json()["items"])

    rest = await client.post(
        f"/admin/marketplace/orders/{order.id}/actions", headers=headers,
        json={"action": "restore", "reason": "Restriction lifted after review", "expected_version": version},
    )
    assert rest.status_code == 200, rest.text
    version = rest.json()["version"]

    res = await client.post(
        f"/admin/marketplace/orders/{order.id}/actions", headers=headers,
        json={"action": "resolve", "reason": "Resolved with both parties; no admin fund action", "notes": "Buyer confirmed independently", "expected_version": version},
    )
    assert res.status_code == 200, res.text
    assert res.json()["order"]["investigation"]["state"] == "resolved"

    # Lifecycle invariants unchanged; no impersonated messages, no new payment reports.
    async with AsyncSessionLocal() as db:
        after = await db.get(StoreOrder, order.id)
        assert (after.status, after.version, after.total_minor) == before_snapshot
        report_count = int((await db.execute(
            select(func.count(StoreOrderPaymentReport.id)).where(StoreOrderPaymentReport.order_id == order.id)
        )).scalar() or 0)
        assert report_count == 1
        items = list((await db.execute(select(StoreOrderItem).where(StoreOrderItem.order_id == order.id))).scalars().all())
        assert all(i.reserved_quantity == 0 and i.stock_state == "none" for i in items)

    # No order status override exists on the endpoint (extra field rejected).
    bad = await client.post(
        f"/admin/marketplace/orders/{order.id}/actions", headers=headers,
        json={"action": "resolve", "reason": "Try status override", "status": "completed"},
    )
    assert bad.status_code == 422


# ── Unified investigation + escrow providers + RBAC ─────────────────────────

@pytest.mark.asyncio
async def test_unified_investigation_and_escrow_admin(client):
    owner = await _user()
    token = uuid.uuid4().hex[:8]
    store = await _store(owner, name=f"UniqueMart {token}")
    listing = await _listing(owner, store_id=store.id, name=f"UniqueWidget {token}")
    order = await _order(store, owner, await _user(), status="confirmed")

    admin = await _user(admin=True)
    headers = await _admin_headers(admin)

    r = await client.get("/admin/marketplace/investigate", params={"q": token}, headers=headers)
    assert r.status_code == 200, r.text
    g = r.json()["groups"]
    assert any(s["id"] == store.id for s in g["stores"])
    assert any(l["id"] == listing.id for l in g["listings"])

    r2 = await client.get("/admin/marketplace/investigate", params={"q": order.reference}, headers=headers)
    assert r2.status_code == 200
    assert any(o["id"] == order.id for o in r2.json()["groups"]["orders"])

    # Escrow provider admin routes (existing backend, Phase 2 frontend connects to them).
    providers = await client.get("/admin/escrow-providers", headers=headers)
    assert providers.status_code == 200, providers.text
    assert isinstance(providers.json()["items"], list)

    # owner_id filter returns only that owner's shops (contextual navigation).
    other_owner_store = await _store(await _user(), name=f"OtherShop {token}")
    by_owner = await client.get("/admin/marketplace/stores", headers=headers, params={"owner_id": owner.id})
    assert by_owner.status_code == 200
    owner_ids = [i["id"] for i in by_owner.json()["items"]]
    assert store.id in owner_ids
    assert other_owner_store.id not in owner_ids

    # Bare is_admin without role grants gets nothing.
    bare = await _user(admin=True)
    bh = await _admin_headers(bare, roles=(), permissions=())
    for path in ("/admin/marketplace/stores", "/admin/marketplace/orders", "/admin/marketplace/investigate"):
        resp = await client.get(path, headers=bh, params={"q": "ab"} if "investigate" in path else {})
        assert resp.status_code == 403, (path, resp.status_code)


@pytest.mark.asyncio
async def test_escrow_provider_idempotent_create_and_two_person_status(client):
    import copy

    admin = await _user(admin=True)
    approver = await _user(admin=True)
    headers = await _admin_headers(admin, roles=("super_admin",))
    approver_headers = await _admin_headers(approver, roles=("super_admin",))
    stale_headers = await _admin_headers(admin, roles=("super_admin",), reauth=False)
    # MANAGE_ESCROW_PROVIDERS only: may draft/edit/review/submit, never approve or suspend.
    editor = await _user(admin=True)
    editor_headers = await _admin_headers(
        editor, roles=(), permissions=(Permission.MANAGE_ESCROW_PROVIDERS, Permission.VIEW_ESCROW_PROVIDERS),
    )

    listed = await client.get("/admin/escrow-providers", headers=headers)
    assert listed.status_code == 200
    domains = listed.json()["allowed_domains"]
    seed_id = listed.json()["items"][0]["id"]
    seed = await client.get(f"/admin/escrow-providers/{seed_id}", headers=headers)
    assert seed.status_code == 200
    rec = copy.deepcopy(seed.json()["record"])
    # Keep identity/pricing URLs consistent with the provider's own canonical domain.
    pid = "draft_" + uuid.uuid4().hex[:10]
    rec["id"] = pid
    rec["display_name"] = f"Draft Provider {pid[-4:]}"

    # 1. Idempotency key is mandatory and step-up reauth is enforced on create.
    no_key = await client.post("/admin/escrow-providers", headers=headers, json={"record": rec, "reason": "Adding a draft provider"})
    assert no_key.status_code == 400
    assert no_key.headers.get("x-error-code") == "IDEMPOTENCY_KEY_REQUIRED"

    # X-Idempotency-Key present so the 403 comes from reauth, not key validation.
    no_reauth = await client.post(
        "/admin/escrow-providers", headers={**stale_headers, "X-Idempotency-Key": uuid.uuid4().hex},
        json={"record": rec, "reason": "Adding a draft provider"},
    )
    assert no_reauth.status_code == 403
    assert no_reauth.headers.get("x-error-code") == "REAUTH_REQUIRED"

    key = uuid.uuid4().hex
    body = {"record": rec, "reason": "Adding a draft provider"}
    first = await client.post(
        "/admin/escrow-providers", headers={**headers, "X-Idempotency-Key": key}, json=body,
    )
    assert first.status_code == 201, first.text
    assert first.json()["record"]["status"] == "draft"
    assert first.json()["version"] == 1

    # Retry after an ambiguous timeout replays the exact stored response, no second row/revision.
    replay = await client.post(
        "/admin/escrow-providers", headers={**headers, "X-Idempotency-Key": key}, json=body,
    )
    assert replay.status_code == 201
    assert replay.headers.get("x-idempotent-replay") == "true"
    assert replay.json()["record"]["id"] == pid
    assert replay.json()["version"] == 1

    # Same key, different payload is refused with 409 conflict.
    conflict = await client.post(
        "/admin/escrow-providers", headers={**headers, "X-Idempotency-Key": key},
        json={"record": rec, "reason": "A completely different reason"},
    )
    assert conflict.status_code == 409
    assert conflict.headers.get("x-error-code") == "IDEMPOTENCY_PAYLOAD_CONFLICT"

    from api.models.escrow_provider import EscrowProviderRevision
    async with AsyncSessionLocal() as db:
        revs = (await db.execute(
            select(EscrowProviderRevision).where(EscrowProviderRevision.provider_id == pid)
        )).scalars().all()
        assert len(revs) == 1

    # Editor with MANAGE but not APPROVE can submit for review (immediate), cannot suspend.
    to_review = await client.post(
        f"/admin/escrow-providers/{pid}/status", headers=editor_headers,
        json={"status": "under_review", "reason": "Submit draft for compliance review", "expected_version": 1},
    )
    assert to_review.status_code == 200, to_review.text
    assert to_review.json()["record"]["status"] == "under_review"
    v_under_review = to_review.json()["version"]

    editor_suspend = await client.post(
        f"/admin/escrow-providers/{pid}/status", headers=editor_headers,
        json={"status": "suspended", "reason": "Trying to suspend without approval permission"},
    )
    assert editor_suspend.status_code == 403

    # Reauth required for suspending.
    stale_suspend = await client.post(
        f"/admin/escrow-providers/{pid}/status", headers=stale_headers,
        json={"status": "suspended", "reason": "Stale session suspend attempt"},
    )
    assert stale_suspend.status_code == 403
    assert stale_suspend.headers.get("x-error-code") == "REAUTH_REQUIRED"

    # Two-person staging for suspension; identical re-stage returns the same open approval.
    stage_body = {"status": "suspended", "reason": "Unverified fee claims reported by users", "expected_version": v_under_review}
    staged = await client.post(f"/admin/escrow-providers/{pid}/status", headers=headers, json=stage_body)
    assert staged.status_code == 202, staged.text
    assert staged.json()["approval_required"] is True
    ap_id = staged.json()["approval"]["id"]

    restaged = await client.post(f"/admin/escrow-providers/{pid}/status", headers=headers, json=stage_body)
    assert restaged.status_code == 202
    assert restaged.json()["approval"]["id"] == ap_id

    # Provider is NOT suspended while the approval is pending.
    still_under_review = await client.get(f"/admin/escrow-providers/{pid}", headers=headers)
    assert still_under_review.json()["record"]["status"] == "under_review"

    # Initiator cannot approve their own request.
    self_approve = await client.post(
        f"/admin/governance/approvals/{ap_id}/approve", headers=headers, json={"reason": "self"},
    )
    assert self_approve.status_code == 403
    assert self_approve.headers.get("x-error-code") == "SELF_APPROVAL_FORBIDDEN"

    # Second authorised administrator approves; status now applies and is audited.
    approved = await client.post(
        f"/admin/governance/approvals/{ap_id}/approve", headers=approver_headers, json={"reason": "Verified the complaints"},
    )
    assert approved.status_code == 200, approved.text

    after = await client.get(f"/admin/escrow-providers/{pid}", headers=headers)
    assert after.json()["record"]["status"] == "suspended"
    revisions = after.json()["revisions"]
    assert any(r["kind"] == "suspended" for r in revisions)

    from api.models.admin_governance import AdminApprovalRequest
    async with AsyncSessionLocal() as db:
        audit = (await db.execute(
            select(AuditLog).where(
                AuditLog.action == "escrow_provider_suspended",
                AuditLog.resource_id == pid,
            )
        )).scalars().first()
        assert audit is not None
        assert audit.actor_id == admin.id  # initiator recorded on domain audit
        assert approver.id in (audit.detail or "")
        ap_row = await db.get(AdminApprovalRequest, ap_id)
        assert ap_row.status == "executed"
        assert ap_row.requested_by_id == admin.id
        assert ap_row.decided_by_id == approver.id
        assert "under_review" in (ap_row.previous_state_json or "")
        assert "suspended" in (ap_row.resulting_state_json or "")
