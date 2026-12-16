"""Every device catches up on its own: each phone's place in the offline sync.

The offline sync (api/core/message_delivery.py, GET /negotiate/sync) keeps,
per account, which messages no phone of theirs has acknowledged. The first
phone to sync takes them and they become DELIVERED - right for the sender's
double tick, wrong for a second phone: it was never handed them, and a
person signed in on two phones found what the other one had collected only
by opening each conversation. Order updates (store_order_notifications) had
no sync at all. A push that never reached a phone - the app force-stopped by
a battery manager, no phone signed in at the time, FCM refusing - left
nothing on it but the feed, which nobody opens to find out.

This module keeps one row per (account, device) - api/models/device_sync.py -
and for each stream ("messages", "events") where that device is:

  cursor    (created_at, id) of the last record of the newest page the
            device stored in full. The app sends it back with the page's
            acknowledgement (`cursor`), only once everything in the page is
            stored; the server never moves it past a page it handed out.
  recent    the ids the device acknowledged from GRACE before its cursor on.
  baseline  when the device first synced (the row's created_at).

A device is handed, per stream, the records from max(baseline, cursor) less
GRACE onwards that are not in `recent`. Reading GRACE behind the cursor is
what finds a record that committed after a later one (its created_at is
earlier than records the device already has), and `recent` is what keeps
that re-read from handing the device what it already stored. So the window
is a low-water mark plus the exact exceptions above it, not a timestamp
alone. For messages, the account's undelivered rows are still handed out
wherever they are, as before - a message no phone has acknowledged never
falls out of the sync.

What is never done here: marking anything read, sending a push, a text or a
browser notification. A sync hands out records and records what a device
stored; showing them is the app's, reading them is the person's.

Every step is one log line - DEVICE_SYNC_*, NOTIFICATION_SYNC_*,
NOTIFICATION_EVENT_* - with ids only. The device is named by a hash of its
id (`device=`), never by the id itself.
"""
from __future__ import annotations

import hashlib
import json
import logging
import re
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Iterable, Optional

from sqlalchemy import and_, delete, or_, select
from sqlalchemy.exc import IntegrityError, SQLAlchemyError

from api.models.device_sync import DeviceSyncState

logger = logging.getLogger(__name__)

STREAMS = ("messages", "events")
# How far behind a device's cursor its window starts. A message or an order
# update is written and committed in one short transaction (no network call
# is ever made inside one - AGENTS.md), so one committing more than two
# minutes after its own created_at is not something this has to cover; a
# message that did is still handed out by the account's undelivered rows
# unless another phone acknowledged it first.
GRACE = timedelta(minutes=2)
# The exceptions kept per stream. Past this many acknowledgements inside the
# window the oldest are dropped, and the worst that does is hand them out
# again - the app keeps each record once, by id.
RECENT_MAX = 400
# Installs kept per account. The least recently seen goes when a new one
# starts syncing past this: a reinstall makes a new id, and the old one
# would otherwise be kept for its whole retention.
MAX_DEVICES_PER_USER = 10
# A device not seen for this long is forgotten. Coming back after that, it
# starts again from a fresh baseline - what it missed is in each
# conversation's history and the order feed.
RETENTION_DAYS = 60

_DEVICE_ID = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
_LOG_LABEL = re.compile(r"[^A-Za-z0-9_.:\-]")
_COLUMNS = {
    "messages": ("messages_cursor_at", "messages_cursor_id", "messages_recent"),
    "events": ("events_cursor_at", "events_cursor_id", "events_recent"),
}


def _now() -> datetime:
    return datetime.utcnow()


def _iso(dt: Optional[datetime]) -> Optional[str]:
    return dt.isoformat() + "Z" if dt else None


def _fmt(value) -> str:
    if value is None or value == "":
        return "-"
    if isinstance(value, bool):
        return "true" if value else "false"
    if isinstance(value, datetime):
        return _iso(value)
    return "_".join(str(value).split()) or "-"


def log_event(event: str, **fields) -> None:
    """EVENT key=value ... - the format of api/core/message_delivery's lines."""
    fields.setdefault("timestamp", _now())
    logger.info("%s %s", event, " ".join(f"{k}={_fmt(v)}" for k, v in fields.items()))


def log_label(value: Optional[str], limit: int = 48) -> Optional[str]:
    """A word the app sent (a trigger, a sync id), fit for the log: only its
    own characters, so it can never forge another field of the line."""
    if not value:
        return None
    cleaned = _LOG_LABEL.sub("", value)[:limit]
    return cleaned or None


def clean_device_id(value: Optional[str]) -> Optional[str]:
    """The app's install id, or None for anything that is not one."""
    if not isinstance(value, str):
        return None
    value = value.strip()
    return value if _DEVICE_ID.match(value) else None


def device_label(device_id: str) -> str:
    """A short hash of the install id for log lines: enough to follow one
    phone, nothing that names it."""
    return hashlib.sha256(device_id.encode("utf-8")).hexdigest()[:10]


def make_cursor(created_at: datetime, record_id: str) -> str:
    return f"{created_at.isoformat()}Z|{record_id}"


def parse_cursor(cursor: Optional[str]) -> Optional[tuple[datetime, str]]:
    """`<created_at ISO>|<id>`, as message_delivery's page cursors. None for
    none; ValueError for anything malformed."""
    if not cursor:
        return None
    from api.core.timeutil import parse_iso_to_naive_utc
    at, sep, rid = cursor.partition("|")
    if not sep or not rid or len(rid) > 64:
        raise ValueError("bad cursor")
    return parse_iso_to_naive_utc(at), rid


@dataclass(frozen=True)
class DeviceState:
    """A device's row, read in one go - never the ORM object, which a later
    rollback would expire under the caller."""
    id: str
    user_id: str
    device: str                  # device_label, for the log
    created_at: datetime
    cursors: dict                # stream -> (created_at, id) | None
    recent: dict                 # stream -> {id: created_at}


@dataclass(frozen=True)
class Window:
    """What a device is handed for one stream: records created at or after
    `since`, except `exclude` - those it already stored."""
    since: datetime
    exclude: frozenset


def _recent_of(raw: Optional[str]) -> dict:
    from api.core.timeutil import parse_iso_to_naive_utc
    out: dict = {}
    if not raw:
        return out
    try:
        items = json.loads(raw)
    except (TypeError, ValueError):
        return out
    for item in items if isinstance(items, list) else ():
        try:
            rid, at = item
            if isinstance(rid, str) and rid:
                out[rid] = parse_iso_to_naive_utc(at)
        except (TypeError, ValueError):
            continue
    return out


def _snapshot(row: DeviceSyncState) -> DeviceState:
    cursors, recent = {}, {}
    for stream, (at_col, id_col, recent_col) in _COLUMNS.items():
        at, rid = getattr(row, at_col), getattr(row, id_col)
        cursors[stream] = (at, rid) if at is not None and rid else None
        recent[stream] = _recent_of(getattr(row, recent_col))
    return DeviceState(id=row.id, user_id=row.user_id, device=device_label(row.device_id),
                       created_at=row.created_at, cursors=cursors, recent=recent)


def _window_start(cursor: Optional[tuple[datetime, str]], baseline: datetime) -> datetime:
    """Where a device's window opens: GRACE behind its cursor, and never
    before its baseline. A cursor can sit before the baseline - the first
    page a phone stores may end on a message no phone ever acknowledged,
    sent weeks before this one first synced - and a window opened there
    would hand the phone the account's whole history since."""
    at = cursor[0] if cursor else baseline
    return max(at, baseline) - GRACE


def window(state: DeviceState, stream: str) -> Window:
    since = _window_start(state.cursors.get(stream), state.created_at)
    exclude = frozenset(rid for rid, at in state.recent.get(stream, {}).items() if at >= since)
    return Window(since=since, exclude=exclude)


def _unavailable(stage: str, exc: BaseException) -> None:
    # The table not there yet (the release step has not run), or the
    # database refusing: the sync goes on without this device's place in
    # it, as it did before device states existed.
    logger.warning("DEVICE_SYNC_UNAVAILABLE stage=%s error=%s", stage, type(exc).__name__)


async def _select(db, user_id: str, device_id: str) -> Optional[DeviceSyncState]:
    return (await db.execute(
        select(DeviceSyncState).where(DeviceSyncState.user_id == user_id,
                                      DeviceSyncState.device_id == device_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()


async def open_state(db, user_id: str, device_id: str, *, platform: Optional[str] = None,
                     touch: bool = True) -> Optional[DeviceState]:
    """This device's state for this account, made on its first sync. Ends
    the transaction it used (commit, or rollback on failure), so the caller
    starts clean either way.

    None when the table cannot be used - a database the release step has not
    reached yet: the caller syncs as it did before device states existed.
    `touch` records the sync as the device's latest (the first page of a
    pass; later pages only read).
    """
    now = _now()
    created = False
    try:
        row = await _select(db, user_id, device_id)
        if row is None:
            row = DeviceSyncState(user_id=user_id, device_id=device_id,
                                  platform=platform[:16] if platform else None,
                                  created_at=now, last_seen_at=now, updated_at=now)
            try:
                # A savepoint: only this insert is undone when another
                # request for the same device made the row first.
                async with db.begin_nested():
                    db.add(row)
                created = True
            except IntegrityError:
                row = await _select(db, user_id, device_id)
                if row is None:
                    raise
        elif touch:
            row.last_seen_at = now
            row.updated_at = now
        state = _snapshot(row)
        pruned = 0
        if created:
            stale = (await db.execute(
                select(DeviceSyncState.id).where(DeviceSyncState.user_id == user_id)
                .order_by(DeviceSyncState.last_seen_at.desc(), DeviceSyncState.created_at.desc())
                .offset(MAX_DEVICES_PER_USER)
            )).scalars().all()
            if stale:
                pruned = (await db.execute(
                    delete(DeviceSyncState).where(DeviceSyncState.id.in_(stale))
                )).rowcount or 0
        await db.commit()
    except SQLAlchemyError as exc:
        await db.rollback()
        _unavailable("open", exc)
        return None
    if created:
        log_event("DEVICE_SYNC_STATE_CREATED", user_id=user_id, device=state.device,
                  platform=platform, pruned=pruned)
    return state


async def record_acks(db, state: DeviceState, stream: str, acked: dict,
                      cursor: Optional[tuple[datetime, str]]) -> Optional[dict]:
    """The device stored `acked` ({id: created_at}, already checked to be
    the account's own) and, when `cursor` is given, every record of the page
    ending there. Moves the cursor forward only, never past now, and keeps
    the exceptions the new window needs. Ends its transaction.

    Returns {"cursor": the device's cursor now, "advanced": bool}, or None
    when the state could not be written (the acknowledgement of the
    messages themselves stands either way).
    """
    at_col, id_col, recent_col = _COLUMNS[stream]
    now = _now()
    if cursor is not None and cursor[0] > now:
        # A cursor is a position the server handed out, so never later than
        # now; one from the future would skip what happens until then.
        cursor = (now, cursor[1])
    try:
        row = (await db.execute(
            select(DeviceSyncState).where(DeviceSyncState.id == state.id)
            .with_for_update().execution_options(populate_existing=True)
        )).scalar_one_or_none()
        if row is None:
            await db.rollback()
            return None
        old_at, old_id = getattr(row, at_col), getattr(row, id_col)
        old = (old_at, old_id) if old_at is not None and old_id else None
        new = old
        if cursor is not None and (old is None or cursor > old):
            new = cursor
        recent = _recent_of(getattr(row, recent_col))
        recent.update(acked)
        since = _window_start(new, row.created_at)
        kept = sorted(((rid, at) for rid, at in recent.items() if at >= since),
                      key=lambda kv: (kv[1], kv[0]))[-RECENT_MAX:]
        setattr(row, at_col, new[0] if new else None)
        setattr(row, id_col, new[1] if new else None)
        setattr(row, recent_col, json.dumps([[rid, at.isoformat()] for rid, at in kept],
                                            separators=(",", ":")) if kept else None)
        row.updated_at = now
        await db.commit()
    except SQLAlchemyError as exc:
        await db.rollback()
        _unavailable(f"ack_{stream}", exc)
        return None
    advanced = new != old
    if advanced:
        log_event("DEVICE_SYNC_CURSOR_ADVANCED", stream=stream, recipient_id=state.user_id,
                  device=state.device, cursor_from=old[0] if old else None,
                  cursor_to=new[0] if new else None)
    return {"cursor": make_cursor(*new) if new else None, "advanced": advanced}


# ── Messages (GET /negotiate/sync, POST /negotiate/sync/ack) ─────────────────

async def acknowledge_messages(db, *, user_id: str, device_id: str, message_ids: Iterable[str],
                               cursor: Optional[tuple[datetime, str]],
                               sync_id: Optional[str] = None) -> Optional[dict]:
    """This device stored these messages (message_delivery.mark_delivered
    has recorded the account's delivery already). Only the account's own
    delivery rows count: an id that is someone else's message is ignored."""
    from api.models.message_delivery import MessageDelivery

    state = await open_state(db, user_id, device_id, touch=False)
    if state is None:
        return None
    ids = list(dict.fromkeys(i for i in message_ids if i))
    acked: dict = {}
    if ids:
        MD = MessageDelivery
        try:
            acked = dict((await db.execute(
                select(MD.message_id, MD.message_created_at)
                .where(MD.recipient_id == user_id, MD.message_id.in_(ids))
            )).all())
            await db.commit()
        except SQLAlchemyError as exc:
            await db.rollback()
            _unavailable("ack_messages_lookup", exc)
            return None
    return await record_acks(db, state, "messages", acked, cursor)


# ── Order updates (GET /notifications/sync, POST /notifications/sync/ack) ────

def event_out(n) -> dict:
    """One order update as the sync hands it out: the feed's own fields
    (GET /orders/notifications), plus the push's type - what the app routes
    a tap on - and what became of its push, which is how the app decides
    whether a notification for it is still on its way."""
    from api.domains.store_orders.notify import PUSH_TYPE, _view as feed_item

    return {**feed_item(n), "type": PUSH_TYPE, "push_state": n.push_state}


async def events_page(db, *, user_id: str, win: Window, after: Optional[tuple[datetime, str]],
                      limit: int) -> tuple[list, bool]:
    """One page of the order updates addressed to `user_id` inside this
    device's window, oldest first, in (created_at, id) order so a page
    boundary never splits or repeats an update that shares a timestamp."""
    from api.models.store_order import StoreOrderNotification as N

    q = select(N).where(N.recipient_id == user_id, N.created_at >= win.since)
    if win.exclude:
        q = q.where(N.id.notin_(sorted(win.exclude)))
    if after is not None:
        at, rid = after
        q = q.where(or_(N.created_at > at, and_(N.created_at == at, N.id > rid)))
    rows = (await db.execute(q.order_by(N.created_at, N.id).limit(limit + 1))).scalars().all()
    return list(rows[:limit]), len(rows) > limit


async def acknowledge_events(db, *, state: DeviceState, event_ids: Iterable[str],
                             cursor: Optional[tuple[datetime, str]],
                             sync_id: Optional[str] = None, final: bool = False) -> dict:
    """This device stored these order updates. Only the account's own count;
    another account's id is "unknown" and changes nothing. Never a read."""
    from api.models.store_order import StoreOrderNotification as N

    ids = list(dict.fromkeys(i for i in event_ids if i))
    known: dict = {}
    orders: dict = {}
    if ids:
        rows = (await db.execute(
            select(N.id, N.created_at, N.order_id).where(N.recipient_id == state.user_id,
                                                          N.id.in_(ids))
        )).all()
        await db.commit()
        known = {rid: at for rid, at, _ in rows}
        orders = {rid: oid for rid, _, oid in rows}
    unknown = [i for i in ids if i not in known]
    result = await record_acks(db, state, "events", known, cursor)
    for rid in ids:
        if rid in known:
            log_event("NOTIFICATION_EVENT_ACK_RECEIVED", event_id=rid, order_id=orders.get(rid),
                      recipient_id=state.user_id, device=state.device, sync_id=sync_id,
                      result="stored")
    if unknown:
        logger.warning("NOTIFICATION_EVENT_ACK_REJECTED recipient_id=%s device=%s count=%d "
                       "reason=not_recipient_or_not_found", state.user_id, state.device, len(unknown))
    if final:
        log_event("NOTIFICATION_SYNC_COMPLETED", recipient_id=state.user_id, device=state.device,
                  sync_id=sync_id, acknowledged=len(known), unknown=len(unknown),
                  cursor=(result or {}).get("cursor"))
    return {
        "acknowledged": [i for i in ids if i in known],
        "unknown": unknown,
        "cursor": (result or {}).get("cursor"),
        "recorded": result is not None,
    }


# ── Housekeeping (workers._message_delivery_loop) ────────────────────────────

async def prune(now: Optional[datetime] = None) -> int:
    """Forget devices not seen for RETENTION_DAYS. Never raises."""
    from api.database import AsyncSessionLocal

    cutoff = (now or _now()) - timedelta(days=RETENTION_DAYS)
    try:
        async with AsyncSessionLocal() as db:
            result = await db.execute(
                delete(DeviceSyncState).where(DeviceSyncState.last_seen_at < cutoff))
            await db.commit()
    except SQLAlchemyError as exc:
        _unavailable("prune", exc)
        return 0
    removed = int(result.rowcount or 0)
    if removed:
        log_event("DEVICE_SYNC_STATE_PRUNED", count=removed, cutoff=cutoff)
    return removed
