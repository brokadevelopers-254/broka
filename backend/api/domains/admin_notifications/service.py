from __future__ import annotations

import hashlib
import json
import logging
from datetime import datetime
from typing import Optional

from sqlalchemy import func, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.email import admin_email_sender
from api.core.notification_outbox import PENDING, dialect_of, insert_ignoring_duplicates
from api.core.timeutil import to_naive_utc
from api.database import AsyncSessionLocal, User
from api.models.admin_notification import (
    ACCOUNT_EMAIL, ACCOUNT_PHONE, ADMIN_NOTIFICATION_SOURCE,
    AdminNotificationBroadcast, AdminNotificationSender,
)
from api.models.notification import NotificationDelivery
from api.domains.admin_notifications.audience import missing_recipients, parse_stored_audience


logger = logging.getLogger(__name__)
BATCH_SIZE = 1_000
PENDING_STATUSES = ("pending", "sending")
SENT_STATUSES = ("accepted", "delivered", "simulated")
FAILED_STATUSES = ("failed", "expired", "cancelled", "skipped")


class SenderValidationError(ValueError):
    pass


def _now(value: Optional[datetime] = None) -> datetime:
    return to_naive_utc(value) if value is not None else datetime.utcnow()


def request_fingerprint(*, channel: str, body: str, subject: Optional[str], audience: dict, sender: Optional[str]) -> str:
    payload = {
        "channel": channel,
        "body": body,
        "subject": subject,
        "audience": audience,
        "sender": sender,
    }
    return hashlib.sha256(
        json.dumps(payload, separators=(",", ":"), sort_keys=True).encode("utf-8")
    ).hexdigest()


def idempotency_digest(admin_id: str, path: str, key: str) -> str:
    return hashlib.sha256(f"{admin_id}\nPOST\n{path}\n{key}".encode("utf-8")).hexdigest()


async def resolve_sender(db: AsyncSession, email: Optional[str]) -> tuple[tuple[str, str], str]:
    default = admin_email_sender()
    if email is None:
        if default is None:
            raise SenderValidationError("The default sender is not configured")
        return default, default[1]
    if default is not None and email.lower() == default[1].lower():
        return default, default[1]
    row = (await db.execute(
        select(AdminNotificationSender).where(AdminNotificationSender.email == email.lower())
    )).scalar_one_or_none()
    if row is None:
        raise SenderValidationError("Choose a verified sender email")
    return (row.email, row.email), row.email


async def sender_for_broadcast(db: AsyncSession, broadcast: AdminNotificationBroadcast) -> tuple[str, str]:
    if broadcast.channel != "email":
        raise SenderValidationError("SMS broadcasts do not have an email sender")
    sender, _ = await resolve_sender(db, broadcast.sender_email)
    return sender


def _delivery_row(broadcast: AdminNotificationBroadcast, user: User, now: datetime) -> dict:
    destination = ACCOUNT_PHONE if broadcast.channel == "sms" else ACCOUNT_EMAIL
    return {
        "idempotency_key": f"admin:{broadcast.id}:{user.id}"[:160],
        "recipient_id": user.id,
        "source_kind": ADMIN_NOTIFICATION_SOURCE,
        "source_id": broadcast.id,
        "channel": broadcast.channel,
        "destination": destination,
        "destination_hint": None,
        "status": PENDING,
        "attempts": 0,
        "next_attempt_at": now,
        "created_at": now,
        "updated_at": now,
    }


async def expand_admin_broadcast(
    db: AsyncSession, broadcast_id: str, *, max_batches: int = 100,
) -> bool:
    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if broadcast is None or broadcast.queue_complete:
        return True
    if broadcast.status in ("cancelled", "failed"):
        return True
    try:
        audience = parse_stored_audience(broadcast.audience_json)
        for _ in range(max(1, max_batches)):
            now = _now()
            users = await missing_recipients(db, broadcast.id, audience, broadcast.channel, BATCH_SIZE)
            if not users:
                break
            rows = [_delivery_row(broadcast, user, now) for user in users]
            await db.execute(insert_ignoring_duplicates(
                dialect_of(db), rows, table=NotificationDelivery.__table__,
            ))
            await db.commit()
            if len(users) < BATCH_SIZE:
                break
        else:
            return False
        remaining = await missing_recipients(db, broadcast.id, audience, broadcast.channel, 1)
        now = _now()
        if remaining:
            broadcast.status = "queuing"
            broadcast.updated_at = now
            await db.commit()
            return False
        count = int((await db.execute(
            select(func.count(NotificationDelivery.id)).where(
                NotificationDelivery.source_kind == ADMIN_NOTIFICATION_SOURCE,
                NotificationDelivery.source_id == broadcast.id,
            )
        )).scalar() or 0)
        broadcast.queue_complete = True
        broadcast.recipient_count = count
        broadcast.status = "queued" if count else "completed"
        broadcast.completed_at = now if not count else None
        broadcast.updated_at = now
        await db.commit()
        return True
    except Exception:
        await db.rollback()
        raise


async def expand_due_admin_broadcasts(*, limit: int = 10) -> int:
    async with AsyncSessionLocal() as db:
        ids = (await db.execute(
            select(AdminNotificationBroadcast.id).where(
                AdminNotificationBroadcast.queue_complete.is_(False),
                AdminNotificationBroadcast.status.in_(("queuing", "queued", "processing")),
            ).order_by(AdminNotificationBroadcast.created_at).limit(limit)
        )).scalars().all()
    expanded = 0
    for broadcast_id in ids:
        try:
            async with AsyncSessionLocal() as db:
                if await expand_admin_broadcast(db, broadcast_id, max_batches=5):
                    expanded += 1
        except Exception as exc:
            logger.error(
                "[admin-notifications] audience expansion failed id=%s type=%s",
                broadcast_id, type(exc).__name__,
            )
    return expanded


async def refresh_broadcast(db: AsyncSession, broadcast_id: str) -> None:
    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if broadcast is None:
        return
    rows = (await db.execute(
        select(NotificationDelivery.status, func.count(NotificationDelivery.id)).where(
            NotificationDelivery.source_kind == ADMIN_NOTIFICATION_SOURCE,
            NotificationDelivery.source_id == broadcast_id,
        ).group_by(NotificationDelivery.status)
    )).all()
    counts = {str(status): int(count) for status, count in rows}
    pending = sum(counts.get(status, 0) for status in PENDING_STATUSES)
    now = _now()
    if not broadcast.queue_complete:
        status = "queuing"
    elif pending:
        status = "processing"
    else:
        status = "completed"
    broadcast.status = status
    broadcast.updated_at = now
    if status == "completed" and broadcast.completed_at is None:
        broadcast.completed_at = now


async def delivery_counts(db: AsyncSession, broadcast_id: str) -> dict[str, int]:
    rows = (await db.execute(
        select(NotificationDelivery.status, func.count(NotificationDelivery.id)).where(
            NotificationDelivery.source_kind == ADMIN_NOTIFICATION_SOURCE,
            NotificationDelivery.source_id == broadcast_id,
        ).group_by(NotificationDelivery.status)
    )).all()
    by_status = {str(status): int(count) for status, count in rows}
    return {
        "total": sum(by_status.values()),
        "pending": sum(by_status.get(status, 0) for status in PENDING_STATUSES),
        "sent": sum(by_status.get(status, 0) for status in SENT_STATUSES),
        "failed": sum(by_status.get(status, 0) for status in FAILED_STATUSES),
        "by_status": by_status,
    }


def _iso(value: Optional[datetime]) -> Optional[str]:
    if value is None:
        return None
    return to_naive_utc(value).isoformat() + "Z"


async def broadcast_dict(db: AsyncSession, broadcast: AdminNotificationBroadcast, *, include_body: bool = True) -> dict:
    counts = await delivery_counts(db, broadcast.id)
    if broadcast.status in ("cancelled", "failed"):
        status = broadcast.status
    elif not broadcast.queue_complete:
        status = "queuing"
    elif counts["pending"]:
        status = "processing"
    else:
        status = "completed"
    result = {
        "id": broadcast.id,
        "channel": broadcast.channel,
        "subject": broadcast.subject,
        "audience": parse_stored_audience(broadcast.audience_json),
        "sender_email": broadcast.sender_email,
        "status": status,
        "queue_complete": bool(broadcast.queue_complete),
        "recipient_count": int(broadcast.recipient_count or 0),
        "created_at": _iso(broadcast.created_at),
        "updated_at": _iso(broadcast.updated_at),
        "completed_at": _iso(broadcast.completed_at),
        "delivery": counts,
    }
    if include_body:
        result["body"] = broadcast.body
    return result


async def list_broadcasts(db: AsyncSession, *, limit: int, offset: int) -> dict:
    total = int((await db.execute(
        select(func.count(AdminNotificationBroadcast.id))
    )).scalar() or 0)
    rows = (await db.execute(
        select(AdminNotificationBroadcast)
        .order_by(AdminNotificationBroadcast.created_at.desc(), AdminNotificationBroadcast.id.desc())
        .limit(limit).offset(offset)
    )).scalars().all()
    items = []
    for row in rows:
        item = await broadcast_dict(db, row, include_body=False)
        items.append(item)
    return {"items": items, "total": total, "limit": limit, "offset": offset}


__all__ = [
    "SenderValidationError", "request_fingerprint", "idempotency_digest",
    "resolve_sender", "sender_for_broadcast", "expand_admin_broadcast",
    "expand_due_admin_broadcasts", "refresh_broadcast", "delivery_counts",
    "broadcast_dict", "list_broadcasts",
]
