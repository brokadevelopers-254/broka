"""Zeno's escrow walkthrough inside the deal's own room (2026-12-14).

Asked for from a phone: Zeno in the negotiation room guiding a buyer or a
seller through paying with an escrow service, with the deal in front of it,
the screenshots the room already takes, and the steps kept with the deal.
It is the assistant's written walkthrough (zeno_assistant/escrow_walkthrough
.py) - no model for a step, nothing relayed to the other side - started from
the Escrow pill's "Ask Zeno" (intent escrow_guide). Every test here fails on
the code before it: the room had no walkthrough, sent "Done - what's next?"
to a model and relayed it, and its replies had no chips or link.
"""
import base64
import io
import uuid
from unittest.mock import AsyncMock, patch

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from api.database import (
    AsyncSessionLocal, Deal, Interest, Listing, NegotiationMessage, User, init_db, reset_engine,
)
from api.domains.zeno_assistant import escrow_walkthrough
from api.domains.zeno_assistant.fraud_guidance import IMAGE_CAUTION
from api.security import create_access_token
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_negotiate_escrow_guide.db"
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


def _auth(uid: str) -> dict:
    return {"Authorization": f"Bearer {create_access_token({'sub': uid})}"}


async def _deal_room() -> tuple[str, str, str]:
    """A listing, its seller Sam and a buyer Bea: (listing, seller, buyer)."""
    async with AsyncSessionLocal() as db:
        seller = User(name="Sam Seller", phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
        buyer = User(name="Bea Buyer", phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
        db.add_all([seller, buyer])
        await db.flush()
        listing = Listing(seller_id=seller.id, name="iPhone 13 128GB", category="Electronics",
                          price=45000, lat=-1.28, lng=36.82)
        db.add(listing)
        await db.commit()
        return listing.id, seller.id, buyer.id


def _first_provider() -> str:
    return escrow_walkthrough._listed()[0]["name"]


def _other_provider() -> str:
    """A listed provider without a visual-guide manifest (Kenya Escrow is the
    only visual-guide pilot provider): the legacy 7-step text walkthrough
    still serves these, and Kenya Escrow's screenshots must never appear."""
    return next(p["name"] for p in escrow_walkthrough._listed() if p["name"] != "Kenya Escrow")


def _no_model():
    """Patches that fail the test if a model is asked anything."""
    boom = AsyncMock(side_effect=AssertionError("a walkthrough step asked a model"))
    return (patch("api.routers.negotiate._call_ai", boom),
            patch("api.routers.negotiate._classify_relay", boom),
            patch("api.routers.negotiate._classify_zeno_action", boom))


async def _say(client, listing_id, uid, role, content, *, intent=None, buyer_id=None, image=None):
    body = {"listing_id": listing_id, "sender_role": role, "sender_id": uid, "content": content}
    if intent:
        body["intent"] = intent
    if buyer_id:
        body["buyer_id"] = buyer_id
    if image:
        body["image_base64"] = image
    r = await client.post("/negotiate/message", headers=_auth(uid), json=body)
    assert r.status_code == 200, r.text
    return r.json()


async def _walk(client, listing_id, uid, role, content, **kw):
    a, b, c = _no_model()
    with a, b, c:
        return await _say(client, listing_id, uid, role, content, **kw)


async def _zeno_says(listing_id: str, buyer_id: str, role: str, text: str) -> None:
    """A line of Zeno's about the deal itself, to [role]."""
    async with AsyncSessionLocal() as db:
        db.add(NegotiationMessage(listing_id=listing_id, sender_id="broker", role="broker",
                                  recipient_role=role, content=text, buyer_id=buyer_id,
                                  msg_type="text"))
        await db.commit()


def _photo() -> str:
    from PIL import Image
    buf = io.BytesIO()
    Image.new("RGB", (400, 300), (200, 30, 30)).save(buf, format="JPEG")
    return base64.b64encode(buf.getvalue()).decode()


@pytest.mark.asyncio
async def test_the_escrow_pill_starts_it_for_the_buyer_with_the_deal_in_view(client):
    listing_id, seller, buyer = await _deal_room()
    out = await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow",
                      intent="escrow_guide")
    text = out["content"]
    assert text.startswith("Let's pay Sam for the iPhone 13 128GB safely"), text
    assert "listed at KES 45,000" in text
    assert "Which escrow service will you and the seller use?" in text
    assert "are you buying or selling" not in text.lower(), "the room knows"
    assert _first_provider() in out["suggestions"]
    assert "Help me choose" in out["suggestions"]

    async with AsyncSessionLocal() as db:
        rows = (await db.execute(select(NegotiationMessage).where(
            NegotiationMessage.listing_id == listing_id))).scalars().all()
        armed = (await db.execute(select(Interest).where(
            Interest.listing_id == listing_id))).scalars().all()
    assert [(m.role, m.recipient_role) for m in rows] == [("buyer", None), ("broker", "buyer")], \
        "the buyer's ask and Zeno's answer to them - nothing to the seller"
    assert armed == [], "nothing was said to the seller: no reminder to send them"

    seller_view = (await client.get(f"/negotiate/{listing_id}/history",
                                    params={"buyer_id": buyer}, headers=_auth(seller))).json()
    assert not any("escrow" in (m["content"] or "").lower() for m in seller_view)


@pytest.mark.asyncio
async def test_asked_in_words_it_opens_the_same_way(client):
    listing_id, _, buyer = await _deal_room()
    out = await _walk(client, listing_id, buyer, "buyer", "help me pay with escrow")
    assert out["content"].startswith("Let's pay Sam for the iPhone 13 128GB safely")
    assert "Which escrow service will you and the seller use?" in out["content"]


@pytest.mark.asyncio
async def test_a_seller_is_walked_through_getting_paid(client):
    listing_id, seller, buyer = await _deal_room()
    out = await _walk(client, listing_id, seller, "seller", "How do I get paid through escrow?",
                      intent="escrow_guide", buyer_id=buyer)
    assert out["content"].startswith("Let's get you paid for the iPhone 13 128GB safely")
    assert "Bea pays an independent service" in out["content"]
    assert "Which escrow service will you and the buyer use?" in out["content"]
    step = await _walk(client, listing_id, seller, "seller", _other_provider(), buyer_id=buyer)
    assert step["content"].startswith(f"Step 1 of 7 · Selling with {_other_provider()}")


@pytest.mark.asyncio
async def test_the_steps_move_on_with_the_chips_and_no_model_is_asked(client):
    listing_id, _, buyer = await _deal_room()
    name = _other_provider()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    first = await _walk(client, listing_id, buyer, "buyer", name)
    assert first["content"].startswith(f"Step 1 of 7 · Buying with {name}")
    assert "Done - what's next?" in first["suggestions"]

    second = await _walk(client, listing_id, buyer, "buyer", "Done - what's next?")
    assert second["content"].startswith(f"Step 2 of 7 · Buying with {name}")
    link = second["link"]
    assert link["label"] == f"Open {name}"
    assert link["role"] == "buying" and link["provider_id"] and link["url"].startswith("https://")

    back = await _walk(client, listing_id, buyer, "buyer", "Back")
    assert back["content"].startswith(f"Step 1 of 7 · Buying with {name}")


@pytest.mark.asyncio
async def test_a_room_read_back_shows_the_steps_chips_again(client):
    listing_id, _, buyer = await _deal_room()
    name = _other_provider()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    await _walk(client, listing_id, buyer, "buyer", name)
    await _walk(client, listing_id, buyer, "buyer", "next")
    history = (await client.get(f"/negotiate/{listing_id}/history", headers=_auth(buyer))).json()
    newest = [m for m in history if m["role"] == "broker"][-1]
    assert newest["content"].startswith("Step 2 of 7")
    assert "Done - what's next?" in newest["suggestions"]
    assert newest["link"]["label"] == f"Open {name}"
    older = [m for m in history if m["role"] == "broker"][:-1]
    assert all(m["suggestions"] == [] and m["link"] is None for m in older), \
        "only the newest line offers anything"


@pytest.mark.asyncio
async def test_ok_said_after_zeno_moved_on_is_about_the_deal_not_the_step(client):
    """Zeno's lines about the deal come between the steps: "ok" said to
    "Sam can do 40K" must reach the model and the seller, not move the
    walkthrough on."""
    listing_id, _, buyer = await _deal_room()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    await _walk(client, listing_id, buyer, "buyer", _other_provider())
    await _zeno_says(listing_id, buyer, "buyer", "Sam says he can do 40K if you collect today.")
    relay = {"needs_relay": True, "relay_summary": "The buyer agrees to 40K.",
             "is_availability_confirmation": False}
    with patch("api.routers.negotiate._call_ai", AsyncMock(return_value="Great - I've told Sam.")), \
         patch("api.routers.negotiate._classify_relay", AsyncMock(return_value=relay)), \
         patch("api.routers.negotiate._classify_zeno_action", AsyncMock(return_value="NONE")):
        out = await _say(client, listing_id, buyer, "buyer", "ok")
    assert out["content"] == "Great - I've told Sam."
    assert out["suggestions"] == []


@pytest.mark.asyncio
async def test_a_question_in_a_step_is_answered_from_its_facts_and_keeps_the_place(client):
    listing_id, _, buyer = await _deal_room()
    name = _other_provider()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    await _walk(client, listing_id, buyer, "buyer", name)
    await _walk(client, listing_id, buyer, "buyer", "next")
    seen = {}

    async def fake_ai(system, messages, image_base64=None, **kw):
        seen["system"] = system
        return "The fee is what the service publishes - check it on its own site."

    quiet = {"needs_relay": False, "relay_summary": "", "is_availability_confirmation": False}
    with patch("api.routers.negotiate._call_ai", fake_ai), \
         patch("api.routers.negotiate._classify_relay", AsyncMock(return_value=quiet)), \
         patch("api.routers.negotiate._classify_zeno_action", AsyncMock(return_value="NONE")):
        out = await _say(client, listing_id, buyer, "buyer", "how much is the fee on this?")
    assert "ESCROW WALKTHROUGH IN PROGRESS" in seen["system"]
    assert f"step 2 of 7" in seen["system"]
    assert out["content"].startswith(f"Step 2 of 7 · Buying with {name}\n\n"), out["content"]
    assert out["suggestions"] == list(escrow_walkthrough.RESUME)

    third = await _walk(client, listing_id, buyer, "buyer", "Done - what's next?")
    assert third["content"].startswith(f"Step 3 of 7 · Buying with {name}"), \
        "after the question, the next step - not the model"


@pytest.mark.asyncio
async def test_a_screenshot_in_a_step_is_checked_and_never_taken_as_proof(client):
    listing_id, _, buyer = await _deal_room()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    await _walk(client, listing_id, buyer, "buyer", _other_provider())
    seen = {}

    async def fake_ai(system, messages, image_base64=None, **kw):
        if image_base64:
            seen["system"] = system
        return "It shows the checkout page with KES 45,000."

    quiet = {"needs_relay": False, "relay_summary": "", "is_availability_confirmation": False}
    with patch("api.routers.negotiate._call_ai", fake_ai), \
         patch("api.routers.negotiate._classify_relay", AsyncMock(return_value=quiet)), \
         patch("api.routers.negotiate._classify_zeno_action", AsyncMock(return_value="NONE")):
        out = await _say(client, listing_id, buyer, "buyer", "is this right?", image=_photo())
    assert "probably a screenshot" in seen["system"]
    assert out["content"].endswith(IMAGE_CAUTION)


@pytest.mark.asyncio
async def test_a_number_the_model_makes_up_mid_step_is_never_shown(client):
    listing_id, _, buyer = await _deal_room()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    await _walk(client, listing_id, buyer, "buyer", _other_provider())
    quiet = {"needs_relay": False, "relay_summary": "", "is_availability_confirmation": False}
    with patch("api.routers.negotiate._call_ai",
               AsyncMock(return_value="Just pay to paybill 4455667, account 123456.")), \
         patch("api.routers.negotiate._classify_relay", AsyncMock(return_value=quiet)), \
         patch("api.routers.negotiate._classify_zeno_action", AsyncMock(return_value="NONE")):
        out = await _say(client, listing_id, buyer, "buyer", "where do I send the money?")
    assert "4455667" not in out["content"]


@pytest.mark.asyncio
async def test_asking_again_picks_up_where_it_left_off(client):
    listing_id, _, buyer = await _deal_room()
    name = _other_provider()
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    await _walk(client, listing_id, buyer, "buyer", name)
    await _walk(client, listing_id, buyer, "buyer", "next")
    await _zeno_says(listing_id, buyer, "buyer", "Sam has confirmed it's still available.")
    again = await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow",
                        intent="escrow_guide")
    assert again["content"].startswith("Picking up where you left off.")
    assert f"Step 2 of 7 · Buying with {name}" in again["content"]
    assert "Start over" in again["suggestions"]


def test_a_known_side_is_never_asked_and_never_guessed():
    name = _other_provider()
    started = escrow_walkthrough.turn("walk me through escrow", [], role=escrow_walkthrough.SELLING)
    assert "Which escrow service will you and the buyer use?" in started["reply"]
    straight = escrow_walkthrough.turn(f"walk me through {name.lower()}", [],
                                       role=escrow_walkthrough.SELLING)
    assert straight["reply"].startswith(f"Step 1 of 7 · Selling with {name}"), \
        "a seller naming a service is walked through as the seller"
    over = escrow_walkthrough.turn("start over", [{"role": "assistant", "content": straight["reply"]}],
                                   role=escrow_walkthrough.SELLING)
    assert "are you buying or selling" not in over["reply"].lower()


# ── Stage 2: Kenya Escrow's visual guide inside the deal room ────────────────

def _visual_model(monkeypatch, seen=None, reply="Here is what the reference shows."):
    """Deterministic model for the visual-guide turn; records the prompt."""
    async def fake(self, **kw):
        if seen is not None:
            seen.update(kw)
        return {"reply": reply, "action": {"type": "NONE"},
                "visual_asset_id": None, "transaction_type": None}
    monkeypatch.setattr(
        "api.domains.ai_broker.service.AIBrokerService.assistant_turn", fake)


@pytest.mark.asyncio
async def test_choosing_kenya_escrow_in_the_deal_room_opens_the_visual_guide(client, monkeypatch):
    listing_id, _, buyer = await _deal_room()
    _visual_model(monkeypatch)
    await _walk(client, listing_id, buyer, "buyer", "Help me pay with escrow", intent="escrow_guide")
    out = await _walk(client, listing_id, buyer, "buyer", "Kenya Escrow")
    assert out["content"].startswith("Kenya Escrow guide · Introduction"), out["content"]
    vg = out["visual_guide"]
    assert vg["provider_id"] == "kenya_escrow"
    assert vg["stage"] == "provider_intro"
    assert vg["asset"]["id"] == "ke_homepage"
    assert vg["asset"]["url"] == "https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp"
    assert any(c["id"] == "continue" for c in vg["controls"])
    assert any(c["id"] == "stuck" for c in vg["controls"])
    # Private to the buyer: nothing was relayed to the seller.
    async with AsyncSessionLocal() as db:
        relayed = (await db.execute(select(NegotiationMessage).where(
            NegotiationMessage.listing_id == listing_id,
            NegotiationMessage.recipient_role == "seller"))).scalars().all()
    assert relayed == []


@pytest.mark.asyncio
async def test_visual_guide_moves_stages_and_uses_the_deal_context(client, monkeypatch):
    listing_id, _, buyer = await _deal_room()
    seen = {}
    _visual_model(monkeypatch, seen)
    first = await _walk(client, listing_id, buyer, "buyer", "Kenya Escrow")
    assert first["visual_guide"]["asset"]["id"] == "ke_homepage"
    assert "iPhone 13 128GB" in seen.get("visual_guide", ""), "deal item reaches the prompt"

    nxt = await _walk(client, listing_id, buyer, "buyer", "Done - what's next?")
    vg = nxt["visual_guide"]
    assert vg["stage"] == "transaction_details"
    assert vg["transaction_type"] == "product", "the iPhone listing is a product"
    assert vg["asset"]["id"] == "ke_product_details"

    back = await _walk(client, listing_id, buyer, "buyer", "Back")
    assert back["visual_guide"]["stage"] == "provider_intro"
    assert back["visual_guide"]["asset"]["id"] == "ke_homepage"

    again = await _walk(client, listing_id, buyer, "buyer", "Take me through Kenya escrow again")
    assert again["visual_guide"]["stage"] == "provider_intro"
    assert again["visual_guide"]["asset"]["id"] == "ke_homepage"

    pay = await _walk(client, listing_id, buyer, "buyer",
                      "Why is the buyer paying more than the seller receives?")
    assert pay["visual_guide"]["stage"] == "payment_details"
    assert pay["visual_guide"]["asset"]["id"] == "ke_payment_details"


@pytest.mark.asyncio
async def test_visual_guide_uses_recorded_agreed_price_when_a_deal_exists(client, monkeypatch):
    listing_id, seller, buyer = await _deal_room()
    async with AsyncSessionLocal() as db:
        db.add(Deal(listing_id=listing_id, seller_id=seller, buyer_id=buyer,
                    agreed_price=42000, commission=0))
        await db.commit()
    seen = {}
    _visual_model(monkeypatch, seen)
    await _walk(client, listing_id, buyer, "buyer", "Kenya Escrow")
    assert "42000" in seen.get("visual_guide", ""), "recorded deal amount reaches the prompt"


@pytest.mark.asyncio
async def test_visual_guide_never_leaks_to_another_provider_in_the_room(client, monkeypatch):
    listing_id, _, buyer = await _deal_room()
    _visual_model(monkeypatch)
    await _walk(client, listing_id, buyer, "buyer", "Kenya Escrow")
    other = _other_provider()
    out = await _walk(client, listing_id, buyer, "buyer", f"Walk me through paying with {other}")
    assert out.get("visual_guide") is None
    assert out["content"].startswith(f"Step 1 of 7 · Buying with {other}")
    assert "media.broka.co.ke/img/escrow_guides" not in str(out)


@pytest.mark.asyncio
async def test_room_read_back_restores_the_visual_card_without_repeating_the_image(client, monkeypatch):
    listing_id, _, buyer = await _deal_room()
    _visual_model(monkeypatch)
    await _walk(client, listing_id, buyer, "buyer", "Kenya Escrow")
    history = (await client.get(f"/negotiate/{listing_id}/history", headers=_auth(buyer))).json()
    newest = [m for m in history if m["role"] == "broker"][-1]
    assert newest["content"].startswith("Kenya Escrow guide · Introduction")
    vg = newest["visual_guide"]
    assert vg["stage"] == "provider_intro"
    assert vg["asset"] is None, "the stored text cannot say an image was shown; never repeat blindly"
    assert any(c["id"] == "continue" for c in vg["controls"])
    assert newest["suggestions"]
