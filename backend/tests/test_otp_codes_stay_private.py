"""A one-time code is texted, never handed back (`debug_code`).

The live API on Railway runs with ENV=development - the Render-to-Railway
sync writes that - and with Texin configured. `debug_code` used to follow
ENV alone, so the API texted every code AND returned it: anyone could type
someone else's number into the storefront's sign-in, read "Test environment -
your code is ..." off the page and be signed in to that account. The code now
comes back only when nothing sent it anywhere (the log-only console stand-in
of development and tests), and never in production.

Also here: the storefront's sign-in text ends with the WebOTP origin-bound
line, so Chrome on Android can hand the code to the page and Safari can
suggest it for broka.co.ke only.
"""
import itertools
import logging

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient

from api.core.config import settings
from api.database import init_db, reset_engine
from main import app


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_otp_codes_stay_private.db"
    mp = pytest.MonkeyPatch()
    mp.setenv("DATABASE_URL", f"sqlite+aiosqlite:///{db_path}")
    reset_engine()
    yield
    mp.undo()


@pytest_asyncio.fixture(scope="module", autouse=True)
async def setup_db():
    await init_db()


@pytest_asyncio.fixture(scope="module")
async def client():
    async with AsyncClient(transport=ASGITransport(app=app), base_url="http://test") as ac:
        yield ac


_phones = itertools.count(1)


def _phone() -> str:
    return f"0745{next(_phones):06d}"


class LiveSMS:
    """Stands in for TexinSMS: a provider that really sends - it is not the
    console stand-in."""

    def __init__(self):
        self.sent: list[tuple[str, str]] = []
        self.last_message_id = None
        self.last_error = None

    async def send(self, phone, message):
        self.sent.append((phone, message))
        return True

    def code(self) -> str:
        return self.sent[-1][1].split(" ", 1)[0].replace("<#>", "").strip()


class LiveEmail:
    def __init__(self):
        self.sent: list[tuple[str, str]] = []

    async def send(self, to, subject, html, text):
        self.sent.append((to, subject))
        return True


@pytest.fixture
def env(monkeypatch):
    """Switch settings.env for one test (the settings object is frozen)."""
    before = settings.env

    def set_env(value: str):
        object.__setattr__(settings, "env", value)

    yield set_env
    object.__setattr__(settings, "env", before)


@pytest.fixture
def live_sms(monkeypatch):
    fake = LiveSMS()
    monkeypatch.setattr("api.domains.auth.service.get_sms_provider", lambda: fake)
    return fake


SMS_ROUTES = (
    ("/auth/otp/sign-in/request", lambda: {"phone": _phone()}),
    ("/auth/otp/request", lambda: {"phone": _phone()}),
)


class TestTheCodeIsNeverHandedBack:
    @pytest.mark.parametrize("environment", ["development", "test", "production"])
    @pytest.mark.parametrize("path,body", SMS_ROUTES)
    async def test_a_texted_code_is_not_in_the_response(self, client, env, live_sms, environment, path, body):
        # The Railway service's own setting is "development".
        env(environment)
        r = await client.post(path, json=body())
        assert r.status_code == 200, r.text
        assert "debug_code" not in r.json()
        assert live_sms.code() not in r.text
        assert len(live_sms.sent) == 1

    async def test_nor_a_password_reset_code(self, client, env, live_sms):
        env("development")
        # An account to reset: signed up on the website with its texted code.
        phone = _phone()
        await client.post("/auth/otp/sign-in/request", json={"phone": phone})
        verify = await client.post("/auth/otp/sign-in/verify", json={"phone": phone, "code": live_sms.code()})
        from tests.legal_payload import legal_payload
        reg = await client.post("/auth/otp/sign-in/register", json={
            "phone_verify_token": verify.json()["phone_verify_token"], "name": "Achieng Otieno",
            "legal_acceptance": legal_payload()})
        assert reg.status_code == 201, reg.text
        r = await client.post("/auth/password/forgot", json={"phone": phone})
        assert r.status_code == 200, r.text
        assert "debug_code" not in r.json()

    async def test_nor_an_emailed_code(self, client, env, monkeypatch):
        env("development")
        fake = LiveEmail()
        monkeypatch.setattr("api.domains.auth.service.get_email_provider", lambda: fake)
        r = await client.post("/auth/email/otp/request", json={"email": "wanjiru@example.com"})
        assert r.status_code == 200, r.text
        assert "debug_code" not in r.json()
        assert len(fake.sent) == 1

    async def test_the_code_is_in_no_log_line(self, client, env, live_sms, caplog):
        env("development")
        with caplog.at_level(logging.DEBUG):
            r = await client.post("/auth/otp/sign-in/request", json={"phone": _phone()})
        assert r.status_code == 200
        assert live_sms.code() not in caplog.text


class TestWithNothingToSendIt:
    async def test_development_and_tests_still_get_the_code(self, client, env):
        # No provider configured: the console stand-in logs that it sent
        # nothing, so the only way to try the flow is the code itself.
        for environment in ("development", "test"):
            env(environment)
            r = await client.post("/auth/otp/sign-in/request", json={"phone": _phone()})
            assert r.status_code == 200, r.text
            assert len(r.json()["debug_code"]) == settings.otp_length

    async def test_production_refuses_instead(self, client, env):
        env("production")
        r = await client.post("/auth/otp/sign-in/request", json={"phone": _phone()})
        assert r.status_code == 503
        assert "debug_code" not in r.text


class TestBrowsersCanReadTheCode:
    async def test_the_storefront_text_ends_with_the_origin_bound_line(self, client, live_sms):
        await client.post("/auth/otp/sign-in/request", json={"phone": _phone()})
        message = live_sms.sent[-1][1]
        code = live_sms.code()
        assert message.splitlines()[-1] == f"@broka.co.ke #{code}"
        assert message.startswith(f"{code} is your BROKA verification code.")
        assert len(message) <= 160

    async def test_the_apps_texts_are_as_they_were(self, client, live_sms):
        await client.post("/auth/otp/request", json={"phone": _phone()})
        assert "@broka.co.ke" not in live_sms.sent[-1][1]
        await client.post("/auth/otp/request", json={"phone": _phone(), "app_signature": "FA+9qCX9VSu"})
        retriever = live_sms.sent[-1][1]
        assert retriever.startswith("<#> ") and retriever.endswith("\nFA+9qCX9VSu")
        assert "@broka.co.ke" not in retriever
