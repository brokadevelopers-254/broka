"""Administrator SMS and email broadcasts (api/domains/admin_notifications).

Two tables, created by init_db()'s create_all; columns added after the
first release are in init_db()'s migrations list.

  admin_notification_senders     the email addresses an administrator has
                                 proven with a one-time code, beyond the
                                 configured BROKA_ADMIN_EMAIL_FROM. Removing
                                 one keeps the row (revoked_at) so every
                                 broadcast still names who it came from.
  admin_notification_broadcasts  one row per campaign: what was said, to
                                 which audience, why (announcement or
                                 marketing - the consent rule differs), when
                                 it starts, and the delivery totals last seen.
                                 Each recipient is a notification_deliveries
                                 row (source_kind "admin_notification").

The raw status column only ever holds the values its CHECK constraint
allows (the constraint shipped with the first release and SQLite cannot
alter it). "scheduled" and "cancelling" are not stored: the API derives the
status it shows from status, queue_complete, scheduled_for and the
deliveries (service.display_status).
"""
from __future__ import annotations

import uuid
from datetime import datetime

from sqlalchemy import (
    Boolean, CheckConstraint, Column, DateTime, ForeignKey, Index, Integer,
    String, Text,
)

from api.database import Base


ADMIN_NOTIFICATION_SOURCE = "admin_notification"
ACCOUNT_PHONE = "account_phone"
ACCOUNT_EMAIL = "account_email"

PURPOSE_ANNOUNCEMENT = "announcement"
PURPOSE_MARKETING = "marketing"
PURPOSES = (PURPOSE_ANNOUNCEMENT, PURPOSE_MARKETING)


class AdminNotificationSender(Base):
    __tablename__ = "admin_notification_senders"

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    email = Column(String(254), nullable=False, unique=True, index=True)
    # The name inboxes show beside the address ("BROKA Marketing"). NULL:
    # the bare address.
    display_name = Column(String(80), nullable=True)
    verified_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    created_by_id = Column(String(36), ForeignKey("users.id"), nullable=False)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    updated_at = Column(DateTime, nullable=True)
    # Removed by an administrator: no new broadcast may use it, and adding it
    # again takes a new one-time code. A plain column, not a foreign key, so
    # the record survives whoever removed it.
    revoked_at = Column(DateTime, nullable=True)
    revoked_by_id = Column(String(36), nullable=True)


class AdminNotificationBroadcast(Base):
    __tablename__ = "admin_notification_broadcasts"

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    channel = Column(String(8), nullable=False)
    # announcement: service information every eligible user may receive.
    # marketing: offers and promotions - only people who said yes to them.
    purpose = Column(String(16), nullable=False, default=PURPOSE_ANNOUNCEMENT)
    subject = Column(String(200), nullable=True)
    body = Column(Text, nullable=False)
    audience_json = Column(Text, nullable=False)
    sender_email = Column(String(254), nullable=True)
    # The From name as it was when the broadcast was queued: renaming the
    # sender later does not change mail already on its way.
    sender_name = Column(String(80), nullable=True)
    status = Column(String(24), nullable=False, default="queuing")
    queue_complete = Column(Boolean, nullable=False, default=False)
    recipient_count = Column(Integer, nullable=False, default=0)
    idempotency_key = Column(String(64), nullable=True, unique=True)
    request_fingerprint = Column(String(64), nullable=False)
    created_by_id = Column(String(36), ForeignKey("users.id"), nullable=False)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow, index=True)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    completed_at = Column(DateTime, nullable=True)
    # When sending may start (naive UTC). NULL: at once. The audience of an
    # "all users" broadcast is read when it starts, not when it was queued.
    scheduled_for = Column(DateTime, nullable=True)
    # SMS only: hold texts that come due between 21:00 and 07:00 Kenya time.
    respect_quiet_hours = Column(Boolean, nullable=False, default=True)
    cancelled_at = Column(DateTime, nullable=True)
    cancelled_by_id = Column(String(36), nullable=True)
    # Why the whole broadcast stopped (the provider refused the sender, the
    # channel is not configured), when it did.
    failure_reason = Column(String(64), nullable=True)
    # The delivery totals as last counted (JSON). The delivery rows are
    # pruned after RETENTION_DAYS; these totals are what history shows then.
    delivery_stats = Column(Text, nullable=True)
    # SMS cost estimate when it was queued: billable segments per text and
    # the whole broadcast in minor units of the provider's currency.
    sms_segments = Column(Integer, nullable=True)
    estimated_cost_minor = Column(Integer, nullable=True)
    cost_currency = Column(String(3), nullable=True)

    __table_args__ = (
        CheckConstraint("channel IN ('sms','email')", name="ck_admin_notification_channel"),
        CheckConstraint(
            "status IN ('queuing','queued','processing','completed','failed','cancelled')",
            name="ck_admin_notification_status",
        ),
        Index("ix_admin_notification_queue", "queue_complete", "status", "created_at"),
    )
