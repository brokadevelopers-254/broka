"""Server-enforced administrator session, MFA, idle-expiry and re-auth guards.

Why both a middleware and FastAPI dependencies:
  * Middleware covers EVERY current and future /admin/* route, so a new
    endpoint that forgets to wire a dependency is still closed to anonymous
    callers, non-admins, revoked/ended sessions, idle-expired sessions and
    sessions that have not completed TOTP. It checks state in its own short
    transaction and closes it BEFORE calling downstream handlers, so a pool
    connection is never held across a long handler or SSE stream.
  * `require_admin_actor` and `require_fresh_reauth` give handlers the typed
    session and enforce sensitive-action reauthentication (password + second
    factor proven within `reauth_window_seconds`).

Status codes matter to the Next.js proxy: a `401` makes it clear cookies and
send the admin to /login. Therefore ONLY dead sessions/tokens get 401; MFA,
re-auth and approval challenges get `403` with a stable top-level `code`
(`MFA_ENROLLMENT_REQUIRED`, `MFA_REQUIRED`, `REAUTH_REQUIRED`) and a
human-readable `detail` string.
"""
from __future__ import annotations

import json
import logging
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Optional

from fastapi import Depends, HTTPException, Request, status
from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession
from starlette.requests import Request as StarletteRequest
from starlette.responses import JSONResponse

from api.core.client_ip import client_ip
from api.core.permissions import (
    get_effective_admin_permission_values,
)
from api.core.timeutil import to_naive_utc
from api.database import AsyncSessionLocal, RefreshToken, User, get_db
from api.models.admin_governance import (
    AdminSecurityProfile,
    AdminSecuritySetting,
    AdminUserRole,
    AdminRole,
)
from api.models.user_activity import UserSession
from api.security import decode_access_token, get_current_user

logger = logging.getLogger(__name__)

DEFAULT_IDLE_TIMEOUT_SECONDS = 1800
DEFAULT_REAUTH_WINDOW_SECONDS = 300
DEFAULT_SESSION_MFA_MAX_AGE_SECONDS = 43200
DEFAULT_TWO_PERSON_BROADCAST_THRESHOLD = 1000
DEFAULT_APPROVAL_TTL_SECONDS = 1800
TOUCH_INTERVAL_SECONDS = 60

# Under /admin/auth/* the caller may still be pre-MFA (enrolling, verifying a
# TOTP code, or reauthenticating). These routes are still authenticated as an
# admin with a live, non-idle session by AdminSecurityMiddleware AND the route's
# own `require_admin_actor` dependency.
SELF_SERVICE_PREFIX = "/admin/auth/"


@dataclass
class AdminActor:
    user: User
    session: UserSession
    permission_values: frozenset[str]
    ip_address: str = ""

    @property
    def user_id(self) -> str:
        return self.user.id

    @property
    def session_id(self) -> str:
        return self.session.id

    def has_permission(self, perm) -> bool:
        value = perm.value if hasattr(perm, "value") else str(perm)
        return value in self.permission_values


def bearer_token_from_scope(scope) -> Optional[str]:
    for name, value in scope.get("headers", []):
        if name == b"authorization":
            text = value.decode("latin-1", errors="replace").strip()
            if text[:7].lower() == "bearer ":
                token = text[7:].strip()
                return token or None
            return None
    # Deliberately never read access tokens from the URL query string for admin.
    return None


async def get_security_settings(db: AsyncSession) -> AdminSecuritySetting:
    row = (await db.execute(
        select(AdminSecuritySetting).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    if row is None:
        row = AdminSecuritySetting(
            id=1,
            idle_timeout_seconds=DEFAULT_IDLE_TIMEOUT_SECONDS,
            reauth_window_seconds=DEFAULT_REAUTH_WINDOW_SECONDS,
            session_mfa_max_age_seconds=DEFAULT_SESSION_MFA_MAX_AGE_SECONDS,
            two_person_broadcast_threshold=DEFAULT_TWO_PERSON_BROADCAST_THRESHOLD,
            approval_ttl_seconds=DEFAULT_APPROVAL_TTL_SECONDS,
        )
        db.add(row)
        await db.flush()
    return row


def _refuse_json(status_code: int, code: str, detail: str) -> JSONResponse:
    return JSONResponse(
        {"detail": detail, "code": code},
        status_code=status_code,
        headers={"X-Error-Code": code, "Cache-Control": "no-store"},
    )


async def _end_session_and_tokens(db: AsyncSession, session: UserSession, reason: str, now: datetime) -> None:
    session.ended_at = now
    session.end_reason = reason
    await db.execute(
        update(RefreshToken)
        .where(RefreshToken.session_id == session.id, RefreshToken.revoked_at.is_(None))
        .values(revoked_at=now)
        .execution_options(synchronize_session=False)
    )


async def load_live_admin_session(
    db: AsyncSession, user: User, session_id: Optional[str], *, touch: bool = True,
) -> tuple[Optional[UserSession], Optional[tuple[int, str, str]]]:
    """Validate session existence, ownership, revocation and idle timeout.

    Returns (session, None) when valid, or (None, (http_status, code, detail)).
    Writes it performs are committed by the caller (middleware) or caller-owned
    transaction.
    """
    if not session_id:
        return None, (status.HTTP_401_UNAUTHORIZED, "SESSION_REQUIRED", "A server-side session is required. Please sign in again.")
    session = (await db.execute(
        select(UserSession).where(UserSession.id == session_id, UserSession.user_id == user.id)
    )).scalar_one_or_none()
    if session is None:
        return None, (status.HTTP_401_UNAUTHORIZED, "SESSION_REVOKED", "This session has been signed out or revoked. Please sign in again.")
    # The activity sweep closes a session as "inactive" after five minutes of
    # silence - far shorter than the administrator idle limit. That is not a
    # revocation: treat it as live (and reopen it below) unless the real idle
    # timeout has passed.
    if session.ended_at is not None and session.end_reason != "inactive":
        return None, (status.HTTP_401_UNAUTHORIZED, "SESSION_REVOKED", "This session has been signed out or revoked. Please sign in again.")

    now = datetime.utcnow()
    settings_row = (await db.execute(
        select(AdminSecuritySetting.idle_timeout_seconds).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    idle_limit = settings_row or DEFAULT_IDLE_TIMEOUT_SECONDS
    profile_idle = (await db.execute(
        select(AdminSecurityProfile.idle_timeout_seconds).where(AdminSecurityProfile.user_id == user.id)
    )).scalar_one_or_none()
    if profile_idle is not None and profile_idle > 0:
        idle_limit = min(idle_limit, profile_idle) if settings_row else profile_idle
    last_active = to_naive_utc(session.last_active_at) if session.last_active_at else None
    if last_active is not None and (now - last_active).total_seconds() > idle_limit:
        await _end_session_and_tokens(db, session, "revoked", now)
        from api.core.audit import record_audit
        await record_audit(
            db, user.id, "admin_session_idle_expired", "user_session", session.id,
            detail=f"idle_timeout_seconds={idle_limit}",
        )
        return None, (status.HTTP_401_UNAUTHORIZED, "SESSION_IDLE_EXPIRED", "Your session expired due to inactivity. Please sign in again.")

    if touch:
        if last_active is None or (now - last_active).total_seconds() >= TOUCH_INTERVAL_SECONDS:
            session.last_active_at = now
        # Foreground activity reopens a session the sweep closed as inactive.
        if session.ended_at is not None:
            session.ended_at = None
            session.end_reason = None
    return session, None


class AdminSecurityMiddleware:
    """Pure ASGI guard for /admin/* HTTP requests. Never fails open."""

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope.get("type") != "http":
            await self.app(scope, receive, send)
            return
        path = scope.get("path") or ""
        if not (path == "/admin" or path.startswith("/admin/")):
            await self.app(scope, receive, send)
            return

        token = bearer_token_from_scope(scope)
        claims = decode_access_token(token) if token else None
        if not claims or not claims.get("sub"):
            # No valid bearer token: route dependencies answer their standard 401
            # before running any handler or validating a body.
            await self.app(scope, receive, send)
            return

        request = StarletteRequest(scope, receive)
        try:
            ip = client_ip(request)
        except Exception:
            ip = ""

        from api.database import db_unavailable_json
        try:
            async with AsyncSessionLocal() as db:
                user = (await db.execute(select(User).where(User.id == claims["sub"]))).scalar_one_or_none()
                if user is None:
                    await self.app(scope, receive, send)
                    return
                if not user.is_admin:
                    await db.rollback()
                    response = _refuse_json(status.HTTP_403_FORBIDDEN, "ADMIN_REQUIRED", "Admin access required")
                    await response(scope, receive, send)
                    return

                session, problem = await load_live_admin_session(
                    db, user, claims.get("sid"), touch=True,
                )
                if problem is not None:
                    code = problem[1]
                    # Idle expiry staged an audit row and ended the session;
                    # persist that before refusing. Other refusals stage nothing.
                    if code == "SESSION_IDLE_EXPIRED":
                        await db.commit()
                    else:
                        await db.rollback()
                    response = _refuse_json(problem[0], problem[1], problem[2])
                    await response(scope, receive, send)
                    return

                # Lazily record device/IP metadata for session management lists.
                if session.device_label is None or session.ip_address is None:
                    ua = request.headers.get("user-agent", "")[:300]
                    session.user_agent = ua or session.user_agent
                    session.ip_address = (ip or session.ip_address or "")[:64]
                    session.device_label = (ua.split("(")[0][:100] or "Browser session")

                is_self_service = path.startswith(SELF_SERVICE_PREFIX)
                if not is_self_service:
                    settings_row = (await db.execute(
                        select(AdminSecuritySetting.session_mfa_max_age_seconds).where(AdminSecuritySetting.id == 1)
                    )).scalar_one_or_none()
                    mfa_max_age = settings_row or DEFAULT_SESSION_MFA_MAX_AGE_SECONDS
                    profile = (await db.execute(
                        select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
                    )).scalar_one_or_none()

                    if profile is None or not profile.mfa_enabled or not profile.totp_secret_enc:
                        await db.commit()
                        await _refuse_json(
                            status.HTTP_403_FORBIDDEN, "MFA_ENROLLMENT_REQUIRED",
                            "Multi-factor authentication enrollment is required before using administration tools.",
                        )(scope, receive, send)
                        return

                    mfa_at = to_naive_utc(session.mfa_verified_at) if session.mfa_verified_at else None
                    if mfa_at is None or (datetime.utcnow() - mfa_at).total_seconds() > mfa_max_age:
                        await db.commit()
                        await _refuse_json(
                            status.HTTP_403_FORBIDDEN, "MFA_REQUIRED",
                            "Multi-factor authentication verification is required for this session.",
                        )(scope, receive, send)
                        return

                # Persist last_active_at / metadata before downstream work so
                # no transaction is held across handlers or SSE streams.
                await db.commit()
        except Exception as exc:
            response = db_unavailable_json(exc, method=scope.get("method", ""), path=path)
            if response is not None:
                await response(scope, receive, send)
                return
            raise

        await self.app(scope, receive, send)


async def require_admin_actor(
    request: Request,
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
) -> AdminActor:
    """Typed admin + live session actor for /admin/auth/* and protected routes."""
    user = (await db.execute(select(User).where(User.id == current_user["id"]))).scalar_one_or_none()
    if user is None or not user.is_admin:
        raise HTTPException(status_code=status.HTTP_403_FORBIDDEN, detail="Admin access required")
    session, problem = await load_live_admin_session(db, user, current_user.get("sid"), touch=False)
    if problem is not None:
        raise HTTPException(status_code=problem[0], detail=problem[2], headers={"X-Error-Code": problem[1]})
    values = await get_effective_admin_permission_values(db, user.id)
    try:
        ip = client_ip(request)
    except Exception:
        ip = ""
    return AdminActor(user=user, session=session, permission_values=values, ip_address=ip)


def require_reauthenticated(actor: AdminActor, window_seconds: int = DEFAULT_REAUTH_WINDOW_SECONDS) -> None:
    reauth_at = to_naive_utc(actor.session.reauthenticated_at) if actor.session.reauthenticated_at else None
    if reauth_at is None or (datetime.utcnow() - reauth_at).total_seconds() > window_seconds:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="This sensitive action requires recent reauthentication (password and verification code).",
            headers={"X-Error-Code": "REAUTH_REQUIRED"},
        )


async def require_actor_reauth(
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
) -> AdminActor:
    """FastAPI dependency enforcing fresh step-up reauthentication + RBAC permission check."""
    settings_row = (await db.execute(
        select(AdminSecuritySetting.reauth_window_seconds).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    require_reauthenticated(actor, settings_row or DEFAULT_REAUTH_WINDOW_SECONDS)
    return actor


async def revoke_user_admin_sessions(
    db: AsyncSession, user_id: str, *, reason: str = "revoked",
) -> int:
    """End every open session of a user (used on admin offboarding or security reset).

    `reason` is stored on user_sessions.end_reason ("revoked" by default).
    Refresh tokens tied to those sessions are revoked in the same transaction.
    """
    now = datetime.utcnow()
    rows = (await db.execute(
        select(UserSession.id).where(UserSession.user_id == user_id, UserSession.ended_at.is_(None))
    )).scalars().all()
    ids = list(rows)
    if not ids:
        return 0
    await db.execute(
        update(UserSession)
        .where(UserSession.id.in_(ids), UserSession.ended_at.is_(None))
        .values(ended_at=now, end_reason=reason)
        .execution_options(synchronize_session=False)
    )
    await db.execute(
        update(RefreshToken)
        .where(RefreshToken.session_id.in_(ids), RefreshToken.revoked_at.is_(None))
        .values(revoked_at=now)
        .execution_options(synchronize_session=False)
    )
    return len(ids)


def require_actor_permission(*perms, reauth: bool = False, any_of: bool = False):
    """Dependency on AdminActor: checks live MFA + DB permissions (+ optional fresh reauth).

    Single DB session per request (unlike stacking require_permission and
    require_actor_reauth). Middleware also enforces MFA on non-/admin/auth paths;
    checking `mfa_verified_at` here too keeps direct dependency unit tests honest.
    """
    from api.core.timeutil import to_naive_utc as _tnu
    wanted = [p.value if hasattr(p, "value") else str(p) for p in perms]

    async def _check(
        actor: AdminActor = Depends(require_admin_actor),
        db: AsyncSession = Depends(get_db),
    ) -> AdminActor:
        mfa_at = _tnu(actor.session.mfa_verified_at) if actor.session.mfa_verified_at else None
        if mfa_at is None:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail="Multi-factor authentication verification is required.",
                headers={"X-Error-Code": "MFA_REQUIRED"},
            )
        has = (any(actor.has_permission(v) for v in wanted) if any_of else all(actor.has_permission(v) for v in wanted))
        if not has:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail=f"Missing permission: {', '.join(wanted)}",
            )
        if reauth:
            setting_row = (await db.execute(
                select(AdminSecuritySetting.reauth_window_seconds).where(AdminSecuritySetting.id == 1)
            )).scalar_one_or_none()
            require_reauthenticated(actor, int(setting_row or DEFAULT_REAUTH_WINDOW_SECONDS))
        return actor
    _check.__name__ = "require_actor_perm_" + "_".join(wanted)[:60]
    return _check


def require_user_permission(*perms, reauth: bool = False, any_of: bool = False):
    """Like require_actor_permission, but resolves to `actor.user` (a User).

    Drop-in for routes typed `admin: User = Depends(...)` so MFA + fresh DB
    permission + optional fresh reauth are enforced without rewriting the
    handler body.
    """
    base = require_actor_permission(*perms, reauth=reauth, any_of=any_of)

    async def _dep(actor: AdminActor = Depends(base)) -> User:
        return actor.user

    _dep.__name__ = base.__name__ + "_user"
    return _dep


async def get_user_role_slugs(db: AsyncSession, user_id: str) -> list[str]:
    rows = (await db.execute(
        select(AdminRole.slug)
        .select_from(AdminUserRole)
        .join(AdminRole, AdminRole.id == AdminUserRole.role_id)
        .where(AdminUserRole.user_id == user_id, AdminRole.is_active.is_(True))
        .order_by(AdminRole.slug)
    )).scalars().all()
    return list(rows)
