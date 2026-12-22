import asyncio
import time

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

import main as app_main
from api import database


class _FakeSession:
    def __init__(self, behavior, sessions):
        self.behavior = behavior
        self.sessions = sessions
        self.exited = False

    async def __aenter__(self):
        self.sessions.append(self)
        return self

    async def __aexit__(self, exc_type, exc, traceback):
        self.exited = True

    async def execute(self, _statement):
        if self.behavior == "error":
            raise ConnectionError("database unavailable")
        if self.behavior == "hang":
            await asyncio.Event().wait()


@pytest_asyncio.fixture
async def client():
    async with AsyncClient(transport=ASGITransport(app=app_main.app), base_url="http://test") as value:
        yield value


@pytest.fixture(autouse=True)
def clear_schema_cache():
    database.reset_schema_validation_cache()
    yield
    database.reset_schema_validation_cache()


def _schema_result():
    return {
        "current": True,
        "current_version": database.SCHEMA_VERSION,
        "required_version": database.SCHEMA_VERSION,
        "versions": [],
        "missing": {},
        "missing_indexes": {},
    }


def _install_database(monkeypatch, behavior="ok"):
    sessions = []

    def session_factory():
        return _FakeSession(behavior, sessions)

    monkeypatch.setattr(database, "AsyncSessionLocal", session_factory)
    return sessions


def _install_schema(monkeypatch, result=None, error=None):
    calls = []

    async def schema_status():
        calls.append(1)
        if error is not None:
            raise error
        return result or _schema_result()

    monkeypatch.setattr(database, "schema_status", schema_status)
    return calls


@pytest.mark.asyncio
async def test_repeated_ready_requests_reuse_schema_validation(client, monkeypatch):
    sessions = _install_database(monkeypatch)
    schema_calls = _install_schema(monkeypatch)

    for _ in range(3):
        response = await client.get("/ready")
        assert response.status_code == 200, response.text
        assert response.json()["schema"] == "ok"

    assert len(schema_calls) == 1
    assert len(sessions) == 3
    assert all(session.exited for session in sessions)


@pytest.mark.asyncio
async def test_ready_database_failure_closes_session_without_schema_inspection(client, monkeypatch):
    sessions = _install_database(monkeypatch, "error")
    schema_calls = _install_schema(monkeypatch)

    response = await client.get("/ready")

    assert response.status_code == 503
    assert response.json()["db"] == "error"
    assert response.json()["schema"] == "error"
    assert schema_calls == []
    assert len(sessions) == 1 and sessions[0].exited


@pytest.mark.asyncio
async def test_ready_database_timeout_is_bounded_and_closes_session(client, monkeypatch):
    sessions = _install_database(monkeypatch, "hang")
    schema_calls = _install_schema(monkeypatch)
    monkeypatch.setattr(app_main, "READY_DB_TIMEOUT_SECONDS", 0.05)

    started = time.monotonic()
    response = await asyncio.wait_for(client.get("/ready"), timeout=1)

    assert response.status_code == 503
    assert time.monotonic() - started < 1
    assert schema_calls == []
    assert len(sessions) == 1 and sessions[0].exited


@pytest.mark.asyncio
async def test_ready_is_bounded_under_database_connection_pressure(client, monkeypatch):
    sessions = _install_database(monkeypatch, "hang")
    schema_calls = _install_schema(monkeypatch)
    monkeypatch.setattr(app_main, "READY_DB_TIMEOUT_SECONDS", 0.02)

    responses = await asyncio.gather(*(client.get("/ready") for _ in range(5)))

    assert all(response.status_code == 503 for response in responses)
    assert len(sessions) == 5 and all(session.exited for session in sessions)
    assert schema_calls == []


@pytest.mark.asyncio
async def test_failed_schema_validation_is_not_repeated_on_every_probe(client, monkeypatch):
    _install_database(monkeypatch)
    schema_calls = _install_schema(monkeypatch, error=RuntimeError(" incompatible schema "))

    first = await client.get("/ready")
    second = await client.get("/ready")

    assert first.status_code == 503
    assert second.status_code == 503
    assert len(schema_calls) == 1


@pytest.mark.asyncio
async def test_redis_failure_degrades_ready_without_taking_it_out_of_rotation(client, monkeypatch):
    _install_database(monkeypatch)
    _install_schema(monkeypatch)
    previous_redis_url = app_main.settings.redis_url
    object.__setattr__(app_main.settings, "redis_url", "redis://localhost:6379/0")

    class FakeRedis:
        closed = False

        async def ping(self):
            raise ConnectionError("redis unavailable")

        async def aclose(self):
            self.closed = True

    fake = FakeRedis()
    monkeypatch.setattr("redis.asyncio.from_url", lambda *args, **kwargs: fake)

    try:
        response = await client.get("/ready")

        assert response.status_code == 200
        assert response.json()["degraded"] is True
        assert response.json()["redis"] == "error"
        assert fake.closed is True
    finally:
        object.__setattr__(app_main.settings, "redis_url", previous_redis_url)


@pytest.mark.asyncio
async def test_health_and_live_remain_process_liveness_endpoints(client):
    health = await client.get("/health")
    live = await client.get("/live")

    assert health.status_code == 200
    assert health.json() == {"status": "healthy", "version": "6.0.0"}
    assert live.status_code == 200
    assert live.json() == {"alive": True}
