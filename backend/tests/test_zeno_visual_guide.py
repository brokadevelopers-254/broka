"""Kenya Escrow contextual visual guidance (Stage 2).

Covers the manifest/URL contract, product vs service illustration choice as
alternatives of ONE stage, model-grounded answers with deal context,
deduplication of images on follow-ups, Back/Continue and the interactive
screen-check controls, information-gap honesty for uncovered stages, scoped
demo-amount fraud-guard handling, model failure fallback, and isolation from
other providers (Kelele never gets Kenya Escrow's illustrations).
"""
import json
import uuid
from urllib.parse import urlparse

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from main import app
from api.database import AsyncSessionLocal, User, init_db, reset_engine
from api.domains.escrow_directory import catalogue
from api.domains.ai_broker.service import AIBrokerService
from api.domains.zeno_assistant import fraud_guidance, visual_guides
from api.domains.zeno_assistant.visual_guides.kenya_escrow import KENYA_ESCROW_MANIFEST as KE
from api.security import create_access_token

EXPECTED_URLS = {
    "ke_homepage": "https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp",
    "ke_product_details": "https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp",
    "ke_service_details": "https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp",
    "ke_payment_details": "https://media.broka.co.ke/img/escrow_guides/04-payment-details-masked-demo.webp",
}


@pytest.fixture(autouse=True)
def _force_inprocess_events(monkeypatch):
    from api.core.config import settings
    monkeypatch.setattr(type(settings), "redis_enabled", property(lambda self: False))


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_visual_guide.db"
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


async def _auth(client) -> dict:
    u = User(name="Amina", phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    token = create_access_token({"sub": u.id})
    return {"Authorization": f"Bearer {token}"}


def _model_script(monkeypatch, script):
    """Fake model: pops (or computes) a dict per call and records prompts."""
    prompts = []

    async def fake(self, messages, cache_key=None, image_base64=None):
        prompt = messages[0]["content"]
        prompts.append(prompt)
        item = script(prompt, len(prompts) - 1) if callable(script) else script
        if isinstance(item, Exception):
            raise item
        return json.dumps(item)

    monkeypatch.setattr(AIBrokerService, "_call_ai", fake)
    return prompts


def _no_model(monkeypatch):
    async def boom(self, messages, cache_key=None, image_base64=None):
        raise RuntimeError("model offline")

    monkeypatch.setattr(AIBrokerService, "_call_ai", boom)


def _ctx(stage=None, tx=None, shown=None, deal=None, provider="kenya_escrow"):
    out = {"provider_id": provider, "visual_guide": True, "active": True}
    if stage is not None:
        out["stage"] = stage
    if tx is not None:
        out["transaction_type"] = tx
    if shown is not None:
        out["shown_asset_ids"] = shown
    if deal is not None:
        out["deal"] = deal
    return out


async def _say(client, headers, text, *, ctx=None, history=None):
    r = await client.post("/zeno/assistant/turn", headers=headers, json={
        "message": text,
        "history": history or [],
        "language": "english",
        "guide_context": ctx,
    })
    assert r.status_code == 200, r.text
    return r.json()


class TestManifestContract:
    def test_four_exact_r2_urls_on_media_domain_only(self):
        assets = {a["id"]: a for a in KE["assets"]}
        assert set(assets) == set(EXPECTED_URLS)
        for aid, url in EXPECTED_URLS.items():
            assert assets[aid]["url"] == url
            u = urlparse(assets[aid]["url"])
            assert u.scheme == "https" and u.hostname == "media.broka.co.ke"
            assert u.path.startswith("/img/escrow_guides/")
        assert KE["provider_id"] == "kenya_escrow"
        assert KE["display_name"] == "Kenya Escrow"
        assert KE["website"] == "https://kenyaescrow.com"

    def test_stage_and_transaction_type_mapping_and_single_details_stage(self):
        stages = KE["stage_order"]
        assert stages == ["provider_intro", "transaction_details", "payment_details"]
        by_id = {a["id"]: a for a in KE["assets"]}
        assert by_id["ke_homepage"]["stage"] == "provider_intro"
        assert by_id["ke_homepage"]["transaction_type"] == "all"
        assert by_id["ke_product_details"]["stage"] == "transaction_details"
        assert by_id["ke_product_details"]["transaction_type"] == "product"
        assert by_id["ke_service_details"]["stage"] == "transaction_details"
        assert by_id["ke_service_details"]["transaction_type"] == "service"
        assert by_id["ke_payment_details"]["stage"] == "payment_details"
        assert by_id["ke_payment_details"]["transaction_type"] == "all"
        # Unsupported stages explicitly declared, never invented
        for key in ("payment_confirmation", "seller_notification", "transaction_tracking",
                    "delivery_confirmation", "refunds_disputes", "funds_release"):
            assert key in KE["unsupported_stages"]

    def test_provider_id_aliases_do_not_leak_into_other_providers(self):
        assert visual_guides.canonical_provider_id("kenyaescrow") == "kenya_escrow"
        assert visual_guides.canonical_provider_id("kenya_escrow") == "kenya_escrow"
        assert visual_guides.canonical_provider_id("Kenya Escrow") == "kenya_escrow"
        assert visual_guides.canonical_provider_id("kelele") is None
        assert visual_guides.canonical_provider_id("escrowkenya") is None
        assert visual_guides.manifest_for("kelele") is None


@pytest.mark.asyncio
class TestVisualGuideTurns:
    async def test_general_provider_question_shows_homepage_with_model_explanation(self, client, monkeypatch):
        headers = await _auth(client)
        prompts = _model_script(monkeypatch, lambda p, i: {
            "reply": "Kenya Escrow describes itself as an escrow service that holds M-Pesa payments until agreed conditions are met; those statistics and promises are the provider's own marketing, not independently verified by Broka.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_homepage",
            "transaction_type": None,
        })
        out = await _say(client, headers, "What exactly is Kenya Escrow?", ctx=_ctx())
        assert out["source"] == "model"
        assert out["visual_guide"]["stage"] == "provider_intro"
        assert out["visual_guide"]["asset"]["id"] == "ke_homepage"
        assert out["visual_guide"]["asset"]["url"] == EXPECTED_URLS["ke_homepage"]
        assert "Kenya Escrow describes itself" in out["reply"]
        assert out["action"] is None
        assert prompts and "kenya_escrow" in prompts[0] and "ke_homepage" in prompts[0]
        control_labels = [c["label"] for c in out["visual_guide"]["controls"]]
        for lbl in ("Continue", "I can see this screen", "My screen looks different", "I'm stuck"):
            assert lbl in control_labels

    async def test_product_question_uses_deal_context_and_product_illustration(self, client, monkeypatch):
        headers = await _auth(client)
        deal = {
            "item_description": "Airtel 4G router with power adapter",
            "agreed_amount": 4800,
            "currency": "KES",
            "role": "buyer",
            "counterparty_name": "Arnold",
            "deal_id": "d-42",
            "counterparty_id": "seller-1",
        }
        prompts = _model_script(monkeypatch, lambda p, i: {
            "reply": "For your Airtel 4G router, name it clearly in Item / Service Name and mention Wi-Fi and the power adapter in Description so it matches what Arnold agreed to supply.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_product_details",
            "transaction_type": "product",
        })
        out = await _say(client, headers, "I'm buying an Airtel router. What should I enter?", ctx=_ctx(deal=deal))
        assert out["visual_guide"]["asset"]["id"] == "ke_product_details"
        assert out["visual_guide"]["transaction_type"] == "product"
        assert out["visual_guide"]["stage"] == "transaction_details"
        prompt = prompts[0]
        for fact in ("Airtel 4G router with power adapter", "4,800" if "4,800" in prompt else "4800", "Arnold", "buyer", "d-42"):
            assert fact in prompt, fact

    async def test_service_question_uses_service_illustration_never_product(self, client, monkeypatch):
        headers = await _auth(client)
        # Even if the model mistakenly picks the product image for a service question, engine corrects it.
        _model_script(monkeypatch, {
            "reply": "For a logo design, describe the deliverable (one custom logo), formats (PNG and SVG) and revisions (two) clearly.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_product_details",
            "transaction_type": "service",
        })
        out = await _say(client, headers, "I'm paying someone to design a logo. How do I describe the agreement?",
                         ctx=_ctx(tx="service"))
        assert out["visual_guide"]["asset"]["id"] == "ke_service_details"
        assert out["visual_guide"]["asset"]["url"] == EXPECTED_URLS["ke_service_details"]
        assert out["visual_guide"]["transaction_type"] == "service"

    async def test_product_and_service_are_alternative_illustrations_of_one_stage(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)  # exercise deterministic stage navigation directly
        c0 = _ctx(stage="provider_intro", tx="service")
        s1 = await _say(client, headers, "Continue", ctx=c0)
        assert s1["visual_guide"]["stage"] == "transaction_details"
        assert s1["visual_guide"]["asset"]["id"] == "ke_service_details"
        s2 = await _say(client, headers, "Continue", ctx=_ctx(stage=s1["visual_guide"]["stage"], tx="service"))
        # Continue from service Details goes to Payment - NEVER to the product example as a next step.
        assert s2["visual_guide"]["stage"] == "payment_details"
        assert s2["visual_guide"]["asset"]["id"] == "ke_payment_details"
        assert s2["visual_guide"]["transaction_type"] == "service"
        b1 = await _say(client, headers, "Back", ctx=_ctx(stage=s2["visual_guide"]["stage"], tx="service"))
        assert b1["visual_guide"]["stage"] == "transaction_details"
        assert b1["visual_guide"]["asset"]["id"] == "ke_service_details"
        assert b1["visual_guide"]["transaction_type"] == "service"

    async def test_follow_up_does_not_repeat_image_unnecessarily_and_switching_types_works(self, client, monkeypatch):
        headers = await _auth(client)
        def script(prompt, i):
            # Model returns product id for duration follow-up, but omits asset when user asks about fees.
            if "fee" in prompt.lower():
                return {"reply": "Check the provider's published fee page for exact charges.", "action": {"type": "NONE"},
                        "visual_asset_id": None, "transaction_type": None}
            return {"reply": "Duration is configurable - seven days is just the example's choice; allow enough time for delivery and inspection.",
                    "action": {"type": "NONE"}, "visual_asset_id": "ke_product_details", "transaction_type": "product"}

        prompts = _model_script(monkeypatch, script)
        first = await _say(client, headers, "I'm buying an Airtel router. What should I enter?", ctx=_ctx(tx="product"))
        assert first["visual_guide"]["asset"]["id"] == "ke_product_details"
        shown = [first["visual_guide"]["asset"]["id"]]

        # Follow-up about duration: model asks for product image again, dedup removes the repeat.
        follow = await _say(client, headers, "Can I change the duration?", ctx=_ctx(stage="transaction_details", tx="product", shown=shown))
        assert follow["visual_guide"]["asset"] is None
        assert follow["visual_guide"]["stage"] == "transaction_details"
        assert follow["visual_guide"]["controls"], "controls still available when image deduplicated"
        # History continuity: prior question/answer reached the model prompt.
        assert "Can I change the duration?" in prompts[-1]

        # Switching to a service question changes the illustration and stage stays transaction_details.
        switched = await _say(client, headers, "What about if I'm paying someone to design a logo?",
                              ctx=_ctx(stage="transaction_details", tx="product", shown=shown))
        assert switched["visual_guide"]["asset"]["id"] == "ke_service_details"
        assert switched["visual_guide"]["transaction_type"] == "service"
        assert switched["visual_guide"]["stage"] == "transaction_details"
        assert switched["visual_guide"]["stage_index"] == 1

        # User explicitly asks to see the picture again -> image may reappear.
        again = await _say(client, headers, "Show me the product image again",
                           ctx=_ctx(stage="transaction_details", tx="product", shown=["ke_product_details"]))
        # model returned ke_service_details? script default returns product unless fee in prompt
        assert again["visual_guide"]["asset"] is not None

    async def test_payment_question_allows_demo_amounts_and_never_real_numbers_or_fee_fabrication(self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Price Seller Will Receive is KSh 2,500 while Price You'll Pay shows KSh 2,681 (labelled No M-Pesa Fees). These are demonstration figures, not a quote; the difference reflects the provider's service charge, and you must check the provider's own pricing page for the exact fee before paying. Never send M-Pesa directly to the seller's number.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_payment_details",
            "transaction_type": None,
        })
        out = await _say(client, headers, "Why is the buyer paying more than the seller receives?", ctx=_ctx(stage="payment_details"))
        assert out["visual_guide"]["asset"]["id"] == "ke_payment_details"
        assert "2,500" in out["reply"] and "2,681" in out["reply"]
        assert "guarded" not in out

    async def test_demo_amount_allowance_is_scoped_to_payment_stage_not_global(self, client, monkeypatch):
        headers = await _auth(client)
        # Same amounts on transaction_details stage get flagged by fraud guard as unsourced fees.
        _model_script(monkeypatch, lambda p, i: {
            "reply": "Pay KSh 2,681 to Kenya Escrow now.", "action": {"type": "NONE"},
            "visual_asset_id": "ke_product_details", "transaction_type": "product",
        })
        out = await _say(client, headers, "How much is the fee?", ctx=_ctx(stage="transaction_details", tx="product"))
        assert "guarded" in out
        assert out["action"] is None

    async def test_model_cannot_inject_arbitrary_image_url_or_unknown_asset_id(self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Here is an example screen for you.",
            "action": {"type": "NONE"},
            "visual_asset_id": "https://evil.example.com/fake.webp",
            "transaction_type": None,
        })
        out = await _say(client, headers, "What exactly is Kenya Escrow?", ctx=_ctx())
        if out["visual_guide"]["asset"] is not None:
            assert out["visual_guide"]["asset"]["url"] in EXPECTED_URLS.values()
        assert "evil.example.com" not in out["reply"]

    async def test_interactive_controls_keep_stage_and_do_not_auto_complete(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        for msg in ("I can see this screen", "My screen looks different", "I'm stuck"):
            out = await _say(client, headers, msg, ctx=_ctx(stage="transaction_details", tx="product"))
            assert out["visual_guide"]["stage"] == "transaction_details", msg
            assert out["visual_guide"]["asset"]["id"] == "ke_product_details"
            if msg == "My screen looks different":
                assert "updated its website" in out["reply"] or "does not have to look" in out["reply"]
            labels = [c["label"] for c in out["visual_guide"]["controls"]]
            assert "Back" in labels and "Continue" in labels

    async def test_continue_past_last_stage_explains_gap_without_inventing_next_step(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        out = await _say(client, headers, "Continue", ctx=_ctx(stage="payment_details", shown=["ke_payment_details"]))
        assert out["visual_guide"]["stage"] == "payment_details"
        assert out["visual_guide"]["asset"] is None  # no pointlessly repeated image
        assert "not shown in these verified references" in out["reply"]
        assert "kenyaescrow.com" in out["reply"]

    async def test_unsupported_stage_questions_name_information_gap(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        for q in ("What happens when the deadline expires?", "What happens after I press Review & Pay?",
                  "How does Kenya Escrow handle refunds and disputes?"):
            out = await _say(client, headers, q, ctx=_ctx(stage="transaction_details", tx="product"))
            assert "doesn't show" in out["reply"] or "not shown" in out["reply"], out["reply"]
            assert out["action"] is None

    async def test_stage_markers_in_history_keep_context_without_guide_context(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        first = await _say(client, headers, "What exactly is Kenya Escrow?", ctx=_ctx())
        hist = [{"role": "user", "content": "What exactly is Kenya Escrow?"},
                {"role": "assistant", "content": first["reply"]}]
        # Follow-up without naming the provider and without guide_context still stays in visual guide.
        second = await _say(client, headers, "Continue", history=hist)
        assert "visual_guide" in second
        assert second["visual_guide"]["stage"] == "transaction_details"

    async def test_voice_mode_turn_also_returns_visual_reference_and_spoken_style_prompt(self, client, monkeypatch):
        headers = await _auth(client)
        prompts = _model_script(monkeypatch, {
            "reply": "That picture shows Kenya Escrow's payment screen with sample figures only.",
            "action": {"type": "NONE"}, "visual_asset_id": "ke_payment_details", "transaction_type": None,
        })
        r = await client.post("/zeno/assistant/turn", headers=headers, json={
            "message": "Why is the buyer paying more than the seller receives?",
            "mode": "voice", "language": "english", "guide_context": _ctx(stage="payment_details"),
        })
        assert r.status_code == 200, r.text
        out = r.json()
        assert out["visual_guide"]["asset"]["id"] == "ke_payment_details"
        assert "spoken aloud" in prompts[0]

    async def test_other_providers_never_get_kenya_escrow_visuals(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        out = await _say(client, headers, "Walk me through paying with Kelele",
                         ctx=_ctx(provider="kelele"))
        assert "visual_guide" not in out
        assert EXPECTED_URLS["ke_homepage"] not in out["reply"]

    async def test_legacy_plain_walkthrough_command_still_works_without_guide_context(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        out = await _say(client, headers, "walk me through paying with kenya escrow")
        assert "visual_guide" not in out
        assert out["reply"].startswith("Step 1 of 7")

    async def test_suspended_provider_is_not_walked_visually(self, client, monkeypatch):
        headers = await _auth(client)
        monkeypatch.setattr(visual_guides.engine, "_listed_domains", lambda: set())
        _model_script(monkeypatch, {
            "reply": "Generic model answer about an unlisted provider.", "action": {"type": "NONE"},
            "visual_asset_id": None, "transaction_type": None,
        })
        out = await _say(client, headers, "What exactly is Kenya Escrow?", ctx=_ctx())
        assert "visual_guide" not in out
