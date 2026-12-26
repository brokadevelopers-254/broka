"""Release Gate E — Analytics reconciliation against backend database records.

Every dashboard figure checked here is compared with direct SQL counts/sums or
independent row-level arithmetic over seeded records (never approved merely
because an endpoint returns 200 or a chart has points).
"""
from __future__ import annotations

import uuid
from datetime import date, datetime, timedelta

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import case, delete, func, select

from api.core.config import settings
from api.core.permissions import Permission
from api.database import (
    AccountType, AsyncSessionLocal, Deal, DealStatus, Listing, ListingStatus,
    User, ZenoConversation, ZenoTurn, init_db, reset_engine,
)
from api.models.analytics_snapshot import PlatformDailySnapshot, SearchDailyStat
from api.models.external_escrow import EConfirmEscrowStatus, ExternalEscrow
from api.models.notification import NotificationDelivery
from api.models.ops_sample import OpsSample
from api.models.platform_cost import PlatformCost
from api.models.service_cost import (
    CostBasis, CostConfidence, CostSource, ServiceCatalog, ServiceCostEntry,
    ServiceUsageEvent,
)
from api.models.store import Store
from api.models.store_order import StoreOrder, StoreOrderEvent
from api.models.user_activity import UserActivityDay
from main import app
from tests.admin_support import make_admin_session_headers


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / f"test_gate_e_{uuid.uuid4().hex}.db"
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


def _mk_user(tag: str, *, when: datetime, is_admin=False, is_guest=False, buyer_seller=False) -> User:
    return User(
        name=f"GateE {tag}", phone=f"+25471{int.from_bytes(uuid.uuid4().bytes[:4], 'big') % 100000000:08d}",
        email=f"gatee-{tag}-{uuid.uuid4().hex[:6]}@example.com", password_hash="x",
        is_admin=is_admin, is_guest=is_guest, trust_score=100, phone_verified=True, email_verified=True,
        account_type=AccountType.buyer_seller if buyer_seller else AccountType.buyer,
        created_at=when,
    )


def _pct(part, whole):
    if part is None or not whole:
        return None
    return round(part / whole * 100, 2)


@pytest_asyncio.fixture(scope="module")
async def seed(client):
    now = datetime.utcnow()
    today = now.date()
    state = {"now": now, "today": today}

    # ── Users across current window, previous window, older than both, guests/staff ──
    cur_users = [_mk_user(f"cur{i}", when=now - timedelta(days=4, hours=i)) for i in range(6)]
    cur_users[0].account_type = AccountType.buyer_seller
    cur_users[3].account_type = AccountType.buyer_seller
    prev_users = [_mk_user(f"prev{i}", when=now - timedelta(days=22, hours=i)) for i in range(3)]
    prev_users[0].account_type = AccountType.buyer_seller
    old_user = _mk_user("old", when=now - timedelta(days=90))
    guest_users = [
        _mk_user("guest0", when=now - timedelta(days=3), is_guest=True),
        _mk_user("guest1", when=now - timedelta(days=20), is_guest=True),
    ]
    staff_users = [_mk_user("staff0", when=now - timedelta(days=2), is_admin=True)]
    all_users = cur_users + prev_users + [old_user] + guest_users + staff_users

    async with AsyncSessionLocal() as db:
        db.add_all(all_users)
        await db.flush()

        # ── Activity days (built after flush so user ids exist) ──
        # ── Activity days: earliest coverage 40 days ago so DAU/WAU/MAU windows fully mature ──
        act_rows = []
        for uid, d in (
            (cur_users[0].id, today),
            (cur_users[1].id, today),
            (cur_users[2].id, today),
            (cur_users[1].id, today - timedelta(days=1)),
            (cur_users[2].id, today - timedelta(days=3)),
            (prev_users[0].id, today - timedelta(days=8)),
            (prev_users[1].id, today - timedelta(days=12)),
            (prev_users[0].id, today - timedelta(days=35)),  # previous 30d MAU window
            (prev_users[1].id, today - timedelta(days=25)),  # current 30d MAU window
            (cur_users[0].id, today - timedelta(days=40)),   # sets coverage 40d ago
            (guest_users[0].id, today),
        ):
            ts = datetime(d.year, d.month, d.day, 9, 0, 0)
            act_rows.append(UserActivityDay(
                user_id=uid, activity_date=d, first_active_at=ts, last_active_at=ts, foreground_seconds=120,
            ))
        db.add_all(act_rows)
        db.add_all(act_rows)

        # ── Store + listing via direct models with non-null fields populated ──
        owner = cur_users[0]
        store = Store(
            owner_id=owner.id, name="GateE Analytics Store", slug=f"gatee-store-{uuid.uuid4().hex[:8]}",
            admin_status="active", is_active=True, created_at=now - timedelta(days=4),
        )
        db.add(store)
        await db.flush()
        listing = Listing(
            seller_id=owner.id, store_id=store.id, name="GateE Phone", category="electronics",
            price=12000, lat=-1.286, lng=36.817, status=ListingStatus.active,
            quantity=20, created_at=now - timedelta(days=10),
        )
        db.add(listing)
        await db.flush()

        # ── Orders with precise created_at / completed_at / response timestamps ──
        # 6 current-window orders (1 unaccepted recent <24h, 1 accepted & completed, 1 accepted only,
        # 1 unresponded >24h, 1 completed by completion date but created 50d ago, 1 created 1h before window start).
        orders_spec = [
            # (created_offset, completed_offset, responded_offset, to_status_for_accept_event)
            (-0.2, None, None, None),                                   # o0: fresh (<24h), unresponded
            (-3.0, -1.0, -2.8, "awaiting_buyer_confirmation"),          # o1: accepted + completed in cur window
            (-4.0, None, -3.8, "awaiting_buyer_confirmation"),          # o2: seller accepted only
            (-2.0, None, None, None),                                   # o3: matured >24h, no response
            (-5.0, None, -4.9, None),                                   # o4: responded/proposed, not accepted, not completed
        ]
        o_ids = []
        for idx, (co, compo, ro, to_st) in enumerate(orders_spec):
            oid = f"gatee-o{idx}-{uuid.uuid4().hex[:8]}"
            o_ids.append(oid)
            created = now + timedelta(days=co)
            o = StoreOrder(
                id=oid, reference=f"GATEE{idx}{uuid.uuid4().hex[:4].upper()}",
                store_id=store.id, seller_id=owner.id, buyer_id=cur_users[1].id, status="completed" if compo is not None else "submitted",
                requested_fulfilment="delivery", fulfilment="delivery", idempotency_key=uuid.uuid4().hex, request_fingerprint=uuid.uuid4().hex,
                requested_subtotal_minor=100000, total_minor=100000 if compo is not None else None,
                currency="KES", revision=1, created_at=created, updated_at=now,
                completed_at=(now + timedelta(days=compo)) if compo is not None else None,
                seller_responded_at=(now + timedelta(days=ro)) if ro is not None else None,
            )
            db.add(o)
            if to_st:
                db.add(StoreOrderEvent(
                    order_id=oid, actor_id=owner.id, actor_role="seller",
                    from_status="submitted", to_status=to_st, kind="status",
                    created_at=now + timedelta(days=ro) if ro else created,
                ))

        # Older order created 50 days ago, completed yesterday (tests completed_now vs cohort conversion).
        old_completed_id = f"gatee-oldcomp-{uuid.uuid4().hex[:8]}"
        db.add(StoreOrder(
            id=old_completed_id, reference=f"GATEEOLD{uuid.uuid4().hex[:4].upper()}",
            store_id=store.id, seller_id=owner.id, buyer_id=cur_users[2].id, status="completed",
            requested_fulfilment="delivery", fulfilment="delivery", idempotency_key=uuid.uuid4().hex, request_fingerprint=uuid.uuid4().hex,
            requested_subtotal_minor=50000, total_minor=50000, currency="KES", revision=1,
            created_at=now - timedelta(days=50), updated_at=now,
            completed_at=now - timedelta(days=1), seller_responded_at=now - timedelta(days=50),
        ))

        # Previous-window orders: 4 created in [prev_start, start) for days=14 (prev_start ~ now-28d, start ~ now-14d).
        for k in range(4):
            oid = f"gatee-prev{k}-{uuid.uuid4().hex[:8]}"
            created = now - timedelta(days=20 + k)
            db.add(StoreOrder(
                id=oid, reference=f"GATEEP{k}{uuid.uuid4().hex[:4].upper()}",
                store_id=store.id, seller_id=owner.id, buyer_id=cur_users[3].id, status="completed" if k < 2 else "cancelled",
                requested_fulfilment="delivery", fulfilment="delivery", idempotency_key=uuid.uuid4().hex, request_fingerprint=uuid.uuid4().hex,
                requested_subtotal_minor=80000, total_minor=80000 if k < 2 else None,
                currency="KES", revision=1, created_at=created, updated_at=now,
                completed_at=(created + timedelta(hours=12)) if k < 2 else None,
                seller_responded_at=(created + timedelta(hours=2)) if k < 3 else None,
            ))
            if k < 2:
                db.add(StoreOrderEvent(
                    order_id=oid, actor_id=owner.id, actor_role="seller",
                    from_status="submitted", to_status="awaiting_buyer_confirmation", kind="status",
                    created_at=created + timedelta(hours=2),
                ))

        # Outside both windows: 90d ago order.
        db.add(StoreOrder(
            id=f"gatee-ancient-{uuid.uuid4().hex[:8]}", reference=f"GATEEA{uuid.uuid4().hex[:4].upper()}",
            store_id=store.id, seller_id=owner.id, buyer_id=cur_users[4].id, status="completed",
            requested_fulfilment="delivery", fulfilment="delivery", idempotency_key=uuid.uuid4().hex, request_fingerprint=uuid.uuid4().hex,
            requested_subtotal_minor=70000, total_minor=70000, currency="KES", revision=1,
            created_at=now - timedelta(days=90), completed_at=now - timedelta(days=89), updated_at=now,
        ))

        # ── Service usage events & invoice cost entries (all KES so single-currency sums are exact) ──
        sms_svc = (await db.execute(select(ServiceCatalog).where(ServiceCatalog.service_key.like("sms.%")).limit(1))).scalar_one()
        ai_svc = (await db.execute(select(ServiceCatalog).where(ServiceCatalog.service_key.like("ai.%")).limit(1))).scalar_one()
        state["sms_svc_id"] = sms_svc.id
        state["ai_svc_id"] = ai_svc.id

        def _usage(sid, when, est, basis, op_type="send"):
            return ServiceUsageEvent(
                service_id=sid, operation_type=op_type, status="success", quantity=1,
                unit_price_minor=est if est is not None else None,
                estimated_cost_minor=est, currency="KES" if est is not None else None,
                cost_basis=basis,
                cost_confidence=CostConfidence.ESTIMATED if est is not None else CostConfidence.UNKNOWN,
                reporting_period_start=when.replace(day=1, hour=0, minute=0, second=0, microsecond=0),
                occurred_at=when, created_at=when,
            )

        usage_rows = [
            _usage(sms_svc.id, now - timedelta(days=2), 100, CostBasis.CONFIGURED_RATE),
            _usage(sms_svc.id, now - timedelta(days=3), 200, CostBasis.CONFIGURED_RATE),
            _usage(sms_svc.id, now - timedelta(days=4), 400, CostBasis.CONFIGURED_RATE),
            _usage(ai_svc.id, now - timedelta(days=2), 1500, CostBasis.CONFIGURED_RATE, "chat"),
            _usage(ai_svc.id, now - timedelta(days=3), 2500, CostBasis.CONFIGURED_RATE, "chat"),
            _usage(ai_svc.id, now - timedelta(days=1), None, CostBasis.UNPRICED, "chat"),
            _usage(ai_svc.id, now - timedelta(days=2, hours=5), None, CostBasis.UNPRICED, "chat"),
            # Outside 14d window: huge cost must not appear in 14d totals.
            _usage(sms_svc.id, now - timedelta(days=45), 999999, CostBasis.CONFIGURED_RATE),
        ]
        db.add_all(usage_rows)
        db.add(ServiceCostEntry(
            service_id=ai_svc.id,
            period_start=now - timedelta(days=5), period_end=now - timedelta(days=4),
            actual_cost_minor=12345, currency="KES", cost_source=CostSource.INVOICE,
            confidence=CostConfidence.EXACT, invoice_reference="INV-GATEE-001",
            entered_by="gate-e-test", created_at=now - timedelta(days=4),
        ))

        # Legacy PlatformCost rows: invoice (estimated=False) vs estimated=True kept separate.
        db.add_all([
            PlatformCost(kind="sms", amount_minor=88000, currency="KES", provider="texin",
                         estimated=False, created_at=now - timedelta(days=3)),
            PlatformCost(kind="ai", amount_minor=64000, currency="KES", provider="openrouter",
                         estimated=True, created_at=now - timedelta(days=2)),
            PlatformCost(kind="sms", amount_minor=555000, currency="KES", provider="texin",
                         estimated=False, created_at=now - timedelta(days=60)),  # outside 14d window
        ])

        # ── External escrow: external goods money via real Deal rows ──
        for n, amt in enumerate((25000.50, 10000.25)):
            lrow = Listing(seller_id=owner.id, name=f"GateE Escrow Item {n}", category="Electronics",
                           price=int(amt), lat=0.0, lng=0.0, status=ListingStatus.active)
            db.add(lrow)
            await db.flush()
            deal = Deal(
                listing_id=lrow.id, buyer_id=cur_users[5].id, seller_id=owner.id,
                agreed_price=int(amt), commission=100, status=DealStatus.paid,
            )
            db.add(deal)
            await db.flush()
            db.add(ExternalEscrow(
                deal_id=deal.id, provider_transaction_id=f"econfirm-tx-gatee-{n}-{uuid.uuid4().hex[:6]}",
                status=EConfirmEscrowStatus.FUNDED, amount=amt,
                buyer_email="buyer@gatee.test", seller_email="seller@gatee.test",
                receiver_phone="+254700000000", created_at=now - timedelta(days=2), funded_at=now - timedelta(days=1),
            ))

        # ── Multi-worker ops_samples: 3 distinct instances inside window, plus prev/out-of-window decoys ──
        def _sample(inst, start_dt, req, serr, cerr, counters):
            return OpsSample(
                instance=inst, period_start=start_dt, period_end=start_dt + timedelta(minutes=1),
                requests=req, server_errors=serr, client_errors=cerr,
                latency_histogram=[0] * 20, counters=counters, gauges={}, endpoints=[],
                created_at=start_dt + timedelta(minutes=1),
            )

        t0 = (now - timedelta(hours=3)).replace(second=0, microsecond=0)
        db.add_all([
            _sample("worker-node-a:101", t0, 1000, 10, 50,
                    {"loop.email.failed": 2, "push.failed": 5, "db.connection_timeouts": 3}),
            _sample("worker-node-b:102", t0 + timedelta(minutes=1), 2000, 30, 40,
                    {"loop.email.failed": 4, "push.failed": 7, "db.saturations": 2}),
            _sample("worker-node-c:103", t0 + timedelta(minutes=2), 3000, 60, 90,
                    {"loop.worker.failed": 11, "db.unavailable.connection": 1}),
            _sample("worker-node-a:101", t0 + timedelta(minutes=3), 500, 5, 5,
                    {"loop.email.failed": 1, "push.failed": 1}),
            # Previous 14d window sample (decoy: 999,999 requests) -> must only hit previous figures.
            _sample("worker-node-a:101", now - timedelta(days=20), 999999, 500000, 0, {"loop.x.failed": 999}),
            # Older than prev window -> must never appear anywhere in 14d window or previous comparison.
            _sample("worker-node-z:999", now - timedelta(days=60), 888888, 400000, 0, {"loop.x.failed": 888}),
        ])

        # Notification delivery rows: 3 failed in window, 2 skipped (must NOT count as failures), 2 failed in prev.
        buyer_id = cur_users[1].id
        for n in range(3):
            db.add(NotificationDelivery(
                id=f"nd-fail-{n}-{uuid.uuid4().hex[:6]}", idempotency_key=f"gatee-fail-{n}-{uuid.uuid4().hex}",
                recipient_id=buyer_id, source_kind="store_order_notification", source_id=f"src-fail-{n}",
                channel="sms", destination="account_phone", status="failed", attempts=3, failure_category="provider_rejected",
                created_at=now - timedelta(days=2), updated_at=now - timedelta(days=2),
            ))
        for n in range(2):
            db.add(NotificationDelivery(
                id=f"nd-skip-{n}-{uuid.uuid4().hex[:6]}", idempotency_key=f"gatee-skip-{n}-{uuid.uuid4().hex}",
                recipient_id=buyer_id, source_kind="store_order_notification", source_id=f"src-skip-{n}",
                channel="sms", destination="account_phone", status="skipped", attempts=0, failure_category="opted_out",
                created_at=now - timedelta(days=2), updated_at=now - timedelta(days=2),
            ))
        for n in range(2):
            db.add(NotificationDelivery(
                id=f"nd-prev-{n}-{uuid.uuid4().hex[:6]}", idempotency_key=f"gatee-prev-{n}-{uuid.uuid4().hex}",
                recipient_id=buyer_id, source_kind="store_order_notification", source_id=f"src-prev-{n}",
                channel="sms", destination="account_phone", status="failed", attempts=3, failure_category="provider_rejected",
                created_at=now - timedelta(days=20), updated_at=now - timedelta(days=20),
            ))

        # ── Historical daily snapshots with an internal gap (today-3, today-2, today present; today-1 missing) ──
        snap_dates_vals = [
            (today - timedelta(days=3), 111),
            (today - timedelta(days=2), 222),
            (today, 444),
        ]
        for d, avail_n in snap_dates_vals:
            db.add(PlatformDailySnapshot(
                snapshot_date=d, total_users=1000 + avail_n, active_stores=10, active_listings=avail_n + 20,
                available_listings=avail_n, category_json={"listings_by_category": {"electronics": avail_n}},
                source="manual", created_at=datetime(d.year, d.month, d.day, 8, 0, 0),
                updated_at=datetime(d.year, d.month, d.day, 8, 0, 0),
            ))

        # ── Search daily aggregates (in-window and prev-window days) ──
        today_q_day = today - timedelta(days=1)
        prev_q_day = today - timedelta(days=20)  # inside [prev_start, start) for days=14
        db.add_all([
            SearchDailyStat(id=uuid.uuid4().hex, day=today_q_day, kind="query", term="samsung",
                            searches=40, zero_result_searches=4, sum_results=800),
            SearchDailyStat(id=uuid.uuid4().hex, day=today_q_day, kind="query", term="iphne",
                            searches=10, zero_result_searches=10, sum_results=0),
            SearchDailyStat(id=uuid.uuid4().hex, day=prev_q_day, kind="query", term="samsung",
                            searches=100, zero_result_searches=50, sum_results=500),
        ])

        # ── Zeno conversations & user turns: 2 distinct customers, 7 user turns in window ──
        zc1 = ZenoConversation(owner_id=cur_users[0].id, mode="assistant")
        zc2 = ZenoConversation(owner_id=cur_users[0].id, mode="buying")
        zc3 = ZenoConversation(owner_id=cur_users[1].id, mode="assistant")
        db.add_all([zc1, zc2, zc3])
        await db.flush()
        turns = [
            ZenoTurn(conversation_id=zc1.id, role="user", content="t1", seq=1, created_at=now - timedelta(days=1)),
            ZenoTurn(conversation_id=zc1.id, role="assistant", content="a1", seq=2, created_at=now - timedelta(days=1)),
            ZenoTurn(conversation_id=zc1.id, role="user", content="t2", seq=3, created_at=now - timedelta(days=2)),
            ZenoTurn(conversation_id=zc2.id, role="user", content="t3", seq=1, created_at=now - timedelta(days=2)),
            ZenoTurn(conversation_id=zc3.id, role="user", content="t4", seq=1, created_at=now - timedelta(days=3)),
            ZenoTurn(conversation_id=zc3.id, role="user", content="t5", seq=2, created_at=now - timedelta(days=4)),
            ZenoTurn(conversation_id=zc1.id, role="user", content="t6", seq=4, created_at=now - timedelta(days=5)),
            ZenoTurn(conversation_id=zc3.id, role="user", content="t7", seq=3, created_at=now - timedelta(days=6)),
            # Out-of-window turn
            ZenoTurn(conversation_id=zc1.id, role="user", content="old", seq=5, created_at=now - timedelta(days=60)),
        ]
        db.add_all(turns)
        await db.commit()

    # Super admin and non-financial admin headers.
    su = _mk_user("super", when=now - timedelta(days=1), is_admin=True)
    nu = _mk_user("nonfin", when=now - timedelta(days=1), is_admin=True)
    async with AsyncSessionLocal() as db:
        db.add_all([su, nu])
        await db.commit()
        await db.refresh(su)
        await db.refresh(nu)
    state["super_h"] = await make_admin_session_headers(su, roles=["super_admin"], mfa_verified=True)
    state["nonfin_h"] = await make_admin_session_headers(nu, permissions=[Permission.ADMIN_SUMMARY], mfa_verified=True)
    return state


def _metrics_by_key(section: dict) -> dict:
    return {m["key"]: m for m in section["metrics"]}



# ── E1. Time ranges & aggregations against direct SQL ───────────────────────

@pytest.mark.asyncio
async def test_e01_time_ranges_and_aggregations_match_sql(client, seed):
    for days in (7, 14, 30):
        r = await client.get("/admin/intelligence/workspace", params={"days": days}, headers=seed["super_h"])
        assert r.status_code == 200, r.text
        ws = r.json()
        end = datetime.fromisoformat(ws["to"].replace("Z", ""))
        start = datetime.fromisoformat(ws["from"].replace("Z", ""))
        prev_start = datetime.fromisoformat(ws["previous_from"].replace("Z", ""))
        prev_to = datetime.fromisoformat(ws["previous_to"].replace("Z", ""))
        assert abs((end - start).total_seconds() - days * 86400) < 5
        assert abs((prev_to - prev_start).total_seconds() - days * 86400) < 5
        assert prev_to == start, "previous window must abut current window [prev_start, start) vs [start, end)"

        async with AsyncSessionLocal() as db:
            orders_cur = int((await db.execute(select(func.count(StoreOrder.id)).where(
                StoreOrder.created_at >= start, StoreOrder.created_at < end))).scalar_one())
            orders_prev = int((await db.execute(select(func.count(StoreOrder.id)).where(
                StoreOrder.created_at >= prev_start, StoreOrder.created_at < start))).scalar_one())
            reg_now = int((await db.execute(select(func.count(User.id)).where(
                User.created_at >= start, User.created_at < end,
                (User.is_guest.is_(None)) | (User.is_guest.is_(False)),
                (User.is_admin.is_(None)) | (User.is_admin.is_(False)),
            ))).scalar_one())
            total_reg = int((await db.execute(select(func.count(User.id)).where(
                (User.is_guest.is_(None)) | (User.is_guest.is_(False)),
                (User.is_admin.is_(None)) | (User.is_admin.is_(False)),
            ))).scalar_one())

        cm = _metrics_by_key(ws["by_key"]["commerce"])
        um = _metrics_by_key(ws["by_key"]["users"])
        assert cm["order_requests"]["value"] == orders_cur, (days, cm["order_requests"]["value"], orders_cur)
        assert cm["order_requests"]["previous"] == orders_prev
        assert um["new_registrations"]["value"] == reg_now
        assert um["total_registered_users"]["value"] == total_reg
        # Guests and staff excluded from registered total, included in raw users table count.
        async with AsyncSessionLocal() as db:
            ns = int((await db.execute(select(func.count(Store.id)).where(
                Store.created_at >= start, Store.created_at < end, Store.deleted_at.is_(None)
            ))).scalar_one())
        assert cm["new_stores"]["value"] == ns and ns >= 1


# ── E2. Unique-user counting (DAU/WAU/MAU, activity trend, buyer->seller) ───

@pytest.mark.asyncio
async def test_e02_unique_user_counting_matches_distinct_sql(client, seed):
    r = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["super_h"])
    ws = r.json()
    end = datetime.fromisoformat(ws["to"].replace("Z", ""))
    last_day = (end - timedelta(microseconds=1)).date()
    start_day = datetime.fromisoformat(ws["from"].replace("Z", "")).date()
    end_day = end.date()

    async with AsyncSessionLocal() as db:
        act_cov = (await db.execute(select(func.min(UserActivityDay.activity_date)))).scalar()
        dau = int((await db.execute(select(func.count(func.distinct(UserActivityDay.user_id))).where(
            UserActivityDay.activity_date == last_day))).scalar_one())
        wau = int((await db.execute(select(func.count(func.distinct(UserActivityDay.user_id))).where(
            UserActivityDay.activity_date >= last_day - timedelta(days=6),
            UserActivityDay.activity_date <= last_day))).scalar_one())
        mau_start = max((end - timedelta(days=29)).date(), act_cov)
        mau = int((await db.execute(select(func.count(func.distinct(UserActivityDay.user_id))).where(
            UserActivityDay.activity_date >= mau_start,
            UserActivityDay.activity_date <= end.date()))).scalar_one())
        reg_now = int((await db.execute(select(func.count(User.id)).where(
            User.created_at >= datetime.fromisoformat(ws["from"].replace("Z", "")),
            User.created_at < end,
            (User.is_guest.is_(None)) | (User.is_guest.is_(False)),
            (User.is_admin.is_(None)) | (User.is_admin.is_(False)),
        ))).scalar_one())
        seller_now = int((await db.execute(select(func.count(User.id)).where(
            User.created_at >= datetime.fromisoformat(ws["from"].replace("Z", "")),
            User.created_at < end, User.account_type == AccountType.buyer_seller,
            (User.is_guest.is_(None)) | (User.is_guest.is_(False)),
            (User.is_admin.is_(None)) | (User.is_admin.is_(False)),
        ))).scalar_one())

    um = _metrics_by_key(ws["by_key"]["users"])
    assert um["dau"]["value"] == dau and dau == 4  # 3 non-guest users + 1 guest active today (distinct people, not sessions)
    assert um["wau"]["value"] == wau
    assert um["mau"]["value"] == mau
    assert mau < sum(int(p["value"] or 0) for p in ws["by_key"]["users"]["activity_trend"]) or mau <= wau * 4
    assert um["buyer_to_seller_conversion_pct"]["value"] == _pct(seller_now, reg_now)

    # Trend points for days with zero activity since coverage began are 0 (measured zero), pre-coverage are None.
    trend = {p["date"]: p["value"] for p in ws["by_key"]["users"]["activity_trend"]}
    assert trend[last_day.isoformat()] == dau
    assert trend[(last_day - timedelta(days=2)).isoformat()] == 0  # inside coverage, nobody active -> real 0
    assert all(p["value"] is None for p in ws["by_key"]["users"]["activity_trend"]
               if p["date"] < seed["today"].isoformat() and p["date"] < (seed["today"] - timedelta(days=40)).isoformat())


# ── E3. Conversion formulas & cohort vs completion-date distinction ────────

@pytest.mark.asyncio
async def test_e03_conversion_and_order_metrics_match_sql(client, seed):
    r = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["super_h"])
    ws = r.json()
    start = datetime.fromisoformat(ws["from"].replace("Z", ""))
    end = datetime.fromisoformat(ws["to"].replace("Z", ""))
    mature_end = min(end - timedelta(hours=24), end)

    async with AsyncSessionLocal() as db:
        orders_cur = int((await db.execute(select(func.count(StoreOrder.id)).where(
            StoreOrder.created_at >= start, StoreOrder.created_at < end))).scalar_one())
        accepted_cur = int((await db.execute(select(func.count(StoreOrder.id)).where(
            StoreOrder.created_at >= start, StoreOrder.created_at < end,
            StoreOrder.id.in_(select(StoreOrderEvent.order_id).where(
                StoreOrderEvent.to_status == "awaiting_buyer_confirmation").distinct())
        ))).scalar_one())
        completed_cohort = int((await db.execute(select(func.count(StoreOrder.id)).where(
            StoreOrder.created_at >= start, StoreOrder.created_at < end,
            StoreOrder.completed_at.isnot(None)))).scalar_one())
        completed_now = int((await db.execute(select(func.count(StoreOrder.id)).where(
            StoreOrder.completed_at >= start, StoreOrder.completed_at < end))).scalar_one())
        resp_total, resp_ok = (await db.execute(
            select(func.count(StoreOrder.id),
                   func.coalesce(func.sum(case((StoreOrder.seller_responded_at.isnot(None), 1), else_=0)), 0))
            .where(StoreOrder.created_at >= start, StoreOrder.created_at < mature_end)
        )).one()

    cm = _metrics_by_key(ws["by_key"]["commerce"])
    assert cm["order_requests"]["value"] == orders_cur
    assert completed_now > completed_cohort, "fixture seeded an older order completed in window; figures must differ"
    assert cm["completed_orders"]["value"] == completed_now
    assert cm["order_acceptance_rate_pct"]["value"] == _pct(accepted_cur, orders_cur)
    assert cm["order_conversion_pct"]["value"] == _pct(completed_cohort, orders_cur)
    assert cm["seller_response_rate_pct"]["value"] == _pct(int(resp_ok), int(resp_total))
    # Fixture sanity: at least one accepted but uncompleted order exists so acceptance != completion.
    assert accepted_cur > completed_cohort


# ── E4. Financial totals, actual vs estimated cost, external escrow ────────

@pytest.mark.asyncio
async def test_e04_financial_cost_separation_and_external_escrow_reconcile(client, seed):
    from api.core.revenue import revenue_report
    from api.domains.service_costs.service import services_report

    r = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["super_h"])
    ws = r.json()
    assert ws["can_view_financial_records"] is True
    start = datetime.fromisoformat(ws["from"].replace("Z", ""))
    end = datetime.fromisoformat(ws["to"].replace("Z", ""))
    fin = ws["by_key"]["financial"]
    fm = _metrics_by_key(fin)

    async with AsyncSessionLocal() as db:
        # Usage estimate sum in window (all our rows KES; no estimate entries seeded).
        est_usage_sum = int((await db.execute(select(func.coalesce(func.sum(ServiceUsageEvent.estimated_cost_minor), 0))
            .where(ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < end))).scalar_one())
        unpriced_cnt = int((await db.execute(select(func.count(ServiceUsageEvent.id)).where(
            ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < end,
            ServiceUsageEvent.cost_basis == "unpriced"))).scalar_one())
        legacy_rows = (await db.execute(
            select(PlatformCost.currency, PlatformCost.estimated, func.sum(PlatformCost.amount_minor))
            .where(PlatformCost.created_at >= start, PlatformCost.created_at < end)
            .group_by(PlatformCost.currency, PlatformCost.estimated)
        )).all()
        esc_created_n, esc_created_sum = (await db.execute(
            select(func.count(ExternalEscrow.id), func.coalesce(func.sum(ExternalEscrow.amount), 0.0))
            .where(ExternalEscrow.created_at >= start, ExternalEscrow.created_at < end)
        )).one()
        svc_report = await services_report(db, start=start, end=end)
        canonical_rev = await revenue_report(db, from_raw=ws["from"], to_raw=ws["to"], bucket="day")

    assert fm["estimated_operating_expenditure_minor"]["value"] == est_usage_sum == 4700
    assert fm["actual_operating_expenditure_minor"]["value"] == 12345
    assert fm["ai_cost_estimated_minor"]["value"] == 4000
    assert fm["sms_cost_estimated_minor"]["value"] == 700
    assert fm["ai_cost_actual_minor"]["value"] == 12345
    assert fm["sms_cost_actual_minor"]["value"] is None  # no SMS invoice actuals -> null, never fabricated 0
    assert fm["unpriced_usage_events"]["value"] == unpriced_cnt == 2

    # Legacy platform_costs ledger split by estimated flag and matching SQL (never merged with usage estimate).
    got_ledger = {(row["currency"], row["estimated_flag"]): row["amount_minor"] for row in fin["legacy_platform_cost_ledger"]["rows"]}
    exp_ledger = {(str(cur or "KES"), bool(est)): int(amt) for cur, est, amt in legacy_rows}
    assert got_ledger == exp_ledger
    assert got_ledger[("KES", False)] == 88000 and got_ledger[("KES", True)] == 64000

    # Cross-check services_report usage vs entry separation explicitly.
    by_sid = {s["service_id"]: s for s in svc_report["services"]} if "service_id" in svc_report["services"][0] else {}
    if by_sid:
        assert by_sid[seed["ai_svc_id"]]["actual_cost_minor"] == 12345

    # External escrow goods money separated from BROKA recognised revenue.
    esc = fin["external_escrow"]
    assert esc["created_in_window_count"] == int(esc_created_n)
    assert esc["created_in_window_amount_kes"] == round(float(esc_created_sum), 2) == 35000.75
    assert esc["funded_in_window_amount_kes"] == 35000.75
    assert "NEVER BROKA" in esc["warning"]
    assert fm["recognised_revenue_minor"]["value"] == canonical_rev["income"]["total_minor"]
    assert float(esc["created_in_window_amount_kes"]) * 100 != float(fm["recognised_revenue_minor"]["value"] or 0)

    # Non-financial admin cannot read recognised revenue or trial balance.
    r2 = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["nonfin_h"])
    assert r2.status_code == 200
    ws2 = r2.json()
    assert ws2["can_view_financial_records"] is False
    fm2 = _metrics_by_key(ws2["by_key"]["financial"])
    assert fm2["recognised_revenue_minor"]["available"] is False and fm2["recognised_revenue_minor"]["value"] is None
    assert ws2["by_key"]["financial"]["reconciliation_discrepancies"]["available"] is False


# ── E5. Historical snapshots null gaps & search aggregates ────────────────

@pytest.mark.asyncio
async def test_e05_historical_null_gaps_and_search_aggregates_reconcile(client, seed):
    r = await client.get("/admin/intelligence/historical", params={"days": 14}, headers=seed["super_h"])
    assert r.status_code == 200, r.text
    series = {s["key"]: s for s in r.json()["series"]}
    avail = series["listing_availability"]
    today = seed["today"]
    assert avail["coverage_started_on"] == (today - timedelta(days=3)).isoformat()
    by_date = {p["date"]: p["value"] for p in avail["points"]}
    assert by_date[(today - timedelta(days=3)).isoformat()] == 111
    assert by_date[(today - timedelta(days=2)).isoformat()] == 222
    assert by_date[today.isoformat()] == 444
    # Internal gap (today-1) and pre-coverage days are None, NEVER plotted as 0.
    assert by_date[(today - timedelta(days=1)).isoformat()] is None
    assert by_date[(today - timedelta(days=5)).isoformat()] is None
    assert sum(1 for v in by_date.values() if v is not None) == 3

    # Search aggregates in workspace match SQL sums under search_trends' documented day filter.
    r2 = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["super_h"])
    st = r2.json()["by_key"]["marketplace"]["search_trends"]
    start = datetime.fromisoformat(r2.json()["from"].replace("Z", ""))
    end = datetime.fromisoformat(r2.json()["to"].replace("Z", ""))
    prev_start = datetime.fromisoformat(r2.json()["previous_from"].replace("Z", ""))
    async with AsyncSessionLocal() as db:
        sq = await db.execute(select(
            func.coalesce(func.sum(SearchDailyStat.searches), 0),
            func.coalesce(func.sum(SearchDailyStat.zero_result_searches), 0),
        ).where(SearchDailyStat.kind == "query",
                SearchDailyStat.day >= start.date(), SearchDailyStat.day <= end.date()))
        tot_q, tot_z = sq.one()
        pq = await db.execute(select(func.coalesce(func.sum(SearchDailyStat.searches), 0)).where(
            SearchDailyStat.kind == "query", SearchDailyStat.day >= prev_start.date(), SearchDailyStat.day < start.date()))
        prev_q = int(pq.scalar_one())
    assert st["total_searches"] == int(tot_q) == 50
    assert st["zero_result_searches"] == int(tot_z) == 14
    assert st["previous_searches"] == prev_q == 100
    assert st["zero_result_rate_pct"] == 28.0


# ── E6. Multi-worker ops_samples aggregation vs DB rows (never one process) ─

@pytest.mark.asyncio
async def test_e06_multi_worker_aggregation_matches_raw_ops_samples(client, seed):
    r = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["super_h"])
    ws = r.json()
    start = datetime.fromisoformat(ws["from"].replace("Z", ""))
    end = datetime.fromisoformat(ws["to"].replace("Z", ""))

    async with AsyncSessionLocal() as db:
        rows = list((await db.execute(select(OpsSample).where(
            OpsSample.period_start >= start, OpsSample.period_start < end))).scalars().all())
        prev_rows = list((await db.execute(select(OpsSample).where(
            OpsSample.period_start >= datetime.fromisoformat(ws["previous_from"].replace("Z", "")),
            OpsSample.period_start < start))).scalars().all())
        nd_fail_cur = int((await db.execute(select(func.count(NotificationDelivery.id)).where(
            NotificationDelivery.status == "failed",
            NotificationDelivery.created_at >= start, NotificationDelivery.created_at < end))).scalar_one())

    # Sanity: our 3 instances in current window are all present, decoys excluded.
    instances = {row.instance for row in rows}
    assert {"worker-node-a:101", "worker-node-b:102", "worker-node-c:103"} <= instances
    assert all(row.period_start >= start for row in rows)
    assert sum(int(row.requests) for row in prev_rows) == 999999  # decoy sits in previous window only

    R = sum(int(row.requests or 0) for row in rows)
    E5 = sum(int(row.server_errors or 0) for row in rows)
    C4 = sum(int(row.client_errors or 0) for row in rows)

    def _counter_sum(rows_list, pred):
        total = 0
        for row in rows_list:
            for k, v in (row.counters or {}).items():
                if pred(k):
                    total += int(v or 0)
        return total

    job_fail = _counter_sum(rows, lambda k: k.startswith("loop.") and k.endswith(".failed"))
    db_probs = _counter_sum(rows, lambda k: k in ("db.connection_timeouts", "db.saturations") or k.startswith("db.unavailable."))
    push_fail = _counter_sum(rows, lambda k: k == "push.failed")

    om = _metrics_by_key(ws["by_key"]["operational"])
    assert om["api_availability"]["value"] == round((R - E5) / R * 100, 3)
    assert om["http_5xx_error_rate"]["value"] == _pct(E5, R)
    assert om["http_4xx_error_rate"]["value"] == _pct(C4, R)
    assert om["background_job_failures"]["value"] == job_fail == 18
    assert om["db_connection_problems"]["value"] == db_probs == 6
    assert om["fcm_push_failures_ops"]["value"] == push_fail == 13
    assert om["notification_delivery_failures"]["value"] == nd_fail_cur == 3
    assert om["notification_delivery_failures"]["previous"] == 2  # skipped rows never counted as failures


# ── E7. Zeno unique users, turns by mode, unpriced AI count ───────────────

@pytest.mark.asyncio
async def test_e07_zeno_unique_users_and_modes_reconcile(client, seed):
    r = await client.get("/admin/intelligence/workspace", params={"days": 14}, headers=seed["super_h"])
    ws = r.json()
    start = datetime.fromisoformat(ws["from"].replace("Z", ""))
    end = datetime.fromisoformat(ws["to"].replace("Z", ""))
    async with AsyncSessionLocal() as db:
        z_turns = int((await db.execute(select(func.count(ZenoTurn.id)).where(
            ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < end))).scalar_one())
        z_users = int((await db.execute(
            select(func.count(func.distinct(ZenoConversation.owner_id)))
            .select_from(ZenoTurn).join(ZenoConversation, ZenoConversation.id == ZenoTurn.conversation_id)
            .where(ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < end)
        )).scalar_one())
        mode_rows = (await db.execute(
            select(ZenoConversation.mode, func.count(ZenoTurn.id))
            .select_from(ZenoTurn).join(ZenoConversation, ZenoConversation.id == ZenoTurn.conversation_id)
            .where(ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < end)
            .group_by(ZenoConversation.mode)
        )).all()

    zs = ws["by_key"]["zeno"]
    assert z_turns == 7 and z_users == 2  # multiple turns per user must not inflate unique users
    assert zs["engagement"]["unique_customer_users"] == z_users
    assert zs["requests_by_mode"]["assistant"] == dict((str(k), int(v)) for k, v in mode_rows)["assistant"]
    assert zs["requests_by_mode"]["buying"] == 1
    assert zs["costs"]["unpriced_ai_events"] == 2
    assert zs["latency"]["customer_zeno_latency_available"] is False
