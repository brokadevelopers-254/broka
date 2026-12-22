from __future__ import annotations

import json
import logging
from datetime import datetime
from typing import Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core import email as email_module
from api.core.audit import record_audit
from api.core.client_ip import client_ip, client_ip_or_none
from api.core.config import settings
from api.core.email import (
    ADMIN_EMAIL_MESSAGE_MAX, ADMIN_EMAIL_RECIPIENT_MAX, ADMIN_EMAIL_SUBJECT_MAX,
    admin_email_sender, clean_admin_message, clean_admin_subject,
    normalize_admin_recipient,
)
from api.core.idempotency import IdempotencyResult, idempotency_guard
from api.core.permissions import Permission, require_permission
from api.core.rate_limit import (
    admin_notification_send_limiter, otp_request_limiter, otp_verify_limiter,
)
from api.database import OtpPurpose, User, get_db, release_connection
from api.domains.auth.service import AuthService
from api.domains.admin_notifications import service
from api.domains.admin_notifications.audience import (
    AudienceValidationError, count_audience, normalize_audience,
)
from api.models.admin_notification import AdminNotificationBroadcast, AdminNotificationSender


router = APIRouter()
logger = logging.getLogger(__name__)
SMS_MESSAGE_MAX = 1_600
MAX_AUDIENCE = 100_000


class AudienceIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    kind: Literal["all", "selected"] = "all"
    search: Optional[str] = Field(default=None, max_length=100)
    phone: Optional[str] = Field(default=None, max_length=64)
    name: Optional[str] = Field(default=None, max_length=100)
    email: Optional[str] = Field(default=None, max_length=254)

    @model_validator(mode="after")
    def _valid(self):
        normalize_audience(self.model_dump())
        return self


class PreviewIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    channel: Literal["sms", "email"]
    audience: AudienceIn


class SmsBroadcastIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    message: str = Field(min_length=1, max_length=SMS_MESSAGE_MAX)
    audience: AudienceIn

    @field_validator("message")
    @classmethod
    def _message(cls, value: str) -> str:
        value = clean_admin_message(value)
        if len(value) > SMS_MESSAGE_MAX:
            raise ValueError(f"The SMS message can be at most {SMS_MESSAGE_MAX} characters")
        return value


class EmailBroadcastIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    subject: str = Field(min_length=1, max_length=ADMIN_EMAIL_SUBJECT_MAX)
    message: str = Field(min_length=1, max_length=ADMIN_EMAIL_MESSAGE_MAX)
    audience: AudienceIn
    sender: Optional[str] = Field(default=None, max_length=ADMIN_EMAIL_RECIPIENT_MAX)

    @field_validator("subject")
    @classmethod
    def _subject(cls, value: str) -> str:
        return clean_admin_subject(value)

    @field_validator("message")
    @classmethod
    def _message(cls, value: str) -> str:
        return clean_admin_message(value)

    @field_validator("sender")
    @classmethod
    def _sender(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        return normalize_admin_recipient(value)


class SenderRequestIn(BaseModel):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    email: str = Field(min_length=1, max_length=ADMIN_EMAIL_RECIPIENT_MAX)

    @field_validator("email")
    @classmethod
    def _email(cls, value: str) -> str:
        return normalize_admin_recipient(value)


class SenderVerifyIn(SenderRequestIn):
    code: str = Field(min_length=1, max_length=32)


def _permission():
    return require_permission(Permission.SEND_ADMIN_NOTIFICATIONS)


async def _audience_count(db: AsyncSession, audience: AudienceIn, channel: str) -> int:
    try:
        normalized = normalize_audience(audience.model_dump())
        count = await count_audience(db, normalized, channel)
    except AudienceValidationError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    if count > MAX_AUDIENCE:
        raise HTTPException(
            status_code=422,
            detail=f"This audience has {count} recipients; the maximum is {MAX_AUDIENCE}",
        )
    return count


def _require_key(idempotency: IdempotencyResult) -> str:
    if not idempotency.key:
        raise HTTPException(status_code=400, detail="X-Idempotency-Key is required")
    return idempotency.key


def _sender_dict(row: AdminNotificationSender) -> dict:
    return {
        "id": row.id, "email": row.email, "from_header": row.email,
        "reply_to": row.email, "is_default": False,
        "verified_at": row.verified_at.isoformat() + "Z" if row.verified_at else None,
    }


def _broadcast_fingerprint(
    *, channel: str, body: str, subject: Optional[str], audience: AudienceIn,
    sender_email: Optional[str],
) -> tuple[dict, str]:
    normalized = normalize_audience(audience.model_dump())
    fingerprint = service.request_fingerprint(
        channel=channel, body=body, subject=subject, audience=normalized, sender=sender_email,
    )
    return normalized, fingerprint


async def _existing_broadcast(
    db: AsyncSession, admin: User, path: str, key: str, fingerprint: str,
) -> Optional[AdminNotificationBroadcast]:
    digest = service.idempotency_digest(admin.id, path, key)
    row = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.idempotency_key == digest)
    )).scalar_one_or_none()
    if row is None:
        return None
    if row.request_fingerprint != fingerprint:
        raise HTTPException(status_code=409, detail="This idempotency key belongs to a different message")
    return row


async def _cached_broadcast_response(
    db: AsyncSession, *, admin: User, path: str, idempotency: IdempotencyResult,
    channel: str, body: str, subject: Optional[str], audience: AudienceIn,
    sender_email: Optional[str],
) -> dict:
    key = _require_key(idempotency)
    _, fingerprint = _broadcast_fingerprint(
        channel=channel, body=body, subject=subject, audience=audience, sender_email=sender_email,
    )
    existing = await _existing_broadcast(db, admin, path, key, fingerprint)
    if existing is None:
        raise HTTPException(status_code=409, detail="This idempotency key is no longer available")
    return idempotency.response


async def _create_broadcast(
    db: AsyncSession, *, admin: User, channel: str, body: str, subject: Optional[str],
    audience: AudienceIn, sender_email: Optional[str], idempotency: IdempotencyResult,
    path: str,
) -> tuple[AdminNotificationBroadcast, bool]:
    key = _require_key(idempotency)
    await admin_notification_send_limiter.check_and_record(admin.id)
    normalized, fingerprint = _broadcast_fingerprint(
        channel=channel, body=body, subject=subject, audience=audience, sender_email=sender_email,
    )
    existing = await _existing_broadcast(db, admin, path, key, fingerprint)
    if existing is not None:
        return existing, False
    count = await _audience_count(db, audience, channel)
    if count == 0:
        raise HTTPException(status_code=422, detail="The selected audience has no reachable users")
    now = datetime.utcnow()
    row = AdminNotificationBroadcast(
        channel=channel,
        subject=subject,
        body=body,
        audience_json=json.dumps(normalized, separators=(",", ":"), sort_keys=True),
        sender_email=sender_email,
        status="queuing",
        queue_complete=False,
        recipient_count=count,
        idempotency_key=service.idempotency_digest(admin.id, path, key),
        request_fingerprint=fingerprint,
        created_by_id=admin.id,
        created_at=now,
        updated_at=now,
    )
    db.add(row)
    try:
        await db.commit()
    except Exception:
        await db.rollback()
        existing = await _existing_broadcast(db, admin, path, key, fingerprint)
        if existing is not None:
            return existing, False
        raise
    await service.expand_admin_broadcast(db, row.id, max_batches=1)
    return row, True


async def _audit_create(
    db: AsyncSession, request: Request, admin: User, row: AdminNotificationBroadcast,
) -> None:
    sender_domain = row.sender_email.rpartition("@")[2] if row.sender_email else None
    await record_audit(
        db, admin.id, "admin_notification_queued", "admin_notification", row.id,
        detail=json.dumps({
            "channel": row.channel,
            "audience": row.audience_json and json.loads(row.audience_json)["kind"],
            "recipients": row.recipient_count,
            "sender_domain": sender_domain,
        }, separators=(",", ":"), sort_keys=True),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()


@router.get("/senders")
async def list_senders(admin: User = Depends(_permission()), db: AsyncSession = Depends(get_db)):
    default = admin_email_sender()
    items = []
    if default is not None:
        items.append({
            "id": "default", "email": default[1], "from_header": default[0],
            "reply_to": default[1], "is_default": True, "verified_at": None,
        })
    rows = (await db.execute(
        select(AdminNotificationSender).order_by(AdminNotificationSender.created_at, AdminNotificationSender.id)
    )).scalars().all()
    for row in rows:
        items.append({
            "id": row.id, "email": row.email, "from_header": row.email,
            "reply_to": row.email, "is_default": False,
            "verified_at": row.verified_at.isoformat() + "Z" if row.verified_at else None,
        })
    return {"items": items}


@router.post("/senders/request")
async def request_sender(
    body: SenderRequestIn,
    request: Request,
    admin: User = Depends(_permission()),
    db: AsyncSession = Depends(get_db),
):
    default = admin_email_sender()
    if default is not None and body.email.lower() == default[1].lower():
        raise HTTPException(status_code=409, detail="This sender is already available")
    existing = (await db.execute(
        select(AdminNotificationSender).where(AdminNotificationSender.email == body.email.lower())
    )).scalar_one_or_none()
    if existing is not None:
        raise HTTPException(status_code=409, detail="This sender is already verified")
    await otp_request_limiter.check_and_record(f"email:{body.email.lower()}")
    await otp_request_limiter.check_and_record(f"ip:{client_ip(request)}")
    await admin_notification_send_limiter.check_and_record(admin.id)
    await release_connection(db, before="admin_sender_otp_request")
    return await AuthService(db).request_email_otp(body.email, purpose=OtpPurpose.admin_sender)


@router.post("/senders/verify")
async def verify_sender(
    body: SenderVerifyIn,
    request: Request,
    admin: User = Depends(_permission()),
    db: AsyncSession = Depends(get_db),
):
    row = (await db.execute(
        select(AdminNotificationSender).where(AdminNotificationSender.email == body.email.lower())
    )).scalar_one_or_none()
    if row is not None:
        return _sender_dict(row)
    await otp_verify_limiter.check_and_record(f"email:{body.email.lower()}")
    await AuthService(db).verify_email_otp(body.email, body.code, purpose=OtpPurpose.admin_sender)
    row = (await db.execute(
        select(AdminNotificationSender).where(AdminNotificationSender.email == body.email.lower())
    )).scalar_one_or_none()
    if row is None:
        row = AdminNotificationSender(
            email=body.email.lower(), verified_at=datetime.utcnow(), created_by_id=admin.id,
        )
        db.add(row)
        await db.flush()
    await record_audit(
        db, admin.id, "admin_notification_sender_verified", "admin_notification_sender", row.id,
        detail=json.dumps({"domain": body.email.rpartition("@")[2]}, separators=(",", ":")),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return _sender_dict(row)


@router.post("/preview")
async def preview_audience(
    body: PreviewIn,
    admin: User = Depends(_permission()),
    db: AsyncSession = Depends(get_db),
):
    count = await _audience_count(db, body.audience, body.channel)
    return {"count": count, "max_audience": MAX_AUDIENCE, "allowed": count <= MAX_AUDIENCE}


@router.post("/sms", status_code=202)
async def send_sms(
    body: SmsBroadcastIn,
    request: Request,
    admin: User = Depends(_permission()),
    idempotency: IdempotencyResult = Depends(idempotency_guard),
    db: AsyncSession = Depends(get_db),
):
    if idempotency.cached:
        return await _cached_broadcast_response(
            db, admin=admin, path=request.url.path, idempotency=idempotency,
            channel="sms", body=body.message, subject=None, audience=body.audience, sender_email=None,
        )
    if settings.is_production and not (settings.texin_api_key or (settings.at_username and settings.at_api_key)):
        raise HTTPException(status_code=503, detail="SMS sending is not configured on this server")
    row, created = await _create_broadcast(
        db, admin=admin, channel="sms", body=body.message, subject=None,
        audience=body.audience, sender_email=None, idempotency=idempotency,
        path=request.url.path,
    )
    if created:
        await _audit_create(db, request, admin, row)
    result = await service.broadcast_dict(db, row)
    await idempotency.store(result)
    return result


@router.post("/email", status_code=202)
async def send_email(
    body: EmailBroadcastIn,
    request: Request,
    admin: User = Depends(_permission()),
    idempotency: IdempotencyResult = Depends(idempotency_guard),
    db: AsyncSession = Depends(get_db),
):
    if idempotency.cached:
        try:
            _, sender_email = await service.resolve_sender(db, body.sender)
        except service.SenderValidationError as exc:
            raise HTTPException(status_code=422, detail=str(exc)) from exc
        return await _cached_broadcast_response(
            db, admin=admin, path=request.url.path, idempotency=idempotency,
            channel="email", body=body.message, subject=body.subject,
            audience=body.audience, sender_email=sender_email,
        )
    if not email_module.settings.resend_api_key:
        raise HTTPException(status_code=503, detail="Email sending is not configured on this server")
    try:
        sender, sender_email = await service.resolve_sender(db, body.sender)
    except service.SenderValidationError as exc:
        raise HTTPException(status_code=422, detail=str(exc)) from exc
    if sender is None:
        raise HTTPException(status_code=503, detail="The selected sender is not configured")
    row, created = await _create_broadcast(
        db, admin=admin, channel="email", body=body.message, subject=body.subject,
        audience=body.audience, sender_email=sender_email, idempotency=idempotency,
        path=request.url.path,
    )
    if created:
        await _audit_create(db, request, admin, row)
    result = await service.broadcast_dict(db, row)
    await idempotency.store(result)
    return result


@router.get("")
async def list_notifications(
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    admin: User = Depends(_permission()),
    db: AsyncSession = Depends(get_db),
):
    return await service.list_broadcasts(db, limit=limit, offset=offset)


@router.get("/{broadcast_id}")
async def get_notification(
    broadcast_id: str,
    admin: User = Depends(_permission()),
    db: AsyncSession = Depends(get_db),
):
    row = (await db.execute(
        select(AdminNotificationBroadcast).where(AdminNotificationBroadcast.id == broadcast_id)
    )).scalar_one_or_none()
    if row is None:
        raise HTTPException(status_code=404, detail="Notification not found")
    return await service.broadcast_dict(db, row)


__all__ = ["router"]
