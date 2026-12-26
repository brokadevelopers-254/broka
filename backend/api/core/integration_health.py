"""Real integration health probes, background job reporting and cross-channel
delivery monitoring (Phase 4, specs 4.4 and 4.5).

Safety rules enforced here:
- Probes never send an SMS, email or push notification. They call read-only
  provider endpoints (API domains, key/balance introspection) or mint an OAuth
  token locally with the service account.
- Credentials, API keys, raw provider response bodies and exception strings
  (which may embed URLs containing keys) are NEVER returned or logged. Only
  HTTP status codes, numeric latency and `type(exc).__name__` are surfaced.
- External network probes run BEFORE opening DB query sessions, and all probe
  HTTP calls are bounded by hard timeouts.
- Delivery monitoring never equates `provider_accepted` (or FCM's message id)
  with `delivered`. BROKA's own service-communication worker leaves
  `delivered_at` NULL on FCM deliveries for exactly this reason.
"""
from __future__ import annotations

import asyncio
import re
import time
from datetime import datetime, timedelta
from typing import Any, Optional

import httpx
from sqlalchemy import case, distinct, func, select
from sqlalchemy.ext.asyncio import AsyncSession

from api.core.config import settings

_PROBE_TIMEOUT = 6.0
_CACHE_TTL_SECONDS = 20.0
_CACHE: dict[str, Any] = {"at": 0.0, "payload": None}


def _utc_now_iso() -> str:
    return datetime.utcnow().isoformat() + "Z"


def _resend_from_domain() -> Optional[str]:
    raw = (settings.resend_from or "").strip()
    match = re.search(r"<([^>]+)>", raw)
    email = match.group(1) if match else raw
    if "@" not in email:
        return None
    domain = email.rsplit("@", 1)[1].strip().lower()
    return domain or None


async def _probe_database() -> dict:
    from api import database as db_mod
    from sqlalchemy import text

    t0 = time.monotonic()
    try:
        async with asyncio.timeout(4.0):
            async with db_mod.engine.connect() as conn:
                await conn.execute(text("SELECT 1"))
        latency = round((time.monotonic() - t0) * 1000, 1)
        pool = db_mod.pool_status()
        return {
            "key": "database", "name": "PostgreSQL / Database", "group": "database",
            "status": "ok", "probe": "select_1", "latency_ms": latency,
            "detail": "SELECT 1 succeeded.",
            "metrics": {
                "pool_dialect": pool.get("dialect"),
                "pool_size": pool.get("size"),
                "checked_out": pool.get("checked_out"),
                "checked_in": pool.get("checked_in"),
                "max_connections": pool.get("max_connections"),
                "pool_scope": "this_process_only",
            },
        }
    except Exception as exc:  # noqa: BLE001
        return {
            "key": "database", "name": "PostgreSQL / Database", "group": "database",
            "status": "unavailable", "probe": "select_1",
            "latency_ms": round((time.monotonic() - t0) * 1000, 1),
            "detail": f"Database connectivity check failed ({type(exc).__name__}).",
            "metrics": {"error_type": type(exc).__name__},
        }


async def _probe_redis() -> dict:
    from api.core.alert_evaluator import probe_redis_state

    t0 = time.monotonic()
    state = await probe_redis_state()
    latency = state.get("latency_ms") or round((time.monotonic() - t0) * 1000, 1)
    if not state["enabled"]:
        return {
            "key": "redis", "name": "Redis / ARQ broker", "group": "queue",
            "status": "unconfigured", "probe": "redis_ping", "latency_ms": None,
            "detail": "REDIS_URL is not set; in-process background queues and scheduler fallback are active.",
            "metrics": {"enabled": False},
        }
    if state["ok"]:
        return {
            "key": "redis", "name": "Redis / ARQ broker", "group": "queue",
            "status": "ok", "probe": "redis_ping", "latency_ms": state["latency_ms"],
            "detail": f"Redis PING succeeded; ARQ queue 'arq:queue' backlog is {state['arq_backlog']}.",
            "metrics": {"arq_backlog": state["arq_backlog"], "ping_latency_ms": latency},
        }
    return {
        "key": "redis", "name": "Redis / ARQ broker", "group": "queue",
        "status": "unavailable", "probe": "redis_ping", "latency_ms": None,
        "detail": f"Redis PING failed ({state['error_type'] or 'unreachable'}).",
        "metrics": {"enabled": True, "error_type": state["error_type"]},
    }


async def _probe_sms() -> dict:
    from api.core.sms import TexinSMS, current_sms_provider_name

    name = current_sms_provider_name()
    t0 = time.monotonic()
    if name == "console":
        return {
            "key": "sms", "name": "SMS provider", "group": "sms",
            "status": "unconfigured", "probe": "provider_balance_and_ping",
            "latency_ms": None,
            "detail": "ConsoleSMS fallback active — no SMS provider configured; no external texts are delivered.",
            "metrics": {"provider": "console"},
        }
    if name == "texin":
        svc = TexinSMS()
        try:
            async with asyncio.timeout(_PROBE_TIMEOUT):
                balance = await svc.get_balance()
                latency = round((time.monotonic() - t0) * 1000, 1)
                if balance is not None:
                    # Surface only numeric balance-like values, never a raw body dump.
                    safe_numbers = {}
                    for k, v in balance.items():
                        lk = str(k).lower()
                        if isinstance(v, (int, float)) and not isinstance(v, bool) and any(t in lk for t in ("balance", "amount", "credit", "units")):
                            safe_numbers[str(k)[:32]] = v
                    return {
                        "key": "sms", "name": "SMS provider (Texin)", "group": "sms",
                        "status": "ok", "probe": "provider_balance_and_ping",
                        "latency_ms": latency,
                        "detail": "Texin API reachable; balance check succeeded. No SMS sent.",
                        "metrics": {"provider": "texin", **safe_numbers},
                    }
                reachable = await asyncio.wait_for(svc.test_connection(), timeout=4.0)
                if reachable:
                    return {
                        "key": "sms", "name": "SMS provider (Texin)", "group": "sms",
                        "status": "degraded", "probe": "provider_balance_and_ping",
                        "latency_ms": round((time.monotonic() - t0) * 1000, 1),
                        "detail": "Texin API endpoint responded, but balance check failed — verify API key balance permissions.",
                        "metrics": {"provider": "texin"},
                    }
        except Exception as exc:  # noqa: BLE001
            return {
                "key": "sms", "name": "SMS provider (Texin)", "group": "sms",
                "status": "unavailable", "probe": "provider_balance_and_ping",
                "latency_ms": round((time.monotonic() - t0) * 1000, 1),
                "detail": f"Texin balance/connection check failed ({type(exc).__name__}).",
                "metrics": {"provider": "texin", "error_type": type(exc).__name__},
            }
        return {
            "key": "sms", "name": "SMS provider (Texin)", "group": "sms",
            "status": "unavailable", "probe": "provider_balance_and_ping",
            "latency_ms": round((time.monotonic() - t0) * 1000, 1),
            "detail": "Texin API did not pass balance or connectivity checks.",
            "metrics": {"provider": "texin"},
        }
    # Africa's Talking fallback — read-only account balance endpoint.
    url_host = "https://api.sandbox.africastalking.com" if settings.at_username == "sandbox" else "https://api.africastalking.com"
    try:
        t0 = time.monotonic()
        async with httpx.AsyncClient(timeout=_PROBE_TIMEOUT) as client:
            resp = await client.get(
                f"{url_host}/version1/user",
                params={"username": settings.at_username},
                headers={"apiKey": settings.at_api_key, "Accept": "application/json"},
            )
        latency = round((time.monotonic() - t0) * 1000, 1)
        if resp.status_code == 200:
            return {
                "key": "sms", "name": "SMS provider (Africa's Talking)", "group": "sms",
                "status": "ok", "probe": "provider_account_endpoint", "latency_ms": latency,
                "detail": f"Africa's Talking account endpoint returned 200 ({'sandbox' if settings.at_username == 'sandbox' else 'live'}). No SMS sent.",
                "metrics": {"provider": "africas_talking", "sandbox": settings.at_username == "sandbox", "http_status": 200},
            }
        status = "unavailable" if resp.status_code in (401, 403) else "degraded"
        return {
            "key": "sms", "name": "SMS provider (Africa's Talking)", "group": "sms",
            "status": status, "probe": "provider_account_endpoint", "latency_ms": latency,
            "detail": f"Africa's Talking account endpoint returned HTTP {resp.status_code}.",
            "metrics": {"provider": "africas_talking", "http_status": resp.status_code},
        }
    except Exception as exc:  # noqa: BLE001
        return {
            "key": "sms", "name": "SMS provider (Africa's Talking)", "group": "sms",
            "status": "unavailable", "probe": "provider_account_endpoint",
            "latency_ms": round((time.monotonic() - t0) * 1000, 1),
            "detail": f"Africa's Talking probe failed ({type(exc).__name__}).",
            "metrics": {"provider": "africas_talking", "error_type": type(exc).__name__},
        }


async def _probe_email() -> dict:
    t0 = time.monotonic()
    domain = _resend_from_domain()
    if not settings.resend_api_key:
        return {
            "key": "email", "name": "Email provider (Resend)", "group": "email",
            "status": "unconfigured", "probe": "resend_domains_api", "latency_ms": None,
            "detail": "RESEND_API_KEY is not set — emails fall back to console logging and are not delivered externally.",
            "metrics": {"from_domain": domain},
        }
    try:
        async with asyncio.timeout(_PROBE_TIMEOUT):
            async with httpx.AsyncClient(timeout=_PROBE_TIMEOUT) as client:
                resp = await client.get(
                    "https://api.resend.com/domains",
                    headers={"Authorization": f"Bearer {settings.resend_api_key}"},
                )
        latency = round((time.monotonic() - t0) * 1000, 1)
        if resp.status_code in (401, 403):
            return {
                "key": "email", "name": "Email provider (Resend)", "group": "email",
                "status": "unavailable", "probe": "resend_domains_api", "latency_ms": latency,
                "detail": f"Resend rejected the API key (HTTP {resp.status_code}).",
                "metrics": {"from_domain": domain, "http_status": resp.status_code},
            }
        if resp.status_code != 200:
            return {
                "key": "email", "name": "Email provider (Resend)", "group": "email",
                "status": "degraded", "probe": "resend_domains_api", "latency_ms": latency,
                "detail": f"Resend domains API returned HTTP {resp.status_code}.",
                "metrics": {"from_domain": domain, "http_status": resp.status_code},
            }
        data = resp.json() if resp.content else {}
        domains = data.get("data") if isinstance(data, dict) else None
        domain_status = None
        if domain and isinstance(domains, list):
            for entry in domains:
                if isinstance(entry, dict) and str(entry.get("name", "")).lower() == domain:
                    domain_status = str(entry.get("status") or "unknown")
                    break
        if domain and domain_status is not None and domain_status != "verified":
            return {
                "key": "email", "name": "Email provider (Resend)", "group": "email",
                "status": "degraded", "probe": "resend_domains_api", "latency_ms": latency,
                "detail": f"API key valid, but sending domain '{domain}' is '{domain_status}' (not verified).",
                "metrics": {"from_domain": domain, "from_domain_status": domain_status, "http_status": 200},
            }
        return {
            "key": "email", "name": "Email provider (Resend)", "group": "email",
            "status": "ok", "probe": "resend_domains_api", "latency_ms": latency,
            "detail": (
                f"Resend API key accepted; sending domain '{domain}' verified. No email sent."
                if domain_status == "verified" else "Resend API key accepted by domains endpoint. No email sent."
            ),
            "metrics": {"from_domain": domain, "from_domain_status": domain_status, "http_status": 200},
        }
    except Exception as exc:  # noqa: BLE001
        return {
            "key": "email", "name": "Email provider (Resend)", "group": "email",
            "status": "unavailable", "probe": "resend_domains_api",
            "latency_ms": round((time.monotonic() - t0) * 1000, 1),
            "detail": f"Resend probe failed ({type(exc).__name__}).",
            "metrics": {"from_domain": domain, "error_type": type(exc).__name__},
        }


async def _probe_mobile_push() -> dict:
    from api.core.push import PushService

    t0 = time.monotonic()
    svc = PushService()
    if not svc._ready:
        return {
            "key": "push_mobile", "name": "Mobile push (Firebase FCM)", "group": "push",
            "status": "unconfigured", "probe": "oauth_token_mint", "latency_ms": None,
            "detail": "Firebase service account credentials are not configured — FCM push disabled.",
            "metrics": {"project_id": None},
        }
    try:
        async with asyncio.timeout(8.0):
            token = await svc._get_access_token()
        latency = round((time.monotonic() - t0) * 1000, 1)
        if token:
            return {
                "key": "push_mobile", "name": "Mobile push (Firebase FCM)", "group": "push",
                "status": "ok", "probe": "oauth_token_mint", "latency_ms": latency,
                "detail": "Minted FCM OAuth2 access token with service-account credentials. No push message sent.",
                "metrics": {"project_id": svc._project_id},
            }
        return {
            "key": "push_mobile", "name": "Mobile push (Firebase FCM)", "group": "push",
            "status": "unavailable", "probe": "oauth_token_mint", "latency_ms": latency,
            "detail": "FCM OAuth token mint returned no token (credentials or network rejected).",
            "metrics": {"project_id": svc._project_id},
        }
    except Exception as exc:  # noqa: BLE001
        return {
            "key": "push_mobile", "name": "Mobile push (Firebase FCM)", "group": "push",
            "status": "unavailable", "probe": "oauth_token_mint",
            "latency_ms": round((time.monotonic() - t0) * 1000, 1),
            "detail": f"FCM token mint failed ({type(exc).__name__}).",
            "metrics": {"project_id": svc._project_id, "error_type": type(exc).__name__},
        }


async def _probe_browser_push() -> dict:
    from api.core import web_push

    ok = web_push.available()
    problem = web_push.key_problem() if not ok else None
    return {
        "key": "push_browser", "name": "Browser Web Push (VAPID)", "group": "push",
        "status": "ok" if ok else "unconfigured",
        "probe": "local_capability_and_delivery_ledger",
        "latency_ms": 0.0,
        "detail": (
            "VAPID keys valid locally (local capability check — no external push sent)."
            if ok else f"Browser Web Push not active: {problem or 'unconfigured'}."
        ),
        "metrics": {"vapid_ready": ok},
    }


async def _probe_ai_provider(spec: dict) -> dict:
    key = spec["key"]
    api_key = getattr(settings, spec["setting"], "")
    t0 = time.monotonic()
    if not api_key:
        return {
            "key": key, "name": spec["name"], "group": "ai",
            "status": "unconfigured", "probe": spec["probe_label"], "latency_ms": None,
            "detail": f"{spec['setting'].upper()} is not configured.",
            "metrics": {"configured": False},
        }
    headers = {k: v.format(key=api_key) for k, v in spec["headers"].items()}
    try:
        async with asyncio.timeout(_PROBE_TIMEOUT):
            async with httpx.AsyncClient(timeout=_PROBE_TIMEOUT) as client:
                resp = await client.get(spec["url"], headers=headers)
        latency = round((time.monotonic() - t0) * 1000, 1)
        extra: dict[str, Any] = {"http_status": resp.status_code, "configured": True}
        if key == "ai_openrouter" and resp.status_code == 200:
            try:
                body = resp.json()
                d = body.get("data") if isinstance(body, dict) else None
                if isinstance(d, dict):
                    if isinstance(d.get("is_free_tier"), bool):
                        extra["is_free_tier"] = d["is_free_tier"]
                    if isinstance(d.get("limit_remaining"), (int, float)) and not isinstance(d.get("limit_remaining"), bool):
                        extra["limit_remaining"] = d["limit_remaining"]
            except ValueError:
                pass
        if resp.status_code == 200:
            status, detail = "ok", f"{spec['name']} read-only endpoint returned 200. No AI inference call made."
        elif resp.status_code in (401, 403):
            status, detail = "unavailable", f"{spec['name']} rejected the API key (HTTP {resp.status_code})."
        elif resp.status_code == 402:
            status, detail = "degraded", f"{spec['name']} returned HTTP 402 (payment/quota required)."
        elif resp.status_code == 429:
            status, detail = "degraded", f"{spec['name']} returned HTTP 429 (rate limited)."
        else:
            status, detail = "degraded", f"{spec['name']} returned HTTP {resp.status_code}."
        return {
            "key": key, "name": spec["name"], "group": "ai",
            "status": status, "probe": spec["probe_label"], "latency_ms": latency,
            "detail": detail, "metrics": extra,
        }
    except Exception as exc:  # noqa: BLE001
        return {
            "key": key, "name": spec["name"], "group": "ai",
            "status": "unavailable", "probe": spec["probe_label"],
            "latency_ms": round((time.monotonic() - t0) * 1000, 1),
            "detail": f"{spec['name']} probe failed ({type(exc).__name__}).",
            "metrics": {"configured": True, "error_type": type(exc).__name__},
        }


_AI_PROBES = [
    {
        "key": "ai_openrouter", "name": "AI provider: OpenRouter", "setting": "openrouter_api_key",
        "url": "https://openrouter.ai/api/v1/auth/key",
        "headers": {"Authorization": "Bearer {key}"}, "probe_label": "openrouter_auth_key",
    },
    {
        "key": "ai_gemini", "name": "AI provider: Google Gemini", "setting": "gemini_api_key",
        "url": "https://generativelanguage.googleapis.com/v1beta/models",
        "headers": {"x-goog-api-key": "{key}"}, "probe_label": "gemini_models_header_auth",
    },
    {
        "key": "ai_deepseek", "name": "AI provider: DeepSeek", "setting": "deepseek_api_key",
        "url": "https://api.deepseek.com/user/balance",
        "headers": {"Authorization": "Bearer {key}"}, "probe_label": "deepseek_balance",
    },
    {
        "key": "ai_groq", "name": "AI provider: Groq", "setting": "groq_api_key",
        "url": "https://api.groq.com/openai/v1/models",
        "headers": {"Authorization": "Bearer {key}"}, "probe_label": "groq_models",
    },
]


async def _safe_probe(fn, *args):
    try:
        return await fn(*args)
    except Exception as exc:  # noqa: BLE001
        return {
            "key": getattr(fn, "__name__", "unknown"), "name": "Probe error", "group": "other",
            "status": "unavailable", "probe": "exception", "latency_ms": None,
            "detail": f"Probe raised {type(exc).__name__}.",
            "metrics": {"error_type": type(exc).__name__},
        }


async def _ledger_24h_appendix() -> dict:
    """Real last-24h ledger counters (acceptance vs delivery separated) to attach
    to provider probes as empirical context alongside the connectivity probes."""
    from api.core.operations import load_samples
    from api.database import AsyncSessionLocal
    from api.models.notification import NotificationDelivery

    now = datetime.utcnow()
    since = now - timedelta(hours=24)
    out: dict[str, Any] = {}
    async with AsyncSessionLocal() as db:
        rows = (await db.execute(
            select(
                NotificationDelivery.channel,
                NotificationDelivery.status,
                func.count(NotificationDelivery.id),
                func.coalesce(func.sum(case((NotificationDelivery.accepted_at.isnot(None), 1), else_=0)), 0),
                func.coalesce(func.sum(case((NotificationDelivery.delivered_at.isnot(None), 1), else_=0)), 0),
            )
            .where(NotificationDelivery.created_at >= since)
            .group_by(NotificationDelivery.channel, NotificationDelivery.status)
        )).all()
        by_channel: dict[str, dict] = {}
        for ch, st, cnt, acc, dlv in rows:
            b = by_channel.setdefault(str(ch), {"statuses": {}, "accepted_at_rows": 0, "delivered_at_rows": 0})
            b["statuses"][str(st)] = b["statuses"].get(str(st), 0) + int(cnt)
            # Sum distinct evidence separately below (avoid double-counting per status group).
        ev_rows = (await db.execute(
            select(
                NotificationDelivery.channel,
                func.coalesce(func.sum(case((NotificationDelivery.accepted_at.isnot(None), 1), else_=0)), 0),
                func.coalesce(func.sum(case((NotificationDelivery.delivered_at.isnot(None), 1), else_=0)), 0),
                func.coalesce(func.sum(case((NotificationDelivery.opened_at.isnot(None), 1), else_=0)), 0),
            )
            .where(NotificationDelivery.created_at >= since)
            .group_by(NotificationDelivery.channel)
        )).all()
        for ch, acc, dlv, opn in ev_rows:
            b = by_channel.setdefault(str(ch), {"statuses": {}})
            b["accepted_at_rows"] = int(acc or 0)
            b["delivered_at_rows"] = int(dlv or 0)
            b["opened_at_rows"] = int(opn or 0)
        out["delivery_ledger_24h"] = by_channel

        samples, _ = await load_samples(db, since, now)
        push_req = push_acc = push_fail = 0
        for s in samples:
            c = s.counters or {}
            push_req += int(c.get("push.requests", 0) or 0)
            push_acc += int(c.get("push.accepted", 0) or 0)
            push_fail += int(c.get("push.failed", 0) or 0)
        out["fcm_24h"] = {
            "samples": len(samples),
            "push_requests": push_req if samples else None,
            "push_accepted": push_acc if samples else None,
            "push_failed": push_fail if samples else None,
            "note": "push.accepted is FCM message acceptance from multi-worker ops_samples; acceptance does not prove device display.",
        }
    return out


async def probe_integrations(*, fresh: bool = False) -> dict:
    """Run (or return cached) real integration health probes."""
    now_mono = time.monotonic()
    if not fresh and _CACHE["payload"] is not None and (now_mono - _CACHE["at"]) < _CACHE_TTL_SECONDS:
        cached = dict(_CACHE["payload"])
        cached["cached"] = True
        cached["cache_age_seconds"] = round(now_mono - _CACHE["at"], 1)
        return cached

    results = await asyncio.gather(
        _safe_probe(_probe_database),
        _safe_probe(_probe_redis),
        _safe_probe(_probe_sms),
        _safe_probe(_probe_email),
        _safe_probe(_probe_mobile_push),
        _safe_probe(_probe_browser_push),
        *[_safe_probe(_probe_ai_provider, spec) for spec in _AI_PROBES],
    )
    appendix = await _ledger_24h_appendix()
    ledger_24h = appendix["delivery_ledger_24h"]
    for item in results:
        k = item["key"]
        if k == "sms" and ledger_24h.get("sms") is not None:
            item["metrics"]["ledger_24h"] = ledger_24h["sms"]
            item["metrics"]["ledger_note"] = "accepted_at rows were accepted by the SMS provider; delivered_at rows have a delivery report."
        elif k == "push_browser" and ledger_24h.get("web_push") is not None:
            item["metrics"]["ledger_24h"] = ledger_24h["web_push"]
        elif k == "push_mobile":
            item["metrics"]["ops_24h"] = appendix["fcm_24h"]
            if item["status"] == "ok" and appendix["fcm_24h"]["push_failed"] and appendix["fcm_24h"]["push_requests"]:
                rate = appendix["fcm_24h"]["push_failed"] / appendix["fcm_24h"]["push_requests"]
                if rate > 0.2 and appendix["fcm_24h"]["push_requests"] >= 20:
                    item["status"] = "degraded"
                    item["detail"] += " However, >20% of FCM attempts failed in the last 24h (see ops_24h)."

    by_key = {item["key"]: item for item in results}
    counts: dict[str, int] = {"ok": 0, "degraded": 0, "unavailable": 0, "unconfigured": 0}
    for item in results:
        counts[item["status"]] = counts.get(item["status"], 0) + 1

    payload = {
        "generated_at": _utc_now_iso(),
        "cached": False,
        "cache_ttl_seconds": _CACHE_TTL_SECONDS,
        "probes": results,
        "by_key": by_key,
        "summary": counts,
        "notes": [
            "No SMS, email, push or AI inference request is sent by these checks.",
            "Unconfigured providers use fallback modes (ConsoleSMS, console email, disabled push) or are skipped.",
            "External provider acceptance never proves message delivery to a device.",
        ],
    }
    _CACHE["at"] = time.monotonic()
    _CACHE["payload"] = payload
    return dict(payload)


async def build_jobs_report(db: AsyncSession, *, window_hours: int = 24, redis_state: Optional[dict] = None) -> dict:
    """Background jobs, loops, queues, payment processes and ARQ backlog."""
    # Redis probe BEFORE any DB queries run on `db` (no DB txn held across network I/O).
    if redis_state is None:
        from api.core.alert_evaluator import probe_redis_state

        redis_state = await probe_redis_state()

    from api.core import operations
    from api.models.ops_sample import OpsSample

    window_hours = max(1, min(operations.MAX_WINDOW_HOURS, int(window_hours)))
    now = datetime.utcnow()
    start = now - timedelta(hours=window_hours)
    report = await operations.operations_report(db, window_hours=window_hours, now=now)

    samples, truncated = await operations.load_samples(db, start, now)
    # Per-task window failure counts from drained counters (not process-cumulative gauges).
    task_failures_window: dict[tuple[str, str], int] = {}
    for s in samples:
        for k, v in (s.counters or {}).items():
            if not isinstance(v, (int, float)):
                continue
            if k.startswith("loop.") and ".failed." in k and not k.startswith("loop.pass"):
                rest = k[len("loop."):]
                loop_name, _, task_label = rest.partition(".failed.")
                if loop_name and task_label:
                    task_failures_window[(loop_name, task_label)] = task_failures_window.get((loop_name, task_label), 0) + int(v)

    # Latest gauges per instance for process-cumulative task timings and last failure metadata.
    latest: dict[str, Any] = {}
    for s in samples:
        if s.instance not in latest or s.period_end > latest[s.instance].period_end:
            latest[s.instance] = s
    merged_tasks: dict[tuple[str, str], dict] = {}
    loop_last_failure: dict[str, dict] = {}
    for s in latest.values():
        loops_g = (s.gauges or {}).get("loops") or {}
        for lname, lstate in loops_g.items():
            if not isinstance(lstate, dict):
                continue
            lf_at = lstate.get("last_failure_at")
            if lf_at:
                cur = loop_last_failure.get(lname)
                if cur is None or str(lf_at) > str(cur.get("at") or ""):
                    loop_last_failure[lname] = {
                        "at": lf_at, "type": lstate.get("last_failure_type"),
                        "task": lstate.get("last_failure_task"),
                    }
            for tlabel, tstate in (lstate.get("tasks") or {}).items():
                if not isinstance(tstate, dict):
                    continue
                into = merged_tasks.setdefault((lname, tlabel), {
                    "last_ms": None, "max_ms": None, "total_ms": 0.0, "calls": 0,
                    "successes": 0, "failures": 0, "timeouts": 0, "cancellations": 0,
                    "last_failure_at": None, "last_failure_type": None,
                })
                for f in ("last_ms", "max_ms"):
                    v = tstate.get(f)
                    if v is not None and (into[f] is None or v > into[f]):
                        into[f] = v
                for f in ("total_ms", "calls", "successes", "failures", "timeouts", "cancellations"):
                    v = tstate.get(f)
                    if isinstance(v, (int, float)):
                        into[f] += v
                lf = tstate.get("last_failure_at") or tstate.get("last_failed_at")
                if lf and (into["last_failure_at"] is None or str(lf) > str(into["last_failure_at"])):
                    into["last_failure_at"] = lf
                    into["last_failure_type"] = tstate.get("last_failure_type")

    background = next((s for s in report.get("sections", []) if s.get("key") == "background"), {})
    tasks_out: list[dict] = []
    all_task_keys = set(task_failures_window) | set(merged_tasks)
    for (lname, tlabel) in sorted(all_task_keys):
        st = merged_tasks.get((lname, tlabel), {})
        fail_win = int(task_failures_window.get((lname, tlabel), 0))
        calls = int(st.get("calls") or 0)
        avg_ms = round(float(st.get("total_ms") or 0.0) / calls, 1) if calls else None
        lf = loop_last_failure.get(lname) if tlabel == "pass" else None
        last_fail_at = st.get("last_failure_at") or (lf.get("at") if lf and fail_win > 0 else None)
        last_fail_type = st.get("last_failure_type") or (lf.get("type") if lf else None)
        task_status = "failing_recently" if fail_win > 0 else ("ok" if (st.get("successes") or calls) else ("no_pass" if calls == 0 else "unknown"))
        tasks_out.append({
            "loop": lname,
            "task": tlabel,
            "status": task_status,
            "window_failures": fail_win,
            "last_ms": st.get("last_ms"),
            "avg_ms_process_cumulative": avg_ms,
            "last_failure_at": last_fail_at,
            "last_failure_type": last_fail_type,
            "process_cumulative": {
                "calls": st.get("calls"), "successes": st.get("successes"),
                "failures": st.get("failures"), "timeouts": st.get("timeouts"),
            },
            "note": "process_cumulative covers latest reporting instance since start; window_failures sums durable ops_samples counters over the selected window.",
        })
    tasks_out.sort(key=lambda t: (-t["window_failures"], t["loop"], t["task"]))

    sections_by_key = {s.get("key"): s for s in report.get("sections", [])}
    return {
        "generated_at": _utc_now_iso(),
        "window_hours": window_hours,
        "coverage": report.get("coverage"),
        "loops": background.get("loops", []),
        "queues": background.get("queues", []),
        "queues_note": "In-process logical queue depths sum the newest sample of each reporting process; they are process memory queues, not Redis ARQ.",
        "arq": {
            "backend": "redis" if redis_state.get("enabled") else "in_process_fallback",
            "enabled": bool(redis_state.get("enabled")),
            "reachable": redis_state.get("ok"),
            "queue_key": "arq:queue",
            "backlog": redis_state.get("arq_backlog"),
            "latency_ms": redis_state.get("latency_ms"),
            "error_type": redis_state.get("error_type"),
            "note": (
                "ARQ uses Redis ZSET 'arq:queue' (ZCARD = queued jobs not yet dequeued)."
                if redis_state.get("enabled") else
                "REDIS_URL is not set; ARQ Redis-backed worker pool is inactive and in-process background queues run in-process."
            ),
        },
        "tasks": tasks_out[:80],
        "background_metrics": background.get("metrics", []),
        "payment_processes": {
            "metrics": (sections_by_key.get("payments") or {}).get("metrics", []),
            "reconciliation_loop": "periodic (tasks: e_confirm_reconciliation, zetupay_reconciliation, m_pesa_reconciliation)",
        },
        "notification_metrics": (sections_by_key.get("notifications") or {}).get("metrics", []),
        "database_metrics": (sections_by_key.get("database") or {}).get("metrics", []),
        "truncated": truncated,
    }


def _empty_ledger_channel() -> dict:
    return {
        "created": 0,
        "status_counts": {},
        "queued_pending": 0,
        "sending_in_flight": 0,
        "provider_accepted_rows": 0,
        "provider_accepted_not_yet_delivered": 0,
        "delivered_timestamp_rows": 0,
        "delivered_status_without_timestamp": 0,
        "read_opened_timestamp_rows": 0,
        "failed": 0,
        "expired": 0,
        "cancelled": 0,
        "superseded_collapsed": 0,
        "skipped": 0,
        "skipped_opted_out": 0,
        "simulated": 0,
        "scheduled_retries_due_later": 0,
        "retried_rows": 0,
        "max_attempts": 0,
        "avg_attempts": None,
        "providers": {},
        "broadcast": _empty_stage_bucket(),
        "transactional": _empty_stage_bucket(),
    }


def _empty_stage_bucket() -> dict:
    return {
        "created": 0, "pending": 0, "sending": 0, "accepted": 0, "delivered": 0,
        "opened": 0, "failed": 0, "expired": 0, "cancelled": 0, "skipped": 0, "simulated": 0,
    }


async def build_delivery_summary(db: AsyncSession, *, days: int = 7) -> dict:
    """Unified cross-channel delivery ledger summary (spec 4.4).

    Groups:
      - sms, email, web_push from notification_deliveries (both admin broadcasts
        and transactional sources are broken out per channel).
      - mobile_push from ServiceCommunication push recipients + device attempts.
      - in_app from ServiceCommunication pure in-app delivery + in-app read_at.
      - announcements: campaign-level state of ServiceCommunication broadcasts.
    """
    from api.models.admin_notification import ADMIN_NOTIFICATION_SOURCE
    from api.models.notification import NotificationConsentEvent, NotificationDelivery
    from api.models.service_communication import (
        ServiceCommunication,
        ServiceCommunicationDeviceDelivery,
        ServiceCommunicationRecipient,
    )

    days = max(1, min(90, int(days)))
    now = datetime.utcnow()
    since = now - timedelta(days=days)

    channels = {
        "sms": _empty_ledger_channel(),
        "email": _empty_ledger_channel(),
        "web_push": _empty_ledger_channel(),
    }

    # Aggregate by (channel, source_group, status) in SQL — no per-row loading.
    status_rows = (await db.execute(
        select(
            NotificationDelivery.channel,
            case((NotificationDelivery.source_kind == ADMIN_NOTIFICATION_SOURCE, "broadcast"), else_="transactional").label("src_group"),
            NotificationDelivery.status,
            func.count(NotificationDelivery.id),
        )
        .where(NotificationDelivery.created_at >= since)
        .group_by(NotificationDelivery.channel, "src_group", NotificationDelivery.status)
    )).all()
    for ch, grp, st, cnt in status_rows:
        entry = channels.setdefault(str(ch), _empty_ledger_channel())
        st_s = str(st)
        c = int(cnt)
        entry["created"] += c
        entry["status_counts"][st_s] = entry["status_counts"].get(st_s, 0) + c
        bkey = str(grp) if str(grp) in ("broadcast", "transactional") else "transactional"
        entry[bkey]["created"] += c
        if st_s in entry[bkey]:
            entry[bkey][st_s] += c
        if st_s == "pending":
            entry["queued_pending"] += c
        elif st_s == "sending":
            entry["sending_in_flight"] += c
        elif st_s == "failed":
            entry["failed"] += c
        elif st_s == "expired":
            entry["expired"] += c
        elif st_s == "cancelled":
            entry["cancelled"] += c
        elif st_s == "skipped":
            entry["skipped"] += c
        elif st_s == "simulated":
            entry["simulated"] += c

    # Timestamp-evidence aggregates (independent of current status label).
    ev_rows = (await db.execute(
        select(
            NotificationDelivery.channel,
            func.coalesce(func.sum(case((NotificationDelivery.accepted_at.isnot(None), 1), else_=0)), 0),
            func.coalesce(func.sum(case((
                (NotificationDelivery.accepted_at.isnot(None)) & (NotificationDelivery.delivered_at.is_(None)) & (NotificationDelivery.status != "failed"),
                1,
            ), else_=0)), 0),
            func.coalesce(func.sum(case((NotificationDelivery.delivered_at.isnot(None), 1), else_=0)), 0),
            func.coalesce(func.sum(case((
                (NotificationDelivery.status.in_(("delivered", "opened"))) & (NotificationDelivery.delivered_at.is_(None)),
                1,
            ), else_=0)), 0),
            func.coalesce(func.sum(case((NotificationDelivery.opened_at.isnot(None), 1), else_=0)), 0),
            func.coalesce(func.sum(case((
                (NotificationDelivery.status == "pending") & (NotificationDelivery.attempts > 0) & (NotificationDelivery.next_attempt_at > now),
                1,
            ), else_=0)), 0),
            func.coalesce(func.sum(case((NotificationDelivery.attempts > 1, 1), else_=0)), 0),
            func.max(NotificationDelivery.attempts),
            func.avg(NotificationDelivery.attempts),
            func.count(distinct(NotificationDelivery.idempotency_key)),
            func.coalesce(func.sum(case((
                (NotificationDelivery.status == "cancelled") & (NotificationDelivery.failure_category == "superseded"),
                1,
            ), else_=0)), 0),
            func.coalesce(func.sum(case((
                (NotificationDelivery.status == "skipped") & (NotificationDelivery.failure_category == "opted_out"),
                1,
            ), else_=0)), 0),
        )
        .where(NotificationDelivery.created_at >= since)
        .group_by(NotificationDelivery.channel)
    )).all()
    for row in ev_rows:
        ch = str(row[0])
        entry = channels.setdefault(ch, _empty_ledger_channel())
        (entry["provider_accepted_rows"], entry["provider_accepted_not_yet_delivered"],
         entry["delivered_timestamp_rows"], entry["delivered_status_without_timestamp"],
         entry["read_opened_timestamp_rows"], entry["scheduled_retries_due_later"],
         entry["retried_rows"], entry["max_attempts"], avg_att, distinct_keys,
         entry["superseded_collapsed"], entry["skipped_opted_out"]) = (
            int(row[1]), int(row[2]), int(row[3]), int(row[4]), int(row[5]), int(row[6]),
            int(row[7]), int(row[8] or 0), round(float(row[9]), 2) if row[9] is not None else None, int(row[10] or 0),
            int(row[11]), int(row[12]),
        )
        entry["idempotency_distinct_keys"] = distinct_keys
        entry["duplicate_idempotency_rows"] = max(0, entry["created"] - distinct_keys)
        entry["retry_depth_by_status"] = entry["status_counts"].get("pending", 0)

    prov_rows = (await db.execute(
        select(NotificationDelivery.channel, NotificationDelivery.provider, func.count(NotificationDelivery.id))
        .where(NotificationDelivery.created_at >= since, NotificationDelivery.provider.isnot(None))
        .group_by(NotificationDelivery.channel, NotificationDelivery.provider)
    )).all()
    for ch, prov, cnt in prov_rows:
        entry = channels.setdefault(str(ch), _empty_ledger_channel())
        entry["providers"][str(prov)] = entry["providers"].get(str(prov), 0) + int(cnt)

    # ── Mobile push & In-app from service_communications ledgers ──
    comm_channels_rows = (await db.execute(
        select(ServiceCommunication.channels_json, ServiceCommunicationRecipient.status,
               func.count(ServiceCommunicationRecipient.id))
        .select_from(ServiceCommunicationRecipient)
        .join(ServiceCommunication, ServiceCommunication.id == ServiceCommunicationRecipient.communication_id)
        .where(ServiceCommunicationRecipient.created_at >= since)
        .group_by(ServiceCommunication.channels_json, ServiceCommunicationRecipient.status)
    )).all()
    import json as _json

    def _has_push(cj: Optional[str]) -> bool:
        try:
            return "push" in (_json.loads(cj or "[]") or [])
        except ValueError:
            return False

    def _has_inapp(cj: Optional[str]) -> bool:
        try:
            arr = _json.loads(cj or "[]")
            return "in_app" in arr if isinstance(arr, list) else True
        except ValueError:
            return True

    mobile = {
        "created": 0, "status_counts": {}, "queued": 0, "sending": 0, "retry_scheduled": 0,
        "provider_accepted_status": 0, "provider_message_id_rows": 0, "delivered_timestamp_rows": 0,
        "read_at_rows": 0, "failed": 0, "providers": {"fcm": 0}, "suppressed_for_duplicate": None,
        "device_attempts": {"total": 0, "provider_accepted": 0, "delivered": 0, "failed": 0, "queued": 0, "retry_scheduled": 0},
    }
    inapp = {
        "created": 0, "status_counts": {}, "queued": 0, "sending": 0, "delivered_in_feed": 0,
        "read_at_rows": 0, "failed": 0,
    }
    for cj, st, cnt in comm_channels_rows:
        st_s = str(st)
        c = int(cnt)
        push = _has_push(cj)
        ina = _has_inapp(cj)
        if push:
            mobile["created"] += c
            mobile["status_counts"][st_s] = mobile["status_counts"].get(st_s, 0) + c
            if st_s in ("queued", "sending", "retry_scheduled", "failed"):
                mobile[st_s] += c
            elif st_s == "provider_accepted":
                mobile["provider_accepted_status"] += c
        elif ina:
            inapp["created"] += c
            inapp["status_counts"][st_s] = inapp["status_counts"].get(st_s, 0) + c
            if st_s in ("queued", "sending"):
                inapp[st_s] += c
            elif st_s == "delivered":
                inapp["delivered_in_feed"] += c
            elif st_s == "failed":
                inapp["failed"] += c

    # Recipient evidence counts (push-enabled communications).
    mp_ev = (await db.execute(
        select(
            func.coalesce(func.sum(case((ServiceCommunicationRecipient.provider_message_id.isnot(None), 1), else_=0)), 0),
            func.coalesce(func.sum(case((ServiceCommunicationRecipient.delivered_at.isnot(None), 1), else_=0)), 0),
            func.coalesce(func.sum(case((ServiceCommunicationRecipient.read_at.isnot(None), 1), else_=0)), 0),
            func.coalesce(func.sum(case((ServiceCommunicationRecipient.attempt_count > 1, 1), else_=0)), 0),
            func.max(ServiceCommunicationRecipient.attempt_count),
        )
        .select_from(ServiceCommunicationRecipient)
        .join(ServiceCommunication, ServiceCommunication.id == ServiceCommunicationRecipient.communication_id)
        .where(ServiceCommunicationRecipient.created_at >= since,
               ServiceCommunication.channels_json.like('%"push"%'))
    )).one()
    mobile["provider_message_id_rows"] = int(mp_ev[0] or 0)
    mobile["delivered_timestamp_rows"] = int(mp_ev[1] or 0)
    mobile["read_at_rows"] = int(mp_ev[2] or 0)
    mobile["retried_rows"] = int(mp_ev[3] or 0)
    mobile["max_attempts"] = int(mp_ev[4] or 0)
    mobile["suppressed_for_duplicate"] = "Every device row already holding an FCM acceptance is skipped on later sweeps (unique (recipient_id, device_fingerprint))."

    in_ev = (await db.execute(
        select(
            func.coalesce(func.sum(case((ServiceCommunicationRecipient.read_at.isnot(None), 1), else_=0)), 0),
        )
        .select_from(ServiceCommunicationRecipient)
        .where(ServiceCommunicationRecipient.created_at >= since,
               ServiceCommunicationRecipient.read_at.isnot(None))
    )).scalar()
    inapp["read_at_rows_all_channels"] = int(in_ev or 0)
    in_ev2 = (await db.execute(
        select(func.coalesce(func.sum(case((ServiceCommunicationRecipient.read_at.isnot(None), 1), else_=0)), 0))
        .select_from(ServiceCommunicationRecipient)
        .join(ServiceCommunication, ServiceCommunication.id == ServiceCommunicationRecipient.communication_id)
        .where(ServiceCommunicationRecipient.created_at >= since,
               ServiceCommunication.channels_json.notlike('%"push"%'))
    )).scalar()
    inapp["read_at_rows"] = int(in_ev2 or 0)

    # Device-level push attempts in window (linked to recipient rows in window via created_at on device row).
    dev_rows = (await db.execute(
        select(ServiceCommunicationDeviceDelivery.status, func.count(ServiceCommunicationDeviceDelivery.id))
        .where(ServiceCommunicationDeviceDelivery.created_at >= since)
        .group_by(ServiceCommunicationDeviceDelivery.status)
    )).all()
    for st, cnt in dev_rows:
        st_s = str(st)
        c = int(cnt)
        mobile["device_attempts"]["total"] += c
        if st_s in mobile["device_attempts"]:
            mobile["device_attempts"][st_s] += c

    # Failure categories (safe codes only — never message bodies or phone numbers).
    ledger_fail = (await db.execute(
        select(
            NotificationDelivery.channel, NotificationDelivery.failure_category,
            NotificationDelivery.failure_detail, NotificationDelivery.provider,
            func.count(NotificationDelivery.id),
        )
        .where(NotificationDelivery.created_at >= since, NotificationDelivery.status == "failed")
        .group_by(
            NotificationDelivery.channel, NotificationDelivery.failure_category,
            NotificationDelivery.failure_detail, NotificationDelivery.provider,
        )
        .order_by(func.count(NotificationDelivery.id).desc())
        .limit(40)
    )).all()
    mp_fail = (await db.execute(
        select(ServiceCommunicationRecipient.failure_category, func.count(ServiceCommunicationRecipient.id))
        .where(ServiceCommunicationRecipient.created_at >= since,
               ServiceCommunicationRecipient.status == "failed",
               ServiceCommunicationRecipient.failure_category.isnot(None))
        .group_by(ServiceCommunicationRecipient.failure_category)
        .order_by(func.count(ServiceCommunicationRecipient.id).desc())
        .limit(20)
    )).all()

    failure_reasons = [
        {
            "channel": str(ch), "category": str(cat) if cat else "uncategorized",
            "code": str(detail)[:80] if detail else None,
            "provider": str(prov) if prov else None, "count": int(cnt),
        }
        for ch, cat, detail, prov, cnt in ledger_fail
    ] + [
        {"channel": "mobile_push", "category": str(cat), "code": None, "provider": "fcm", "count": int(cnt)}
        for cat, cnt in mp_fail
    ]
    failure_reasons.sort(key=lambda r: -r["count"])
    failure_reasons = failure_reasons[:25]

    # Consent / opt-out events recorded in window (safeguard evidence).
    consent_counts = (await db.execute(
        select(NotificationConsentEvent.preference, NotificationConsentEvent.value, func.count(NotificationConsentEvent.id))
        .select_from(NotificationConsentEvent)
        .where(NotificationConsentEvent.created_at >= since)
        .group_by(NotificationConsentEvent.preference, NotificationConsentEvent.value)
        .limit(30)
    )).all()
    consent_events: list[dict] = [
        {"preference": str(pref), "enabled": bool(val), "count": int(cnt)}
        for pref, val, cnt in consent_counts
    ]

    # Campaign / broadcast summary.
    camp_rows = (await db.execute(
        select(ServiceCommunication.status, ServiceCommunication.communication_type, func.count(ServiceCommunication.id))
        .where(ServiceCommunication.created_at >= since)
        .group_by(ServiceCommunication.status, ServiceCommunication.communication_type)
    )).all()
    campaigns = [{"status": str(st), "type": str(tp), "count": int(cnt)} for st, tp, cnt in camp_rows]

    return {
        "generated_at": now.isoformat() + "Z",
        "window_days": days,
        "since": since.isoformat() + "Z",
        "to": now.isoformat() + "Z",
        "channels": {
            "sms": channels["sms"],
            "email": channels["email"],
            "web_push": channels["web_push"],
            "mobile_push": mobile,
            "in_app": inapp,
            "announcements": {"campaigns": campaigns, "total_created": sum(c["count"] for c in campaigns)},
        },
        "failure_reasons": failure_reasons,
        "consent_events": consent_events,
        "definitions": {
            "created": "Rows created in the window (recipient × channel delivery plans).",
            "queued_pending": "Status 'pending': not yet claimed by a sender (includes scheduled retries and quiet-hours holds).",
            "provider_accepted": "The external provider (SMS gateway, Resend, FCM, push service) accepted the message for delivery. NOT proof it reached or was shown on a device.",
            "delivered": "Delivered only when delivery evidence exists (delivered_at timestamp or explicit delivery status). FCM service communications stay 'provider_accepted' because FCM's message id does not prove device display.",
            "read": "opened_at (web push open event) or read_at (authenticated in-app read acknowledgement) — reliable read/open evidence only.",
            "failed": "Status 'failed' (terminal failure after retries or non-retryable error). For mobile push per-device rows, a device marked failed after another device on the same recipient succeeded is a deliberate duplicate-suppression step — read recipient status_counts for recipient-level outcomes.",
            "expired": "Expired before it could be delivered usefully (TTL / MAX_AGE / campaign expiry).",
            "skipped_opted_out": "Not sent because the recipient opted out (consent safeguard working as designed — not a failure).",
            "superseded_collapsed": "Cancelled before sending because a newer notification with the same collapse_key superseded it (duplicate/collapse prevention).",
            "idempotency": "notification_deliveries.idempotency_key has a DB UNIQUE constraint, so duplicate delivery rows per idempotency key are rejected at write time; duplicate_idempotency_rows checks rows minus distinct keys (= 0).",
        },
    }
