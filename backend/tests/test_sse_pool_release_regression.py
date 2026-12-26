"""Release Gate F regression — SSE streams must not pin pooled DB connections.

Before the fix, `/admin/alerts/stream` used `require_permission` (which queries via
`get_db` -> `_load_user`) and returned a `StreamingResponse` without ending that
session's transaction. FastAPI keeps `get_db` open until the stream finishes, so
every open browser tab pinned 1 DB connection `idle in transaction` for minutes;
with pool ceiling 3+2 per worker, a handful of tabs exhausted the pool and
/auth/me timed out after 10s and returned 503.

This test holds a real SSE stream OPEN at its first frame and measures the
connection-pool checkout delta for the request: it must be 0.
"""
from __future__ import annotations

import asyncio
import uuid

import pytest
import pytest_asyncio
from sqlalchemy import event as sa_event

from api import database
from api.database import AsyncSessionLocal, User, init_db, reset_engine
from main import app
from tests.admin_support import make_admin_session_headers


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "gate_sse_pool.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    mp.setenv("ENV", "test")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()


@pytest.mark.asyncio
async def test_sse_stream_holds_zero_pooled_connections_while_open():
    user = User(
        name="SSE Pool Gate Admin",
        phone=f"+2547{uuid.uuid4().hex[:10]}",
        email=f"{uuid.uuid4().hex[:10]}@ssepool.test",
        password_hash="x",
        is_admin=True,
    )
    async with AsyncSessionLocal() as s:
        s.add(user)
        await s.commit()
        await s.refresh(user)

    headers = await make_admin_session_headers(user)
    # Works for both QueuePool (SQLite/Prod PG) and NullPool (test PG plugin).
    live_checkouts = [0]

    def _on_checkout(dbapi_conn, connection_record, connection_proxy):
        live_checkouts[0] += 1

    def _on_checkin(dbapi_conn, connection_record):
        live_checkouts[0] -= 1

    sync_pool = database.engine.sync_engine.pool
    sa_event.listen(sync_pool, "checkout", _on_checkout)
    sa_event.listen(sync_pool, "checkin", _on_checkin)
    baseline_live = live_checkouts[0]
    checkedout_at_open_stream: list[int] = []
    received: list[dict] = []

    async def receive():
        if checkedout_at_open_stream:
            return {"type": "http.disconnect"}
        return {"type": "http.request", "body": b"", "more_body": False}

    async def send(message):
        received.append(message)
        if message["type"] == "http.response.body" and message.get("body") and not checkedout_at_open_stream:
            # Generator is suspended at yield OUTSIDE its poll session block,
            # and dependency get_db was released before StreamingResponse began.
            checkedout_at_open_stream.append(live_checkouts[0] - baseline_live)

    scope = {
        "type": "http",
        "asgi": {"version": "3.0", "spec_version": "2.5"},
        "http_version": "1.1",
        "method": "GET",
        "path": "/admin/alerts/stream",
        "raw_path": b"/admin/alerts/stream",
        "query_string": b"",
        "headers": [(b"authorization", headers["Authorization"].encode())],
        "scheme": "http",
        "server": ("test", 80),
        "client": ("test", 51234),
    }
    try:
        await asyncio.wait_for(app(scope, receive, send), timeout=30)
    finally:
        sa_event.remove(sync_pool, "checkout", _on_checkout)
        sa_event.remove(sync_pool, "checkin", _on_checkin)

    assert received and received[0]["type"] == "http.response.start"
    assert received[0]["status"] == 200, f"unexpected SSE start: {received[:2]}"
    assert checkedout_at_open_stream, f"SSE never emitted a frame: {received[:3]}"
    assert checkedout_at_open_stream[0] == 0, (
        f"Open SSE stream held {checkedout_at_open_stream[0]} pooled DB connection(s) at yield point "
        "(expected 0: release dependency session before streaming, close poll session before yielding)"
    )
