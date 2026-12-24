"""Store conversations nobody has answered: a durable five-minute timer for
each side, one text when it runs out, and a browser notification for every
new message.

WHICH CONVERSATIONS
===================
A store's conversations: its store-wide thread with a buyer
(NegotiationMessage.store_id), and the thread about any of its products
(the listing's store_id). Both directions - a buyer waiting on the store,
and a store's reply waiting on a buyer who has no app. Chats about listings
outside a store keep the availability nudge they always had
(api/core/interest_arming.py).

Only direct messages count, as the conversation shows them: a buyer's or
the store's own words, not Zeno's notes, not a private message to Zeno, not
a call card - and nothing of what a message says ever leaves in a text or a
browser notification.

THE TIMER IS A ROW
==================
The session hook below sees every NegotiationMessage the moment it is
flushed, whichever of the code paths wrote it (negotiate.direct_message,
the web enquiry, a reply from a notification, a photo). In the message's
own transaction it:

  1. closes the cycle that was waiting on the sender - they have answered -
     and cancels the text and browser notifications still waiting to tell
     them about it;
  2. opens a cycle waiting on the other side, due MESSAGE_REMINDER_DELAY_
     SECONDS after this message - unless one is open already: the timer runs
     from the first unanswered message, and a second, third or tenth message
     in the same cycle neither restarts it nor earns a second text
     (ConversationReminder.open_key, unique while open);
  3. plans a browser notification to each of the other side's browsers
     (api/core/notification_outbox.py), sent after a short debounce so a
     burst of messages is one notification.

When the timer runs out (process_due, every 30 seconds from core/workers.py)
the conversation itself is read again: a reply since the cycle began - in
the chat or to Zeno - closes it; so does the other side having read the
messages (their read receipt), or every unanswered message having been
unsent. Otherwise one text is planned, and the outbox checks the same
things once more just before it goes. A cycle that got its text stays open
until the other side writes back, so it is never texted twice; one nobody
answers ends after MESSAGE_REMINDER_CYCLE_HOURS.
"""
from __future__ import annotations

import hashlib
import logging
import secrets
import uuid
from collections import namedtuple
from datetime import datetime, timedelta
from typing import Optional

from sqlalchemy import and_, event, func, or_, select, update
from sqlalchemy.orm import Session

from api.core.config import settings
from api.database import AsyncSessionLocal, Listing, NegotiationMessage, ThreadReadState, User
from api.models.notification import ConversationReminder, NotificationDelivery, WebPushSubscription

logger = logging.getLogger(__name__)

BUYER = "buyer"
SELLER = "seller"
_ROLES = (BUYER, SELLER)

WAITING = "waiting"
PROCESSING = "processing"
ANSWERED = "answered"
READ = "read"
FIRED = "fired"
COVERED = "covered"
SKIPPED = "skipped"

# Seconds a new message's browser notification waits for the next message
# of a quick burst (the older one is then superseded by it).
DEBOUNCE_SECONDS = 2.0
CLAIM_SECONDS = 120
BATCH = 100

_PLANNED = "broka_conversation_deliveries"
_CODE_ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"


def _now() -> datetime:
    # The outbox's clock, so one stand-in moves both (the tests' "five
    # minutes later").
    from api.core import notification_outbox
    return notification_outbox._now()


def conversation_key(listing_id: Optional[str], store_id: Optional[str], buyer_id: str) -> str:
    """One name for a conversation: listing:<id>:<buyer> or store:<id>:<buyer>
    (the same shape as message_delivery.conversation_id)."""
    if store_id and not listing_id:
        return f"store:{store_id}:{buyer_id}"
    return f"listing:{listing_id}:{buyer_id}"


def collapse_key(conversation: str) -> str:
    return "conv:" + hashlib.sha256(conversation.encode()).hexdigest()[:24]


def _tag(conversation: str) -> str:
    return "conv-" + hashlib.sha256(conversation.encode()).hexdigest()[:16]


def _new_code() -> str:
    return "".join(secrets.choice(_CODE_ALPHABET) for _ in range(10))


def _other(role: str) -> str:
    return SELLER if role == BUYER else BUYER


# An order_request card is notified by the order pipeline (push + status-guarded
# SMS that a button tap on the order cancels), never as an unanswered chat line.
_NON_REMINDER_TYPES = ("call", "order_request")


def is_direct(m) -> bool:
    return (m.role in _ROLES and not m.via_ai and (m.msg_type or "text") not in _NON_REMINDER_TYPES
            and bool(m.buyer_id) and getattr(m, "deleted_at", None) is None)


def _direct_clause():
    M = NegotiationMessage
    return and_(M.role.in_(_ROLES), or_(M.via_ai.is_(False), M.via_ai.is_(None)),
                or_(M.msg_type.is_(None), M.msg_type.notin_(_NON_REMINDER_TYPES)), M.deleted_at.is_(None),
                M.buyer_id.isnot(None))


def _thread_clause(listing_id: Optional[str], store_id: Optional[str]):
    M = NegotiationMessage
    if store_id and not listing_id:
        return and_(M.store_id == store_id, M.listing_id.is_(None))
    return M.listing_id == listing_id


# ── The session hook ─────────────────────────────────────────────────────────

@event.listens_for(Session, "after_flush")
def _collect(session, flush_context) -> None:
    messages = [o for o in session.new if isinstance(o, NegotiationMessage) and is_direct(o)]
    if not messages:
        return
    from api.core import web_push

    arm = settings.message_reminder_sms_enabled
    push = web_push.available()
    if not arm and not push:
        return
    try:
        conn = session.connection()
        if conn.dialect.name == "postgresql":
            # A failed statement aborts a PostgreSQL transaction - the
            # message's own with it. In a savepoint, tracking failing never
            # costs the message.
            with conn.begin_nested():
                planned = _apply(conn, messages, arm=arm, push=push)
        else:
            planned = _apply(conn, messages, arm=arm, push=push)
    except Exception as exc:
        logger.error("CONVERSATION_TRACKING_FAILED messages=%d error=%s", len(messages), type(exc).__name__)
        return
    if planned:
        session.info.setdefault(_PLANNED, []).extend(planned)


@event.listens_for(Session, "after_commit")
def _dispatch(session) -> None:
    planned = session.info.pop(_PLANNED, None)
    if planned:
        from api.core import notification_outbox
        notification_outbox.dispatch_later(planned, DEBOUNCE_SECONDS + 0.2)


@event.listens_for(Session, "after_rollback")
def _discard(session) -> None:
    session.info.pop(_PLANNED, None)


def _apply(conn, messages: list, *, arm: bool, push: bool) -> list[str]:
    """The hook's statements, on the flush's own connection."""
    from api.core import notification_outbox as outbox
    from api.models.store import Store

    R = ConversationReminder
    D = NotificationDelivery
    now = _now()
    listing_ids = {m.listing_id for m in messages if m.listing_id}
    store_ids = {m.store_id for m in messages if m.store_id and not m.listing_id}
    by_listing = {}
    if listing_ids:
        by_listing = {lid: (store_id, seller_id) for lid, store_id, seller_id in conn.execute(
            select(Listing.id, Listing.store_id, Listing.seller_id).where(Listing.id.in_(listing_ids)))}
    owners = {}
    if store_ids:
        owners = dict(conn.execute(select(Store.id, Store.owner_id).where(
            Store.id.in_(store_ids), Store.deleted_at.is_(None))).all())
    dialect = conn.dialect.name
    subscriptions: dict = {}
    planned: list[str] = []
    for m in sorted(messages, key=lambda x: x.created_at or now):
        if m.listing_id:
            context = by_listing.get(m.listing_id)
            if not context or not context[0]:
                continue  # not one of a store's products
            seller_id = context[1]
            store_id = None
        else:
            seller_id = owners.get(m.store_id)
            store_id = m.store_id
            if not seller_id:
                continue
        if not seller_id or m.buyer_id == seller_id:
            continue  # a seller writing on their own listing has no one to remind
        conversation = conversation_key(m.listing_id, store_id, m.buyer_id)
        recipient_role = _other(m.role)
        recipient_id = seller_id if recipient_role == SELLER else m.buyer_id
        sent_at = m.created_at or now

        # 1. The sender has answered: their cycle closes, and what was still
        #    waiting to remind them of it is cancelled.
        mine = f"{conversation}:{m.role}"
        conn.execute(update(R).where(R.open_key == mine, R.status.in_((WAITING, PROCESSING)))
                     .values(status=ANSWERED, outcome="replied", updated_at=now))
        conn.execute(update(R).where(R.open_key == mine)
                     .values(open_key=None, closed_at=func.coalesce(R.closed_at, now), updated_at=now))
        conn.execute(update(D).where(D.conversation_key == conversation, D.recipient_id == m.sender_id,
                                     D.status == outbox.PENDING)
                     .values(status=outbox.CANCELLED, failure_category="answered",
                             finished_at=now, updated_at=now))

        # 2. The other side owes a reply now - one cycle, however many
        #    messages: the timer runs from the first of them.
        if arm:
            theirs = f"{conversation}:{recipient_role}"
            # A cycle that already had its say and went unanswered for long
            # enough is over: this message starts a new one.
            conn.execute(update(R).where(
                R.open_key == theirs, R.status.notin_((WAITING, PROCESSING)),
                R.first_message_at < now - timedelta(hours=settings.message_reminder_cycle_hours),
            ).values(open_key=None, closed_at=func.coalesce(R.closed_at, now), updated_at=now))
            moved = conn.execute(update(R).where(R.open_key == theirs).values(
                last_message_id=m.id, last_message_at=sent_at, updated_at=now)).rowcount
            if not moved:
                conn.execute(outbox.insert_ignoring_duplicates(dialect, [{
                    "id": str(uuid.uuid4()), "conversation_key": conversation,
                    "listing_id": m.listing_id, "store_id": store_id, "buyer_id": m.buyer_id,
                    "recipient_role": recipient_role, "recipient_id": recipient_id,
                    "open_key": theirs, "first_message_id": m.id, "first_message_at": sent_at,
                    "last_message_id": m.id, "last_message_at": sent_at,
                    "due_at": sent_at + timedelta(seconds=settings.message_reminder_delay_seconds),
                    "status": WAITING, "code": _new_code(), "created_at": now, "updated_at": now,
                }], table=R.__table__))

        # 3. A browser notification for each browser the other side turned
        #    them on in.
        if push:
            if recipient_id not in subscriptions:
                subscriptions[recipient_id] = conn.execute(
                    select(WebPushSubscription.id, WebPushSubscription.label).where(
                        WebPushSubscription.user_id == recipient_id,
                        WebPushSubscription.revoked_at.is_(None))).all()
            rows = [outbox.delivery_row(
                key=f"chat:{m.id}:{sub_id}", recipient_id=recipient_id,
                source_kind=outbox.SOURCE_MESSAGE, source_id=m.id, channel=outbox.WEB_PUSH,
                destination=sub_id, destination_hint=label, conversation_key=conversation,
                collapse_key=collapse_key(conversation),
                due=now + timedelta(seconds=DEBOUNCE_SECONDS), now=now,
            ) for sub_id, label in subscriptions[recipient_id]]
            if rows:
                conn.execute(outbox.insert_ignoring_duplicates(dialect, rows))
                planned.extend(r["id"] for r in rows)
    return planned


# ── Reading a conversation's state ───────────────────────────────────────────

Context = namedtuple("Context", "store_id store_slug store_name listing_id listing_name "
                                "listing_sms_alerts seller_id")


async def thread_context(db, *, listing_id: Optional[str], store_id: Optional[str]) -> Optional[Context]:
    """The store a conversation is with (and its product), or None when the
    store or the product is gone."""
    from api.models.store import Store

    listing = None
    if listing_id:
        listing = (await db.execute(
            select(Listing.id, Listing.name, Listing.store_id, Listing.seller_id, Listing.sms_alerts)
            .where(Listing.id == listing_id))).first()
        if listing is None or not listing.store_id:
            return None
        store_id = listing.store_id
    store = (await db.execute(
        select(Store.id, Store.slug, Store.name, Store.owner_id)
        .where(Store.id == store_id, Store.deleted_at.is_(None)))).first()
    if store is None:
        return None
    return Context(store.id, store.slug, store.name or "The store",
                   listing.id if listing else None, (listing.name if listing else None),
                   (listing.sms_alerts if listing else None),
                   listing.seller_id if listing else store.owner_id)


async def unanswered_state(db, r: ConversationReminder) -> Optional[str]:
    """None while the cycle is still unanswered and unseen; otherwise why
    not: "replied", "read" or "messages_deleted". Read from the conversation
    itself, never from what the timer remembers."""
    M = NegotiationMessage
    in_thread = _thread_clause(r.listing_id, r.store_id)
    # Anything the owing side wrote since the cycle began - to the other
    # person, or to Zeno, who relays it.
    if (await db.execute(
        # visibility-ok: an existence check by role and time, no content
        select(M.id).where(in_thread, M.buyer_id == r.buyer_id, M.role == r.recipient_role,
                           M.created_at >= r.first_message_at).limit(1)
    )).first() is not None:
        return "replied"
    # visibility-ok: the newest time of the other side's undeleted direct messages, no content
    newest = (await db.execute(
        select(func.max(M.created_at)).where(
            in_thread, M.buyer_id == r.buyer_id, M.role == _other(r.recipient_role),
            _direct_clause(), M.created_at >= r.first_message_at)
    )).scalar()
    if newest is None:
        return "messages_deleted"
    T = ThreadReadState
    watermark = (await db.execute(
        select(T.last_read_at).where(
            (T.store_id == r.store_id) if (r.store_id and not r.listing_id) else (T.listing_id == r.listing_id),
            T.buyer_id == r.buyer_id, T.role == r.recipient_role)
    )).scalar()
    if watermark is not None and watermark >= newest:
        return "read"
    return None


async def _nudge_covers(db, r: ConversationReminder) -> bool:
    """The buyer's first message about a product armed the availability
    text to the store (interest_arming.arm_availability_nudge, in that
    message's transaction). That text is the opening cycle's one text -
    until the store has written in the conversation: then the nudge is spent
    (workers._seller_has_responded cancels it), and a later cycle is this
    module's to remind about. Once per buyer and product, so one from an
    earlier cycle window covers nothing now."""
    from api.database import Interest

    interest = (await db.execute(
        select(Interest.created_at, Interest.nudge_cancelled_at).where(
            Interest.listing_id == r.listing_id, Interest.buyer_id == r.buyer_id)
        .order_by(Interest.created_at).limit(1)
    )).first()
    if interest is None or interest.nudge_cancelled_at is not None or interest.created_at is None:
        return False
    if interest.created_at < r.first_message_at - timedelta(hours=settings.message_reminder_cycle_hours):
        return False
    M = NegotiationMessage
    store_wrote = (await db.execute(
        # visibility-ok: an existence check by role and time, no content
        select(M.id).where(M.listing_id == r.listing_id, M.buyer_id == r.buyer_id, M.role == SELLER,
                           M.created_at >= interest.created_at, M.created_at < r.first_message_at)
        .limit(1)
    )).first() is not None
    return not store_wrote


# ── The timer (core/workers.py) ──────────────────────────────────────────────

async def process_due(now: Optional[datetime] = None, limit: int = BATCH) -> dict:
    """One pass: every cycle whose five minutes are up is read against the
    conversation and either closed or given its one text. Safe on every
    replica at once - each cycle is claimed."""
    from api.core import notification_outbox

    R = ConversationReminder
    now = now or _now()
    async with AsyncSessionLocal() as db:
        await db.execute(update(R).where(R.status == PROCESSING,
                                         R.claimed_at < now - timedelta(seconds=CLAIM_SECONDS))
                         .values(status=WAITING, claimed_at=None, updated_at=now)
                         .execution_options(synchronize_session=False))
        due = (await db.execute(
            select(R.id).where(R.status == WAITING, R.due_at <= now).order_by(R.due_at).limit(limit)
        )).scalars().all()
        await db.commit()
    report: dict = {"due": len(due)}
    texts: list[str] = []
    for reminder_id in due:
        try:
            outcome, delivery_id = await _fire(reminder_id)
        except Exception as exc:  # noqa: BLE001 - one conversation must not stop the rest
            logger.error("[reminders] could not process %s: %s", reminder_id, type(exc).__name__)
            continue
        if outcome:
            report[outcome] = report.get(outcome, 0) + 1
        if delivery_id:
            texts.append(delivery_id)
    await notification_outbox.dispatch(texts)
    return report


async def _fire(reminder_id: str) -> tuple[Optional[str], Optional[str]]:
    from api.core import notification_outbox as outbox

    R = ConversationReminder
    now = _now()
    async with AsyncSessionLocal() as db:
        claimed = await db.execute(
            update(R).where(R.id == reminder_id, R.status == WAITING, R.due_at <= now)
            .values(status=PROCESSING, claimed_at=now, updated_at=now)
            .execution_options(synchronize_session=False))
        await db.commit()
        if claimed.rowcount != 1:
            return None, None
        r = (await db.execute(select(R).where(R.id == reminder_id)
                              .execution_options(populate_existing=True))).scalar_one()
        status, outcome, close, delivery_id = None, None, True, None
        state = await unanswered_state(db, r)
        if state == "replied":
            status, outcome = ANSWERED, "replied"
        elif state == "read":
            # Seen and not answered is not "unanswered": nobody is texted
            # about what they have read. The next message starts a new cycle.
            status, outcome = READ, "read"
        elif state == "messages_deleted":
            status, outcome = SKIPPED, "messages_deleted"
        elif not settings.message_reminder_sms_enabled:
            status, outcome = SKIPPED, "disabled"
        else:
            ctx = await thread_context(db, listing_id=r.listing_id, store_id=r.store_id)
            if ctx is None:
                status, outcome = SKIPPED, "conversation_gone"
            elif r.recipient_role == SELLER and r.listing_id and ctx.listing_sms_alerts is False:
                # The store asked for no texts about this product (Listing.sms_alerts).
                status, outcome, close = SKIPPED, "listing_sms_off", False
            elif r.recipient_role == SELLER and r.listing_id and await _nudge_covers(db, r):
                status, outcome, close = COVERED, "availability_nudge", False
            else:
                row = outbox.delivery_row(
                    key=f"reminder:{r.id}:sms", recipient_id=r.recipient_id,
                    source_kind=outbox.SOURCE_REMINDER, source_id=r.id, channel=outbox.SMS,
                    destination=outbox.ACCOUNT_PHONE, conversation_key=r.conversation_key, now=now)
                await db.execute(outbox.insert_ignoring_duplicates(outbox.dialect_of(db), [row]))
                # Open until answered: one text per unanswered cycle.
                status, outcome, close, delivery_id = FIRED, "text_planned", False, row["id"]
        values = {"status": status, "outcome": outcome, "updated_at": now, "delivery_id": delivery_id}
        if close:
            values.update(open_key=None, closed_at=now)
        done = await db.execute(
            update(R).where(R.id == reminder_id, R.status == PROCESSING, R.claimed_at == now)
            .values(**values).execution_options(synchronize_session=False))
        if done.rowcount != 1:
            # A reply landed meanwhile and closed the cycle (the hook above):
            # it wins, and no text is planned.
            await db.rollback()
            return ANSWERED, None
        await db.commit()
    outbox.log_event("CONVERSATION_REMINDER", reminder_id=reminder_id, status=status, outcome=outcome,
                     conversation_id=r.conversation_key, recipient_id=r.recipient_id,
                     recipient_role=r.recipient_role, delivery_id=delivery_id)
    return status, delivery_id


# ── What the outbox sends (notification_outbox._prepare) ─────────────────────

async def reminder_content(db, row, user, now: datetime):
    """The reminder text's facts, or the Outcome that it is no longer due -
    checked against the conversation again, just before it goes."""
    from api.core import notification_outbox as outbox

    r = (await db.execute(select(ConversationReminder).where(
        ConversationReminder.id == row.source_id))).scalar_one_or_none()
    if r is None:
        return outbox.Outcome(outbox.CANCELLED, "source_gone")
    state = await unanswered_state(db, r)
    if state:
        return outbox.Outcome(outbox.CANCELLED, "answered" if state == "replied" else state)
    ctx = await thread_context(db, listing_id=r.listing_id, store_id=r.store_id)
    if ctx is None:
        return outbox.Outcome(outbox.CANCELLED, "conversation_gone")
    return {"role": r.recipient_role, "store_name": ctx.store_name, "product": ctx.listing_name,
            "link": f"{settings.store_link_base}/account/chat/{r.code}"}


def sms_text(content: dict, first_name: Optional[str]) -> str:
    """What the reminder says: who is waiting, on which store and product,
    and where to answer. Never the message."""
    from api.domains.store_orders.messages import SMS_PART, _shorten

    store = content["store_name"] or "the store"
    product = content.get("product")
    link = content["link"]
    first = (first_name or "").strip()

    def build(greet: str, store_name: str, product_name: Optional[str]) -> str:
        about = f' about "{product_name}"' if product_name else ""
        if content["role"] == SELLER:
            return (f"{greet}Zeno from BROKA: a customer is waiting for your reply at "
                    f"{store_name}{about}. Reply: {link}")
        return f"{greet}Zeno from BROKA: {store_name} replied to you{about}. Read it: {link}"

    tries = []
    for greet in ((f"Hi {first}, " if first else ""), ""):
        tries.append((greet, store, product))
        if product:
            tries.append((greet, store, _shorten(product, 24)))
    tries.append(("", store, None))
    tries.append(("", _shorten(store, 20), None))
    for t in tries:
        text = build(*t)
        if len(text) <= SMS_PART:
            return text
    return build(*tries[-1])


async def message_push_content(db, row, now: datetime):
    """The browser notification for a new message, or the Outcome that it
    is not worth sending any more: unsent, answered, read, or superseded by
    a newer one."""
    from api.core import notification_outbox as outbox

    M = NegotiationMessage
    # visibility-ok: one direct message's ids and time; nothing of what it says leaves
    m = (await db.execute(select(M.id, M.listing_id, M.store_id, M.buyer_id, M.role, M.created_at,
                                 M.deleted_at).where(M.id == row.source_id))).first()
    if m is None:
        return outbox.Outcome(outbox.CANCELLED, "source_gone")
    if m.deleted_at is not None:
        return outbox.Outcome(outbox.CANCELLED, "message_deleted")
    store_thread = bool(m.store_id and not m.listing_id)
    recipient_role = _other(m.role)
    in_thread = _thread_clause(m.listing_id, m.store_id if store_thread else None)
    if (await db.execute(
        # visibility-ok: an existence check by role and time, no content
        select(M.id).where(in_thread, M.buyer_id == m.buyer_id, M.role == recipient_role,
                           M.created_at > m.created_at).limit(1)
    )).first() is not None:
        return outbox.Outcome(outbox.CANCELLED, "answered")
    T = ThreadReadState
    watermark = (await db.execute(select(T.last_read_at).where(
        (T.store_id == m.store_id) if store_thread else (T.listing_id == m.listing_id),
        T.buyer_id == m.buyer_id, T.role == recipient_role))).scalar()
    if watermark is not None and watermark >= m.created_at:
        return outbox.Outcome(outbox.CANCELLED, "read")
    if await outbox._superseded(db, row):
        return outbox.Outcome(outbox.CANCELLED, "superseded")
    ctx = await thread_context(db, listing_id=m.listing_id, store_id=m.store_id if store_thread else None)
    if ctx is None:
        return outbox.Outcome(outbox.CANCELLED, "conversation_gone")
    conversation = conversation_key(m.listing_id, ctx.store_id if store_thread else None, m.buyer_id)
    product = ctx.listing_name
    if recipient_role == BUYER:
        title = ctx.store_name
        body = (f"New message about {product}. Open the conversation to read it." if product
                else "New message. Open the conversation to read it.")
        url = f"/store/{ctx.store_slug}/messages" + (f"?product={m.listing_id}" if m.listing_id else "")
    else:
        title = f"New message for {ctx.store_name}"
        body = (f"A customer asked about {product}. Open it to reply." if product
                else "A customer is waiting for your reply.")
        url = (f"/store/seller/messages?store={ctx.store_id}&buyer={m.buyer_id}"
               + (f"&product={m.listing_id}" if m.listing_id else ""))
    return {"title": title, "body": body, "url": url, "tag": _tag(conversation),
            "ttl": outbox.PUSH_TTL_SECONDS[outbox.SOURCE_MESSAGE], "renotify": True}


# ── The text's link ──────────────────────────────────────────────────────────

async def resolve_link(db, code: str, user_id: str) -> Optional[dict]:
    """Where /store/account/chat/<code> goes for the signed-in `user_id`:
    their side of that conversation. None (404) for anyone who is not one of
    its two people - the code opens nothing by itself."""
    code = (code or "").strip().upper()
    if not code or len(code) > 16 or any(ch not in _CODE_ALPHABET for ch in code):
        return None
    r = (await db.execute(select(ConversationReminder).where(
        ConversationReminder.code == code))).scalar_one_or_none()
    if r is None:
        return None
    ctx = await thread_context(db, listing_id=r.listing_id, store_id=r.store_id)
    if ctx is None:
        return None
    if user_id == r.buyer_id:
        role = BUYER
        path = f"/store/{ctx.store_slug}/messages" + (f"?product={r.listing_id}" if r.listing_id else "")
    elif user_id == ctx.seller_id:
        role = SELLER
        path = (f"/store/seller/messages?store={ctx.store_id}&buyer={r.buyer_id}"
                + (f"&product={r.listing_id}" if r.listing_id else ""))
    else:
        return None
    return {"role": role, "store": {"id": ctx.store_id, "slug": ctx.store_slug, "name": ctx.store_name},
            "listing_id": r.listing_id, "path": path}


# ── Store conversations at a glance (the web's seller workspace, badges) ─────

def _preview(m) -> str:
    kind = m.msg_type or "text"
    if kind == "image":
        return "Photo"
    if kind in ("voice", "audio"):
        return "Voice message"
    if kind == "file":
        return "Document"
    if kind == "video":
        return "Video"
    text = " ".join((m.content or "").split())
    return text if len(text) <= 140 else text[:137] + "..."


async def store_threads(db, store, *, limit: int = 100) -> list[dict]:
    """The store's conversations with buyers, for its owner: who, about
    what, the newest direct message (words only - no Zeno, no media
    address), unread count, and whether the buyer is waiting for a reply.
    Waiting ones first."""
    M = NegotiationMessage
    T = ThreadReadState
    direct = _direct_clause()
    in_store = or_(and_(M.store_id == store.id, M.listing_id.is_(None)),
                   M.listing_id.in_(select(Listing.id).where(Listing.store_id == store.id)))
    # visibility-ok: grouped thread keys and times only
    latest = (select(M.listing_id.label("lid"), M.store_id.label("sid"), M.buyer_id.label("bid"),
                     func.max(M.created_at).label("at"))
              .where(in_store, direct, M.buyer_id != store.owner_id)
              .group_by(M.listing_id, M.store_id, M.buyer_id)
              .order_by(func.max(M.created_at).desc()).limit(limit)).subquery()
    rows = (await db.execute(
        # visibility-ok: the newest DIRECT message per thread - the conversation's own words
        select(M).join(latest, and_(
            M.buyer_id == latest.c.bid, M.created_at == latest.c.at,
            M.listing_id.is_not_distinct_from(latest.c.lid),
            M.store_id.is_not_distinct_from(latest.c.sid))).where(direct)
    )).scalars().all()
    unread = {}
    for lid, sid, bid, n in (await db.execute(
        # visibility-ok: counts of the buyers' direct messages after the store's read watermark
        select(M.listing_id, M.store_id, M.buyer_id, func.count(M.id))
        .outerjoin(T, and_(T.buyer_id == M.buyer_id, T.role == SELLER,
                           or_(and_(M.listing_id.isnot(None), T.listing_id == M.listing_id),
                               and_(M.listing_id.is_(None), T.store_id == M.store_id))))
        .where(in_store, direct, M.role == BUYER, M.buyer_id != store.owner_id,
               or_(T.last_read_at.is_(None), M.created_at > T.last_read_at))
        .group_by(M.listing_id, M.store_id, M.buyer_id)
    )).all():
        unread[(lid, sid, bid)] = int(n or 0)
    seen: dict = {}
    for m in rows:
        key = (m.listing_id, m.store_id, m.buyer_id)
        if key not in seen:
            seen[key] = m
    buyers = dict((await db.execute(select(User.id, User.name).where(
        User.id.in_({k[2] for k in seen})))).all()) if seen else {}
    names = dict((await db.execute(select(Listing.id, Listing.name).where(
        Listing.id.in_({k[0] for k in seen if k[0]})))).all()) if any(k[0] for k in seen) else {}
    out = []
    for (lid, sid, bid), m in seen.items():
        out.append({
            "key": conversation_key(lid, sid, bid),
            "store_id": store.id,
            "listing_id": lid,
            "listing_name": names.get(lid) if lid else None,
            "buyer_id": bid,
            "buyer_name": buyers.get(bid) or "Customer",
            "last": {"role": m.role, "text": _preview(m),
                     "at": m.created_at.isoformat() + "Z" if m.created_at else None},
            "unread": unread.get((lid, sid, bid), 0),
            "awaiting_reply": m.role == BUYER,
        })
    out.sort(key=lambda t: t["last"]["at"] or "", reverse=True)
    out.sort(key=lambda t: not t["awaiting_reply"])
    return out


async def buyer_unread_conversations(db, buyer_id: str) -> int:
    """How many of this buyer's store conversations have a store message
    they have not read - the badge on the website's Messages tab."""
    M = NegotiationMessage
    T = ThreadReadState
    in_stores = or_(and_(M.store_id.isnot(None), M.listing_id.is_(None)),
                    M.listing_id.in_(select(Listing.id).where(Listing.store_id.isnot(None))))
    rows = (await db.execute(
        # visibility-ok: thread keys of the stores' direct messages after the buyer's watermark
        select(M.listing_id, M.store_id)
        .outerjoin(T, and_(T.buyer_id == M.buyer_id, T.role == BUYER,
                           or_(and_(M.listing_id.isnot(None), T.listing_id == M.listing_id),
                               and_(M.listing_id.is_(None), T.store_id == M.store_id))))
        .where(M.buyer_id == buyer_id, M.role == SELLER, _direct_clause(), in_stores,
               or_(T.last_read_at.is_(None), M.created_at > T.last_read_at))
        .distinct()
    )).all()
    return len(rows)
