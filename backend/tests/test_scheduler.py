import asyncio
import os
import uuid
from contextlib import asynccontextmanager
from types import SimpleNamespace

import pytest
import pytest_asyncio
from sqlalchemy import text

from api import database
from api.core import ops_metrics, workers
from api.core.config import settings


@pytest_asyncio.fixture(autouse=True)
async def clean_scheduler_state():
    ops_metrics.reset_for_tests()
    workers._local_scheduler_leases.clear()
    workers._postgres_lease_gates.clear()
    workers._lease_redis["client"] = None
    workers._lease_redis["loop"] = None
    yield
    client = workers._lease_redis.get("client")
    workers._lease_redis["client"] = None
    workers._lease_redis["loop"] = None
    if client is not None:
        try:
            await client.aclose()
        except Exception:
            pass
    workers._local_scheduler_leases.clear()
    workers._postgres_lease_gates.clear()


@pytest.fixture
def redis_url_override():
    previous = settings.redis_url

    def set_url(value):
        object.__setattr__(settings, "redis_url", value)

    yield set_url
    object.__setattr__(settings, "redis_url", previous)


class _FakeRedis:
    def __init__(self, *, failures=0, hang=False):
        self.failures = failures
        self.hang = hang
        self.set_calls = 0
        self.closed = False

    async def set(self, *_args, **_kwargs):
        self.set_calls += 1
        if self.set_calls <= self.failures:
            raise ConnectionError("redis unavailable")
        if self.hang:
            await asyncio.Event().wait()
        return True

    async def eval(self, *_args):
        return 1

    async def aclose(self):
        self.closed = True


class _FakeConnection:
    def __init__(self, engine):
        self.engine = engine

    async def __aenter__(self):
        self.engine.active += 1
        self.engine.max_active = max(self.engine.max_active, self.engine.active)
        return self

    async def __aexit__(self, *_args):
        self.engine.active -= 1

    async def execution_options(self, **_kwargs):
        return self

    async def scalar(self, *_args):
        return True

    async def execute(self, *_args):
        return None


class _FakeEngine:
    dialect = SimpleNamespace(name="postgresql")

    def __init__(self):
        self.active = 0
        self.max_active = 0

    def connect(self):
        return _FakeConnection(self)


def _fake_redis(monkeypatch, client):
    async def lease_client():
        return client

    monkeypatch.setattr(workers, "_lease_client", lease_client)


def _fake_postgres(monkeypatch, engine):
    monkeypatch.setattr(database, "engine", engine)

    async def no_redis(_name):
        return None

    monkeypatch.setattr(workers, "_redis_lease", no_redis)


def _fake_local(monkeypatch):
    monkeypatch.setattr(database, "engine", SimpleNamespace(dialect=SimpleNamespace(name="sqlite")))


@pytest.mark.asyncio
async def test_redis_unavailable_and_recovery_are_recorded(monkeypatch, redis_url_override):
    _fake_local(monkeypatch)
    redis_url_override("redis://localhost:6379/0")
    client = _FakeRedis(failures=1)
    _fake_redis(monkeypatch, client)

    async with workers.scheduler_lease("broka:scheduler:activity") as acquired:
        assert acquired is False
    async with workers.scheduler_lease("broka:scheduler:activity") as acquired:
        assert acquired is True

    mechanisms = ops_metrics.leases_snapshot()["broka_scheduler_activity"]["mechanisms"]
    assert mechanisms["redis"]["failure"] == 1
    assert mechanisms["redis"]["skipped"] == 1
    assert mechanisms["redis"]["acquired"] == 1
    assert mechanisms["redis"]["recovered"] == 1
    assert mechanisms["redis"]["released"] == 1
    assert "local" not in mechanisms


@pytest.mark.asyncio
async def test_lease_recovery_is_recorded_after_repeated_outages():
    for event in ("acquired", "failure", "acquired", "failure", "acquired"):
        ops_metrics.lease_event("broka:scheduler:activity", "redis", event)

    mechanisms = ops_metrics.leases_snapshot()["broka_scheduler_activity"]["mechanisms"]
    assert mechanisms["redis"]["acquired"] == 3
    assert mechanisms["redis"]["failure"] == 2
    assert mechanisms["redis"]["recovered"] == 2


@pytest.mark.asyncio
async def test_redis_timeout_is_bounded_and_skips_the_pass(monkeypatch, redis_url_override):
    _fake_local(monkeypatch)
    redis_url_override("redis://localhost:6379/0")
    _fake_redis(monkeypatch, _FakeRedis(hang=True))
    monkeypatch.setattr(workers, "SCHEDULER_ACQUIRE_TIMEOUT_SECONDS", 0.02)

    started = asyncio.get_running_loop().time()
    async with workers.scheduler_lease("broka:scheduler:activity") as acquired:
        assert acquired is False

    assert asyncio.get_running_loop().time() - started < 1
    mechanisms = ops_metrics.leases_snapshot()["broka_scheduler_activity"]["mechanisms"]
    assert mechanisms["redis"]["failure"] >= 1
    assert mechanisms["redis"]["skipped"] == 1
    assert "local" not in mechanisms


@pytest.mark.asyncio
async def test_database_fallback_is_used_only_when_redis_is_not_configured(
    monkeypatch, redis_url_override,
):
    _fake_local(monkeypatch)
    redis_url_override("")

    async with workers.scheduler_lease("broka:scheduler:activity") as acquired:
        assert acquired is True

    mechanisms = ops_metrics.leases_snapshot()["broka_scheduler_activity"]["mechanisms"]
    assert mechanisms["local"]["acquired"] == 1
    assert "redis" not in mechanisms


@pytest.mark.asyncio
async def test_redis_lease_loss_cancels_active_task(monkeypatch, redis_url_override):
    redis_url_override("redis://localhost:6379/0")

    class LostLeaseRedis(_FakeRedis):
        async def eval(self, *_args):
            return 0

    _fake_redis(monkeypatch, LostLeaseRedis())
    monkeypatch.setattr(workers, "_SCHEDULER_LEASE_RENEW_SECONDS", 0.01)
    cancelled = asyncio.Event()

    async def hanging_task():
        try:
            await asyncio.Event().wait()
        finally:
            cancelled.set()

    with pytest.raises(workers.SchedulerLeaseLost):
        async with workers.scheduler_lease("broka:scheduler:nudge"):
            await workers._run_task_timed("nudge", "lease_loss", hanging_task(), timeout=10)

    assert cancelled.is_set()
    mechanisms = ops_metrics.leases_snapshot()["broka_scheduler_nudge"]["mechanisms"]
    assert mechanisms["redis"]["expired"] == 1


@pytest.mark.asyncio
async def test_lease_loss_aborts_the_remaining_task_group(monkeypatch):
    calls = []

    async def fail_first(loop, task, awaitable, **_kwargs):
        calls.append(task)
        if hasattr(awaitable, "close"):
            awaitable.close()
        raise workers.SchedulerLeaseLost("lost")

    async def noop():
        return None

    monkeypatch.setattr(workers, "_run_task_timed", fail_first)
    with pytest.raises(workers.SchedulerLeaseLost):
        await workers._run_periodic_task_group(
            (("first", noop), ("second", noop)), "periodic",
        )
    assert calls == ["first"]


@pytest.mark.asyncio
async def test_periodic_shutdown_cancellation_precedes_lease_loss(monkeypatch):
    entered = asyncio.Event()
    calls = 0

    @asynccontextmanager
    async def lease(_name):
        nonlocal calls
        calls += 1
        if calls > 1:
            yield False
            return
        try:
            yield True
        except asyncio.CancelledError as exc:
            raise workers.SchedulerLeaseLost("lost during shutdown") from exc

    async def pass_group(_group=None):
        entered.set()
        await asyncio.Event().wait()

    monkeypatch.setattr(workers, "scheduler_lease", lease)
    monkeypatch.setattr(workers, "_periodic_sweep_pass", pass_group)
    task = asyncio.create_task(workers._periodic_sweep_loop(300))
    try:
        await asyncio.wait_for(entered.wait(), timeout=1)
        task.cancel()
        done, _ = await asyncio.wait({task}, timeout=0.2)
        assert task in done, "lease loss swallowed shutdown cancellation"
        assert task.cancelled()
    finally:
        workers._sweep_running = False
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)


@pytest.mark.asyncio
async def test_optional_maintenance_does_not_starve_urgent_tasks(monkeypatch):
    engine = _FakeEngine()
    _fake_postgres(monkeypatch, engine)
    names = {
        "optional": "broka:scheduler:periodic:maintenance",
        "auction": "broka:scheduler:nudge",
        "dispute": "broka:scheduler:periodic",
        "notification": "broka:scheduler:notification_outbox",
    }
    entered = {key: asyncio.Event() for key in names}
    release = {key: asyncio.Event() for key in names}
    acquired = {}

    async def hold(key):
        async with workers.scheduler_lease(names[key]) as allowed:
            acquired[key] = allowed
            entered[key].set()
            if allowed:
                await release[key].wait()

    tasks = []
    try:
        tasks.append(asyncio.create_task(hold("optional")))
        await asyncio.wait_for(entered["optional"].wait(), timeout=1)
        tasks.append(asyncio.create_task(hold("auction")))
        tasks.append(asyncio.create_task(hold("dispute")))
        await asyncio.wait_for(entered["auction"].wait(), timeout=1)
        await asyncio.wait_for(entered["dispute"].wait(), timeout=1)

        tasks.append(asyncio.create_task(hold("notification")))
        await asyncio.sleep(0)
        assert not entered["notification"].is_set()
        release["dispute"].set()
        await asyncio.wait_for(entered["notification"].wait(), timeout=1)
        assert acquired == {
            "optional": True, "auction": True, "dispute": True, "notification": True,
        }
        assert engine.max_active <= workers._POSTGRES_FALLBACK_TOTAL_LIMIT
    finally:
        for event in release.values():
            event.set()
        await asyncio.gather(*tasks, return_exceptions=True)

    assert engine.active == 0


@pytest.mark.asyncio
async def test_acquisition_timeout_and_cancellation_release_connections(monkeypatch):
    engine = _FakeEngine()
    _fake_postgres(monkeypatch, engine)
    monkeypatch.setattr(workers, "SCHEDULER_ACQUIRE_TIMEOUT_SECONDS", 0.02)
    entered = asyncio.Event()

    async def hold():
        async with workers.scheduler_lease("broka:scheduler:periodic:maintenance") as acquired:
            assert acquired is True
            entered.set()
            await asyncio.Event().wait()

    first = asyncio.create_task(hold())
    await asyncio.wait_for(entered.wait(), timeout=1)
    with pytest.raises(asyncio.TimeoutError):
        async with workers.scheduler_lease("broka:scheduler:activity"):
            pass
    assert engine.active == 1

    first.cancel()
    await asyncio.gather(first, return_exceptions=True)
    assert engine.active == 0

    async with workers.scheduler_lease("broka:scheduler:activity") as acquired:
        assert acquired is True
    assert engine.active == 0


@pytest.mark.asyncio
async def test_task_timeout_and_cancellation_release_database_connections(tmp_path, monkeypatch):
    from sqlalchemy.ext.asyncio import create_async_engine
    from sqlalchemy.orm import sessionmaker

    engine = create_async_engine(
        f"sqlite+aiosqlite:///{tmp_path / 'scheduler.db'}",
        poolclass=database.MeteredAsyncQueuePool,
        pool_size=1, max_overflow=0, connect_args={"check_same_thread": False},
    )
    monkeypatch.setattr(database, "engine", engine)
    monkeypatch.setattr(
        database, "AsyncSessionLocal",
        sessionmaker(engine, class_=database.AsyncSession, expire_on_commit=False),
    )
    started = asyncio.Event()

    async def hanging_query():
        async with database.AsyncSessionLocal() as db:
            await db.execute(text("SELECT 1"))
            started.set()
            await asyncio.Event().wait()

    try:
        with pytest.raises(asyncio.TimeoutError):
            await workers._run_task_timed("test", "timeout", hanging_query(), timeout=0.02)
        await asyncio.wait_for(started.wait(), timeout=1)
        assert database.pool_status()["checked_out"] == 0
        sample = ops_metrics.loops_snapshot()["test"]["tasks"]["timeout"]
        assert sample["timeouts"] == 1 and sample["failures"] == 1
        assert sample["db_queries"] == 1

        async def successful_query():
            async with database.AsyncSessionLocal() as db:
                await db.execute(text("SELECT 1"))

        await workers._run_task_timed("test", "timeout", successful_query())
        sample = ops_metrics.loops_snapshot()["test"]["tasks"]["timeout"]
        assert sample["retries"] == 1 and sample["successes"] == 1
        assert sample["db_queries"] == 2

        started.clear()
        task = asyncio.create_task(
            workers._run_task_timed("test", "cancelled", hanging_query(), timeout=10)
        )
        await asyncio.wait_for(started.wait(), timeout=1)
        task.cancel()
        await asyncio.gather(task, return_exceptions=True)
        assert database.pool_status()["checked_out"] == 0
        sample = ops_metrics.loops_snapshot()["test"]["tasks"]["cancelled"]
        assert sample["cancellations"] == 1
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_worker_termination_cleans_up_running_lease(monkeypatch):
    engine = _FakeEngine()
    _fake_postgres(monkeypatch, engine)
    started = asyncio.Event()

    async def hanging_nudge(_ctx):
        started.set()
        await asyncio.Event().wait()

    async def noop(*_args, **_kwargs):
        return None

    monkeypatch.setattr(workers, "task_check_interest_nudges", hanging_nudge)
    monkeypatch.setattr(workers, "task_close_due_auctions", noop)
    monkeypatch.setattr(workers, "task_notify_auctions_ending_soon", noop)
    monkeypatch.setattr(workers, "task_lapse_unpaid_auction_wins", noop)
    monkeypatch.setattr("api.domains.listings.sold_out.send_due_texts", noop)

    loop_task = asyncio.create_task(workers._nudge_loop(60))
    await asyncio.wait_for(started.wait(), timeout=1)
    loop_task.cancel()
    await asyncio.gather(loop_task, return_exceptions=True)

    assert engine.active == 0
    sample = ops_metrics.loops_snapshot()["nudge"]["tasks"]["availability_sweep"]
    assert sample["cancellations"] == 1


@pytest.mark.asyncio
async def test_postgres_task_connection_metrics(monkeypatch):
    postgres_url = os.getenv("POSTGRES_TEST_URL")
    if not postgres_url or database.engine.dialect.name != "postgresql":
        pytest.skip("PostgreSQL metrics integration test requires POSTGRES_TEST_URL")
    from sqlalchemy.ext.asyncio import create_async_engine
    from sqlalchemy.orm import sessionmaker

    engine = create_async_engine(
        postgres_url, poolclass=database.MeteredAsyncQueuePool,
        pool_size=1, max_overflow=0,
    )
    database._instrument_pool(engine)
    monkeypatch.setattr(database, "engine", engine)
    monkeypatch.setattr(
        database, "AsyncSessionLocal",
        sessionmaker(engine, class_=database.AsyncSession, expire_on_commit=False),
    )

    async def query():
        async with database.AsyncSessionLocal() as db:
            await db.execute(text("SELECT 1"))

    try:
        await workers._run_task_timed("integration", "postgres_query", query())
        sample = ops_metrics.loops_snapshot()["integration"]["tasks"]["postgres_query"]
        assert sample["db_queries"] == 1
        assert sample["db_connection_acquisitions"] >= 1
        assert sample["db_connection_releases"] >= 1
    finally:
        await engine.dispose()


@pytest.mark.asyncio
async def test_redis_two_competing_instances(redis_url_override):
    redis_url = os.getenv("REDIS_URL")
    if not redis_url:
        pytest.skip("Redis integration test requires REDIS_URL")
    redis_url_override(redis_url)
    name = f"broka:test:scheduler:{uuid.uuid4()}"
    first_entered = asyncio.Event()
    release_first = asyncio.Event()
    second_result = []

    async def first():
        async with workers.scheduler_lease(name) as acquired:
            assert acquired is True
            first_entered.set()
            await release_first.wait()

    async def second():
        await first_entered.wait()
        async with workers.scheduler_lease(name) as acquired:
            second_result.append(acquired)

    first_task = asyncio.create_task(first())
    await asyncio.wait_for(first_entered.wait(), timeout=2)
    second_task = asyncio.create_task(second())
    await asyncio.wait_for(second_task, timeout=2)
    assert second_result == [False]
    release_first.set()
    await asyncio.wait_for(first_task, timeout=2)

    async with workers.scheduler_lease(name) as acquired:
        assert acquired is True
    snapshot = ops_metrics.leases_snapshot()[ops_metrics._part(name)]["mechanisms"]
    assert snapshot["redis"]["acquired"] >= 2
    assert snapshot["redis"]["contended"] == 1
    assert snapshot["redis"]["released"] >= 2


@pytest.mark.asyncio
async def test_postgres_two_competing_instances(redis_url_override):
    postgres_url = os.getenv("POSTGRES_TEST_URL")
    if not postgres_url or database.engine.dialect.name != "postgresql":
        pytest.skip("PostgreSQL integration test requires POSTGRES_TEST_URL")
    redis_url_override("")
    name = f"broka:test:postgres:{uuid.uuid4()}"
    first_entered = asyncio.Event()
    release_first = asyncio.Event()
    second_result = []

    async def first():
        async with workers.scheduler_lease(name, urgent=True) as acquired:
            assert acquired is True
            first_entered.set()
            await release_first.wait()

    async def second():
        await first_entered.wait()
        async with workers.scheduler_lease(name, urgent=True) as acquired:
            second_result.append(acquired)

    first_task = asyncio.create_task(first())
    await asyncio.wait_for(first_entered.wait(), timeout=2)
    second_task = asyncio.create_task(second())
    await asyncio.wait_for(second_task, timeout=2)
    assert second_result == [False]
    release_first.set()
    await asyncio.wait_for(first_task, timeout=2)

    async with workers.scheduler_lease(name, urgent=True) as acquired:
        assert acquired is True
    snapshot = ops_metrics.leases_snapshot()[ops_metrics._part(name)]["mechanisms"]
    assert snapshot["postgresql"]["acquired"] >= 2
    assert snapshot["postgresql"]["contended"] == 1
    assert snapshot["postgresql"]["released"] >= 2
