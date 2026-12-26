"""Two-person approval workflow for exceptionally sensitive admin actions.

Flow:
  1. A Super/authorised administrator with fresh re-authentication calls the
     normal action endpoint. Instead of mutating state, the endpoint stages an
     AdminApprovalRequest and answers HTTP 202 with approval_required=True.
     HTTP 202 means "accepted for review", never "done".
  2. A DIFFERENT administrator who also holds the underlying capability
     (`required_permission`), with MFA and fresh re-authentication, approves
     via POST /admin/governance/approvals/{id}/approve. The approver's check
     is enforced both in code and by a database CHECK constraint
     (`decided_by_id <> requested_by_id`).
  3. Execution happens in ONE database transaction: the approval row is
     atomically claimed (`status: pending -> executing`), the domain handler
     runs (no commits of its own), before/after snapshots + outcome are
     written, and the approval becomes `executed` and is committed together
     with the domain change. Post-commit side effects (cache invalidation,
     worker queue nudges) run only after commit succeeds.
  4. If the domain handler raises, the whole claim + partial writes roll back,
     and a fresh transaction records the failed outcome and an audit row so
     approvers never see a dangling "executing" state or lose failure history.

`rejected` and `cancelled` are terminal states; `expired` is applied lazily
on read/decision once `expires_at` passes.
"""
from __future__ import annotations

import json
import logging
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Any, Awaitable, Callable, Optional

from fastapi import HTTPException
from sqlalchemy import select, update
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_security import AdminActor, require_reauthenticated
from api.core.audit import record_audit, redact_sensitive
from api.core.db_idempotency import payload_fingerprint
from api.models.admin_governance import AdminApprovalRequest, AdminSecuritySetting
from api.database import AsyncSessionLocal, User

logger = logging.getLogger(__name__)

TERMINAL_STATUSES = frozenset({"executed", "rejected", "cancelled", "expired", "failed"})


@dataclass
class ExecutionResult:
    result: Any
    previous_state: Optional[dict] = None
    resulting_state: Optional[dict] = None
    post_commit: Optional[Callable[[], Awaitable[None]]] = None


HandlerFn = Callable[[AsyncSession, dict, AdminActor, str, str], Awaitable[ExecutionResult]]


@dataclass
class ApprovalSpec:
    action_type: str
    required_permission: str
    handler: HandlerFn
    target_type: str = "platform"


SPECS: dict[str, ApprovalSpec] = {}


def register_approval_spec(
    action_type: str,
    required_permission,
    target_type: str = "platform",
) -> Callable[[HandlerFn], HandlerFn]:
    perm_value = required_permission.value if hasattr(required_permission, "value") else str(required_permission)

    def _register(fn: HandlerFn) -> HandlerFn:
        SPECS[action_type] = ApprovalSpec(
            action_type=action_type, required_permission=perm_value,
            handler=fn, target_type=target_type,
        )
        return fn
    return _register


def action_spec(action_type: str) -> ApprovalSpec:
    spec = SPECS.get(action_type)
    if spec is None:
        raise HTTPException(status_code=500, detail=f"Unregistered approval action type: {action_type}")
    return spec


def serialize_approval(row: AdminApprovalRequest, *, names: Optional[dict[str, str]] = None) -> dict:
    names = names or {}
    return {
        "id": row.id,
        "action_type": row.action_type,
        "target_type": row.target_type,
        "target_id": row.target_id,
        "payload": json.loads(row.payload_json) if row.payload_json else {},
        "reason": row.reason,
        "status": row.status,
        "requested_by_id": row.requested_by_id,
        "requested_by_name": names.get(row.requested_by_id),
        "requested_at": row.requested_at.isoformat() + "Z" if row.requested_at else None,
        "expires_at": row.expires_at.isoformat() + "Z" if row.expires_at else None,
        "decided_by_id": row.decided_by_id,
        "decided_by_name": names.get(row.decided_by_id) if row.decided_by_id else None,
        "decided_at": row.decided_at.isoformat() + "Z" if row.decided_at else None,
        "decision_reason": row.decision_reason,
        "executed_at": row.executed_at.isoformat() + "Z" if row.executed_at else None,
        "previous_state": json.loads(row.previous_state_json) if row.previous_state_json else None,
        "resulting_state": json.loads(row.resulting_state_json) if row.resulting_state_json else None,
        "outcome": json.loads(row.outcome_json) if row.outcome_json else None,
    }


async def stage_approval(
    db: AsyncSession,
    *,
    action_type: str,
    target_id: Optional[str],
    payload: dict,
    reason: str,
    actor: AdminActor,
    previous_state: Optional[dict] = None,
    idempotency_key: Optional[str] = None,
) -> AdminApprovalRequest:
    """Stage a pending approval for an already-permission-checked initiator.

    Deduplicates an identical pending request from the same initiator (a
    double-click or lost 202 response must not flood approvers with copies).
    """
    spec = action_spec(action_type)
    clean_reason = (reason or "").strip()
    if len(clean_reason) < 3:
        raise HTTPException(status_code=422, detail="A written reason (at least 3 characters) is required.")

    ttl_row = (await db.execute(
        select(AdminSecuritySetting.approval_ttl_seconds).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    ttl = int(ttl_row or 1800)
    payload_hash = payload_fingerprint(payload)
    now = datetime.utcnow()

    # Same initiator staging the exact same still-pending request returns the
    # open one (naturally idempotent even without an explicit key).
    existing = (await db.execute(
        select(AdminApprovalRequest).where(
            AdminApprovalRequest.action_type == action_type,
            AdminApprovalRequest.requested_by_id == actor.user_id,
            AdminApprovalRequest.payload_hash == payload_hash,
            AdminApprovalRequest.status == "pending",
            AdminApprovalRequest.expires_at > now,
        ).order_by(AdminApprovalRequest.requested_at.desc()).limit(1)
    )).scalars().first()
    if existing is not None:
        return existing

    row = AdminApprovalRequest(
        action_type=action_type,
        target_type=spec.target_type,
        target_id=str(target_id)[:128] if target_id is not None else None,
        payload_json=json.dumps(redact_sensitive(payload), default=str, sort_keys=True),
        payload_hash=payload_hash,
        reason=clean_reason[:500],
        status="pending",
        requested_by_id=actor.user_id,
        requested_at=now,
        expires_at=now + timedelta(seconds=ttl),
        previous_state_json=(
            json.dumps(redact_sensitive(previous_state), default=str, sort_keys=True)
            if previous_state is not None else None
        ),
        idempotency_key=idempotency_key,
    )
    db.add(row)
    await db.flush()
    await record_audit(
        db, actor.user_id, "admin_approval_requested", "admin_approval", row.id,
        detail=f"{action_type} staged: {clean_reason[:200]}",
        ip_address=actor.ip_address or None,
        after={"action_type": action_type, "target_id": target_id, "status": "pending", "payload": payload},
    )
    return row


def approval_pending_body(row: AdminApprovalRequest) -> dict:
    return {
        "ok": True,
        "approval_required": True,
        "message": "This sensitive action requires approval by a second authorised administrator.",
        "approval": {
            "id": row.id,
            "action_type": row.action_type,
            "target_type": row.target_type,
            "target_id": row.target_id,
            "status": row.status,
            "reason": row.reason,
            "requested_at": row.requested_at.isoformat() + "Z" if row.requested_at else None,
            "expires_at": row.expires_at.isoformat() + "Z" if row.expires_at else None,
        },
    }


async def _mark_expired_and_commit(row_id: str) -> None:
    async with AsyncSessionLocal() as db:
        await db.execute(
            update(AdminApprovalRequest)
            .where(AdminApprovalRequest.id == row_id, AdminApprovalRequest.status == "pending")
            .values(status="expired", outcome_json=json.dumps({"expired": True}))
        )
        await record_audit(
            db, "system", "admin_approval_expired", "admin_approval", row_id,
            detail="Approval window expired before a second administrator decided.",
        )
        await db.commit()


async def approve_and_execute(
    db: AsyncSession,
    *,
    approval_id: str,
    actor: AdminActor,
    reason: str,
) -> tuple[dict, bool]:
    """Approve and execute in one transaction. Returns (body, replayed)."""
    spec_row = await db.get(AdminApprovalRequest, approval_id)
    if spec_row is None:
        raise HTTPException(status_code=404, detail="Approval request not found")

    now = datetime.utcnow()
    if spec_row.status == "executed":
        # Safe retry after a lost response: approving twice never runs the
        # underlying mutation twice.
        return {"ok": True, "status": "executed", "approval": serialize_approval(spec_row), "result": json.loads(spec_row.outcome_json).get("result") if spec_row.outcome_json else None, "replayed": True}, True

    if spec_row.status != "pending":
        raise HTTPException(status_code=409, detail=f"Approval request is already {spec_row.status}.")

    if to_naive(spec_row.expires_at) <= now:
        await db.rollback()
        await _mark_expired_and_commit(approval_id)
        raise HTTPException(status_code=409, detail="This approval request has expired. Stage a new one.")

    # Explicit self-approval refusal BEFORE mutating anything.
    if actor.user_id == spec_row.requested_by_id:
        try:
            async with AsyncSessionLocal() as audit_db:
                await record_audit(
                    audit_db, actor.user_id, "admin_approval_self_approve_refused", "admin_approval", approval_id,
                    detail=f"Self-approval refused for {spec_row.action_type}",
                    ip_address=actor.ip_address or None,
                )
                await audit_db.commit()
        except Exception:
            logger.exception("[approvals] failed to audit refused self-approval")
        raise HTTPException(
            status_code=403,
            detail="You cannot approve your own approval request. A second authorised administrator must decide.",
            headers={"X-Error-Code": "SELF_APPROVAL_FORBIDDEN"},
        )

    spec = action_spec(spec_row.action_type)
    if not actor.has_permission(spec.required_permission):
        raise HTTPException(
            status_code=403,
            detail=f"Missing permission: {spec.required_permission}",
        )

    setting_row = (await db.execute(
        select(AdminSecuritySetting.reauth_window_seconds).where(AdminSecuritySetting.id == 1)
    )).scalar_one_or_none()
    require_reauthenticated(actor, int(setting_row or 300))

    # Atomically claim from `pending`. A concurrent second approver gets
    # rowcount=0 and is refused instead of running the action twice.
    claimed = await db.execute(
        update(AdminApprovalRequest)
        .where(AdminApprovalRequest.id == approval_id, AdminApprovalRequest.status == "pending")
        .values(status="executing")
        .execution_options(synchronize_session=False)
    )
    if int(claimed.rowcount or 0) != 1:
        await db.rollback()
        raise HTTPException(status_code=409, detail="This approval request is already being decided by someone else.")

    # Refresh ORM row after the Core update without lazy-loading stale state.
    row = (await db.execute(
        select(AdminApprovalRequest)
        .where(AdminApprovalRequest.id == approval_id)
        .execution_options(populate_existing=True)
    )).scalar_one()

    payload = json.loads(row.payload_json)
    payload.setdefault("_initiator_id", row.requested_by_id)
    try:
        outcome: ExecutionResult = await spec.handler(db, payload, actor, row.reason, actor.ip_address)
    except HTTPException as exc:
        await db.rollback()
        await _record_failed_outcome(approval_id, actor, f"http_{exc.status_code}: {str(exc.detail)[:300]}")
        raise
    except Exception as exc:
        await db.rollback()
        logger.warning("[approvals] execution failed for %s (%s): %s", approval_id, spec.action_type, type(exc).__name__)
        await _record_failed_outcome(approval_id, actor, f"{type(exc).__name__}: {str(exc)[:300]}")
        raise HTTPException(
            status_code=409,
            detail=f"The approved action could not be completed and no changes were applied: {str(exc)[:240]}",
        ) from exc

    row.status = "executed"
    row.decided_by_id = actor.user_id
    row.decided_at = now
    row.decision_reason = (reason or "").strip()[:500] or None
    row.executed_at = now
    if row.previous_state_json is None and outcome.previous_state is not None:
        row.previous_state_json = json.dumps(redact_sensitive(outcome.previous_state), default=str, sort_keys=True)
    row.resulting_state_json = json.dumps(redact_sensitive(outcome.resulting_state), default=str, sort_keys=True)
    row.outcome_json = json.dumps(
        redact_sensitive({"result": outcome.result, "outcome": "executed"}), default=str, sort_keys=True,
    )
    await record_audit(
        db, actor.user_id, "admin_approval_executed", "admin_approval", row.id,
        detail=f"{row.action_type} approved and executed by {actor.user_id} (initiator {row.requested_by_id}): {row.reason}",
        ip_address=actor.ip_address or None,
        before=outcome.previous_state,
        after=outcome.resulting_state,
    )
    await db.commit()

    if outcome.post_commit is not None:
        try:
            await outcome.post_commit()
        except Exception as exc:
            # The state change IS committed; a post-commit cache nudge failure
            # must never report the committed action as failed.
            logger.warning("[approvals] post_commit hook failed for %s: %s", row.id, type(exc).__name__)

    # Detached-safe plain dict response (expire_on_commit=False, all fields loaded).
    result_payload = outcome.result
    body = {
        "ok": True,
        "status": "executed",
        "approval": serialize_approval(row),
        "result": result_payload,
        "replayed": False,
    }
    return body, False


async def _record_failed_outcome(approval_id: str, actor: AdminActor, error_text: str) -> None:
    try:
        async with AsyncSessionLocal() as db:
            now = datetime.utcnow()
            await db.execute(
                update(AdminApprovalRequest)
                .where(AdminApprovalRequest.id == approval_id, AdminApprovalRequest.status == "pending")
                .values(
                    status="failed", decided_by_id=actor.user_id, decided_at=now, executed_at=None,
                    outcome_json=json.dumps({"outcome": "failed", "error": redact_sensitive(error_text)[:400]}),
                )
            )
            await record_audit(
                db, actor.user_id, "admin_approval_execution_failed", "admin_approval", approval_id,
                detail=error_text[:300],
                ip_address=actor.ip_address or None,
                after={"status": "failed"},
            )
            await db.commit()
    except Exception:
        logger.exception("[approvals] could not persist failed outcome for %s", approval_id)


def to_naive(value: datetime) -> datetime:
    return value.replace(tzinfo=None) if value and value.tzinfo else value


async def reject_approval(
    db: AsyncSession, *, approval_id: str, actor: AdminActor, reason: str, cancel: bool = False,
) -> AdminApprovalRequest:
    row = (await db.execute(
        select(AdminApprovalRequest).where(AdminApprovalRequest.id == approval_id).with_for_update()
    )).scalar_one_or_none()
    if row is None:
        raise HTTPException(status_code=404, detail="Approval request not found")
    if cancel:
        if row.requested_by_id != actor.user_id and not actor.has_permission("can_promote_admin"):
            raise HTTPException(status_code=403, detail="Only the initiator or an administrator manager can cancel this request.")
        target_status = "cancelled"
    else:
        spec = action_spec(row.action_type)
        if actor.user_id == row.requested_by_id:
            raise HTTPException(status_code=403, detail="You cannot reject your own request here — cancel it instead.")
        if not actor.has_permission(spec.required_permission):
            raise HTTPException(status_code=403, detail=f"Missing permission: {spec.required_permission}")
        target_status = "rejected"

    if row.status != "pending":
        if row.status == target_status:
            return row
        raise HTTPException(status_code=409, detail=f"Approval request is already {row.status}.")

    now = datetime.utcnow()
    row.status = target_status
    row.decided_by_id = None if cancel else actor.user_id
    row.decided_at = None if cancel else now
    row.decision_reason = (reason or "").strip()[:500] or None
    row.outcome_json = json.dumps({"outcome": target_status, "reason": row.decision_reason})
    await record_audit(
        db, actor.user_id, f"admin_approval_{target_status}", "admin_approval", row.id,
        detail=row.decision_reason or target_status,
        ip_address=actor.ip_address or None,
        before={"status": "pending"},
        after={"status": target_status},
    )
    await db.commit()
    return row
