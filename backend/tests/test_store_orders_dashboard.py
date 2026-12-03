"""My Store -> Orders, as the app reads it (GET /stores/{id}/orders and
/orders/summary): every order under "All" whatever its status, whose move it
is, and the date filter - today, yesterday, the last 7 or 30 days, a range -
combined with the groups, the search and the sort, with counts that match the
list they label.
"""
import itertools
import uuid
from datetime import datetime, timedelta, timezone

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import update

import api.database as db_module
from api.database import init_db, reset_engine
from api.models.store_order import StoreOrder
from main import app
from tests.legal_payload import legal_payload

EAT = timezone(timedelta(hours=3))


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_store_orders_dashboard.db"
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
    token = reg.json()["access_token"]
    store = await client.post("/stores", json={"name": f"Dashboard Store {phone[-4:]}"}, headers=_auth(token))
    listings = {}
    for name in ("Samsung A15", "Tecno Spark"):
        r = await client.post("/listings/", json={
            "name": name, "category": "electronics", "price": 12500, "lat": -1.286, "lng": 36.817,
            "description": "Brand new in the box, with charger and a one year warranty.", "quantity": 50,
            "store_id": store.json()["id"]}, headers=_auth(token))
        listings[name] = r.json()["id"]
    return {"token": token, "store_id": store.json()["id"], "listings": listings}


async def _buyer(client, name: str) -> dict:
    phone = f"0733{next(_phones):06d}"
    req = await client.post("/auth/otp/sign-in/request", json={"phone": phone})
    verify = await client.post("/auth/otp/sign-in/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    reg = await client.post("/auth/otp/sign-in/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": name, "legal_acceptance": legal_payload()})
    return {"id": reg.json()["user_id"], "token": reg.json()["access_token"]}


async def _order(client, buyer, store, product="Samsung A15") -> dict:
    r = await client.post("/orders", json={
        "store_id": store["store_id"], "items": [{"listing_id": store["listings"][product], "quantity": 1}],
        "fulfilment": "collection"}, headers={**_auth(buyer["token"]), "X-Idempotency-Key": uuid.uuid4().hex})
    assert r.status_code == 201, r.text
    return r.json()


async def _received(order_id: str, when: datetime) -> None:
    """When the order came in (naive UTC), as if it had been sent then."""
    async with db_module.AsyncSessionLocal() as db:
        await db.execute(update(StoreOrder).where(StoreOrder.id == order_id)
                         .values(created_at=when, updated_at=when))
        await db.commit()


def _midnight_eat(days_ago: int = 0) -> datetime:
    now = datetime.now(EAT)
    return now.replace(hour=0, minute=0, second=0, microsecond=0) - timedelta(days=days_ago)


@pytest_asyncio.fixture(scope="module")
async def shop(client):
    """One store's orders: two today, one yesterday, one 5 days ago, one
    20 days ago, one 45 days ago - from two buyers, for two products."""
    store = await _store(client)
    amina, brian = await _buyer(client, "Amina Wanjiku"), await _buyer(client, "Brian Otieno")
    orders = {}
    plan = [("today_1", amina, "Samsung A15", 0), ("today_2", brian, "Tecno Spark", 0),
            ("yesterday", amina, "Tecno Spark", 1), ("five_days", brian, "Samsung A15", 5),
            ("twenty_days", amina, "Samsung A15", 20), ("forty_five_days", brian, "Tecno Spark", 45)]
    for key, buyer, product, days_ago in plan:
        o = await _order(client, buyer, store, product)
        orders[key] = o
        # Mid-morning in Nairobi on that day.
        at = (_midnight_eat(days_ago) + timedelta(hours=10)).astimezone(timezone.utc).replace(tzinfo=None)
        if days_ago:
            await _received(o["id"], at)
    return {**store, "orders": orders}


async def _list(client, shop, **params):
    r = await client.get(f"/stores/{shop['store_id']}/orders", params={"limit": 50, **params},
                         headers=_auth(shop["token"]))
    assert r.status_code == 200, r.text
    return r.json()


def _range(start_days_ago: int, end_days_ago: int) -> dict:
    """[midnight start_days_ago, midnight end_days_ago) in Kenya time, sent
    as the phone sends it: instants with its offset."""
    return {"created_from": _midnight_eat(start_days_ago).isoformat(),
            "created_to": _midnight_eat(end_days_ago).isoformat()}


class TestAllOrders:
    async def test_every_order_is_under_all_whatever_its_status(self, client, shop):
        o = shop["orders"]["today_1"]
        await client.post(f"/orders/{o['id']}/accept", json={}, headers=_auth(shop["token"]))
        everything = await _list(client, shop, group="all")
        assert everything["total"] == 6 and everything["counts"]["all"] == 6
        accepted = next(i for i in everything["items"] if i["id"] == o["id"])
        assert accepted["status"] == "awaiting_buyer_confirmation" and accepted["waiting_on"] == "buyer"
        new = next(i for i in everything["items"] if i["id"] == shop["orders"]["today_2"]["id"])
        assert new["status"] == "submitted" and new["waiting_on"] == "seller" and new["needs_action"] is True


class TestDates:
    @pytest.mark.parametrize("name,window,expected", [
        ("today", (0, -1), {"today_1", "today_2"}),
        ("yesterday", (1, 0), {"yesterday"}),
        ("last 7 days", (6, -1), {"today_1", "today_2", "yesterday", "five_days"}),
        ("last 30 days", (29, -1), {"today_1", "today_2", "yesterday", "five_days", "twenty_days"}),
        ("a custom range", (25, 2), {"five_days", "twenty_days"}),
    ])
    async def test_each_filter_keeps_the_orders_received_in_it(self, client, shop, name, window, expected):
        listed = await _list(client, shop, group="all", **_range(*window))
        by_id = {o["id"]: k for k, o in shop["orders"].items()}
        assert {by_id[i["id"]] for i in listed["items"]} == expected, name
        assert listed["total"] == len(expected)
        # The counts label this list: within the same dates.
        assert listed["counts"]["all"] == len(expected)
        assert sum(listed["counts"]["by_status"].values()) == len(expected)
        summary = (await client.get(f"/stores/{shop['store_id']}/orders/summary", params=_range(*window),
                                    headers=_auth(shop["token"]))).json()
        assert summary["counts"] == listed["counts"]

    async def test_dates_search_groups_and_sort_work_together(self, client, shop):
        window = _range(29, -1)
        found = await _list(client, shop, group="all", q="tecno", sort="oldest", **window)
        by_id = {o["id"]: k for k, o in shop["orders"].items()}
        assert [by_id[i["id"]] for i in found["items"]] == ["yesterday", "today_2"]
        found = await _list(client, shop, group="all", q="Amina", sort="newest", **window)
        assert [by_id[i["id"]] for i in found["items"]] == ["today_1", "yesterday", "twenty_days"]
        waiting = await _list(client, shop, group="needs_action", **_range(0, -1))
        assert [by_id[i["id"]] for i in waiting["items"]] == ["today_2"]

    async def test_a_range_that_ends_before_it_starts_is_refused(self, client, shop):
        r = await client.get(f"/stores/{shop['store_id']}/orders",
                             params={"created_from": _midnight_eat(0).isoformat(),
                                     "created_to": _midnight_eat(3).isoformat()},
                             headers=_auth(shop["token"]))
        assert r.status_code == 400 and r.json()["detail"]["code"] == "ORDER_DATES_INVALID"

    async def test_without_dates_the_counts_are_every_order_as_before(self, client, shop):
        summary = (await client.get(f"/stores/{shop['store_id']}/orders/summary",
                                    headers=_auth(shop["token"]))).json()
        assert summary["counts"]["all"] == 6
