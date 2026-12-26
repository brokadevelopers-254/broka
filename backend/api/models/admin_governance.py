"""Persistent RBAC, administrator MFA profiles, approvals and idempotency.

New tables: created by init_db()'s create_all() once imported in
_init_db_impl(). Existing-table columns are added in database.py's
`migrations` list and guarded by SCHEMA_VERSION / CRITICAL_SCHEMA so a
replica never serves admin traffic against an unmigrated schema.

Design rules encoded here:
  * `users.is_admin` stays the account-level administrator flag the Flutter
    app and /auth/me already know; WHAT an administrator may do lives in
    admin_user_roles / admin_role_permissions / admin_user_permissions.
    Nothing assigns roles implicitly on `is_admin=True` inserts.
  * TOTP secrets are Fernet-encrypted strings (secrets_crypto); recovery
    codes are stored ONLY as HMAC-SHA256 hashes. Neither is ever logged or
    returned by ordinary reads.
  * Two-person approvals record both actors and forbid self-approval at the
    database level via a CHECK constraint, not just application code.
  * Idempotency rows live in the same database and commit as the resource
    they protect, so an ambiguous timeout replays the stored response
    instead of creating a second draft or cost entry — with or without Redis.
"""
from __future__ import annotations

import uuid
from datetime import datetime

import sqlalchemy as sa
from sqlalchemy import CheckConstraint, UniqueConstraint

from api.database import Base


def _uuid() -> str:
    return str(uuid.uuid4())


class AdminRole(Base):
    __tablename__ = "admin_roles"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    slug = sa.Column(sa.String(64), nullable=False, unique=True, index=True)
    name = sa.Column(sa.String(120), nullable=False)
    description = sa.Column(sa.String(500), nullable=True)
    # Built-in roles are seeded by name; super_admin additionally cannot have
    # its permissions stripped (that would lock every human out of governance).
    is_system = sa.Column(sa.Boolean, nullable=False, default=False)
    is_active = sa.Column(sa.Boolean, nullable=False, default=True)
    created_by = sa.Column(sa.String(64), nullable=True)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow, onupdate=datetime.utcnow)


class AdminRolePermission(Base):
    __tablename__ = "admin_role_permissions"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    role_id = sa.Column(sa.String(36), sa.ForeignKey("admin_roles.id", ondelete="CASCADE"), nullable=False, index=True)
    permission = sa.Column(sa.String(80), nullable=False)

    __table_args__ = (
        UniqueConstraint("role_id", "permission", name="uq_admin_role_permission"),
    )


class AdminUserRole(Base):
    __tablename__ = "admin_user_roles"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    user_id = sa.Column(sa.String, sa.ForeignKey("users.id", ondelete="CASCADE"), nullable=False, index=True)
    role_id = sa.Column(sa.String(36), sa.ForeignKey("admin_roles.id", ondelete="CASCADE"), nullable=False, index=True)
    assigned_by = sa.Column(sa.String(64), nullable=True)
    assigned_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        UniqueConstraint("user_id", "role_id", name="uq_admin_user_role"),
    )


class AdminUserPermission(Base):
    """Individual permission granted directly to an administrator (outside roles)."""
    __tablename__ = "admin_user_permissions"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    user_id = sa.Column(sa.String, sa.ForeignKey("users.id", ondelete="CASCADE"), nullable=False, index=True)
    permission = sa.Column(sa.String(80), nullable=False)
    granted_by = sa.Column(sa.String(64), nullable=True)
    granted_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        UniqueConstraint("user_id", "permission", name="uq_admin_user_permission"),
    )


class AdminSecurityProfile(Base):
    __tablename__ = "admin_security_profiles"

    user_id = sa.Column(sa.String, sa.ForeignKey("users.id", ondelete="CASCADE"), primary_key=True)
    mfa_enabled = sa.Column(sa.Boolean, nullable=False, default=False)
    totp_secret_enc = sa.Column(sa.Text, nullable=True)
    # Temporary enrollment secret until the admin proves their authenticator
    # can produce a valid code; never active for login verification yet.
    pending_totp_secret_enc = sa.Column(sa.Text, nullable=True)
    totp_enrolled_at = sa.Column(sa.DateTime, nullable=True)
    last_totp_counter = sa.Column(sa.Integer, nullable=True)
    recovery_code_hashes = sa.Column(sa.Text, nullable=True)  # JSON array of HMAC hex digests
    idle_timeout_seconds = sa.Column(sa.Integer, nullable=False, default=1800)
    failed_mfa_attempts = sa.Column(sa.Integer, nullable=False, default=0)
    mfa_locked_until = sa.Column(sa.DateTime, nullable=True)
    # True only for accounts that existed before the RBAC migration and were
    # backfilled into a role so their access was not silently dropped.
    migrated_from_legacy = sa.Column(sa.Boolean, nullable=False, default=False)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow, onupdate=datetime.utcnow)


class AdminApprovalRequest(Base):
    __tablename__ = "admin_approval_requests"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    action_type = sa.Column(sa.String(64), nullable=False, index=True)
    target_type = sa.Column(sa.String(64), nullable=False)
    target_id = sa.Column(sa.String(128), nullable=True, index=True)
    payload_json = sa.Column(sa.Text, nullable=False)
    payload_hash = sa.Column(sa.String(64), nullable=False)
    reason = sa.Column(sa.String(500), nullable=False)
    status = sa.Column(sa.String(20), nullable=False, default="pending", index=True)

    requested_by_id = sa.Column(sa.String(64), nullable=False, index=True)
    requested_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
    expires_at = sa.Column(sa.DateTime, nullable=False, index=True)

    decided_by_id = sa.Column(sa.String(64), nullable=True, index=True)
    decided_at = sa.Column(sa.DateTime, nullable=True)
    decision_reason = sa.Column(sa.String(500), nullable=True)

    executed_at = sa.Column(sa.DateTime, nullable=True)
    previous_state_json = sa.Column(sa.Text, nullable=True)
    resulting_state_json = sa.Column(sa.Text, nullable=True)
    outcome_json = sa.Column(sa.Text, nullable=True)
    idempotency_key = sa.Column(sa.String(128), nullable=True, unique=True)

    __table_args__ = (
        CheckConstraint(
            "decided_by_id IS NULL OR decided_by_id <> requested_by_id",
            name="ck_admin_approval_no_self_approve",
        ),
    )


class AdminIdempotencyRecord(Base):
    __tablename__ = "admin_idempotency_records"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    scope = sa.Column(sa.String(80), nullable=False)
    actor_id = sa.Column(sa.String(64), nullable=False)
    key_hash = sa.Column(sa.String(64), nullable=False)
    request_hash = sa.Column(sa.String(64), nullable=False)
    status = sa.Column(sa.String(16), nullable=False, default="in_progress")
    http_status = sa.Column(sa.Integer, nullable=True)
    response_json = sa.Column(sa.Text, nullable=True)
    resource_id = sa.Column(sa.String(128), nullable=True)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
    completed_at = sa.Column(sa.DateTime, nullable=True)
    expires_at = sa.Column(sa.DateTime, nullable=False)

    __table_args__ = (
        UniqueConstraint("scope", "actor_id", "key_hash", name="uq_admin_idempotency_scope_actor_key"),
        sa.Index("ix_admin_idempotency_expires", "expires_at"),
    )


class AdminSecuritySetting(Base):
    """Singleton row of server-owned security policy (never secrets or env vars)."""
    __tablename__ = "admin_security_settings"

    id = sa.Column(sa.Integer, primary_key=True, default=1)
    idle_timeout_seconds = sa.Column(sa.Integer, nullable=False, default=1800)
    reauth_window_seconds = sa.Column(sa.Integer, nullable=False, default=300)
    session_mfa_max_age_seconds = sa.Column(sa.Integer, nullable=False, default=43200)
    two_person_broadcast_threshold = sa.Column(sa.Integer, nullable=False, default=1000)
    approval_ttl_seconds = sa.Column(sa.Integer, nullable=False, default=1800)
    updated_by = sa.Column(sa.String(64), nullable=True)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow, onupdate=datetime.utcnow)


class AdminGovernanceMeta(Base):
    """Migration/bootstrap markers (e.g. one-time legacy RBAC backfill completion)."""
    __tablename__ = "admin_governance_meta"

    key = sa.Column(sa.String(80), primary_key=True)
    value = sa.Column(sa.String(200), nullable=False)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
