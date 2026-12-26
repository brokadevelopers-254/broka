"""RFC 6238 TOTP and one-time recovery codes for administrator MFA.

Standard library only (HMAC-SHA1, 30-second steps, 6 digits), matching what
Google Authenticator, Microsoft Authenticator, 1Password and Authy generate
for a default `otpauth://totp/` URI. No new third-party dependency is needed
for an HMAC over a counter.

Replay guard: a TOTP code proves knowledge of a time-based value that is
publicly computable from the secret for +/- window steps. Once a code from
counter N verifies, counters <= N must never verify again for the same
credential, so a code shoulder-surfed or replayed inside its 30s window
cannot start a second session. Callers pass `last_counter` from storage and
persist the returned counter in the same commit that grants the session.

Never log the secret, a plaintext code, or a recovery code.
"""
from __future__ import annotations

import base64
import hashlib
import hmac
import secrets
import struct
import time
from datetime import datetime, timezone
from typing import Iterable, Optional

_TOTP_DIGITS = 6
_TOTP_STEP = 30
# RFC 4648 base32 alphabet without the padding '='.
_B32_ALPHABET = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
# Recovery alphabet omits 0/O and 1/I/L so a code read over the phone is
# not misread into a different (and rate-limited) attempt.
_RECOVERY_ALPHABET = "ABCDEFGHJKMNPQRSTUVWXYZ23456789"


def generate_totp_secret() -> str:
    """160-bit base32 secret (32 chars, no padding) — RFC 4226 recommended size."""
    return base64.b32encode(secrets.token_bytes(20)).decode("ascii").rstrip("=")


def normalize_totp_secret(secret: str) -> str:
    cleaned = "".join((secret or "").upper().split()).rstrip("=")
    if not cleaned or any(ch not in _B32_ALPHABET for ch in cleaned):
        raise ValueError("Invalid base32 TOTP secret")
    # b32decode needs a multiple of 8 characters; restore stripped padding.
    padded = cleaned + "=" * ((8 - len(cleaned) % 8) % 8)
    try:
        base64.b32decode(padded, casefold=True)
    except Exception as exc:
        raise ValueError("Invalid base32 TOTP secret") from exc
    return cleaned


def totp_uri(secret: str, account_name: str, issuer: str = "BROKA Admin") -> str:
    from urllib.parse import quote
    clean = normalize_totp_secret(secret)
    label = f"{issuer}:{account_name or 'administrator'}"
    return (
        f"otpauth://totp/{quote(label, safe='')}"
        f"?secret={clean}&issuer={quote(issuer, safe='')}&algorithm=SHA1&digits={_TOTP_DIGITS}&period={_TOTP_STEP}"
    )


def _decode_secret(secret: str) -> bytes:
    clean = normalize_totp_secret(secret)
    return base64.b32decode(clean + "=" * ((8 - len(clean) % 8) % 8), casefold=True)


def code_for_counter(secret: str, counter: int, digits: int = _TOTP_DIGITS) -> str:
    digest = hmac.new(_decode_secret(secret), struct.pack(">Q", counter), hashlib.sha1).digest()
    offset = digest[-1] & 0x0F
    value = (
        ((digest[offset] & 0x7F) << 24)
        | ((digest[offset + 1] & 0xFF) << 16)
        | ((digest[offset + 2] & 0xFF) << 8)
        | (digest[offset + 3] & 0xFF)
    ) % (10 ** digits)
    return str(value).zfill(digits)


def _as_epoch(value) -> float:
    if value is None:
        return time.time()
    if isinstance(value, datetime):
        # Naive datetimes in BROKA are UTC; aware datetimes convert exactly.
        if value.tzinfo is None:
            return value.replace(tzinfo=timezone.utc).timestamp()
        return value.timestamp()
    return float(value)


def generate_totp(secret: str, *, at_time=None, step: int = _TOTP_STEP) -> str:
    now = _as_epoch(at_time)
    return code_for_counter(secret, int(now // step))


def verify_totp(
    secret: str,
    code: str,
    *,
    at_time: Optional[float] = None,
    window: int = 1,
    last_counter: Optional[int] = None,
) -> tuple[bool, Optional[int]]:
    """Constant-time check. Returns (ok, matched_counter).

    Window of 1 accepts the previous and next 30s step for clock drift, but
    never a counter <= last_counter (anti-replay).
    """
    candidate = "".join((code or "").split())
    if len(candidate) != _TOTP_DIGITS or not candidate.isdigit():
        return False, None
    now = _as_epoch(at_time)
    current_counter = int(now // _TOTP_STEP)
    for offset in range(-window, window + 1):
        counter = current_counter + offset
        if counter < 0:
            continue
        if last_counter is not None and counter <= last_counter:
            continue
        expected = code_for_counter(secret, counter)
        if hmac.compare_digest(expected, candidate):
            return True, counter
    return False, None


def generate_recovery_codes(count: int = 10) -> list[str]:
    """Plaintext recovery codes in XXXXX-XXXXX form. Returned once to the admin."""
    codes: set[str] = set()
    while len(codes) < count:
        raw = "".join(secrets.choice(_RECOVERY_ALPHABET) for _ in range(10))
        codes.add(f"{raw[:5]}-{raw[5:]}")
    return sorted(codes)


def _normalize_recovery(code: str) -> str:
    return "".join(ch for ch in (code or "").upper() if ch.isalnum())


def recovery_code_hash(code: str, pepper: str) -> str:
    return hmac.new(
        pepper.encode("utf-8"),
        f"broka:admin:recovery:{_normalize_recovery(code)}".encode("utf-8"),
        hashlib.sha256,
    ).hexdigest()


def consume_recovery_code(code: str, stored_hashes: Iterable[str], pepper: str) -> tuple[bool, list[str]]:
    """Returns (matched, remaining_hashes). A used recovery code never verifies twice."""
    remaining = list(stored_hashes or [])
    if not code or "-" not in code and len(_normalize_recovery(code)) != 10:
        return False, remaining
    target = recovery_code_hash(code, pepper)
    for idx, stored in enumerate(remaining):
        if hmac.compare_digest(stored, target):
            del remaining[idx]
            return True, remaining
    return False, remaining
