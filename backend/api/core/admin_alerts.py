"""Admin alert service — create / acknowledge / assign / resolve / list.

Dedup rule: an event or check that re-fires for the same condition must not page
administrators twice. `create_alert` matches either `meta["dedup_key"]` (metric
and evaluator alerts) or subset equality on `meta` (event ref alerts such as
{"dispute_id": ...}) against alerts whose status is OPEN **or ACKNOWLEDGED**.
Re-detecting an existing active alert updates `last_detected_at`, increments
`occurrence_count`, refreshes its description/meta, and escalates severity when
the incoming severity is higher (or when a recurring dedup_key alert crosses
sustained-occurrence thresholds). It never silently duplicates an acknowledged
alert into a fresh open one.
"""
from __future__ import annotations

from datetime import datetime
from typing import Any, Optional

from sqlalchemy import desc, func, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.models.admin_alert import AdminAlert, AlertSeverity, AlertStatus

_SEVERITY_RANK = {
    AlertSeverity.INFO: 0,
    AlertSeverity.LOW: 1,
    AlertSeverity.MEDIUM: 2,
    AlertSeverity.HIGH: 3,
    AlertSeverity.CRITICAL: 4,
}
# Occurrence counts on a persistent (dedup_key) alert at which severity steps
# up one rung, capped at critical. Only alerts with an explicit dedup_key
# escalate by frequency; one-off event alerts only escalate on higher severity.
_ESCALATION_COUNTS = (5, 20, 100)


def _iso(value: Optional[datetime]) -> Optional[str]:
    if value is None:
        return None
    from api.core.timeutil import to_naive_utc

    if value.tzinfo is not None:
        value = to_naive_utc(value)
    return value.isoformat() + "Z"


def alert_to_dict(row: AdminAlert) -> dict:
    return {
        "id": row.id,
        "kind": row.kind,
        "severity": row.severity,
        "source": row.source or "manual",
        "title": row.title,
        "body": row.body,
        "href": row.href,
        "status": row.status,
        "first_detected_at": _iso(row.first_detected_at or row.created_at),
        "last_detected_at": _iso(row.last_detected_at or row.created_at),
        "occurrence_count": int(row.occurrence_count or 1),
        "assigned_to": row.assigned_to,
        "resolution_notes": row.resolution_notes,
        "escalated_at": _iso(row.escalated_at),
        "created_at": _iso(row.created_at),
        "acknowledged_at": _iso(row.acknowledged_at),
        "acknowledged_by": row.acknowledged_by,
        "resolved_at": _iso(row.resolved_at),
        "meta": row.meta or {},
    }


def _meta_matches(stored: Any, wanted: dict) -> bool:
    """Match on dedup_key alone when given (other meta values change between
    observations); otherwise subset equality in Python so it works identically
    on SQLite and Postgres."""
    if not isinstance(stored, dict):
        return False
    if "dedup_key" in wanted:
        return stored.get("dedup_key") == wanted["dedup_key"]
    return all(stored.get(key) == value for key, value in wanted.items())


def _bump_severity(current: str, incoming: str) -> tuple[str, bool]:
    if current not in _SEVERITY_RANK:
        current = AlertSeverity.MEDIUM
    new = current if _SEVERITY_RANK[current] >= _SEVERITY_RANK.get(incoming, 2) else incoming
    return new, new != current


def _escalate_by_occurrences(current: str, occurrences: int, dedup_key: bool) -> tuple[str, bool]:
    if not dedup_key:
        return current, False
    steps = sum(1 for threshold in _ESCALATION_COUNTS if occurrences >= threshold)
    order = [AlertSeverity.INFO, AlertSeverity.LOW, AlertSeverity.MEDIUM, AlertSeverity.HIGH, AlertSeverity.CRITICAL]
    idx = order.index(current) if current in order else 2
    target = order[min(len(order) - 1, idx + steps)]
    if _SEVERITY_RANK[target] > _SEVERITY_RANK.get(current, 2):
        return target, True
    return current, False


async def create_alert(
    db: AsyncSession,
    *,
    kind: str,
    severity: str,
    title: str,
    body: Optional[str] = None,
    href: Optional[str] = None,
    meta: Optional[dict] = None,
    source: Optional[str] = None,
) -> AdminAlert:
    """Insert an alert, or refresh the active (open/acknowledged) duplicate.

    Does not commit; the caller owns the transaction. Dedup applies when a
    non-empty meta ref is given (hand-written notes with no ref have nothing
    stable to dedup on and always create a new row).
    """
    if severity not in AlertSeverity.ALL:
        raise ValueError(f"unknown severity {severity!r}")
    now = datetime.utcnow()
    effective_meta = dict(meta or {})
    if effective_meta:
        existing = (
            await db.execute(
                select(AdminAlert)
                .where(
                    AdminAlert.kind == kind,
                    AdminAlert.status.in_((AlertStatus.OPEN, AlertStatus.ACKNOWLEDGED)),
                )
                .order_by(desc(AdminAlert.created_at), desc(AdminAlert.id))
            )
        ).scalars().all()
        for row in existing:
            if _meta_matches(row.meta, effective_meta):
                row.last_detected_at = now
                row.occurrence_count = int(row.occurrence_count or 1) + 1
                merged = dict(row.meta or {})
                merged.update(effective_meta)
                row.meta = merged
                if body is not None:
                    row.body = body
                if href:
                    row.href = href
                new_sev, raised = _bump_severity(row.severity, severity)
                new_sev, esc = _escalate_by_occurrences(
                    new_sev, row.occurrence_count,
                    dedup_key="dedup_key" in effective_meta,
                )
                if raised or esc:
                    row.severity = new_sev
                    row.escalated_at = now
                if source and row.source is None:
                    row.source = source
                await db.flush()
                return row
    row = AdminAlert(
        kind=kind,
        severity=severity,
        title=title,
        body=body,
        href=href,
        status=AlertStatus.OPEN,
        meta=effective_meta,
        source=source,
        first_detected_at=now,
        last_detected_at=now,
        occurrence_count=1,
        created_at=now,
    )
    db.add(row)
    await db.flush()
    return row


async def acknowledge(
    db: AsyncSession,
    alert_id: int,
    admin_id: str,
    reason: Optional[str] = None,  # noqa: ARG001 - recorded in the audit row by the router
) -> Optional[AdminAlert]:
    """Mark open → acknowledged. Idempotent: re-acking or acking a resolved
    alert returns the row unchanged instead of erroring or reopening it."""
    row = (
        await db.execute(select(AdminAlert).where(AdminAlert.id == alert_id))
    ).scalar_one_or_none()
    if row is None:
        return None
    if row.status == AlertStatus.OPEN:
        row.status = AlertStatus.ACKNOWLEDGED
        row.acknowledged_at = datetime.utcnow()
        row.acknowledged_by = admin_id
        await db.flush()
    return row


async def assign(
    db: AsyncSession,
    alert_id: int,
    assignee_id: Optional[str],
) -> Optional[AdminAlert]:
    """Assign an alert to an administrator id (None clears the assignment)."""
    row = (
        await db.execute(select(AdminAlert).where(AdminAlert.id == alert_id))
    ).scalar_one_or_none()
    if row is None:
        return None
    row.assigned_to = assignee_id
    await db.flush()
    return row


def _clean_notes(value: Optional[str]) -> Optional[str]:
    if value is None:
        return None
    text = value.strip()
    return text[:2000] if text else None


async def resolve(
    db: AsyncSession,
    alert_id: int,
    admin_id: str,
    reason: Optional[str] = None,
) -> Optional[AdminAlert]:
    """Mark open/acknowledged → resolved and persist resolution notes.

    Idempotent: resolving an already-resolved alert keeps its original
    resolved_at, updating notes only when new non-empty notes are supplied.
    """
    row = (
        await db.execute(select(AdminAlert).where(AdminAlert.id == alert_id))
    ).scalar_one_or_none()
    if row is None:
        return None
    notes = _clean_notes(reason)
    if row.status != AlertStatus.RESOLVED:
        row.status = AlertStatus.RESOLVED
        row.resolved_at = datetime.utcnow()
        if notes:
            row.resolution_notes = notes
        await db.flush()
    elif notes and notes != row.resolution_notes:
        row.resolution_notes = notes
        await db.flush()
    return row


async def resolve_by_ref(
    db: AsyncSession, *, kind: str, ref: dict, reason: Optional[str] = None
) -> int:
    """Auto-resolve active (open or acknowledged) alerts of `kind` matching `ref`.

    Used when an underlying operational fact clears itself (DISPUTE.RESOLVED
    closing DISPUTE.OPENED, or an alert check returning to normal).
    """
    rows = (
        await db.execute(
            select(AdminAlert).where(
                AdminAlert.kind == kind,
                AdminAlert.status != AlertStatus.RESOLVED,
            )
        )
    ).scalars().all()
    now = datetime.utcnow()
    notes = _clean_notes(reason)
    count = 0
    for row in rows:
        if _meta_matches(row.meta, ref):
            row.status = AlertStatus.RESOLVED
            row.resolved_at = now
            if notes:
                row.resolution_notes = notes
            count += 1
    if count:
        await db.flush()
    return count


async def list_alerts(
    db: AsyncSession,
    *,
    status: str = AlertStatus.OPEN,
    severity: Optional[str] = None,
    kind: Optional[str] = None,
    source: Optional[str] = None,
    assigned_to: Optional[str] = None,
    limit: int = 50,
    offset: int = 0,
) -> tuple[list[AdminAlert], int, int]:
    """Newest-first page plus the filtered total and the unread (open) count.

    `unread` honours the severity/kind/source filters but never the status or
    assignee filter: it answers "how many need attention under this filter".
    """
    conditions = []
    if status != "all":
        conditions.append(AdminAlert.status == status)
    if severity:
        conditions.append(AdminAlert.severity == severity)
    if kind:
        conditions.append(AdminAlert.kind == kind)
    if source:
        conditions.append(AdminAlert.source == source)
    if assigned_to == "unassigned":
        conditions.append(AdminAlert.assigned_to.is_(None))
    elif assigned_to:
        conditions.append(AdminAlert.assigned_to == assigned_to)

    total = int(
        (
            await db.execute(
                select(func.count(AdminAlert.id)).where(*conditions)
            )
        ).scalar()
        or 0
    )
    rows = (
        await db.execute(
            select(AdminAlert)
            .where(*conditions)
            .order_by(desc(AdminAlert.created_at), desc(AdminAlert.id))
            .limit(limit)
            .offset(offset)
        )
    ).scalars().all()

    unread_conditions = []
    if severity:
        unread_conditions.append(AdminAlert.severity == severity)
    if kind:
        unread_conditions.append(AdminAlert.kind == kind)
    if source:
        unread_conditions.append(AdminAlert.source == source)
    unread = int(
        (
            await db.execute(
                select(func.count(AdminAlert.id)).where(
                    AdminAlert.status == AlertStatus.OPEN, *unread_conditions
                )
            )
        ).scalar()
        or 0
    )
    return list(rows), total, unread
