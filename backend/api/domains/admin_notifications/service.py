"""Administrator broadcasts: senders, queuing, expansion, cancellation and
the figures the dashboard shows.

A broadcast is one row (api/models/admin_notification.py) and one
notification_deliveries row per recipient (source_kind
"admin_notification"), sent by the outbox's broadcast lane
(api/domains/admin_notifications/delivery.py) - after, and never instead
of, the order texts and chat notifications that are due.

  queue_broadcast    writes the broadcast; a picked audience gets its
                     delivery rows at once, an "all users" one is expanded
                     by the lane in pages once it is due (so it is read when
                     sending starts, not when it was scheduled)
  cancel_broadcast   stops everything not yet handed to a provider
  refresh_stats      counts the deliveries onto the broadcast, which is what
                     history shows once the rows are pruned (RETENTION_DAYS)
"""
from __future__ import annotations

import hashlib
import json
import logging
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Optional

from sqlalchemy import and_, func, or_, select, update
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.email import admin_email_sender, sender_from_header
from api.core.timeutil import to_naive_utc
from api.database import User
from api.domains.admin_notifications import audience as audience_mod
from api.models.admin_notification import (
    ADMIN_NOTIFICATION_SOURCE, AdminNotificationBroadcast, AdminNotificationSender,
)
from api.models.notification import NotificationDelivery


logger = logging.getLogger(__name__)

# Delivery rows written per statement and per commit while an "all users"
# audience is expanded.
BATCH_SIZE = 1_000
MAX_AUDIENCE = 100_000
# A broadcast still unsent this long after it started is no longer news:
# what is left is expired, not sent days late.
MAX_SEND_WINDOW = timedelta(hours=72)
MAX_SCHEDULE_AHEAD = timedelta(days=30)
# How long after a broadcast finishes its SMS delivery reports may still
# arrive (history reads its totals live until then).
RECEIPT_WINDOW = timedelta(days=3)

PENDING_STATUSES = ("pending", "sending")
SENT_STATUSES = ("accepted", "delivered", "opened", "simulated")
FAILED_STATUSES = ("failed", "expired")
SKIPPED_STATUSES = ("skipped",)
CANCELLED_STATUSES = ("cancelled",)
ACTIVE_RAW = ("queuing", "queued", "processing")


class SenderValidationError(ValueError):
    pass


class BroadcastStateError(ValueError):
    pass


def _now() -> datetime:
    return datetime.utcnow()


def _iso(value: Optional[datetime]) -> Optional[str]:
    if value is None:
        return None
    return to_naive_utc(value).isoformat() + "Z"


def request_fingerprint(*, channel: str, body: str, subject: Optional[str], audience: dict,
                        sender: Optional[str], purpose: str = "announcement",
                        scheduled_for: Optional[datetime] = None,
                        respect_quiet_hours: bool = True) -> str:
    payload = {
        "channel": channel,
        "body": body,
        "subject": subject,
        "audience": audience,
        "sender": sender,
        "purpose": purpose,
        "scheduled_for": _iso(scheduled_for),
        "respect_quiet_hours": bool(respect_quiet_hours),
    }
    return hashlib.sha256(
        json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    ).hexdigest()


def idempotency_digest(admin_id: str, path: str, key: str) -> str:
    return hashlib.sha256(f"{admin_id}\nPOST\n{path}\n{key}".encode("utf-8")).hexdigest()


# ── Senders ──────────────────────────────────────────────────────────────────

@dataclass(frozen=True)
class ResolvedSender:
    email: str
    name: Optional[str]
    is_default: bool

    @property
    def from_header(self) -> str:
        return sender_from_header(self.email, self.name)


def default_sender() -> Optional[ResolvedSender]:
    configured = admin_email_sender()
    if configured is None:
        return None
    from_header, address = configured
    name = from_header[: -len(f" <{address}>")] if from_header.endswith(f" <{address}>") else None
    return ResolvedSender(email=address, name=name, is_default=True)


async def active_sender_row(db: AsyncSession, email: str) -> Optional[AdminNotificationSender]:
    return (await db.execute(
        select(AdminNotificationSender).where(
            AdminNotificationSender.email == email.lower(),
            AdminNotificationSender.revoked_at.is_(None),
        )
    )).scalar_one_or_none()


async def resolve_sender(db: AsyncSession, email: Optional[str]) -> ResolvedSender:
    """The sender a new broadcast may use: the configured default, or an
    address an administrator proved with a code and nobody has removed."""
    default = default_sender()
    if email is None or (default is not None and email.lower() == default.email.lower()):
        if default is None:
            raise SenderValidationError("The default sender is not configured")
        return default
    row = await active_sender_row(db, email)
    if row is None:
        raise SenderValidationError("Choose a verified sender email")
    return ResolvedSender(email=row.email, name=row.display_name, is_default=False)


async def sender_for_broadcast(db: AsyncSession, broadcast: AdminNotificationBroadcast) -> ResolvedSender:
    """The sender at send time: still the default, or still verified. The
    From name is the one the broadcast was queued with."""
    if broadcast.channel != "email" or not broadcast.sender_email:
        raise SenderValidationError("This broadcast has no email sender")
    default = default_sender()
    if default is not None and broadcast.sender_email.lower() == default.email.lower():
        return ResolvedSender(email=default.email, name=broadcast.sender_name or default.name, is_default=True)
    row = await active_sender_row(db, broadcast.sender_email)
    if row is None:
        raise SenderValidationError("The sender was removed")
    return ResolvedSender(email=row.email, name=broadcast.sender_name, is_default=False)


async def sender_in_use(db: AsyncSession, email: str) -> bool:
    """Whether a broadcast still to finish sends from this address."""
    return (await db.execute(
        select(AdminNotificationBroadcast.id).where(
            func.lower(AdminNotificationBroadcast.sender_email) == email.lower(),
            AdminNotificationBroadcast.status.in_(ACTIVE_RAW),
        ).limit(1)
    )).first() is not None


# ── Queuing ──────────────────────────────────────────────────────────────────

def _delivery_row(broadcast: AdminNotificationBroadcast, user_id: str, now: datetime) -> dict:
    due = broadcast.scheduled_for if broadcast.scheduled_for and broadcast.scheduled_for > now else now
    return {
        "id": _uuid(),
        "idempotency_key": f"admin:{broadcast.id}:{user_id}"[:160],
        "recipient_id": user_id,
        "source_kind": ADMIN_NOTIFICATION_SOURCE,
        "source_id": broadcast.id,
        "channel": broadcast.channel,
        "destination": audience_mod.destination(broadcast.channel),
        "destination_hint": None,
        "status": "pending",
        "attempts": 0,
        "next_attempt_at": due,
        "created_at": now,
        "updated_at": now,
    }


def _uuid() -> str:
    import uuid

    return str(uuid.uuid4())


async def _insert_deliveries(db: AsyncSession, broadcast: AdminNotificationBroadcast,
                             user_ids: list[str], now: datetime) -> None:
    from api.core.notification_outbox import dialect_of, insert_ignoring_duplicates

    for start in range(0, len(user_ids), BATCH_SIZE):
        rows = [_delivery_row(broadcast, user_id, now) for user_id in user_ids[start:start + BATCH_SIZE]]
        if rows:
            await db.execute(insert_ignoring_duplicates(
                dialect_of(db), rows, table=NotificationDelivery.__table__,
            ))


async def expand_admin_broadcast(db: AsyncSession, broadcast_id: str, *,
                                 max_batches: int = 5, now: Optional[datetime] = None) -> bool:
    """Write the next pages of an "all users" audience's delivery rows, in
    account-id order from where the last page ended. True once the whole
    audience is queued (or there is nothing left to do)."""
    now = now or _now()
    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if broadcast is None or broadcast.queue_complete or broadcast.status not in ACTIVE_RAW:
        return True
    if broadcast.scheduled_for is not None and broadcast.scheduled_for > now:
        return False
    try:
        audience = audience_mod.parse_stored_audience(broadcast.audience_json)
        cursor = _stats(broadcast).get("expansion_cursor")
        for _ in range(max(1, max_batches)):
            ids = await audience_mod.eligible_ids(
                db, audience, broadcast.channel, broadcast.purpose or "announcement",
                after=cursor, limit=BATCH_SIZE,
            )
            if ids:
                await _insert_deliveries(db, broadcast, ids, now)
                cursor = ids[-1]
                _set_stats(broadcast, expansion_cursor=cursor)
                broadcast.updated_at = now
                await db.commit()
            if len(ids) < BATCH_SIZE:
                break
        else:
            return False
        count = int((await db.execute(
            select(func.count(NotificationDelivery.id)).where(
                NotificationDelivery.source_kind == ADMIN_NOTIFICATION_SOURCE,
                NotificationDelivery.source_id == broadcast.id,
            )
        )).scalar() or 0)
        broadcast.queue_complete = True
        broadcast.recipient_count = count
        broadcast.status = "processing" if count else "completed"
        broadcast.completed_at = None if count else now
        broadcast.updated_at = now
        await db.commit()
        return True
    except Exception:
        await db.rollback()
        raise


def _stats(broadcast: AdminNotificationBroadcast) -> dict:
    try:
        value = json.loads(broadcast.delivery_stats or "{}")
    except (TypeError, ValueError):
        return {}
    return value if isinstance(value, dict) else {}


def _set_stats(broadcast: AdminNotificationBroadcast, **changes) -> None:
    value = _stats(broadcast)
    value.update(changes)
    broadcast.delivery_stats = json.dumps(value, separators=(",", ":"), sort_keys=True)


async def cancel_broadcast(db: AsyncSession, broadcast: AdminNotificationBroadcast,
                           admin_id: str, *, now: Optional[datetime] = None) -> int:
    """Stop a broadcast: every delivery not yet handed to a provider is
    cancelled, and no more are written. A text or email already accepted
    cannot be recalled. Returns how many were cancelled."""
    now = now or _now()
    if broadcast.status == "cancelled":
        return 0
    if broadcast.status not in ACTIVE_RAW:
        raise BroadcastStateError("Only a broadcast that is still sending can be stopped")
    D = NotificationDelivery
    cancelled = (await db.execute(
        update(D).where(
            D.source_kind == ADMIN_NOTIFICATION_SOURCE, D.source_id == broadcast.id,
            D.status == "pending",
        ).values(status="cancelled", failure_category="campaign_cancelled",
                 finished_at=now, updated_at=now)
        .execution_options(synchronize_session=False)
    )).rowcount
    broadcast.status = "cancelled"
    broadcast.cancelled_at = now
    broadcast.cancelled_by_id = admin_id
    broadcast.updated_at = now
    return int(cancelled or 0)


async def fail_broadcast(db: AsyncSession, broadcast_id: str, reason: str,
                         *, now: Optional[datetime] = None) -> int:
    """Stop a broadcast that cannot succeed (the provider refuses the
    sender, the channel is not configured): its waiting deliveries are
    cancelled with the reason, so it does not fail them one by one."""
    now = now or _now()
    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if broadcast is None or broadcast.status not in ACTIVE_RAW:
        return 0
    D = NotificationDelivery
    stopped = (await db.execute(
        update(D).where(
            D.source_kind == ADMIN_NOTIFICATION_SOURCE, D.source_id == broadcast.id,
            D.status == "pending",
        ).values(status="cancelled", failure_category="campaign_failed",
                 failure_detail=reason[:120], finished_at=now, updated_at=now)
        .execution_options(synchronize_session=False)
    )).rowcount
    broadcast.status = "failed"
    broadcast.failure_reason = reason[:64]
    broadcast.queue_complete = True
    broadcast.completed_at = now
    broadcast.updated_at = now
    logger.error("[admin-notifications] broadcast stopped id=%s reason=%s cancelled=%s",
                 broadcast.id, reason, stopped)
    return int(stopped or 0)


# ── Figures ──────────────────────────────────────────────────────────────────

async def delivery_counts(db: AsyncSession, broadcast_id: str) -> dict:
    """The live totals, and why the failed and skipped ones were not sent."""
    D = NotificationDelivery
    rows = (await db.execute(
        select(D.status, D.failure_category, func.count(D.id)).where(
            D.source_kind == ADMIN_NOTIFICATION_SOURCE, D.source_id == broadcast_id,
        ).group_by(D.status, D.failure_category)
    )).all()
    by_status: dict[str, int] = {}
    reasons: dict[str, int] = {}
    # Why the ones still to send are waiting: quiet hours, the provider's
    # rate limit, a retry after a failed try - or nothing ("due").
    waiting: dict[str, int] = {}
    for status, category, count in rows:
        by_status[str(status)] = by_status.get(str(status), 0) + int(count)
        if status in FAILED_STATUSES or status in SKIPPED_STATUSES:
            key = str(category or status)
            reasons[key] = reasons.get(key, 0) + int(count)
        elif status in PENDING_STATUSES:
            key = "sending" if status == "sending" else str(category or "due")
            waiting[key] = waiting.get(key, 0) + int(count)
    next_attempt = None
    if waiting:
        next_attempt = (await db.execute(
            select(func.min(D.next_attempt_at)).where(
                D.source_kind == ADMIN_NOTIFICATION_SOURCE, D.source_id == broadcast_id,
                D.status == "pending",
            )
        )).scalar()
    return {
        "total": sum(by_status.values()),
        "pending": sum(by_status.get(s, 0) for s in PENDING_STATUSES),
        "sent": sum(by_status.get(s, 0) for s in SENT_STATUSES),
        "delivered": sum(by_status.get(s, 0) for s in ("delivered", "opened")),
        "failed": sum(by_status.get(s, 0) for s in FAILED_STATUSES),
        "skipped": sum(by_status.get(s, 0) for s in SKIPPED_STATUSES),
        "cancelled": sum(by_status.get(s, 0) for s in CANCELLED_STATUSES),
        "by_status": by_status,
        "reasons": reasons,
        "waiting": waiting,
        "next_attempt_at": _iso(next_attempt),
    }


async def refresh_stats(db: AsyncSession, broadcast_id: str, *, now: Optional[datetime] = None) -> Optional[dict]:
    """Count the deliveries onto the broadcast and settle its status: a
    broadcast whose every delivery has finished is complete. The caller
    commits."""
    now = now or _now()
    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if broadcast is None:
        return None
    counts = await delivery_counts(db, broadcast_id)
    _set_stats(broadcast, counts=counts, counted_at=_iso(now))
    if broadcast.status in ACTIVE_RAW and broadcast.queue_complete:
        if counts["pending"]:
            broadcast.status = "processing"
        else:
            broadcast.status = "completed"
            broadcast.completed_at = broadcast.completed_at or now
    broadcast.updated_at = now
    return counts


def display_status(broadcast: AdminNotificationBroadcast, counts: dict, now: datetime) -> str:
    """What the dashboard calls the broadcast's state."""
    if broadcast.status in ("cancelled", "failed"):
        return broadcast.status
    if broadcast.status == "completed":
        return "completed"
    if broadcast.scheduled_for is not None and broadcast.scheduled_for > now and not counts.get("sent"):
        return "scheduled"
    if not broadcast.queue_complete:
        return "queuing"
    if counts.get("pending"):
        return "sending" if counts.get("sent") or counts.get("failed") or counts.get("skipped") else "queued"
    return "completed"


async def _names(db: AsyncSession, ids: set[str]) -> dict[str, str]:
    ids = {i for i in ids if i}
    if not ids:
        return {}
    rows = (await db.execute(select(User.id, User.name, User.nickname).where(User.id.in_(ids)))).all()
    return {row.id: (row.nickname or row.name or "An administrator") for row in rows}


async def broadcast_dict(db: AsyncSession, broadcast: AdminNotificationBroadcast, *,
                         include_body: bool = True, live: bool = True,
                         names: Optional[dict[str, str]] = None) -> dict:
    now = _now()
    stored = _stats(broadcast)
    counts = await delivery_counts(db, broadcast.id) if live else None
    if counts is None or (counts["total"] == 0 and stored.get("counts", {}).get("total")):
        # The rows were pruned (or this is a list read): the totals last
        # counted onto the broadcast are what is known.
        counts = stored.get("counts") or {
            "total": 0, "pending": 0, "sent": 0, "delivered": 0, "failed": 0, "skipped": 0,
            "cancelled": 0, "by_status": {}, "reasons": {}, "waiting": {}, "next_attempt_at": None,
        }
    if names is None:
        names = await _names(db, {broadcast.created_by_id, broadcast.cancelled_by_id or ""})
    try:
        audience = audience_mod.parse_stored_audience(broadcast.audience_json)
    except audience_mod.AudienceValidationError:
        audience = {"kind": "selected"}
    result = {
        "id": broadcast.id,
        "channel": broadcast.channel,
        "purpose": broadcast.purpose or "announcement",
        "subject": broadcast.subject,
        "preview": _preview_line(broadcast.body),
        "audience": {
            "kind": audience.get("kind", "selected"),
            "description": audience_mod.describe(audience) if audience.get("kind") else "Picked people",
            "contact_count": len(audience.get("contacts") or []),
            "include_unverified": bool(audience.get("include_unverified")),
        },
        "sender_email": broadcast.sender_email,
        "sender_name": broadcast.sender_name,
        "status": display_status(broadcast, counts, now),
        "failure_reason": broadcast.failure_reason,
        "queue_complete": bool(broadcast.queue_complete),
        "recipient_count": int(broadcast.recipient_count or 0),
        "scheduled_for": _iso(broadcast.scheduled_for),
        "respect_quiet_hours": bool(broadcast.respect_quiet_hours) if broadcast.channel == "sms" else None,
        "created_at": _iso(broadcast.created_at),
        "updated_at": _iso(broadcast.updated_at),
        "completed_at": _iso(broadcast.completed_at),
        "cancelled_at": _iso(broadcast.cancelled_at),
        "created_by": {"name": names.get(broadcast.created_by_id, "An administrator")},
        "cancelled_by": ({"name": names.get(broadcast.cancelled_by_id, "An administrator")}
                         if broadcast.cancelled_by_id else None),
        "sms_segments": broadcast.sms_segments,
        "estimated_cost": ({"amount_minor": broadcast.estimated_cost_minor,
                            "currency": broadcast.cost_currency or "KES"}
                           if broadcast.estimated_cost_minor is not None else None),
        "delivery": {key: counts.get(key, 0) for key in (
            "total", "pending", "sent", "delivered", "failed", "skipped", "cancelled")}
        | {"by_status": counts.get("by_status", {}), "reasons": counts.get("reasons", {}),
           "waiting": counts.get("waiting", {}) if counts.get("pending") else {},
           "next_attempt_at": counts.get("next_attempt_at") if counts.get("pending") else None},
    }
    if include_body:
        result["body"] = broadcast.body
        if audience.get("contacts"):
            result["audience"]["contacts"] = audience["contacts"]
    return result


def _preview_line(body: Optional[str]) -> str:
    text = " ".join((body or "").split())
    return text if len(text) <= 140 else f"{text[:137]}..."


async def list_broadcasts(db: AsyncSession, *, limit: int, offset: int,
                          channel: Optional[str] = None, state: Optional[str] = None) -> dict:
    B = AdminNotificationBroadcast
    conditions = []
    if channel:
        conditions.append(B.channel == channel)
    if state == "active":
        conditions.append(B.status.in_(ACTIVE_RAW))
    elif state in ("completed", "cancelled", "failed"):
        conditions.append(B.status == state)
    total = int((await db.execute(select(func.count(B.id)).where(*conditions))).scalar() or 0)
    rows = (await db.execute(
        select(B).where(*conditions).order_by(B.created_at.desc(), B.id.desc()).limit(limit).offset(offset)
    )).scalars().all()
    names = await _names(db, {r.created_by_id for r in rows} | {r.cancelled_by_id or "" for r in rows})
    items = []
    recent = _now() - RECEIPT_WINDOW
    for row in rows:
        # Active broadcasts are counted live (their totals move), and so are
        # ones that finished lately - delivery reports keep arriving for a
        # while. Older ones read the totals stored when they finished.
        live = row.status in ACTIVE_RAW or (row.completed_at is not None and row.completed_at > recent)
        items.append(await broadcast_dict(db, row, include_body=False, live=live, names=names))
    return {"items": items, "total": total, "limit": limit, "offset": offset}


RECIPIENT_STATES = {
    "pending": PENDING_STATUSES,
    "sent": SENT_STATUSES,
    "failed": FAILED_STATUSES,
    "skipped": SKIPPED_STATUSES,
    "cancelled": CANCELLED_STATUSES,
}


async def recipients_page(db: AsyncSession, broadcast: AdminNotificationBroadcast, *,
                          state: Optional[str], query: Optional[str], limit: int, offset: int) -> dict:
    """Who a broadcast went to and what became of each: the account's name
    and the contact it was for, the outcome and why."""
    D = NotificationDelivery
    conditions = [D.source_kind == ADMIN_NOTIFICATION_SOURCE, D.source_id == broadcast.id]
    if state:
        conditions.append(D.status.in_(RECIPIENT_STATES[state]))
    statement = select(D, User.name, User.nickname, User.phone, User.email).join(
        User, User.id == D.recipient_id, isouter=True,
    ).where(*conditions)
    count_statement = select(func.count(D.id)).select_from(D).join(
        User, User.id == D.recipient_id, isouter=True,
    ).where(*conditions)
    if query and query.strip():
        term = f"%{query.strip()[:100]}%"
        match = or_(User.name.ilike(term), User.nickname.ilike(term), User.phone.ilike(term),
                    User.email.ilike(term))
        statement = statement.where(match)
        count_statement = count_statement.where(match)
    total = int((await db.execute(count_statement)).scalar() or 0)
    rows = (await db.execute(
        statement.order_by(D.updated_at.desc(), D.id).limit(limit).offset(offset)
    )).all()
    items = []
    for delivery, name, nickname, phone, email in rows:
        items.append({
            "name": name or nickname or "Deleted account",
            "contact": phone if broadcast.channel == "sms" else email,
            "status": delivery.status,
            "reason": delivery.failure_category,
            "attempts": int(delivery.attempts or 0),
            "accepted_at": _iso(delivery.accepted_at),
            "delivered_at": _iso(delivery.delivered_at),
            "next_attempt_at": _iso(delivery.next_attempt_at) if delivery.status == "pending" else None,
            "updated_at": _iso(delivery.updated_at),
        })
    return {"items": items, "total": total, "limit": limit, "offset": offset}


async def active_broadcast_ids(db: AsyncSession, *, limit: int = 20) -> list[str]:
    B = AdminNotificationBroadcast
    return list((await db.execute(
        select(B.id).where(B.status.in_(ACTIVE_RAW)).order_by(B.created_at).limit(limit)
    )).scalars().all())


async def due_expansions(db: AsyncSession, now: datetime, *, limit: int = 5) -> list[str]:
    B = AdminNotificationBroadcast
    return list((await db.execute(
        select(B.id).where(
            B.status.in_(ACTIVE_RAW), B.queue_complete.is_(False),
            or_(B.scheduled_for.is_(None), B.scheduled_for <= now),
        ).order_by(B.created_at).limit(limit)
    )).scalars().all())


async def estimate_sms_cost(db: AsyncSession, *, segments: int, recipients: int) -> Optional[tuple[int, str]]:
    """(minor units, currency) for `recipients` texts of `segments` each at the
    current provider's price in force, else its catalogue price; None when
    neither is known."""
    from api.core.sms import current_sms_provider_name
    from api.domains.service_costs.catalog import initial_unit_price_minor
    from api.models.service_cost import ServiceCatalog

    provider = current_sms_provider_name()
    if provider == "console":
        provider = "texin"
    service_key = f"sms.{provider}"
    unit: Optional[int] = None
    currency = "KES"
    try:
        from api.domains.service_costs.service import resolve_pricing

        service = (await db.execute(
            select(ServiceCatalog).where(ServiceCatalog.service_key == service_key)
        )).scalar_one_or_none()
        if service is not None:
            price = await resolve_pricing(db, service.id, _now())
            if price is not None:
                unit = int(price.unit_price_minor)
                currency = price.currency or "KES"
    except Exception as exc:  # noqa: BLE001 - an estimate must never block a send
        logger.info("[admin-notifications] price lookup failed err=%s", type(exc).__name__)
    if unit is None:
        unit = initial_unit_price_minor(service_key)
    if unit is None:
        return None
    return int(unit) * max(1, int(segments)) * max(0, int(recipients)), currency


def schedule_window(value: Optional[datetime], now: datetime) -> Optional[datetime]:
    """The naive-UTC start time, or None for "now". ValueError for a time in
    the past (beyond a minute's clock skew) or more than 30 days ahead."""
    if value is None:
        return None
    start = to_naive_utc(value)
    if start <= now + timedelta(seconds=60):
        if start < now - timedelta(minutes=1):
            raise ValueError("The scheduled time is in the past")
        return None
    if start > now + MAX_SCHEDULE_AHEAD:
        raise ValueError("Schedule at most 30 days ahead")
    return start


def started_at(broadcast: AdminNotificationBroadcast) -> datetime:
    return broadcast.scheduled_for or broadcast.created_at or _now()


__all__ = [
    "SenderValidationError", "BroadcastStateError", "ResolvedSender", "request_fingerprint",
    "idempotency_digest", "default_sender", "resolve_sender", "sender_for_broadcast",
    "sender_in_use", "expand_admin_broadcast", "cancel_broadcast", "fail_broadcast",
    "delivery_counts", "refresh_stats", "display_status", "broadcast_dict", "list_broadcasts",
    "recipients_page", "active_broadcast_ids", "due_expansions", "estimate_sms_cost",
    "schedule_window", "started_at", "MAX_AUDIENCE", "MAX_SEND_WINDOW", "BATCH_SIZE",
]
