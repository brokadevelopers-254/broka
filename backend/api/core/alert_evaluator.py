"""Operational alert evaluator (Phase 4, spec 4.6).

Evaluates ten platform signal families on durable sources:
  - ops_samples aggregates (multi-worker — never process-local counters),
  - notification_deliveries and service_usage_events ledgers,
  - AuditLog authentication failures and FraudEvent flags,
  - store_orders / store_order_events, and a real Redis PING/ZCARD probe.

Network probes (Redis PING) run BEFORE any DB session is opened. Rules with
insufficient telemetry return `insufficient_data` and neither raise nor
auto-resolve alerts. Rules distinguish `fire` and `clear` thresholds so values
in the hysteresis band between them do not flap an existing alert open/closed.
"""
from __future__ import annotations

import asyncio
import logging
from datetime import datetime, timedelta
from typing import Any, Optional

from sqlalchemy import case, func, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.admin_alerts import create_alert, resolve_by_ref
from api.database import AsyncSessionLocal, AuditLog, FraudEvent
from api.models.admin_alert import AlertSeverity

_log = logging.getLogger(__name__)

SOURCE = "alert_evaluator"

AUTH_FAILURE_ACTIONS = (
    "admin_mfa_verify_failed",
    "admin_mfa_enroll_failed",
    "admin_mfa_lockout",
    "admin_login_failed",
    "login_failed",
    "auth_login_failed",
)


async def probe_redis_state() -> dict:
    """Real Redis PING + ARQ queue depth (ZCARD arq:queue). No secrets in output."""
    from api.core.config import settings

    if not settings.redis_enabled:
        return {"enabled": False, "ok": None, "latency_ms": None, "arq_backlog": None, "error_type": None}
    import time

    client = None
    try:
        import redis.asyncio as aioredis

        client = aioredis.from_url(
            settings.redis_url, socket_connect_timeout=1.5, socket_timeout=1.5, decode_responses=True
        )
        t0 = time.monotonic()
        pong = await asyncio.wait_for(client.ping(), timeout=3.0)
        arq = await asyncio.wait_for(client.zcard("arq:queue"), timeout=2.0)
        latency = round((time.monotonic() - t0) * 1000, 1)
        return {
            "enabled": True,
            "ok": bool(pong),
            "latency_ms": latency if pong else None,
            "arq_backlog": int(arq) if arq is not None else 0,
            "error_type": None if pong else "NonPongReply",
        }
    except Exception as exc:  # noqa: BLE001 - only exception class is surfaced
        return {
            "enabled": True,
            "ok": False,
            "latency_ms": None,
            "arq_backlog": None,
            "error_type": type(exc).__name__,
        }
    finally:
        if client is not None:
            try:
                await client.aclose()
            except Exception:  # noqa: BLE001
                pass


def _rule(
    key: str, kind: str, dedup_key: str, *, fire: Optional[bool], clear: bool,
    severity: str = AlertSeverity.MEDIUM, title: str = "", body: str = "",
    href: Optional[str] = "/operations", meta: Optional[dict] = None, clear_note: str = "",
) -> dict:
    return {
        "key": key, "kind": kind, "dedup_key": dedup_key,
        "fire": fire, "clear": clear, "severity": severity,
        "title": title, "body": body, "href": href,
        "meta": meta or {}, "clear_note": clear_note,
    }


async def _build_rules(db: AsyncSession, now: datetime, redis_state: dict) -> list[dict]:
    from api.core.config import settings
    from api.domains.store_orders import lifecycle as lc
    from api.models.notification import NotificationDelivery
    from api.models.service_cost import ServiceCatalog, ServiceUsageEvent
    from api.models.store_order import StoreOrder
    from api.models.ops_sample import OpsSample

    rules: list[dict] = []
    one_hour_ago = now - timedelta(hours=1)
    fifteen_min_ago = now - timedelta(minutes=15)
    day_ago = now - timedelta(hours=24)
    two_days_ago = now - timedelta(hours=48)

    # Load recent ops_samples once (1 hour) — durable multi-worker source.
    ops_rows = list((await db.execute(
        select(OpsSample).where(OpsSample.period_start >= one_hour_ago)
    )).scalars().all())

    # 1. Repeated API failures (5xx rate from ops_samples).
    if not ops_rows:
        rules.append(_rule(
            "api_failures", "ops_api_failures", "ops_api_failures:1h",
            fire=None, clear=False, meta={"samples": 0},
            title="Repeated API failures", clear_note="insufficient ops_samples",
        ))
    else:
        req = sum(int(s.requests or 0) for s in ops_rows)
        err = sum(int(s.server_errors or 0) for s in ops_rows)
        rate = (err / req) if req > 0 else 0.0
        fire = (req >= 50 and err >= 5 and rate >= 0.05)
        clear = (err == 0 or (req >= 20 and rate < 0.03))
        sev = AlertSeverity.CRITICAL if (rate >= 0.15 and err >= 10) else AlertSeverity.HIGH
        rules.append(_rule(
            "api_failures", "ops_api_failures", "ops_api_failures:1h",
            fire=fire, clear=clear, severity=sev,
            title=f"API 5xx error rate elevated ({rate * 100:.1f}% over 1h)",
            body=f"{err} server errors across {req} requests in the last 60 minutes (ops_samples, all workers). Threshold: ≥5% with ≥50 requests; clears below 3%.",
            href="/operations",
            meta={"window_minutes": 60, "requests": req, "server_errors": err, "error_rate_pct": round(rate * 100, 2), "threshold_pct": 5.0, "clear_below_pct": 3.0},
            clear_note="API 5xx rate returned below the 3% recovery threshold.",
        ))

    # 2. Database connection problems.
    if not ops_rows:
        rules.append(_rule(
            "db_connection_problems", "ops_db_connections", "ops_db_connections:1h",
            fire=None, clear=False, meta={"samples": 0},
        ))
    else:
        timeouts = sats = unavail = 0
        for s in ops_rows:
            for k, v in (s.counters or {}).items():
                if not isinstance(v, (int, float)):
                    continue
                if k == "db.connection_timeouts":
                    timeouts += int(v)
                elif k == "db.saturations":
                    sats += int(v)
                elif k.startswith("db.unavailable."):
                    unavail += int(v)
        fire = unavail >= 3 or timeouts >= 3 or sats >= 20
        clear = unavail == 0 and timeouts == 0 and sats < 5
        rules.append(_rule(
            "db_connection_problems", "ops_db_connections", "ops_db_connections:1h",
            fire=fire, clear=clear, severity=AlertSeverity.CRITICAL if unavail >= 3 else AlertSeverity.HIGH,
            title="Database connection pool stress or unavailable database",
            body=f"Last 60m across workers: {timeouts} connection timeouts, {sats} pool saturations, {unavail} database-unavailable rejections. Clears at 0 timeouts/unavailable and <5 saturations.",
            href="/operations",
            meta={"connection_timeouts": timeouts, "saturations": sats, "unavailable": unavail},
            clear_note="Database connection timeouts and unavailability returned to zero.",
        ))

    # 3. Redis outage (real PING probe; only when Redis is configured).
    if not redis_state["enabled"] or redis_state["ok"] is None:
        rules.append(_rule(
            "redis_outage", "ops_redis_outage", "ops_redis_outage",
            fire=None, clear=False, severity=AlertSeverity.HIGH,
            meta={"redis_configured": False},
        ))
    else:
        down = redis_state["ok"] is False
        rules.append(_rule(
            "redis_outage", "ops_redis_outage", "ops_redis_outage",
            fire=down, clear=(redis_state["ok"] is True), severity=AlertSeverity.CRITICAL,
            title="Redis is not responding to health checks",
            body=(
                f"Redis PING failed ({redis_state['error_type'] or 'unreachable'}) during alert evaluation. "
                "Redis-backed ARQ workers, rate limiting and scheduler leases may degrade."
                if down else "Redis is responding to PING."
            ),
            href="/service-health",
            meta={"redis_latency_ms": redis_state["latency_ms"], "error_type": redis_state["error_type"]},
            clear_note="Redis responded to PING during alert checks.",
        ))

    # 4. Queue backlogs (latest gauges per instance + real ARQ Redis ZCARD).
    latest_by_instance: dict[str, Any] = {}
    for s in ops_rows:
        prev = latest_by_instance.get(s.instance)
        if prev is None or s.period_end > prev.period_end:
            latest_by_instance[s.instance] = s
    q_depths: dict[str, int] = {}
    for s in latest_by_instance.values():
        for qname, depth in ((s.gauges or {}).get("queues") or {}).items():
            if isinstance(depth, int):
                q_depths[qname] = q_depths.get(qname, 0) + depth
    arq_backlog = redis_state.get("arq_backlog")
    if not latest_by_instance and arq_backlog is None:
        rules.append(_rule(
            "queue_backlog", "ops_queue_backlog", "ops_queue_backlog",
            fire=None, clear=False, meta={},
        ))
    else:
        in_proc_depth = sum(q_depths.values())
        fire = in_proc_depth >= 200 or (arq_backlog is not None and arq_backlog >= 500)
        clear = in_proc_depth < 150 and (arq_backlog is None or arq_backlog < 350)
        sev = AlertSeverity.CRITICAL if (in_proc_depth >= 450 or (arq_backlog is not None and arq_backlog >= 2000)) else AlertSeverity.HIGH
        rules.append(_rule(
            "queue_backlog", "ops_queue_backlog", "ops_queue_backlog",
            fire=fire, clear=clear, severity=sev,
            title=f"Background queue backlog elevated ({in_proc_depth} in-process, {arq_backlog if arq_backlog is not None else 'n/a'} ARQ)",
            body=f"Logical in-process queues hold {in_proc_depth} jobs (alert ≥200, clear <150); Redis ARQ queue 'arq:queue' holds {arq_backlog} waiting jobs (alert ≥500, clear <350).",
            href="/operations?focus=jobs",
            meta={"in_process_depth": in_proc_depth, "by_queue": q_depths, "arq_backlog": arq_backlog},
            clear_note="Queue depths returned below recovery thresholds.",
        ))

    # 5. Notification delivery failures (notification_deliveries ledger).
    notif_rows = (await db.execute(
        select(NotificationDelivery.status, func.count(NotificationDelivery.id))
        .where(NotificationDelivery.created_at >= one_hour_ago)
        .group_by(NotificationDelivery.status)
    )).all()
    by_status = {str(st): int(c) for st, c in notif_rows}
    failed = by_status.get("failed", 0)
    known = sum(by_status.get(k, 0) for k in ("accepted", "delivered", "opened", "failed"))
    push_failed_counter = 0
    for s in ops_rows:
        push_failed_counter += int((s.counters or {}).get("push.failed", 0) or 0)
    fail_rate = (failed / known) if known else 0.0
    fire_n = (known >= 20 and failed >= 5 and fail_rate >= 0.30) or push_failed_counter >= 50
    clear_n = (known == 0 or (fail_rate < 0.15 and push_failed_counter < 30))
    rules.append(_rule(
        "notification_failures", "ops_notification_failures", "ops_notification_failures:1h",
        fire=fire_n, clear=clear_n,
        severity=AlertSeverity.CRITICAL if (known >= 40 and fail_rate >= 0.6) else AlertSeverity.HIGH,
        title=f"Notification delivery failures elevated ({failed} failed in 1h)",
        body=f"Last 60m notification_deliveries: {failed} failed of {known} with known provider outcome ({fail_rate * 100:.1f}%). FCM push.failed counter (ops_samples): {push_failed_counter}. Opt-outs/cancellations are excluded from the failure denominator.",
        href="/communications?tab=deliveries",
        meta={"failed": failed, "known_outcomes": known, "failure_rate_pct": round(fail_rate * 100, 2), "push_failed_counter": push_failed_counter, "statuses": by_status},
        clear_note="Notification failure rate dropped below 15%.",
    ))

    # 6. Unusual authentication activity (admin MFA/login failures from AuditLog).
    auth_failures = int((await db.execute(
        select(func.count(AuditLog.id)).where(
            AuditLog.action.in_(AUTH_FAILURE_ACTIONS),
            AuditLog.created_at >= fifteen_min_ago,
        )
    )).scalar() or 0)
    mfa_lockouts = int((await db.execute(
        select(func.count(AuditLog.id)).where(
            AuditLog.action == "admin_mfa_lockout",
            AuditLog.created_at >= fifteen_min_ago,
        )
    )).scalar() or 0)
    fire_a = auth_failures >= 15 or mfa_lockouts >= 5
    clear_a = auth_failures < 8 and mfa_lockouts < 3
    rules.append(_rule(
        "auth_anomalies", "sec_auth_anomalies", "sec_auth_anomalies:15m",
        fire=fire_a, clear=clear_a, severity=AlertSeverity.HIGH,
        title=f"Unusual administrator authentication failures ({auth_failures} in 15m)",
        body=f"{auth_failures} failed admin MFA/login events and {mfa_lockouts} temporary MFA lockouts in the last 15 minutes (AuditLog). Fires at ≥15 failures or ≥5 lockouts; clears below 8 failures and <3 lockouts.",
        href="/settings?tab=security&view=policy",
        meta={"auth_failures_15m": auth_failures, "mfa_lockouts_15m": mfa_lockouts, "actions": list(AUTH_FAILURE_ACTIONS)},
        clear_note="Administrator authentication failures returned to normal levels.",
    ))

    # 7. Fraud spikes (FraudEvent flags in last 1h vs previous 23h hourly mean).
    fraud_1h = int((await db.execute(
        select(func.count(FraudEvent.id)).where(FraudEvent.created_at >= one_hour_ago)
    )).scalar() or 0)
    fraud_prev_23h = int((await db.execute(
        select(func.count(FraudEvent.id)).where(
            FraudEvent.created_at >= day_ago - timedelta(hours=22),
            FraudEvent.created_at < one_hour_ago,
        )
    )).scalar() or 0)
    base_hourly = fraud_prev_23h / 23.0
    fire_f = fraud_1h >= 20 and fraud_1h >= 2.5 * max(base_hourly, 5.0)
    clear_f = fraud_1h < 12 or fraud_1h < 1.8 * max(base_hourly, 5.0)
    rules.append(_rule(
        "fraud_spike", "ops_fraud_spike", "ops_fraud_spike:1h",
        fire=fire_f, clear=clear_f, severity=AlertSeverity.HIGH,
        title=f"Fraud flag spike ({fraud_1h} flags in 1h)",
        body=f"{fraud_1h} fraud engine flags in the last hour versus {base_hourly:.1f}/hour baseline over the preceding 23 hours. Fires at ≥20 and ≥2.5× baseline.",
        href="/fraud",
        meta={"flags_1h": fraud_1h, "baseline_hourly_avg": round(base_hourly, 2)},
        clear_note="Fraud flag rate returned toward baseline.",
    ))

    # 8. Order anomalies (unsuccessful order share in 24h & buyer problem reports).
    total_24h, unsucc_24h = (await db.execute(
        select(
            func.count(StoreOrder.id),
            func.coalesce(func.sum(case((StoreOrder.status.in_(tuple(lc.UNSUCCESSFUL)), 1), else_=0)), 0),
        ).where(StoreOrder.created_at >= day_ago)
    )).one()
    total_24h = int(total_24h or 0)
    unsucc_24h = int(unsucc_24h or 0)
    problems_24h = int((await db.execute(
        select(func.count(StoreOrder.id)).where(StoreOrder.problem_reported_at >= day_ago)
    )).scalar() or 0)
    unsucc_rate = (unsucc_24h / total_24h) if total_24h else 0.0
    fire_o = (total_24h >= 30 and unsucc_24h >= 15 and unsucc_rate >= 0.50) or problems_24h >= 10
    clear_o = (total_24h < 30 or unsucc_rate < 0.35) and problems_24h < 6
    rules.append(_rule(
        "order_anomalies", "ops_order_anomalies", "ops_order_anomalies:24h",
        fire=fire_o, clear=clear_o, severity=AlertSeverity.HIGH if (problems_24h >= 25 or unsucc_rate >= 0.7) else AlertSeverity.MEDIUM,
        title="Order anomaly: elevated declines/cancellations or problem reports",
        body=f"Last 24h: {unsucc_24h} of {total_24h} new store orders were declined, cancelled or expired ({unsucc_rate * 100:.1f}%), and {problems_24h} orders had a buyer problem reported.",
        href="/orders",
        meta={"orders_24h": total_24h, "unsuccessful_24h": unsucc_24h, "unsuccessful_rate_pct": round(unsucc_rate * 100, 2), "problems_reported_24h": problems_24h},
        clear_note="Order decline/cancellation rate and problem reports returned to normal.",
    ))

    # 9. External provider failures (ServiceUsageEvent outcomes per service_key).
    prov_rows = (await db.execute(
        select(ServiceCatalog.service_key, ServiceUsageEvent.status, func.count(ServiceUsageEvent.id))
        .select_from(ServiceUsageEvent)
        .join(ServiceCatalog, ServiceCatalog.id == ServiceUsageEvent.service_id)
        .where(ServiceUsageEvent.occurred_at >= one_hour_ago,
               ServiceUsageEvent.status.in_(("success", "failed", "rejected")))
        .group_by(ServiceCatalog.service_key, ServiceUsageEvent.status)
    )).all()
    per_service: dict[str, dict[str, int]] = {}
    for skey, st, cnt in prov_rows:
        bucket = per_service.setdefault(str(skey), {"success": 0, "failed": 0, "rejected": 0})
        bucket[str(st)] = int(cnt)
    for skey, counts in sorted(per_service.items()):
        fails = counts["failed"] + counts["rejected"]
        known_s = fails + counts["success"]
        rate_s = fails / known_s if known_s else 0.0
        fire_p = known_s >= 20 and fails >= 8 and rate_s >= 0.50
        clear_p = known_s >= 20 and rate_s < 0.25
        rules.append(_rule(
            "provider_failures", "ops_provider_failures", f"ops_provider_failures:{skey}",
            fire=fire_p, clear=clear_p, severity=AlertSeverity.HIGH if rate_s >= 0.75 else AlertSeverity.MEDIUM,
            title=f"External provider failures: {skey} ({rate_s * 100:.0f}% failing)",
            body=f"{skey} recorded {fails} failed/rejected calls out of {known_s} completed calls in the last hour ({rate_s * 100:.1f}%) in service_usage_events. Clears below 25% failure rate.",
            href="/service-health",
            meta={"service_key": skey, **counts, "failure_rate_pct": round(rate_s * 100, 2)},
            clear_note=f"{skey} provider failure rate returned below 25%.",
        ))

    # 10. Unusual production cost increases (ServiceUsageEvent estimated cost by currency).
    cost_rows = (await db.execute(
        select(
            func.coalesce(ServiceUsageEvent.currency, "KES").label("cost_cur"),
            func.coalesce(func.sum(case((ServiceUsageEvent.occurred_at >= day_ago, ServiceUsageEvent.estimated_cost_minor), else_=0)), 0),
            func.coalesce(func.sum(case((ServiceUsageEvent.occurred_at < day_ago, ServiceUsageEvent.estimated_cost_minor), else_=0)), 0),
        )
        .where(ServiceUsageEvent.occurred_at >= two_days_ago)
        .group_by("cost_cur")
    )).all()
    unpriced_events = int((await db.execute(
        select(func.count(ServiceUsageEvent.id)).where(
            ServiceUsageEvent.occurred_at >= day_ago,
            ServiceUsageEvent.cost_basis == "unpriced",
        )
    )).scalar() or 0)
    for currency, cur_minor, prev_minor in cost_rows:
        currency = str(currency)
        cur_m, prev_m = int(cur_minor or 0), int(prev_minor or 0)
        floor_minor = 50_000 if currency == "KES" else (500 if currency in ("USD", "EUR") else 10_000)
        fire_c = (
            (prev_m > 0 and cur_m >= prev_m * 2.0 and (cur_m - prev_m) >= floor_minor)
            or (prev_m == 0 and cur_m >= floor_minor * 5)
        )
        clear_c = (prev_m > 0 and cur_m < prev_m * 1.5) or cur_m < floor_minor
        rules.append(_rule(
            "cost_increase", "ops_cost_increase", f"ops_cost_increase:{currency}",
            fire=fire_c, clear=clear_c, severity=AlertSeverity.MEDIUM,
            title=f"Unusual production cost increase ({currency})",
            body=(
                f"Estimated service usage cost for {currency} in the last 24h is {cur_m} minor units versus {prev_m} in the previous 24h "
                f"(service_usage_events.estimated_cost_minor; {unpriced_events} unpriced events in 24h are excluded from sums, not counted as zero cost). "
                "Fires when cost doubles with a meaningful absolute increase; clears below 1.5× previous day."
            ),
            href="/production-costs",
            meta={"currency": currency, "estimated_cost_24h_minor": cur_m, "estimated_cost_prev_24h_minor": prev_m, "unpriced_events_24h": unpriced_events, "cost_basis": "estimated (service_usage_events)"},
            clear_note=f"{currency} estimated daily spend returned below alert threshold.",
        ))
    _ = settings  # settings imported for consistency with worker environment
    return rules


async def run_alert_checks(
    *, db: Optional[AsyncSession] = None, trigger: str = "scheduled", now: Optional[datetime] = None
) -> dict:
    """Evaluate all rules and persist deduplicated alerts + auto-resolutions.

    If `db` is None (worker path), opens and commits its own short session.
    Redis is probed first so no DB transaction is open across network I/O.
    """
    now = now or datetime.utcnow()
    redis_state = await probe_redis_state()

    async def _run(session: AsyncSession) -> dict:
        rules = await _build_rules(session, now, redis_state)
        raised_or_updated: list[int] = []
        auto_resolved = 0
        skipped_no_data: list[str] = []
        hysteresis: list[str] = []
        rule_results: list[dict] = []

        for r in rules:
            if r["fire"] is None:
                state = "insufficient_data"
                skipped_no_data.append(r["dedup_key"])
            elif r["fire"] is True:
                state = "firing"
                row = await create_alert(
                    session,
                    kind=r["kind"],
                    severity=r["severity"],
                    title=r["title"][:255],
                    body=r["body"],
                    href=r["href"],
                    meta={"dedup_key": r["dedup_key"], **r["meta"]},
                    source=SOURCE,
                )
                raised_or_updated.append(row.id)
            elif r["clear"] is True:
                state = "normal"
                auto_resolved += await resolve_by_ref(
                    session, kind=r["kind"], ref={"dedup_key": r["dedup_key"]},
                    reason=(r["clear_note"] or "Metric returned to normal.") + f" (auto-resolved by alert checks, trigger={trigger})",
                )
            else:
                state = "hysteresis"
                hysteresis.append(r["dedup_key"])
            rule_results.append({
                "key": r["key"],
                "dedup_key": r["dedup_key"],
                "state": state,
                "value": r["meta"],
            })

        return {
            "trigger": trigger,
            "evaluated_at": now.isoformat() + "Z",
            "rules_checked": len(rules),
            "raised_or_updated": raised_or_updated,
            "auto_resolved": auto_resolved,
            "skipped_no_data": skipped_no_data,
            "hysteresis": hysteresis,
            "redis_reachable": redis_state["ok"],
            "rules": rule_results,
        }

    if db is not None:
        return await _run(db)
    async with AsyncSessionLocal() as session:
        out = await _run(session)
        await session.commit()
        return out


async def task_evaluate_operational_alerts() -> None:
    """Periodic maintenance entry point (wrapped by workers' task timing)."""
    try:
        await run_alert_checks(trigger="scheduled")
    except Exception as exc:
        _log.error("[alerts] scheduled evaluation failed (%s)", type(exc).__name__)
        raise
