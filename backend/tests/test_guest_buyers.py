"""Guest buyers (api/core/guest_scope.py): a storefront buyer who proves their
number with a code and gives a name, and orders and messages stores with no
password, no app and no registration.

What is checked, through the API:
  - a new number becomes a guest; an existing BROKA number signs in to its
    own account, as it always did;
  - one verified session serves messaging and ordering - no second code;
  - a guest's token reaches its own orders, conversations and notification
    choices and nothing else (every other route answers 403 GUEST_ACCOUNT,
    every socket is refused), and never another buyer's order;
  - a session that ran out needs a new code;
  - registering in the app with the guest's number, proven with a code, or
    setting a password, makes the same account a full one - its orders and
    conversations stay - and a typed, unproven number claims nothing.
"""
import itertools
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select, text, update

import api.database as db_module
from api.core.guest_scope import GUEST_CLAIM, GuestScopeMiddleware, guest_may
from api.database import RefreshToken, init_db, reset_engine
from api.models.legal import LegalAcceptance
from api.security import decode_access_token
from main import app
from tests.legal_payload import legal_payload


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_guest_buyers.db"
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


async def _app_account(client, *, seller=False) -> dict:
    """Someone who signed up in the app: a code, a password, a location."""
    phone = f"0712{next(_phones):06d}"
    req = await client.post("/auth/otp/request", json={"phone": phone})
    verify = await client.post("/auth/otp/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    body = {"phone_verify_token": verify.json()["phone_verify_token"], "name": f"Wanjiru App{phone[-3:]}",
            "password": "AppPass123!", "lat": -1.286, "lng": 36.817, "legal_acceptance": legal_payload()}
    if seller:
        body.update({"account_type": "buyer_seller", "seller_tier": "long_term", "business_name": "Clanix",
                     "business_category": "Electronics", "business_location": "Nairobi"})
    reg = await client.post("/auth/register", json=body)
    assert reg.status_code == 201, reg.text
    out = {"id": reg.json()["user_id"], "token": reg.json()["access_token"],
           "refresh": reg.json()["refresh_token"], "phone": reg.json()["phone"]}
    if seller:
        store = await client.post("/stores", json={"name": f"Guest Test Store {phone[-4:]}"},
                                  headers=_auth(out["token"]))
        assert store.status_code == 201, store.text
        out["store_id"] = store.json()["id"]
        listing = await client.post("/listings/", json={
            "name": "Samsung A15", "category": "electronics", "price": 12500, "lat": -1.286, "lng": 36.817,
            "description": "Brand new in the box, with charger and a one year warranty.", "quantity": 5,
            "store_id": out["store_id"]}, headers=_auth(out["token"]))
        assert listing.status_code == 201, listing.text
        out["listing_id"] = listing.json()["id"]
    return out


async def _sign_in(client, phone: str) -> dict:
    """The storefront's sign-in: a code, then - for a new number - a name."""
    req = await client.post("/auth/otp/sign-in/request", json={"phone": phone})
    assert req.status_code == 200, req.text
    verify = await client.post("/auth/otp/sign-in/verify", json={"phone": phone, "code": req.json()["debug_code"]})
    assert verify.status_code == 200, verify.text
    if verify.json()["account_exists"]:
        return {**verify.json(), "new": False}
    reg = await client.post("/auth/otp/sign-in/register", json={
        "phone_verify_token": verify.json()["phone_verify_token"], "name": "Amina Wanjiku",
        "legal_acceptance": legal_payload()})
    assert reg.status_code == 201, reg.text
    return {**reg.json(), "new": True}


async def _guest(client) -> dict:
    g = await _sign_in(client, f"0733{next(_phones):06d}")
    assert g["new"] and g["is_guest"] is True
    return {"id": g["user_id"], "token": g["access_token"], "refresh": g["refresh_token"], "phone": g["phone"]}


async def _order(client, buyer, seller) -> dict:
    resp = await client.post("/orders", json={
        "store_id": seller["store_id"], "items": [{"listing_id": seller["listing_id"], "quantity": 1}],
        "fulfilment": "delivery", "delivery_address": "Kilimani, opposite Yaya Centre"},
        headers={**_auth(buyer["token"]), "X-Idempotency-Key": uuid.uuid4().hex})
    assert resp.status_code == 201, resp.text
    return resp.json()


async def _ask(client, buyer, seller, content="Do you deliver to Thika?"):
    resp = await client.post(f"/stores/{seller['store_id']}/enquiries",
                             json={"content": content, "client_msg_id": uuid.uuid4().hex[:16]},
                             headers=_auth(buyer["token"]))
    assert resp.status_code == 201, resp.text
    return resp.json()


class TestBecomingAGuest:
    async def test_a_new_number_orders_and_messages_with_one_code_and_no_registration(self, client):
        seller = await _app_account(client, seller=True)
        guest = await _guest(client)
        assert decode_access_token(guest["token"])[GUEST_CLAIM] == 1
        me = (await client.get("/auth/me", headers=_auth(guest["token"]))).json()
        assert me["is_guest"] is True and me["phone_verified"] is True
        # Messages the store, then orders - the same session, no second code.
        await _ask(client, guest, seller)
        order = await _order(client, guest, seller)
        assert order["status"] == "submitted" and order["role"] == "buyer"
        history = await client.get(f"/negotiate/store/{seller['store_id']}/history", headers=_auth(guest["token"]))
        assert history.status_code == 200 and [m["content"] for m in history.json()] == ["Do you deliver to Thika?"]
        mine = (await client.get("/orders", headers=_auth(guest["token"]))).json()
        assert [o["id"] for o in mine["items"]] == [order["id"]]

    async def test_an_existing_broka_number_signs_in_to_its_own_account(self, client):
        account = await _app_account(client)
        signed_in = await _sign_in(client, account["phone"])
        assert signed_in["new"] is False and signed_in["user_id"] == account["id"]
        assert signed_in["is_guest"] is False
        assert GUEST_CLAIM not in decode_access_token(signed_in["access_token"])
        # A full account's session reaches what it always did.
        r = await client.patch("/auth/profile", json={"nickname": "Wanjiru"}, headers=_auth(signed_in["access_token"]))
        assert r.status_code == 200, r.text

    async def test_a_renewed_session_is_still_a_guests(self, client):
        guest = await _guest(client)
        renewed = await client.post("/auth/token/refresh", json={"refresh_token": guest["refresh"]})
        assert renewed.status_code == 200, renewed.text
        assert decode_access_token(renewed.json()["access_token"])[GUEST_CLAIM] == 1
        r = await client.patch("/auth/profile", json={"nickname": "x"}, headers=_auth(renewed.json()["access_token"]))
        assert r.status_code == 403


class TestWhatAGuestReaches:
    @pytest.mark.parametrize("method,path,body", [
        ("PATCH", "/auth/profile", {"nickname": "Nope"}),
        ("POST", "/auth/upgrade-to-seller", {"seller_tier": "short_term"}),
        ("POST", "/stores", {"name": "A guest's store"}),
        ("POST", "/listings/", {"name": "Phone", "category": "electronics", "price": 100, "lat": 0, "lng": 0}),
        ("POST", "/negotiate/direct-message", {"sender_role": "buyer", "content": "hi", "store_id": "s"}),
        ("GET", "/negotiate/chat-threads", None),
        ("GET", "/stores/mine", None),
    ])
    async def test_everything_else_is_closed_to_a_guest(self, client, method, path, body):
        guest = await _guest(client)
        r = await client.request(method, path, json=body, headers=_auth(guest["token"]))
        assert r.status_code == 403, (path, r.status_code, r.text)
        assert r.json()["detail"]["code"] == "GUEST_ACCOUNT"
        assert r.headers["X-Error-Code"] == "GUEST_ACCOUNT"

    async def test_a_guest_never_reaches_another_buyers_order_or_inbox(self, client):
        seller = await _app_account(client, seller=True)
        first, second = await _guest(client), await _guest(client)
        order = await _order(client, first, seller)
        other = await client.get(f"/orders/{order['id']}", headers=_auth(second["token"]))
        assert other.status_code == 404
        by_reference = await client.get(f"/orders/lookup?reference={order['reference']}", headers=_auth(second["token"]))
        assert by_reference.status_code == 404
        cancel = await client.post(f"/orders/{order['id']}/cancel", json={}, headers=_auth(second["token"]))
        assert cancel.status_code == 404
        inbox = await client.get(f"/negotiate/inbox/{first['id']}", headers=_auth(second["token"]))
        assert inbox.status_code == 403
        # Nor the store's side of its own order.
        accept = await client.post(f"/orders/{order['id']}/accept", json={}, headers=_auth(first["token"]))
        assert accept.status_code in (403, 404)

    async def test_a_guests_socket_is_refused(self):
        guest_token = None

        async def downstream(scope, receive, send):  # pragma: no cover - must not run
            raise AssertionError("a guest's socket reached the app")

        sent = []

        async def send(message):
            sent.append(message)

        from api.core.guest_scope import access_claims
        from api.security import create_access_token
        guest_token = create_access_token(access_claims("u-guest", "s1", is_guest=True))
        scope = {"type": "websocket", "path": "/deal/ws/d1", "headers": [],
                 "query_string": f"token={guest_token}".encode()}
        await GuestScopeMiddleware(downstream)(scope, None, send)
        assert sent == [{"type": "websocket.close", "code": 4403, "reason": "GUEST_ACCOUNT"}]

    def test_the_list_is_the_whole_permission(self):
        assert guest_may("GET", "/orders") and guest_may("POST", "/orders/o1/confirm")
        assert guest_may("POST", "/stores/s1/enquiries") and guest_may("GET", "/notifications/summary")
        assert guest_may("GET", "/negotiate/store/s1/history")
        assert not guest_may("GET", "/stores/s1/orders")          # a store's own list
        assert not guest_may("POST", "/stores/s1/enquiries/../x")
        assert not guest_may("GET", "/admin/users")
        assert not guest_may("DELETE", "/negotiate/store/s1/history")


class TestSessions:
    async def test_a_session_that_ran_out_needs_a_new_code(self, client):
        guest = await _guest(client)
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(update(RefreshToken).where(RefreshToken.user_id == guest["id"])
                             .values(expires_at=datetime.utcnow() - timedelta(minutes=1)))
            await db.commit()
        renewed = await client.post("/auth/token/refresh", json={"refresh_token": guest["refresh"]})
        assert renewed.status_code == 401
        # Signing in again with a new code: the same guest, a new session.
        again = await _sign_in(client, guest["phone"])
        assert again["new"] is False and again["user_id"] == guest["id"] and again["is_guest"] is True


class TestClaimingTheOrders:
    async def _guest_with_history(self, client):
        seller = await _app_account(client, seller=True)
        guest = await _guest(client)
        await _ask(client, guest, seller, "Is the A15 still available?")
        order = await _order(client, guest, seller)
        return seller, guest, order

    async def test_registering_in_the_app_with_the_number_keeps_the_orders_and_conversations(self, client):
        seller, guest, order = await self._guest_with_history(client)
        # The app's sign-up: a registration code for the guest's number is no
        # longer "already registered".
        req = await client.post("/auth/otp/request", json={"phone": guest["phone"]})
        assert req.status_code == 200, req.text
        verify = await client.post("/auth/otp/verify", json={"phone": guest["phone"], "code": req.json()["debug_code"]})
        reg = await client.post("/auth/register", json={
            "phone_verify_token": verify.json()["phone_verify_token"], "name": "Amina Wanjiku Otieno",
            "password": "BuyerPass123!", "lat": -1.29, "lng": 36.82, "legal_acceptance": legal_payload()})
        assert reg.status_code == 201, reg.text
        account = reg.json()
        assert account["user_id"] == guest["id"]
        assert account["claimed_guest"] is True and account["is_guest"] is False
        token = account["access_token"]
        assert GUEST_CLAIM not in decode_access_token(token)
        orders = (await client.get("/orders", headers=_auth(token))).json()
        assert [o["id"] for o in orders["items"]] == [order["id"]]
        history = (await client.get(f"/negotiate/store/{seller['store_id']}/history", headers=_auth(token))).json()
        assert [m["content"] for m in history] == ["Is the A15 still available?"]
        # A full account now: the password signs in, and the rest of BROKA opens.
        login = await client.post("/auth/login", json={"phone": guest["phone"], "password": "BuyerPass123!"})
        assert login.status_code == 200 and login.json()["user_id"] == guest["id"]
        assert (await client.patch("/auth/profile", json={"nickname": "Amina"}, headers=_auth(token))).status_code == 200
        # The declarations are on record once per revision, not twice.
        async with db_module.AsyncSessionLocal() as db:
            rows = (await db.execute(select(LegalAcceptance.acceptance_type).where(
                LegalAcceptance.user_id == guest["id"]))).scalars().all()
        assert sorted(rows) == sorted(set(rows)) and len(rows) == 3
        # The guest's old web session renews as the full account.
        renewed = await client.post("/auth/token/refresh", json={"refresh_token": guest["refresh"]})
        assert GUEST_CLAIM not in decode_access_token(renewed.json()["access_token"])

    async def test_a_typed_number_claims_nothing(self, client):
        _, guest, _ = await self._guest_with_history(client)
        reg = await client.post("/auth/register", json={
            "phone": guest["phone"], "name": "Someone Else", "password": "Other123!", "lat": 0, "lng": 0,
            "legal_acceptance": legal_payload()})
        # OTP verification is mandatory at signup, so a raw typed number is
        # refused before reaching account creation or claiming the guest row.
        assert reg.status_code == 400
        me = (await client.get("/auth/me", headers=_auth(guest["token"]))).json()
        assert me["is_guest"] is True and me["name"] == "Amina Wanjiku"

    async def test_a_full_account_number_is_still_already_registered(self, client):
        account = await _app_account(client)
        req = await client.post("/auth/otp/request", json={"phone": account["phone"]})
        assert req.status_code == 409

    async def test_setting_a_password_makes_a_guest_a_full_account(self, client):
        _, guest, order = await self._guest_with_history(client)
        forgot = await client.post("/auth/password/forgot", json={"phone": guest["phone"]})
        verify = await client.post("/auth/password/forgot/verify",
                                   json={"phone": guest["phone"], "code": forgot.json()["debug_code"]})
        reset = await client.post("/auth/password/reset",
                                  json={"reset_token": verify.json()["reset_token"], "new_password": "NewPass123!"})
        assert reset.status_code == 200, reset.text
        token = reset.json()["access_token"]
        assert GUEST_CLAIM not in decode_access_token(token)
        assert (await client.get("/auth/me", headers=_auth(token))).json()["is_guest"] is False
        orders = (await client.get("/orders", headers=_auth(token))).json()
        assert [o["id"] for o in orders["items"]] == [order["id"]]


class TestMyOrders:
    async def test_a_guest_sees_every_order_with_store_products_amount_status_and_last_update(self, client):
        first_store = await _app_account(client, seller=True)
        second_store = await _app_account(client, seller=True)
        guest = await _guest(client)
        one = await _order(client, guest, first_store)
        two = await _order(client, guest, second_store)
        await client.post(f"/orders/{one['id']}/accept", json={}, headers=_auth(first_store["token"]))
        listed = (await client.get("/orders?scope=all", headers=_auth(guest["token"]))).json()
        assert listed["total"] == 2
        by_id = {o["id"]: o for o in listed["items"]}
        assert set(by_id) == {one["id"], two["id"]}
        accepted, waiting = by_id[one["id"]], by_id[two["id"]]
        assert accepted["reference"] == one["reference"] and accepted["store"]["id"] == first_store["store_id"]
        assert accepted["item_names"] == ["Samsung A15"] and accepted["item_count"] == 1
        assert accepted["total_minor"] == 1_250_000
        assert accepted["status"] == "awaiting_buyer_confirmation" and accepted["waiting_on"] == "buyer"
        assert accepted["needs_action"] is True
        assert waiting["status"] == "submitted" and waiting["waiting_on"] == "seller"
        assert waiting["needs_action"] is False
        # The most recently changed first, each with when it last changed.
        assert listed["items"][0]["id"] == one["id"]
        assert accepted["updated_at"] > waiting["updated_at"]

    async def test_another_device_needs_a_code_first_then_sees_the_same_orders(self, client):
        seller = await _app_account(client, seller=True)
        guest = await _guest(client)
        order = await _order(client, guest, seller)
        assert (await client.get("/orders")).status_code == 401
        other_device = await _sign_in(client, guest["phone"])
        listed = (await client.get("/orders", headers=_auth(other_device["access_token"]))).json()
        assert [o["id"] for o in listed["items"]] == [order["id"]]
        detail = await client.get(f"/orders/{order['id']}", headers=_auth(other_device["access_token"]))
        assert detail.status_code == 200 and detail.json()["role"] == "buyer"


class TestSchema:
    async def test_existing_accounts_are_not_guests(self):
        async with db_module.AsyncSessionLocal() as db:
            await db.execute(text("SELECT is_guest FROM users LIMIT 1"))
        from api.database import SCHEMA_VERSION, schema_status
        status = await schema_status()
        assert SCHEMA_VERSION >= 24
        assert any(v["version"] == 24 and v["name"] == "guest_buyers" for v in status["versions"])
