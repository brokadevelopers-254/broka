"""Administrator "new app update" notifications (api/domains/app_updates).

What these hold to:
  * one message, sent in-app, by SMS or both, with the download link optional
    and defaulting to the site's /download/android; a link may only be an
    https://broka.co.ke address, so the same text is safe on every phone;
  * in-app goes out as a `product_update` announcement (service_communications)
    and SMS through the administrator broadcast queue (admin_notifications) -
    same consent, quiet hours, verified numbers and two-person approval
    threshold as the SMS campaign tool;
  * a retry with the same idempotency key never announces twice, and a
    different payload under that key is refused;
  * the history lists what was sent and derives each delivery's live state.
"""
from __future__ import annotations

import uuid
from dataclasses import replace

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, func, select

import api.core.notification_outbox as outbox
from api.core.config import settings
from api.core.permissions import Permission
from api.database import AsyncSessionLocal, EmailOtp, PhoneOtp, User, init_db, reset_engine
from api.domains.admin_notifications import delivery as lane
from api.domains.admin_notifications import router as broadcast_router
from api.domains.service_communications import service as comms_service
from api.models.admin_governance import (
    AdminApprovalRequest, AdminIdempotencyRecord, AdminSecurityProfile,
    AdminSecuritySetting, AdminUserPermission, AdminUserRole,
)
from api.models.admin_notification import AdminNotificationBroadcast, AdminNotificationSender
from api.models.app_update import AppUpdateNotification
from api.models.notification import (
    NotificationConsentEvent, NotificationDelivery, NotificationPreference,
)
from api.models.service_communication import (
    ServiceCommunication, ServiceCommunicationDeviceDelivery,
    ServiceCommunicationRecipient, ServiceCommunicationVersion,
)
from api.models.user_activity import UserSession
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / f"test_app_updates_{uuid.uuid4().hex}.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    mp.setenv("ENV", "test")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as c:
        yield c


@pytest_asyncio.fixture(autouse=True)
async def clean():
    async with AsyncSessionLocal() as db:
        for model in (
            ServiceCommunicationDeviceDelivery, ServiceCommunicationRecipient,
            ServiceCommunicationVersion, ServiceCommunication,
            AppUpdateNotification,
            NotificationDelivery, AdminNotificationBroadcast, AdminNotificationSender,
            AdminApprovalRequest, AdminIdempotencyRecord, AdminSecuritySetting,
            NotificationConsentEvent, NotificationPreference, EmailOtp, PhoneOtp,
            UserSession, AdminUserPermission, AdminUserRole, AdminSecurityProfile, User,
        ):
            await db.execute(delete(model))
        await db.commit()
    yield


@pytest.fixture(autouse=True)
def fast_lane(monkeypatch):
    """No pacing and no quiet hours: the clock of the machine running the
    suite must not decide whether the texts go out."""
    monkeypatch.setattr(lane, "settings", replace(
        settings, admin_broadcast_sms_per_second=10_000,
        admin_broadcast_email_per_second=10_000,
        admin_broadcast_concurrency=2, admin_broadcast_pass_seconds=20,
    ))
    monkeypatch.setattr(outbox, "quiet_hours_until", lambda now: None)


@pytest.fixture
def texts(monkeypatch):
    calls = []

    async def fake_sms(phone, text):
        calls.append((phone, text))
        return True, "texin", f"sms_{len(calls)}", None

    monkeypatch.setattr(outbox, "_send_sms", fake_sms)
    return calls


async def _user(*, admin: bool = False, phone: str | None = None,
                phone_verified: bool = True) -> User:
    tag = uuid.uuid4().hex[:10]
    phone_suffix = f"{uuid.uuid4().int % 100000000:08d}"
    user = User(
        name="Admin" if admin else f"User {tag}",
        phone=phone or f"+2547{phone_suffix}",
        email=f"{tag}@example.com",
        password_hash="x",
        is_admin=admin,
        trust_score=100,
        account_status="active",
        phone_verified=phone_verified,
        email_verified=True,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _auth(user: User, **kwargs) -> dict:
    from tests.admin_support import make_admin_session_headers
    return await make_admin_session_headers(user, **kwargs)


def _key() -> str:
    return uuid.uuid4().hex


async def _notify(client, admin: User, body: dict, key: str | None = None):
    headers = await _auth(admin)
    headers["X-Idempotency-Key"] = key or _key()
    return await client.post("/admin/app-updates/notify", headers=headers, json=body)


async def _history(client, admin: User, **params) -> dict:
    response = await client.get("/admin/app-updates", headers=await _auth(admin), params=params)
    assert response.status_code == 200, response.text
    return response.json()


async def _set_threshold(value: int) -> None:
    async with AsyncSessionLocal() as db:
        db.add(AdminSecuritySetting(id=1, two_person_broadcast_threshold=value))
        await db.commit()


async def _count(model) -> int:
    async with AsyncSessionLocal() as db:
        return int((await db.execute(select(func.count(model.id)))).scalar() or 0)


# ── Config and preview ───────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_config_reports_channels_default_link_and_limits(client):
    admin = await _user(admin=True)
    response = await client.get("/admin/app-updates/config", headers=await _auth(admin))
    assert response.status_code == 200, response.text
    body = response.json()

    assert body["default_download_link"] == "https://broka.co.ke/download/android"
    assert body["sms"]["configured"] is True
    assert body["sms"]["max_length"] == broadcast_router.SMS_MESSAGE_MAX
    assert body["in_app"]["available"] is True
    assert body["message_max"] == 4000
    assert body["title_max"] == 160
    assert body["version_max"] == 32
    assert body["max_audience"] == broadcast_router.MAX_AUDIENCE
    assert body["two_person_threshold"] == 1000


@pytest.mark.asyncio
async def test_config_and_preview_need_a_broadcast_permission_and_notify_needs_reauth(client):
    viewer = await _user(admin=True)
    viewer_h = await _auth(viewer, permissions=[Permission.VIEW_BROADCASTS])

    assert (await client.get("/admin/app-updates/config", headers=viewer_h)).status_code == 200
    preview = await client.post(
        "/admin/app-updates/preview", headers=viewer_h, json={"channels": ["in_app"]},
    )
    assert preview.status_code == 200, preview.text
    # Reading the audience is not sending: notify refuses the missing permission.
    refused = await client.post(
        "/admin/app-updates/notify", headers={**viewer_h, "X-Idempotency-Key": _key()},
        json={"message": "A new version is ready.", "channels": ["in_app"]},
    )
    assert refused.status_code == 403, refused.text

    # A sender whose step-up reauthentication has lapsed is refused too, and
    # nothing is created.
    sender = await _user(admin=True)
    stale_h = await _auth(sender, reauth=False)
    stale = await client.post(
        "/admin/app-updates/notify", headers={**stale_h, "X-Idempotency-Key": _key()},
        json={"message": "A new version is ready.", "channels": ["in_app"]},
    )
    assert stale.status_code == 403, stale.text
    assert stale.headers.get("x-error-code") == "REAUTH_REQUIRED"
    assert await _count(AppUpdateNotification) == 0

    plain = await _user()
    plain_r = await client.post(
        "/admin/app-updates/preview", headers=await _auth(plain), json={"channels": ["in_app"]},
    )
    assert plain_r.status_code == 403, plain_r.text


@pytest.mark.asyncio
async def test_preview_counts_reachable_accounts_per_channel(client):
    admin = await _user(admin=True)
    for _ in range(3):
        await _user()
    await _user(phone_verified=False)

    headers = await _auth(admin)
    both = await client.post(
        "/admin/app-updates/preview", headers=headers, json={"channels": ["in_app", "sms"]},
    )
    assert both.status_code == 200, both.text
    body = both.json()
    # Every active account gets the in-app announcement; SMS only reaches
    # verified numbers, which is one fewer here.
    assert body["in_app"]["reachable"] == 5
    assert body["in_app"]["allowed"] is True
    assert body["sms"]["reachable"] == 4
    assert body["sms"]["allowed"] is True
    assert body["sms"]["configured"] is True

    only_sms = await client.post(
        "/admin/app-updates/preview", headers=headers, json={"channels": ["sms"]},
    )
    assert only_sms.status_code == 200, only_sms.text
    assert only_sms.json()["in_app"] is None
    assert only_sms.json()["sms"]["reachable"] == 4


# ── Sending ──────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_in_app_only_publishes_a_product_update_with_the_default_link(client):
    admin = await _user(admin=True)
    for _ in range(2):
        await _user()

    response = await _notify(client, admin, {
        "version": "2.3.1",
        "message": "Faster calls and a new look.",
        "channels": ["in_app"],
    })
    assert response.status_code == 202, response.text
    body = response.json()

    assert body["ok"] is True
    assert body["version"] == "2.3.1"
    assert body["download_link"] == "https://broka.co.ke/download/android"
    assert body["channels"] == ["in_app"]
    assert body["sms"] is None
    in_app = body["in_app"]
    assert in_app["published"] is True
    assert in_app["title"] == "BROKA 2.3.1 is ready"
    assert in_app["body"] == (
        "Faster calls and a new look.\n\nDownload: https://broka.co.ke/download/android"
    )
    assert in_app["deep_link"] == "https://broka.co.ke/download/android"
    assert in_app["audience"] == 3
    assert in_app["status"] in ("publishing", "published", "completed")

    async with AsyncSessionLocal() as db:
        comm = (await db.execute(
            select(ServiceCommunication).where(ServiceCommunication.id == in_app["communication_id"])
        )).scalar_one()
        assert comm.communication_type == "product_update"
        assert comm.status in ("publishing", "published", "completed")
        assert comm.deep_link == "https://broka.co.ke/download/android"
        assert comm.channels_json == '["in_app"]'
    # No SMS was queued for an in-app-only announcement.
    assert await _count(AdminNotificationBroadcast) == 0
    assert await _count(AppUpdateNotification) == 1

    history = await _history(client, admin)
    assert history["total"] == 1
    item = history["items"][0]
    assert item["version"] == "2.3.1"
    assert item["channels"] == ["in_app"]
    assert item["download_link"] == "https://broka.co.ke/download/android"
    assert item["status"] == "sending"
    assert item["created_by"] == {"name": "Admin"}
    assert item["in_app"]["communication_id"] == in_app["communication_id"]
    assert item["sms"] is None


@pytest.mark.asyncio
async def test_sms_only_queues_an_announcement_with_the_link_and_the_lane_sends_it(client, texts):
    admin = await _user(admin=True)
    await _user()
    await _user()

    response = await _notify(client, admin, {
        "message": "BROKA 2.4 is out with faster chat.",
        "channels": ["sms"],
    })
    assert response.status_code == 202, response.text
    body = response.json()

    assert body["in_app"] is None
    sms = body["sms"]
    assert sms["approval_required"] is False
    assert sms["status"] == "queued"
    assert sms["recipients"] == 3
    assert sms["broadcast_id"]
    assert sms["message"] == (
        "BROKA 2.4 is out with faster chat.\nDownload: https://broka.co.ke/download/android"
    )
    assert await _count(ServiceCommunication) == 0
    assert await _count(AppUpdateNotification) == 1

    await lane.run_broadcast_lane()
    assert len(texts) == 3
    assert all(text.endswith("\nDownload: https://broka.co.ke/download/android") for _, text in texts)

    history = await _history(client, admin)
    item = history["items"][0]
    assert item["channels"] == ["sms"]
    assert item["status"] == "sent"
    assert item["in_app"] is None
    assert item["sms"]["broadcast_id"] == sms["broadcast_id"]
    assert item["sms"]["status"] == "completed"
    assert item["sms"]["recipient_count"] == 3
    assert item["sms"]["completed_at"] is not None


@pytest.mark.asyncio
async def test_both_channels_without_the_link_omit_it_everywhere(client, texts):
    admin = await _user(admin=True)
    await _user()

    response = await _notify(client, admin, {
        "message": "A new version is ready to install.",
        "channels": ["in_app", "sms"],
        "include_download_link": False,
        # Ignored while the link is switched off.
        "download_link": "https://broka.co.ke/download/android",
    })
    assert response.status_code == 202, response.text
    body = response.json()

    assert body["download_link"] is None
    assert body["in_app"]["body"] == "A new version is ready to install."
    assert body["in_app"]["deep_link"] is None
    assert body["in_app"]["title"] == "BROKA app update"
    assert body["sms"]["message"] == "A new version is ready to install."
    assert "Download:" not in body["sms"]["message"]
    assert body["sms"]["recipients"] == 2

    await lane.run_broadcast_lane()
    assert texts and all("Download:" not in text for _, text in texts)

    history = await _history(client, admin)
    item = history["items"][0]
    assert item["download_link"] is None
    assert item["channels"] == ["in_app", "sms"]
    assert item["in_app"] is not None and item["sms"] is not None


@pytest.mark.asyncio
async def test_version_title_and_custom_link_are_cleaned_and_carried(client):
    admin = await _user(admin=True)
    await _user()

    response = await _notify(client, admin, {
        "version": "  v2.4.0-beta ",
        "title": "  New BROKA build  ",
        "message": "  Faster chat is here.  ",
        "channels": ["in_app"],
        "download_link": "https://www.broka.co.ke/download/android",
    })
    assert response.status_code == 202, response.text
    body = response.json()

    assert body["version"] == "2.4.0-beta"
    assert body["download_link"] == "https://www.broka.co.ke/download/android"
    assert body["in_app"]["title"] == "New BROKA build"
    assert body["in_app"]["body"] == (
        "Faster chat is here.\n\nDownload: https://www.broka.co.ke/download/android"
    )
    assert body["in_app"]["deep_link"] == "https://www.broka.co.ke/download/android"

    item = (await _history(client, admin))["items"][0]
    assert item["version"] == "2.4.0-beta"
    assert item["title"] == "New BROKA build"
    assert item["message"] == "Faster chat is here."
    assert item["download_link"] == "https://www.broka.co.ke/download/android"


@pytest.mark.asyncio
async def test_the_audience_must_not_be_empty(client):
    admin = await _user(admin=True)
    # Only the admin account exists, and flagged accounts are outside every
    # operational audience - so there is nobody to notify.
    async with AsyncSessionLocal() as db:
        rows = (await db.execute(select(User))).scalars().all()
        for row in rows:
            row.is_flagged = True
        await db.commit()

    response = await _notify(client, admin, {
        "message": "A new version is ready.", "channels": ["in_app"],
    })
    assert response.status_code == 422, response.text
    assert response.headers.get("x-error-code") == "audience_empty"
    assert await _count(AppUpdateNotification) == 0
    assert await _count(ServiceCommunication) == 0


@pytest.mark.asyncio
async def test_an_sms_too_long_for_the_link_is_refused_before_anything_is_sent(client):
    admin = await _user(admin=True)
    await _user()
    link_line = "\nDownload: https://broka.co.ke/download/android"
    message = "x" * (broadcast_router.SMS_MESSAGE_MAX - len(link_line) + 1)

    response = await _notify(client, admin, {"message": message, "channels": ["in_app", "sms"]})
    assert response.status_code == 422, response.text
    assert response.headers.get("x-error-code") == "sms_too_long"
    # Refused before the in-app half published anything.
    assert await _count(ServiceCommunication) == 0
    assert await _count(AdminNotificationBroadcast) == 0
    assert await _count(AppUpdateNotification) == 0

    # Without the link the same message fits.
    ok = await _notify(client, admin, {
        "message": message, "channels": ["in_app", "sms"], "include_download_link": False,
    })
    assert ok.status_code == 202, ok.text
    assert ok.json()["sms"]["message"] == message


@pytest.mark.asyncio
@pytest.mark.parametrize("body,code", [
    ({"message": "Update", "channels": []}, "channels"),
    ({"message": "Update", "channels": ["email"]}, "channels"),
    ({"message": "Update", "channels": ["sms", "sms"]}, "channels"),
    ({"message": "   ", "channels": ["in_app"]}, "message"),
    ({"message": "Hi {first_name}, update", "channels": ["in_app"]}, "message"),
    ({"message": "Hi {first_name}, update", "channels": ["sms"]}, "message"),
    ({"message": "x" * 4001, "channels": ["in_app"]}, "message"),
    ({"message": "Update", "channels": ["in_app"], "version": "2.3.1 beta!"}, "version"),
    ({"message": "Update", "channels": ["in_app"], "title": "x" * 161}, "title"),
    ({"message": "Update", "channels": ["in_app"], "download_link": "http://broka.co.ke/download"}, "download_link"),
    ({"message": "Update", "channels": ["in_app"], "download_link": "https://evil.example/download"}, "download_link"),
    ({"message": "Update", "channels": ["in_app"], "download_link": "https://broka.co.ke.evil.example/download"}, "download_link"),
    ({"message": "Update", "channels": ["in_app"], "download_link": "https://admin:secret@broka.co.ke/download"}, "download_link"),
    ({"message": "Update", "channels": ["in_app"], "download_link": "https://broka.co.ke/" + "a" * 500}, "download_link"),
    ({"message": "Update", "channels": ["in_app"], "audience": {"kind": "all"}}, "extra"),
])
async def test_invalid_requests_are_refused_without_side_effects(client, body, code):
    admin = await _user(admin=True)
    await _user()
    response = await _notify(client, admin, body)
    assert response.status_code == 422, (body, response.text)
    assert code in response.text
    assert await _count(ServiceCommunication) == 0
    assert await _count(AdminNotificationBroadcast) == 0
    assert await _count(AppUpdateNotification) == 0


@pytest.mark.asyncio
async def test_notify_requires_an_idempotency_key(client):
    admin = await _user(admin=True)
    await _user()
    response = await client.post(
        "/admin/app-updates/notify", headers=await _auth(admin),
        json={"message": "A new version is ready.", "channels": ["in_app"]},
    )
    assert response.status_code == 400, response.text
    assert response.headers.get("x-error-code") == "idempotency_key_required"
    assert await _count(AppUpdateNotification) == 0


# ── Idempotency ──────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_an_idempotent_retry_never_announces_twice_and_a_changed_payload_conflicts(
    client, texts,
):
    admin = await _user(admin=True)
    await _user()
    body = {
        "version": "2.5.0",
        "message": "BROKA 2.5 is ready.",
        "channels": ["in_app", "sms"],
    }
    key = _key()

    first = await _notify(client, admin, body, key)
    assert first.status_code == 202, first.text
    first_body = first.json()

    repeated = await _notify(client, admin, body, key)
    assert repeated.status_code == 202, repeated.text
    repeated_body = repeated.json()
    assert repeated_body["in_app"]["communication_id"] == first_body["in_app"]["communication_id"]
    assert repeated_body["sms"]["broadcast_id"] == first_body["sms"]["broadcast_id"]
    assert repeated_body["request_fingerprint"] == first_body["request_fingerprint"]

    changed = await _notify(client, admin, {**body, "message": "Something else."}, key)
    assert changed.status_code == 409, changed.text

    assert await _count(ServiceCommunication) == 1
    assert await _count(AdminNotificationBroadcast) == 1
    assert await _count(AppUpdateNotification) == 1
    assert (await _history(client, admin))["total"] == 1

    await lane.run_broadcast_lane()
    assert len(texts) == 2


# ── Two-person approval for a mass SMS ───────────────────────────────────────

@pytest.mark.asyncio
async def test_mass_sms_waits_for_a_second_admin_while_in_app_publishes(client, texts):
    await _set_threshold(1)
    initiator = await _user(admin=True)
    approver = await _user(admin=True)
    for _ in range(2):
        await _user()

    response = await _notify(client, initiator, {
        "version": "2.6.0",
        "message": "BROKA 2.6 is ready.",
        "channels": ["in_app", "sms"],
    })
    assert response.status_code == 202, response.text
    body = response.json()

    assert body["in_app"]["published"] is True
    assert body["sms"]["approval_required"] is True
    assert body["sms"]["status"] == "pending_approval"
    assert body["sms"]["broadcast_id"] is None
    approval_id = body["sms"]["approval_id"]
    assert approval_id
    # The in-app announcement is already out; no SMS is queued yet.
    assert await _count(ServiceCommunication) == 1
    assert await _count(AdminNotificationBroadcast) == 0

    # Let the in-app delivery pass finish, so only the SMS is outstanding.
    await comms_service.run_service_communications_pass()

    history = await _history(client, initiator)
    item = history["items"][0]
    assert item["status"] == "pending_approval"
    assert item["in_app"]["communication_id"] == body["in_app"]["communication_id"]
    assert item["sms"]["approval_id"] == approval_id
    assert item["sms"]["status"] == "pending_approval"
    assert item["sms"]["broadcast_id"] is None

    # The initiator may not approve their own mass text.
    own = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve",
        headers=await _auth(initiator), json={"reason": "self"},
    )
    assert own.status_code == 403, own.text
    assert await _count(AdminNotificationBroadcast) == 0

    approved = await client.post(
        f"/admin/governance/approvals/{approval_id}/approve",
        headers=await _auth(approver), json={"reason": "Checked the text"},
    )
    assert approved.status_code == 200, approved.text
    assert await _count(AdminNotificationBroadcast) == 1

    await lane.run_broadcast_lane()
    assert len(texts) == 4
    assert all("Download: https://broka.co.ke/download/android" in text for _, text in texts)

    item = (await _history(client, initiator))["items"][0]
    assert item["sms"]["broadcast_id"] is not None
    assert item["sms"]["status"] == "completed"
    assert item["in_app"]["status"] == "completed"
    assert item["status"] == "sent"


# ── History ──────────────────────────────────────────────────────────────────

@pytest.mark.asyncio
async def test_history_lists_newest_first_and_paginates(client):
    admin = await _user(admin=True)
    await _user()

    first = await _notify(client, admin, {"message": "First build.", "channels": ["in_app"]})
    second = await _notify(client, admin, {"message": "Second build.", "channels": ["in_app"]})
    assert first.status_code == 202 and second.status_code == 202

    response = await client.get(
        "/admin/app-updates", headers=await _auth(admin), params={"limit": 1, "offset": 0},
    )
    assert response.status_code == 200, response.text
    assert response.headers.get("x-total-count") == "2"
    page = response.json()
    assert page["total"] == 2 and page["limit"] == 1 and page["offset"] == 0
    assert [item["message"] for item in page["items"]] == ["Second build."]

    older = await _history(client, admin, limit=1, offset=1)
    assert [item["message"] for item in older["items"]] == ["First build."]

    # A viewer with the broadcast read permission may list the history.
    viewer = await _user(admin=True)
    viewer_h = await _auth(viewer, permissions=[Permission.VIEW_BROADCASTS])
    listed = await client.get("/admin/app-updates", headers=viewer_h)
    assert listed.status_code == 200, listed.text

    plain = await _user()
    refused = await client.get("/admin/app-updates", headers=await _auth(plain))
    assert refused.status_code == 403, refused.text
