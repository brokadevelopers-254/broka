"""Consolidated 6-dimension platform intelligence (Phase 4, spec 4.1 A–F).

Every figure is built from durable database records, the immutable order /
notification / cost ledgers, canonical revenue & service-cost reports, or
multi-worker `ops_samples` aggregates (never process-local counters presented
as platform totals). Comparisons use the preceding window of equal length.

Financial integrity rules:
  - Recognised BROKA revenue and ledger reconciliation checks require the
    caller to hold VIEW_FINANCIAL_RECORDS; otherwise they are explicitly
    unavailable, never silently leaked under ADMIN_SUMMARY.
  - Actual (invoice-backed) and estimated (usage-priced) operating expenditure
    are reported separately and never combined. Currencies are never summed
    across currencies.
  - External E-Confirm escrow amounts are KES goods money held by an external
    provider — never BROKA funds, balance or revenue.
  - Missing history / pre-coverage values are None (never invented zeros).
"""
from __future__ import annotations

from datetime import datetime, timedelta
from typing import Any, Optional

from sqlalchemy import case, func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.command_center import metric
from api.database import (
    AccountType,
    AsyncSessionLocal,
    Listing,
    ListingStatus,
    ListingView,
    User,
    ZenoConversation,
    ZenoTurn,
)
from api.models.store import Store
from api.models.user_activity import UserActivityDay
from api.models.external_escrow import EConfirmEscrowStatus, ExternalEscrow
from api.models.notification import NotificationDelivery
from api.models.platform_cost import PlatformCost
from api.models.service_cost import ServiceCatalog, ServiceUsageEvent
from api.models.store_order import StoreOrder, StoreOrderEvent
from api.models.zetupay import ZetuPayPayment  # noqa: F401 - mapper registration clarity
from api.domains.admin_zeno.models import AdminZenoConversation, AdminZenoTurn
from api.domains.store_orders import lifecycle as lc


def _iso(dt: Optional[datetime]) -> Optional[str]:
    if dt is None:
        return None
    return dt.isoformat() + "Z"


def _pct(part: Optional[float], whole: Optional[float]) -> Optional[float]:
    if part is None or not whole:
        return None
    return round(part / whole * 100, 2)


def _not_guest_staff():
    return [
        or_(User.is_guest.is_(None), User.is_guest.is_(False)),
        or_(User.is_admin.is_(None), User.is_admin.is_(False)),
    ]


def _available_listing_clauses(now: datetime):
    return [
        Listing.status == ListingStatus.active,
        Listing.archived_at.is_(None),
        or_(Listing.admin_hidden.is_(None), Listing.admin_hidden.is_(False)),
        or_(Listing.restricted_until.is_(None), Listing.restricted_until <= now),
        Listing.sold_out_reported_at.is_(None),
    ]


def _active_listing_clauses():
    return [
        Listing.status == ListingStatus.active,
        Listing.archived_at.is_(None),
        or_(Listing.admin_hidden.is_(None), Listing.admin_hidden.is_(False)),
    ]


def _sum_cost(rows: list[dict], field: str) -> tuple[Optional[int], int]:
    """Sum non-None values of `field`; returns (total_or_None, count_present).
    If no row carries a value, returns (None, 0) — never a fake 0 spend."""
    present = [int(r[field]) for r in rows if r.get(field) is not None]
    return (sum(present), len(present)) if present else (None, 0)


def _by_currency_cost(rows: list[dict]) -> list[dict]:
    buckets: dict[str, list[dict]] = {}
    for r in rows:
        cur = str(r.get("currency") or "KES")
        if cur == "MULTI":
            # A service mixing currencies still reports per-event sums; its
            # currency label says MULTI — isolate so we never mix into KES.
            pass
        buckets.setdefault(cur, []).append(r)
    out = []
    for cur, rs in sorted(buckets.items()):
        est, est_n = _sum_cost(rs, "estimated_cost_minor")
        act, act_n = _sum_cost(rs, "actual_cost_minor")
        with_usage = sum(1 for r in rs if r.get("has_usage") or (r.get("requests_total") or 0))
        out.append({
            "currency": cur,
            "estimated_cost_minor": est,
            "estimated_services_priced": est_n,
            "actual_cost_minor": act,
            "actual_services_with_records": act_n,
            "services_total": len(rs),
            "services_with_usage": with_usage,
            "input_tokens": sum(int(r.get("input_tokens") or 0) for r in rs),
            "output_tokens": sum(int(r.get("output_tokens") or 0) for r in rs),
        })
    return out


def _single_currency_amount(rows: list[dict], field: str) -> tuple[Optional[int], Optional[str], str]:
    """Return (amount, currency, note) only summing when all rows share one currency."""
    cur_list = _by_currency_cost(rows)
    non_multi = [c for c in cur_list if c["currency"] != "MULTI" and (
        c["estimated_services_priced"] > 0 or c["actual_services_with_records"] > 0
    )]
    if not non_multi:
        # All zeros with non-null 0 values still count: check raw field sums.
        val, n = _sum_cost(rows, field)
        cur_set = {str(r.get("currency") or "KES") for r in rows if r.get(field) is not None}
        if len(cur_set) == 1 and n > 0:
            return val, next(iter(cur_set)), "Single currency."
        return None, None, "No priced/actual values recorded in window (unpriced usage is never treated as zero)."
    if len(non_multi) == 1 and len(cur_list) == 1:
        c = non_multi[0]
        return c["estimated_cost_minor" if field == "estimated_cost_minor" else "actual_cost_minor"], c["currency"], "Single currency."
    return None, None, f"Multiple currencies present ({', '.join(sorted(c['currency'] for c in cur_list))}); see by_currency breakdown instead of a cross-currency sum."


async def _unpriced_ai_or_all_count(db: AsyncSession, start: datetime, end: datetime, *, ai_only: bool = False) -> int:
    conds = [ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < end,
             ServiceUsageEvent.cost_basis == "unpriced"]
    if ai_only:
        conds.append(ServiceUsageEvent.service_id.in_(
            select(ServiceCatalog.id).where(ServiceCatalog.service_key.like("ai.%"))
        ))
    return int((await db.execute(select(func.count(ServiceUsageEvent.id)).where(*conds))).scalar() or 0)


async def build_intelligence_workspace(
    db: AsyncSession, *, days: int = 30, can_view_financial: bool = False, integration_snapshot: Optional[dict] = None
) -> dict:
    """Build all six dimensions for [now - days, now) vs the preceding window.

    Caller must pass `integration_snapshot` (or leave None to skip live external
    probes in tests); `integration_snapshot` is gathered by the router BEFORE
    DB queries so no DB transaction is held open across provider HTTP calls.
    """
    from api.core import intelligence as intel_core
    from api.core import market_intel, operations, request_metrics
    from api.core.activity import engagement_summary, registration_retention
    from api.core.analytics_snapshots import snapshot_counts

    days = max(7, min(180, int(days)))
    now = datetime.utcnow()
    start = now - timedelta(days=days)
    prev_start = start - timedelta(days=days)
    start_day = start.date()
    end_day = now.date()
    all_day_keys = [(start_day + timedelta(days=i)).isoformat() for i in range((end_day - start_day).days + 1)]

    # ══════════════════════════════════════════════════════════════════════
    # A. USER INTELLIGENCE
    # ══════════════════════════════════════════════════════════════════════
    reg_now = int((await db.execute(
        select(func.count(User.id)).where(User.created_at >= start, User.created_at < now, *_not_guest_staff())
    )).scalar() or 0)
    reg_prev = int((await db.execute(
        select(func.count(User.id)).where(User.created_at >= prev_start, User.created_at < start, *_not_guest_staff())
    )).scalar() or 0)
    total_registered = int((await db.execute(
        select(func.count(User.id)).where(*_not_guest_staff())
    )).scalar() or 0)
    total_registered_at_start = int((await db.execute(
        select(func.count(User.id)).where(User.created_at < start, *_not_guest_staff())
    )).scalar() or 0)

    act_cov = (await db.execute(select(func.min(UserActivityDay.activity_date)))).scalar()
    act_cov_iso = act_cov.isoformat() if act_cov is not None else None
    last_day = (now - timedelta(microseconds=1)).date()
    prev_last_day = (start - timedelta(microseconds=1)).date()

    async def _dau_on(d) -> Optional[int]:
        if act_cov is None or d < act_cov:
            return None
        return int((await db.execute(
            select(func.count(func.distinct(UserActivityDay.user_id))).where(UserActivityDay.activity_date == d)
        )).scalar() or 0)

    async def _mau_window(w_start: datetime, w_end: datetime) -> Optional[int]:
        if act_cov is None or w_end.date() <= act_cov:
            return None
        eff_start = max(w_start.date(), act_cov)
        return int((await db.execute(
            select(func.count(func.distinct(UserActivityDay.user_id))).where(
                UserActivityDay.activity_date >= eff_start, UserActivityDay.activity_date <= w_end.date()
            )
        )).scalar() or 0)

    dau = await _dau_on(last_day)
    dau_prev = await _dau_on(prev_last_day)
    # WAU: distinct active in last 7 days vs preceding 7 days (real fixed windows).
    wau = int((await db.execute(
        select(func.count(func.distinct(UserActivityDay.user_id))).where(
            UserActivityDay.activity_date >= last_day - timedelta(days=6), UserActivityDay.activity_date <= last_day
        )
    )).scalar() or 0) if act_cov is not None else None
    wau_prev = int((await db.execute(
        select(func.count(func.distinct(UserActivityDay.user_id))).where(
            UserActivityDay.activity_date >= last_day - timedelta(days=13), UserActivityDay.activity_date <= last_day - timedelta(days=7)
        )
    )).scalar() or 0) if (act_cov is not None and last_day - timedelta(days=13) >= act_cov) else None
    mau = await _mau_window(now - timedelta(days=29), now)
    mau_prev = await _mau_window(now - timedelta(days=59), now - timedelta(days=30))

    engagement = await engagement_summary(db, start=start, end=now, now=now)
    prev_engagement = await engagement_summary(db, start=prev_start, end=start, now=start)

    # Retention: range <= 90 days required by registration_retention.
    ret_end = min(now, start + timedelta(days=90))
    retention = await registration_retention(db, start=start, end=ret_end, now=now)
    cohorts = retention.get("cohorts", [])

    def _cohort_retention(field_ret: str) -> tuple[Optional[float], int]:
        den = 0
        num = 0
        for c in cohorts:
            rv = c.get(field_ret)
            if rv is None:
                continue
            n = int(c.get("registered") or 0)
            if n > 0:
                den += n
                num += int(rv)
        return (round(num / den * 100, 2) if den else None, den)

    d1_pct, d1_n = _cohort_retention("d1_retained")
    d7_pct, d7_n = _cohort_retention("d7_retained")
    d30_pct, d30_n = _cohort_retention("d30_retained")

    dormant = int((await db.execute(
        select(func.count(User.id)).where(
            *_not_guest_staff(),
            User.created_at < now - timedelta(days=30),
            or_(User.last_seen.is_(None), User.last_seen < now - timedelta(days=30)),
        )
    )).scalar() or 0)

    seller_conv_now = int((await db.execute(
        select(func.count(User.id)).where(
            User.created_at >= start, User.created_at < now, User.account_type == AccountType.buyer_seller,
            *_not_guest_staff(),
        )
    )).scalar() or 0)
    seller_conv_prev = int((await db.execute(
        select(func.count(User.id)).where(
            User.created_at >= prev_start, User.created_at < start, User.account_type == AccountType.buyer_seller,
            *_not_guest_staff(),
        )
    )).scalar() or 0)

    dau_rows = (await db.execute(
        select(UserActivityDay.activity_date, func.count(func.distinct(UserActivityDay.user_id)))
        .where(UserActivityDay.activity_date >= start_day, UserActivityDay.activity_date <= end_day)
        .group_by(UserActivityDay.activity_date)
    )).all()
    dau_map = {str(d)[:10]: int(c) for d, c in dau_rows}
    dau_series = [
        {"date": dk, "value": (dau_map.get(dk, 0) if (act_cov_iso and dk >= act_cov_iso) else None)}
        for dk in all_day_keys
    ]

    user_metrics = [
        metric("total_registered_users", "Total registered users", value=total_registered,
               previous=total_registered_at_start, kind="point", definition="Non-guest, non-staff accounts registered by window end vs at window start.", href="/users"),
        metric("dau", "Daily active users", value=dau, previous=dau_prev, kind="point", good="up",
               available=act_cov is not None, unavailable_reason=None if act_cov else "No user activity days have been recorded yet.",
               caption=None if act_cov else None, definition=f"Distinct users active on {last_day.isoformat()} in user_activity_days.", href="/analytics/activity"),
        metric("wau", "Weekly active users (7d)", value=wau,
               previous=wau_prev, kind="point",
               available=act_cov is not None, unavailable_reason=None if act_cov else "No user activity days have been recorded yet.",
               caption=f"Activity tracking began {act_cov_iso}; window uses available days." if (act_cov_iso and (last_day - timedelta(days=6)) < act_cov) else None,
               definition=f"Distinct active users in {last_day - timedelta(days=6)}..{last_day}; previous is the 7 days before that."),
        metric("mau", "Monthly active users (30d)", value=mau,
               previous=mau_prev, kind="point",
               available=act_cov is not None, unavailable_reason=None if act_cov else "No user activity days have been recorded yet.",
               caption=f"Activity tracking began {act_cov_iso}; MAU covers available days only." if (act_cov_iso and (last_day - timedelta(days=29)) < act_cov) else None,
               definition="Distinct active users over the trailing 30 days."),
        metric("active_users_in_range", "Active users in window", value=engagement.get("active_users_in_range"),
               previous=prev_engagement.get("active_users_in_range"), good="up",
               available=act_cov is not None, unavailable_reason=None if act_cov else "No user activity days recorded.",
               definition="Distinct users with at least one active day in the selected window."),
        metric("new_registrations", "New registrations", value=reg_now, previous=reg_prev, good="up",
               definition="New non-guest, non-staff user accounts created in the window vs the preceding window of equal length.", href="/users"),
        metric("retention_d1_pct", "Day-1 retention (mature cohorts)", value=d1_pct, unit="percent", kind="point", good="up",
               caption=f"{d1_n} eligible sign-ups in scored cohorts" if d1_n else "No mature Day-1 cohorts after coverage began.",
               definition="Sum of retained Day-1 users divided by sum of registered users of cohorts mature enough and after activity-tracking coverage. Percentages are never averaged."),
        metric("retention_d7_pct", "Day-7 retention (mature cohorts)", value=d7_pct, unit="percent", kind="point", good="up",
               caption=f"{d7_n} eligible sign-ups in scored cohorts" if d7_n else "No mature Day-7 cohorts in this window after coverage began.",
               definition="Day-7 retention aggregated from non-null mature cohorts (sum of retained / sum of cohort size)."),
        metric("retention_d30_pct", "Day-30 retention (mature cohorts)", value=d30_pct, unit="percent", kind="point", good="up",
               caption=f"{d30_n} eligible sign-ups in scored cohorts" if d30_n else "No mature Day-30 cohorts in this window after coverage began.",
               definition="Day-30 retention aggregated from non-null mature cohorts (maximum 90-day retention lookback window)."),
        metric("dormant_accounts", "Dormant accounts (30d+)", value=dormant, kind="point", good="down",
               definition="Accounts registered >30 days ago whose last_seen is missing or more than 30 days ago."),
        metric("buyer_to_seller_conversion_pct", "Buyer-to-seller conversion", value=_pct(seller_conv_now, reg_now),
               previous=_pct(seller_conv_prev, reg_prev), unit="percent", good="up",
               caption=f"{seller_conv_now} of {reg_now} sign-ups in window are buyer_seller",
               definition="Share of cohort sign-ups currently holding account_type='buyer_seller' (upgrade timestamp is not stored, so cohorts are measured at their registration window)."),
    ]

    # ══════════════════════════════════════════════════════════════════════
    # B. COMMERCE INTELLIGENCE
    # ══════════════════════════════════════════════════════════════════════
    counts_now = await snapshot_counts(db, now)
    new_stores = int((await db.execute(
        select(func.count(Store.id)).where(Store.created_at >= start, Store.created_at < now, Store.deleted_at.is_(None))
    )).scalar() or 0)
    new_stores_prev = int((await db.execute(
        select(func.count(Store.id)).where(Store.created_at >= prev_start, Store.created_at < start, Store.deleted_at.is_(None))
    )).scalar() or 0)
    open_stores = int((await db.execute(
        select(func.count(Store.id)).where(Store.deleted_at.is_(None), Store.admin_status == "active", Store.is_active == True)  # noqa: E712
    )).scalar() or 0)

    orders_cur = int((await db.execute(
        select(func.count(StoreOrder.id)).where(StoreOrder.created_at >= start, StoreOrder.created_at < now)
    )).scalar() or 0)
    orders_prev = int((await db.execute(
        select(func.count(StoreOrder.id)).where(StoreOrder.created_at >= prev_start, StoreOrder.created_at < start)
    )).scalar() or 0)

    # Matured seller response rate (orders created at least 24h ago).
    mature_end_cur = min(now - timedelta(hours=24), now)
    resp_cur_row = (await db.execute(
        select(
            func.count(StoreOrder.id),
            func.coalesce(func.sum(case((StoreOrder.seller_responded_at.isnot(None), 1), else_=0)), 0),
        ).where(StoreOrder.created_at >= start, StoreOrder.created_at < mature_end_cur)
    )).one()
    resp_prev_row = (await db.execute(
        select(
            func.count(StoreOrder.id),
            func.coalesce(func.sum(case((StoreOrder.seller_responded_at.isnot(None), 1), else_=0)), 0),
        ).where(StoreOrder.created_at >= prev_start, StoreOrder.created_at < start - timedelta(hours=24))
    )).one()

    # Seller acceptance via immutable StoreOrderEvent reaching awaiting_buyer_confirmation.
    accepted_subq = select(StoreOrderEvent.order_id).where(
        StoreOrderEvent.to_status == lc.AWAITING_BUYER_CONFIRMATION
    ).distinct()

    async def _seller_accepted_count(d0: datetime, d1: datetime) -> int:
        return int((await db.execute(
            select(func.count(StoreOrder.id)).where(
                StoreOrder.created_at >= d0, StoreOrder.created_at < d1,
                StoreOrder.id.in_(accepted_subq),
            )
        )).scalar() or 0)

    accepted_cur = await _seller_accepted_count(start, now)
    accepted_prev = await _seller_accepted_count(prev_start, start)

    completed_now = int((await db.execute(
        select(func.count(StoreOrder.id)).where(StoreOrder.completed_at >= start, StoreOrder.completed_at < now)
    )).scalar() or 0)
    completed_prev = int((await db.execute(
        select(func.count(StoreOrder.id)).where(StoreOrder.completed_at >= prev_start, StoreOrder.completed_at < start)
    )).scalar() or 0)
    completed_cohort_cur = int((await db.execute(
        select(func.count(StoreOrder.id)).where(
            StoreOrder.created_at >= start, StoreOrder.created_at < now, StoreOrder.completed_at.isnot(None)
        )
    )).scalar() or 0)
    completed_cohort_prev = int((await db.execute(
        select(func.count(StoreOrder.id)).where(
            StoreOrder.created_at >= prev_start, StoreOrder.created_at < start, StoreOrder.completed_at.isnot(None)
        )
    )).scalar() or 0)

    # Top stores by completed orders in window — one GROUP BY + one IN lookup (no N+1).
    store_rank_rows = (await db.execute(
        select(
            StoreOrder.store_id,
            func.count(StoreOrder.id).label("orders"),
            func.coalesce(func.sum(case((StoreOrder.completed_at.isnot(None), 1), else_=0)), 0).label("completed"),
            func.coalesce(func.sum(case((StoreOrder.completed_at.isnot(None), StoreOrder.total_minor), else_=0)), 0).label("completed_minor"),
        )
        .where(StoreOrder.created_at >= start, StoreOrder.created_at < now)
        .group_by(StoreOrder.store_id)
        .order_by(func.coalesce(func.sum(case((StoreOrder.completed_at.isnot(None), 1), else_=0)), 0).desc(),
                  func.count(StoreOrder.id).desc())
        .limit(10)
    )).all()
    sids = [r[0] for r in store_rank_rows]
    store_meta: dict[str, tuple] = {}
    if sids:
        for sid, name, status, adm_status in (await db.execute(
            select(Store.id, Store.name, Store.is_active, Store.admin_status).where(Store.id.in_(sids))
        )).all():
            store_meta[sid] = (name, bool(status), adm_status)
    store_rankings = [
        {
            "store_id": sid, "store_name": (store_meta.get(sid) or (None,))[0] or sid,
            "is_open": store_meta.get(sid, (None, None))[1],
            "admin_status": store_meta.get(sid, (None, None, None))[2],
            "orders_created_in_window": int(orders_c or 0),
            "completed_from_cohort": int(comp or 0),
            "completed_value_minor": int(val or 0),
        }
        for sid, orders_c, comp, val in store_rank_rows
    ]

    commerce_metrics = [
        metric("active_stores", "Active stores", value=counts_now["active_stores"], kind="point", good="up",
               caption=f"{open_stores} also toggled open by owners", definition="Stores not deleted and with admin_status='active'.", href="/stores"),
        metric("new_stores", "New stores", value=new_stores, previous=new_stores_prev, good="up",
               definition="Stores created in the window (not currently deleted).", href="/stores"),
        metric("active_products", "Active products", value=counts_now["active_listings"], kind="point", good="up",
               definition="Listings with status='active', not archived and not hidden by admin.", href="/listings"),
        metric("available_products", "Available products", value=counts_now["available_listings"], kind="point", good="up",
               caption=f"{_pct(counts_now['available_listings'], counts_now['active_listings'])}% of active products orderable now" if counts_now["active_listings"] else "No active products.",
               definition="Active, non-archived, non-hidden listings that are also outside temporary restrictions and not marked sold out.", href="/listings"),
        metric("order_requests", "Order requests", value=orders_cur, previous=orders_prev, good="up",
               definition="Store order requests created in the window.", href="/orders"),
        metric("seller_response_rate_pct", "Seller response rate (24h matured)", value=_pct(resp_cur_row[1], resp_cur_row[0]),
               previous=_pct(resp_prev_row[1], resp_prev_row[0]), unit="percent", good="up",
               caption=f"{int(resp_cur_row[1] or 0)} responded of {int(resp_cur_row[0] or 0)} orders matured ≥24h" if int(resp_cur_row[0] or 0) else "No orders older than 24h in this window.",
               definition="Share of store orders created in the window (and aged ≥24h) with seller_responded_at set."),
        metric("order_acceptance_rate_pct", "Order acceptance rate (seller accept)", value=_pct(accepted_cur, orders_cur),
               previous=_pct(accepted_prev, orders_prev), unit="percent", good="up",
               caption=f"{accepted_cur} of {orders_cur} order requests accepted by seller",
               definition="Share of orders created in the window whose event log reached 'awaiting_buyer_confirmation' (seller accept action). Buyer confirmation is a separate later step."),
        metric("completed_orders", "Completed orders (by completion date)", value=completed_now, previous=completed_prev, good="up",
               definition="Store orders with completed_at inside the window (compared with completions in the preceding window).", href="/orders"),
        metric("order_conversion_pct", "Order conversion (created cohort completed)", value=_pct(completed_cohort_cur, orders_cur),
               previous=_pct(completed_cohort_prev, orders_prev), unit="percent", good="up",
               caption=f"{completed_cohort_cur} of {orders_cur} window orders completed so far" if orders_cur else "No orders created in window.",
               definition="Share of orders created in the window that have completed by now. Previous-window cohorts are older and have had longer to complete."),
    ]

    # ══════════════════════════════════════════════════════════════════════
    # C. MARKETPLACE INTELLIGENCE
    # ══════════════════════════════════════════════════════════════════════
    rankings = await market_intel.rankings(db, window_days=min(days, 90), limit=10)
    demand = await market_intel.demand(db, window_days=max(7, min(180, days)))

    # Organic vs currently-featured listings performance in window (grouped SQL, no N+1).
    views_cur_rows = (await db.execute(
        select(Listing.is_featured, func.count(ListingView.id))
        .select_from(ListingView)
        .join(Listing, Listing.id == ListingView.listing_id)
        .where(ListingView.created_at >= start, ListingView.created_at < now)
        .group_by(Listing.is_featured)
    )).all()
    views_by_flag = {bool(flag): int(cnt) for flag, cnt in views_cur_rows}
    active_by_flag_rows = (await db.execute(
        select(Listing.is_featured, func.count(Listing.id)).where(*_active_listing_clauses()).group_by(Listing.is_featured)
    )).all()
    active_by_flag = {bool(flag): int(cnt) for flag, cnt in active_by_flag_rows}
    organic_vs_featured = []
    for flag, label in ((False, "Organic (not currently featured)"), (True, "Featured (currently featured)")):
        act_n = active_by_flag.get(flag, 0)
        v_cnt = views_by_flag.get(flag, 0)
        organic_vs_featured.append({
            "group": label,
            "featured_flag": flag,
            "active_listings_now": act_n,
            "listing_views_in_window": v_cnt,
            "avg_views_per_active_listing": round(v_cnt / act_n, 2) if act_n else None,
        })

    from api.core.search_metrics import search_trends as _search_trends

    search_data = await _search_trends(db, start=start, end=now, prev_start=prev_start, limit=10)

    # Demand vs supply table (explicit live supply vs window demand).
    cat_supply = demand.get("categories", [])
    top_demand_supply = []
    for row in cat_supply[:20]:
        # market_intel category row keys are precomputed dicts; pass through relevant keys.
        top_demand_supply.append(row)

    marketplace_section = {
        "key": "marketplace",
        "title": "C. Marketplace intelligence",
        "letter": "C",
        "popular_listings": rankings.get("rankings", {}).get("viewed", []),
        "fast_growing_listings": rankings.get("rankings", {}).get("growing", []),
        "trending_listings": rankings.get("rankings", {}).get("trending", []),
        "most_contacted_listings": rankings.get("rankings", {}).get("contacted", []),
        "most_saved_listings": rankings.get("rankings", {}).get("saved", []),
        "ranking_formula": rankings.get("formula"),
        "category_demand": top_demand_supply,
        "county_demand": demand.get("counties", [])[:20],
        "category_growth": demand.get("growth", {}),
        "organic_vs_featured": organic_vs_featured,
        "search_trends": search_data,
        "search_failures": {
            "coverage_started_on": search_data["coverage_started_on"],
            "zero_result_rate_pct": search_data["zero_result_rate_pct"],
            "zero_result_searches": search_data["zero_result_searches"],
            "total_searches": search_data["total_searches"],
            "top_zero_result_queries": search_data["zero_result_queries"],
        },
        "definitions": {
            **rankings.get("definitions", {}),
            "popular_listings": "Ranked by distinct viewers in window (views use ListingView rows via market_intel).",
            "fast_growing_listings": "Largest increases in listing attention score versus the preceding window (market_intel.rankings).",
            "demand_vs_supply": "Demand counts buyer signals in the window; supply_live is listings buyers can see now (only flows are compared to previous windows).",
            "organic_vs_featured": organic_vs_featured[0] and "Grouped by each listing's current is_featured flag (historical featured-flag changes are not reconstructed). Views from ListingView in window.",
        },
        "notes": [],
    }

    # ══════════════════════════════════════════════════════════════════════
    # D. FINANCIAL INTELLIGENCE
    # ══════════════════════════════════════════════════════════════════════
    from api.domains.service_costs.service import services_report

    # Run services_report in its own session (it ensures service catalog rows).
    async with AsyncSessionLocal() as sdb:
        svc_cur = await services_report(sdb, start=start, end=now)
        svc_prev = await services_report(sdb, start=prev_start, end=start)

    svc_rows = svc_cur.get("services", [])
    svc_prev_rows = svc_prev.get("services", [])
    all_cur_cur, all_cur_code, all_cur_note = _single_currency_amount(svc_rows, "actual_cost_minor")
    est_cur, est_code, est_note = _single_currency_amount(svc_rows, "estimated_cost_minor")
    prev_est, _, _ = _single_currency_amount(svc_prev_rows, "estimated_cost_minor")

    def _scoped(pred):
        return [r for r in svc_rows if pred(r)]

    ai_rows = _scoped(lambda r: str(r.get("service_key", "")).startswith("ai.") or str(r.get("category", "")).startswith("ai") or str(r.get("category", "")) == "image_generation")
    sms_rows = _scoped(lambda r: str(r.get("service_key", "")).startswith("sms."))
    email_rows = _scoped(lambda r: str(r.get("service_key", "")).startswith("email."))

    ai_est, ai_cur_code, _ = _single_currency_amount(ai_rows, "estimated_cost_minor")
    ai_act, _, _ = _single_currency_amount(ai_rows, "actual_cost_minor")
    sms_est, sms_cur_code, _ = _single_currency_amount(sms_rows, "estimated_cost_minor")
    sms_act, _, _ = _single_currency_amount(sms_rows, "actual_cost_minor")
    em_est, em_cur_code, _ = _single_currency_amount(email_rows, "estimated_cost_minor")
    em_act, _, _ = _single_currency_amount(email_rows, "actual_cost_minor")

    unpriced_all = await _unpriced_ai_or_all_count(db, start, now)
    unpriced_ai = await _unpriced_ai_or_all_count(db, start, now, ai_only=True)

    # Legacy PlatformCost ledger (kept strictly separate from service_usage_events).
    legacy_cost_rows = (await db.execute(
        select(PlatformCost.currency, PlatformCost.estimated, func.sum(PlatformCost.amount_minor))
        .where(PlatformCost.created_at >= start, PlatformCost.created_at < now)
        .group_by(PlatformCost.currency, PlatformCost.estimated)
    )).all()
    legacy_ledger = [
        {"currency": str(cur or "KES"), "estimated_flag": bool(est), "amount_minor": int(amt or 0)}
        for cur, est, amt in legacy_cost_rows
    ]

    # Payment attempts union (canonical admin payment sources).
    pay_cur = await operations.payment_counts(db, start, now)
    pay_prev = await operations.payment_counts(db, prev_start, start)
    pay_attempts_cur = pay_cur["success"] + pay_cur["failed"]
    pay_attempts_prev = pay_prev["success"] + pay_prev["failed"]

    # External escrow — goods money in KES (Float major units) held by external provider.
    esc_created_row = (await db.execute(
        select(func.count(ExternalEscrow.id), func.coalesce(func.sum(ExternalEscrow.amount), 0.0))
        .where(ExternalEscrow.created_at >= start, ExternalEscrow.created_at < now)
    )).one()
    esc_funded_row = (await db.execute(
        select(func.count(ExternalEscrow.id), func.coalesce(func.sum(ExternalEscrow.amount), 0.0))
        .where(ExternalEscrow.funded_at >= start, ExternalEscrow.funded_at < now)
    )).one()
    esc_status_rows = (await db.execute(
        select(ExternalEscrow.status, func.count(ExternalEscrow.id), func.coalesce(func.sum(ExternalEscrow.amount), 0.0))
        .group_by(ExternalEscrow.status)
    )).all()
    esc_by_status = [
        {"status": str(st), "count": int(c), "amount_kes": round(float(a or 0.0), 2)}
        for st, c, a in esc_status_rows
    ]
    open_esc_statuses = tuple(set(EConfirmEscrowStatus.OPEN) | {EConfirmEscrowStatus.FUNDED, EConfirmEscrowStatus.RELEASE_PENDING, EConfirmEscrowStatus.PAYOUT_FAILED})
    esc_open_row = (await db.execute(
        select(func.count(ExternalEscrow.id), func.coalesce(func.sum(ExternalEscrow.amount), 0.0))
        .where(ExternalEscrow.status.in_(open_esc_statuses))
    )).one()

    if can_view_financial:
        from api.core.revenue import revenue_report
        from api.core.ledger import ledger as _ledger

        rev_cur = await revenue_report(db, from_raw=_iso(start), to_raw=_iso(now), bucket="day")
        rev_prev = await revenue_report(db, from_raw=_iso(prev_start), to_raw=_iso(start), bucket="day")
        trial = await _ledger.trial_balance(db)
        trial_safe = {}
        for k, v in trial.items():
            if isinstance(v, (int, float, str, bool)) or v is None:
                trial_safe[k] = v
            elif isinstance(v, list):
                trial_safe[k] = v[:20]
                trial_safe[f"{k}_sample_note"] = f"Sample of up to 20 entries; total entries: {len(v)}"
            else:
                trial_safe[k] = str(v)[:200]

        revenue_metrics = [
            metric("recognised_revenue_minor", "Recognised BROKA revenue", value=rev_cur["income"]["total_minor"],
                   previous=rev_prev["income"]["total_minor"], unit=f"{rev_cur['currency']} minor units", good="up",
                   definition="Canonical recognised BROKA revenue (listing/store fees, boosts, subscriptions, verification, released commission per revenue_report) — excludes escrow deposits and external E-Confirm money.", href="/revenue"),
        ]
        recon_block = {
            "available": True,
            "trial_balance": trial_safe,
            "note": "Read-only canonical ledger trial balance. Debits/credits are in KES (ledger amount_kes), distinct from minor-unit figures elsewhere.",
        }
        revenue_payload = {
            "income_streams": rev_cur["income"]["streams"],
            "currency": rev_cur["currency"],
            "revenue_report_costs": rev_cur["costs"],
        }
    else:
        revenue_metrics = [
            metric("recognised_revenue_minor", "Recognised BROKA revenue", value=None, available=False,
                   unavailable_reason="Requires can_view_financial_records permission.",
                   definition="Canonical recognised BROKA revenue (only visible with can_view_financial_records).", href="/revenue"),
        ]
        recon_block = {
            "available": False,
            "unavailable_reason": "Requires can_view_financial_records permission.",
        }
        revenue_payload = {"income_streams": [], "currency": None}

    financial_metrics = revenue_metrics + [
        metric("actual_operating_expenditure_minor", "Actual operating expenditure (invoice-backed)", value=all_cur_cur,
               previous=None, unit=all_cur_code or "minor units", good="down",
               caption=all_cur_note,
               definition="Sum of actual_cost_minor from service_costs (invoice / provider-confirmed records only). Services without actual records are NOT summed as 0 — see by_currency service counts."),
        metric("estimated_operating_expenditure_minor", "Estimated operating expenditure (usage-priced)", value=est_cur,
               previous=prev_est, unit=est_code or "minor units", good="down",
               caption=est_note,
               definition="Sum of estimated_cost_minor from service_usage_events priced events via service_costs. Kept separate from actual expenditure; never summed with legacy platform_costs."),
        metric("ai_cost_estimated_minor", "AI costs — estimated", value=ai_est, unit=ai_cur_code or "minor units", good="down",
               definition="Estimated spend on AI inference and image-generation service keys in the window."),
        metric("ai_cost_actual_minor", "AI costs — actual records", value=ai_act, unit=ai_cur_code or "minor units", good="down",
               definition="Invoice/actual-record-backed AI spend where available (None if none recorded)."),
        metric("sms_cost_estimated_minor", "SMS costs — estimated", value=sms_est, unit=sms_cur_code or "minor units", good="down",
               definition="Estimated SMS service spend (sms.* service keys) in window."),
        metric("sms_cost_actual_minor", "SMS costs — actual records", value=sms_act, unit=sms_cur_code or "minor units", good="down",
               definition="Actual-recorded SMS spend in service_costs entries in window (None if none)."),
        metric("email_cost_estimated_minor", "Email costs — estimated", value=em_est, unit=em_cur_code or "minor units", good="down",
               definition="Estimated email service spend (email.* service keys) in window."),
        metric("email_cost_actual_minor", "Email costs — actual records", value=em_act, unit=em_cur_code or "minor units", good="down",
               definition="Actual-recorded email spend in service_costs entries in window."),
        metric("unpriced_usage_events", "Unpriced usage events (cost unknown, NOT 0)", value=unpriced_all, kind="point", good="down",
               caption=f"{unpriced_ai} AI usage events unpriced" if unpriced_all else "No unpriced events recorded in window.",
               definition="service_usage_events rows with cost_basis='unpriced': no rate existed, so cost is unknown and never counted as 0."),
        metric("payment_failures", "Payment failures", value=pay_cur["failed"], previous=pay_prev["failed"], good="down",
               caption=f"{pay_cur['success']} succeeded, {pay_cur['pending']} pending in window",
               definition="Failed payment attempts across canonical payment sources (ZetuPay, M-Pesa, featured, verification, subscriptions, store billing — see payment_union).", href="/payments"),
        metric("payment_failure_rate_pct", "Payment failure rate", value=_pct(pay_cur["failed"], pay_attempts_cur),
               previous=_pct(pay_prev["failed"], pay_attempts_prev), unit="percent", good="down",
               definition="Failed / (succeeded + failed) payment attempts, excluding still-pending attempts."),
    ]

    financial_section = {
        "key": "financial",
        "title": "D. Financial intelligence",
        "letter": "D",
        "metrics": financial_metrics,
        "revenue": revenue_payload,
        "cost_breakdown_by_currency": _by_currency_cost(svc_rows),
        "ai_service_keys": [{"service_key": r["service_key"], "estimated_cost_minor": r.get("estimated_cost_minor"), "actual_cost_minor": r.get("actual_cost_minor"), "currency": r.get("currency"), "requests_total": r.get("requests_total"), "input_tokens": r.get("input_tokens"), "output_tokens": r.get("output_tokens")} for r in ai_rows if r.get("has_usage")],
        "legacy_platform_cost_ledger": {
            "rows": legacy_ledger,
            "note": "From legacy platform_costs (SMS/AI ledger) split by its estimated flag. Overlaps with SMS/AI usage above — NEVER add them together.",
        },
        "external_escrow": {
            "currency": "KES",
            "unit": "KES (major currency units)",
            "created_in_window_count": int(esc_created_row[0] or 0),
            "created_in_window_amount_kes": round(float(esc_created_row[1] or 0.0), 2),
            "funded_in_window_count": int(esc_funded_row[0] or 0),
            "funded_in_window_amount_kes": round(float(esc_funded_row[1] or 0.0), 2),
            "currently_open_or_unsettled_count": int(esc_open_row[0] or 0),
            "currently_open_or_unsettled_amount_kes": round(float(esc_open_row[1] or 0.0), 2),
            "by_current_status": esc_by_status,
            "warning": "External escrow amounts are buyer goods money held by external provider E-Confirm. They are NEVER BROKA-held funds, NEVER BROKA balance and NEVER BROKA revenue. Commission fields on these rows are snapshots, not recognised revenue.",
        },
        "reconciliation_discrepancies": recon_block,
        "can_view_financial_records": can_view_financial,
        "definitions": {
            "separation": "Recognised revenue, actual expenditure, estimated expenditure and external escrow goods money are four distinct measures and are never merged into one figure.",
        },
    }

    # ══════════════════════════════════════════════════════════════════════
    # E. ZENO INTELLIGENCE
    # ══════════════════════════════════════════════════════════════════════
    z_turns_cur = int((await db.execute(
        select(func.count(ZenoTurn.id)).where(ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < now)
    )).scalar() or 0)
    z_turns_prev = int((await db.execute(
        select(func.count(ZenoTurn.id)).where(ZenoTurn.role == "user", ZenoTurn.created_at >= prev_start, ZenoTurn.created_at < start)
    )).scalar() or 0)
    admin_turns_cur = int((await db.execute(
        select(func.count(AdminZenoTurn.id)).where(AdminZenoTurn.role == "user", AdminZenoTurn.created_at >= start, AdminZenoTurn.created_at < now)
    )).scalar() or 0)
    admin_turns_prev = int((await db.execute(
        select(func.count(AdminZenoTurn.id)).where(AdminZenoTurn.role == "user", AdminZenoTurn.created_at >= prev_start, AdminZenoTurn.created_at < start)
    )).scalar() or 0)

    z_by_mode_rows = (await db.execute(
        select(ZenoConversation.mode, func.count(ZenoTurn.id))
        .select_from(ZenoTurn)
        .join(ZenoConversation, ZenoConversation.id == ZenoTurn.conversation_id)
        .where(ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < now)
        .group_by(ZenoConversation.mode)
    )).all()
    requests_by_mode = {str(m): int(c) for m, c in z_by_mode_rows}
    requests_by_mode["admin_jarvis"] = admin_turns_cur

    # AI usage events: service_usage_events joined to catalog (AI keys).
    ai_service_subq = select(ServiceCatalog.id).where(
        or_(ServiceCatalog.service_key.like("ai.%"), ServiceCatalog.category.in_(("ai_inference", "image_generation")))
    )
    ai_status_rows = (await db.execute(
        select(ServiceUsageEvent.status, func.count(ServiceUsageEvent.id))
        .where(ServiceUsageEvent.service_id.in_(ai_service_subq),
               ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < now)
        .group_by(ServiceUsageEvent.status)
    )).all()
    ai_by_status = {str(st): int(c) for st, c in ai_status_rows}
    ai_success = ai_by_status.get("success", 0)
    ai_failed = ai_by_status.get("failed", 0) + ai_by_status.get("rejected", 0)
    ai_accepted_pending = ai_by_status.get("accepted", 0)

    prev_ai_status_rows = (await db.execute(
        select(ServiceUsageEvent.status, func.count(ServiceUsageEvent.id))
        .where(ServiceUsageEvent.service_id.in_(ai_service_subq),
               ServiceUsageEvent.occurred_at >= prev_start, ServiceUsageEvent.occurred_at < start)
        .group_by(ServiceUsageEvent.status)
    )).all()
    prev_ai_by_status = {str(st): int(c) for st, c in prev_ai_status_rows}

    # Requests by feature (call_site) and by provider/model (one grouped query each).
    call_site_col = func.coalesce(ServiceUsageEvent.meta["call_site"].as_string(), "unlabelled").label("call_site_name")
    feature_rows = (await db.execute(
        select(
            call_site_col,
            func.count(ServiceUsageEvent.id),
            func.coalesce(func.sum(case((ServiceUsageEvent.status == "success", 1), else_=0)), 0),
            func.coalesce(func.sum(case((ServiceUsageEvent.status.in_(("failed", "rejected")), 1), else_=0)), 0),
        )
        .where(ServiceUsageEvent.service_id.in_(ai_service_subq),
               ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < now)
        .group_by("call_site_name")
        .order_by(func.count(ServiceUsageEvent.id).desc())
        .limit(25)
    )).all()
    requests_by_feature = [
        {"feature": str(cs), "calls": int(c), "succeeded": int(s), "failed": int(f)}
        for cs, c, s, f in feature_rows
    ]

    model_col = ServiceUsageEvent.meta["model"].as_string().label("model_name")
    provider_model_rows = (await db.execute(
        select(ServiceCatalog.provider, ServiceCatalog.service_key, model_col,
               func.count(ServiceUsageEvent.id),
               func.coalesce(func.sum(ServiceUsageEvent.input_tokens), 0),
               func.coalesce(func.sum(ServiceUsageEvent.output_tokens), 0),
               func.coalesce(func.sum(ServiceUsageEvent.estimated_cost_minor), 0),
               func.coalesce(func.sum(case((ServiceUsageEvent.estimated_cost_minor.is_(None), 1), else_=0)), 0),
               ServiceUsageEvent.currency)
        .select_from(ServiceUsageEvent)
        .join(ServiceCatalog, ServiceCatalog.id == ServiceUsageEvent.service_id)
        .where(ServiceUsageEvent.service_id.in_(ai_service_subq),
               ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < now)
        .group_by(ServiceCatalog.provider, ServiceCatalog.service_key, "model_name", ServiceUsageEvent.currency)
        .order_by(func.count(ServiceUsageEvent.id).desc())
        .limit(30)
    )).all()
    model_provider_usage = [
        {
            "provider": str(prov), "service_key": str(skey), "model": str(mdl) if mdl else None,
            "calls": int(c), "input_tokens": int(it or 0), "output_tokens": int(ot or 0),
            "estimated_cost_minor": int(ec or 0) if int(unp or 0) == 0 else int(ec or 0),
            "unpriced_calls": int(unp or 0), "currency": cur,
        }
        for prov, skey, mdl, c, it, ot, ec, unp, cur in provider_model_rows
    ]

    # Provider errors summary from model_provider_usage + failure counts per service_key.
    prov_err_rows = (await db.execute(
        select(ServiceCatalog.provider, ServiceCatalog.service_key,
               func.coalesce(func.sum(case((ServiceUsageEvent.status.in_(("failed", "rejected")), 1), else_=0)), 0),
               func.count(ServiceUsageEvent.id))
        .select_from(ServiceUsageEvent)
        .join(ServiceCatalog, ServiceCatalog.id == ServiceUsageEvent.service_id)
        .where(ServiceUsageEvent.service_id.in_(ai_service_subq),
               ServiceUsageEvent.occurred_at >= start, ServiceUsageEvent.occurred_at < now)
        .group_by(ServiceCatalog.provider, ServiceCatalog.service_key)
        .order_by(func.count(ServiceUsageEvent.id).desc())
    )).all()
    provider_errors = [
        {"provider": str(p), "service_key": str(sk), "failed_or_rejected": int(f), "total_events": int(t),
         "failure_rate_pct": _pct(int(f), int(t))}
        for p, sk, f, t in prov_err_rows
    ]

    # Admin Zeno assistant turn latencies from metadata_json.investigation.latency_ms (bounded fetch).
    admin_assistant_turns = list((await db.execute(
        select(AdminZenoTurn.metadata_json).where(
            AdminZenoTurn.role == "assistant",
            AdminZenoTurn.created_at >= start, AdminZenoTurn.created_at < now,
        ).order_by(AdminZenoTurn.created_at.desc()).limit(3000)
    )).scalars().all())
    latencies: list[float] = []
    tool_calls_total = 0
    synthesis_counts: dict[str, int] = {}
    provider_counts: dict[str, int] = {}
    tool_errors_count = 0
    for md in admin_assistant_turns:
        inv = (md or {}).get("investigation") if isinstance(md, dict) else None
        if not isinstance(inv, dict):
            # Some paths may store investigation keys flat.
            inv = md if isinstance(md, dict) and "latency_ms" in md else {}
        lat = inv.get("latency_ms")
        if isinstance(lat, (int, float)) and not isinstance(lat, bool) and lat >= 0:
            latencies.append(float(lat))
        tu = inv.get("tools_used") or []
        if isinstance(tu, list):
            tool_calls_total += len(tu)
        te = inv.get("tool_errors") or []
        if isinstance(te, list):
            tool_errors_count += len(te)
        syn = str(inv.get("synthesis") or "unknown")
        synthesis_counts[syn] = synthesis_counts.get(syn, 0) + 1
        prov = str(inv.get("provider") or "unknown")
        provider_counts[prov] = provider_counts.get(prov, 0) + 1

    lat_sorted = sorted(latencies)

    def _quant(vals: list[float], q: float) -> Optional[float]:
        if not vals:
            return None
        idx = max(0, min(len(vals) - 1, int(round(q * (len(vals) - 1)))))
        return round(vals[idx], 1)

    avg_lat = round(sum(lat_sorted) / len(lat_sorted), 1) if lat_sorted else None

    z_users_cur = int((await db.execute(
        select(func.count(func.distinct(ZenoConversation.owner_id)))
        .select_from(ZenoTurn)
        .join(ZenoConversation, ZenoConversation.id == ZenoTurn.conversation_id)
        .where(ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < now)
    )).scalar() or 0)
    z_users_prev = int((await db.execute(
        select(func.count(func.distinct(ZenoConversation.owner_id)))
        .select_from(ZenoTurn)
        .join(ZenoConversation, ZenoConversation.id == ZenoTurn.conversation_id)
        .where(ZenoTurn.role == "user", ZenoTurn.created_at >= prev_start, ZenoTurn.created_at < start)
    )).scalar() or 0)
    z_convs_active = int((await db.execute(
        select(func.count(func.distinct(ZenoTurn.conversation_id))).where(
            ZenoTurn.role == "user", ZenoTurn.created_at >= start, ZenoTurn.created_at < now
        )
    )).scalar() or 0)
    z_new_convs = int((await db.execute(
        select(func.count(ZenoConversation.id)).where(ZenoConversation.created_at >= start, ZenoConversation.created_at < now)
    )).scalar() or 0)
    z_new_convs_prev = int((await db.execute(
        select(func.count(ZenoConversation.id)).where(ZenoConversation.created_at >= prev_start, ZenoConversation.created_at < start)
    )).scalar() or 0)

    zeno_metrics = [
        metric("total_requests", "Zeno user questions (all surfaces)", value=z_turns_cur + admin_turns_cur,
               previous=z_turns_prev + admin_turns_prev, good="up",
               caption=f"{z_turns_cur} customer Zeno + {admin_turns_cur} Admin Jarvis turns" + (" (admin capped at 30-day retention)" if days > 30 else ""),
               definition="Customer user turns in zeno_turns plus Admin Jarvis user turns in admin_zeno_turns in window. Admin conversations are retained 30 days."),
        metric("customer_zeno_requests", "Customer Zeno questions", value=z_turns_cur, previous=z_turns_prev, good="up",
               definition="User messages recorded in zeno_turns (Zeno assistant + Buying Agent)."),
        metric("admin_zeno_requests", "Admin Jarvis questions", value=admin_turns_cur, previous=admin_turns_prev if days <= 30 else None, good="up",
               definition="User messages in admin_zeno_turns (30-day retention window)."),
        metric("successful_ai_calls", "Successful AI provider calls", value=ai_success,
               previous=prev_ai_by_status.get("success", 0), good="up",
               definition="service_usage_events rows with status='success' for AI services (tracks provider call attempts, including Zeno and non-Zeno AI features; see requests_by_feature for Zeno-specific call sites)."),
        metric("failed_ai_calls", "Failed AI provider calls", value=ai_failed,
               previous=(prev_ai_by_status.get("failed", 0) + prev_ai_by_status.get("rejected", 0)), good="down",
               caption=f"{ai_accepted_pending} accepted/pending calls not yet settled" if ai_accepted_pending else None,
               definition="service_usage_events rows with status='failed' or 'rejected' for AI services. 'accepted' (in-flight outcome unknown) is reported separately."),
        metric("zeno_unique_users", "Customers using Zeno", value=z_users_cur, previous=z_users_prev, good="up",
               caption=f"{z_convs_active} active customer Zeno conversations" if z_convs_active else None,
               definition="Distinct owners of customer Zeno conversations with a user turn in the window."),
        metric("zeno_new_conversations", "New customer Zeno conversations", value=z_new_convs, previous=z_new_convs_prev, good="up",
               definition="New rows in zeno_conversations created in window."),
        metric("zeno_admin_latency_avg_ms", "Admin Zeno response latency (mean)", value=avg_lat, unit="ms", kind="point", good="down",
               available=len(latencies) > 0, unavailable_reason=None if latencies else "No Admin Zeno assistant turns with latency metadata in this window.",
               caption=f"From {len(latencies)} Admin Jarvis turns (bounded sample of up to 3,000 most recent)" if latencies else None,
               definition="Mean latency_ms from AdminZenoTurn.metadata_json.investigation over sampled assistant turns."),
        metric("zeno_admin_latency_p95_ms", "Admin Zeno response latency (p95)", value=_quant(lat_sorted, 0.95), unit="ms", kind="point", good="down",
               available=len(latencies) > 0, unavailable_reason=None if latencies else "No Admin Zeno assistant turns with latency metadata in this window.",
               definition="p95 latency_ms of sampled Admin Jarvis assistant turns. Customer ZenoTurn has no latency column (not instrumented)."),
    ]

    zeno_section = {
        "key": "zeno",
        "title": "E. Zeno intelligence",
        "letter": "E",
        "metrics": zeno_metrics,
        "requests_by_mode": requests_by_mode,
        "requests_by_feature": requests_by_feature,
        "model_provider_usage": model_provider_usage,
        "provider_errors": provider_errors,
        "latency": {
            "admin_jarvis_sampled_turns": len(latencies),
            "admin_jarvis_total_assistant_turns_in_window": len(admin_assistant_turns),
            "admin_jarvis_latency_capped_at": 3000,
            "p50_ms": _quant(lat_sorted, 0.50),
            "p95_ms": _quant(lat_sorted, 0.95),
            "avg_ms": avg_lat,
            "tools_invoked_total": tool_calls_total,
            "tool_errors_total": tool_errors_count,
            "synthesis_modes": synthesis_counts,
            "turns_by_provider": provider_counts,
            "customer_zeno_latency_available": False,
            "customer_zeno_latency_reason": "Customer zeno_turns rows store content, role and created_at only — per-turn response latency is not persisted.",
        },
        "costs": {
            "ai_estimated_cost_minor": ai_est,
            "ai_actual_cost_minor": ai_act,
            "currency": ai_cur_code,
            "unpriced_ai_events": unpriced_ai,
            "input_tokens": sum(int(r.get("input_tokens") or 0) for r in ai_rows),
            "output_tokens": sum(int(r.get("output_tokens") or 0) for r in ai_rows),
            "note": "Estimated (usage-priced) and actual-record AI costs come from service_costs across AI features; Zeno-specific spend by model/call_site is in model_provider_usage (admin_zeno.chat is the admin Zeno call site). Unpriced events have unknown cost, never 0.",
        },
        "engagement": {
            "unique_customer_users": z_users_cur,
            "previous_unique_customer_users": z_users_prev,
            "active_conversations": z_convs_active,
            "new_conversations": z_new_convs,
            "customer_assistant_mode_turns": requests_by_mode.get("assistant", 0),
            "customer_buying_mode_turns": requests_by_mode.get("buying", 0),
            "negotiation_ai_via_ai_messages_note": "Listing-room Zeno seller replies in negotiation_messages (via_ai) are counted under AI feature call sites above rather than zeno_turns.",
        },
        "coverage_notes": [
            "Admin Jarvis conversations and turns are retained for 30 days (refreshed on activity); older admin turn history is deleted and cannot be reported.",
            "Customer Zeno turns do not store per-turn latency or model — model/provider data comes from service_usage_events cost instrumentation.",
        ],
    }

    # ══════════════════════════════════════════════════════════════════════
    # F. OPERATIONAL INTELLIGENCE (durable multi-worker ops_samples + probes)
    # ══════════════════════════════════════════════════════════════════════
    from api.core.operations import aggregate, background_section, first_sample_at, load_samples

    samples, truncated = await load_samples(db, start, now)
    prev_samples, _ = await load_samples(db, prev_start, start)
    first_sample_dt = await first_sample_at(db)
    ops_cov_iso = _iso(first_sample_dt)
    reason = None
    if not samples:
        reason = (
            "No operations sample has been recorded yet. Each API process writes one per minute once sampling runs."
            if first_sample_dt is None else f"No operations sample in this window; sampling began {ops_cov_iso}."
        )
    cur = aggregate(samples)
    prev = aggregate(prev_samples)
    prev_ok = prev["samples"] > 0
    latest: dict[str, Any] = {}
    for s in samples:
        if s.instance not in latest or s.period_end > latest[s.instance].period_end:
            latest[s.instance] = s
    bg = background_section(cur, prev, reason, latest, now)

    avail_pct = round((cur["requests"] - cur["server_errors"]) / cur["requests"] * 100, 3) if (samples and cur["requests"]) else None
    prev_avail_pct = round((prev["requests"] - prev["server_errors"]) / prev["requests"] * 100, 3) if (prev_samples and prev["requests"]) else None
    p95 = request_metrics.histogram_quantile(0.95, cur["histogram"]) if samples else None
    p95_prev = request_metrics.histogram_quantile(0.95, prev["histogram"]) if prev_samples else None
    p50 = request_metrics.histogram_quantile(0.50, cur["histogram"]) if samples else None
    p99 = request_metrics.histogram_quantile(0.99, cur["histogram"]) if samples else None

    def _sum_counter(agg: dict, exact: Optional[str] = None, prefix: Optional[str] = None) -> int:
        if exact is not None:
            return int(agg["counters"].get(exact, 0))
        return sum(int(v) for k, v in agg["counters"].items() if prefix and k.startswith(prefix))

    def _task_fail_count(agg: dict) -> int:
        return sum(int(v) for k, v in agg["counters"].items() if k.startswith("loop.") and k.endswith(".failed"))

    q_total_depth = sum(q["depth"] or 0 for q in bg.get("queues", [])) if latest else None
    q_prev_depth = None  # queue depth is a point-in-time gauge; previous point not stored separately per queue
    loop_depth_now = sum(q["depth"] or 0 for q in bg.get("queues", []))
    _ = loop_depth_now

    nd_failed_cur = int((await db.execute(
        select(func.count(NotificationDelivery.id)).where(NotificationDelivery.status == "failed",
               NotificationDelivery.created_at >= start, NotificationDelivery.created_at < now)
    )).scalar() or 0)
    nd_failed_prev = int((await db.execute(
        select(func.count(NotificationDelivery.id)).where(NotificationDelivery.status == "failed",
               NotificationDelivery.created_at >= prev_start, NotificationDelivery.created_at < start)
    )).scalar() or 0)

    integ = integration_snapshot or {"probes": [], "summary": {}, "generated_at": None, "cached": False}
    integ_summary = integ.get("summary", {})
    active_probed = integ_summary.get("ok", 0) + integ_summary.get("degraded", 0) + integ_summary.get("unavailable", 0)
    integ_avail_pct = round(integ_summary.get("ok", 0) / active_probed * 100, 2) if active_probed else None

    # Reuse pool_status via database module (this-process only — labelled).
    from api.database import pool_status as _pool_status

    pool_live = _pool_status()

    operational_metrics = [
        metric("api_availability", "API availability (non-5xx)", value=avail_pct, previous=prev_avail_pct,
               unit="percent", kind="point", good="up", available=samples_available(samples),
               unavailable_reason=reason, definition="(Requests - 5xx server errors) / requests across all sampled API processes in window."),
        metric("request_latency_p95_ms", "Request latency p95", value=p95, previous=p95_prev, unit="ms", kind="point", good="down",
               available=samples_available(samples), unavailable_reason=reason, definition="p95 of merged latency histograms from durable ops_samples (all processes)."),
        metric("request_latency_p50_ms", "Request latency p50", value=p50, unit="ms", kind="point", good="down",
               available=samples_available(samples), unavailable_reason=reason, definition="Median latency from ops_samples histograms."),
        metric("request_latency_p99_ms", "Request latency p99", value=p99, unit="ms", kind="point", good="down",
               available=samples_available(samples), unavailable_reason=reason, definition="p99 latency from ops_samples histograms."),
        metric("http_5xx_error_rate", "HTTP 5xx error rate", value=_pct(cur["server_errors"], cur["requests"]) if samples else None,
               previous=_pct(prev["server_errors"], prev["requests"]) if prev_ok else None, unit="percent", good="down",
               available=samples_available(samples), unavailable_reason=reason, definition="5xx responses / all responses in ops_samples."),
        metric("http_4xx_error_rate", "HTTP 4xx refusal rate", value=_pct(cur["client_errors"], cur["requests"]) if samples else None,
               previous=_pct(prev["client_errors"], prev["requests"]) if prev_ok else None, unit="percent", good="neutral",
               available=samples_available(samples), unavailable_reason=reason, definition="4xx responses / all responses (includes ordinary 401/404 client refusals)."),
        metric("db_connection_problems", "Database connection failures/saturations",
               value=(_sum_counter(cur, exact="db.connection_timeouts") + _sum_counter(cur, exact="db.saturations") + _sum_counter(cur, prefix="db.unavailable.")) if samples else None,
               previous=(_sum_counter(prev, exact="db.connection_timeouts") + _sum_counter(prev, exact="db.saturations") + _sum_counter(prev, prefix="db.unavailable.")) if prev_ok else None,
               good="down", available=samples_available(samples), unavailable_reason=reason,
               caption=f"This process pool: {pool_live.get('checked_out')}/{pool_live.get('max_connections')} checked out" if pool_live.get("max_connections") else None,
               definition="Sum of connection timeouts, pool saturations and db.unavailable.* events across workers in ops_samples."),
        metric("background_job_failures", "Background job failures",
               value=_task_fail_count(cur) if samples else None, previous=_task_fail_count(prev) if prev_ok else None,
               good="down", available=samples_available(samples), unavailable_reason=reason,
               definition="Count of loop.*.failed task failure counters drained into ops_samples over the window (multi-worker summed)."),
        metric("queue_depth", "Logical in-process queue depth", value=q_total_depth, previous=q_prev_depth, kind="point", good="down",
               available=bool(latest), unavailable_reason=None if latest else reason,
               caption=f"{bg['metrics'][1]['value'] if bg.get('metrics') and len(bg['metrics']) > 1 else 0} queued-job failures in window (see background metrics)",
               definition="Sum of newest per-instance queue depth gauges across reporting processes. Redis ARQ backlog is reported separately below."),
        metric("notification_delivery_failures", "Notification delivery failures (ledger)", value=nd_failed_cur, previous=nd_failed_prev, good="down",
               definition="notification_deliveries rows in window with status='failed' (opt-outs and cancellations excluded)."),
        metric("fcm_push_failures_ops", "FCM push failures (ops counters)", value=_sum_counter(cur, exact="push.failed") if samples else None,
               previous=_sum_counter(prev, exact="push.failed") if prev_ok else None, good="down",
               available=samples_available(samples), unavailable_reason=reason,
               definition="push.failed counters from ops_samples (FCM send failures across processes)."),
        metric("external_integration_availability", "External integration availability (probed)", value=integ_avail_pct,
               unit="percent", kind="point", good="up", available=active_probed > 0,
               unavailable_reason=None if active_probed else "No external integration probe is currently configured to probe.",
               caption=f"{integ_summary.get('ok', 0)} ok · {integ_summary.get('degraded', 0)} degraded · {integ_summary.get('unavailable', 0)} unavailable (excludes {integ_summary.get('unconfigured', 0)} unconfigured)",
               definition="Share of currently configured external integrations whose real health probe succeeded. Unconfigured providers are excluded from the denominator."),
    ]

    redis_probe = next((p for p in integ.get("probes", []) if p.get("key") == "redis"), None)
    db_probe = next((p for p in integ.get("probes", []) if p.get("key") == "database"), None)

    operational_section = {
        "key": "operational",
        "title": "F. Operational intelligence",
        "letter": "F",
        "metrics": operational_metrics,
        "coverage": {
            "sampling_started_at": ops_cov_iso,
            "samples": len(samples),
            "instances_reporting": len({s.instance for s in samples}),
            "reporting_now_instances": len(latest),
            "unavailable_reason": reason,
            "truncated": truncated,
            "pool_live_this_process": {k: pool_live.get(k) for k in ("size", "checked_out", "checked_in", "max_connections", "timeout_s")},
            "database_probe": db_probe,
            "redis_probe": redis_probe,
        },
        "loops": bg.get("loops", []),
        "queues": bg.get("queues", []),
        "background_metrics": bg.get("metrics", []),
        "integrations": {
            "summary": integ_summary,
            "probes": integ.get("probes", []),
            "generated_at": integ.get("generated_at"),
            "cached": integ.get("cached", False),
        },
        "definitions": {
            "multi_worker": "Request, error, latency, database, push and background-job failure figures are summed across ALL API processes from durable ops_samples rows, never read from one process's in-memory counters.",
            "pool_live_this_process": "Live connection pool numbers come from the handling process's own pool (labelled explicitly).",
        },
    }

    users_section = {
        "key": "users",
        "title": "A. User intelligence",
        "letter": "A",
        "metrics": user_metrics,
        "activity_trend": dau_series,
        "activity_coverage_started_on": act_cov_iso,
        "retention": {
            "coverage_started_on": retention.get("coverage_started_on"),
            "cohorts": cohorts[-14:] if cohorts else [],
            "scored_window_note": f"Retention range capped to {start.date()}..{ret_end.date()} (max 90 days) with only fully mature, post-coverage cells scored.",
        },
        "definitions": {
            "dau_wau_mau": "Computed from user_activity_days (distinct users per activity_date), never from process memory.",
            "registered_users": "Excludes guest buyers and staff accounts.",
        },
    }

    commerce_section = {
        "key": "commerce",
        "title": "B. Commerce intelligence",
        "letter": "B",
        "metrics": commerce_metrics,
        "store_rankings": store_rankings,
        "store_rankings_currency_note": "completed_value_minor sums StoreOrder.total_minor (minor currency units, KES by default) for orders created in window that completed so far.",
        "category_supply_snapshot": counts_now["listings_by_category"],
        "definitions": {
            "seller_response": "seller_responded_at marks the store's first response (accept, propose or decline).",
            "seller_acceptance": "Seller 'accept' transitions submitted → awaiting_buyer_confirmation; buyer 'confirm' then moves it to confirmed. Rates measure these two steps distinctly.",
        },
    }

    sections = [users_section, commerce_section, marketplace_section, financial_section, zeno_section, operational_section]

    return {
        "generated_at": _iso(now),
        "window_days": days,
        "from": _iso(start),
        "to": _iso(now),
        "previous_from": _iso(prev_start),
        "previous_to": _iso(start),
        "can_view_financial_records": can_view_financial,
        "sections": sections,
        "by_key": {s["key"]: s for s in sections},
        "not_instrumented": [
            {
                "metric": "customer_zeno_turn_latency",
                "reason": "Customer zeno_turns table stores role, content and created_at only — per-turn latency is not persisted.",
            },
            {
                "metric": "pre_snapshot_supply_history",
                "reason": "Live listing/store supply before the first platform_daily_snapshots row is not reconstructable; historical supply is null before snapshot coverage.",
            },
            {
                "metric": "unpriced_usage_zero_cost",
                "reason": "Unpriced usage events are never assigned a 0 cost — they are counted and surfaced as unpriced events instead.",
            },
        ],
    }


def samples_available(samples: list) -> bool:
    return bool(samples)
