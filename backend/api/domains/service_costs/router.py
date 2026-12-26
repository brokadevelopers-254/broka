"""Administrative production-cost API for the BROKA dashboard.

Mounted at /admin/revenue/costs. Every route is backend-mediated - the
dashboard never talks to a provider, a database service account or an
internal table directly. Reads require ADMIN_SUMMARY; every write requires
MANAGE_COSTS, which only an administrator holds.

Reporting periods are half-open [from, to) everywhere, in naive UTC, and
every response names the period it describes. Amounts are integer minor
currency units; a cost that is not known is `null`, never 0.
"""
from __future__ import annotations

from datetime import datetime
from typing import Optional

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response
from pydantic import BaseModel, Field
from sqlalchemy import select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_security import AdminActor, require_actor_permission, require_user_permission
from api.core.timeutil import parse_iso_to_naive_utc
from api.core.audit import record_audit
from api.core.db_idempotency import execute_idempotent
from api.core.permissions import Permission, require_any_permission, require_permission
from api.domains.admin_governance.approvals import (
    ExecutionResult, approval_pending_body, register_approval_spec, stage_approval,
)
from api.models.service_cost import ServicePricing
from api.database import User, get_db
from api.domains.service_costs import service as costs
from api.models.service_cost import CostConfidence

router = APIRouter()


# ── Request contracts ───────────────────────────────────────────────────────

class CostEntryIn(BaseModel):
    service_key: str = Field(min_length=1, max_length=64)
    period_start: datetime
    period_end: datetime
    currency: str = Field(default="KES", min_length=3, max_length=8)
    actual_cost_minor: Optional[int] = Field(default=None, ge=0)
    estimated_cost_minor: Optional[int] = Field(default=None, ge=0)
    manually_entered_cost_minor: Optional[int] = Field(default=None, ge=0)
    notes: Optional[str] = Field(default=None, max_length=2000)
    invoice_reference: Optional[str] = Field(default=None, max_length=160)


class CostEntryPatch(BaseModel):
    actual_cost_minor: Optional[int] = Field(default=None, ge=0)
    estimated_cost_minor: Optional[int] = Field(default=None, ge=0)
    manually_entered_cost_minor: Optional[int] = Field(default=None, ge=0)
    currency: Optional[str] = Field(default=None, min_length=3, max_length=8)
    notes: Optional[str] = Field(default=None, max_length=2000)
    invoice_reference: Optional[str] = Field(default=None, max_length=160)
    reason: Optional[str] = Field(default=None, max_length=1000)
    clear_manual: bool = False


class PricingIn(BaseModel):
    service_key: str = Field(min_length=1, max_length=64)
    pricing_unit: str = Field(min_length=1, max_length=40)
    unit_price_minor: int = Field(ge=0)
    currency: str = Field(default="KES", min_length=3, max_length=8)
    effective_from: datetime
    effective_until: Optional[datetime] = None
    pricing_source: str = Field(min_length=1, max_length=160)
    confidence: str = CostConfidence.ESTIMATED
    reason: Optional[str] = Field(default=None, max_length=500)


class PricingPatch(BaseModel):
    unit_price_minor: Optional[int] = Field(default=None, ge=0)
    effective_until: Optional[datetime] = None
    pricing_source: Optional[str] = Field(default=None, max_length=160)
    confidence: Optional[str] = None
    reason: Optional[str] = Field(default=None, max_length=1000)


# ── Helpers ─────────────────────────────────────────────────────────────────

def _range(from_raw: Optional[str], to_raw: Optional[str]) -> tuple[datetime, datetime]:
    try:
        return costs.report_range(from_raw, to_raw)
    except costs.ValidationError as exc:
        raise HTTPException(status_code=422, detail=str(exc))


def _fail(exc: Exception) -> None:
    """Translate domain errors into the API's status codes, once."""
    if isinstance(exc, costs.ValidationError):
        raise HTTPException(status_code=422, detail=str(exc))
    if isinstance(exc, costs.ConflictError):
        raise HTTPException(status_code=409, detail=str(exc))
    if isinstance(exc, LookupError):
        raise HTTPException(status_code=404, detail=str(exc))
    raise exc


# ── Reads ───────────────────────────────────────────────────────────────────

@router.get("/services")
async def list_service_costs(
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    service_key: Optional[str] = Query(None, max_length=64),
    category: Optional[str] = Query(None, max_length=40),
    active_only: bool = Query(False),
    _admin: User = Depends(require_any_permission(Permission.VIEW_FINANCIAL_RECORDS, Permission.MANAGE_COSTS)),
    db: AsyncSession = Depends(get_db),
):
    """Every catalogued service with its usage and effective cost.

    Per service: usage quantity, successful quantity, failed quantity, the
    usage unit, actual / estimated / manually adjusted cost, the effective
    reporting cost, currency, cost source, confidence and the period.
    """
    start, end = _range(from_, to)
    try:
        return await costs.services_report(
            db,
            start=start,
            end=end,
            service_key=service_key,
            category=category,
            active_only=active_only,
        )
    except Exception as exc:  # noqa: BLE001 - mapped deliberately by _fail
        _fail(exc)


@router.get("/summary")
async def cost_summary(
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    _admin: User = Depends(require_any_permission(Permission.VIEW_FINANCIAL_RECORDS, Permission.MANAGE_COSTS)),
    db: AsyncSession = Depends(get_db),
):
    """Platform-wide production cost, separated by currency and source."""
    start, end = _range(from_, to)
    try:
        return await costs.costs_summary(db, start=start, end=end)
    except Exception as exc:  # noqa: BLE001
        _fail(exc)


@router.get("/usage")
async def list_usage(
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    service_key: Optional[str] = Query(None, max_length=64),
    status: Optional[str] = Query(None, max_length=16),
    limit: int = Query(200, ge=1, le=500),
    offset: int = Query(0, ge=0),
    _admin: User = Depends(require_any_permission(Permission.VIEW_FINANCIAL_RECORDS, Permission.MANAGE_COSTS)),
    db: AsyncSession = Depends(get_db),
):
    """Provider operations recorded in the period (most recent first)."""
    start, end = _range(from_, to)
    try:
        return await costs.list_usage_events(
            db,
            start=start,
            end=end,
            service_key=service_key,
            status=status,
            limit=limit,
            offset=offset,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)


@router.get("/entries")
async def list_cost_entries(
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    service_key: Optional[str] = Query(None, max_length=64),
    limit: int = Query(200, ge=1, le=500),
    offset: int = Query(0, ge=0),
    _admin: User = Depends(require_any_permission(Permission.VIEW_FINANCIAL_RECORDS, Permission.MANAGE_COSTS)),
    db: AsyncSession = Depends(get_db),
):
    """Invoice totals, manual amounts and billing-period estimates."""
    start, end = _range(from_, to)
    try:
        return await costs.list_entries(
            db, start=start, end=end, service_key=service_key,
            limit=limit, offset=offset,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)


@router.get("/adjustments")
async def list_cost_adjustments(
    from_: Optional[str] = Query(None, alias="from"),
    to: Optional[str] = Query(None),
    service_key: Optional[str] = Query(None, max_length=64),
    limit: int = Query(200, ge=1, le=500),
    offset: int = Query(0, ge=0),
    _admin: User = Depends(require_any_permission(Permission.VIEW_FINANCIAL_RECORDS, Permission.MANAGE_COSTS)),
    db: AsyncSession = Depends(get_db),
):
    """The audit history of manual cost overrides, newest first."""
    start, end = _range(from_, to)
    try:
        return await costs.list_adjustments(
            db, start=start, end=end, service_key=service_key,
            limit=limit, offset=offset,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)


@router.get("/pricing")
async def list_service_pricing(
    service_key: Optional[str] = Query(None, max_length=64),
    active_at: Optional[str] = Query(None),
    limit: int = Query(500, ge=1, le=500),
    offset: int = Query(0, ge=0),
    _admin: User = Depends(require_any_permission(Permission.VIEW_FINANCIAL_RECORDS, Permission.MANAGE_COSTS)),
    db: AsyncSession = Depends(get_db),
):
    """Effective-dated unit prices. Historical rows are never rewritten."""
    at = None
    if active_at:
        try:
            from api.core.timeutil import parse_iso_to_naive_utc

            at = parse_iso_to_naive_utc(active_at)
        except ValueError:
            raise HTTPException(status_code=422, detail="invalid active_at")
    try:
        return await costs.list_pricing(
            db, service_key=service_key, active_at=at,
            limit=limit, offset=offset,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)


# ── Writes ──────────────────────────────────────────────────────────────────

@router.post("/entries", status_code=201)
async def create_cost_entry(
    body: CostEntryIn,
    request: Request,
    response: Response,
    admin: User = Depends(require_user_permission(Permission.MANAGE_COSTS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    """Record a provider invoice total, a manual amount, or an estimate.

    Server-enforced transactional idempotency: requires `X-Idempotency-Key`.
    The idempotency row and the cost entry commit in ONE transaction, so a
    timeout/retry or a concurrent duplicate converges on one entry and
    replays the original HTTP 201 body. Same key + different body -> 409.
    Fresh re-authentication (password + MFA) and MANAGE_COSTS are required.
    """
    async def _create():
        try:
            result = await costs.create_cost_entry(
                db,
                admin_id=admin.id,
                service_key=body.service_key,
                period_start=body.period_start,
                period_end=body.period_end,
                currency=body.currency,
                actual_cost_minor=body.actual_cost_minor,
                estimated_cost_minor=body.estimated_cost_minor,
                manually_entered_cost_minor=body.manually_entered_cost_minor,
                notes=body.notes,
                invoice_reference=body.invoice_reference,
                commit=False,
            )
            return result, str(result["entry"]["id"])
        except Exception as exc:  # noqa: BLE001
            _fail(exc)
            raise

    try:
        outcome = await execute_idempotent(
            db,
            scope="service_costs:create_entry",
            actor_id=admin.id,
            key=request.headers.get("x-idempotency-key"),
            payload=body.model_dump(mode="json"),
            default_status=201,
            fn=_create,
        )
    except HTTPException:
        raise
    except Exception as exc:  # noqa: BLE001
        _fail(exc)
        raise
    response.status_code = outcome.status_code
    if outcome.replayed:
        response.headers["X-Idempotent-Replay"] = "true"
    return outcome.body


def _pricing_snapshot(row: ServicePricing) -> dict:
    return {
        "id": row.id, "service_id": row.service_id, "pricing_unit": row.pricing_unit,
        "unit_price_minor": row.unit_price_minor, "currency": row.currency,
        "effective_from": row.effective_from.isoformat() if row.effective_from else None,
        "effective_until": row.effective_until.isoformat() if row.effective_until else None,
        "pricing_source": row.pricing_source, "confidence": row.cost_confidence,
    }


@register_approval_spec("finance.cost_adjust", Permission.MANAGE_COSTS, target_type="service_cost_entry")
async def _exec_cost_adjust(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    initiator = payload.get("_initiator_id") or actor.user_id
    entry_id = int(payload["entry_id"])
    try:
        # Read before-state directly (no mutation):
        from api.models.service_cost import ServiceCostEntry
        row = (await db.execute(select(ServiceCostEntry).where(ServiceCostEntry.id == entry_id))).scalar_one_or_none()
        if row is None:
            raise LookupError("cost entry not found")
        before = {
            "id": row.id, "actual_cost_minor": row.actual_cost_minor,
            "estimated_cost_minor": row.estimated_cost_minor,
            "manually_entered_cost_minor": row.manually_entered_cost_minor,
            "currency": row.currency, "notes": row.notes,
            "invoice_reference": row.invoice_reference,
        }
        result = await costs.update_cost_entry(
            db,
            admin_id=initiator,
            entry_id=entry_id,
            actual_cost_minor=payload.get("actual_cost_minor"),
            estimated_cost_minor=payload.get("estimated_cost_minor"),
            manually_entered_cost_minor=payload.get("manually_entered_cost_minor"),
            currency=payload.get("currency"),
            notes=payload.get("notes"),
            invoice_reference=payload.get("invoice_reference"),
            reason=reason,
            clear_manual=bool(payload.get("clear_manual", False)),
            commit=False,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)
        raise
    after = result["entry"]
    await record_audit(
        db, actor.user_id, "service_cost_adjustment_approved", "service_cost_entry", str(entry_id),
        detail=f"Approved production cost adjustment initiated by {initiator}: {reason}",
        ip_address=ip or None, before=before, after={"entry": after},
    )
    return ExecutionResult(result=result, previous_state=before, resulting_state={"entry": after})


@register_approval_spec("finance.pricing_create", Permission.MANAGE_COSTS, target_type="service_pricing")
async def _exec_pricing_create(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    initiator = payload.get("_initiator_id") or actor.user_id
    try:
        result = await costs.create_pricing(
            db,
            admin_id=initiator,
            service_key=payload["service_key"],
            pricing_unit=payload["pricing_unit"],
            unit_price_minor=int(payload["unit_price_minor"]),
            currency=payload.get("currency", "KES"),
            effective_from=parse_iso_to_naive_utc(payload["effective_from"]) if isinstance(payload["effective_from"], str) else payload["effective_from"],
            effective_until=(parse_iso_to_naive_utc(payload["effective_until"]) if isinstance(payload.get("effective_until"), str) else payload.get("effective_until")),
            pricing_source=payload["pricing_source"],
            confidence=payload.get("confidence") or CostConfidence.ESTIMATED,
            commit=False,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)
        raise
    await record_audit(
        db, actor.user_id, "service_pricing_create_approved", "service_pricing", str(result["pricing"]["id"]),
        detail=f"Approved new service pricing by {initiator}: {reason}", ip_address=ip or None,
        after=result["pricing"],
    )
    return ExecutionResult(result=result, previous_state={"exists": False}, resulting_state={"pricing": result["pricing"]})


@register_approval_spec("finance.pricing_update", Permission.MANAGE_COSTS, target_type="service_pricing")
async def _exec_pricing_update(db: AsyncSession, payload: dict, actor: AdminActor, reason: str, ip: str) -> ExecutionResult:
    initiator = payload.get("_initiator_id") or actor.user_id
    pricing_id = int(payload["pricing_id"])
    prow = (await db.execute(select(ServicePricing).where(ServicePricing.id == pricing_id))).scalar_one_or_none()
    if prow is None:
        raise HTTPException(status_code=404, detail="pricing row not found")
    before = _pricing_snapshot(prow)
    try:
        result = await costs.update_pricing(
            db,
            admin_id=initiator,
            pricing_id=pricing_id,
            unit_price_minor=payload.get("unit_price_minor"),
            effective_until=(parse_iso_to_naive_utc(payload["effective_until"]) if isinstance(payload.get("effective_until"), str) and payload.get("effective_until") else payload.get("effective_until")),
            pricing_source=payload.get("pricing_source"),
            confidence=payload.get("confidence"),
            reason=reason,
            commit=False,
        )
    except Exception as exc:  # noqa: BLE001
        _fail(exc)
        raise
    await record_audit(
        db, actor.user_id, "service_pricing_update_approved", "service_pricing", str(pricing_id),
        detail=f"Approved service pricing change by {initiator}: {reason}", ip_address=ip or None,
        before=before, after=result["pricing"],
    )
    return ExecutionResult(result=result, previous_state=before, resulting_state={"pricing": result["pricing"]})


@router.patch("/entries/{entry_id}")
async def update_cost_entry(
    entry_id: int,
    body: CostEntryPatch,
    response: Response,
    actor: AdminActor = Depends(require_actor_permission(Permission.MANAGE_COSTS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    """Production cost adjustment: staged for two-person approval (HTTP 202)."""
    reason = (body.reason or "").strip()
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="A written reason (at least 3 characters) is required to adjust a production cost.")
    from api.models.service_cost import ServiceCostEntry
    exists_row = (await db.execute(select(ServiceCostEntry.id).where(ServiceCostEntry.id == entry_id))).scalar_one_or_none()
    if exists_row is None:
        raise HTTPException(status_code=404, detail="cost entry not found")
    payload = body.model_dump(mode="json", exclude={"reason"})
    payload["entry_id"] = entry_id
    row = await stage_approval(
        db, action_type="finance.cost_adjust", target_id=str(entry_id),
        payload=payload, reason=reason, actor=actor,
    )
    await db.commit()
    response.status_code = 202
    return approval_pending_body(row)


@router.post("/pricing", status_code=201)
async def create_service_pricing(
    body: PricingIn,
    response: Response,
    actor: AdminActor = Depends(require_actor_permission(Permission.MANAGE_COSTS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    """Financial configuration change: staged for two-person approval (HTTP 202).

    Execution on approval closes the previous open price at effective_from
    and inserts the new dated row atomically with the approval record.
    """
    from api.core.timeutil import to_naive_utc
    from api.models.service_cost import ServiceCatalog
    svc_row = (await db.execute(
        select(ServiceCatalog).where(ServiceCatalog.service_key == body.service_key)
    )).scalar_one_or_none()
    if svc_row is None:
        raise HTTPException(status_code=422, detail=f"unknown service {body.service_key!r}")
    start_dt = to_naive_utc(body.effective_from)
    dup = (await db.execute(
        select(ServicePricing.id).where(
            ServicePricing.service_id == svc_row.id,
            ServicePricing.effective_from == start_dt,
        )
    )).scalar_one_or_none()
    if dup is not None:
        raise HTTPException(status_code=409, detail="a price with this effective_from already exists for the service")
    reason = (body.reason or "").strip() or (
        f"Set {body.service_key} unit price to {body.unit_price_minor} {body.currency} ({body.pricing_unit})"
    )
    payload = body.model_dump(mode="json", exclude={"reason"})
    row = await stage_approval(
        db, action_type="finance.pricing_create", target_id=body.service_key,
        payload=payload, reason=reason, actor=actor,
    )
    await db.commit()
    response.status_code = 202
    return approval_pending_body(row)


@router.patch("/pricing/{pricing_id}")
async def update_service_pricing(
    pricing_id: int,
    body: PricingPatch,
    response: Response,
    actor: AdminActor = Depends(require_actor_permission(Permission.MANAGE_COSTS, reauth=True)),
    db: AsyncSession = Depends(get_db),
):
    """Financial configuration change: staged for two-person approval (HTTP 202)."""
    reason = (body.reason or "").strip()
    if len(reason) < 3:
        raise HTTPException(status_code=422, detail="A written reason (at least 3 characters) is required to change service pricing.")
    prow = (await db.execute(select(ServicePricing).where(ServicePricing.id == pricing_id))).scalar_one_or_none()
    if prow is None:
        raise HTTPException(status_code=404, detail="pricing row not found")
    if body.unit_price_minor is not None and prow.effective_from <= costs.utcnow():
        raise HTTPException(
            status_code=409,
            detail="a price already in force cannot be edited; create a new price with a later effective_from instead",
        )
    payload = body.model_dump(mode="json", exclude={"reason"})
    payload["pricing_id"] = pricing_id
    row = await stage_approval(
        db, action_type="finance.pricing_update", target_id=str(pricing_id),
        payload=payload, reason=reason, actor=actor,
    )
    await db.commit()
    response.status_code = 202
    return approval_pending_body(row)
