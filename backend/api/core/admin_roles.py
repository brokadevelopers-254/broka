"""Built-in administrator roles, their default permissions, and safe seeding.

Default role matrix (all values are permission strings; super_admin is locked
to the full capability set so a misconfiguration cannot lock out governance):

  Capability / role                     Super  Ops   Trust  Finance  Comms  Analyst
  View platform analytics               Yes    Yes   Yes    Yes      Yes    Yes
  Manage stores                         Yes    Yes   Limited(view only)      No     No
  Moderate listings                     Yes    Yes   Yes    No       No     No (view only)
  Manage complaints                     Yes    Limited(view) Yes   No       No (view) No
  Suspend accounts                      Yes    Limited(flag/unflag only) Yes No  No     No
  View financial records                Yes    Limited(payments/deals only) No Yes(also view escrow directory) No Limited(aggregate analytics only)
  Send broadcasts                       Yes    No    No     No       Yes    No
  Manage administrators                 Yes    No    No     No       No     No
  Approve/suspend escrow providers      Yes    No    No     No(view) No     No (plus two-person approval)
  View audit logs                       Yes    No    No     No       No     No

Custom roles are created and permissions assigned through the governance API
(and two-person approval); nothing here hardcodes runtime checks to these six
slugs except protecting `super_admin` from removal of its own authority.
"""
from __future__ import annotations

from datetime import datetime
from typing import Iterable

from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.audit import record_audit
from api.core.permissions import Permission, SUPER_ADMIN_PERMISSIONS
from api.database import User
from api.models.admin_governance import (
    AdminGovernanceMeta,
    AdminRole,
    AdminRolePermission,
    AdminSecurityProfile,
    AdminSecuritySetting,
    AdminUserRole,
)

SUPER_ADMIN_SLUG = "super_admin"
RBAC_LEGACY_BACKFILL_KEY = "rbac_legacy_backfill_v1"

P = Permission


def _vals(*perms: Permission) -> frozenset[str]:
    return frozenset(p.value for p in perms)


_COMMON_ANALYTICS = _vals(P.ADMIN_SUMMARY, P.USE_ADMIN_ZENO)
_COMMS_VIEW = _vals(P.VIEW_COMMUNICATIONS)

BUILTIN_ROLES: tuple[dict, ...] = (
    {
        "slug": "super_admin",
        "name": "Super Administrator",
        "description": "Full platform governance, administrator management, security and financial controls.",
        "permissions": frozenset(SUPER_ADMIN_PERMISSIONS),
        "locked_permissions": True,
    },
    {
        "slug": "platform_operations",
        "name": "Platform Operations",
        "description": "Marketplace operations: shops, listing moderation, featured placements, order investigations, user flagging (no suspension or finance configuration).",
        "permissions": _COMMON_ANALYTICS | _COMMS_VIEW | _vals(
            P.MANAGE_USERS, P.VIEW_USERS,
            P.VIEW_STORES, P.MANAGE_STORES,
            P.VIEW_LISTINGS, P.MODERATE_LISTINGS, P.MANAGE_FEATURED,
            P.VIEW_ORDERS, P.INVESTIGATE_ORDERS,
            P.VIEW_TRANSACTIONS,
            P.VIEW_FEEDBACK,
            P.MANAGE_REPORTS,
        ),
        "locked_permissions": False,
    },
    {
        "slug": "trust_and_safety",
        "name": "Trust and Safety",
        "description": "User investigations and moderation, account restriction/suspension, listing moderation, complaints and disputes, store and order investigation (no store suspension or finance records).",
        "permissions": _COMMON_ANALYTICS | _vals(
            P.VIEW_USERS, P.MANAGE_USERS, P.MANAGE_ACCOUNT_STATUS, P.VERIFY_USER,
            P.VIEW_STORES,
            P.VIEW_LISTINGS, P.MODERATE_LISTINGS,
            P.VIEW_ALL_DISPUTES, P.VIEW_FEEDBACK, P.MANAGE_FEEDBACK,
            P.VIEW_ORDERS, P.INVESTIGATE_ORDERS,
        ),
        "locked_permissions": False,
    },
    {
        "slug": "finance_analyst",
        "name": "Finance Analyst",
        "description": "Read-only access to recognised revenue, payments, production costs, ledger/finance integrity and independent escrow provider information. Cannot edit cost ledgers or approve escrow providers.",
        "permissions": _COMMON_ANALYTICS | _vals(
            P.VIEW_FINANCIAL_RECORDS, P.VIEW_TRANSACTIONS, P.VIEW_ESCROW_PROVIDERS,
        ),
        "locked_permissions": False,
    },
    {
        "slug": "communications_manager",
        "name": "Communications Manager",
        "description": "Oversee service announcements, SMS/email/push broadcasts and delivery monitoring. Cannot approve sender identities, moderate users, or view financial records.",
        "permissions": _COMMON_ANALYTICS | _vals(
            P.VIEW_COMMUNICATIONS, P.MANAGE_COMMUNICATIONS,
            P.SEND_ADMIN_NOTIFICATIONS, P.SEND_ADMIN_EMAIL,
            P.VIEW_BROADCASTS, P.VIEW_FEEDBACK,
        ),
        "locked_permissions": False,
    },
    {
        "slug": "business_analyst",
        "name": "Business Analyst",
        "description": "Platform, marketplace and user intelligence, aggregate analytics and report building (sensitive exports audited). No write access to shops, listings, users or money.",
        "permissions": _COMMON_ANALYTICS | _vals(
            P.VIEW_USERS, P.VIEW_LISTINGS, P.MANAGE_REPORTS,
        ),
        "locked_permissions": False,
    },
)

BUILTIN_ROLE_MAP = {role["slug"]: role for role in BUILTIN_ROLES}
ALL_PERMISSION_VALUES: frozenset[str] = frozenset(p.value for p in Permission)


def validate_permission_names(values: Iterable[str]) -> list[str]:
    clean: list[str] = []
    for value in values:
        v = str(value).strip()
        if v not in ALL_PERMISSION_VALUES:
            raise ValueError(f"Unknown permission: {v}")
        if v not in clean:
            clean.append(v)
    return clean


async def seed_builtin_roles(db: AsyncSession) -> dict:
    """Idempotently create missing built-in roles and their initial permissions.

    Never resets permissions of an existing role: if an operator edits
    Platform Operations via governance approval, a deploy does not undo it.
    `super_admin` is the exception — its full grant set is re-asserted so a
    broken edit can never remove the last administrative capability.
    """
    created = 0
    result: dict[str, AdminRole] = {}
    for spec in BUILTIN_ROLES:
        role = (await db.execute(
            select(AdminRole).where(AdminRole.slug == spec["slug"])
        )).scalar_one_or_none()
        if role is None:
            role = AdminRole(
                slug=spec["slug"], name=spec["name"], description=spec["description"],
                is_system=True, is_active=True, created_by="system:seed",
            )
            db.add(role)
            await db.flush()
            for perm in sorted(spec["permissions"]):
                db.add(AdminRolePermission(role_id=role.id, permission=perm))
            created += 1
        elif spec.get("locked_permissions"):
            existing = set((await db.execute(
                select(AdminRolePermission.permission).where(AdminRolePermission.role_id == role.id)
            )).scalars().all())
            for perm in sorted(spec["permissions"] - existing):
                db.add(AdminRolePermission(role_id=role.id, permission=perm))
            if not role.is_active or role.name != spec["name"]:
                role.is_active = True
                role.name = spec["name"]
        result[role.slug] = role

    setting = (await db.execute(
        select(AdminSecuritySetting).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    if setting is None:
        db.add(AdminSecuritySetting(id=1))

    # Give every admin a security profile row (idle/MFA defaults); never touch
    # an existing profile's MFA secret or flags.
    admins = (await db.execute(select(User.id).where(User.is_admin.is_(True)))).scalars().all()
    profiles_added = 0
    for uid in admins:
        has_profile = (await db.execute(
            select(AdminSecurityProfile.user_id).where(AdminSecurityProfile.user_id == uid)
        )).scalar_one_or_none()
        if has_profile is None:
            db.add(AdminSecurityProfile(user_id=uid))
            profiles_added += 1

    await db.flush()
    return {"roles_created": created, "profiles_added": profiles_added, "roles": result}


async def backfill_legacy_admins_once(db: AsyncSession) -> int:
    """Preserve administrators that existed before RBAC by granting them super_admin once.

    Guarded by a persistent marker row in admin_governance_meta. After the
    marker commits, any account given `is_admin=True` (by a test, a script or
    a buggy insert) that was NOT assigned roles through governance has ZERO
    permissions — nobody gets super_admin silently by setting a boolean.
    """
    marker = (await db.execute(
        select(AdminGovernanceMeta).where(AdminGovernanceMeta.key == RBAC_LEGACY_BACKFILL_KEY)
    )).scalar_one_or_none()
    if marker is not None:
        return 0

    roles = {r.slug: r for r in (await db.execute(
        select(AdminRole).where(AdminRole.slug.in_(list(BUILTIN_ROLE_MAP)))
    )).scalars().all()}
    super_role = roles.get("super_admin")
    if super_role is None:
        await seed_builtin_roles(db)
        super_role = (await db.execute(
            select(AdminRole).where(AdminRole.slug == "super_admin")
        )).scalar_one()

    already_assigned = set((await db.execute(
        select(AdminUserRole.user_id)
    )).scalars().all())
    legacy_admins = (await db.execute(
        select(User).where(User.is_admin.is_(True)).order_by(User.created_at)
    )).scalars().all()

    count = 0
    now = datetime.utcnow()
    for user in legacy_admins:
        if user.id in already_assigned:
            continue
        db.add(AdminUserRole(
            user_id=user.id, role_id=super_role.id,
            assigned_by="system:rbac-migration", assigned_at=now,
        ))
        profile = (await db.execute(
            select(AdminSecurityProfile).where(AdminSecurityProfile.user_id == user.id)
        )).scalar_one_or_none()
        if profile is None:
            db.add(AdminSecurityProfile(user_id=user.id, migrated_from_legacy=True))
        else:
            profile.migrated_from_legacy = True
        count += 1

    db.add(AdminGovernanceMeta(key=RBAC_LEGACY_BACKFILL_KEY, value=f"granted={count}"))
    await record_audit(
        db, "system", "admin_rbac_migration_backfill", "admin_role", super_role.id,
        detail=f"Preserved {count} pre-existing administrator accounts by assigning super_admin once.",
        after={"backfilled_count": count},
    )
    await db.flush()
    return count


async def ensure_rbac_seeded(db: AsyncSession, *, run_legacy_backfill: bool = False) -> dict:
    summary = await seed_builtin_roles(db)
    backfilled = 0
    if run_legacy_backfill:
        backfilled = await backfill_legacy_admins_once(db)
    return {"roles_created": summary["roles_created"], "backfilled_admins": backfilled}
