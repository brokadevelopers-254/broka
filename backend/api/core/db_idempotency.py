"""Transactional, database-backed idempotency for admin mutations.

Why not Redis alone: api/core/idempotency.py's Redis guard fails open when
Redis is unreachable or disabled, expires after 24h, and never compares the
request body — so a retried key with a *different* payload gets the earlier
request's reply (or runs again when Redis is down).

Here the idempotency row is inserted, populated with the response, and
COMMITTED IN THE SAME TRANSACTION as the record it creates. Consequences:

  * If the server commits and the network times out, the retry finds a
    committed row with the same request fingerprint and replays the exact
    stored response (HTTP 201 and all) without touching domain logic again.
  * If the transaction failed or rolled back, no idempotency row survives,
    so the retry creates the record cleanly.
  * Two concurrent requests with one key collide on the UNIQUE index. Under
    PostgreSQL the second INSERT waits for the first transaction, then raises
    IntegrityError; we roll back, re-read in a fresh transaction, and replay
    the winner's response. Works across any number of API workers with no
    Redis dependency at all.
  * Same key + different canonical payload -> HTTP 409, never merged and
    never replayed.
"""
from __future__ import annotations

import asyncio
import hashlib
import json
import logging
import re
from dataclasses import dataclass
from datetime import date, datetime, timedelta
from decimal import Decimal
from typing import Any, Awaitable, Callable, Optional

from fastapi import HTTPException
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError, OperationalError
from sqlalchemy.ext.asyncio import AsyncSession

from api.models.admin_governance import AdminIdempotencyRecord

logger = logging.getLogger(__name__)

_KEY_RE = re.compile(r"^[\x21-\x7e]{1,128}$")
_DEFAULT_TTL = timedelta(hours=24)
_MAX_ATTEMPTS = 8


@dataclass
class IdempotentOutcome:
    status_code: int
    body: Any
    replayed: bool
    resource_id: Optional[str] = None


def validate_idempotency_key(raw: Optional[str]) -> str:
    key = (raw or "").strip()
    if not key or not _KEY_RE.match(key):
        raise HTTPException(
            status_code=400,
            detail="A valid X-Idempotency-Key header (1-128 visible characters) is required.",
            headers={"X-Error-Code": "IDEMPOTENCY_KEY_REQUIRED"},
        )
    return key


def _canonical(value: Any) -> Any:
    if isinstance(value, datetime):
        return value.isoformat()
    if isinstance(value, date):
        return value.isoformat()
    if isinstance(value, Decimal):
        return str(value)
    if isinstance(value, dict):
        return {str(k): _canonical(v) for k, v in sorted(value.items(), key=lambda kv: str(kv[0]))}
    if isinstance(value, (list, tuple)):
        return [_canonical(v) for v in value]
    if isinstance(value, (set, frozenset)):
        return sorted(_canonical(v) for v in value)
    if hasattr(value, "value") and not isinstance(value, (str, int)):
        return _canonical(value.value)
    return value


def payload_fingerprint(payload: Any) -> str:
    encoded = json.dumps(_canonical(payload), sort_keys=True, separators=(",", ":"), default=str)
    return hashlib.sha256(encoded.encode("utf-8")).hexdigest()


def _key_hash(key: str) -> str:
    return hashlib.sha256(key.encode("utf-8")).hexdigest()


async def _find_existing(
    db: AsyncSession, scope: str, actor_id: str, key_hash: str,
) -> Optional[AdminIdempotencyRecord]:
    return (await db.execute(
        select(AdminIdempotencyRecord).where(
            AdminIdempotencyRecord.scope == scope,
            AdminIdempotencyRecord.actor_id == actor_id,
            AdminIdempotencyRecord.key_hash == key_hash,
        )
    )).scalar_one_or_none()


def _outcome_from_row(row: AdminIdempotencyRecord, req_hash: str, default_status: int) -> IdempotentOutcome:
    if row.request_hash != req_hash:
        raise HTTPException(
            status_code=409,
            detail="This idempotency key was already used for a different request.",
            headers={"X-Error-Code": "IDEMPOTENCY_PAYLOAD_CONFLICT"},
        )
    if row.status != "completed" or row.response_json is None:
        raise HTTPException(
            status_code=409,
            detail="A request with this idempotency key is already being processed. Retry shortly.",
            headers={"Retry-After": "2"},
        )
    return IdempotentOutcome(
        status_code=int(row.http_status or default_status),
        body=json.loads(row.response_json),
        replayed=True,
        resource_id=row.resource_id,
    )


async def execute_idempotent(
    db: AsyncSession,
    *,
    scope: str,
    actor_id: str,
    key: Optional[str],
    payload: Any,
    default_status: int = 201,
    fn: Callable[[], Awaitable[tuple[Any, Optional[str]]]],
) -> IdempotentOutcome:
    """Run `fn()` once per (scope, actor_id, key) and atomically persist its reply.

    `fn` performs domain work and `flush()` only (NO commit of its own, and no
    network call while holding locks — draft and cost creation only touch the
    database). Returns `(response_body, resource_id_or_none)`.
    """
    clean_key = validate_idempotency_key(key)
    req_hash = payload_fingerprint(payload)
    kh = _key_hash(clean_key)

    for attempt in range(1, _MAX_ATTEMPTS + 1):
        # Never rollback the caller's shared session here: a rollback expires
        # every ORM object already loaded in it (e.g. the authenticated admin
        # or their session row), which then cannot lazy-load in async code.
        # Any dependency reads simply continue in the same transaction; on
        # PostgreSQL READ COMMITTED the next statement sees committed rows.
        existing = await _find_existing(db, scope, actor_id, kh)
        if existing is not None:
            return _outcome_from_row(existing, req_hash, default_status)

        now = datetime.utcnow()
        record = AdminIdempotencyRecord(
            scope=scope, actor_id=actor_id, key_hash=kh, request_hash=req_hash,
            status="in_progress", created_at=now, expires_at=now + _DEFAULT_TTL,
        )
        db.add(record)
        try:
            # Flush the reservation first: on PostgreSQL a concurrent winner
            # blocks us right here until its transaction commits.
            await db.flush()
        except IntegrityError:
            await db.rollback()
            await asyncio.sleep(min(0.05 * attempt, 0.3))
            continue
        except OperationalError as exc:
            await db.rollback()
            if "locked" in str(exc).lower() or "timeout" in str(exc).lower():
                await asyncio.sleep(min(0.05 * attempt, 0.3))
                continue
            raise

        try:
            body, resource_id = await fn()
            record.status = "completed"
            record.http_status = default_status
            record.response_json = json.dumps(body, default=str)
            record.resource_id = resource_id
            record.completed_at = datetime.utcnow()
            await db.commit()
            return IdempotentOutcome(
                status_code=default_status, body=body, replayed=False, resource_id=resource_id,
            )
        except IntegrityError:
            # A unique race on either our idempotency key or (for cost entries)
            # the domain's own uniqueness rule. Roll back cleanly; if the
            # unique violation came from our idempotency key a concurrent
            # winner exists and the next loop replays it. If it came from the
            # domain rule with no idempotency winner, re-raise the conflict.
            await db.rollback()
            winner = await _find_existing(db, scope, actor_id, kh)
            if winner is not None:
                return _outcome_from_row(winner, req_hash, default_status)
            raise
        except OperationalError as exc:
            await db.rollback()
            if ("locked" in str(exc).lower() or "timeout" in str(exc).lower()) and attempt < _MAX_ATTEMPTS:
                await asyncio.sleep(min(0.05 * attempt, 0.3))
                continue
            raise
        except Exception:
            await db.rollback()
            raise

    logger.error("[admin_idempotency] could not settle scope=%s after retries", scope)
    raise HTTPException(
        status_code=409,
        detail="Concurrent request with this idempotency key is still settling. Retry shortly.",
        headers={"Retry-After": "2"},
    )
