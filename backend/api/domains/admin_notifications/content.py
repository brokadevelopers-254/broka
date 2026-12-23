"""What a broadcast says to each person: the administrator's text with the
person's first name in it, the opt-out line a marketing text carries, the
footer and unsubscribe link every broadcast email carries, and the SMS
segment count the cost estimate is built from.

Rendering happens at send time, one recipient at a time, so a name changed
since the broadcast was queued is the name used.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import re
from typing import Optional

from api.core.config import settings
from api.core.sms import sms_segments, sms_to_gsm7
from api.models.admin_notification import PURPOSE_MARKETING


FIRST_NAME = "{first_name}"
# Anything shaped like a placeholder. Only {first_name} exists; any other
# would be sent to every recipient exactly as typed ("Hi {name}"), so it is
# refused when the broadcast is written instead.
_PLACEHOLDER_RE = re.compile(r"\{\s*([A-Za-z_][A-Za-z0-9_]*)\s*\}")
NAME_FALLBACK = "there"
# The name used for the cost estimate of a personalised text: long enough
# that most real names do not push a text into one more segment than shown.
ESTIMATE_NAME = "Wanjiku"


class ContentValidationError(ValueError):
    pass


def check_placeholders(text: str, field: str = "message") -> None:
    for match in _PLACEHOLDER_RE.finditer(text or ""):
        if match.group(0) != FIRST_NAME:
            raise ContentValidationError(
                f"The {field} contains {match.group(0)}; the only placeholder is {FIRST_NAME}"
            )


def first_name(name: Optional[str], nickname: Optional[str]) -> str:
    """What Zeno calls the person, else the first word of their name."""
    for value in (nickname, name):
        words = (value or "").strip().split()
        if words:
            return words[0][:40]
    return NAME_FALLBACK


def personalise(text: str, name: str) -> str:
    return (text or "").replace(FIRST_NAME, name)


# ── SMS ──────────────────────────────────────────────────────────────────────

def notification_settings_link() -> str:
    """Where a person turns offers off: the web account's notification page
    (web/src/app/store/account/notifications), without the scheme, to keep
    the text short."""
    base = settings.store_link_base.rstrip("/")
    link = f"{base}/account/notifications"
    return re.sub(r"^https?://", "", link)


def sms_opt_out_line() -> str:
    return f"Stop offers: {notification_settings_link()}"


def render_sms(body: str, purpose: str, name: str) -> str:
    """The text one person receives. A marketing text always ends with how to
    stop them - the platform's promise is that offers are a yes the person
    can take back."""
    text = personalise(body, name).strip()
    if purpose == PURPOSE_MARKETING:
        text = f"{text}\n{sms_opt_out_line()}"
    return text


def sms_analysis(body: str, purpose: str) -> dict:
    """How a text bills, for the estimate and the composer: what the
    provider is actually handed (Texin takes GSM-7 only, so api/core/sms.py
    maps typographic punctuation to ASCII and drops emoji and accents), the
    characters that do not survive, and the segments - with a typical name
    in place of {first_name}."""
    from api.core.sms import current_sms_provider_name

    sample = render_sms(body, purpose, ESTIMATE_NAME)
    gsm_only = current_sms_provider_name() in ("texin", "console")
    sent = sms_to_gsm7(sample) if gsm_only else sample
    removed = sorted({ch for ch in sample if ord(ch) >= 128 and not sms_to_gsm7(ch)}) if gsm_only else []
    return {
        "characters": len(sent),
        "segments": sms_segments(sent),
        "sent_text": sent,
        "removed_characters": removed,
        "personalised": FIRST_NAME in (body or ""),
    }


# ── Email ────────────────────────────────────────────────────────────────────

UNSUBSCRIBE_PATH = "/notifications/unsubscribe"
# The preference each kind of broadcast email can be left by.
_UNSUBSCRIBE_CODES = {"m": "marketing_email", "a": "announcement_email"}
_PREFERENCE_CODES = {v: k for k, v in _UNSUBSCRIBE_CODES.items()}


def unsubscribe_preference(purpose: str) -> str:
    return "marketing_email" if purpose == PURPOSE_MARKETING else "announcement_email"


def public_base_url() -> Optional[str]:
    """This API's public address, for links in an email; None when there is
    none to give (PUBLIC_API_BASE_URL unset, or not https in production)."""
    base = (settings.public_api_base_url or "").rstrip("/")
    if not base:
        return None
    if base.startswith("https://"):
        return base
    if base.startswith("http://") and not settings.is_production:
        return base
    return None


def _signature(user_id: str, code: str) -> str:
    from api.security import SECRET_KEY

    mac = hmac.new(SECRET_KEY.encode(), f"broka-unsubscribe:{user_id}:{code}".encode(), hashlib.sha256)
    return base64.urlsafe_b64encode(mac.digest()[:18]).decode().rstrip("=")


def unsubscribe_token(user_id: str, preference: str) -> str:
    """A link that can only ever turn one email preference off for one
    account. It names the account but proves nothing else: it signs nobody
    in and shows nothing about them."""
    code = _PREFERENCE_CODES[preference]
    encoded = base64.urlsafe_b64encode(user_id.encode()).decode().rstrip("=")
    return f"{code}.{encoded}.{_signature(user_id, code)}"


def read_unsubscribe_token(token: str) -> Optional[tuple[str, str]]:
    """(user_id, preference) for a genuine token, else None."""
    parts = (token or "").split(".")
    if len(parts) != 3 or len(token) > 200:
        return None
    code, encoded, signature = parts
    preference = _UNSUBSCRIBE_CODES.get(code)
    if preference is None:
        return None
    try:
        user_id = base64.urlsafe_b64decode(encoded + "=" * (-len(encoded) % 4)).decode()
    except (ValueError, UnicodeDecodeError):
        return None
    if not user_id or len(user_id) > 64:
        return None
    if not hmac.compare_digest(_signature(user_id, code), signature):
        return None
    return user_id, preference


def unsubscribe_url(base: str, user_id: str, purpose: str) -> str:
    return f"{base}{UNSUBSCRIBE_PATH}/{unsubscribe_token(user_id, unsubscribe_preference(purpose))}"


def email_footer(purpose: str) -> tuple[list[str], str]:
    """(footer lines, unsubscribe label) for a broadcast email."""
    if purpose == PURPOSE_MARKETING:
        return (
            ["You are receiving this because you asked BROKA for offers and news by email."],
            "Unsubscribe from BROKA offers",
        )
    return (
        ["You are receiving this because you have a BROKA account."],
        "Unsubscribe from BROKA announcements",
    )


__all__ = [
    "FIRST_NAME", "NAME_FALLBACK", "ContentValidationError", "check_placeholders",
    "first_name", "personalise", "render_sms", "sms_analysis", "sms_opt_out_line",
    "notification_settings_link", "public_base_url", "unsubscribe_token",
    "read_unsubscribe_token", "unsubscribe_url", "unsubscribe_preference", "email_footer",
]
