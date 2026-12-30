"""Zeno walking a buyer or seller through an escrow service, step by step
(zeno_assistant/escrow_walkthrough.py), and the provider list behind it
(now the escrow_directory catalogue; pricing/safe_payment.py presents it).

What must hold:
  * the walkthrough is a conversation the app can drive with taps alone -
    a question, choices, one step at a time - and costs no model call;
  * "next" means the next step only when there is a walkthrough to be
    in; anywhere else it is just a message for the model;
  * a question in the middle reaches the model with the step and the
    facts it may use, and the way back to the steps comes with the reply;
  * the only escrow services it names or links are BROKA's list, and the
    two that are easily confused stay apart - the suspended one is
    recognised and refused, never swapped for the similarly named one;
  * the safety rules the scam depends on breaking are in the steps: open
    the service yourself, pay the service not the seller, sellers trust
    the service and not a screenshot.
"""
import json
import uuid

import pytest
import pytest_asyncio
from httpx import AsyncClient, ASGITransport

from main import app
from api.database import AsyncSessionLocal, User, init_db, reset_engine
from api.domains.pricing import safe_payment
from api.domains.zeno_assistant import escrow_walkthrough as walk
from api.security import create_access_token


@pytest.fixture(autouse=True)
def _force_inprocess_events(monkeypatch):
    from api.core.config import settings
    monkeypatch.setattr(type(settings), "redis_enabled", property(lambda self: False))


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_escrow_walkthrough.db"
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


async def _user() -> User:
    u = User(name="Esther Buyer", phone=f"+2547{uuid.uuid4().hex[:8]}", password_hash="x")
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    return u


def _no_model(monkeypatch):
    from api.domains.ai_broker.service import AIBrokerService

    async def boom(self, messages, cache_key=None, image_base64=None):
        raise AssertionError("the model was called for a walkthrough step")

    monkeypatch.setattr(AIBrokerService, "_call_ai", boom)


def _model(monkeypatch, prompts, reply="Good question.", action=None):
    from api.domains.ai_broker.service import AIBrokerService

    async def fake(self, messages, cache_key=None, image_base64=None):
        prompts.append(messages[0]["content"])
        return json.dumps({"reply": reply, "action": action or {"type": "NONE"}})

    monkeypatch.setattr(AIBrokerService, "_call_ai", fake)


class Chat:
    """The app's side: a transcript, sent with every turn."""

    def __init__(self, client, user):
        self.client, self.user, self.history = client, user, []

    async def say(self, text: str) -> dict:
        r = await self.client.post(
            "/zeno/assistant/turn",
            headers={"Authorization": f"Bearer {create_access_token({'sub': self.user.id})}"},
            json={"message": text, "history": self.history},
        )
        assert r.status_code == 200, r.text
        out = r.json()
        self.history += [{"role": "user", "content": text}, {"role": "assistant", "content": out["reply"]}]
        return out


class TestTheConversation:
    @pytest.mark.asyncio
    async def test_a_buyer_goes_from_the_opener_to_the_last_step_by_tapping(self, client, monkeypatch):
        _no_model(monkeypatch)
        chat = Chat(client, await _user())
        out = await chat.say("Help me pay with escrow")      # the app's opener chip
        assert out["source"] == "rules" and out["action"] is None
        assert "buying or selling" in out["reply"]
        assert out["suggestions"] == ["I'm buying", "I'm selling"]

        out = await chat.say(out["suggestions"][0])
        assert "Which escrow service will you and the seller use?" in out["reply"]
        assert [p["name"] for p in safe_payment.providers()] == out["suggestions"][:-1]
        assert "Escrow Kenya" not in out["suggestions"]      # suspended: never offered
        assert out["suggestions"][:-1] == ["Kenya Escrow", "AminiTrust", "TumaLock"]
        for retired in ("eConfirm", "Lipasafe", "Shikilia", "Kelele"):  # retired from the directory: never offered
            assert retired not in out["suggestions"] and retired.lower() not in out["reply"].lower()

        out = await chat.say("AminiTrust")
        assert out["reply"].startswith("Step 1 of 7 · Buying with AminiTrust")
        seen = [out["reply"]]
        while "Done - what's next?" in out["suggestions"]:
            out = await chat.say("Done - what's next?")
            seen.append(out["reply"])
        assert [r.split("\n")[0] for r in seen] == [f"Step {i} of 7 · Buying with AminiTrust" for i in range(1, 8)]
        assert out["suggestions"] == ["Start over", "See escrow services"]

        # The steps that stop the commonest escrow scams.
        steps = "\n".join(seen)
        assert "Never use an escrow link, paybill or phone number the seller sends you" in steps
        assert "Pay AminiTrust, not the seller" in steps
        assert "if it shows a person's name, stop" in steps
        assert "never pay a personal number someone gives you in chat" in steps
        assert "never share a release code" in steps.lower()

        out = await chat.say("See escrow services")
        assert out["action"] == {"type": "NAVIGATE", "destination": "escrow_services"}

    @pytest.mark.asyncio
    async def test_back_repeat_switch_and_start_over(self, client, monkeypatch):
        _no_model(monkeypatch)
        chat = Chat(client, await _user())
        await chat.say("walk me through paying with kenya escrow")
        out = await chat.say("next")
        assert out["reply"].startswith("Step 2 of 7 · Buying with Kenya Escrow")
        assert out["link"] == {"label": "Open Kenya Escrow", "url": "https://kenyaescrow.com/",
                               "provider_id": "kenyaescrow", "role": "buying",
                               "canonical_domain": "kenyaescrow.com"}
        assert (await chat.say("repeat this step"))["reply"].startswith("Step 2 of 7")
        assert (await chat.say("back"))["reply"].startswith("Step 1 of 7")
        # Switching service keeps their place.
        await chat.say("next")
        switched = await chat.say("TumaLock")
        assert switched["reply"].startswith("Step 2 of 7 · Buying with TumaLock")
        assert switched["link"]["provider_id"] == "tumalock" and switched["link"]["role"] == "buying"
        assert switched["link"]["url"] == "https://www.tumalock.com/"
        assert "buying or selling" in (await chat.say("start over"))["reply"]

    @pytest.mark.asyncio
    async def test_a_seller_is_told_not_to_trust_a_screenshot(self, client, monkeypatch):
        _no_model(monkeypatch)
        chat = Chat(client, await _user())
        out = await chat.say("how do I get paid through escrow")
        assert "Which escrow service will you and the buyer use?" in out["reply"]
        await chat.say("TumaLock")
        replies = [(await chat.say("done"))["reply"] for _ in range(6)]
        text = "\n".join(replies)
        assert "Step 4 of 7 · Selling with TumaLock" in text
        assert "A screenshot or an M-Pesa SMS from the buyer proves nothing" in text
        assert "Don't hand anything over yet" in text

    @pytest.mark.asyncio
    async def test_naming_a_service_starts_its_steps(self, client, monkeypatch):
        _no_model(monkeypatch)
        out = await Chat(client, await _user()).say("How do I use TumaLock?")
        assert out["reply"].startswith("Step 1 of 7 · Buying with TumaLock")


class TestTheModel:
    @pytest.mark.asyncio
    async def test_next_with_no_walkthrough_is_just_a_message(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts, reply="Next what?")
        out = await Chat(client, await _user()).say("next")
        assert out["reply"] == "Next what?" and len(prompts) == 1

    @pytest.mark.asyncio
    async def test_a_question_mid_walkthrough_gets_the_step_and_the_way_back(self, client, monkeypatch):
        prompts = []
        chat = Chat(client, await _user())
        _no_model(monkeypatch)
        await chat.say("walk me through paying with aminitrust")
        await chat.say("next")
        await chat.say("next")
        await chat.say("next")                                # step 4: paying in
        _model(monkeypatch, prompts, reply="Yes - it should say AminiTrust.")
        out = await chat.say("what will the M-Pesa prompt look like?")
        assert out["reply"] == "Yes - it should say AminiTrust."
        assert out["suggestions"] == ["Done - what's next?", "Repeat this step"]
        prompt = prompts[0]
        assert "step 4 of 7" in prompt and "Pay AminiTrust, not the seller" in prompt
        assert "Never invent a paybill" in prompt
        # ...and the tap that follows picks the steps up where they were.
        _no_model(monkeypatch)
        assert (await chat.say("Done - what's next?"))["reply"].startswith("Step 5 of 7")

    @pytest.mark.asyncio
    async def test_the_models_escrow_guide_starts_the_walkthrough(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts, reply="Escrow is the way to do it.",
               action={"type": "GUIDE", "guide": "escrow"})
        out = await Chat(client, await _user()).say("I'm nervous about paying someone in Mombasa")
        assert out["reply"].startswith("Escrow is the way to do it.")
        assert "buying or selling" in out["reply"]
        assert out["suggestions"] == ["I'm buying", "I'm selling"]

    @pytest.mark.asyncio
    async def test_an_escrow_question_offers_the_walkthrough(self, client, monkeypatch):
        prompts = []
        _model(monkeypatch, prompts, reply="Most charge a small percentage.")
        out = await Chat(client, await _user()).say("are escrow fees worth it for a 20k phone?")
        assert out["suggestions"] == ["Walk me through it step by step"]


class TestTheList:
    def test_every_provider_says_how_it_works(self):
        keys = {"id", "name", "url", "note", "tagline", "best_for", "pay", "fees", "limits",
                "start", "release", "payout", "dispute"}
        for p in safe_payment.providers():
            assert keys <= set(p), p["name"]
            assert p["url"].startswith("https://"), p["name"]
            assert all(isinstance(p[k], str) and p[k].strip() for k in keys), p["name"]

    def test_the_suspended_provider_is_in_nobodys_list(self):
        assert "escrowkenya" not in [p["id"] for p in safe_payment.providers()]
        assert "escrowkenya.com" not in " ".join(p["url"] for p in safe_payment.providers())

    @pytest.mark.parametrize("payments_on", [False, True])
    def test_the_escrow_guide_card_names_no_provider(self, payments_on):
        """The card a GUIDE request can still reach named Escrow Kenya - the
        suspended site - and a typed-in list of the rest, after the catalogue
        had taken it off. A name in a card cannot be suspended; the screen it
        opens is the only place a provider is named. The names come from the
        seed, so a provider added later is covered without editing this."""
        from api.core.config import settings
        from api.domains.escrow_directory import seed
        from api.domains.zeno_assistant import guides
        before = settings.in_app_payments_enabled
        # Settings is frozen: the shared object is changed the way conftest's
        # payments_off does it, and put back whatever the assertions do.
        object.__setattr__(settings, "in_app_payments_enabled", payments_on)
        try:
            card = guides._static("escrow")
        finally:
            object.__setattr__(settings, "in_app_payments_enabled", before)
        # Letters and digits only: the seed spells it "eConfirm" and the old
        # card said "E-Confirm", and a hyphen must not hide a name.
        def squash(text: str) -> str:
            return "".join(c for c in text.lower() if c.isalnum())
        said = squash(" ".join([card["title"], card["intro"]] +
                               [f'{s["title"]} {s["detail"]}' for s in card["steps"]]))
        for record in seed.records():
            for name in (record["display_name"], record["identity"]["canonical_domain"]):
                assert squash(name) not in said, (name, payments_on)
        if not payments_on:
            # Payments off is how it runs: the way to a provider is the
            # catalogue's own screen.
            assert "escrow_services" in [s.get("destination") for s in card["steps"]]

    def test_the_two_similar_names_are_two_companies(self):
        # "kenya escrow" is the listed provider; "escrow kenya" is NOT, and is
        # never mistaken for it (and the other way round).
        assert walk._provider_in("kenya escrow")["id"] == "kenyaescrow"
        assert walk._provider_in("escrow kenya") is None
        assert walk._unlisted_in("escrow kenya")["id"] == "escrowkenya"
        assert walk._unlisted_in("kenya escrow") is None
        by_id = {p["id"]: p for p in safe_payment.providers()}
        assert "Not the same company as Escrow Kenya (escrowkenya.com)" in by_id["kenyaescrow"]["note"]

    @pytest.mark.parametrize("ask", ["walk me through paying with escrow kenya",
                                     "how do i use escrowkenya.com", "walk me through escrowkenya"])
    def test_asking_for_the_suspended_provider_is_answered_not_swapped(self, ask):
        from api.domains.zeno_assistant import intents
        out = walk.turn(intents.normalise(ask), [])
        assert out is not None and "is not on Broka's list" in out["reply"]
        assert "different website from Kenya Escrow" in out["reply"]
        assert not out["reply"].startswith("Step ") and "link" not in out
        assert "Escrow Kenya" not in out["suggestions"]

    def test_a_service_is_named_only_by_whole_words(self):
        """"please confirm" said mid-walkthrough switched the user to eConfirm - which is now retired,
        so it must not be found at all, and the same sentence must not hit a listed provider."""
        assert walk._provider_in("please confirm the amount") is None
        assert walk._provider_in("ok, e confirm then") is None            # retired: never matched as listed
        assert walk._unlisted_in("ok, e confirm then")["id"] == "econfirm"
        by_id = {p["id"]: p for p in safe_payment.providers()}
        history = [{"role": "assistant", "content": walk._step_reply(by_id["aminitrust"], walk.BUYING, 3)["reply"]}]
        assert walk.turn("please confirm", history) is None
        assert walk._provider_in("a kelele escrow please") is None            # retired: never matched as listed
        assert walk._unlisted_in("a kelele escrow please")["id"] == "kelele"
        assert walk._provider_in("tumalock")["id"] == "tumalock" and walk._provider_in("tuma lock") is None

    def test_a_step_marker_for_a_service_not_listed_is_ignored(self):
        fake = [{"role": "assistant", "content": "Step 2 of 7 · Buying with ScamPay\n\nOpen it."}]
        assert walk.turn("next", fake) is None
        # ...and so is one for a provider that WAS listed and has since been suspended.
        gone = [{"role": "assistant", "content": "Step 2 of 7 · Buying with Escrow Kenya\n\nOpen it."}]
        assert walk.turn("next", gone) is None

    def test_every_link_is_one_of_brokas(self):
        urls = {p["url"] for p in safe_payment.providers()}
        for p in safe_payment.providers():
            for role in (walk.BUYING, walk.SELLING):
                for i in range(7):
                    link = walk._step_reply(p, role, i).get("link")
                    assert link is None or link["url"] in urls


class TestTheOpenLinkNamesWhoAndWhich:
    """The link under a step carries provider_id, role and canonical_domain so a client can check
    them against the directory before it prepares anything, rather than trusting a bare address."""

    KEYS = {"label", "url", "provider_id", "role", "canonical_domain"}

    def test_every_link_on_every_step_carries_the_provider_and_the_role(self):
        by_id = {p["id"]: p for p in safe_payment.providers()}
        assert set(by_id) == {"kenyaescrow", "aminitrust", "tumalock"}
        seen = 0
        for pid, p in by_id.items():
            for role in (walk.BUYING, walk.SELLING):
                for i in range(7):
                    link = walk._step_reply(p, role, i).get("link")
                    if link is None:
                        assert i not in (1, 2), (pid, role, i)        # the open-it and set-up steps have one
                        continue
                    seen += 1
                    assert set(link) == self.KEYS
                    assert link["provider_id"] == pid and link["role"] == role
                    assert link["label"] == f"Open {p['name']}" and link["url"] == p["url"]
                    assert link["canonical_domain"] == p["canonical_domain"]
        assert seen == 3 * 2 * 2

    def test_the_links_address_and_domain_agree_for_every_provider(self):
        from api.domains.escrow_directory.links import is_official_url
        for p in safe_payment.providers():
            link = walk._step_reply(p, walk.BUYING, 1)["link"]
            assert is_official_url(link["url"], link["canonical_domain"]), p["id"]

    def test_a_seller_walkthrough_says_selling(self):
        by_id = {p["id"]: p for p in safe_payment.providers()}
        link = walk._step_reply(by_id["aminitrust"], walk.SELLING, 1)["link"]
        assert (link["provider_id"], link["role"]) == ("aminitrust", "selling")

    def test_the_off_script_answer_keeps_the_role_the_person_was_in(self):
        by_id = {p["id"]: p for p in safe_payment.providers()}
        for role, word in ((walk.BUYING, "Buying"), (walk.SELLING, "Selling")):
            history = [{"role": "assistant",
                        "content": walk._step_reply(by_id["tumalock"], role, 2)["reply"]}]
            assert history[0]["content"].startswith(f"Step 3 of 7 · {word} with TumaLock")
            link = walk.off_script(history)["link"]
            assert set(link) == self.KEYS
            assert (link["provider_id"], link["role"], link["url"]) == ("tumalock", role, "https://www.tumalock.com/")

    @pytest.mark.asyncio
    async def test_it_reaches_the_web_guide_endpoint_unchanged_and_without_an_account(self, client):
        r = await client.post("/zeno/escrow-guide/turn", json={"message": "walk me through paying with aminitrust",
                                                                 "history": []})
        assert r.status_code == 200, r.text
        assert r.json()["reply"].startswith("Step 1 of 7 · Buying with AminiTrust")
        assert "link" not in r.json()                  # the first step only agrees the deal: no link yet
        step2 = await client.post("/zeno/escrow-guide/turn", json={
            "message": "next", "history": [{"role": "assistant", "content": r.json()["reply"]}]})
        link = step2.json()["link"]
        assert set(link) == self.KEYS and link["provider_id"] == "aminitrust" and link["role"] == "buying"
        assert link["url"] == "https://aminitrust.com/" and link["canonical_domain"] == "aminitrust.com"

    def test_the_walkthrough_still_costs_no_model_call_and_adds_no_state(self):
        """Stateless by design: a link is built from the catalogue and the transcript, nothing more."""
        import inspect
        source = inspect.getsource(walk)
        assert "_call_ai" not in source and "AIBrokerService" not in source
        by_id = {p["id"]: p for p in safe_payment.providers()}
        first = walk._step_reply(by_id["tumalock"], walk.BUYING, 1)
        assert walk._step_reply(by_id["tumalock"], walk.BUYING, 1) == first


class TestRetiredProvidersAreNeverRecommended:
    RETIRED = {"eConfirm": "econfirm", "Lipasafe": "lipasafe", "Shikilia": "shikilia", "Kelele": "kelele"}

    def test_zeno_does_not_offer_or_start_a_walkthrough_for_a_retired_provider(self):
        from api.domains.zeno_assistant import intents
        for name in self.RETIRED:
            for ask in (f"walk me through paying with {name}", f"how do i use {name}", name):
                out = walk.turn(intents.normalise(ask), [])
                if out is None:
                    continue                                      # not a walkthrough request at all
                assert "is not on Broka's list" in out["reply"], (ask, out["reply"])
                assert not out["reply"].startswith("Step ") and "link" not in out, ask
                assert not any(n in out["suggestions"] for n in self.RETIRED), ask

    def test_the_provider_choices_are_exactly_the_three(self):
        names = [p["name"] for p in safe_payment.providers()]
        assert names == ["Kenya Escrow", "AminiTrust", "TumaLock"]
        for out in (walk.start(walk.BUYING), walk.start(walk.SELLING), walk._help_choose(walk.BUYING)):
            text = json.dumps(out)
            for retired in self.RETIRED:
                assert retired not in text, retired

    def test_a_step_marker_for_a_retired_provider_in_an_old_transcript_is_ignored(self):
        for retired in self.RETIRED:
            old = [{"role": "assistant", "content": f"Step 2 of 7 · Buying with {retired}\\n\\nOpen it."}]
            assert walk.turn("next", old) is None

    def test_the_model_is_told_to_refuse_them_by_name(self):
        from api.domains.escrow_directory import catalogue
        from api.domains.zeno_assistant import fraud_guidance as fg
        policy = fg.fraud_policy(catalogue.current_records())
        for name, pid in self.RETIRED.items():
            assert f"{name} ({pid}.co.ke) is NOT on Broka's list" in policy, name
            assert f"https://{pid}.co.ke" not in policy, name         # never given as an address
        assert "Escrow Kenya (escrowkenya.com) is NOT on Broka's list" in policy

    def test_no_provider_url_in_zenos_payment_policy_is_a_retired_one(self, payments_off):
        policy = safe_payment.ai_payment_policy().lower()
        for pid in self.RETIRED.values():
            assert pid not in policy, pid
        for url in ("https://kenyaescrow.com/", "https://aminitrust.com/",
                    "https://www.tumalock.com/"):
            assert url in policy, url

    @pytest.mark.asyncio
    async def test_the_list_is_served_with_its_rules(self, client):
        body = (await client.get("/pricing/safe-payment")).json()
        assert [p["id"] for p in body["providers"]] == [p["id"] for p in safe_payment.providers()]
        assert any("fake escrow sites" in r for r in body["escrow_rules"])
        assert len(body["how_escrow_works"]) == 4 and body["zeno_help"]
        assert body["disclaimer"].startswith("Broka does not operate these escrow services")

    def test_zeno_recommends_only_the_list(self, payments_off):
        policy = safe_payment.ai_payment_policy()
        for p in safe_payment.providers():
            assert p["name"] in policy and p["url"] in policy
        assert "escrowkenya" not in policy.lower()
        assert "Never recommend any other escrow service" in policy
        assert "walk me through escrow" in policy
