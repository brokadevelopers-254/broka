"""Browser notifications: the Web Push protocol, sent from here.

Three standards, and nothing else needed beyond the `cryptography` package
the backend already pins:

  * RFC 8030 - the request: POST the encrypted payload to the endpoint the
    browser's push service gave it, with a TTL, an Urgency and a Topic (a
    push service keeps only the newest undelivered message per topic, so a
    phone that was off gets one notification per order, not a pile).
  * RFC 8291 / RFC 8188 - the payload is encrypted to the browser's own key
    (aes128gcm): the push service carries it and cannot read it.
  * RFC 8292 - VAPID: each request is signed with BROKA's key pair, so a push
    service only accepts pushes for these subscriptions from BROKA.

A push service answering 201 has ACCEPTED the push. That is all it says:
the browser may be off, the notification may never be shown. The service
worker reports when it showed one (api/core/notification_outbox.py,
receipts), and that is the only "delivered" there is.

No database here, and no connection is held by any caller while send()
runs (notification_outbox claims, releases, sends, then records).

    python -m api.core.web_push generate-keys

prints a new key pair for WEB_PUSH_VAPID_PUBLIC_KEY / _PRIVATE_KEY.
"""
from __future__ import annotations

import base64
import hashlib
import json
import logging
import os
import sys
import time
from dataclasses import dataclass
from typing import Optional
from urllib.parse import urlsplit

import httpx
from cryptography.hazmat.primitives import hashes, hmac, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.asymmetric.utils import decode_dss_signature
from cryptography.hazmat.primitives.ciphers.aead import AESGCM

from api.core.config import settings

logger = logging.getLogger(__name__)

# One aes128gcm record holds the whole payload; 4096 is the largest record a
# push service must accept (RFC 8291 §4). The plaintext has to fit in it
# with the 86-byte header, the 16-byte tag and the delimiter.
RECORD_SIZE = 4096
MAX_PAYLOAD_BYTES = 3000
SEND_TIMEOUT_SECONDS = 10.0
# The HTTP transport sends go through. None: the network. Tests put an
# httpx.MockTransport here to stand in for the push services.
_transport: Optional[httpx.AsyncBaseTransport] = None
# A VAPID token may last up to 24 hours; one is made per push service and
# reused until an hour before it runs out.
_JWT_LIFETIME_SECONDS = 12 * 3600
_jwt_cache: dict = {}


class WebPushError(ValueError):
    """A subscription or key that cannot be used at all."""


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def b64url_decode(value: str) -> bytes:
    value = (value or "").strip()
    return base64.urlsafe_b64decode(value + "=" * (-len(value) % 4))


# ── Keys ─────────────────────────────────────────────────────────────────────

def generate_keys() -> tuple[str, str]:
    """(public, private): a new VAPID key pair as browsers and web-push
    tooling expect them - the uncompressed P-256 point and the raw 32-byte
    private value, both base64url."""
    private = ec.generate_private_key(ec.SECP256R1())
    return _public_b64(private), b64url(private.private_numbers().private_value.to_bytes(32, "big"))


def _public_b64(private: ec.EllipticCurvePrivateKey) -> str:
    return b64url(private.public_key().public_bytes(
        serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint))


def load_private_key(raw: str) -> ec.EllipticCurvePrivateKey:
    """The private key from its base64url raw form, or from PEM."""
    raw = (raw or "").strip()
    if not raw:
        raise WebPushError("no VAPID private key")
    if raw.startswith("-----BEGIN"):
        key = serialization.load_pem_private_key(raw.encode(), password=None)
        if not isinstance(key, ec.EllipticCurvePrivateKey) or key.curve.name != "secp256r1":
            raise WebPushError("the VAPID private key must be a P-256 key")
        return key
    try:
        value = int.from_bytes(b64url_decode(raw), "big")
        return ec.derive_private_key(value, ec.SECP256R1())
    except Exception as exc:
        raise WebPushError("the VAPID private key is not a base64url P-256 key") from exc


_key_checks: dict = {}


def key_problem() -> Optional[str]:
    """Why the configured VAPID keys can't be used, or None. Checked at
    startup and before the storefront is told notifications are on; the
    answer is kept per key, since every planned push asks."""
    if not settings.web_push_enabled:
        return "WEB_PUSH_VAPID_PUBLIC_KEY and WEB_PUSH_VAPID_PRIVATE_KEY are not both set"
    cache_key = (settings.web_push_vapid_public_key, settings.web_push_vapid_private_key,
                 settings.web_push_vapid_subject)
    if cache_key in _key_checks:
        return _key_checks[cache_key]
    try:
        private = load_private_key(settings.web_push_vapid_private_key)
        problem = None
        if _public_b64(private) != settings.web_push_vapid_public_key.rstrip("="):
            problem = "WEB_PUSH_VAPID_PUBLIC_KEY is not the public half of WEB_PUSH_VAPID_PRIVATE_KEY"
        elif not settings.web_push_vapid_subject.startswith(("mailto:", "https://")):
            problem = "WEB_PUSH_VAPID_SUBJECT must be a mailto: or https: address"
    except WebPushError as exc:
        problem = str(exc)
    _key_checks.clear()
    _key_checks[cache_key] = problem
    return problem


def available() -> bool:
    return settings.web_push_enabled and key_problem() is None


def public_key() -> Optional[str]:
    """What a browser subscribes with (applicationServerKey), or None."""
    return settings.web_push_vapid_public_key.rstrip("=") if available() else None


# ── Endpoints ────────────────────────────────────────────────────────────────

def endpoint_problem(endpoint: str) -> Optional[str]:
    """Why BROKA won't post to this endpoint, or None.

    The API sends the request, to the address the browser registered - which
    arrives in a request body. Only https, only the standard port, only the
    known push services (WEB_PUSH_ALLOWED_HOSTS): anything else would make
    a subscription a way to have BROKA's servers call an address of the
    caller's choosing."""
    if not endpoint or len(endpoint) > 2048:
        return "endpoint missing or too long"
    try:
        parts = urlsplit(endpoint)
    except ValueError:
        return "endpoint is not a URL"
    if parts.scheme != "https":
        return "endpoint is not https"
    if parts.username or parts.password or parts.port not in (None, 443):
        return "endpoint has credentials or a port"
    host = (parts.hostname or "").lower().rstrip(".")
    if not host or not any(host == h or host.endswith("." + h) for h in settings.web_push_allowed_hosts):
        return "endpoint is not a known push service"
    return None


def provider_of(endpoint: str) -> str:
    host = (urlsplit(endpoint).hostname or "").lower()
    for suffix, name in (("fcm.googleapis.com", "fcm"), ("push.services.mozilla.com", "mozilla"),
                         ("push.apple.com", "apple"), ("notify.windows.com", "wns")):
        if host == suffix or host.endswith("." + suffix):
            return f"web_push:{name}"
    return f"web_push:{host[:28]}"


def endpoint_hash(endpoint: str) -> str:
    return hashlib.sha256((endpoint or "").encode("utf-8")).hexdigest()


def topic_for(tag: str) -> str:
    """A Topic header for a notification tag: at most 32 characters of the
    URL-safe base64 alphabet (RFC 8030 §5.4)."""
    return b64url(hashlib.sha256(tag.encode("utf-8")).digest())[:32]


def check_subscription_keys(p256dh: str, auth: str) -> None:
    """Raise WebPushError unless these are a P-256 point and a 16-byte secret."""
    try:
        point = b64url_decode(p256dh)
        secret = b64url_decode(auth)
    except Exception as exc:
        raise WebPushError("subscription keys are not base64url") from exc
    if len(point) != 65 or point[0] != 0x04 or len(secret) != 16:
        raise WebPushError("subscription keys have the wrong size")
    try:
        ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), point)
    except ValueError as exc:
        raise WebPushError("p256dh is not a P-256 point") from exc


# ── Encryption (RFC 8291) ────────────────────────────────────────────────────

def _hmac_sha256(key: bytes, data: bytes) -> bytes:
    h = hmac.HMAC(key, hashes.SHA256())
    h.update(data)
    return h.finalize()


def encrypt(plaintext: bytes, p256dh: str, auth: str, *,
            _private_key: Optional[ec.EllipticCurvePrivateKey] = None,
            _salt: Optional[bytes] = None) -> bytes:
    """The aes128gcm body for one push: header (salt, record size, our
    ephemeral public key) then the single encrypted record. The two keyword
    arguments exist for RFC 8291's test vector; a send never passes them."""
    if len(plaintext) > MAX_PAYLOAD_BYTES:
        raise WebPushError("payload too large")
    check_subscription_keys(p256dh, auth)
    ua_public = b64url_decode(p256dh)
    auth_secret = b64url_decode(auth)
    as_private = _private_key or ec.generate_private_key(ec.SECP256R1())
    as_public = as_private.public_key().public_bytes(
        serialization.Encoding.X962, serialization.PublicFormat.UncompressedPoint)
    ua_key = ec.EllipticCurvePublicKey.from_encoded_point(ec.SECP256R1(), ua_public)
    ecdh_secret = as_private.exchange(ec.ECDH(), ua_key)

    # §3.4: the input keying material mixes the browser's auth secret into
    # the shared secret, bound to both public keys.
    prk_key = _hmac_sha256(auth_secret, ecdh_secret)
    ikm = _hmac_sha256(prk_key, b"WebPush: info\x00" + ua_public + as_public + b"\x01")
    salt = _salt or os.urandom(16)
    prk = _hmac_sha256(salt, ikm)
    cek = _hmac_sha256(prk, b"Content-Encoding: aes128gcm\x00\x01")[:16]
    nonce = _hmac_sha256(prk, b"Content-Encoding: nonce\x00\x01")[:12]
    # One record, so it is the last: the 0x02 delimiter, no padding.
    record = AESGCM(cek).encrypt(nonce, plaintext + b"\x02", None)
    header = salt + RECORD_SIZE.to_bytes(4, "big") + bytes([len(as_public)]) + as_public
    return header + record


# ── VAPID (RFC 8292) ─────────────────────────────────────────────────────────

def _audience(endpoint: str) -> str:
    parts = urlsplit(endpoint)
    return f"{parts.scheme}://{parts.netloc}"


def vapid_header(endpoint: str, *, now: Optional[float] = None) -> str:
    """Authorization: vapid t=<ES256 JWT for this push service>, k=<our key>."""
    now = now or time.time()
    aud = _audience(endpoint)
    cached = _jwt_cache.get(aud)
    if cached and cached[1] - 3600 > now and cached[2] == settings.web_push_vapid_public_key:
        token = cached[0]
    else:
        private = load_private_key(settings.web_push_vapid_private_key)
        exp = int(now) + _JWT_LIFETIME_SECONDS
        signing_input = (
            b64url(json.dumps({"typ": "JWT", "alg": "ES256"}, separators=(",", ":")).encode())
            + "."
            + b64url(json.dumps({"aud": aud, "exp": exp, "sub": settings.web_push_vapid_subject},
                                separators=(",", ":")).encode())
        )
        der = private.sign(signing_input.encode("ascii"), ec.ECDSA(hashes.SHA256()))
        r, s = decode_dss_signature(der)
        token = signing_input + "." + b64url(r.to_bytes(32, "big") + s.to_bytes(32, "big"))
        _jwt_cache[aud] = (token, exp, settings.web_push_vapid_public_key)
    return f"vapid t={token}, k={settings.web_push_vapid_public_key.rstrip('=')}"


# ── Sending ──────────────────────────────────────────────────────────────────

@dataclass(frozen=True)
class PushResult:
    """What the push service said. `accepted` is not delivery."""
    accepted: bool
    status_code: Optional[int] = None
    # gone | too_large | rejected | bad_request | unavailable | rate_limited |
    # network | not_configured | invalid_subscription
    category: Optional[str] = None
    retryable: bool = False
    retry_after_seconds: Optional[int] = None
    provider_ref: Optional[str] = None

    @property
    def gone(self) -> bool:
        return self.category == "gone"


def _retry_after(value: Optional[str]) -> Optional[int]:
    try:
        return max(1, min(int(value or ""), 3600))
    except ValueError:
        return None


def classify(status_code: int, headers) -> PushResult:
    """A push service's answer, as one of the outcomes above (RFC 8030 §5,
    and what FCM, Mozilla, Apple and WNS document)."""
    if status_code in (200, 201, 202):
        ref = headers.get("location") or headers.get("Location")
        return PushResult(True, status_code, provider_ref=(ref[-255:] if ref else None))
    if status_code in (404, 410):
        # The browser unsubscribed, or the subscription expired.
        return PushResult(False, status_code, "gone")
    if status_code == 413:
        return PushResult(False, status_code, "too_large")
    if status_code == 429:
        return PushResult(False, status_code, "rate_limited", True,
                          _retry_after(headers.get("retry-after")))
    if status_code >= 500:
        return PushResult(False, status_code, "unavailable", True,
                          _retry_after(headers.get("retry-after")))
    if status_code in (401, 403):
        # The VAPID signature was refused - most often keys rotated since the
        # browser subscribed. Not "gone": counted, then revoked
        # (notification_outbox.MAX_REFUSALS).
        return PushResult(False, status_code, "rejected")
    return PushResult(False, status_code, "bad_request")


async def send(*, endpoint: str, p256dh: str, auth: str, payload: dict,
               ttl_seconds: int, urgency: str = "high", topic: Optional[str] = None,
               client: Optional[httpx.AsyncClient] = None) -> PushResult:
    """One push to one browser. Never raises."""
    if not available():
        return PushResult(False, None, "not_configured")
    problem = endpoint_problem(endpoint)
    if problem:
        return PushResult(False, None, "invalid_subscription")
    try:
        body = encrypt(json.dumps(payload, separators=(",", ":")).encode("utf-8"), p256dh, auth)
        headers = {
            "Content-Encoding": "aes128gcm",
            "Content-Type": "application/octet-stream",
            "TTL": str(max(0, int(ttl_seconds))),
            "Urgency": urgency if urgency in ("very-low", "low", "normal", "high") else "normal",
            "Authorization": vapid_header(endpoint),
        }
    except WebPushError as exc:
        category = "too_large" if "too large" in str(exc) else "invalid_subscription"
        return PushResult(False, None, category)
    if topic:
        headers["Topic"] = topic
    try:
        if client is not None:
            resp = await client.post(endpoint, content=body, headers=headers)
        else:
            async with httpx.AsyncClient(timeout=SEND_TIMEOUT_SECONDS, transport=_transport) as own:
                resp = await own.post(endpoint, content=body, headers=headers)
    except httpx.HTTPError as exc:
        # A push that never arrived, or one whose answer was lost. Sent again
        # it is the same notification under the same tag: at worst one
        # notification replaces itself.
        logger.warning("[web_push] send failed provider=%s type=%s",
                       provider_of(endpoint), type(exc).__name__)
        return PushResult(False, None, "network", True)
    return classify(resp.status_code, resp.headers)


def _main(argv: list[str]) -> int:
    if argv[1:2] == ["generate-keys"]:
        public, private = generate_keys()
        print(f"WEB_PUSH_VAPID_PUBLIC_KEY={public}")
        print(f"WEB_PUSH_VAPID_PRIVATE_KEY={private}")
        print("# Keep the private key a backend secret (render.yaml sync: false).", file=sys.stderr)
        return 0
    print("usage: python -m api.core.web_push generate-keys", file=sys.stderr)
    return 2


if __name__ == "__main__":
    raise SystemExit(_main(sys.argv))
