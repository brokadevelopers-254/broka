"""Lightweight Broka preparation contexts for external escrow providers.

A preparation context is ONLY a person's draft summary of a deal they intend
to set up on an external escrow service (Kenya Escrow, Kelele, ...). It is not
a `Deal` (api/database.py), not a `StoreOrder`, and never an `ExternalEscrow`
payment row: creating or updating one holds no money, charges no fee, creates
no provider transaction and proves neither provider acceptance nor payment.

Statuses are Broka's own preparation lifecycle only:
  DRAFT -> DETAILS_CONFIRMED -> READY_FOR_PROVIDER
(`status` is a plain string column, like ExternalEscrow's, so adding a Broka
label later never needs an enum migration.)

New table only: registered in init_db()'s model-import list so create_all()
creates it on fresh databases (no Alembic migration runs on deploy).
`user_id` is a real FK to the initiating user, who owns the row. Reference
ids (`deal_id`, `listing_id`, `order_id`, `counterparty_id`, `store_id`) are
plain strings rather than foreign keys - the same rule as UserFeedback:
a preparation draft can outlive a deleted listing/order and can point at
records whose lifecycle BROKA does not own.

Counterparty contact details typed for the provider's form (full name, phone,
email) are deliberately NOT columns here: they stay on the person's phone.
Only ids and deal terms needed to recognise and resume the context are saved.
"""
from __future__ import annotations

import uuid
from datetime import datetime

from sqlalchemy import Column, DateTime, Float, ForeignKey, Index, String

from api.database import Base

PREP_STATUS_DRAFT = "DRAFT"
PREP_STATUS_DETAILS_CONFIRMED = "DETAILS_CONFIRMED"
PREP_STATUS_READY_FOR_PROVIDER = "READY_FOR_PROVIDER"
PREPARATION_STATUSES = (
    PREP_STATUS_DRAFT,
    PREP_STATUS_DETAILS_CONFIRMED,
    PREP_STATUS_READY_FOR_PROVIDER,
)


def _uuid() -> str:
    return str(uuid.uuid4())


class EscrowPreparationContext(Base):
    __tablename__ = "escrow_preparation_contexts"

    id = Column(String(64), primary_key=True, default=_uuid)
    user_id = Column(String, ForeignKey("users.id"), nullable=False, index=True)
    counterparty_id = Column(String, nullable=True, index=True)

    # What this preparation is about, when known. Nullable is honest: a new
    # deal context starts DRAFT before item or amount is supplied.
    deal_id = Column(String, nullable=True, index=True)
    listing_id = Column(String, nullable=True)
    order_id = Column(String, nullable=True)
    store_id = Column(String, nullable=True)
    # Listing or store of the conversation the journey started from, so a
    # draft remembers which conversation it belongs to even when item/order
    # differs.
    conversation_listing_id = Column(String, nullable=True)
    conversation_store_id = Column(String, nullable=True)

    # Selected provider from BROKA's directory (its row id and canonical
    # domain). Plain strings, not FKs: catalogue ids are managed by seed/admin
    # and a provider may be suspended later while the draft remains.
    provider_id = Column(String(40), nullable=False, index=True)
    provider_domain = Column(String(120), nullable=False)

    item_description = Column(String(200), nullable=True)
    amount = Column(Float, nullable=True)
    currency = Column(String(8), nullable=False, default="KES")
    role = Column(String(16), nullable=True)  # 'buyer' | 'seller' | NULL until confirmed
    status = Column(String(32), nullable=False, default=PREP_STATUS_DRAFT, index=True)

    created_at = Column(DateTime, default=datetime.utcnow, nullable=False)
    updated_at = Column(DateTime, default=datetime.utcnow, onupdate=datetime.utcnow, nullable=False)

    __table_args__ = (
        Index("ix_escrow_preparation_user_updated", "user_id", "updated_at"),
    )
