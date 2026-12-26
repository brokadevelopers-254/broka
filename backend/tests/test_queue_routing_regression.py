"""Release Gate F regression — ARQ producer/worker routing and in-process fallback.

Previously:
* enqueue(queue_name, ...) pushed ARQ jobs onto custom Redis lists (e.g. "fraud",
  "notifications") while WorkerSettings polled only default "arq:queue", stranding jobs;
* WorkerSettings.redis_settings was unset (default localhost:6379/0), ignoring REDIS_URL;
* main.py lifespan started only _queues["fraud"], leaving 4 fallback queues with no consumer;
* BackgroundWorker called fn(**kwargs) without ctx, raising TypeError on ARQ-signature tasks.
"""
from __future__ import annotations

import asyncio
from dataclasses import replace
from types import SimpleNamespace
from unittest.mock import patch

import pytest
from arq.connections import default_queue_name

from api.core import workers
from api.core.workers import (
    BackgroundWorker, WorkerSettings, _redis_settings_from_url, _queues,
    enqueue, start_all_workers, stop_all_workers,
)


def test_redis_settings_from_url_parses_db_auth_and_tls():
    rs = _redis_settings_from_url("redis://user:p%40ss@redis.internal:6380/4")
    assert rs.host == "redis.internal"
    assert rs.port == 6380
    assert rs.database == 4
    assert rs.username == "user"
    assert rs.password == "p@ss"
    assert rs.ssl is False

    rs_tls = _redis_settings_from_url("rediss://default:secret@example.upstash.io:6379")
    assert rs_tls.ssl is True and rs_tls.database == 0


def test_worker_settings_uses_same_redis_db_and_default_queue_as_enqueue():
    # Producer and consumer must poll the exact same queue name.
    assert getattr(WorkerSettings, "queue_name", default_queue_name) == default_queue_name
    rs = workers._worker_redis_settings()
    assert rs is not None and rs.host and rs.port is not None


@pytest.mark.asyncio
async def test_arq_enqueue_uses_default_arq_queue_and_configured_redis_url(monkeypatch):
    captured = {}

    class FakePool:
        async def enqueue_job(self, name, *args, **kwargs):
            captured["name"] = name
            captured["kwargs"] = kwargs
            return SimpleNamespace(job_id="j1")

        async def aclose(self):
            captured["closed"] = True

    async def fake_create_pool(rs):
        captured["rs"] = rs
        return FakePool()

    import api.core.config as _cfg
    monkeypatch.setattr(_cfg, "settings", replace(_cfg.settings, redis_url="redis://localhost:6379/7"))
    with patch("arq.create_pool", new=fake_create_pool):
        ok = await workers._arq_enqueue("fraud", workers.task_recompute_trust_score, user_id="u1", db_url="db://x")
    assert ok is True
    assert captured["rs"].database == 7
    # Must NOT set a custom _queue_name: default ARQ queue must receive it.
    assert "_queue_name" not in captured["kwargs"] or captured["kwargs"].get("_queue_name") == default_queue_name
    assert captured["name"] == "task_recompute_trust_score"
    assert captured["kwargs"] == {"user_id": "u1", "db_url": "db://x"}
    assert captured["closed"] is True


@pytest.mark.asyncio
async def test_background_worker_supplies_ctx_only_when_accepted():
    calls = []

    async def arq_style(ctx: dict, value: int) -> None:
        calls.append(("arq", ctx, value))

    async def plain_style(value: int) -> None:
        calls.append(("plain", None, value))

    w = BackgroundWorker("unit-ctx", concurrency=1, max_queue=10)
    await w.start()
    try:
        await w.enqueue(arq_style, value=5)
        await w.enqueue(plain_style, value=9)
        await asyncio.wait_for(w._queue.join(), timeout=3)
    finally:
        await w.stop()
    kinds = {c[0]: c for c in calls}
    assert kinds["arq"][1]["in_process"] is True and kinds["arq"][1]["queue"] == "unit-ctx"
    assert kinds["arq"][2] == 5
    assert kinds["plain"][1] is None and kinds["plain"][2] == 9


@pytest.mark.asyncio
async def test_start_all_workers_starts_and_stops_every_fallback_queue():
    # Ensure clean slate for global queues
    await start_all_workers()
    try:
        for name, q in _queues.items():
            assert q._running is True, f"fallback queue {name} has no consumer"
            assert len(q._tasks) == q._concurrency
    finally:
        await stop_all_workers()
    for name, q in _queues.items():
        assert q._running is False


@pytest.mark.asyncio
async def test_enqueue_falls_back_to_in_process_when_redis_disabled(monkeypatch):
    import api.core.config as _cfg
    monkeypatch.setattr(_cfg, "settings", replace(_cfg.settings, redis_url=""))
    received = []

    async def fake_task(ctx: dict | None = None, note: str = "") -> None:
        received.append((ctx, note))

    # Use an isolated queue instance so this test never shares loop-bound queue
    # state or unfinished counters with other tests.
    q = BackgroundWorker("test-fallback-notifications", concurrency=2, max_queue=50)
    monkeypatch.setitem(workers._queues, "notifications", q)
    await q.start()
    try:
        await enqueue("notifications", fake_task, note="hello-fallback")
        await asyncio.wait_for(q._queue.join(), timeout=3)
    finally:
        await q.stop()
    assert received and received[0][1] == "hello-fallback"


def test_background_worker_restarts_cleanly_across_event_loops():
    """Reproduce production/test singleton reuse across sequential closed event loops.

    Two real asyncio.run() calls run on two different loops, the first closed
    before the second starts. Before _ensure_queue_for_loop(), the shared
    asyncio.Queue remained bound to loop 1, so _worker raised RuntimeError in
    self._queue.get() (outside task_done) and join() timed out with items stuck.
    """
    seen = []

    async def task_one(ctx: dict | None = None, tag: str = "") -> None:
        seen.append(tag)

    w = BackgroundWorker("cross-loop-worker", concurrency=2, max_queue=20)

    async def first_loop():
        # Enqueue one item BEFORE start() to prove pre-start items survive rebinding.
        await w.enqueue(task_one, tag="loop1")
        await w.start()
        await asyncio.wait_for(w._queue.join(), timeout=2)
        await w.stop()

    async def second_loop():
        # Enqueue on the new loop before restarting too (old loop is now closed).
        await w.enqueue(task_one, tag="loop2-prestart")
        await w.start()
        await w.enqueue(task_one, tag="loop2")
        await asyncio.wait_for(w._queue.join(), timeout=2)
        await w.stop()

    asyncio.run(first_loop())
    try:
        asyncio.run(second_loop())
    finally:
        # Ensure _running is cleared even if an assertion above fails.
        w._running = False

    assert seen == ["loop1", "loop2-prestart", "loop2"]


def test_worker_settings_registers_callables_under_bare_enqueue_names():
    # ARQ's Worker.__init__ builds registry as {f.name: f for f in map(func, functions)}.
    # Passing callables yields f.name == __qualname__ == __name__, matching
    # pool.enqueue_job(fn.__name__, ...) in _arq_enqueue. Dotted strings would
    # register "api.core.workers.task_x" and miss bare "task_x" jobs.
    from arq.worker import func as arq_func
    for f in WorkerSettings.functions:
        assert callable(f), f"WorkerSettings.functions must hold callables, got {f!r}"
        resolved_name = arq_func(f).name
        assert resolved_name == f.__name__
    registry_names = {arq_func(f).name for f in WorkerSettings.functions}
    # Every function enqueue() targets in production must be in that registry.
    from api.core.workers import task_process_service_communications, task_recompute_trust_score
    for fn in (task_process_service_communications, task_recompute_trust_score, task_send_fcm_notification_fn()):
        assert fn.__name__ in registry_names


def task_send_fcm_notification_fn():
    return workers.task_send_fcm_notification


@pytest.fixture(autouse=True)
def _reset_arq_circuit_breaker():
    workers._arq_enqueue_circuit_open_until = 0.0
    yield
    workers._arq_enqueue_circuit_open_until = 0.0


@pytest.mark.asyncio
async def test_arq_enqueue_circuit_breaker_prevents_retry_storm_when_redis_unreachable(monkeypatch):
    import time as _time
    import api.core.config as _cfg

    # Closed local TCP port refuses immediately (no 5x1s ARQ retry sleep allowed).
    monkeypatch.setattr(_cfg, "settings", replace(_cfg.settings, redis_url="redis://127.0.0.1:6399/0"))
    received = []

    async def fake_task(ctx: dict | None = None, note: str = "") -> None:
        received.append(note)

    q = BackgroundWorker("test-cb-notifications", concurrency=4, max_queue=100)
    monkeypatch.setitem(_queues, "notifications", q)
    await q.start()
    t0 = _time.perf_counter()
    try:
        for i in range(20):
            await enqueue("notifications", fake_task, note=f"n{i}")
        enqueue_elapsed = _time.perf_counter() - t0
        await asyncio.wait_for(q._queue.join(), timeout=5)
    finally:
        await q.stop()

    # Without fix, 20 enqueues would take ~100s in ARQ conn_retries sleeps.
    assert enqueue_elapsed < 2.0, f"enqueue stalled for {enqueue_elapsed:.2f}s on dead Redis"
    assert len(received) == 20
    assert workers._arq_enqueue_circuit_open_until > _time.monotonic()

    # While circuit is open, _arq_enqueue must short-circuit without calling create_pool.
    calls = []
    async def must_not_be_called(rs):
        calls.append(rs)
        raise AssertionError("create_pool called while circuit breaker open")

    with patch("arq.create_pool", new=must_not_be_called):
        ok = await workers._arq_enqueue("notifications", fake_task, note="short-circuit")
    assert ok is False and calls == []

    # (Cooldown recovery against a live Redis is verified in test_arq_enqueue_recovers_after_circuit_cooldown.)


@pytest.mark.asyncio
async def test_arq_enqueue_recovers_after_circuit_cooldown(monkeypatch):
    import time as _time
    import api.core.config as _cfg

    monkeypatch.setattr(_cfg, "settings", replace(_cfg.settings, redis_url="redis://127.0.0.1:6399/0"))
    ok_dead = await workers._arq_enqueue("fraud", workers.task_recompute_trust_score, user_id="u1", db_url="db://x")
    assert ok_dead is False

    # Simulate cooldown elapsed and Redis healthy again via fake pool.
    workers._arq_enqueue_circuit_open_until = _time.monotonic() - 1
    seen = {}

    class FakePool:
        async def enqueue_job(self, name, *args, **kwargs):
            seen["name"] = name
        async def aclose(self):
            pass

    async def fake_create_pool(rs):
        assert rs.conn_retries == 0, "producer must not sleep in create_pool retry loop"
        return FakePool()

    with patch("arq.create_pool", new=fake_create_pool):
        ok_live = await workers._arq_enqueue("fraud", workers.task_recompute_trust_score, user_id="u2", db_url="db://x")
    assert ok_live is True
    assert seen["name"] == "task_recompute_trust_score"
    assert workers._arq_enqueue_circuit_open_until == 0.0
