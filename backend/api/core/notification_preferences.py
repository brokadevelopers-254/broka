"""What each account has chosen about being told things, and the defaults
while it has chosen nothing (api/models/notification.py).

  order_sms             texts about orders: a store's new order still waiting
                        for it, and the buyer's actionable updates
  message_reminder_sms  one text when a store conversation has waited five
                        minutes for this person's reply
  browser_push          notifications in the browsers this person turned
                        them on in (each browser asks its own permission)
  marketing_sms         promotional texts. Nothing in BROKA's order and
                        message pipeline sends one: only an administrator's
                        marketing broadcast, and only where this is yes. It
                        is here so that the consent for them can never be
                        read from the others
  marketing_email       offers and news by email - the same consent, by email
  announcement_email    BROKA's announcements by email (an administrator's
                        broadcast): on until the person says no; every one
                        carries a one-click unsubscribe link

WHAT CONSENT IS ASSUMED, AND WHAT IS NOT
========================================
A sign-in code proves a phone number. It is not a "yes" to anything else,
and nothing here treats it as one: no text goes to anyone for having signed
in. The two transactional texts are on until the person says no, because
each one is about an order they placed or their store received, or a
conversation they are in - and both are offered as a choice where they
apply (the checkout, the message box) and on the settings page.
Browser notifications need the browser's own permission, asked only when
the person presses the button for it. Marketing - by text or by email - is
off unless the person explicitly turns it on, and is never set by anything
else. An unsubscribe link can only ever turn something off.

Every change is written to notification_consent_events: which, to what,
when, and from where.
"""
from __future__ import annotations

import logging
from datetime import datetime
from typing import Optional

from sqlalchemy import select
from sqlalchemy.exc import IntegrityError
from sqlalchemy.ext.asyncio import AsyncSession

from api.models.notification import NotificationConsentEvent, NotificationPreference

logger = logging.getLogger(__name__)

ORDER_SMS = "order_sms"
MESSAGE_REMINDER_SMS = "message_reminder_sms"
BROWSER_PUSH = "browser_push"
MARKETING_SMS = "marketing_sms"
MARKETING_EMAIL = "marketing_email"
ANNOUNCEMENT_EMAIL = "announcement_email"
PREFERENCES = (
    ORDER_SMS, MESSAGE_REMINDER_SMS, BROWSER_PUSH, MARKETING_SMS,
    MARKETING_EMAIL, ANNOUNCEMENT_EMAIL,
)
# The yes-only consents: never on by default, and only the person's own
# explicit choice turns them on.
MARKETING = (MARKETING_SMS, MARKETING_EMAIL)

# While the person has chosen nothing. browser_push "on" reaches only the
# browsers they turned notifications on in - there is nothing to send to
# otherwise.
DEFAULTS = {ORDER_SMS: True, MESSAGE_REMINDER_SMS: True, BROWSER_PUSH: True, MARKETING_SMS: False,
            MARKETING_EMAIL: False, ANNOUNCEMENT_EMAIL: True}
CATEGORY = {ORDER_SMS: "transactional", MESSAGE_REMINDER_SMS: "transactional",
            BROWSER_PUSH: "transactional", MARKETING_SMS: "marketing",
            MARKETING_EMAIL: "marketing", ANNOUNCEMENT_EMAIL: "announcement"}
# email_link: the unsubscribe link in a broadcast email (it only turns off).
SOURCES = ("settings", "checkout", "messages", "browser", "system", "email_link")


def _value(row: Optional[NotificationPreference], name: str) -> Optional[bool]:
    if row is None:
        return None
    value = getattr(row, name)
    return None if value is None else bool(value)


def effective_from(row: Optional[NotificationPreference], name: str) -> bool:
    value = _value(row, name)
    return DEFAULTS[name] if value is None else value


async def load(db: AsyncSession, user_id: str) -> Optional[NotificationPreference]:
    return (await db.execute(
        select(NotificationPreference).where(NotificationPreference.user_id == user_id)
        .execution_options(populate_existing=True)
    )).scalar_one_or_none()


async def effective(db: AsyncSession, user_id: str, name: str) -> bool:
    return effective_from(await load(db, user_id), name)


def view(row: Optional[NotificationPreference]) -> dict:
    """The preferences as the settings page shows them: what applies now,
    whether it is the person's own choice or the default, and its kind."""
    return {
        name: {
            "enabled": effective_from(row, name),
            # marketing_sms is never NULL (false until a yes), so only a yes
            # reads as a choice there.
            "chosen": _value(row, name) is not None if name != MARKETING_SMS
            else bool(row is not None and row.marketing_sms),
            "category": CATEGORY[name],
        }
        for name in PREFERENCES
    }


async def set_many(db: AsyncSession, user_id: str, changes: dict, *, source: str) -> Optional[NotificationPreference]:
    """Record the person's choices (only the known preferences, only real
    booleans) and a consent event for each one that changed. Commits."""
    if source not in SOURCES:
        raise ValueError(f"unknown preference source: {source}")
    wanted = {k: bool(v) for k, v in changes.items() if k in PREFERENCES and isinstance(v, bool)}
    if not wanted:
        return await load(db, user_id)
    for attempt in range(2):
        row = await load(db, user_id)
        now = datetime.utcnow()
        if row is None:
            row = NotificationPreference(user_id=user_id, marketing_sms=False, updated_at=now)
            db.add(row)
        changed = []
        for name, value in wanted.items():
            before = _value(row, name)
            if name == MARKETING_SMS:
                before = bool(row.marketing_sms) if row.marketing_sms is not None else None
            if before == value:
                continue
            setattr(row, name, value)
            changed.append((name, value))
            db.add(NotificationConsentEvent(user_id=user_id, preference=name, value=value,
                                            source=source, created_at=now))
        if not changed:
            # Nothing new: a row made just now for no change is not kept.
            if row in db.new:
                db.expunge(row)
            return row
        row.updated_at = now
        try:
            await db.commit()
        except IntegrityError:
            # Two first choices at once: the other request made the row.
            await db.rollback()
            if attempt:
                raise
            continue
        for name, value in changed:
            logger.info("[notify] PREFERENCE_SET user=%s preference=%s value=%s source=%s",
                        user_id, name, str(value).lower(), source)
        return row
    return None


def masked_phone(phone: Optional[str]) -> Optional[str]:
    """+254 7•• ••• 678: enough for a person to recognise their own number,
    nothing for anyone looking over their shoulder."""
    digits = "".join(ch for ch in (phone or "") if ch.isdigit())
    if len(digits) < 7:
        return None
    if digits.startswith("254") and len(digits) == 12:
        return f"+254 {digits[3]}•• ••• {digits[-3:]}"
    return f"+{digits[:2]}•••{digits[-3:]}"
