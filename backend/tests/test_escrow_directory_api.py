"""The provider directory over HTTP: GET /escrow-providers..., the admin
endpoints under /admin/escrow-providers, and what they do to Zeno and to the
older GET /pricing/safe-payment.

The rules themselves (fee maths, freshness, link safety, ranking) are tested
as plain functions in test_escrow_fees.py and test_escrow_directory.py; this
file checks the wiring: who may call what, what a public response contains,
that an administrator's suspension reaches every reader, and that nothing
here can move money.

Setup follows test_feedback_admin_triage.py: a module-scoped SQLite file and
users inserted directly (an admin is a row with is_admin=True).
"""
import json
import uuid

import pytest
import pytest_asyncio
from httpx import AsyncClient, ASGITransport

from main import app
from api.database import AsyncSessionLocal, AuditLog, User, init_db, reset_engine
from api.domains.escrow_directory import catalogue
from api.security import create_access_token
from sqlalchemy import select


@pytest.fixture(autouse=True)
def _fresh_catalogue():
    catalogue.reset()
    yield
    catalogue.reset()


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_escrow_directory_api.db"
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


async def _user(admin: bool = False) -> User:
    tag = uuid.uuid4().hex
    u = User(name="Admin" if admin else "Buyer", phone=f"+2547{tag[:8]}", email=f"{tag[:10]}@example.test",
             password_hash="x", is_admin=admin)
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    return u


async def _auth(user) -> dict:
    from tests.admin_support import make_admin_session_headers
    return await make_admin_session_headers(user)


class _Result:
    """Response-like wrapper for a status change completed via two-person approval."""

    def __init__(self, status_code: int, body):
        self.status_code = status_code
        self._body = body
        self.text = json.dumps(body)

    def json(self):
        return self._body


async def _status_change(client, headers: dict, provider_id: str, payload: dict):
    """POST a status change; if staged (202), approve it as a second administrator.

    Returns a 200-shaped result for completed changes or the original refusal.
    """
    r = await client.post(
        f"/admin/escrow-providers/{provider_id}/status", headers=headers, json=payload,
    )
    if r.status_code != 202:
        return _Result(r.status_code, r.json())
    approver = await _user(admin=True)
    ap = await client.post(
        f"/admin/governance/approvals/{r.json()['approval']['id']}/approve",
        headers=await _auth(approver), json={"reason": "Approved by second administrator"},
    )
    assert ap.status_code == 200, ap.text
    return _Result(200, ap.json()["result"])


# ── Public reads ─────────────────────────────────────────────────────────

class TestPublicCatalogue:
    @pytest.mark.asyncio
    async def test_it_needs_no_sign_in_and_lists_the_four_providers_with_their_official_sites(self, client):
        r = await client.get("/escrow-providers")
        assert r.status_code == 200
        body = r.json()
        got = {p["id"]: p["website_url"] for p in body["providers"]}
        assert got == {"kenyaescrow": "https://kenyaescrow.com/", "kelele": "https://kelele.co.ke/escrow.html",
                       "aminitrust": "https://aminitrust.com/", "tumalock": "https://www.tumalock.com/"}
        assert [p["id"] for p in body["providers"]] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]
        assert r.headers["cache-control"] == "public, max-age=60"

    @pytest.mark.asyncio
    async def test_the_suspended_provider_is_not_listed_but_its_notice_is_given(self, client):
        body = (await client.get("/escrow-providers")).json()
        assert "escrowkenya" not in [p["id"] for p in body["providers"]]
        assert [n["id"] for n in body["notices"]] == ["escrowkenya"]
        assert "different website from Kenya Escrow" in body["notices"][0]["public_notice"]

    @pytest.mark.asyncio
    async def test_every_response_carries_the_required_notice_verbatim(self, client):
        from tests.test_escrow_directory import TestDisclosures
        for path in ("/escrow-providers", "/escrow-providers/compare?amount=5000", "/escrow-providers/kenyaescrow"):
            body = (await client.get(path)).json()
            assert body["disclosures"]["main"] == TestDisclosures.OWNER_TEXT, path

    @pytest.mark.asyncio
    async def test_every_provider_says_how_current_it_is_and_nothing_starts_out_verified(self, client):
        providers = (await client.get("/escrow-providers")).json()["providers"]
        # Without this an empty list would pass the loop below having checked nothing.
        assert [p["id"] for p in providers] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]
        for p in providers:
            assert p["status"] == "under_review" and p["recommendable"] is False
            assert p["freshness"]["pricing"]["state"] == "unverified"
            assert "not yet verified" in p["freshness"]["pricing"]["label"].lower()
            assert p["review_label"].startswith("Under review")

    @pytest.mark.asyncio
    async def test_no_internal_note_or_reviewer_is_ever_served(self, client):
        for path in ("/escrow-providers", "/escrow-providers/kelele", "/escrow-providers/compare?amount=5000",
                     "/escrow-providers/escrowkenya", "/pricing/safe-payment"):
            text = (await client.get(path)).text
            for secret in ("internal_notes", "reviewed_by", "Research input only", "Continuity check",
                           "SUSPENDED per", "transcription slip"):
                assert secret not in text, (path, secret)

    @pytest.mark.asyncio
    async def test_one_provider_in_full_and_a_missing_one_is_404(self, client):
        r = await client.get("/escrow-providers/kenyaescrow")
        assert r.status_code == 200 and r.json()["provider"]["canonical_domain"] == "kenyaescrow.com"
        assert (await client.get("/escrow-providers/nonesuch")).status_code == 404

    @pytest.mark.asyncio
    async def test_a_suspended_provider_returns_only_its_notice(self, client):
        r = await client.get("/escrow-providers/escrowkenya")
        assert r.status_code == 200 and "provider" not in r.json()
        assert r.json()["notice"]["status"] == "suspended"
        assert "escrowkenya.com" in r.json()["notice"]["public_notice"]


class TestCompareOverHttp:
    @pytest.mark.asyncio
    async def test_the_calculator_gives_the_published_figures_and_withholds_what_it_cannot_know(self, client):
        out = (await client.get("/escrow-providers/compare?amount=5000")).json()
        by = {p["id"]: p["estimate"] for p in out["results"]}
        assert (by["kenyaescrow"]["commission"], by["kenyaescrow"]["fixed_charges"],
                by["kenyaescrow"]["total_buyer_payment"]) == (270, 46, 5316)
        # AminiTrust's 2.5% is published; whether M-Pesa's charges are extra is not, so no total.
        assert by["aminitrust"]["commission"] == 125 and by["aminitrust"]["total_buyer_payment"] is None
        assert by["aminitrust"]["status"] == "partial"
        # Kelele and TumaLock publish fees in words the calculator cannot apply: nothing is invented.
        assert by["kelele"]["status"] == "unavailable" and by["tumalock"]["status"] == "unavailable"
        assert by["kelele"]["total_buyer_payment"] is None and by["tumalock"]["total_buyer_payment"] is None
        assert out["ranking"]["claim_allowed"] is False
        assert set(by) == {"kenyaescrow", "kelele", "aminitrust", "tumalock"}

    @pytest.mark.asyncio
    async def test_bad_input_is_a_clean_422_not_a_500(self, client):
        for query in ("amount=0", "amount=-5", "amount=abc", "amount=99999999999", "amount=5000&payout=cash",
                      "sort=cheapest", "kyc=maybe", "category=weapons", "payment_method=cheque"):
            assert (await client.get(f"/escrow-providers/compare?{query}")).status_code == 422, query

    @pytest.mark.asyncio
    async def test_filters_exclude_with_a_reason(self, client):
        out = (await client.get("/escrow-providers/compare?no_account=true")).json()
        assert [r["id"] for r in out["results"]] == ["kenyaescrow"]
        assert {e["id"] for e in out["excluded"]} == {"kelele", "aminitrust", "tumalock"}

    @pytest.mark.asyncio
    async def test_an_amount_outside_a_providers_limits_excludes_it(self, client):
        out = (await client.get("/escrow-providers/compare?amount=300000")).json()
        assert "kenyaescrow" not in [r["id"] for r in out["results"]]
        assert any(e["id"] == "kenyaescrow" and "240,000" in e["reason"] for e in out["excluded"])


# ── Gates and money ──────────────────────────────────────────────────────

class TestNothingHereMovesMoney:
    def test_in_app_payments_stay_off_by_default(self):
        import os
        from api.core.config import Settings
        saved = os.environ.pop("IN_APP_PAYMENTS_ENABLED", None)
        try:
            assert Settings().in_app_payments_enabled is False
        finally:
            if saved is not None:
                os.environ["IN_APP_PAYMENTS_ENABLED"] = saved

    @pytest.mark.asyncio
    async def test_the_old_endpoint_still_refuses_payments_and_the_new_ones_offer_none(self, client, payments_off):
        r = await client.get("/pricing/safe-payment")
        assert r.json()["in_app_payments"] is False
        # From the OpenAPI schema, not app.routes: scanning route objects does not see
        # router-included routes reliably in this FastAPI version (tests/test_route_ordering.py).
        paths = {path for path in app.openapi()["paths"] if "escrow-providers" in path}
        assert paths  # the directory is mounted
        for path in paths:
            for word in ("pay", "payout", "release", "refund", "withdraw", "fund", "hold", "transfer"):
                assert word not in path.replace("escrow-providers", "").lower(), path

    @pytest.mark.asyncio
    async def test_no_directory_route_accepts_a_money_amount_or_credential(self, client):
        """No public or admin directory route takes a PIN, OTP, password, card, account or M-Pesa
        value. Read from the OpenAPI schema, and required to find routes: an earlier version
        looped over app.routes, found none, and passed without checking anything."""
        bad = ("pin", "otp", "password", "card", "account_number", "mpesa", "iban")
        schema = app.openapi()
        paths = {path: ops for path, ops in schema["paths"].items() if "escrow-providers" in path}
        assert len(paths) >= 5, sorted(paths)

        def properties(spec: dict) -> set[str]:
            """Property names of a schema, following one level of $ref."""
            if "$ref" in spec:
                spec = schema["components"]["schemas"][spec["$ref"].rsplit("/", 1)[-1]]
            return {name.lower() for name in spec.get("properties", {})}

        checked = 0
        for path, ops in paths.items():
            for method, op in ops.items():
                if method not in ("get", "post", "put", "patch", "delete"):
                    continue  # a path-level key such as "parameters", not an operation
                names = {param["name"].lower() for param in op.get("parameters", [])}
                body = op.get("requestBody", {}).get("content", {}).get("application/json", {}).get("schema")
                if body:
                    names |= properties(body)
                checked += 1
                assert not any(b in n for n in names for b in bad), (method, path, sorted(names))
        assert checked >= 5, checked

    @pytest.mark.asyncio
    async def test_the_directory_and_zeno_guide_routes_are_exactly_the_documented_set(self, client):
        """Transaction preparation added a field, not a route. A new route here - a payment, a payout, a
        deposit, a prompt to a phone - fails this and has to be argued for."""
        methods = {"get", "post", "put", "patch", "delete"}
        ops = {(m.upper(), path) for path, item in app.openapi()["paths"].items()
               if "escrow-providers" in path or "escrow-guide" in path for m in item if m in methods}
        assert ops == {
            ("GET", "/escrow-providers"), ("GET", "/escrow-providers/compare"),
            ("GET", "/escrow-providers/{provider_id}"),
            ("GET", "/admin/escrow-providers"), ("POST", "/admin/escrow-providers"),
            ("GET", "/admin/escrow-providers/{provider_id}"), ("PATCH", "/admin/escrow-providers/{provider_id}"),
            ("POST", "/admin/escrow-providers/{provider_id}/review"),
            ("POST", "/admin/escrow-providers/{provider_id}/status"),
            ("POST", "/zeno/escrow-guide/turn"),
        }

    def test_the_directory_and_the_walkthrough_import_no_payment_code_and_make_no_outbound_call(self):
        """BROKA holds no deal money and calls no provider: nothing in these modules may reach the payment
        integrations (E-Confirm, ZetuPay, Daraja/M-Pesa) or the network. The counterparty details the app
        collects never reach this code at all, so there is also nothing here to log them."""
        import re
        from pathlib import Path
        root = Path(__file__).resolve().parents[1] / "api"
        files = sorted((root / "domains" / "escrow_directory").glob("*.py")) + [
            root / "domains" / "zeno_assistant" / "escrow_walkthrough.py"]
        assert len(files) >= 13
        forbidden = re.compile(
            r"^\s*(?:from|import)\s+(?:api\.routers\.mpesa|api\.core\.zetupay|api\.domains\.payments|"
            r"api\.domains\.escrow\b|api\.core\.mpesa|httpx|requests|aiohttp|urllib\.request|socket)",
            re.M)
        for path in files:
            assert not forbidden.search(path.read_text()), path.name
        # And none defines or calls anything that moves money. "mpesa_stk_push" appears as the NAME of
        # a way a provider takes payment (a catalogue value), so this looks for calls and definitions.
        moves_money = re.compile(r"\b(?:def|await|import)\s+\w*(?:stk_?push|initiate_payment|send_payout|"
                                 r"refund_buyer|release_funds|b2c|charge_card)\w*", re.I)
        for path in files:
            code = re.sub(r'"""(?:.|\n)*?"""|#.*', "", path.read_text())
            assert not moves_money.search(code), path.name

    def test_nothing_about_the_providers_or_the_setup_turns_in_app_payments_on(self):
        import os
        from api.core.config import Settings
        saved = {k: os.environ.pop(k, None) for k in ("IN_APP_PAYMENTS_ENABLED", "ZETUPAY_ENABLED")}
        try:
            fresh = Settings()
            assert fresh.in_app_payments_enabled is False
            assert fresh.zetupay_enabled is False
        finally:
            for k, v in saved.items():
                if v is not None:
                    os.environ[k] = v

    @pytest.mark.asyncio
    async def test_the_legacy_payload_serves_the_catalogue_not_a_baked_in_list(self, client):
        body = (await client.get("/pricing/safe-payment")).json()
        assert [p["id"] for p in body["providers"]] == ["kenyaescrow", "kelele", "aminitrust", "tumalock"]
        assert all(p["verified"] is False for p in body["providers"])
        assert body["disclaimer"].startswith("Broka does not operate these escrow services")


# ── Admin ────────────────────────────────────────────────────────────────

class TestAdminAccess:
    @pytest.mark.asyncio
    async def test_a_signed_out_or_ordinary_user_cannot_read_or_change_anything(self, client):
        user = await _user()
        for method, path, body in (("get", "/admin/escrow-providers", None),
                                   ("get", "/admin/escrow-providers/kenyaescrow", None),
                                   ("patch", "/admin/escrow-providers/kenyaescrow", {"patch": {"tagline": "x"}, "reason": "because"}),
                                   ("post", "/admin/escrow-providers/kenyaescrow/status", {"status": "suspended", "reason": "because"}),
                                   ("post", "/admin/escrow-providers/kenyaescrow/review",
                                    {"area": "pricing", "outcome": "verified", "reason": "because"})):
            anon = await getattr(client, method)(path, **({"json": body} if body else {}))
            assert anon.status_code in (401, 403), (path, anon.status_code)
            ordinary = await getattr(client, method)(path, headers=await _auth(user), **({"json": body} if body else {}))
            assert ordinary.status_code == 403, (path, ordinary.status_code)

    @pytest.mark.asyncio
    async def test_an_admin_sees_internal_notes_the_public_never_does(self, client):
        admin = await _user(admin=True)
        r = await client.get("/admin/escrow-providers/kelele", headers=await _auth(admin))
        assert r.status_code == 200
        assert "Research input only" in json.dumps(r.json()["record"]["trust"])
        assert r.json()["can_be_approved"] is False and r.json()["approval_blockers"]


class TestAdminWorkflow:
    @pytest.mark.asyncio
    async def test_a_fee_change_needs_its_source_and_is_audited_and_resets_the_review(self, client):
        admin = await _user(admin=True)
        h = await _auth(admin)
        patch = {"pricing": {"additional_fees_may_apply": False}}
        no_source = await client.patch("/admin/escrow-providers/kenyaescrow", headers=h,
                                       json={"patch": patch, "reason": "confirmed no other fees"})
        assert no_source.status_code == 422 and "source_url" in json.dumps(no_source.json())
        wrong_site = await client.patch("/admin/escrow-providers/kenyaescrow", headers=h, json={
            "patch": patch, "reason": "confirmed no other fees", "source_url": "https://evil.example/p",
            "source_note": "It says there are no other fees."})
        assert wrong_site.status_code == 422
        ok = await client.patch("/admin/escrow-providers/kenyaescrow", headers=h, json={
            "patch": patch, "reason": "confirmed no other fees", "source_url": "https://kenyaescrow.com/pricing",
            "source_note": "Its pricing page says there are no other fees."})
        assert ok.status_code == 200, ok.text
        assert ok.json()["record"]["pricing"]["additional_fees_may_apply"] is False
        async with AsyncSessionLocal() as db:
            rows = (await db.execute(select(AuditLog).where(
                AuditLog.action == "escrow_provider_edited", AuditLog.resource_id == "kenyaescrow"))).scalars().all()
        assert rows and rows[-1].actor_id == admin.id

    @pytest.mark.asyncio
    async def test_an_edit_cannot_verify_itself(self, client):
        admin = await _user(admin=True)
        r = await client.patch("/admin/escrow-providers/kelele", headers=await _auth(admin), json={
            "patch": {"status": "approved", "trust": {"pricing_review": "verified"}}, "reason": "trying to skip review"})
        assert r.status_code == 422
        text = json.dumps(r.json())
        assert "status" in text and "trust.pricing_review" in text

    @pytest.mark.asyncio
    async def test_a_refusal_reads_as_a_message_not_a_bare_list(self, client):
        admin = await _user(admin=True)
        r = await client.patch("/admin/escrow-providers/kelele", headers=await _auth(admin), json={
            "patch": {"status": "approved"}, "reason": "trying to skip review"})
        detail = r.json()["detail"]
        assert detail["code"] == "ESCROW_PROVIDER_REFUSED" and "status: cannot be set by an edit" in detail["message"]

    @pytest.mark.asyncio
    async def test_a_lookalike_domain_cannot_be_set(self, client):
        admin = await _user(admin=True)
        for pid, fake in (("tumalock", "https://tumalock-pay.com/"), ("aminitrust", "https://aminitrust.com.evil.example/"),
                          ("kelele", "https://kelele.co.ke@evil.example/")):
            r = await client.patch(f"/admin/escrow-providers/{pid}", headers=await _auth(admin), json={
                "patch": {"identity": {"website_url": fake}}, "reason": "a mistaken change"})
            assert r.status_code == 422, pid
        urls = {p["id"]: p["website_url"] for p in (await client.get("/escrow-providers")).json()["providers"]}
        assert urls["tumalock"] == "https://www.tumalock.com/" and urls["aminitrust"] == "https://aminitrust.com/"
        assert urls["kelele"] == "https://kelele.co.ke/escrow.html"

    @pytest.mark.asyncio
    async def test_a_provider_cannot_be_approved_without_every_check(self, client):
        admin = await _user(admin=True)
        r = await client.post("/admin/escrow-providers/kelele/status", headers=await _auth(admin),
                              json={"status": "approved", "reason": "launch day, looks fine to me"})
        assert r.status_code == 422 and "cannot be approved yet" in json.dumps(r.json())

    @pytest.mark.asyncio
    async def test_suspending_removes_it_from_every_list_at_once_and_is_audited(self, client):
        admin = await _user(admin=True)
        r = await _status_change(client, await _auth(admin), "tumalock", {
            "status": "suspended", "reason": "complaints being investigated",
            "public_notice": "TumaLock is not on Broka's list for now."})
        assert r.status_code == 200 and r.json()["record"]["status"] == "suspended"
        catalogue.reset()
        body = (await client.get("/escrow-providers")).json()
        assert "tumalock" not in [p["id"] for p in body["providers"]]
        assert "tumalock" in [n["id"] for n in body["notices"]]
        legacy = (await client.get("/pricing/safe-payment")).json()
        assert "tumalock" not in [p["id"] for p in legacy["providers"]]
        compare = (await client.get("/escrow-providers/compare?amount=5000&sort=lowest_fee")).json()
        assert "tumalock" not in [p["id"] for p in compare["results"]]
        assert "tumalock" not in [p["id"] for p in compare["ranking"]["ranked"]]
        async with AsyncSessionLocal() as db:
            audited = (await db.execute(select(AuditLog).where(
                AuditLog.action == "escrow_provider_suspended", AuditLog.resource_id == "tumalock"))).scalars().all()
        assert audited
        # ...and it cannot jump straight back to approved.
        back = await _status_change(client, await _auth(admin), "tumalock",
                                    {"status": "approved", "reason": "reinstating it quickly"})
        assert back.status_code == 409

    @pytest.mark.asyncio
    async def test_a_stale_edit_loses_to_a_newer_one(self, client):
        admin = await _user(admin=True)
        h = await _auth(admin)
        # Two admins load the same version, then both save: the second loses.
        loaded = (await client.get("/admin/escrow-providers/aminitrust", headers=h)).json()["version"]
        mine = await client.patch("/admin/escrow-providers/aminitrust", headers=h, json={
            "patch": {"tagline": "Mine"}, "reason": "my edit lands first", "expected_version": loaded})
        assert mine.status_code == 200
        assert mine.json()["version"] == loaded + 1
        theirs = await client.patch("/admin/escrow-providers/aminitrust", headers=h, json={
            "patch": {"tagline": "Theirs"}, "reason": "their edit, from a stale page", "expected_version": loaded})
        assert theirs.status_code == 409 and "changed since you loaded it" in json.dumps(theirs.json())
        # Nothing of the losing edit was kept.
        assert (await client.get("/escrow-providers/aminitrust")).json()["provider"]["tagline"] == "Mine"

    @pytest.mark.asyncio
    async def test_outdated_pricing_shows_the_warning_publicly(self, client, monkeypatch):
        """Pricing verified long ago is shown as outdated, not as current."""
        from api.domains.escrow_directory import router as dir_router
        from datetime import date
        admin = await _user(admin=True)
        h = await _auth(admin)
        r = await client.post("/admin/escrow-providers/kenyaescrow/review", headers=h, json={
            "area": "pricing", "outcome": "verified", "reason": "checked against its pricing page",
            "verified_on": "2026-01-02", "source_url": "https://kenyaescrow.com/pricing",
            "source_note": "All eleven bands match the page."})
        assert r.status_code == 200, r.text
        monkeypatch.setattr(dir_router, "_today", lambda: date(2026, 11, 16))
        catalogue.reset()
        p = (await client.get("/escrow-providers/kenyaescrow")).json()["provider"]
        assert p["freshness"]["pricing"]["state"] == "expired"
        assert p["freshness"]["pricing"]["label"].startswith("Outdated")
        assert any("Fees may have changed" in w for w in p["freshness"]["warnings"])
        monkeypatch.setattr(dir_router, "_today", lambda: date(2026, 1, 20))
        assert (await client.get("/escrow-providers/kenyaescrow")).json()["provider"][
            "freshness"]["pricing"]["state"] == "current"

    @pytest.mark.asyncio
    async def test_a_new_provider_starts_as_a_draft_and_is_not_listed(self, client):
        from api.domains.escrow_directory import schema
        admin = await _user(admin=True)
        record = schema.blank_record("econfirm2", "eConfirm Two", "econfirm.co.ke")
        record["status"], record["trust"]["pricing_review"] = "approved", "verified"
        r = await client.post("/admin/escrow-providers",
                              headers={**await _auth(admin), "X-Idempotency-Key": "create-econfirm2"},
                              json={"record": record, "reason": "adding a second econfirm record"})
        assert r.status_code == 201, r.text
        assert r.json()["record"]["status"] == "draft" and r.json()["record"]["trust"]["pricing_review"] == "not_started"
        catalogue.reset()
        assert "econfirm2" not in [p["id"] for p in (await client.get("/escrow-providers")).json()["providers"]]
        evil = schema.blank_record("evilco", "Evil", "evil.example")
        assert (await client.post("/admin/escrow-providers",
                                  headers={**await _auth(admin), "X-Idempotency-Key": "create-evilco"},
                                  json={"record": evil, "reason": "a phishing domain add"})).status_code == 422


def _old_style_row(record: dict, *, version: int = 1):
    """A row exactly as an administrator could have saved it BEFORE transaction_setup existed:
    the whole record, with no such section."""
    from api.models.escrow_provider import EscrowProviderRow
    old = json.loads(json.dumps(record))
    old.pop("transaction_setup", None)
    return EscrowProviderRow(id=old["id"], status=old["status"], canonical_domain=old["identity"]["canonical_domain"],
                             record=old, version=version, updated_by="admin-before")


async def _drop_row(provider_id: str):
    from api.models.escrow_provider import EscrowProviderRevision, EscrowProviderRow
    from sqlalchemy import delete
    async with AsyncSessionLocal() as db:
        await db.execute(delete(EscrowProviderRow).where(EscrowProviderRow.id == provider_id))
        await db.execute(delete(EscrowProviderRevision).where(EscrowProviderRevision.provider_id == provider_id))
        await db.commit()
    catalogue.reset()


RETIRED_IDS = ("econfirm", "lipasafe", "shikilia")


async def _wipe_directory():
    """Every stored provider row and revision gone, so a test starts from the seed alone. The module
    shares one database and the admin tests above leave rows behind (a suspended provider, an edit)."""
    from api.models.escrow_provider import EscrowProviderRevision, EscrowProviderRow
    from sqlalchemy import delete
    async with AsyncSessionLocal() as db:
        await db.execute(delete(EscrowProviderRow))
        await db.execute(delete(EscrowProviderRevision))
        await db.commit()
    catalogue.reset()


@pytest_asyncio.fixture
async def clean_directory():
    await _wipe_directory()
    yield
    await _wipe_directory()


@pytest.mark.usefixtures("clean_directory")
class TestRetiringProviders:
    """The retirement of eConfirm, Lipasafe and Shikilia, end to end.

    The seed now says `rejected`, but catalogue.merge lets a stored row win over the seed, so a
    provider an administrator ever saved stays LISTED until the rejection is recorded through the
    admin workflow. These tests reproduce that, then do what the runbook (ESCROW_PROVIDERS.md) says."""

    @pytest.mark.asyncio
    async def test_a_fresh_database_lists_none_of_the_three_anywhere(self, client):
        for path in ("/escrow-providers", "/escrow-providers/compare?amount=5000&sort=lowest_fee",
                     "/pricing/safe-payment"):
            text = (await client.get(path)).text.lower()
            for needle in ("econfirm", "e-confirm", "lipasafe", "shikilia"):
                assert needle not in text, (path, needle)
        for pid in RETIRED_IDS:
            assert (await client.get(f"/escrow-providers/{pid}")).status_code == 404, pid

    @pytest.mark.asyncio
    async def test_a_stored_under_review_row_keeps_a_retired_provider_listed_until_it_is_rejected(
            self, client, monkeypatch):
        from api.domains.escrow_directory import seed
        from api.domains.pricing import safe_payment
        from api.domains.zeno_assistant import escrow_walkthrough as walk
        stored = next(r for r in seed.records() if r["id"] == "econfirm")
        stored["status"] = "under_review"                         # what the database had before this change
        async with AsyncSessionLocal() as db:
            db.add(_old_style_row(stored))
            await db.commit()
        catalogue.reset()
        try:
            # THE TRAP: the seed says rejected, the stored row wins, and it is on every list.
            assert "econfirm" in [p["id"] for p in (await client.get("/escrow-providers")).json()["providers"]]
            assert "econfirm" in [p["id"] for p in (await client.get("/pricing/safe-payment")).json()["providers"]]
            # ...though the row has no transaction_setup it is served, as not documented.
            shown = (await client.get("/escrow-providers/econfirm")).json()["provider"]
            assert shown["transaction_setup"]["counterparty_fields"] == {
                "full_name": "unknown", "phone": "unknown", "email": "unknown"}

            # THE CURE: the existing admin workflow.
            admin = await _user(admin=True)
            before = (await client.get("/admin/escrow-providers/econfirm", headers=await _auth(admin))).json()
            assert before["record"]["status"] == "under_review" and before["version"] == 1
            r = await _status_change(client, await _auth(admin), "econfirm", {
                "status": "rejected", "reason": "retired from the directory by the product owner",
                "expected_version": before["version"]})
            assert r.status_code == 200, r.text
            assert r.json()["record"]["status"] == "rejected" and r.json()["version"] == 2
            catalogue.reset()

            # Gone from every public list, at once...
            assert "econfirm" not in (await client.get("/escrow-providers")).text.lower()
            assert (await client.get("/escrow-providers/econfirm")).status_code == 404
            compare = (await client.get("/escrow-providers/compare?amount=5000&sort=lowest_fee")).json()
            assert "econfirm" not in json.dumps(compare).lower()
            assert "econfirm" not in (await client.get("/pricing/safe-payment")).text.lower()
            # ...and from Zeno's choices, which read the snapshot the requests above refreshed.
            assert "econfirm" not in [p["id"] for p in safe_payment.providers()]
            assert "eConfirm" not in [p["name"] for p in walk._listed()]
            assert walk._provider_in("walk me through econfirm") is None

            # ...but the record, its id and its history are all still there for an administrator.
            after = (await client.get("/admin/escrow-providers/econfirm", headers=await _auth(admin))).json()
            assert after["record"]["id"] == "econfirm" and after["record"]["status"] == "rejected"
            assert after["record"]["identity"]["canonical_domain"] == "econfirm.co.ke"
            assert [rv["kind"] for rv in after["revisions"]] == ["rejected"]
            assert after["revisions"][0]["actor_id"] == admin.id
            async with AsyncSessionLocal() as db:
                audited = (await db.execute(select(AuditLog).where(
                    AuditLog.action == "escrow_provider_rejected", AuditLog.resource_id == "econfirm"))).scalars().all()
            assert audited and audited[-1].actor_id == admin.id
        finally:
            await _drop_row("econfirm")

    @pytest.mark.asyncio
    async def test_a_retired_provider_stored_as_approved_cannot_be_rejected_in_one_step(self, client):
        from api.domains.escrow_directory import seed
        from tests.test_escrow_directory import verified
        approved = verified(next(r for r in seed.records() if r["id"] == "lipasafe"))
        approved["identity"].update(terms_url="https://lipasafe.co.ke/terms", privacy_url="https://lipasafe.co.ke/privacy")
        async with AsyncSessionLocal() as db:
            db.add(_old_style_row(approved))
            await db.commit()
        catalogue.reset()
        try:
            assert "lipasafe" in [p["id"] for p in (await client.get("/escrow-providers")).json()["providers"]]
            admin = await _user(admin=True)
            direct = await _status_change(client, await _auth(admin), "lipasafe", {
                "status": "rejected", "reason": "retired from the directory by the product owner"})
            assert direct.status_code == 409 and "cannot move from approved to rejected" in json.dumps(direct.json())
            for target in ("under_review", "rejected"):
                step = await _status_change(client, await _auth(admin), "lipasafe", {
                    "status": target, "reason": "retired from the directory by the product owner"})
                assert step.status_code == 200, (target, step.text)
            catalogue.reset()
            assert "lipasafe" not in (await client.get("/escrow-providers")).text.lower()
        finally:
            await _drop_row("lipasafe")

    @pytest.mark.asyncio
    async def test_a_provider_the_seed_already_rejects_cannot_be_rejected_again(self, client):
        """A seeded provider with no stored row is already rejected, so asking again is refused
        plainly (409, "already rejected") and not crashed on. It is only a provider an
        administrator saved earlier that needs the rejection recorded."""
        admin = await _user(admin=True)
        r = await _status_change(client, await _auth(admin), "shikilia", {
            "status": "rejected", "reason": "retired: recording the decision in the history"})
        # The seed already says rejected, so there is nothing to move to: it is refused plainly, not crashed on.
        assert r.status_code == 409 and "already rejected" in json.dumps(r.json())
        assert (await client.get("/admin/escrow-providers/shikilia", headers=await _auth(admin))).json()[
            "record"]["status"] == "rejected"

    @pytest.mark.asyncio
    async def test_a_retired_provider_cannot_be_brought_back_to_a_listing_in_one_click(self, client):
        admin = await _user(admin=True)
        for target in ("approved",):
            r = await _status_change(client, await _auth(admin), "shikilia", {
                "status": target, "reason": "trying to put it straight back"})
            assert r.status_code == 409, target
        assert "shikilia" not in (await client.get("/escrow-providers")).text.lower()

    @pytest.mark.asyncio
    async def test_escrow_kenya_stays_suspended_after_all_of_this(self, client):
        body = (await client.get("/escrow-providers")).json()
        assert "escrowkenya" not in [p["id"] for p in body["providers"]]
        assert [n["id"] for n in body["notices"]] == ["escrowkenya"]
        admin = await _user(admin=True)
        back = await _status_change(client, await _auth(admin), "escrowkenya", {
            "status": "approved", "reason": "trying to reactivate the suspended site"})
        assert back.status_code == 409           # never straight to approved; and nothing here asks to reinstate it

    @pytest.mark.asyncio
    async def test_a_scam_report_filed_against_a_retired_providers_id_is_still_accepted_and_kept(self, client):
        """Reports keep the provider_id they were filed against. It is a string, not a reference, so
        retiring a provider cannot orphan or refuse a report about it - the reason its id is kept."""
        from api.models.scam_report import ScamReportDetail
        reporter = await _user()
        r = await client.post("/scam-reports", headers=await _auth(reporter), json={
            "reason_code": "fake_escrow_link", "description": "I was sent a link that said it was econfirm.co.ke",
            "reported_account_ref": "0712 345 678", "provider_id": "econfirm", "payment_sent": False})
        assert r.status_code == 201, r.text
        async with AsyncSessionLocal() as db:
            row = (await db.execute(select(ScamReportDetail).where(
                ScamReportDetail.reporter_id == reporter.id))).scalar_one()
        assert row.provider_id == "econfirm"


@pytest.mark.usefixtures("clean_directory")
class TestSetupRequirementsOverHttp:
    @pytest.mark.asyncio
    async def test_every_response_that_shows_a_provider_carries_the_same_setup(self, client):
        directory = {p["id"]: p["transaction_setup"] for p in (await client.get("/escrow-providers")).json()["providers"]}
        legacy = {p["id"]: p["transaction_setup"] for p in (await client.get("/pricing/safe-payment")).json()["providers"]}
        compare = {p["id"]: p["transaction_setup"] for p in
                   (await client.get("/escrow-providers/compare?amount=5000")).json()["results"]}
        assert set(directory) == {"kenyaescrow", "kelele", "aminitrust", "tumalock"}
        assert directory == legacy == compare
        for pid in directory:
            one = (await client.get(f"/escrow-providers/{pid}")).json()["provider"]["transaction_setup"]
            assert one == directory[pid], pid

    @pytest.mark.asyncio
    async def test_the_shape_is_the_documented_one_and_nothing_is_called_verified(self, client):
        for p in (await client.get("/escrow-providers")).json()["providers"]:
            setup = p["transaction_setup"]
            assert set(setup) == {"counterparty_fields", "account_registration", "notes", "verified_by_broka"}
            assert set(setup["counterparty_fields"]) == {"full_name", "phone", "email"}
            assert set(setup["account_registration"]) == {"buyer", "seller"}
            assert all(v in ("required", "optional", "not_required", "unknown")
                       for v in setup["counterparty_fields"].values())
            assert setup["verified_by_broka"] is False, p["id"]

    @pytest.mark.asyncio
    async def test_an_admin_edit_of_the_setup_is_validated_and_voids_the_terms_review(self, client):
        admin = await _user(admin=True)
        h = await _auth(admin)
        bad = await client.patch("/admin/escrow-providers/kelele", headers=h, json={
            "patch": {"transaction_setup": {"counterparty_fields": {"phone": "maybe"}}},
            "reason": "trying an invalid value"})
        assert bad.status_code == 422 and "counterparty_fields.phone" in json.dumps(bad.json())
        unknown = await client.patch("/admin/escrow-providers/kelele", headers=h, json={
            "patch": {"transaction_setup": {"card_number": "required"}}, "reason": "trying an unknown field"})
        assert unknown.status_code == 422
        try:
            ok = await client.patch("/admin/escrow-providers/kelele", headers=h, json={
                "patch": {"transaction_setup": {"account_registration": {"buyer": True}}},
                "reason": "the buyer account was confirmed on its site"})
            assert ok.status_code == 200, ok.text
            assert ok.json()["record"]["transaction_setup"]["account_registration"]["buyer"] is True
            assert "terms review" in ok.json()["cleared"]
            catalogue.reset()
            shown = (await client.get("/escrow-providers/kelele")).json()["provider"]["transaction_setup"]
            assert shown["account_registration"] == {"buyer": True, "seller": False}
            assert shown["verified_by_broka"] is False
            assert "pricing review" not in ok.json()["cleared"]        # not a fee change: no source needed
        finally:
            await _drop_row("kelele")

    @pytest.mark.asyncio
    async def test_an_old_stored_row_without_the_section_is_served_and_can_then_be_edited(self, client):
        """The reason with_defaults exists: a row saved before this change must not vanish from the list."""
        from api.domains.escrow_directory import seed
        from tests.test_escrow_directory import verified
        stored = verified(next(r for r in seed.records() if r["id"] == "kenyaescrow"))
        stored["status"] = "under_review"
        stored["trust"]["internal_notes"] = "a reviewer's earlier note"
        async with AsyncSessionLocal() as db:
            db.add(_old_style_row(stored))
            await db.commit()
        catalogue.reset()
        try:
            providers = {p["id"]: p for p in (await client.get("/escrow-providers")).json()["providers"]}
            assert set(providers) == {"kenyaescrow", "kelele", "aminitrust", "tumalock"}
            # The reviewer's pricing check is kept...
            assert providers["kenyaescrow"]["freshness"]["pricing"]["state"] == "current" or \
                providers["kenyaescrow"]["trust"]["pricing_review"] == "verified"
            # ...and what the review never covered is shown as not documented, not as the seed's values.
            assert providers["kenyaescrow"]["transaction_setup"]["counterparty_fields"] == {
                "full_name": "unknown", "phone": "unknown", "email": "unknown"}
            admin = await _user(admin=True)
            fix = await client.patch("/admin/escrow-providers/kenyaescrow", headers=await _auth(admin), json={
                "patch": {"transaction_setup": {"counterparty_fields": {"phone": "required"}}},
                "reason": "recording what its create form asks for"})
            assert fix.status_code == 200, fix.text
            assert fix.json()["record"]["transaction_setup"]["counterparty_fields"]["phone"] == "required"
            assert fix.json()["record"]["trust"]["terms_review"] == "pending"
        finally:
            await _drop_row("kenyaescrow")


@pytest.mark.usefixtures("clean_directory")
class TestTheDeploymentAllowlist:
    """ESCROW_PROVIDER_DOMAINS replaces the code default wherever it is set. A deployment still
    carrying the old five-domain value has not been updated, and the new providers show it."""

    OLD = ("econfirm.co.ke", "kenyaescrow.com", "lipasafe.co.ke", "shikilia.co.ke", "escrowkenya.com")

    @pytest.mark.asyncio
    async def test_with_the_old_value_an_edit_to_a_new_provider_is_refused_naming_the_setting(self, client):
        from api.core.config import settings
        before = settings.escrow_provider_domains
        object.__setattr__(settings, "escrow_provider_domains", self.OLD)
        try:
            admin = await _user(admin=True)
            r = await client.patch("/admin/escrow-providers/tumalock", headers=await _auth(admin), json={
                "patch": {"tagline": "A harmless wording change"}, "reason": "checking the allowlist"})
            assert r.status_code == 422
            assert "ESCROW_PROVIDER_DOMAINS" in json.dumps(r.json())
            listing = await client.get("/admin/escrow-providers", headers=await _auth(admin))
            assert "tumalock.com" not in listing.json()["allowed_domains"]       # how an operator sees it
        finally:
            object.__setattr__(settings, "escrow_provider_domains", before)
        ok = await client.patch("/admin/escrow-providers/tumalock", headers=await _auth(await _user(admin=True)), json={
            "patch": {"tagline": "Escrow with phone-verified accounts and SMS alerts"}, "reason": "checking again"})
        assert ok.status_code == 200, ok.text
        await _drop_row("tumalock")

    @pytest.mark.asyncio
    async def test_the_admin_listing_shows_the_live_allowlist_so_an_operator_can_verify_a_deploy(self, client):
        from api.domains.escrow_directory import seed
        admin = await _user(admin=True)
        body = (await client.get("/admin/escrow-providers", headers=await _auth(admin))).json()
        assert tuple(body["allowed_domains"]) == tuple(seed.DEFAULT_PROVIDER_DOMAINS)
        by = {i["id"]: i for i in body["items"]}
        assert {k for k, v in by.items() if v["status"] == "rejected"} == set(RETIRED_IDS)
        assert by["escrowkenya"]["status"] == "suspended"

    @pytest.mark.asyncio
    async def test_a_lookalike_of_a_new_domain_is_still_refused_even_though_the_real_one_is_allowed(self, client):
        admin = await _user(admin=True)
        for pid, fake in (("aminitrust", "https://aminitrust.co/"), ("tumalock", "https://tumalock.co.ke/"),
                          ("kelele", "https://kelele.com/")):
            r = await client.patch(f"/admin/escrow-providers/{pid}", headers=await _auth(admin), json={
                "patch": {"identity": {"canonical_domain": fake.split("/")[2], "website_url": fake}},
                "reason": "trying a look-alike domain"})
            assert r.status_code == 422, pid
            assert "approved provider domains" in json.dumps(r.json()), pid


class TestFeatureGates:
    @pytest.mark.asyncio
    async def test_zeno_does_not_open_the_comparison_screen_while_the_gate_is_off(self, payments_hidden):
        from api.domains.zeno_assistant import intents
        assert "escrow_services" not in intents.destinations()
        assert intents.clean_action({"type": "NAVIGATE", "destination": "escrow_services"}) == {"type": "NONE"}

    def test_zeno_can_open_it_when_the_gate_is_on(self):
        from api.domains.zeno_assistant import intents
        assert intents.clean_action({"type": "NAVIGATE", "destination": "escrow_services"}) == {
            "type": "NAVIGATE", "destination": "escrow_services"}

    @pytest.mark.asyncio
    async def test_the_scam_guidance_works_whatever_the_gate_says(self, client, payments_hidden, monkeypatch):
        """The gate controls pushing escrow at people, not warning them off a scam."""
        from api.domains.zeno_assistant import service
        assert service.is_free_turn("the seller asked for my OTP", []) is True
