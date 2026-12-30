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


# The visual guide walks through a deal: since the deal gate, a turn in the
# standalone screen needs one in hand (deal=None is the no-deal case the gate
# tests exercise explicitly).
_DEFAULT_DEAL = {"item_description": "Airtel 4G router", "role": "buyer"}


def _ctx(stage=None, tx=None, shown=None, deal=_DEFAULT_DEAL, provider="kenya_escrow"):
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
            "reply": "For your Airtel 4G router, name it clearly in Item / Service Name and mention Wi-Fi and the power adapter in Description so it matches what you and the seller agreed.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_product_details",
            "transaction_type": "product",
        })
        out = await _say(client, headers, "I'm buying an Airtel router. What should I enter?", ctx=_ctx(deal=deal))
        assert out["visual_guide"]["asset"]["id"] == "ke_product_details"
        assert out["visual_guide"]["transaction_type"] == "product"
        assert out["visual_guide"]["stage"] == "transaction_details"
        prompt = prompts[0]
        for fact in ("Airtel 4G router with power adapter", "4,800" if "4,800" in prompt else "4800", "buyer"):
            assert fact in prompt, fact
        # Privacy alignment with web: counterparty identifiers and deal/listing
        # reference ids never reach the model prompt.
        for private in ("Arnold", "d-42", "seller-1"):
            assert private not in prompt, private
        assert out["visual_guide"]["deal_context_summary"]["counterparty_name"] is None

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
            "reply": "Price Seller Will Receive is KSh 2,500 while Price You'll Pay shows KSh 2,681 (labelled No M-Pesa Fees). These are demonstration figures, not a live quote; the arithmetic difference is KSh 181, but the screenshot does not show what makes up that difference. Check the provider's own pricing page before paying.",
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

    async def test_stage_markers_in_history_keep_context_when_context_has_no_stage(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        first = await _say(client, headers, "What exactly is Kenya Escrow?", ctx=_ctx())
        hist = [{"role": "user", "content": "What exactly is Kenya Escrow?"},
                {"role": "assistant", "content": first["reply"]}]
        # Follow-up without naming the provider and without a stage in guide_context
        # still stays in the visual guide: the marker in history carries the stage.
        second = await _say(client, headers, "Continue", history=hist, ctx=_ctx())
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
        out = await _say(client, headers, "Walk me through paying with AminiTrust",
                         ctx=_ctx(provider="aminitrust"))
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


@pytest.mark.asyncio
class TestUnsupportedProcedureEnforcement:
    """Review fix 1: a successful model response can NEVER override an
    information-gap topic for Kenya Escrow. Model outputs below deliberately
    invent plausible-sounding provider steps without banned URLs/phones (so the
    ordinary fraud guard alone would not necessarily stop all of them)."""

    CASES = [
        ("How do I know payment was confirmed?", "payment was confirmed",
         "Kenya Escrow always shows a green badge called Funds Locked Plus within four seconds and issues a receipt code KE-99X."),
        ("What happens when the deadline expires?", "grace period",
         "When a Kenya Escrow deadline expires there is a 48-hour grace period and then automatic release of 80 percent."),
        ("How do refunds and disputes work on Kenya Escrow?", "Dispute Resolution",
         "Open Settings, tap Dispute Resolution on Kenya Escrow, upload three photos and an arbitrator decides in 24 hours."),
        ("Will the seller be notified?", "blue bell icon",
         "Kenya Escrow notifies every seller by SMS and WhatsApp in ten seconds and lights a blue bell icon."),
        ("How do I confirm delivery?", "orange Verify Delivery",
         "On Kenya Escrow tap the orange Verify Delivery button on the order page after entering a six digit release code."),
        ("When are funds released?", "purple Release button",
         "Funds are released on Kenya Escrow when the seller taps the purple Release button on the seller dashboard."),
        ("How can I track my transaction?", "Track It dashboard",
         "Open the Track It dashboard on Kenya Escrow and search your KE-ORDER reference to see live GPS courier dots."),
        ("What happens after Review & Pay?", "countdown timer",
         "After Review & Pay Kenya Escrow deducts KSh 250 and redirects to a confirmation page with a countdown timer."),
    ]

    @pytest.mark.parametrize("question,must_absent,model_reply", CASES)
    async def test_adversarial_model_procedure_never_reaches_user(
            self, client, monkeypatch, question, must_absent, model_reply):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": model_reply,
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_payment_details",
            "transaction_type": None,
        })
        out = await _say(client, headers, question, ctx=_ctx(stage="transaction_details", tx="product"))
        assert must_absent not in out["reply"], out["reply"]
        assert model_reply not in out["reply"]
        assert "doesn't show" in out["reply"]
        assert "General escrow concept only" in out["reply"]
        assert "not a Kenya Escrow-specific procedure or promise" in out["reply"]
        assert "kenyaescrow.com" in out["reply"]
        assert out["source"] == "rules"
        assert out.get("information_gap_enforced") is True
        assert out["action"] is None
        assert out["visual_guide"]["asset"] is None
        # Unsupported procedure question does not drag the deal to another stage/type.
        assert out["visual_guide"]["stage"] == "transaction_details"
        assert out["visual_guide"]["transaction_type"] == "product"

    async def test_continue_past_payment_with_adversarial_model_is_enforced(self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Next you tap Instant Payout Pro on Kenya Escrow and money lands immediately.",
            "action": {"type": "NONE"}, "visual_asset_id": "ke_homepage", "transaction_type": None,
        })
        out = await _say(client, headers, "Continue", ctx=_ctx(stage="payment_details", shown=["ke_payment_details"]))
        assert "Instant Payout Pro" not in out["reply"]
        assert "not shown in these verified references" in out["reply"]
        assert out["information_gap_enforced"] is True
        assert out["visual_guide"]["asset"] is None


@pytest.mark.asyncio
class TestClassificationProtection:
    """Review fix 2: established deal classification survives generic mentions
    of provider services/fees and uninvited model asset picks."""

    async def test_classify_tx_unit_cues(self):
        from api.domains.zeno_assistant.visual_guides import engine as e
        assert e.classify_tx("What services does Kenya Escrow offer?") is None
        assert e.classify_tx("What are the service fees?") is None
        assert e.classify_tx("Does customer service answer fee questions?") is None
        assert e.classify_tx("What is the difference between a product and a service?") is None
        assert e.classify_tx("Switch to service") == "service"
        assert e.classify_tx("Show me the product example") == "product"
        assert e.classify_tx("Change the transaction type") is None
        assert e.classify_tx("I'm buying an Airtel router") == "product"
        assert e.classify_tx("Logo design with two revisions") == "service"

    @pytest.mark.parametrize("question", [
        "What services does Kenya Escrow offer?",
        "What are Kenya Escrow's service fees?",
        "How much does their service charge?",
        "Can customer service explain fees?",
        "What is the difference between a product and a service?",
    ])
    async def test_product_user_asking_about_provider_services_or_fees_stays_product(
            self, client, monkeypatch, question):
        headers = await _auth(client)
        # Model actively tries to pull the product user onto the service illustration.
        _model_script(monkeypatch, {
            "reply": "Kenya Escrow offers escrow services; check its pricing page for fee details.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_service_details",
            "transaction_type": "service",
        })
        out = await _say(
            client, headers, question,
            ctx=_ctx(stage="transaction_details", tx="product", shown=["ke_product_details"]),
        )
        assert out["visual_guide"]["transaction_type"] == "product", out
        asset = out["visual_guide"]["asset"]
        assert asset is None or asset["id"] == "ke_product_details"
        assert out["visual_guide"]["stage"] == "transaction_details"

    async def test_generic_services_question_without_established_type_not_flipped_by_model(
            self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Kenya Escrow advertises escrow services on its homepage.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_service_details",
            "transaction_type": "service",
        })
        out = await _say(client, headers, "What services does Kenya Escrow offer?", ctx=_ctx())
        assert out["visual_guide"]["transaction_type"] != "service"
        assert out["visual_guide"]["asset"] is None or out["visual_guide"]["asset"]["id"] != "ke_service_details"

    async def test_explicit_switch_and_meaningful_item_clue_still_switch(self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Here is that Details illustration explained.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_product_details",  # model resists; explicit user cue wins
            "transaction_type": "product",
        })
        explicit = await _say(client, headers, "Switch to service",
                              ctx=_ctx(stage="transaction_details", tx="product", shown=["ke_product_details"]))
        assert explicit["visual_guide"]["transaction_type"] == "service"
        assert explicit["visual_guide"]["asset"]["id"] == "ke_service_details"
        assert explicit["visual_guide"]["stage"] == "transaction_details"
        assert explicit["visual_guide"]["stage_index"] == 1

    @pytest.mark.parametrize("ambiguous", [
        "Change the transaction type",
        "Switch type",
        "I can't decide whether my phone is like logo design — what type is my item?",
    ])
    async def test_genuinely_ambiguous_type_requests_clarify_without_switching(
            self, client, monkeypatch, ambiguous):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Pick Service (Freelancing, ebooks...) right now.",
            "action": {"type": "NONE"},
            "visual_asset_id": "ke_service_details",
            "transaction_type": "service",
        })
        out = await _say(client, headers, ambiguous,
                         ctx=_ctx(stage="transaction_details", tx="product", shown=["ke_product_details"]))
        assert "Pick Service (Freelancing" not in out["reply"]
        assert "did you mean a **Product**" in out["reply"]
        assert out["visual_guide"]["transaction_type"] == "product"
        assert out["visual_guide"]["asset"] is None
        assert out["visual_guide"]["stage"] == "transaction_details"
        # Controls remain available so the user can navigate or tap through.
        assert out["visual_guide"]["controls"]


@pytest.mark.asyncio
class TestPaymentFeeExplanations:
    """Review fix 3: KSh 181 is arithmetic only; no invented fee structure."""

    async def test_arithmetic_difference_without_structure_is_allowed(self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "Price Seller Will Receive is KSh 2,500 and Price You'll Pay is KSh 2,681. The arithmetic difference is KSh 181, but this screen alone does not show what makes up that difference — check Kenya Escrow's current pricing page.",
            "action": {"type": "NONE"}, "visual_asset_id": "ke_payment_details", "transaction_type": None,
        })
        out = await _say(client, headers, "Why is the buyer paying more than the seller receives?",
                         ctx=_ctx(stage="payment_details"))
        assert "2,500" in out["reply"] and "2,681" in out["reply"] and "181" in out["reply"]
        assert "guarded" not in out
        assert "fee_explanation_enforced" not in out

    @pytest.mark.parametrize("bad_reply,forbidden", [
        ("The KSh 181 difference is Kenya Escrow's 5.4% commission plus a KSh 46 fixed charge.", ["5.4%", "KSh 46"]),
        ("The difference of KSh 181 is Kenya Escrow's service charge structure on this checkout.", ["service charge structure"]),
        ("Kenya Escrow's fee structure for this band applies a 5.4% rate plus fixed charges.", ["5.4%"]),
        ("Kenya Escrow's fee is 5.4% plus KSh 46, which is why you pay more.", ["5.4%", "KSh 46"]),
    ])
    async def test_unsupported_fee_structure_replaced_by_safe_payment_explanation(
            self, client, monkeypatch, bad_reply, forbidden):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": bad_reply, "action": {"type": "NONE"},
            "visual_asset_id": "ke_payment_details", "transaction_type": None,
        })
        out = await _say(client, headers, "What is the fee difference made up of?",
                         ctx=_ctx(stage="payment_details"))
        for f in forbidden:
            assert f not in out["reply"], out["reply"]
        assert "does not show what makes up that difference" in out["reply"]
        assert "2,500" in out["reply"] and "2,681" in out["reply"] and "181" in out["reply"]
        assert "fee_explanation_enforced" in out or "guarded" in out

    async def test_guard_reply_fee_band_passes_general_but_blocked_in_payment_reference(self):
        from api.domains.escrow_directory import catalogue
        records = [r for r in catalogue.current_records() if r["id"] == "kenyaescrow"]
        assert records, "Kenya Escrow seed record expected in catalogue"
        claim = "Kenya Escrow's band is 5.4% plus KSh 46."
        # Normal guard sees 5.4 and 46 as published catalogue figures...
        general_text, general_problems = fraud_guidance.guard_reply(claim, records)
        assert general_problems == [], (general_text, general_problems)
        # ...but payment_reference refuses attributing a fee structure to the screenshot.
        ref_text, ref_problems = fraud_guidance.guard_reply(claim, records, payment_reference=True)
        assert ref_problems and "unsupported_fee_explanation" in ref_problems
        assert ref_text == fraud_guidance.GUARD_FALLBACK

    async def test_demo_amounts_still_blocked_outside_payment_reference(self, client, monkeypatch):
        headers = await _auth(client)
        _model_script(monkeypatch, {
            "reply": "On Kenya Escrow pay KSh 2,500 plus KSh 2,681 and the fee difference is KSh 181.",
            "action": {"type": "NONE"}, "visual_asset_id": "ke_homepage", "transaction_type": None,
        })
        out = await _say(client, headers, "Tell me the price figures", ctx=_ctx(stage="provider_intro"))
        assert "guarded" in out
        assert "2,681" not in out["reply"]


@pytest.mark.asyncio
class TestGuideContextPrivacyBackend:
    """Review fix 6: backend whitelist matches web and strips embedded contacts."""

    async def test_clean_guide_context_drops_identifiers_and_contact_details(self):
        cleaned = visual_guides.clean_guide_context({
            "provider_id": "kenyaescrow", "stage": "transaction_details", "transaction_type": "product",
            "deal": {
                "item_description": "Airtel 4G router - call 0712 345 678 or email amina@example.com",
                "counterparty_name": "Arnold Otieno",
                "counterparty": "Arnold Otieno",
                "counterparty_id": "user-77",
                "counterparty_phone": "+254712345678",
                "counterparty_email": "arnold@example.com",
                "deal_id": "deal-secret-9",
                "listing_id": "listing-55",
                "order_id": "order-11",
                "role": "buyer",
                "currency": "KES",
                "agreed_amount": 4800,
            },
        })
        deal = cleaned["deal"]
        assert deal["item"] == "Airtel 4G router - call or email"
        assert deal["role"] == "buyer" and deal["currency"] == "KES" and deal["amount"] == 4800.0
        blob = json.dumps(cleaned)
        for private in ("Arnold", "0712", "712345678", "amina@", "arnold@", "deal-secret-9", "listing-55", "order-11", "user-77"):
            assert private not in blob

    async def test_prompt_never_receives_counterparty_or_embedded_contacts(self, client, monkeypatch):
        headers = await _auth(client)
        prompts = _model_script(monkeypatch, {
            "reply": "Use a clear item name and list the included adapter in Description.",
            "action": {"type": "NONE"}, "visual_asset_id": "ke_product_details", "transaction_type": "product",
        })
        deal = {
            "item_description": "Airtel 4G router, contact brian@example.com or 0722334455",
            "counterparty_name": "Brian Secret",
            "counterparty_id": "counter-99",
            "deal_id": "deal-xyz-99",
            "role": "buyer", "currency": "KES", "agreed_amount": 4800,
        }
        out = await _say(client, headers, "How should I fill the details?", ctx=_ctx(deal=deal))
        assert "Airtel 4G router" in prompts[0]
        for private in ("Brian Secret", "brian@example.com", "0722334455", "counter-99", "deal-xyz-99"):
            assert private not in prompts[0]
            assert private not in out["reply"]


class TestGuestPublicVisualGuideIntegration:
    """Web guests (POST /zeno/escrow-guide/turn) reach the existing visual
    engine without an account and without spending a model call, and never
    receive Kenya Escrow illustrations when another provider is chosen."""

    @pytest.fixture(autouse=True)
    def _guest_limiter_off(self, monkeypatch):
        from api.core.config import settings
        monkeypatch.setattr(type(settings), "redis_enabled", property(lambda self: False))

    async def _post(self, client, message, *, ctx=None, history=None):
        body = {"message": message, "history": history or []}
        if ctx is not None:
            body["guide_context"] = ctx
        r = await client.post("/zeno/escrow-guide/turn", json=body)
        assert r.status_code == 200, r.text
        return r.json()

    @pytest.mark.asyncio
    async def test_guest_kenya_escrow_returns_visual_guide_and_r2_url_without_model(self, client, monkeypatch):
        async def never_called(self, *args, **kwargs):
            raise AssertionError("public guest visual guide must never call an AI model")

        monkeypatch.setattr(AIBrokerService, "_call_ai", never_called)
        out = await self._post(client, "Guide me through Kenya Escrow", ctx=_ctx(provider="kenyaescrow"))
        vg = out.get("visual_guide")
        assert vg is not None
        assert vg["provider_id"] == "kenya_escrow"
        assert vg["stage"] == "provider_intro"
        assert vg["asset"]["url"] == EXPECTED_URLS["ke_homepage"]
        assert vg["controls"] and out["action"] is None

    @pytest.mark.asyncio
    async def test_guest_product_and_service_transactions_use_matching_illustrations(self, client):
        prod = await self._post(
            client, "I'm buying an Airtel router. What should I enter?",
            ctx=_ctx(deal={"item_description": "Airtel router", "role": "buyer", "agreed_amount": 4800}),
        )
        assert prod["visual_guide"]["stage"] == "transaction_details"
        assert prod["visual_guide"]["transaction_type"] == "product"
        assert prod["visual_guide"]["asset"]["url"] == EXPECTED_URLS["ke_product_details"]

        svc = await self._post(
            client, "I'm paying someone to design a logo for my shop",
            ctx=_ctx(provider="kenya_escrow", deal={"item_description": "Logo design", "role": "buyer"}),
        )
        assert svc["visual_guide"]["stage"] == "transaction_details"
        assert svc["visual_guide"]["transaction_type"] == "service"
        assert svc["visual_guide"]["asset"]["url"] == EXPECTED_URLS["ke_service_details"]

    @pytest.mark.asyncio
    async def test_guest_follow_up_after_image_preserves_guide_state_and_dedups(self, client):
        first = await self._post(client, "Guide me through Kenya Escrow", ctx=_ctx())
        vg1 = first["visual_guide"]
        assert vg1["asset"]["id"] == "ke_homepage"
        ctx2 = _ctx(stage=vg1["stage"], tx=vg1["transaction_type"], shown=["ke_homepage"])
        follow = await self._post(
            client, "What exactly is Kenya Escrow?", ctx=ctx2,
            history=[{"role": "user", "content": "Guide me through Kenya Escrow"},
                     {"role": "assistant", "content": first["reply"]}],
        )
        vg2 = follow.get("visual_guide")
        assert vg2 is not None
        assert vg2["provider_id"] == "kenya_escrow"
        assert vg2["stage"] == "provider_intro"
        assert vg2["asset"] is None  # same image not repeated on plain follow-up

    @pytest.mark.asyncio
    async def test_guest_without_provider_is_not_silently_shown_kenya_escrow_images(self, client):
        out = await self._post(client, "Help me pay with escrow")
        assert "visual_guide" not in out
        assert "ke_homepage" not in json.dumps(out)
        assert "01-homepage-example.webp" not in json.dumps(out)

    @pytest.mark.asyncio
    async def test_guest_other_provider_never_gets_kenya_escrow_illustrations_even_mid_session(self, client):
        # Start in Kenya Escrow's visual guide, then switch to AminiTrust.
        ke = await self._post(client, "Guide me through Kenya Escrow", ctx=_ctx())
        assert ke["visual_guide"]["provider_id"] == "kenya_escrow"
        switch = await self._post(
            client, "Walk me through paying with AminiTrust",
            ctx={"provider_id": "aminitrust", "visual_guide": False, "active": False},
            history=[{"role": "assistant", "content": ke["reply"]}],
        )
        assert "visual_guide" not in switch
        assert switch["reply"].startswith("Step 1 of 7 · Buying with AminiTrust")
        assert "media.broka.co.ke/img/escrow_guides" not in json.dumps(switch)

        direct = await self._post(client, "Walk me through paying with TumaLock")
        assert "visual_guide" not in direct
        assert "TumaLock" in direct["reply"]
        assert "media.broka.co.ke/img/escrow_guides" not in json.dumps(direct)


@pytest.mark.asyncio
class TestEnteringAndRestartingTheVisualGuide:
    """How a user gets into (and restarts) the visual guide after the legacy
    walkthrough has already asked which provider they use."""

    async def test_bare_provider_choice_after_the_provider_question_opens_the_visual_guide(
            self, client, monkeypatch):
        from api.domains.zeno_assistant import escrow_walkthrough, intents
        headers = await _auth(client)
        _no_model(monkeypatch)
        first = escrow_walkthrough.turn(intents.normalise("Help me pay with escrow"), [])
        history = [{"role": "assistant", "content": first["reply"]}]
        out = await _say(client, headers, "Kenya Escrow", history=history)
        vg = out.get("visual_guide")
        assert vg is not None
        assert vg["stage"] == "provider_intro"
        assert vg["asset"]["id"] == "ke_homepage"
        assert out["reply"].startswith("Kenya Escrow guide · Introduction")

    async def test_take_me_through_kenya_escrow_again_restarts_the_visual_guide(
            self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        history = [
            {"role": "assistant", "content": "Step 2 of 7 · Buying with Kenya Escrow\n\nOpen Kenya Escrow yourself."},
        ]
        out = await _say(client, headers, "Take me through Kenya escrow again", history=history, ctx=_ctx())
        vg = out.get("visual_guide")
        assert vg is not None
        assert vg["stage"] == "provider_intro"
        assert vg["asset"]["id"] == "ke_homepage"

    async def test_repeat_this_step_shows_the_same_reference_again_on_request(
            self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        ctx = _ctx(stage="transaction_details", tx="product", shown=["ke_product_details"])
        out = await _say(client, headers, "Repeat this step", ctx=ctx)
        vg = out["visual_guide"]
        assert vg["stage"] == "transaction_details"
        assert vg["asset"]["id"] == "ke_product_details"

    async def test_start_over_returns_to_the_introduction(self, client, monkeypatch):
        headers = await _auth(client)
        _no_model(monkeypatch)
        ctx = _ctx(stage="payment_details", shown=["ke_homepage", "ke_product_details", "ke_payment_details"])
        out = await _say(client, headers, "Start over", ctx=ctx)
        vg = out["visual_guide"]
        assert vg["stage"] == "provider_intro"
        assert vg["asset"]["id"] == "ke_homepage"
