"""HTTP contracts for Phase 2 marketplace administration.

Mounted at /admin/marketplace. Every route resolves a live admin session
with MFA verified (Phase 1 admin_security); sensitive state-changing
actions additionally require recent step-up reauthentication. All
mutations require a written reason and write an audit row.

What this router deliberately never exposes:
  * suspending an account when suspending a store (different columns);
  * changing a listing's seller lifecycle status (`Listing.status`);
  * changing an order's status, stock, payment reports or escrow funds, or
    acting as the buyer or seller.
"""
from __future__ import annotations

from datetime import datetime
from typing import Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_security import (
    AdminActor, get_security_settings, require_admin_actor, require_reauthenticated,
)
from api.core.client_ip import client_ip_or_none
from api.core.permissions import Permission
from api.database import get_db

from . import service

router = APIRouter()


def _mfa_ok(actor: AdminActor) -> None:
    if not actor.session.mfa_verified_at:
        raise HTTPException(
            status_code=403,
            detail="Multi-factor authentication verification is required.",
            headers={"X-Error-Code": "MFA_REQUIRED"},
        )


async def _guard(db: AsyncSession, actor: AdminActor, perm: Permission, *, reauth: bool = False) -> None:
    _mfa_ok(actor)
    if not actor.has_permission(perm):
        raise HTTPException(status_code=403, detail=f"Missing permission: {perm.value}")
    if reauth:
        settings_row = await get_security_settings(db)
        require_reauthenticated(actor, int(settings_row.reauth_window_seconds or 300))


async def _guard_any(db: AsyncSession, actor: AdminActor, *perms: Permission) -> None:
    _mfa_ok(actor)
    if not any(actor.has_permission(p) for p in perms):
        raise HTTPException(status_code=403, detail=f"Missing permission: one of {', '.join(p.value for p in perms)}")


# ── Request bodies ──────────────────────────────────────────────────────────

class StoreActionIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action: Literal["suspend", "reinstate", "pause_orders", "resume_orders", "investigate", "note"]
    reason: str = Field(min_length=3, max_length=500)
    notes: Optional[str] = Field(default=None, max_length=2000)
    expected_version: int = Field(ge=1)
    suspended_until: Optional[datetime] = None


class ListingActionIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action: Literal["hide", "restrict", "restore", "note", "review_report"]
    reason: str = Field(min_length=3, max_length=500)
    notes: Optional[str] = Field(default=None, max_length=2000)
    expected_version: int = Field(ge=1)
    restricted_until: Optional[datetime] = None


class FeaturedCreateIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    listing_id: str = Field(min_length=1, max_length=64)
    starts_at: Optional[datetime] = None
    expires_at: datetime
    reason: str = Field(min_length=3, max_length=500)


class FeaturedRemoveIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    reason: str = Field(min_length=3, max_length=500)


class OrderActionIn(BaseModel):
    model_config = ConfigDict(extra="forbid")
    action: Literal["investigate", "note", "flag", "unflag", "escalate", "restrict", "restore", "resolve"]
    reason: str = Field(min_length=3, max_length=500)
    notes: Optional[str] = Field(default=None, max_length=2000)
    restriction_kind: Optional[Literal["payment_review", "delivery_review", "fraud_review", "other"]] = None
    expected_version: Optional[int] = Field(default=None, ge=0)


# ── Stores ──────────────────────────────────────────────────────────────────

@router.get("/stores")
async def marketplace_stores(
    search: Optional[str] = Query(None, max_length=100),
    status: Optional[str] = Query(None),
    orders_paused: Optional[bool] = None,
    attention: Optional[str] = Query(None),
    owner_id: Optional[str] = Query(None, max_length=64),
    include_deleted: bool = False,
    sort: str = Query("newest"),
    date_from: Optional[datetime] = Query(None),
    date_to: Optional[datetime] = Query(None),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_STORES, Permission.MANAGE_STORES)
    return await service.list_stores(
        db, search=search, status=status, orders_paused=orders_paused,
        attention=attention, owner_id=owner_id, include_deleted=include_deleted,
        sort=sort, date_from=date_from, date_to=date_to, limit=limit, offset=offset,
    )


@router.get("/stores/{store_id}")
async def marketplace_store_detail(
    store_id: str,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_STORES, Permission.MANAGE_STORES)
    return await service.get_store_detail(db, store_id)


@router.post("/stores/{store_id}/actions")
async def marketplace_store_action(
    store_id: str, body: StoreActionIn, request: Request,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    # Suspend/reinstate are the sanctions with cross-session consequences;
    # they need fresh step-up reauthentication.
    needs_reauth = body.action in ("suspend", "reinstate")
    await _guard(db, actor, Permission.MANAGE_STORES, reauth=needs_reauth)
    return await service.apply_store_action(
        db, store_id, action=body.action, reason=body.reason, notes=body.notes,
        expected_version=body.expected_version, suspended_until=body.suspended_until,
        actor_id=actor.user_id, ip_address=client_ip_or_none(request),
    )


# ── Listings ────────────────────────────────────────────────────────────────

@router.get("/listings")
async def marketplace_listings(
    search: Optional[str] = Query(None, max_length=100),
    status: Optional[str] = Query(None),
    moderation: Optional[str] = Query(None),
    category: Optional[str] = Query(None, max_length=100),
    store_id: Optional[str] = Query(None, max_length=64),
    seller_id: Optional[str] = Query(None, max_length=64),
    featured: Optional[bool] = None,
    sort: str = Query("newest"),
    date_from: Optional[datetime] = Query(None),
    date_to: Optional[datetime] = Query(None),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_LISTINGS, Permission.MODERATE_LISTINGS)
    return await service.list_listings(
        db, search=search, status=status, moderation=moderation, category=category,
        store_id=store_id, seller_id=seller_id, featured=featured,
        sort=sort, date_from=date_from, date_to=date_to, limit=limit, offset=offset,
    )


@router.get("/listings/repeat-offenders")
async def marketplace_repeat_offenders(
    window_days: int = Query(90, ge=1, le=365),
    min_actions: int = Query(2, ge=1, le=100),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_LISTINGS, Permission.MODERATE_LISTINGS)
    return await service.list_repeat_offenders(
        db, window_days=window_days, min_actions=min_actions, limit=limit, offset=offset,
    )


@router.get("/listings/{listing_id}")
async def marketplace_listing_detail(
    listing_id: str,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_LISTINGS, Permission.MODERATE_LISTINGS)
    return await service.get_listing_detail(db, listing_id)


@router.post("/listings/{listing_id}/actions")
async def marketplace_listing_action(
    listing_id: str, body: ListingActionIn, request: Request,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    needs_reauth = body.action in ("hide", "restrict", "restore")
    await _guard(db, actor, Permission.MODERATE_LISTINGS, reauth=needs_reauth)
    return await service.apply_listing_action(
        db, listing_id, action=body.action, reason=body.reason, notes=body.notes,
        expected_version=body.expected_version, restricted_until=body.restricted_until,
        actor_id=actor.user_id, ip_address=client_ip_or_none(request),
    )


# ── Featured placements ─────────────────────────────────────────────────────

@router.get("/featured")
async def marketplace_featured(
    state: Optional[str] = Query(None),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_LISTINGS, Permission.MANAGE_FEATURED)
    return await service.list_featured(db, state=state, limit=limit, offset=offset)


@router.post("/featured", status_code=201)
async def marketplace_featured_create(
    body: FeaturedCreateIn, request: Request,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard(db, actor, Permission.MANAGE_FEATURED, reauth=True)
    return await service.create_featured(
        db, listing_id=body.listing_id, starts_at=body.starts_at, expires_at=body.expires_at,
        reason=body.reason, actor_id=actor.user_id, ip_address=client_ip_or_none(request),
    )


@router.post("/featured/{placement_id}/remove")
async def marketplace_featured_remove(
    placement_id: str, body: FeaturedRemoveIn, request: Request,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard(db, actor, Permission.MANAGE_FEATURED, reauth=True)
    return await service.remove_featured(
        db, placement_id, reason=body.reason, actor_id=actor.user_id, ip_address=client_ip_or_none(request),
    )


# ── Orders control centre ───────────────────────────────────────────────────

@router.get("/orders")
async def marketplace_orders(
    view: Optional[str] = Query(None),
    status: Optional[str] = Query(None),
    store_id: Optional[str] = Query(None, max_length=64),
    seller_id: Optional[str] = Query(None, max_length=64),
    buyer_id: Optional[str] = Query(None, max_length=64),
    search: Optional[str] = Query(None, max_length=100),
    sort: str = Query("newest"),
    date_from: Optional[datetime] = Query(None),
    date_to: Optional[datetime] = Query(None),
    limit: int = Query(50, ge=1, le=200),
    offset: int = Query(0, ge=0),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_ORDERS, Permission.INVESTIGATE_ORDERS)
    return await service.list_orders(
        db, view=view, status=status, store_id=store_id, seller_id=seller_id, buyer_id=buyer_id,
        search=search, sort=sort, date_from=date_from, date_to=date_to, limit=limit, offset=offset,
    )


@router.get("/orders/{order_id}")
async def marketplace_order_detail(
    order_id: str,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(db, actor, Permission.VIEW_ORDERS, Permission.INVESTIGATE_ORDERS)
    return await service.get_order_detail(
        db, order_id, include_conversations=actor.has_permission(Permission.VIEW_ORDER_CONVERSATIONS),
    )


@router.post("/orders/{order_id}/actions")
async def marketplace_order_action(
    order_id: str, body: OrderActionIn, request: Request,
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    needs_reauth = body.action in ("restrict", "resolve")
    await _guard(db, actor, Permission.INVESTIGATE_ORDERS, reauth=needs_reauth)
    return await service.apply_order_action(
        db, order_id, action=body.action, reason=body.reason, notes=body.notes,
        restriction_kind=body.restriction_kind, expected_version=body.expected_version,
        actor_id=actor.user_id, ip_address=client_ip_or_none(request),
    )


# ── Unified investigation ───────────────────────────────────────────────────

@router.get("/investigate")
async def marketplace_investigate(
    q: str = Query(..., min_length=2, max_length=100),
    limit: int = Query(10, ge=1, le=50),
    actor: AdminActor = Depends(require_admin_actor),
    db: AsyncSession = Depends(get_db),
):
    await _guard_any(
        db, actor,
        Permission.VIEW_USERS, Permission.VIEW_STORES, Permission.VIEW_LISTINGS, Permission.VIEW_ORDERS,
    )
    return await service.investigate_search(db, query=q, limit=limit)
