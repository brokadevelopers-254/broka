"""Device sync states - where each phone is in the offline sync.

One row per (account, device). The device is the app install, named by the
random id the app sends (`device_id`, flutter_app/lib/services/
device_identity.dart), not by its push token: an APK built without Firebase
has no push token, and a token changes with Firebase's refreshes. The id is
not a credential. Which account is syncing is the access token's to say,
every read is scoped to that account, and a second account on the same
phone gets a row of its own.

For each stream the app syncs - "messages" (the chat messages behind
message_deliveries) and "events" (the order updates in
store_order_notifications) - the row keeps:

  <stream>_cursor_at / _cursor_id  the (created_at, id) of the last record
                                   of the newest page the device stored in
                                   full
  <stream>_recent                  JSON [[id, created_at], ...]: what the
                                   device acknowledged in the window just
                                   behind that cursor (api/core/device_sync.py)

created_at is the baseline: a device is handed what happened after it first
synced, not the account's whole history - that is what each conversation's
history and the order feed are for.

A new table, so init_db()'s create_all() creates it. There is deliberately
no schema revision: without the table the sync answers exactly as it did
before this existed (per account; api/core/device_sync.py logs
DEVICE_SYNC_UNAVAILABLE), so a replica has nothing to wait for. Timestamps
are naive UTC, like every other DateTime column here.
"""
from __future__ import annotations

import uuid
from datetime import datetime

from sqlalchemy import Column, DateTime, ForeignKey, Index, String, Text, UniqueConstraint

from api.database import Base


class DeviceSyncState(Base):
    __tablename__ = "device_sync_states"

    id                 = Column(String, primary_key=True, default=lambda: str(uuid.uuid4()))
    user_id            = Column(String, ForeignKey("users.id"), nullable=False)
    device_id          = Column(String(64), nullable=False)
    platform           = Column(String(16), nullable=True)
    # The baseline: this device first synced for this account here.
    created_at         = Column(DateTime, nullable=False, default=datetime.utcnow)
    # The last sync this device started, for pruning devices that are gone.
    last_seen_at       = Column(DateTime, nullable=False, default=datetime.utcnow)
    updated_at         = Column(DateTime, nullable=False, default=datetime.utcnow)

    messages_cursor_at = Column(DateTime, nullable=True)
    messages_cursor_id = Column(String(64), nullable=True)
    messages_recent    = Column(Text, nullable=True)

    events_cursor_at   = Column(DateTime, nullable=True)
    events_cursor_id   = Column(String(64), nullable=True)
    events_recent      = Column(Text, nullable=True)

    __table_args__ = (
        UniqueConstraint("user_id", "device_id", name="uq_device_sync_states_user_device"),
        # The per-account cap and the pruning of devices not seen for months.
        Index("ix_device_sync_states_user_seen", "user_id", "last_seen_at"),
        Index("ix_device_sync_states_seen", "last_seen_at"),
    )
