"""Durable daily platform snapshots and snapshot-backed historical series (Phase 4).

Only real observed rows are returned for historical snapshot series. Days before
the first recorded snapshot are null (never zero), and every series carries its
own `coverage_started_on` so the UI can label the earliest measurement date.
"""
from __future__ import annotations

from datetime import date, datetime, timedelta
from typing import Optional

from sqlalchemy import func, or_, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.timeutil import to_naive_utc
from api.database import AsyncSessionLocal, Listing, ListingStatus, User
from api.models.store import Store
from api.models.analytics_snapshot import PlatformDailySnapshot


def _not_guest():
    return or_(User.is_guest.is_(None), User.is_guest.is_(False))


def _listing_available_clauses(now: datetime):
    return [
        Listing.status == ListingStatus.active,
        Listing.archived_at.is_(None),
        or_(Listing.admin_hidden.is_(None), Listing.admin_hidden.is_(False)),
        or_(Listing.restricted_until.is_(None), Listing.restricted_until <= now),
        Listing.sold_out_reported_at.is_(None),
    ]


async def snapshot_counts(db: AsyncSession, now: Optional[datetime] = None) -> dict:
    now = now or datetime.utcnow()
    total_users = int((await db.execute(
        select(func.count(User.id)).where(_not_guest(), or_(User.is_admin.is_(None), User.is_admin.is_(False)))
    )).scalar() or 0)

    active_stores = int((await db.execute(
        select(func.count(Store.id)).where(
            Store.deleted_at.is_(None),
            Store.admin_status == "active",
        )
    )).scalar() or 0)

    active_listings = int((await db.execute(
        select(func.count(Listing.id)).where(
            Listing.status == ListingStatus.active,
            Listing.archived_at.is_(None),
            or_(Listing.admin_hidden.is_(None), Listing.admin_hidden.is_(False)),
        )
    )).scalar() or 0)

    available_listings = int((await db.execute(
        select(func.count(Listing.id)).where(*_listing_available_clauses(now))
    )).scalar() or 0)

    cat_rows = (await db.execute(
        select(func.coalesce(Listing.category, "Uncategorised").label("cat_label"), func.count(Listing.id))
        .where(*_listing_available_clauses(now))
        .group_by("cat_label")
        .order_by(func.count(Listing.id).desc())
        .limit(100)
    )).all()
    listings_by_category = {str(k or "Uncategorised"): int(v) for k, v in cat_rows}

    store_cat_rows = (await db.execute(
        select(func.coalesce(Store.category, "Uncategorised").label("store_cat_label"), func.count(Store.id))
        .where(Store.deleted_at.is_(None), Store.admin_status == "active")
        .group_by("store_cat_label")
        .limit(100)
    )).all()
    stores_by_category = {str(k or "Uncategorised"): int(v) for k, v in store_cat_rows}

    return {
        "total_users": total_users,
        "active_stores": active_stores,
        "active_listings": active_listings,
        "available_listings": available_listings,
        "listings_by_category": listings_by_category,
        "stores_by_category": stores_by_category,
    }


async def upsert_snapshot(
    db: AsyncSession, *, day: Optional[date] = None, source: str = "manual", now: Optional[datetime] = None
) -> dict:
    """Idempotently upsert one UTC day's snapshot row (does not commit)."""
    now = now or datetime.utcnow()
    day = day or now.date()
    counts = await snapshot_counts(db, now)
    values = {
        "snapshot_date": day,
        "total_users": counts["total_users"],
        "active_stores": counts["active_stores"],
        "active_listings": counts["active_listings"],
        "available_listings": counts["available_listings"],
        "category_json": {
            "listings_by_category": counts["listings_by_category"],
            "stores_by_category": counts["stores_by_category"],
        },
        "source": source,
        "created_at": now,
        "updated_at": now,
    }
    dialect = db.get_bind().dialect.name
    update_set = {
        "total_users": counts["total_users"],
        "active_stores": counts["active_stores"],
        "active_listings": counts["active_listings"],
        "available_listings": counts["available_listings"],
        "category_json": values["category_json"],
        "source": source,
        "updated_at": now,
    }
    if dialect == "postgresql":
        from sqlalchemy.dialects.postgresql import insert as pg_insert

        stmt = pg_insert(PlatformDailySnapshot).values(**values).on_conflict_do_update(
            index_elements=["snapshot_date"], set_=update_set
        )
        await db.execute(stmt)
    elif dialect == "sqlite":
        from sqlalchemy.dialects.sqlite import insert as sqlite_insert

        stmt = sqlite_insert(PlatformDailySnapshot).values(**values).on_conflict_do_update(
            index_elements=["snapshot_date"], set_=update_set
        )
        await db.execute(stmt)
    else:
        row = await db.get(PlatformDailySnapshot, day)
        if row is None:
            db.add(PlatformDailySnapshot(**values))
        else:
            for k, v in update_set.items():
                setattr(row, k, v)
    await db.flush()
    return {"snapshot_date": day.isoformat(), **counts, "source": source}


async def capture_today_snapshot() -> dict:
    """Worker-safe entry point: opens and commits its own short session."""
    async with AsyncSessionLocal() as db:
        out = await upsert_snapshot(db, source="scheduled")
        await db.commit()
        return out


def _day_expr(col):
    """UTC calendar date for a timestamp column on SQLite and Postgres alike."""
    # func.date() works on both SQLite (ISO text) and Postgres (timestamp).
    return func.date(col)


async def daily_series_from_model(
    db: AsyncSession, model, ts_col, *, start_day: date, end_day: date, extra_where=()
) -> dict[str, int]:
    rows = (await db.execute(
        select(_day_expr(ts_col).label("d_key"), func.count())
        .where(ts_col >= datetime.combine(start_day, datetime.min.time()),
               ts_col < datetime.combine(end_day + timedelta(days=1), datetime.min.time()),
               *extra_where)
        .group_by("d_key")
    )).all()
    out: dict[str, int] = {}
    for raw_day, count in rows:
        if raw_day is None:
            continue
        d = raw_day if isinstance(raw_day, date) and not isinstance(raw_day, datetime) else (
            date.fromisoformat(str(raw_day)[:10]) if isinstance(raw_day, str) else raw_day.date()
        )
        out[d.isoformat()] = int(count or 0)
    return out


def build_point_series(
    days: list[str], values_by_day: dict[str, Optional[float]], coverage_started_on: Optional[str]
) -> list[dict]:
    """Points before coverage are None (never fabricated zero)."""
    out = []
    for day in days:
        if coverage_started_on is not None and day < coverage_started_on:
            out.append({"date": day, "value": None})
        else:
            out.append({"date": day, "value": values_by_day.get(day)})
    return out


async def historical_analytics(db: AsyncSession, *, days: int = 30, now: Optional[datetime] = None) -> dict:
    """Seven historical dimensions with real coverage labels and comparisons.

    Dimensions (spec 4.2):
      1. listing_availability   - snapshots (available listings per day)
      2. store_activity         - new stores created per day + active stores snapshot
      3. category_supply_demand - snapshot supply by top category + daily interest contacts
      4. order_lifecycle        - daily store orders created, completed, cancelled/expired
      5. user_retention         - daily D1 retention of mature signup cohorts (from activity days)
      6. financial_expenditure  - daily recorded platform costs (estimated vs non-estimated, never mixed with usage estimates)
      7. platform_health        - daily sampled 5xx rate & p95 latency from ops_samples, snapshot/listing health notes
    """
    from api.core.operations import aggregate, load_samples
    from api.database import Interest
    from api.models.platform_cost import PlatformCost
    from api.models.store_order import StoreOrder
    from api.models.user_activity import UserActivityDay

    now = now or datetime.utcnow()
    days = max(7, min(180, int(days)))
    today = now.date()
    start_day = today - timedelta(days=days - 1)
    prev_start_day = start_day - timedelta(days=days)
    start_dt = datetime.combine(start_day, datetime.min.time())
    end_dt = datetime.combine(today + timedelta(days=1), datetime.min.time())
    prev_start_dt = datetime.combine(prev_start_day, datetime.min.time())
    all_days = [start_day + timedelta(days=i) for i in range(days)]
    day_keys = [d.isoformat() for d in all_days]

    # ── Snapshots (listing availability + active store stock + category supply) ──
    snap_first = (await db.execute(select(func.min(PlatformDailySnapshot.snapshot_date)))).scalar()
    snap_rows = (await db.execute(
        select(PlatformDailySnapshot).where(PlatformDailySnapshot.snapshot_date >= start_day)
        .order_by(PlatformDailySnapshot.snapshot_date)
    )).scalars().all()
    snap_map = {r.snapshot_date.isoformat(): r for r in snap_rows}
    snap_cov = snap_first.isoformat() if snap_first is not None else None

    avail_series = build_point_series(
        day_keys,
        {k: v.available_listings for k, v in snap_map.items()},
        snap_cov,
    )
    active_store_series = build_point_series(
        day_keys,
        {k: v.active_stores for k, v in snap_map.items()},
        snap_cov,
    )

    # Previous-period average helper over non-null values inside [p_start, p_end).
    def _avg(values: list[Optional[float]]) -> Optional[float]:
        clean = [v for v in values if v is not None]
        return round(sum(clean) / len(clean), 2) if clean else None

    def _sum(values: list[Optional[float]]) -> Optional[float]:
        clean = [v for v in values if v is not None]
        return round(sum(clean), 2) if clean else None

    def _change(cur: Optional[float], prev: Optional[float]) -> Optional[float]:
        if cur is None or prev is None or prev == 0:
            return None
        return round((cur - prev) / prev * 100, 2)

    prev_days = [prev_start_day + timedelta(days=i) for i in range(days)]
    prev_keys = [d.isoformat() for d in prev_days]
    prev_snap_rows = (await db.execute(
        select(PlatformDailySnapshot).where(
            PlatformDailySnapshot.snapshot_date >= prev_start_day,
            PlatformDailySnapshot.snapshot_date < start_day,
        )
    )).scalars().all() if snap_cov is not None else []
    prev_avail_vals = [r.available_listings for r in prev_snap_rows if prev_start_day.isoformat() <= r.snapshot_date.isoformat()] if snap_cov and snap_cov <= prev_keys[-1] else []
    cur_avail_vals = [p["value"] for p in avail_series if p["value"] is not None]

    # ── Store activity: new stores per day (User/Store created_at is real) ──
    stores_by_day = await daily_series_from_model(
        db, Store, Store.created_at, start_day=start_day, end_day=today,
        extra_where=(Store.deleted_at.is_(None),),
    )
    prev_stores_by_day = await daily_series_from_model(
        db, Store, Store.created_at, start_day=prev_start_day, end_day=start_day - timedelta(days=1),
        extra_where=(Store.deleted_at.is_(None),),
    )
    # Exclude stores created today only if today is partial? No: label days explicitly;
    # include full days (today partial is labelled in definitions).
    store_new_series = [
        {"date": d.isoformat(), "value": int(stores_by_day.get(d.isoformat(), 0))}
        for d in all_days
    ]
    new_stores_cur = sum(v for k, v in stores_by_day.items())
    new_stores_prev = sum(v for k, v in prev_stores_by_day.items())

    # ── Category supply & demand (Interest created_at is historical demand) ──
    interest_by_day = await daily_series_from_model(
        db, Interest, Interest.created_at, start_day=start_day, end_day=today,
    )
    prev_interest_by_day = await daily_series_from_model(
        db, Interest, Interest.created_at, start_day=prev_start_day, end_day=start_day - timedelta(days=1),
    )
    cat_supply_top: dict[str, list[dict]] = {}
    if snap_map:
        totals: dict[str, int] = {}
        for r in snap_rows:
            for cat, c in ((r.category_json or {}).get("listings_by_category") or {}).items():
                totals[cat] = totals.get(cat, 0) + int(c or 0)
        top_cats = [c for c, _ in sorted(totals.items(), key=lambda kv: -kv[1])[:6]]
        for cat in top_cats:
            vals = {}
            for k, row in snap_map.items():
                cmap = (row.category_json or {}).get("listings_by_category") or {}
                vals[k] = int(cmap.get(cat, 0))
            cat_supply_top[cat] = build_point_series(day_keys, vals, snap_cov)

    # ── Order lifecycle: created / completed / cancelled+expired by day ──
    from api.domains.store_orders import lifecycle as lc

    def _to_date_key(raw) -> Optional[str]:
        if raw is None:
            return None
        if isinstance(raw, datetime):
            return raw.date().isoformat()
        if isinstance(raw, date):
            return raw.isoformat()
        return str(raw)[:10]

    async def _order_counts(col, extra=()):
        rows = (await db.execute(
            select(_day_expr(col).label("d_key"), func.count())
            .where(col >= start_dt, col < end_dt, *extra)
            .group_by("d_key")
        )).all()
        return {d.isoformat() if isinstance(d, date) and not isinstance(d, datetime) else str(d)[:10]: int(c) for d, c in rows if d is not None}

    orders_created = await _order_counts(StoreOrder.created_at)
    orders_completed = await _order_counts(StoreOrder.completed_at, (StoreOrder.completed_at.isnot(None),))
    # Count declines/cancellations/expiry from StoreOrderEvent.to_status (immutable event log).
    from api.models.store_order import StoreOrderEvent

    un_rows = (await db.execute(
        select(_day_expr(StoreOrderEvent.created_at).label("d_key"), func.count())
        .where(StoreOrderEvent.created_at >= start_dt, StoreOrderEvent.created_at < end_dt,
               StoreOrderEvent.to_status.in_((lc.CANCELLED, lc.EXPIRED, lc.DECLINED)))
        .group_by("d_key")
    )).all()
    orders_unsuccessful = {_to_date_key(d): int(c) for d, c in un_rows if d is not None}

    prev_c_rows = (await db.execute(
        select(_day_expr(StoreOrder.created_at).label("d_key"), func.count())
        .where(StoreOrder.created_at >= prev_start_dt, StoreOrder.created_at < start_dt)
        .group_by("d_key")
    )).all()
    prev_orders_created = {_to_date_key(d): int(c) for d, c in prev_c_rows if d is not None}

    # ── User retention: D1 retained of mature signup cohorts from UserActivityDay ──
    act_first = (await db.execute(select(func.min(UserActivityDay.activity_date)))).scalar()
    act_cov = act_first.isoformat() if act_first is not None else None
    reg_rows = (await db.execute(
        select(_day_expr(User.created_at).label("d_key"), func.count(User.id))
        .where(User.created_at >= start_dt - timedelta(days=2), User.created_at < end_dt,
               _not_guest(), or_(User.is_admin.is_(None), User.is_admin.is_(False)))
        .group_by("d_key")
    )).all()
    reg_by_day = {_to_date_key(d): int(c) for d, c in reg_rows if d is not None}

    act_rows = (await db.execute(
        select(UserActivityDay.user_id, UserActivityDay.activity_date)
        .where(UserActivityDay.activity_date >= start_day - timedelta(days=2),
               UserActivityDay.activity_date <= today)
    )).all()
    active_user_days: set[tuple[str, str]] = {(uid, ad.isoformat()) for uid, ad in act_rows}
    # Registration dates per user for D1 retention.
    u_rows = (await db.execute(
        select(User.id, User.created_at).where(
            User.created_at >= start_dt - timedelta(days=2), User.created_at < end_dt,
            _not_guest(), or_(User.is_admin.is_(None), User.is_admin.is_(False)),
        )
    )).all()
    d1_by_day_num: dict[str, int] = {}
    d1_by_day_den: dict[str, int] = {}
    for uid, created in u_rows:
        if created is None:
            continue
        cday = created.date()
        nday = cday + timedelta(days=1)
        if nday.isoformat() < (act_cov or "9999-12-31"):
            continue
        if datetime.combine(nday, datetime.min.time()) >= now:
            # Not mature yet: do not score.
            continue
        ck = cday.isoformat()
        d1_by_day_den[ck] = d1_by_day_den.get(ck, 0) + 1
        if (uid, nday.isoformat()) in active_user_days:
            d1_by_day_num[ck] = d1_by_day_num.get(ck, 0) + 1
    d1_series = []
    for dk in day_keys:
        if act_cov is None or dk < act_cov:
            d1_series.append({"date": dk, "value": None})
        elif dk in d1_by_day_den and d1_by_day_den[dk] > 0:
            d1_series.append({"date": dk, "value": round(d1_by_day_num.get(dk, 0) / d1_by_day_den[dk] * 100, 2)})
        else:
            d1_series.append({"date": dk, "value": None})

    # ── Financial expenditure: legacy platform_costs ledger split by estimated flag ──
    cost_rows = (await db.execute(
        select(_day_expr(PlatformCost.created_at).label("d_key"), PlatformCost.currency, PlatformCost.estimated,
               func.sum(PlatformCost.amount_minor))
        .where(PlatformCost.created_at >= start_dt, PlatformCost.created_at < end_dt)
        .group_by("d_key", PlatformCost.currency, PlatformCost.estimated)
    )).all()
    cost_currencies = sorted({str(cur or "KES") for _, cur, _, _ in cost_rows})
    cost_primary = cost_currencies[0] if len(cost_currencies) == 1 else ("KES" if "KES" in cost_currencies else None)
    exp_est_map: dict[str, int] = {}
    exp_actual_map: dict[str, int] = {}
    for raw_d, cur, est, total in cost_rows:
        if cost_primary is not None and str(cur or "KES") != cost_primary:
            continue
        dk = _to_date_key(raw_d)
        if dk is None:
            continue
        if est:
            exp_est_map[dk] = exp_est_map.get(dk, 0) + int(total or 0)
        else:
            exp_actual_map[dk] = exp_actual_map.get(dk, 0) + int(total or 0)
    exp_est_series = [{"date": dk, "value": exp_est_map.get(dk, 0)} for dk in day_keys]
    exp_actual_series = [{"date": dk, "value": exp_actual_map.get(dk, 0)} for dk in day_keys]
    cost_first = (await db.execute(select(func.min(PlatformCost.created_at)))).scalar()
    cost_cov = cost_first.date().isoformat() if cost_first else None
    exp_prev_est = int((await db.execute(
        select(func.coalesce(func.sum(PlatformCost.amount_minor), 0)).where(
            PlatformCost.created_at >= prev_start_dt, PlatformCost.created_at < start_dt,
            PlatformCost.estimated.is_(True),
            PlatformCost.currency == cost_primary if cost_primary else True,
        )
    )).scalar() or 0) if cost_cov and cost_cov <= prev_keys[-1] else None

    # ── Platform operational health from durable ops_samples (windowed buckets) ──
    samples, truncated = await load_samples(db, start_dt, end_dt)
    from api.core.operations import first_sample_at

    first_sample_dt = await first_sample_at(db)
    health_cov = first_sample_dt.date().isoformat() if first_sample_dt is not None else None
    health_avail_map: dict[str, list] = {dk: [] for dk in day_keys}
    for s in samples:
        dk = s.period_start.date().isoformat() if isinstance(s.period_start, datetime) else str(s.period_start)[:10]
        if dk in health_avail_map:
            health_avail_map[dk].append(s)
    health_series = []
    for dk in day_keys:
        bucket = health_avail_map.get(dk) or []
        if health_cov is None or dk < health_cov or not bucket:
            health_series.append({"date": dk, "value": None})
        else:
            agg = aggregate(bucket)
            err_pct = round(agg["server_errors"] / agg["requests"] * 100, 3) if agg["requests"] else 0.0
            health_series.append({"date": dk, "value": round(100.0 - err_pct, 3)})

    # User activity DAU series (also used by User intelligence).
    dau_rows = (await db.execute(
        select(UserActivityDay.activity_date, func.count(func.distinct(UserActivityDay.user_id)))
        .where(UserActivityDay.activity_date >= start_day, UserActivityDay.activity_date <= today)
        .group_by(UserActivityDay.activity_date)
    )).all()
    dau_map = {d.isoformat() if isinstance(d, date) else str(d)[:10]: int(c) for d, c in dau_rows}
    dau_series = build_point_series(day_keys, dau_map, act_cov)

    def _series_avg(series: list[dict], before_iso: Optional[str] = None, after_iso: Optional[str] = None):
        vals = []
        for p in series:
            if p["value"] is None:
                continue
            if before_iso and p["date"] >= before_iso:
                continue
            if after_iso and p["date"] < after_iso:
                continue
            vals.append(p["value"])
        return _avg(vals)

    comparisons = {
        "available_listings_avg": {"current": _avg(cur_avail_vals), "previous": _avg(prev_avail_vals)},
        "new_stores_sum": {"current": new_stores_cur, "previous": new_stores_prev},
        "category_contacts_sum": {"current": sum(interest_by_day.values()), "previous": sum(prev_interest_by_day.values())},
        "orders_created_sum": {"current": sum(orders_created.values()), "previous": sum(prev_orders_created.values())},
        "d1_retention_avg_pct": {"current": _series_avg(d1_series, after_iso=start_day.isoformat()), "previous": None},
        "estimated_expenditure_minor": {"current": sum(exp_est_map.values()), "previous": exp_prev_est},
        "availability_pct_avg": {"current": _series_avg(health_series, after_iso=start_day.isoformat()), "previous": None},
    }

    return {
        "generated_at": to_naive_utc(now).isoformat() + "Z",
        "days": days,
        "from": start_day.isoformat(),
        "to": today.isoformat(),
        "previous_from": prev_start_day.isoformat(),
        "previous_to": start_day.isoformat(),
        "series": [
            {
                "key": "listing_availability",
                "title": "Listing availability",
                "unit": "listings",
                "coverage_started_on": snap_cov,
                "source": "platform_daily_snapshots",
                "points": avail_series,
                "extra_series": [{
                    "key": "active_stores_snapshot",
                    "title": "Active stores (snapshot)",
                    "unit": "stores",
                    "coverage_started_on": snap_cov,
                    "points": active_store_series,
                }],
                "comparison": {"current_avg": comparisons["available_listings_avg"]["current"], "previous_avg": comparisons["available_listings_avg"]["previous"], "change_pct": _change(comparisons["available_listings_avg"]["current"], comparisons["available_listings_avg"]["previous"])},
                "note": "Snapshot values exist only for days when a snapshot was captured. Days before the first snapshot are null, never zero.",
            },
            {
                "key": "store_activity",
                "title": "Store activity",
                "unit": "new stores/day",
                "coverage_started_on": None,
                "source": "stores.created_at + platform_daily_snapshots",
                "points": store_new_series,
                "extra_series": [{
                    "key": "active_stores",
                    "title": "Active stores (snapshot)",
                    "unit": "stores",
                    "coverage_started_on": snap_cov,
                    "points": active_store_series,
                }],
                "comparison": {"current_sum": new_stores_cur, "previous_sum": new_stores_prev, "change_pct": _change(new_stores_cur, new_stores_prev)},
                "note": "New-store registrations come from store creation timestamps; active-store history comes from daily snapshots.",
            },
            {
                "key": "category_supply_demand",
                "title": "Category supply and demand",
                "unit": "contacts/day & supply",
                "coverage_started_on": None,
                "demand_coverage_started_on": None,
                "supply_coverage_started_on": snap_cov,
                "source": "interests.created_at + platform_daily_snapshots",
                "points": [{"date": dk, "value": int(interest_by_day.get(dk, 0))} for dk in day_keys],
                "extra_series": [
                    {"key": f"supply_{cat}", "title": f"Available supply: {cat}", "unit": "listings",
                     "coverage_started_on": snap_cov, "points": pts}
                    for cat, pts in cat_supply_top.items()
                ],
                "comparison": {"current_sum": sum(interest_by_day.values()), "previous_sum": sum(prev_interest_by_day.values()), "change_pct": _change(sum(interest_by_day.values()), sum(prev_interest_by_day.values()))},
                "note": "Demand is buyer contact intents recorded by day. Category supply is live supply only from snapshot capture onward (live listing state before then is not retained).",
            },
            {
                "key": "order_lifecycle",
                "title": "Order lifecycle performance",
                "unit": "orders/day",
                "coverage_started_on": None,
                "source": "store_orders + store_order_events",
                "points": [{"date": dk, "value": int(orders_created.get(dk, 0))} for dk in day_keys],
                "extra_series": [
                    {"key": "completed", "title": "Completed", "unit": "orders", "coverage_started_on": None,
                     "points": [{"date": dk, "value": int(orders_completed.get(dk, 0))} for dk in day_keys]},
                    {"key": "declined_cancelled_expired", "title": "Declined / cancelled / expired", "unit": "events",
                     "coverage_started_on": None,
                     "points": [{"date": dk, "value": int(orders_unsuccessful.get(dk, 0))} for dk in day_keys]},
                ],
                "comparison": {"current_sum": sum(orders_created.values()), "previous_sum": sum(prev_orders_created.values()), "change_pct": _change(sum(orders_created.values()), sum(prev_orders_created.values()))},
                "note": "Created and completed use order timestamps; declines/cancellations/expiry use immutable store order events.",
            },
            {
                "key": "user_retention",
                "title": "User retention (Day-1 of mature cohorts)",
                "unit": "percent",
                "coverage_started_on": act_cov,
                "source": "user_activity_days",
                "points": d1_series,
                "extra_series": [{
                    "key": "dau", "title": "Daily active users", "unit": "users", "coverage_started_on": act_cov,
                    "points": dau_series,
                }],
                "comparison": {"current_avg": comparisons["d1_retention_avg_pct"]["current"], "previous_avg": None, "change_pct": None},
                "note": "D1 retention is scored only for cohorts registered after activity tracking began whose next day has fully elapsed. Unmatured or pre-coverage days are null.",
            },
            {
                "key": "financial_expenditure",
                "title": "Financial expenditure (recorded cost ledger)",
                "unit": f"{cost_primary or 'currency'} minor units/day",
                "coverage_started_on": cost_cov,
                "source": "platform_costs",
                "points": exp_est_series,
                "extra_series": [{
                    "key": "recorded_non_estimated", "title": "Recorded non-estimated costs (legacy ledger)",
                    "unit": f"{cost_primary or 'currency'} minor units/day", "coverage_started_on": cost_cov,
                    "points": exp_actual_series,
                }],
                "currency": cost_primary,
                "currencies_present": cost_currencies,
                "comparison": {"current_sum": sum(exp_est_map.values()), "previous_sum": exp_prev_est, "change_pct": _change(sum(exp_est_map.values()), exp_prev_est) if exp_prev_est is not None else None},
                "note": "From the legacy platform_costs ledger using its estimated flag. Never combined with service_usage_events estimates (which overlap on SMS and AI). Today's partial day is included in points.",
            },
            {
                "key": "platform_health",
                "title": "Platform operational health (non-5xx share)",
                "unit": "percent",
                "coverage_started_on": health_cov,
                "source": "ops_samples",
                "truncated": truncated,
                "points": health_series,
                "extra_series": [],
                "comparison": {"current_avg": comparisons["availability_pct_avg"]["current"], "previous_avg": None, "change_pct": None},
                "note": "100 minus HTTP 5xx percentage from durable multi-worker ops_samples. Buckets with no sample are null, never 100%.",
            },
        ],
    }
