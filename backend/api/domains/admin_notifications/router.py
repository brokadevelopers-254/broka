"""/admin/notifications: administrator SMS and email broadcasts.

    GET   /config                       what this server can send, and how fast
    GET   /senders                      the default sender and verified ones, with
                                        whether Resend will send from each domain
    POST  /senders/request              email a one-time code to a new sender
    POST  /senders/verify               prove it; the sender can be used
    PATCH /senders/{id}                 rename it (the From name)
    POST  /senders/{id}/remove          stop using it
    POST  /recipients/lookup            find people by name, phone or email, or
                                        check a pasted list - never by account id
    POST  /preview                      who an audience reaches, and why not the rest
    POST  /test                         one message to the administrator, now
    POST  /sms, /email                  queue a broadcast (X-Idempotency-Key)
    GET   ""                            history
    GET   /{id}                         one broadcast with live totals
    GET   /{id}/recipients              who it went to and what became of each
    POST  /{id}/cancel                  stop what has not been sent yet

Contacts travel in request bodies, never in query strings: a URL ends up in
access logs. Audit rows record who did what, the channel, the purpose and
counts - never a message, an address or a number.

Failures the dashboard should show as written carry X-Error-Code; its proxy
relays those (and only those) even when the status is 5xx.
"""
from __future__ import annotations

import json
import logging
from datetime import datetime
from typing import Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator
from sqlalchemy import or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core import email as email_module
from api.core.audit import record_audit
from api.core.client_ip import client_ip, client_ip_or_none
from api.core.config import settings
from api.core.email import (
    ADMIN_EMAIL_MESSAGE_MAX, ADMIN_EMAIL_RECIPIENT_MAX, ADMIN_EMAIL_SUBJECT_MAX,
    SENDER_NAME_MAX, clean_admin_message, clean_admin_subject, clean_sender_name,
    domain_status_for, normalize_admin_recipient, resend_domain_statuses,
)
from api.core.idempotency import IdempotencyResult, idempotency_guard
from api.core.permissions import Permission, require_any_permission, require_permission
from api.core.admin_security import (
    AdminActor, get_security_settings, require_actor_permission, require_user_permission,
)
from api.core.config import settings as _settings
from api.database import AsyncSessionLocal
from api.domains.admin_governance.approvals import (
    ExecutionResult, approval_pending_body, register_approval_spec, stage_approval,
)
from api.core.rate_limit import (
    admin_notification_send_limiter, admin_notification_test_limiter,
    admin_sender_otp_limiter, otp_request_limiter, otp_verify_limiter,
)
from api.core.sms import current_sms_provider_name
from api.database import OtpPurpose, User, get_db, release_connection
from api.domains.admin_notifications import audience as audience_mod
from api.domains.admin_notifications import content, service
from api.domains.auth.service import AuthService
from api.models.admin_notification import (
    PURPOSE_ANNOUNCEMENT, PURPOSE_MARKETING, AdminNotificationBroadcast, AdminNotificationSender,
)
from api.models.notification import NotificationPreference


router = APIRouter()
logger = logging.getLogger(__name__)
SMS_MESSAGE_MAX = 1_600
MAX_AUDIENCE = service.MAX_AUDIENCE
Purpose = Literal["announcement", "marketing"]


def _problem(status: int, code: str, message: str) -> HTTPException:
    return HTTPException(status_code=status, detail=message, headers={"X-Error-Code": code})


# ── Request bodies ───────────────────────────────────────────────────────────

class AudienceIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    kind: Literal["all", "selected"] = "all"
    contacts: Optional[list[str]] = Field(default=None, max_length=audience_mod.MAX_CONTACTS)
    include_unverified: bool = False
    # The first release's filters. Still accepted; the dashboard now picks people.
    search: Optional[str] = Field(default=None, max_length=100)
    phone: Optional[str] = Field(default=None, max_length=64)
    name: Optional[str] = Field(default=None, max_length=100)
    email: Optional[str] = Field(default=None, max_length=254)

    @model_validator(mode="after")
    def _valid(self):
        audience_mod.normalize_audience(self.as_dict())
        return self

    def as_dict(self) -> dict:
        return self.model_dump(exclude_none=True)

    def normalized(self) -> dict:
        return audience_mod.normalize_audience(self.as_dict())


def _sms_message(value: str) -> str:
    value = clean_admin_message(value)
    if len(value) > SMS_MESSAGE_MAX:
        raise ValueError(f"The SMS message can be at most {SMS_MESSAGE_MAX} characters")
    content.check_placeholders(value)
    return value


class PreviewIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    channel: Literal["sms", "email"]
    purpose: Purpose = PURPOSE_ANNOUNCEMENT
    audience: AudienceIn


class LookupIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    channel: Literal["sms", "email"]
    purpose: Purpose = PURPOSE_ANNOUNCEMENT
    include_unverified: bool = False
    # A search by name, phone or email, or the entries of a pasted list.
    query: Optional[str] = Field(default=None, max_length=100)
    contacts: Optional[list[str]] = Field(default=None, max_length=audience_mod.MAX_CONTACTS)

    @model_validator(mode="after")
    def _one(self):
        if bool(self.query) == bool(self.contacts):
            raise ValueError("Send a search or a list of contacts")
        if self.query is not None and len(self.query) < 2:
            raise ValueError("Type at least two characters to search")
        return self


class _Schedule(BaseModel):
    scheduled_for: Optional[datetime] = None


class SmsBroadcastIn(_Schedule):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    message: str = Field(min_length=1, max_length=SMS_MESSAGE_MAX)
    audience: AudienceIn
    purpose: Purpose = PURPOSE_ANNOUNCEMENT
    respect_quiet_hours: bool = True

    @field_validator("message")
    @classmethod
    def _message(cls, value: str) -> str:
        return _sms_message(value)


class EmailBroadcastIn(_Schedule):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    subject: str = Field(min_length=1, max_length=ADMIN_EMAIL_SUBJECT_MAX)
    message: str = Field(min_length=1, max_length=ADMIN_EMAIL_MESSAGE_MAX)
    audience: AudienceIn
    purpose: Purpose = PURPOSE_ANNOUNCEMENT
    sender: Optional[str] = Field(default=None, max_length=ADMIN_EMAIL_RECIPIENT_MAX)

    @field_validator("subject")
    @classmethod
    def _subject(cls, value: str) -> str:
        value = clean_admin_subject(value)
        content.check_placeholders(value, "subject")
        return value

    @field_validator("message")
    @classmethod
    def _message(cls, value: str) -> str:
        value = clean_admin_message(value)
        content.check_placeholders(value)
        return value

    @field_validator("sender")
    @classmethod
    def _sender(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        return normalize_admin_recipient(value)


class TestIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    channel: Literal["sms", "email"]
    purpose: Purpose = PURPOSE_ANNOUNCEMENT
    message: str = Field(min_length=1, max_length=ADMIN_EMAIL_MESSAGE_MAX)
    subject: Optional[str] = Field(default=None, max_length=ADMIN_EMAIL_SUBJECT_MAX)
    sender: Optional[str] = Field(default=None, max_length=ADMIN_EMAIL_RECIPIENT_MAX)
    # Where the test goes: the administrator's own number or address unless
    # another is given.
    to: Optional[str] = Field(default=None, max_length=ADMIN_EMAIL_RECIPIENT_MAX)

    @model_validator(mode="after")
    def _valid(self):
        if self.channel == "sms":
            self.message = _sms_message(self.message)
            if self.subject is not None or self.sender is not None:
                raise ValueError("An SMS test has no subject or sender")
        else:
            self.message = clean_admin_message(self.message)
            content.check_placeholders(self.message)
            if not self.subject:
                raise ValueError("Enter a subject")
            self.subject = clean_admin_subject(self.subject)
            content.check_placeholders(self.subject, "subject")
            if self.sender is not None:
                self.sender = normalize_admin_recipient(self.sender)
        return self


class SenderRequestIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    email: str = Field(min_length=1, max_length=ADMIN_EMAIL_RECIPIENT_MAX)
    display_name: Optional[str] = Field(default=None, max_length=SENDER_NAME_MAX)

    @field_validator("email")
    @classmethod
    def _email(cls, value: str) -> str:
        return normalize_admin_recipient(value).lower()

    @field_validator("display_name")
    @classmethod
    def _name(cls, value: Optional[str]) -> Optional[str]:
        return clean_sender_name(value)


class SenderVerifyIn(SenderRequestIn):
    code: str = Field(min_length=4, max_length=12, pattern=r"^\s*\d{4,12}\s*$")


class SenderUpdateIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    display_name: Optional[str] = Field(default=None, max_length=SENDER_NAME_MAX)

    @field_validator("display_name")
    @classmethod
    def _name(cls, value: Optional[str]) -> Optional[str]:
        return clean_sender_name(value)


# ── Helpers ──────────────────────────────────────────────────────────────────

def _sms_configured() -> bool:
    return current_sms_provider_name() != "console" or not settings.is_production


def _email_configured() -> bool:
    return bool(email_module.settings.resend_api_key)


def _rate_per_minute(channel: str) -> int:
    rate = settings.admin_broadcast_sms_per_second if channel == "sms" else settings.admin_broadcast_email_per_second
    return max(1, int(rate * 60))


async def _resolve_audience(db: AsyncSession, audience: dict) -> tuple[Optional[list[str]], list[str]]:
    """(account ids the picked contacts name, contacts that name nobody).
    None for an audience that is not a pick."""
    contacts = audience.get("contacts")
    if audience.get("kind") != "selected" or not contacts:
        return None, []
    found = await audience_mod.resolve_contacts(db, contacts)
    ids = list(dict.fromkeys(entry["id"] for entry in found.values()))
    unmatched = [contact for contact in contacts if contact not in found]
    return ids, unmatched


def _check_widening(channel: str, purpose: str, audience: dict) -> None:
    if audience.get("include_unverified") and (channel != "sms" or purpose != PURPOSE_ANNOUNCEMENT):
        raise _problem(422, "unverified_not_allowed",
                       "Unverified numbers can be included only in an SMS announcement")


async def _preview(db: AsyncSession, channel: str, purpose: str, audience: dict) -> dict:
    _check_widening(channel, purpose, audience)
    user_ids, unmatched = await _resolve_audience(db, audience)
    figures = await audience_mod.breakdown(db, audience, channel, purpose, user_ids=user_ids)
    people = await audience_mod.sample(db, audience, channel, purpose, user_ids=user_ids)
    count = figures["reachable"]
    return {
        "count": count,
        "matched": figures["matched"],
        "excluded": figures["excluded"],
        "unverified_phones": figures["unverified_phones"],
        "unmatched": unmatched[:200],
        "unmatched_count": len(unmatched),
        "sample": people,
        "max_audience": MAX_AUDIENCE,
        "allowed": 0 < count <= MAX_AUDIENCE,
        "send_rate_per_minute": _rate_per_minute(channel),
    }


def _sender_dict(row: AdminNotificationSender, statuses: Optional[dict], names: dict[str, str]) -> dict:
    return {
        "id": row.id,
        "email": row.email,
        "display_name": row.display_name,
        "from_header": email_module.sender_from_header(row.email, row.display_name),
        "reply_to": row.email,
        "is_default": False,
        "verified_at": service._iso(row.verified_at),
        "added_by": names.get(row.created_by_id),
        "domain_status": domain_status_for(row.email, statuses),
    }


async def _admin_names(db: AsyncSession, ids: set[str]) -> dict[str, str]:
    ids = {i for i in ids if i}
    if not ids:
        return {}
    rows = (await db.execute(select(User.id, User.name, User.nickname).where(User.id.in_(ids)))).all()
    return {row.id: (row.nickname or row.name or "An administrator") for row in rows}


def _broadcast_fingerprint(*, channel: str, body: str, subject: Optional[str], audience: dict,
                           sender_email: Optional[str], purpose: str,
                           scheduled_for: Optional[datetime], respect_quiet_hours: bool) -> str:
    return service.request_fingerprint(
        channel=channel, body=body, subject=subject, audience=audience, sender=sender_email,
        purpose=purpose, scheduled_for=scheduled_for, respect_quiet_hours=respect_quiet_hours,
    )


async def _existing_broadcast(db: AsyncSession, admin: User, path: str, key: str,
                              fingerprint: str) -> Optional[AdminNotificationBroadcast]:
    digest = service.idempotency_digest(admin.id, path, key)
    row = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.idempotency_key == digest)
    )).scalar_one_or_none()
    if row is None:
        return None
    if row.request_fingerprint != fingerprint:
        raise _problem(409, "idempotency_conflict", "This request key belongs to a different message")
    return row


def _require_key(idempotency: IdempotencyResult) -> str:
    if not idempotency.key:
        raise _problem(400, "idempotency_key_required", "X-Idempotency-Key is required")
    return idempotency.key


async def _queue(
    db: AsyncSession, request: Optional[Request], admin: User, idempotency: IdempotencyResult, *,
    channel: str, purpose: str, body: str, subject: Optional[str], audience_in: AudienceIn,
    sender: Optional[service.ResolvedSender], scheduled_for: Optional[datetime],
    respect_quiet_hours: bool, commit: bool = True, path_override: Optional[str] = None,
) -> dict:
    key = _require_key(idempotency)
    path = path_override or (request.url.path if request is not None else "")
    try:
        audience = audience_in.normalized()
        start = service.schedule_window(scheduled_for, service._now())
    except (audience_mod.AudienceValidationError, ValueError) as exc:
        raise _problem(422, "invalid_broadcast", str(exc)) from exc
    _check_widening(channel, purpose, audience)
    if channel == "email":
        # Quiet hours are about phones buzzing at night; an email waits in
        # the inbox.
        respect_quiet_hours = True
    if purpose == PURPOSE_MARKETING and not respect_quiet_hours:
        raise _problem(422, "quiet_hours_required", "Offers are never texted during quiet hours")
    fingerprint = _broadcast_fingerprint(
        channel=channel, body=body, subject=subject, audience=audience,
        sender_email=sender.email if sender else None, purpose=purpose,
        scheduled_for=scheduled_for, respect_quiet_hours=respect_quiet_hours,
    )
    existing = await _existing_broadcast(db, admin, path, key, fingerprint)
    if existing is not None:
        # The same request again (a retry after a lost answer): its first
        # result, and nothing queued twice.
        return await service.broadcast_dict(db, existing)

    if channel == "sms":
        analysis = content.sms_analysis(body, purpose)
        if not analysis["sent_text"].strip():
            raise _problem(422, "sms_empty",
                           "Nothing in this message can be sent by SMS (emoji and accents are removed)")
    user_ids, unmatched = await _resolve_audience(db, audience)
    figures = await audience_mod.breakdown(db, audience, channel, purpose, user_ids=user_ids)
    count = figures["reachable"]
    if count == 0:
        raise _problem(422, "audience_empty", "Nobody in this audience can be reached")
    if count > MAX_AUDIENCE:
        raise _problem(422, "audience_too_large",
                       f"This audience has {count:,} recipients; the maximum is {MAX_AUDIENCE:,}")

    await admin_notification_send_limiter.check_and_record(admin.id)
    now = service._now()
    row = AdminNotificationBroadcast(
        channel=channel,
        purpose=purpose,
        subject=subject,
        body=body,
        audience_json=json.dumps(audience, separators=(",", ":"), sort_keys=True),
        sender_email=sender.email if sender else None,
        sender_name=sender.name if sender else None,
        status="queuing",
        queue_complete=False,
        recipient_count=count,
        idempotency_key=service.idempotency_digest(admin.id, path, key),
        request_fingerprint=fingerprint,
        created_by_id=admin.id,
        created_at=now,
        updated_at=now,
        scheduled_for=start,
        respect_quiet_hours=respect_quiet_hours,
    )
    if channel == "sms":
        row.sms_segments = analysis["segments"]
        estimate = await service.estimate_sms_cost(db, segments=analysis["segments"], recipients=count)
        if estimate is not None:
            row.estimated_cost_minor, row.cost_currency = estimate
    db.add(row)
    try:
        await db.flush()
        if user_ids is not None:
            # A pick is resolved now - the people the administrator saw are
            # the people it goes to - and queued in this same transaction.
            ids = await audience_mod.eligible_ids(db, audience, channel, purpose, user_ids=user_ids)
            await service._insert_deliveries(db, row, ids, now)
            row.queue_complete = True
            row.recipient_count = len(ids)
            row.status = "processing"
        if commit:
            await db.commit()
        else:
            await db.flush()
    except Exception:
        if not commit:
            raise
        await db.rollback()
        existing = await _existing_broadcast(db, admin, path, key, fingerprint)
        if existing is not None:
            return await service.broadcast_dict(db, existing)
        raise
    ip_addr = client_ip_or_none(request) if request is not None else None
    await record_audit(
        db, admin.id, "admin_notification_queued", "admin_notification", row.id,
        detail=json.dumps({
            "channel": channel, "purpose": purpose, "audience": audience["kind"],
            "recipients": row.recipient_count, "unmatched": len(unmatched),
            "scheduled": start is not None,
            "sender_domain": sender.email.rpartition("@")[2] if sender else None,
        }, separators=(",", ":"), sort_keys=True),
        ip_address=ip_addr,
    )
    if commit:
        await db.commit()
        if user_ids is None and start is None:
            # The first page now, so the dashboard sees the queue moving; the
            # broadcast lane writes the rest.
            await service.expand_admin_broadcast(db, row.id, max_batches=1)
    return await service.broadcast_dict(db, row)


# ── Capabilities ─────────────────────────────────────────────────────────────

@router.get("/config")
async def notification_config(
    admin: User = Depends(require_any_permission(Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_COMMUNICATIONS)),
):
    default = service.default_sender()
    provider = current_sms_provider_name()
    return {
        "sms": {
            "configured": _sms_configured(),
            "provider": provider,
            "simulated": provider == "console",
            "per_minute": _rate_per_minute("sms"),
            "max_length": SMS_MESSAGE_MAX,
            "opt_out_line": content.sms_opt_out_line(),
            "gsm7_only": provider in ("texin", "console"),
        },
        "email": {
            "configured": _email_configured() and default is not None,
            "unsubscribe_ready": content.public_base_url() is not None,
            "per_minute": _rate_per_minute("email"),
            "default_sender": default.from_header if default else None,
        },
        "quiet_hours": {"start": "21:00", "end": "07:00", "timezone": "Africa/Nairobi"},
        "max_audience": MAX_AUDIENCE,
        "max_contacts": audience_mod.MAX_CONTACTS,
        "max_schedule_days": service.MAX_SCHEDULE_AHEAD.days,
        "placeholders": [content.FIRST_NAME],
    }


# ── Senders ──────────────────────────────────────────────────────────────────

@router.get("/senders")
async def list_senders(
    refresh: bool = Query(False),
    admin: User = Depends(require_any_permission(Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_COMMUNICATIONS, Permission.MANAGE_NOTIFICATION_SENDERS)),
    db: AsyncSession = Depends(get_db),
):
    rows = (await db.execute(
        select(AdminNotificationSender).where(AdminNotificationSender.revoked_at.is_(None))
        .order_by(AdminNotificationSender.created_at, AdminNotificationSender.id)
    )).scalars().all()
    names = await _admin_names(db, {row.created_by_id for row in rows})
    await release_connection(db, before="admin_sender_domains")
    statuses = await resend_domain_statuses(refresh=refresh)
    items = []
    default = service.default_sender()
    if default is not None:
        items.append({
            "id": "default", "email": default.email, "display_name": default.name,
            "from_header": default.from_header, "reply_to": default.email, "is_default": True,
            "verified_at": None, "added_by": None,
            "domain_status": domain_status_for(default.email, statuses),
        })
    items.extend(_sender_dict(row, statuses, names) for row in rows
                 if default is None or row.email.lower() != default.email.lower())
    return {"items": items, "domains_checked": statuses is not None}


@router.post("/senders/request")
async def request_sender(
    body: SenderRequestIn,
    request: Request,
    admin: User = Depends(require_user_permission(Permission.MANAGE_NOTIFICATION_SENDERS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    default = service.default_sender()
    if default is not None and body.email == default.email.lower():
        raise _problem(409, "sender_exists", "This is already the default sender")
    if await service.active_sender_row(db, body.email) is not None:
        raise _problem(409, "sender_exists", "This sender is already verified")
    # Per administrator and per address, so neither a stuck tab nor a script
    # can mail codes to an inbox over and over; per caller address on top.
    await admin_sender_otp_limiter.check_and_record(admin.id)
    await otp_request_limiter.check_and_record(f"email:{body.email}")
    await otp_request_limiter.check_and_record(f"ip:{client_ip(request)}")
    await release_connection(db, before="admin_sender_otp_request")
    result = await AuthService(db).request_email_otp(body.email, purpose=OtpPurpose.admin_sender)
    return result


@router.post("/senders/verify")
async def verify_sender(
    body: SenderVerifyIn,
    request: Request,
    admin: User = Depends(require_user_permission(Permission.MANAGE_NOTIFICATION_SENDERS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    existing = await service.active_sender_row(db, body.email)
    if existing is not None:
        names = await _admin_names(db, {existing.created_by_id})
        return _sender_dict(existing, None, names)
    await otp_verify_limiter.check_and_record(f"email:{body.email}")
    await AuthService(db).verify_email_otp(body.email, body.code.strip(), purpose=OtpPurpose.admin_sender)
    now = service._now()
    row = (await db.execute(
        select(AdminNotificationSender).where(AdminNotificationSender.email == body.email)
    )).scalar_one_or_none()
    if row is None:
        row = AdminNotificationSender(email=body.email, verified_at=now, created_by_id=admin.id,
                                      created_at=now)
        db.add(row)
    else:
        # A removed sender proved again: it comes back as a new verification.
        row.revoked_at = None
        row.revoked_by_id = None
        row.verified_at = now
        row.created_by_id = admin.id
    row.display_name = body.display_name
    row.updated_at = now
    await db.flush()
    await record_audit(
        db, admin.id, "admin_notification_sender_verified", "admin_notification_sender", row.id,
        detail=json.dumps({"domain": body.email.rpartition("@")[2]}, separators=(",", ":")),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    names = await _admin_names(db, {admin.id})
    await release_connection(db, before="admin_sender_domains")
    statuses = await resend_domain_statuses()
    return _sender_dict(row, statuses, names)


async def _sender_row(db: AsyncSession, sender_id: str) -> AdminNotificationSender:
    row = (await db.execute(
        select(AdminNotificationSender).where(
            AdminNotificationSender.id == sender_id, AdminNotificationSender.revoked_at.is_(None),
        )
    )).scalar_one_or_none()
    if row is None:
        raise _problem(404, "sender_not_found", "Sender not found")
    return row


@router.patch("/senders/{sender_id}")
async def update_sender(
    sender_id: str,
    body: SenderUpdateIn,
    request: Request,
    admin: User = Depends(require_user_permission(Permission.MANAGE_NOTIFICATION_SENDERS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    row = await _sender_row(db, sender_id)
    row.display_name = body.display_name
    row.updated_at = service._now()
    await record_audit(
        db, admin.id, "admin_notification_sender_renamed", "admin_notification_sender", row.id,
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    names = await _admin_names(db, {row.created_by_id})
    return _sender_dict(row, None, names)


@router.post("/senders/{sender_id}/remove")
async def remove_sender(
    sender_id: str,
    request: Request,
    admin: User = Depends(require_user_permission(Permission.MANAGE_NOTIFICATION_SENDERS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    row = await _sender_row(db, sender_id)
    if await service.sender_in_use(db, row.email):
        raise _problem(409, "sender_in_use",
                       "A broadcast from this sender is still sending. Stop it or let it finish first.")
    now = service._now()
    row.revoked_at = now
    row.revoked_by_id = admin.id
    row.updated_at = now
    await record_audit(
        db, admin.id, "admin_notification_sender_removed", "admin_notification_sender", row.id,
        detail=json.dumps({"domain": row.email.rpartition("@")[2]}, separators=(",", ":")),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return {"ok": True, "id": row.id}


# ── Audience ─────────────────────────────────────────────────────────────────

def _reason(user, preferences, channel: str, purpose: str, include_unverified: bool) -> Optional[str]:
    """Why this person would not be sent to, or None when they would."""
    if user.account_status == "suspended":
        return "suspended"
    if user.is_flagged or (user.trust_score is not None and user.trust_score < audience_mod.TRUST_FLOOR):
        return "restricted"
    if channel == "sms":
        if not user.phone:
            return "no_phone"
        if not user.phone_verified and not include_unverified:
            return "phone_unverified"
        if purpose == PURPOSE_MARKETING and not (preferences and preferences.marketing_sms):
            return "not_opted_in"
        return None
    if not user.email:
        return "no_email"
    if not user.email_verified:
        return "email_unverified"
    if purpose == PURPOSE_MARKETING and not (preferences and preferences.marketing_email):
        return "not_opted_in"
    if purpose != PURPOSE_MARKETING and preferences is not None and preferences.announcement_email is False:
        return "unsubscribed"
    return None


@router.post("/recipients/lookup")
async def lookup_recipients(
    body: LookupIn,
    admin: User = Depends(require_permission(Permission.SEND_ADMIN_NOTIFICATIONS)),
    db: AsyncSession = Depends(get_db),
):
    """People for the dashboard's picker: each with the contact that picks
    them (their phone number - unique to an account), whether this
    broadcast would reach them and, if not, why."""
    include_unverified = body.include_unverified and body.channel == "sms" and body.purpose == PURPOSE_ANNOUNCEMENT
    columns = (User.id, User.name, User.nickname, User.phone, User.phone_verified, User.email,
               User.email_verified, User.account_status, User.is_flagged, User.trust_score)
    invalid: list[str] = []
    unmatched: list[str] = []
    keyed: list[tuple[str, object]] = []
    if body.query:
        term = audience_mod._like_term(body.query)
        digits = "".join(ch for ch in body.query if ch.isdigit())
        conditions = [audience_mod._name_match(term), User.email.ilike(term, escape="\\")]
        if len(digits) >= 4:
            tail = digits[-9:] if len(digits) >= 9 else digits
            conditions.append(audience_mod._phone_digits(User.phone).like(f"%{tail}%"))
        rows = (await db.execute(
            select(*columns).where(or_(*conditions)).order_by(User.name, User.id).limit(20)
        )).all()
        keyed = [(row.phone, row) for row in rows]
    else:
        contacts, invalid = audience_mod.split_contacts(body.contacts or [])
        found = await audience_mod.resolve_contacts(db, contacts)
        ids = list(dict.fromkeys(entry["id"] for entry in found.values()))
        by_id = {row.id: row for row in (await db.execute(select(*columns).where(User.id.in_(ids)))).all()} if ids else {}
        seen: set[str] = set()
        for contact in contacts:
            entry = found.get(contact)
            if entry is None:
                unmatched.append(contact)
                continue
            if entry["id"] in seen:
                continue
            seen.add(entry["id"])
            keyed.append((contact, by_id[entry["id"]]))
    ids = [row.id for _, row in keyed]
    prefs = {p.user_id: p for p in (await db.execute(
        select(NotificationPreference).where(NotificationPreference.user_id.in_(ids))
    )).scalars().all()} if ids else {}
    items = []
    for contact, row in keyed:
        reason = _reason(row, prefs.get(row.id), body.channel, body.purpose, include_unverified)
        items.append({
            "key": row.phone or contact,
            "matched_by": contact if not body.query else None,
            "name": row.name or row.nickname or "Unnamed account",
            "phone": row.phone,
            "phone_verified": bool(row.phone_verified),
            "email": row.email,
            "email_verified": bool(row.email_verified),
            "reachable": reason is None,
            "reason": reason,
        })
    return {"items": items, "unmatched": unmatched[:200], "invalid": invalid[:200]}


@router.post("/preview")
async def preview_audience(
    body: PreviewIn,
    admin: User = Depends(require_any_permission(Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_BROADCASTS)),
    db: AsyncSession = Depends(get_db),
):
    try:
        audience = body.audience.normalized()
    except audience_mod.AudienceValidationError as exc:
        raise _problem(422, "invalid_audience", str(exc)) from exc
    result = await _preview(db, body.channel, body.purpose, audience)
    if body.channel == "sms":
        result["unit_price"] = None
        estimate = await service.estimate_sms_cost(db, segments=1, recipients=1)
        if estimate is not None:
            result["unit_price"] = {"amount_minor": estimate[0], "currency": estimate[1]}
    return result


# ── Test ─────────────────────────────────────────────────────────────────────

@router.post("/test")
async def send_test(
    body: TestIn,
    request: Request,
    admin: User = Depends(require_permission(Permission.SEND_ADMIN_NOTIFICATIONS)),
    db: AsyncSession = Depends(get_db),
):
    """One message, now, exactly as a recipient gets it - personalised with
    the administrator's own name, with the opt-out line or the unsubscribe
    footer - to the administrator's own number or address unless another is
    given. Nothing is queued and no consent applies: it is not a broadcast."""
    await admin_notification_test_limiter.check_and_record(admin.id)
    name = content.first_name(admin.name, admin.nickname)
    if body.channel == "sms":
        from api.core.notification_outbox import _send_sms
        from api.core.sms import normalize_ke_phone

        target = body.to or admin.phone
        phone = normalize_ke_phone(target)
        if phone is None:
            raise _problem(422, "invalid_test_target", "Enter a valid phone number for the test")
        if not _sms_configured():
            raise _problem(503, "sms_not_configured", "SMS sending is not configured on this server")
        text = content.render_sms(body.message, body.purpose, name)
        if not content.sms_analysis(body.message, body.purpose)["sent_text"].strip():
            raise _problem(422, "sms_empty", "Nothing in this message can be sent by SMS")
        await release_connection(db, before="admin_notification_test_sms")
        sent, provider, ref, error = await _send_sms(phone, text)
        outcome = {"ok": bool(sent), "channel": "sms", "to": f"+{phone}", "provider": provider,
                   "simulated": provider == "console", "failure": None if sent else (error or "provider_error")}
    else:
        if not _email_configured():
            raise _problem(503, "email_not_configured", "Email sending is not configured on this server")
        base = content.public_base_url()
        if base is None:
            raise _problem(503, "unsubscribe_not_configured",
                           "Set PUBLIC_API_BASE_URL (this API's public https address) so emails can carry an unsubscribe link")
        try:
            target = normalize_admin_recipient(body.to or admin.email or "")
        except ValueError as exc:
            raise _problem(422, "invalid_test_target",
                           "Your account has no email address: enter one for the test") from exc
        try:
            sender = await service.resolve_sender(db, body.sender)
        except service.SenderValidationError as exc:
            raise _problem(422, "sender_unverified", str(exc)) from exc
        footer_lines, label = content.email_footer(body.purpose)
        link = content.unsubscribe_url(base, admin.id, body.purpose)
        await release_connection(db, before="admin_notification_test_email")
        result = await email_module.send_broadcast_email(
            to=target, subject=content.personalise(body.subject or "", name),
            message=content.personalise(body.message, name), from_header=sender.from_header,
            reply_to=sender.email, unsubscribe_url=link, unsubscribe_label=label,
            footer_lines=footer_lines, provider_key=None,
        )
        outcome = {"ok": result.ok, "channel": "email", "to": target, "provider": "resend",
                   "simulated": False, "failure": result.failure}
    await record_audit(
        db, admin.id, "admin_notification_test_sent", "admin_notification", "test",
        detail=json.dumps({"channel": body.channel, "purpose": body.purpose, "ok": outcome["ok"],
                           "failure": outcome["failure"]}, separators=(",", ":"), sort_keys=True),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return outcome


# ── Broadcasts ───────────────────────────────────────────────────────────────

def _redis_idem_client():
    if not _settings.redis_enabled:
        return None
    try:
        import redis.asyncio as aioredis
        return aioredis.from_url(_settings.redis_url, decode_responses=True, socket_connect_timeout=2)
    except Exception:
        return None


@register_approval_spec("communications.mass_send", Permission.SEND_ADMIN_NOTIFICATIONS, target_type="broadcast")
async def _exec_mass_send(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    """Execute an approved mass SMS/email broadcast inside the approval transaction."""
    channel = payload["channel"]
    if channel == "sms" and not _sms_configured():
        raise HTTPException(status_code=503, detail="SMS sending is not configured on this server")
    if channel == "email":
        if not _email_configured():
            raise HTTPException(status_code=503, detail="Email sending is not configured on this server")
        if content.public_base_url() is None:
            raise HTTPException(status_code=503, detail="PUBLIC_API_BASE_URL is not configured for unsubscribe links")

    initiator_id = payload.get("_initiator_id") or actor.user_id
    initiator = (await db.execute(select(User).where(User.id == initiator_id))).scalar_one_or_none()
    if initiator is None:
        raise HTTPException(status_code=404, detail="Initiating administrator account no longer exists")

    sender = None
    if channel == "email":
        try:
            sender = await service.resolve_sender(db, payload.get("sender_email"))
        except service.SenderValidationError as exc:
            raise _problem(422, "sender_unverified", str(exc)) from exc

    client_key = payload["client_idempotency_key"]
    path = payload["path"]
    idem = IdempotencyResult(key=client_key, cached=False, response=None, redis_client=None, redis_key=None)
    audience_in = AudienceIn(**payload["audience"])

    result = await _queue(
        db, None, initiator, idem,
        channel=channel, purpose=payload["purpose"], body=payload["body"],
        subject=payload.get("subject"), audience_in=audience_in, sender=sender,
        scheduled_for=(datetime.fromisoformat(payload["scheduled_for"]) if payload.get("scheduled_for") else None),
        respect_quiet_hours=bool(payload.get("respect_quiet_hours", True)),
        commit=False, path_override=path,
    )
    broadcast_id = result["id"]

    # Capture Redis reservation coordinates so post-commit we also persist the
    # real broadcast response into the original idempotency reservation.
    from api.core.idempotency import redis_key as _rkey_fn, request_scope as _req_scope
    scope_str = f"user:{initiator_id}\nPOST\n{path}"
    rkey = _rkey_fn(client_key, scope_str)

    async def _post_commit() -> None:
        try:
            async with AsyncSessionLocal() as fresh:
                row = await fresh.get(AdminNotificationBroadcast, broadcast_id)
                if row is not None and not row.queue_complete and row.scheduled_for is None and row.status == "queuing":
                    await service.expand_admin_broadcast(fresh, broadcast_id, max_batches=1)
        except Exception:
            logger.warning("[admin_notifications] post-approval expansion will resume via worker")
        rclient = _redis_idem_client()
        if rclient is not None:
            try:
                real_idem = IdempotencyResult(
                    key=client_key, cached=False, response=None,
                    redis_client=rclient, redis_key=rkey,
                )
                await real_idem.store(result)
            finally:
                try:
                    await rclient.aclose()
                except Exception:
                    pass

    after_state = {"broadcast_id": broadcast_id, "status": result.get("status"), "recipient_count": result.get("recipient_count")}
    await record_audit(
        db, actor.user_id, "admin_notification_mass_approved", "admin_notification", broadcast_id,
        detail=f"Mass {channel} broadcast initiated by {initiator_id} approved by {actor.user_id}: {reason}",
        ip_address=ip or None,
        before={"status": "pending_approval", "audience_kind": payload["audience"]["kind"]},
        after=after_state,
    )
    return ExecutionResult(
        result=result, previous_state={"status": "pending_approval"},
        resulting_state=after_state, post_commit=_post_commit,
    )


async def _mass_broadcast_guard(
    db: AsyncSession, actor: AdminActor, *,
    channel: str, purpose: str, audience: dict, count: int, path: str,
    client_key: str, body_text: str, subject: Optional[str], sender_email: Optional[str],
    scheduled_for: Optional[datetime], respect_quiet_hours: bool, idempotency: IdempotencyResult,
) -> Optional[dict]:
    """Returns a 202 approval-staging body when audience exceeds the threshold, else None."""
    settings_row = await get_security_settings(db)
    threshold = int(settings_row.two_person_broadcast_threshold or 1000)
    if count <= threshold:
        return None

    reason_text = f"Mass {channel} broadcast to {count:,} reachable recipients ({purpose} / audience={audience['kind']})"
    payload = {
        "channel": channel, "purpose": purpose, "body": body_text, "subject": subject,
        "audience": audience, "sender_email": sender_email,
        "scheduled_for": scheduled_for.isoformat() if scheduled_for else None,
        "respect_quiet_hours": respect_quiet_hours,
        "client_idempotency_key": client_key, "path": path, "reachable_count": count,
    }
    row = await stage_approval(
        db, action_type="communications.mass_send", target_id=None,
        payload=payload, reason=reason_text, actor=actor,
        previous_state={"reachable_recipients": count, "audience_kind": audience["kind"]},
    )
    body_out = approval_pending_body(row)
    body_out["audience_preview"] = {"reachable": count, "threshold": threshold}
    await db.commit()
    await idempotency.store(body_out)
    return body_out


@router.post("/sms", status_code=202)
async def send_sms(
    body: SmsBroadcastIn,
    request: Request,
    response: Response,
    actor: AdminActor = Depends(require_actor_permission(Permission.SEND_ADMIN_NOTIFICATIONS, reauth=True)),
    idempotency: IdempotencyResult = Depends(idempotency_guard),
    db: AsyncSession = Depends(get_db),
):
    admin = actor.user
    if idempotency.cached:
        _require_key(idempotency)
        if isinstance(idempotency.response, dict) and idempotency.response.get("approval_required"):
            response.status_code = 202
            return idempotency.response
        fingerprint = _broadcast_fingerprint(
            channel="sms", body=body.message, subject=None, audience=body.audience.normalized(),
            sender_email=None, purpose=body.purpose,
            scheduled_for=body.scheduled_for, respect_quiet_hours=body.respect_quiet_hours,
        )
        existing = await _existing_broadcast(db, admin, request.url.path, idempotency.key, fingerprint)
        if existing is None:
            raise _problem(409, "idempotency_conflict", "This request key is no longer available")
        return idempotency.response
    if not _sms_configured():
        raise _problem(503, "sms_not_configured", "SMS sending is not configured on this server")

    audience = body.audience.normalized()
    preview = await _preview(db, "sms", body.purpose, audience)
    staged = await _mass_broadcast_guard(
        db, actor, channel="sms", purpose=body.purpose, audience=audience,
        count=int(preview["count"]), path=request.url.path, client_key=idempotency.key,
        body_text=body.message, subject=None, sender_email=None,
        scheduled_for=body.scheduled_for, respect_quiet_hours=body.respect_quiet_hours,
        idempotency=idempotency,
    )
    if staged is not None:
        response.status_code = 202
        return staged

    result = await _queue(
        db, request, admin, idempotency, channel="sms", purpose=body.purpose, body=body.message,
        subject=None, audience_in=body.audience, sender=None, scheduled_for=body.scheduled_for,
        respect_quiet_hours=body.respect_quiet_hours,
    )
    await idempotency.store(result)
    return result


@router.post("/email", status_code=202)
async def send_email(
    body: EmailBroadcastIn,
    request: Request,
    response: Response,
    actor: AdminActor = Depends(require_actor_permission(Permission.SEND_ADMIN_NOTIFICATIONS, reauth=True)),
    idempotency: IdempotencyResult = Depends(idempotency_guard),
    db: AsyncSession = Depends(get_db),
):
    admin = actor.user
    if idempotency.cached:
        _require_key(idempotency)
        if isinstance(idempotency.response, dict) and idempotency.response.get("approval_required"):
            response.status_code = 202
            return idempotency.response
        default = service.default_sender()
        sender_email = body.sender or (default.email if default else None)
        fingerprint = _broadcast_fingerprint(
            channel="email", body=body.message, subject=body.subject, audience=body.audience.normalized(),
            sender_email=sender_email, purpose=body.purpose,
            scheduled_for=body.scheduled_for, respect_quiet_hours=True,
        )
        existing = await _existing_broadcast(db, admin, request.url.path, idempotency.key, fingerprint)
        if existing is None:
            raise _problem(409, "idempotency_conflict", "This request key is no longer available")
        return idempotency.response
    if not _email_configured():
        raise _problem(503, "email_not_configured", "Email sending is not configured on this server")
    if content.public_base_url() is None:
        raise _problem(503, "unsubscribe_not_configured",
                       "Set PUBLIC_API_BASE_URL (this API's public https address) so every email "
                       "can carry an unsubscribe link")
    try:
        sender = await service.resolve_sender(db, body.sender)
    except service.SenderValidationError as exc:
        raise _problem(422, "sender_unverified", str(exc)) from exc

    audience = body.audience.normalized()
    preview = await _preview(db, "email", body.purpose, audience)
    staged = await _mass_broadcast_guard(
        db, actor, channel="email", purpose=body.purpose, audience=audience,
        count=int(preview["count"]), path=request.url.path, client_key=idempotency.key,
        body_text=body.message, subject=body.subject, sender_email=(sender.email if sender else body.sender),
        scheduled_for=body.scheduled_for, respect_quiet_hours=True,
        idempotency=idempotency,
    )
    if staged is not None:
        response.status_code = 202
        return staged

    result = await _queue(
        db, request, admin, idempotency, channel="email", purpose=body.purpose, body=body.message,
        subject=body.subject, audience_in=body.audience, sender=sender, scheduled_for=body.scheduled_for,
        respect_quiet_hours=True,
    )
    await idempotency.store(result)
    return result


@router.get("")
async def list_notifications(
    limit: int = Query(20, ge=1, le=100),
    offset: int = Query(0, ge=0),
    channel: Optional[Literal["sms", "email"]] = None,
    state: Optional[Literal["active", "completed", "cancelled", "failed"]] = None,
    admin: User = Depends(require_any_permission(Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_COMMUNICATIONS)),
    db: AsyncSession = Depends(get_db),
):
    return await service.list_broadcasts(db, limit=limit, offset=offset, channel=channel, state=state)


async def _broadcast(db: AsyncSession, broadcast_id: str) -> AdminNotificationBroadcast:
    row = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if row is None:
        raise _problem(404, "notification_not_found", "Notification not found")
    return row


@router.get("/{broadcast_id}")
async def get_notification(
    broadcast_id: str,
    admin: User = Depends(require_any_permission(Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_COMMUNICATIONS)),
    db: AsyncSession = Depends(get_db),
):
    return await service.broadcast_dict(db, await _broadcast(db, broadcast_id))


@router.get("/{broadcast_id}/recipients")
async def broadcast_recipients(
    broadcast_id: str,
    state: Optional[Literal["pending", "sent", "failed", "skipped", "cancelled"]] = None,
    limit: int = Query(25, ge=1, le=100),
    offset: int = Query(0, ge=0),
    admin: User = Depends(require_any_permission(Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_COMMUNICATIONS)),
    db: AsyncSession = Depends(get_db),
):
    broadcast = await _broadcast(db, broadcast_id)
    return await service.recipients_page(db, broadcast, state=state, query=None, limit=limit, offset=offset)


@router.post("/{broadcast_id}/cancel")
async def cancel_notification(
    broadcast_id: str,
    request: Request,
    admin: User = Depends(require_user_permission(Permission.SEND_ADMIN_NOTIFICATIONS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    broadcast = await _broadcast(db, broadcast_id)
    try:
        cancelled = await service.cancel_broadcast(db, broadcast, admin.id)
    except service.BroadcastStateError as exc:
        raise _problem(409, "not_cancellable", str(exc)) from exc
    await service.refresh_stats(db, broadcast.id)
    await record_audit(
        db, admin.id, "admin_notification_cancelled", "admin_notification", broadcast.id,
        detail=json.dumps({"channel": broadcast.channel, "cancelled": cancelled},
                          separators=(",", ":"), sort_keys=True),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return await service.broadcast_dict(db, await _broadcast(db, broadcast_id))


__all__ = ["router"]
