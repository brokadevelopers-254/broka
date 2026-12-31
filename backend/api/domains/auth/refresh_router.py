"""
BROKA v3.0 - Refresh Token Endpoints (issue #8 fixed)
───────────────────────────────────────────────────────
POST /auth/token/refresh — exchange a refresh token for a new access token
POST /auth/token/revoke  — revoke a refresh token (logout from one device)
POST /auth/token/revoke-all — revoke all refresh tokens for a user (logout all devices)

Refresh tokens are stored in the `refresh_tokens` table:
  - jti (unique token ID) for exact revocation
  - user_id + expires_at for expiry checks
  - revoked_at for immediate invalidation
"""
from __future__ import annotations

from datetime import datetime, timedelta, timezone
from typing import Optional

from fastapi import APIRouter, Depends, HTTPException, status
from pydantic import BaseModel
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy import select, update

from api.core import activity as activity_sessions
from api.core.account_status import ensure_not_suspended
from api.core.guest_scope import access_claims
from api.database import User, get_db, RefreshToken
from api.security import (
    create_access_token,
    create_refresh_token,
    decode_refresh_token,
    encode_refresh_token,
    get_current_user,
)

router = APIRouter()

# Sliding sign-in. A refresh token lasts REFRESH_TOKEN_EXPIRE_DAYS from when
# it was issued; one used after ROTATE_AFTER is exchanged for a fresh one,
# so someone who opens the app at least that often stays signed in, and
# only a phone left unused for the whole lifetime has to sign in again.
# (The app used to hide a fixed 30-day expiry by logging in again with the
# user's stored password - which it no longer keeps.)
#
# The token being replaced keeps working for ROTATION_GRACE: if the
# response carrying the new one is lost on a bad connection, the app's
# retry with the old one gets that SAME replacement token back (rebuilt from
# its row), so it still has a live credential after the grace window closes.
ROTATE_AFTER = timedelta(days=7)
ROTATION_GRACE = timedelta(minutes=10)


def issue_refresh_token_row(
    db: AsyncSession, user_id: str, session_id: Optional[str] = None,
) -> tuple[str, str]:
    """A new refresh token for `user_id` and its jti; its row is added to
    `db` (the caller commits). `session_id` ties it to the session it extends.

    expires_at is stored as naive UTC, like every DateTime column here.
    It used to be passed timezone-aware, which SQLite accepts and Postgres
    (asyncpg) refuses outright - so on Postgres every signup and login
    failed with a 500 when this row was written."""
    token, expiry, jti = create_refresh_token(user_id)
    db.add(RefreshToken(
        user_id=user_id, jti=jti, expires_at=expiry.astimezone(timezone.utc).replace(tzinfo=None),
        session_id=session_id,
    ))
    return token, jti


async def revoke_all_refresh_tokens(db: AsyncSession, user_id: str) -> None:
    """Revokes every live refresh token of `user_id` and ends every open
    session of the account (the caller commits). Access tokens already
    issued run out on their own within ACCESS_TOKEN_EXPIRE_MINUTES."""
    await db.execute(
        update(RefreshToken)
        .where(
            RefreshToken.user_id == user_id,
            RefreshToken.revoked_at.is_(None),
        )
        .values(revoked_at=datetime.utcnow())
    )
    await activity_sessions.end_user_sessions(db, user_id, "revoked")


def _naive_utc(value: Optional[datetime]) -> Optional[datetime]:
    if value is None or value.tzinfo is None:
        return value
    return value.astimezone(timezone.utc).replace(tzinfo=None)


class RefreshRequest(BaseModel):
    refresh_token: str


class RevokeRequest(BaseModel):
    refresh_token: str


# ── POST /auth/token/refresh ──────────────────────────────────────────────────

@router.post("/token/refresh")
async def refresh_access_token(body: RefreshRequest, db: AsyncSession = Depends(get_db)):
    """
    Exchange a valid refresh token for a new short-lived access token.
    The existing refresh token remains valid until its expiry.
    If you want rotation (single-use refresh tokens), revoke the old one here.
    """
    payload = decode_refresh_token(body.refresh_token)
    if not payload:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Invalid refresh token")

    jti     = payload.get("jti")
    user_id = payload.get("sub")

    # Verify token exists in DB and is not revoked
    # FOR UPDATE serialises two refreshes of the same token. Without it both
    # requests read rotated_at = NULL and each mint a new refresh token from
    # one credential. The second waits here, then sees the first's rotation.
    r = await db.execute(
        select(RefreshToken).where(
            RefreshToken.jti == jti,
            RefreshToken.user_id == user_id,
        ).with_for_update()
    )
    stored = r.scalar_one_or_none()

    if not stored:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Refresh token not found")

    if stored.revoked_at is not None:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Refresh token has been revoked")

    # A suspended account keeps no session: refreshing it is refused, and the
    # tokens stay revoked (the suspension revoked them when it was applied).
    account = (await db.execute(
        select(User.account_status, User.suspended_until, User.is_guest, User.is_admin).where(User.id == user_id)
    )).first()
    if account is not None:
        ensure_not_suspended(account[0], account[1])
    # Read at every renewal, not carried over from the old token: a guest who
    # registered since is a full account at their next renewal, and a guest
    # stays a guest however the session is renewed.
    is_guest = bool(account is not None and account[2])
    is_admin_user = bool(account is not None and account[3])

    now = datetime.now(timezone.utc).replace(tzinfo=None)
    if _naive_utc(stored.expires_at) < now:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Refresh token expired")

    # A token issued before sessions existed has none. Open one now and keep
    # it on the token, so the session survives rotation like any other.
    session_id = stored.session_id
    backfilled = session_id is None
    if is_admin_user:
        # Administrator tokens may ONLY be renewed from a live, non-idle
        # server-side session. A revoked, logged-out or idle-expired admin
        # session can never be resurrected by presenting a refresh token, and
        # background refresh never touches last_active_at (so a token refresh
        # timer cannot defeat idle session expiry).
        from api.core.admin_security import load_live_admin_session
        from api.database import User as _UserModel
        _admin_user = (await db.execute(select(_UserModel).where(_UserModel.id == user_id))).scalar_one_or_none()
        if _admin_user is None:
            raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="Account not found")
        _sess, _problem = await load_live_admin_session(db, _admin_user, session_id, touch=False)
        if _problem is not None:
            stored.revoked_at = now
            await db.commit()
            raise HTTPException(
                status_code=status.HTTP_401_UNAUTHORIZED,
                detail=_problem[2],
                headers={"X-Error-Code": _problem[1]},
            )
    if backfilled:
        session_id = await activity_sessions.open_session(db, user_id, now=now)
        stored.session_id = session_id

    response = {
        "access_token":  create_access_token(access_claims(user_id, session_id, is_guest=is_guest)),
        "token_type":    "bearer",
        "expires_in":    15 * 60,  # 15 minutes in seconds
    }
    issued = _naive_utc(stored.created_at)
    if stored.rotated_at is not None:
        # This is the old token's grace window. It remains useful only as a
        # recovery retry for a lost response; rotation already happened, so
        # it must not create a second replacement. Hand back the replacement
        # minted then (same jti row, same expiry) so the retrying client ends
        # up with a live refresh token instead of one that dies with the
        # grace window.
        if stored.replaced_by_jti:
            replacement = (await db.execute(
                select(RefreshToken).where(RefreshToken.jti == stored.replaced_by_jti)
            )).scalar_one_or_none()
            if (replacement is not None and replacement.revoked_at is None
                    and _naive_utc(replacement.expires_at) > now):
                response["refresh_token"] = encode_refresh_token(
                    replacement.user_id, replacement.jti, replacement.expires_at,
                )
        if backfilled:
            await db.commit()
        return response
    if issued is None or now - issued >= ROTATE_AFTER:
        new_token, new_jti = issue_refresh_token_row(db, user_id, session_id)
        response["refresh_token"] = new_token
        stored.rotated_at = now
        stored.replaced_by_jti = new_jti
        grace_until = now + ROTATION_GRACE
        if _naive_utc(stored.expires_at) > grace_until:
            stored.expires_at = grace_until
        await db.commit()
    elif backfilled:
        await db.commit()
    return response


# ── POST /auth/token/revoke ───────────────────────────────────────────────────

@router.post("/token/revoke", status_code=204)
async def revoke_token(body: RevokeRequest, db: AsyncSession = Depends(get_db)):
    """Revoke a specific refresh token (logout from one device)."""
    payload = decode_refresh_token(body.refresh_token)
    if not payload:
        return  # Invalid token — nothing to revoke, return 204 silently

    jti = payload.get("jti")
    stored = (await db.execute(
        select(RefreshToken).where(RefreshToken.jti == jti)
    )).scalar_one_or_none()
    if stored is None:
        return
    stored.revoked_at = datetime.utcnow()
    # Only the live token ends its session. A rotated token's session goes on
    # with its replacement, so revoking the old one must not end it.
    if stored.session_id and stored.rotated_at is None:
        await activity_sessions.end_session(db, stored.session_id, "logout")
    is_admin_flag = (await db.execute(
        select(User.is_admin).where(User.id == stored.user_id)
    )).scalar_one_or_none()
    if is_admin_flag:
        from api.core.audit import record_audit
        await record_audit(
            db, stored.user_id, "admin_session_logout", "user_session", stored.session_id or stored.id,
            detail="Administrator session signed out (refresh token revoked)",
        )
    await db.commit()


# ── POST /auth/token/revoke-all ───────────────────────────────────────────────

@router.post("/token/revoke-all", status_code=204)
async def revoke_all_tokens(
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """Revoke ALL refresh tokens for the current user (logout all devices).

    Also takes every phone off the account for pushes: a phone signed out
    everywhere must stop ringing for this account's calls and showing its
    messages. Each phone registers again when someone signs in on it.
    """
    from api.core import push_devices
    await revoke_all_refresh_tokens(db, current_user["id"])
    await push_devices.unregister_all(db, current_user["id"])
    await db.commit()
