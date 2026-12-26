"""HTTP endpoints for administrator MFA, sessions, RBAC governance and approvals.

Mounting (main.py):
  auth_router -> /admin/auth        (self-service; pre-MFA allowed by middleware)
  gov_router  -> /admin/governance  (MFA-verified session required by middleware)

Authorization model:
  * auth_router routes use `require_admin_actor` (valid admin + live, non-idle
    server-side session). They are the ONLY /admin routes exempt from already
    holding MFA, because they are how MFA is enrolled and verified. Even here,
    enrollment requires the account password, and sessions only show the
    caller's own rows unless governance permission is present.
  * gov_router routes all use `require_actor_permission(...)` which enforces
    mfa_verified_at on the session AND live DB permissions on every call.
  * Two-person approval requests and approval decisions are distinct
    permissions: staging requires reauth, approving requires a DIFFERENT
    approver with the underlying action permission and fresh reauth.
"""
from __future__ import annotations

import hmac
from datetime import datetime
import json
from typing import Any, Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy import delete, func, or_, select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_roles import SUPER_ADMIN_SLUG, BUILTIN_ROLE_MAP
from api.core.admin_security import (
    AdminActor,
    require_admin_actor,
    require_actor_permission,
    require_actor_reauth,
)
from api.core.audit import record_audit
from api.core.config import settings
from api.core.permissions import Permission
from api.database import AsyncSessionLocal, User, get_db
from api.models.admin_governance import (
    AdminApprovalRequest,
    AdminGovernanceMeta,
    AdminRole,
    AdminUserRole,
)
from api.security import verify_password_async

from . import service
from .approvals import (
    SPECS,
    action_spec,
    approval_pending_body,
    approve_and_execute,
    reject_approval,
    serialize_approval,
    stage_approval,
)

auth_router = APIRouter()
gov_router = APIRouter()


class _Strict(BaseModel):
    model_config = ConfigDict(extra="forbid")


# ── Self-service auth & MFA ─────────────────────────────────────────────────

@auth_router.get("/status")
async def auth_status(actor: AdminActor = Depends(require_admin_actor), db: AsyncSession = Depends(get_db)):
    overview = await service.admin_security_overview(db, actor)
    super_count = int((await db.execute(
        select(func.count(AdminUserRole.id))
        .join(AdminRole, AdminRole.id == AdminUserRole.role_id)
        .where(AdminRole.slug == SUPER_ADMIN_SLUG, AdminRole.is_active.is_(True))
    )).scalar() or 0)
    return {
        **overview,
        "user_id": actor.user_id,
        "is_admin": True,
        "bootstrap_needed": super_count == 0,
        "mfa_status": "verified" if overview["mfa_verified"] else ("enroll" if not overview["mfa_enabled"] else "challenge"),
    }


class BootstrapIn(_Strict):
    phone: str = Field(min_length=6, max_length=32)
    password: str = Field(min_length=1, max_length=128)
    bootstrap_token: str = Field(min_length=8, max_length=256)


@auth_router.post("/bootstrap")
async def bootstrap_super_admin(
    body: BootstrapIn,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    """Controlled one-time initial Super Administrator bootstrap.

    Closes PERMANENTLY once any Super Administrator exists. Requires:
      1. A configured server-side ADMIN_BOOTSTRAP_TOKEN (never auto-generated or
         exposed; if unset, bootstrap refuses rather than defaulting open);
      2. The matching bootstrap secret (constant-time comparison);
      3. Password proof for the authenticated account itself (actor.user).
    Concurrency safety: a singleton lock row (FOR UPDATE on Postgres) plus a
    primary-key marker `super_admin_bootstrap_completed` means two concurrent
    bootstrap requests can NEVER both commit a first Super Administrator.
    """
    configured = (getattr(settings, "admin_bootstrap_token", "") or "").strip()
    if not configured:
        raise HTTPException(
            status_code=503,
            detail="ADMIN_BOOTSTRAP_TOKEN is not configured on the server; controlled bootstrap is disabled.",
        )
    if not hmac.compare_digest(configured, body.bootstrap_token):
        raise HTTPException(status_code=403, detail="Invalid bootstrap token.")
    if actor.user.phone != body.phone.strip():
        raise HTTPException(status_code=403, detail="Bootstrap must run for the currently authenticated account.")

    user = (await db.execute(select(User).where(User.id == actor.user_id))).scalar_one()
    if not await verify_password_async(body.password, user.password_hash):
        raise HTTPException(status_code=400, detail="Password is incorrect.")

    lock_key = "super_admin_bootstrap_lock"
    lock_row = (await db.execute(
        select(AdminGovernanceMeta).where(AdminGovernanceMeta.key == lock_key).with_for_update()
    )).scalar_one_or_none()
    if lock_row is None:
        try:
            async with db.begin_nested():
                db.add(AdminGovernanceMeta(key=lock_key, value="singleton"))
                await db.flush()
        except IntegrityError:
            pass
        lock_row = (await db.execute(
            select(AdminGovernanceMeta).where(AdminGovernanceMeta.key == lock_key).with_for_update()
        )).scalar_one()

    done = (await db.execute(
        select(AdminGovernanceMeta).where(AdminGovernanceMeta.key == "super_admin_bootstrap_completed")
    )).scalar_one_or_none()
    existing_super = int((await db.execute(
        select(func.count(AdminUserRole.id))
        .join(AdminRole, AdminRole.id == AdminUserRole.role_id)
        .where(AdminRole.slug == SUPER_ADMIN_SLUG, AdminRole.is_active.is_(True))
    )).scalar() or 0)
    if done is not None or existing_super > 0:
        await db.rollback()
        raise HTTPException(
            status_code=409,
            detail="A Super Administrator already exists; controlled bootstrap is closed.",
        )

    role = (await db.execute(select(AdminRole).where(AdminRole.slug == SUPER_ADMIN_SLUG))).scalar_one()
    already = (await db.execute(
        select(AdminUserRole).where(AdminUserRole.user_id == user.id, AdminUserRole.role_id == role.id)
    )).scalar_one_or_none()
    before = {"is_admin": bool(user.is_admin), "had_super_role": already is not None}
    try:
        user.is_admin = True
        if already is None:
            db.add(AdminUserRole(user_id=user.id, role_id=role.id, assigned_by="bootstrap", assigned_at=None))
        await service.get_or_create_profile(db, user.id)
        db.add(AdminGovernanceMeta(key="super_admin_bootstrap_completed", value=user.id))
        await record_audit(
            db, user.id, "admin_superadmin_bootstrapped", "user", user.id,
            detail="Controlled initial Super Administrator bootstrap completed",
            ip_address=actor.ip_address or None, before=before, after={"is_admin": True, "role": SUPER_ADMIN_SLUG},
        )
        await db.commit()
    except IntegrityError as exc:
        # A concurrent winner inserted the role/marker first; the unique
        # constraints guarantee only one Super Administrator bootstrap commits.
        await db.rollback()
        raise HTTPException(status_code=409, detail="Super Administrator bootstrap has already completed.") from exc
    return {
        "ok": True, "user_id": user.id, "role": SUPER_ADMIN_SLUG,
        "next_step": "enroll_mfa", "mfa_enrollment_required": True,
    }


class PasswordIn(_Strict):
    password: str = Field(min_length=1, max_length=128)


class MfaCodeIn(_Strict):
    code: str = Field(min_length=4, max_length=32)


class ReauthIn(_Strict):
    password: str = Field(min_length=1, max_length=128)
    code: str = Field(min_length=4, max_length=32)


class ReasonOnlyIn(_Strict):
    reason: Optional[str] = Field(default=None, max_length=500)


@auth_router.post("/mfa/enroll/start")
async def mfa_enroll_start(body: PasswordIn, actor: AdminActor = Depends(require_admin_actor), db: AsyncSession = Depends(get_db)):
    return await service.start_totp_enrollment(db, actor, body.password)


@auth_router.post("/mfa/enroll/verify")
async def mfa_enroll_verify(body: MfaCodeIn, actor: AdminActor = Depends(require_admin_actor), db: AsyncSession = Depends(get_db)):
    return await service.verify_totp_enrollment(db, actor, body.code)


@auth_router.post("/mfa/verify")
async def mfa_verify(body: MfaCodeIn, actor: AdminActor = Depends(require_admin_actor), db: AsyncSession = Depends(get_db)):
    return await service.verify_session_mfa(db, actor, body.code)


@auth_router.post("/mfa/recovery-codes")
async def mfa_recovery_codes(body: PasswordIn, actor: AdminActor = Depends(require_actor_reauth), db: AsyncSession = Depends(get_db)):
    return await service.regenerate_recovery_codes(db, actor, body.password)


@auth_router.post("/reauth")
async def reauth(body: ReauthIn, actor: AdminActor = Depends(require_admin_actor), db: AsyncSession = Depends(get_db)):
    return await service.reauthenticate_admin(db, actor, body.password, body.code)


@auth_router.get("/sessions")
async def my_sessions(actor: AdminActor = Depends(require_admin_actor), db: AsyncSession = Depends(get_db)):
    # Any signed-in administrator may see their own devices/sessions, even
    # under a custom role without can_admin_summary.
    return await service.list_own_sessions(db, actor)


@auth_router.post("/sessions/{session_id}/revoke")
async def revoke_my_session(
    session_id: str, body: Optional[ReasonOnlyIn] = None,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    # Revoking one's own current session is simply signing out and is always
    # allowed. Revoking a *different* device requires MFA-verified session so
    # a password-only token cannot kick the legitimate user's verified device.
    if session_id != actor.session_id and not actor.session.mfa_verified_at:
        raise HTTPException(
            status_code=403, detail="Multi-factor verification is required to sign out other devices.",
            headers={"X-Error-Code": "MFA_REQUIRED"},
        )
    return await service.revoke_session(db, actor, session_id, allow_other_user=False, reason=(body.reason if body else "") or "")


# ── Governance: administrators, roles, assignments ──────────────────────────

@gov_router.get("/administrators")
async def list_administrators(
    search: Optional[str] = Query(None, max_length=100),
    limit: int = Query(100, ge=1, le=200),
    offset: int = Query(0, ge=0),
    _actor: AdminActor = Depends(require_actor_permission(Permission.VIEW_ADMINISTRATORS, Permission.PROMOTE_ADMIN, any_of=True)),
    db: AsyncSession = Depends(get_db),
):
    return await service.admin_directory(db, search=search, limit=limit, offset=offset)


@gov_router.get("/permissions-catalog")
async def permission_catalog(
    _actor: AdminActor = Depends(require_actor_permission(Permission.VIEW_ADMINISTRATORS, Permission.PROMOTE_ADMIN, any_of=True)),
):
    return {
        "permissions": [
            {"value": p.value, "name": p.name}
            for p in sorted(Permission, key=lambda item: item.value)
            if p.value.startswith("can_")
        ]
    }


@gov_router.get("/roles")
async def list_roles(
    _actor: AdminActor = Depends(require_actor_permission(Permission.VIEW_ADMINISTRATORS, Permission.PROMOTE_ADMIN, any_of=True)),
    db: AsyncSession = Depends(get_db),
):
    items = await service.roles_with_permissions(db)
    return {"items": items, "total": len(items)}


class RoleSaveIn(_Strict):
    role_id: Optional[str] = None
    slug: Optional[str] = Field(default=None, max_length=64)
    name: str = Field(min_length=1, max_length=120)
    description: Optional[str] = Field(default=None, max_length=500)
    permissions: list[str] = Field(default_factory=list, max_length=120)
    is_active: bool = True
    reason: str = Field(min_length=3, max_length=500)


@gov_router.post("/roles", status_code=202)
async def save_role(body: RoleSaveIn, response: Response, actor: AdminActor = Depends(require_actor_permission(Permission.PROMOTE_ADMIN, reauth=True)), db: AsyncSession = Depends(get_db)):
    payload = body.model_dump(exclude={"reason"})
    row = await stage_approval(
        db, action_type="admin.role_save",
        target_id=body.role_id or body.slug, payload=payload, reason=body.reason, actor=actor,
    )
    response.status_code = 202
    await db.commit()
    return approval_pending_body(row)


class RoleAssignIn(_Strict):
    role_ids: list[str] = Field(default_factory=list, max_length=50)
    reason: str = Field(min_length=3, max_length=500)


@gov_router.post("/users/{user_id}/roles", status_code=202)
async def assign_user_roles(user_id: str, body: RoleAssignIn, response: Response, actor: AdminActor = Depends(require_actor_permission(Permission.PROMOTE_ADMIN, reauth=True)), db: AsyncSession = Depends(get_db)):
    target = (await db.execute(select(User).where(User.id == user_id))).scalar_one_or_none()
    if target is None:
        raise HTTPException(status_code=404, detail="User not found")
    if not target.is_admin:
        raise HTTPException(status_code=409, detail="Promote this user to administrator before assigning admin roles.")
    row = await stage_approval(
        db, action_type="admin.roles_assign", target_id=user_id,
        payload={"user_id": user_id, "role_ids": body.role_ids}, reason=body.reason, actor=actor,
    )
    response.status_code = 202
    await db.commit()
    return approval_pending_body(row)


class DirectPermissionsIn(_Strict):
    permissions: list[str] = Field(default_factory=list, max_length=120)
    mode: Literal["set", "add", "remove"] = "set"
    reason: str = Field(min_length=3, max_length=500)


@gov_router.post("/users/{user_id}/permissions", status_code=202)
async def assign_user_permissions(user_id: str, body: DirectPermissionsIn, response: Response, actor: AdminActor = Depends(require_actor_permission(Permission.PROMOTE_ADMIN, reauth=True)), db: AsyncSession = Depends(get_db)):
    row = await stage_approval(
        db, action_type="admin.permissions_assign", target_id=user_id,
        payload={"user_id": user_id, "permissions": body.permissions, "mode": body.mode},
        reason=body.reason, actor=actor,
    )
    response.status_code = 202
    await db.commit()
    return approval_pending_body(row)


class MassRestrictIn(_Strict):
    user_ids: list[str] = Field(min_length=1, max_length=500)
    action: Literal["restrict", "suspend"]
    duration: Optional[Literal["24h", "7d", "30d", "permanent"]] = None
    expected_versions: Optional[dict[str, int]] = None
    reason: str = Field(min_length=3, max_length=500)


@gov_router.post("/mass-restrictions", status_code=202)
async def mass_restrict_users(body: MassRestrictIn, response: Response, actor: AdminActor = Depends(require_actor_permission(Permission.MANAGE_ACCOUNT_STATUS, reauth=True)), db: AsyncSession = Depends(get_db)):
    if body.action == "suspend" and not body.duration:
        raise HTTPException(status_code=422, detail="Suspend requires a duration.")
    payload = {
        "user_ids": body.user_ids, "action": body.action, "duration": body.duration,
        "expected_versions": body.expected_versions,
    }
    row = await stage_approval(
        db, action_type="users.mass_restrict", target_id="mass",
        payload=payload, reason=body.reason, actor=actor,
    )
    response.status_code = 202
    await db.commit()
    return approval_pending_body(row)


# ── Security configuration (server-owned policy, never env/secrets) ──────────

@gov_router.get("/security-settings")
async def get_security_settings(_actor: AdminActor = Depends(require_actor_permission(Permission.MANAGE_SECURITY_CONFIG, Permission.PROMOTE_ADMIN, any_of=True)), db: AsyncSession = Depends(get_db)):
    from api.core.admin_security import get_security_settings
    row = await get_security_settings(db)
    await db.commit()
    return {
        "settings": {
            "idle_timeout_seconds": row.idle_timeout_seconds,
            "reauth_window_seconds": row.reauth_window_seconds,
            "session_mfa_max_age_seconds": row.session_mfa_max_age_seconds,
            "two_person_broadcast_threshold": row.two_person_broadcast_threshold,
            "approval_ttl_seconds": row.approval_ttl_seconds,
        },
        "updated_at": row.updated_at.isoformat() + "Z" if row.updated_at else None,
        "updated_by": row.updated_by,
        "note": "Server-owned security policy bounds. Secrets, API credentials and environment variables are never exposed or editable here.",
    }


class SecuritySettingsIn(_Strict):
    idle_timeout_seconds: Optional[int] = None
    reauth_window_seconds: Optional[int] = None
    session_mfa_max_age_seconds: Optional[int] = None
    two_person_broadcast_threshold: Optional[int] = None
    approval_ttl_seconds: Optional[int] = None
    reason: str = Field(min_length=3, max_length=500)


@gov_router.post("/security-settings", status_code=202)
async def update_security_settings(body: SecuritySettingsIn, response: Response, actor: AdminActor = Depends(require_actor_permission(Permission.MANAGE_SECURITY_CONFIG, reauth=True)), db: AsyncSession = Depends(get_db)):
    payload = body.model_dump(exclude={"reason"}, exclude_none=True)
    if not payload:
        raise HTTPException(status_code=422, detail="Provide at least one security setting to update.")
    row = await stage_approval(
        db, action_type="security.config", target_id="1",
        payload=payload, reason=body.reason, actor=actor,
    )
    response.status_code = 202
    await db.commit()
    return approval_pending_body(row)


# ── Two-person approvals queue ───────────────────────────────────────────────

@gov_router.get("/approvals")
async def list_approvals(
    status: Optional[str] = Query(None),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    """Permission-aware approval queue: Super Admins see all; other approvers
    see only requests whose underlying capability they themselves hold, plus
    their own requests."""
    if not actor.session.mfa_verified_at:
        raise HTTPException(status_code=403, detail="Multi-factor authentication verification is required.")
    viewable_types = [
        at for at, spec in SPECS.items() if actor.has_permission(spec.required_permission)
    ]
    is_governance_manager = actor.has_permission(Permission.PROMOTE_ADMIN)
    if not is_governance_manager and not viewable_types:
        raise HTTPException(status_code=403, detail="Missing permission to review approvals")

    conditions = []
    if not is_governance_manager:
        conditions.append(or_(
            AdminApprovalRequest.action_type.in_(viewable_types),
            AdminApprovalRequest.requested_by_id == actor.user_id,
        ))
    if status and status != "all":
        if status not in ("pending", "executed", "rejected", "cancelled", "expired", "failed"):
            raise HTTPException(status_code=422, detail="Invalid approval status")
        conditions.append(AdminApprovalRequest.status == status)

    total = int((await db.execute(select(func.count(AdminApprovalRequest.id)).where(*conditions))).scalar() or 0)
    rows = (await db.execute(
        select(AdminApprovalRequest).where(*conditions)
        .order_by(AdminApprovalRequest.requested_at.desc()).limit(limit).offset(offset)
    )).scalars().all()
    ids = {r.requested_by_id for r in rows} | {r.decided_by_id for r in rows if r.decided_by_id}
    names = {}
    if ids:
        names = dict((await db.execute(select(User.id, User.name).where(User.id.in_(list(ids))))).all())
    return {
        "items": [serialize_approval(r, names=names) for r in rows],
        "total": total, "limit": limit, "offset": offset,
    }


class DecisionIn(_Strict):
    reason: Optional[str] = Field(default=None, max_length=500)


@gov_router.post("/approvals/{approval_id}/approve")
async def approve_endpoint(
    approval_id: str, body: Optional[DecisionIn] = None,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    if not actor.session.mfa_verified_at:
        raise HTTPException(status_code=403, detail="Multi-factor authentication verification is required.", headers={"X-Error-Code": "MFA_REQUIRED"})
    payload, _replayed = await approve_and_execute(
        db, approval_id=approval_id, actor=actor, reason=(body.reason if body else "") or "",
    )
    return payload


@gov_router.post("/approvals/{approval_id}/reject")
async def reject_endpoint(
    approval_id: str, body: DecisionIn,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    if not actor.session.mfa_verified_at:
        raise HTTPException(status_code=403, detail="Multi-factor authentication verification is required.")
    row = await reject_approval(db, approval_id=approval_id, actor=actor, reason=body.reason or "", cancel=False)
    names = {}
    u = (await db.execute(select(User.name).where(User.id == row.requested_by_id))).scalar_one_or_none()
    names[row.requested_by_id] = u
    return {"ok": True, "approval": serialize_approval(row, names=names)}


@gov_router.post("/approvals/{approval_id}/cancel")
async def cancel_endpoint(
    approval_id: str, body: Optional[DecisionIn] = None,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    if not actor.session.mfa_verified_at:
        raise HTTPException(status_code=403, detail="Multi-factor authentication verification is required.")
    row = await reject_approval(db, approval_id=approval_id, actor=actor, reason=(body.reason if body else "") or "", cancel=True)
    return {"ok": True, "approval": serialize_approval(row)}


# ── Governance-wide administrator session revocation ─────────────────────────

@gov_router.post("/users/{user_id}/revoke-sessions")
async def revoke_target_admin_sessions(
    user_id: str, body: ReasonOnlyIn,
    actor: AdminActor = Depends(require_actor_permission(Permission.PROMOTE_ADMIN, Permission.MANAGE_SECURITY_CONFIG, reauth=True, any_of=True)),
    db: AsyncSession = Depends(get_db),
):
    target = (await db.execute(select(User).where(User.id == user_id))).scalar_one_or_none()
    if target is None:
        raise HTTPException(status_code=404, detail="User not found")
    from api.core.admin_security import revoke_user_admin_sessions
    ended = await revoke_user_admin_sessions(db, user_id, reason="revoked")
    await record_audit(
        db, actor.user_id, "admin_user_sessions_revoked", "user", user_id,
        detail=(body.reason or "Security revocation of administrator sessions")[:500],
        ip_address=actor.ip_address or None, after={"ended_sessions": ended},
    )
    await db.commit()
    return {"ok": True, "user_id": user_id, "ended_sessions": ended}


# ── Phase 3: settings (preferences, account, platform config, notifications) ──

from api.models.admin_preferences import AdminUserPreference  # noqa: E402


class UiPreferencesIn(_Strict):
    density: Optional[Literal["comfortable", "compact"]] = None
    reduce_motion: Optional[bool] = None
    show_assistant_prompts: Optional[bool] = None


def _ui_prefs_dict(row: Optional[AdminUserPreference]) -> dict:
    return {
        "preferences": {
            "density": row.density if row and row.density in ("comfortable", "compact") else "comfortable",
            "reduce_motion": bool(row.reduce_motion) if row else False,
            "show_assistant_prompts": bool(row.show_assistant_prompts) if row else True,
        },
        "updated_at": row.updated_at.isoformat() + "Z" if row and row.updated_at else None,
    }


@gov_router.get("/preferences")
async def get_ui_preferences(
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    row = await db.get(AdminUserPreference, actor.user_id)
    return _ui_prefs_dict(row)


@gov_router.post("/preferences")
async def save_ui_preferences(
    body: UiPreferencesIn,
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    changes = body.model_dump(exclude_none=True)
    if not changes:
        raise HTTPException(status_code=422, detail="Provide at least one preference to update.")
    row = await db.get(AdminUserPreference, actor.user_id, with_for_update=True)
    if row is None:
        row = AdminUserPreference(
            user_id=actor.user_id,
            density="comfortable",
            reduce_motion=False,
            show_assistant_prompts=True,
        )
        db.add(row)
    changed = {}
    for key, value in changes.items():
        if getattr(row, key) != value:
            changed[key] = value
            setattr(row, key, value)
    row.updated_at = datetime.utcnow()
    if changed:
        await record_audit(
            db, actor.user_id, "admin_ui_preferences_updated", "admin_user", actor.user_id,
            detail=f"fields={','.join(sorted(changed))}",
        )
    await db.commit()
    await db.refresh(row)
    return _ui_prefs_dict(row)


class AdminProfileIn(_Strict):
    display_name: str = Field(min_length=2, max_length=80)


@gov_router.post("/profile")
async def update_own_admin_profile(
    body: AdminProfileIn,
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    name = " ".join(body.display_name.split())
    if len(name) < 2 or any(ord(ch) < 32 for ch in name):
        raise HTTPException(status_code=422, detail="Display name must be 2 to 80 printable characters.")
    user = await db.get(User, actor.user_id, with_for_update=True)
    if user is None:
        raise HTTPException(status_code=404, detail="Account not found")
    previous = user.name
    if previous != name:
        user.name = name
        await record_audit(
            db, actor.user_id, "admin_profile_updated", "admin_user", actor.user_id,
            detail=f"display_name changed ({len(name)} chars)",
        )
        await db.commit()
    return {"user_id": actor.user_id, "display_name": user.name, "updated": previous != name}


@gov_router.get("/platform-config")
async def read_platform_config(
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
):
    """Non-secret, server-owned configuration facts.

    Values come from the process's already-loaded settings object. Secrets,
    tokens, passwords, private keys and DSNs are never included; editing an
    arbitrary environment variable from the browser is deliberately impossible.
    """
    from api.core import web_push

    facts = [
        {"key": "environment", "label": "Environment", "group": "Deployment", "value": str(settings.env), "kind": "text"},
        {"key": "mpesa_env", "label": "M-Pesa environment", "group": "Payments", "value": str(settings.mpesa_env), "kind": "text"},
        {"key": "zetupay_enabled", "label": "ZetuPay enabled", "group": "Payments", "value": bool(settings.zetupay_enabled), "kind": "bool"},
        {"key": "econfirm_configured", "label": "E-Confirm API key configured", "group": "Payments", "value": bool(settings.econfirm_api_key), "kind": "bool"},
        {"key": "redis_enabled", "label": "Redis enabled", "group": "Infrastructure", "value": bool(settings.redis_enabled), "kind": "bool"},
        {"key": "max_request_body_mb", "label": "Max request body (MB)", "group": "Infrastructure", "value": int(settings.max_request_body_mb), "kind": "number"},
        {"key": "email_enabled", "label": "Email delivery enabled", "group": "Communications", "value": bool(settings.email_enabled), "kind": "bool"},
        {"key": "sms_configured", "label": "SMS provider configured", "group": "Communications", "value": bool(settings.texin_api_key), "kind": "bool"},
        {"key": "web_push_enabled", "label": "Browser Web Push enabled", "group": "Communications", "value": bool(settings.web_push_enabled and web_push.available()), "kind": "bool"},
        {"key": "admin_reports_enabled", "label": "Scheduled founder reports enabled", "group": "Intelligence", "value": bool(settings.admin_reports_enabled), "kind": "bool"},
        {"key": "admin_zeno_enabled", "label": "Jarvis Mode (LLM investigations) enabled", "group": "Intelligence", "value": bool(settings.admin_zeno_enabled), "kind": "bool"},
        {"key": "zeno_model", "label": "Zeno model identifier (non-secret)", "group": "Intelligence", "value": str(settings.openrouter_model), "kind": "text"},
    ]
    return {
        "server_controlled": True,
        "editable_here": False,
        "generated_at": datetime.utcnow().isoformat() + "Z",
        "note": "Server-owned configuration is read-only in the dashboard. Change values in the deployment environment and redeploy; secrets are never returned.",
        "facts": facts,
    }


class NotificationPreferencesIn(_Strict):
    order_sms: Optional[bool] = None
    message_reminder_sms: Optional[bool] = None
    browser_push: Optional[bool] = None
    marketing_sms: Optional[bool] = None
    marketing_email: Optional[bool] = None
    announcement_email: Optional[bool] = None


async def _admin_notification_view(db: AsyncSession, user_id: str, session_id: str) -> dict:
    from api.core import notification_preferences as prefs
    from api.core import web_push
    from api.models.notification import WebPushSubscription

    row = await prefs.load(db, user_id)
    browsers = (await db.execute(
        select(WebPushSubscription).where(
            WebPushSubscription.user_id == user_id,
            WebPushSubscription.revoked_at.is_(None),
        ).order_by(WebPushSubscription.created_at.desc()).limit(50)
    )).scalars().all()
    return {
        "preferences": prefs.view(row),
        "browsers": [
            {
                "id": b.id,
                "label": b.label or "A browser",
                "created_at": b.created_at.isoformat() + "Z" if b.created_at else None,
                "last_notified_at": b.last_success_at.isoformat() + "Z" if b.last_success_at else None,
                "this_session": bool(session_id) and b.session_id == session_id,
            }
            for b in browsers
        ],
        "web_push": {"available": bool(settings.web_push_enabled and web_push.available())},
        "marketing_defaults": prefs.DEFAULTS["marketing_sms"] is False and prefs.DEFAULTS["marketing_email"] is False,
    }


@gov_router.get("/notification-preferences")
async def get_admin_notification_preferences(
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await _admin_notification_view(db, actor.user_id, actor.session_id)


@gov_router.post("/notification-preferences")
async def update_admin_notification_preferences(
    body: NotificationPreferencesIn,
    actor: AdminActor = Depends(require_actor_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    from api.core import notification_outbox as outbox
    from api.core import notification_preferences as prefs

    changes = {k: v for k, v in body.model_dump().items() if v is not None}
    if not changes:
        raise HTTPException(status_code=422, detail="Provide at least one notification preference to update.")
    # set_many writes append-only consent events and commits its own transaction;
    # call it before any session-local work so nothing unrelated is committed with it.
    await prefs.set_many(db, actor.user_id, changes, source="settings")
    if changes.get(prefs.BROWSER_PUSH) is False:
        await outbox.revoke_subscriptions(db, "turned_off", user_id=actor.user_id)
    await record_audit(
        db, actor.user_id, "admin_notification_preferences_updated", "admin_user", actor.user_id,
        detail="fields=" + ",".join(sorted(changes)),
    )
    await db.commit()
    return await _admin_notification_view(db, actor.user_id, actor.session_id)
