"""Store-owner reports use the existing complaint triage and admin actions."""
from __future__ import annotations

import uuid

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, select

from api.database import AsyncSessionLocal, AuditLog, User, init_db, reset_engine
from api.models.admin_alert import AdminAlert
from api.models.feedback import UserFeedback
from api.models.store import Store
from api.security import create_access_token
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / f"test_store_owner_reports_{uuid.uuid4().hex}.db"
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
        # audit_logs is append-only; never deleted between tests
        from api.models.admin_governance import (
            AdminSecurityProfile, AdminUserPermission, AdminUserRole,
        )
        from api.models.user_activity import UserSession
        for model in (
            UserSession, AdminUserPermission, AdminUserRole, AdminSecurityProfile,
            AdminAlert, UserFeedback, Store, User,
        ):
            await db.execute(delete(model))
        await db.commit()
    yield


async def _user(*, admin: bool = False) -> User:
    tag = uuid.uuid4().hex[:10]
    user = User(
        name=f"User {tag}", phone=f"+2547{tag[:8]}", email=f"{tag}@reports.test",
        password_hash="x", is_admin=admin,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _store(owner: User) -> Store:
    store = Store(
        owner_id=owner.id, name="Clanix Electronics", slug=f"clanix-{uuid.uuid4().hex[:8]}",
        category="Electronics",
    )
    async with AsyncSessionLocal() as db:
        db.add(store)
        await db.commit()
        await db.refresh(store)
    return store


async def _auth(user) -> dict:
    from tests.admin_support import make_admin_session_headers
    return await make_admin_session_headers(user)


@pytest.mark.asyncio
async def test_a_store_report_reaches_admin_with_store_owner_context_and_triage(client):
    reporter, owner, admin = await _user(), await _user(), await _user(admin=True)
    store = await _store(owner)
    description = "The owner asked me to pay outside BROKA. SECRET-DETAILS"

    response = await client.post(
        f"/stores/{store.id}/reports", headers=await _auth(reporter),
        json={"category": "safety", "description": description},
    )
    assert response.status_code == 201, response.text
    filed = response.json()
    assert filed["status"] == "open"

    async with AsyncSessionLocal() as db:
        row = await db.get(UserFeedback, filed["id"])
        assert row is not None
        report_id = row.id
        assert row.kind == "complaint" and row.category == "safety" and row.severity == "high"
        assert row.user_id == reporter.id and row.related_store_id == store.id
        assert row.related_user_id == owner.id and row.subject == "Store owner report: Clanix Electronics"
        audit = (await db.execute(
            select(AuditLog).where(AuditLog.action == "store_owner_report_filed",
                                   AuditLog.resource_id == report_id)
        )).scalar_one()
        assert "SECRET-DETAILS" not in (audit.detail or "")
        alerts = (await db.execute(
            select(AdminAlert).where(AdminAlert.kind == "complaint_filed")
        )).scalars().all()
        assert [a.meta for a in alerts] == [{"feedback_id": report_id}]

    queue = await client.get(
        f"/admin/feedback?related_store_id={store.id}", headers=await _auth(admin),
    )
    assert queue.status_code == 200, queue.text
    assert [item["id"] for item in queue.json()["items"]] == [report_id]
    assert queue.json()["items"][0]["related_store_id"] == store.id

    detail = await client.get(f"/admin/feedback/{report_id}", headers=await _auth(admin))
    assert detail.status_code == 200, detail.text
    body = detail.json()
    assert body["related_store"]["name"] == store.name
    assert body["related_store"]["owner_id"] == owner.id
    assert body["related_user"]["id"] == owner.id

    resolved = await client.patch(
        f"/admin/feedback/{report_id}", headers=await _auth(admin),
        json={"status": "resolved", "admin_response": "We reviewed the report with the owner."},
    )
    assert resolved.status_code == 200, resolved.text
    assert resolved.json()["status"] == "resolved"


@pytest.mark.asyncio
async def test_an_owner_cannot_report_their_own_store_and_unknown_stores_404(client):
    owner, reporter = await _user(), await _user()
    store = await _store(owner)

    own = await client.post(
        f"/stores/{store.id}/reports", headers=await _auth(owner),
        json={"description": "This is my own store report."},
    )
    assert own.status_code == 422

    missing = await client.post(
        "/stores/not-a-store/reports", headers=await _auth(reporter),
        json={"description": "This store does not exist."},
    )
    assert missing.status_code == 404


@pytest.mark.asyncio
async def test_reporting_requires_auth_and_a_real_description(client):
    reporter = await _user()
    # Use another owner so the validation check is reached rather than the
    # self-report guard.
    other = await _user()
    other_store = await _store(other)

    anonymous = await client.post(
        f"/stores/{other_store.id}/reports", json={"description": "A valid report description."},
    )
    assert anonymous.status_code == 401

    short = await client.post(
        f"/stores/{other_store.id}/reports", headers=await _auth(reporter),
        json={"description": "too short"},
    )
    assert short.status_code == 422

    invalid = await client.post(
        f"/stores/{other_store.id}/reports", headers=await _auth(reporter),
        json={"category": "not-a-category", "description": "A valid report description."},
    )
    assert invalid.status_code == 422
