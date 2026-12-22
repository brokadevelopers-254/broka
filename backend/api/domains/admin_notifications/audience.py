from __future__ import annotations

import json
from typing import Optional

from sqlalchemy import and_, exists, func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.email import normalize_admin_recipient
from api.core.sms import normalize_ke_phone
from api.database import User
from api.models.admin_notification import (
    ACCOUNT_EMAIL, ACCOUNT_PHONE, ADMIN_NOTIFICATION_SOURCE,
)
from api.models.notification import NotificationDelivery


FILTER_FIELDS = ("search", "phone", "name", "email")
MAX_AUDIENCE_JSON_CHARS = 4_000


class AudienceValidationError(ValueError):
    pass


def _clean_filter(value: object, field: str, maximum: int) -> Optional[str]:
    if value is None:
        return None
    if not isinstance(value, str):
        raise AudienceValidationError(f"audience.{field} must be a string")
    cleaned = value.strip()
    if not cleaned:
        return None
    if len(cleaned) > maximum:
        raise AudienceValidationError(f"audience.{field} is too long")
    return cleaned


def normalize_audience(raw: dict | None) -> dict:
    if not isinstance(raw, dict):
        raise AudienceValidationError("audience must be an object")
    allowed = {"kind", *FILTER_FIELDS}
    if set(raw) - allowed:
        raise AudienceValidationError("audience contains an unsupported field")
    kind = raw.get("kind", "all")
    if kind not in ("all", "selected"):
        raise AudienceValidationError("audience.kind must be all or selected")
    limits = {"search": 100, "phone": 64, "name": 100, "email": 254}
    result = {"kind": kind}
    for field in FILTER_FIELDS:
        cleaned = _clean_filter(raw.get(field), field, limits[field])
        if cleaned is not None:
            result[field] = cleaned
    if kind == "all" and any(field in result for field in FILTER_FIELDS):
        raise AudienceValidationError("all users cannot be combined with filters")
    if kind == "selected" and not any(field in result for field in FILTER_FIELDS):
        raise AudienceValidationError("selected users require a phone, name, email or search filter")
    encoded = json.dumps(result, separators=(",", ":"), sort_keys=True)
    if len(encoded) > MAX_AUDIENCE_JSON_CHARS:
        raise AudienceValidationError("audience definition is too large")
    return result


def audience_json(audience: dict) -> str:
    return json.dumps(normalize_audience(audience), separators=(",", ":"), sort_keys=True)


def parse_stored_audience(value: str | None) -> dict:
    if not value:
        raise AudienceValidationError("stored audience is missing")
    try:
        return normalize_audience(json.loads(value))
    except (TypeError, ValueError, json.JSONDecodeError) as exc:
        raise AudienceValidationError("stored audience is invalid") from exc


def _phone_digits(column):
    value = column
    for character in ("+", " ", "-", "(", ")", ".", "/"):
        value = func.replace(value, character, "")
    return value


def _like_term(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    return f"%{escaped}%"


def audience_conditions(audience: dict, channel: str) -> list:
    audience = normalize_audience(audience)
    if channel == "sms":
        contact = User.phone.is_not(None)
    elif channel == "email":
        contact = User.email.is_not(None)
    else:
        raise AudienceValidationError("unsupported notification channel")
    conditions = [
        contact,
        or_(User.trust_score.is_(None), User.trust_score >= 20),
        User.is_flagged.is_(False),
        or_(User.account_status.is_(None), User.account_status != "suspended"),
    ]
    if audience["kind"] == "all":
        return conditions

    if "search" in audience:
        term = _like_term(audience["search"])
        conditions.append(or_(
            User.name.ilike(term, escape="\\"),
            User.nickname.ilike(term, escape="\\"),
            User.business_name.ilike(term, escape="\\"),
            User.business_display_name.ilike(term, escape="\\"),
            User.email.ilike(term, escape="\\"),
            User.phone.ilike(term, escape="\\"),
        ))
    if "phone" in audience:
        digits = normalize_ke_phone(audience["phone"])
        if digits is None:
            raise AudienceValidationError("Enter a valid phone number")
        variants = {digits}
        if digits.startswith("254") and len(digits) == 12:
            variants.add("0" + digits[3:])
        conditions.append(_phone_digits(User.phone).in_(sorted(variants)))
    if "name" in audience:
        term = _like_term(audience["name"])
        conditions.append(or_(
            User.name.ilike(term, escape="\\"),
            User.nickname.ilike(term, escape="\\"),
            User.business_name.ilike(term, escape="\\"),
            User.business_display_name.ilike(term, escape="\\"),
        ))
    if "email" in audience:
        try:
            email = normalize_admin_recipient(audience["email"])
        except ValueError as exc:
            raise AudienceValidationError("Enter a valid email address") from exc
        conditions.append(func.lower(User.email) == email.lower())
    return conditions


async def count_audience(db: AsyncSession, audience: dict, channel: str) -> int:
    return int((await db.execute(
        select(func.count(User.id)).where(*audience_conditions(audience, channel))
    )).scalar() or 0)


async def missing_recipients(
    db: AsyncSession, broadcast_id: str, audience: dict, channel: str, limit: int,
) -> list[User]:
    already_queued = exists().where(and_(
        NotificationDelivery.source_kind == ADMIN_NOTIFICATION_SOURCE,
        NotificationDelivery.source_id == broadcast_id,
        NotificationDelivery.recipient_id == User.id,
    ))
    rows = (await db.execute(
        select(User)
        .where(*audience_conditions(audience, channel), ~already_queued)
        .order_by(User.id)
        .limit(limit)
    )).scalars().all()
    return list(rows)


__all__ = [
    "AudienceValidationError", "normalize_audience", "audience_json",
    "parse_stored_audience", "audience_conditions", "count_audience",
    "missing_recipients", "ACCOUNT_PHONE", "ACCOUNT_EMAIL",
]
