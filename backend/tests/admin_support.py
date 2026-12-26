"""Shared test helpers for authenticated, MFA-verified administrator sessions.

Production never auto-assigns roles or MFA state on `is_admin=True`; these
helpers exist ONLY for tests and write explicit AdminUserRole / direct grant
rows, an encrypted TOTP AdminSecurityProfile, and a real UserSession row, then
mint an access token carrying `sub` + `sid` — exactly what /auth/login plus
/admin/auth/mfa/verify produces in production.
"""
from __future__ import annotations

import json
import uuid
from datetime import datetime, timedelta
from typing import Iterable, Optional

from sqlalchemy import select

from api.core.admin_roles import ensure_rbac_seeded
from api.core.guest_scope import access_claims
from api.core.permissions import Permission
from api.core.secrets_crypto import encrypt_secret
from api.core.totp import generate_recovery_codes, generate_totp, generate_totp_secret, recovery_code_hash
from api.core.config import settings
from api.database import AsyncSessionLocal, User
from api.models.admin_governance import (
    AdminRole,
    AdminSecurityProfile,
    AdminUserPermission,
    AdminUserRole,
)
from api.models.user_activity import UserSession
from api.security import create_access_token, decode_access_token

# Test-only in-memory maps of the plaintext secrets handed to the test runner
# (never stored in app state or returned by HTTP APIs).
_TOTP_SECRETS: dict[str, str] = {}
_RECOVERY_CODES: dict[str, list[str]] = {}


def test_totp_secret(user_id: str) -> str:
    if user_id not in _TOTP_SECRETS:
        _TOTP_SECRETS[user_id] = generate_totp_secret()
    return _TOTP_SECRETS[user_id]


def test_totp_code(user_id: str, *, at_time: Optional[datetime] = None) -> str:
    return generate_totp(test_totp_secret(user_id), at_time=at_time)


def test_recovery_codes(user_id: str) -> list[str]:
    return list(_RECOVERY_CODES.get(user_id, []))


def token_sid(headers: dict[str, str]) -> Optional[str]:
    token = (headers.get("Authorization") or "").split(" ", 1)[-1]
    payload = decode_access_token(token) or {}
    return payload.get("sid")


async def make_admin_session_headers(
    subject,
    *,
    roles: Optional[Iterable[str]] = None,
    permissions: Optional[Iterable] = None,
    mfa_verified: bool = True,
    reauth: Optional[bool] = None,
    replace_roles: bool = False,
    replace_permissions: bool = False,
    password_hash: Optional[str] = None,
) -> dict[str, str]:
    """Return Authorization headers for an admin user with a real server session.

    Defaults:
      * no `roles` and no `permissions` -> super_admin role (explicit fixture choice).
      * `permissions` given with `roles=None` -> ONLY those direct grants (no default role).
      * `roles` given -> exactly those roles (additive to direct grants).
      * non-admin user -> plain non-admin token (routes/middleware refuse with 403).
    """
    from sqlalchemy import delete

    uid = subject.id if isinstance(subject, User) else str(subject)
    if reauth is None:
        reauth = mfa_verified

    async with AsyncSessionLocal() as db:
        await ensure_rbac_seeded(db, run_legacy_backfill=False)
        user = (await db.execute(select(User).where(User.id == uid))).scalar_one()
        if password_hash is not None:
            user.password_hash = password_hash
        if not user.is_admin:
            await db.commit()
            return {"Authorization": f"Bearer {create_access_token({'sub': user.id})}"}

        role_slugs = list(roles) if roles is not None else ([] if permissions is not None else ["super_admin"])
        perm_values = [
            p.value if isinstance(p, Permission) else str(p) for p in (permissions or [])
        ]

        # Security profile with encrypted TOTP (idempotent, never rotates an
        # already-enrolled secret so MFA challenge tests can compute codes).
        profile = (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
        )).scalar_one_or_none()
        if profile is None:
            profile = AdminSecurityProfile(user_id=user.id)
            db.add(profile)
        secret = test_totp_secret(user.id)
        if not profile.totp_secret_enc:
            profile.totp_secret_enc = encrypt_secret(secret)
        profile.mfa_enabled = True
        profile.last_totp_counter = None
        profile.mfa_locked_until = None
        profile.failed_mfa_attempts = 0
        codes = generate_recovery_codes(10)
        profile.recovery_code_hashes = json.dumps([
            recovery_code_hash(c, settings.secret_key) for c in codes
        ])
        _RECOVERY_CODES[user.id] = codes
        if profile.totp_enrolled_at is None:
            profile.totp_enrolled_at = datetime.utcnow()

        all_roles = (await db.execute(select(AdminRole).where(AdminRole.is_active.is_(True)))).scalars().all()
        by_slug = {r.slug: r for r in all_roles}
        if replace_roles:
            await db.execute(
                delete(AdminUserRole).where(AdminUserRole.user_id == user.id)
            )
        existing_role_ids = set((await db.execute(
            select(AdminUserRole.role_id).where(AdminUserRole.user_id == user.id)
        )).scalars().all())
        for slug in role_slugs:
            role = by_slug.get(slug)
            if role is None:
                raise ValueError(f"Unknown admin role slug in test helper: {slug}")
            if role.id not in existing_role_ids:
                db.add(AdminUserRole(
                    user_id=user.id, role_id=role.id,
                    assigned_by="test-fixture", assigned_at=datetime.utcnow(),
                ))

        if replace_permissions:
            await db.execute(
                delete(AdminUserPermission).where(AdminUserPermission.user_id == user.id)
            )
        existing_perms = set((await db.execute(
            select(AdminUserPermission.permission).where(AdminUserPermission.user_id == user.id)
        )).scalars().all())
        for p in perm_values:
            if p not in existing_perms:
                db.add(AdminUserPermission(
                    user_id=user.id, permission=p,
                    granted_by="test-fixture", granted_at=datetime.utcnow(),
                ))

        now = datetime.utcnow()
        session = UserSession(
            id=str(uuid.uuid4()),
            user_id=user.id,
            started_at=now,
            last_active_at=now,
            mfa_verified_at=now if mfa_verified else None,
            reauthenticated_at=now if reauth else None,
            device_label="pytest",
            ip_address="127.0.0.1",
        )
        db.add(session)
        await db.commit()
        return {
            "Authorization": f"Bearer {create_access_token(access_claims(user.id, session.id, is_guest=False))}"
        }


async def headers_for_session(
    subject, session_id: str, *, mfa_verified_at: Optional[datetime] = None, reauthenticated_at: Optional[datetime] = None,
) -> dict[str, str]:
    """Mint an access token for a specific existing UserSession, optionally updating timestamps."""
    uid = subject.id if isinstance(subject, User) else str(subject)
    async with AsyncSessionLocal() as db:
        sess = (await db.execute(
            select(UserSession).where(UserSession.id == session_id)
        )).scalar_one()
        if mfa_verified_at is not None:
            sess.mfa_verified_at = mfa_verified_at
        if reauthenticated_at is not None:
            sess.reauthenticated_at = reauthenticated_at
        await db.commit()
    return {
        "Authorization": f"Bearer {create_access_token(access_claims(uid, session_id, is_guest=False))}"
    }


async def reauth_existing_session(headers: dict[str, str], *, minutes_ago: float = 0) -> None:
    """Simulate a fresh (or expired) step-up reauthentication timestamp on a session."""
    ts = datetime.utcnow() - timedelta(minutes=minutes_ago)
    sid = token_sid(headers)
    async with AsyncSessionLocal() as db:
        sess = (await db.execute(select(UserSession).where(UserSession.id == sid))).scalar_one()
        sess.reauthenticated_at = ts
        if ts:
            sess.mfa_verified_at = ts
        await db.commit()
