"""Escrow preparation contexts (`/escrow-preparations`).

Pins what makes a preparation context safe and distinct from an escrow
transaction:
  * caller-scoped ownership (another user cannot read, overwrite or upsert
    someone else's session id, and lists only return the caller's rows);
  * idempotent upsert by session id so navigating back and forward updates
    the same row rather than creating duplicates;
  * Broka-only lifecycle strings (`DRAFT`, `DETAILS_CONFIRMED`,
    `READY_FOR_PROVIDER`) and nothing else;
  * missing item or amount stays NULL - never invented;
  * saving a preparation context never creates a `Deal`, `ExternalEscrow`
    or `StoreOrder` and holds no money;
  * `GET /deal/` carries item/store/party display names for pickers.
"""
import uuid
from datetime import datetime

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import func, select

from api.database import (
    AsyncSessionLocal, Deal, DealStatus, Listing, User, init_db, reset_engine,
)
from api.models.escrow_preparation import EscrowPreparationContext
from api.models.external_escrow import ExternalEscrow
from api.models.store import Store
from api.models.store_order import StoreOrder
from api.security import create_access_token
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_escrow_preparation.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    reset_engine()
    yield
    mp.undo()
    reset_engine()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as ac:
        yield ac


async def _user(name: str) -> User:
    tag = uuid.uuid4().hex
    u = User(name=name, phone=f"+2547{tag[:8]}", password_hash="x")
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    return u


def _auth(user: User) -> dict:
    return {"Authorization": f"Bearer {create_access_token({'sub': user.id})}"}


async def _row_counts() -> dict:
    async with AsyncSessionLocal() as db:
        return {
            "deals": (await db.execute(select(func.count()).select_from(Deal))).scalar_one(),
            "external_escrows": (await db.execute(
                select(func.count()).select_from(ExternalEscrow))).scalar_one(),
            "store_orders": (await db.execute(
                select(func.count()).select_from(StoreOrder))).scalar_one(),
            "preparations": (await db.execute(
                select(func.count()).select_from(EscrowPreparationContext))).scalar_one(),
        }


@pytest.mark.asyncio
async def test_requires_authentication(client):
    assert (await client.get("/escrow-preparations")).status_code in (401, 403)
    assert (await client.post("/escrow-preparations", json={
        "provider_id": "kenyaescrow", "provider_domain": "kenyaescrow.com"})).status_code in (401, 403)


@pytest.mark.asyncio
async def test_draft_missing_fields_stay_null_and_back_and_forth_creates_no_duplicates(client):
    owner = await _user("Amina Buyer")
    before = await _row_counts()
    sid = f"prep_{uuid.uuid4().hex[:12]}"

    r = await client.post("/escrow-preparations", headers=_auth(owner), json={
        "id": sid,
        "provider_id": "kenyaescrow",
        "provider_domain": "KenyaEscrow.com",
        "counterparty_id": "arnold-id",
        "conversation_listing_id": "listing-1",
        "role": None,
        "item_description": "",
        "amount": None,
        # user_id in body must be ignored; owner is the token's user.
        "user_id": "someone-else",
    })
    # Extra field user_id is ignored by pydantic default; check server set user.
    assert r.status_code in (200, 201), r.text
    body = r.json()
    assert body["user_id"] == owner.id
    assert body["status"] == "DRAFT"
    assert body["provider_domain"] == "kenyaescrow.com"
    assert body["item_description"] is None
    assert body["amount"] is None
    assert body["role"] is None

    # User supplies role and item, goes back, edits amount, comes forward again.
    await client.post("/escrow-preparations", headers=_auth(owner), json={
        "id": sid, "role": "buyer", "item_description": "Used iPhone 13"})
    r2 = await client.post("/escrow-preparations", headers=_auth(owner), json={
        "id": sid, "amount": 45000})
    assert r2.json()["item_description"] == "Used iPhone 13"
    assert r2.json()["role"] == "buyer"
    assert r2.json()["amount"] == 45000
    assert r2.json()["status"] == "DRAFT"  # status not reset by partial upsert

    listing_rows = (await client.get("/escrow-preparations", headers=_auth(owner))).json()
    assert len([r for r in listing_rows if r["id"] == sid]) == 1
    after = await _row_counts()
    assert after["deals"] == before["deals"]
    assert after["external_escrows"] == before["external_escrows"]
    assert after["store_orders"] == before["store_orders"]
    assert after["preparations"] == before["preparations"] + 1


@pytest.mark.asyncio
async def test_lifecycle_statuses_and_invalid_states(client):
    owner = await _user("Seller One")
    created = await client.post("/escrow-preparations", headers=_auth(owner), json={
        "provider_id": "kelele", "provider_domain": "kelele.co.ke",
    })
    assert created.status_code == 200, created.text
    pid = created.json()["id"]
    assert created.json()["status"] == "DRAFT"
    # Provider default status is 200 from our handler (default status code).
    for st in ("DETAILS_CONFIRMED", "READY_FOR_PROVIDER", "DRAFT"):
        r = await client.patch(f"/escrow-preparations/{pid}", headers=_auth(owner),
                               json={"status": st})
        assert r.status_code == 200, r.text
        assert r.json()["status"] == st

    bad = await client.patch(f"/escrow-preparations/{pid}", headers=_auth(owner),
                             json={"status": "PAYMENT_CONFIRMED"})
    assert bad.status_code == 422
    bad2 = await client.patch(f"/escrow-preparations/{pid}", headers=_auth(owner),
                              json={"status": "COMPLETED"})
    assert bad2.status_code == 422


@pytest.mark.asyncio
async def test_ownership_checks_block_other_users_and_unauthenticated(client):
    owner = await _user("Owner")
    other = await _user("Intruder")
    sid = f"prep_{uuid.uuid4().hex[:10]}"
    r = await client.post("/escrow-preparations", headers=_auth(owner), json={
        "id": sid, "provider_id": "kenyaescrow", "provider_domain": "kenyaescrow.com"})
    assert r.status_code == 200

    assert (await client.get(f"/escrow-preparations/{sid}", headers=_auth(other))).status_code == 403
    assert (await client.patch(f"/escrow-preparations/{sid}", headers=_auth(other),
                               json={"amount": 1})).status_code == 403
    assert (await client.post("/escrow-preparations", headers=_auth(other), json={
        "id": sid, "provider_id": "kenyaescrow", "provider_domain": "kenyaescrow.com",
        "amount": 999})).status_code == 403

    # Owner's row was not touched by the intruder's attempts.
    row = (await client.get(f"/escrow-preparations/{sid}", headers=_auth(owner))).json()
    assert row["amount"] is None

    # Listing without filter only ever returns the caller's rows.
    other_rows = (await client.get("/escrow-preparations", headers=_auth(other))).json()
    assert all(x["user_id"] == other.id for x in other_rows)
    assert all(x["id"] != sid for x in other_rows)


@pytest.mark.asyncio
async def test_get_my_deals_returns_item_and_party_display_names(client):
    buyer = await _user("Buyer Bea")
    seller = await _user("Seller Sam")
    tag = uuid.uuid4().hex[:8]
    store_id = f"store_{tag}"
    listing_id = f"listing_{tag}"
    deal_id = f"deal_{tag}"
    async with AsyncSessionLocal() as db:
        store = Store(id=store_id, name="Sam's Shop", slug=f"shop-{tag}",
                      owner_id=seller.id, created_at=datetime.utcnow())
        db.add(store)
        await db.flush()
        listing = Listing(id=listing_id, seller_id=seller.id, store_id=store_id,
                          name="Samsung A15", category="Electronics", price=18000,
                          lat=-1.28, lng=36.82, status="active", listing_type="direct",
                          created_at=datetime.utcnow())
        db.add(listing)
        await db.flush()
        db.add(Deal(id=deal_id, listing_id=listing_id, seller_id=seller.id, buyer_id=buyer.id,
                    agreed_price=17500, commission=0, status=DealStatus.agreed,
                    created_at=datetime.utcnow()))
        await db.commit()

    deals = (await client.get("/deal/", headers=_auth(buyer))).json()
    found = [d for d in deals if d["id"] == deal_id]
    assert len(found) == 1
    d = found[0]
    assert d["listing_name"] == "Samsung A15"
    assert d["store_id"] == store_id
    assert d["currency"] == "KES"
    assert d["agreed_price"] == 17500
    assert d["buyer_name"] == "Buyer Bea"
    assert d["seller_name"] == "Seller Sam"
