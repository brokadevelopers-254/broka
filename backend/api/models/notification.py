"""Store communications: who wants to be told how, the browsers that can be
told, and every attempt to tell someone on a channel - see
api/core/notification_outbox.py and NOTIFICATIONS.md ("Store
communications without the app").

Five tables, created by init_db()'s create_all (registered there):

  notification_preferences     one row per account: order texts, unanswered-
                               message texts, browser notifications, and
                               marketing texts (a separate consent, never
                               inferred from anything)
  notification_consent_events  every change to those, who made it and where
                               ("settings", "checkout", "messages", ...)
  web_push_subscriptions       one row per browser that turned notifications
                               on, bound to the account AND the signed-in
                               session that did it
  notification_deliveries      the outbox: one row per (thing to tell,
                               channel, destination) - an order update by SMS,
                               the same update to each browser - each with its
                               own state, attempts, claim, retry time, provider
                               reference, receipt and failure category
  conversation_reminders       the five-minute "still unanswered?" timer of a
                               store conversation, one per unanswered cycle
                               and side

StoreOrderNotification stays the business notification and the in-app feed
(and FCM's outbox); a delivery row only says what happened on one channel.
FCM-accepted, push-service-accepted and provider-accepted are all
`accepted`: never delivered, never read. `delivered` is written only from a
receipt - the SMS provider's delivery report, or the browser's service
worker saying it showed the notification - and `opened` only from a tap.

Ids that may outlive their rows (a session that was pruned, a message that
was deleted) are plain columns, not foreign keys: a delivery record must
never be what stops a row being written or removed. Timestamps are naive UTC.
"""
from __future__ import annotations

import uuid
from datetime import datetime

from sqlalchemy import Boolean, Column, DateTime, ForeignKey, Index, Integer, String, Text

from api.database import Base


def _uuid() -> str:
    return str(uuid.uuid4())


class NotificationPreference(Base):
    __tablename__ = "notification_preferences"

    user_id = Column(String, ForeignKey("users.id"), primary_key=True)
    # NULL: never chosen. The defaults (api/core/notification_preferences.py)
    # apply then - texts about orders and conversations the person is in are
    # transactional and on; browser notifications are on only for a browser
    # the person turned them on in; marketing is off. A sign-in code is never
    # read as a choice about any of them.
    order_sms = Column(Boolean, nullable=True)
    message_reminder_sms = Column(Boolean, nullable=True)
    browser_push = Column(Boolean, nullable=True)
    # Marketing texts are a different consent from transactional ones. Only
    # an administrator's marketing broadcast (api/domains/admin_notifications)
    # sends one, and only to accounts where this is true. Kept so the two can
    # never be merged by accident: only an explicit "yes" sets it.
    marketing_sms = Column(Boolean, nullable=False, default=False)
    # Offers and news by email: the same consent as marketing_sms, for email.
    # NULL or false: none are sent.
    marketing_email = Column(Boolean, nullable=True)
    # BROKA's announcements by email (an administrator's broadcast). On until
    # the person says no, here or with the unsubscribe link every one carries.
    announcement_email = Column(Boolean, nullable=True)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)


class NotificationConsentEvent(Base):
    """Append-only: what the person chose, when, and where they were."""
    __tablename__ = "notification_consent_events"

    id = Column(String, primary_key=True, default=_uuid)
    user_id = Column(String, ForeignKey("users.id"), nullable=False)
    preference = Column(String(32), nullable=False)
    value = Column(Boolean, nullable=False)
    # settings | checkout | messages | browser | system | email_link
    source = Column(String(32), nullable=False)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        Index("ix_notification_consent_events_user_created", "user_id", "created_at"),
    )


class WebPushSubscription(Base):
    """One browser's push subscription (the Push API's endpoint and keys).

    A browser subscription is not an account: the same browser can be signed
    in to by someone else tomorrow. So a row is bound to the session that
    turned it on (user_sessions.id, the access token's `sid`), and nothing is
    sent to it once that session has ended - signed out, revoked, suspended
    or expired - nor once another account has claimed the endpoint. The
    endpoint is unique: a browser belongs to one account at a time."""
    __tablename__ = "web_push_subscriptions"

    id = Column(String, primary_key=True, default=_uuid)
    user_id = Column(String, ForeignKey("users.id"), nullable=False)
    session_id = Column(String, nullable=True)
    # sha256 of the endpoint, the unique key: endpoints run to several
    # hundred characters, more than an index should carry.
    endpoint_hash = Column(String(64), nullable=False, unique=True)
    endpoint = Column(Text, nullable=False)
    # The browser's P-256 public key and auth secret (base64url), the
    # payload is encrypted to (RFC 8291). Not credentials of ours; still never
    # logged or returned.
    p256dh = Column(String(128), nullable=False)
    auth = Column(String(64), nullable=False)
    # "Chrome on Android": what the settings page lists. Derived from the
    # user agent; the user agent itself is not kept.
    label = Column(String(60), nullable=True)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    last_success_at = Column(DateTime, nullable=True)
    last_failure_at = Column(DateTime, nullable=True)
    # Consecutive refusals that are not "gone" (a 403 after the keys were
    # rotated): past MAX_REFUSALS the subscription is revoked.
    failure_count = Column(Integer, nullable=False, default=0)
    revoked_at = Column(DateTime, nullable=True)
    # signed_out | session_ended | expired | rejected | turned_off |
    # other_account | replaced
    revoke_reason = Column(String(32), nullable=True)

    __table_args__ = (
        Index("ix_web_push_subscriptions_user", "user_id", "revoked_at"),
        Index("ix_web_push_subscriptions_session", "session_id"),
    )


class NotificationDelivery(Base):
    """One attempt to tell one person one thing on one channel.

    Claimed with a conditional UPDATE (status pending -> sending) before
    anything is sent, so a request and a sweep on another replica never both
    send it; no transaction is open while the provider is called. A failure
    that a retry can fix goes back to pending with a later next_attempt_at;
    one that cannot is failed, with its category. The idempotency key makes
    a second plan for the same thing a no-op."""
    __tablename__ = "notification_deliveries"

    id = Column(String, primary_key=True, default=_uuid)
    idempotency_key = Column(String(160), nullable=False, unique=True)
    recipient_id = Column(String, ForeignKey("users.id"), nullable=False)
    # store_order_notification | conversation_reminder | chat_message
    source_kind = Column(String(32), nullable=False)
    source_id = Column(String(64), nullable=False)
    order_id = Column(String, nullable=True)
    # listing:<id>:<buyer> or store:<id>:<buyer>
    conversation_key = Column(String(160), nullable=True)
    # sms | web_push
    channel = Column(String(16), nullable=False)
    # "account_phone" for a text - the account's own number, read when it is
    # sent, never a number typed into an order - or a web_push_subscriptions id.
    destination = Column(String(64), nullable=False)
    # What the settings and history pages may show about where it went: a
    # masked number ("+254 7•• ••• 678"), a browser label.
    destination_hint = Column(String(64), nullable=True)
    # pending | sending | accepted | delivered | opened |
    # failed | cancelled | skipped | expired | simulated
    status = Column(String(16), nullable=False, default="pending")
    attempts = Column(Integer, nullable=False, default=0)
    claimed_at = Column(DateTime, nullable=True)
    # When it is due: now for a push, five minutes on for a store's
    # escalation text, 07:00 for a text that came due in quiet hours, later
    # still for a retry.
    next_attempt_at = Column(DateTime, nullable=True)
    # The send-time check for an order text: the order must still be in
    # this status, at this offer revision. NULL: no check.
    expect_status = Column(String(32), nullable=True)
    expect_revision = Column(Integer, nullable=True)
    # One notification per order or conversation on a device: a newer row
    # with the same destination and key supersedes an older one not yet sent.
    collapse_key = Column(String(80), nullable=True)
    provider = Column(String(40), nullable=True)
    # The provider's id for what it accepted (Texin's message_id, the push
    # service's Location): how a delivery report finds this row.
    provider_ref = Column(String(255), nullable=True)
    accepted_at = Column(DateTime, nullable=True)
    delivered_at = Column(DateTime, nullable=True)
    opened_at = Column(DateTime, nullable=True)
    finished_at = Column(DateTime, nullable=True)
    failure_category = Column(String(40), nullable=True)
    # A code (an HTTP status, a provider's error word) - never a message, a
    # phone number or a push endpoint.
    failure_detail = Column(String(120), nullable=True)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        Index("ix_notification_deliveries_due", "status", "next_attempt_at"),
        Index("ix_notification_deliveries_source", "source_kind", "source_id"),
        Index("ix_notification_deliveries_order", "order_id", "channel", "status"),
        Index("ix_notification_deliveries_conversation", "conversation_key", "recipient_id", "status"),
        Index("ix_notification_deliveries_recipient", "recipient_id", "created_at"),
        Index("ix_notification_deliveries_provider_ref", "channel", "provider_ref"),
        Index("ix_notification_deliveries_collapse", "destination", "collapse_key", "created_at"),
    )


class ConversationReminder(Base):
    """The unanswered-message timer of one side of one store conversation.

    Written in the transaction of the message that starts the cycle (the
    session hook in api/core/conversation_reminders.py), so it survives a
    restart. A cycle opens with the first message one side sends that the
    other has not answered, and closes when the other side writes back. While
    it is open, `open_key` holds "<conversation>:<side>" - unique, so a
    conversation has one open cycle per side, however many messages arrive in
    it; a closed cycle's open_key is NULL, and NULLs never collide."""
    __tablename__ = "conversation_reminders"

    id = Column(String, primary_key=True, default=_uuid)
    conversation_key = Column(String(160), nullable=False)
    listing_id = Column(String, nullable=True)
    store_id = Column(String, nullable=True)
    buyer_id = Column(String, nullable=False)
    # The side that owes a reply, and who that is.
    recipient_role = Column(String(8), nullable=False)
    recipient_id = Column(String, nullable=False)
    open_key = Column(String(170), nullable=True, unique=True)
    first_message_id = Column(String(64), nullable=False)
    first_message_at = Column(DateTime, nullable=False)
    last_message_id = Column(String(64), nullable=False)
    last_message_at = Column(DateTime, nullable=False)
    due_at = Column(DateTime, nullable=False)
    # waiting | processing | answered | read | fired | covered | skipped
    status = Column(String(16), nullable=False, default="waiting")
    claimed_at = Column(DateTime, nullable=True)
    # The short link the text carries (/store/account/chat/<code>). It opens
    # nothing by itself: the page asks the signed-in account, and only the
    # conversation's own two people are answered.
    code = Column(String(16), nullable=False, unique=True)
    delivery_id = Column(String, nullable=True)
    outcome = Column(String(40), nullable=True)
    closed_at = Column(DateTime, nullable=True)
    created_at = Column(DateTime, nullable=False, default=datetime.utcnow)
    updated_at = Column(DateTime, nullable=False, default=datetime.utcnow)

    __table_args__ = (
        Index("ix_conversation_reminders_due", "status", "due_at"),
        Index("ix_conversation_reminders_conversation", "conversation_key", "recipient_role"),
        Index("ix_conversation_reminders_recipient", "recipient_id", "status"),
    )
