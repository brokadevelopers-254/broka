"""Who an administrator's broadcast reaches, and why anyone else does not.

An administrator never names an account id. An audience is either every
eligible account ("all"), or the people they picked ("selected") - by phone
number or email address, found in the dashboard by name, phone or email.
The first release also stored single-value filters (search, phone, name,
email); those still parse, so its broadcasts still show what they were.

Eligible, for every broadcast:
  * the account is not suspended, not fraud-flagged, and its trust score
    is not under 20 (the same floor that takes transacting away);
  * the contact for the channel is proven: a phone number verified with a
    code (or, for an SMS announcement the administrator chose to widen, any
    number on the account) / an email address verified with a code - an
    unverified address bounces, and bounces are what get a sending domain
    blocked;
  * the person agreed: marketing goes only where marketing_sms /
    marketing_email is yes; an announcement email skips anyone who
    unsubscribed from them (api/core/notification_preferences.py).
The same checks run again when each message is sent, so a person who
opts out after a broadcast was queued is not sent it.
"""
from __future__ import annotations

import json
from typing import Iterable, Optional

from sqlalchemy import and_, case, false, func, or_, select, true
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.email import normalize_admin_recipient
from api.core.sms import normalize_ke_phone
from api.database import User
from api.models.admin_notification import (
    ACCOUNT_EMAIL, ACCOUNT_PHONE, PURPOSE_ANNOUNCEMENT, PURPOSE_MARKETING, PURPOSES,
)
from api.models.notification import NotificationPreference


LEGACY_FILTERS = ("search", "phone", "name", "email")
MAX_CONTACTS = 2_000
MAX_AUDIENCE_JSON_CHARS = 120_000
TRUST_FLOOR = 20

# Why someone the audience names is not sent to.
EXCLUDED_RESTRICTED = "restricted"          # suspended, flagged or below the trust floor
EXCLUDED_NO_CONTACT = "no_verified_contact"  # no proven number / address for the channel
EXCLUDED_NO_CONSENT = "no_consent"          # marketing without a yes, or unsubscribed


class AudienceValidationError(ValueError):
    pass


# ── Contacts ─────────────────────────────────────────────────────────────────

def normalize_contact(value: object) -> Optional[str]:
    """A phone number as +<digits> or an email address lowercased, or None
    when it is neither."""
    if not isinstance(value, str):
        return None
    raw = value.strip()
    if not raw or len(raw) > 254:
        return None
    if "@" in raw:
        try:
            return normalize_admin_recipient(raw).lower()
        except ValueError:
            return None
    digits = normalize_ke_phone(raw)
    return f"+{digits}" if digits else None


def split_contacts(values: Iterable[object]) -> tuple[list[str], list[str]]:
    """(normalized contacts without duplicates, entries that are neither a
    phone number nor an email address), each in the order given."""
    contacts: list[str] = []
    seen: set[str] = set()
    invalid: list[str] = []
    for value in values:
        normalized = normalize_contact(value)
        if normalized is None:
            if isinstance(value, str) and value.strip():
                invalid.append(value.strip()[:64])
            continue
        if normalized not in seen:
            seen.add(normalized)
            contacts.append(normalized)
    return contacts, invalid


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
    """The audience as it is stored and compared: kind, the picked contacts
    (normalized, de-duplicated), the first release's filters, and whether
    unverified numbers are included."""
    if not isinstance(raw, dict):
        raise AudienceValidationError("audience must be an object")
    allowed = {"kind", "contacts", "include_unverified", *LEGACY_FILTERS}
    if set(raw) - allowed:
        raise AudienceValidationError("audience contains an unsupported field")
    kind = raw.get("kind", "all")
    if kind not in ("all", "selected"):
        raise AudienceValidationError("audience.kind must be all or selected")
    result: dict = {"kind": kind}
    limits = {"search": 100, "phone": 64, "name": 100, "email": 254}
    for field in LEGACY_FILTERS:
        cleaned = _clean_filter(raw.get(field), field, limits[field])
        if cleaned is not None:
            result[field] = cleaned
    contacts_raw = raw.get("contacts")
    if contacts_raw is not None:
        if not isinstance(contacts_raw, list):
            raise AudienceValidationError("audience.contacts must be a list")
        if len(contacts_raw) > MAX_CONTACTS:
            raise AudienceValidationError(f"Pick at most {MAX_CONTACTS:,} people for one broadcast")
        contacts, invalid = split_contacts(contacts_raw)
        if invalid:
            raise AudienceValidationError(
                f"{len(invalid)} entr{'y is' if len(invalid) == 1 else 'ies are'} not a phone number "
                f"or email address: {', '.join(invalid[:5])}"
            )
        if contacts:
            result["contacts"] = contacts
    include_unverified = raw.get("include_unverified", False)
    if not isinstance(include_unverified, bool):
        raise AudienceValidationError("audience.include_unverified must be true or false")
    if include_unverified:
        result["include_unverified"] = True
    has_selection = "contacts" in result or any(field in result for field in LEGACY_FILTERS)
    if kind == "all" and has_selection:
        raise AudienceValidationError("All users cannot be combined with picked people or filters")
    if kind == "selected" and not has_selection:
        raise AudienceValidationError("Pick at least one person by phone number or email address")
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


def describe(audience: dict) -> str:
    """One line for history: "All eligible users" / "3 people"."""
    if audience.get("kind") == "all":
        return "All eligible users"
    contacts = audience.get("contacts") or []
    if contacts:
        return f"{len(contacts):,} picked {'person' if len(contacts) == 1 else 'people'}"
    parts = [f"{field} \u201c{audience[field]}\u201d" for field in LEGACY_FILTERS if field in audience]
    return "Matching " + ", ".join(parts)


# ── Who is eligible ──────────────────────────────────────────────────────────

def _phone_digits(column):
    value = column
    for character in ("+", " ", "-", "(", ")", ".", "/"):
        value = func.replace(value, character, "")
    return value


def _like_term(value: str) -> str:
    escaped = value.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_")
    return f"%{escaped}%"


def _name_match(term: str):
    return or_(
        User.name.ilike(term, escape="\\"),
        User.nickname.ilike(term, escape="\\"),
        User.business_name.ilike(term, escape="\\"),
        User.business_display_name.ilike(term, escape="\\"),
    )


def _legacy_conditions(audience: dict) -> list:
    """The first release's single-value filters (stored broadcasts only)."""
    conditions = []
    if "search" in audience:
        term = _like_term(audience["search"])
        conditions.append(or_(_name_match(term), User.email.ilike(term, escape="\\"),
                              User.phone.ilike(term, escape="\\")))
    if "phone" in audience:
        digits = normalize_ke_phone(audience["phone"])
        if digits is None:
            raise AudienceValidationError("Enter a valid phone number")
        variants = {digits}
        if digits.startswith("254") and len(digits) == 12:
            variants.add("0" + digits[3:])
        conditions.append(_phone_digits(User.phone).in_(sorted(variants)))
    if "name" in audience:
        conditions.append(_name_match(_like_term(audience["name"])))
    if "email" in audience:
        try:
            email = normalize_admin_recipient(audience["email"])
        except ValueError as exc:
            raise AudienceValidationError("Enter a valid email address") from exc
        conditions.append(func.lower(User.email) == email.lower())
    return conditions


def _restricted():
    # Every operand is NOT NULL (a NULL trust score is the unscored default,
    # 100), so the expression is never NULL and NOT of it is never NULL.
    return or_(
        User.account_status == "suspended",
        User.is_flagged.is_(True),
        and_(User.trust_score.is_not(None), User.trust_score < TRUST_FLOOR),
    )


def _has_contact(channel: str, include_unverified: bool):
    if channel == "sms":
        if include_unverified:
            return and_(User.phone.is_not(None), User.phone != "")
        return and_(User.phone.is_not(None), User.phone != "", User.phone_verified.is_(True))
    if channel == "email":
        # Signup has stored "" for an address it could not read; that is no
        # address at all.
        return and_(User.email.is_not(None), User.email != "", User.email_verified.is_(True))
    raise AudienceValidationError("unsupported notification channel")


def _consents(channel: str, purpose: str):
    P = NotificationPreference
    if purpose == PURPOSE_MARKETING:
        return (P.marketing_sms if channel == "sms" else P.marketing_email).is_(True)
    if channel == "email":
        # NULL (never chosen, or no preferences row) is "on".
        return or_(P.announcement_email.is_(None), P.announcement_email.is_(True))
    return None


def check_purpose(purpose: str) -> None:
    if purpose not in PURPOSES:
        raise AudienceValidationError("purpose must be announcement or marketing")


def eligibility_conditions(channel: str, purpose: str, include_unverified: bool = False) -> list:
    check_purpose(purpose)
    conditions = [~_restricted(), _has_contact(channel, include_unverified)]
    consent = _consents(channel, purpose)
    if consent is not None:
        conditions.append(consent)
    return conditions


def _with_preferences(statement):
    return statement.outerjoin(NotificationPreference, NotificationPreference.user_id == User.id)


def _selection_conditions(audience: dict, user_ids: Optional[list[str]]) -> list:
    if audience["kind"] == "all":
        return []
    if "contacts" in audience:
        return [User.id.in_(user_ids or [])]
    return _legacy_conditions(audience)


async def resolve_contacts(db: AsyncSession, contacts: list[str]) -> dict[str, dict]:
    """{contact: {id, name, nickname, phone, email}} for each contact that
    names an account; unmatched contacts are absent. A phone is matched as
    stored (+254..., the signup form's shape) first, then by its digits -
    older rows hold 07..."""
    found: dict[str, dict] = {}
    phones = [c for c in contacts if c.startswith("+")]
    emails = [c for c in contacts if "@" in c]
    columns = (User.id, User.name, User.nickname, User.phone, User.email)

    def keep(contact: str, row) -> None:
        found[contact] = {"id": row.id, "name": row.name, "nickname": row.nickname,
                          "phone": row.phone, "email": row.email}

    for start in range(0, len(phones), 500):
        chunk = phones[start:start + 500]
        for row in (await db.execute(select(*columns).where(User.phone.in_(chunk)))).all():
            keep(row.phone, row)
    missing = [c for c in phones if c not in found]
    for start in range(0, len(missing), 250):
        chunk = missing[start:start + 250]
        variants: dict[str, str] = {}
        for contact in chunk:
            digits = contact[1:]
            variants[digits] = contact
            if digits.startswith("254") and len(digits) == 12:
                variants["0" + digits[3:]] = contact
        rows = (await db.execute(
            select(*columns, _phone_digits(User.phone).label("digits"))
            .where(_phone_digits(User.phone).in_(list(variants)))
        )).all()
        for row in rows:
            contact = variants.get(row.digits)
            if contact and contact not in found:
                keep(contact, row)
    for start in range(0, len(emails), 500):
        chunk = emails[start:start + 500]
        rows = (await db.execute(select(*columns).where(func.lower(User.email).in_(chunk)))).all()
        for row in rows:
            contact = (row.email or "").lower()
            if contact in chunk and contact not in found:
                keep(contact, row)
    return found


def _count_where(condition):
    return func.coalesce(func.sum(case((condition, 1), else_=0)), 0)


async def breakdown(
    db: AsyncSession, audience: dict, channel: str, purpose: str,
    *, user_ids: Optional[list[str]] = None,
) -> dict:
    """How many accounts the audience names, how many it reaches and why the
    rest are left out - one aggregate query. For an SMS audience that keeps
    to verified numbers it also says how many more an unverified number
    would add, so the administrator can decide with the figure in front of
    them."""
    check_purpose(purpose)
    include_unverified = bool(audience.get("include_unverified"))
    restricted = _restricted()
    contact = _has_contact(channel, include_unverified)
    consent = _consents(channel, purpose)
    consent_ok = consent if consent is not None else true()
    columns = [
        func.count(User.id),
        _count_where(restricted),
        _count_where(and_(~restricted, ~contact)),
        _count_where(and_(~restricted, contact, ~consent) if consent is not None else false()),
        _count_where(and_(~restricted, contact, consent_ok)),
    ]
    if channel == "sms" and not include_unverified:
        columns.append(_count_where(and_(
            ~restricted, _has_contact("sms", True), User.phone_verified.is_(False), consent_ok,
        )))
    statement = _with_preferences(select(*columns).select_from(User)).where(
        *_selection_conditions(audience, user_ids)
    )
    row = (await db.execute(statement)).one()
    result = {
        "matched": int(row[0] or 0),
        "reachable": int(row[4] or 0),
        "excluded": {
            EXCLUDED_RESTRICTED: int(row[1] or 0),
            EXCLUDED_NO_CONTACT: int(row[2] or 0),
            EXCLUDED_NO_CONSENT: int(row[3] or 0),
        },
        "unverified_phones": int(row[5] or 0) if len(row) > 5 else 0,
    }
    return result


async def eligible_ids(
    db: AsyncSession, audience: dict, channel: str, purpose: str, *,
    user_ids: Optional[list[str]] = None, after: Optional[str] = None, limit: Optional[int] = None,
) -> list[str]:
    """Eligible account ids in id order, after `after` (keyset pages)."""
    statement = _with_preferences(select(User.id).select_from(User)).where(
        *eligibility_conditions(channel, purpose, bool(audience.get("include_unverified"))),
        *_selection_conditions(audience, user_ids),
    )
    if after is not None:
        statement = statement.where(User.id > after)
    statement = statement.order_by(User.id)
    if limit is not None:
        statement = statement.limit(limit)
    return [row[0] for row in (await db.execute(statement)).all()]


async def sample(
    db: AsyncSession, audience: dict, channel: str, purpose: str, *,
    user_ids: Optional[list[str]] = None, limit: int = 8,
) -> list[dict]:
    """A few of the people who will receive it, by name, for the preview."""
    rows = (await db.execute(
        _with_preferences(select(User.name, User.nickname, User.phone, User.email).select_from(User)).where(
            *eligibility_conditions(channel, purpose, bool(audience.get("include_unverified"))),
            *_selection_conditions(audience, user_ids),
        ).order_by(User.name, User.id).limit(limit)
    )).all()
    return [
        {"name": row.name or row.nickname or "Unnamed account",
         "contact": row.phone if channel == "sms" else row.email}
        for row in rows
    ]


def destination(channel: str) -> str:
    return ACCOUNT_PHONE if channel == "sms" else ACCOUNT_EMAIL


__all__ = [
    "AudienceValidationError", "MAX_CONTACTS", "normalize_contact", "split_contacts",
    "normalize_audience", "audience_json", "parse_stored_audience", "describe",
    "eligibility_conditions", "resolve_contacts", "breakdown", "eligible_ids", "sample",
    "check_purpose", "destination", "EXCLUDED_RESTRICTED", "EXCLUDED_NO_CONTACT",
    "EXCLUDED_NO_CONSENT", "PURPOSE_ANNOUNCEMENT", "PURPOSE_MARKETING",
]
