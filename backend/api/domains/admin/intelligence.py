"""Admin intelligence and founder reports.

Reads (every /intelligence route, the report archive, previews) need
ADMIN_SUMMARY, the dashboard's read permission. Generating a report writes
only an admin_reports row and an audit row, so it needs the same
permission; it changes no marketplace or money state.

The figures and their definitions live in api/core/intelligence.py; the
advice in api/core/insights.py; reports in api/core/admin_reports.py.
"""
from __future__ import annotations

import json
from datetime import datetime, timedelta
from typing import Literal, Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, Field
from sqlalchemy import desc, func, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core import admin_reports, intelligence, market_intel, market_models
from api.core.audit import record_audit
from api.core.client_ip import client_ip_or_none
from api.core.config import settings
from api.core.insights import build_insights, severity_counts
from api.core.permissions import Permission, require_permission
from api.core.timeutil import parse_iso_to_naive_utc
from api.database import User, get_db
from api.models.admin_report import REPORT_KINDS, AdminReport

router = APIRouter()

def _parse(raw: Optional[str], label: str) -> Optional[datetime]:
    if raw is None or not raw.strip():
        return None
    try:
        return parse_iso_to_naive_utc(raw)
    except ValueError:
        raise HTTPException(status_code=422, detail=f"{label} must be an ISO-8601 date or time")


# ── Intelligence ──────────────────────────────────────────────────────────────

@router.get("/intelligence/pulse")
async def intelligence_pulse(
    window_days: int = Query(7, ge=1, le=90),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """The period's growth, liquidity, responsiveness, trust and money
    against the period before, plus Day-30 targets and break-even."""
    return await intelligence.pulse(db, window_days=window_days)


@router.get("/intelligence/insights")
async def intelligence_insights(
    window_days: int = Query(7, ge=1, le=90),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    now = datetime.utcnow()
    start = now - timedelta(days=window_days)
    pulse = await intelligence.pulse_between(db, start, now, now=now)
    categories = await intelligence.categories_between(
        db, now - timedelta(days=max(window_days, 30)), now, now=now)
    sellers = await intelligence.sellers_overview(db, now=now, limit=10)
    insights = build_insights(pulse=pulse, categories=categories, sellers=sellers)
    return {
        "generated_at": intelligence.iso(now),
        "window_days": window_days,
        "insights": insights,
        "counts": severity_counts(insights),
    }


@router.get("/intelligence/categories")
async def intelligence_categories(
    window_days: int = Query(30, ge=7, le=180),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await intelligence.categories(db, window_days=window_days)


@router.get("/intelligence/geography")
async def intelligence_geography(
    window_days: int = Query(30, ge=7, le=180),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await intelligence.geography(db, window_days=window_days)


@router.get("/intelligence/funnel")
async def intelligence_funnel(
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Sign-ups in [from, to) - by default the last 90 days - followed through
    the seller and buyer journeys to today."""
    end = _parse(to, "to") or datetime.utcnow()
    start = _parse(from_, "from") or end - timedelta(days=90)
    if start >= end:
        raise HTTPException(status_code=422, detail="from must be before to")
    if end - start > timedelta(days=366):
        raise HTTPException(status_code=422, detail="the range may be at most 366 days")
    return await intelligence.funnel(db, start=start, end=end)


@router.get("/intelligence/cohorts")
async def intelligence_cohorts(
    weeks: int = Query(8, ge=2, le=12),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await intelligence.cohorts(db, weeks=weeks)


@router.get("/intelligence/sellers")
async def intelligence_sellers(
    limit: int = Query(20, ge=1, le=100),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await intelligence.sellers_overview(db, limit=limit)


# ── Listing and marketplace intelligence ─────────────────────────────────────
# Figures live in api/core/market_intel.py (rankings, listing detail,
# performance) and api/core/market_models.py (anomalies, forecasts, models).
# All reads; the scan only writes deduplicated admin alerts and an audit row.

MAX_MARKET_RANGE_DAYS = 90


def _market_range(from_raw: Optional[str], to_raw: Optional[str]) -> tuple[Optional[datetime], Optional[datetime]]:
    """A custom [from, to) range, or (None, None) to use window_days.

    The end is held at now: a range reaching into the future would count a
    buyer's wait for a reply up to a moment that has not happened."""
    start, end = _parse(from_raw, "from"), _parse(to_raw, "to")
    if start is None and end is None:
        return None, None
    if start is None or end is None:
        raise HTTPException(status_code=422, detail="from and to must be given together")
    end = min(end, datetime.utcnow())
    if end <= start:
        raise HTTPException(status_code=422, detail="to must be after from, and from must be in the past")
    if end - start > timedelta(days=MAX_MARKET_RANGE_DAYS):
        raise HTTPException(status_code=422, detail=f"a custom range is at most {MAX_MARKET_RANGE_DAYS} days")
    return start, end


@router.get("/intelligence/market/overview")
async def market_overview(
    window_days: int = Query(7, ge=1, le=90),
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Window-level marketplace KPIs: live supply, new listings, deals, GMV, disputes, and stores."""
    from api.database import Deal, DealStatus, Listing, ListingStatus
    from api.models.dispute import DisputeCase
    from api.models.store import Store

    now = datetime.utcnow()
    start, end = _market_range(from_, to)
    if start is None or end is None:
        end = now
        start = now - timedelta(days=window_days)
    days = max(1, int((end - start).total_seconds() // 86400) or 1)

    live_listings = int((await db.execute(
        select(func.count(Listing.id)).where(Listing.status == ListingStatus.active)
    )).scalar() or 0)

    new_listings = int((await db.execute(
        select(func.count(Listing.id)).where(Listing.created_at >= start, Listing.created_at < end)
    )).scalar() or 0)

    deal_rows = (await db.execute(
        select(Deal.agreed_price, Deal.status).where(Deal.created_at >= start, Deal.created_at < end)
    )).all()

    deals_agreed = 0
    deals_completed = 0
    gmv_kes = 0.0
    for price, status in deal_rows:
        st = getattr(status, "value", status)
        if st not in ("negotiating", "cancelled", None):
            deals_agreed += 1
            gmv_kes += float(price or 0)
        if st == DealStatus.released.value:
            deals_completed += 1

    disputes_opened = int((await db.execute(
        select(func.count(DisputeCase.id)).where(DisputeCase.created_at >= start, DisputeCase.created_at < end)
    )).scalar() or 0)

    active_stores = int((await db.execute(
        select(func.count(Store.id)).where(Store.deleted_at.is_(None))
    )).scalar() or 0)

    return {
        "window": {
            "start": intelligence.iso(start),
            "end": intelligence.iso(end),
            "days": days,
        },
        "live_listings": live_listings,
        "new_listings": new_listings,
        "deals_agreed": deals_agreed,
        "deals_completed": deals_completed,
        "gmv_kes": round(gmv_kes, 2),
        "avg_deal_kes": round(gmv_kes / deals_agreed, 2) if deals_agreed > 0 else None,
        "disputes_opened": disputes_opened,
        "active_stores": active_stores,
        "generated_at": intelligence.iso(now),
    }


@router.get("/intelligence/market/rankings")
async def market_rankings(
    window_days: int = Query(7, ge=1, le=90),
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    limit: int = Query(10, ge=1, le=50),
    category: Optional[str] = Query(None, max_length=100),
    county: Optional[str] = Query(None, max_length=100),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    start, end = _market_range(from_, to)
    return await market_intel.rankings(db, window_days=window_days, limit=limit, category=category,
                                       county=county, start=start, end=end)


@router.get("/intelligence/market/demand")
async def market_demand(
    window_days: int = Query(30, ge=7, le=180),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Demand and supply by category and county against the window before."""
    return await market_intel.demand(db, window_days=window_days)


@router.get("/intelligence/market/listings/{listing_id}")
async def market_listing_detail(
    listing_id: str,
    window_days: int = Query(30, ge=1, le=90),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    detail = await market_intel.listing_detail(db, listing_id, window_days=window_days)
    if detail is None:
        raise HTTPException(status_code=404, detail="Listing not found")
    return detail


@router.get("/intelligence/market/performance")
async def market_performance(
    window_days: int = Query(30, ge=1, le=90),
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    limit: int = Query(10, ge=1, le=50),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    start, end = _market_range(from_, to)
    return await market_intel.performance(db, window_days=window_days, limit=limit, start=start, end=end)


@router.get("/intelligence/market/anomalies")
async def market_anomalies(
    weeks: int = Query(6, ge=4, le=12),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await market_models.detect(db, weeks=weeks)


@router.post("/intelligence/market/anomalies/scan")
async def market_anomalies_scan(
    request: Request,
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Raise one deduplicated alert per anomaly. Never changes an account."""
    outcome = await market_models.scan_and_alert(db)
    await record_audit(
        db, admin.id, "market_anomaly_scan", "analytics", "anomalies",
        detail=json.dumps(outcome, separators=(",", ":")),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return outcome


@router.get("/intelligence/market/models")
async def market_models_report(
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    return await market_models.models(db)


# ── Reports ───────────────────────────────────────────────────────────────────

class ReportGenerateIn(BaseModel):
    kind: Literal["daily", "weekly", "monthly"]
    # A local date (YYYY-MM-DD) inside the period to regenerate. Omitted:
    # the most recent period that has closed.
    period_date: Optional[str] = Field(default=None, max_length=10)


@router.get("/reports")
async def list_reports(
    kind: Optional[str] = Query(None),
    limit: int = Query(20, ge=1, le=100),
    offset: int = Query(0, ge=0),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    conditions = []
    if kind is not None:
        if kind not in REPORT_KINDS:
            raise HTTPException(status_code=422, detail=f"kind must be one of {', '.join(REPORT_KINDS)}")
        conditions.append(AdminReport.kind == kind)
    total = int((await db.execute(
        select(func.count(AdminReport.id)).where(*conditions))).scalar() or 0)
    rows = (await db.execute(
        select(AdminReport).where(*conditions)
        .order_by(desc(AdminReport.period_start), desc(AdminReport.generated_at), AdminReport.kind)
        .limit(limit).offset(offset)
    )).scalars().all()
    return {
        "items": [admin_reports.report_meta(row) for row in rows],
        "total": total, "limit": limit, "offset": offset,
        "generated_at": intelligence.iso(datetime.utcnow()),
        "schedule": {
            "enabled": settings.admin_reports_enabled,
            "timezone": admin_reports.tz_label(),
            "kinds": list(REPORT_KINDS),
        },
    }


# Registered before /reports/{report_id}: a path parameter would otherwise
# swallow "preview".
@router.get("/reports/preview")
async def preview_report(
    kind: str = Query("weekly"),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """The period in progress, to date. Computed, never stored: a week that
    has not ended must not take the place of its finished report."""
    if kind not in REPORT_KINDS:
        raise HTTPException(status_code=422, detail=f"kind must be one of {', '.join(REPORT_KINDS)}")
    now = datetime.utcnow()
    start, end = admin_reports.period_bounds(kind, now=now, which="current")
    payload = await admin_reports.build_report(db, kind=kind, start=start, end=end, now=now)
    return {
        "id": None,
        "kind": kind,
        "title": payload["title"],
        "headline": payload["headline"],
        "period_start": intelligence.iso(start),
        "period_end": intelligence.iso(end),
        "period_label": payload["period"]["label"],
        "generated_at": payload["generated_at"],
        "generated_by": admin.id,
        "insight_counts": payload["insight_counts"],
        "stored": False,
        "payload": payload,
        "markdown": admin_reports.render_markdown(payload),
    }


@router.post("/reports/generate")
async def generate_report(
    body: ReportGenerateIn,
    request: Request,
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Build (or rebuild) the report for one closed period and store it."""
    now = datetime.utcnow()
    if body.period_date:
        try:
            local_day = datetime.strptime(body.period_date, "%Y-%m-%d")
        except ValueError:
            raise HTTPException(status_code=422, detail="period_date must be YYYY-MM-DD")
        # Local noon of that day, as UTC, sits safely inside its period.
        anchor = local_day + timedelta(hours=12) - timedelta(hours=settings.report_tz_offset_hours)
        start, end = admin_reports.period_bounds(body.kind, now=now, anchor=anchor)
    else:
        start, end = admin_reports.period_bounds(body.kind, now=now, which="previous")
    if end > now:
        raise HTTPException(
            status_code=422,
            detail="That period has not finished yet; open the live preview instead.")
    row, created = await admin_reports.save_report(
        db, kind=body.kind, start=start, end=end, generated_by=admin.id, now=now, replace=True)
    await record_audit(
        db, admin.id, "admin_report_generated", "admin_report", row.id,
        detail=json.dumps({"kind": row.kind, "period_start": intelligence.iso(row.period_start),
                           "created": created}, separators=(",", ":")),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return admin_reports.report_detail(row)


@router.get("/reports/{report_id}")
async def get_report(
    report_id: str,
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    row = (await db.execute(
        select(AdminReport).where(AdminReport.id == report_id))).scalar_one_or_none()
    if row is None:
        raise HTTPException(status_code=404, detail="Report not found")
    return admin_reports.report_detail(row)


__all__ = ["router"]
