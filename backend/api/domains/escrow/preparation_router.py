"""Preparation-context endpoints for external escrow services.

Mounted at `/escrow-preparations`. A row here is ONLY a Broka preparation
draft owned by `current_user["id"]`: it never creates or mutates a `Deal`,
`StoreOrder` or `ExternalEscrow`, never quotes a fee and never starts a
payment. `POST` is an idempotent upsert keyed on the caller-supplied session
id, so going back and forward through the journey updates the same draft
instead of piling up duplicate preparation records.
"""
from __future__ import annotations

import re
from typing import Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query
from pydantic import BaseModel, Field, field_validator
from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from api.database import get_db
from api.models.escrow_preparation import (
    PREP_STATUS_DRAFT,
    EscrowPreparationContext,
)
from api.security import get_current_user

router = APIRouter()

# Reference ids and session ids are identifiers, not user text; restricting
# their shape keeps odd strings out of path segments and query filters.
_ID_RE = re.compile(r"^[A-Za-z0-9_-]{1,64}$")
_DOMAIN_RE = re.compile(r"^(?:[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,24}$")


def _clean_id(v: Optional[str]) -> Optional[str]:
    if v is None:
        return None
    s = v.strip()
    if not s:
        return None
    if not _ID_RE.match(s):
        raise ValueError("Invalid reference id")
    return s


class EscrowPreparationUpsert(BaseModel):
    id: Optional[str] = Field(default=None, max_length=64)
    provider_id: Optional[str] = Field(default=None, min_length=1, max_length=40)
    provider_domain: Optional[str] = Field(default=None, min_length=4, max_length=120)
    counterparty_id: Optional[str] = Field(default=None, max_length=64)
    deal_id: Optional[str] = Field(default=None, max_length=64)
    listing_id: Optional[str] = Field(default=None, max_length=64)
    order_id: Optional[str] = Field(default=None, max_length=64)
    store_id: Optional[str] = Field(default=None, max_length=64)
    conversation_listing_id: Optional[str] = Field(default=None, max_length=64)
    conversation_store_id: Optional[str] = Field(default=None, max_length=64)
    item_description: Optional[str] = Field(default=None, max_length=200)
    amount: Optional[float] = Field(default=None, gt=0, le=100_000_000)
    currency: Optional[str] = Field(default=None, min_length=3, max_length=8)
    role: Optional[Literal["buyer", "seller"]] = None
    status: Optional[Literal["DRAFT", "DETAILS_CONFIRMED", "READY_FOR_PROVIDER"]] = None

    @field_validator(
        "id", "counterparty_id", "deal_id", "listing_id", "order_id",
        "store_id", "conversation_listing_id", "conversation_store_id",
    )
    @classmethod
    def _ids(cls, v: Optional[str]) -> Optional[str]:
        return _clean_id(v)

    @field_validator("provider_id")
    @classmethod
    def _provider(cls, v: Optional[str]) -> Optional[str]:
        if v is None:
            return None
        s = v.strip()
        if not s:
            raise ValueError("Invalid provider id")
        return s

    @field_validator("item_description")
    @classmethod
    def _item(cls, v: Optional[str]) -> Optional[str]:
        if v is None:
            return None
        s = " ".join(v.split())[:200].strip()
        return s or None

    @field_validator("provider_domain")
    @classmethod
    def _domain(cls, v: Optional[str]) -> Optional[str]:
        if v is None:
            return None
        s = v.strip().lower().removeprefix("www.")
        if not _DOMAIN_RE.match(s):
            raise ValueError("Invalid provider domain")
        return s

    @field_validator("currency")
    @classmethod
    def _currency(cls, v: Optional[str]) -> Optional[str]:
        if v is None:
            return None
        s = v.strip().upper()
        if not re.fullmatch(r"[A-Z]{3,8}", s):
            raise ValueError("Invalid currency code")
        return s


def _dict(row: EscrowPreparationContext) -> dict:
    return {
        "id": row.id,
        "user_id": row.user_id,
        "counterparty_id": row.counterparty_id,
        "deal_id": row.deal_id,
        "listing_id": row.listing_id,
        "order_id": row.order_id,
        "store_id": row.store_id,
        "conversation_listing_id": row.conversation_listing_id,
        "conversation_store_id": row.conversation_store_id,
        "provider_id": row.provider_id,
        "provider_domain": row.provider_domain,
        "item_description": row.item_description,
        "amount": row.amount,
        "currency": row.currency,
        "role": row.role,
        # Broka preparation state only - never a provider payment status.
        "status": row.status,
        "created_at": row.created_at.isoformat() if row.created_at else None,
        "updated_at": row.updated_at.isoformat() if row.updated_at else None,
    }


def _apply(row: EscrowPreparationContext, data: dict, *, creating: bool) -> None:
    if "provider_id" in data and data["provider_id"] is not None:
        row.provider_id = data["provider_id"].strip()
    if "provider_domain" in data and data["provider_domain"] is not None:
        row.provider_domain = data["provider_domain"]
    for key in (
        "counterparty_id", "deal_id", "listing_id", "order_id", "store_id",
        "conversation_listing_id", "conversation_store_id",
        "item_description", "amount", "role", "status",
    ):
        if key in data:
            setattr(row, key, data[key])
    if "currency" in data and data["currency"] is not None:
        row.currency = data["currency"]
    if creating:
        if not row.provider_id or not row.provider_domain:
            raise HTTPException(status_code=422, detail="provider_id and provider_domain are required")
        row.status = data.get("status") or PREP_STATUS_DRAFT


async def _owned_row(db: AsyncSession, prep_id: str, user_id: str) -> EscrowPreparationContext:
    row = (await db.execute(
        select(EscrowPreparationContext).where(EscrowPreparationContext.id == prep_id)
    )).scalars().first()
    if row is None:
        raise HTTPException(status_code=404, detail="Preparation not found")
    # Never expose or modify another person's preparation context.
    if row.user_id != user_id:
        raise HTTPException(status_code=403, detail="Not your preparation")
    return row


@router.get("")
async def list_preparations(
    provider_id: Optional[str] = Query(default=None, max_length=40),
    deal_id: Optional[str] = Query(default=None, max_length=64),
    limit: int = Query(default=50, ge=1, le=100),
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    q = select(EscrowPreparationContext).where(
        EscrowPreparationContext.user_id == current_user["id"]
    )
    if provider_id:
        q = q.where(EscrowPreparationContext.provider_id == provider_id)
    if deal_id:
        q = q.where(EscrowPreparationContext.deal_id == deal_id)
    rows = (await db.execute(
        q.order_by(EscrowPreparationContext.updated_at.desc(), EscrowPreparationContext.id).limit(limit)
    )).scalars().all()
    return [_dict(r) for r in rows]


@router.get("/{prep_id}")
async def get_preparation(
    prep_id: str,
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    row = await _owned_row(db, prep_id, current_user["id"])
    return _dict(row)


@router.post("")
async def upsert_preparation(
    body: EscrowPreparationUpsert,
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    """Create or update the caller's own draft by session id.

    Keyed on `(id)` only after checking `user_id`: a caller who supplies an id
    that belongs to someone else gets 403 and cannot overwrite or hijack it.
    """
    user_id = current_user["id"]
    data = body.model_dump(exclude_unset=True)

    if body.id is not None:
        existing = (await db.execute(
            select(EscrowPreparationContext).where(EscrowPreparationContext.id == body.id)
        )).scalars().first()
        if existing is not None:
            if existing.user_id != user_id:
                raise HTTPException(status_code=403, detail="Not your preparation")
            _apply(existing, data, creating=False)
            await db.commit()
            return _dict(existing)

    row = EscrowPreparationContext(user_id=user_id, provider_id="", provider_domain="")
    if body.id is not None:
        row.id = body.id
    _apply(row, data, creating=True)
    db.add(row)
    try:
        await db.commit()
    except IntegrityError:
        # Concurrent retry with the same session id: the other request won the
        # insert. Update that one if it is ours, never duplicate or overwrite.
        await db.rollback()
        if body.id is None:
            raise HTTPException(status_code=409, detail="Could not save preparation")
        return await _apply_conflict_update(db, body.id, user_id, data)
    await db.refresh(row)
    return _dict(row)


async def _apply_conflict_update(
    db: AsyncSession, prep_id: str, user_id: str, data: dict,
) -> dict:
    row = await _owned_row(db, prep_id, user_id)
    _apply(row, data, creating=False)
    await db.commit()
    await db.refresh(row)
    return _dict(row)


@router.patch("/{prep_id}")
async def update_preparation(
    prep_id: str,
    body: EscrowPreparationUpsert,
    current_user: dict = Depends(get_current_user),
    db: AsyncSession = Depends(get_db),
):
    row = await _owned_row(db, prep_id, current_user["id"])
    data = body.model_dump(exclude_unset=True)
    # A row's identity never changes on update; `status` still constrained by Literal.
    _apply(row, data, creating=False)
    await db.commit()
    await db.refresh(row)
    return _dict(row)
