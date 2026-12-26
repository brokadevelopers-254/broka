"""Domain execution for administrator governance, MFA, sessions and approvals.

Functions prefixed `perform_` run INSIDE the two-person approval engine's
transaction: they flush, never commit, and return ExecutionResult with
before/after snapshots plus any post-commit cache invalidation callback.
Self-service MFA/session handlers commit their own small transactions and
never return secrets in ordinary reads.
"""
from __future__ import annotations

import json
import logging
import re
import secrets
from datetime import datetime, timedelta
from typing import Optional

from fastapi import HTTPException
from sqlalchemy import delete, func, select, update
from sqlalchemy.ext.asyncio import AsyncSession

from api.core import account_status, activity as activity_core
from api.core.admin_alerts import create_alert
from api.core.admin_roles import (
    BUILTIN_ROLE_MAP,
    SUPER_ADMIN_SLUG,
    validate_permission_names,
)
from api.core.admin_security import (
    AdminActor,
    revoke_user_admin_sessions,
)
from api.core.audit import record_audit
from api.core.config import settings
from api.core.rate_limit import _make_limiter
from api.core.secrets_crypto import decrypt_secret, encrypt_secret
from api.core.timeutil import to_naive_utc
from api.core.totp import (
    consume_recovery_code,
    generate_recovery_codes,
    generate_totp_secret,
    recovery_code_hash,
    totp_uri,
    verify_totp,
)
from api.database import AsyncSessionLocal, RefreshToken, User
from api.models.admin_governance import (
    AdminApprovalRequest,
    AdminRole,
    AdminRolePermission,
    AdminSecurityProfile,
    AdminSecuritySetting,
    AdminUserPermission,
    AdminUserRole,
)
from api.models.user_activity import UserSession
from api.security import verify_password_async

from .approvals import ExecutionResult, register_approval_spec

logger = logging.getLogger(__name__)

MFA_MAX_FAILURES = 5
MFA_LOCK_MINUTES = 15
_SLUG_RE = re.compile(r"^[a-z][a-z0-9_]{2,63}$")

# Redis-backed limiter when Redis is configured (multi-worker safe), in-memory
# otherwise. Keyed on admin user id (server-side identity, never body fields).
admin_mfa_verify_limiter = _make_limiter(
    "admin_mfa_verify",
    limit=1000 if settings.is_test else 12,
    window_seconds=300,
)

DURATION_CHOICES = ("24h", "7d", "30d", "permanent")


# ── Profiles & helpers ───────────────────────────────────────────────────────

async def get_or_create_profile(db: AsyncSession, user_id: str) -> AdminSecurityProfile:
    profile = (await db.execute(
        select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user_id)
    )).scalar_one_or_none()
    if profile is None:
        profile = AdminSecurityProfile(user_id=user_id)
        db.add(profile)
        await db.flush()
    return profile


def _remaining_recovery_hashes(profile: AdminSecurityProfile) -> list[str]:
    if not profile.recovery_code_hashes:
        return []
    try:
        data = json.loads(profile.recovery_code_hashes)
        return [str(x) for x in data] if isinstance(data, list) else []
    except Exception:
        return []


def _pepper() -> str:
    return settings.secret_key


def _check_mfa_lock(profile: AdminSecurityProfile) -> None:
    locked_until = to_naive_utc(profile.mfa_locked_until) if profile.mfa_locked_until else None
    if locked_until is not None and locked_until > datetime.utcnow():
        raise HTTPException(
            status_code=403,
            detail=f"MFA verification is temporarily locked until {locked_until.isoformat()}Z after repeated failures.",
            headers={"X-Error-Code": "MFA_LOCKED"},
        )


async def _register_mfa_failure(
    db: AsyncSession, user: User, profile: AdminSecurityProfile, ip: str, *, context: str,
) -> None:
    profile.failed_mfa_attempts = (profile.failed_mfa_attempts or 0) + 1
    locked = False
    if profile.failed_mfa_attempts >= MFA_MAX_FAILURES:
        profile.mfa_locked_until = datetime.utcnow() + timedelta(minutes=MFA_LOCK_MINUTES)
        locked = True
    await record_audit(
        db, user.id, f"admin_{context}_failed", "user", user.id,
        detail=f"attempt={profile.failed_mfa_attempts} locked={locked}",
        ip_address=ip or None,
    )
    if locked:
        await create_alert(
            db, kind="admin_auth_unusual", severity="high",
            title=f"Repeated MFA failures locked an administrator ({context})",
            body=f"Administrator {user.name} ({user.id}) failed {MFA_MAX_FAILURES} {context} checks and was locked for {MFA_LOCK_MINUTES} minutes.",
            href="/settings?tab=security",
            meta={"dedupe": "admin_mfa_lockout", "user_id": user.id},
        )
        await record_audit(
            db, user.id, "admin_mfa_lockout", "user", user.id,
            detail="Temporary MFA lock after repeated failed checks",
            ip_address=ip or None,
        )


async def _verify_second_factor(
    db: AsyncSession, user: User, profile: AdminSecurityProfile, code: str,
) -> tuple[bool, bool]:
    """Returns (ok, used_recovery_code). Updates anti-replay counter / consumes code in session."""
    clean = (code or "").strip()
    if not clean or not profile.mfa_enabled or not profile.totp_secret_enc:
        return False, False
    try:
        secret = decrypt_secret(profile.totp_secret_enc)
    except Exception:
        logger.error("[admin_mfa] could not decrypt TOTP secret for user %s", user.id)
        return False, False

    # Recovery codes contain letters (10 alphanumerics); TOTP is exactly 6 digits.
    if clean.isdigit() and len(clean) == 6:
        ok, counter = verify_totp(secret, clean, last_counter=profile.last_totp_counter)
        if ok and counter is not None:
            profile.last_totp_counter = counter
            return True, False
        return False, False

    ok, remaining = consume_recovery_code(clean, _remaining_recovery_hashes(profile), _pepper())
    if ok:
        profile.recovery_code_hashes = json.dumps(remaining)
        return True, True
    return False, False


# ── Self-service MFA & re-authentication ─────────────────────────────────────

async def start_totp_enrollment(db: AsyncSession, actor: AdminActor, password: str) -> dict:
    user = (await db.execute(select(User).where(User.id == actor.user_id))).scalar_one()
    profile = await get_or_create_profile(db, user.id)
    _check_mfa_lock(profile)
    if not await verify_password_async(password or "", user.password_hash):
        await _register_mfa_failure(db, user, profile, actor.ip_address, context="mfa_enroll")
        await db.commit()
        raise HTTPException(status_code=400, detail="Password is incorrect.")

    secret = generate_totp_secret()
    profile.pending_totp_secret_enc = encrypt_secret(secret)
    profile.updated_at = datetime.utcnow()
    await record_audit(
        db, user.id, "admin_mfa_enrollment_started", "user", user.id,
        detail="TOTP enrollment initiated (pending verification)", ip_address=actor.ip_address or None,
    )
    await db.commit()
    return {
        "secret": secret,
        "otpauth_uri": totp_uri(secret, user.phone or user.email or user.id),
        "issuer": "BROKA Admin",
        "digits": 6,
        "period": 30,
    }


async def verify_totp_enrollment(db: AsyncSession, actor: AdminActor, code: str) -> dict:
    user = (await db.execute(select(User).where(User.id == actor.user_id))).scalar_one()
    profile = await get_or_create_profile(db, user.id)
    _check_mfa_lock(profile)
    if not profile.pending_totp_secret_enc:
        raise HTTPException(status_code=409, detail="Start MFA enrollment before verifying a code.")

    try:
        pending_secret = decrypt_secret(profile.pending_totp_secret_enc)
    except Exception as exc:
        raise HTTPException(status_code=409, detail="Enrollment could not be read; start enrollment again.") from exc

    ok, counter = verify_totp(pending_secret, code)
    if not ok or counter is None:
        await _register_mfa_failure(db, user, profile, actor.ip_address, context="mfa_enroll")
        await db.commit()
        raise HTTPException(status_code=400, detail="Invalid verification code. Check your authenticator and try again.")

    profile.totp_secret_enc = profile.pending_totp_secret_enc
    profile.pending_totp_secret_enc = None
    profile.mfa_enabled = True
    profile.totp_enrolled_at = datetime.utcnow()
    # Anti-replay: the code that activated TOTP cannot also log in a session.
    profile.last_totp_counter = counter
    profile.failed_mfa_attempts = 0
    profile.mfa_locked_until = None

    codes = generate_recovery_codes(10)
    profile.recovery_code_hashes = json.dumps([recovery_code_hash(c, _pepper()) for c in codes])

    now = datetime.utcnow()
    await db.execute(
        update(UserSession).where(UserSession.id == actor.session_id).values(
            mfa_verified_at=now, reauthenticated_at=now,
        )
    )
    await record_audit(
        db, user.id, "admin_mfa_enrolled", "user", user.id,
        detail="TOTP MFA enabled for administrator account",
        ip_address=actor.ip_address or None,
        after={"mfa_enabled": True, "recovery_codes_issued": len(codes)},
    )
    await db.commit()
    return {
        "ok": True,
        "mfa_enabled": True,
        "mfa_verified": True,
        # Returned ONCE. Only HMAC hashes remain in the database.
        "recovery_codes": codes,
        "recovery_codes_remaining": len(codes),
    }


async def verify_session_mfa(db: AsyncSession, actor: AdminActor, code: str) -> dict:
    await admin_mfa_verify_limiter.check_and_record(actor.user_id)
    user = (await db.execute(select(User).where(User.id == actor.user_id))).scalar_one()
    profile = await get_or_create_profile(db, user.id)
    _check_mfa_lock(profile)
    if not profile.mfa_enabled or not profile.totp_secret_enc:
        raise HTTPException(status_code=409, detail="MFA is not enrolled yet; enroll an authenticator first.")

    before_remaining = len(_remaining_recovery_hashes(profile))
    ok, used_recovery = await _verify_second_factor(db, user, profile, code)
    if not ok:
        await _register_mfa_failure(db, user, profile, actor.ip_address, context="mfa_verify")
        await db.commit()
        raise HTTPException(status_code=400, detail="Invalid or expired verification code.")

    now = datetime.utcnow()
    profile.failed_mfa_attempts = 0
    profile.mfa_locked_until = None
    await db.execute(
        update(UserSession).where(UserSession.id == actor.session_id).values(
            mfa_verified_at=now, reauthenticated_at=now, last_active_at=now,
        )
    )
    remaining = len(_remaining_recovery_hashes(profile))
    await record_audit(
        db, user.id, "admin_mfa_recovery_used" if used_recovery else "admin_mfa_verified", "user_session", actor.session_id,
        detail=f"factor={'recovery_code' if used_recovery else 'totp'} remaining_recovery={remaining}",
        ip_address=actor.ip_address or None,
    )
    if used_recovery:
        await create_alert(
            db, kind="admin_auth_unusual", severity="medium",
            title="Administrator recovery code used to complete MFA",
            body=f"Administrator {user.name} ({user.id}) signed in with a recovery code ({remaining} remaining).",
            href="/settings?tab=security",
            meta={"dedupe": f"recovery_used:{user.id}", "user_id": user.id, "date": now.date().isoformat()},
        )
    await db.commit()
    return {"ok": True, "mfa_verified": True, "recovery_codes_remaining": remaining}


async def reauthenticate_admin(db: AsyncSession, actor: AdminActor, password: str, code: str) -> dict:
    await admin_mfa_verify_limiter.check_and_record(f"reauth:{actor.user_id}")
    user = (await db.execute(select(User).where(User.id == actor.user_id))).scalar_one()
    profile = await get_or_create_profile(db, user.id)
    _check_mfa_lock(profile)

    password_ok = await verify_password_async(password or "", user.password_hash)
    factor_ok, used_recovery = False, False
    if password_ok:
        factor_ok, used_recovery = await _verify_second_factor(db, user, profile, code)

    if not password_ok or not factor_ok:
        await _register_mfa_failure(db, user, profile, actor.ip_address, context="reauth")
        await db.commit()
        raise HTTPException(status_code=400, detail="Reauthentication failed: incorrect password or verification code.")

    now = datetime.utcnow()
    profile.failed_mfa_attempts = 0
    profile.mfa_locked_until = None
    await db.execute(
        update(UserSession).where(UserSession.id == actor.session_id).values(
            mfa_verified_at=now, reauthenticated_at=now, last_active_at=now,
        )
    )
    window_row = (await db.execute(
        select(AdminSecuritySetting.reauth_window_seconds).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    window = int(window_row or 300)
    await record_audit(
        db, user.id, "admin_reauthenticated", "user_session", actor.session_id,
        detail=f"step-up authentication via password + {'recovery' if used_recovery else 'totp'}",
        ip_address=actor.ip_address or None,
        after={"reauthenticated_until": (now + timedelta(seconds=window)).isoformat() + "Z"},
    )
    await db.commit()
    return {
        "ok": True,
        "reauthenticated": True,
        "reauthenticated_at": now.isoformat() + "Z",
        "reauth_expires_at": (now + timedelta(seconds=window)).isoformat() + "Z",
        "recovery_codes_remaining": len(_remaining_recovery_hashes(profile)),
    }


async def regenerate_recovery_codes(db: AsyncSession, actor: AdminActor, password: str) -> dict:
    user = (await db.execute(select(User).where(User.id == actor.user_id))).scalar_one()
    profile = await get_or_create_profile(db, user.id)
    if not await verify_password_async(password or "", user.password_hash):
        raise HTTPException(status_code=400, detail="Password is incorrect.")
    codes = generate_recovery_codes(10)
    profile.recovery_code_hashes = json.dumps([recovery_code_hash(c, _pepper()) for c in codes])
    await record_audit(
        db, user.id, "admin_recovery_codes_regenerated", "user", user.id,
        detail="All previous MFA recovery codes invalidated and replaced",
        ip_address=actor.ip_address or None,
    )
    await db.commit()
    return {"ok": True, "recovery_codes": codes, "recovery_codes_remaining": len(codes)}


# ── Session management ───────────────────────────────────────────────────────

def _session_public(row: UserSession, current_session_id: str) -> dict:
    return {
        "id": row.id,
        "user_id": row.user_id,
        "device_label": row.device_label or "Unknown device",
        "ip_address": row.ip_address,
        "started_at": row.started_at.isoformat() + "Z" if row.started_at else None,
        "last_active_at": row.last_active_at.isoformat() + "Z" if row.last_active_at else None,
        "mfa_verified": row.mfa_verified_at is not None,
        "is_current": row.id == current_session_id,
        "status": "active" if row.ended_at is None else "ended",
        "ended_at": row.ended_at.isoformat() + "Z" if row.ended_at else None,
        "end_reason": row.end_reason,
    }


async def list_own_sessions(db: AsyncSession, actor: AdminActor) -> dict:
    rows = (await db.execute(
        select(UserSession)
        .where(UserSession.user_id == actor.user_id)
        .order_by(UserSession.started_at.desc())
        .limit(50)
    )).scalars().all()
    return {
        "items": [_session_public(r, actor.session_id) for r in rows],
        "current_session_id": actor.session_id,
    }


async def revoke_session(
    db: AsyncSession, actor: AdminActor, session_id: str, *, allow_other_user: bool = False, reason: str = "",
) -> dict:
    row = (await db.execute(
        select(UserSession).where(UserSession.id == session_id).with_for_update()
    )).scalar_one_or_none()
    if row is None or (not allow_other_user and row.user_id != actor.user_id):
        raise HTTPException(status_code=404, detail="Session not found")
    already_ended = row.ended_at is not None
    now = datetime.utcnow()
    if not already_ended:
        row.ended_at = now
        row.end_reason = "revoked"
        await db.execute(
            update(RefreshToken)
            .where(RefreshToken.session_id == row.id, RefreshToken.revoked_at.is_(None))
            .values(revoked_at=now)
            .execution_options(synchronize_session=False)
        )
        await activity_core._stop_browser_notifications(db, "revoked", now, session_id=row.id)
        await record_audit(
            db, actor.user_id, "admin_session_revoked", "user_session", row.id,
            detail=reason or f"Revoked session of user {row.user_id} ({'self' if row.user_id == actor.user_id else 'admin governance'})",
            ip_address=actor.ip_address or None,
            before={"status": "active"},
            after={"status": "revoked"},
        )
    await db.commit()
    return {"ok": True, "session_id": row.id, "revoked": True, "already_ended": already_ended}


# ── Governance execution handlers (called inside approval transaction) ───────

async def _active_role_ids(db: AsyncSession, role_ids: list[str]) -> list[str]:
    clean = list(dict.fromkeys(str(r) for r in (role_ids or [])))
    if not clean:
        return []
    rows = (await db.execute(
        select(AdminRole.id).where(AdminRole.id.in_(clean), AdminRole.is_active.is_(True))
    )).scalars().all()
    found = set(rows)
    missing = [r for r in clean if r not in found]
    if missing:
        raise HTTPException(status_code=422, detail=f"Unknown or inactive role ids: {', '.join(missing[:5])}")
    return clean


async def _count_super_admins(db: AsyncSession) -> int:
    return int((await db.execute(
        select(func.count(func.distinct(AdminUserRole.user_id)))
        .select_from(AdminUserRole)
        .join(AdminRole, AdminRole.id == AdminUserRole.role_id)
        .join(User, User.id == AdminUserRole.user_id)
        .where(
            AdminRole.slug == SUPER_ADMIN_SLUG, AdminRole.is_active.is_(True),
            User.is_admin.is_(True),
        )
    )).scalar() or 0)


async def _user_role_snapshot(db: AsyncSession, user: User) -> dict:
    role_ids = (await db.execute(
        select(AdminUserRole.role_id).where(AdminUserRole.user_id == user.id)
    )).scalars().all()
    role_slugs = []
    if role_ids:
        role_slugs = list((await db.execute(
            select(AdminRole.slug).where(AdminRole.id.in_(role_ids))
        )).scalars().all())
    direct = (await db.execute(
        select(AdminUserPermission.permission).where(AdminUserPermission.user_id == user.id)
    )).scalars().all()
    return {
        "user_id": user.id,
        "is_admin": bool(user.is_admin),
        "roles": sorted(role_slugs),
        "direct_permissions": sorted(direct),
    }


async def _apply_role_set(db: AsyncSession, user_id: str, role_ids: list[str], actor_id: str) -> None:
    await db.execute(
        delete(AdminUserRole).where(AdminUserRole.user_id == user_id).execution_options(synchronize_session=False)
    )
    now = datetime.utcnow()
    for rid in role_ids:
        db.add(AdminUserRole(user_id=user_id, role_id=rid, assigned_by=actor_id, assigned_at=now))
    await db.flush()


async def _ensure_last_super_admin_safe(db: AsyncSession, target: User, resulting_role_ids: list[str]) -> None:
    """Raise 409 if this change would leave zero active Super Administrators."""
    result = select(AdminRole.id).where(AdminRole.slug == SUPER_ADMIN_SLUG, AdminRole.is_active.is_(True))
    super_role_id = (await db.execute(result)).scalar_one_or_none()
    if super_role_id is None:
        raise HTTPException(status_code=409, detail="Built-in super_admin role is missing; run migrations.")
    if super_role_id in resulting_role_ids and target.is_admin:
        return
    current_target_super = (await db.execute(
        select(AdminUserRole.id).where(AdminUserRole.user_id == target.id, AdminUserRole.role_id == super_role_id)
    )).scalar_one_or_none() is not None
    if current_target_super and await _count_super_admins(db) <= 1:
        raise HTTPException(status_code=409, detail="BROKA must keep at least one active Super Administrator.")


@register_approval_spec("admin.promote", "can_promote_admin", target_type="user")
async def _h_promote(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    user_id = payload["user_id"]
    user = (await db.execute(select(User).where(User.id == user_id).with_for_update())).scalar_one_or_none()
    if user is None:
        raise HTTPException(status_code=404, detail="User not found")
    if user.is_admin:
        raise HTTPException(status_code=409, detail="This user is already an administrator.")
    if user.account_status == "suspended" or user.is_guest:
        raise HTTPException(status_code=409, detail="A suspended or guest account cannot be made an administrator.")

    role_ids = await _active_role_ids(db, payload.get("role_ids") or [])
    before = await _user_role_snapshot(db, user)
    user.is_admin = True
    await get_or_create_profile(db, user.id)
    # NEVER default to all roles or all permissions: empty role_ids = zero roles.
    await _apply_role_set(db, user.id, role_ids, actor.user_id)
    after = await _user_role_snapshot(db, user)
    await record_audit(
        db, actor.user_id, "admin_promoted", "user", user.id,
        detail=f"{reason} (approved via two-person workflow)", ip_address=ip or None, before=before, after=after,
    )
    public = {"ok": True, "user_id": user.id, "is_admin": True, "roles": after["roles"], "mfa_enrollment_required": True}
    return ExecutionResult(result=public, previous_state=before, resulting_state=after)


@register_approval_spec("admin.revoke", "can_promote_admin", target_type="user")
async def _h_revoke(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    user_id = payload["user_id"]
    if user_id == actor.user_id:
        raise HTTPException(status_code=409, detail="You cannot revoke your own administrator privileges.")
    admins = (await db.execute(
        select(User).where(User.is_admin.is_(True)).with_for_update()
    )).scalars().all()
    user = next((u for u in admins if u.id == user_id), None)
    if user is None:
        # Idempotent when already non-admin: nothing changes, report state.
        existing = (await db.execute(select(User).where(User.id == user_id))).scalar_one_or_none()
        if existing is None:
            raise HTTPException(status_code=404, detail="User not found")
        snap = await _user_role_snapshot(db, existing)
        return ExecutionResult(result={"ok": True, "user_id": user_id, "is_admin": False, "already_revoked": True}, previous_state=snap, resulting_state=snap)

    if len(admins) <= 1:
        raise HTTPException(status_code=409, detail="BROKA must keep at least one administrator.")
    await _ensure_last_super_admin_safe(db, user, [])
    before = await _user_role_snapshot(db, user)
    user.is_admin = False
    await db.execute(delete(AdminUserRole).where(AdminUserRole.user_id == user.id).execution_options(synchronize_session=False))
    await db.execute(delete(AdminUserPermission).where(AdminUserPermission.user_id == user.id).execution_options(synchronize_session=False))

    profile = (await db.execute(select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id))).scalar_one_or_none()
    if profile is not None:
        profile.mfa_enabled = False
        profile.totp_secret_enc = None
        profile.pending_totp_secret_enc = None
        profile.recovery_code_hashes = None
        profile.failed_mfa_attempts = 0
        profile.mfa_locked_until = None

    # End admin-console sessions (sessions that verified MFA or accessed admin governance)
    # without signing the person out of an ordinary buyer/seller phone session.
    admin_sessions = (await db.execute(
        select(UserSession.id).where(UserSession.user_id == user.id, UserSession.mfa_verified_at.is_not(None), UserSession.ended_at.is_(None))
    )).scalars().all()
    now = datetime.utcnow()
    if admin_sessions:
        await db.execute(update(UserSession).where(UserSession.id.in_(list(admin_sessions))).values(ended_at=now, end_reason="revoked"))
        await db.execute(update(RefreshToken).where(RefreshToken.session_id.in_(list(admin_sessions)), RefreshToken.revoked_at.is_(None)).values(revoked_at=now))
    await db.execute(update(UserSession).where(UserSession.user_id == user.id).values(mfa_verified_at=None, reauthenticated_at=None))

    after = await _user_role_snapshot(db, user)
    await record_audit(
        db, actor.user_id, "admin_revoked", "user", user.id,
        detail=f"{reason} (approved via two-person workflow)", ip_address=ip or None, before=before, after=after,
    )
    public = {"ok": True, "user_id": user.id, "is_admin": False, "roles": []}
    return ExecutionResult(result=public, previous_state=before, resulting_state=after)


@register_approval_spec("admin.roles_assign", "can_promote_admin", target_type="user")
async def _h_roles_assign(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    user = (await db.execute(select(User).where(User.id == payload["user_id"]).with_for_update())).scalar_one_or_none()
    if user is None:
        raise HTTPException(status_code=404, detail="User not found")
    if not user.is_admin:
        raise HTTPException(status_code=409, detail="Promote this user to administrator before assigning admin roles.")
    role_ids = await _active_role_ids(db, payload.get("role_ids") or [])
    await _ensure_last_super_admin_safe(db, user, role_ids)
    before = await _user_role_snapshot(db, user)
    await _apply_role_set(db, user.id, role_ids, actor.user_id)
    after = await _user_role_snapshot(db, user)
    await record_audit(
        db, actor.user_id, "admin_roles_assigned", "user", user.id,
        detail=reason, ip_address=ip or None, before=before, after=after,
    )
    return ExecutionResult(result={"ok": True, "user": after}, previous_state=before, resulting_state=after)


@register_approval_spec("admin.permissions_assign", "can_promote_admin", target_type="user")
async def _h_permissions_assign(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    user = (await db.execute(select(User).where(User.id == payload["user_id"]).with_for_update())).scalar_one_or_none()
    if user is None:
        raise HTTPException(status_code=404, detail="User not found")
    if not user.is_admin:
        raise HTTPException(status_code=409, detail="Target account is not an administrator.")
    try:
        perms = validate_permission_names(payload.get("permissions") or [])
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    mode = payload.get("mode") or "set"
    if mode not in ("set", "add", "remove"):
        raise HTTPException(status_code=422, detail="mode must be set, add or remove")

    before = await _user_role_snapshot(db, user)
    if mode == "set" or mode == "remove":
        stmt = delete(AdminUserPermission).where(AdminUserPermission.user_id == user.id)
        if mode == "remove" and perms:
            stmt = stmt.where(AdminUserPermission.permission.in_(perms))
        await db.execute(stmt.execution_options(synchronize_session=False))
    if mode in ("set", "add"):
        existing = set((await db.execute(
            select(AdminUserPermission.permission).where(AdminUserPermission.user_id == user.id)
        )).scalars().all())
        now = datetime.utcnow()
        for p in perms:
            if p not in existing:
                db.add(AdminUserPermission(user_id=user.id, permission=p, granted_by=actor.user_id, granted_at=now))
    await db.flush()
    after = await _user_role_snapshot(db, user)
    await record_audit(
        db, actor.user_id, "admin_permissions_assigned", "user", user.id,
        detail=f"{reason} (mode={mode})", ip_address=ip or None, before=before, after=after,
    )
    return ExecutionResult(result={"ok": True, "user": after}, previous_state=before, resulting_state=after)


@register_approval_spec("admin.role_save", "can_promote_admin", target_type="admin_role")
async def _h_role_save(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    role_id = payload.get("role_id")
    slug = (payload.get("slug") or "").strip().lower()
    name = (payload.get("name") or "").strip()
    description = payload.get("description")
    is_active = payload.get("is_active", True)
    try:
        perms = validate_permission_names(payload.get("permissions") or [])
    except ValueError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc

    if role_id:
        role = (await db.execute(select(AdminRole).where(AdminRole.id == role_id).with_for_update())).scalar_one_or_none()
        if role is None:
            raise HTTPException(status_code=404, detail="Role not found")
    else:
        if not _SLUG_RE.match(slug):
            raise HTTPException(status_code=422, detail="slug must be lowercase letters/digits/underscores, starting with a letter (3-64 chars)")
        if not name:
            raise HTTPException(status_code=422, detail="Role name is required")
        existing = (await db.execute(select(AdminRole).where(AdminRole.slug == slug))).scalar_one_or_none()
        if existing is not None:
            raise HTTPException(status_code=409, detail="A role with this slug already exists")
        role = AdminRole(slug=slug, name=name, is_system=False, is_active=True, created_by=actor.user_id)
        db.add(role)
        await db.flush()

    if role.slug == SUPER_ADMIN_SLUG:
        full = set(BUILTIN_ROLE_MAP[SUPER_ADMIN_SLUG]["permissions"])
        perms = sorted(full)
        is_active = True

    before_perms = list((await db.execute(
        select(AdminRolePermission.permission).where(AdminRolePermission.role_id == role.id)
    )).scalars().all())
    before = {"id": role.id, "slug": role.slug, "name": role.name, "is_active": role.is_active, "permissions": sorted(before_perms)}

    if name:
        role.name = name[:120]
    role.description = (description[:500] if isinstance(description, str) else description)
    role.is_active = bool(is_active)
    role.updated_at = datetime.utcnow()

    await db.execute(delete(AdminRolePermission).where(AdminRolePermission.role_id == role.id).execution_options(synchronize_session=False))
    for p in sorted(set(perms)):
        db.add(AdminRolePermission(role_id=role.id, permission=p))
    await db.flush()

    after = {"id": role.id, "slug": role.slug, "name": role.name, "is_active": role.is_active, "permissions": sorted(set(perms))}
    await record_audit(
        db, actor.user_id, "admin_role_saved", "admin_role", role.id,
        detail=reason, ip_address=ip or None, before=before, after=after,
    )
    return ExecutionResult(result={"ok": True, "role": after}, previous_state=before, resulting_state=after)


@register_approval_spec("users.mass_restrict", "can_manage_account_status", target_type="users")
async def _h_mass_restrict(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    user_ids = list(dict.fromkeys(str(u) for u in payload.get("user_ids") or []))
    if not (1 <= len(user_ids) <= 500):
        raise HTTPException(status_code=422, detail="Mass restrictions require between 1 and 500 distinct user ids.")
    action = payload.get("action")
    if action not in ("restrict", "suspend"):
        raise HTTPException(status_code=422, detail="action must be restrict or suspend")
    duration = payload.get("duration")
    if action == "suspend" and duration not in DURATION_CHOICES:
        raise HTTPException(status_code=422, detail="Suspend requires duration one of 24h, 7d, 30d, permanent")

    now = datetime.utcnow()
    until = None
    if action == "suspend" and duration != "permanent":
        until = now + account_status.SUSPENSION_DURATIONS[duration]

    expected_versions = payload.get("expected_versions") or {}
    before_states = []
    affected: list[User] = []
    for uid in user_ids:
        if uid == actor.user_id:
            raise HTTPException(status_code=403, detail="You cannot restrict or suspend your own account.")
        target = (await db.execute(select(User).where(User.id == uid).with_for_update())).scalar_one_or_none()
        if target is None:
            raise HTTPException(status_code=404, detail=f"User {uid} not found")
        if target.is_admin:
            raise HTTPException(status_code=409, detail=f"Demote administrator {uid} before changing their account status.")
        expected = expected_versions.get(uid)
        if expected is not None and (target.status_version or 0) != int(expected):
            raise HTTPException(status_code=409, detail=f"Account {uid} changed version since staging (now {target.status_version}).")
        current = account_status.effective_status(target.account_status, target.suspended_until, now)
        if action == "restrict" and current == "suspended":
            raise HTTPException(status_code=409, detail=f"Account {uid} is suspended; reinstate before restricting.")

        before_states.append({"user_id": uid, "status": current, "status_version": target.status_version or 0})
        new_status = "restricted" if action == "restrict" else "suspended"
        await account_status.apply_change(
            db, target, actor_id=actor.user_id, action=action, new_status=new_status,
            suspended_until=until if new_status == "suspended" else None,
            reason=reason[:500], notes="Two-person approved mass account restriction",
            evidence_refs=None, request_id=None, now=now,
        )
        affected.append(target)

    after_states = [
        {"user_id": t.id, "status": t.account_status, "status_version": t.status_version or 0}
        for t in affected
    ]
    summary = {"ok": True, "action": action, "affected_count": len(affected), "user_ids": user_ids}

    async def _forget_caches() -> None:
        for t in affected:
            account_status.forget(t.id)

    return ExecutionResult(result=summary, previous_state={"accounts": before_states}, resulting_state={"accounts": after_states}, post_commit=_forget_caches)


@register_approval_spec("security.config", "can_manage_security_config", target_type="security_settings")
async def _h_security_config(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    bounds = {
        "idle_timeout_seconds": (300, 14400),
        "reauth_window_seconds": (60, 1800),
        "session_mfa_max_age_seconds": (900, 86400),
        "two_person_broadcast_threshold": (10, 50000),
        "approval_ttl_seconds": (300, 86400),
    }
    setting = (await db.execute(select(AdminSecuritySetting).where(AdminSecuritySetting.id == 1).with_for_update())).scalar_one_or_none()
    if setting is None:
        setting = AdminSecuritySetting(id=1)
        db.add(setting)
        await db.flush()

    before = {k: getattr(setting, k) for k in bounds}
    changed: dict = {}
    for key, (lo, hi) in bounds.items():
        if key in payload and payload[key] is not None:
            val = int(payload[key])
            if not (lo <= val <= hi):
                raise HTTPException(status_code=422, detail=f"{key} must be between {lo} and {hi}")
            setattr(setting, key, val)
            changed[key] = val
    if not changed:
        raise HTTPException(status_code=422, detail="Provide at least one supported security setting to update.")
    setting.updated_by = actor.user_id
    setting.updated_at = datetime.utcnow()
    after = {k: getattr(setting, k) for k in bounds}
    await record_audit(
        db, actor.user_id, "security_config_updated", "security_settings", "1",
        detail=reason, ip_address=ip or None, before=before, after=after,
    )
    return ExecutionResult(result={"ok": True, "settings": after}, previous_state=before, resulting_state=after)


# ── Read projections used by governance router ───────────────────────────────

async def roles_with_permissions(db: AsyncSession) -> list[dict]:
    roles = (await db.execute(select(AdminRole).order_by(AdminRole.is_system.desc(), AdminRole.slug))).scalars().all()
    perm_rows = (await db.execute(select(AdminRolePermission.role_id, AdminRolePermission.permission))).all()
    grouped: dict[str, list[str]] = {}
    for rid, perm in perm_rows:
        grouped.setdefault(rid, []).append(perm)
    out = []
    for role in roles:
        out.append({
            "id": role.id, "slug": role.slug, "name": role.name, "description": role.description,
            "is_system": bool(role.is_system), "is_active": bool(role.is_active),
            "permissions": sorted(grouped.get(role.id, [])),
            "created_at": role.created_at.isoformat() + "Z" if role.created_at else None,
        })
    return out


async def admin_directory(db: AsyncSession, search: Optional[str] = None, limit: int = 100, offset: int = 0) -> dict:
    conditions = [User.is_admin.is_(True)]
    if search and search.strip():
        term = f"%{search.strip()}%"
        conditions.append((User.name.ilike(term)) | (User.phone.ilike(term)) | (User.email.ilike(term)))
    total = int((await db.execute(select(func.count(User.id)).where(*conditions))).scalar() or 0)
    users = (await db.execute(
        select(User).where(*conditions).order_by(User.name.asc()).limit(limit).offset(offset)
    )).scalars().all()
    ids = [u.id for u in users]
    role_map: dict[str, list[dict]] = {i: [] for i in ids}
    if ids:
        rrows = (await db.execute(
            select(AdminUserRole.user_id, AdminRole.id, AdminRole.slug, AdminRole.name)
            .join(AdminRole, AdminRole.id == AdminUserRole.role_id)
            .where(AdminUserRole.user_id.in_(ids), AdminRole.is_active.is_(True))
        )).all()
        for uid, rid, slug, name in rrows:
            role_map.setdefault(uid, []).append({"id": rid, "slug": slug, "name": name})

    perm_map: dict[str, list[str]] = {}
    prof_map = {}
    if ids:
        for uid, p in (await db.execute(
            select(AdminUserPermission.user_id, AdminUserPermission.permission).where(AdminUserPermission.user_id.in_(ids))
        )).all():
            perm_map.setdefault(uid, []).append(p)
        prof_map = {p.user_id: p for p in (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id.in_(ids))
        )).scalars().all()}

    items = []
    for u in users:
        p = prof_map.get(u.id)
        direct = sorted(perm_map.get(u.id, []))
        items.append({
            "user_id": u.id, "name": u.name, "phone": u.phone, "email": u.email,
            "is_admin": bool(u.is_admin), "created_at": u.created_at.isoformat() + "Z" if u.created_at else None,
            "roles": role_map.get(u.id, []),
            "direct_permissions": direct,
            "mfa_enabled": bool(p.mfa_enabled) if p else False,
            "mfa_enrolled_at": p.totp_enrolled_at.isoformat() + "Z" if p and p.totp_enrolled_at else None,
            "mfa_locked_until": p.mfa_locked_until.isoformat() + "Z" if p and p.mfa_locked_until else None,
            "idle_timeout_seconds": p.idle_timeout_seconds if p else None,
        })
    return {"items": items, "total": total, "limit": limit, "offset": offset}


async def admin_security_overview(db: AsyncSession, actor: AdminActor) -> dict:
    user_id = actor.user_id
    profile = (await db.execute(select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user_id))).scalar_one_or_none()
    setting = (await db.execute(select(AdminSecuritySetting).where(AdminSecuritySetting.id == 1))).scalar_one_or_none()
    roles = list((await db.execute(
        select(AdminRole.slug)
        .select_from(AdminUserRole).join(AdminRole, AdminRole.id == AdminUserRole.role_id)
        .where(AdminUserRole.user_id == user_id, AdminRole.is_active.is_(True))
        .order_by(AdminRole.slug)
    )).scalars().all())
    direct = list((await db.execute(
        select(AdminUserPermission.permission).where(AdminUserPermission.user_id == user_id)
    )).scalars().all())
    from api.core.admin_security import get_effective_admin_permission_values
    effective = sorted(await get_effective_admin_permission_values(db, user_id))
    now = datetime.utcnow()
    reauth_at = to_naive_utc(actor.session.reauthenticated_at) if actor.session.reauthenticated_at else None
    window = int(setting.reauth_window_seconds if setting else 300)
    reauth_fresh = reauth_at is not None and (now - reauth_at).total_seconds() <= window
    reauth_expires = (reauth_at + timedelta(seconds=window)) if reauth_fresh else None
    last_active = to_naive_utc(actor.session.last_active_at) if actor.session.last_active_at else now
    idle_secs = int((profile.idle_timeout_seconds if profile and profile.idle_timeout_seconds else (setting.idle_timeout_seconds if setting else 1800)))
    return {
        "mfa_enabled": bool(profile.mfa_enabled) if profile else False,
        "mfa_enrolled_at": profile.totp_enrolled_at.isoformat() + "Z" if profile and profile.totp_enrolled_at else None,
        "mfa_verified": actor.session.mfa_verified_at is not None,
        "reauthenticated": reauth_fresh,
        "reauth_expires_at": reauth_expires.isoformat() + "Z" if reauth_expires else None,
        "session_id": actor.session_id,
        "session_started_at": actor.session.started_at.isoformat() + "Z" if actor.session.started_at else None,
        "session_last_active_at": last_active.isoformat() + "Z",
        "session_idle_expires_at": (last_active + timedelta(seconds=idle_secs)).isoformat() + "Z",
        "recovery_codes_remaining": len(_remaining_recovery_hashes(profile)) if profile else 0,
        "idle_timeout_seconds": (profile.idle_timeout_seconds if profile and profile.idle_timeout_seconds else (setting.idle_timeout_seconds if setting else 1800)),
        "reauth_window_seconds": setting.reauth_window_seconds if setting else 300,
        "session_mfa_max_age_seconds": setting.session_mfa_max_age_seconds if setting else 43200,
        "two_person_broadcast_threshold": setting.two_person_broadcast_threshold if setting else 1000,
        "approval_ttl_seconds": setting.approval_ttl_seconds if setting else 1800,
        "roles": roles,
        "direct_permissions": sorted(direct),
        "permissions": effective,
        "server_time": now.isoformat() + "Z",
    }
