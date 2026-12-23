# Backend Handoff — Store Details & Web Chat Enhancements

This document collects every backend change needed to support the recent frontend (`web/`) updates. No files under `backend/` were modified during the UI pass.

---

## 1. Expose Store Owner Profile Picture (Selfie)
**Why:** The storefront details page (`StoreDetails.tsx`) and the incoming message bubble avatar on the web chat page (`/store/<slug>/messages`) are wired to render `owner.profile_photo`, falling back to the store logo or initial (`C` / `J`) until the API publishes it.

**What to do:**
- File: `backend/api/domains/stores/service.py` — inside `_owner_facts(...)` (~line 1930)
- Add `"profile_photo"` to the returned owner dict (resolved URL or path string when present, `None` otherwise):
  ```python
  "profile_photo": owner.profile_photo or None,
  ```
- Verify the image URL is reachable by browsers without auth headers (same CDN/API origin pattern as store logos).
- Run store payload tests and ensure no unintended PII is exposed.

---

## 2. Store Response Time & Reply Alert Expectations (Option 5)
**Why:** After a buyer sends a message on `/store/<slug>/messages`, the web chat now displays a live expectation pill using `store.response_minutes`:
- `< 60` min → `"<Store> usually replies within <N> min. We'll alert you when they reply."`
- `>= 60` min → `"<Store> usually replies within ~<H>h. We'll alert you when they reply."`
- `null` / absent → `"We'll text you when <Store> replies — turn on notifications below for instant alerts."`

**What to do:**
- Confirm `store.response_minutes` is populated accurately on `GET /stores/{slug}` from measured seller reply times on store enquiries/orders.
- Keep it `null` when there is insufficient reply history (the frontend already handles `null` gracefully).
- Optionally include `last_active` / `online` consistency checks so buyers know when a store is active.

---

## 3. Better Delivery for Buyers Without the Android App (Option 2)
**Why:** On the web side, `NotificationOptIn.tsx` already handles Web Push opt-in and the iOS Safari `"Add to Home Screen"` instructions right after a buyer sends their first message (`!asStore && shown.some((m) => m.role === 'buyer')`).

**What to do:**
- Verify VAPID keys and push subscription delivery are active in production (`POST /api/stores/push/subscription`, `GET /api/stores/push/config`) so the soft opt-in prompt converts into real alerts.
- Confirm the SMS reply fallback fires reliably when a buyer is **not** subscribed to Web Push (or when push delivery fails) and has not marked the message read after a short grace period.
- Ensure the SMS link routes straight to `/store/<slug>/messages` (deep link to the thread).
- Verify `store/manifest.webmanifest` and service worker (`store/sw.js`) are served with valid headers so iOS 16.4+ Home Screen Web Push works end to end.

---

## 4. Conversation-Based Store Reviews
**Why:** Both the Store Details page (`StoreDetails.tsx`) and the web chat thread (`EnquiryThread.tsx` inline prompt: `☆ You can review <store>`) render `StoreReviewForm.tsx`, which submits to `POST /api/stores/{storeId}/reviews`. Currently the backend only supports deal-based reviews (`POST /reviews/` with `deal_id`).

**What to do:**
- File: `backend/api/domains/reviews/router.py` (and matching service/schema modules)
- Add an authenticated endpoint such as `POST /stores/{store_id}/reviews` accepting:
  ```json
  { "rating": 1-5, "comment": "optional string (max 1000)" }
  ```
- Eligibility check: allow buyers who have either a completed deal with the store **or** a prior enquiry/chat conversation with the store.
- Return `201 Created` with `{ "id": "...", "message": "Thanks — your review has been submitted." }`.
- Enforce idempotency / duplicate-review protection and rate limiting.
- Add the Next.js proxy route `web/src/app/api/stores/[id]/reviews/route.ts` once the backend route is live.
- Add unit tests covering eligible buyer (conversation), eligible buyer (deal), ineligible buyer (`403`), invalid rating (`422`), and unauthenticated (`401`).

---

## 5. Public Store Owner Contact Exposure (Phone & Email)
**Why:** The Store Details page **Contact** card (placed immediately under **Location**) is wired to show `owner.phone`, `store.phone`, and `owner.email` when present.

**Blocker / Existing Test:**
- `backend/tests/test_store_setup.py::TestStorePayload::test_the_web_page_shows_no_phone_numbers` explicitly asserts that public store responses contain **no** phone numbers or `tel:` links.

**What to do (product decision required first):**
- Confirm whether store owners should opt in to publicly displaying their phone/email on the storefront page.
- If approved, add opt-in fields (or expose business contact fields only when explicitly enabled by the owner), update `backend/tests/test_store_setup.py`, and keep personal/private phone numbers hidden by default.

---

## 6. Store Distance Verification
**Why:** `StoreDistance.tsx` on the Store Details page uses `store.distance_label` when provided by the API, falling back to browser geolocation against `lat`/`lng` or `approx_lat`/`approx_lng`.

**What to do:**
- Verify `GET /stores/{slug}` returns `lat`/`lng` or `approx_lat`/`approx_lng` for physical stores that have set a location, so the distance pill can calculate reliably in the browser.
- Optional: accept viewer coordinates as query parameters if you want server-computed `distance_label`.

---

## Verification Checklist for Next Agent
After implementing any subset of the above:
1. Run the **full** backend test suite (`pytest`), not just the modified module.
2. Verify CI passes (including `test_legal_documents.py`, `test_store_setup.py`, `test_stores.py`, and any new review/owner tests).
3. In `web/`, run `npm run lint && npm run typecheck && npx vitest run && npm run build`.

---

## Implementation Status (store backend handoff pass)

Implemented in `feat/store-details-backend-handoff`:

1. **Owner selfie (`owner.profile_photo`)** — Published in `_store_dict` via `_owner_facts` as the
   public `thumb` URL of the owner's image asset (`profile_photo_id`, or a BROKA asset URL in legacy
   `profile_photo`), served by `GET /media/i/<key>` (no auth headers) or public R2, the same storage
   pattern as store logos. Directory loads batch these assets in one query. Unconverted legacy
   base64 selfies are never inlined into store payloads (they can be ~1 MB each on a directory page);
   clients already fall back to store logo or initial on `null`. No `owner.id`, `owner.phone` or
   `owner.email` is added.
2. **`response_minutes`** — `store_response_minutes` now measures both listing threads of the shop
   and its listing-less shop threads (`NegotiationMessage.store_id`, `listing_id IS NULL`).
   `thread_rows_clause` now keys `opened_before` by `store_id` when `listing_id IS NULL` (previously
   `listing_id = NULL` never matched, which would have restarted pre-window shop threads mid-thread).
   Single-store reads (`GET /stores/{id}`, `GET /stores/slug/{slug}`) return a live measurement
   instead of the cached rating column, and stay `null` below `MIN_OBSERVATIONS` (3 threads).
   `online` / `last_active` on `owner` were already present and use the 5-minute heartbeat rule.
3. **Web push + SMS fallback** — VAPID config and subscription endpoints and Next.js proxies were
   already live (`GET /api/stores/push/config`, `POST /api/stores/push/subscription` ->
   `/notifications/web-push/...`), and `sw.js` / `manifest.webmanifest` already serve correct
   `Content-Type`, `Service-Worker-Allowed` and `Cache-Control` headers. SMS reminders were off by
   default in production (`MESSAGE_REMINDER_SMS_ENABLED` followed `STORE_ORDERS_ENABLED`, off in
   `render.yaml`); `render.yaml` now sets `MESSAGE_REMINDER_SMS_ENABLED: "true"` explicitly so an
   unanswered, unread buyer message (or store reply) triggers one SMS after 5 minutes whether or not
   the buyer has Web Push or push delivery failed. Outbox re-checks read watermark and replies right
   before sending; `LinkResolver` (`/store/account/chat/<code>`) routes buyers to
   `/store/<slug>/messages` (or the product thread) and opens nothing for other accounts.
   **Ops note:** `WEB_PUSH_VAPID_PUBLIC_KEY` and `WEB_PUSH_VAPID_PRIVATE_KEY` are `sync: false` secrets
   in `render.yaml` — they must be present in the Render dashboard (generate with
   `python -m api.core.web_push generate-keys`), and `TEXIN_API_KEY` for live SMS; code cannot verify
   dashboard secret values.
4. **Store reviews (`POST /stores/{store_id}/reviews`)** — Implemented with `StoreReviewIn`
   (`rating` 1-5, `comment` max 1,000 chars on this endpoint; `POST /reviews/` keeps its tested
   500-char contract with the installed app), returning `201` `{id, message}`.
   - Eligibility: buyer has an unreviewed deal through this store (attributed to that deal, reusing
     `submit_review`) OR a conversation with this specific store (shop thread or thread on one of
     its products) where the buyer wrote and the owner answered.
   - Attribution & duplicates: conversation reviews set `reviews.store_id` explicitly, so they
     count on THIS shop even when the owner runs several (never leaking onto the other shop via the
     sole-store fallback), and `uq_reviews_deal_reviewer` / `uq_reviews_seller_reviewer_nodeal` hold
     against races. A second store review with no unreviewed deal returns `409`.
   - Rate limit keyed on `user:{id}` (`review_submit_limiter`: 20/hour in production), plus
     `idempotency_guard` (`X-Idempotency-Key` stored response replay).
   - Added Next.js proxy `web/src/app/api/stores/[id]/reviews/route.ts` and wired `StoreReviewForm`
     (stable idempotency key across retries, backend error messages, refresh after submit, shown
     even when a store already has reviews).
5. **Public contact opt-in** — Product decision: private by default. Added a dedicated
   `Store.public_phone` column (nullable, default NULL; idempotent migration in `init_db`) exposed
   in `StoreIn`/`StorePatch` and published as `store.phone` when set (normalized digits with optional
   `+`, 9-15 digits). Legacy `official_phone` remains ignored/unreturned per `test_create_store`,
   and the owner's account phone/email are never exposed (`StoreDetails` personal-contact fallbacks
   removed). Verified `business_email` remains public as before. Note: backend `web.py` HTML fallback
   intentionally still renders no phone numbers; the Next.js Contact card renders opted-in `phone`.
6. **Distance** — Verified public payload publishes `approx_lat`/`approx_lng` (±1 km) for physical
   stores with a location and `lat`/`lng` only to the owner. Fixed `StoreDistance` so distances
   computed to approximate coordinates carry `≈` and km precision rather than implying metre-level
   accuracy.
