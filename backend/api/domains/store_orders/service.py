"""Store orders: creating them, applying actions, and what each side sees.

ONE TRANSACTION PER CHANGE
==========================
Every change - a submission, an action, a payment report, an expiry - is
one transaction: the order row (locked FOR UPDATE on PostgreSQL, and
version-checked everywhere, store_order.StoreOrder.version), its items, the
stock reservations it takes or gives back (stock.py), the event that
records it and the notifications that announce it. Either all of it
commits or none of it does; a refused reservation rolls the whole action
back. Pushes go out only after the commit (notify.py).

WHO MAY DO WHAT
===============
An order belongs to two people: its buyer, and the owner of its store. Any
other caller gets 404 - not 403 - for an order id, so an id is never
confirmed to someone who could not see it. The role comes from the order
and the store rows, never from the request; lifecycle.check() then decides
whether that role may take that action in the order's current status.

WHAT IS TRUSTED
===============
Nothing about money or ownership from the client. Prices are read from the
listing (submission) or set by the store (its proposal); totals are
computed in pricing.py; the store, the seller and the buyer come from the
database and the signed-in user. The request names listings and quantities,
how to hand over, and free text - all of it checked here.
"""
from __future__ import annotations

import functools
import hashlib
import json
import logging
import re
import secrets
import uuid
from dataclasses import dataclass
from datetime import datetime, timedelta
from typing import Any, Iterable, Optional

from fastapi import HTTPException
from sqlalchemy import and_, exists, func, or_, select, update
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession
from sqlalchemy.orm.exc import StaleDataError

from api.core.config import settings
from api.database import Listing, ListingStatus, ListingType, User
from api.domains.listings import inventory
from api.domains.listings.stock import is_stocked, status_for
from api.models.store import Store
from api.models.store_order import (
    StoreOrder, StoreOrderEvent, StoreOrderItem, StoreOrderNotification,
    StoreOrderPayment, StoreOrderPaymentReport,
)

from . import lifecycle as lc
from . import messages as msg
from . import pricing
from . import stock

logger = logging.getLogger(__name__)

_PAGE_MAX = 50


def _uuid() -> str:
    return str(uuid.uuid4())


def _iso(value: Optional[datetime]) -> Optional[str]:
    return value.isoformat() + "Z" if value else None


def order_error(status_code: int, code: str, message: str, **extra: Any) -> HTTPException:
    """A refusal a client can act on: a stable code (also X-Error-Code, which
    the app reads first) and a sentence for the person."""
    return HTTPException(
        status_code=status_code,
        detail={"code": code, "message": message, **extra},
        headers={"X-Error-Code": code},
    )


def _transition_error(exc: lc.TransitionError) -> HTTPException:
    return order_error(exc.status_code, exc.code, exc.message)


def require_enabled() -> None:
    if not settings.store_orders_enabled:
        raise order_error(
            409, "ORDERS_OFF",
            "Ordering online isn't switched on yet. Message the store, or agree the deal in the BROKA app.",
        )


# ── Cleaning what people type ─────────────────────────────────────────────

_CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
_SPACES = re.compile(r"[ \t]+")


def clean_text(value: object, limit: int) -> Optional[str]:
    """Free text as stored: control characters dropped, runs of spaces
    collapsed, trimmed and capped. Stored as plain text and rendered as
    plain text by both clients (React and Flutter escape it); no markup is
    ever interpreted, so none is stripped."""
    if value is None:
        return None
    text = _SPACES.sub(" ", _CONTROL.sub("", str(value))).strip()
    return text[:limit] or None


_PHONE = re.compile(r"^\+[1-9][0-9]{8,14}$")


def clean_phone(raw: object) -> Optional[str]:
    """A contact number in +E.164, with the Kenyan local forms accepted
    (0712 345 678, 254712345678). None when nothing was given."""
    if raw is None or not str(raw).strip():
        return None
    p = re.sub(r"[\s\-().]", "", str(raw))
    if p.startswith("0") and len(p) == 10:
        p = "+254" + p[1:]
    elif p.startswith("254"):
        p = "+" + p
    elif not p.startswith("+"):
        p = "+" + p
    if not _PHONE.match(p):
        raise order_error(400, "ORDER_PHONE_INVALID",
                          "Enter a phone number the store can reach you on, like 0712 345 678.")
    return p


_KEY = re.compile(r"^[A-Za-z0-9_-]{8,64}$")
_REFERENCE_ALPHABET = "23456789ABCDEFGHJKMNPQRSTUVWXYZ"   # no 0/O, 1/I/L
_PAYMENT_REFERENCE = re.compile(r"^[A-Za-z0-9 ._/#:-]{1,64}$")


def new_reference() -> str:
    return "BK-" + "".join(secrets.choice(_REFERENCE_ALPHABET) for _ in range(8))


# ── Submission ────────────────────────────────────────────────────────────

@dataclass(frozen=True)
class RequestedItem:
    listing_id: str
    quantity: int


def fingerprint(store_id: str, items: Iterable[RequestedItem], fulfilment: str,
                address: Optional[str], phone: Optional[str], note: Optional[str],
                payment_arrangement: Optional[str] = None,
                payment_provider_id: Optional[str] = None) -> str:
    """What a submission asked for, so a replayed key can be told from a
    reused one. Order-independent over the items.

    Payment arrangement and provider are part of "what it asked for": reusing
    one key with a different payment preference must 409 rather than return
    an order paying a different way. Omitted entirely when neither is sent,
    so keys from callers that predate checkout payment choice keep the exact
    fingerprint they were stored with."""
    payload = {
        "store": store_id,
        "items": sorted([i.listing_id, int(i.quantity)] for i in items),
        "fulfilment": fulfilment,
        "address": address or "",
        "phone": phone or "",
        "note": note or "",
    }
    if payment_arrangement is not None or payment_provider_id:
        payload["payment_arrangement"] = payment_arrangement or ""
        payload["payment_provider_id"] = payment_provider_id or ""
    return hashlib.sha256(json.dumps(payload, sort_keys=True, separators=(",", ":")).encode()).hexdigest()


def _cover_asset(listing: Listing) -> Optional[str]:
    from api.domains.media.service import parse_id_list
    if getattr(listing, "showcase_id", None):
        return listing.showcase_id
    ids = parse_id_list(getattr(listing, "photo_ids", None))
    return ids[0] if ids else None


def _listing_problem(listing: Optional[Listing], store: Store) -> Optional[str]:
    """Why a product can't be ordered from this store now, or None."""
    if listing is None:
        return "isn't on BROKA any more"
    if listing.store_id != store.id or listing.seller_id != store.owner_id:
        return "isn't sold by this store"
    if getattr(listing.status, "value", listing.status) != ListingStatus.active.value:
        return "is no longer for sale"
    if getattr(listing.listing_type, "value", listing.listing_type) == ListingType.auction.value:
        return "is an auction - bid on it in the BROKA app"
    if getattr(listing, "sold_out_reported_at", None) is not None:
        return "was reported sold out"
    if getattr(listing, "temporarily_unavailable", False):
        return "is temporarily unavailable"
    return None


async def _orderable_store(db: AsyncSession, store_id: str) -> Store:
    from api.domains.stores import billing as store_billing

    store = await db.get(Store, store_id)
    if store is None or store.deleted_at is not None:
        raise order_error(404, "STORE_NOT_FOUND", "Store not found")
    if getattr(store, "admin_status", None) == "suspended":
        until = getattr(store, "admin_suspended_until", None)
        if until is None or until > datetime.utcnow():
            raise order_error(409, "STORE_SUSPENDED", "This shop is currently suspended and cannot take orders.")
    if getattr(store, "admin_orders_paused", False):
        note = (getattr(store, "admin_orders_pause_reason", None) or "").strip()
        raise order_error(409, "STORE_ORDERS_PAUSED", "This shop's orders are temporarily paused." + (f" {note}" if note else ""))
    if not await store_billing.store_live(db, store):
        raise order_error(409, "STORE_NOT_OPEN", f"{store.name} isn't open for orders right now.")
    if not getattr(store, "accepting_orders", True):
        note = (store.orders_pause_note or "").strip()
        raise order_error(409, "STORE_ORDERS_PAUSED",
                          f"{store.name} isn't taking new orders right now." + (f" {note}" if note else ""))
    return store


async def _by_key(db: AsyncSession, buyer_id: str, key: str) -> Optional[StoreOrder]:
    return (await db.execute(
        select(StoreOrder).where(StoreOrder.buyer_id == buyer_id, StoreOrder.idempotency_key == key)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()


def _replayed(existing: StoreOrder, fp: str) -> StoreOrder:
    if existing.request_fingerprint != fp:
        raise order_error(
            409, "IDEMPOTENCY_KEY_REUSED",
            "This request key was already used for a different order. Start a new checkout.",
        )
    return existing


async def _unique_reference(db: AsyncSession) -> str:
    for _ in range(5):
        ref = new_reference()
        taken = (await db.execute(select(StoreOrder.id).where(StoreOrder.reference == ref))).first()
        if taken is None:
            return ref
    raise order_error(503, "ORDER_REFERENCE_BUSY", "Couldn't create the order just now. Try again.")


async def _campaign_id(db: AsyncSession, store_id: str, token: Optional[str]) -> Optional[str]:
    """The Marketing Studio campaign a tracked link names - of this store,
    not deleted - or None. An unknown token is ignored, never an error."""
    if not token or not re.fullmatch(r"[A-Za-z0-9_-]{8,32}", token):
        return None
    from api.domains.stores.marketing import MarketingService
    campaign = await MarketingService(db).campaign_for_token(store_id, token)
    return campaign.id if campaign is not None else None


def _channel(via: Optional[str]) -> Optional[str]:
    if not via:
        return None
    from api.domains.stores import stats as store_stats
    return store_stats.visit_source(via)


async def submit(
    db: AsyncSession,
    *,
    buyer_id: str,
    store_id: str,
    items: list[RequestedItem],
    fulfilment: str,
    delivery_address: Optional[str],
    contact_phone: Optional[str],
    note: Optional[str],
    idempotency_key: Optional[str],
    surface: str = "web",
    via: Optional[str] = None,
    campaign: Optional[str] = None,
    payment_arrangement: Optional[str] = None,
    payment_provider_id: Optional[str] = None,
) -> tuple[StoreOrder, bool, list[str]]:
    """Create the order request. Returns (order, created, notification ids
    to push). A replay of the same key and request returns the order the
    first attempt made, with created=False and nothing to push."""
    require_enabled()
    key = (idempotency_key or "").strip()
    if not _KEY.match(key):
        raise order_error(400, "IDEMPOTENCY_KEY_REQUIRED",
                          "Send an X-Idempotency-Key of 8-64 letters, digits, '-' or '_' with every order.")
    if fulfilment not in lc.FULFILMENT_METHODS:
        raise order_error(400, "ORDER_FULFILMENT_INVALID", "Choose delivery or collection.")
    address = clean_text(delivery_address, 300) if fulfilment == lc.DELIVERY else None
    if fulfilment == lc.DELIVERY and (not address or len(address) < 5):
        raise order_error(400, "ORDER_ADDRESS_REQUIRED",
                          "Add a delivery address the store can find - an area and a landmark is enough.")
    phone = clean_phone(contact_phone)
    note_text = clean_text(note, 500)
    if not items:
        raise order_error(400, "ORDER_EMPTY", "Add at least one product.")
    if len(items) > pricing.MAX_ITEMS:
        raise order_error(400, "ORDER_TOO_MANY_ITEMS",
                          f"An order can hold up to {pricing.MAX_ITEMS} different products.")
    seen: set[str] = set()
    for item in items:
        if item.listing_id in seen:
            raise order_error(400, "ORDER_DUPLICATE_ITEM", "Each product can appear once; change its quantity instead.")
        seen.add(item.listing_id)
        if not 1 <= int(item.quantity) <= pricing.MAX_QUANTITY:
            raise order_error(400, "ORDER_QUANTITY_INVALID",
                              f"Quantities must be between 1 and {pricing.MAX_QUANTITY}.")
    # Payment method is a preference recorded now and payable after the store
    # accepts (never money taken before availability is confirmed). Callers
    # that send neither keep the legacy "choose later" behaviour. Validated
    # BEFORE the fingerprint so a key reused with another arrangement/provider
    # is refused instead of replaying a stale payment choice. No payment
    # deadline starts here: it starts only when escrow is accepted/chosen.
    if payment_arrangement is None and payment_provider_id:
        payment_arrangement = lc.INDEPENDENT_ESCROW
    if payment_arrangement is not None and payment_arrangement not in lc.ARRANGEMENTS:
        raise order_error(400, "PAYMENT_ARRANGEMENT_INVALID", "Choose direct payment or an escrow provider.")
    chosen_provider = None
    if payment_arrangement == lc.INDEPENDENT_ESCROW:
        # _provider raises when no provider id is given, or it is not a listed
        # directory provider with an official https site: an escrow order can
        # never be stored without a valid provider.
        chosen_provider = await _provider(db, payment_provider_id)
    norm_provider_id = chosen_provider["id"] if chosen_provider else None
    fp = fingerprint(store_id, items, fulfilment, address, phone, note_text,
                     payment_arrangement=payment_arrangement, payment_provider_id=norm_provider_id)

    existing = await _by_key(db, buyer_id, key)
    if existing is not None:
        return _replayed(existing, fp), False, []

    store = await _orderable_store(db, store_id)
    if store.owner_id == buyer_id:
        raise order_error(400, "ORDER_OWN_STORE", "You can't order from your own store.")
    open_count = (await db.execute(
        select(func.count()).select_from(StoreOrder).where(
            StoreOrder.buyer_id == buyer_id, StoreOrder.store_id == store.id,
            StoreOrder.status.in_(lc.OPEN),
        )
    )).scalar_one()
    if open_count >= settings.store_order_max_open_per_store:
        raise order_error(
            429, "ORDER_TOO_MANY_OPEN",
            f"You already have {open_count} open orders with {store.name}. "
            "Finish or cancel one before sending another.",
        )
    buyer = await db.get(User, buyer_id)
    if buyer is None:
        raise order_error(401, "ACCOUNT_NOT_FOUND", "Sign in again to place this order.")
    if phone is None:
        phone = buyer.phone

    listings = {
        row.id: row for row in (await db.execute(
            select(Listing).where(Listing.id.in_([i.listing_id for i in items]))
            .execution_options(populate_existing=True)
        )).scalars().all()
    }
    lines: list[tuple[Listing, int, int]] = []
    for item in items:
        listing = listings.get(item.listing_id)
        problem = _listing_problem(listing, store)
        name = listing.name if listing is not None else "A product in your cart"
        if problem:
            raise order_error(409, "ORDER_ITEM_UNAVAILABLE", f"{name} {problem}.", listing_id=item.listing_id)
        # A cap, not an allocation: nothing is reserved until the store
        # accepts, which counts again under the listing's lock (_offer).
        limit = stock.request_limit(await inventory.count(db, listing))
        if limit <= 0:
            raise order_error(409, "ORDER_ITEM_OUT_OF_STOCK", f"{name} is out of stock.",
                              listing_id=listing.id, available=0)
        if item.quantity > limit:
            raise order_error(
                409, "ORDER_ITEM_QUANTITY",
                (f"Only {limit} of {name} available." if stock.is_tracked(listing)
                 else f"{name}: you can ask for up to {limit}. Message the store if you need more."),
                listing_id=listing.id, available=limit,
            )
        try:
            unit = pricing.check_unit_price(pricing.to_minor(listing.price))
        except pricing.PriceError:
            raise order_error(409, "ORDER_ITEM_UNPRICED",
                              f"{name} has no price yet - ask the store about it.", listing_id=listing.id)
        lines.append((listing, int(item.quantity), unit))

    now = datetime.utcnow()
    try:
        order = StoreOrder(
            id=_uuid(),
            reference=await _unique_reference(db),
            store_id=store.id,
            seller_id=store.owner_id,
            buyer_id=buyer_id,
            status=lc.SUBMITTED,
            currency=pricing.CURRENCY,
            requested_subtotal_minor=pricing.subtotal((q, p) for _, q, p in lines),
            requested_fulfilment=fulfilment,
            fulfilment=fulfilment,
            delivery_address=address,
            contact_phone=phone,
            buyer_note=note_text,
            revision=0,
            idempotency_key=key,
            request_fingerprint=fp,
            source_surface="app" if surface == "app" else "web",
            source_channel=_channel(via),
            campaign_id=await _campaign_id(db, store.id, campaign),
            created_at=now,
            updated_at=now,
            expires_at=now + timedelta(hours=settings.store_order_seller_response_hours),
        )
        db.add(order)
        # Flushed one level at a time: these tables are related only by
        # foreign keys (no relationship()), so each parent row is written
        # before the rows that point at it.
        await db.flush()
        for position, (listing, qty, unit) in enumerate(lines):
            db.add(StoreOrderItem(
                id=_uuid(), order_id=order.id, listing_id=listing.id, position=position,
                name=(listing.name or "Product")[:200], price_unit=listing.price_unit,
                image_asset_id=_cover_asset(listing),
                requested_quantity=qty, requested_unit_price_minor=unit,
            ))
        await db.flush()
        if payment_arrangement is not None:
            db.add(StoreOrderPayment(
                id=_uuid(), order_id=order.id, arrangement=payment_arrangement,
                provider_id=chosen_provider["id"] if chosen_provider else None,
                provider_name=chosen_provider["name"] if chosen_provider else None,
                provider_url=chosen_provider["url"] if chosen_provider else None,
                provider_domain=chosen_provider["domain"] if chosen_provider else None,
                selected_by=buyer_id, selected_by_role=lc.BUYER, selected_at=now, updated_at=now,
            ))
            await db.flush()
        # The request is ALSO a message in the buyer's store conversation, written
        # in this same transaction so an order can never exist without its chat
        # card (or vice versa). client_msg_id is deterministic per order, so no
        # retry or duplicate can post a second card for one order. `content` is a
        # plain readable summary: older app builds show it as a normal text bubble.
        owner = await db.get(User, store.owner_id)
        pay_desc = (
            f"through escrow ({chosen_provider['name']})" if chosen_provider
            else ("directly to the store" if payment_arrangement == lc.DIRECT_TO_SELLER else "to be agreed in chat")
        )
        parts = [f"{qty} x {listing.name or 'Product'}" for listing, qty, _ in lines[:2]]
        item_desc = ", ".join(parts) + (f" and {len(lines) - 2} more" if len(lines) > 2 else "")
        verb = "is" if len(lines) == 1 and lines[0][1] == 1 else "are"
        greet_name = ((owner.name or "").strip().split(" ") or [store.name])[0] or store.name
        buyer_first = ((buyer.name or "").strip().split(" ") or ["A buyer"])[0] or "A buyer"
        how = (f"Delivery to {address}" if fulfilment == lc.DELIVERY else "Collection from the store")
        summary_lines = [
            f"Hi {greet_name}, {buyer_first} is asking if {item_desc} {verb} still available.",
            f"{how}. Suggested payment: {pay_desc}.",
        ]
        if note_text:
            summary_lines.append(f"Note: {note_text}")
        from api.database import NegotiationMessage
        chat_msg = NegotiationMessage(
            id=_uuid(), listing_id=None, store_id=store.id,
            sender_id=buyer_id, role=lc.BUYER, recipient_role=lc.SELLER,
            content="\n".join(summary_lines), buyer_id=buyer_id, via_ai=False,
            msg_type="order_request", store_order_id=order.id,
            client_msg_id=f"order-{order.id}", created_at=now,
        )
        db.add(chat_msg)
        await db.flush()
        note_ids = await _record(
            db, order, store_name=store.name, buyer_name=buyer.name, item_count=len(lines),
            kind=msg.SUBMITTED, actor_id=buyer_id, actor_role=lc.BUYER,
            from_status=None, to_status=lc.SUBMITTED,
            detail={"items": len(lines), "surface": order.source_surface,
                    **({"arrangement": payment_arrangement} if payment_arrangement else {}),
                    **({"provider_name": chosen_provider["name"]} if chosen_provider else {})},
        )
        await db.commit()
    except IntegrityError:
        # A concurrent submission with the same idempotency key may hit
        # uq_store_orders_buyer_idempotency at the first flush() (Postgres
        # raises UniqueViolationError there, not at commit). Roll back,
        # then replay the winner's order - or 409 if the fingerprint differs.
        await db.rollback()
        existing = await _by_key(db, buyer_id, key) if key is not None else None
        if existing is not None:
            return _replayed(existing, fp), False, []
        raise
    try:
        from api.routers.media import broadcast_store_text_message
        await broadcast_store_text_message(store.id, buyer_id, chat_msg, buyer_id, False)
    except Exception:  # noqa: BLE001 - realtime is best-effort; history has the row
        logger.debug("[store_orders] order card broadcast failed", exc_info=True)
    return order, True, note_ids


# ── Events and notifications ──────────────────────────────────────────────

async def _record(
    db: AsyncSession, order: StoreOrder, *, store_name: str, buyer_name: Optional[str],
    item_count: int, kind: str, actor_id: Optional[str], actor_role: str,
    from_status: Optional[str], to_status: Optional[str], detail: Optional[dict] = None,
) -> list[str]:
    """The event, and a notification for everyone it concerns. Returns the
    ids of those to push (in-app-only ones are written as 'skipped').

    Each notification's text and browser notifications are planned here too
    (api/core/notification_outbox.py), in this same transaction: the order
    change and everything that will announce it commit together or not at
    all. Texts this change has made untrue - the store's "new order is
    waiting" once it answers - are cancelled with it."""
    from api.core import notification_outbox as outbox

    now = datetime.utcnow()
    event = StoreOrderEvent(
        id=_uuid(), order_id=order.id, kind=kind, actor_id=actor_id, actor_role=actor_role,
        from_status=from_status, to_status=to_status, revision=order.revision,
        detail=json.dumps(detail, separators=(",", ":")) if detail else None,
        created_at=now,
    )
    db.add(event)
    await db.flush()
    await outbox.cancel_order_texts_moved_on(db, order_id=order.id, status=order.status,
                                             revision=order.revision, now=now)
    total = order.total_minor if order.total_minor is not None else order.requested_subtotal_minor
    push_ids: list[str] = []
    for note in msg.notes_for(
        kind, reference=order.reference, store_name=store_name, buyer_name=buyer_name,
        item_count=item_count, total_minor=total, detail=detail,
    ):
        nid = _uuid()
        recipient_id = order.buyer_id if note.recipient_role == lc.BUYER else order.seller_id
        db.add(StoreOrderNotification(
            id=nid, order_id=order.id, event_id=event.id,
            recipient_id=recipient_id,
            recipient_role=note.recipient_role, kind=kind,
            title=note.title[:160], body=note.body[:400],
            push_state="pending" if note.push else "skipped",
            created_at=now,
        ))
        if note.push:
            push_ids.append(nid)
        rule = msg.sms_rule(kind, note.recipient_role, from_status=from_status, detail=detail)
        if note.push or rule is not None:
            await outbox.plan_order_notification(
                db, notification_id=nid, order=order, recipient_id=recipient_id,
                push=note.push, rule=rule, now=now)
    return push_ids


# ── Loading an order for a change ─────────────────────────────────────────

async def _lock(db: AsyncSession, order_id: str) -> StoreOrder:
    order = (await db.execute(
        select(StoreOrder).where(StoreOrder.id == order_id)
        .with_for_update()
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if order is None:
        raise order_error(404, "ORDER_NOT_FOUND", "Order not found")
    return order


_REFERENCE = re.compile(r"^BK-[" + _REFERENCE_ALPHABET + r"]{8}$")


async def by_reference(db: AsyncSession, reference: str, user_id: str) -> tuple[StoreOrder, str]:
    """The order a text's link names (/store/order/<reference>), and the
    caller's role in it. The reference opens nothing by itself: anyone who
    is not the buyer or the store's owner gets the same 404 as for a
    reference that does not exist."""
    ref = (reference or "").strip().upper()
    if not _REFERENCE.match(ref):
        raise order_error(404, "ORDER_NOT_FOUND", "Order not found")
    order = (await db.execute(
        select(StoreOrder).where(StoreOrder.reference == ref).execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if order is None:
        raise order_error(404, "ORDER_NOT_FOUND", "Order not found")
    return order, await _role(db, order, user_id)


async def get_for(db: AsyncSession, order_id: str, user_id: str) -> tuple[StoreOrder, str]:
    """The order and the caller's role in it; 404 for anyone else."""
    order = (await db.execute(
        select(StoreOrder).where(StoreOrder.id == order_id).execution_options(populate_existing=True)
    )).scalar_one_or_none()
    if order is None:
        raise order_error(404, "ORDER_NOT_FOUND", "Order not found")
    return order, await _role(db, order, user_id)


async def _role(db: AsyncSession, order: StoreOrder, user_id: str) -> str:
    if user_id == order.buyer_id:
        return lc.BUYER
    if user_id == order.seller_id:
        store = await db.get(Store, order.store_id)
        if store is not None and store.owner_id == user_id:
            return lc.SELLER
    raise order_error(404, "ORDER_NOT_FOUND", "Order not found")


async def _items(db: AsyncSession, order_id: str) -> list[StoreOrderItem]:
    return list((await db.execute(
        select(StoreOrderItem).where(StoreOrderItem.order_id == order_id)
        .order_by(StoreOrderItem.position)
        .execution_options(populate_existing=True)
    )).scalars().all())


async def _listings_for(db: AsyncSession, items: list[StoreOrderItem]) -> dict[str, Listing]:
    ids = [i.listing_id for i in items]
    if not ids:
        return {}
    rows = (await db.execute(
        select(Listing).where(Listing.id.in_(ids)).execution_options(populate_existing=True)
    )).scalars().all()
    return {row.id: row for row in rows}


# ── Stock on an order's items ─────────────────────────────────────────────

async def _hold(db: AsyncSession, item: StoreOrderItem, listing: Optional[Listing], target: int) -> None:
    """Make this line hold exactly `target` reserved units. The caller has
    locked `listing` (inventory.lock), so what is counted here - chat deals
    and other orders alike - can't change before the reservation is written."""
    have = int(item.reserved_quantity or 0)
    if target > have:
        counted = await inventory.count(db, listing)
        need = target - have
        if counted.available < need or not await stock.reserve(db, item.listing_id, need, counted):
            left = counted.available + have
            raise order_error(
                409, "ORDER_STOCK_SHORT",
                (f"Only {left} of {item.name} in stock - offer {left} or fewer." if left
                 else f"{item.name} is out of stock - offer the order without it."),
                item_id=item.id, listing_id=item.listing_id, available=left,
            )
    elif target < have:
        await stock.release(db, item.listing_id, have - target)
    item.reserved_quantity = target
    if target > 0:
        item.stock_state = "reserved"
    elif have > 0:
        item.stock_state = "released"


async def _release_all(db: AsyncSession, items: list[StoreOrderItem]) -> None:
    released = []
    for item in sorted(items, key=lambda i: i.listing_id):
        if item.reserved_quantity:
            await stock.release(db, item.listing_id, item.reserved_quantity)
            item.reserved_quantity = 0
            item.stock_state = "released"
            released.append(item.listing_id)
    # Units back: a product sold out by this order is on sale again.
    await inventory.settle_status(db, released)


async def _deduct_all(db: AsyncSession, items: list[StoreOrderItem]) -> None:
    handed_over = []
    for item in sorted(items, key=lambda i: i.listing_id):
        if item.reserved_quantity:
            await stock.deduct(db, item.listing_id, item.reserved_quantity)
            # What the count reads as sold through orders (inventory.py).
            item.deducted_quantity = int(item.deducted_quantity or 0) + int(item.reserved_quantity)
            item.reserved_quantity = 0
            item.stock_state = "deducted"
            handed_over.append(item.listing_id)
    # Sold: a stated quantity with nothing left now reads as sold.
    await inventory.settle_status(db, handed_over)


# ── Actions ───────────────────────────────────────────────────────────────

def _current_offer(item: StoreOrderItem) -> tuple[int, int]:
    q = item.proposed_quantity if item.proposed_quantity is not None else item.requested_quantity
    p = item.proposed_unit_price_minor if item.proposed_unit_price_minor is not None \
        else item.requested_unit_price_minor
    return int(q), int(p)


async def _offer(db: AsyncSession, order: StoreOrder, items: list[StoreOrderItem],
                 offered: dict[str, tuple[int, int]], *, fulfilment: str, payload: dict,
                 now: datetime) -> None:
    """Put the store's offer on the order: quantities, prices, handover,
    delivery charge, notes - reserving tracked stock for it. A revision that
    leaves the delivery charge out keeps the one already offered."""
    if "delivery_fee_minor" in payload:
        fee = payload.get("delivery_fee_minor")
        if fee is not None:
            try:
                fee = pricing.check_delivery_fee(fee)
            except pricing.PriceError as exc:
                raise order_error(400, "ORDER_DELIVERY_FEE_INVALID", str(exc))
    else:
        fee = order.delivery_fee_minor
    if fulfilment == lc.COLLECTION:
        fee = None
    # Locked before anything is counted, in id order: the lock a chat deal
    # takes on the same listing (EscrowService.finalize_deal), so the two
    # channels take units one after the other (listings/inventory.py).
    listings = await inventory.lock(db, [i.listing_id for i in items])
    for item in sorted(items, key=lambda i: i.listing_id):
        qty, price = offered[item.id]
        listing = listings.get(item.listing_id)
        if qty > 0 and (listing is None
                        or getattr(listing.status, "value", listing.status) == ListingStatus.cancelled.value):
            raise order_error(409, "ORDER_ITEM_GONE",
                              f"{item.name} is no longer listed - offer the order without it.",
                              item_id=item.id)
        item.proposed_quantity = qty
        item.proposed_unit_price_minor = price
        # Every product's units, counted by its seller or not: one that
        # isn't counted sells its stated quantity, and an order that took
        # none of it would leave a chat deal free to sell the same unit.
        await _hold(db, item, listing, qty if (listing is not None and is_stocked(listing)) else 0)
    # A stated quantity whose every unit is now promised goes pending, the
    # way a chat deal for the last unit takes it; returned units put it back.
    await inventory.settle_status(db, listings.keys())
    subtotal = pricing.subtotal(offered[i.id] for i in items if offered[i.id][0] > 0)
    order.seller_subtotal_minor = subtotal
    order.delivery_fee_minor = fee
    order.total_minor = pricing.total(subtotal, fee)
    order.fulfilment = fulfilment
    if "seller_note" in payload:
        order.seller_note = clean_text(payload.get("seller_note"), 500)
    if "fulfilment_note" in payload:
        order.fulfilment_note = clean_text(payload.get("fulfilment_note"), 300)
    order.revision = int(order.revision or 0) + 1
    order.seller_responded_at = order.seller_responded_at or now
    order.expires_at = now + timedelta(hours=settings.store_order_reservation_hours)


def _offer_detail(order: StoreOrder, items: list[StoreOrderItem]) -> dict:
    changes = []
    for i in items:
        q, p = _current_offer(i)
        if q != i.requested_quantity or p != i.requested_unit_price_minor:
            changes.append({
                "item": i.name[:80],
                "from_quantity": i.requested_quantity, "to_quantity": q,
                "from_unit_price_minor": i.requested_unit_price_minor, "to_unit_price_minor": p,
            })
    return {
        "revision": order.revision,
        "total_minor": order.total_minor,
        "delivery_fee_minor": order.delivery_fee_minor,
        "fulfilment": order.fulfilment,
        "fulfilment_changed": order.fulfilment != order.requested_fulfilment,
        "changes": changes,
    }


def _reason(payload: dict, *, required: bool) -> Optional[str]:
    reason = clean_text(payload.get("reason"), 300)
    if required and (not reason or len(reason) < 3):
        raise order_error(400, "ORDER_REASON_REQUIRED", "Say why, in a few words - the buyer will see it.")
    return reason


async def _do_accept(db, order, items, payload, now):
    offered = {i.id: (i.requested_quantity, i.requested_unit_price_minor) for i in items}
    await _offer(db, order, items, offered, fulfilment=order.requested_fulfilment, payload=payload, now=now)
    detail = _offer_detail(order, items)
    if payload.get("confirm_immediately"):
        # Chat-card accept: the seller's one tap agrees the exact request (and
        # the delivery charge set on Accept), reserves stock and moves straight
        # to fulfilment-ready `confirmed` - no second buyer confirmation. The
        # escrow payment deadline (from settings, only for independent_escrow)
        # starts in act() once status is confirmed, never via expires_at.
        for item in items:
            q, p = _current_offer(item)
            item.final_quantity = q
            item.final_unit_price_minor = p
        order.buyer_confirmed_at = now
        order.expires_at = None
        detail["instant"] = True
        return msg.SELLER_ACCEPTED, detail, lc.CONFIRMED
    return msg.SELLER_ACCEPTED, detail, lc.AWAITING_BUYER_CONFIRMATION


async def _do_propose(db, order, items, payload, now):
    by_id = {i.id: i for i in items}
    offered = {i.id: _current_offer(i) for i in items}
    for change in payload.get("items") or []:
        item = by_id.get(change.get("item_id"))
        if item is None:
            raise order_error(400, "ORDER_ITEM_UNKNOWN", "That product isn't in this order.")
        qty = int(change.get("quantity"))
        if not 0 <= qty <= pricing.MAX_QUANTITY:
            raise order_error(400, "ORDER_QUANTITY_INVALID",
                              f"Quantities must be between 0 and {pricing.MAX_QUANTITY}.")
        price = change.get("unit_price_minor")
        if price is None:
            price = offered[item.id][1]
        try:
            price = pricing.check_unit_price(price)
        except pricing.PriceError as exc:
            raise order_error(400, "ORDER_PRICE_INVALID", f"{item.name}: {exc}")
        offered[item.id] = (qty, price)
    if not any(q > 0 for q, _ in offered.values()):
        raise order_error(400, "ORDER_EMPTY_PROPOSAL",
                          "Keep at least one product in the order, or decline it instead.")
    fulfilment = payload.get("fulfilment") or order.fulfilment
    if fulfilment not in lc.FULFILMENT_METHODS:
        raise order_error(400, "ORDER_FULFILMENT_INVALID", "Choose delivery or collection.")
    if fulfilment == lc.DELIVERY and not order.delivery_address:
        raise order_error(400, "ORDER_ADDRESS_MISSING",
                          "The buyer asked to collect and gave no delivery address. Agree the details "
                          "in chat, or keep it as collection.")
    await _offer(db, order, items, offered, fulfilment=fulfilment, payload=payload, now=now)
    material = pricing.is_material_change(
        [(i.id, i.requested_quantity, i.requested_unit_price_minor) for i in items],
        [(i.id, *offered[i.id]) for i in items],
        order.requested_fulfilment, fulfilment,
    )
    if material:
        return msg.SELLER_PROPOSED_CHANGES, _offer_detail(order, items), lc.SELLER_PROPOSED_CHANGES
    return msg.SELLER_ACCEPTED, _offer_detail(order, items), lc.AWAITING_BUYER_CONFIRMATION


async def _do_decline(db, order, items, payload, now):
    code = payload.get("reason_code")
    if code is not None and code not in lc.DECLINE_REASON_LABELS:
        raise order_error(400, "ORDER_DECLINE_REASON_UNKNOWN", "Choose one of the decline reasons listed.")
    reason = _reason(payload, required=False)
    if reason is None and code is not None:
        reason = lc.DECLINE_REASON_LABELS[code]
    if not reason or len(reason) < 3:
        raise order_error(400, "ORDER_REASON_REQUIRED", "Say why, in a few words - the buyer will see it.")
    await _release_all(db, items)
    order.decline_reason = reason
    order.decline_reason_code = code
    return msg.SELLER_DECLINED, {"reason": reason, **({"reason_code": code} if code else {})}, lc.DECLINED


async def _do_confirm(db, order, items, payload, now):
    revision = payload.get("revision")
    if revision != order.revision:
        raise order_error(409, "ORDER_REVISION_STALE",
                          "The store updated its offer. Review the latest details before you confirm.",
                          revision=order.revision)
    for item in items:
        q, p = _current_offer(item)
        item.final_quantity = q
        item.final_unit_price_minor = p
    order.buyer_confirmed_at = now
    order.expires_at = None
    return msg.BUYER_CONFIRMED, {"revision": order.revision, "total_minor": order.total_minor}, lc.CONFIRMED


async def _do_reject_proposal(db, order, items, payload, now):
    await _release_all(db, items)
    for item in items:
        item.proposed_quantity = None
        item.proposed_unit_price_minor = None
    order.seller_subtotal_minor = None
    order.delivery_fee_minor = None
    order.total_minor = None
    order.fulfilment = order.requested_fulfilment
    order.expires_at = now + timedelta(hours=settings.store_order_seller_response_hours)
    note = clean_text(payload.get("note"), 300)
    return msg.BUYER_REJECTED_PROPOSAL, ({"note": note} if note else None), lc.SUBMITTED


async def _do_buyer_cancel(db, order, items, payload, now):
    reason = _reason(payload, required=False)
    await _release_all(db, items)
    order.cancel_reason = reason
    order.cancelled_by = lc.BUYER
    return msg.BUYER_CANCELLED, ({"reason": reason} if reason else None), lc.CANCELLED


async def _do_seller_cancel(db, order, items, payload, now):
    reason = _reason(payload, required=True)
    await _release_all(db, items)
    order.cancel_reason = reason
    order.cancelled_by = lc.SELLER
    return msg.SELLER_CANCELLED, {"reason": reason}, lc.CANCELLED


async def _do_start_preparing(db, order, items, payload, now):
    order.expires_at = None
    _clear_payment_clock(order)
    return msg.PREPARING, None, lc.PREPARING


async def _do_mark_ready(db, order, items, payload, now):
    order.expires_at = None
    _clear_payment_clock(order)
    if payload.get("fulfilment_note") is not None:
        order.fulfilment_note = clean_text(payload.get("fulfilment_note"), 300)
    return msg.READY_FOR_PICKUP, None, lc.READY_FOR_PICKUP


async def _do_dispatch(db, order, items, payload, now):
    order.expires_at = None
    _clear_payment_clock(order)
    if payload.get("dispatch_note") is not None:
        order.dispatch_note = clean_text(payload.get("dispatch_note"), 300)
    return msg.DISPATCHED, None, lc.DISPATCHED


async def _do_mark_delivered(db, order, items, payload, now):
    await _deduct_all(db, items)
    order.handed_over_at = order.handed_over_at or now
    return msg.DELIVERED, None, lc.DELIVERED


async def _do_confirm_received(db, order, items, payload, now):
    # Handed over, whether or not the store reported it first.
    await _deduct_all(db, items)
    order.handed_over_at = order.handed_over_at or now
    order.completed_at = now
    return msg.COMPLETED, None, lc.COMPLETED


async def _do_report_problem(db, order, items, payload, now):
    note = clean_text(payload.get("note"), 500)
    if not note or len(note) < 5:
        raise order_error(400, "ORDER_PROBLEM_NOTE_REQUIRED", "Say what went wrong, so the store can put it right.")
    order.problem_note = note
    order.problem_reported_at = now
    return msg.PROBLEM_REPORTED, {"status": order.status}, None


_HANDLERS = {
    "accept": _do_accept,
    "propose": _do_propose,
    "decline": _do_decline,
    "confirm": _do_confirm,
    "reject_proposal": _do_reject_proposal,
    "buyer_cancel": _do_buyer_cancel,
    "seller_cancel": _do_seller_cancel,
    "start_preparing": _do_start_preparing,
    "mark_ready": _do_mark_ready,
    "dispatch": _do_dispatch,
    "mark_delivered": _do_mark_delivered,
    "confirm_received": _do_confirm_received,
    "report_problem": _do_report_problem,
}


async def _names(db: AsyncSession, order: StoreOrder) -> tuple[str, Optional[str], int]:
    store = await db.get(Store, order.store_id)
    buyer = await db.get(User, order.buyer_id)
    count = (await db.execute(
        select(func.count()).select_from(StoreOrderItem).where(StoreOrderItem.order_id == order.id)
    )).scalar_one()
    return (store.name if store else "The store"), (buyer.name if buyer else None), int(count or 0)


_CHANGED = ("ORDER_CHANGED", "Someone else changed this order at the same moment. Reload it and try again.")


async def _commit(db: AsyncSession) -> None:
    try:
        await db.commit()
    except StaleDataError:
        await db.rollback()
        raise order_error(409, *_CHANGED)


def _conflict_safe(fn):
    """A change that lost a race - another request changed the order
    between this one reading it and writing it, which the version check
    catches on SQLite and the row lock prevents on PostgreSQL - answers 409
    with nothing written, wherever in the change the flush noticed it."""
    @functools.wraps(fn)
    async def wrapper(db: AsyncSession, *args, **kwargs):
        try:
            return await fn(db, *args, **kwargs)
        except StaleDataError:
            await db.rollback()
            raise order_error(409, *_CHANGED)
    return wrapper


@_conflict_safe
async def act(db: AsyncSession, order_id: str, user_id: str, action: str,
              payload: Optional[dict] = None) -> tuple[StoreOrder, str, list[str]]:
    """Apply one action to one order, as `user_id`. Returns the order, the
    caller's role in it and the notification ids to push once the caller
    has been answered."""
    require_enabled()
    payload = payload or {}
    order = await _lock(db, order_id)
    role = await _role(db, order, user_id)
    now = datetime.utcnow()
    if order.status in lc.EXPIRABLE and order.expires_at is not None and order.expires_at <= now:
        # Seller-response / buyer-confirmation clock: unchanged hard expiry.
        await _expire_locked(db, order, now)
        raise order_error(409, "ORDER_EXPIRED", "This order expired before that could be done.")
    # Advance the payment clock under the order lock first. Entering
    # resolution lets the action ride along (e.g. seller extends right
    # after the window passed); an exhausted resolution period commits
    # final expiry and rejects here with 409 ORDER_EXPIRED.
    clock_push = await _advance_payment_clock_or_expire(db, order, now)
    name = lc.CANCEL_BY_ROLE.get(role, action) if action == "cancel" else action
    try:
        lc.check(name, status=order.status, role=role, fulfilment=order.fulfilment)
    except lc.TransitionError as exc:
        raise _transition_error(exc)
    items = await _items(db, order.id)
    from_status = order.status
    kind, detail, to_status = await _HANDLERS[name](db, order, items, payload, now)
    if to_status is not None:
        order.status = to_status
    if order.status in lc.TERMINAL:
        order.closed_at = order.closed_at or now
        order.expires_at = None
    if order.status != lc.CONFIRMED:
        # Once fulfilment moves on (or ends), no payment-initiation timer runs.
        _clear_payment_clock(order)
    elif name in ("accept", "confirm"):
        payment, _ = await _payment_rows(db, order.id)
        _start_payment_clock(order, payment, now)
    order.updated_at = now
    store_name, buyer_name, count = await _names(db, order)
    ids = await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=kind, actor_id=user_id, actor_role=role,
        from_status=from_status, to_status=order.status, detail=detail,
    )
    await _commit(db)
    return order, role, list(dict.fromkeys([*clock_push, *ids]))


# ── Expiry ────────────────────────────────────────────────────────────────

@_conflict_safe
async def expire_if_due(db: AsyncSession, order: StoreOrder) -> list[str]:
    """Expire `order` (or advance its payment clock into resolution / final
    expiry) now if its deadline has passed and the sweep has not got to it
    yet. Returns notification ids to push once committed."""
    now = datetime.utcnow()
    if order.status in lc.EXPIRABLE and order.expires_at is not None and order.expires_at <= now:
        locked = await _lock(db, order.id)
        if (locked.status not in lc.EXPIRABLE or locked.expires_at is None or locked.expires_at > now):
            # No rollback here: rollback expires every ORM instance in the
            # caller's session, and get_order immediately renders `view`
            # from the same `order` (a sync lazy refresh raises MissingGreenlet).
            return []
        return await _expire_locked(db, locked, now)
    if order.status != lc.CONFIRMED:
        return []
    locked = await _lock(db, order.id)
    if locked.status != lc.CONFIRMED:
        return []
    changed, _, push = await _advance_payment_clock_locked(db, locked, now)
    if not changed:
        return []
    await _commit(db)
    return push


def _clear_payment_clock(order: StoreOrder) -> None:
    """Turn off every payment-initiation / grace countdown on the row. Never
    touches `payment_extension_count` (audit count stays) or stock."""
    order.payment_deadline_at = None
    order.payment_deadline_passed_at = None
    order.payment_resolution_until = None
    order.payment_extension_requested_at = None


def _start_payment_clock(order: StoreOrder, payment: Optional[StoreOrderPayment], now: datetime) -> None:
    """Start the initial escrow payment window (from settings) when, and only
    when, independent escrow applies and no timer or report is already active."""
    if order.status != lc.CONFIRMED or payment is None:
        return
    if payment.arrangement != lc.INDEPENDENT_ESCROW:
        return
    if order.payment_deadline_at is not None or order.payment_resolution_until is not None:
        return  # never restart or extend an existing window by re-picking escrow
    if order.escrow_initiated_reported_at is not None:
        return
    order.payment_deadline_at = now + timedelta(minutes=settings.store_order_payment_hold_minutes)
    order.payment_deadline_passed_at = None


def _initiated_reported(order: StoreOrder, reports: list[StoreOrderPaymentReport]) -> Optional[datetime]:
    if order.escrow_initiated_reported_at is not None:
        return order.escrow_initiated_reported_at
    for r in reports:
        if r.kind == lc.BUYER_REPORTED_ESCROW_INITIATED:
            return r.created_at
    return None


async def _advance_payment_clock_locked(db: AsyncSession, order: StoreOrder,
                                        now: datetime) -> tuple[bool, bool, list[str]]:
    """Advance one locked CONFIRMED order's payment clock to `now`, in-session
    (the caller commits). Returns (changed, final_expired, push_ids).

    Lifecycle:
      - independent_escrow only; direct payment never runs an escrow timer.
      - Buyer-reported escrow initiation (or any payment report) stops the
        timer permanently and clears it, keeping stock reserved.
      - First missed deadline enters resolution: payment_resolution_until =
        missed deadline + STORE_ORDER_PAYMENT_RESOLUTION_MINUTES. Stock is
        NOT released, order stays `confirmed`, both parties are notified.
      - Only after resolution_until passes with no extension and no report
        does final expiry release stock (via _release_all, once, under lock).
    """
    changed = False
    if order.status != lc.CONFIRMED:
        if order.payment_deadline_at is not None or order.payment_resolution_until is not None:
            _clear_payment_clock(order)
            return True, False, []
        return False, False, []

    # Legacy 60-min clock from early PR #87 builds (expires_at on CONFIRMED):
    # never hard-expire on it. Adopt it as the initial deadline if due so the
    # order gets the resolution window instead of instant cancellation.
    legacy_deadline = order.expires_at if order.expires_at is not None else None
    if order.expires_at is not None:
        order.expires_at = None
        changed = True

    payment, reports = await _payment_rows(db, order.id)
    if payment is None or payment.arrangement != lc.INDEPENDENT_ESCROW:
        if (order.payment_deadline_at is not None or order.payment_resolution_until is not None
                or order.payment_deadline_passed_at is not None):
            _clear_payment_clock(order)
            changed = True
        return changed, False, []

    initiated_at = _initiated_reported(order, reports)
    if initiated_at is not None and order.escrow_initiated_reported_at is None:
        order.escrow_initiated_reported_at = initiated_at
        changed = True
    if reports or initiated_at is not None:
        if (order.payment_deadline_at is not None or order.payment_resolution_until is not None
                or order.payment_deadline_passed_at is not None):
            _clear_payment_clock(order)
            changed = True
        return changed, False, []

    if order.payment_resolution_until is not None:
        if order.payment_resolution_until > now:
            return changed, False, []
        # Grace period ended with neither extension nor reported initiation.
        ids = await _expire_in_tx(db, order, now, stage="buyer_payment",
                                  extra_detail={"resolution_exhausted": True})
        return True, True, ids

    deadline = order.payment_deadline_at or legacy_deadline
    if deadline is None or deadline > now:
        return changed, False, []

    # Initial deadline passed: mark passed, keep stock, notify both, open resolution.
    res_until = deadline + timedelta(minutes=settings.store_order_payment_resolution_minutes)
    order.payment_deadline_at = deadline
    order.payment_deadline_passed_at = deadline
    order.payment_resolution_until = res_until
    order.updated_at = now
    store_name, buyer_name, count = await _names(db, order)
    ids = await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=msg.PAYMENT_DEADLINE_PASSED, actor_id=lc.SYSTEM, actor_role=lc.SYSTEM,
        from_status=order.status, to_status=order.status,
        detail={
            "deadline_at": _iso(deadline),
            "resolution_until": _iso(res_until),
            "resolution_until_label": _clock_label(res_until),
            "stage": "resolution",
        },
    )
    return True, False, ids


async def _advance_payment_clock_or_expire(db: AsyncSession, order: StoreOrder,
                                           now: datetime) -> list[str]:
    """Advance one LOCKED order's payment clock and enforce final expiry
    before any payment-specific mutation runs. Shared by `act` and all four
    payment operations (choose_payment, report_payment, extension request,
    extension approval) so none can revive or modify an order past its final
    resolution deadline when the background worker has not run yet.

    When final expiry is due:
      - `_advance_payment_clock_locked` has already run `_expire_in_tx` in this
        session (status -> `expired`, stock released ONCE via the items'
        `reserved_quantity` flags, clock fields cleared, one `expired` event,
        feed notifications and durable outbox rows queued);
      - we COMMIT before raising HTTPException so the 409 response (or session
        close/rollback) can never undo the expiry or stock release;
      - push delivery runs AFTER commit, outside the transaction, with the
        normal pending-push sweep still able to retry it.
    Returns push ids accumulated on the non-expired path for the caller to
    return after its own commit."""
    if order.status == lc.EXPIRED:
        raise order_error(409, "ORDER_EXPIRED", "This order has already expired.")
    if order.status != lc.CONFIRMED:
        return []
    _, final_expired, clock_push = await _advance_payment_clock_locked(db, order, now)
    if final_expired:
        await _commit(db)
        from api.domains.store_orders import notify
        if clock_push:
            await notify.deliver(clock_push)
        raise order_error(409, "ORDER_EXPIRED",
                          "The payment window and grace period ended before that could be done.")
    return clock_push


async def _expire_in_tx(db: AsyncSession, order: StoreOrder, now: datetime, *,
                        stage: str, extra_detail: Optional[dict] = None) -> list[str]:
    """Mutate a locked order to `expired`, release its stock ONCE via its
    items' `reserved_quantity` flags (0 afterwards) and record the event +
    notifications in-session. `_commit` is the caller's."""
    items = await _items(db, order.id)
    await _release_all(db, items)
    from_status = order.status
    order.status = lc.EXPIRED
    order.closed_at = now
    order.expires_at = None
    _clear_payment_clock(order)
    order.updated_at = now
    store_name, buyer_name, count = await _names(db, order)
    detail = {"stage": stage, **(extra_detail or {})}
    return await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=msg.EXPIRED, actor_id=lc.SYSTEM, actor_role=lc.SYSTEM,
        from_status=from_status, to_status=lc.EXPIRED, detail=detail,
    )


async def _expire_locked(db: AsyncSession, order: StoreOrder, now: datetime) -> list[str]:
    """Expire an order already locked by this transaction, and commit."""
    stage = "seller_response" if order.status == lc.SUBMITTED else "buyer_confirmation"
    ids = await _expire_in_tx(db, order, now, stage=stage)
    await _commit(db)
    return ids


async def expire_due(db: AsyncSession, now: Optional[datetime] = None, limit: int = 200) -> list[str]:
    """The sweep: expire lapsed seller-response/buyer-confirmation clocks, and
    advance escrow payment clocks (initial deadline -> resolution + notify,
    resolution end -> final expiry + release stock). Each order is its own
    short transaction re-checked under its row lock, so two replicas or a
    concurrent buyer/seller action cannot double-release or overwrite."""
    now = now or datetime.utcnow()
    ids = list((await db.execute(
        select(StoreOrder.id).where(
            StoreOrder.status.in_(lc.EXPIRABLE),
            StoreOrder.expires_at.is_not(None),
            StoreOrder.expires_at <= now,
        ).order_by(StoreOrder.expires_at).limit(limit)
    )).scalars().all())
    clock_ids = list((await db.execute(
        select(StoreOrder.id).where(
            StoreOrder.status == lc.CONFIRMED,
            or_(
                StoreOrder.expires_at.is_not(None),
                and_(StoreOrder.payment_resolution_until.is_not(None),
                     StoreOrder.payment_resolution_until <= now),
                and_(StoreOrder.payment_resolution_until.is_(None),
                     StoreOrder.payment_deadline_at.is_not(None),
                     StoreOrder.payment_deadline_at <= now),
            ),
        ).order_by(StoreOrder.payment_resolution_until, StoreOrder.payment_deadline_at).limit(limit)
    )).scalars().all())
    seen: set[str] = set()
    push: list[str] = []
    for order_id in [*ids, *clock_ids]:
        if order_id in seen:
            continue
        seen.add(order_id)
        try:
            order = await _lock(db, order_id)
            if order.status in lc.EXPIRABLE:
                if order.expires_at is None or order.expires_at > now:
                    await db.rollback()
                    continue
                push.extend(await _expire_locked(db, order, now))
                continue
            if order.status != lc.CONFIRMED:
                await db.rollback()
                continue
            changed, _, order_push = await _advance_payment_clock_locked(db, order, now)
            if not changed:
                await db.rollback()
                continue
            await _commit(db)
            push.extend(order_push)
        except HTTPException:
            await db.rollback()
        except Exception:  # noqa: BLE001 - one order must not stop the sweep
            logger.exception("[store_orders] could not advance expiry for %s", order_id)
            await db.rollback()
    return push


def _clock_label(value: Optional[datetime]) -> Optional[str]:
    return value.strftime("%d %b %H:%M UTC") if value is not None else None


def _duration_label(minutes: int) -> str:
    if minutes % 60 == 0:
        hours = minutes // 60
        return f"{hours} hour" if hours == 1 else f"{hours} hours"
    return f"{minutes} minutes"


def _remaining_text(seconds: Optional[int]) -> Optional[str]:
    if seconds is None:
        return None
    if seconds < 60:
        return "under 1 min left"
    mins = seconds // 60
    if mins < 60:
        return f"{mins} min left"
    hours, rem = divmod(mins, 60)
    if hours >= 48:
        days, h = divmod(hours, 24)
        return f"{days}d {h}h left"
    return f"{hours}h {rem:02d}m left"


def _payment_deadline_view(order: StoreOrder, payment: Optional[StoreOrderPayment],
                           reports: list[StoreOrderPaymentReport], now: datetime) -> dict:
    """The one payment-deadline state web and Flutter both render. Pure (no
    queries, no clock guesses): durations and labels come from settings and
    stored timestamps; Flutter never invents a deadline locally."""
    arrangement = payment.arrangement if payment else None
    reported_at = _initiated_reported(order, reports)
    release_reported = any(r.kind == lc.SELLER_REPORTED_ESCROW_RELEASE for r in reports)
    ext_count = int(order.payment_extension_count or 0)
    ext_max = settings.store_order_payment_max_extensions
    ext_mins = settings.store_order_payment_extension_minutes
    hold_mins = settings.store_order_payment_hold_minutes
    res_mins = settings.store_order_payment_resolution_minutes

    state = "not_started" if arrangement is None and order.status not in lc.TERMINAL else "not_applicable"
    target = None
    resolution_until = order.payment_resolution_until
    passed_at = order.payment_deadline_passed_at
    external_pending = False
    in_resolution = False

    if arrangement == lc.INDEPENDENT_ESCROW and (reported_at is not None or any(
            r.kind == lc.BUYER_REPORTED_ESCROW_INITIATED for r in reports)):
        external_pending = not release_reported
        state = "external_payment_pending" if external_pending else "escrow_release_reported"
    elif arrangement == lc.INDEPENDENT_ESCROW and order.status == lc.CONFIRMED:
        if resolution_until is not None:
            state = "deadline_passed"
            in_resolution = True
        elif order.payment_deadline_at is not None:
            if order.payment_deadline_at > now:
                state = "counting_down"
                target = order.payment_deadline_at
            else:
                # Missed but worker has not written the transition yet: show
                # the resolution state right away (never a negative countdown).
                state = "deadline_passed"
                in_resolution = True
                passed_at = order.payment_deadline_at
                resolution_until = order.payment_deadline_at + timedelta(minutes=res_mins)
        else:
            # Legacy confirmed order from before columns existed: stays
            # readable, no invented deadline.
            state = "not_started"

    if state == "counting_down":
        target = order.payment_deadline_at
    elif state == "deadline_passed":
        target = resolution_until

    seconds = int((target - now).total_seconds()) if target is not None else None
    if seconds is not None:
        seconds = max(seconds, 0)
    label = {
        "counting_down": "Escrow payment window open",
        "deadline_passed": "Payment window passed - grace period active",
        "external_payment_pending": "Escrow initiation reported - awaiting external confirmation",
        "escrow_release_reported": "Escrow release reported by store (unverified by BROKA)",
        "not_started": "Escrow payment timer has not started yet",
        "not_applicable": ("Direct payment - no escrow timer"
                           if arrangement == lc.DIRECT_TO_SELLER else "No payment timer"),
    }[state]
    return {
        "state": state,
        "label": label,
        "deadline_at": _iso(order.payment_deadline_at if state in ("counting_down", "deadline_passed") else None),
        "deadline_passed_at": _iso(passed_at if in_resolution else None),
        "resolution_until": _iso(resolution_until if in_resolution else None),
        "active_target_at": _iso(target),
        "seconds_remaining": seconds,
        "remaining_text": _remaining_text(seconds) if state in ("counting_down", "deadline_passed") else None,
        "in_resolution": in_resolution,
        "external_confirmation_pending": external_pending,
        "escrow_initiated_reported_at": _iso(reported_at) if reported_at is not None else None,
        "extension_count": ext_count,
        "max_extensions": ext_max,
        "extensions_remaining": max(ext_max - ext_count, 0),
        "extension_minutes": ext_mins,
        "extension_duration_label": _duration_label(ext_mins),
        "initial_window_minutes": hold_mins,
        "resolution_minutes": res_mins,
        "resolution_duration_label": _duration_label(res_mins),
        "initial_window_label": _duration_label(hold_mins),
        "extension_requested_at": _iso(order.payment_extension_requested_at),
    }


def _extension_flags(order: StoreOrder, role: str, payment: Optional[StoreOrderPayment],
                     reports: list[StoreOrderPaymentReport]) -> tuple[bool, bool]:
    ok = (
        order.status == lc.CONFIRMED
        and payment is not None
        and payment.arrangement == lc.INDEPENDENT_ESCROW
        and not reports
        and order.escrow_initiated_reported_at is None
        and int(order.payment_extension_count or 0) < settings.store_order_payment_max_extensions
    )
    return (ok and role == lc.SELLER, ok and role == lc.BUYER)


def _allowed_for(order: StoreOrder, role: str, payment: Optional[StoreOrderPayment],
                 reports: list[StoreOrderPaymentReport]) -> list[str]:
    can_ext, can_req = _extension_flags(order, role, payment, reports)
    return lc.allowed_actions(order.status, role, order.fulfilment,
                              can_extend_payment=can_ext, can_request_extension=can_req)


async def _cancel_payment_nudge_texts(db: AsyncSession, order_id: str, now: datetime) -> None:
    """Cancel still-pending 'pay now' texts once the buyer reported starting
    escrow or an extension moved the deadline (their clock is no longer what
    the text described)."""
    from api.core import notification_outbox as outbox
    from api.models.notification import NotificationDelivery

    nids = select(StoreOrderNotification.id).where(
        StoreOrderNotification.order_id == order_id,
        StoreOrderNotification.kind.in_((msg.SELLER_ACCEPTED, msg.BUYER_CONFIRMED)),
    )
    await db.execute(
        update(NotificationDelivery).where(
            NotificationDelivery.source_kind == outbox.SOURCE_ORDER,
            NotificationDelivery.source_id.in_(nids),
            NotificationDelivery.channel == outbox.SMS,
            NotificationDelivery.status == outbox.PENDING,
        ).values(status=outbox.CANCELLED, failure_category="payment_clock_changed",
                 finished_at=now, updated_at=now)
        .execution_options(synchronize_session=False)
    )


# ── Payment arrangement and reports ───────────────────────────────────────

async def _provider(db: AsyncSession, provider_id: Optional[str]) -> dict:
    """The directory's record for an escrow provider a buyer chose: listed
    (approved or under review) and with an address BROKA accepts as its
    official site. Nothing about the provider comes from the request but
    its id."""
    from api.domains.escrow_directory import catalogue, links, repository, schema

    if not provider_id:
        raise order_error(400, "PAYMENT_PROVIDER_REQUIRED", "Choose one of the escrow providers BROKA lists.")
    records = await catalogue.refresh(lambda: repository.load_stored(db))
    record = next((r for r in records if r.get("id") == provider_id), None)
    if record is None or record.get("status") not in schema.LISTED_STATUSES:
        raise order_error(400, "PAYMENT_PROVIDER_UNKNOWN", "Choose one of the escrow providers BROKA lists.")
    identity = record.get("identity") or {}
    domain = identity.get("canonical_domain") or ""
    url = links.official_url(identity.get("website_url"), domain)
    if not url:
        raise order_error(409, "PAYMENT_PROVIDER_LINK",
                          "BROKA can't confirm this provider's official website right now. "
                          "Choose another, or pay the store directly.")
    return {"id": record["id"], "name": (record.get("display_name") or record["id"])[:80],
            "url": url[:300], "domain": domain[:120]}


async def _payment_rows(db: AsyncSession, order_id: str) -> tuple[Optional[StoreOrderPayment],
                                                                   list[StoreOrderPaymentReport]]:
    payment = (await db.execute(
        select(StoreOrderPayment).where(StoreOrderPayment.order_id == order_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()
    reports = list((await db.execute(
        select(StoreOrderPaymentReport).where(StoreOrderPaymentReport.order_id == order_id)
        .order_by(StoreOrderPaymentReport.created_at)
    )).scalars().all())
    return payment, reports


@_conflict_safe
async def choose_payment(db: AsyncSession, order_id: str, user_id: str, arrangement: str,
                         provider_id: Optional[str]) -> tuple[StoreOrder, str, list[str]]:
    """The buyer says how they will pay. Choosing an escrow provider is a
    choice, not a payment: nothing about the order's progress changes."""
    require_enabled()
    if arrangement not in lc.ARRANGEMENTS:
        raise order_error(400, "PAYMENT_ARRANGEMENT_INVALID", "Choose direct payment or an escrow provider.")
    order = await _lock(db, order_id)
    role = await _role(db, order, user_id)
    if role != lc.BUYER:
        raise order_error(403, "PAYMENT_ARRANGEMENT_FORBIDDEN", "Only the buyer chooses how to pay.")
    now = datetime.utcnow()
    clock_push = await _advance_payment_clock_or_expire(db, order, now)
    provider = await _provider(db, provider_id) if arrangement == lc.INDEPENDENT_ESCROW else None
    if order.status not in lc.ARRANGEMENT_SELECTABLE:
        raise order_error(409, "PAYMENT_ARRANGEMENT_CLOSED", "This order has ended; there is nothing to pay.")
    payment, reports = await _payment_rows(db, order.id)
    if reports:
        raise order_error(409, "PAYMENT_ARRANGEMENT_LOCKED",
                          "A payment has already been reported on this order, so how it is paid can't change.")
    if payment is None:
        payment = StoreOrderPayment(id=_uuid(), order_id=order.id, selected_at=now)
        db.add(payment)
    payment.arrangement = arrangement
    payment.provider_id = provider["id"] if provider else None
    payment.provider_name = provider["name"] if provider else None
    payment.provider_url = provider["url"] if provider else None
    payment.provider_domain = provider["domain"] if provider else None
    payment.selected_by = user_id
    payment.selected_by_role = role
    payment.updated_at = now
    order.updated_at = now
    cleared_deadline = False
    prev_deadline = order.payment_deadline_at
    if arrangement == lc.DIRECT_TO_SELLER:
        # Direct payment never runs an escrow countdown: clear any running
        # clock or grace period. Stock stays reserved under the normal
        # lifecycle and existing payment-reporting actions apply.
        cleared_deadline = prev_deadline is not None or order.payment_resolution_until is not None
        _clear_payment_clock(order)
        await _cancel_payment_nudge_texts(db, order.id, now)
        if order.status == lc.CONFIRMED:
            order.expires_at = None
    elif order.status == lc.CONFIRMED:
        if order.expires_at is not None:
            order.expires_at = None
        # First time escrow is chosen after acceptance starts the configured
        # window; re-picking a provider while one runs leaves it untouched.
        _start_payment_clock(order, payment, now)
    await db.flush()
    store_name, buyer_name, count = await _names(db, order)
    ids = await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=msg.PAYMENT_ARRANGEMENT_SELECTED, actor_id=user_id, actor_role=role,
        from_status=order.status, to_status=order.status,
        detail={"arrangement": arrangement,
                **({"provider_id": provider["id"], "provider_name": provider["name"]} if provider else {}),
                **({"payment_deadline_at": _iso(order.payment_deadline_at)} if order.payment_deadline_at else {}),
                **({"cleared_escrow_deadline": True, "previous_deadline_at": _iso(prev_deadline)}
                   if cleared_deadline else {})},
    )
    await _commit(db)
    return order, role, list(dict.fromkeys([*clock_push, *ids]))


@_conflict_safe
async def report_payment(db: AsyncSession, order_id: str, user_id: str, kind: str,
                         reference: Optional[str], note: Optional[str]) -> tuple[StoreOrder, str, list[str]]:
    """Record what the buyer or the store says happened with the money.
    Recorded as said, labelled as reported, and never moves the order."""
    require_enabled()
    ref = clean_text(reference, 64)
    if ref is not None and not _PAYMENT_REFERENCE.match(ref):
        raise order_error(400, "PAYMENT_REFERENCE_INVALID",
                          "A reference can use letters, numbers, spaces and . _ / # : - only.")
    note_text = clean_text(note, 300)
    order = await _lock(db, order_id)
    role = await _role(db, order, user_id)
    now = datetime.utcnow()
    clock_push = await _advance_payment_clock_or_expire(db, order, now)
    payment, reports = await _payment_rows(db, order.id)
    try:
        spec = lc.check_report(kind, role=role, status=order.status,
                               arrangement=payment.arrangement if payment else None)
    except lc.TransitionError as exc:
        raise _transition_error(exc)
    if any(r.kind == kind for r in reports):
        raise order_error(409, "PAYMENT_ALREADY_REPORTED", "That has already been reported on this order.")
    if payment is None:
        # Only a store confirming a direct payment gets here without an
        # arrangement (lifecycle.check_report): it is one, so say so.
        payment = StoreOrderPayment(
            id=_uuid(), order_id=order.id, arrangement=lc.DIRECT_TO_SELLER,
            selected_by=user_id, selected_by_role=role, selected_at=now, updated_at=now,
        )
        db.add(payment)
        await db.flush()
    db.add(StoreOrderPaymentReport(
        id=_uuid(), order_id=order.id, kind=spec.kind, actor_id=user_id, actor_role=role,
        arrangement=payment.arrangement, provider_id=payment.provider_id,
        reference=ref, note=note_text, created_at=now,
    ))
    order.updated_at = now
    try:
        # The unique (order, kind) index is the real guard against the same
        # report twice at once; the check above is only the fast answer.
        await db.flush()
    except IntegrityError:
        await db.rollback()
        raise order_error(409, "PAYMENT_ALREADY_REPORTED", "That has already been reported on this order.")
    if kind == lc.BUYER_REPORTED_ESCROW_INITIATED:
        # Buyer's word that external escrow started: stops the initiation
        # countdown (and grace countdown) permanently so the expiry worker can
        # NEVER cancel on the payment timer while external payment is pending.
        # Stock stays reserved. NOT a verified payment (see detail below).
        order.escrow_initiated_reported_at = now
    _clear_payment_clock(order)
    if order.status == lc.CONFIRMED and order.expires_at is not None:
        order.expires_at = None
    await _cancel_payment_nudge_texts(db, order.id, now)
    store_name, buyer_name, count = await _names(db, order)
    ids = await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=msg.PAYMENT_REPORTED, actor_id=user_id, actor_role=role,
        from_status=order.status, to_status=order.status,
        # The kind and its label only: the reference and the note stay on
        # the report row, out of the shared event history.
        detail={"report_kind": spec.kind, "label": spec.label, "verified": False},
    )
    await _commit(db)
    return order, role, list(dict.fromkeys([*clock_push, *ids]))


@_conflict_safe
async def request_payment_extension(db: AsyncSession, *, order_id: str, user_id: str,
                                    note: Optional[str] = None) -> tuple[StoreOrder, str, list[str]]:
    """The buyer asks for more payment time from the order conversation.
    Records the request, notifies the seller (whose card offers the approve
    button) and never changes the deadline itself - only the store extends."""
    require_enabled()
    order = await _lock(db, order_id)
    role = await _role(db, order, user_id)
    if role != lc.BUYER:
        raise order_error(403, "PAYMENT_EXTENSION_FORBIDDEN", "Only the buyer asks for more payment time.")
    now = datetime.utcnow()
    clock_push = await _advance_payment_clock_or_expire(db, order, now)
    payment, reports = await _payment_rows(db, order.id)
    if order.status != lc.CONFIRMED:
        raise order_error(409, "PAYMENT_EXTENSION_CLOSED",
                          "Extra payment time can only be requested on an open, confirmed order.")
    if payment is None or payment.arrangement != lc.INDEPENDENT_ESCROW:
        raise order_error(400, "PAYMENT_EXTENSION_ARRANGEMENT",
                          "Payment extensions apply only to independent escrow orders.")
    if reports or order.escrow_initiated_reported_at is not None:
        raise order_error(409, "PAYMENT_EXTENSION_CLOSED",
                          "Escrow payment was already reported as started; the countdown has stopped.")
    if int(order.payment_extension_count or 0) >= settings.store_order_payment_max_extensions:
        raise order_error(409, "PAYMENT_EXTENSION_LIMIT",
                          f"This order has used all {settings.store_order_payment_max_extensions} "
                          "allowed payment extensions.")
    text_note = clean_text(note, 300) if note else None
    order.payment_extension_requested_at = now
    order.updated_at = now
    store_name, buyer_name, count = await _names(db, order)
    ids = await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=msg.PAYMENT_EXTENSION_REQUESTED, actor_id=user_id, actor_role=role,
        from_status=order.status, to_status=order.status,
        detail={"extension_count": int(order.payment_extension_count or 0),
                **({"note": text_note} if text_note else {})},
    )
    await _commit(db)
    return order, role, list(dict.fromkeys([*clock_push, *ids]))


@_conflict_safe
async def approve_payment_extension(db: AsyncSession, *, order_id: str, user_id: str) -> tuple[StoreOrder, str, list[str]]:
    """The store grants one configured extension of the payment deadline.

    Serialized on the order row lock: whichever of extension, expiry or
    initiation-report wins the lock is re-checked first, so an extension can
    never resurrect an order whose grace period already expired under
    another worker, and stock is never touched by an extension."""
    require_enabled()
    order = await _lock(db, order_id)
    role = await _role(db, order, user_id)
    if role != lc.SELLER:
        # A buyer can never extend their own deadline.
        raise order_error(403, "PAYMENT_EXTENSION_FORBIDDEN",
                          "Only the store can approve more payment time.")
    now = datetime.utcnow()
    clock_push = await _advance_payment_clock_or_expire(db, order, now)
    payment, reports = await _payment_rows(db, order.id)
    if order.status != lc.CONFIRMED:
        raise order_error(409, "PAYMENT_EXTENSION_CLOSED",
                          "Extensions can't be granted on cancelled, completed or closed orders.")
    if payment is None or payment.arrangement != lc.INDEPENDENT_ESCROW:
        raise order_error(400, "PAYMENT_EXTENSION_ARRANGEMENT",
                          "Extensions apply only to independent escrow orders, not direct payment.")
    if reports or order.escrow_initiated_reported_at is not None:
        raise order_error(409, "PAYMENT_EXTENSION_CLOSED",
                          "The buyer already reported starting external escrow, so there is no countdown to extend.")
    prev_count = int(order.payment_extension_count or 0)
    if prev_count >= settings.store_order_payment_max_extensions:
        raise order_error(409, "PAYMENT_EXTENSION_LIMIT",
                          f"Maximum payment extensions reached ({settings.store_order_payment_max_extensions}).")

    prev_deadline = order.payment_deadline_at
    # Add the configured duration to the current deadline; if it already
    # passed (during grace), add to now so the buyer gets the full extension.
    base = prev_deadline if prev_deadline is not None and prev_deadline > now else now
    new_deadline = base + timedelta(minutes=settings.store_order_payment_extension_minutes)
    order.payment_deadline_at = new_deadline
    order.payment_deadline_passed_at = None
    order.payment_resolution_until = None
    order.payment_extension_requested_at = None
    order.payment_extension_count = prev_count + 1
    order.expires_at = None
    order.updated_at = now
    await _cancel_payment_nudge_texts(db, order.id, now)

    store_name, buyer_name, count = await _names(db, order)
    ids = await _record(
        db, order, store_name=store_name, buyer_name=buyer_name, item_count=count,
        kind=msg.PAYMENT_EXTENDED, actor_id=user_id, actor_role=lc.SELLER,
        from_status=order.status, to_status=order.status,
        detail={
            "previous_deadline_at": _iso(prev_deadline),
            "deadline_at": _iso(new_deadline),
            "previous_deadline_label": _clock_label(prev_deadline) or "now",
            "deadline_label": _clock_label(new_deadline),
            "extension_count": prev_count + 1,
            "max_extensions": settings.store_order_payment_max_extensions,
            "extension_minutes": settings.store_order_payment_extension_minutes,
        },
    )
    await _commit(db)
    if clock_push:
        ids = list(dict.fromkeys([*clock_push, *ids]))
    return order, role, ids


async def chat_cards_by_ids(db: AsyncSession, *, ids: Iterable[str],
                            caller_id: str) -> dict[str, dict]:
    """Batched compact order cards for a chat thread's visible order_request
    bubbles, replacing one GET /orders/{id} per card (N+1 requests).

    Authorization per order matches `get_for` / `_role` exactly: caller must
    be the buyer, or the owner of the store that owns the order (checked in
    ONE batched Store query). Unknown or unauthorized ids are simply absent
    from the result. `chat_cards_for` then fetches items, payments, reports
    and assets in fixed batched queries per (store, buyer) group - never per
    order."""
    clean_ids = list(dict.fromkeys(str(i).strip() for i in ids if str(i or "").strip()))[:50]
    if not clean_ids:
        return {}
    rows = (await db.execute(
        select(StoreOrder).where(StoreOrder.id.in_(clean_ids))
        .execution_options(populate_existing=True)
    )).scalars().all()
    candidates = [o for o in rows if o.buyer_id == caller_id or o.seller_id == caller_id]
    if not candidates:
        return {}
    store_ids = sorted({o.store_id for o in candidates})
    stores = {st.id: st for st in (await db.execute(
        select(Store).where(Store.id.in_(store_ids))
    )).scalars().all()}
    by_id = {}
    groups: dict[tuple[str, str, str], list[StoreOrder]] = {}
    for o in rows:
        st = stores.get(o.store_id)
        if st is None:
            continue
        if o.buyer_id == caller_id:
            role = lc.BUYER
        elif o.seller_id == caller_id and st.owner_id == caller_id:
            role = lc.SELLER
        else:
            continue
        by_id[o.id] = o
        groups.setdefault((o.store_id, o.buyer_id, role), []).append(o)
    if not by_id:
        return {}
    buyer_ids = sorted({o.buyer_id for o in by_id.values()})
    names = dict((await db.execute(
        select(User.id, User.name).where(User.id.in_(buyer_ids))
    )).all()) if buyer_ids else {}
    grouped_cards: dict[str, dict] = {}
    for (store_id, buyer_id, role), group_orders in groups.items():
        part = await chat_cards_for(db, group_orders, role, store=stores[store_id],
                                    buyer_name=names.get(buyer_id))
        grouped_cards.update(part)
    # Return in the caller's requested order.
    return {oid: grouped_cards[oid] for oid in clean_ids if oid in grouped_cards}


# ── What each side sees ───────────────────────────────────────────────────

def _expiry_stage(order: StoreOrder) -> Optional[str]:
    if order.status == lc.SUBMITTED:
        return "seller_response"
    if order.status in lc.AWAITING_BUYER:
        return "buyer_confirmation"
    return None


def _payment_view(order: StoreOrder, role: str, payment: Optional[StoreOrderPayment],
                  reports: list[StoreOrderPaymentReport]) -> dict:
    arrangement = payment.arrangement if payment else None
    reported = {r.kind for r in reports}
    allowed_reports = []
    for kind in lc.REPORT_KINDS:
        if kind in reported:
            continue
        try:
            lc.check_report(kind, role=role, status=order.status, arrangement=arrangement)
        except lc.TransitionError:
            continue
        allowed_reports.append(kind)
    return {
        "arrangement": arrangement,
        "arrangement_label": lc.ARRANGEMENT_LABELS.get(arrangement or "") if arrangement else None,
        "provider": ({
            "id": payment.provider_id, "name": payment.provider_name,
            "url": payment.provider_url, "domain": payment.provider_domain,
            "independent": True, "notice": lc.ESCROW_PROVIDER_NOTICE,
        } if payment and payment.provider_id else None),
        "selected_at": _iso(payment.selected_at) if payment else None,
        "reports": [{
            "kind": r.kind,
            "label": lc.REPORT_KINDS[r.kind].label if r.kind in lc.REPORT_KINDS else r.kind,
            "actor_role": r.actor_role,
            "reference": r.reference,
            "note": r.note,
            "created_at": _iso(r.created_at),
            "verified": False,
        } for r in reports],
        "summary": lc.payment_summary(arrangement, reported, payment.provider_name if payment else None),
        "deadline": _payment_deadline_view(order, payment, reports, datetime.utcnow()),
        "can_choose": role == lc.BUYER and order.status in lc.ARRANGEMENT_SELECTABLE and not reports,
        "allowed_reports": allowed_reports,
        "notice": lc.PAYMENT_NOTICE,
    }


def _item_view(item: StoreOrderItem, assets: dict, role: str,
               counted: Optional[inventory.Inventory]) -> dict:
    from api.domains.media.service import asset_urls

    q, p = _current_offer(item)
    if item.final_quantity is not None:
        q, p = int(item.final_quantity), int(item.final_unit_price_minor or p)
    view = {
        "id": item.id,
        "listing_id": item.listing_id,
        "name": item.name,
        "price_unit": item.price_unit,
        "image": asset_urls(assets.get(item.image_asset_id)) if item.image_asset_id else None,
        "requested_quantity": item.requested_quantity,
        "requested_unit_price_minor": item.requested_unit_price_minor,
        "requested_line_total_minor": pricing.line_total(item.requested_quantity, item.requested_unit_price_minor),
        "proposed_quantity": item.proposed_quantity,
        "proposed_unit_price_minor": item.proposed_unit_price_minor,
        "final_quantity": item.final_quantity,
        "final_unit_price_minor": item.final_unit_price_minor,
        "quantity": q,
        "unit_price_minor": p,
        "line_total_minor": pricing.line_total(q, p),
        "changed": item.proposed_quantity is not None and (
            item.proposed_quantity != item.requested_quantity
            or item.proposed_unit_price_minor != item.requested_unit_price_minor),
        "removed": q == 0,
    }
    if role == lc.SELLER:
        # The shared count (listings/inventory.py), counted by the seller or
        # not: "free to order" is what the next acceptance - or a chat deal
        # - may take, with units in chat deals taken off as well as other
        # orders' reservations. On hand only where the seller counts it.
        stocked = bool(counted is not None and counted.stocked)
        tracked = stocked and counted.tracked
        view.update({
            "stock_tracked": tracked,
            "stock_on_hand": counted.on_hand if tracked else None,
            "stock_available": counted.available if stocked else None,
            "stock_committed_to_deals": counted.committed_to_deals if stocked else None,
            "reserved_quantity": int(item.reserved_quantity or 0),
            "stock_state": item.stock_state,
        })
    return view


def _event_view(e: StoreOrderEvent) -> dict:
    try:
        detail = json.loads(e.detail) if e.detail else None
    except (TypeError, ValueError):
        detail = None
    return {
        "id": e.id,
        "kind": e.kind,
        "label": msg.EVENT_LABELS.get(e.kind, e.kind.replace("_", " ").capitalize()),
        "actor_role": e.actor_role,
        "from_status": e.from_status,
        "to_status": e.to_status,
        "revision": e.revision,
        "detail": detail,
        "created_at": _iso(e.created_at),
    }


async def view(db: AsyncSession, order: StoreOrder, role: str) -> dict:
    """The order as `role` sees it. Contact details are the buyer's own and
    the store owner's to see; nothing here is ever public."""
    from api.domains.media.service import load_assets
    from api.domains.stores.service import store_link

    items = await _items(db, order.id)
    store = await db.get(Store, order.store_id)
    payment, reports = await _payment_rows(db, order.id)
    events = (await db.execute(
        select(StoreOrderEvent).where(StoreOrderEvent.order_id == order.id)
        .order_by(StoreOrderEvent.created_at, StoreOrderEvent.id)
    )).scalars().all()
    assets = await load_assets(db, {i.image_asset_id for i in items if i.image_asset_id})
    # The store's view counts each product's stock; the buyer's has none.
    counted = (await inventory.counts(db, (await _listings_for(db, items)).values())
               if role == lc.SELLER else {})
    now = datetime.utcnow()
    show_expiry = order.expires_at is not None and order.status in lc.EXPIRABLE
    expires_in = (int((order.expires_at - now).total_seconds()) if show_expiry else None)
    out = {
        "id": order.id,
        "reference": order.reference,
        "role": role,
        "status": order.status,
        "status_label": lc.status_label(order.status, role),
        "open": order.status in lc.OPEN,
        "store": {
            "id": order.store_id,
            "name": store.name if store else None,
            "slug": store.slug if store else None,
            "url": store_link(store.slug) if store else None,
        },
        "currency": order.currency,
        "items": [_item_view(i, assets, role, counted.get(i.listing_id)) for i in items],
        "totals": {
            "requested_subtotal_minor": order.requested_subtotal_minor,
            "seller_subtotal_minor": order.seller_subtotal_minor,
            "delivery_fee_minor": order.delivery_fee_minor,
            "total_minor": order.total_minor,
            # The figure to show: the store's offer once it has answered,
            # what the buyer asked for until then.
            "display_total_minor": (order.total_minor if order.total_minor is not None
                                    else order.requested_subtotal_minor),
            "final": order.buyer_confirmed_at is not None,
        },
        "fulfilment": {
            "method": order.fulfilment,
            "requested_method": order.requested_fulfilment,
            "address": order.delivery_address,
            "contact_phone": order.contact_phone,
            "note": order.fulfilment_note,
            "dispatch_note": order.dispatch_note,
        },
        "buyer_note": order.buyer_note,
        "seller_note": order.seller_note,
        "decline_reason": order.decline_reason,
        "decline_reason_code": order.decline_reason_code,
        "cancel_reason": order.cancel_reason,
        "cancelled_by": order.cancelled_by,
        "problem": ({"note": order.problem_note, "reported_at": _iso(order.problem_reported_at)}
                    if order.problem_reported_at else None),
        "revision": order.revision,
        "expires_at": _iso(order.expires_at) if show_expiry else None,
        "expires_in_seconds": max(expires_in, 0) if expires_in is not None else None,
        "expiry_stage": _expiry_stage(order),
        "allowed_actions": _allowed_for(order, role, payment, reports),
        "payment": _payment_view(order, role, payment, reports),
        "events": [_event_view(e) for e in events],
        "created_at": _iso(order.created_at),
        "updated_at": _iso(order.updated_at),
        "seller_responded_at": _iso(order.seller_responded_at),
        "buyer_confirmed_at": _iso(order.buyer_confirmed_at),
        "handed_over_at": _iso(order.handed_over_at),
        "completed_at": _iso(order.completed_at),
    }
    if role == lc.SELLER:
        buyer = await db.get(User, order.buyer_id)
        campaign_title = None
        if order.campaign_id:
            from api.models.marketing import MarketingCampaign
            campaign_title = (await db.execute(
                select(MarketingCampaign.title).where(MarketingCampaign.id == order.campaign_id)
            )).scalar_one_or_none()
        # The id is the store's conversation key with this buyer (the
        # website's workspace links the order to it) - not a contact detail.
        out["buyer"] = {"id": order.buyer_id, "name": buyer.name if buyer else None,
                        "phone_verified": bool(buyer and buyer.phone_verified)}
        out["attribution"] = {
            "surface": order.source_surface,
            "source": order.source_channel,
            "campaign": {"id": order.campaign_id, "title": campaign_title} if order.campaign_id else None,
        }
    out["buyer_name"] = out["buyer"]["name"] if out.get("buyer") else (await db.get(User, order.buyer_id)).name
    out["chat_url"] = chat_thread_path(store_slug=store.slug if store else None,
                                       store_id=order.store_id, buyer_id=order.buyer_id,
                                       role=role, order_id=order.id)
    return out


_SUMMARY_ITEMS = 3


def waiting_on(status: str) -> Optional[str]:
    """Whose move it is, by the store's own groups (lifecycle.SELLER_GROUPS):
    "seller" for a new request or a confirmed order to prepare, "buyer" for an
    offer to confirm or a reported delivery to confirm, None while it is on
    its way, or once it has ended."""
    if status in lc.SELLER_GROUPS["needs_action"]:
        return lc.SELLER
    if status in lc.SELLER_GROUPS["awaiting_buyer"]:
        return lc.BUYER
    return None


def _summary(order: StoreOrder, role: str, *, item_count: int, item_names: list[str],
             item_listing_ids: Optional[list[str]] = None,
             store: Optional[Store], buyer_name: Optional[str],
             payment: Optional[StoreOrderPayment] = None,
             reports: Optional[list[StoreOrderPaymentReport]] = None) -> dict:
    reports = reports or []
    dl = _payment_deadline_view(order, payment, reports, datetime.utcnow())
    needs = set(_allowed_for(order, role, payment, reports)) - {"cancel", "report_problem"}
    out = {
        "id": order.id,
        "reference": order.reference,
        "buyer_id": order.buyer_id,
        "listing_ids": list(item_listing_ids or []),
        "status": order.status,
        "status_label": lc.status_label(order.status, role),
        "open": order.status in lc.OPEN,
        "needs_action": bool(needs),
        "waiting_on": waiting_on(order.status),
        "item_count": item_count,
        "first_item": item_names[0] if item_names else None,
        "item_names": item_names[:_SUMMARY_ITEMS],
        "currency": order.currency,
        "total_minor": order.total_minor if order.total_minor is not None else order.requested_subtotal_minor,
        "final": order.buyer_confirmed_at is not None,
        "fulfilment": order.fulfilment,
        "created_at": _iso(order.created_at),
        "updated_at": _iso(order.updated_at),
        "expires_at": _iso(order.expires_at) if order.status in lc.EXPIRABLE else None,
        "payment_arrangement": payment.arrangement if payment else None,
        "payment_deadline_state": dl["state"],
        "payment_deadline_at": dl["active_target_at"],
        "payment_deadline_label": dl["label"],
        "store": {"id": order.store_id, "name": store.name if store else None,
                  "slug": store.slug if store else None},
    }
    if role == lc.SELLER:
        out["buyer_name"] = buyer_name
        out["problem_reported"] = order.problem_reported_at is not None
    return out


async def _summaries(db: AsyncSession, orders: list[StoreOrder], role: str) -> list[dict]:
    if not orders:
        return []
    ids = [o.id for o in orders]
    counts = dict((await db.execute(
        select(StoreOrderItem.order_id, func.count(StoreOrderItem.id))
        .where(StoreOrderItem.order_id.in_(ids)).group_by(StoreOrderItem.order_id)
    )).all())
    # The first few products by position, so a list can say what each order
    # is for without opening it.
    names: dict[str, list[str]] = {}
    listing_ids_by_order: dict[str, list[str]] = {}
    for order_id, name, listing_id in (await db.execute(
        select(StoreOrderItem.order_id, StoreOrderItem.name, StoreOrderItem.listing_id)
        .where(StoreOrderItem.order_id.in_(ids))
        .order_by(StoreOrderItem.order_id, StoreOrderItem.position)
    )).all():
        # Listing ids cover every line so an item listed on a multi-item
        # order still matches its listing thread; names stay the first few.
        if len(names.get(order_id, [])) < _SUMMARY_ITEMS:
            names.setdefault(order_id, []).append(name)
        if listing_id:
            listing_ids_by_order.setdefault(order_id, [])
            if listing_id not in listing_ids_by_order[order_id]:
                listing_ids_by_order[order_id].append(listing_id)
    stores = {s.id: s for s in (await db.execute(
        select(Store).where(Store.id.in_(sorted({o.store_id for o in orders})))
    )).scalars().all()}
    buyers: dict[str, str] = {}
    if role == lc.SELLER:
        buyers = dict((await db.execute(
            select(User.id, User.name).where(User.id.in_(sorted({o.buyer_id for o in orders})))
        )).all())
    pays = {p.order_id: p for p in (await db.execute(
        select(StoreOrderPayment).where(StoreOrderPayment.order_id.in_(ids))
    )).scalars().all()}
    reps_by_order: dict[str, list] = {}
    for r in (await db.execute(
        select(StoreOrderPaymentReport).where(StoreOrderPaymentReport.order_id.in_(ids))
    )).scalars().all():
        reps_by_order.setdefault(r.order_id, []).append(r)
    return [
        _summary(o, role, item_count=int(counts.get(o.id, 0)), item_names=names.get(o.id, []),
                 item_listing_ids=listing_ids_by_order.get(o.id, []),
                 store=stores.get(o.store_id), buyer_name=buyers.get(o.buyer_id),
                 payment=pays.get(o.id), reports=reps_by_order.get(o.id, []))
        for o in orders
    ]


async def list_for_buyer(db: AsyncSession, buyer_id: str, *, scope: str = "all",
                         limit: int = 20, offset: int = 0) -> dict:
    q = select(StoreOrder).where(StoreOrder.buyer_id == buyer_id)
    if scope == "open":
        q = q.where(StoreOrder.status.in_(lc.OPEN))
    elif scope == "closed":
        q = q.where(StoreOrder.status.in_(lc.TERMINAL))
    total = (await db.execute(select(func.count()).select_from(q.subquery()))).scalar_one()
    rows = (await db.execute(
        q.order_by(StoreOrder.updated_at.desc(), StoreOrder.id)
        .offset(offset).limit(max(1, min(limit, _PAGE_MAX)))
    )).scalars().all()
    return {"items": await _summaries(db, list(rows), lc.BUYER), "total": int(total or 0)}


def chat_thread_path(*, store_slug: Optional[str], store_id: str, buyer_id: str,
                     role: str, order_id: str, reference: str = "") -> str:
    """Where a notification or order card belongs: the conversation with
    this store (buyer or seller side), focused on this order's card."""
    from urllib.parse import urlencode
    if role == lc.SELLER:
        return "/store/seller/messages?" + urlencode({
            "store": store_id, "buyer": buyer_id, "order": order_id})
    if store_slug:
        return f"/store/{store_slug}/messages?" + urlencode({"order": order_id})
    return f"/store/order/{reference or order_id}"


async def chat_cards_for(db: AsyncSession, orders: list[StoreOrder], role: str, *,
                         store: Store, buyer_name: Optional[str]) -> dict[str, dict]:
    """Compact order views for cards rendered inside a chat thread.

    Same field names and shapes as `view()` for everything a card renders
    (items, totals, fulfilment, payment, allowed_actions, status...), with
    batched queries (items/payments/reports/assets in 4 queries total, not
    N+1 on every 20-second thread poll)."""
    if not orders:
        return {}
    ids = [o.id for o in orders]
    items_all = list((await db.execute(
        select(StoreOrderItem).where(StoreOrderItem.order_id.in_(ids))
        .order_by(StoreOrderItem.position).execution_options(populate_existing=True)
    )).scalars().all())
    pays = {p.order_id: p for p in (await db.execute(
        select(StoreOrderPayment).where(StoreOrderPayment.order_id.in_(ids))
        .execution_options(populate_existing=True)
    )).scalars().all()}
    reps_by_order: dict[str, list] = {}
    for r in (await db.execute(
        select(StoreOrderPaymentReport).where(StoreOrderPaymentReport.order_id.in_(ids))
        .order_by(StoreOrderPaymentReport.created_at)
    )).scalars().all():
        reps_by_order.setdefault(r.order_id, []).append(r)
    items_by_order: dict[str, list] = {}
    for i in items_all:
        items_by_order.setdefault(i.order_id, []).append(i)

    from api.domains.media.service import load_assets
    assets = await load_assets(db, {i.image_asset_id for i in items_all if i.image_asset_id})
    now = datetime.utcnow()
    out: dict[str, dict] = {}
    for o in orders:
        items = items_by_order.get(o.id, [])
        payment = pays.get(o.id)
        reports = reps_by_order.get(o.id, [])
        show_expiry = o.expires_at is not None and o.status in lc.EXPIRABLE
        expires_in = int((o.expires_at - now).total_seconds()) if show_expiry else None
        out[o.id] = {
            "id": o.id,
            "reference": o.reference,
            "role": role,
            "status": o.status,
            "status_label": lc.status_label(o.status, role),
            "open": o.status in lc.OPEN,
            "store": {"id": store.id, "name": store.name, "slug": store.slug},
            "currency": o.currency,
            "items": [_item_view(i, assets, role, None) for i in items],
            "totals": {
                "requested_subtotal_minor": o.requested_subtotal_minor,
                "seller_subtotal_minor": o.seller_subtotal_minor,
                "delivery_fee_minor": o.delivery_fee_minor,
                "total_minor": o.total_minor,
                "display_total_minor": (o.total_minor if o.total_minor is not None
                                        else o.requested_subtotal_minor),
                "final": o.buyer_confirmed_at is not None,
            },
            "fulfilment": {
                "method": o.fulfilment,
                "requested_method": o.requested_fulfilment,
                "address": o.delivery_address,
                "contact_phone": o.contact_phone,
                "note": o.fulfilment_note,
                "dispatch_note": o.dispatch_note,
            },
            "buyer_note": o.buyer_note,
            "seller_note": o.seller_note,
            "decline_reason": o.decline_reason,
            "decline_reason_code": o.decline_reason_code,
            "cancel_reason": o.cancel_reason,
            "revision": o.revision,
            "expires_at": _iso(o.expires_at) if show_expiry else None,
            "expires_in_seconds": max(expires_in, 0) if expires_in is not None else None,
            "expiry_stage": _expiry_stage(o),
            "allowed_actions": _allowed_for(o, role, payment, reports),
            "payment": _payment_view(o, role, payment, reports),
            "events": [],
            "created_at": _iso(o.created_at),
            "updated_at": _iso(o.updated_at),
            "buyer_confirmed_at": _iso(o.buyer_confirmed_at),
            "buyer": {"id": o.buyer_id, "name": buyer_name},
            "buyer_name": buyer_name,
            "chat_url": chat_thread_path(store_slug=store.slug, store_id=store.id,
                                         buyer_id=o.buyer_id, role=role, order_id=o.id),
        }
    return out


_TIMELINE_ORDERS = 20
_TIMELINE_EVENTS = 100


async def conversation_timeline(db: AsyncSession, *, store_id: str, caller_id: str,
                                buyer_id: Optional[str] = None, include_cards: bool = False) -> dict:
    """The steps of a buyer's orders with a store, for their conversation.

    The store conversation is the order's conversation: one thread per store
    and buyer (negotiate's store threads), and these are its orders' events
    to show between the messages - acceptance, changes, dispatch,
    completion. For the buyer themselves (`buyer_id` omitted or their own)
    or the store's owner naming the buyer; anyone else gets 404, as for an
    order. Labels, references and times only: what anyone typed stays on the
    order page. With include_cards (web chat cards), also embeds `cards` -
    the viewer's own order views, only ever for a party of those orders."""
    store = await db.get(Store, store_id)
    if store is None or store.deleted_at is not None:
        raise order_error(404, "STORE_NOT_FOUND", "Store not found")
    if buyer_id is None or buyer_id == caller_id:
        role, buyer = lc.BUYER, caller_id
    elif store.owner_id == caller_id:
        role, buyer = lc.SELLER, buyer_id
    else:
        raise order_error(404, "ORDER_NOT_FOUND", "Order not found")
    if role == lc.BUYER and store.owner_id == caller_id:
        # The owner looking at their own store without naming a customer.
        return {"items": [], "orders": [], **({"cards": {}} if include_cards else {})}
    orders = (await db.execute(
        select(StoreOrder).where(StoreOrder.store_id == store.id, StoreOrder.buyer_id == buyer)
        .order_by(StoreOrder.created_at.desc()).limit(_TIMELINE_ORDERS)
        .execution_options(populate_existing=True)
    )).scalars().all()
    if not orders:
        return {"items": [], "orders": [], **({"cards": {}} if include_cards else {})}
    by_id = {o.id: o for o in orders}
    events = (await db.execute(
        select(StoreOrderEvent).where(StoreOrderEvent.order_id.in_(list(by_id)),
                                      StoreOrderEvent.kind.in_(list(msg.TIMELINE_LABELS)))
        .order_by(StoreOrderEvent.created_at.desc(), StoreOrderEvent.id).limit(_TIMELINE_EVENTS)
    )).scalars().all()
    items = []
    for e in reversed(events):
        order = by_id[e.order_id]
        items.append({
            "id": e.id,
            "order_id": order.id,
            "reference": order.reference,
            "kind": e.kind,
            "label": msg.timeline_label(e.kind, role),
            "to_status": e.to_status,
            "created_at": _iso(e.created_at),
        })
    buyer_row = await db.get(User, buyer) if role == lc.SELLER else None
    b_name = buyer_row.name if buyer_row is not None else None
    cards = (await chat_cards_for(db, list(orders), role, store=store, buyer_name=b_name)
             if include_cards else {})
    return {
        "items": items,
        "orders": [{"id": o.id, "reference": o.reference, "status": o.status,
                    "status_label": lc.status_label(o.status, role), "open": o.status in lc.OPEN}
                   for o in orders],
        **({"cards": cards} if include_cards else {}),
    }


_SORTS = {
    "newest": (StoreOrder.created_at.desc(), StoreOrder.id),
    "oldest": (StoreOrder.created_at.asc(), StoreOrder.id),
    "updated": (StoreOrder.updated_at.desc(), StoreOrder.id),
    "value_high": (func.coalesce(StoreOrder.total_minor, StoreOrder.requested_subtotal_minor).desc(), StoreOrder.id),
    "value_low": (func.coalesce(StoreOrder.total_minor, StoreOrder.requested_subtotal_minor).asc(), StoreOrder.id),
    # Soonest deadline first; orders without one after them.
    "expiring": (StoreOrder.expires_at.is_(None), StoreOrder.expires_at.asc(), StoreOrder.id),
}


def received_between(created_from: Optional[datetime], created_to: Optional[datetime]) -> list:
    """The orders received in [created_from, created_to): the dashboard's date
    filter (today, yesterday, the last 7 or 30 days, a range). The bounds come
    from the phone as instants with its own offset - "today" is the owner's
    day - and are compared as naive UTC, as every DateTime here is stored."""
    from api.core.timeutil import to_naive_utc

    start = to_naive_utc(created_from) if created_from is not None else None
    end = to_naive_utc(created_to) if created_to is not None else None
    if start is not None and end is not None and end <= start:
        raise order_error(400, "ORDER_DATES_INVALID", "The end of the range must come after its start.")
    conditions = []
    if start is not None:
        conditions.append(StoreOrder.created_at >= start)
    if end is not None:
        conditions.append(StoreOrder.created_at < end)
    return conditions


async def group_counts(db: AsyncSession, store_id: str, *, created_from: Optional[datetime] = None,
                       created_to: Optional[datetime] = None) -> dict:
    """Orders per group and per status - within the date filter when there is
    one, so every count matches the list it labels."""
    rows = dict((await db.execute(
        select(StoreOrder.status, func.count())
        .where(StoreOrder.store_id == store_id, *received_between(created_from, created_to))
        .group_by(StoreOrder.status)
    )).all())
    counts = {group: sum(int(rows.get(s, 0)) for s in statuses)
              for group, statuses in lc.SELLER_GROUPS.items()}
    counts["by_status"] = {s: int(rows.get(s, 0)) for s in lc.STATUSES}
    return counts


async def list_for_store(db: AsyncSession, store: Store, *, group: str = "open",
                         status: Optional[str] = None, search: Optional[str] = None,
                         sort: str = "newest", limit: int = 20, offset: int = 0,
                         created_from: Optional[datetime] = None,
                         created_to: Optional[datetime] = None) -> dict:
    """The store's orders for its owner (the caller has been checked as the
    owner by the router), filtered by group or exact status and by when they
    were received, and searched by reference, buyer name or product. The
    filters, the search and the sort combine; the counts are within the date
    filter, like the list."""
    dates = received_between(created_from, created_to)
    q = select(StoreOrder).where(StoreOrder.store_id == store.id, *dates)
    if status:
        if status not in lc.STATUSES:
            raise order_error(400, "ORDER_STATUS_UNKNOWN", "Unknown order status.")
        q = q.where(StoreOrder.status == status)
    elif group:
        statuses = lc.SELLER_GROUPS.get(group)
        if statuses is None:
            raise order_error(400, "ORDER_GROUP_UNKNOWN", "Unknown order filter.")
        q = q.where(StoreOrder.status.in_(statuses))
    term = clean_text(search, 60)
    if term:
        like = f"%{term.lower()}%"
        q = q.where(or_(
            func.lower(StoreOrder.reference).like(like),
            exists().where(User.id == StoreOrder.buyer_id, func.lower(User.name).like(like)),
            exists().where(StoreOrderItem.order_id == StoreOrder.id,
                           func.lower(StoreOrderItem.name).like(like)),
        ))
    total = (await db.execute(select(func.count()).select_from(q.subquery()))).scalar_one()
    order_by = _SORTS.get(sort)
    if order_by is None:
        raise order_error(400, "ORDER_SORT_UNKNOWN", "Unknown sort.")
    rows = (await db.execute(
        q.order_by(*order_by).offset(offset).limit(max(1, min(limit, _PAGE_MAX)))
    )).scalars().all()
    return {
        "items": await _summaries(db, list(rows), lc.SELLER),
        "total": int(total or 0),
        "counts": await group_counts(db, store.id, created_from=created_from, created_to=created_to),
    }


# ── Inventory controls for the store's products ───────────────────────────

def _check_product(listing: Optional[Listing], store: Store) -> Listing:
    if (listing is None or listing.store_id != store.id or listing.seller_id != store.owner_id
            or (getattr(listing.status, "value", listing.status) == ListingStatus.cancelled.value
                and listing.archived_at is None)):
        raise order_error(404, "LISTING_NOT_FOUND", "That product isn't in this store.")
    if getattr(listing.listing_type, "value", listing.listing_type) == ListingType.auction.value:
        raise order_error(400, "LISTING_IS_AUCTION", "Auctions sell one item through bidding; stock doesn't apply.")
    return listing


def _check_promised(value: int, *, orders: int, deals: int, sold: int = 0) -> None:
    """A count can't go below what is promised: units accepted orders hold
    and units in chat deals still under way - and, for a stated quantity,
    which counts every unit the listing ever had, the units already sold."""
    floor = orders + deals + sold
    if value >= floor:
        return
    if not deals and not sold:
        message = (f"{orders} of these are set aside for accepted orders. Set at least {orders}, "
                   "or cancel those orders first.")
    else:
        parts = [text for n, text in (
            (sold, f"{sold} sold"),
            (orders, f"{orders} set aside for accepted orders"),
            (deals, f"{deals} in chat deals still under way"),
        ) if n]
        what = "sold or promised" if sold else "promised"
        message = f"{floor} of these are {what} - {', '.join(parts)}. Set at least {floor}."
    raise order_error(409, "STOCK_BELOW_RESERVED", message,
                      reserved=orders, in_deals=deals, sold=sold, minimum=floor)


async def set_stock(db: AsyncSession, store: Store, listing_id: str, *, tracked: Optional[bool],
                    quantity: Optional[int], temporarily_unavailable: Optional[bool]) -> dict:
    """The owner's stock switches for one product of this store (the router
    has checked ownership): whether the seller counts its stock, how many
    there are, and a pause on new orders for it.

    `quantity` means what the answer's `quantity` will show. Counted: the
    units on hand, stored as on hand plus the units chat deals sold
    (listings/inventory.py). Not counted: the listing's stated quantity,
    stored as given - everything it offers, sold units included, the way
    chat deals have always counted it. Neither can go below what is
    promised (_check_promised).

    Switching counting on or off changes how the units are written down,
    never how many are left: starting takes what was sold off the stated
    quantity to give on hand, stopping adds it back (inventory.py), and
    every reservation stays as it is. Accepted orders reserve whether or not
    the seller counts, and their handover takes the units either way, so
    nothing is lost when the switch moves while orders are under way.

    Locks the listing first, as every path that takes its units does."""
    if quantity is not None and not 0 <= int(quantity) <= 1_000_000:
        raise order_error(400, "STOCK_QUANTITY_INVALID", "Stock must be between 0 and 1,000,000.")
    listing = _check_product((await inventory.lock(db, [listing_id])).get(listing_id), store)
    counted = await inventory.count(db, listing)
    was_tracked = counted.tracked
    want_tracked = was_tracked if tracked is None else bool(tracked)

    if want_tracked:
        if quantity is not None:
            on_hand: Optional[int] = int(quantity)
        elif was_tracked:
            on_hand = None
        elif listing.quantity is not None:
            # Starting from the stated quantity: what neither channel sold.
            on_hand = counted.unsold
        else:
            raise order_error(400, "STOCK_QUANTITY_REQUIRED", "Say how many you have to start counting stock.")
        if on_hand is not None:
            _check_promised(on_hand, orders=counted.reserved, deals=counted.committed_to_deals)
            listing.quantity = counted.stored_quantity_for(on_hand)
        listing.stock_tracked = True
    else:
        if quantity is not None:
            if int(quantity) < 1:
                # Not counted, the quantity is what the listing says the
                # seller has; the listing editor has never accepted 0 for it.
                raise order_error(400, "STOCK_QUANTITY_INVALID",
                                  "Count the stock to record that none are left, or pause new orders for it.")
            _check_promised(int(quantity), orders=counted.reserved, deals=counted.committed_to_deals,
                            sold=counted.sold_in_deals + counted.sold_in_orders)
            listing.quantity = int(quantity)
        elif was_tracked:
            # On hand plus everything sold: the same units left, by the
            # stated quantity's rule.
            stated = counted.stated_quantity()
            if stated < 1:
                # Not counted, 0 reads as one (listings/stock.units_total):
                # a unit nobody has would go back on sale.
                raise order_error(400, "STOCK_QUANTITY_REQUIRED",
                                  "None are left. Set how many you have before you stop counting stock.")
            listing.quantity = stated
        listing.stock_tracked = False

    if temporarily_unavailable is not None:
        listing.temporarily_unavailable = bool(temporarily_unavailable)
    after = inventory.recount(listing, counted)
    # Whether its stock keeps it listed (stock.status_for): counted stock
    # never hides; a stated quantity with nothing left is pending or sold.
    target = status_for(listing, after.taken, after.sold)
    if target is not None:
        listing.status = target
    await db.commit()
    return stock_view(listing, after)


def stock_view(listing: Listing, counted: inventory.Inventory) -> dict:
    """A product's stock as its owner sees it, from the shared count - the
    same figures as the store's product list."""
    tracked = counted.tracked
    return {
        "listing_id": listing.id,
        "stock_tracked": tracked,
        # On hand while counted; the stated quantity otherwise.
        "quantity": counted.on_hand if tracked else listing.quantity,
        "stock_reserved": counted.reserved,
        # stock_on_hand, stock_committed_to_deals, stock_sold_through_deals.
        **inventory.owner_fields(counted),
        # What an order or a chat deal may still take - counted or not.
        "available_quantity": inventory.card_available(listing, counted),
        "temporarily_unavailable": bool(getattr(listing, "temporarily_unavailable", False)),
    }
