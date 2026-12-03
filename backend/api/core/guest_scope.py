"""Guest buyers: what a storefront buyer without a BROKA account may reach.

WHO IS A GUEST
==============
Someone who proved their phone number on the web storefront with a texted
code and gave a name (POST /auth/otp/sign-in/register) - no password, no app,
no location. They are a `users` row with `is_guest` set, so their orders,
store conversations, notification choices and browsers hang off the same
account id as everyone else's: nothing about orders, messaging or the outbox
has a second, guest-shaped copy.

WHAT A GUEST MAY DO
===================
Their own orders, their own conversations with stores, and how they are told
about them - nothing else. Each access token issued to a guest carries
`gst: 1` (issued from users.is_guest at sign-in and at every renewal), and
GuestScopeMiddleware refuses such a token on every route that is not in
GUEST_ROUTES, and on every WebSocket. The list is the whole permission: a
route added to the API later is closed to guests until it is added here.
Within the list, every route still checks the caller itself - an order is
answered only to its buyer and its store's owner, a conversation only to its
two people - so a guest reaches only their own.

Public routes (a store's page, its products) need no token and are not
touched: the storefront reads them without the buyer's session.

BECOMING A FULL ACCOUNT
=======================
Registering in the app with the guest's number, proven with a code
(auth/service.register), or setting a password through "Forgot password",
clears is_guest on the same row: the orders and conversations are theirs
already. A typed, unproven number can never claim a guest's history.
"""
from __future__ import annotations

import re
from typing import Optional

from fastapi.responses import JSONResponse

from api.core.account_status import _bearer_or_query_token
from api.security import decode_access_token

GUEST_CLAIM = "gst"

GUEST_DENIED_CODE = "GUEST_ACCOUNT"
GUEST_DENIED_MESSAGE = (
    "Guest checkout covers your orders and your messages with stores. "
    "To do more, sign up in the BROKA app with this number - your orders come with you."
)

_ID = r"[A-Za-z0-9_-]{1,64}"
_ANY = frozenset({"GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"})

# (methods, path). Anchored at both ends; ids cannot contain "/".
GUEST_ROUTES: tuple[tuple[frozenset, re.Pattern], ...] = tuple(
    (frozenset(methods), re.compile(rf"^{pattern}$")) for methods, pattern in (
        # Who is signed in, and signing out everywhere. Renewing and ending
        # one session take the refresh token in the body, not a bearer.
        ({"GET"}, r"/auth/me"),
        ({"POST"}, r"/auth/token/revoke-all"),
        ({"PATCH"}, r"/auth/heartbeat"),
        # Orders: placing them, following them, acting on them. Every route
        # answers only the order's buyer or its store's owner (service._role),
        # and a guest owns no store.
        (_ANY, r"/orders(/.*)?"),
        # A question to a store, or about one of its products, and the cart
        # interest count.
        ({"POST"}, rf"/stores/{_ID}/enquiries"),
        ({"POST"}, rf"/stores/{_ID}/cart-events"),
        # The guest's own conversations: the inbox (refused for anyone else's
        # id), each thread's history (scoped to the caller's own thread) and
        # its read receipt.
        ({"GET"}, rf"/negotiate/inbox/{_ID}"),
        ({"GET"}, rf"/negotiate/{_ID}/history"),
        ({"GET"}, rf"/negotiate/store/{_ID}/history"),
        ({"POST"}, rf"/negotiate/{_ID}/mark-read"),
        ({"POST"}, rf"/negotiate/store/{_ID}/mark-read"),
        # How they are told: choices, badges, their own delivery records,
        # browser notifications and the links texts carry.
        (_ANY, r"/notifications(/.*)?"),
    )
)


def access_claims(user_id: str, session_id: Optional[str], *, is_guest: bool) -> dict:
    """The claims of an access token for this account and session."""
    claims = {"sub": user_id, "sid": session_id}
    if is_guest:
        claims[GUEST_CLAIM] = 1
    return claims


def guest_may(method: str, path: str) -> bool:
    method = (method or "").upper()
    path = path.rstrip("/") or "/"
    return any(method in methods and pattern.match(path) for methods, pattern in GUEST_ROUTES)


def is_guest_claims(claims: Optional[dict]) -> bool:
    return bool(claims and claims.get(GUEST_CLAIM))


class GuestScopeMiddleware:
    """Refuses a guest's access token outside GUEST_ROUTES, HTTP and WebSocket.

    Acts only on a valid access token that says it is a guest's; every other
    request passes through unchanged.
    """

    def __init__(self, app):
        self.app = app

    async def __call__(self, scope, receive, send):
        if scope.get("type") not in ("http", "websocket"):
            await self.app(scope, receive, send)
            return
        token = _bearer_or_query_token(scope)
        claims = decode_access_token(token) if token else None
        if not is_guest_claims(claims):
            await self.app(scope, receive, send)
            return
        if scope["type"] == "websocket":
            # Closing before accept refuses the handshake: the storefront
            # uses none, and a guest has no deal or auction to watch.
            await send({"type": "websocket.close", "code": 4403, "reason": GUEST_DENIED_CODE})
            return
        if guest_may(scope.get("method", ""), scope.get("path", "")):
            await self.app(scope, receive, send)
            return
        response = JSONResponse(
            {"detail": {"code": GUEST_DENIED_CODE, "message": GUEST_DENIED_MESSAGE}},
            status_code=403,
            headers={"X-Error-Code": GUEST_DENIED_CODE},
        )
        await response(scope, receive, send)
