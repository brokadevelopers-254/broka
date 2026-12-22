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


class AdminNotificationSender(Base):
    __tablename__ = "admin_notification_senders"

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    email = Column(String(254), nullable=False, unique=True, index=True)
    verified_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    created_by_id = Column(String(36), ForeignKey("users.id"), nullable=False)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)


class AdminNotificationBroadcast(Base):
    __tablename__ = "admin_notification_broadcasts"

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    channel = Column(String(8), nullable=False)
    subject = Column(String(200), nullable=True)
    body = Column(Text, nullable=False)
    audience_json = Column(Text, nullable=False)
    sender_email = Column(String(254), nullable=True)
    status = Column(String(24), nullable=False, default="queuing")
    queue_complete = Column(Boolean, nullable=False, default=False)
    recipient_count = Column(Integer, nullable=False, default=0)
    idempotency_key = Column(String(64), nullable=True, unique=True)
    request_fingerprint = Column(String(64), nullable=False)
    created_by_id = Column(String(36), ForeignKey("users.id"), nullable=False)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow, index=True)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    completed_at = Column(DateTime, nullable=True)

    __table_args__ = (
        CheckConstraint("channel IN ('sms','email')", name="ck_admin_notification_channel"),
        CheckConstraint(
            "status IN ('queuing','queued','processing','completed','failed','cancelled')",
            name="ck_admin_notification_status",
        ),
        Index("ix_admin_notification_queue", "queue_complete", "status", "created_at"),
    )
