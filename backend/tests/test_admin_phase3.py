"""Phase 3 — global search, settings, preferences, and sort/date filters.

Runs on SQLite and (via tests.postgres_plugin) PostgreSQL. Verifies that
permissions are checked live on every request, search never leaks restricted
record types or unbounded datasets, notification preferences write real
consent state and revoke browser subscriptions, and platform config exposes
no secrets.
"""
from __future__ import annotations

import json
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from api.core.guest_scope import access_claims
from api.core.permissions import Permission
from api.database import (
    AuditLog, AsyncSessionLocal, Deal, DealStatus, Listing, ListingStatus,
    MpesaStatus, MpesaTransaction, User, init_db, reset_engine,
)
from api.models.admin_governance import (
    AdminRole, AdminSecurityProfile, AdminUserPermission, AdminUserRole,
)
from api.models.dispute import CaseState, DisputeCase
from api.models.feedback import UserFeedback
from api.models.notification import NotificationConsentEvent, WebPushSubscription
from api.models.store import Store
from api.models.store_order import StoreOrder
from api.models.user_activity import UserSession
from api.security import create_access_token, hash_password
from main import app

PASSWORD = "correct-horse-battery-9"


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_admin_phase3.db"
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


async def _user(*, admin: bool = False, name: str | None = None) -> User:
    tag = uuid.uuid4().hex[:12]
    user = User(
        name=name or f"Trader {tag}",
        phone=f"+2547{tag[:9]}",
        email=f"{tag}@phase3.test",
        password_hash=hash_password(PASSWORD),
        is_admin=admin,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _admin_headers(
    user: User,
    *,
    roles: tuple[str, ...] = ("super_admin",),
    permissions: tuple[Permission, ...] = (),
    mfa_verified: bool = True,
) -> dict[str, str]:
    async with AsyncSessionLocal() as db:
        for slug in roles:
            role = (await db.execute(select(AdminRole).where(AdminRole.slug == slug))).scalar_one()
            existing = (await db.execute(
                select(AdminUserRole).where(
                    AdminUserRole.user_id == user.id, AdminUserRole.role_id == role.id
                )
            )).scalar_one_or_none()
            if existing is None:
                db.add(AdminUserRole(
                    user_id=user.id, role_id=role.id, assigned_by="test", assigned_at=datetime.utcnow(),
                ))
        for p in permissions:
            db.add(AdminUserPermission(
                user_id=user.id, permission=p.value, granted_by="test", granted_at=datetime.utcnow(),
            ))
        prof = (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
        )).scalar_one_or_none()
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
            mfa_verified_at=(now if mfa_verified else None), reauthenticated_at=now,
            device_label="pytest", ip_address="127.0.0.1",
        )
        db.add(session)
        await db.commit()
        return {"Authorization": f"Bearer {create_access_token(access_claims(user.id, session.id, is_guest=False))}"}, session.id


@pytest.mark.asyncio
async def test_global_search_permission_aware_bounded_and_live_revocation(client):
    marker = "Zq" + uuid.uuid4().hex[:7]
    owner = await _user(admin=False, name=f"Owner {marker}")
    buyer = await _user(admin=False)
    admin = await _user(admin=True)

    # Data across every searchable entity type, all containing `marker` where text.
    store = Store(
        owner_id=owner.id, name=f"{marker} Electronics Hub", slug=f"{marker.lower()}-hub",
        category="Electronics", is_active=True,
    )
    async with AsyncSessionLocal() as db:
        db.add(store)
        await db.commit()
        await db.refresh(store)
        listing = Listing(
            seller_id=owner.id, store_id=store.id, name=f"{marker} Laptop",
            description="Search fixture", category="Electronics", price=45000,
            lat=-1.29, lng=36.82, status=ListingStatus.active, views=12,
        )
        db.add(listing)
        await db.commit()
        await db.refresh(listing)
        order = StoreOrder(
            reference=f"BK-{marker}", store_id=store.id,
            seller_id=owner.id, buyer_id=buyer.id, status="submitted", currency="KES",
            requested_subtotal_minor=4500000, fulfilment="collection", requested_fulfilment="collection",
            idempotency_key=uuid.uuid4().hex, request_fingerprint="fp" + uuid.uuid4().hex[:10],
        )
        db.add(order)
        deal = Deal(
            listing_id=listing.id, buyer_id=buyer.id, seller_id=owner.id,
            agreed_price=45000, commission=1350, status=DealStatus.negotiating,
        )
        db.add(deal)
        await db.commit()
        await db.refresh(order)
        await db.refresh(deal)
        complaint = UserFeedback(
            user_id=buyer.id, kind="complaint", category="store", subject=f"{marker} late delivery",
            body="Buyer reports delayed delivery", status="open", related_store_id=store.id,
        )
        case = DisputeCase(
            deal_id=deal.id, opener_id=buyer.id, state=CaseState.open, dispute_type="not_received",
        )
        mpesa = MpesaTransaction(
            deal_id=deal.id, buyer_id=buyer.id, phone=buyer.phone, amount=45000,
            checkout_request_id=f"chk-{marker}-{uuid.uuid4().hex[:6]}",
            mpesa_receipt=f"MP{marker}", status=MpesaStatus.pending,
            callback_processed=False,
        )
        db.add_all([complaint, case, mpesa])
        await db.commit()
        await db.refresh(complaint)
        await db.refresh(case)

    super_headers, _ = await _admin_headers(admin)
    r = await client.get("/admin/search", headers=super_headers, params={"q": marker, "per_group": 5})
    assert r.status_code == 200, r.text
    body = r.json()
    by_key = {g["key"]: g for g in body["groups"]}
    for expected in ("stores", "listings", "orders", "complaints", "payments", "users"):
        assert expected in by_key, f"missing {expected}: {list(by_key)}"
        for item in by_key[expected]["items"]:
            assert set(item) == {"id", "title", "subtitle", "badge", "href"}
            assert item["href"].startswith("/")
            assert item["href"] != "/"
    store_items = by_key["stores"]["items"]
    assert any(i["href"] == f"/stores/{store.id}" for i in store_items)
    listing_items = by_key["listings"]["items"]
    assert any(i["href"] == f"/listings/{listing.id}" for i in listing_items)
    order_items = by_key["orders"]["items"]
    assert any(i["href"] == f"/orders/{order.id}" for i in order_items)
    disp_search = await client.get("/admin/search", headers=super_headers, params={"q": deal.id})
    disp_groups = {g["key"]: g for g in disp_search.json()["groups"]}
    assert "disputes" in disp_groups
    assert any(i["href"] == f"/disputes/{case.id}" for i in disp_groups["disputes"]["items"])
    assert any(i["href"] == f"/complaints?id={complaint.id}" for i in by_key["complaints"]["items"])
    assert any(i["href"].startswith("/payments?search=") for i in by_key["payments"]["items"])

    # Search by order reference and payment receipt and escrow provider domain.
    by_ref = await client.get("/admin/search", headers=super_headers, params={"q": order.reference})
    ref_groups = {g["key"] for g in by_ref.json()["groups"]}
    assert "orders" in ref_groups
    by_provider = await client.get("/admin/search", headers=super_headers, params={"q": "kenya"})
    prov_keys = {g["key"] for g in by_provider.json()["groups"]}
    assert "escrow_providers" in prov_keys

    # Store-only admin (ADMIN_SUMMARY + VIEW_STORES direct grants, no role).
    store_admin = await _user(admin=True)
    sa_headers, _ = await _admin_headers(
        store_admin, roles=(), permissions=(Permission.ADMIN_SUMMARY, Permission.VIEW_STORES),
    )
    sa = await client.get("/admin/search", headers=sa_headers, params={"q": marker})
    assert sa.status_code == 200
    sa_body = sa.json()
    assert {g["key"] for g in sa_body["groups"]} <= {"stores"}
    assert "Users" in sa_body["restricted_groups"]
    assert "Payments" in sa_body["restricted_groups"]
    assert "Administrative records" in sa_body["restricted_groups"]

    # Bound check: create 8 matching stores, ask for at most 3 per group.
    async with AsyncSessionLocal() as db:
        for n in range(8):
            db.add(Store(
                owner_id=owner.id, name=f"{marker} Extra {n}",
                slug=f"{marker.lower()}-extra-{n}", is_active=True,
            ))
        await db.commit()
    bounded = await client.get("/admin/search", headers=super_headers, params={"q": marker, "per_group": 3})
    stores_group = next(g for g in bounded.json()["groups"] if g["key"] == "stores")
    assert len(stores_group["items"]) == 3
    assert stores_group["has_more"] is True

    # Revoke VIEW_STORES from store_admin -> immediately absent on the next call.
    async with AsyncSessionLocal() as db:
        rows = (await db.execute(
            select(AdminUserPermission).where(
                AdminUserPermission.user_id == store_admin.id,
                AdminUserPermission.permission == Permission.VIEW_STORES.value,
            )
        )).scalars().all()
        for row in rows:
            await db.delete(row)
        await db.commit()
    after_revoke = await client.get("/admin/search", headers=sa_headers, params={"q": marker})
    assert after_revoke.status_code == 200
    assert "stores" not in {g["key"] for g in after_revoke.json()["groups"]}
    assert "Shops" in after_revoke.json()["restricted_groups"]

    # MFA-unverified and non-admin requests are refused.
    non_admin_headers = {}
    user_no_admin = await _user(admin=False)
    # Non-admin token: build claims directly (no admin session).
    tok = create_access_token(access_claims(user_no_admin.id, str(uuid.uuid4()), is_guest=False))
    non_admin_headers = {"Authorization": f"Bearer {tok}"}
    assert (await client.get("/admin/search", headers=non_admin_headers, params={"q": marker})).status_code in (401, 403)

    stale_admin = await _user(admin=True)
    no_mfa_headers, _ = await _admin_headers(stale_admin, mfa_verified=False)
    no_mfa = await client.get("/admin/search", headers=no_mfa_headers, params={"q": marker})
    assert no_mfa.status_code == 403

    # Too-short query is refused by validation.
    assert (await client.get("/admin/search", headers=super_headers, params={"q": "a"})).status_code == 422


@pytest.mark.asyncio
async def test_ui_preferences_profile_and_platform_config(client):
    admin = await _user(admin=True, name="Original Admin")
    other = await _user(admin=True, name="Other Admin")
    headers, _ = await _admin_headers(admin)
    other_headers, _ = await _admin_headers(other)

    defaults = await client.get("/admin/governance/preferences", headers=headers)
    assert defaults.status_code == 200
    assert defaults.json()["preferences"] == {
        "density": "comfortable", "reduce_motion": False, "show_assistant_prompts": True,
    }

    saved = await client.post(
        "/admin/governance/preferences", headers=headers,
        json={"density": "compact", "reduce_motion": True},
    )
    assert saved.status_code == 200
    assert saved.json()["preferences"]["density"] == "compact"
    assert saved.json()["preferences"]["reduce_motion"] is True
    assert saved.json()["preferences"]["show_assistant_prompts"] is True

    # Per-user isolation.
    other_view = await client.get("/admin/governance/preferences", headers=other_headers)
    assert other_view.json()["preferences"]["density"] == "comfortable"
    assert other_view.json()["preferences"]["reduce_motion"] is False

    # Validation: unknown enum, extra field (privilege escalation attempt), empty patch.
    assert (await client.post("/admin/governance/preferences", headers=headers, json={"density": "huge"})).status_code == 422
    assert (await client.post("/admin/governance/preferences", headers=headers, json={"is_admin": True})).status_code == 422
    assert (await client.post("/admin/governance/preferences", headers=headers, json={})).status_code == 422

    prof = await client.post("/admin/governance/profile", headers=headers, json={"display_name": "  Renamed   Lead  "})
    assert prof.status_code == 200
    assert prof.json()["display_name"] == "Renamed Lead"
    assert prof.json()["updated"] is True
    assert (await client.post("/admin/governance/profile", headers=headers, json={"display_name": "X"})).status_code == 422
    assert (await client.post("/admin/governance/profile", headers=headers, json={"display_name": "Valid Name", "role": "super_admin"})).status_code == 422

    # Platform config is read-only and contains zero secrets.
    cfg = await client.get("/admin/governance/platform-config", headers=headers)
    assert cfg.status_code == 200
    cbody = cfg.json()
    assert cbody["server_controlled"] is True and cbody["editable_here"] is False
    assert len(cbody["facts"]) >= 10
    from api.core.config import settings
    blob = json.dumps(cbody)
    for secret in (settings.secret_key, settings.database_url, settings.openrouter_api_key):
        if secret:
            assert secret not in blob
    # GET cannot mutate config: POST /platform-config is not a route.
    assert (await client.post("/admin/governance/platform-config", headers=headers, json={"debug": True})).status_code in (404, 405)

    async with AsyncSessionLocal() as db:
        u = await db.get(User, admin.id)
        assert u.name == "Renamed Lead"
        actions = set((await db.execute(select(AuditLog.action).where(AuditLog.actor_id == admin.id))).scalars().all())
        assert "admin_ui_preferences_updated" in actions
        assert "admin_profile_updated" in actions


@pytest.mark.asyncio
async def test_notification_preferences_real_consent_and_subscription_revocation(client):
    admin = await _user(admin=True)
    other = await _user(admin=True)
    headers, sid = await _admin_headers(admin)
    other_headers, other_sid = await _admin_headers(other)

    sub_admin = WebPushSubscription(
        user_id=admin.id, session_id=sid, endpoint_hash="h" + uuid.uuid4().hex,
        endpoint="https://push.example.test/ep/" + uuid.uuid4().hex,
        p256dh="pubkey", auth="authsecret", label="Chrome on Linux",
    )
    sub_other = WebPushSubscription(
        user_id=other.id, session_id=other_sid, endpoint_hash="h" + uuid.uuid4().hex,
        endpoint="https://push.example.test/ep/" + uuid.uuid4().hex,
        p256dh="pubkey2", auth="authsecret2", label="Chrome on Android",
    )
    async with AsyncSessionLocal() as db:
        db.add_all([sub_admin, sub_other])
        await db.commit()
        await db.refresh(sub_admin)
        await db.refresh(sub_other)

    view = await client.get("/admin/governance/notification-preferences", headers=headers)
    assert view.status_code == 200
    vbody = view.json()
    assert vbody["preferences"]["browser_push"]["enabled"] is True
    assert vbody["preferences"]["marketing_sms"]["enabled"] is False  # default off
    # No push endpoint or key material leaked.
    assert "endpoint" not in vbody["browsers"][0]
    assert "p256dh" not in vbody["browsers"][0] and "auth" not in vbody["browsers"][0]

    updated = await client.post(
        "/admin/governance/notification-preferences", headers=headers,
        json={"browser_push": False, "announcement_email": False},
    )
    assert updated.status_code == 200, updated.text
    ub = updated.json()
    assert ub["preferences"]["browser_push"]["enabled"] is False
    assert ub["preferences"]["browser_push"]["chosen"] is True
    assert ub["preferences"]["announcement_email"]["enabled"] is False

    async with AsyncSessionLocal() as db:
        s1 = await db.get(WebPushSubscription, sub_admin.id)
        s2 = await db.get(WebPushSubscription, sub_other.id)
        assert s1.revoked_at is not None and s1.revoke_reason == "turned_off"
        assert s2.revoked_at is None  # another account's browser untouched
        events = (await db.execute(
            select(NotificationConsentEvent).where(
                NotificationConsentEvent.user_id == admin.id,
                NotificationConsentEvent.preference == "browser_push",
            )
        )).scalars().all()
        assert len(events) == 1 and events[0].value is False and events[0].source == "settings"


@pytest.mark.asyncio
async def test_sort_and_date_filters(client):
    admin = await _user(admin=True)
    owner = await _user(admin=False)
    buyer = await _user(admin=False)
    headers, _ = await _admin_headers(admin)
    token = uuid.uuid4().hex[:6]

    async with AsyncSessionLocal() as db:
        # Names deliberately out of popularity order.
        specs = [(f"Aa{token}", 10), (f"Bb{token}", 90), (f"Cc{token}", 45)]
        for name, views in specs:
            db.add(Listing(
                seller_id=owner.id, name=name, description="sort test", category="Electronics",
                price=1000, lat=-1.2, lng=36.8, status=ListingStatus.active, views=views,
            ))
        now = datetime.utcnow()
        recent = StoreOrder(
            reference=f"NEW{token[:5]}", store_id=None, seller_id=owner.id, buyer_id=buyer.id,
            status="submitted", requested_subtotal_minor=1000, fulfilment="collection", requested_fulfilment="collection",
            idempotency_key=uuid.uuid4().hex, request_fingerprint="fp" + uuid.uuid4().hex[:10],
            created_at=now,
        )
        # store_id FK is non-nullable: create a store first.
        st = Store(owner_id=owner.id, name=f"ZzSortShop{token}", slug=f"zzsort{token}", is_active=True)
        db.add(st)
        await db.commit()
        await db.refresh(st)
        recent.store_id = st.id
        old = StoreOrder(
            reference=f"OLD{token[:5]}", store_id=st.id, seller_id=owner.id, buyer_id=buyer.id,
            status="submitted", requested_subtotal_minor=1000, fulfilment="collection", requested_fulfilment="collection",
            idempotency_key=uuid.uuid4().hex, request_fingerprint="fp" + uuid.uuid4().hex[:10],
            created_at=now - timedelta(days=30),
        )
        db.add_all([recent, old])
        await db.commit()

    pop = await client.get(
        "/admin/marketplace/listings", headers=headers,
        params={"search": token, "sort": "popular", "limit": 10},
    )
    assert pop.status_code == 200, pop.text
    names = [i["name"] for i in pop.json()["items"]]
    assert names[:3] == [f"Bb{token}", f"Cc{token}", f"Aa{token}"]

    # Organic views untouched by sorting.
    async with AsyncSessionLocal() as db:
        vals = (await db.execute(select(Listing.views).where(Listing.name.ilike(f"%{token}%")))).scalars().all()
        assert sorted(vals) == [10, 45, 90]

    assert (await client.get("/admin/marketplace/listings", headers=headers, params={"sort": "bogus"})).status_code == 422

    by_date = await client.get(
        "/admin/marketplace/orders", headers=headers,
        params={
            "search": token[:4], "date_from": (datetime.utcnow() - timedelta(days=2)).isoformat(), "limit": 50,
        },
    )
    assert by_date.status_code == 200, by_date.text
    refs = {i["reference"] for i in by_date.json()["items"]}
    assert f"NEW{token[:5]}" in refs and f"OLD{token[:5]}" not in refs

    inverted = await client.get(
        "/admin/marketplace/orders", headers=headers,
        params={
            "date_from": datetime.utcnow().isoformat(),
            "date_to": (datetime.utcnow() - timedelta(days=5)).isoformat(),
        },
    )
    assert inverted.status_code == 422
