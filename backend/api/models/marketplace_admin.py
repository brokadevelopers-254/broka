"""Phase 2 marketplace administration tables.

All five are brand-new tables, created by init_db()'s create_all() once
imported there. The current moderation flags live on the `stores` and
`listings` rows themselves (their columns are added in database.py's
`migrations` list); these tables hold the histories, editorial placements
and order-investigation records.

Invariants encoded here rather than in prose:
  * Moderation histories are append-only in the application: nothing in
    admin_marketplace updates or deletes an event row.
  * An order investigation references one order uniquely; its notes are
    separate append-only rows so a later note never rewrites an earlier one.
  * A featured placement is editorial metadata with its own start, expiry
    and reason. It never touches views or other popularity counters.
"""
from __future__ import annotations

import uuid
from datetime import datetime

import sqlalchemy as sa

from api.database import Base


def _uuid() -> str:
    return str(uuid.uuid4())


class StoreModerationEvent(Base):
    __tablename__ = "store_moderation_events"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    store_id = sa.Column(sa.String, sa.ForeignKey("stores.id", ondelete="CASCADE"), nullable=False, index=True)
    # suspend | reinstate | pause_orders | resume_orders | investigate | note | suspension_expired
    action = sa.Column(sa.String(32), nullable=False, index=True)
    from_state = sa.Column(sa.Text, nullable=True)
    to_state = sa.Column(sa.Text, nullable=True)
    reason = sa.Column(sa.Text, nullable=False)
    notes = sa.Column(sa.Text, nullable=True)
    # A user id, or "system" for an automatic suspension expiry.
    actor_id = sa.Column(sa.String(64), nullable=False)
    version = sa.Column(sa.Integer, nullable=False, default=1)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow, index=True)

    __table_args__ = (
        sa.Index("ix_store_moderation_events_store_created", "store_id", "created_at"),
    )


class ListingModerationEvent(Base):
    __tablename__ = "listing_moderation_events"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    listing_id = sa.Column(sa.String, sa.ForeignKey("listings.id", ondelete="CASCADE"), nullable=False, index=True)
    # hide | restrict | restore | note | review_report | restriction_expired
    action = sa.Column(sa.String(32), nullable=False, index=True)
    from_state = sa.Column(sa.Text, nullable=True)
    to_state = sa.Column(sa.Text, nullable=True)
    reason = sa.Column(sa.Text, nullable=False)
    notes = sa.Column(sa.Text, nullable=True)
    restricted_until = sa.Column(sa.DateTime, nullable=True)
    actor_id = sa.Column(sa.String(64), nullable=False)
    version = sa.Column(sa.Integer, nullable=False, default=1)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow, index=True)

    __table_args__ = (
        sa.Index("ix_listing_moderation_events_listing_created", "listing_id", "created_at"),
    )


class FeaturedPlacement(Base):
    __tablename__ = "featured_placements"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    listing_id = sa.Column(sa.String, sa.ForeignKey("listings.id", ondelete="CASCADE"), nullable=False, index=True)
    starts_at = sa.Column(sa.DateTime, nullable=False, index=True)
    expires_at = sa.Column(sa.DateTime, nullable=False, index=True)
    reason = sa.Column(sa.Text, nullable=False)
    # scheduled | active | expired | removed (kept in sync with the clock)
    status = sa.Column(sa.String(16), nullable=False, default="scheduled", index=True)
    created_by = sa.Column(sa.String(64), nullable=False)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)
    removed_by = sa.Column(sa.String(64), nullable=True)
    removed_at = sa.Column(sa.DateTime, nullable=True)
    removal_reason = sa.Column(sa.Text, nullable=True)


class StoreOrderInvestigation(Base):
    __tablename__ = "store_order_investigations"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    order_id = sa.Column(sa.String, sa.ForeignKey("store_orders.id", ondelete="CASCADE"), nullable=False, unique=True, index=True)
    state = sa.Column(sa.String(16), nullable=False, default="open", index=True)  # open | investigating | resolved
    flagged = sa.Column(sa.Boolean, nullable=False, default=False)
    flag_reason = sa.Column(sa.Text, nullable=True)
    flagged_by = sa.Column(sa.String(64), nullable=True)
    flagged_at = sa.Column(sa.DateTime, nullable=True)

    escalated = sa.Column(sa.Boolean, nullable=False, default=False)
    escalation_note = sa.Column(sa.Text, nullable=True)
    escalated_by = sa.Column(sa.String(64), nullable=True)
    escalated_at = sa.Column(sa.DateTime, nullable=True)

    # An administrative hold on further admin review only - it never changes
    # the order's lifecycle status, stock or payment state.
    restriction_kind = sa.Column(sa.String(32), nullable=True)
    restriction_reason = sa.Column(sa.Text, nullable=True)
    restricted_by = sa.Column(sa.String(64), nullable=True)
    restricted_at = sa.Column(sa.DateTime, nullable=True)

    resolution = sa.Column(sa.Text, nullable=True)
    resolution_note = sa.Column(sa.Text, nullable=True)
    resolved_by = sa.Column(sa.String(64), nullable=True)
    resolved_at = sa.Column(sa.DateTime, nullable=True)

    version = sa.Column(sa.Integer, nullable=False, default=1)
    updated_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow)


class StoreOrderInvestigationNote(Base):
    __tablename__ = "store_order_investigation_notes"

    id = sa.Column(sa.String(36), primary_key=True, default=_uuid)
    order_id = sa.Column(sa.String, sa.ForeignKey("store_orders.id", ondelete="CASCADE"), nullable=False, index=True)
    # investigate | note | flag | unflag | escalate | restrict | restore | resolve
    kind = sa.Column(sa.String(24), nullable=False)
    reason = sa.Column(sa.Text, nullable=False)
    note = sa.Column(sa.Text, nullable=True)
    actor_id = sa.Column(sa.String(64), nullable=False)
    created_at = sa.Column(sa.DateTime, nullable=False, default=datetime.utcnow, index=True)

    __table_args__ = (
        sa.Index("ix_store_order_investigation_notes_order_created", "order_id", "created_at"),
    )
