"""Phase 4 consolidated intelligence, integration/job monitoring, delivery
monitoring and snapshot capture endpoints.

Permission model (matches existing admin surfaces):
- Read endpoints require ADMIN_SUMMARY (plus MFA-verified admin session via
  require_permission's admin capability loader); financial figures that belong
  to VIEW_FINANCIAL_RECORDS (recognised revenue and ledger reconciliation) are
  additionally gated and returned as explicitly unavailable when the caller
  lacks that permission — never leaked.
- Snapshot capture (idempotent daily upsert) requires MANAGE_USERS and writes
  an audit row. All other GET routes here are strictly read-only.
"""
from __future__ import annotations

from datetime import datetime

from fastapi import APIRouter, Depends, Query, Request
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.analytics_snapshots import historical_analytics, upsert_snapshot
from api.core.audit import record_audit
from api.core.client_ip import client_ip_or_none
from api.core.integration_health import (
    build_delivery_summary,
    build_jobs_report,
    probe_integrations,
)
from api.core.intelligence_workspace import build_intelligence_workspace
from api.core.permissions import Permission, _has_admin_capability, require_permission
from api.database import User, get_db

router = APIRouter()


@router.get("/intelligence/workspace")
async def intelligence_workspace(
    days: int = Query(30, ge=7, le=180),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Six consolidated analytical dimensions (A–F) with previous-window comparisons."""
    # Run external integration probes BEFORE any DB session queries so no DB
    # transaction is held open while external provider HTTP requests run.
    integration_snapshot = await probe_integrations(fresh=False)
    can_fin = await _has_admin_capability(db, admin, Permission.VIEW_FINANCIAL_RECORDS.value)
    return await build_intelligence_workspace(
        db, days=days, can_view_financial=can_fin, integration_snapshot=integration_snapshot
    )


@router.get("/intelligence/historical")
async def intelligence_historical(
    days: int = Query(30, ge=7, le=180),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Seven historical dimensions with explicit coverage_started_on labels.

    Values before coverage exist are null — never invented zeros.
    """
    return await historical_analytics(db, days=days)


@router.post("/intelligence/snapshots/capture")
async def capture_platform_snapshot(
    request: Request,
    admin: User = Depends(require_permission(Permission.MANAGE_USERS)),
    db: AsyncSession = Depends(get_db),
):
    """Capture (idempotent upsert of) today's UTC platform daily snapshot."""
    out = await upsert_snapshot(db, source="manual")
    await record_audit(
        db, admin.id, "admin_platform_snapshot_captured", "platform_daily_snapshot", out["snapshot_date"],
        detail=(
            f"users={out['total_users']} stores={out['active_stores']} "
            f"active_listings={out['active_listings']} available_listings={out['available_listings']}"
        ),
        ip_address=client_ip_or_none(request),
    )
    await db.commit()
    return out


@router.get("/health/integrations")
async def integrations_health(
    fresh: bool = Query(False),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
):
    """Real read-only health checks for database, Redis, SMS, email, push and Zeno AI providers."""
    return await probe_integrations(fresh=fresh)


@router.get("/operations/jobs")
async def operations_jobs(
    window_hours: int = Query(24, ge=1, le=336),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Background loops, scheduled tasks, queues, payment processes and ARQ Redis backlog."""
    from api.core.alert_evaluator import probe_redis_state

    redis_state = await probe_redis_state()
    return await build_jobs_report(db, window_hours=window_hours, redis_state=redis_state)


@router.get("/delivery/summary")
async def delivery_summary(
    days: int = Query(7, ge=1, le=90),
    admin: User = Depends(require_permission(Permission.ADMIN_SUMMARY)),
    db: AsyncSession = Depends(get_db),
):
    """Cross-channel notification delivery evidence (acceptance kept separate from delivery/read)."""
    _ = datetime  # imported datetime kept available for callers
    return await build_delivery_summary(db, days=days)
