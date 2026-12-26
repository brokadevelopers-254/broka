"""Release Gate A regression — /admin/intelligence/market/overview.

This route is consumed by MarketOverviewStrip on /market; before it existed,
the dashboard called a non-existent URL and silently hid the KPI strip.
"""
from __future__ import annotations

import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import func, select

from api.core.permissions import Permission
from api.database import (
    AsyncSessionLocal, Deal, DealStatus, Listing, ListingStatus, User, init_db,
    reset_engine,
)
from api.models.store import Store
from main import app
from tests.admin_support import make_admin_session_headers


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / f"test_gate_overview_{uuid.uuid4().hex}.db"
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
async def seeded():
    now = datetime.utcnow()
    async with AsyncSessionLocal() as db:
        seller = User(name="Overview Seller", phone=f"+25471{uuid.uuid4().int % 10**8:08d}", password_hash="x", is_admin=False)
        buyer = User(name="Overview Buyer", phone=f"+25472{uuid.uuid4().int % 10**8:08d}", password_hash="x", is_admin=False)
        su = User(name="Overview Super", phone=f"+25473{uuid.uuid4().int % 10**8:08d}", password_hash="x", is_admin=True)
        limited = User(name="Overview Limited Admin", phone=f"+25474{uuid.uuid4().int % 10**8:08d}", password_hash="x", is_admin=True)
        db.add_all([seller, buyer, su, limited])
        await db.flush()

        db.add_all([
            Deal(listing_id=None, seller_id=seller.id, buyer_id=buyer.id, agreed_price=10000.0, commission=500.0,
                 status=DealStatus.agreed, created_at=now - timedelta(hours=2)),
            Deal(listing_id=None, seller_id=seller.id, buyer_id=buyer.id, agreed_price=20000.0, commission=1000.0,
                 status=DealStatus.released, created_at=now - timedelta(days=3), released_at=now - timedelta(days=1)),
            Deal(listing_id=None, seller_id=seller.id, buyer_id=buyer.id, agreed_price=99999.0, commission=0.0,
                 status=DealStatus.negotiating, created_at=now - timedelta(hours=1)),
            Deal(listing_id=None, seller_id=seller.id, buyer_id=buyer.id, agreed_price=50000.0, commission=2500.0,
                 status=DealStatus.agreed, created_at=now - timedelta(days=40)),
        ])
        db.add_all([
            Listing(seller_id=seller.id, name="Overview Live Item", category="Phones", price=12000.0, lat=-1.29, lng=36.82,
                    status=ListingStatus.active, created_at=now - timedelta(hours=5)),
            Listing(seller_id=seller.id, name="Overview Old Item", category="Phones", price=8000.0, lat=-1.29, lng=36.82,
                    status=ListingStatus.active, created_at=now - timedelta(days=50)),
            Store(owner_id=seller.id, name="Overview Store 1", slug=f"ov-store-{uuid.uuid4().hex[:8]}", created_at=now - timedelta(days=10)),
            Store(owner_id=seller.id, name="Overview Store 2", slug=f"ov-store-{uuid.uuid4().hex[:8]}", created_at=now - timedelta(days=5)),
            Store(owner_id=seller.id, name="Overview Deleted Store", slug=f"ov-store-{uuid.uuid4().hex[:8]}",
                  deleted_at=now - timedelta(days=1), created_at=now - timedelta(days=20)),
        ])
        await db.commit()

    su_h = await make_admin_session_headers(su, roles=["super_admin"], mfa_verified=True)
    summary_only_h = await make_admin_session_headers(
        limited, permissions=[Permission.ADMIN_SUMMARY], replace_roles=True, replace_permissions=True, mfa_verified=True,
    )
    # Separate user holding VIEW_LISTINGS only (no ADMIN_SUMMARY)
    async with AsyncSessionLocal() as db:
        other = User(name="Overview Listings Only", phone=f"+25475{uuid.uuid4().int % 10**8:08d}", password_hash="x", is_admin=True)
        db.add(other)
        await db.commit()
        oid = other.id
    listings_only_h = await make_admin_session_headers(
        oid, permissions=[Permission.VIEW_LISTINGS], replace_roles=True, replace_permissions=True, mfa_verified=True,
    )
    non_admin_h = await make_admin_session_headers(
        buyer, roles=[], permissions=[], replace_roles=True, replace_permissions=True, mfa_verified=True,
    )
    return {"su_h": su_h, "summary_only_h": summary_only_h, "listings_only_h": listings_only_h, "non_admin_h": non_admin_h}


@pytest.mark.asyncio
async def test_market_overview_reconciles_with_sql_and_handles_empty_avg(seeded):
    transport = ASGITransport(app=app)
    async with AsyncClient(transport=transport, base_url="http://test") as client:
        for qs, days in (("window_days=7", 7), ("window_days=30", 30), ("window_days=60", 60)):
            r = await client.get(f"/admin/intelligence/market/overview?{qs}", headers=seeded["su_h"])
            assert r.status_code == 200, r.text
            body = r.json()
            assert body["window"]["days"] == days
            start = datetime.fromisoformat(body["window"]["start"].replace("Z", ""))
            end = datetime.fromisoformat(body["window"]["end"].replace("Z", ""))

            async with AsyncSessionLocal() as db:
                expected_new = int((await db.execute(
                    select(func.count(Listing.id)).where(Listing.created_at >= start, Listing.created_at < end)
                )).scalar() or 0)
                expected_stores = int((await db.execute(
                    select(func.count(Store.id)).where(Store.deleted_at.is_(None))
                )).scalar() or 0)

            assert body["new_listings"] == expected_new
            assert body["active_stores"] == expected_stores
            # Headline math must be internally consistent
            assert body["gmv_kes"] >= 0
            if body["deals_agreed"] > 0:
                assert abs(body["avg_deal_kes"] - round(body["gmv_kes"] / body["deals_agreed"], 2)) < 0.02
            else:
                assert body["avg_deal_kes"] is None

        # 7d window has our 2 recent agreed-state deals (10000 + 20000) and excludes negotiating (99999) and 40d deal
        r7 = await client.get("/admin/intelligence/market/overview?window_days=7", headers=seeded["su_h"])
        b7 = r7.json()
        assert b7["deals_agreed"] == 2, b7
        assert b7["gmv_kes"] == 30000.0, b7
        assert b7["avg_deal_kes"] == 15000.0, b7
        assert b7["deals_completed"] == 1, b7

        # Zero-deal custom historical window returns avg_deal_kes=null (never 0 masquerading as an average)
        start = (datetime.utcnow() - timedelta(days=300)).strftime("%Y-%m-%dT%H:%M:%SZ")
        end = (datetime.utcnow() - timedelta(days=250)).strftime("%Y-%m-%dT%H:%M:%SZ")
        rz = await client.get(f"/admin/intelligence/market/overview?from={start}&to={end}", headers=seeded["su_h"])
        assert rz.status_code == 200, rz.text
        bz = rz.json()
        assert bz["deals_agreed"] == 0 and bz["gmv_kes"] == 0 and bz["avg_deal_kes"] is None


@pytest.mark.asyncio
async def test_market_overview_permission_guards(seeded):
    transport = ASGITransport(app=app)
    async with AsyncClient(transport=transport, base_url="http://test") as client:
        ok = await client.get("/admin/intelligence/market/overview?window_days=7", headers=seeded["summary_only_h"])
        assert ok.status_code == 200

        for headers in (seeded["listings_only_h"], seeded["non_admin_h"]):
            r = await client.get("/admin/intelligence/market/overview?window_days=7", headers=headers)
            assert r.status_code in (401, 403), r.status_code

        r_anon = await client.get("/admin/intelligence/market/overview?window_days=7")
        assert r_anon.status_code in (401, 403)


@pytest.mark.asyncio
async def test_market_overview_rejects_inverted_range(seeded):
    transport = ASGITransport(app=app)
    async with AsyncClient(transport=transport, base_url="http://test") as client:
        r = await client.get(
            "/admin/intelligence/market/overview?from=2026-12-10T00:00:00Z&to=2026-12-01T00:00:00Z",
            headers=seeded["su_h"],
        )
        assert r.status_code == 422
