"""BROKA - Audit Log (append-only, redacted, with before/after state).

Records who did what, when, on which resource. Covers authentication and
session events, administrator permission changes, moderation, order
investigations, financial adjustments, escrow provider changes,
communications, configuration changes and sensitive exports.

Invariants:
  * Append-only: no administrative API updates or deletes rows. SQLAlchemy
    Core/ORM UPDATE and DELETE against `audit_logs` are refused by an event
    listener below, and on PostgreSQL a BEFORE UPDATE/DELETE/TRUNCATE trigger
    (installed by init_db's migrations list) refuses them inside the database
    itself — even from a hand-written SQL statement.
  * Never records secrets: passwords, password hashes, bearer/refresh tokens,
    TOTP codes or secrets, recovery codes, full payment credentials or card
    numbers are stripped from structured payloads and redacted from free text.
  * DateTime stays naive UTC (AGENTS.md rule).
"""
from __future__ import annotations

import json
import logging
import re
from datetime import date, datetime
from typing import Any, Optional

from sqlalchemy import event
from sqlalchemy.engine import Engine as _sa_engine
from sqlalchemy.ext.asyncio import AsyncSession

logger = logging.getLogger(__name__)

_SENSITIVE_KEY_PARTS = (
    "password", "passwd", "pwd_hash", "secret", "token", "totp", "otp",
    "recovery_code", "cvv", "cvc", "card_number", "card_no", "pin",
    "confirmation_code", "authorization", "cookie", "private_key",
    "api_key", "apikey", "access_key", "credential",
)
# `code` alone is too broad (status_code, reason_code); exact code/otp keys only.
_SENSITIVE_EXACT_KEYS = {"code", "mfa", "mfa_code", "one_time_code", "jti_token"}

_BEARER_RE = re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}")
_JWT_RE = re.compile(r"\beyJ[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\.[A-Za-z0-9_-]{6,}\b")
# Payment card PANs are 15-19 digits (Kenyan MSISDN in national/international
# format is 9-12 digits; JSON timestamps are 10 digits — neither is a PAN).
_CARD_RE = re.compile(r"(?<!\d)(?:\d[ -]?){15,19}(?!\d)")
# Identifiers such as UUIDs are hex groups joined by hyphens. One of their
# groups can be a run of 15-19 digits (e.g. `...-4985-8865-7132880d51fb`),
# which _CARD_RE would otherwise rewrite and corrupt the identifier.
_UUID_RE = re.compile(
    r"\b[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}\b"
)


def _is_sensitive_key(key: str) -> bool:
    lowered = key.lower()
    if lowered in _SENSITIVE_EXACT_KEYS:
        return True
    # `token` in `fcm_token`/`access_token` is a credential; `token_count` is
    # AI token usage billing, not a secret — never redact counts or types.
    if lowered in ("token_count", "tokens", "input_tokens", "output_tokens", "total_tokens", "tokens_used"):
        return False
    return any(part in lowered for part in _SENSITIVE_KEY_PARTS)


def _redact_card_numbers(text: str) -> str:
    """Redact card-like digit runs while leaving UUIDs untouched."""
    pieces: list[str] = []
    cursor = 0
    for match in _UUID_RE.finditer(text):
        pieces.append(_CARD_RE.sub("[REDACTED_NUMBER]", text[cursor:match.start()]))
        pieces.append(match.group(0))
        cursor = match.end()
    pieces.append(_CARD_RE.sub("[REDACTED_NUMBER]", text[cursor:]))
    return "".join(pieces)


def redact_text(text: str) -> str:
    if not text:
        return ""
    redacted = _BEARER_RE.sub(lambda m: f"{m.group(1)} [REDACTED]", text)
    redacted = _JWT_RE.sub("[REDACTED_TOKEN]", redacted)
    redacted = _redact_card_numbers(redacted)
    return redacted


def redact_sensitive(value: Any, _depth: int = 0) -> Any:
    """Recursively scrub secret-bearing fields from dicts/lists/scalars."""
    if _depth > 8:
        return "[truncated]"
    if isinstance(value, dict):
        return {
            str(k): ("[REDACTED]" if _is_sensitive_key(str(k)) else redact_sensitive(v, _depth + 1))
            for k, v in value.items()
        }
    if isinstance(value, (list, tuple, set)):
        return [redact_sensitive(v, _depth + 1) for v in value]
    if isinstance(value, str):
        return redact_text(value)
    if isinstance(value, (datetime, date)):
        return value.isoformat()
    if isinstance(value, (int, float, bool)) or value is None:
        return value
    return redact_text(str(value))


def format_audit_detail(detail: Optional[str], before: Any, after: Any) -> str:
    clean_detail = redact_text(detail or "")[:2000]
    if before is None and after is None:
        return clean_detail
    payload: dict[str, Any] = {}
    if before is not None:
        payload["before"] = redact_sensitive(before)
    if after is not None:
        payload["after"] = redact_sensitive(after)
    state = json.dumps(payload, sort_keys=True, default=str, ensure_ascii=False)
    combined = f"{clean_detail} | {state}" if clean_detail else state
    # detail is TEXT in Postgres and unbounded in SQLite; cap runaway payloads
    # while keeping both state snapshots visible for normal admin actions.
    return combined[:12000]


async def record_audit(
    db: AsyncSession,
    actor_id: str,
    action: str,
    resource_type: str,
    resource_id: str,
    detail: Optional[str] = None,
    ip_address: Optional[str] = None,
    *,
    before: Any = None,
    after: Any = None,
) -> None:
    """Stage an append-only, redacted audit row. Caller commits.

    `detail` stays a plain string so existing dashboard contracts
    (`detail: string`) never break; `before`/`after` snapshots, when given,
    are redacted and appended as JSON in the same field.
    """
    from api.database import AuditLog  # avoid circular import at module level
    entry = AuditLog(
        actor_id=actor_id or "system",
        action=action,
        resource_type=resource_type,
        resource_id=str(resource_id),
        detail=format_audit_detail(detail, before, after),
        ip_address=(ip_address or None) and str(ip_address)[:64],
        created_at=datetime.utcnow(),
    )
    db.add(entry)
    logger.info(
        "[audit] actor=%s action=%s resource=%s/%s",
        actor_id, action, resource_type, resource_id,
    )


def _forbid_audit_mutation(mapper, connection, target) -> None:
    raise RuntimeError("audit_logs is append-only: UPDATE and DELETE are forbidden")


# ORM unit-of-work events cover session.delete(audit_row) and ORM attribute edits
# flushed through the session (which bypass Core DML table events on some paths).
from api.database import AuditLog as _AuditLog  # noqa: E402

event.listen(_AuditLog, "before_update", _forbid_audit_mutation)
event.listen(_AuditLog, "before_delete", _forbid_audit_mutation)


_AUDIT_DML_PREFIXES = (
    "update audit_logs",
    'update "audit_logs"',
    "delete from audit_logs",
    'delete from "audit_logs"',
)


@event.listens_for(_sa_engine, "before_cursor_execute")
def _forbid_core_audit_dml(conn, cursor, statement, parameters, context, executemany) -> None:
    """Refuse Core / text() UPDATE or DELETE against audit_logs at the cursor.

    Combined with the mapper events above (session.delete / ORM attribute
    mutation) and the PostgreSQL BEFORE UPDATE OR DELETE trigger installed by
    migrations, no application path can rewrite history.
    """
    head = statement.lstrip().lower()
    if head.startswith(_AUDIT_DML_PREFIXES):
        raise RuntimeError("audit_logs is append-only: UPDATE and DELETE are forbidden")
