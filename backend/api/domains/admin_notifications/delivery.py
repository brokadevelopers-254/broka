"""Sending administrator broadcasts: the outbox's broadcast lane.

The store-communications sweep (api/core/workers.py, every 30s) first sends
the order texts, chat reminders and browser notifications that are due
(notification_outbox.process_due, which leaves broadcast rows alone), then
gives broadcasts what is left of its pass here, at most
ADMIN_BROADCAST_PASS_SECONDS. So a broadcast to every user can never hold
an order text up behind it, and while one is sending the sweep comes back
within seconds instead of 30.

Within the lane, sends are rate-limited per channel (the provider's limit
is shared with the sign-up codes and Email Reply) and a few are in flight
at once. Each one goes through notification_outbox.process_one, so it is
claimed before it is sent, no database connection is held during the
provider call, and an email retried after a timeout carries the same
provider idempotency key.

Every check that decided the audience runs again for each person at send
time (admin_plan): a suspension, a flag, a number that lost its
verification, a "no" to offers. Texts that come due in Kenya's quiet hours
(21:00-07:00) wait for the morning unless the administrator sent an urgent
announcement. A broadcast the provider cannot send at all - the sender
refused, the channel not configured, fifty failures and not one accepted -
is stopped as a whole rather than failed one recipient at a time.
"""
from __future__ import annotations

import asyncio
import logging
import time
from datetime import datetime, timedelta
from typing import Optional

from sqlalchemy import select

from api.core.config import settings
from api.database import AsyncSessionLocal
from api.domains.admin_notifications import content, service
from api.models.admin_notification import (
    ADMIN_NOTIFICATION_SOURCE, PURPOSE_MARKETING, AdminNotificationBroadcast,
)
from api.models.notification import NotificationDelivery, NotificationPreference


logger = logging.getLogger(__name__)

# A failure of one of these says nothing about the recipient and will be the
# same for every other one: stop the broadcast.
FATAL_CATEGORIES = {
    "sender_refused": "The email provider refused the sender. Check that its domain is verified in Resend.",
    "sender_removed": "The sender was removed while the broadcast was sending.",
    "not_configured": "The channel is not configured on the server.",
}
# Failures before the first acceptance after which the provider is taken to
# be refusing the whole broadcast.
FAILURES_BEFORE_STOP = 50
DUE_PAGE = 200
BUSY_SLEEP_SECONDS = 2.0


def _now() -> datetime:
    return datetime.utcnow()


# ── One recipient ────────────────────────────────────────────────────────────

async def admin_plan(db, row: NotificationDelivery, user, now: datetime):
    """What one broadcast delivery does now (notification_outbox._prepare
    calls this for source_kind "admin_notification")."""
    from api.core import notification_outbox as outbox
    from api.core.email import (
        ADMIN_EMAIL_NO_MESSAGE_ID, ADMIN_EMAIL_PROVIDER_LIMIT, ADMIN_EMAIL_TIMEOUT,
        ADMIN_EMAIL_UNAVAILABLE, admin_email_provider_key, normalize_admin_recipient,
        send_broadcast_email,
    )
    from api.core.sms import SEND_ERRORS_RETRYABLE, normalize_ke_phone

    Outcome, Plan = outbox.Outcome, outbox._Plan
    broadcast = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == row.source_id)
    )).scalar_one_or_none()
    if broadcast is None:
        return Plan(Outcome(outbox.CANCELLED, "source_gone"))
    if broadcast.channel != row.channel:
        return Plan(Outcome(outbox.FAILED, "invalid_source"))
    if broadcast.status == "cancelled":
        return Plan(Outcome(outbox.CANCELLED, "campaign_cancelled"))
    if broadcast.status == "failed":
        return Plan(Outcome(outbox.CANCELLED, "campaign_failed"))
    if now > service.started_at(broadcast) + service.MAX_SEND_WINDOW:
        return Plan(Outcome(outbox.EXPIRED, "too_old"))
    if user.is_flagged or (user.trust_score is not None and user.trust_score < 20):
        return Plan(Outcome(outbox.SKIPPED, "account_restricted"))

    purpose = broadcast.purpose or "announcement"
    preferences = (await db.execute(
        select(NotificationPreference).where(NotificationPreference.user_id == row.recipient_id)
    )).scalar_one_or_none()
    name = content.first_name(user.name, user.nickname)

    if row.channel == outbox.SMS:
        try:
            audience = content_audience(broadcast)
        except ValueError:
            audience = {}
        phone = normalize_ke_phone(user.phone)
        hint = _masked_phone(user.phone)
        if phone is None:
            return Plan(Outcome(outbox.SKIPPED, "no_phone"))
        if not user.phone_verified and not audience.get("include_unverified"):
            return Plan(Outcome(outbox.SKIPPED, "phone_unverified", destination_hint=hint))
        if purpose == PURPOSE_MARKETING and not (preferences is not None and preferences.marketing_sms):
            return Plan(Outcome(outbox.SKIPPED, "opted_out", destination_hint=hint))
        if broadcast.respect_quiet_hours:
            wake = outbox.quiet_hours_until(now)
            if wake is not None:
                return Plan(Outcome(outbox.PENDING, "quiet_hours", next_attempt_at=wake,
                                    refund_attempt=True, destination_hint=hint))
        text = content.render_sms(broadcast.body, purpose, name)

        async def send_sms():
            return await outbox._send_sms(phone, text)

        def interpret_sms(result):
            sent, provider, ref, error = result
            if sent:
                return Outcome(outbox.SIMULATED if provider == "console" else outbox.ACCEPTED,
                               provider=provider, provider_ref=ref, destination_hint=hint)
            if error in SEND_ERRORS_RETRYABLE or error is None:
                return outbox._retry_or_fail(row.attempts, outbox.SMS, error or "provider_unavailable",
                                             _now(), provider=provider, destination_hint=hint)
            category = {"invalid_phone": "no_phone", "outcome_unknown": "outcome_unknown",
                        "not_configured": "not_configured", "invalid_content": "invalid_content",
                        }.get(error, "provider_rejected")
            return Outcome(outbox.FAILED, category, detail=error, provider=provider, destination_hint=hint)

        return Plan(send=send_sms, interpret=interpret_sms)

    if row.channel == outbox.EMAIL:
        try:
            email = normalize_admin_recipient(user.email or "")
        except ValueError:
            return Plan(Outcome(outbox.SKIPPED, "no_email"))
        hint = _masked_email(email)
        if not user.email_verified:
            return Plan(Outcome(outbox.SKIPPED, "email_unverified", destination_hint=hint))
        if purpose == PURPOSE_MARKETING:
            if not (preferences is not None and preferences.marketing_email):
                return Plan(Outcome(outbox.SKIPPED, "opted_out", destination_hint=hint))
        elif preferences is not None and preferences.announcement_email is False:
            return Plan(Outcome(outbox.SKIPPED, "unsubscribed", destination_hint=hint))
        base = content.public_base_url()
        if base is None:
            return Plan(Outcome(outbox.FAILED, "not_configured", detail="public_api_base_url"))
        try:
            sender = await service.sender_for_broadcast(db, broadcast)
        except service.SenderValidationError:
            return Plan(Outcome(outbox.FAILED, "sender_removed"))
        from api.core import email as email_module
        if not email_module.settings.resend_api_key:
            return Plan(Outcome(outbox.FAILED, "not_configured"))
        footer_lines, label = content.email_footer(purpose)
        link = content.unsubscribe_url(base, row.recipient_id, purpose)
        subject = content.personalise(broadcast.subject or "", name)
        body = content.personalise(broadcast.body, name)
        # One key per delivery row: a retry of this row is the same email to
        # Resend (it keeps a key 24 hours); another row never collides.
        provider_key = admin_email_provider_key(broadcast.created_by_id, f"{broadcast.id}:{row.id}")

        async def send_email():
            return await send_broadcast_email(
                to=email, subject=subject, message=body, from_header=sender.from_header,
                reply_to=sender.email, unsubscribe_url=link, unsubscribe_label=label,
                footer_lines=footer_lines, provider_key=provider_key,
            )

        def interpret_email(result):
            if result.ok:
                return Outcome(outbox.ACCEPTED, provider="resend", provider_ref=result.message_id,
                               destination_hint=hint)
            if result.failure == ADMIN_EMAIL_PROVIDER_LIMIT:
                # Our own pace is under Resend's, so this is the team's limit
                # shared with sign-up codes: wait as long as it says, and do
                # not count it as one of this email's tries.
                wait = max(5, int(result.retry_after or 0))
                return Outcome(outbox.PENDING, "provider_limit", provider="resend",
                               next_attempt_at=_now() + timedelta(seconds=wait),
                               refund_attempt=True, destination_hint=hint)
            if result.failure in (ADMIN_EMAIL_TIMEOUT, ADMIN_EMAIL_UNAVAILABLE, ADMIN_EMAIL_NO_MESSAGE_ID):
                return outbox._retry_or_fail(row.attempts, outbox.EMAIL, result.failure, _now(),
                                             provider="resend", destination_hint=hint)
            return Outcome(outbox.FAILED, result.failure or "provider_error", detail=result.failure,
                           provider="resend", destination_hint=hint)

        return Plan(send=send_email, interpret=interpret_email)

    return Plan(Outcome(outbox.FAILED, "invalid_channel"))


def content_audience(broadcast: AdminNotificationBroadcast) -> dict:
    from api.domains.admin_notifications.audience import parse_stored_audience

    return parse_stored_audience(broadcast.audience_json)


def _masked_phone(phone: Optional[str]) -> Optional[str]:
    from api.core.notification_preferences import masked_phone

    return masked_phone(phone)


def _masked_email(email: str) -> str:
    local, _, domain = email.partition("@")
    return f"{local[:1]}•••@{domain}"[:64]


# ── The lane ─────────────────────────────────────────────────────────────────

class _Pace:
    """At most `rate` starts a second, spread evenly. Per process: the
    sweep's scheduler lease keeps the lane to one replica at a time."""

    def __init__(self, rate: float):
        self.interval = 1.0 / rate if rate > 0 else 0.0
        self.next_at = 0.0

    def reserve(self) -> float:
        now = time.monotonic()
        start = max(now, self.next_at)
        self.next_at = start + self.interval
        return start - now


async def _due(limit: int, now: datetime) -> list[tuple[str, str, str]]:
    D = NotificationDelivery
    async with AsyncSessionLocal() as db:
        rows = (await db.execute(
            select(D.id, D.channel, D.source_id).where(
                D.source_kind == ADMIN_NOTIFICATION_SOURCE, D.status == "pending",
                D.next_attempt_at <= now,
            ).order_by(D.next_attempt_at, D.id).limit(limit)
        )).all()
    return [(row[0], row[1], row[2]) for row in rows]


async def run_broadcast_lane(*, budget_seconds: Optional[float] = None) -> dict:
    """One pass of broadcast work, within its time budget. `more` says there
    is more due right now, so the sweep should come back soon."""
    from api.core import notification_outbox as outbox

    budget = settings.admin_broadcast_pass_seconds if budget_seconds is None else budget_seconds
    deadline = time.monotonic() + max(0.0, budget)
    report: dict = {"expanded": 0, "attempted": 0, "more": False}
    now = _now()

    async with AsyncSessionLocal() as db:
        expansions = await service.due_expansions(db, now)
    for broadcast_id in expansions:
        if time.monotonic() >= deadline:
            report["more"] = True
            break
        try:
            async with AsyncSessionLocal() as db:
                done = await service.expand_admin_broadcast(db, broadcast_id, max_batches=5)
        except Exception as exc:  # noqa: BLE001 - one broadcast must not stop the others
            logger.error("[admin-notifications] expansion failed id=%s type=%s",
                         broadcast_id, type(exc).__name__)
            continue
        report["expanded"] += 1
        if not done:
            report["more"] = True

    paces = {
        outbox.SMS: _Pace(settings.admin_broadcast_sms_per_second),
        outbox.EMAIL: _Pace(settings.admin_broadcast_email_per_second),
    }
    limit = asyncio.Semaphore(max(1, settings.admin_broadcast_concurrency))
    touched: set[str] = set()
    stopped: dict[str, str] = {}
    # This pass's accepted and failed sends per broadcast.
    tallies: dict[str, dict[str, int]] = {}

    async def send(delivery_id: str, channel: str, broadcast_id: str, start_at: float) -> None:
        delay = start_at - time.monotonic()
        if delay > 0:
            await asyncio.sleep(delay)
        async with limit:
            # A send that would start after the budget waits for the next
            # pass (the row is still pending), so the pass ends on time.
            if time.monotonic() >= deadline:
                report["more"] = True
                return
            if broadcast_id in stopped:
                return
            try:
                outcome = await outbox.process_one_outcome(delivery_id)
            except Exception as exc:  # noqa: BLE001 - one row must not stop the rest
                logger.warning("[admin-notifications] delivery %s failed: %s",
                               delivery_id, type(exc).__name__)
                return
            touched.add(broadcast_id)
            report["attempted"] += 1
            if outcome is not None:
                report[outcome.status] = report.get(outcome.status, 0) + 1
                tally = tallies.setdefault(broadcast_id, {"sent": 0, "failed": 0})
                if outcome.status in (outbox.ACCEPTED, outbox.SIMULATED):
                    tally["sent"] += 1
                elif outcome.status == outbox.FAILED:
                    tally["failed"] += 1
                if outcome.status == outbox.FAILED and outcome.category in FATAL_CATEGORIES:
                    stopped.setdefault(broadcast_id, outcome.category)

    while time.monotonic() < deadline and not report["more"]:
        due = await _due(DUE_PAGE, _now())
        if not due:
            break
        async with asyncio.TaskGroup() as group:
            for delivery_id, channel, broadcast_id in due:
                if broadcast_id in stopped:
                    continue
                pace = paces.get(channel)
                start_at = time.monotonic() + (pace.reserve() if pace is not None else 0.0)
                if start_at >= deadline:
                    # Its pace slot is past the budget: the rest wait.
                    report["more"] = True
                    break
                group.create_task(send(delivery_id, channel, broadcast_id, start_at))
        # A provider that has refused every one of the first fifty is
        # refusing the broadcast, not fifty people.
        for broadcast_id, tally in tallies.items():
            if broadcast_id in stopped or tally["sent"] or tally["failed"] < FAILURES_BEFORE_STOP:
                continue
            if await _accepted_none(broadcast_id):
                stopped[broadcast_id] = "provider_rejecting"
        # A broadcast that cannot succeed is stopped now, so its remaining
        # rows are not picked up again by the next page.
        for broadcast_id, reason in list(stopped.items()):
            await _stop(broadcast_id, reason)

    await _settle(touched, stopped)
    if not report["more"] and await _due(1, _now()):
        report["more"] = True
    return report


async def _accepted_none(broadcast_id: str) -> bool:
    async with AsyncSessionLocal() as db:
        counts = await service.delivery_counts(db, broadcast_id)
    return counts["sent"] == 0 and counts["failed"] >= FAILURES_BEFORE_STOP


async def _stop(broadcast_id: str, reason: str) -> None:
    try:
        async with AsyncSessionLocal() as db:
            await service.fail_broadcast(db, broadcast_id, reason)
            await db.commit()
    except Exception as exc:  # noqa: BLE001 - _settle tries again
        logger.warning("[admin-notifications] stop failed id=%s type=%s", broadcast_id, type(exc).__name__)


async def _settle(touched: set[str], stopped: dict[str, str]) -> None:
    """Count every broadcast this pass sent for (and any whose figures are
    stale), stop the ones that cannot succeed, and mark the finished ones
    complete."""
    now = _now()
    async with AsyncSessionLocal() as db:
        active = await service.active_broadcast_ids(db)
    for broadcast_id in list(dict.fromkeys([*touched, *stopped, *active])):
        try:
            async with AsyncSessionLocal() as db:
                reason = stopped.get(broadcast_id)
                broadcast = (await db.execute(
                    select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
                    .execution_options(populate_existing=True)
                )).scalar_one_or_none()
                if broadcast is None:
                    continue
                if reason is None and broadcast_id not in touched and not _stale(broadcast, now):
                    continue
                if reason is None and broadcast.status in service.ACTIVE_RAW:
                    # Checked before the status is settled: a broadcast whose
                    # every send was refused is a failure, not "completed".
                    counts = await service.delivery_counts(db, broadcast_id)
                    if counts["sent"] == 0 and counts["failed"] >= FAILURES_BEFORE_STOP:
                        reason = "provider_rejecting"
                if reason is not None and broadcast.status in service.ACTIVE_RAW:
                    await service.fail_broadcast(db, broadcast_id, reason, now=now)
                await service.refresh_stats(db, broadcast_id, now=now)
                await db.commit()
        except Exception as exc:  # noqa: BLE001 - figures are retried next pass
            logger.warning("[admin-notifications] settle failed id=%s type=%s",
                           broadcast_id, type(exc).__name__)


def _stale(broadcast: AdminNotificationBroadcast, now: datetime) -> bool:
    from api.core.timeutil import parse_iso_to_naive_utc

    counted = service._stats(broadcast).get("counted_at")
    if not counted:
        return True
    try:
        return now - parse_iso_to_naive_utc(counted) > timedelta(minutes=2)
    except ValueError:
        return True


__all__ = ["admin_plan", "run_broadcast_lane", "FATAL_CATEGORIES", "BUSY_SLEEP_SECONDS"]
