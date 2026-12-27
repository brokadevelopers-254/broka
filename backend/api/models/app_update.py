"""Administrator "new app update" notifications (api/domains/app_updates).

One row per announcement an administrator sent about a new BROKA app build:
what was said, whether the download link was included, which channels were
chosen and the ids of the records that carry it - the in-app announcement
(service_communications) and the SMS broadcast (admin_notifications). Those
deliveries keep their own rows, ledgers and workers; this table is the
history the App update screen lists.

The table comes from init_db()'s create_all (schema revision 33).
"""
from __future__ import annotations

import uuid
from datetime import datetime

from sqlalchemy import Column, DateTime, ForeignKey, Index, String, Text

from api.database import Base


class AppUpdateNotification(Base):
    __tablename__ = "app_update_notifications"

    id = Column(String(36), primary_key=True, default=lambda: str(uuid.uuid4()))
    # "2.3.1" when the administrator named the release, else NULL.
    version = Column(String(32), nullable=True)
    # The in-app announcement's title (NULL when only SMS was chosen).
    title = Column(String(160), nullable=True)
    message = Column(Text, nullable=False)
    # The link that was included, NULL when the administrator left it out.
    download_link = Column(String(512), nullable=True)
    channels_json = Column(Text, nullable=False)
    # sent | sending | pending_approval | failed (derived on read; the stored
    # value is the state when the row was written).
    status = Column(String(24), nullable=False, default="sending")
    communication_id = Column(String(36), nullable=True)
    broadcast_id = Column(String(36), nullable=True)
    approval_id = Column(String(36), nullable=True)
    # When the SMS is staged for approval the broadcast does not exist yet;
    # this is the digest its queue row will carry, so the history can find it
    # once a second administrator approves.
    broadcast_key = Column(String(64), nullable=True)
    # sha256(admin id + path + client key): a retried request updates its row
    # instead of listing the same announcement twice.
    idempotency_key = Column(String(64), nullable=True, unique=True)
    created_by_id = Column(String(36), ForeignKey("users.id"), nullable=False)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        Index("ix_app_update_notifications_created", "created_at"),
    )
