"""Business logic for Phase 2 marketplace administration."""
from __future__ import annotations

import json
from datetime import datetime, timedelta
from typing import Any, Optional

from fastapi import HTTPException
from sqlalchemy import and_, desc, exists, func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.audit import record_audit
from api.core.timeutil import to_naive_utc
from api.database import Listing, ListingStatus, NegotiationMessage, User
from api.models.dispute import DisputeCase
from api.models.feedback import UserFeedback
from api.models.marketplace_admin import (
    FeaturedPlacement, ListingModerationEvent, StoreModerationEvent,
    StoreOrderInvestigation, StoreOrderInvestigationNote,
)
from api.models.store import Store
from api.models.store_order import (
    StoreOrder, StoreOrderEvent, StoreOrderItem, StoreOrderNotification,
    StoreOrderPayment, StoreOrderPaymentReport,
)
from api.domains.store_orders import lifecycle as lc, messages as order_msg


# ── Small helpers ───────────────────────────────────────────────────────────

def _iso(value: Optional[datetime]) -> Optional[str]:
    if value is None:
        return None
    if value.tzinfo is not None:
        value = to_naive_utc(value)
    return value.isoformat() + "Z"


def _naive(value: Optional[datetime]) -> Optional[datetime]:
    if value is None:
        return None
    return to_naive_utc(value) if value.tzinfo is not None else value


def _date_bounds(date_from, date_to, column) -> list:
    lo = _naive(date_from)
    hi = _naive(date_to)
    out = []
    if lo is not None and hi is not None and lo > hi:
        raise HTTPException(status_code=422, detail="date_from must be before date_to")
    if lo is not None:
        out.append(column >= lo)
    if hi is not None:
        out.append(column <= hi)
    return out


def _status(value) -> Optional[str]:
    if value is None:
        return None
    return getattr(value, "value", str(value))


def _clean(text: Optional[str], limit: int = 2000) -> Optional[str]:
    if text is None:
        return None
    trimmed = text.strip()
    return trimmed[:limit] if trimmed else None


def _moderation_state(listing: Listing, now: datetime) -> str:
    until = listing.restricted_until
    if until is not None and until > now:
        return "restricted"
    if listing.admin_hidden and until is None:
        return "hidden"
    # A temporary restriction whose clock ran out is not hiding the listing
    # (sync_state also clears admin_hidden on its next pass).
    return "visible"


def _listing_reason(listing: Listing, now: datetime) -> Optional[str]:
    if listing.restricted_until is not None and listing.restricted_until > now:
        return listing.restriction_reason
    if listing.admin_hidden and listing.restricted_until is None:
        return listing.admin_hidden_reason
    return None


def _store_moderation_state(store: Store) -> dict:
    suspended = store.admin_status == "suspended"
    return {
        "admin_status": store.admin_status or "active",
        "suspended": suspended,
        "admin_status_reason": store.admin_status_reason,
        "admin_suspended_until": _iso(store.admin_suspended_until),
        "admin_status_changed_at": _iso(store.admin_status_changed_at),
        "admin_status_changed_by": store.admin_status_changed_by,
        "admin_orders_paused": bool(store.admin_orders_paused),
        "admin_orders_pause_reason": store.admin_orders_pause_reason,
        "admin_orders_paused_at": _iso(store.admin_orders_paused_at),
        "admin_orders_paused_by": store.admin_orders_paused_by,
        "moderation_version": int(store.moderation_version or 1),
    }


# ── Clock-driven maintenance (sweeps and admin reads share this) ─────────────

async def sync_state(db: AsyncSession, now: Optional[datetime] = None) -> None:
    """Bring expiring administrative state up to date.

    Idempotent; adds rows to the caller's session without committing, so a
    read that calls this must commit (or roll back) explicitly.
    """
    now = now or datetime.utcnow()

    # Expired store suspensions lift themselves, recording a history row.
    expired_stores = (await db.execute(
        select(Store).where(
            Store.admin_status == "suspended",
            Store.admin_suspended_until.is_not(None),
            Store.admin_suspended_until <= now,
        )
    )).scalars().all()
    for store in expired_stores:
        before = _store_moderation_state(store)
        store.admin_status = "active"
        store.admin_status_reason = None
        store.admin_suspended_until = None
        store.admin_status_changed_at = now
        store.admin_status_changed_by = "system"
        store.moderation_version = int(store.moderation_version or 1) + 1
        store.updated_at = now
        db.add(StoreModerationEvent(
            store_id=store.id, action="suspension_expired",
            from_state=json.dumps({"admin_status": "suspended"}, separators=(",", ":")),
            to_state=json.dumps({"admin_status": "active"}, separators=(",", ":")),
            reason="Temporary store suspension period ended.",
            actor_id="system", version=store.moderation_version, created_at=now,
        ))
        await record_audit(db, "system", "store_suspension_expired", "store", store.id,
                           detail="Temporary store suspension period ended.", before=before,
                           after=_store_moderation_state(store))

    # Expired temporary listing restrictions lift themselves.
    expired_listings = (await db.execute(
        select(Listing).where(
            Listing.admin_hidden.is_(True),
            Listing.restricted_until.is_not(None),
            Listing.restricted_until <= now,
        )
    )).scalars().all()
    for listing in expired_listings:
        before = {"admin_hidden": True, "restricted_until": _iso(listing.restricted_until)}
        listing.admin_hidden = False
        listing.restricted_until = None
        listing.restriction_reason = None
        listing.admin_hidden_reason = None
        listing.admin_hidden_at = None
        listing.admin_hidden_by = None
        listing.moderation_version = int(listing.moderation_version or 1) + 1
        db.add(ListingModerationEvent(
            listing_id=listing.id, action="restriction_expired",
            from_state=json.dumps(before, separators=(",", ":")),
            to_state=json.dumps({"admin_hidden": False, "restricted_until": None}, separators=(",", ":")),
            reason="Temporary listing restriction period ended.",
            actor_id="system", version=listing.moderation_version, created_at=now,
        ))
        await record_audit(db, "system", "listing_restriction_expired", "listing", listing.id,
                           detail="Temporary listing restriction period ended.", before=before)

    # Start due scheduled placements.
    starting = (await db.execute(
        select(FeaturedPlacement).where(
            FeaturedPlacement.status == "scheduled",
            FeaturedPlacement.starts_at <= now,
            FeaturedPlacement.expires_at > now,
        )
    )).scalars().all()
    for placement in starting:
        placement.status = "active"
        listing = await db.get(Listing, placement.listing_id)
        if listing is not None and not listing.admin_hidden:
            listing.is_featured = True
            listing.featured_until = placement.expires_at

    # Finish placements past their expiry.
    expiring = (await db.execute(
        select(FeaturedPlacement).where(
            FeaturedPlacement.status.in_(("scheduled", "active")),
            FeaturedPlacement.expires_at <= now,
        )
    )).scalars().all()
    for placement in expiring:
        placement.status = "expired"
        listing = await db.get(Listing, placement.listing_id)
        if listing is not None and listing.is_featured:
            # Only clear if no other still-active placement covers it.
            others = int((await db.execute(
                select(func.count(FeaturedPlacement.id)).where(
                    FeaturedPlacement.listing_id == listing.id,
                    FeaturedPlacement.status == "active",
                    FeaturedPlacement.id != placement.id,
                    FeaturedPlacement.expires_at > now,
                    FeaturedPlacement.starts_at <= now,
                )
            )).scalar() or 0)
            if others == 0 and (listing.featured_until is None or listing.featured_until <= now):
                listing.is_featured = False


# ── Store administration ────────────────────────────────────────────────────

async def _complaint_counts_for(db: AsyncSession, store_ids: list[str]) -> dict[str, int]:
    if not store_ids:
        return {}
    rows = (await db.execute(
        select(UserFeedback.related_store_id, func.count(UserFeedback.id))
        .where(UserFeedback.related_store_id.in_(store_ids), UserFeedback.kind == "complaint")
        .group_by(UserFeedback.related_store_id)
    )).all()
    return {r[0]: int(r[1]) for r in rows}


async def _store_summaries(db: AsyncSession, stores: list[Store]) -> list[dict]:
    if not stores:
        return []
    now = datetime.utcnow()
    ids = [s.id for s in stores]
    owner_ids = {s.owner_id for s in stores}
    owners = {u.id: u for u in (await db.execute(select(User).where(User.id.in_(owner_ids)))).scalars().all()} if owner_ids else {}

    listing_rows = (await db.execute(
        select(Listing.store_id, func.count(Listing.id), Listing.status)
        .where(Listing.store_id.in_(ids)).group_by(Listing.store_id, Listing.status)
    )).all()
    listing_totals: dict[str, int] = {}
    active_totals: dict[str, int] = {}
    for sid, cnt, status in listing_rows:
        listing_totals[sid] = listing_totals.get(sid, 0) + int(cnt)
        if _status(status) == "active":
            active_totals[sid] = int(cnt)

    last_listing_rows = (await db.execute(
        select(Listing.store_id, func.max(Listing.created_at))
        .where(Listing.store_id.in_(ids)).group_by(Listing.store_id)
    )).all()
    last_listing_at = {r[0]: r[1] for r in last_listing_rows}

    order_rows = (await db.execute(
        select(StoreOrder.store_id, StoreOrder.status, func.count(StoreOrder.id))
        .where(StoreOrder.store_id.in_(ids)).group_by(StoreOrder.store_id, StoreOrder.status)
    )).all()
    order_totals: dict[str, int] = {}
    open_totals: dict[str, int] = {}
    completed_totals: dict[str, int] = {}
    for sid, st, cnt in order_rows:
        order_totals[sid] = order_totals.get(sid, 0) + int(cnt)
        if st not in lc.TERMINAL:
            open_totals[sid] = open_totals.get(sid, 0) + int(cnt)
        if st == lc.COMPLETED:
            completed_totals[sid] = int(cnt)

    last_order_rows = (await db.execute(
        select(StoreOrder.store_id, func.max(StoreOrder.created_at))
        .where(StoreOrder.store_id.in_(ids)).group_by(StoreOrder.store_id)
    )).all()
    last_order_at = {r[0]: r[1] for r in last_order_rows}

    problem_rows = (await db.execute(
        select(StoreOrder.store_id, func.count(StoreOrder.id))
        .where(StoreOrder.store_id.in_(ids), StoreOrder.problem_reported_at.is_not(None))
        .group_by(StoreOrder.store_id)
    )).all()
    problem_totals = {r[0]: int(r[1]) for r in problem_rows}
    complaints = await _complaint_counts_for(db, ids)

    out: list[dict] = []
    for s in stores:
        owner = owners.get(s.owner_id)
        c_last_order = last_order_at.get(s.id)
        c_last_listing = last_listing_at.get(s.id)
        state = _store_moderation_state(s)
        comp_count = complaints.get(s.id, 0)
        order_count = order_totals.get(s.id, 0)
        inactive = (not bool(s.is_active)) or (
            (c_last_order or s.created_at or now) < now - timedelta(days=30)
            and order_count == 0
        ) or (c_last_order is not None and c_last_order < now - timedelta(days=30))
        suspicious = (
            comp_count >= 3
            or state["suspended"]
            or bool(owner and (owner.is_flagged or (owner.account_status in ("restricted", "suspended"))))
            or problem_totals.get(s.id, 0) >= 3
        )
        signals: list[str] = []
        if state["suspended"]:
            signals.append("suspended")
        if state["admin_orders_paused"]:
            signals.append("orders_paused")
        if inactive:
            signals.append("inactive")
        if suspicious:
            signals.append("suspicious")
        if s.deleted_at is not None:
            signals.append("deleted")
        out.append({
            "id": s.id,
            "name": s.name,
            "slug": s.slug,
            "store_type": s.store_type,
            "category": s.category,
            "county": s.county,
            "subcounty": s.subcounty,
            "country": s.country,
            "location_description": s.location_description,
            "description": s.description,
            "is_active": bool(s.is_active),
            "accepting_orders": bool(s.accepting_orders),
            "rating": s.rating,
            "rating_reviews": int(s.rating_reviews or 0),
            "created_at": _iso(s.created_at),
            "updated_at": _iso(s.updated_at),
            "deleted_at": _iso(s.deleted_at),
            "owner": {
                "id": owner.id if owner else s.owner_id,
                "name": owner.name if owner else None,
                "email": owner.email if owner else None,
                "phone": owner.phone if owner else None,
                "account_status": (owner.account_status or "active") if owner else None,
                "is_flagged": bool(owner.is_flagged) if owner else False,
                "trust_score": owner.trust_score if owner else None,
            } if owner else {"id": s.owner_id, "name": None},
            **state,
            "counts": {
                "listings": listing_totals.get(s.id, 0),
                "active_listings": active_totals.get(s.id, 0),
                "orders": order_count,
                "open_orders": open_totals.get(s.id, 0),
                "completed_orders": completed_totals.get(s.id, 0),
                "problem_orders": problem_totals.get(s.id, 0),
                "complaints": comp_count,
            },
            "last_order_at": _iso(c_last_order),
            "last_listing_at": _iso(c_last_listing),
            "signals": signals,
            "inactive": inactive,
            "suspicious": suspicious,
        })
    return out


async def list_stores(
    db: AsyncSession,
    *,
    search: Optional[str] = None,
    status: Optional[str] = None,
    orders_paused: Optional[bool] = None,
    attention: Optional[str] = None,
    owner_id: Optional[str] = None,
    include_deleted: bool = False,
    sort: str = "newest",
    date_from: Optional[datetime] = None,
    date_to: Optional[datetime] = None,
    limit: int = 50,
    offset: int = 0,
) -> dict:
    now = datetime.utcnow()
    await sync_state(db, now)
    if status and status not in ("active", "suspended"):
        raise HTTPException(status_code=422, detail="status must be active or suspended")
    if attention and attention not in ("inactive", "suspicious"):
        raise HTTPException(status_code=422, detail="attention must be inactive or suspicious")

    q = select(Store)
    conditions = []
    if not include_deleted:
        conditions.append(Store.deleted_at.is_(None))
    if status == "suspended":
        conditions.append(Store.admin_status == "suspended")
    elif status == "active":
        conditions.append(or_(Store.admin_status.is_(None), Store.admin_status != "suspended"))
    if orders_paused is not None:
        conditions.append(Store.admin_orders_paused == orders_paused)
    if owner_id:
        conditions.append(Store.owner_id == owner_id)
    if search and search.strip():
        term = f"%{search.strip()[:100]}%"
        q = q.outerjoin(User, User.id == Store.owner_id)
        conditions.append(or_(
            Store.name.ilike(term), Store.slug.ilike(term), Store.category.ilike(term),
            Store.county.ilike(term), Store.subcounty.ilike(term), Store.location_description.ilike(term),
            User.name.ilike(term), User.email.ilike(term),
        ))
    if attention == "inactive":
        cutoff = now - timedelta(days=30)
        has_recent_order = select(StoreOrder.id).where(
            StoreOrder.store_id == Store.id, StoreOrder.created_at >= cutoff
        ).exists()
        conditions.append(or_(Store.is_active.is_(False), ~has_recent_order))
    elif attention == "suspicious":
        complaint_sub = (
            select(func.count(UserFeedback.id))
            .where(UserFeedback.related_store_id == Store.id, UserFeedback.kind == "complaint")
            .correlate(Store).scalar_subquery()
        )
        conditions.append(or_(complaint_sub >= 3, Store.admin_status == "suspended"))

    if sort not in ("newest", "oldest", "name"):
        raise HTTPException(status_code=422, detail="sort must be newest, oldest or name")
    conditions.extend(_date_bounds(date_from, date_to, Store.created_at))
    if conditions:
        q = q.where(*conditions)
    store_order = {
        "newest": (desc(Store.created_at), desc(Store.id)),
        "oldest": (Store.created_at, Store.id),
        "name": (Store.name, Store.id),
    }[sort]
    total = int((await db.execute(select(func.count()).select_from(q.order_by(None).subquery()))).scalar() or 0)
    rows = (await db.execute(
        q.order_by(*store_order).limit(limit).offset(offset)
    )).scalars().all()
    await db.commit()
    items = await _store_summaries(db, list(rows))
    # attention filters above are pre-narrowed in SQL; keep only matching
    # computed signals so post-expiry sync cannot drift the page.
    if attention:
        items = [i for i in items if i[attention]]
    return {"items": items, "total": total, "limit": limit, "offset": offset, "generated_at": _iso(datetime.utcnow())}


def _event_view(event) -> dict:
    return {
        "id": event.id,
        "action": event.action,
        "from_state": _load_json(event.from_state) if hasattr(event, "from_state") else None,
        "to_state": _load_json(event.to_state) if hasattr(event, "to_state") else None,
        "reason": event.reason,
        "notes": event.notes,
        "actor_id": event.actor_id,
        "version": event.version,
        "created_at": _iso(event.created_at),
    }


def _load_json(raw: Optional[str]) -> Optional[Any]:
    if not raw:
        return None
    try:
        return json.loads(raw)
    except Exception:
        return raw


async def get_store_detail(db: AsyncSession, store_id: str) -> dict:
    now = datetime.utcnow()
    await sync_state(db, now)
    store = await db.get(Store, store_id)
    if store is None:
        raise HTTPException(status_code=404, detail="Store not found")
    summaries = await _store_summaries(db, [store])
    summary = summaries[0]

    listing_rows = (await db.execute(
        select(Listing).where(Listing.store_id == store.id)
        .order_by(desc(Listing.created_at)).limit(20)
    )).scalars().all()
    listings = [{
        "id": l.id, "name": l.name, "price": l.price, "status": _status(l.status),
        "category": l.category, "views": int(l.views or 0), "is_featured": bool(l.is_featured),
        "moderation_state": _moderation_state(l, now), "restricted_until": _iso(l.restricted_until),
        "created_at": _iso(l.created_at),
    } for l in listing_rows]

    order_status_rows = (await db.execute(
        select(StoreOrder.status, func.count(StoreOrder.id), func.sum(StoreOrder.total_minor))
        .where(StoreOrder.store_id == store.id).group_by(StoreOrder.status)
    )).all()
    by_status: dict[str, int] = {}
    revenue_minor = 0
    for st, cnt, total_minor in order_status_rows:
        by_status[st] = int(cnt)
        if st == lc.COMPLETED and total_minor is not None:
            revenue_minor += int(total_minor)

    complaints_rows = (await db.execute(
        select(UserFeedback).where(
            UserFeedback.related_store_id == store.id, UserFeedback.kind == "complaint"
        ).order_by(desc(UserFeedback.created_at)).limit(50)
    )).scalars().all()
    complaints = [{
        "id": c.id, "subject": c.subject, "body": c.body, "status": c.status,
        "severity": c.severity, "category": c.category, "reporter_id": c.user_id,
        "related_user_id": c.related_user_id, "related_listing_id": c.related_listing_id,
        "admin_response": c.admin_response, "created_at": _iso(c.created_at),
    } for c in complaints_rows]

    history_rows = (await db.execute(
        select(StoreModerationEvent).where(StoreModerationEvent.store_id == store.id)
        .order_by(desc(StoreModerationEvent.created_at)).limit(100)
    )).scalars().all()
    actor_ids = {e.actor_id for e in history_rows if e.actor_id and e.actor_id != "system"}
    actor_names = {}
    if actor_ids:
        users = (await db.execute(select(User).where(User.id.in_(actor_ids)))).scalars().all()
        actor_names = {u.id: u.name for u in users}
    history = [{**_event_view(e), "actor_name": actor_names.get(e.actor_id, "System" if e.actor_id == "system" else None)} for e in history_rows]

    await db.commit()
    return {
        "store": summary,
        "performance": {
            "by_status": by_status,
            "total_orders": sum(by_status.values()),
            "completed_orders": by_status.get(lc.COMPLETED, 0),
            "declined_orders": by_status.get(lc.DECLINED, 0),
            "cancelled_orders": by_status.get(lc.CANCELLED, 0),
            "open_orders": sum(v for k, v in by_status.items() if k not in lc.TERMINAL),
            "completed_total_minor": revenue_minor,
            "currency": "KES",
            "note": "Completed order totals are sums of agreed order values, not escrow balances or revenue.",
        },
        "recent_listings": listings,
        "complaints": complaints,
        "moderation_history": history,
        "generated_at": _iso(now),
    }


STORE_ACTIONS = ("suspend", "reinstate", "pause_orders", "resume_orders", "investigate", "note")


async def apply_store_action(
    db: AsyncSession, store_id: str, *, action: str, reason: str,
    notes: Optional[str], expected_version: int, suspended_until: Optional[datetime],
    actor_id: str, ip_address: Optional[str],
) -> dict:
    reason = _clean(reason, 500) or ""
    notes = _clean(notes, 2000)
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="reason must be at least 3 characters")
    if action not in STORE_ACTIONS:
        raise HTTPException(status_code=422, detail=f"action must be one of {', '.join(STORE_ACTIONS)}")
    now = datetime.utcnow()
    await sync_state(db, now)
    store = await db.get(Store, store_id)
    if store is None or store.deleted_at is not None:
        raise HTTPException(status_code=404, detail="Store not found")
    if int(store.moderation_version or 1) != expected_version:
        raise HTTPException(status_code=409, detail="Store moderation state changed by someone else; reload and try again.")
    if action == "suspend" and suspended_until is not None and suspended_until <= now:
        raise HTTPException(status_code=422, detail="suspended_until must be in the future")

    before = _store_moderation_state(store)
    suspended_until = _naive(suspended_until)

    if action == "suspend":
        if before["suspended"]:
            raise HTTPException(status_code=409, detail="This store is already suspended.")
        store.admin_status = "suspended"
        store.admin_status_reason = reason
        store.admin_suspended_until = suspended_until
        store.admin_status_changed_at = now
        store.admin_status_changed_by = actor_id
    elif action == "reinstate":
        if not before["suspended"]:
            raise HTTPException(status_code=409, detail="This store is not suspended.")
        store.admin_status = "active"
        store.admin_status_reason = None
        store.admin_suspended_until = None
        store.admin_status_changed_at = now
        store.admin_status_changed_by = actor_id
    elif action == "pause_orders":
        if before["admin_orders_paused"]:
            raise HTTPException(status_code=409, detail="New orders are already paused for this store.")
        store.admin_orders_paused = True
        store.admin_orders_pause_reason = reason
        store.admin_orders_paused_at = now
        store.admin_orders_paused_by = actor_id
    elif action == "resume_orders":
        if not before["admin_orders_paused"]:
            raise HTTPException(status_code=409, detail="New orders are not paused for this store.")
        store.admin_orders_paused = False
        store.admin_orders_pause_reason = None
        store.admin_orders_paused_at = now
        store.admin_orders_paused_by = actor_id
    # investigate / note only add a history entry; neither changes status.

    store.moderation_version = int(store.moderation_version or 1) + 1
    store.updated_at = now
    after = _store_moderation_state(store)
    event = StoreModerationEvent(
        store_id=store.id, action=action,
        from_state=json.dumps(before, separators=(",", ":")),
        to_state=json.dumps(after, separators=(",", ":")),
        reason=reason, notes=notes, actor_id=actor_id, version=store.moderation_version,
        created_at=now,
    )
    db.add(event)
    await record_audit(
        db, actor_id, f"store_{action}", "store", store.id, detail=reason,
        ip_address=ip_address, before=before, after=after,
    )
    await db.commit()
    await db.refresh(event)
    detail = await get_store_detail(db, store_id)
    return {
        "store": detail["store"],
        "detail": detail,
        "event": _event_view(event),
        "version": store.moderation_version,
        "approval_required": False,
    }


# ── Listing administration ──────────────────────────────────────────────────

async def _complaint_counts_for_listings(db: AsyncSession, listing_ids: list[str]) -> dict[str, int]:
    if not listing_ids:
        return {}
    rows = (await db.execute(
        select(UserFeedback.related_listing_id, func.count(UserFeedback.id))
        .where(UserFeedback.related_listing_id.in_(listing_ids), UserFeedback.kind == "complaint")
        .group_by(UserFeedback.related_listing_id)
    )).all()
    return {r[0]: int(r[1]) for r in rows}


def _listing_summary(listing: Listing, seller: Optional[User], store: Optional[Store], complaints: int, now: datetime) -> dict:
    return {
        "id": listing.id,
        "name": listing.name,
        "description": listing.description,
        "category": listing.category,
        "subcategory_id": listing.subcategory_id,
        "condition": listing.condition,
        "price": listing.price,
        "price_unit": listing.price_unit,
        "currency": "KES",
        "status": _status(listing.status),
        "listing_type": _status(listing.listing_type),
        "location_name": listing.location_name,
        "location_county": listing.location_county,
        "location_subcounty": listing.location_subcounty,
        "views": int(listing.views or 0),
        "quantity": listing.quantity,
        "stock_reserved": int(getattr(listing, "stock_reserved", 0) or 0),
        "is_featured": bool(listing.is_featured),
        "featured_until": _iso(listing.featured_until),
        "created_at": _iso(listing.created_at),
        "moderation_state": _moderation_state(listing, now),
        "admin_hidden": bool(listing.admin_hidden),
        "admin_hidden_reason": listing.admin_hidden_reason,
        "restricted_until": _iso(listing.restricted_until),
        "restriction_reason": listing.restriction_reason,
        "moderation_reason": _listing_reason(listing, now),
        "moderation_version": int(listing.moderation_version or 1),
        "moderation_reason_label": _listing_reason(listing, now),
        "complaints_count": complaints,
        "seller": {
            "id": listing.seller_id,
            "name": seller.name if seller else None,
            "email": seller.email if seller else None,
            "phone": seller.phone if seller else None,
            "account_status": (seller.account_status or "active") if seller else None,
            "trust_score": seller.trust_score if seller else None,
        },
        "store": {
            "id": store.id, "name": store.name, "slug": store.slug,
            "owner_id": store.owner_id, "admin_status": store.admin_status,
        } if store else ({"id": listing.store_id} if listing.store_id else None),
    }


async def _listing_summaries_for(db: AsyncSession, listings: list[Listing]) -> list[dict]:
    now = datetime.utcnow()
    if not listings:
        return []
    seller_ids = {l.seller_id for l in listings}
    store_ids = {l.store_id for l in listings if l.store_id}
    sellers = {u.id: u for u in (await db.execute(select(User).where(User.id.in_(seller_ids)))).scalars().all()}
    stores = {s.id: s for s in (await db.execute(select(Store).where(Store.id.in_(store_ids)))).scalars().all()} if store_ids else {}
    complaints = await _complaint_counts_for_listings(db, [l.id for l in listings])
    return [_listing_summary(l, sellers.get(l.seller_id), stores.get(l.store_id) if l.store_id else None, complaints.get(l.id, 0), now) for l in listings]


async def list_listings(
    db: AsyncSession,
    *,
    search: Optional[str] = None,
    status: Optional[str] = None,
    moderation: Optional[str] = None,
    category: Optional[str] = None,
    store_id: Optional[str] = None,
    seller_id: Optional[str] = None,
    featured: Optional[bool] = None,
    sort: str = "newest",
    date_from: Optional[datetime] = None,
    date_to: Optional[datetime] = None,
    limit: int = 50,
    offset: int = 0,
) -> dict:
    now = datetime.utcnow()
    await sync_state(db, now)
    conditions = []
    if status:
        valid = {s.value for s in ListingStatus}
        if status not in valid:
            raise HTTPException(status_code=422, detail=f"status must be one of {', '.join(sorted(valid))}")
        conditions.append(Listing.status == ListingStatus(status))
    if moderation and moderation != "all":
        if moderation == "hidden":
            conditions.append(and_(
                Listing.admin_hidden.is_(True), Listing.restricted_until.is_(None),
            ))
        elif moderation == "restricted":
            conditions.append(and_(Listing.restricted_until.is_not(None), Listing.restricted_until > now))
        elif moderation == "visible":
            conditions.append(or_(Listing.admin_hidden.is_(None), Listing.admin_hidden.is_(False)))
            conditions.append(or_(Listing.restricted_until.is_(None), Listing.restricted_until <= now))
        else:
            raise HTTPException(status_code=422, detail="moderation must be all, visible, hidden or restricted")
    if category:
        conditions.append(Listing.category == category)
    if store_id:
        conditions.append(Listing.store_id == store_id)
    if seller_id:
        conditions.append(Listing.seller_id == seller_id)
    if featured is not None:
        conditions.append(Listing.is_featured == featured)
    if search and search.strip():
        term = f"%{search.strip()[:100]}%"
        conditions.append(or_(Listing.name.ilike(term), Listing.description.ilike(term)))
    if sort not in ("newest", "popular", "name"):
        raise HTTPException(status_code=422, detail="sort must be newest, popular or name")
    conditions.extend(_date_bounds(date_from, date_to, Listing.created_at))

    q = select(Listing).where(*conditions)
    listing_order = {
        "newest": (desc(Listing.created_at), desc(Listing.id)),
        "popular": (desc(Listing.views), desc(Listing.created_at), desc(Listing.id)),
        "name": (Listing.name, Listing.id),
    }[sort]
    total = int((await db.execute(select(func.count()).select_from(q.order_by(None).subquery()))).scalar() or 0)
    rows = list((await db.execute(
        q.order_by(*listing_order).limit(limit).offset(offset)
    )).scalars().all())
    await db.commit()
    items = await _listing_summaries_for(db, rows)
    return {"items": items, "total": total, "limit": limit, "offset": offset, "generated_at": _iso(now)}


async def get_listing_detail(db: AsyncSession, listing_id: str) -> dict:
    now = datetime.utcnow()
    await sync_state(db, now)
    listing = await db.get(Listing, listing_id)
    if listing is None:
        raise HTTPException(status_code=404, detail="Listing not found")
    seller = await db.get(User, listing.seller_id)
    store = await db.get(Store, listing.store_id) if listing.store_id else None
    complaints_rows = (await db.execute(
        select(UserFeedback).where(
            UserFeedback.related_listing_id == listing.id, UserFeedback.kind == "complaint"
        ).order_by(desc(UserFeedback.created_at)).limit(50)
    )).scalars().all()
    complaints = [{
        "id": c.id, "subject": c.subject, "body": c.body, "status": c.status,
        "severity": c.severity, "reporter_id": c.user_id, "created_at": _iso(c.created_at),
    } for c in complaints_rows]

    history_rows = (await db.execute(
        select(ListingModerationEvent).where(ListingModerationEvent.listing_id == listing.id)
        .order_by(desc(ListingModerationEvent.created_at)).limit(100)
    )).scalars().all()
    actor_ids = {e.actor_id for e in history_rows if e.actor_id and e.actor_id != "system"}
    actor_names = {}
    if actor_ids:
        actor_names = {u.id: u.name for u in (await db.execute(select(User).where(User.id.in_(actor_ids)))).scalars().all()}
    history = [{**_event_view(e), "restricted_until": _iso(e.restricted_until), "actor_name": actor_names.get(e.actor_id, "System" if e.actor_id == "system" else None)} for e in history_rows]

    from api.database import AuditLog
    audits = (await db.execute(
        select(AuditLog).where(AuditLog.resource_type == "listing", AuditLog.resource_id == listing.id)
        .order_by(desc(AuditLog.created_at)).limit(50)
    )).scalars().all()
    placements = (await db.execute(
        select(FeaturedPlacement).where(FeaturedPlacement.listing_id == listing.id)
        .order_by(desc(FeaturedPlacement.created_at)).limit(50)
    )).scalars().all()

    # Repeat-offender signals for the seller: moderation interventions on their
    # other listings and open complaints against them.
    seller_listings = select(Listing.id).where(Listing.seller_id == listing.seller_id)
    seller_hides = int((await db.execute(
        select(func.count(ListingModerationEvent.id)).where(
            ListingModerationEvent.listing_id.in_(seller_listings),
            ListingModerationEvent.action.in_(("hide", "restrict")),
            ListingModerationEvent.created_at >= now - timedelta(days=90),
        )
    )).scalar() or 0)
    seller_complaints = int((await db.execute(
        select(func.count(UserFeedback.id)).where(
            or_(UserFeedback.related_user_id == listing.seller_id,
                UserFeedback.related_listing_id.in_(seller_listings)),
            UserFeedback.kind == "complaint",
        )
    )).scalar() or 0)

    await db.commit()
    return {
        "listing": (await _listing_summaries_for(db, [listing]))[0],
        "seller": {
            "id": seller.id if seller else listing.seller_id,
            "name": seller.name if seller else None,
            "email": seller.email if seller else None,
            "phone": seller.phone if seller else None,
            "account_status": (seller.account_status or "active") if seller else None,
            "is_flagged": bool(seller.is_flagged) if seller else False,
        },
        "store": {"id": store.id, "name": store.name, "slug": store.slug, "admin_status": store.admin_status} if store else None,
        "complaints": complaints,
        "moderation_history": history,
        "modification_history": [
            {
                "id": a.id, "action": a.action, "actor_id": a.actor_id,
                "detail": a.detail, "created_at": _iso(a.created_at),
            }
            for a in audits
        ],
        "featured_placements": [_placement_view(p, now) for p in placements],
        "repeat_offender_signals": {
            "seller_moderated_listings_90d": seller_hides,
            "seller_complaints_total": seller_complaints,
            "flagged_repeat_offender": seller_hides >= 2 or seller_complaints >= 3,
        },
        "generated_at": _iso(now),
    }


LISTING_ACTIONS = ("hide", "restrict", "restore", "note", "review_report")


async def apply_listing_action(
    db: AsyncSession, listing_id: str, *, action: str, reason: str,
    notes: Optional[str], expected_version: int, restricted_until: Optional[datetime],
    actor_id: str, ip_address: Optional[str],
) -> dict:
    reason = _clean(reason, 500) or ""
    notes = _clean(notes, 2000)
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="reason must be at least 3 characters")
    if action not in LISTING_ACTIONS:
        raise HTTPException(status_code=422, detail=f"action must be one of {', '.join(LISTING_ACTIONS)}")
    now = datetime.utcnow()
    await sync_state(db, now)
    listing = await db.get(Listing, listing_id)
    if listing is None:
        raise HTTPException(status_code=404, detail="Listing not found")
    if int(listing.moderation_version or 1) != expected_version:
        raise HTTPException(status_code=409, detail="Listing moderation state changed by someone else; reload and try again.")

    current_state = _moderation_state(listing, now)
    before = {
        "moderation_state": current_state,
        "admin_hidden": bool(listing.admin_hidden),
        "restricted_until": _iso(listing.restricted_until),
    }
    restricted_until = _naive(restricted_until)
    if action == "hide":
        if current_state == "hidden":
            raise HTTPException(status_code=409, detail="This listing is already hidden.")
        listing.admin_hidden = True
        listing.restricted_until = None
        listing.restriction_reason = None
        listing.admin_hidden_reason = reason
        listing.admin_hidden_at = now
        listing.admin_hidden_by = actor_id
    elif action == "restrict":
        if restricted_until is None or restricted_until <= now:
            raise HTTPException(status_code=422, detail="A temporary restriction needs restricted_until in the future.")
        if current_state == "restricted":
            raise HTTPException(status_code=409, detail="This listing is already under a temporary restriction. Restore it before setting a new one.")
        listing.admin_hidden = True
        listing.restricted_until = restricted_until
        listing.restriction_reason = reason
        listing.admin_hidden_reason = reason
        listing.admin_hidden_at = now
        listing.admin_hidden_by = actor_id
    elif action == "restore":
        if current_state == "visible":
            raise HTTPException(status_code=409, detail="This listing is already visible; there is nothing to restore.")
        listing.admin_hidden = False
        listing.restricted_until = None
        listing.restriction_reason = None
        listing.admin_hidden_reason = None
        listing.admin_hidden_at = None
        listing.admin_hidden_by = None
    # note / review_report only add history entries.

    listing.moderation_version = int(listing.moderation_version or 1) + 1
    after_state = _moderation_state(listing, now)
    after = {
        "moderation_state": after_state,
        "admin_hidden": bool(listing.admin_hidden),
        "restricted_until": _iso(listing.restricted_until),
    }
    event = ListingModerationEvent(
        listing_id=listing.id, action=action,
        from_state=json.dumps(before, separators=(",", ":")),
        to_state=json.dumps(after, separators=(",", ":")),
        reason=reason, notes=notes,
        restricted_until=restricted_until if action == "restrict" else None,
        actor_id=actor_id, version=listing.moderation_version, created_at=now,
    )
    db.add(event)
    await record_audit(
        db, actor_id, f"listing_{action}", "listing", listing.id, detail=reason,
        ip_address=ip_address, before=before, after=after,
    )
    await db.commit()
    detail = await get_listing_detail(db, listing_id)
    return {
        "listing": detail["listing"],
        "detail": detail,
        "version": listing.moderation_version,
        "approval_required": False,
    }


async def list_repeat_offenders(db: AsyncSession, *, window_days: int = 90, min_actions: int = 2, limit: int = 50, offset: int = 0) -> dict:
    now = datetime.utcnow()
    since = now - timedelta(days=window_days)
    rows = (await db.execute(
        select(
            Listing.seller_id,
            func.count(ListingModerationEvent.id).label("actions"),
            func.count(func.distinct(ListingModerationEvent.listing_id)).label("listings"),
            func.max(ListingModerationEvent.created_at).label("last_at"),
        )
        .select_from(ListingModerationEvent)
        .join(Listing, Listing.id == ListingModerationEvent.listing_id)
        .where(
            ListingModerationEvent.action.in_(("hide", "restrict")),
            ListingModerationEvent.created_at >= since,
        )
        .group_by(Listing.seller_id)
        .having(func.count(ListingModerationEvent.id) >= min_actions)
        .order_by(desc("actions"))
        .limit(limit).offset(offset)
    )).all()
    seller_ids = [r[0] for r in rows]
    users = {u.id: u for u in (await db.execute(select(User).where(User.id.in_(seller_ids)))).scalars().all()} if seller_ids else {}
    items = []
    for r in rows:
        sid, actions, listings, last_at = r[0], int(r[1]), int(r[2]), r[3]
        complaints = int((await db.execute(
            select(func.count(UserFeedback.id)).where(
                UserFeedback.related_user_id == sid, UserFeedback.kind == "complaint"
            )
        )).scalar() or 0)
        u = users.get(sid)
        items.append({
            "seller": {"id": sid, "name": u.name if u else None, "email": u.email if u else None, "account_status": (u.account_status or "active") if u else None, "is_flagged": bool(u.is_flagged) if u else False},
            "moderation_actions": actions,
            "listings_affected": listings,
            "complaints_against_user": complaints,
            "last_action_at": _iso(last_at),
        })
    return {"items": items, "limit": limit, "offset": offset, "window_days": window_days, "min_actions": min_actions, "generated_at": _iso(now)}


# ── Featured placements (editorial, never popularity metrics) ────────────────

def _placement_view(p: FeaturedPlacement, now: datetime) -> dict:
    effective = p.status
    if p.status in ("scheduled", "active"):
        if p.expires_at <= now:
            effective = "expired"
        elif p.starts_at > now:
            effective = "scheduled"
        else:
            effective = "active"
    return {
        "id": p.id,
        "listing_id": p.listing_id,
        "starts_at": _iso(p.starts_at),
        "expires_at": _iso(p.expires_at),
        "reason": p.reason,
        "status": p.status,
        "effective_status": effective,
        "created_by": p.created_by,
        "created_at": _iso(p.created_at),
        "removed_by": p.removed_by,
        "removed_at": _iso(p.removed_at),
        "removal_reason": p.removal_reason,
    }


async def list_featured(db: AsyncSession, *, state: Optional[str] = None, limit: int = 50, offset: int = 0) -> dict:
    now = datetime.utcnow()
    await sync_state(db, now)
    await db.commit()
    conditions = []
    if state and state != "all":
        if state not in ("scheduled", "active", "expired", "removed"):
            raise HTTPException(status_code=422, detail="state must be all, scheduled, active, expired or removed")
        conditions.append(FeaturedPlacement.status == state)
    q = select(FeaturedPlacement).where(*conditions)
    total = int((await db.execute(select(func.count()).select_from(q.order_by(None).subquery()))).scalar() or 0)
    rows = list((await db.execute(
        q.order_by(desc(FeaturedPlacement.created_at)).limit(limit).offset(offset)
    )).scalars().all())
    items = []
    if rows:
        listing_ids = {p.listing_id for p in rows}
        listings = {l.id: l for l in (await db.execute(select(Listing).where(Listing.id.in_(listing_ids)))).scalars().all()}
        for p in rows:
            l = listings.get(p.listing_id)
            items.append({
                **_placement_view(p, now),
                "listing": {
                    "id": p.listing_id, "name": l.name if l else None,
                    "status": _status(l.status) if l else None,
                    "seller_id": l.seller_id if l else None,
                    "store_id": l.store_id if l else None,
                    "is_featured": bool(l.is_featured) if l else False,
                    "views": int(l.views or 0) if l else None,
                },
            })
    active_count = int((await db.execute(
        select(func.count(FeaturedPlacement.id)).where(FeaturedPlacement.status == "active")
    )).scalar() or 0)
    return {
        "items": items, "total": total, "limit": limit, "offset": offset,
        "active_count": active_count,
        "policy": "Editorial placements set is_featured and featured_until only. Organic ranking inputs such as views are never modified.",
        "generated_at": _iso(now),
    }


async def create_featured(
    db: AsyncSession, *, listing_id: str, starts_at: Optional[datetime], expires_at: datetime,
    reason: str, actor_id: str, ip_address: Optional[str],
) -> dict:
    reason = _clean(reason, 500) or ""
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="reason must be at least 3 characters")
    now = datetime.utcnow()
    start = _naive(starts_at) or now
    end = _naive(expires_at)
    if end is None or end <= now:
        raise HTTPException(status_code=422, detail="expires_at must be in the future")
    if end <= start:
        raise HTTPException(status_code=422, detail="expires_at must be after starts_at")
    listing = await db.get(Listing, listing_id)
    if listing is None:
        raise HTTPException(status_code=404, detail="Listing not found")
    if _status(listing.status) != "active":
        raise HTTPException(status_code=409, detail="Only active listings are eligible for editorial promotion.")
    if _moderation_state(listing, now) != "visible":
        raise HTTPException(status_code=409, detail="A listing under a moderation restriction or hidden by moderation cannot be featured.")

    overlapping = int((await db.execute(
        select(func.count(FeaturedPlacement.id)).where(
            FeaturedPlacement.listing_id == listing_id,
            FeaturedPlacement.status.in_(("scheduled", "active")),
            FeaturedPlacement.expires_at > start,
        )
    )).scalar() or 0)
    if overlapping:
        raise HTTPException(status_code=409, detail="This listing already has an upcoming or active featured placement.")

    status = "active" if start <= now else "scheduled"
    placement = FeaturedPlacement(
        listing_id=listing.id, starts_at=start, expires_at=end, reason=reason,
        status=status, created_by=actor_id, created_at=now,
    )
    db.add(placement)
    # Populate placement.id (Python-side default) before the audit row binds it
    # as resource_id; otherwise the creation audit records resource_id="None".
    await db.flush()
    if status == "active":
        listing.is_featured = True
        listing.featured_until = end
    await record_audit(
        db, actor_id, "featured_placement_created", "featured_placement", placement.id,
        detail=f"listing={listing_id} until={_iso(end)} | {reason}", ip_address=ip_address,
        after={"listing_id": listing_id, "starts_at": _iso(start), "expires_at": _iso(end), "status": status},
    )
    await db.commit()
    return {"placement": _placement_view(placement, now), "approval_required": False}


async def remove_featured(
    db: AsyncSession, placement_id: str, *, reason: str, actor_id: str, ip_address: Optional[str],
) -> dict:
    reason = _clean(reason, 500) or ""
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="reason must be at least 3 characters")
    now = datetime.utcnow()
    await sync_state(db, now)
    placement = await db.get(FeaturedPlacement, placement_id)
    if placement is None:
        raise HTTPException(status_code=404, detail="Featured placement not found")
    if placement.status == "removed":
        raise HTTPException(status_code=409, detail="This placement has already been removed.")
    before = _placement_view(placement, now)
    placement.status = "removed"
    placement.removed_by = actor_id
    placement.removed_at = now
    placement.removal_reason = reason

    listing = await db.get(Listing, placement.listing_id)
    if listing is not None and listing.is_featured:
        others = int((await db.execute(
            select(func.count(FeaturedPlacement.id)).where(
                FeaturedPlacement.listing_id == listing.id,
                FeaturedPlacement.status == "active",
                FeaturedPlacement.id != placement.id,
                FeaturedPlacement.expires_at > now,
                FeaturedPlacement.starts_at <= now,
            )
        )).scalar() or 0)
        if others == 0:
            listing.is_featured = False
            if listing.featured_until is not None and listing.featured_until <= placement.expires_at:
                listing.featured_until = None
    await record_audit(
        db, actor_id, "featured_placement_removed", "featured_placement", placement.id,
        detail=reason, ip_address=ip_address, before=before, after=_placement_view(placement, now),
    )
    await db.commit()
    return {"placement": _placement_view(placement, now), "approval_required": False}


# ── Store orders control centre ─────────────────────────────────────────────

ORDER_VIEWS = (
    "all", "pending_seller_response", "accepted", "declined", "seller_proposals",
    "awaiting_buyer_confirmation", "preparing", "dispatched", "completed",
    "cancelled_or_expired", "investigation", "payment_problems",
)

INVESTIGATION_KINDS = ("payment_review", "delivery_review", "fraud_review", "other")


def _inv_summary(inv: Optional[StoreOrderInvestigation]) -> Optional[dict]:
    if inv is None:
        return None
    return {
        "state": inv.state,
        "flagged": bool(inv.flagged),
        "flag_reason": inv.flag_reason,
        "flagged_at": _iso(inv.flagged_at),
        "flagged_by": inv.flagged_by,
        "escalated": bool(inv.escalated),
        "escalation_note": inv.escalation_note,
        "restriction_kind": inv.restriction_kind,
        "restriction_reason": inv.restriction_reason,
        "restricted_at": _iso(inv.restricted_at),
        "restriction_active": inv.restriction_kind is not None,
        "resolution": inv.resolution,
        "resolution_note": inv.resolution_note,
        "resolved_at": _iso(inv.resolved_at),
        "resolved_by": inv.resolved_by,
        "version": int(inv.version or 1),
        "updated_at": _iso(inv.updated_at),
    }


async def list_orders(
    db: AsyncSession,
    *,
    view: Optional[str] = None,
    status: Optional[str] = None,
    store_id: Optional[str] = None,
    seller_id: Optional[str] = None,
    buyer_id: Optional[str] = None,
    search: Optional[str] = None,
    sort: str = "newest",
    date_from: Optional[datetime] = None,
    date_to: Optional[datetime] = None,
    limit: int = 50,
    offset: int = 0,
) -> dict:
    view = view or "all"
    if view not in ORDER_VIEWS:
        raise HTTPException(status_code=422, detail=f"view must be one of {', '.join(ORDER_VIEWS)}")
    conditions = []
    if view == "pending_seller_response":
        conditions.append(StoreOrder.status == lc.SUBMITTED)
    elif view == "accepted":
        conditions.append(StoreOrder.status == lc.CONFIRMED)
    elif view == "declined":
        conditions.append(StoreOrder.status == lc.DECLINED)
    elif view == "seller_proposals":
        conditions.append(StoreOrder.status == lc.SELLER_PROPOSED_CHANGES)
    elif view == "awaiting_buyer_confirmation":
        conditions.append(StoreOrder.status == lc.AWAITING_BUYER_CONFIRMATION)
    elif view == "preparing":
        conditions.append(StoreOrder.status.in_((lc.PREPARING, lc.READY_FOR_PICKUP)))
    elif view == "dispatched":
        conditions.append(StoreOrder.status.in_((lc.DISPATCHED, lc.DELIVERED)))
    elif view == "completed":
        conditions.append(StoreOrder.status == lc.COMPLETED)
    elif view == "cancelled_or_expired":
        conditions.append(StoreOrder.status.in_((lc.CANCELLED, lc.EXPIRED)))
    elif view == "investigation":
        flagged_ids = select(StoreOrderInvestigation.order_id).where(or_(
            StoreOrderInvestigation.flagged.is_(True),
            StoreOrderInvestigation.escalated.is_(True),
            StoreOrderInvestigation.restriction_kind.is_not(None),
            StoreOrderInvestigation.state.in_(("open", "investigating")),
        ))
        conditions.append(or_(
            StoreOrder.id.in_(flagged_ids),
            StoreOrder.problem_reported_at.is_not(None),
        ))
    elif view == "payment_problems":
        restricted_ids = select(StoreOrderInvestigation.order_id).where(
            StoreOrderInvestigation.restriction_kind == "payment_review"
        )
        conditions.append(or_(
            StoreOrder.problem_reported_at.is_not(None),
            StoreOrder.payment_deadline_passed_at.is_not(None),
            StoreOrder.id.in_(restricted_ids),
        ))

    if status:
        statuses = [s.strip() for s in status.split(",") if s.strip()]
        bad = [s for s in statuses if s not in lc.STATUSES]
        if bad:
            raise HTTPException(status_code=422, detail=f"Unknown order status: {', '.join(bad)}")
        conditions.append(StoreOrder.status.in_(statuses))
    if store_id:
        conditions.append(StoreOrder.store_id == store_id)
    if seller_id:
        conditions.append(StoreOrder.seller_id == seller_id)
    if buyer_id:
        conditions.append(StoreOrder.buyer_id == buyer_id)
    if sort not in ("newest", "oldest", "updated"):
        raise HTTPException(status_code=422, detail="sort must be newest, oldest or updated")
    conditions.extend(_date_bounds(date_from, date_to, StoreOrder.created_at))
    if search and search.strip():
        term = f"%{search.strip()[:100]}%"
        item_order_ids = select(StoreOrderItem.order_id).where(StoreOrderItem.name.ilike(term))
        conditions.append(or_(
            StoreOrder.reference.ilike(term),
            StoreOrder.id.in_(item_order_ids),
        ))

    q = select(StoreOrder).where(*conditions)
    total = int((await db.execute(select(func.count()).select_from(q.order_by(None).subquery()))).scalar() or 0)
    rows = list((await db.execute(
        q.order_by(*{
            "newest": (desc(StoreOrder.created_at), desc(StoreOrder.id)),
            "oldest": (StoreOrder.created_at, StoreOrder.id),
            "updated": (desc(StoreOrder.updated_at), desc(StoreOrder.id)),
        }[sort]).limit(limit).offset(offset)
    )).scalars().all())

    # Counts per view for navigation badges (small set of grouped counts).
    counts: dict[str, int] = {}
    for name in ORDER_VIEWS:
        if name == "all":
            counts[name] = int((await db.execute(select(func.count(StoreOrder.id)))).scalar() or 0)
        elif name in ("pending_seller_response", "accepted", "declined", "seller_proposals", "awaiting_buyer_confirmation", "completed"):
            mapping = {
                "pending_seller_response": (lc.SUBMITTED,),
                "accepted": (lc.CONFIRMED,),
                "declined": (lc.DECLINED,),
                "seller_proposals": (lc.SELLER_PROPOSED_CHANGES,),
                "awaiting_buyer_confirmation": (lc.AWAITING_BUYER_CONFIRMATION,),
                "completed": (lc.COMPLETED,),
            }
            counts[name] = int((await db.execute(
                select(func.count(StoreOrder.id)).where(StoreOrder.status.in_(mapping[name]))
            )).scalar() or 0)
        elif name == "preparing":
            counts[name] = int((await db.execute(
                select(func.count(StoreOrder.id)).where(StoreOrder.status.in_((lc.PREPARING, lc.READY_FOR_PICKUP)))
            )).scalar() or 0)
        elif name == "dispatched":
            counts[name] = int((await db.execute(
                select(func.count(StoreOrder.id)).where(StoreOrder.status.in_((lc.DISPATCHED, lc.DELIVERED)))
            )).scalar() or 0)
        elif name == "cancelled_or_expired":
            counts[name] = int((await db.execute(
                select(func.count(StoreOrder.id)).where(StoreOrder.status.in_((lc.CANCELLED, lc.EXPIRED)))
            )).scalar() or 0)
    # Fill the two investigation counters accurately once.
    flagged_ids = select(StoreOrderInvestigation.order_id).where(or_(
        StoreOrderInvestigation.flagged.is_(True),
        StoreOrderInvestigation.escalated.is_(True),
        StoreOrderInvestigation.restriction_kind.is_not(None),
        StoreOrderInvestigation.state.in_(("open", "investigating")),
    ))
    counts["investigation"] = int((await db.execute(
        select(func.count(StoreOrder.id)).where(or_(
            StoreOrder.id.in_(flagged_ids), StoreOrder.problem_reported_at.is_not(None)
        ))
    )).scalar() or 0)
    restricted_ids = select(StoreOrderInvestigation.order_id).where(
        StoreOrderInvestigation.restriction_kind == "payment_review"
    )
    counts["payment_problems"] = int((await db.execute(
        select(func.count(StoreOrder.id)).where(or_(
            StoreOrder.problem_reported_at.is_not(None),
            StoreOrder.payment_deadline_passed_at.is_not(None),
            StoreOrder.id.in_(restricted_ids),
        ))
    )).scalar() or 0)

    summaries = await _order_summaries(db, rows)
    return {"items": summaries, "total": total, "limit": limit, "offset": offset, "view": view, "view_counts": counts, "generated_at": _iso(datetime.utcnow())}


async def _order_summaries(db: AsyncSession, orders: list[StoreOrder]) -> list[dict]:
    if not orders:
        return []
    ids = [o.id for o in orders]
    store_ids = {o.store_id for o in orders}
    user_ids = {o.buyer_id for o in orders} | {o.seller_id for o in orders}
    stores = {s.id: s for s in (await db.execute(select(Store).where(Store.id.in_(store_ids)))).scalars().all()}
    users = {u.id: u for u in (await db.execute(select(User).where(User.id.in_(user_ids)))).scalars().all()}
    items_rows = (await db.execute(
        select(StoreOrderItem.order_id, func.count(StoreOrderItem.id), func.sum(StoreOrderItem.requested_quantity))
        .where(StoreOrderItem.order_id.in_(ids)).group_by(StoreOrderItem.order_id)
    )).all()
    item_counts = {r[0]: (int(r[1]), int(r[2] or 0)) for r in items_rows}
    payments = (await db.execute(select(StoreOrderPayment).where(StoreOrderPayment.order_id.in_(ids)))).scalars().all()
    pay_map = {p.order_id: p for p in payments}
    invs = (await db.execute(select(StoreOrderInvestigation).where(StoreOrderInvestigation.order_id.in_(ids)))).scalars().all()
    inv_map = {i.order_id: i for i in invs}

    out = []
    for o in orders:
        st = stores.get(o.store_id)
        b = users.get(o.buyer_id)
        s = users.get(o.seller_id)
        pay = pay_map.get(o.id)
        ic, iq = item_counts.get(o.id, (0, 0))
        inv = inv_map.get(o.id)
        out.append({
            "id": o.id,
            "reference": o.reference,
            "status": o.status,
            "status_label": lc.status_label(o.status, lc.BUYER),
            "revision": o.revision,
            "currency": o.currency,
            "requested_subtotal_minor": o.requested_subtotal_minor,
            "total_minor": o.total_minor,
            "display_total_minor": o.total_minor if o.total_minor is not None else o.requested_subtotal_minor,
            "fulfilment": o.fulfilment,
            "store": {"id": o.store_id, "name": st.name if st else None, "slug": st.slug if st else None},
            "buyer": {"id": o.buyer_id, "name": b.name if b else None},
            "seller": {"id": o.seller_id, "name": s.name if s else None},
            "item_count": ic,
            "item_units": iq,
            "payment_arrangement": pay.arrangement if pay else None,
            "payment_provider": pay.provider_name if pay else None,
            "problem_reported_at": _iso(o.problem_reported_at),
            "payment_deadline_at": _iso(o.payment_deadline_at),
            "payment_deadline_passed_at": _iso(o.payment_deadline_passed_at),
            "expires_at": _iso(o.expires_at),
            "created_at": _iso(o.created_at),
            "updated_at": _iso(o.updated_at),
            "investigation": _inv_summary(inv) if inv is not None else None,
        })
    return out


async def get_order_detail(
    db: AsyncSession, order_id: str, *, include_conversations: bool = False,
) -> dict:
    order = await db.get(StoreOrder, order_id)
    if order is None:
        raise HTTPException(status_code=404, detail="Order not found")
    summaries = await _order_summaries(db, [order])
    summary = summaries[0]

    store = await db.get(Store, order.store_id)
    buyer = await db.get(User, order.buyer_id)
    seller = await db.get(User, order.seller_id)
    items = list((await db.execute(
        select(StoreOrderItem).where(StoreOrderItem.order_id == order.id).order_by(StoreOrderItem.position)
    )).scalars().all())
    listing_ids = {i.listing_id for i in items}
    listings = {l.id: l for l in (await db.execute(select(Listing).where(Listing.id.in_(listing_ids)))).scalars().all()} if listing_ids else {}

    items_out = []
    for i in items:
        l = listings.get(i.listing_id)
        items_out.append({
            "id": i.id,
            "listing_id": i.listing_id,
            "name": i.name,
            "price_unit": i.price_unit,
            "requested_quantity": i.requested_quantity,
            "requested_unit_price_minor": i.requested_unit_price_minor,
            "proposed_quantity": i.proposed_quantity,
            "proposed_unit_price_minor": i.proposed_unit_price_minor,
            "final_quantity": i.final_quantity,
            "final_unit_price_minor": i.final_unit_price_minor,
            "reserved_quantity": i.reserved_quantity,
            "deducted_quantity": i.deducted_quantity,
            "stock_state": i.stock_state,
            "listing": {"id": l.id, "name": l.name, "status": _status(l.status), "is_featured": bool(l.is_featured)} if l else None,
        })

    events = list((await db.execute(
        select(StoreOrderEvent).where(StoreOrderEvent.order_id == order.id)
        .order_by(StoreOrderEvent.created_at, StoreOrderEvent.id)
    )).scalars().all())
    timeline = [{
        "id": e.id, "kind": e.kind, "label": order_msg.EVENT_LABELS.get(e.kind, e.kind.replace("_", " ").title()),
        "actor_id": e.actor_id, "actor_role": e.actor_role,
        "from_status": e.from_status, "to_status": e.to_status, "revision": e.revision,
        "detail": _load_json(e.detail), "created_at": _iso(e.created_at),
    } for e in events]

    # Proposals and confirmations are exact rows in the timeline; surface them
    # separately as well so an investigator does not have to re-read 40 rows.
    seller_proposals = [
        e for e in timeline if e["kind"] in ("seller_proposed_changes", "seller_accepted")
    ]
    buyer_confirmations = [
        e for e in timeline if e["kind"] in ("buyer_confirmed", "buyer_rejected_proposal")
    ]
    payment_clock_events = [
        e for e in timeline if e["kind"].startswith("payment_")
    ]

    # Inventory reservation history: derived strictly from lifecycle events +
    # current stock columns. Never used to recompute or alter reservations.
    stock_events = []
    reserve_kinds = {"seller_accepted", "buyer_confirmed"}
    release_kinds = {"seller_declined", "buyer_cancelled", "seller_cancelled", "expired"}
    for e in timeline:
        if e["kind"] in reserve_kinds:
            effect = "reserved"
        elif e["kind"] in release_kinds:
            effect = "released"
        elif e["kind"] == lc.COMPLETED:
            effect = "deducted"
        elif e["kind"] == "seller_proposed_changes":
            effect = "offer_revised_stock_reheld_or_adjusted"
        else:
            continue
        stock_events.append({"event_id": e["id"], "kind": e["kind"], "effect": effect, "created_at": e["created_at"], "derived": True})

    payment = (await db.execute(select(StoreOrderPayment).where(StoreOrderPayment.order_id == order.id))).scalar_one_or_none()
    reports = list((await db.execute(
        select(StoreOrderPaymentReport).where(StoreOrderPaymentReport.order_id == order.id)
        .order_by(StoreOrderPaymentReport.created_at)
    )).scalars().all())
    payment_section = {
        "arrangement": payment.arrangement if payment else None,
        "provider": {
            "id": payment.provider_id, "name": payment.provider_name,
            "url": payment.provider_url, "domain": payment.provider_domain,
        } if payment else None,
        "selected_by": payment.selected_by if payment else None,
        "selected_by_role": payment.selected_by_role if payment else None,
        "selected_at": _iso(payment.selected_at) if payment else None,
        # Reported only - BROKA never verifies or moves money.
        "is_verified_payment": False,
        "notice": "Payment reports are statements by the buyer or seller. BROKA does not hold, verify, release, transfer or refund these funds.",
        "reports": [{
            "id": r.id, "kind": r.kind, "actor_id": r.actor_id, "actor_role": r.actor_role,
            "arrangement": r.arrangement, "provider_id": r.provider_id,
            "reference": r.reference, "note": r.note, "created_at": _iso(r.created_at),
        } for r in reports],
    }

    notifications = list((await db.execute(
        select(StoreOrderNotification).where(StoreOrderNotification.order_id == order.id)
        .order_by(desc(StoreOrderNotification.created_at)).limit(100)
    )).scalars().all())

    conversation = None
    if include_conversations:
        # visibility-ok: caller gates include_conversations by VIEW_ORDER_CONVERSATIONS and records admin_viewed_order_conversation audit
        msgs = list((await db.execute(
            select(NegotiationMessage).where(
                NegotiationMessage.store_id == order.store_id,
                NegotiationMessage.buyer_id == order.buyer_id,
            ).order_by(desc(NegotiationMessage.created_at)).limit(200)
        )).scalars().all())
        msgs.reverse()
        conversation = {
            "available": True,
            "scope": "Store-wide buyer conversation with this shop (messages are not order-specific).",
            "messages": [{
                "id": m.id, "sender_id": m.sender_id, "role": m.role,
                "content": (m.content or "")[:2000] if m.content else None,
                "msg_type": m.msg_type, "created_at": _iso(m.created_at),
            } for m in msgs],
        }
    else:
        conversation = {
            "available": False,
            "reason": "Requires can_view_order_conversations_admin.",
            "messages": [],
        }

    inv = (await db.execute(select(StoreOrderInvestigation).where(StoreOrderInvestigation.order_id == order.id))).scalar_one_or_none()
    notes = list((await db.execute(
        select(StoreOrderInvestigationNote).where(StoreOrderInvestigationNote.order_id == order.id)
        .order_by(desc(StoreOrderInvestigationNote.created_at)).limit(200)
    )).scalars().all())

    def _person(u: Optional[User], fallback_id: str) -> dict:
        if u is None:
            return {"id": fallback_id}
        return {
            "id": u.id, "name": u.name, "email": u.email, "phone": u.phone,
            "account_status": u.account_status or "active", "trust_score": u.trust_score,
            "is_verified": bool(u.is_verified),
        }

    return {
        **summary,
        "buyer": _person(buyer, order.buyer_id),
        "seller": _person(seller, order.seller_id),
        "store": {
            "id": order.store_id, "name": store.name if store else None, "slug": store.slug if store else None,
            "owner_id": store.owner_id if store else None, "admin_status": store.admin_status if store else None,
            "admin_orders_paused": bool(store.admin_orders_paused) if store else False,
        },
        "items": items_out,
        "totals": {
            "requested_subtotal_minor": order.requested_subtotal_minor,
            "seller_subtotal_minor": order.seller_subtotal_minor,
            "delivery_fee_minor": order.delivery_fee_minor,
            "total_minor": order.total_minor,
            "currency": order.currency,
            "agreed": order.buyer_confirmed_at is not None,
        },
        "fulfilment_detail": {
            "method": order.fulfilment, "requested_method": order.requested_fulfilment,
            "address": order.delivery_address, "contact_phone": order.contact_phone,
            "note": order.fulfilment_note, "dispatch_note": order.dispatch_note,
        },
        "buyer_note": order.buyer_note,
        "seller_note": order.seller_note,
        "decline_reason": order.decline_reason,
        "cancel_reason": order.cancel_reason,
        "cancelled_by": order.cancelled_by,
        "problem": {"note": order.problem_note, "reported_at": _iso(order.problem_reported_at)} if order.problem_reported_at else None,
        "payment": payment_section,
        "payment_deadline": {
            "deadline_at": _iso(order.payment_deadline_at),
            "passed_at": _iso(order.payment_deadline_passed_at),
            "resolution_until": _iso(order.payment_resolution_until),
            "extension_count": order.payment_extension_count,
            "extension_requested_at": _iso(order.payment_extension_requested_at),
            "escrow_initiated_reported_at": _iso(order.escrow_initiated_reported_at),
            "history": payment_clock_events,
        },
        "inventory_reservations": {
            "current": [{"item_id": i.id, "stock_state": i.stock_state, "reserved_quantity": i.reserved_quantity, "deducted_quantity": i.deducted_quantity} for i in items],
            "derived_history": stock_events,
            "note": "Derived from order lifecycle events and current stock columns. Admin actions never override reservations.",
        },
        "seller_proposals": seller_proposals,
        "buyer_confirmations": buyer_confirmations,
        "timeline": timeline,
        "conversation": conversation,
        "notifications": [{
            "id": n.id, "kind": n.kind, "recipient_id": n.recipient_id, "recipient_role": n.recipient_role,
            "title": n.title, "body": n.body, "push_state": n.push_state, "push_attempts": n.push_attempts,
            "pushed_at": _iso(n.pushed_at), "read_at": _iso(n.read_at), "created_at": _iso(n.created_at),
        } for n in notifications],
        "investigation": _inv_summary(inv),
        "investigation_notes": [{
            "id": n.id, "kind": n.kind, "reason": n.reason, "note": n.note, "actor_id": n.actor_id, "created_at": _iso(n.created_at),
        } for n in notes],
        "related": {
            "buyer_id": order.buyer_id, "seller_id": order.seller_id, "store_id": order.store_id,
            "store_admin": f"/admin/marketplace/stores/{order.store_id}",
            "store_public": f"/stores/{order.store_id}",
            "buyer_admin": f"/users/{order.buyer_id}",
            "seller_admin": f"/users/{order.seller_id}",
        },
        "policy": "Investigation actions never impersonate buyers or sellers, never confirm payments, never move escrowed funds and never change order status, stock or lifecycle.",
        "generated_at": _iso(datetime.utcnow()),
    }


ORDER_ACTIONS = ("investigate", "note", "flag", "unflag", "escalate", "restrict", "restore", "resolve")


async def apply_order_action(
    db: AsyncSession, order_id: str, *, action: str, reason: str,
    notes: Optional[str], restriction_kind: Optional[str], expected_version: Optional[int],
    actor_id: str, ip_address: Optional[str],
) -> dict:
    reason = _clean(reason, 500) or ""
    notes = _clean(notes, 2000)
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="reason must be at least 3 characters")
    if action not in ORDER_ACTIONS:
        raise HTTPException(status_code=422, detail=f"action must be one of {', '.join(ORDER_ACTIONS)}")
    if action == "restrict":
        if restriction_kind not in INVESTIGATION_KINDS:
            raise HTTPException(status_code=422, detail=f"restriction_kind must be one of {', '.join(INVESTIGATION_KINDS)}")

    order = await db.get(StoreOrder, order_id)
    if order is None:
        raise HTTPException(status_code=404, detail="Order not found")
    now = datetime.utcnow()
    inv = (await db.execute(select(StoreOrderInvestigation).where(StoreOrderInvestigation.order_id == order.id))).scalar_one_or_none()
    current_version = int(inv.version) if inv is not None else 0
    if expected_version is not None and expected_version != current_version:
        raise HTTPException(status_code=409, detail="Order investigation changed by someone else; reload and try again.")

    # Snapshot lifecycle invariants so a caller (and tests) can see none changed.
    invariants_before = {
        "status": order.status, "version": order.version, "revision": order.revision,
        "total_minor": order.total_minor, "problem_reported_at": _iso(order.problem_reported_at),
    }

    if inv is None:
        inv = StoreOrderInvestigation(order_id=order.id, state="open", version=0, updated_at=now)
        db.add(inv)

    before = _inv_summary(inv)
    if action == "investigate":
        if inv.state == "investigating":
            raise HTTPException(status_code=409, detail="This order is already under investigation.")
        inv.state = "investigating"
    elif action == "flag":
        if inv.flagged:
            raise HTTPException(status_code=409, detail="This order is already flagged for review.")
        inv.flagged = True
        inv.flag_reason = reason
        inv.flagged_by = actor_id
        inv.flagged_at = now
        if inv.state == "open":
            inv.state = "investigating"
    elif action == "unflag":
        if not inv.flagged:
            raise HTTPException(status_code=409, detail="This order is not flagged.")
        inv.flagged = False
        inv.flag_reason = None
    elif action == "escalate":
        if inv.escalated:
            raise HTTPException(status_code=409, detail="This order is already escalated.")
        inv.escalated = True
        inv.escalation_note = notes or reason
        inv.escalated_by = actor_id
        inv.escalated_at = now
        inv.state = "investigating"
    elif action == "restrict":
        if inv.restriction_kind is not None:
            raise HTTPException(status_code=409, detail=f"This order is already restricted ({inv.restriction_kind}). Restore it first.")
        inv.restriction_kind = restriction_kind
        inv.restriction_reason = reason
        inv.restricted_by = actor_id
        inv.restricted_at = now
        inv.state = "investigating"
    elif action == "restore":
        if inv.restriction_kind is None and not inv.escalated:
            raise HTTPException(status_code=409, detail="This order has no administrative restriction or escalation to restore.")
        inv.restriction_kind = None
        inv.restriction_reason = None
        inv.restricted_by = None
        inv.restricted_at = None
        inv.escalated = False
        inv.escalation_note = None
        if inv.state != "resolved":
            inv.state = "investigating"
    elif action == "resolve":
        if inv.state == "resolved":
            raise HTTPException(status_code=409, detail="This investigation is already resolved.")
        inv.state = "resolved"
        inv.resolution = reason
        inv.resolution_note = notes
        inv.resolved_by = actor_id
        inv.resolved_at = now
        inv.flagged = False
    # "note" adds an investigation note only.

    inv.version = current_version + 1
    inv.updated_at = now
    db.add(StoreOrderInvestigationNote(
        order_id=order.id, kind=action, reason=reason, note=notes, actor_id=actor_id, created_at=now,
    ))
    after = _inv_summary(inv)
    invariants_after = {
        "status": order.status, "version": order.version, "revision": order.revision,
        "total_minor": order.total_minor, "problem_reported_at": _iso(order.problem_reported_at),
    }
    await record_audit(
        db, actor_id, f"store_order_investigation_{action}", "store_order", order.id,
        detail=reason, ip_address=ip_address, before=before, after=after,
    )
    await db.commit()
    detail = await get_order_detail(db, order_id, include_conversations=False)
    return {
        "order": {**detail, "investigation_notes": detail["investigation_notes"]},
        "version": inv.version,
        "lifecycle_unchanged": invariants_before == invariants_after,
        "approval_required": False,
    }


# ── Unified marketplace investigation ───────────────────────────────────────

async def investigate_search(db: AsyncSession, *, query: str, limit: int = 10) -> dict:
    q = (query or "").strip()
    if len(q) < 2:
        raise HTTPException(status_code=422, detail="Enter at least 2 characters to search.")
    term = f"%{q[:100]}%"
    limit = max(1, min(int(limit or 10), 50))

    users = list((await db.execute(
        select(User).where(or_(
            User.id == q, User.name.ilike(term), User.email.ilike(term), User.phone.ilike(term),
        )).limit(limit)
    )).scalars().all())

    stores = list((await db.execute(
        select(Store).where(or_(Store.name.ilike(term), Store.slug.ilike(term))).limit(limit)
    )).scalars().all())

    listings = list((await db.execute(
        select(Listing).where(or_(Listing.name.ilike(term), Listing.description.ilike(term))).limit(limit)
    )).scalars().all())

    buyer_seller_ids = [u.id for u in users]
    order_conditions = [StoreOrder.reference.ilike(term)]
    if buyer_seller_ids:
        order_conditions.append(or_(StoreOrder.buyer_id.in_(buyer_seller_ids), StoreOrder.seller_id.in_(buyer_seller_ids)))
    if stores:
        order_conditions.append(StoreOrder.store_id.in_([s.id for s in stores]))
    orders = list((await db.execute(
        select(StoreOrder).where(or_(*order_conditions)).order_by(desc(StoreOrder.created_at)).limit(limit)
    )).scalars().all())

    complaints = list((await db.execute(
        select(UserFeedback).where(
            UserFeedback.kind == "complaint",
            or_(UserFeedback.subject.ilike(term), UserFeedback.body.ilike(term), UserFeedback.id == q),
        ).order_by(desc(UserFeedback.created_at)).limit(limit)
    )).scalars().all())

    disputes = list((await db.execute(
        select(DisputeCase).where(or_(
            DisputeCase.id == q, DisputeCase.deal_id == q, DisputeCase.deal_id.ilike(term),
            DisputeCase.dispute_type.ilike(term),
        )).order_by(desc(DisputeCase.created_at)).limit(limit)
    )).scalars().all())

    notifications = list((await db.execute(
        select(StoreOrderNotification).where(or_(
            StoreOrderNotification.title.ilike(term), StoreOrderNotification.body.ilike(term),
            StoreOrderNotification.kind.ilike(term),
        )).order_by(desc(StoreOrderNotification.created_at)).limit(limit)
    )).scalars().all())

    def _user_row(u: User, label: str) -> dict:
        return {"id": u.id, "label": u.name, "subtitle": u.email or u.phone or u.id, "href": f"/users/{u.id}", "meta": label}

    groups = {
        "buyers_sellers": [
            _user_row(u, "Account" + (" (has store)" if any(s.owner_id == u.id for s in stores) else "")) for u in users
        ],
        "stores": [{
            "id": s.id, "label": s.name, "subtitle": f"{s.slug} · {s.category or 'General'}",
            "href": f"/stores/{s.id}", "meta": s.admin_status or "active",
            "owner_id": s.owner_id,
        } for s in stores],
        "listings": [{
            "id": l.id, "label": l.name, "subtitle": f"{l.category} · KES {l.price:,.0f}",
            "href": f"/listings/{l.id}", "meta": _status(l.status),
        } for l in listings],
        "orders": [{
            "id": o.id, "label": f"{o.reference} · {o.status.replace('_', ' ')}",
            "subtitle": f"{o.currency} {(o.total_minor or o.requested_subtotal_minor or 0) / 100:,.2f}",
            "href": f"/orders?order={o.id}", "meta": o.status, "store_id": o.store_id, "buyer_id": o.buyer_id, "seller_id": o.seller_id,
        } for o in orders],
        "complaints": [{
            "id": c.id, "label": c.subject, "subtitle": c.body[:120],
            "href": f"/complaints?id={c.id}", "meta": c.status,
            "related_store_id": c.related_store_id, "related_listing_id": c.related_listing_id, "related_user_id": c.related_user_id,
        } for c in complaints],
        "disputes": [{
            "id": d.id, "label": f"Dispute {d.dispute_type or 'case'}",
            "subtitle": f"Deal {d.deal_id}", "href": f"/disputes/{d.id}", "meta": _status(d.state),
            "deal_id": d.deal_id,
        } for d in disputes],
        "notifications": [{
            "id": n.id, "label": n.title, "subtitle": n.body[:120],
            "href": f"/orders?order={n.order_id}", "meta": n.push_state,
            "order_id": n.order_id,
        } for n in notifications],
    }
    return {
        "query": q,
        "groups": groups,
        "counts": {k: len(v) for k, v in groups.items()},
        "total": sum(len(v) for v in groups.values()),
        "generated_at": _iso(datetime.utcnow()),
    }


async def run_maintenance_sync() -> dict:
    """Entry point for the periodic worker sweep. Commits its own session."""
    from api.database import AsyncSessionLocal

    async with AsyncSessionLocal() as db:
        await sync_state(db)
        await db.commit()
    return {"ok": True}
