"""The outbox: telling people about orders and conversations on every channel
they can be reached on - once each, and truthfully.

Two channels go through here, each to its own rows (api/models/notification
.py NotificationDelivery): texts through the existing SMS provider
(api/core/sms.py) and browser notifications (api/core/web_push.py). FCM to
the app keeps its own paths (store_orders/notify.py, core/message_push.py),
so each channel's state is its own: a push the phone took says nothing
about the text, and the reverse.

PLANNED IN THE CHANGE'S OWN TRANSACTION
=======================================
A delivery row is written in the transaction that makes the thing it
announces: an order event (store_orders/service._record), a chat message
(the session hook in core/conversation_reminders.py), a reminder firing. So
an order that did not commit is never announced, and one that did is never
forgotten by a restart: the rows are the queue.

ONE SEND PER CLAIM, NO CONNECTION HELD
======================================
process_one() claims a row with a conditional UPDATE (pending -> sending)
and commits; reads what it needs and ends that read; makes the provider
call with no database connection checked out; then records the answer
with another conditional UPDATE, on the claim it made. Two replicas, or a
request and the sweep, can both try - one of them sends.

A send that never reported back (the process died mid-call) is dealt with
by the sweep after CLAIM_SECONDS: a browser notification is sent again (the
same tag replaces itself); a text is not - it may already be on the phone -
and is recorded as `failed / outcome_unknown`.

WHAT EACH STATUS CLAIMS
=======================
  pending    waiting for its time: now, the store's five minutes, 07:00
             after quiet hours, or a retry
  sending    claimed by one sender
  accepted   the SMS provider or the push service took it. Not delivered.
  delivered  a receipt: the SMS provider's delivery report, or the browser's
             service worker saying it showed the notification
  opened     the notification was tapped
  failed     a refusal a retry cannot change, or out of tries
  cancelled  no longer true or needed: the order moved on, the conversation
             was answered or read, a newer notification replaced it
  skipped    not sent by choice: opted out, no number, no browser
  expired    waited past its use (MAX_AGE)
  simulated  development only: no SMS provider, logged and not sent

Every step is one log line - `NOTIFY_DELIVERY status=... delivery_id=...`
with ids and codes only, never a phone number, an endpoint or what a text
says.
"""
from __future__ import annotations

import asyncio
import contextvars
import hashlib
import hmac as _hmac
import logging
import uuid
from dataclasses import dataclass, field
from datetime import datetime, timedelta
from typing import Any, Awaitable, Callable, Iterable, Optional

from sqlalchemy import and_, delete, exists, func, insert, or_, select, update

from api.core.config import settings
from api.database import AsyncSessionLocal, RefreshToken, User
from api.models.notification import NotificationDelivery, WebPushSubscription
from api.models.admin_notification import ADMIN_NOTIFICATION_SOURCE

logger = logging.getLogger(__name__)

SMS = "sms"
EMAIL = "email"
WEB_PUSH = "web_push"

SOURCE_ADMIN = ADMIN_NOTIFICATION_SOURCE
SOURCE_ORDER = "store_order_notification"
SOURCE_REMINDER = "conversation_reminder"
SOURCE_MESSAGE = "chat_message"

PENDING = "pending"
SENDING = "sending"
ACCEPTED = "accepted"
DELIVERED = "delivered"
OPENED = "opened"
FAILED = "failed"
CANCELLED = "cancelled"
SKIPPED = "skipped"
EXPIRED = "expired"
SIMULATED = "simulated"
TERMINAL = (ACCEPTED, DELIVERED, OPENED, FAILED, CANCELLED, SKIPPED, EXPIRED, SIMULATED)

ACCOUNT_PHONE = "account_phone"

# Longer than any provider round trip (Texin 15s, a push service 10s).
CLAIM_SECONDS = 120
MAX_ATTEMPTS = {SMS: 4, EMAIL: 4, WEB_PUSH: 5}
# After the 1st, 2nd, 3rd... failed try.
RETRY_DELAYS_SECONDS = (60, 180, 600, 1800)
# An update older than this is noise: an order's text a day late, a chat
# notification half a day late. Quiet hours hold a text at most ten hours.
MAX_AGE = {SMS: timedelta(hours=24), EMAIL: timedelta(days=7), WEB_PUSH: timedelta(hours=12)}
PUSH_TTL_SECONDS = {SOURCE_ORDER: 24 * 3600, SOURCE_MESSAGE: 12 * 3600}
# One browser hears about one conversation at most once a minute: messages
# written meanwhile are folded into the next notification (the older rows
# are superseded), so a quick conversation is not a stream of buzzes.
PUSH_MIN_INTERVAL_SECONDS = 60
# Refusals that are not "gone" (403: keys rotated since it subscribed)
# before a browser's subscription is revoked.
MAX_REFUSALS = 3
BATCH = 100
RETENTION_DAYS = 90
REVOKED_SUBSCRIPTION_DAYS = 30


def _now() -> datetime:
    return datetime.utcnow()


def _uuid() -> str:
    return str(uuid.uuid4())


def log_event(_name: str, **fields) -> None:
    def fmt(v):
        if v is None or v == "":
            return "-"
        if isinstance(v, datetime):
            return v.isoformat() + "Z"
        return "_".join(str(v).split())
    logger.info("%s %s", _name, " ".join(f"{k}={fmt(v)}" for k, v in fields.items()))


def retry_delay(attempt: int) -> int:
    return RETRY_DELAYS_SECONDS[min(max(attempt, 1), len(RETRY_DELAYS_SECONDS)) - 1]


# ── Planning (inside the change's transaction) ───────────────────────────────

def insert_ignoring_duplicates(dialect: str, rows: list[dict], table=None):
    """INSERT that leaves an existing idempotency key (or open cycle) alone,
    in the one statement - no savepoint dance on PostgreSQL."""
    table = table if table is not None else NotificationDelivery.__table__
    if dialect == "postgresql":
        from sqlalchemy.dialects.postgresql import insert as pg_insert
        return pg_insert(table).values(rows).on_conflict_do_nothing()
    if dialect == "sqlite":
        from sqlalchemy.dialects.sqlite import insert as sqlite_insert
        return sqlite_insert(table).values(rows).on_conflict_do_nothing()
    return insert(table).values(rows)


def delivery_row(*, key: str, recipient_id: str, source_kind: str, source_id: str, channel: str,
                 destination: str, now: datetime, due: Optional[datetime] = None,
                 destination_hint: Optional[str] = None, order_id: Optional[str] = None,
                 conversation_key: Optional[str] = None, expect_status: Optional[str] = None,
                 expect_revision: Optional[int] = None, collapse_key: Optional[str] = None) -> dict:
    return {
        "id": _uuid(), "idempotency_key": key[:160], "recipient_id": recipient_id,
        "source_kind": source_kind, "source_id": source_id, "order_id": order_id,
        "conversation_key": conversation_key, "channel": channel, "destination": destination,
        "destination_hint": destination_hint, "status": PENDING, "attempts": 0,
        "next_attempt_at": due or now, "expect_status": expect_status,
        "expect_revision": expect_revision, "collapse_key": collapse_key,
        "created_at": now, "updated_at": now,
    }


async def active_subscriptions(db, user_id: str) -> list[tuple[str, Optional[str]]]:
    """(id, label) of the browsers this account turned notifications on in
    that have not been revoked. Whether each one's session is still signed
    in is asked when it is sent to."""
    return [(r[0], r[1]) for r in (await db.execute(
        select(WebPushSubscription.id, WebPushSubscription.label).where(
            WebPushSubscription.user_id == user_id, WebPushSubscription.revoked_at.is_(None))
    )).all()]


def dialect_of(db) -> str:
    bind = getattr(db, "bind", None) or db.get_bind()
    return bind.dialect.name


async def plan_order_notification(db, *, notification_id: str, order, recipient_id: str,
                                  push: bool, rule, now: datetime) -> list[str]:
    """The text and browser notifications for one StoreOrderNotification,
    in its transaction (store_orders/service._record). `rule` is the
    update's messages.SmsRule for this recipient, or None."""
    from api.core import web_push

    rows: list[dict] = []
    collapse = f"order:{order.id}"
    if push and web_push.available():
        for sub_id, label in await active_subscriptions(db, recipient_id):
            rows.append(delivery_row(
                key=f"order:{notification_id}:web_push:{sub_id}", recipient_id=recipient_id,
                source_kind=SOURCE_ORDER, source_id=notification_id, channel=WEB_PUSH,
                destination=sub_id, destination_hint=label, order_id=order.id,
                collapse_key=collapse, now=now))
    if rule is not None and settings.order_sms_enabled:
        wait = (settings.order_seller_sms_delay_seconds if rule.wait == "seller"
                else settings.order_buyer_sms_delay_seconds)
        rows.append(delivery_row(
            key=f"order:{notification_id}:sms", recipient_id=recipient_id,
            source_kind=SOURCE_ORDER, source_id=notification_id, channel=SMS,
            destination=ACCOUNT_PHONE, order_id=order.id, collapse_key=collapse,
            due=now + timedelta(seconds=wait), now=now,
            expect_status=order.status if rule.guard else None,
            expect_revision=int(order.revision or 0) if rule.guard else None))
    if rows:
        await db.execute(insert_ignoring_duplicates(dialect_of(db), rows))
    return [r["id"] for r in rows]


async def cancel_order_texts_moved_on(db, *, order_id: str, status: str, revision: int,
                                      now: datetime) -> None:
    """In the transaction of an order's next change: its waiting texts whose
    check that change has made false are cancelled now, not at their due
    time - "the store answered" is on the record the moment it happened."""
    D = NotificationDelivery
    await db.execute(
        update(D).where(
            D.order_id == order_id, D.channel == SMS, D.status == PENDING,
            or_(and_(D.expect_status.isnot(None), D.expect_status != status),
                and_(D.expect_revision.isnot(None), D.expect_revision != int(revision or 0))),
        ).values(status=CANCELLED, failure_category="order_moved_on", finished_at=now, updated_at=now)
        .execution_options(synchronize_session=False)
    )


# ── Sending ─────────────────────────────────────────────────────────────────

@dataclass
class Outcome:
    status: str
    category: Optional[str] = None
    detail: Optional[str] = None
    next_attempt_at: Optional[datetime] = None
    provider: Optional[str] = None
    provider_ref: Optional[str] = None
    destination_hint: Optional[str] = None
    # A deferral (quiet hours, a browser told a moment ago) made no attempt.
    refund_attempt: bool = False
    subscription_id: Optional[str] = None
    subscription_ok: bool = False
    subscription_refused: bool = False
    revoke_subscription: Optional[str] = None


@dataclass
class _Plan:
    outcome: Optional[Outcome] = None
    send: Optional[Callable[[], Awaitable[Any]]] = None
    interpret: Optional[Callable[[Any], Outcome]] = None
    meta: dict = field(default_factory=dict)


def _retry_or_fail(attempts: int, channel: str, category: str, now: datetime,
                   *, retry_after: Optional[int] = None, **extra) -> Outcome:
    if attempts < MAX_ATTEMPTS[channel]:
        wait = max(retry_delay(attempts), retry_after or 0)
        return Outcome(PENDING, category, next_attempt_at=now + timedelta(seconds=wait), **extra)
    return Outcome(FAILED, "retry_exhausted", detail=category, **extra)


async def dispatch(delivery_ids: Iterable[str]) -> None:
    """Send these now if they are due. Never raises."""
    for delivery_id in list(dict.fromkeys(i for i in delivery_ids if i)):
        try:
            await process_one(delivery_id)
        except Exception as exc:  # noqa: BLE001 - one row must not stop the rest
            logger.warning("[notify] delivery %s failed: %s", delivery_id, type(exc).__name__)


async def dispatch_sources(source_kind: str, source_ids: Iterable[str]) -> None:
    """After a commit: send what is due now of what these sources planned -
    browser notifications; the texts wait for their time and the sweep."""
    ids = [i for i in dict.fromkeys(source_ids) if i]
    if not ids:
        return
    D = NotificationDelivery
    try:
        async with AsyncSessionLocal() as db:
            due = (await db.execute(
                select(D.id).where(D.source_kind == source_kind, D.source_id.in_(ids),
                                   D.status == PENDING, D.next_attempt_at <= _now())
            )).scalars().all()
    except Exception as exc:  # noqa: BLE001 - the sweep sends them instead
        logger.warning("[notify] could not read due deliveries: %s", type(exc).__name__)
        return
    await dispatch(due)


_inflight: set = set()


def dispatch_later(delivery_ids: list[str], delay: float) -> None:
    """dispatch() after `delay` seconds, outside the request: in a fresh
    context, so Starlette's end-of-request cancellation cannot take it
    (core/message_push.py found the same). The rows are durable either way;
    the sweep sends anything this does not."""
    if not delivery_ids:
        return
    try:
        loop = asyncio.get_running_loop()
    except RuntimeError:
        return

    async def run():
        if delay > 0:
            await asyncio.sleep(delay)
        await dispatch(delivery_ids)

    task = loop.create_task(run(), context=contextvars.Context())
    _inflight.add(task)
    task.add_done_callback(_inflight.discard)


async def drain() -> None:
    """Wait for every dispatch_later task. For tests."""
    while _inflight:
        await asyncio.gather(*list(_inflight), return_exceptions=True)


async def process_one(delivery_id: str) -> Optional[str]:
    """Claim, decide, send, record one delivery. The status it ended in, or
    None when it was not this caller's to send (not due, or claimed)."""
    D = NotificationDelivery
    now = _now()
    async with AsyncSessionLocal() as db:
        claimed = await db.execute(
            update(D).where(D.id == delivery_id, D.status == PENDING,
                            or_(D.next_attempt_at.is_(None), D.next_attempt_at <= now))
            .values(status=SENDING, claimed_at=now, attempts=D.attempts + 1, updated_at=now)
            .execution_options(synchronize_session=False)
        )
        await db.commit()
        if claimed.rowcount != 1:
            return None
        row = (await db.execute(
            select(D).where(D.id == delivery_id).execution_options(populate_existing=True)
        )).scalar_one()
        try:
            plan = await _prepare(db, row, now)
        except Exception as exc:  # noqa: BLE001 - a bug here must not lose the row
            logger.error("[notify] could not prepare delivery %s: %s", delivery_id, type(exc).__name__)
            plan = _Plan(outcome=_retry_or_fail(row.attempts, row.channel, "internal_error", now))
        # Ends the read: nothing is held through the provider call.
        await db.commit()
    snapshot = {"channel": row.channel, "source": f"{row.source_kind}:{row.source_id}",
                "recipient_id": row.recipient_id, "attempt": row.attempts}
    if row.source_kind == SOURCE_ADMIN:
        snapshot["admin_broadcast_id"] = row.source_id
    outcome = plan.outcome
    if outcome is None:
        try:
            result = await plan.send()
            outcome = plan.interpret(result)
        except Exception as exc:  # noqa: BLE001 - the senders do not raise; if one does, try later
            logger.warning("[notify] send raised for %s: %s", delivery_id, type(exc).__name__)
            outcome = _retry_or_fail(row.attempts, row.channel, "send_error", _now())
    await _record(delivery_id, now, outcome, snapshot)
    return outcome.status


async def _record(delivery_id: str, claimed_at: datetime, outcome: Outcome, snapshot: dict) -> None:
    D = NotificationDelivery
    now = _now()
    values: dict = {"status": outcome.status, "updated_at": now,
                    "failure_category": outcome.category,
                    "failure_detail": (outcome.detail or None) and str(outcome.detail)[:120]}
    if outcome.destination_hint:
        values["destination_hint"] = outcome.destination_hint[:64]
    if outcome.status in (ACCEPTED, SIMULATED):
        values.update(accepted_at=now, provider=outcome.provider,
                      provider_ref=(outcome.provider_ref or None) and outcome.provider_ref[:255],
                      failure_category=None, failure_detail=None)
    if outcome.status == PENDING:
        values.update(next_attempt_at=outcome.next_attempt_at or now, claimed_at=None)
        if outcome.refund_attempt:
            values["attempts"] = D.attempts - 1
    else:
        values["finished_at"] = now
    if outcome.provider and "provider" not in values:
        values["provider"] = outcome.provider
    try:
        async with AsyncSessionLocal() as db:
            written = (await db.execute(
                update(D).where(D.id == delivery_id, D.status == SENDING, D.claimed_at == claimed_at)
                .values(**values).execution_options(synchronize_session=False)
            )).rowcount
            if not written and outcome.status == ACCEPTED:
                # The browser's receipt beat the push service's answer here:
                # the row is delivered already - keep that, add what was accepted.
                await db.execute(
                    update(D).where(D.id == delivery_id, D.status.in_((DELIVERED, OPENED)),
                                    D.accepted_at.is_(None))
                    .values(accepted_at=now, provider=outcome.provider,
                            provider_ref=values.get("provider_ref"), updated_at=now)
                    .execution_options(synchronize_session=False))
            await _subscription_after(db, outcome, now)
            if snapshot.get("admin_broadcast_id"):
                from api.domains.admin_notifications import service as admin_service
                await admin_service.refresh_broadcast(db, snapshot["admin_broadcast_id"])
            await db.commit()
    except Exception as exc:
        # The row stays claimed; the sweep settles it after CLAIM_SECONDS.
        logger.error("[notify] could not record delivery %s: %s", delivery_id, type(exc).__name__)
        return
    log_event("NOTIFY_DELIVERY", status=outcome.status, delivery_id=delivery_id,
              **snapshot, category=outcome.category, detail=outcome.detail,
              provider=outcome.provider, retry_at=outcome.next_attempt_at)


async def _subscription_after(db, outcome: Outcome, now: datetime) -> None:
    sid = outcome.subscription_id
    if not sid:
        return
    S = WebPushSubscription
    if outcome.revoke_subscription:
        await revoke_subscriptions(db, outcome.revoke_subscription, now=now, ids=[sid])
    elif outcome.subscription_ok:
        await db.execute(update(S).where(S.id == sid).values(
            last_success_at=now, failure_count=0, updated_at=now))
    elif outcome.subscription_refused:
        await db.execute(update(S).where(S.id == sid).values(
            last_failure_at=now, failure_count=S.failure_count + 1, updated_at=now))
        await db.execute(update(S).where(S.id == sid, S.revoked_at.is_(None),
                                         S.failure_count >= MAX_REFUSALS)
                         .values(revoked_at=now, revoke_reason="rejected", updated_at=now))


# ── Deciding what one delivery does ──────────────────────────────────────────

async def _prepare(db, row: NotificationDelivery, now: datetime) -> _Plan:
    if row.source_kind != SOURCE_ADMIN and row.created_at and row.created_at < now - MAX_AGE[row.channel]:
        return _Plan(Outcome(EXPIRED, "too_old"))
    user = (await db.execute(
        select(User.id, User.name, User.nickname, User.phone, User.phone_verified,
               User.email, User.account_status)
        .where(User.id == row.recipient_id)
    )).first()
    if user is None:
        return _Plan(Outcome(SKIPPED, "no_account"))
    if (user.account_status or "active") == "suspended":
        return _Plan(Outcome(SKIPPED, "account_suspended"))
    if row.source_kind == SOURCE_ADMIN:
        return await _admin_plan(db, row, user, now)

    if row.source_kind == SOURCE_ORDER:
        content = await _order_content(db, row)
    elif row.source_kind == SOURCE_REMINDER:
        from api.core import conversation_reminders
        content = await conversation_reminders.reminder_content(db, row, user, now)
    elif row.source_kind == SOURCE_MESSAGE:
        from api.core import conversation_reminders
        content = await conversation_reminders.message_push_content(db, row, now)
    else:
        return _Plan(Outcome(FAILED, "unknown_source"))
    if isinstance(content, Outcome):
        return _Plan(content)

    from api.core import notification_preferences as prefs
    preferences = await prefs.load(db, row.recipient_id)
    if row.channel == SMS:
        return _sms_plan(row, user, content, preferences, now)
    return await _push_plan(db, row, content, preferences, now)


async def _admin_plan(db, row: NotificationDelivery, user, now: datetime) -> _Plan:
    from api.core import email as email_module
    from api.core.email import (
        ADMIN_EMAIL_TIMEOUT, ADMIN_EMAIL_UNAVAILABLE, ADMIN_EMAIL_NO_MESSAGE_ID,
        admin_email_provider_key, send_admin_email,
    )
    from api.core.sms import SEND_ERRORS_RETRYABLE, normalize_ke_phone
    from api.domains.admin_notifications import service as admin_service
    from api.models.admin_notification import AdminNotificationBroadcast

    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == row.source_id)
    )).scalar_one_or_none()
    if broadcast is None:
        return _Plan(Outcome(CANCELLED, "source_gone"))
    if broadcast.channel != row.channel:
        return _Plan(Outcome(FAILED, "invalid_source"))
    if broadcast.status in ("cancelled", "failed"):
        return _Plan(Outcome(CANCELLED, "campaign_cancelled"))
    if not broadcast.queue_complete:
        return _Plan(Outcome(
            PENDING, "audience_expanding", next_attempt_at=now + timedelta(seconds=30),
            refund_attempt=True,
        ))

    if row.channel == SMS:
        phone = normalize_ke_phone(user.phone)
        if phone is None:
            return _Plan(Outcome(SKIPPED, "no_phone"))

        async def send_sms():
            return await _send_sms(phone, broadcast.body)

        def interpret_sms(result):
            sent, provider, ref, error = result
            if sent:
                return Outcome(
                    SIMULATED if provider == "console" else ACCEPTED,
                    provider=provider, provider_ref=ref,
                )
            if error in SEND_ERRORS_RETRYABLE or error is None:
                return _retry_or_fail(
                    row.attempts, SMS, error or "provider_unavailable", _now(), provider=provider,
                )
            category = {
                "invalid_phone": "no_phone", "outcome_unknown": "outcome_unknown",
                "not_configured": "not_configured",
            }.get(error, "provider_rejected")
            return Outcome(FAILED, category, detail=error, provider=provider)

        return _Plan(send=send_sms, interpret=interpret_sms)

    if row.channel == EMAIL:
        from api.core.email import normalize_admin_recipient
        try:
            email = normalize_admin_recipient(user.email or "")
        except ValueError:
            return _Plan(Outcome(SKIPPED, "no_email"))
        try:
            sender = await admin_service.sender_for_broadcast(db, broadcast)
        except admin_service.SenderValidationError:
            return _Plan(Outcome(FAILED, "sender_unverified"))
        if not email_module.settings.resend_api_key:
            return _Plan(Outcome(FAILED, "not_configured"))
        provider_key = admin_email_provider_key(
            broadcast.created_by_id, f"{broadcast.id}:{row.id}",
        )

        async def send_email():
            return await send_admin_email(
                to=email, subject=broadcast.subject or "", message=broadcast.body,
                provider_key=provider_key, sender_override=sender,
            )

        def interpret_email(result):
            if result.ok:
                return Outcome(ACCEPTED, provider="resend", provider_ref=result.message_id)
            if result.failure in (ADMIN_EMAIL_TIMEOUT, ADMIN_EMAIL_UNAVAILABLE, ADMIN_EMAIL_NO_MESSAGE_ID):
                return _retry_or_fail(
                    row.attempts, EMAIL, result.failure or "provider_unavailable", _now(),
                    provider="resend",
                )
            return Outcome(FAILED, result.failure or "provider_error", detail=result.failure, provider="resend")

        return _Plan(send=send_email, interpret=interpret_email)

    return _Plan(Outcome(FAILED, "invalid_channel"))


async def _order_content(db, row: NotificationDelivery):
    """What an order update says, or the Outcome that it no longer applies."""
    from api.domains.store_orders import lifecycle as lc
    from api.domains.store_orders import messages as msg
    from api.models.store import Store
    from api.models.store_order import StoreOrder, StoreOrderItem, StoreOrderNotification

    note = (await db.execute(
        select(StoreOrderNotification).where(StoreOrderNotification.id == row.source_id)
    )).scalar_one_or_none()
    order = (await db.execute(
        select(StoreOrder).where(StoreOrder.id == row.order_id).execution_options(populate_existing=True)
    )).scalar_one_or_none() if row.order_id else None
    if note is None or order is None:
        return Outcome(CANCELLED, "source_gone")
    if row.expect_status is not None and order.status != row.expect_status:
        return Outcome(CANCELLED, "order_moved_on", detail=order.status)
    if row.expect_revision is not None and int(order.revision or 0) != row.expect_revision:
        return Outcome(CANCELLED, "order_moved_on", detail=f"revision_{order.revision}")
    if row.channel == SMS and note.read_at is not None:
        rule = msg.SMS_RULES.get(note.kind)
        if rule is not None and rule.unless_seen:
            # Opened in the app or on the website since: they know.
            return Outcome(CANCELLED, "seen")
    if row.channel == WEB_PUSH and await _superseded(db, row):
        return Outcome(CANCELLED, "superseded")
    store = (await db.execute(select(Store.name, Store.slug).where(Store.id == order.store_id))).first()
    store_name = store.name if store else "The store"
    count = int((await db.execute(
        select(func.count()).select_from(StoreOrderItem).where(StoreOrderItem.order_id == order.id)
    )).scalar_one() or 0)
    total = order.total_minor if order.total_minor is not None else order.requested_subtotal_minor
    role = note.recipient_role
    if row.channel == SMS:
        return {"kind": note.kind, "role": role, "store_name": store_name, "reference": order.reference,
                "item_count": count, "total_minor": total,
                "link": f"{settings.store_link_base}/order/{order.reference}"}
    title, body = msg.web_push_note(note.kind, role, reference=order.reference, store_name=store_name)
    path = (f"/store/seller/orders/{order.id}" if role == lc.SELLER else f"/store/orders/{order.id}")
    return {"title": title, "body": body, "url": path, "tag": f"order-{order.reference}",
            "ttl": PUSH_TTL_SECONDS[SOURCE_ORDER], "renotify": True}


async def _superseded(db, row: NotificationDelivery) -> bool:
    """A newer notification for the same order or conversation is on its way
    to the same browser: this one would only be replaced by it."""
    if not row.collapse_key:
        return False
    D = NotificationDelivery
    # Rows planned in one instant (an album's photos, flushed together) are
    # ordered by id as well, so exactly one of them is the newest.
    newer = or_(D.created_at > row.created_at, and_(D.created_at == row.created_at, D.id > row.id))
    return (await db.execute(
        select(D.id).where(D.destination == row.destination, D.collapse_key == row.collapse_key,
                           newer, D.status.notin_((CANCELLED, SKIPPED, EXPIRED)))
        .limit(1)
    )).first() is not None


def quiet_hours_until(now: datetime) -> Optional[datetime]:
    """When a text that comes due at `now` (naive UTC) may go, if Kenya's
    quiet hours hold it (core/nudge_templates.py: 21:00-07:00); None when
    it may go now."""
    from datetime import timezone

    from api.core.nudge_templates import EAT, is_quiet_hours, next_send_time

    local = now.replace(tzinfo=timezone.utc).astimezone(EAT)
    if not is_quiet_hours(local):
        return None
    return next_send_time(local).astimezone(timezone.utc).replace(tzinfo=None)


def _sms_plan(row: NotificationDelivery, user, content: dict, preferences, now: datetime) -> _Plan:
    from api.core import notification_preferences as prefs
    from api.core.sms import normalize_ke_phone

    if row.source_kind == SOURCE_ORDER:
        switch, pref = settings.order_sms_enabled, prefs.ORDER_SMS
    else:
        switch, pref = settings.message_reminder_sms_enabled, prefs.MESSAGE_REMINDER_SMS
    if not switch:
        return _Plan(Outcome(SKIPPED, "channel_off"))
    if not prefs.effective_from(preferences, pref):
        return _Plan(Outcome(SKIPPED, "opted_out"))
    # The account's own number - the one its owner signs in with - never a
    # number typed into an order or a message.
    phone = (user.phone or "").strip()
    hint = prefs.masked_phone(phone)
    if not phone or normalize_ke_phone(phone) is None:
        return _Plan(Outcome(SKIPPED, "no_phone"))
    # A buyer is texted only on a number proven theirs with a code - every
    # storefront buyer and guest signs in with one. An app account that skipped
    # verifying its number may have typed someone else's, and that person must
    # not be told about this buyer's order or conversation. A store's texts
    # are unchanged: its number is the business account's own.
    if content.get("role") == "buyer" and not user.phone_verified:
        return _Plan(Outcome(SKIPPED, "phone_unverified", destination_hint=hint))
    wake = quiet_hours_until(now)
    if wake is not None:
        # Nobody is woken: the text goes at 07:00 Kenya time, if it is still
        # true then (every check above runs again).
        return _Plan(Outcome(PENDING, "quiet_hours", next_attempt_at=wake, refund_attempt=True,
                             destination_hint=hint))
    first = ((user.nickname or user.name or "").strip().split(" ") or [""])[0]
    text = _sms_body(row, content, first)
    if not text:
        return _Plan(Outcome(CANCELLED, "nothing_to_say"))

    async def send():
        return await _send_sms(phone, text)

    def interpret(result) -> Outcome:
        sent, provider, ref, error = result
        if sent:
            return Outcome(SIMULATED if provider == "console" else ACCEPTED, provider=provider,
                           provider_ref=ref, destination_hint=hint)
        from api.core.sms import SEND_ERRORS_RETRYABLE
        if error in SEND_ERRORS_RETRYABLE or error is None:
            return _retry_or_fail(row.attempts, SMS, error or "provider_unavailable", _now(),
                                  provider=provider, destination_hint=hint)
        category = {"invalid_phone": "no_phone", "outcome_unknown": "outcome_unknown",
                    "not_configured": "not_configured"}.get(error, "provider_rejected")
        return Outcome(FAILED, category, detail=error, provider=provider, destination_hint=hint)

    return _Plan(send=send, interpret=interpret)


def _sms_body(row: NotificationDelivery, content: dict, first_name: str) -> Optional[str]:
    if row.source_kind == SOURCE_ORDER:
        from api.domains.store_orders import messages as msg
        return msg.sms_text(content["kind"], content["role"], first_name=first_name,
                            store_name=content["store_name"], reference=content["reference"],
                            item_count=content["item_count"], total_minor=content["total_minor"],
                            link=content["link"])
    from api.core import conversation_reminders
    return conversation_reminders.sms_text(content, first_name)


def _provider_name(provider) -> str:
    names = {"TexinSMS": "texin", "AfricasTalkingSMS": "africas_talking",
             "ConsoleSMS": "console", "MobitechSMS": "mobitech"}
    return names.get(type(provider).__name__, type(provider).__name__.lower()[:40])


async def _send_sms(phone: str, text: str) -> tuple[bool, str, Optional[str], Optional[str]]:
    """(accepted, provider, provider's message id, why not) - through the one
    SMS provider BROKA has (api/core/sms.py)."""
    from api.core.sms import get_sms_provider

    provider = get_sms_provider()
    name = _provider_name(provider)
    try:
        sent = bool(await provider.send(phone, text))
    except Exception as exc:  # noqa: BLE001 - providers fail soft; a stand-in might not
        logger.warning("[notify] SMS provider raised: %s", type(exc).__name__)
        return False, name, None, "provider_unavailable"
    if sent:
        return True, name, getattr(provider, "last_message_id", None), None
    return False, name, None, getattr(provider, "last_error", None)


async def session_alive(db, session_id: Optional[str], now: Optional[datetime] = None) -> bool:
    """Whether the signed-in session a browser subscribed under still is:
    not signed out, revoked or suspended, and with a refresh token that has
    not run out. A session closed only for going quiet still counts - that
    is a person who closed the tab, the one a notification is for."""
    if not session_id:
        return False
    from api.models.user_activity import UserSession

    now = now or _now()
    ended = (await db.execute(
        select(UserSession.ended_at, UserSession.end_reason).where(UserSession.id == session_id)
    )).first()
    if ended is not None and ended.ended_at is not None and ended.end_reason != "inactive":
        return False
    return (await db.execute(
        select(RefreshToken.id).where(RefreshToken.session_id == session_id,
                                      RefreshToken.revoked_at.is_(None),
                                      RefreshToken.expires_at > now).limit(1)
    )).first() is not None


async def _push_plan(db, row: NotificationDelivery, content: dict, preferences,
                     now: datetime) -> _Plan:
    from api.core import notification_preferences as prefs
    from api.core import web_push

    if not web_push.available():
        return _Plan(Outcome(SKIPPED, "not_configured"))
    if not prefs.effective_from(preferences, prefs.BROWSER_PUSH):
        return _Plan(Outcome(SKIPPED, "opted_out"))
    S = WebPushSubscription
    sub = (await db.execute(select(S).where(S.id == row.destination))).scalar_one_or_none()
    if sub is None or sub.revoked_at is not None or sub.user_id != row.recipient_id:
        return _Plan(Outcome(SKIPPED, "subscription_revoked"))
    if not await session_alive(db, sub.session_id, now):
        # Signed out (or another account signed in on that browser): the
        # browser is no longer this person's to notify.
        return _Plan(Outcome(SKIPPED, "session_ended", subscription_id=sub.id,
                             revoke_subscription="session_ended"))
    if row.source_kind == SOURCE_MESSAGE and row.collapse_key:
        last = (await db.execute(
            select(func.max(NotificationDelivery.accepted_at)).where(
                NotificationDelivery.destination == row.destination,
                NotificationDelivery.collapse_key == row.collapse_key,
                NotificationDelivery.id != row.id)
        )).scalar()
        if last is not None and last > now - timedelta(seconds=PUSH_MIN_INTERVAL_SECONDS):
            return _Plan(Outcome(PENDING, "collapsing",
                                 next_attempt_at=last + timedelta(seconds=PUSH_MIN_INTERVAL_SECONDS),
                                 refund_attempt=True))
    payload = {
        "v": 1, "title": content["title"][:120], "body": content["body"][:240],
        "url": content["url"], "tag": content["tag"][:64],
        "renotify": bool(content.get("renotify", True)),
        "d": row.id, "t": receipt_token(row.id), "r": recipient_tag(row.recipient_id),
        "ts": int(now.timestamp() * 1000),
    }
    endpoint, p256dh, auth = sub.endpoint, sub.p256dh, sub.auth
    provider = web_push.provider_of(endpoint)
    topic = web_push.topic_for(content["tag"])

    async def send():
        return await web_push.send(endpoint=endpoint, p256dh=p256dh, auth=auth, payload=payload,
                                   ttl_seconds=content["ttl"], urgency="high", topic=topic)

    def interpret(result) -> Outcome:
        base = {"provider": provider, "subscription_id": sub.id, "destination_hint": sub.label}
        if result.accepted:
            return Outcome(ACCEPTED, provider_ref=result.provider_ref, subscription_ok=True, **base)
        if result.gone:
            return Outcome(FAILED, "subscription_expired", detail=str(result.status_code),
                           revoke_subscription="expired", **base)
        if result.retryable:
            return _retry_or_fail(row.attempts, WEB_PUSH, result.category, _now(),
                                  retry_after=result.retry_after_seconds, **base)
        if result.category == "not_configured":
            return Outcome(SKIPPED, "not_configured", **base)
        if result.category == "invalid_subscription":
            return Outcome(FAILED, "invalid_subscription", revoke_subscription="rejected", **base)
        return Outcome(FAILED, f"push_{result.category}", detail=str(result.status_code),
                       subscription_refused=result.category == "rejected", **base)

    return _Plan(send=send, interpret=interpret)


# ── Receipts ─────────────────────────────────────────────────────────────────

def receipt_token(delivery_id: str) -> str:
    """What the service worker sends back with a receipt: proof it holds the
    notification this row sent (it is inside the encrypted payload), without
    a session - the receipt is posted from the worker, often with the site
    closed."""
    from api.security import SECRET_KEY
    from api.core.web_push import b64url

    mac = _hmac.new(SECRET_KEY.encode(), f"broka-web-push-receipt:{delivery_id}".encode(), hashlib.sha256)
    return b64url(mac.digest())[:32]


def recipient_tag(user_id: str) -> str:
    """Who a browser notification is for, as the service worker can check
    against the account signed in on the browser - without the payload
    naming the account."""
    return hashlib.sha256(f"broka-recipient:{user_id}".encode()).hexdigest()[:24]


RECEIPT_EVENTS = ("shown", "shown_generic", "clicked")


async def record_push_receipt(delivery_id: str, token: str, event: str) -> bool:
    """The service worker showed (or the person tapped) this notification.
    Moves the row forward only; a repeated receipt changes nothing."""
    if event not in RECEIPT_EVENTS or not delivery_id or not token:
        return False
    if not _hmac.compare_digest(receipt_token(delivery_id), token):
        return False
    D = NotificationDelivery
    now = _now()
    async with AsyncSessionLocal() as db:
        if event == "clicked":
            result = await db.execute(
                update(D).where(D.id == delivery_id, D.channel == WEB_PUSH,
                                D.status.in_((SENDING, ACCEPTED, DELIVERED)))
                .values(status=OPENED, opened_at=now, delivered_at=func.coalesce(D.delivered_at, now),
                        updated_at=now).execution_options(synchronize_session=False))
        else:
            values = {"status": DELIVERED, "delivered_at": now, "updated_at": now}
            if event == "shown_generic":
                # It reached the browser, but another account is signed in
                # there: the worker showed a notice without the content.
                values["failure_category"] = "content_withheld"
            result = await db.execute(
                update(D).where(D.id == delivery_id, D.channel == WEB_PUSH,
                                D.status.in_((SENDING, ACCEPTED)))
                .values(**values).execution_options(synchronize_session=False))
        await db.commit()
    if result.rowcount:
        log_event("NOTIFY_RECEIPT", delivery_id=delivery_id, channel=WEB_PUSH, event=event)
    return bool(result.rowcount)


async def record_sms_receipt(provider_ref: str, status: str) -> int:
    """The SMS provider's delivery report for a text this outbox sent
    (routers/sms.py, Texin's /sms/texin/dlr). "sent" adds nothing to
    accepted; "delivered" is the carrier's word that it reached the phone."""
    if not provider_ref or status not in ("delivered", "failed", "rejected"):
        return 0
    D = NotificationDelivery
    now = _now()
    values = ({"status": DELIVERED, "delivered_at": now} if status == "delivered"
              else {"status": FAILED, "failure_category": f"carrier_{status}", "finished_at": now})
    async with AsyncSessionLocal() as db:
        result = await db.execute(
            update(D).where(D.channel == SMS, D.provider_ref == provider_ref, D.status == ACCEPTED)
            .values(updated_at=now, **values).execution_options(synchronize_session=False))
        await db.commit()
    if result.rowcount:
        log_event("NOTIFY_RECEIPT", channel=SMS, provider_ref=provider_ref, event=status)
    return int(result.rowcount or 0)


# ── Browser subscriptions ────────────────────────────────────────────────────

async def revoke_subscriptions(db, reason: str, *, now: Optional[datetime] = None,
                               ids: Optional[list[str]] = None, user_id: Optional[str] = None,
                               session_id: Optional[str] = None) -> int:
    """Stop notifying these browsers. The caller commits."""
    S = WebPushSubscription
    conditions = [S.revoked_at.is_(None)]
    if ids is not None:
        conditions.append(S.id.in_(ids))
    if user_id is not None:
        conditions.append(S.user_id == user_id)
    if session_id is not None:
        conditions.append(S.session_id == session_id)
    if len(conditions) == 1:
        return 0
    now = now or _now()
    result = await db.execute(
        update(S).where(*conditions).values(revoked_at=now, revoke_reason=reason[:32], updated_at=now)
        .execution_options(synchronize_session=False))
    if result.rowcount:
        log_event("WEB_PUSH_SUBSCRIPTION_REVOKED", reason=reason, count=result.rowcount,
                  user_id=user_id, session_id=session_id)
    return int(result.rowcount or 0)


async def cleanup_subscriptions(now: Optional[datetime] = None) -> dict:
    """Revoke browsers whose session has ended without anyone saying so
    (refresh tokens run out, a sign-out the browser never reported), and
    forget long-revoked ones."""
    from api.models.user_activity import UserSession

    S = WebPushSubscription
    now = now or _now()
    live_token = exists().where(RefreshToken.session_id == S.session_id,
                                RefreshToken.revoked_at.is_(None), RefreshToken.expires_at > now)
    ended = exists().where(UserSession.id == S.session_id, UserSession.ended_at.isnot(None),
                           UserSession.end_reason != "inactive")
    async with AsyncSessionLocal() as db:
        dead = (await db.execute(
            select(S.id).where(S.revoked_at.is_(None),
                               or_(S.session_id.is_(None), ~live_token, ended)).limit(500)
        )).scalars().all()
        revoked = await revoke_subscriptions(db, "session_ended", now=now, ids=list(dead)) if dead else 0
        gone = (await db.execute(
            delete(S).where(S.revoked_at.isnot(None),
                            S.revoked_at < now - timedelta(days=REVOKED_SUBSCRIPTION_DAYS))
        )).rowcount
        await db.commit()
    return {"revoked": revoked, "deleted": int(gone or 0)}


# ── The sweep (core/workers.py) ──────────────────────────────────────────────

async def process_due(now: Optional[datetime] = None, limit: int = BATCH) -> dict:
    """One pass: settle sends that never reported back, then send what is
    due. Safe on every replica at once - each row is claimed."""
    from api.domains.admin_notifications.service import expand_due_admin_broadcasts
    try:
        await expand_due_admin_broadcasts()
    except Exception as exc:
        logger.warning("[notify] admin audience expansion failed: %s", type(exc).__name__)
    D = NotificationDelivery
    now = now or _now()
    stale = now - timedelta(seconds=CLAIM_SECONDS)
    async with AsyncSessionLocal() as db:
        retried = (await db.execute(
            update(D).where(D.status == SENDING, D.claimed_at < stale, D.channel.in_((WEB_PUSH, EMAIL)))
            .values(status=PENDING, next_attempt_at=now, claimed_at=None, updated_at=now)
            .execution_options(synchronize_session=False))).rowcount
        lost = (await db.execute(
            update(D).where(D.status == SENDING, D.claimed_at < stale, D.channel == SMS)
            .values(status=FAILED, failure_category="outcome_unknown", finished_at=now, updated_at=now)
            .execution_options(synchronize_session=False))).rowcount
        due = (await db.execute(
            select(D.id).where(D.status == PENDING, D.next_attempt_at <= now)
            .order_by(D.next_attempt_at).limit(limit)
        )).scalars().all()
        await db.commit()
    if lost:
        log_event("NOTIFY_DELIVERY_LOST", channel=SMS, count=lost, category="outcome_unknown")
    report = {"due": len(due), "requeued": int(retried or 0), "lost": int(lost or 0)}
    for delivery_id in due:
        try:
            status = await process_one(delivery_id)
        except Exception as exc:  # noqa: BLE001
            logger.warning("[notify] sweep delivery %s failed: %s", delivery_id, type(exc).__name__)
            continue
        if status:
            report[status] = report.get(status, 0) + 1
    return report


async def prune(now: Optional[datetime] = None) -> int:
    """Forget finished deliveries older than RETENTION_DAYS."""
    D = NotificationDelivery
    cutoff = (now or _now()) - timedelta(days=RETENTION_DAYS)
    async with AsyncSessionLocal() as db:
        result = await db.execute(delete(D).where(D.created_at < cutoff, D.status.in_(TERMINAL)))
        await db.commit()
    return int(result.rowcount or 0)


# ── What the person can be shown ─────────────────────────────────────────────

def delivery_view(d: NotificationDelivery) -> dict:
    """One delivery as its own recipient may see it: the channel, where (a
    masked number, a browser's name), and what the provider or browser
    actually reported - accepted is never shown as delivered."""
    def iso(v):
        return v.isoformat() + "Z" if v else None
    return {
        "id": d.id, "channel": d.channel, "status": d.status,
        "destination": d.destination_hint, "attempts": d.attempts,
        "created_at": iso(d.created_at), "accepted_at": iso(d.accepted_at),
        "delivered_at": iso(d.delivered_at), "opened_at": iso(d.opened_at),
        "next_attempt_at": iso(d.next_attempt_at) if d.status == PENDING else None,
        "reason": d.failure_category,
    }
