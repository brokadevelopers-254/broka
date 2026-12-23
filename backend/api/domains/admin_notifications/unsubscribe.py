"""/notifications/unsubscribe/{token}: the link every broadcast email carries.

    GET   a page that asks "stop these emails?" with one button - a link
          scanner or a mail client's preview that fetches the URL changes
          nothing
    POST  turns the preference off: the page's button, or a mail client's
          RFC 8058 one-click request (body "List-Unsubscribe=One-Click")

The token names one account and one email preference (content.py) and is
signed; it signs nobody in, and the page shows nothing about the account.
An unsubscribe can only turn something off, and is recorded as a consent
event with the source "email_link".
"""
from __future__ import annotations

import logging
from html import escape

from fastapi import APIRouter, Depends, Request
from fastapi.responses import HTMLResponse, PlainTextResponse
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core import notification_preferences as prefs
from api.database import User, get_db
from api.domains.admin_notifications import content


router = APIRouter()
logger = logging.getLogger(__name__)

_HEADERS = {
    "Cache-Control": "no-store",
    "Referrer-Policy": "no-referrer",
    "X-Content-Type-Options": "nosniff",
    "X-Frame-Options": "DENY",
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'; form-action 'self'; "
                               "frame-ancestors 'none'; base-uri 'none'",
}
_WHAT = {
    "marketing_email": "offers and news from BROKA",
    "announcement_email": "announcements from BROKA",
}


def _page(title: str, body: str, status: int = 200) -> HTMLResponse:
    html = (
        "<!doctype html><html lang=\"en\"><head><meta charset=\"utf-8\">"
        "<meta name=\"viewport\" content=\"width=device-width, initial-scale=1\">"
        f"<meta name=\"robots\" content=\"noindex\"><title>{escape(title)} · BROKA</title></head>"
        "<body style=\"margin:0;background:#f6f7fb;font-family:-apple-system,Segoe UI,Roboto,"
        "Helvetica,Arial,sans-serif;color:#111827;\">"
        "<main style=\"max-width:440px;margin:12vh auto;padding:32px 28px;background:#fff;"
        "border-radius:16px;box-shadow:0 10px 30px rgba(17,24,39,.08);\">"
        "<p style=\"margin:0 0 18px;font-weight:700;letter-spacing:3px;color:#6d28d9;\">BROKA</p>"
        f"<h1 style=\"margin:0 0 12px;font-size:20px;\">{escape(title)}</h1>{body}</main></body></html>"
    )
    return HTMLResponse(html, status_code=status, headers=_HEADERS)


def _invalid() -> HTMLResponse:
    return _page(
        "This link is not valid",
        "<p style=\"line-height:1.6;color:#4b5563;\">It may have been copied incompletely. "
        "Open the link from the email again, or change what BROKA sends you in your account's "
        "notification settings.</p>",
        status=404,
    )


@router.get("/{token}", response_class=HTMLResponse, include_in_schema=False)
async def unsubscribe_page(token: str):
    read = content.read_unsubscribe_token(token)
    if read is None:
        return _invalid()
    _, preference = read
    return _page(
        "Stop these emails?",
        f"<p style=\"line-height:1.6;color:#4b5563;\">You will no longer get {escape(_WHAT[preference])} "
        "by email. Emails about your own orders and account are not affected.</p>"
        "<form method=\"post\" style=\"margin-top:22px;\">"
        "<button type=\"submit\" style=\"width:100%;padding:12px 16px;border:0;border-radius:10px;"
        "background:#6d28d9;color:#fff;font-size:15px;font-weight:600;cursor:pointer;\">"
        "Unsubscribe</button></form>",
    )


@router.post("/{token}", include_in_schema=False)
async def unsubscribe(token: str, request: Request, db: AsyncSession = Depends(get_db)):
    read = content.read_unsubscribe_token(token)
    one_click = False
    try:
        form = await request.form()
        one_click = form.get("List-Unsubscribe") == "One-Click"
    except Exception:  # noqa: BLE001 - a body we cannot read is the page's own empty form
        one_click = False
    if read is None:
        if one_click:
            return PlainTextResponse("invalid link", status_code=404, headers=_HEADERS)
        return _invalid()
    user_id, preference = read
    exists = (await db.execute(select(User.id).where(User.id == user_id))).first() is not None
    if exists:
        await prefs.set_many(db, user_id, {preference: False}, source="email_link")
        logger.info("[notify] UNSUBSCRIBED user=%s preference=%s one_click=%s", user_id, preference, one_click)
    if one_click:
        return PlainTextResponse("unsubscribed", headers=_HEADERS)
    return _page(
        "You are unsubscribed",
        f"<p style=\"line-height:1.6;color:#4b5563;\">BROKA will not send you {escape(_WHAT[preference])} "
        "by email any more. You can turn them back on in your account's notification settings.</p>",
    )


__all__ = ["router"]
