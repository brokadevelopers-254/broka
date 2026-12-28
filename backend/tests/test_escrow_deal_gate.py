"""The escrow visual guide needs a deal (2026-12-28).

The Kenya Escrow visual guide walks through ONE deal - its item, its side,
its amount. It runs in that deal's own room (the negotiation room, the order
page); from the standalone Zeno screen, with no deal in hand, Zeno only
explains what escrow is / how it works. Anything that asks to be guided
through paying is asked which ongoing deal it means:

  * the app: "Is it your ongoing negotiation with Xavier concerning the Xpon
    router?" - the user's own negotiation threads, newest first, finished
    deals left out; confirming (tapping the card, typing the name, or "yes")
    opens that negotiation's Zeno room with start_escrow_guide, where the
    visual guide continues with the deal in front of it;
  * the web storefront (channel "web"): the same question about the signed-in
    visitor's open store orders, answered with OPEN_ORDER choices the order
    page continues on;
  * a guest (no account) has no deals to ask about, and is told where
    guidance happens instead;
  * a deal context sent by the screen (Stage 1 preparation) or a general
    "what is escrow / how does it work" question still gets its answer.
"""
import json
import uuid

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from main import app
from api.database import (
    AsyncSessionLocal, Deal, DealStatus, Listing, NegotiationMessage, User, init_db, reset_engine,
)
from api.domains.ai_broker.service import AIBrokerService
from api.models.store import Store
from api.models.store_order import StoreOrder, StoreOrderItem
from api.security import create_access_token

DEAL_CTX = {"item_description": "Xpon router", "role": "buyer", "agreed_amount": 4500}


@pytest.fixture(autouse=True)
def _force_inprocess_events(monkeypatch):
    from api.core.config import settings
    monkeypatch.setattr(type(settings), "redis_enabled", property(lambda self: False))


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_escrow_deal_gate.db"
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


def _model(monkeypatch, prompts, reply="Kenya Escrow holds the payment until the item is received."):
    async def fake(self, messages, cache_key=None, image_base64=None):
        prompts.append(messages[0]["content"])
        return json.dumps({"reply": reply, "action": {"type": "NONE"},
                           "visual_asset_id": "ke_homepage", "transaction_type": None})

    monkeypatch.setattr(AIBrokerService, "_call_ai", fake)


def _ctx(deal=None, stage=None):
    out = {"provider_id": "kenya_escrow", "visual_guide": True, "active": True}
    if deal is not None:
        out["deal"] = deal
    if stage is not None:
        out["stage"] = stage
    return out


async def _user(name: str) -> User:
    u = User(name=name, phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    return u


def _headers(u: User) -> dict:
    return {"Authorization": f"Bearer {create_access_token({'sub': u.id})}"}


async def _say(client, user, text, *, ctx=None, history=None, channel=None):
    body = {"message": text, "history": history or [], "language": "english",
            "guide_context": ctx}
    if channel:
        body["channel"] = channel
    r = await client.post("/zeno/assistant/turn", headers=_headers(user), json=body)
    assert r.status_code == 200, r.text
    return r.json()


async def _thread(seller: User, buyer: User, *, listing_name: str, title: str = "hi",
                  deal_status: DealStatus | None = None, buyer_name: str | None = None) -> dict:
    """One negotiation thread: a listing by [seller], a message from [buyer]
    about it, and optionally a Deal row in [deal_status]. Returns ids."""
    async with AsyncSessionLocal() as db:
        listing = Listing(seller_id=seller.id, name=listing_name, category="Electronics",
                          price=4500, lat=-1.28, lng=36.82)
        db.add(listing)
        await db.flush()
        db.add(NegotiationMessage(listing_id=listing.id, sender_id=buyer.id, role="buyer",
                                  recipient_role="seller", content=title, buyer_id=buyer.id,
                                  msg_type="text"))
        if deal_status is not None:
            db.add(Deal(listing_id=listing.id, seller_id=seller.id, buyer_id=buyer.id,
                        agreed_price=4500, commission=0, status=deal_status))
        await db.commit()
        return {"listing_id": listing.id, "listing_name": listing_name,
                "seller_id": seller.id, "buyer_id": buyer.id}


class TestStandaloneScreenAsksWhichDeal:
    @pytest.mark.asyncio
    async def test_guide_request_with_no_ongoing_negotiation_explains_and_does_not_start(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        user = await _user("Amina Buyer")
        out = await _say(client, user, "Guide me through Kenya Escrow", ctx=_ctx())
        assert "visual_guide" not in out
        assert out["action"] is None
        assert "no deal for me to walk through" in out["reply"]
        assert "What is escrow?" in out["suggestions"]
        assert prompts == []  # the gate costs no model call

    @pytest.mark.asyncio
    async def test_asks_which_ongoing_negotiation_and_lists_it(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        seller, buyer = await _user("Xavier Njoroge"), await _user("Amina Buyer")
        t = await _thread(seller, buyer, listing_name="Xpon router")
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx())
        assert "visual_guide" not in out
        assert out["reply"] == "Is it your ongoing negotiation with Xavier concerning the Xpon router?"
        assert out["action"] == {
            "type": "OPEN_CHAT",
            "choices": [{
                "listing_id": t["listing_id"], "listing_name": "Xpon router",
                "peer_id": seller.id, "peer_name": "Xavier Njoroge",
                "role": "buyer", "buyer_id": buyer.id,
            }],
            "requires_confirmation": True,
            "start_escrow_guide": True,
            "choices_title": "Which deal should I guide you through?",
        }
        assert prompts == []

    @pytest.mark.asyncio
    async def test_a_seller_is_asked_about_their_buyer(self, client, monkeypatch):
        _model(monkeypatch, [])
        seller, buyer = await _user("Sam Seller"), await _user("Grace Otieno")
        t = await _thread(seller, buyer, listing_name="Sofa set")
        out = await _say(client, seller, "Guide me through Kenya Escrow", ctx=_ctx())
        assert out["reply"] == "Is it your ongoing negotiation with Grace concerning the Sofa set?"
        target = out["action"]["choices"][0]
        assert target["role"] == "seller" and target["buyer_id"] == buyer.id
        assert target["listing_id"] == t["listing_id"]

    @pytest.mark.asyncio
    async def test_several_negotiations_are_all_listed_newest_first_up_to_four(self, client, monkeypatch):
        _model(monkeypatch, [])
        seller, buyer = await _user("Sam Seller"), await _user("Amina Buyer")
        names = ["Xpon router", "Sofa set", "MacBook Pro", "Office chair", "Garden hose"]
        for name in names:
            await _thread(seller, buyer, listing_name=name)
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx())
        assert "Which ongoing negotiation do you mean?" in out["reply"]
        assert "Garden hose" in out["reply"] and "Office chair" in out["reply"]
        assert "Xpon router" not in out["reply"]  # the oldest of five: only the newest four
        assert len(out["action"]["choices"]) == 4
        assert out["action"]["requires_confirmation"] is True
        assert out["action"]["start_escrow_guide"] is True

    @pytest.mark.asyncio
    async def test_finished_deals_are_not_offered(self, client, monkeypatch):
        _model(monkeypatch, [])
        seller, buyer = await _user("Sam Seller"), await _user("Amina Buyer")
        await _thread(seller, buyer, listing_name="Old released deal", deal_status=DealStatus.released)
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx())
        assert "Old released deal" not in out["reply"]
        assert out["action"] is None
        assert "no deal for me to walk through" in out["reply"]

        await _thread(seller, buyer, listing_name="Ongoing router", deal_status=DealStatus.negotiating)
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx())
        assert out["reply"] == "Is it your ongoing negotiation with Sam concerning the Ongoing router?"

    @pytest.mark.asyncio
    async def test_naming_the_deal_opens_its_zeno_room_with_the_guide(self, client, monkeypatch):
        _model(monkeypatch, [])
        seller, buyer = await _user("Xavier Njoroge"), await _user("Amina Buyer")
        t = await _thread(seller, buyer, listing_name="Xpon router")
        out = await _say(client, buyer, "It's the Xpon router", ctx=_ctx())
        assert out["action"]["type"] == "OPEN_CHAT"
        assert out["action"]["target"]["listing_id"] == t["listing_id"]
        assert out["action"]["start_escrow_guide"] is True
        assert out["action"].get("choices") is None
        assert out["reply"].startswith("Opening your chat with Xavier about Xpon router.")

    @pytest.mark.asyncio
    async def test_yes_after_the_question_opens_that_room(self, client, monkeypatch):
        _model(monkeypatch, [])
        seller, buyer = await _user("Xavier Njoroge"), await _user("Amina Buyer")
        t = await _thread(seller, buyer, listing_name="Xpon router")
        asked = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx())
        history = [{"role": "user", "content": "Guide me through Kenya Escrow"},
                   {"role": "assistant", "content": asked["reply"]}]
        out = await _say(client, buyer, "yes", ctx=_ctx(), history=history)
        assert out["action"]["target"]["listing_id"] == t["listing_id"]
        assert out["action"]["start_escrow_guide"] is True

    @pytest.mark.asyncio
    async def test_a_general_question_is_still_answered_without_a_deal(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        user = await _user("Amina Buyer")
        out = await _say(client, user, "What is escrow?", ctx=_ctx())
        assert out["visual_guide"]["stage"] == "provider_intro"
        assert out["visual_guide"]["asset"]["id"] == "ke_homepage"
        assert out["visual_guide"]["deal_context_summary"]["has_item"] is False
        assert out["action"] is None

    @pytest.mark.asyncio
    async def test_continue_from_the_introduction_without_a_deal_asks_which_deal(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        seller, buyer = await _user("Xavier Njoroge"), await _user("Amina Buyer")
        await _thread(seller, buyer, listing_name="Xpon router")
        out = await _say(client, buyer, "Continue", ctx=_ctx(stage="provider_intro"))
        assert "visual_guide" not in out
        assert out["reply"] == "Is it your ongoing negotiation with Xavier concerning the Xpon router?"
        assert prompts == []

    @pytest.mark.asyncio
    async def test_with_deal_context_the_visual_guide_runs_as_before(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        user = await _user("Amina Buyer")
        out = await _say(client, user, "Guide me through Kenya Escrow", ctx=_ctx(deal=DEAL_CTX))
        assert out["visual_guide"]["stage"] == "provider_intro"
        assert out["visual_guide"]["deal_context_summary"]["has_item"] is True
        assert out["action"] is None
        assert len(prompts) == 1


class TestWebStorefrontGate:
    @staticmethod
    async def _order(buyer: User, seller: User, *, item: str, store_name: str,
                     status: str = "submitted") -> str:
        async with AsyncSessionLocal() as db:
            store = Store(owner_id=seller.id, name=store_name,
                          slug=f"shop-{uuid.uuid4().hex[:10]}")
            db.add(store)
            await db.flush()
            listing = Listing(seller_id=seller.id, name=item, category="Electronics",
                              price=2500, lat=-1.28, lng=36.82)
            db.add(listing)
            await db.flush()
            order = StoreOrder(
                reference=f"BK-{uuid.uuid4().hex[:8].upper()}", store_id=store.id,
                seller_id=seller.id, buyer_id=buyer.id, status=status,
                requested_subtotal_minor=250000, requested_fulfilment="collection",
                fulfilment="collection", idempotency_key=uuid.uuid4().hex,
                request_fingerprint=uuid.uuid4().hex,
            )
            db.add(order)
            await db.flush()
            db.add(StoreOrderItem(order_id=order.id, listing_id=listing.id, position=0,
                                  name=item, requested_quantity=1,
                                  requested_unit_price_minor=250000))
            await db.commit()
            return order.id

    @pytest.mark.asyncio
    async def test_web_guide_request_asks_which_open_order(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        buyer, seller = await _user("Amina Buyer"), await _user("Sam Seller")
        oid = await self._order(buyer, seller, item="Samsung A15 phone", store_name="Amina Phones")
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx(), channel="web")
        assert "visual_guide" not in out
        assert out["reply"] == "Is it your order for Samsung A15 phone from Amina Phones?"
        action = out["action"]
        assert action["type"] == "OPEN_ORDER" and action["requires_confirmation"] is True
        assert action["order_choices"] == [{
            "order_id": oid, "reference": action["order_choices"][0]["reference"],
            "item": "Samsung A15 phone", "store_name": "Amina Phones",
            "role": "buyer", "status_label": "Waiting for the store to reply",
        }]
        assert prompts == []

    @pytest.mark.asyncio
    async def test_web_yes_after_the_order_question_opens_that_order(self, client, monkeypatch):
        _model(monkeypatch, [])
        buyer, seller = await _user("Amina Buyer"), await _user("Sam Seller")
        oid = await self._order(buyer, seller, item="Samsung A15 phone", store_name="Amina Phones")
        asked = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx(), channel="web")
        history = [{"role": "user", "content": "Guide me through Kenya Escrow"},
                   {"role": "assistant", "content": asked["reply"]}]
        out = await _say(client, buyer, "yes", ctx=_ctx(), history=history, channel="web")
        assert out["action"]["type"] == "OPEN_ORDER"
        assert out["action"]["order_choices"][0]["order_id"] == oid
        assert out["action"]["requires_confirmation"] is False
        assert out["reply"].startswith("Opening your order for Samsung A15 phone from Amina Phones.")

    @pytest.mark.asyncio
    async def test_web_with_no_open_order_explains_and_asks_nothing(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        buyer = await _user("Amina Buyer")
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx(), channel="web")
        assert "visual_guide" not in out
        assert out["action"] is None
        assert "couldn't find an open order" in out["reply"]
        assert prompts == []

    @pytest.mark.asyncio
    async def test_web_order_page_with_deal_context_runs_the_visual_guide(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts)
        buyer = await _user("Amina Buyer")
        out = await _say(client, buyer, "Guide me through Kenya Escrow", ctx=_ctx(deal=DEAL_CTX), channel="web")
        assert out["visual_guide"]["stage"] == "provider_intro"
        assert out["action"] is None
        assert len(prompts) == 1


class TestGuestRouteGate:
    async def _post(self, client, message, *, ctx=None):
        body = {"message": message, "history": []}
        if ctx is not None:
            body["guide_context"] = ctx
        r = await client.post("/zeno/escrow-guide/turn", json=body)
        assert r.status_code == 200, r.text
        return r.json()

    @pytest.mark.asyncio
    async def test_guest_without_deal_is_not_walked_through_visually(self, client):
        out = await self._post(client, "Guide me through Kenya Escrow", ctx=_ctx())
        assert "visual_guide" not in out
        assert "media.broka.co.ke" not in json.dumps(out)
        assert "one specific deal" in out["reply"]
        assert out["suggestions"] == ["What is escrow?", "How does escrow work?"]

    @pytest.mark.asyncio
    async def test_guest_general_question_is_still_explained(self, client):
        out = await self._post(client, "What is escrow?", ctx=_ctx())
        assert out["visual_guide"]["stage"] == "provider_intro"
        assert out["visual_guide"]["asset"]["id"] == "ke_homepage"

    @pytest.mark.asyncio
    async def test_guest_on_an_order_page_with_deal_context_gets_the_visual_guide(self, client):
        out = await self._post(client, "Guide me through Kenya Escrow", ctx=_ctx(deal=DEAL_CTX))
        assert out["visual_guide"]["stage"] == "provider_intro"
        assert out["visual_guide"]["asset"]["id"] == "ke_homepage"
