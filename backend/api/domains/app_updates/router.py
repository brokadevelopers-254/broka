"""Administrator "new app update" notifications.

    GET   /admin/app-updates/config    what this server can send, the default
                                       download link and the limits
    POST  /admin/app-updates/preview   how many people each channel reaches
    POST  /admin/app-updates/notify    announce a new app build
                                       (X-Idempotency-Key required)
    GET   /admin/app-updates           history of app-update notifications

One message announces a new BROKA Android build. The administrator writes the
words once, chooses in-app, SMS or both, and decides whether the download
link is included (default https://broka.co.ke/download/android - the same
endpoint the website's Download button uses, so a tap downloads the APK
straight away - overridable with any https://broka.co.ke address). Nothing
outside broka.co.ke may be used as the download link: the same text goes out
by SMS to every phone.

In-app goes out as a `product_update` announcement through
service_communications (its own recipients, reads and push ledger); SMS goes
through the administrator broadcast queue in admin_notifications - the same
delivery ledger, quiet hours, consent rules and two-person approval threshold
as the SMS campaign tool. A mass SMS above the threshold is staged for a
second administrator's approval; the in-app announcement still publishes at
once. The row in app_update_notifications is the history the dashboard lists.
"""
from __future__ import annotations

import hashlib
import json
import logging
import re
from datetime import datetime
from typing import Literal, Optional
from urllib.parse import urlparse

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from pydantic import BaseModel, ConfigDict, Field, field_validator
from sqlalchemy import desc, func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_security import (
    AdminActor, get_security_settings, require_actor_permission,
)
from api.core.audit import record_audit
from api.core.client_ip import client_ip_or_none
from api.core.config import settings
from api.core.idempotency import IdempotencyResult, idempotency_guard
from api.core.permissions import Permission, require_any_permission
from api.core.sms import current_sms_provider_name
from api.database import User, get_db
from api.domains.admin_governance.approvals import approval_pending_body, stage_approval
from api.domains.admin_notifications import audience as broadcast_audience
from api.domains.admin_notifications import content as sms_content
from api.domains.admin_notifications import router as broadcast_router
from api.domains.admin_notifications import service as broadcast_service
from api.domains.service_communications import audience as comms_audience
from api.domains.service_communications import router as comms_router
from api.models.admin_notification import AdminNotificationBroadcast, PURPOSE_ANNOUNCEMENT
from api.models.app_update import AppUpdateNotification
from api.models.service_communication import ServiceCommunication


router = APIRouter()
logger = logging.getLogger(__name__)

Channel = Literal["sms", "in_app"]
CHANNELS: tuple[str, ...] = ("in_app", "sms")

_TITLE_MAX = 160
_MESSAGE_MAX = 4_000
_VERSION_MAX = 32
_LINK_MAX = 512
_LINK_HOSTS = {"broka.co.ke", "www.broka.co.ke"}
_VERSION_RE = re.compile(r"^[0-9A-Za-z][0-9A-Za-z._+-]{0,31}$")
# The announcement is shown in the app and sent by SMS; neither fills in a
# placeholder, so {first_name} would reach every phone as typed.
_PLACEHOLDER_RE = re.compile(r"\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}")
_CONTROL_RE = re.compile(r"[\u0000-\u0008\u000b\u000c\u000e-\u001f\u007f]")

# Same caps the broadcast and service-communications screens use.
MAX_AUDIENCE = broadcast_router.MAX_AUDIENCE
SMS_MESSAGE_MAX = broadcast_router.SMS_MESSAGE_MAX


def _problem(status: int, code: str, message: str) -> HTTPException:
    return HTTPException(status_code=status, detail=message, headers={"X-Error-Code": code})


def _iso(value: Optional[datetime]) -> Optional[str]:
    return value.isoformat() + "Z" if value is not None else None


def _now() -> datetime:
    return datetime.utcnow()


# ── The download link ────────────────────────────────────────────────────────

def default_download_link() -> str:
    """The website's direct APK download: https://broka.co.ke/download/android.

    This is the URL behind the website's Download button: it responds with
    the APK as an attachment, so the browser starts downloading instead of
    landing on the download page first.

    Derived from STORE_LINK_BASE (…/store) so staging and production each
    point at their own site instead of hard-coding broka.co.ke."""
    base = (settings.store_link_base or "https://broka.co.ke/store").rstrip("/")
    if base.endswith("/store"):
        base = base[: -len("/store")]
    return f"{base}/download/android"


def _clean_link(value: Optional[str]) -> Optional[str]:
    if value is None:
        return None
    value = value.strip()
    if not value:
        return None
    if len(value) > _LINK_MAX:
        raise ValueError(f"The download link can be at most {_LINK_MAX} characters")
    parsed = urlparse(value)
    if (
        parsed.scheme != "https"
        or parsed.hostname not in _LINK_HOSTS
        or parsed.username
        or parsed.password
    ):
        raise ValueError("The download link must be an https://broka.co.ke address")
    return value


def _clean_text(value: str, *, allow_newlines: bool = True) -> str:
    value = (value or "").replace("\r\n", "\n").replace("\r", "\n")
    if not allow_newlines:
        value = value.replace("\n", " ")
    value = _CONTROL_RE.sub("", value).strip()
    return value


# ── Request bodies ───────────────────────────────────────────────────────────

def _channels(value: list[str]) -> list[str]:
    cleaned: list[str] = []
    for channel in value:
        channel = (channel or "").strip().lower()
        if channel not in CHANNELS:
            raise ValueError(f"Unsupported channel {channel!r}; use in_app or sms")
        if channel in cleaned:
            raise ValueError("Choose each channel once")
        cleaned.append(channel)
    if not cleaned:
        raise ValueError("Choose in-app, SMS or both")
    return cleaned


class _ChannelsIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    channels: list[Channel] = Field(min_length=1, max_length=2)

    @field_validator("channels")
    @classmethod
    def _valid_channels(cls, value: list[str]) -> list[str]:
        return _channels(list(value))


class PreviewIn(_ChannelsIn):
    pass


class NotifyIn(_ChannelsIn):
    model_config = ConfigDict(extra="forbid", str_strip_whitespace=True)

    version: Optional[str] = Field(default=None, max_length=_VERSION_MAX)
    title: Optional[str] = Field(default=None, max_length=_TITLE_MAX)
    message: str = Field(min_length=1, max_length=_MESSAGE_MAX)
    include_download_link: bool = True
    download_link: Optional[str] = Field(default=None, max_length=_LINK_MAX)

    @field_validator("version")
    @classmethod
    def _version(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        value = value.strip().lstrip("vV")
        if not value:
            return None
        if not _VERSION_RE.match(value):
            raise ValueError("Use a version like 2.3.1 (letters, digits, dots, dashes)")
        return value

    @field_validator("title")
    @classmethod
    def _title(cls, value: Optional[str]) -> Optional[str]:
        if value is None:
            return None
        value = _clean_text(value, allow_newlines=False)
        if not value:
            return None
        if _PLACEHOLDER_RE.search(value):
            raise ValueError("The title is not personalised; remove the {…} placeholder")
        return value

    @field_validator("message")
    @classmethod
    def _message(cls, value: str) -> str:
        value = _clean_text(value)
        if not value:
            raise ValueError("Write the update message")
        if _PLACEHOLDER_RE.search(value):
            raise ValueError(
                "The message is not personalised (it is shown in the app too); remove the {…} placeholder"
            )
        return value

    @field_validator("download_link")
    @classmethod
    def _link(cls, value: Optional[str]) -> Optional[str]:
        return _clean_link(value)


# ── Response shapes ──────────────────────────────────────────────────────────

class ChannelReachOut(BaseModel):
    reachable: int
    allowed: bool


class SmsReachOut(ChannelReachOut):
    configured: bool
    unit_price: Optional[dict] = None


class PreviewOut(BaseModel):
    in_app: Optional[ChannelReachOut] = None
    sms: Optional[SmsReachOut] = None


class ConfigOut(BaseModel):
    sms: dict
    in_app: dict
    default_download_link: str
    message_max: int
    title_max: int
    version_max: int
    max_audience: int
    two_person_threshold: int


class InAppPartOut(BaseModel):
    published: bool
    communication_id: str
    title: str
    body: str
    deep_link: Optional[str]
    status: str
    audience: int
    published_at: Optional[str] = None


class SmsPartOut(BaseModel):
    status: str
    broadcast_id: Optional[str] = None
    approval_id: Optional[str] = None
    approval_required: bool = False
    recipients: int
    sms_segments: Optional[int] = None
    estimated_cost: Optional[dict] = None
    message: str


class NotifyOut(BaseModel):
    ok: bool
    version: Optional[str]
    download_link: Optional[str]
    channels: list[str]
    in_app: Optional[InAppPartOut]
    sms: Optional[SmsPartOut]
    request_fingerprint: str
    created_at: str


class HistoryItemOut(BaseModel):
    id: str
    version: Optional[str]
    title: Optional[str]
    message: str
    download_link: Optional[str]
    channels: list[str]
    status: str
    created_at: Optional[str]
    created_by: dict
    in_app: Optional[dict]
    sms: Optional[dict]


class HistoryOut(BaseModel):
    items: list[HistoryItemOut]
    total: int
    limit: int
    offset: int


# ── Helpers ──────────────────────────────────────────────────────────────────

def _fingerprint(body: NotifyIn) -> str:
    encoded = json.dumps(body.model_dump(mode="json"), sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def _history_key(admin_id: str, path: str, client_key: str) -> str:
    raw = f"admin:{admin_id}\nPOST\n{path}\n{client_key}"
    return hashlib.sha256(raw.encode("utf-8")).hexdigest()


def _in_app_title(body: NotifyIn) -> str:
    if body.title:
        return body.title
    if body.version:
        return f"BROKA {body.version} is ready"
    return "BROKA app update"


def _with_link(text: str, link: Optional[str], *, blank_line: bool) -> str:
    if not link:
        return text
    return f"{text}\n\nDownload: {link}" if blank_line else f"{text}\nDownload: {link}"


def _summary_status(in_app: Optional[InAppPartOut], sms: Optional[SmsPartOut]) -> str:
    states: list[str] = []
    if in_app is not None:
        if in_app.status in ("published", "completed"):
            states.append("ok")
        elif in_app.status in ("failed", "cancelled"):
            states.append("failed")
        else:
            states.append("sending")
    if sms is not None:
        if sms.approval_required:
            states.append("pending_approval")
        elif sms.status in ("completed",):
            states.append("ok")
        elif sms.status in ("failed", "cancelled"):
            states.append("failed")
        else:
            states.append("sending")
    if "failed" in states:
        return "failed"
    if "sending" in states:
        return "sending"
    if "pending_approval" in states:
        return "pending_approval"
    return "sent"


def _history_summary(in_app_status: Optional[str], sms_status: Optional[str], approval_pending: bool) -> str:
    states: list[str] = []
    if in_app_status is not None:
        if in_app_status in ("published", "completed"):
            states.append("ok")
        elif in_app_status in ("failed", "cancelled"):
            states.append("failed")
        else:
            states.append("sending")
    if approval_pending:
        states.append("pending_approval")
    elif sms_status is not None:
        if sms_status == "completed":
            states.append("ok")
        elif sms_status in ("failed", "cancelled"):
            states.append("failed")
        else:
            states.append("sending")
    if "failed" in states:
        return "failed"
    if "sending" in states:
        return "sending"
    if "pending_approval" in states:
        return "pending_approval"
    return "sent"


async def _reach(db: AsyncSession, channels: list[str]) -> PreviewOut:
    """How many people each requested channel reaches, and whether the
    audience is within the limits the senders enforce."""
    out = PreviewOut()
    if "in_app" in channels:
        audience = comms_audience.normalize_audience({"kind": "all"})
        count = await comms_audience.count_audience(db, audience)
        out.in_app = ChannelReachOut(
            reachable=count,
            allowed=0 < count <= settings.service_communication_max_audience,
        )
    if "sms" in channels:
        audience = broadcast_router.AudienceIn(kind="all").normalized()
        figures = await broadcast_audience.breakdown(
            db, audience, "sms", PURPOSE_ANNOUNCEMENT, user_ids=None,
        )
        count = int(figures["reachable"])
        unit_price = None
        estimate = await broadcast_service.estimate_sms_cost(db, segments=1, recipients=1)
        if estimate is not None:
            unit_price = {"amount_minor": estimate[0], "currency": estimate[1]}
        out.sms = SmsReachOut(
            reachable=count,
            allowed=0 < count <= MAX_AUDIENCE,
            configured=broadcast_router._sms_configured(),
            unit_price=unit_price,
        )
    return out


# ── Endpoints ────────────────────────────────────────────────────────────────

@router.get("/config", response_model=ConfigOut)
async def app_update_config(
    admin: User = Depends(require_any_permission(
        Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS,
        Permission.VIEW_COMMUNICATIONS,
    )),
    db: AsyncSession = Depends(get_db),
):
    provider = current_sms_provider_name()
    security = await get_security_settings(db)
    return ConfigOut(
        sms={
            "configured": broadcast_router._sms_configured(),
            "provider": provider,
            "simulated": provider == "console",
            "max_length": SMS_MESSAGE_MAX,
        },
        in_app={"available": True},
        default_download_link=default_download_link(),
        message_max=_MESSAGE_MAX,
        title_max=_TITLE_MAX,
        version_max=_VERSION_MAX,
        max_audience=MAX_AUDIENCE,
        two_person_threshold=int(security.two_person_broadcast_threshold or 1000),
    )


@router.post("/preview", response_model=PreviewOut)
async def app_update_preview(
    body: PreviewIn,
    admin: User = Depends(require_any_permission(
        Permission.SEND_ADMIN_NOTIFICATIONS, Permission.VIEW_BROADCASTS,
    )),
    db: AsyncSession = Depends(get_db),
):
    return await _reach(db, body.channels)


@router.post("/notify", status_code=202, response_model=NotifyOut)
async def notify_app_update(
    body: NotifyIn,
    request: Request,
    response: Response,
    actor: AdminActor = Depends(require_actor_permission(
        Permission.SEND_ADMIN_NOTIFICATIONS, reauth=True,
    )),
    idempotency: IdempotencyResult = Depends(idempotency_guard),
    db: AsyncSession = Depends(get_db),
):
    admin = actor.user
    key = idempotency.key
    if not key:
        raise _problem(400, "idempotency_key_required", "X-Idempotency-Key is required")
    fingerprint = _fingerprint(body)
    if idempotency.cached:
        stored = idempotency.response if isinstance(idempotency.response, dict) else None
        if stored is None or stored.get("request_fingerprint") != fingerprint:
            raise _problem(409, "idempotency_conflict", "This request key belongs to a different app update")
        response.status_code = 202
        return stored

    channels = body.channels
    link = (body.download_link or default_download_link()) if body.include_download_link else None
    version = body.version

    # ── Preconditions before anything is sent ────────────────────────────────
    comms_audience_dict = comms_audience.normalize_audience({"kind": "all"})
    in_app_count = 0
    if "in_app" in channels:
        in_app_count = await comms_audience.count_audience(db, comms_audience_dict)
        if in_app_count <= 0:
            raise _problem(422, "audience_empty", "There are no accounts to notify in-app")
        if in_app_count > settings.service_communication_max_audience:
            raise _problem(
                422, "audience_too_large",
                f"The in-app audience has {in_app_count:,} users; the maximum is "
                f"{settings.service_communication_max_audience:,}",
            )

    sms_audience = broadcast_router.AudienceIn(kind="all")
    sms_audience_dict = sms_audience.normalized()
    sms_count = 0
    sms_text = _with_link(body.message, link, blank_line=False)
    if "sms" in channels:
        if not broadcast_router._sms_configured():
            raise _problem(503, "sms_not_configured", "SMS sending is not configured on this server")
        if len(sms_text) > SMS_MESSAGE_MAX:
            raise _problem(
                422, "sms_too_long",
                f"With the download link the SMS is {len(sms_text):,} characters; the maximum is "
                f"{SMS_MESSAGE_MAX:,}. Shorten the message or leave the link out.",
            )
        analysis = sms_content.sms_analysis(sms_text, PURPOSE_ANNOUNCEMENT)
        if not analysis["sent_text"].strip():
            raise _problem(422, "sms_empty", "Nothing in this message can be sent by SMS")
        figures = await broadcast_audience.breakdown(
            db, sms_audience_dict, "sms", PURPOSE_ANNOUNCEMENT, user_ids=None,
        )
        sms_count = int(figures["reachable"])
        if sms_count == 0:
            raise _problem(422, "audience_empty", "Nobody has a verified phone number to text")
        if sms_count > MAX_AUDIENCE:
            raise _problem(
                422, "audience_too_large",
                f"This SMS audience has {sms_count:,} recipients; the maximum is {MAX_AUDIENCE:,}",
            )

    # ── In-app announcement (service_communications) ─────────────────────────
    in_app_result: Optional[InAppPartOut] = None
    if "in_app" in channels:
        title = _in_app_title(body)
        create_body = comms_router.CommunicationCreateIn(
            title=title,
            body=_with_link(body.message, link, blank_line=True),
            communication_type="product_update",
            severity="normal",
            audience={"kind": "all"},
            channels=["in_app"],
            deep_link=link,
        )
        try:
            created = await comms_router.create_communication(
                create_body, request, Response(), admin, db,
            )
            comm_id = created["id"]
            published = await comms_router.publish_communication(
                comm_id,
                request,
                x_idempotency_key=key,
                admin=admin,
                idempotency=IdempotencyResult(key=key, cached=False, response=None),
                db=db,
            )
        except HTTPException as exc:
            detail = exc.detail if isinstance(exc.detail, str) else "The in-app announcement could not be published"
            raise _problem(exc.status_code, "in_app_failed", detail) from exc
        comm = published["communication"]
        in_app_result = InAppPartOut(
            published=True,
            communication_id=comm_id,
            title=comm["title"],
            body=comm["body"],
            deep_link=comm.get("deep_link"),
            status=comm["status"],
            audience=in_app_count,
            published_at=comm.get("published_at"),
        )

    # ── SMS broadcast (admin_notifications) ──────────────────────────────────
    sms_result: Optional[SmsPartOut] = None
    broadcast_key: Optional[str] = None
    if "sms" in channels:
        security = await get_security_settings(db)
        threshold = int(security.two_person_broadcast_threshold or 1000)
        if sms_count > threshold:
            # The same threshold the SMS campaign tool enforces: above it a
            # second administrator must approve before the texts go out. The
            # approval executor (communications.mass_send) queues the SMS.
            payload = {
                "channel": "sms",
                "purpose": PURPOSE_ANNOUNCEMENT,
                "body": sms_text,
                "subject": None,
                "audience": sms_audience_dict,
                "sender_email": None,
                "scheduled_for": None,
                "respect_quiet_hours": True,
                "client_idempotency_key": key,
                "path": request.url.path,
                "reachable_count": sms_count,
            }
            row = await stage_approval(
                db,
                action_type="communications.mass_send",
                target_id=None,
                payload=payload,
                reason=f"App update SMS to {sms_count:,} reachable recipients (announcement / audience=all)",
                actor=actor,
                previous_state={"reachable_recipients": sms_count, "audience_kind": "all"},
            )
            pending = approval_pending_body(row)
            await db.commit()
            # The approval executor queues the broadcast under this digest; the
            # history uses it to pick the broadcast up after approval.
            broadcast_key = broadcast_service.idempotency_digest(admin.id, request.url.path, key)
            sms_result = SmsPartOut(
                status="pending_approval",
                approval_id=row.id,
                approval_required=True,
                recipients=sms_count,
                message=sms_text,
            )
        else:
            broadcast = await broadcast_router._queue(
                db, request, admin, idempotency,
                channel="sms",
                purpose=PURPOSE_ANNOUNCEMENT,
                body=sms_text,
                subject=None,
                audience_in=sms_audience,
                sender=None,
                scheduled_for=None,
                respect_quiet_hours=True,
                path_override=request.url.path,
            )
            sms_result = SmsPartOut(
                status=broadcast["status"],
                broadcast_id=broadcast["id"],
                recipients=broadcast["recipient_count"],
                sms_segments=broadcast.get("sms_segments"),
                estimated_cost=broadcast.get("estimated_cost"),
                message=sms_text,
            )

    now = _now()
    result = NotifyOut(
        ok=True,
        version=version,
        download_link=link,
        channels=channels,
        in_app=in_app_result,
        sms=sms_result,
        request_fingerprint=fingerprint,
        created_at=_iso(now) or "",
    )

    # ── History row (one per request; a retry updates it) ────────────────────
    hist_key = _history_key(admin.id, request.url.path, key)
    existing = (await db.execute(
        select(AppUpdateNotification).where(AppUpdateNotification.idempotency_key == hist_key)
    )).scalar_one_or_none()
    history = existing or AppUpdateNotification(
        idempotency_key=hist_key,
        created_by_id=admin.id,
        created_at=now,
    )
    history.version = version
    history.title = in_app_result.title if in_app_result else None
    history.message = body.message
    history.download_link = link
    history.channels_json = json.dumps(channels, separators=(",", ":"))
    history.status = _summary_status(in_app_result, sms_result)
    history.communication_id = in_app_result.communication_id if in_app_result else None
    history.broadcast_id = sms_result.broadcast_id if sms_result else None
    history.approval_id = sms_result.approval_id if sms_result else None
    history.broadcast_key = broadcast_key
    history.updated_at = now
    if existing is None:
        db.add(history)
    await db.flush()
    await record_audit(
        db, admin.id, "app_update_notified", "app_update", history.id,
        detail=json.dumps({
            "version": version,
            "channels": channels,
            "link_included": bool(link),
            "in_app_audience": in_app_count if in_app_result else 0,
            "sms_recipients": sms_count if sms_result else 0,
            "sms_approval_required": bool(sms_result and sms_result.approval_required),
        }, separators=(",", ":"), sort_keys=True),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    await idempotency.store(result.model_dump())
    return result


@router.get("", response_model=HistoryOut)
async def list_app_updates(
    response: Response,
    limit: int = Query(20, ge=1, le=100),
    offset: int = Query(0, ge=0),
    admin: User = Depends(require_any_permission(
        Permission.VIEW_BROADCASTS, Permission.SEND_ADMIN_NOTIFICATIONS,
        Permission.VIEW_COMMUNICATIONS,
    )),
    db: AsyncSession = Depends(get_db),
):
    total = int((await db.execute(select(func.count(AppUpdateNotification.id)))).scalar() or 0)
    rows = (await db.execute(
        select(AppUpdateNotification)
        .order_by(desc(AppUpdateNotification.created_at), desc(AppUpdateNotification.id))
        .limit(limit).offset(offset)
    )).scalars().all()
    response.headers["X-Total-Count"] = str(total)

    comm_ids = {row.communication_id for row in rows if row.communication_id}
    broadcast_ids = {row.broadcast_id for row in rows if row.broadcast_id}
    broadcast_keys = {
        row.broadcast_key for row in rows if row.broadcast_key and not row.broadcast_id
    }
    creator_ids = {row.created_by_id for row in rows if row.created_by_id}
    comms = {
        row.id: row for row in (await db.execute(
            select(ServiceCommunication).where(ServiceCommunication.id.in_(comm_ids))
        )).scalars().all()
    } if comm_ids else {}
    broadcasts: dict[str, AdminNotificationBroadcast] = {}
    broadcasts_by_key: dict[str, AdminNotificationBroadcast] = {}
    broadcast_conditions = []
    if broadcast_ids:
        broadcast_conditions.append(AdminNotificationBroadcast.id.in_(broadcast_ids))
    if broadcast_keys:
        broadcast_conditions.append(AdminNotificationBroadcast.idempotency_key.in_(broadcast_keys))
    if broadcast_conditions:
        for row in (await db.execute(
            select(AdminNotificationBroadcast).where(or_(*broadcast_conditions))
        )).scalars().all():
            broadcasts[row.id] = row
            if row.idempotency_key:
                broadcasts_by_key[row.idempotency_key] = row
    names = {
        row.id: (row.nickname or row.name or "An administrator")
        for row in (await db.execute(
            select(User.id, User.name, User.nickname).where(User.id.in_(creator_ids))
        )).all()
    } if creator_ids else {}

    items: list[HistoryItemOut] = []
    for row in rows:
        try:
            channels = [c for c in json.loads(row.channels_json) if c in CHANNELS]
        except (TypeError, ValueError):
            channels = []
        comm = comms.get(row.communication_id or "")
        broadcast = (
            broadcasts.get(row.broadcast_id or "")
            or broadcasts_by_key.get(row.broadcast_key or "")
        )
        in_app_part = None
        if comm is not None:
            in_app_part = {
                "communication_id": comm.id,
                "status": comm.status,
                "audience_count": comm.audience_count,
                "published_at": _iso(comm.published_at),
                "expires_at": _iso(comm.expires_at),
            }
        sms_part = None
        if broadcast is not None or row.approval_id:
            sms_part = {
                "broadcast_id": broadcast.id if broadcast is not None else None,
                "approval_id": row.approval_id,
                "status": broadcast.status if broadcast is not None else "pending_approval",
                "recipient_count": broadcast.recipient_count if broadcast is not None else None,
                "sms_segments": broadcast.sms_segments if broadcast is not None else None,
                "completed_at": _iso(broadcast.completed_at) if broadcast is not None else None,
            }
        status = _history_summary(
            in_app_part["status"] if in_app_part else None,
            sms_part["status"] if sms_part else None,
            approval_pending=bool(row.approval_id) and broadcast is None,
        )
        items.append(HistoryItemOut(
            id=row.id,
            version=row.version,
            title=row.title,
            message=row.message,
            download_link=row.download_link,
            channels=channels,
            status=status,
            created_at=_iso(row.created_at),
            created_by={"name": names.get(row.created_by_id, "An administrator")},
            in_app=in_app_part,
            sms=sms_part,
        ))
    return HistoryOut(items=items, total=total, limit=limit, offset=offset)
