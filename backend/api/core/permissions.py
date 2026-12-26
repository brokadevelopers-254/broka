"""BROKA - Fine-Grained Permission System & Persistent Admin RBAC.

Ordinary (non-admin) user permissions are unchanged: capability flags for
listings, deals, disputes and Zeno, narrowed by trust score and account
restriction. Flutter clients and public APIs see no change here.

Administrators are different:
  * `users.is_admin` gates whether the account may enter `/admin` at all.
  * WHICH permissions an administrator holds are resolved from the database
    on EVERY request (active AdminRole assignments plus direct individual
    AdminUserPermission grants). There is no in-memory role cache, so a
    revocation or role change takes effect on the very next API call from
    any worker, and revoking `is_admin` refuses `/admin` immediately.
  * An `is_admin=True` row with no assigned roles and no direct grants has
    NO admin capabilities. Roles are never auto-assigned by `require_permission`
    or `get_user_permissions`; they come from migration backfill, the
    controlled one-time bootstrap, or an approved administrator assignment.
"""
from __future__ import annotations

import enum
import logging
from fastapi import Depends, HTTPException, status
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy import select

from api.database import get_db, User
from api.security import get_current_user

logger = logging.getLogger(__name__)


# ── Permission Flags ──────────────────────────────────────────────────────────

class Permission(str, enum.Enum):
    # Listings
    CREATE_LISTING        = "can_create_listing"
    EDIT_OWN_LISTING      = "can_edit_own_listing"
    DELETE_OWN_LISTING    = "can_delete_own_listing"
    BOOST_LISTING         = "can_boost_listing"

    # Deals & Escrow
    FINALIZE_DEAL         = "can_finalize_deal"
    CONFIRM_DELIVERY      = "can_confirm_delivery"
    RELEASE_ESCROW        = "can_release_escrow"

    # Disputes
    OPEN_DISPUTE          = "can_open_dispute"
    RESOLVE_DISPUTE       = "can_resolve_dispute"
    VIEW_DISPUTE          = "can_view_dispute"

    # Reviews
    SUBMIT_REVIEW         = "can_submit_review"

    # Verification
    PURCHASE_VERIFICATION = "can_purchase_verification"

    # Admin (existing capability strings — never renamed; clients and DB rows use them)
    ADMIN_SUMMARY         = "can_admin_summary"
    MANAGE_USERS          = "can_manage_users"
    # Restricting, suspending and reinstating accounts (api/domains/admin/
    # moderation.py). Separate from MANAGE_USERS so it can be narrowed later
    # without touching flagging or the directory.
    MANAGE_ACCOUNT_STATUS = "can_manage_account_status"
    VERIFY_USER           = "can_verify_user"
    PROMOTE_ADMIN         = "can_promote_admin"
    VIEW_TRANSACTIONS     = "can_view_transactions"
    VIEW_ALL_DISPUTES     = "can_view_all_disputes"
    OVERRIDE_ESCROW       = "can_override_escrow"
    VIEW_COMMUNICATIONS   = "can_view_communications"
    MANAGE_COMMUNICATIONS = "can_manage_communications"
    VIEW_FEEDBACK         = "can_view_feedback"
    MANAGE_FEEDBACK       = "can_manage_feedback"
    MANAGE_COSTS          = "can_manage_costs"
    MANAGE_ESCROW_PROVIDERS = "can_manage_escrow_providers"
    SEND_ADMIN_EMAIL      = "can_send_admin_email"
    SEND_ADMIN_NOTIFICATIONS = "can_send_admin_notifications"

    # Admin granular capabilities (RBAC separation: read vs moderate, draft vs approve)
    VIEW_USERS            = "can_view_admin_users"
    VIEW_LISTINGS         = "can_view_admin_listings"
    MODERATE_LISTINGS     = "can_moderate_admin_listings"
    MANAGE_FEATURED       = "can_manage_featured_listings"
    VIEW_STORES           = "can_view_admin_stores"
    MANAGE_STORES         = "can_manage_admin_stores"
    VIEW_ORDERS           = "can_view_store_orders_admin"
    INVESTIGATE_ORDERS    = "can_investigate_store_orders_admin"
    VIEW_ORDER_CONVERSATIONS = "can_view_order_conversations_admin"
    VIEW_FINANCIAL_RECORDS = "can_view_financial_records"
    MANAGE_FINANCIAL_CONFIG = "can_manage_financial_config"
    VIEW_ESCROW_PROVIDERS = "can_view_escrow_providers"
    APPROVE_ESCROW_PROVIDERS = "can_approve_escrow_providers"
    VIEW_AUDIT_LOGS       = "can_view_admin_audit_logs"
    VIEW_ADMINISTRATORS   = "can_view_administrators"
    MANAGE_SECURITY_CONFIG = "can_manage_security_config"
    VIEW_BROADCASTS       = "can_view_admin_broadcasts"
    MANAGE_NOTIFICATION_SENDERS = "can_manage_notification_senders"
    USE_ADMIN_ZENO        = "can_use_admin_zeno"
    MANAGE_REPORTS        = "can_manage_admin_reports"

    # AI
    USE_AI_BROKER         = "can_use_ai_broker"
    USE_AI_DISPUTE        = "can_use_ai_dispute"


# Admin-scoped capability strings (never granted to ordinary users).
_ADMIN_ONLY_FLAGS = {
    Permission.ADMIN_SUMMARY, Permission.MANAGE_USERS, Permission.MANAGE_ACCOUNT_STATUS,
    Permission.VERIFY_USER, Permission.PROMOTE_ADMIN, Permission.VIEW_TRANSACTIONS,
    Permission.VIEW_ALL_DISPUTES, Permission.OVERRIDE_ESCROW, Permission.VIEW_COMMUNICATIONS,
    Permission.MANAGE_COMMUNICATIONS, Permission.VIEW_FEEDBACK, Permission.MANAGE_FEEDBACK,
    Permission.MANAGE_COSTS, Permission.MANAGE_ESCROW_PROVIDERS, Permission.SEND_ADMIN_EMAIL,
    Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_USERS, Permission.VIEW_LISTINGS,
    Permission.MODERATE_LISTINGS, Permission.MANAGE_FEATURED, Permission.VIEW_STORES,
    Permission.MANAGE_STORES, Permission.VIEW_ORDERS, Permission.INVESTIGATE_ORDERS,
    Permission.VIEW_ORDER_CONVERSATIONS, Permission.VIEW_FINANCIAL_RECORDS,
    Permission.MANAGE_FINANCIAL_CONFIG, Permission.VIEW_ESCROW_PROVIDERS,
    Permission.APPROVE_ESCROW_PROVIDERS, Permission.VIEW_AUDIT_LOGS, Permission.VIEW_ADMINISTRATORS,
    Permission.MANAGE_SECURITY_CONFIG, Permission.VIEW_BROADCASTS,
    Permission.MANAGE_NOTIFICATION_SENDERS, Permission.USE_ADMIN_ZENO,
    Permission.MANAGE_REPORTS, Permission.RELEASE_ESCROW, Permission.RESOLVE_DISPUTE,
}


# ── Role → Permission mapping (ordinary accounts only) ────────────────────────

_USER_PERMISSIONS: set[Permission] = {
    Permission.CREATE_LISTING,
    Permission.EDIT_OWN_LISTING,
    Permission.DELETE_OWN_LISTING,
    Permission.BOOST_LISTING,
    Permission.FINALIZE_DEAL,
    Permission.CONFIRM_DELIVERY,
    Permission.OPEN_DISPUTE,
    Permission.VIEW_DISPUTE,
    Permission.SUBMIT_REVIEW,
    Permission.PURCHASE_VERIFICATION,
    Permission.USE_AI_BROKER,
    Permission.USE_AI_DISPUTE,
}

# Retained as the catalogue of permissions Super Admin holds (and the set
# `is_admin` implies only where explicitly attached to the Super Admin role).
# Effective permissions for a specific admin NEVER come from this constant —
# they are read from admin_user_roles / admin_role_permissions /
# admin_user_permissions per request.
_ADMIN_PERMISSIONS: set[Permission] = _USER_PERMISSIONS | _ADMIN_ONLY_FLAGS
SUPER_ADMIN_PERMISSIONS: frozenset[str] = frozenset(p.value for p in _ADMIN_PERMISSIONS)

_ADMIN_PERMISSION_VALUES: frozenset[str] = frozenset(
    p.value for p in Permission if p in _ADMIN_ONLY_FLAGS
)

# Permissions blocked for suspended/fraud-flagged users
_SUSPENDED_BLOCKED: set[Permission] = {
    Permission.CREATE_LISTING,
    Permission.FINALIZE_DEAL,
    Permission.BOOST_LISTING,
    Permission.PURCHASE_VERIFICATION,
}

_VALID_PERMISSION_VALUES = frozenset(p.value for p in Permission)


async def get_effective_admin_permission_values(db: AsyncSession, user_id: str) -> frozenset[str]:
    """Read an administrator's effective permission strings fresh from the DB.

    Active roles assigned to the user (union of their role permissions) plus
    individual grants. Individual grants are additive only — to remove a
    capability you unassign the role or revoke the grant, so there is never
    a hidden deny override contradicting what an administrator screen shows.
    """
    from api.models.admin_governance import (
        AdminRole, AdminRolePermission, AdminUserPermission, AdminUserRole,
    )

    role_rows = await db.execute(
        select(AdminRolePermission.permission)
        .select_from(AdminUserRole)
        .join(AdminRole, AdminRole.id == AdminUserRole.role_id)
        .join(AdminRolePermission, AdminRolePermission.role_id == AdminRole.id)
        .where(AdminUserRole.user_id == user_id, AdminRole.is_active.is_(True))
    )
    direct_rows = await db.execute(
        select(AdminUserPermission.permission).where(AdminUserPermission.user_id == user_id)
    )
    return frozenset(row[0] for row in role_rows.all()) | frozenset(row[0] for row in direct_rows.all())


async def get_effective_admin_permissions(db: AsyncSession, user_id: str) -> set[Permission]:
    values = await get_effective_admin_permission_values(db, user_id)
    return {Permission(v) for v in values if v in _VALID_PERMISSION_VALUES}


def get_user_permissions(user: User) -> set[Permission]:
    """Synchronous permission view for a loaded user object.

    For administrators, `_load_user` / `attach_effective_permissions` sets
    `_effective_permissions` from the database on the instance, and callers
    in the same request (Zeno tool registry, report builder) receive exactly
    that admin's permissions. Never grants admin flags to an object that has
    not been resolved in the database.
    """
    resolved = getattr(user, "_effective_permissions", None)
    if resolved is not None:
        return set(resolved)
    if not user.is_admin:
        perms = _USER_PERMISSIONS.copy()
    else:
        # An admin User not loaded through _load_user has no resolved grants;
        # never fall back to the full administrator set.
        perms = set()
    trust_score = getattr(user, "trust_score", 100)
    if trust_score is not None and trust_score < 20:
        perms -= _SUSPENDED_BLOCKED
    if getattr(user, "account_status", "active") == "restricted":
        perms -= _SUSPENDED_BLOCKED
    return perms


def attach_effective_permissions(user: User, values: frozenset[str]) -> None:
    user._effective_permissions = {Permission(v) for v in values if v in _VALID_PERMISSION_VALUES}


# ── FastAPI Dependencies ───────────────────────────────────────────────────────

async def _load_user(
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
) -> User:
    result = await db.execute(select(User).where(User.id == current_user["id"]))
    user = result.scalar_one_or_none()
    if not user:
        raise HTTPException(status_code=status.HTTP_401_UNAUTHORIZED, detail="User not found")
    if user.is_admin:
        values = await get_effective_admin_permission_values(db, user.id)
        attach_effective_permissions(user, values)
    return user


async def _has_admin_capability(db: AsyncSession, user: User, perm_value: str) -> bool:
    if not user.is_admin:
        return False
    # Use instance-attached resolution when _load_user already read it this request.
    resolved = getattr(user, "_effective_permissions", None)
    if resolved is not None:
        return any(p.value == perm_value for p in resolved)
    values = await get_effective_admin_permission_values(db, user.id)
    attach_effective_permissions(user, values)
    return perm_value in values


def require_permission(perm: Permission):
    """Dependency factory: raises 403 if user lacks the given permission.

    Admin-scoped capabilities additionally require `is_admin=True` and read
    grants from persistent roles/direct permissions, never from a static set.
    """
    async def _check(
        user: User = Depends(_load_user),
        db: AsyncSession = Depends(get_db),
    ) -> User:
        if perm in _ADMIN_ONLY_FLAGS:
            ok = await _has_admin_capability(db, user, perm.value)
        else:
            ok = perm in get_user_permissions(user)
        if not ok:
            raise HTTPException(
                status_code=status.HTTP_403_FORBIDDEN,
                detail=f"Missing permission: {perm.value}",
            )
        return user
    _check.__name__ = f"require_{perm.value}"
    return _check


def require_any_permission(*perms: Permission):
    """Dependency factory: passes if the caller holds at least one listed capability.

    Used where a legacy manage permission implies its read view (e.g. an admin
    with MANAGE_ESCROW_PROVIDERS can read the directory guarded by
    VIEW_ESCROW_PROVIDERS too), without giving every ADMIN_SUMMARY holder
    access to stores, audit logs or financial records.
    """
    async def _check(
        user: User = Depends(_load_user),
        db: AsyncSession = Depends(get_db),
    ) -> User:
        for perm in perms:
            if perm in _ADMIN_ONLY_FLAGS:
                ok = await _has_admin_capability(db, user, perm.value)
            else:
                ok = perm in get_user_permissions(user)
            if ok:
                return user
        wanted = ", ".join(p.value for p in perms)
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail=f"Missing permission: {wanted}",
        )
    _check.__name__ = "require_any_" + "_".join(p.value for p in perms)[:80]
    return _check


async def require_admin(
    user: User = Depends(_load_user),
) -> User:
    """Dependency: raises 403 if the caller is not an admin."""
    if not user.is_admin:
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Admin access required",
        )
    return user
