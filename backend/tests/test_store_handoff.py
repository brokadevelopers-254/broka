"""Store details & web chat backend handoff contracts (docs/BACKEND_HANDOFF.md).

Covers:
  1. owner.profile_photo as a public, browser-loadable image URL (never raw
     base64 on a store payload, and no owner phone/email/id alongside it);
  2. store.response_minutes measured from this store's listing threads AND
     its listing-less shop threads, live on GET, null below the sample floor
     and for threads opened before the window;
  4. POST /stores/{store_id}/reviews - conversation- or deal-eligible, store
     attribution on multi-store owners, 401/403/409/422, race-safe duplicate
     guard, X-Idempotency-Key replay and per-user rate limiting;
  5. opt-in store public phone: hidden by default, never the owner's personal
     phone or legacy official_phone, rendered by /store/<slug> only when set;
  6. physical store location fields (approx_lat/approx_lng public, exact pin
     owner-only; virtual store publishes no map point).
"""
from __future__ import annotations

import asyncio
import itertools
import json
import uuid
from datetime import datetime, timedelta
from urllib.parse import urlsplit

import pytest
import pytest_asyncio
from httpx import ASGITransport, AsyncClient
from sqlalchemy import select

from main import app
from api.core.config import settings
from api.core.rate_limit import RateLimiter
from api.database import (
    AccountType, AsyncSessionLocal, Deal, DealStatus, Listing, NegotiationMessage, Review,
    SellerTier,
    User, init_db, reset_engine,
)
from api.models.media import MediaAsset, MediaBlob
from api.models.store import Store
from api.security import create_access_token
from api.domains.stores import router as stores_router

_seq = itertools.count(1)


@pytest.fixture(scope="module", autouse=True)
def set_test_db(tmp_path_factory):
    db_path = tmp_path_factory.mktemp("data") / "test_store_handoff.db"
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


def _auth(token: str) -> dict:
    return {"Authorization": f"Bearer {token}"}


async def _user(name: str, *, email: str | None = None, seller: bool = False) -> tuple[str, dict]:
    async with AsyncSessionLocal() as db:
        user = User(
            name=name,
            phone=f"+25470{next(_seq):07d}"[:13],
            email=email or f"user{next(_seq)}@private-example.test",
            password_hash="x",
            phone_verified=True,
            account_type=AccountType.buyer_seller if seller else AccountType.buyer,
            seller_tier=SellerTier.long_term if seller else None,
        )
        db.add(user)
        await db.commit()
        return user.id, _auth(create_access_token({"sub": user.id}))


async def _store(owner_id: str, name: str, *, store_type: str = "physical",
                 lat: float | None = -1.2921, lng: float | None = 36.8219,
                 official_phone: str | None = None) -> Store:
    async with AsyncSessionLocal() as db:
        store = Store(
            owner_id=owner_id, name=name,
            slug=f"shop-{next(_seq)}-{uuid.uuid4().hex[:6]}",
            category="Electronics", store_type=store_type,
            lat=lat, lng=lng, official_phone=official_phone,
            opening_hours='{"monday": {"open": "08:00", "close": "17:00"}}' if store_type == "physical" else None,
        )
        db.add(store)
        await db.commit()
        await db.refresh(store)
        return store


async def _listing(seller_id: str, store_id: str | None, name: str = "Phone") -> str:
    async with AsyncSessionLocal() as db:
        listing = Listing(
            seller_id=seller_id, name=name, category="Electronics", price=20_000.0,
            store_id=store_id, lat=-1.28, lng=36.82,
        )
        db.add(listing)
        await db.commit()
        return listing.id


async def _deal(seller_id: str, buyer_id: str, listing_id: str,
                status: DealStatus = DealStatus.released) -> str:
    async with AsyncSessionLocal() as db:
        deal = Deal(
            listing_id=listing_id, seller_id=seller_id, buyer_id=buyer_id,
            agreed_price=20_000.0, commission=0, status=status,
            created_at=datetime.utcnow() - timedelta(days=1),
        )
        db.add(deal)
        await db.commit()
        return deal.id


async def _message(*, buyer_id: str, sender_id: str, role: str,
                   listing_id: str | None = None, store_id: str | None = None,
                   at: datetime | None = None, via_ai: bool = False) -> None:
    async with AsyncSessionLocal() as db:
        db.add(NegotiationMessage(
            listing_id=listing_id, store_id=store_id,
            sender_id=sender_id, role=role,
            recipient_role=("seller" if role == "buyer" else "buyer") if role != "broker" else "seller",
            content="message text", buyer_id=buyer_id, via_ai=via_ai, msg_type="text",
            created_at=at or datetime.utcnow(),
        ))
        await db.commit()


async def _pair(*, listing_id: str | None, store_id: str | None,
                buyer_id: str, owner_id: str, minutes: float, start: datetime) -> None:
    await _message(buyer_id=buyer_id, sender_id=buyer_id, role="buyer",
                   listing_id=listing_id, store_id=store_id, at=start)
    await _message(buyer_id=buyer_id, sender_id=owner_id, role="seller",
                   listing_id=listing_id, store_id=store_id,
                   at=start + timedelta(minutes=minutes))


# ── 1. Owner profile photo ──────────────────────────────────────────────────


class TestOwnerProfilePhoto:
    @pytest.mark.asyncio
    async def test_profile_photo_is_a_public_image_url_and_no_pii_rides_along(self, client):
        owner_id, _ = await _user("Jane Wanjiru", email="jane.private@example.test")
        asset_id = str(uuid.uuid4())
        key = f"img/{asset_id}/thumb.webp"
        photo_bytes = b"RIFF\x00\x00\x00\x00WEBPvp8-test-bytes"
        async with AsyncSessionLocal() as db:
            db.add(MediaAsset(
                id=asset_id, owner_id=owner_id, purpose="avatar", storage="db",
                width=480, height=480, sha256="x",
                variants=json.dumps({"thumb": {"key": key, "w": 480, "h": 480}}),
            ))
            db.add(MediaBlob(key=key, content_type="image/webp", data=photo_bytes))
            user = await db.get(User, owner_id)
            user.profile_photo_id = asset_id
            # Legacy base64 also present: the asset URL must win, not megabytes of base64.
            user.profile_photo = "/9j/" + "A" * 8000
            await db.commit()
        store = await _store(owner_id, "Clanix Photo")

        payload = (await client.get(f"/stores/{store.id}")).json()
        owner = payload["owner"]
        photo = owner["profile_photo"]
        assert isinstance(photo, str) and photo
        assert not photo.startswith("data:") and len(photo) < 500
        path = urlsplit(photo).path
        # Browser without any auth header can load it, same route pattern as logos.
        res = await client.get(path)
        assert res.status_code == 200 and res.content == photo_bytes
        assert "image/webp" in res.headers["content-type"]
        for forbidden in ("id", "phone", "email"):
            assert forbidden not in owner
        assert "jane.private@example.test" not in str(payload)

        # Slug endpoint (used by GET /stores/slug/<slug> on the web) and directory agree.
        by_slug = (await client.get(f"/stores/slug/{store.slug}")).json()
        assert by_slug["owner"]["profile_photo"] == photo
        directory = (await client.get("/stores", params={"limit": 100})).json()
        listed = next(s for s in directory if s["id"] == store.id)
        assert listed["owner"]["profile_photo"] == photo
        # Exact pin never leaves on a public payload; approximate point does.
        assert "lat" not in payload and "lng" not in payload
        assert payload["approx_lat"] is not None and payload["approx_lng"] is not None

    @pytest.mark.asyncio
    async def test_legacy_asset_url_profile_photo_resolves_to_the_public_thumb(self, client):
        owner_id, _ = await _user("Legacy Asset Owner")
        asset_id = str(uuid.uuid4())
        key = f"img/{asset_id}/thumb.webp"
        photo_bytes = b"RIFF\x00\x00\x00\x00WEBPvp8-legacy-bytes"
        async with AsyncSessionLocal() as db:
            db.add(MediaAsset(
                id=asset_id, owner_id=owner_id, purpose="avatar", storage="db",
                width=480, height=480, sha256="x",
                variants=json.dumps({"thumb": {"key": key, "w": 480, "h": 480}}),
            ))
            db.add(MediaBlob(key=key, content_type="image/webp", data=photo_bytes))
            user = await db.get(User, owner_id)
            # Older app build stored BROKA's own asset URL, not the asset id.
            user.profile_photo_id = None
            user.profile_photo = f"/media/i/{key}"
            await db.commit()
        store = await _store(owner_id, "Legacy Asset Shop")

        payload = (await client.get(f"/stores/slug/{store.slug}")).json()
        photo = payload["owner"]["profile_photo"]
        assert isinstance(photo, str) and photo and not photo.startswith("data:")
        path = urlsplit(photo).path
        assert path == f"/media/i/{key}"
        res = await client.get(path)
        assert res.status_code == 200 and res.content == photo_bytes

    @pytest.mark.asyncio
    async def test_unconverted_base64_or_missing_photo_is_null_not_base64(self, client):
        owner_id, _ = await _user("Legacy Photo")
        async with AsyncSessionLocal() as db:
            u = await db.get(User, owner_id)
            u.profile_photo = "/9j/" + "B" * 50_000
            await db.commit()
        store = await _store(owner_id, "Legacy Photo Shop")
        payload = (await client.get(f"/stores/{store.id}")).json()
        assert payload["owner"]["profile_photo"] is None
        assert len(str(payload)) < 20_000

        bare_owner, _ = await _user("No Photo")
        bare_store = await _store(bare_owner, "Bare Photo Shop")
        assert (await client.get(f"/stores/{bare_store.id}")).json()["owner"]["profile_photo"] is None

    @pytest.mark.asyncio
    async def test_owner_fact_still_has_no_phone_and_allows_owner_view_photo(self, client):
        owner_id, owner_headers = await _user("Owner View")
        store = await _store(owner_id, "Owner View Shop")
        own = (await client.get(f"/stores/{store.id}", headers=owner_headers)).json()
        assert "profile_photo" in own["owner"]
        assert "phone" not in own["owner"]
        # Owner's own exact pin stays available to the owner only.
        assert own["lat"] == pytest.approx(-1.2921) and own["lng"] == pytest.approx(36.8219)


# ── 2. Store response_minutes ───────────────────────────────────────────────


class TestStoreResponseMinutes:
    @pytest.mark.asyncio
    async def test_shop_threads_are_measured_live_and_beat_stale_cache(self, client):
        owner_id, _ = await _user("Fast Shop Owner")
        store = await _store(owner_id, "Fast Shop")
        base = datetime.utcnow() - timedelta(days=2)
        # Three listing-less shop threads: 10, 20, 30 minute first replies -> mean 20.0.
        for i, mins in enumerate((10, 20, 30)):
            buyer_id, _ = await _user(f"Shop Buyer {i}")
            await _pair(listing_id=None, store_id=store.id,
                        buyer_id=buyer_id, owner_id=owner_id, minutes=mins,
                        start=base + timedelta(hours=i * 5))
        # Cached rating column deliberately wrong to prove GET is measured now.
        async with AsyncSessionLocal() as db:
            row = await db.get(Store, store.id)
            row.rating = 6.5
            row.rating_response_minutes = 999.0
            await db.commit()

        by_id = (await client.get(f"/stores/{store.id}")).json()
        by_slug = (await client.get(f"/stores/slug/{store.slug}")).json()
        assert by_id["response_minutes"] == pytest.approx(20.0)
        assert by_slug["response_minutes"] == pytest.approx(20.0)

    @pytest.mark.asyncio
    async def test_listing_and_shop_threads_combine_without_crossing_shops(self, client):
        owner_id, _ = await _user("Mixed Shop Owner")
        store = await _store(owner_id, "Mixed Shop")
        other_owner, _ = await _user("Other Shop Owner")
        other_store = await _store(other_owner, "Other Shop")
        listing_id = await _listing(owner_id, store.id)
        base = datetime.utcnow() - timedelta(days=1)

        b1, _ = await _user("Mixed Buyer 1")
        b2, _ = await _user("Mixed Buyer 2")
        b3, _ = await _user("Mixed Buyer 3")
        # Listing thread (15m) + two shop threads (25m, 35m) -> mean 25.0.
        await _pair(listing_id=listing_id, store_id=None, buyer_id=b1,
                    owner_id=owner_id, minutes=15, start=base)
        await _pair(listing_id=None, store_id=store.id, buyer_id=b2,
                    owner_id=owner_id, minutes=25, start=base + timedelta(hours=2))
        await _pair(listing_id=None, store_id=store.id, buyer_id=b3,
                    owner_id=owner_id, minutes=35, start=base + timedelta(hours=4))
        # Other shop's much slower shop threads must not leak into this store.
        for i in range(3):
            ob, _ = await _user(f"Other Shop Buyer {i}")
            await _pair(listing_id=None, store_id=other_store.id, buyer_id=ob,
                        owner_id=other_owner, minutes=600, start=base + timedelta(hours=i))

        payload = (await client.get(f"/stores/{store.id}")).json()
        assert payload["response_minutes"] == pytest.approx(25.0)

    @pytest.mark.asyncio
    async def test_insufficient_history_and_pre_window_threads_stay_null(self, client):
        owner_id, _ = await _user("Quiet Shop Owner")
        store = await _store(owner_id, "Quiet Shop")
        base = datetime.utcnow() - timedelta(days=1)
        for i in range(2):  # only 2 threads < MIN_OBSERVATIONS (3)
            b, _ = await _user(f"Quiet Buyer {i}")
            await _pair(listing_id=None, store_id=store.id, buyer_id=b,
                        owner_id=owner_id, minutes=5, start=base)
        assert (await client.get(f"/stores/{store.id}")).json()["response_minutes"] is None

        # A thread opened before the 30-day window must not count its later
        # follow-up as a first ask (NULL listing_id keying of opened_before).
        old_store = await _store(owner_id, "Old Thread Shop")
        b_old, _ = await _user("Old Thread Buyer")
        old_start = datetime.utcnow() - timedelta(days=40)
        await _pair(listing_id=None, store_id=old_store.id, buyer_id=b_old,
                    owner_id=owner_id, minutes=30, start=old_start)
        # Follow-up inside window from same thread before any new shop thread:
        # first pair's seller already replied, so add a fresh buyer whose
        # first ask predates the window and who is NOT answered early.
        b_pre, _ = await _user("Pre Window Buyer")
        t0 = datetime.utcnow() - timedelta(days=35)
        await _message(buyer_id=b_pre, sender_id=b_pre, role="buyer",
                       store_id=old_store.id, at=t0)
        await _message(buyer_id=b_pre, sender_id=b_pre, role="buyer",
                       store_id=old_store.id, at=datetime.utcnow() - timedelta(hours=2))
        await _message(buyer_id=b_pre, sender_id=owner_id, role="seller",
                       store_id=old_store.id, at=datetime.utcnow() - timedelta(hours=1, minutes=50))
        # Three pre-window-opened threads with in-window follow-ups: none may count.
        for i in range(3):
            bx, _ = await _user(f"Pre Window Extra {i}")
            tx = datetime.utcnow() - timedelta(days=32)
            await _message(buyer_id=bx, sender_id=bx, role="buyer", store_id=store.id, at=tx)
            await _message(buyer_id=bx, sender_id=bx, role="buyer",
                           store_id=store.id, at=datetime.utcnow() - timedelta(hours=3))
            await _message(buyer_id=bx, sender_id=owner_id, role="seller",
                           store_id=store.id, at=datetime.utcnow() - timedelta(hours=2, minutes=50))
        # Add a 3rd in-window thread to the first store so it becomes measurable;
        # pre-window threads must still be excluded (mean stays 5.0 from 3 fast threads).
        b3, _ = await _user("Quiet Buyer 2")
        await _pair(listing_id=None, store_id=store.id, buyer_id=b3,
                    owner_id=owner_id, minutes=5, start=base)
        payload = (await client.get(f"/stores/{store.id}")).json()
        assert payload["response_minutes"] == pytest.approx(5.0)
        # Unanswered/unmeasured new store with only pre-window threads has null.
        pre_only = await _store(owner_id, "Pre Window Only Shop")
        for i in range(3):
            bp, _ = await _user(f"Pre Only Buyer {i}")
            tp = datetime.utcnow() - timedelta(days=33)
            await _message(buyer_id=bp, sender_id=bp, role="buyer", store_id=pre_only.id, at=tp)
            await _message(buyer_id=bp, sender_id=bp, role="buyer",
                           store_id=pre_only.id, at=datetime.utcnow() - timedelta(hours=5))
            await _message(buyer_id=bp, sender_id=owner_id, role="seller",
                           store_id=pre_only.id, at=datetime.utcnow() - timedelta(hours=4, minutes=50))
        assert (await client.get(f"/stores/{pre_only.id}")).json()["response_minutes"] is None


# ── 4. Store reviews ────────────────────────────────────────────────────────


class TestStoreReviewSubmission:
    @pytest.mark.asyncio
    async def test_eligible_by_shop_conversation_201_and_store_attributed(self, client):
        owner_id, _ = await _user("Chat Store Owner")
        store_a = await _store(owner_id, "Shop A")
        store_b = await _store(owner_id, "Shop B")
        buyer_id, headers = await _user("Chat Buyer")
        await _pair(listing_id=None, store_id=store_a.id, buyer_id=buyer_id,
                    owner_id=owner_id, minutes=12, start=datetime.utcnow() - timedelta(hours=6))

        res = await client.post(f"/stores/{store_a.id}/reviews", headers=headers,
                                json={"rating": 5, "comment": "  Helpful on chat.  "})
        assert res.status_code == 201, res.text
        body = res.json()
        assert set(body) == {"id", "message"}
        assert body["message"] == "Thanks — your review has been submitted."

        async with AsyncSessionLocal() as db:
            row = (await db.execute(select(Review).where(Review.id == body["id"]))).scalar_one()
            assert row.store_id == store_a.id
            assert row.seller_id == owner_id
            assert row.deal_id is None
            assert row.comment == "Helpful on chat."

        # Counts on shop A (even though owner has two shops), never on shop B.
        ra = (await client.get(f"/stores/{store_a.id}/reviews")).json()
        rb = (await client.get(f"/stores/{store_b.id}/reviews")).json()
        assert ra["summary"]["count"] == 1 and ra["reviews"][0]["comment"] == "Helpful on chat."
        assert rb["summary"]["count"] == 0
        assert buyer_id not in str(ra) and owner_id not in str(ra)

        # Duplicate submission is a 409, not a second row.
        dup = await client.post(f"/stores/{store_a.id}/reviews", headers=headers,
                                json={"rating": 1, "comment": "second"})
        assert dup.status_code == 409
        assert (await client.get(f"/stores/{store_a.id}/reviews")).json()["summary"]["count"] == 1

    @pytest.mark.asyncio
    async def test_eligible_by_store_listing_conversation(self, client):
        owner_id, _ = await _user("Listing Chat Owner")
        store = await _store(owner_id, "Listing Chat Store")
        listing_id = await _listing(owner_id, store.id)
        buyer_id, headers = await _user("Listing Chat Buyer")
        await _pair(listing_id=listing_id, store_id=None, buyer_id=buyer_id,
                    owner_id=owner_id, minutes=8, start=datetime.utcnow() - timedelta(hours=3))

        res = await client.post(f"/stores/{store.id}/reviews", headers=headers,
                                json={"rating": 4})
        assert res.status_code == 201, res.text
        async with AsyncSessionLocal() as db:
            row = (await db.execute(select(Review).where(Review.id == res.json()["id"]))).scalar_one()
            assert row.store_id == store.id

    @pytest.mark.asyncio
    async def test_eligible_by_deal_and_deal_takes_precedence_over_conversation(self, client):
        owner_id, _ = await _user("Deal Store Owner")
        store = await _store(owner_id, "Deal Store")
        listing_id = await _listing(owner_id, store.id)
        buyer_id, headers = await _user("Deal Buyer")
        deal_id = await _deal(owner_id, buyer_id, listing_id, status=DealStatus.released)
        await _pair(listing_id=None, store_id=store.id, buyer_id=buyer_id,
                    owner_id=owner_id, minutes=10, start=datetime.utcnow() - timedelta(hours=4))

        res = await client.post(f"/stores/{store.id}/reviews", headers=headers,
                                json={"rating": 5, "comment": "Bought here"})
        assert res.status_code == 201, res.text
        async with AsyncSessionLocal() as db:
            rows = (await db.execute(select(Review).where(Review.reviewer_id == buyer_id))).scalars().all()
            assert len(rows) == 1
            assert rows[0].deal_id == deal_id
            assert rows[0].store_id == store.id
        assert (await client.get(f"/stores/{store.id}/reviews")).json()["summary"]["count"] == 1

    @pytest.mark.asyncio
    async def test_deal_attributed_store_review_keeps_the_storefront_length_limit(self, client):
        # The store form allows 1,000 characters; a deal-attributed review
        # goes through submit_review, whose POST /reviews/ contract is 500.
        # The store endpoint must not silently apply the lower limit.
        owner_id, _ = await _user("Long Deal Owner")
        store = await _store(owner_id, "Long Deal Store")
        listing_id = await _listing(owner_id, store.id)
        buyer_id, headers = await _user("Long Deal Buyer")
        deal_id = await _deal(owner_id, buyer_id, listing_id, status=DealStatus.released)
        comment = "d" * 900

        res = await client.post(f"/stores/{store.id}/reviews", headers=headers,
                                json={"rating": 5, "comment": comment})
        assert res.status_code == 201, res.text
        async with AsyncSessionLocal() as db:
            row = (await db.execute(select(Review).where(Review.id == res.json()["id"]))).scalar_one()
            assert row.deal_id == deal_id and row.store_id == store.id
            assert len(row.comment) == 900

    @pytest.mark.asyncio
    async def test_ineligible_and_owner_and_wrong_store_conversation_get_403(self, client):
        owner_id, _ = await _user("Eligible Check Owner")
        store = await _store(owner_id, "Eligible Shop")
        owner_auth = _auth(create_access_token({"sub": owner_id}))

        stranger_id, stranger = await _user("Stranger")
        # Stranger only on another store's thread -> not eligible here.
        other_owner, _ = await _user("Other Owner")
        other_store = await _store(other_owner, "Other Store")
        await _pair(listing_id=None, store_id=other_store.id, buyer_id=stranger_id,
                    owner_id=other_owner, minutes=5, start=datetime.utcnow() - timedelta(hours=2))
        r = await client.post(f"/stores/{store.id}/reviews", headers=stranger,
                              json={"rating": 5})
        assert r.status_code == 403

        # One-sided "hi" where the store never answered is not a conversation.
        shy_id, shy = await _user("Unanswered Buyer")
        await _message(buyer_id=shy_id, sender_id=shy_id, role="buyer", store_id=store.id)
        r2 = await client.post(f"/stores/{store.id}/reviews", headers=shy, json={"rating": 5})
        assert r2.status_code == 403

        # Cancelled deal alone with no conversation is not reviewable here.
        listing_id = await _listing(owner_id, store.id)
        await _deal(owner_id, stranger_id, listing_id, status=DealStatus.cancelled)
        r3 = await client.post(f"/stores/{store.id}/reviews", headers=stranger, json={"rating": 3})
        assert r3.status_code == 403

        # Owner reviewing own store is refused.
        own = await client.post(f"/stores/{store.id}/reviews", headers=owner_auth, json={"rating": 5})
        assert own.status_code == 403

    @pytest.mark.asyncio
    async def test_unauthenticated_and_invalid_inputs(self, client):
        owner_id, _ = await _user("Validation Owner")
        store = await _store(owner_id, "Validation Shop")
        buyer_id, headers = await _user("Validation Buyer")
        await _pair(listing_id=None, store_id=store.id, buyer_id=buyer_id,
                    owner_id=owner_id, minutes=5, start=datetime.utcnow() - timedelta(hours=2))

        unauth = await client.post(f"/stores/{store.id}/reviews", json={"rating": 5})
        assert unauth.status_code == 401
        for bad in (0, 6, -1, 4.5, "five"):
            r = await client.post(f"/stores/{store.id}/reviews", headers=headers, json={"rating": bad})
            assert r.status_code == 422, (bad, r.text)
        long_comment = await client.post(
            f"/stores/{store.id}/reviews", headers=headers,
            json={"rating": 4, "comment": "x" * 1001})
        assert long_comment.status_code == 422

        # Unknown store is 404 for an authenticated caller.
        missing = await client.post("/stores/does-not-exist/reviews", headers=headers, json={"rating": 4})
        assert missing.status_code == 404

        # Exactly 1,000 characters is accepted whole.
        exact = await client.post(
            f"/stores/{store.id}/reviews", headers=headers,
            json={"rating": 4, "comment": "y" * 1000})
        assert exact.status_code == 201, exact.text
        async with AsyncSessionLocal() as db:
            saved = (await db.execute(select(Review.comment).where(Review.id == exact.json()["id"]))).scalar_one()
        assert len(saved) == 1000

    @pytest.mark.asyncio
    async def test_concurrent_double_submit_yields_one_review(self, client):
        owner_id, _ = await _user("Race Owner")
        store = await _store(owner_id, "Race Shop")
        buyer_id, headers = await _user("Race Buyer")
        await _pair(listing_id=None, store_id=store.id, buyer_id=buyer_id,
                    owner_id=owner_id, minutes=7, start=datetime.utcnow() - timedelta(hours=2))

        r1, r2 = await asyncio.gather(
            client.post(f"/stores/{store.id}/reviews", headers=headers, json={"rating": 5}),
            client.post(f"/stores/{store.id}/reviews", headers=headers, json={"rating": 4}),
        )
        assert sorted([r1.status_code, r2.status_code]) == [201, 409], (r1.text, r2.text)
        async with AsyncSessionLocal() as db:
            rows = (await db.execute(select(Review).where(Review.reviewer_id == buyer_id))).scalars().all()
            assert len(rows) == 1
        assert (await client.get(f"/stores/{store.id}/reviews")).json()["summary"]["count"] == 1

    @pytest.mark.asyncio
    async def test_idempotency_key_replay_returns_same_review_once(self, client, monkeypatch):
        # Real Redis reservation + response replay (Redis runs in CI and locally).
        old_redis_url = settings.redis_url
        object.__setattr__(settings, "redis_url", "redis://127.0.0.1:6379/13")
        monkeypatch.setattr(type(settings), "redis_enabled", property(lambda self: True))
        try:
            await self._run_idempotency_replay(client)
        finally:
            object.__setattr__(settings, "redis_url", old_redis_url)

    async def _run_idempotency_replay(self, client):
        owner_id, _ = await _user("Idem Owner")
        store = await _store(owner_id, "Idem Shop")
        buyer_id, headers = await _user("Idem Buyer")
        await _pair(listing_id=None, store_id=store.id, buyer_id=buyer_id,
                    owner_id=owner_id, minutes=9, start=datetime.utcnow() - timedelta(hours=2))

        key = uuid.uuid4().hex
        h = {**headers, "X-Idempotency-Key": key}
        first = await client.post(f"/stores/{store.id}/reviews", headers=h, json={"rating": 5})
        assert first.status_code == 201, first.text
        second = await client.post(f"/stores/{store.id}/reviews", headers=h, json={"rating": 5})
        assert second.status_code == 201, second.text
        assert second.json() == first.json()
        async with AsyncSessionLocal() as db:
            rows = (await db.execute(select(Review).where(Review.reviewer_id == buyer_id))).scalars().all()
            assert len(rows) == 1

    @pytest.mark.asyncio
    async def test_rate_limit_is_keyed_on_signed_in_user(self, client, monkeypatch):
        limiter = RateLimiter("test_store_review_rate", 2, 3600)
        monkeypatch.setattr(stores_router, "review_submit_limiter", limiter)

        owner_id, _ = await _user("Rate Owner")
        store = await _store(owner_id, "Rate Shop")
        buyer_a, headers_a = await _user("Rate Buyer A")
        buyer_b, headers_b = await _user("Rate Buyer B")
        for uid in (buyer_a, buyer_b):
            await _pair(listing_id=None, store_id=store.id, buyer_id=uid,
                        owner_id=owner_id, minutes=5, start=datetime.utcnow() - timedelta(hours=2))

        r1 = await client.post(f"/stores/{store.id}/reviews", headers=headers_a, json={"rating": 5})
        assert r1.status_code == 201
        # Second request hits limiter again (409 duplicate here), third is 429.
        r2 = await client.post(f"/stores/{store.id}/reviews", headers=headers_a, json={"rating": 5})
        assert r2.status_code == 409
        r3 = await client.post(f"/stores/{store.id}/reviews", headers=headers_a, json={"rating": 5})
        assert r3.status_code == 429, r3.text
        # Another buyer has their own allowance.
        rb = await client.post(f"/stores/{store.id}/reviews", headers=headers_b, json={"rating": 4})
        assert rb.status_code == 201, rb.text

    @pytest.mark.asyncio
    async def test_comment_cannot_exceed_limit_even_directly_in_service(self, client):
        from api.domains.reviews.service import ReviewService
        owner_id, _ = await _user("Svc Owner")
        store = await _store(owner_id, "Svc Shop")
        buyer_id, _ = await _user("Svc Buyer")
        from fastapi import HTTPException
        async with AsyncSessionLocal() as db:
            with pytest.raises(HTTPException) as ei:
                await ReviewService(db).submit_store_review(
                    store.id, buyer_id, 5, "z" * 1001)
            assert ei.value.status_code == 400


# ── 5 & 6. Public phone opt-in and location fields ──────────────────────────


class TestPublicPhoneOptIn:
    @pytest.mark.asyncio
    async def test_default_hidden_and_legacy_phone_never_leaks(self, client):
        owner_id, _ = await _user("Phone Owner", email="phoneowner@private.test")
        store = await _store(owner_id, "Phone Shop", official_phone="0700123456")
        fresh_id, fresh_headers = await _user("Fresh Phone Owner", seller=True)
        created = await client.post("/stores", headers=fresh_headers, json={
            "name": "Another Phone Shop", "official_phone": "0799999999",
        })
        assert created.status_code == 201, created.text
        assert created.json()["phone"] is None
        assert "official_phone" not in created.json()

        payload = (await client.get(f"/stores/{store.id}")).json()
        assert payload["phone"] is None
        assert "0700123456" not in (await client.get(f"/stores/{store.id}")).text
        page = await client.get(f"/store/{store.slug}", headers={"x-forwarded-host": "broka.co.ke"})
        assert page.status_code == 200, page.text
        assert "0700123456" not in page.text and "tel:" not in page.text
        assert "phoneowner@private.test" not in page.text
        # Owner's account phone is never in payload either.
        async with AsyncSessionLocal() as db:
            personal = (await db.get(User, owner_id)).phone
        assert personal not in str(payload) and personal not in page.text
        assert "phone" not in payload["owner"]

    @pytest.mark.asyncio
    async def test_opt_in_set_clear_and_ownership(self, client):
        owner_id, headers = await _user("Opt In Owner")
        store = await _store(owner_id, "Opt In Shop")
        stranger_id, stranger = await _user("Not Owner")

        # Owner PATCHes public_phone with formatting: normalized and published.
        r = await client.patch(f"/stores/{store.id}", headers=headers,
                               json={"public_phone": "+254 700 123-456"})
        assert r.status_code == 200, r.text
        assert r.json()["phone"] == "+254700123456"

        pub = await client.get(f"/stores/{store.id}")
        assert pub.json()["phone"] == "+254700123456"
        by_slug = await client.get(f"/stores/slug/{store.slug}")
        assert by_slug.json()["phone"] == "+254700123456"
        page = await client.get(f"/store/{store.slug}", headers={"x-forwarded-host": "broka.co.ke"})
        assert page.status_code == 200
        # Backend fallback HTML page deliberately never shows phone numbers (web.py);
        # the Next.js StoreDetails Contact card renders store.phone (tested in vitest).
        assert "tel:" not in page.text
        # Still never the owner's personal phone or email, and no owner.phone key.
        async with AsyncSessionLocal() as db:
            u = await db.get(User, owner_id)
            personal_phone, personal_email = u.phone, u.email
        assert personal_phone not in page.text and personal_phone not in pub.text
        assert personal_email not in page.text and personal_email not in pub.text
        assert "phone" not in pub.json()["owner"]

        # Omitting public_phone on another PATCH keeps it; null clears it.
        keep = await client.patch(f"/stores/{store.id}", headers=headers, json={"description": "Still open"})
        assert keep.status_code == 200 and keep.json()["phone"] == "+254700123456"
        cleared = await client.patch(f"/stores/{store.id}", headers=headers, json={"public_phone": None})
        assert cleared.status_code == 200 and cleared.json()["phone"] is None
        after_clear = (await client.get(f"/stores/{store.id}")).json()
        assert after_clear["phone"] is None

        # Empty string also clears, create-time opt-in works too.
        _, fresh_seller_headers = await _user("Create Phone Seller", seller=True)
        r2 = await client.post("/stores", headers=fresh_seller_headers,
                               json={"name": "Create Phone Shop", "public_phone": "0712 345 678"})
        assert r2.status_code == 201 and r2.json()["phone"] == "0712345678"

        # Invalid phone formats refused with 422.
        for bad in ("abc", "123", "0700-1234-567890123456"):
            bad_r = await client.patch(f"/stores/{store.id}", headers=headers,
                                       json={"public_phone": bad})
            assert bad_r.status_code == 422, (bad, bad_r.text)

        # Non-owner and anonymous cannot set another shop's public phone.
        assert (await client.patch(f"/stores/{store.id}", headers=stranger,
                                   json={"public_phone": "0700000000"})).status_code == 403
        assert (await client.patch(f"/stores/{store.id}",
                                   json={"public_phone": "0700000000"})).status_code == 401

    @pytest.mark.asyncio
    async def test_virtual_store_publishes_no_map_point_and_init_db_is_repeatable(self, client):
        owner_id, _ = await _user("Virtual Owner")
        store = await _store(owner_id, "Virtual Shop", store_type="virtual")
        pub = (await client.get(f"/stores/{store.id}")).json()
        assert pub["approx_lat"] is None and pub["approx_lng"] is None
        # Physical store in same suite still publishes approximate point.
        physical = await _store(owner_id, "Physical Again", store_type="physical")
        p2 = (await client.get(f"/stores/{physical.id}")).json()
        assert p2["approx_lat"] is not None and p2["approx_lng"] is not None
        assert p2["has_location"] is True
        # Re-running init_db() migrations twice is a no-op on existing schema.
        await init_db()
        await init_db()
        again = (await client.get(f"/stores/{physical.id}")).json()
        assert again["approx_lat"] == p2["approx_lat"]


class TestWhatsappPhoneOptIn:
    @pytest.mark.asyncio
    async def test_hidden_by_default_and_never_borrows_public_or_legacy_whatsapp(self, client):
        owner_id, headers = await _user("WA Private Owner", seller=True)
        store = await _store(owner_id, "WA Private Shop")
        # A public phone for calls and a legacy WhatsApp column must NOT turn on
        # WhatsApp contact: WhatsApp is a separate, explicit opt-in.
        r = await client.patch(f"/stores/{store.id}", headers=headers,
                               json={"public_phone": "+254700123456"})
        assert r.status_code == 200
        async with AsyncSessionLocal() as db:
            row = await db.get(Store, store.id)
            row.official_whatsapp = "+254799999999"
            await db.commit()

        pub = (await client.get(f"/stores/slug/{store.slug}")).json()
        assert pub["whatsapp_phone"] is None
        assert pub["phone"] == "+254700123456"
        assert "254799999999" not in str(pub) and "799999999" not in str(pub)
        assert "whatsapp_phone" not in pub["owner"]

        # Personal account phone is never published either.
        async with AsyncSessionLocal() as db:
            personal = (await db.get(User, owner_id)).phone
        assert personal not in str(pub)

    @pytest.mark.asyncio
    async def test_create_patch_clear_normalization_and_ownership(self, client):
        _, seller_headers = await _user("WA Seller", seller=True)
        r = await client.post("/stores", headers=seller_headers, json={
            "name": "WA Contact Shop", "whatsapp_phone": "0712 345 678",
        })
        assert r.status_code == 201, r.text
        # Local Kenyan format becomes +254 so wa.me opens the right country.
        assert r.json()["whatsapp_phone"] == "+254712345678"
        store_id = r.json()["id"]
        slug = r.json()["slug"]

        assert (await client.get(f"/stores/{store_id}")).json()["whatsapp_phone"] == "+254712345678"
        assert (await client.get(f"/stores/slug/{slug}")).json()["whatsapp_phone"] == "+254712345678"

        # Also accepted without + or leading 0 for Kenyan mobile numbers, and
        # explicit international numbers keep their own country code.
        r_9 = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                 json={"whatsapp_phone": "712 345 678"})
        assert r_9.status_code == 200 and r_9.json()["whatsapp_phone"] == "+254712345678"
        r_int = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                   json={"whatsapp_phone": "+255 754 123-456"})
        assert r_int.status_code == 200 and r_int.json()["whatsapp_phone"] == "+255754123456"

        # Omitted keeps it; null or "" clears it.
        keep = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                  json={"description": "Open daily"})
        assert keep.status_code == 200 and keep.json()["whatsapp_phone"] == "+255754123456"
        cleared = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                     json={"whatsapp_phone": None})
        assert cleared.status_code == 200 and cleared.json()["whatsapp_phone"] is None
        assert (await client.get(f"/stores/{store_id}")).json()["whatsapp_phone"] is None

        again = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                   json={"whatsapp_phone": "+254700000001"})
        assert again.json()["whatsapp_phone"] == "+254700000001"
        cleared2 = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                      json={"whatsapp_phone": "   "})
        assert cleared2.status_code == 200 and cleared2.json()["whatsapp_phone"] is None

        for bad in ("abc", "123", "+254 700 12", "0700-1234-567890123456", "++254712345678"):
            bad_r = await client.patch(f"/stores/{store_id}", headers=seller_headers,
                                       json={"whatsapp_phone": bad})
            assert bad_r.status_code == 422, (bad, bad_r.text)

        _, stranger = await _user("WA Stranger")
        assert (await client.patch(f"/stores/{store_id}", headers=stranger,
                                   json={"whatsapp_phone": "0700000000"})).status_code == 403
        assert (await client.patch(f"/stores/{store_id}",
                                   json={"whatsapp_phone": "0700000000"})).status_code == 401

        # The migration is repeatable with the column already present.
        await init_db()
