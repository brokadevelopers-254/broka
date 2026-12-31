"""Phase 1 - administrator security, RBAC, MFA, approvals, audit, idempotency.

Exercises the real FastAPI app and a real isolated SQLite database:
  * persistent RBAC (6 built-in roles, custom roles, direct grants, bare
    is_admin=True has zero capabilities),
  * mandatory TOTP MFA enrollment + per-session challenge, anti-replay,
    one-time recovery codes, lockout, encrypted secret at rest,
  * server-side session revocation, idle timeout, step-up re-auth,
  * two-person approvals (self-approval refused, concurrent approve once),
  * append-only audit trail + redaction,
  * DB-transactional idempotency for draft creation.
"""
from __future__ import annotations

import asyncio
import json
import uuid
from datetime import datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, func, select, update

from api.core.config import settings
from api.core.guest_scope import access_claims
from api.core.permissions import Permission, SUPER_ADMIN_PERMISSIONS
from api.core.totp import generate_totp
from api.database import AsyncSessionLocal, AuditLog, User, init_db, reset_engine
from api.models.admin_governance import (
    AdminApprovalRequest,
    AdminRole,
    AdminSecurityProfile,
    AdminUserPermission,
    AdminUserRole,
)
from api.models.service_communication import ServiceCommunication
from api.models.user_activity import UserSession
from api.security import create_access_token, decode_access_token, hash_password
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_admin_governance_phase1.db"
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


PASSWORD = "correct-horse-battery-9"


async def _user(*, admin: bool = False, password_hash: str | None = None) -> User:
    tag = uuid.uuid4().hex[:12]
    user = User(
        name=f"User {tag}",
        phone=f"+2547{tag[:9]}",
        email=f"{tag}@phase1.test",
        password_hash=password_hash or hash_password(PASSWORD),
        is_admin=admin,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _grant_role(user_id: str, slug: str) -> None:
    async with AsyncSessionLocal() as db:
        role = (await db.execute(select(AdminRole).where(AdminRole.slug == slug))).scalar_one()
        existing = (await db.execute(
            select(AdminUserRole).where(AdminUserRole.user_id == user_id, AdminUserRole.role_id == role.id)
        )).scalar_one_or_none()
        if existing is None:
            db.add(AdminUserRole(user_id=user_id, role_id=role.id, assigned_by="test", assigned_at=datetime.utcnow()))
            await db.commit()


async def _session_headers(
    user: User, *,
    roles: tuple[str, ...] = (),
    permissions: tuple[Permission, ...] = (),
    mfa_verified: bool = True,
    reauth: bool = True,
    create_profile: bool = True,
    last_active_at: datetime | None = None,
    mfa_verified_at: datetime | None = None,
    reauthenticated_at: datetime | None = None,
) -> tuple[dict[str, str], str]:
    """Create a real server-side session + explicit grants, return (headers, sid)."""
    async with AsyncSessionLocal() as db:
        for slug in roles:
            role = (await db.execute(select(AdminRole).where(AdminRole.slug == slug))).scalar_one()
            existing = (await db.execute(
                select(AdminUserRole).where(AdminUserRole.user_id == user.id, AdminUserRole.role_id == role.id)
            )).scalar_one_or_none()
            if existing is None:
                db.add(AdminUserRole(user_id=user.id, role_id=role.id, assigned_by="test", assigned_at=datetime.utcnow()))
        for p in permissions:
            existing_p = (await db.execute(
                select(AdminUserPermission).where(
                    AdminUserPermission.user_id == user.id, AdminUserPermission.permission == p.value,
                )
            )).scalar_one_or_none()
            if existing_p is None:
                db.add(AdminUserPermission(
                    user_id=user.id, permission=p.value, granted_by="test", granted_at=datetime.utcnow(),
                ))
        if create_profile:
            prof = (await db.execute(
                select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
            )).scalar_one_or_none()
            if prof is None:
                prof = AdminSecurityProfile(user_id=user.id)
                db.add(prof)
            prof.mfa_enabled = True
            if not prof.totp_secret_enc:
                from api.core.secrets_crypto import encrypt_secret
                from api.core.totp import generate_totp_secret
                prof.totp_secret_enc = encrypt_secret(generate_totp_secret())
            prof.last_totp_counter = None
        now = datetime.utcnow()
        session = UserSession(
            id=str(uuid.uuid4()),
            user_id=user.id,
            started_at=now,
            last_active_at=last_active_at or now,
            mfa_verified_at=(mfa_verified_at if mfa_verified_at is not None else (now if mfa_verified else None)),
            reauthenticated_at=(reauthenticated_at if reauthenticated_at is not None else (now if reauth else None)),
            device_label="pytest",
            ip_address="127.0.0.1",
        )
        db.add(session)
        await db.commit()
        return {
            "Authorization": f"Bearer {create_access_token(access_claims(user.id, session.id, is_guest=False))}"
        }, session.id


async def _super_admin(*, with_mfa: bool = True) -> tuple[User, dict[str, str]]:
    user = await _user(admin=True)
    headers, _sid = await _session_headers(
        user, roles=("super_admin",), mfa_verified=with_mfa, reauth=with_mfa,
    )
    return user, headers


# ── RBAC ────────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_bare_is_admin_without_roles_has_zero_permissions(client):
    """An is_admin=True row with no role/grants is refused every capability."""
    user = await _user(admin=True)
    headers, _sid = await _session_headers(user)
    for path in ("/admin/summary", "/admin/users", "/admin/stores", "/admin/audit-logs"):
        r = await client.get(path, headers=headers)
        assert r.status_code == 403, (path, r.text)
    me = await client.get("/auth/me", headers=headers)
    assert me.status_code == 200
    assert me.json()["admin_permissions"] == []
    assert me.json()["admin_roles"] == []


@pytest.mark.asyncio
@pytest.mark.parametrize("slug,allowed,denied", [
    ("platform_operations", "/admin/stores", "/admin/audit-logs"),
    ("trust_and_safety", "/admin/users", "/admin/revenue/costs/summary"),
    ("finance_analyst", "/admin/revenue/costs/summary", "/admin/audit-logs"),
    ("communications_manager", "/admin/communications", "/admin/users"),
    ("business_analyst", "/admin/report-builder/catalog", "/admin/users"),
])
async def test_builtin_role_matrix_reads(client, slug, allowed, denied):
    user = await _user(admin=True)
    headers, _sid = await _session_headers(user, roles=(slug,))
    ok = await client.get(allowed, headers=headers)
    assert ok.status_code == 200, (slug, allowed, ok.status_code, ok.text[:300])
    no = await client.get(denied, headers=headers)
    assert no.status_code == 403, (slug, denied, no.status_code)


@pytest.mark.asyncio
async def test_role_matrix_writes(client):
    target = await _user()

    ops = await _user(admin=True)
    ops_h, _ = await _session_headers(ops, roles=("platform_operations",))
    # Platform Operations flags users but cannot suspend accounts or manage security.
    flag = await client.post(f"/admin/users/{target.id}/flag", headers=ops_h, json={"reason": "ops review"})
    assert flag.status_code == 200, flag.text
    suspend = await client.post(
        f"/admin/users/{target.id}/suspend", headers=ops_h,
        json={"reason": "ops cannot suspend", "duration": "24h", "expected_version": 0},
    )
    assert suspend.status_code == 403, suspend.text

    trust = await _user(admin=True)
    trust_h, _ = await _session_headers(trust, roles=("trust_and_safety",))
    suspend2 = await client.post(
        f"/admin/users/{target.id}/suspend", headers=trust_h,
        json={"reason": "confirmed scam", "duration": "24h", "expected_version": 0},
    )
    assert suspend2.status_code == 200, suspend2.text

    finance = await _user(admin=True)
    fin_h, _ = await _session_headers(finance, roles=("finance_analyst",))
    # Finance reads costs but cannot write the ledger.
    entry = await client.post(
        "/admin/revenue/costs/entries",
        headers={**fin_h, "X-Idempotency-Key": "finance-denied-1"},
        json={
            "service_key": "infra.render_api", "period_start": "2026-09-01T00:00:00Z",
            "period_end": "2026-10-01T00:00:00Z", "currency": "KES", "actual_cost_minor": 100,
        },
    )
    assert entry.status_code == 403, entry.text

    comms = await _user(admin=True)
    comms_h, _ = await _session_headers(comms, roles=("communications_manager",))
    draft = await client.post(
        "/admin/communications",
        headers={**comms_h, "X-Idempotency-Key": f"comms-{uuid.uuid4().hex}"},
        json={
            "title": "Maintenance", "body": "Short maintenance window.",
            "communication_type": "maintenance", "severity": "high",
            "audience": {"kind": "all"}, "channels": ["in_app"],
        },
    )
    assert draft.status_code == 201, draft.text


@pytest.mark.asyncio
async def test_custom_role_and_direct_grants_apply_and_revoke_on_next_call(client):
    admin, admin_h = await _super_admin()
    approver, approver_h = await _super_admin()
    target = await _user(admin=True)
    await _grant_role(target.id, "super_admin")  # target starts as super admin
    # Remove target's super_admin first so it has no perms (self-contained).
    async with AsyncSessionLocal() as db:
        await db.execute(delete(AdminUserRole).where(AdminUserRole.user_id == target.id))
        await db.commit()
    target_h, _ = await _session_headers(target)
    assert (await client.get("/admin/audit-logs", headers=target_h)).status_code == 403

    # Custom role creation is staged for two-person approval.
    staged = await client.post(
        "/admin/governance/roles", headers=admin_h,
        json={
            "slug": "audit_reader", "name": "Audit Reader",
            "description": "Read audit logs only",
            "permissions": [Permission.VIEW_AUDIT_LOGS.value],
            "reason": "Create a narrow audit reader role",
        },
    )
    assert staged.status_code == 202, staged.text
    approval_id = staged.json()["approval"]["id"]
    self_approve = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve", headers=admin_h, json={"reason": "self"},
    )
    assert self_approve.status_code == 403
    approved = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve", headers=approver_h, json={"reason": "ok"},
    )
    assert approved.status_code == 200, approved.text

    async with AsyncSessionLocal() as db:
        role = (await db.execute(select(AdminRole).where(AdminRole.slug == "audit_reader"))).scalar_one()
    # Assign the custom role (staged + approved).
    assign = await client.post(
        f"/admin/governance/users/{target.id}/roles", headers=admin_h,
        json={"role_ids": [role.id], "reason": "Give audit reader access"},
    )
    assert assign.status_code == 202, assign.text
    ap2 = await client.post(
        f"/admin/governance/approvals/{assign.json()['approval']['id']}/approve",
        headers=approver_h, json={"reason": "ok"},
    )
    assert ap2.status_code == 200, ap2.text

    # Effective on the very next request, no re-login required.
    assert (await client.get("/admin/audit-logs", headers=target_h)).status_code == 200
    assert (await client.get("/admin/users", headers=target_h)).status_code == 403

    # Direct grant adds a capability, removal revokes it immediately.
    grant = await client.post(
        f"/admin/governance/users/{target.id}/permissions", headers=admin_h,
        json={"permissions": [Permission.MANAGE_USERS.value], "mode": "add", "reason": "Add user directory read"},
    )
    assert grant.status_code == 202
    await client.post(
        f"/admin/governance/approvals/{grant.json()['approval']['id']}/approve",
        headers=approver_h, json={"reason": "ok"},
    )
    assert (await client.get("/admin/users", headers=target_h)).status_code == 200
    remove = await client.post(
        f"/admin/governance/users/{target.id}/permissions", headers=admin_h,
        json={"permissions": [Permission.MANAGE_USERS.value], "mode": "remove", "reason": "Remove it"},
    )
    assert remove.status_code == 202
    await client.post(
        f"/admin/governance/approvals/{remove.json()['approval']['id']}/approve",
        headers=approver_h, json={"reason": "ok"},
    )
    assert (await client.get("/admin/users", headers=target_h)).status_code == 403


# ── MFA ─────────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_mfa_enrollment_challenge_anti_replay_recovery_and_lockout(client):
    user = await _user(admin=True)
    await _grant_role(user.id, "super_admin")
    headers, _sid = await _session_headers(user, create_profile=False, mfa_verified=False)

    # Before enrollment: admin tools refuse with enrollment challenge, but the
    # self-service auth routes remain reachable.
    r = await client.get("/admin/summary", headers=headers)
    assert r.status_code == 403 and r.json()["code"] == "MFA_ENROLLMENT_REQUIRED"
    status = await client.get("/admin/auth/status", headers=headers)
    assert status.status_code == 200 and status.json()["mfa_status"] == "enroll"

    # Wrong password on enroll start is refused.
    bad = await client.post("/admin/auth/mfa/enroll/start", headers=headers, json={"password": "wrong"})
    assert bad.status_code == 400

    start = await client.post("/admin/auth/mfa/enroll/start", headers=headers, json={"password": PASSWORD})
    assert start.status_code == 200, start.text
    secret = start.json()["secret"]
    assert "otpauth://totp/" in start.json()["otpauth_uri"]

    # The secret is stored encrypted, never plaintext.
    async with AsyncSessionLocal() as db:
        prof = (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
        )).scalar_one()
        assert prof.pending_totp_secret_enc and secret not in prof.pending_totp_secret_enc

    verify = await client.post(
        "/admin/auth/mfa/enroll/verify", headers=headers,
        json={"code": generate_totp(secret)},
    )
    assert verify.status_code == 200, verify.text
    recovery_codes = verify.json()["recovery_codes"]
    assert len(recovery_codes) == 10
    # Enrollment completed: admin tools now work on this session.
    assert (await client.get("/admin/summary", headers=headers)).status_code == 200

    # A NEW password-only session must complete MFA before admin tools work.
    session2 = UserSession(
        id=str(uuid.uuid4()), user_id=user.id,
        started_at=datetime.utcnow(), last_active_at=datetime.utcnow(),
        device_label="second-device", ip_address="127.0.0.1",
    )
    async with AsyncSessionLocal() as db:
        db.add(session2)
        await db.commit()
    h2 = {"Authorization": f"Bearer {create_access_token(access_claims(user.id, session2.id, is_guest=False))}"}
    blocked = await client.get("/admin/summary", headers=h2)
    assert blocked.status_code == 403 and blocked.json()["code"] == "MFA_REQUIRED"

    # Wrong code -> 400. Correct code verifies the session once.
    wrong = await client.post("/admin/auth/mfa/verify", headers=h2, json={"code": "000000"})
    assert wrong.status_code == 400
    # Enrollment consumed the current 30s time-step (anti-replay), so use the
    # next step for this session's challenge.
    # +30, not +31: +30 always lands on the next 30s step. +31 lands TWO steps
    # ahead in the last second of a window, outside verify's +/-1 tolerance.
    now_code = generate_totp(secret, at_time=datetime.utcnow() + timedelta(seconds=30))
    ok = await client.post("/admin/auth/mfa/verify", headers=h2, json={"code": now_code})
    assert ok.status_code == 200, ok.text
    assert (await client.get("/admin/summary", headers=h2)).status_code == 200

    # Anti-replay: the same TOTP code cannot verify another session.
    session3 = UserSession(
        id=str(uuid.uuid4()), user_id=user.id,
        started_at=datetime.utcnow(), last_active_at=datetime.utcnow(),
        device_label="third-device", ip_address="127.0.0.1",
    )
    async with AsyncSessionLocal() as db:
        db.add(session3)
        await db.commit()
    h3 = {"Authorization": f"Bearer {create_access_token(access_claims(user.id, session3.id, is_guest=False))}"}
    replay = await client.post("/admin/auth/mfa/verify", headers=h3, json={"code": now_code})
    assert replay.status_code == 400

    # Recovery codes are one-time.
    code = recovery_codes[0]
    rec = await client.post("/admin/auth/mfa/verify", headers=h3, json={"code": code})
    assert rec.status_code == 200, rec.text
    assert rec.json()["recovery_codes_remaining"] == 9
    session4 = UserSession(
        id=str(uuid.uuid4()), user_id=user.id,
        started_at=datetime.utcnow(), last_active_at=datetime.utcnow(),
    )
    async with AsyncSessionLocal() as db:
        db.add(session4)
        await db.commit()
    h4 = {"Authorization": f"Bearer {create_access_token(access_claims(user.id, session4.id, is_guest=False))}"}
    reuse = await client.post("/admin/auth/mfa/verify", headers=h4, json={"code": code})
    assert reuse.status_code == 400

    # Lockout after repeated failures (fresh session; profile already has 1 failure from wrong code).
    for _ in range(6):
        await client.post("/admin/auth/mfa/verify", headers=h4, json={"code": "111111"})
    locked = await client.post("/admin/auth/mfa/verify", headers=h4, json={"code": generate_totp(secret)})
    assert locked.status_code == 403 and locked.headers.get("X-Error-Code") == "MFA_LOCKED"
    async with AsyncSessionLocal() as db:
        prof = (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
        )).scalar_one()
        assert prof.mfa_locked_until is not None
        # No plaintext secret or recovery code stored.
        assert all(len(c) > 20 for c in json.loads(prof.recovery_code_hashes))


# ── Sessions, idle timeout, reauth ──────────────────────────────────────────

@pytest.mark.asyncio
async def test_session_revocation_and_idle_expiry_are_immediate(client):
    user, headers = await _super_admin()
    assert (await client.get("/admin/summary", headers=headers)).status_code == 200

    # Idle-expired session is refused and ended with end_reason="revoked".
    stale, stale_sid = await _session_headers(
        user, last_active_at=datetime.utcnow() - timedelta(hours=5),
    )
    expired = await client.get("/admin/summary", headers=stale)
    assert expired.status_code == 401 and expired.headers.get("X-Error-Code") == "SESSION_IDLE_EXPIRED"
    async with AsyncSessionLocal() as db:
        row = (await db.execute(select(UserSession).where(UserSession.id == stale_sid))).scalar_one()
        assert row.ended_at is not None and row.end_reason == "revoked"

    # Governance session revocation ends the target's sessions immediately.
    admin2, admin2_h = await _super_admin()
    revoke = await client.post(
        f"/admin/governance/users/{user.id}/revoke-sessions", headers=admin2_h,
        json={"reason": "Lost device"},
    )
    assert revoke.status_code == 200, revoke.text
    refused = await client.get("/admin/summary", headers=headers)
    assert refused.status_code == 401 and refused.headers.get("X-Error-Code") == "SESSION_REVOKED"


@pytest.mark.asyncio
async def test_an_inactive_sweep_session_does_not_sign_an_admin_out(client):
    """The 5-minute activity sweep's "inactive" close is not a revocation:
    the administrator idle limit is 30 minutes, and a foreground request must
    reopen the session instead of forcing sign-in."""
    user = await _user(admin=True)
    headers, sid = await _session_headers(user, roles=("super_admin",))
    five_minutes_ago = datetime.utcnow() - timedelta(minutes=5)
    async with AsyncSessionLocal() as db:
        await db.execute(
            update(UserSession).where(UserSession.id == sid).values(
                ended_at=five_minutes_ago, end_reason="inactive", last_active_at=five_minutes_ago,
            )
        )
        await db.commit()
    ok = await client.get("/admin/summary", headers=headers)
    assert ok.status_code == 200, ok.text
    async with AsyncSessionLocal() as db:
        row = (await db.execute(select(UserSession).where(UserSession.id == sid))).scalar_one()
    assert row.ended_at is None and row.end_reason is None

    # Refreshing an admin token with such a session also succeeds, so the
    # mobile app does not clear the session after a few minutes in the background.
    fresh = await _user(admin=True)
    login = await client.post("/auth/login", json={"phone": fresh.phone, "password": PASSWORD})
    assert login.status_code == 200, login.text
    body = login.json()
    login_sid = decode_access_token(body["access_token"])["sid"]
    five_minutes_ago = datetime.utcnow() - timedelta(minutes=5)
    async with AsyncSessionLocal() as db:
        await db.execute(
            update(UserSession).where(UserSession.id == login_sid).values(
                ended_at=five_minutes_ago, end_reason="inactive", last_active_at=five_minutes_ago,
            )
        )
        await db.commit()
    refreshed = await client.post("/auth/token/refresh", json={"refresh_token": body["refresh_token"]})
    assert refreshed.status_code == 200, refreshed.text


@pytest.mark.asyncio
async def test_reauth_required_for_sensitive_action(client):
    user, headers = await _super_admin()
    stale, _sid = await _session_headers(
        user, roles=("super_admin",), reauthenticated_at=datetime.utcnow() - timedelta(minutes=30),
    )
    r = await client.post(
        "/admin/revenue/costs/entries",
        headers={**stale, "X-Idempotency-Key": f"reauth-{uuid.uuid4().hex}"},
        json={
            "service_key": "infra.render_api", "period_start": "2026-08-01T00:00:00Z",
            "period_end": "2026-09-01T00:00:00Z", "currency": "KES", "actual_cost_minor": 100,
        },
    )
    assert r.status_code == 403 and r.headers.get("X-Error-Code") == "REAUTH_REQUIRED"

    async with AsyncSessionLocal() as db:
        prof = (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
        )).scalar_one()
        from api.core.secrets_crypto import decrypt_secret
        secret = decrypt_secret(prof.totp_secret_enc)
    reauth = await client.post(
        "/admin/auth/reauth", headers=stale,
        json={"password": PASSWORD, "code": generate_totp(secret)},
    )
    assert reauth.status_code == 200, reauth.text
    ok = await client.post(
        "/admin/revenue/costs/entries",
        headers={**stale, "X-Idempotency-Key": f"reauth-{uuid.uuid4().hex}"},
        json={
            "service_key": "infra.render_api", "period_start": "2026-08-01T00:00:00Z",
            "period_end": "2026-09-01T00:00:00Z", "currency": "KES", "actual_cost_minor": 100,
        },
    )
    assert ok.status_code == 201, ok.text


# ── Two-person approvals ────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_approval_self_refusal_concurrent_execution_and_expiry(client):
    initiator, init_h = await _super_admin()
    approver, approver_h = await _super_admin()
    target = await _user()

    staged = await client.post(
        f"/admin/users/{target.id}/promote-admin", headers=init_h,
        json={"reason": "Promote with zero roles", "role_ids": []},
    )
    assert staged.status_code == 202, staged.text
    approval_id = staged.json()["approval"]["id"]

    # Self approval refused (403), even with fresh reauth.
    self_r = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve", headers=init_h, json={"reason": "self"},
    )
    assert self_r.status_code == 403
    async with AsyncSessionLocal() as db:
        assert (await db.get(User, target.id)).is_admin is False

    # Two concurrent approvals by the same second admin: the action runs once.
    r1, r2 = await asyncio.gather(
        client.post(f"/admin/governance/approvals/{approval_id}/approve", headers=approver_h, json={"reason": "ok"}),
        client.post(f"/admin/governance/approvals/{approval_id}/approve", headers=approver_h, json={"reason": "ok"}),
    )
    codes = sorted([r1.status_code, r2.status_code])
    assert codes == [200, 409] or codes == [200, 200], (r1.status_code, r2.status_code, r1.text, r2.text)
    async with AsyncSessionLocal() as db:
        stored = (await db.get(User, target.id)).is_admin
        assert stored is True
        # Promoted with zero roles: no admin capability until roles are granted.
        count = (await db.execute(
            select(func.count(AdminUserRole.id)).where(AdminUserRole.user_id == target.id)
        )).scalar_one()
        assert count == 0

    # Expired request is refused and marked expired.
    target2 = await _user()
    staged2 = await client.post(
        f"/admin/users/{target2.id}/promote-admin", headers=init_h,
        json={"reason": "Expires before decision", "role_ids": []},
    )
    ap2 = staged2.json()["approval"]["id"]
    async with AsyncSessionLocal() as db:
        await db.execute(
            update(AdminApprovalRequest).where(AdminApprovalRequest.id == ap2)
            .values(expires_at=datetime.utcnow() - timedelta(minutes=1))
        )
        await db.commit()
    expired = await client.post(
        f"/admin/governance/approvals/{ap2}/approve", headers=approver_h, json={"reason": "late"},
    )
    assert expired.status_code == 409


@pytest.mark.asyncio
async def test_database_constraint_forbids_self_approval_row(client):
    """Even a raw row insert cannot record the same admin as requester+decider."""
    from sqlalchemy.exc import IntegrityError

    initiator, _ = await _super_admin()
    async with AsyncSessionLocal() as db:
        db.add(AdminApprovalRequest(
            action_type="admin.role_save", target_type="admin_role", target_id="x",
            payload_json="{}", payload_hash="h", reason="raw insert",
            requested_by_id=initiator.id, decided_by_id=initiator.id,
            expires_at=datetime.utcnow() + timedelta(minutes=5),
        ))
        with pytest.raises(IntegrityError):
            await db.commit()
        await db.rollback()


# ── Audit trail ─────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_audit_log_is_append_only_and_redacts_secrets(client):
    async with AsyncSessionLocal() as db:
        row = AuditLog(
            actor_id="system", action="phase1_test_insert", resource_type="test",
            resource_id="1", detail="ok", created_at=datetime.utcnow(),
        )
        db.add(row)
        await db.commit()
        row_id = row.id
    async with AsyncSessionLocal() as db:
        with pytest.raises(RuntimeError):
            await db.execute(delete(AuditLog).where(AuditLog.id == row_id))
            await db.commit()
        await db.rollback()
    async with AsyncSessionLocal() as db:
        with pytest.raises(RuntimeError):
            await db.execute(update(AuditLog).where(AuditLog.id == row_id).values(detail="tampered"))
            await db.commit()
        await db.rollback()

    from api.core.audit import redact_sensitive
    redacted = redact_sensitive({
        "password": "hunter2", "totp_secret": "ABCDEF", "authorization": "Bearer abc",
        "nested": {"api_key": "sk-live-123", "safe": "visible"},
    })
    text = json.dumps(redacted)
    assert "hunter2" not in text and "ABCDEF" not in text and "sk-live-123" not in text
    assert redacted["nested"]["safe"] == "visible"

    # Role changes and approvals are recorded with before/after snapshots.
    async with AsyncSessionLocal() as db:
        actions = set((await db.execute(
            select(AuditLog.action).where(AuditLog.action.in_([
                "admin_approval_requested", "admin_approval_executed",
                "admin_approval_self_approve_refused", "admin_promoted",
            ]))
        )).scalars().all())
    assert {"admin_approval_requested", "admin_approval_executed", "admin_approval_self_approve_refused"} <= actions


# ── Idempotency ─────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_draft_creation_idempotency_replay_conflict_and_concurrency(client):
    admin, headers = await _super_admin()
    payload = {
        "title": "Idempotent draft", "body": "Created once even under retries.",
        "communication_type": "announcement", "severity": "low",
        "audience": {"kind": "all"}, "channels": ["in_app"],
    }
    missing = await client.post("/admin/communications", headers=headers, json=payload)
    assert missing.status_code == 400
    assert missing.headers.get("X-Error-Code") == "IDEMPOTENCY_KEY_REQUIRED"

    key = f"phase1-idem-{uuid.uuid4().hex}"
    first = await client.post(
        "/admin/communications", headers={**headers, "X-Idempotency-Key": key}, json=payload,
    )
    assert first.status_code == 201, first.text
    replay = await client.post(
        "/admin/communications", headers={**headers, "X-Idempotency-Key": key}, json=payload,
    )
    assert replay.status_code == 201 and replay.json()["id"] == first.json()["id"]
    assert replay.headers.get("X-Idempotent-Replay") == "true"

    conflict = await client.post(
        "/admin/communications", headers={**headers, "X-Idempotency-Key": key},
        json={**payload, "title": "Different payload same key"},
    )
    assert conflict.status_code == 409
    assert conflict.headers.get("X-Error-Code") == "IDEMPOTENCY_PAYLOAD_CONFLICT"

    async with AsyncSessionLocal() as db:
        n = (await db.execute(
            select(func.count(ServiceCommunication.id)).where(ServiceCommunication.title == "Idempotent draft")
        )).scalar_one()
        assert n == 1

    # Concurrent duplicate submissions converge on one row.
    key2 = f"phase1-idem-conc-{uuid.uuid4().hex}"
    conc_payload = {**payload, "title": "Concurrent draft"}
    results = await asyncio.gather(*[
        client.post("/admin/communications", headers={**headers, "X-Idempotency-Key": key2}, json=conc_payload)
        for _ in range(5)
    ])
    ids = {r.json().get("id") for r in results if r.status_code in (200, 201)}
    assert len(ids) == 1, [(r.status_code, r.text[:120]) for r in results]
    assert all(r.status_code in (200, 201) for r in results), [r.status_code for r in results]
    async with AsyncSessionLocal() as db:
        n2 = (await db.execute(
            select(func.count(ServiceCommunication.id)).where(ServiceCommunication.title == "Concurrent draft")
        )).scalar_one()
        assert n2 == 1


# ── Controlled bootstrap ────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_controlled_super_admin_bootstrap_is_one_time(client, monkeypatch):
    # Remove every existing super_admin role assignment so bootstrap is open.
    async with AsyncSessionLocal() as db:
        role = (await db.execute(select(AdminRole).where(AdminRole.slug == "super_admin"))).scalar_one()
        saved = (await db.execute(
            select(AdminUserRole.user_id).where(AdminUserRole.role_id == role.id)
        )).scalars().all()
        await db.execute(delete(AdminUserRole).where(AdminUserRole.role_id == role.id))
        await db.commit()

    object.__setattr__(settings, "admin_bootstrap_token", "bootstrap-secret-123")
    try:
        candidate = await _user(admin=False)
        headers, _sid = await _session_headers(candidate, create_profile=False, mfa_verified=False)

        # Non-admin cannot even reach /admin/auth/* -> 403 ADMIN_REQUIRED.
        assert (await client.post(
            "/admin/auth/bootstrap", headers=headers,
            json={"phone": candidate.phone, "password": PASSWORD, "bootstrap_token": "bootstrap-secret-123"},
        )).status_code == 403

        # Bootstrap requires an is_admin account; give it is_admin but no roles.
        async with AsyncSessionLocal() as db:
            await db.execute(update(User).where(User.id == candidate.id).values(is_admin=True))
            await db.commit()

        wrong_token = await client.post(
            "/admin/auth/bootstrap", headers=headers,
            json={"phone": candidate.phone, "password": PASSWORD, "bootstrap_token": "wrong-token-000"},
        )
        assert wrong_token.status_code == 403
        wrong_pw = await client.post(
            "/admin/auth/bootstrap", headers=headers,
            json={"phone": candidate.phone, "password": "not-the-password", "bootstrap_token": "bootstrap-secret-123"},
        )
        assert wrong_pw.status_code == 400

        # Two concurrent valid bootstrap attempts: exactly one succeeds.
        r1, r2 = await asyncio.gather(
            client.post("/admin/auth/bootstrap", headers=headers,
                        json={"phone": candidate.phone, "password": PASSWORD, "bootstrap_token": "bootstrap-secret-123"}),
            client.post("/admin/auth/bootstrap", headers=headers,
                        json={"phone": candidate.phone, "password": PASSWORD, "bootstrap_token": "bootstrap-secret-123"}),
        )
        codes = sorted([r1.status_code, r2.status_code])
        assert codes.count(200) == 1 and 409 in codes, (r1.status_code, r2.status_code, r1.text, r2.text)
        async with AsyncSessionLocal() as db:
            role = (await db.execute(select(AdminRole).where(AdminRole.slug == "super_admin"))).scalar_one()
            count = (await db.execute(
                select(func.count(AdminUserRole.id)).where(
                    AdminUserRole.user_id == candidate.id, AdminUserRole.role_id == role.id,
                )
            )).scalar_one()
            assert count == 1
        # Closed permanently afterwards.
        closed = await client.post(
            "/admin/auth/bootstrap", headers=headers,
            json={"phone": candidate.phone, "password": PASSWORD, "bootstrap_token": "bootstrap-secret-123"},
        )
        assert closed.status_code == 409
    finally:
        async with AsyncSessionLocal() as db:
            for uid in saved:
                db.add(AdminUserRole(
                    user_id=uid, role_id=role.id, assigned_by="test-restore", assigned_at=datetime.utcnow(),
                ))
            await db.commit()


@pytest.mark.asyncio
async def test_bootstrap_disabled_without_configured_token(client, monkeypatch):
    object.__setattr__(settings, "admin_bootstrap_token", "")
    candidate = await _user(admin=True)
    headers, _sid = await _session_headers(candidate, create_profile=False, mfa_verified=False)
    r = await client.post(
        "/admin/auth/bootstrap", headers=headers,
        json={"phone": candidate.phone, "password": PASSWORD, "bootstrap_token": "anything-here"},
    )
    assert r.status_code == 503


# ── Route coverage ──────────────────────────────────────────────────────────

def test_every_admin_route_has_an_explicit_guard():
    """Every /admin route declares a permission/actor dependency; nothing relies
    on the middleware alone or on `is_admin` alone."""
    from api.core.route_inventory import dependency_names, iter_http_routes

    missing = []
    for path, methods, dependant, endpoint in iter_http_routes(app):
        if not path.startswith("/admin"):
            continue
        guards = dependency_names(dependant)
        if not any(g.startswith("require_") for g in guards):
            missing.append((sorted(methods), path, getattr(endpoint, "__name__", "?")))
    assert not missing, missing


def test_builtin_roles_cover_documented_capabilities():
    from api.core.admin_roles import BUILTIN_ROLES

    by_slug = {r["slug"]: r["permissions"] for r in BUILTIN_ROLES}
    assert set(by_slug) == {
        "super_admin", "platform_operations", "trust_and_safety",
        "finance_analyst", "communications_manager", "business_analyst",
    }
    assert by_slug["super_admin"] == SUPER_ADMIN_PERMISSIONS
    # Separation of duties encoded in the matrix:
    assert Permission.MANAGE_ACCOUNT_STATUS.value not in by_slug["platform_operations"]
    assert Permission.MANAGE_FINANCIAL_CONFIG.value not in by_slug["finance_analyst"]
    assert Permission.APPROVE_ESCROW_PROVIDERS.value not in by_slug["finance_analyst"]
    assert Permission.MANAGE_USERS.value not in by_slug["communications_manager"]
    assert Permission.MANAGE_USERS.value not in by_slug["business_analyst"]
