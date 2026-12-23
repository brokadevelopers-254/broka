"""HTTP contracts for how a person is told about orders and store
conversations: their preferences, the browsers they turned notifications on
in, the receipts those browsers send, the badges, and the links the texts
carry. Mounted at /notifications (main.py).

    GET    /notifications/preferences             what applies now, and where it goes
    PATCH  /notifications/preferences             a choice (recorded as consent)
    GET|POST /notifications/unsubscribe/{token}  a broadcast email's unsubscribe link
                                                 (api/domains/admin_notifications/unsubscribe.py)
    GET    /notifications/summary                 badge counts: order updates, messages, the store's attention
    GET    /notifications/deliveries?order_id=    what happened on each channel to the caller's own updates
    GET    /notifications/sync?device_id=         the app: order updates this device has not stored yet
    POST   /notifications/sync/ack                the app: this device stored them (never a read)
    GET    /notifications/web-push/config         public: whether browsers can subscribe, and the key
    POST   /notifications/web-push/subscriptions  this browser turns notifications on (signed in)
    POST   /notifications/web-push/unsubscribe    this browser turns them off
    POST   /notifications/web-push/sync           "this browser holds this endpoint" - is it mine?
    POST   /notifications/web-push/turn-off       every browser of the account, off
    POST   /notifications/web-push/receipt        the service worker showed / the person tapped one
    GET    /notifications/links/conversation/{code}  where a reminder text's link goes, for this account

A browser subscription is bound to the signed-in session that made it (the
access token's `sid`): it is never a substitute for one. See
api/models/notification.py and NOTIFICATIONS.md.
"""
from __future__ import annotations

import logging
from datetime import datetime
from typing import Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field, StrictBool
from sqlalchemy import select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from api.core import notification_outbox as outbox
from api.core import notification_preferences as prefs
from api.core import web_push
from api.core.client_ip import client_ip
from api.core.rate_limit import (
    notification_link_limiter, notification_settings_limiter, web_push_receipt_limiter,
    web_push_subscribe_limiter,
)
from api.database import User, get_db
from api.models.notification import NotificationDelivery, WebPushSubscription
from api.security import get_current_user

logger = logging.getLogger(__name__)
router = APIRouter()

# Browsers per account. The oldest is revoked past this: a subscription a
# browser abandoned without saying so would otherwise be posted to forever.
MAX_BROWSERS = 10


def _error(status: int, code: str, message: str) -> HTTPException:
    return HTTPException(status_code=status, detail={"code": code, "message": message},
                         headers={"X-Error-Code": code})


def browser_label(user_agent: Optional[str]) -> Optional[str]:
    """"Chrome on Android" - what the settings page lists, so a person can
    tell their browsers apart. Nothing else of the user agent is kept."""
    ua = (user_agent or "")[:400]
    if not ua:
        return None
    if "SamsungBrowser" in ua:
        browser = "Samsung Internet"
    elif "Edg/" in ua or "EdgA/" in ua:
        browser = "Edge"
    elif "OPR/" in ua or "Opera" in ua:
        browser = "Opera"
    elif "Firefox/" in ua or "FxiOS" in ua:
        browser = "Firefox"
    elif "Chrome/" in ua or "CriOS" in ua:
        browser = "Chrome"
    elif "Safari/" in ua:
        browser = "Safari"
    else:
        browser = "Browser"
    if "iPhone" in ua:
        system = "iPhone"
    elif "iPad" in ua:
        system = "iPad"
    elif "Android" in ua:
        system = "Android"
    elif "Windows" in ua:
        system = "Windows"
    elif "Mac OS X" in ua or "Macintosh" in ua:
        system = "Mac"
    elif "Linux" in ua:
        system = "Linux"
    else:
        return browser
    return f"{browser} on {system}"


# ── Preferences ──────────────────────────────────────────────────────────────

class PreferencesIn(BaseModel):
    model_config = ConfigDict(extra="forbid")

    # Strict: a consent is a yes or a no, never a string that reads like one.
    order_sms: Optional[StrictBool] = None
    message_reminder_sms: Optional[StrictBool] = None
    browser_push: Optional[StrictBool] = None
    marketing_sms: Optional[StrictBool] = None
    marketing_email: Optional[StrictBool] = None
    announcement_email: Optional[StrictBool] = None
    # Where the person made the choice, for the consent record.
    source: Literal["settings", "checkout", "messages"] = "settings"


async def _preferences_view(db: AsyncSession, current_user: dict) -> dict:
    uid = current_user["id"]
    row = await prefs.load(db, uid)
    user = (await db.execute(select(User.phone, User.phone_verified).where(User.id == uid))).first()
    S = WebPushSubscription
    browsers = (await db.execute(
        select(S.id, S.label, S.session_id, S.created_at, S.last_success_at)
        .where(S.user_id == uid, S.revoked_at.is_(None)).order_by(S.created_at.desc())
    )).all()

    def iso(v):
        return v.isoformat() + "Z" if v else None
    return {
        "preferences": prefs.view(row),
        "phone": prefs.masked_phone(user.phone if user else None),
        "phone_verified": bool(user and user.phone_verified),
        # core/nudge_templates.py: no text goes between these hours; one that
        # comes due then waits for the morning.
        "quiet_hours": {"start": "21:00", "end": "07:00", "timezone": "Africa/Nairobi"},
        "browsers": [{"id": b.id, "label": b.label or "A browser", "created_at": iso(b.created_at),
                      "last_notified_at": iso(b.last_success_at),
                      "this_session": bool(current_user.get("sid")) and b.session_id == current_user.get("sid")}
                     for b in browsers],
        "web_push": {"available": web_push.available()},
    }


@router.get("/preferences")
async def get_preferences(current_user: dict = Depends(get_current_user),
                          db: AsyncSession = Depends(get_db)):
    return await _preferences_view(db, current_user)


@router.patch("/preferences")
async def update_preferences(body: PreferencesIn, current_user: dict = Depends(get_current_user),
                             db: AsyncSession = Depends(get_db)):
    """Record the caller's choices. Turning browser notifications off turns
    them off in every browser of the account at once."""
    uid = current_user["id"]
    await notification_settings_limiter.check_and_record(f"user:{uid}")
    changes = {k: v for k, v in body.model_dump(exclude={"source"}).items() if v is not None}
    await prefs.set_many(db, uid, changes, source=body.source)
    if changes.get(prefs.BROWSER_PUSH) is False:
        await outbox.revoke_subscriptions(db, "turned_off", user_id=uid)
        await db.commit()
    return await _preferences_view(db, current_user)


# ── Badges ───────────────────────────────────────────────────────────────────

@router.get("/summary")
async def summary(current_user: dict = Depends(get_current_user), db: AsyncSession = Depends(get_db)):
    """What the website's account tabs badge: unread order updates, store
    conversations with a reply the caller has not read, and - for a store's
    owner - new orders, orders waiting on the store, and customers waiting
    for a reply."""
    from api.core import conversation_reminders
    from api.domains.store_orders import notify, service as orders
    from api.models.store import Store

    uid = current_user["id"]
    out = {
        "order_updates_unread": await notify.unread_count(db, uid),
        "conversations_unread": await conversation_reminders.buyer_unread_conversations(db, uid),
        "seller": None,
    }
    store = (await db.execute(select(Store).where(Store.owner_id == uid, Store.deleted_at.is_(None))
                              .order_by(Store.created_at).limit(1))).scalar_one_or_none()
    if store is not None:
        counts = await orders.group_counts(db, store.id)
        threads = await conversation_reminders.store_threads(db, store, limit=200)
        out["seller"] = {
            "store": {"id": store.id, "name": store.name, "slug": store.slug},
            "orders_new": int(counts["by_status"].get("submitted", 0)),
            "orders_needs_action": int(counts.get("needs_action", 0)),
            "conversations_awaiting_reply": sum(1 for t in threads if t["awaiting_reply"]),
            "conversations_unread": sum(1 for t in threads if t["unread"]),
        }
    return out


@router.get("/deliveries")
async def my_deliveries(order_id: str = Query(..., max_length=64),
                        current_user: dict = Depends(get_current_user),
                        db: AsyncSession = Depends(get_db)):
    """The caller's own texts and browser notifications about one order, as
    each channel reported them - accepted is never shown as delivered."""
    D = NotificationDelivery
    rows = (await db.execute(
        select(D).where(D.recipient_id == current_user["id"], D.order_id == order_id)
        .order_by(D.created_at.desc()).limit(50)
    )).scalars().all()
    return {"items": [outbox.delivery_view(d) for d in rows]}


# ── The app's sync of order updates ──────────────────────────────────────────
# What this device has not stored yet, for the device to store, show if it
# must, and acknowledge (api/core/device_sync.py). The messages' own sync is
# GET /negotiate/sync; this is the same contract for notification events.
# Nothing here marks an update read - opening the order does - and nothing
# here sends a push, a text or a browser notification: an update that was
# announced already is not announced again from here.

NOTIFICATION_SYNC_PAGE_DEFAULT = 50
NOTIFICATION_SYNC_PAGE_MAX = 100
NOTIFICATION_SYNC_ACK_MAX_IDS = 500


class NotificationSyncAckIn(BaseModel):
    device_id: str = Field(min_length=8, max_length=64)
    event_ids: list[str] = Field(default_factory=list, max_length=NOTIFICATION_SYNC_ACK_MAX_IDS)
    # The page_cursor of a page the device stored in full; left out for a
    # page it could not, so the rest is handed out again.
    cursor: Optional[str] = Field(default=None, max_length=200)
    sync_id: Optional[str] = Field(default=None, max_length=64)
    # The acknowledgement of a pass's last page.
    final: bool = False


@router.get("/sync")
async def sync_notification_events(
    device_id: str = Query(..., min_length=8, max_length=64),
    after: Optional[str] = Query(default=None, max_length=200),
    limit: int = Query(default=NOTIFICATION_SYNC_PAGE_DEFAULT, ge=1, le=NOTIFICATION_SYNC_PAGE_MAX),
    trigger: Optional[str] = Query(default=None, max_length=48),
    attempt: int = Query(default=1, ge=1, le=100000),
    sync_id: Optional[str] = Query(default=None, max_length=64),
    page: int = Query(default=1, ge=1, le=100000),
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """The caller's order updates this device has not stored yet, oldest
    first, a page at a time - as a buyer and as a store's owner, never
    anyone else's.

    `device_id` is the install asking; the server keeps where it is, so a
    sync cut off half way, a phone that comes back days later and a second
    phone on the same account each get exactly what they are missing.
    `after` is the previous page's `next_cursor` within one pass;
    `page_cursor` is where this page ends, sent back with its
    acknowledgement once every update in it is stored. `cursor` is where
    the device stood when the pass began. Each update carries `push_state`,
    what became of its push, so the app knows whether one is still on its
    way before it shows anything itself.
    """
    from api.core import device_sync
    from api.core.rate_limit import notification_sync_limiter

    uid = current_user["id"]
    await notification_sync_limiter.check_and_record(f"user:{uid}")
    install = device_sync.clean_device_id(device_id)
    if install is None:
        raise _error(400, "INVALID_DEVICE_ID", "That is not a device id.")
    try:
        position = device_sync.parse_cursor(after)
    except ValueError:
        raise _error(400, "INVALID_CURSOR", "That is not a sync cursor.")
    sid = device_sync.log_label(sync_id)
    why = device_sync.log_label(trigger) or "unspecified"
    state = await device_sync.open_state(db, uid, install, touch=position is None)
    if state is None:
        # The release step has not created the table yet (api/models/
        # device_sync.py): the app tries again later, as for a server
        # without this route.
        raise _error(503, "SYNC_NOT_READY", "Updates can't be synced right now. Try again later.")
    if position is None:
        device_sync.log_event("NOTIFICATION_SYNC_STARTED", recipient_id=uid, device=state.device,
                              sync_id=sid, trigger=why, attempt=attempt)
    try:
        rows, has_more = await device_sync.events_page(
            db, user_id=uid, win=device_sync.window(state, "events"), after=position, limit=limit)
        events = [device_sync.event_out(n) for n in rows]
        # End the read: nothing is held while the answer goes out.
        await db.commit()
    except Exception as exc:  # noqa: BLE001 - one line says why, the app retries
        await db.rollback()
        device_sync.log_event("NOTIFICATION_SYNC_FAILED", recipient_id=uid, device=state.device,
                              sync_id=sid, trigger=why, attempt=attempt, page=page,
                              error=type(exc).__name__, source="server")
        raise _error(503, "SYNC_FAILED", "Updates can't be synced right now. Try again.")
    for e in events:
        device_sync.log_event("NOTIFICATION_EVENT_SYNCED_TO_CLIENT", event_id=e["id"],
                              order_id=e["order_id"], kind=e["kind"], recipient_id=uid,
                              device=state.device, sync_id=sid, page=page,
                              push_state=e["push_state"], read=e["read"])
    page_cursor = device_sync.make_cursor(rows[-1].created_at, rows[-1].id) if rows else None
    if not events and not has_more:
        device_sync.log_event("NOTIFICATION_SYNC_COMPLETED", recipient_id=uid, device=state.device,
                              sync_id=sid, trigger=why, pages=page, events=0)
    committed = state.cursors.get("events")
    return {
        "events": events,
        "has_more": has_more,
        "next_cursor": page_cursor if has_more else None,
        "page_cursor": page_cursor,
        "cursor": device_sync.make_cursor(*committed) if committed else None,
        "server_time": datetime.utcnow().isoformat() + "Z",
    }


@router.post("/sync/ack")
async def acknowledge_notification_events(
    body: NotificationSyncAckIn,
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """This device has stored these order updates: its place moves on. Not
    a read - the update stays unread until its order is opened - and nothing
    is sent. Ids that are not the caller's own are answered as unknown and
    change nothing."""
    from api.core import device_sync
    from api.core.rate_limit import notification_sync_limiter

    uid = current_user["id"]
    await notification_sync_limiter.check_and_record(f"user:{uid}")
    install = device_sync.clean_device_id(body.device_id)
    if install is None:
        raise _error(400, "INVALID_DEVICE_ID", "That is not a device id.")
    try:
        page_end = device_sync.parse_cursor(body.cursor)
    except ValueError:
        raise _error(400, "INVALID_CURSOR", "That is not a sync cursor.")
    state = await device_sync.open_state(db, uid, install, touch=False)
    if state is None:
        raise _error(503, "SYNC_NOT_READY", "Updates can't be synced right now. Try again later.")
    ids = [i.strip() for i in body.event_ids if isinstance(i, str) and 0 < len(i.strip()) <= 64]
    result = await device_sync.acknowledge_events(
        db, state=state, event_ids=ids, cursor=page_end,
        sync_id=device_sync.log_label(body.sync_id), final=body.final)
    if not result["recorded"]:
        # The updates are on the phone; only its place could not be written.
        # Saying so makes the app send the page again rather than move on.
        raise _error(503, "SYNC_FAILED", "Updates can't be synced right now. Try again.")
    return {"status": "ok", **{k: v for k, v in result.items() if k != "recorded"}}


# ── Browser notifications ────────────────────────────────────────────────────

class SubscriptionKeys(BaseModel):
    p256dh: str = Field(min_length=20, max_length=200)
    auth: str = Field(min_length=8, max_length=64)


class SubscriptionIn(BaseModel):
    endpoint: str = Field(min_length=10, max_length=2048)
    keys: SubscriptionKeys
    # The endpoint this browser had before its push service rotated it
    # (the service worker's pushsubscriptionchange): only the caller's own is
    # retired.
    previous_endpoint: Optional[str] = Field(default=None, max_length=2048)
    # Put back what this person turned on in this browser before (signed in
    # again, a rotated subscription) - not a new choice: none is recorded,
    # and it is refused when they have since turned browser notifications
    # off for the account.
    restore: bool = False


class EndpointIn(BaseModel):
    endpoint: str = Field(min_length=10, max_length=2048)


@router.get("/web-push/config")
async def web_push_config():
    """Whether browsers can subscribe here, and BROKA's public VAPID key to
    subscribe with. The key is public by design; nothing else is here."""
    key = web_push.public_key()
    return {"enabled": key is not None, "public_key": key}


async def _cancel_pending_to(db: AsyncSession, subscription_id: str, *, except_user: Optional[str],
                             reason: str) -> None:
    D = NotificationDelivery
    conditions = [D.destination == subscription_id, D.status == outbox.PENDING]
    if except_user:
        conditions.append(D.recipient_id != except_user)
    await db.execute(update(D).where(*conditions).values(
        status=outbox.CANCELLED, failure_category=reason, finished_at=datetime.utcnow(),
        updated_at=datetime.utcnow()).execution_options(synchronize_session=False))


@router.post("/web-push/subscriptions", status_code=201)
async def subscribe(body: SubscriptionIn, request: Request,
                    current_user: dict = Depends(get_current_user),
                    db: AsyncSession = Depends(get_db)):
    """This browser turns notifications on for the signed-in account.

    Bound to the session the request is signed in with: when that session
    ends - signed out, revoked, or another account signs in on the browser -
    nothing more is sent here. A browser another account had registered moves
    to this one, and what was still waiting to go to it for the other account
    is cancelled."""
    uid = current_user["id"]
    sid = current_user.get("sid")
    await web_push_subscribe_limiter.check_and_record(f"user:{uid}")
    if not web_push.available():
        raise _error(409, "WEB_PUSH_OFF", "Browser notifications aren't available just now.")
    if not sid:
        raise _error(409, "SESSION_REQUIRED", "Sign in again to turn on notifications in this browser.")
    if web_push.endpoint_problem(body.endpoint):
        raise _error(400, "WEB_PUSH_ENDPOINT", "This browser's notification service isn't supported.")
    try:
        web_push.check_subscription_keys(body.keys.p256dh, body.keys.auth)
    except web_push.WebPushError:
        raise _error(400, "WEB_PUSH_KEYS", "This browser's notification keys couldn't be read.")
    if not await outbox.session_alive(db, sid):
        raise _error(401, "SESSION_ENDED", "Sign in again to turn on notifications in this browser.")
    if body.restore:
        chosen = await prefs.load(db, uid)
        if chosen is not None and chosen.browser_push is False:
            raise _error(409, "WEB_PUSH_TURNED_OFF",
                         "Browser notifications are turned off for this account.")
    label = browser_label(request.headers.get("user-agent"))
    S = WebPushSubscription
    h = web_push.endpoint_hash(body.endpoint)
    for attempt in range(2):
        now = datetime.utcnow()
        row = (await db.execute(select(S).where(S.endpoint_hash == h)
                                .execution_options(populate_existing=True))).scalar_one_or_none()
        created = row is None
        previous_user = None
        if row is None:
            row = S(user_id=uid, session_id=sid, endpoint_hash=h, endpoint=body.endpoint,
                    p256dh=body.keys.p256dh, auth=body.keys.auth, label=label,
                    created_at=now, updated_at=now)
            db.add(row)
        else:
            previous_user = row.user_id if row.user_id != uid else None
            row.user_id, row.session_id = uid, sid
            row.endpoint = body.endpoint
            row.p256dh, row.auth = body.keys.p256dh, body.keys.auth
            row.label = label or row.label
            row.revoked_at = row.revoke_reason = None
            row.failure_count = 0
            row.updated_at = now
        try:
            await db.flush()
        except IntegrityError:
            # The same browser registering twice at once: the other request
            # made the row - update that one instead.
            await db.rollback()
            if attempt:
                raise
            continue
        break
    if previous_user:
        await _cancel_pending_to(db, row.id, except_user=uid, reason="subscription_reassigned")
    if body.previous_endpoint and body.previous_endpoint != body.endpoint:
        await db.execute(update(S).where(
            S.endpoint_hash == web_push.endpoint_hash(body.previous_endpoint), S.user_id == uid,
            S.revoked_at.is_(None)).values(revoked_at=now, revoke_reason="replaced", updated_at=now)
            .execution_options(synchronize_session=False))
    keep = (await db.execute(select(S.id).where(S.user_id == uid, S.revoked_at.is_(None))
                             .order_by(S.updated_at.desc()).offset(MAX_BROWSERS))).scalars().all()
    if keep:
        await outbox.revoke_subscriptions(db, "replaced", now=now, ids=list(keep))
    subscription_id = row.id
    await db.commit()
    if not body.restore:
        # Pressing "Enable" is the person's choice; it is recorded as one.
        await prefs.set_many(db, uid, {prefs.BROWSER_PUSH: True}, source="browser")
    outbox.log_event("WEB_PUSH_SUBSCRIBED", user_id=uid, subscription_id=subscription_id,
                     provider=web_push.provider_of(body.endpoint), created=created,
                     transferred=bool(previous_user))
    return {"id": subscription_id, "label": label, "created": created}


@router.post("/web-push/unsubscribe")
async def unsubscribe(body: EndpointIn, current_user: dict = Depends(get_current_user),
                      db: AsyncSession = Depends(get_db)):
    """This browser turns notifications off. Only the caller's own."""
    uid = current_user["id"]
    await web_push_subscribe_limiter.check_and_record(f"user:{uid}")
    S = WebPushSubscription
    ids = (await db.execute(select(S.id).where(
        S.endpoint_hash == web_push.endpoint_hash(body.endpoint), S.user_id == uid,
        S.revoked_at.is_(None)))).scalars().all()
    removed = await outbox.revoke_subscriptions(db, "turned_off", ids=list(ids)) if ids else 0
    await db.commit()
    return {"removed": removed}


@router.post("/web-push/sync")
async def sync(body: EndpointIn, current_user: dict = Depends(get_current_user),
               db: AsyncSession = Depends(get_db)):
    """The page (or the service worker) says: this browser holds `endpoint`,
    and the caller is who is signed in here now.

    The caller's own: it follows the caller's current session (`bound`).
    Another account's: that account has left this browser - its
    subscription is revoked now (`cleared`), so nothing of theirs reaches
    whoever uses it next. Knowing an endpoint is proof of holding the
    browser: only the browser and the push service ever see it."""
    uid = current_user["id"]
    sid = current_user.get("sid")
    S = WebPushSubscription
    row = (await db.execute(select(S).where(S.endpoint_hash == web_push.endpoint_hash(body.endpoint))
                            .execution_options(populate_existing=True))).scalar_one_or_none()
    if row is None or row.revoked_at is not None:
        return {"bound": False, "cleared": False}
    if row.user_id == uid:
        if sid and row.session_id != sid and await outbox.session_alive(db, sid):
            row.session_id = sid
            row.updated_at = datetime.utcnow()
            await db.commit()
        return {"bound": True, "cleared": False}
    await outbox.revoke_subscriptions(db, "other_account", ids=[row.id])
    await _cancel_pending_to(db, row.id, except_user=None, reason="other_account")
    await db.commit()
    return {"bound": False, "cleared": True}


@router.post("/web-push/turn-off")
async def turn_off_everywhere(current_user: dict = Depends(get_current_user),
                              db: AsyncSession = Depends(get_db)):
    uid = current_user["id"]
    await notification_settings_limiter.check_and_record(f"user:{uid}")
    await prefs.set_many(db, uid, {prefs.BROWSER_PUSH: False}, source="settings")
    removed = await outbox.revoke_subscriptions(db, "turned_off", user_id=uid)
    await db.commit()
    return {"removed": removed}


class ReceiptIn(BaseModel):
    d: str = Field(min_length=1, max_length=64)
    t: str = Field(min_length=1, max_length=64)
    e: Literal["shown", "shown_generic", "clicked"]


@router.post("/web-push/receipt", status_code=202)
async def receipt(body: ReceiptIn, request: Request):
    """From the service worker: it showed this notification, or the person
    tapped it. No session (the site is usually closed): the token in the
    notification's own encrypted payload is the proof."""
    await web_push_receipt_limiter.check_and_record(f"ip:{client_ip(request)}")
    return {"recorded": await outbox.record_push_receipt(body.d, body.t, body.e)}


# ── Links in texts ───────────────────────────────────────────────────────────

@router.get("/links/conversation/{code}")
async def conversation_link(code: str, current_user: dict = Depends(get_current_user),
                            db: AsyncSession = Depends(get_db)):
    """Where a reminder text's link goes for the signed-in account: its own
    side of that conversation. 404 for anyone else."""
    from api.core import conversation_reminders

    await notification_link_limiter.check_and_record(f"user:{current_user['id']}")
    out = await conversation_reminders.resolve_link(db, code[:32], current_user["id"])
    if out is None:
        raise _error(404, "LINK_NOT_FOUND", "That link isn't for this account.")
    return out
