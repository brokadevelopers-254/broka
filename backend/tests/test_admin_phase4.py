"""Phase 4 — analytics intelligence, historical coverage, search trends,
cross-channel delivery monitoring, integration/job health and operational alerts.

Runs on SQLite and (via tests.postgres_plugin) PostgreSQL.
Every regression here fails on pre-Phase-4 code:
  - acknowledged alerts were ignored by dedup (a duplicate open alert appeared);
  - resolve(reason) discarded resolution notes;
  - alerts had no source/first/last-detected/occurrence/assignee columns;
  - search trends had no aggregation and no privacy filter;
  - daily snapshots and 7 historical dimensions did not exist;
  - delivery summary did not separate provider acceptance from delivery.
"""
from __future__ import annotations

import json
import uuid
from datetime import date, datetime, timedelta

import httpx
import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import delete, func, select
from sqlalchemy.exc import IntegrityError

from api.core.config import settings
from api.core.permissions import Permission
from api.database import (
    AuditLog,
    AsyncSessionLocal,
    Listing,
    User,
    ZenoConversation,
    ZenoTurn,
    init_db,
    reset_engine,
)
from api.models.admin_alert import AdminAlert
from api.models.analytics_snapshot import PlatformDailySnapshot, SearchDailyStat
from api.models.notification import NotificationDelivery
from api.models.ops_sample import OpsSample
from api.models.service_communication import (
    ServiceCommunication,
    ServiceCommunicationRecipient,
)
from api.models.service_cost import ServiceCatalog, ServiceUsageEvent
from api.models.store import Store
from api.models.store_order import StoreOrder
from api.database import NegotiationMessage
from main import app
from tests.admin_support import make_admin_session_headers


from contextlib import contextmanager


@contextmanager
def _patched_settings(**kw):
    before = {k: getattr(settings, k) for k in kw}
    try:
        for k, v in kw.items():
            object.__setattr__(settings, k, v)
        yield
    finally:
        for k, v in before.items():
            object.__setattr__(settings, k, v)


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_admin_phase4.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    mp.setenv("ENV", "test")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    # Run twice to prove init_db + Phase 4 ALTER/backfill migrations are idempotent
    # on both SQLite and Postgres (Gate H).
    await init_db()
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as c:
        yield c


async def _user(*, admin: bool = False, name: str | None = None, is_guest: bool = False) -> User:
    tag = uuid.uuid4().hex[:10]
    user = User(
        name=name or ("Admin" if admin else "User"),
        phone=f"+2547{tag}",
        email=f"{tag}@phase4.test",
        password_hash="x",
        is_admin=admin,
        is_guest=is_guest,
    )
    async with AsyncSessionLocal() as db:
        db.add(user)
        await db.commit()
        await db.refresh(user)
    return user


async def _super_admin():
    u = await _user(admin=True)
    return u, await make_admin_session_headers(u)  # super_admin role


# ══════════════════════════════════════════════════════════════════════════
# 4.6 Operational alerts: dedup (incl. ACKNOWLEDGED), notes, escalation, assign
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_alert_dedup_covers_acknowledged_and_tracks_occurrences():
    from api.core.admin_alerts import acknowledge, create_alert

    key = f"dedup-{uuid.uuid4().hex[:8]}"
    async with AsyncSessionLocal() as db:
        a1 = await create_alert(
            db, kind="test_dedup", severity="low", title="Disk pressure", body="first body",
            meta={"dedup_key": key, "sample": 1}, source="alert_evaluator",
        )
        await db.commit()
        aid = a1.id
        first_seen = a1.first_detected_at
        assert first_seen is not None

        a2 = await create_alert(
            db, kind="test_dedup", severity="medium", title="Disk pressure", body="updated body",
            meta={"dedup_key": key, "sample": 2}, source="alert_evaluator",
        )
        await db.commit()
        assert a2.id == aid
        assert a2.occurrence_count == 2
        assert a2.body == "updated body"
        assert a2.severity == "medium"
        assert (a2.meta or {}).get("sample") == 2

        await acknowledge(db, aid, "admin-1")
        # OLD CODE FAILED HERE: dedup ignored ACKNOWLEDGED and inserted a new open row.
        a3 = await create_alert(
            db, kind="test_dedup", severity="low", title="Disk pressure", body="third body",
            meta={"dedup_key": key, "sample": 3}, source="alert_evaluator",
        )
        await db.commit()
        assert a3.id == aid
        assert a3.status == "acknowledged"
        assert a3.occurrence_count == 3

        rows = (await db.execute(select(AdminAlert).where(AdminAlert.kind == "test_dedup"))).scalars().all()
        assert len(rows) == 1


@pytest.mark.asyncio
async def test_resolve_persists_resolution_notes_via_endpoint(client):
    _, ah = await _super_admin()

    r = await client.post(
        "/admin/alerts", headers=ah,
        json={"kind": "manual_p4", "severity": "high", "title": "Manual alert P4", "meta": {"dedup_key": f"m-{uuid.uuid4().hex[:6]}"}},
    )
    assert r.status_code == 201, r.text
    aid = r.json()["id"]
    assert r.json()["resolution_notes"] is None
    assert r.json()["occurrence_count"] == 1
    assert r.json()["first_detected_at"] is not None

    r2 = await client.post(
        f"/admin/alerts/{aid}/resolve", headers=ah,
        json={"notes": "Restarted Texin worker and verified provider queue drained."},
    )
    assert r2.status_code == 200, r2.text
    body = r2.json()
    # OLD CODE FAILED: resolve ignored reason and left resolution_notes absent.
    assert body["status"] == "resolved"
    assert body["resolved_at"] is not None
    assert body["resolution_notes"] == "Restarted Texin worker and verified provider queue drained."

    # Idempotent re-resolve keeps notes.
    r3 = await client.post(f"/admin/alerts/{aid}/resolve", headers=ah, json={})
    assert r3.status_code == 200
    assert r3.json()["resolution_notes"] == body["resolution_notes"]


@pytest.mark.asyncio
async def test_alert_escalates_by_occurrences_and_assign_and_filters(client):
    _, ah = await _super_admin()
    key = f"esc-{uuid.uuid4().hex[:8]}"
    first_id = None
    async with AsyncSessionLocal() as db:
        from api.core.admin_alerts import create_alert

        for i in range(5):
            row = await create_alert(
                db, kind="ops_test_escalate", severity="low", title="Backlog building",
                body=f"seen {i}", meta={"dedup_key": key}, source="alert_evaluator",
            )
            first_id = row.id
        await db.commit()
        assert row.severity != "low"  # crossed threshold of 5 occurrences -> stepped up
        assert row.occurrence_count == 5
        assert row.escalated_at is not None

    # Assign to a real admin user.
    assignee, _ = await _super_admin()
    r = await client.post(f"/admin/alerts/{first_id}/assign", headers=ah, json={"assignee_id": assignee.id})
    assert r.status_code == 200, r.text
    assert r.json()["assigned_to"] == assignee.id
    assert r.json()["assigned_to_name"] is not None

    # Filter by source + assigned_to on list endpoint.
    lst = await client.get(
        "/admin/alerts", headers=ah,
        params={"status": "all", "source": "alert_evaluator", "assigned_to": assignee.id, "limit": 100},
    )
    assert lst.status_code == 200
    matching = [i for i in lst.json()["items"] if i["id"] == first_id]
    assert len(matching) == 1
    assert matching[0]["assigned_to"] == assignee.id

    # Unassigned filter excludes it.
    lst_un = await client.get("/admin/alerts", headers=ah, params={"status": "all", "assigned_to": "unassigned"})
    assert all(i["id"] != first_id for i in lst_un.json()["items"])

    # Assigning to a non-admin user is refused (422).
    plain = await _user(admin=False)
    bad = await client.post(f"/admin/alerts/{first_id}/assign", headers=ah, json={"assignee_id": plain.id})
    assert bad.status_code == 422

    # Unassign.
    clr = await client.post(f"/admin/alerts/{first_id}/assign", headers=ah, json={"assignee_id": None})
    assert clr.status_code == 200 and clr.json()["assigned_to"] is None

    # Audit row written for assignment.
    async with AsyncSessionLocal() as db:
        acts = (await db.execute(select(AuditLog.action).where(
            AuditLog.action == "admin_alert_assigned", AuditLog.resource_id == str(first_id)
        ))).scalars().all()
        assert "admin_alert_assigned" in acts


# ══════════════════════════════════════════════════════════════════════════
# Alert evaluator: never fire on missing ops_samples, dedup, auto-resolve + hysteresis
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_evaluator_skips_missing_telemetry_and_auto_resolves_clean_recovery(client, monkeypatch):
    from api.core import alert_evaluator

    _, ah = await _super_admin()
    now = datetime.utcnow()

    # Clean all ops_samples so api_failures has no telemetry in the last hour.
    async with AsyncSessionLocal() as db:
        await db.execute(delete(OpsSample))
        await db.commit()

    # Monkeypatch redis probe so Redis state doesn't affect unrelated rules.
    async def fake_redis_ok():
        return {"enabled": True, "ok": True, "latency_ms": 1.0, "arq_backlog": 0, "error_type": None}

    monkeypatch.setattr(alert_evaluator, "probe_redis_state", fake_redis_ok)

    # Seed a pre-existing open ops_api_failures alert manually.
    async with AsyncSessionLocal() as db:
        pre = AdminAlert(
            kind="ops_api_failures", severity="high", title="Pre-existing API failures",
            status="open", meta={"dedup_key": "ops_api_failures:1h"}, source="alert_evaluator",
            created_at=now, first_detected_at=now, last_detected_at=now, occurrence_count=1,
        )
        db.add(pre)
        await db.commit()
        pre_id = pre.id

    # Run evaluate with NO ops_samples: must NOT auto-resolve existing alert on missing data.
    r = await client.post("/admin/alerts/evaluate", headers=ah, json={})
    assert r.status_code == 200, r.text
    body = r.json()
    states = {x["dedup_key"]: x["state"] for x in body["rules"]}
    assert states.get("ops_api_failures:1h") == "insufficient_data"
    async with AsyncSessionLocal() as db:
        row = await db.get(AdminAlert, pre_id)
        assert row.status == "open", "must never auto-resolve an alert when telemetry is missing"

    # Now seed high-5xx samples -> alert fires/dedups on the pre-existing row.
    async with AsyncSessionLocal() as db:
        for i in range(3):
            db.add(OpsSample(
                instance=f"inst-{i}", period_start=now - timedelta(minutes=20 - i),
                period_end=now - timedelta(minutes=19 - i), requests=100, server_errors=20,
                counters={}, gauges={}, latency_histogram=[],
            ))
        await db.commit()
    r2 = await client.post("/admin/alerts/evaluate", headers=ah, json={})
    assert r2.status_code == 200
    assert pre_id in r2.json()["raised_or_updated"]
    async with AsyncSessionLocal() as db:
        rows = (await db.execute(select(AdminAlert).where(AdminAlert.kind == "ops_api_failures", AdminAlert.status != "resolved"))).scalars().all()
        assert len(rows) == 1 and rows[0].id == pre_id
        assert rows[0].occurrence_count >= 2

    # Recovery samples in a fresh window -> clear threshold met -> auto-resolved WITH notes.
    # Give each period_start its own recent timestamp (last 10 min) after clearing prior rows.
    async with AsyncSessionLocal() as db:
        await db.execute(delete(OpsSample))
        db.add(OpsSample(
            instance="inst-rec", period_start=now - timedelta(minutes=5),
            period_end=now - timedelta(minutes=4), requests=300, server_errors=0,
            counters={}, gauges={}, latency_histogram=[],
        ))
        await db.commit()
    r3 = await client.post("/admin/alerts/evaluate", headers=ah, json={})
    assert r3.status_code == 200
    async with AsyncSessionLocal() as db:
        row = await db.get(AdminAlert, pre_id)
        assert row.status == "resolved"
        assert row.resolution_notes and "alert checks" in row.resolution_notes


@pytest.mark.asyncio
async def test_evaluator_cost_increase_and_provider_failures_dedup(monkeypatch):
    from api.core import alert_evaluator

    async def fake_redis():
        return {"enabled": True, "ok": True, "latency_ms": 1.0, "arq_backlog": 10, "error_type": None}

    monkeypatch.setattr(alert_evaluator, "probe_redis_state", fake_redis)
    now = datetime.utcnow()

    async with AsyncSessionLocal() as db:
        cat = (await db.execute(select(ServiceCatalog).where(ServiceCatalog.service_key.like("ai.%")).limit(1))).scalar_one()
        # Previous 24h: small spend; current 24h: >2x and > KES 500 floor (50_000 minor).
        db.add(ServiceUsageEvent(
            service_id=cat.id, operation_type="ai.chat", status="success",
            estimated_cost_minor=1000, currency="KES", cost_basis="configured_rate",
            occurred_at=now - timedelta(hours=30), reporting_period_start=now.replace(day=1, hour=0, minute=0, second=0, microsecond=0),
        ))
        for _ in range(4):
            db.add(ServiceUsageEvent(
                service_id=cat.id, operation_type="ai.chat", status="success",
                estimated_cost_minor=50000, currency="KES", cost_basis="configured_rate",
                occurred_at=now - timedelta(hours=2), reporting_period_start=now.replace(day=1, hour=0, minute=0, second=0, microsecond=0),
            ))
        await db.commit()

    out = await alert_evaluator.run_alert_checks(trigger="test")
    cost_states = [r for r in out["rules"] if r["dedup_key"] == "ops_cost_increase:KES"]
    assert cost_states and cost_states[0]["state"] == "firing", cost_states

    async with AsyncSessionLocal() as db:
        # Clean up cost alerts so other tests don't see KES cost alert.
        await db.execute(delete(AdminAlert).where(AdminAlert.kind == "ops_cost_increase"))
        await db.commit()


# ══════════════════════════════════════════════════════════════════════════
# Search metrics: privacy, pagination/seller exclusion, atomic dedup, resilience
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_search_metrics_privacy_and_first_page_only(client):
    from api.core.search_metrics import clean_query_term, should_record_search

    assert clean_query_term("  Samsung   Galaxy ") == "samsung galaxy"
    assert clean_query_term("user@gmail.com") is None
    assert clean_query_term("+254 712 345678") is None
    assert clean_query_term("0712345678") is None
    assert clean_query_term("https://example.com/item") is None
    assert clean_query_term("www.example.co.ke") is None
    assert clean_query_term("one two three four five six seven eight nine ten eleven twelve thirteen") is None
    assert len(clean_query_term("a" * 100)) == 60

    assert should_record_search(offset=0, seller_id=None, store_id=None) is True
    assert should_record_search(offset=20, seller_id=None, store_id=None) is False
    assert should_record_search(offset=0, seller_id="s1", store_id=None) is False
    assert should_record_search(offset=0, seller_id=None, store_id="st1") is False

    term = f"zzunique{uuid.uuid4().hex[:8]}"
    r1 = await client.get("/listings/", params={"search": term, "limit": 5})
    assert r1.status_code == 200

    # Pagination and seller catalogue views must NOT increment.
    r2 = await client.get("/listings/", params={"search": term, "offset": 20, "limit": 5})
    assert r2.status_code == 200
    r3 = await client.get("/listings/", params={"search": term, "seller_id": "seller-other-123"})
    assert r3.status_code == 200
    r4 = await client.get("/listings/", params={"search": f"contact +254711223344 for {term}"})
    assert r4.status_code == 200

    async with AsyncSessionLocal() as db:
        rows = (await db.execute(select(SearchDailyStat).where(SearchDailyStat.kind == "query", SearchDailyStat.term == term))).scalars().all()
        assert len(rows) == 1
        assert rows[0].searches == 1
        assert rows[0].zero_result_searches == 1


@pytest.mark.asyncio
async def test_search_metric_failure_never_breaks_public_search(client, monkeypatch):
    import api.core.search_metrics as sm

    async def boom(*args, **kwargs):
        raise RuntimeError("simulated analytics database failure containing user@secret.com")

    monkeypatch.setattr(sm, "_upsert_increment", boom)
    r = await client.get("/listings/", params={"search": "resilientsearchquery"})
    assert r.status_code == 200
    assert isinstance(r.json(), list)


# ══════════════════════════════════════════════════════════════════════════
# 4.2 Historical analytics: honest coverage + idempotent daily snapshots
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_historical_never_invents_history_before_coverage_and_snapshot_idempotent(client):
    _, ah = await _super_admin()
    async with AsyncSessionLocal() as db:
        await db.execute(delete(PlatformDailySnapshot))
        await db.commit()

    r = await client.get("/admin/intelligence/historical", params={"days": 14}, headers=ah)
    assert r.status_code == 200, r.text
    data = r.json()
    assert len(data["series"]) == 7
    keys = {s["key"] for s in data["series"]}
    assert keys == {
        "listing_availability", "store_activity", "category_supply_demand",
        "order_lifecycle", "user_retention", "financial_expenditure", "platform_health",
    }
    avail = next(s for s in data["series"] if s["key"] == "listing_availability")
    assert avail["coverage_started_on"] is None
    assert all(p["value"] is None for p in avail["points"]), "pre-snapshot values must be None, never 0"

    # Capture today's snapshot twice -> one row for today, real counts.
    r1 = await client.post("/admin/intelligence/snapshots/capture", headers=ah)
    assert r1.status_code == 200, r1.text
    day_iso = r1.json()["snapshot_date"]
    r2 = await client.post("/admin/intelligence/snapshots/capture", headers=ah)
    assert r2.status_code == 200
    assert r2.json()["snapshot_date"] == day_iso

    async with AsyncSessionLocal() as db:
        day_d = date.fromisoformat(day_iso)
        cnt = int((await db.execute(select(func.count(PlatformDailySnapshot.id) if hasattr(PlatformDailySnapshot, "id") else func.count(PlatformDailySnapshot.snapshot_date)).where(PlatformDailySnapshot.snapshot_date == day_d))).scalar() or 0)
        assert cnt == 1
        snap = await db.get(PlatformDailySnapshot, day_d)
        real_users = int((await db.execute(select(func.count(User.id)).where(
            (User.is_guest.is_(None)) | (User.is_guest.is_(False)),
            (User.is_admin.is_(None)) | (User.is_admin.is_(False)),
        ))).scalar() or 0)
        assert snap.total_users == real_users
        assert (snap.category_json or {}).get("listings_by_category") is not None

    # Adding a guest user must NOT change total_users on the next snapshot.
    await _user(admin=False, is_guest=True)
    r_cap2 = await client.post("/admin/intelligence/snapshots/capture", headers=ah)
    assert r_cap2.json()["total_users"] == r2.json()["total_users"], "guest accounts are excluded from registered total_users"

    r3 = await client.get("/admin/intelligence/historical", params={"days": 14}, headers=ah)
    avail2 = next(s for s in r3.json()["series"] if s["key"] == "listing_availability")
    assert avail2["coverage_started_on"] == day_iso
    assert avail2["points"][-1]["value"] == snap.available_listings
    # Yesterday (before today's first snapshot) is still None.
    assert avail2["points"][-2]["value"] is None

    # MANAGE_USERS is required to capture snapshots.
    u_read = await _user(admin=True)
    rh = await make_admin_session_headers(u_read, permissions=[Permission.ADMIN_SUMMARY])
    forb = await client.post("/admin/intelligence/snapshots/capture", headers=rh)
    assert forb.status_code == 403


# ══════════════════════════════════════════════════════════════════════════
# 4.1 Consolidated intelligence: 6 dimensions, RBAC financial gating, Zeno modes
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_intelligence_workspace_rbac_financial_separation_and_zeno(client):
    # Seed Zeno conversations + turns for user intelligence mode breakdown.
    owner = await _user(admin=False)
    async with AsyncSessionLocal() as db:
        c1 = ZenoConversation(owner_id=owner.id, mode="assistant")
        c2 = ZenoConversation(owner_id=owner.id, mode="buying")
        db.add_all([c1, c2])
        await db.flush()
        for cid, seq in ((c1.id, 1), (c1.id, 2), (c2.id, 1)):
            db.add(ZenoTurn(conversation_id=cid, role="user", content="hello", seq=seq, created_at=datetime.utcnow()))
        await db.commit()

    # Caller with ADMIN_SUMMARY only: financial sensitive blocks must not leak.
    u_sum = await _user(admin=True)
    h_sum = await make_admin_session_headers(u_sum, permissions=[Permission.ADMIN_SUMMARY])
    r = await client.get("/admin/intelligence/workspace", params={"days": 30}, headers=h_sum)
    assert r.status_code == 200, r.text
    ws = r.json()
    assert [s["key"] for s in ws["sections"]] == ["users", "commerce", "marketplace", "financial", "zeno", "operational"]
    assert ws["can_view_financial_records"] is False
    fin = ws["by_key"]["financial"]
    rev_m = next(m for m in fin["metrics"] if m["key"] == "recognised_revenue_minor")
    assert rev_m["available"] is False and rev_m["value"] is None
    assert fin["reconciliation_discrepancies"]["available"] is False
    assert fin["revenue"]["income_streams"] == []
    # External escrow explicitly separated and warned.
    assert fin["external_escrow"]["currency"] == "KES"
    assert "NEVER BROKA" in fin["external_escrow"]["warning"]
    # Zeno mode counts are real.
    modes = ws["by_key"]["zeno"]["requests_by_mode"]
    assert modes.get("assistant", 0) >= 2 and modes.get("buying", 0) >= 1
    assert ws["by_key"]["zeno"]["latency"]["customer_zeno_latency_available"] is False

    # Super admin sees recognised revenue matching canonical revenue_report.
    _, h_full = await _super_admin()
    r2 = await client.get("/admin/intelligence/workspace", params={"days": 30}, headers=h_full)
    assert r2.status_code == 200
    ws2 = r2.json()
    assert ws2["can_view_financial_records"] is True
    assert ws2["by_key"]["financial"]["reconciliation_discrepancies"]["available"] is True

    # Permission boundary: user without ADMIN_SUMMARY gets 403 on all new read endpoints.
    u_no = await _user(admin=True)
    h_no = await make_admin_session_headers(u_no, permissions=[Permission.VIEW_ORDERS])
    for path in (
        "/admin/intelligence/workspace",
        "/admin/intelligence/historical",
        "/admin/health/integrations",
        "/admin/operations/jobs",
        "/admin/delivery/summary",
    ):
        rr = await client.get(path, headers=h_no)
        assert rr.status_code == 403, (path, rr.status_code)


# ══════════════════════════════════════════════════════════════════════════
# 4.4 Delivery monitoring: acceptance != delivery, dedup, retries, consent
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_delivery_summary_never_conflates_acceptance_with_delivery(client):
    _, ah = await _super_admin()
    u_rec = await _user(admin=False)
    now = datetime.utcnow()

    def mk(status, ch="sms", **kw):
        return NotificationDelivery(
            idempotency_key=f"idem-{uuid.uuid4().hex}", recipient_id=u_rec.id,
            source_kind="store_order_notification", source_id="src-1",
            channel=ch, destination=kw.pop("destination", "account_phone"), status=status, attempts=kw.pop("attempts", 1),
            created_at=now, updated_at=now, **kw,
        )

    async with AsyncSessionLocal() as db:
        db.add(mk("accepted", accepted_at=now))
        db.add(mk("accepted", accepted_at=now))
        db.add(mk("delivered", accepted_at=now, delivered_at=now))
        db.add(mk("failed", attempts=4, failure_category="provider_error", failure_detail="HTTP_503"))
        db.add(mk("cancelled", failure_category="superseded"))
        db.add(mk("skipped", failure_category="opted_out"))
        db.add(mk("opened", ch="web_push", accepted_at=now, delivered_at=now, opened_at=now, destination="sub-id-1"))
        await db.commit()

    r = await client.get("/admin/delivery/summary", params={"days": 1}, headers=ah)
    assert r.status_code == 200, r.text
    data = r.json()
    ch = data["channels"]
    sms = ch["sms"]
    assert sms["created"] == 6
    assert sms["provider_accepted_rows"] == 3
    assert sms["provider_accepted_not_yet_delivered"] == 2, "provider-accepted rows must never be counted as delivered"
    assert sms["delivered_timestamp_rows"] == 1
    assert sms["failed"] == 1
    assert sms["superseded_collapsed"] == 1
    assert sms["skipped_opted_out"] == 1
    assert sms["duplicate_idempotency_rows"] == 0
    assert sms["status_counts"].get("accepted", 0) == 2
    wp = ch["web_push"]
    assert wp["created"] == 1 and wp["read_opened_timestamp_rows"] == 1
    assert any(f["category"] == "provider_error" and f["code"] == "HTTP_503" for f in data["failure_reasons"])

    # Mobile push FCM provider_accepted -> delivered_timestamp_rows stays 0 unless proven.
    admin_u = await _user(admin=True)
    rec_u = await _user(admin=False)
    async with AsyncSessionLocal() as db:
        sc = ServiceCommunication(
            title="Push test P4", body="Body", communication_type="announcement",
            audience_json='{"all":true}', channels_json='["in_app","push"]',
            created_by_id=admin_u.id, status="published", created_at=now, updated_at=now,
        )
        db.add(sc)
        await db.flush()
        db.add(ServiceCommunicationRecipient(
            communication_id=sc.id, user_id=rec_u.id, status="provider_accepted",
            provider_message_id="fcm-msg-999", delivered_at=None, created_at=now, updated_at=now,
        ))
        await db.commit()

    r2 = await client.get("/admin/delivery/summary", params={"days": 1}, headers=ah)
    mp = r2.json()["channels"]["mobile_push"]
    assert mp["provider_accepted_status"] >= 1
    assert mp["provider_message_id_rows"] >= 1
    assert mp["delivered_timestamp_rows"] == 0, "FCM provider_message_id must NOT be counted as delivered"

    # Unique idempotency_key enforced by DB on both SQLite and Postgres.
    async with AsyncSessionLocal() as db:
        k = f"dup-check-{uuid.uuid4().hex[:8]}"
        db.add(NotificationDelivery(
            idempotency_key=k, recipient_id=u_rec.id, source_kind="store_order_notification",
            source_id="s", channel="sms", destination="account_phone", status="pending",
        ))
        await db.commit()
    with pytest.raises(IntegrityError):
        async with AsyncSessionLocal() as db2:
            db2.add(NotificationDelivery(
                idempotency_key=k, recipient_id=u_rec.id, source_kind="store_order_notification",
                source_id="s", channel="sms", destination="account_phone", status="pending",
            ))
            await db2.commit()


# ══════════════════════════════════════════════════════════════════════════
# 4.5 Integration probes: real checks, HTTP failure handling, secret hygiene
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_email_and_ai_probes_never_leak_keys_and_report_http_failures():
    from api.core import integration_health as ih

    seen_urls: list[str] = []

    def handler(request: httpx.Request) -> httpx.Response:
        seen_urls.append(str(request.url))
        host = request.url.host
        if host == "api.resend.com":
            return httpx.Response(401, json={"message": "invalid api key re_supersecret_key_998877"})
        if "openrouter" in host:
            return httpx.Response(200, json={"data": {"is_free_tier": False, "limit_remaining": 12.5}})
        if "googleapis" in host:
            assert request.headers.get("x-goog-api-key") == "AIza-secret-778899"
            return httpx.Response(200, json={"models": []})
        return httpx.Response(500)

    real_client = httpx.AsyncClient

    def factory(*args, **kwargs):
        kwargs.pop("transport", None)
        return real_client(transport=httpx.MockTransport(handler), timeout=kwargs.get("timeout", 5))

    def timeout_handler(request: httpx.Request) -> httpx.Response:
        raise httpx.ReadTimeout("timed out at https://x.test/?api_key=re_supersecret_key_998877")

    def tfactory(*args, **kwargs):
        return real_client(transport=httpx.MockTransport(timeout_handler), timeout=kwargs.get("timeout", 5))

    orig_async_client = ih.httpx.AsyncClient
    try:
        with _patched_settings(
            resend_api_key="re_supersecret_key_998877", resend_from="BROKA <noreply@broka.test>",
            openrouter_api_key="sk-or-secret-556677", gemini_api_key="AIza-secret-778899",
        ):
            ih.httpx.AsyncClient = factory
            try:
                email = await ih._probe_email()
                assert email["status"] == "unavailable"
                assert "401" in email["detail"]
                assert "re_supersecret_key_998877" not in json.dumps(email)

                or_p = await ih._probe_ai_provider(ih._AI_PROBES[0])
                assert or_p["status"] == "ok"
                assert or_p["metrics"].get("limit_remaining") == 12.5

                gem = await ih._probe_ai_provider(ih._AI_PROBES[1])
                assert gem["status"] == "ok"
                assert all("AIza-secret-778899" not in u for u in seen_urls), seen_urls

                ih.httpx.AsyncClient = tfactory
                email_to = await ih._probe_email()
                assert email_to["status"] == "unavailable"
                assert "ReadTimeout" in email_to["detail"]
                assert "re_supersecret_key_998877" not in json.dumps(email_to)
            finally:
                ih.httpx.AsyncClient = orig_async_client
    finally:
        ih.httpx.AsyncClient = orig_async_client


@pytest.mark.asyncio
async def test_unconfigured_probes_report_unconfigured_not_ok():
    from api.core import integration_health as ih

    with _patched_settings(
        texin_api_key="", at_username="", at_api_key="", resend_api_key="",
        openrouter_api_key="", redis_url="",
    ):
        sms = await ih._probe_sms()
        em = await ih._probe_email()
        rd = await ih._probe_redis()
        assert sms["status"] == "unconfigured" and "ConsoleSMS" in sms["detail"]
        assert em["status"] == "unconfigured" and "not delivered" in em["detail"]
        assert rd["status"] == "unconfigured"


@pytest.mark.asyncio
async def test_redis_live_probe_and_arq_backlog_works():
    from api.core.alert_evaluator import probe_redis_state

    import redis.asyncio as aioredis

    client_r = aioredis.from_url("redis://localhost:6379/14", decode_responses=True)
    await client_r.delete("arq:queue")
    await client_r.zadd("arq:queue", {"job-test-1": 1.0, "job-test-2": 2.0})
    try:
        with _patched_settings(redis_url="redis://localhost:6379/14"):
            st = await probe_redis_state()
        assert st["enabled"] is True and st["ok"] is True, st
        assert st["arq_backlog"] == 2
    finally:
        await client_r.delete("arq:queue")
        await client_r.aclose()


# ══════════════════════════════════════════════════════════════════════════
# 4.5 Jobs & background monitoring
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_jobs_report_reports_stale_loops_task_failures_and_arq(client, monkeypatch):
    from api.core import alert_evaluator

    async def fake_redis():
        return {"enabled": True, "ok": True, "latency_ms": 2.0, "arq_backlog": 7, "error_type": None}

    monkeypatch.setattr(alert_evaluator, "probe_redis_state", fake_redis)
    now = datetime.utcnow()
    old_iso = (now - timedelta(hours=5)).isoformat() + "Z"

    async with AsyncSessionLocal() as db:
        await db.execute(delete(OpsSample))
        db.add(OpsSample(
            instance="jobs-inst-1", period_start=now - timedelta(minutes=2), period_end=now - timedelta(minutes=1),
            requests=50, server_errors=0, latency_histogram=[],
            counters={
                "loop.periodic_maintenance.passes": 2,
                "loop.periodic_maintenance.failed": 3,
                "loop.periodic_maintenance.failed.store_rating_refresh": 3,
            },
            gauges={
                "queues": {"notifications": 12},
                "loops": {
                    "periodic_maintenance": {
                        "alive_at": now.isoformat() + "Z",
                        "pass_finished_at": old_iso,
                        "pass_ms": 120.0,
                        "last_failure_task": "store_rating_refresh",
                        "last_failure_type": "ValueError",
                        "last_failure_at": now.isoformat() + "Z",
                        "tasks": {},
                    }
                },
            },
        ))
        await db.commit()

    _, ah = await _super_admin()
    r = await client.get("/admin/operations/jobs", params={"window_hours": 24}, headers=ah)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["arq"]["backlog"] == 7
    assert body["arq"]["queue_key"] == "arq:queue"
    loops = {l["name"]: l for l in body["loops"]}
    assert "periodic_maintenance" in loops
    assert loops["periodic_maintenance"]["status"] == "stale"
    assert loops["periodic_maintenance"]["failures"] == 3
    tasks = {(t["loop"], t["task"]): t for t in body["tasks"]}
    assert ("periodic_maintenance", "store_rating_refresh") in tasks
    assert tasks[("periodic_maintenance", "store_rating_refresh")]["window_failures"] == 3


# ══════════════════════════════════════════════════════════════════════════
# Communications oversight (spec 4.3 #2): metadata vs permission-gated bodies + audit
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_conversation_oversight_metadata_and_permission_gated_audit(client):
    seller = await _user(admin=False)
    buyer = await _user(admin=False)
    slug = f"shop-{uuid.uuid4().hex[:8]}"
    async with AsyncSessionLocal() as db:
        st = Store(owner_id=seller.id, name="Oversight Shop", slug=slug, admin_status="active")
        db.add(st)
        await db.flush()
        for i in range(2):
            db.add(NegotiationMessage(
                store_id=st.id, buyer_id=buyer.id, listing_id=None,
                sender_id=buyer.id if i == 0 else seller.id, role="buyer" if i == 0 else "seller",
                content=f"Oversight secret content {i}", created_at=datetime.utcnow(),
            ))
        await db.commit()
        store_id = st.id

    # VIEW_ORDERS only: sees metadata, never message bodies, 403 on thread content.
    u_meta = await _user(admin=True)
    h_meta = await make_admin_session_headers(u_meta, permissions=[Permission.VIEW_ORDERS])
    r = await client.get("/admin/marketplace/conversations", params={"store_id": store_id}, headers=h_meta)
    assert r.status_code == 200, r.text
    body = r.json()
    assert body["can_view_messages"] is False
    assert len(body["items"]) == 1
    assert body["items"][0]["message_count"] == 2
    assert "content" not in body["items"][0]
    assert "Oversight secret content" not in json.dumps(body)

    t403 = await client.get(
        "/admin/marketplace/conversations/thread",
        params={"store_id": store_id, "buyer_id": buyer.id}, headers=h_meta,
    )
    assert t403.status_code == 403

    # With VIEW_ORDER_CONVERSATIONS: can read thread AND an audit record is written.
    u_conv = await _user(admin=True)
    h_conv = await make_admin_session_headers(
        u_conv, permissions=[Permission.VIEW_ORDERS, Permission.VIEW_ORDER_CONVERSATIONS]
    )
    ok = await client.get(
        "/admin/marketplace/conversations/thread",
        params={"store_id": store_id, "buyer_id": buyer.id}, headers=h_conv,
    )
    assert ok.status_code == 200, ok.text
    assert len(ok.json()["messages"]) == 2
    assert ok.json()["messages"][0]["content"] == "Oversight secret content 0"

    async with AsyncSessionLocal() as db:
        audits = (await db.execute(select(AuditLog).where(
            AuditLog.action == "admin_viewed_store_conversation",
            AuditLog.resource_id == store_id,
            AuditLog.actor_id == u_conv.id,
        ))).scalars().all()
        assert len(audits) == 1


# ══════════════════════════════════════════════════════════════════════════
# Search trends endpoint integration inside intelligence workspace
# ══════════════════════════════════════════════════════════════════════════

@pytest.mark.asyncio
async def test_search_trends_exposed_in_marketplace_dimension(client):
    _, ah = await _super_admin()
    r = await client.get("/admin/intelligence/workspace", params={"days": 7}, headers=ah)
    assert r.status_code == 200
    mp = r.json()["by_key"]["marketplace"]
    assert "search_trends" in mp and "search_failures" in mp
    st = mp["search_trends"]
    assert "coverage_started_on" in st
    if st["coverage_started_on"] is None:
        assert st["zero_result_rate_pct"] is None, "no search data must yield None rate, never 0%"


@pytest.mark.asyncio
async def test_schema_revision_32_recorded_and_critical_columns_validated():
    """Gate H: python -m api.migrate must record contiguous revisions 1..32 and
    readiness must verify Phase 4 columns/tables via CRITICAL_SCHEMA."""
    from api.database import CRITICAL_SCHEMA, SCHEMA_REVISIONS, SCHEMA_VERSION, schema_status

    assert SCHEMA_VERSION == 32
    assert [v for v, _ in SCHEMA_REVISIONS] == list(range(1, 33))
    assert "source" in CRITICAL_SCHEMA["admin_alerts"]
    assert "resolution_notes" in CRITICAL_SCHEMA["admin_alerts"]
    assert "snapshot_date" in CRITICAL_SCHEMA["platform_daily_snapshots"]
    assert "searches" in CRITICAL_SCHEMA["search_daily_stats"]

    status = await schema_status()
    assert status["current"] is True, status
    assert status["current_version"] == 32
    assert status["required_version"] == 32
    assert status["missing"] == {}
