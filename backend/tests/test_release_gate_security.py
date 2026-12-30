"""Mandatory Final Release Gate B — security verification.

Runs the real FastAPI app over an isolated database (SQLite, or PostgreSQL via
tests.postgres_plugin). Explicitly checks:
  * all six built-in roles against a cross-domain read AND write matrix (direct
    HTTP calls, never relying on hidden UI buttons);
  * unauthenticated (401) and non-admin (403) refusal;
  * revoked roles/direct permissions via the real two-person governance pipeline
    taking effect on the very next request on an EXISTING session token;
  * MFA enrollment requirement, password-only session challenge, anti-replay TOTP;
  * step-up reauthentication on sensitive finance writes;
  * two-person approval self-refusal, expiry and audit generation;
  * immediate session revocation;
  * sensitive information not leaked (secrets, TOTP plaintext, DB passwords,
    connection strings, conversation bodies without explicit permission, financial
    revenue without can_view_financial_records).
"""
from __future__ import annotations

import json
import re
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from api.core.config import settings
from api.core.guest_scope import access_claims
from api.core.permissions import Permission
from api.core.totp import generate_totp
from api.database import (
    AuditLog,
    AsyncSessionLocal,
    Listing,
    ListingStatus,
    NegotiationMessage,
    User,
    init_db,
    reset_engine,
)
from api.models.admin_governance import AdminRole, AdminSecurityProfile
from api.models.admin_alert import AdminAlert
from api.models.store import Store
from api.models.user_activity import UserSession
from api.security import create_access_token, hash_password
from main import app
from tests.admin_support import (
    make_admin_session_headers,
    test_totp_secret as totp_secret_for,
)

PASSWORD = "GateB-Password-9!"

ALL_ROLES = (
    "super_admin",
    "platform_operations",
    "trust_and_safety",
    "finance_analyst",
    "communications_manager",
    "business_analyst",
)


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "gate_b_security.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    mp.setenv("ENV", "test")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test", timeout=60) as c:
        yield c


async def _user(*, admin: bool = False, name: str | None = None) -> User:
    tag = uuid.uuid4().hex[:12]
    u = User(
        name=name or f"GateB {tag}",
        phone=f"+25471{tag[:8]}",
        email=f"{tag}@gateb.test",
        password_hash=hash_password(PASSWORD),
        is_admin=admin,
    )
    async with AsyncSessionLocal() as db:
        db.add(u)
        await db.commit()
        await db.refresh(u)
    return u


async def _super_admin():
    u = await _user(admin=True)
    h = await make_admin_session_headers(u, roles=["super_admin"], replace_roles=True, replace_permissions=True)
    return u, h


@pytest_asyncio.fixture(scope="module")
async def fixtures(client):
    seller = await _user(name="GateB Seller")
    buyer = await _user(name="GateB Buyer")
    store = Store(
        owner_id=seller.id, name="GateB Shop", slug=f"gateb-{uuid.uuid4().hex[:8]}",
        category="Electronics", county="Nairobi", store_type="physical",
        is_active=True, accepting_orders=True, moderation_version=1,
    )
    listing = Listing(
        seller_id=seller.id, name="GateB Phone", description="Gate B security fixture",
        category="Electronics", price=15000, lat=-1.29, lng=36.82,
        listing_type="direct", status=ListingStatus.active, store_id=None, moderation_version=1,
    )
    alert = AdminAlert(
        kind="gate_b_fixture", severity="low", title="Gate B fixture alert", body="fixture",
        status="open", created_at=datetime.utcnow(),
    )
    async with AsyncSessionLocal() as db:
        db.add_all([store, listing, alert])
        await db.flush()
        listing.store_id = store.id
        db.add(NegotiationMessage(
            store_id=store.id, buyer_id=buyer.id, listing_id=listing.id,
            sender_id=buyer.id, role="buyer", content="GATEB_PRIVATE_MESSAGE_BODY_SECRET",
            created_at=datetime.utcnow(),
        ))
        await db.commit()
        await db.refresh(store)
        await db.refresh(listing)
        await db.refresh(alert)
    return {"store": store, "listing": listing, "alert": alert, "buyer": buyer, "seller": seller}


# ── 1. Six-role direct API matrix ───────────────────────────────────────────

@pytest.mark.asyncio
async def test_gate_b_six_role_read_matrix(client, fixtures):
    S = "super_admin"
    PO = "platform_operations"
    TS = "trust_and_safety"
    FA = "finance_analyst"
    CM = "communications_manager"
    BA = "business_analyst"

    store_id = fixtures["store"].id
    buyer_id = fixtures["buyer"].id

    cases = [
        ("summary", "/admin/summary", set(ALL_ROLES)),
        ("intel workspace", "/admin/intelligence/workspace?days=7", set(ALL_ROLES)),
        ("intel historical", "/admin/intelligence/historical?days=7", set(ALL_ROLES)),
        ("integration probes", "/admin/health/integrations", set(ALL_ROLES)),
        ("operations jobs", "/admin/operations/jobs", set(ALL_ROLES)),
        ("delivery summary", "/admin/delivery/summary?days=7", set(ALL_ROLES)),
        ("alerts feed", "/admin/alerts?limit=5", set(ALL_ROLES)),
        ("admin users list", "/admin/users?limit=5", {S, PO, TS}),
        ("marketplace stores", "/admin/marketplace/stores?limit=5", {S, PO, TS}),
        ("conversation metadata", "/admin/marketplace/conversations?days=30", {S, PO, TS}),
        ("conversation bodies", f"/admin/marketplace/conversations/thread?store_id={store_id}&buyer_id={buyer_id}", {S}),
        ("audit logs", "/admin/audit-logs?limit=5", {S}),
        ("finance integrity", "/admin/finance-integrity", {S, FA}),
    ]

    for slug in ALL_ROLES:
        u = await _user(admin=True)
        h = await make_admin_session_headers(u, roles=[slug], replace_roles=True, replace_permissions=True)
        for label, path, allowed in cases:
            r = await client.get(path, headers=h)
            if slug in allowed:
                assert r.status_code == 200, (slug, label, path, r.status_code, r.text[:300])
                # Secrets never leak in any role's response.
                assert settings.secret_key not in r.text
                assert totp_secret_for(u.id) not in r.text
                assert "brokapass" not in r.text
                assert "postgresql://" not in r.text and "postgresql+asyncpg://" not in r.text
            else:
                assert r.status_code == 403, (slug, label, path, "expected 403", r.status_code, r.text[:200])
                # Denied bodies never leak protected records either.
                assert "GATEB_PRIVATE_MESSAGE_BODY_SECRET" not in r.text

        # Field-level financial separation inside the shared intelligence workspace.
        ws = await client.get("/admin/intelligence/workspace?days=7", headers=h)
        body = ws.json()
        assert body["can_view_financial_records"] is (slug in {S, FA})
        assert body["by_key"]["financial"]["can_view_financial_records"] is (slug in {S, FA})
        if slug not in {S, FA}:
            assert "GATEB" not in str(body["by_key"]["financial"]["reconciliation_discrepancies"])

        # Metadata endpoint never includes bodies; can_view_messages matches permission.
        if slug in {S, PO, TS}:
            meta = await client.get("/admin/marketplace/conversations?days=30", headers=h)
            assert meta.status_code == 200
            assert meta.json()["can_view_messages"] is (slug == S)
            assert "GATEB_PRIVATE_MESSAGE_BODY_SECRET" not in meta.text


@pytest.mark.asyncio
async def test_gate_b_six_role_write_matrix(client, fixtures):
    S = "super_admin"
    PO = "platform_operations"
    TS = "trust_and_safety"

    store_id = fixtures["store"].id
    alert_id = fixtures["alert"].id
    target_id = fixtures["buyer"].id

    for slug in ALL_ROLES:
        u = await _user(admin=True)
        h = await make_admin_session_headers(u, roles=[slug], replace_roles=True, replace_permissions=True)

        # W1: manual snapshot capture (MANAGE_USERS).
        r1 = await client.post("/admin/intelligence/snapshots/capture", headers=h, json={})
        if slug in {S, PO, TS}:
            assert r1.status_code == 200, (slug, r1.text)
        else:
            assert r1.status_code == 403, (slug, r1.status_code)

        # W2: store order pause (MANAGE_STORES) — fresh expected_version per call, non-destructive toggle.
        async with AsyncSessionLocal() as db:
            st = await db.get(Store, store_id)
            version = st.moderation_version or 1
            next_action = "resume_orders" if st.admin_orders_paused else "pause_orders"
        r2 = await client.post(
            f"/admin/marketplace/stores/{store_id}/actions", headers=h,
            json={"action": next_action, "reason": f"Gate B matrix {slug}", "expected_version": version},
        )
        if slug in {S, PO}:
            assert r2.status_code == 200, (slug, r2.text)
        else:
            assert r2.status_code == 403, (slug, r2.status_code, r2.text[:200])

        # W3: alert assignment (MANAGE_USERS) — unassign is idempotent 200.
        r3 = await client.post(f"/admin/alerts/{alert_id}/assign", headers=h, json={"assignee_id": None})
        if slug in {S, PO, TS}:
            assert r3.status_code == 200, (slug, r3.text)
        else:
            assert r3.status_code == 403, (slug, r3.status_code)

        # W4: user flag (MANAGE_USERS).
        r4 = await client.post(f"/admin/users/{target_id}/flag", headers=h, json={"reason": f"gate-b-{slug}"})
        if slug in {S, PO, TS}:
            assert r4.status_code == 200, (slug, r4.text)
        else:
            assert r4.status_code == 403, (slug, r4.status_code)

        # W5: promote-admin is never permitted directly by non-super-admins.
        if slug != S:
            r5 = await client.post(
                f"/admin/users/{target_id}/promote-admin", headers=h,
                json={"reason": "should not self grant", "role_ids": []},
            )
            assert r5.status_code == 403, (slug, r5.status_code)

        # W6: manual alert evaluation (MANAGE_USERS) — skip expensive full runs except super_admin allowed,
        # but assert every non-permitted role is 403 on every call (authorization runs before work).
        if slug not in {S, PO, TS} or slug == S:
            reval = await client.post("/admin/alerts/evaluate", headers=h, json={})
            if slug == S:
                assert reval.status_code == 200, reval.text[:300]
            else:
                assert reval.status_code == 403, (slug, reval.status_code)


@pytest.mark.asyncio
async def test_gate_b_unauthenticated_and_non_admin_refused(client):
    non_admin = await _user(admin=False)
    token = create_access_token({"sub": non_admin.id})
    non_admin_h = {"Authorization": f"Bearer {token}"}

    for method, path in [
        ("GET", "/admin/summary"),
        ("GET", "/admin/intelligence/workspace"),
        ("GET", "/admin/health/integrations"),
        ("GET", "/admin/delivery/summary"),
        ("GET", "/admin/alerts"),
        ("POST", "/admin/intelligence/snapshots/capture"),
        ("POST", "/admin/alerts/1/assign"),
    ]:
        no_auth = await client.request(method, path)
        assert no_auth.status_code == 401, (method, path, no_auth.status_code)
        non_admin_res = await client.request(method, path, headers=non_admin_h, json={} if method == "POST" else None)
        assert non_admin_res.status_code in (401, 403), (method, path, non_admin_res.status_code)


# ── 2. Revocation takes effect via real two-person governance pipeline ──────

@pytest.mark.asyncio
async def test_gate_b_revoked_roles_and_permissions_take_effect_on_existing_session(client):
    target = await _user(admin=True)
    th = await make_admin_session_headers(
        target, roles=["platform_operations"], replace_roles=True, replace_permissions=True,
    )
    admin_a, admin_a_h = await _super_admin()
    admin_b, admin_b_h = await _super_admin()

    # Starts allowed to read marketplace stores.
    assert (await client.get("/admin/marketplace/stores", headers=th)).status_code == 200

    # Stage revocation of all roles via real governance API (two-person approval).
    staged = await client.post(
        f"/admin/governance/users/{target.id}/roles", headers=admin_a_h,
        json={"role_ids": [], "reason": "Gate B role revocation check"},
    )
    assert staged.status_code == 202, staged.text
    approval_id = staged.json()["approval"]["id"]

    # Staged but NOT yet approved: target still has the old role (no premature effect).
    assert (await client.get("/admin/marketplace/stores", headers=th)).status_code == 200

    # Self-approval refused.
    self_ap = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve", headers=admin_a_h, json={"reason": "self"},
    )
    assert self_ap.status_code == 403

    # Second administrator approves -> revocation executes.
    ap = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve", headers=admin_b_h, json={"reason": "approved revocation"},
    )
    assert ap.status_code == 200, ap.text

    # Same token/session immediately loses store access AND user management on next call.
    assert (await client.get("/admin/marketplace/stores", headers=th)).status_code == 403
    assert (await client.get("/admin/users?limit=5", headers=th)).status_code == 403
    me = await client.get("/auth/me", headers=th)
    assert me.status_code == 200
    assert me.json()["admin_roles"] == [] and me.json()["admin_permissions"] == []

    # Direct permission grant through approval pipeline, then revocation through pipeline.
    add_p = await client.post(
        f"/admin/governance/users/{target.id}/permissions", headers=admin_a_h,
        json={"permissions": [Permission.VIEW_STORES.value], "mode": "add", "reason": "Grant view stores only"},
    )
    assert add_p.status_code == 202, add_p.text
    ap_add = await client.post(
        f"/admin/governance/approvals/{add_p.json()['approval']['id']}/approve", headers=admin_b_h, json={"reason": "ok"},
    )
    assert ap_add.status_code == 200, ap_add.text
    assert (await client.get("/admin/marketplace/stores", headers=th)).status_code == 200

    rem_p = await client.post(
        f"/admin/governance/users/{target.id}/permissions", headers=admin_a_h,
        json={"permissions": [Permission.VIEW_STORES.value], "mode": "remove", "reason": "Revoke view stores"},
    )
    assert rem_p.status_code == 202, rem_p.text
    ap_rem = await client.post(
        f"/admin/governance/approvals/{rem_p.json()['approval']['id']}/approve", headers=admin_b_h, json={"reason": "ok"},
    )
    assert ap_rem.status_code == 200, ap_rem.text
    assert (await client.get("/admin/marketplace/stores", headers=th)).status_code == 403

    # Approval and revocation events all appear in the append-only audit log.
    async with AsyncSessionLocal() as db:
        logs = (await db.execute(select(AuditLog).where(
            AuditLog.actor_id.in_([admin_a.id, admin_b.id, "system"])
        ))).scalars().all()
        actions = {l.action for l in logs}
        assert "admin_approval_requested" in actions
        assert "admin_approval_executed" in actions
        assert "admin_approval_self_approve_refused" in actions


# ── 3. MFA, reauth, approvals, session revocation ───────────────────────────

@pytest.mark.asyncio
async def test_gate_b_mfa_enrollment_challenge_and_anti_replay(client):
    # (a) Unenrolled admin is forced to enroll MFA before any admin tool works.
    u1 = await _user(admin=True)
    h1 = await make_admin_session_headers(u1, roles=["super_admin"], mfa_verified=False)
    # Strip the auto-created profile to simulate a brand-new admin who never enrolled.
    async with AsyncSessionLocal() as db:
        prof = (await db.execute(select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == u1.id))).scalar_one()
        await db.delete(prof)
        await db.commit()
    r = await client.get("/admin/summary", headers=h1)
    assert r.status_code == 403 and r.json()["code"] == "MFA_ENROLLMENT_REQUIRED"

    start = await client.post("/admin/auth/mfa/enroll/start", headers=h1, json={"password": PASSWORD})
    assert start.status_code == 200, start.text
    secret = start.json()["secret"]
    # Secret never stored in plaintext and never returned in subsequent admin payloads.
    async with AsyncSessionLocal() as db:
        prof = (await db.execute(select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == u1.id))).scalar_one()
        assert secret not in prof.pending_totp_secret_enc
    ver = await client.post("/admin/auth/mfa/enroll/verify", headers=h1, json={"code": generate_totp(secret)})
    assert ver.status_code == 200, ver.text
    assert (await client.get("/admin/summary", headers=h1)).status_code == 200

    # (b) Second device with password-only session (mfa_verified_at NULL) gets MFA_REQUIRED,
    # cannot use wrong code, verifies once with fresh TOTP, and cannot replay it.
    s2_id = str(uuid.uuid4())
    async with AsyncSessionLocal() as db:
        db.add(UserSession(
            id=s2_id, user_id=u1.id, started_at=datetime.utcnow(), last_active_at=datetime.utcnow(),
            device_label="password-only-device", ip_address="127.0.0.1",
        ))
        await db.commit()
    h2 = {"Authorization": f"Bearer {create_access_token(access_claims(u1.id, s2_id, is_guest=False))}"}
    blocked = await client.get("/admin/summary", headers=h2)
    assert blocked.status_code == 403 and blocked.json()["code"] == "MFA_REQUIRED"

    # Even a direct non-MFA admin route is blocked for this session.
    assert (await client.get("/admin/intelligence/workspace", headers=h2)).status_code == 403

    wrong = await client.post("/admin/auth/mfa/verify", headers=h2, json={"code": "000000"})
    assert wrong.status_code == 400
    # +30, not +31: +30 always lands on the next 30s step. +31 lands TWO steps
    # ahead in the last second of a window, outside verify's +/-1 tolerance.
    code = generate_totp(secret, at_time=datetime.utcnow() + timedelta(seconds=30))
    ok = await client.post("/admin/auth/mfa/verify", headers=h2, json={"code": code})
    assert ok.status_code == 200, ok.text
    assert (await client.get("/admin/summary", headers=h2)).status_code == 200

    s3_id = str(uuid.uuid4())
    async with AsyncSessionLocal() as db:
        db.add(UserSession(
            id=s3_id, user_id=u1.id, started_at=datetime.utcnow(), last_active_at=datetime.utcnow(),
            device_label="replay-device", ip_address="127.0.0.1",
        ))
        await db.commit()
    h3 = {"Authorization": f"Bearer {create_access_token(access_claims(u1.id, s3_id, is_guest=False))}"}
    replay = await client.post("/admin/auth/mfa/verify", headers=h3, json={"code": code})
    assert replay.status_code in (400, 409, 422), replay.status_code
    assert (await client.get("/admin/summary", headers=h3)).status_code == 403


@pytest.mark.asyncio
async def test_gate_b_step_up_reauth_and_session_revocation(client):
    revoker, revoker_h = await _super_admin()
    u2 = await _user(admin=True)
    h_no_reauth = await make_admin_session_headers(u2, roles=["super_admin"], reauth=False, mfa_verified=True)

    # Sensitive finance write with old/absent reauth is refused with REAUTH_REQUIRED.
    fin = await client.post(
        "/admin/revenue/costs/entries",
        headers={**h_no_reauth, "X-Idempotency-Key": f"gateb-reauth-{uuid.uuid4().hex}"},
        json={
            "service_key": "infra.render_api", "period_start": "2026-09-01T00:00:00Z",
            "period_end": "2026-10-01T00:00:00Z", "currency": "KES", "actual_cost_minor": 500,
        },
    )
    assert fin.status_code == 403 and fin.headers.get("X-Error-Code") == "REAUTH_REQUIRED"

    # Store suspension also requires fresh step-up reauth.
    store = Store(
        owner_id=u2.id, name=f"Reauth Shop {uuid.uuid4().hex[:6]}", slug=f"reauth-{uuid.uuid4().hex[:8]}",
        is_active=True, accepting_orders=True, moderation_version=1,
    )
    async with AsyncSessionLocal() as db:
        db.add(store)
        await db.commit()
        await db.refresh(store)
    sr = await client.post(
        f"/admin/marketplace/stores/{store.id}/actions", headers=h_no_reauth,
        json={"action": "suspend", "reason": "Gate B reauth check", "expected_version": store.moderation_version},
    )
    assert sr.status_code == 403 and sr.headers.get("X-Error-Code") == "REAUTH_REQUIRED"

    # Session revocation via governance endpoint takes effect immediately.
    victim, victim_h = await _super_admin()
    assert (await client.get("/admin/summary", headers=victim_h)).status_code == 200
    revoke = await client.post(
        f"/admin/governance/users/{victim.id}/revoke-sessions", headers=revoker_h,
        json={"reason": "Gate B device compromise drill"},
    )
    assert revoke.status_code == 200, revoke.text
    after = await client.get("/admin/summary", headers=victim_h)
    assert after.status_code == 401 and after.headers.get("X-Error-Code") == "SESSION_REVOKED"


@pytest.mark.asyncio
async def test_gate_b_approvals_expire_and_audit_is_append_only_without_secrets(client, monkeypatch):
    from api.models.admin_governance import AdminApprovalRequest
    from sqlalchemy import update

    u_init, h_init = await _super_admin()
    _, h_app = await _super_admin()
    target = await _user()

    staged = await client.post(
        f"/admin/users/{target.id}/promote-admin", headers=h_init,
        json={"reason": "Gate B expiring approval", "role_ids": []},
    )
    assert staged.status_code == 202, staged.text
    aid = staged.json()["approval"]["id"]

    async with AsyncSessionLocal() as db:
        await db.execute(
            update(AdminApprovalRequest).where(AdminApprovalRequest.id == aid)
            .values(expires_at=datetime.utcnow() - timedelta(minutes=1))
        )
        await db.commit()
    expired = await client.post(f"/admin/governance/approvals/{aid}/approve", headers=h_app, json={"reason": "late"})
    assert expired.status_code == 409
    async with AsyncSessionLocal() as db:
        assert (await db.get(User, target.id)).is_admin is False

    # Audit rows exist with actor ids and timestamps, and secrets redaction works by key and inline bearer tokens.
    from api.core.audit import redact_sensitive, redact_text
    from sqlalchemy import delete

    async with AsyncSessionLocal() as db:
        rows = (await db.execute(select(AuditLog).where(AuditLog.actor_id == u_init.id))).scalars().all()
        assert len(rows) >= 1
        assert all(r.created_at is not None for r in rows)
        sample_id = rows[0].id

    red = redact_sensitive({"password": "hunter2", "api_key": "sk-test-12345", "safe": "visible"})
    assert "hunter2" not in json.dumps(red) and "sk-test-12345" not in json.dumps(red) and red["safe"] == "visible"
    assert "Bearer abc.def.ghi" not in redact_text("Authorization: Bearer abc.def.ghi")

    # Append-only enforcement blocks UPDATE/DELETE on audit rows at the session/engine level.
    async with AsyncSessionLocal() as db:
        with pytest.raises(Exception):
            await db.execute(update(AuditLog).where(AuditLog.id == sample_id).values(detail="tampered"))
            await db.commit()
        await db.rollback()
    async with AsyncSessionLocal() as db:
        with pytest.raises(Exception):
            await db.execute(delete(AuditLog).where(AuditLog.id == sample_id))
            await db.commit()
        await db.rollback()


@pytest.mark.asyncio
async def test_gate_b_integrations_and_alerts_do_not_expose_credentials(client, fixtures):
    u, h = await _super_admin()
    u_totp = totp_secret_for(u.id)
    for path in (
        "/admin/health/integrations",
        "/admin/operations/jobs",
        "/admin/delivery/summary?days=7",
        "/admin/intelligence/workspace?days=7",
        "/admin/alerts?status=all&limit=50",
    ):
        r = await client.get(path, headers=h)
        assert r.status_code == 200, (path, r.status_code)
        text = r.text
        assert settings.secret_key not in text
        assert u_totp not in text
        assert "brokapass" not in text
        # No credential-bearing URLs or classic API key formats in probe metrics/errors.
        assert not re.search(r"https?://[^/\s:@]+:[^/\s@]+@", text)
        assert "sk-or-v1-" not in text and "AIzaSy" not in text
