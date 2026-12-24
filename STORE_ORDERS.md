# Store orders

A buyer sends a BROKA store an **order request** from the web storefront or
the app's cart, on any phone, tablet or computer. By default (chat-first,
2026-12-24) checkout collects the items, handover details and preferred payment
(Escrow recommended; **no money is taken before Accept**) and posts a summary
into the buyer's existing chat with the store. A live **order card** inside
that conversation gives the store **Accept** (one tap, stock reserved, a
configurable **24-hour** independent-escrow payment window by default, buyer Pay
button unlocked) or **Decline** (with a preset reason),
and the buyer Pay and Confirm-received buttons once accepted. The store prepares
and hands over; the buyer confirms they received it. The earlier two-step
confirmation and propose/reject endpoints remain available and unchanged.

**BROKA never receives, holds, verifies or releases money for store orders.**
The buyer pays the store directly, or through an independent escrow provider
the buyer chooses from BROKA's escrow directory. BROKA records what the buyer
and the store *report* about paying, labelled as their reports. Nothing in the
code, the API or any screen says a payment was verified.

Switched by `STORE_ORDERS_ENABLED`: on in development and test, **off in
production unless set**. Off, every order endpoint answers `409 ORDERS_OFF`,
the storefront keeps its handoff to the app, and the app shows no Orders tab
and no stock controls.

| Part | Where |
|---|---|
| Backend | `backend/api/domains/store_orders/` (`lifecycle.py`, `pricing.py`, `stock.py`, `service.py`, `notify.py`, `analytics.py`, `messages.py`, `router.py`), `backend/api/models/store_order.py` |
| Web | `web/src/lib/session.ts` (server), `web/src/app/api/stores/{session,orders,conversations,[id]/orders,[id]/enquiries,[id]/cart-events}`, `web/src/components/{WebCheckout,OrderView,OrdersList,EnquiryThread,MessagingWorkspace,ConversationList,SignInPanel}.tsx`, `web/src/lib/{conversations,messages}.ts`, pages `/store/orders`, `/store/orders/<id>`, `/store/<name>/messages`, `/store/account/messages`, `/store/legal/<doc>` |
| App | `flutter_app/lib/features/stores/presentation/{store_orders_tab,store_order_screen}.dart`, `widgets/store_stock_sheet.dart`, `domain/models/store_order.dart` |
| Tests | `backend/tests/test_store_order_rules.py`, `test_store_orders.py`, `test_store_orders_migration.py`, `test_deal_payout_stock.py`; `web/src/**/*{orders,checkout,stores-api,legal,availability}*.test.*`; `flutter_app/test/store_orders_test.dart` |

---

## 1. The lifecycle

One validated state machine (`lifecycle.py`). Every change runs in one
transaction, under the order's row lock, re-checking the status after taking
the lock, and writes a `store_order_events` row.

```
submitted ──accept──▶ awaiting_buyer_confirmation ──confirm──▶ confirmed
    │  └──propose──▶ seller_proposed_changes ──confirm──▶ confirmed
    │                       └──reject_proposal──▶ submitted
    ├──decline──▶ declined
    ├──(clock)──▶ expired
confirmed ──start_preparing──▶ preparing
confirmed/preparing ──mark_ready──▶ ready_for_pickup      (collection)
confirmed/preparing ──dispatch──▶ dispatched              (delivery)
ready_for_pickup/dispatched ──mark_delivered──▶ delivered
ready_for_pickup/dispatched/delivered ──confirm_received──▶ completed
```

| Rule | Detail |
|---|---|
| Who completes | Only the buyer ("I received it"). The store can report delivery, never completion. |
| Accept vs propose | `accept` keeps every quantity and price. `propose` changes quantities (0 = can't supply), prices or handover; it lands in `seller_proposed_changes` only when something material changed, otherwise it counts as an acceptance. |
| Confirming | The buyer confirms one exact offer: `POST /orders/{id}/confirm {revision}`. A stale revision is `409 ORDER_REVISION_STALE`. |
| Cancelling | The buyer may cancel until the store starts preparing (reason optional). The store may cancel from `confirmed` to `dispatched`, and must give a reason (`ORDER_REASON_REQUIRED`). Neither can once it is reported delivered. |
| Declining | Store only, with a reason the buyer sees. |
| Expiry | A request the store hasn't answered expires after `STORE_ORDER_SELLER_RESPONSE_HOURS` (default 4). An offer the buyer hasn't confirmed lapses after `STORE_ORDER_RESERVATION_HOURS` (48). The 5-minute sweep (`task_store_order_sweep`) expires them; opening a lapsed order, or acting on it, expires it on the spot. Each expiry is its own transaction under the order's lock, re-checked, so two replicas or a buyer acting at the same moment expire it once. A pass takes the 200 most overdue; the rest wait for the next pass. An expiry that fails rolls back whole (the order keeps its units) and the next pass tries it again. A pass that can't take its lease is skipped rather than ending the sweep. |
| Problems | The buyer can report a problem from handover onwards, including after completion. It notifies the store and does not move the order. |

Statuses: `submitted`, `seller_proposed_changes`, `awaiting_buyer_confirmation`,
`confirmed`, `preparing`, `ready_for_pickup`, `dispatched`, `delivered`,
`completed`, `declined`, `cancelled`, `expired`. Each response carries
`allowed_actions` for the caller; the clients show only those, and the API
checks again.

## 2. Submitting

`POST /orders` with `X-Idempotency-Key` (required):

- **Idempotent**: unique on (buyer, key). The same key with the same request
  returns the first order (`replayed: true`); the same key with a different
  request is `409 IDEMPOTENCY_KEY_REUSED`, never merged.
- **One store per order**, products only from that store's live listings.
- **Prices from the server.** The body names listings and quantities; a price,
  total or status in it is a 422 (the model forbids extra fields). Amounts are
  integer cents (`*_minor`, BIGINT), converted with `Decimal(str(price))`.
- Refused: the store's own owner (`ORDER_OWN_STORE`), a paused store
  (`STORE_ORDERS_PAUSED`), a store offline for billing (`STORE_NOT_OPEN`), more
  than `STORE_ORDER_MAX_OPEN_PER_STORE` (5) open orders with one store
  (`ORDER_TOO_MANY_OPEN`), a quantity over what can be asked for
  (`ORDER_ITEM_QUANTITY`, `ORDER_ITEM_OUT_OF_STOCK`).
- Rate limits: 10 submissions per buyer and 40 per address per 10 minutes;
  60 actions per user per minute.
- Attribution: the storefront link's `?via=` and campaign token `?c=` are
  recorded on the order; an unknown campaign token is ignored.

## 3. Stock

**Every product's units are counted**, by one count for both ways a store
product sells: store orders and chat deals (`EscrowService.finalize_deal`).
The count is `backend/api/domains/listings/inventory.py`:

```
available = total - reserved - in deals - sold through orders   (never below 0)
```

- `total`: the listing's quantity. Counted stock (`listings.stock_tracked`)
  uses it exactly. Otherwise it is the stated quantity, NULL or 0 reading as 1.
- `reserved`: `listings.stock_reserved`, what accepted orders hold.
- `in deals`: the units of chat deals that hold stock, by the chat rule
  (`listings/stock.units_taken`): while buyers pay through BROKA, every deal
  from agreement until refunded or cancelled, paid-out ones included; with
  payments off, paid-out ones only.
- `sold through orders`: units store orders handed over
  (`store_order_items.deducted_quantity`). Only a stated quantity subtracts
  them, because counted stock had them taken off `quantity` at handover.

Every path that takes units locks the listing row first (`inventory.lock`,
`SELECT ... FOR UPDATE`, in id order), counts, then writes, in one
transaction: `finalize_deal`, an order's acceptance or proposal, the stock
controls, and a chat deal's payout. Two requests from the two channels for the
last unit run one after the other, and the second is refused. Before this,
`finalize_deal` counted chat deals only, an acceptance counted chat deals
before locking anything, and a product whose seller didn't count it reserved
nothing.

A payout is when a deal's units count as sold, and with payments off the first
moment they count at all. All six payout paths (the buyer's release, the
legacy `/escrow` route, the timer sweep, a dispute decided for the seller, the
chat's "all good", and E-Confirm reporting every payment paid out) lock the
deal, then its listing, count, move the deal and settle the listing's status in
one transaction (`inventory.lock_for_deal_move`, `settle_deal_move`). They used
to commit without the listing's lock, so an order accepted at the same moment
counted the payout's unit as free. The buyer's own release took no deal lock
either, so two taps released a deal twice. No provider, SMS or push call is
made while those locks are held. Refunds take no listing lock: they only give
units back, and two of them make the M-Pesa refund call inside their
transaction.

| Moment | Effect |
|---|---|
| Store accepts or proposes | Under the listing lock, counts and reserves the offered units (one conditional `UPDATE` as a second check), for every product. `ORDER_STOCK_SHORT` when chat deals and other orders left fewer. |
| Chat deal agreed | Under the same lock, refused when orders and other deals left fewer ("This listing is sold out." / "Only N left"). The deal's units are counted from its row; `quantity` is not touched. |
| Declined, cancelled, rejected proposal, expired | Releases what the order held. |
| Delivered or completed (whichever comes first) | Moves the units from reserved to sold, once: counted stock takes them off `quantity`; a stated quantity counts them from the order line. |
| Chat deal paid out | Under the listing lock, after the deal's: counted, its units marked sold, and the listing's status settled at once. Never refused for stock, since the buyer has paid and has the goods. With payments off, if an order was accepted for those units while the paid deal held none, the payout still goes ahead and writes the conflict down: an audit row `deal_stock_over_allocated` on the listing and a reconciliation alert, for a person to settle with the store. |
| Chat deal refunded or cancelled | Its units count again (the chat rule, unchanged). The 5-minute stock sweep puts the listing back on sale. |
| Owner edits stock | `PATCH /stores/{id}/manage/listings/{listing_id}/stock`, below. |

**Counted or not** is how the seller writes the stock down. It no longer
decides whether orders take units.

- **Counted** (`stock_tracked`): the seller keeps an on-hand number and
  restocks it. On hand is `quantity` less the units chat deals sold, since a
  chat sale never changes `quantity`, so setting on hand to N stores
  `N + sold through chat deals`. With nothing available the product stays
  listed as "Out of stock".
- **Not counted** (every product until its owner chooses): the stated
  quantity is everything the listing has, and every unit sold through either
  channel counts against it. With every unit promised the listing goes
  `pending`, and with every unit sold it goes `completed`, the way chat deals
  always moved it. An order's acceptance, release and handover set this at
  once (`inventory.settle_status`), and the 5-minute stock sweep counts
  orders as well as deals.

The stock controls, the product list, the seller's order lines, the product
page and every store product card show figures from the same count:
`available_quantity` (what an order or a deal may take now, for every store
product), `stock_reserved`, `stock_committed_to_deals` (chat deals not yet
paid out), `stock_sold_through_deals`, and `stock_on_hand` (counted stock
only).

The stock controls:

- `quantity`: on hand while counted. Not counted, the stated quantity, stored
  as given (at least 1). Neither can go below what is promised
  (`STOCK_BELOW_RESERVED`, with `reserved`, `in_deals`, `sold`, `minimum`):
  accepted orders plus chat deals under way, and for a stated quantity also
  everything already sold.
- Counting on or off changes how the units are written down, not how many are
  left. Starting from a stated quantity, on hand is what neither channel sold.
  Stopping, the stated quantity becomes on hand plus everything sold.
  Reservations stay where they are in both directions, so orders under way
  keep their units. Stopping with nothing left and no quantity given is
  refused (`STOCK_QUANTITY_REQUIRED`), since a stated 0 reads as one.

`temporarily_unavailable` pauses new orders for one product: it stays visible,
labelled, not orderable. It doesn't stop chat deals.

## 4. Payment records

Kept apart from the lifecycle: a payment record never changes an order's
status.

- **Arrangement** (buyer, `POST /orders/{id}/payment-arrangement`):
  `direct_to_seller`, or `independent_escrow` with a `provider_id` from the
  escrow directory. The provider's name and official address are copied from
  the directory, never from the request. It locks once any report exists.
- **Reports** (`POST /orders/{id}/payment-reports`), one of each kind per
  order, from the right side only:
  - "Buyer reported payment sent"
  - "Seller confirmed receipt" (allowed without a chosen arrangement: recorded as direct)
  - "Buyer reported escrow initiated"
  - "Seller reported escrow release received"
- The summary says "Awaiting external confirmation" until the matching
  confirmation exists. Every report and summary carries `verified: false`, and
  every payment block carries the notice: *BROKA does not receive, hold, verify
  or release payments for store orders. These are reports made by the buyer or
  the store, not confirmations from BROKA or from any payment provider.*
- An escrow provider is always shown as independent of BROKA, with its own
  notice, and its link opens its official site in a new tab
  (`rel="noopener noreferrer nofollow"`). No payment code exists anywhere in
  this feature: no STK push, wallet, payout or refund.

## 5. Notifications

`store_order_notifications` is both the outbox and the in-app updates feed
(`GET /orders/notifications`, `/unread-count`, `POST /orders/notifications/read`).

1. Rows are written in the same transaction as the change they announce,
   unique per (event, recipient).
2. After the commit, each row is **claimed** with a conditional `UPDATE` before
   its push is sent, so a request and a sweep on another replica can't both
   send it. No transaction is open during the FCM call.
3. A transient failure leaves it `pending`; the 5-minute sweep retries up to 5
   times within 24 hours. No phone signed in: `no_device`, not retried.

Push data: `{type: "store_order", order_id, status, event, role,
screen: "store_order", title, body}` on the `broka_updates` channel, tagged
`store_order:<order_id>` so the latest update replaces the one before. The app
opens `/store-order` on tap and draws the update itself while in front.

**Without the app** (2026-12-02, `NOTIFICATIONS.md`, "Store communications
without the app"): the same transaction also plans each update's **text** and
**browser notifications** in `notification_deliveries`, one row per recipient
and channel, beside the `StoreOrderNotification` they accompany (which stays
the feed and the app's outbox, unchanged).

- **The store** is texted a new order only if it is still `submitted` five
  minutes after the push (`ORDER_SELLER_SMS_DELAY_SECONDS`); accepting,
  proposing or declining first cancels the text. The same escalation for a
  buyer's rejected changes and confirmation; a text, unless the store opened
  it, for a confirmed order the buyer cancelled and a reported problem.
- **The buyer** is texted acceptance, proposed changes, a decline, a
  cancellation by the store, ready for collection, dispatched, reported
  delivered, and a request that lapsed unanswered - 60 seconds later, unless
  they opened the update meanwhile, and only while the order is still there.
  Never for preparing or payment events. "Opened" is the buyer opening the
  order, coming back to its page or acting on it - not the page refreshing
  itself every 30 seconds, which used to cancel the text for a buyer who left
  the order page open after checking out (`NOTIFICATIONS.md`, "The buyer's
  text after the store answers"). Only to a number proven with a code.
- One text per event and recipient (a unique key), to the account's verified
  number only, signed "Zeno from BROKA", with the store, the reference and a
  link (`https://broka.co.ke/store/order/<reference>`, which opens only after
  sign-in and only for the order's two people). No note, reason, address or
  phone number anyone typed. None between 21:00 and 07:00 Kenya time.
- "Reported delivered" is the store's report. The text and the notification
  ask the buyer to confirm or report a problem; only the buyer's "I received
  it" completes the order.

Polling stays: the order page re-reads every 30 seconds and the lists every
minute while open.

## 6. Analytics

`GET /stores/{id}/insights` gains an `orders` block (`analytics.py`):

| Figure | Definition |
|---|---|
| Requests | Order requests buyers sent in the period. **A request is not a sale.** |
| Accepted | Requests the store first answered in the period (accepted or with changes). |
| Confirmed | Orders whose final details the buyer confirmed in the period. |
| Completed | Orders the buyer confirmed receiving in the period. |
| Cart additions | A product put in a cart, once per visitor and product per half hour. Interest, not an order. |
| Completed value | Agreed totals of completed orders. **Not revenue**: payment is outside BROKA and unverified. |

Rates follow the **cohort of requests made in the period**, each returned with
its numerator and denominator (`3 of 8`), never as a bare percentage:
view→request (per 100 product views), request→answered, answered→confirmed,
confirmed→completed, and completion rate. Recent cohorts are still in
progress, and the definitions say so. Event counts use when the event happened.

Marketing Studio counts the order requests, confirmations and completions whose
buyer came through a campaign's link (`StoreOrder.campaign_id`), one per order.

## 7. Web storefront

Shown only when the store payload has `orders_enabled: true`; otherwise every
page keeps the app handoff (the production default).

- **Sign-in by SMS code**, through `POST /auth/otp/sign-in/{request,verify,register}`.
  An existing account is signed in; a new number becomes a **guest** (§13)
  after a name and the same legal declarations as the app
  (`OtpPurpose.sign_in` codes can't register or reset a password, and the
  other purposes' codes can't sign in). The Terms and Privacy text shown is
  the app's own (`web/src/lib/legal-text.ts`, checked against
  `flutter_app/assets/legal/` by `legal.test.ts`).
- **The code is only ever texted** (2026-12-03). `debug_code` comes back only
  when nothing sent the code anywhere - the log-only console stand-in of a
  development machine or the test suite - and never in production
  (`auth/service._code_may_be_returned`). It used to follow `ENV` alone, and
  the live API on Railway runs with `ENV=development` and Texin configured:
  it texted every code and returned it, so the page showed the code for any
  number typed in. The storefront also drops a returned code on its
  production deployment (`VERCEL_ENV=production`). A storefront code's text
  ends with the WebOTP line `@broka.co.ke #123456` (the host comes from
  `STORE_LINK_BASE`): Chrome on Android hands the code to the page, which
  checks it with no typing; elsewhere `autocomplete="one-time-code"` lets the
  keyboard suggest it. Expiry (`OTP_EXPIRY_SECONDS`), attempts
  (`OTP_MAX_ATTEMPTS`) and the request limits are unchanged.
- **Session**: the storefront's server keeps the tokens in httpOnly,
  SameSite=Lax cookies (`broka_at`, `broka_rt`, `broka_pv`), Path
  `/api/stores`, Secure in production. Page scripts never see a token. Calls
  that change anything need `X-Broka-Web: 1` and are refused when
  `Sec-Fetch-Site` is cross-site. An expired access token is renewed once with
  the refresh token.
- **Checkout** sends listings and quantities, handover and contact; one
  idempotency key per attempt, kept in the tab, so a double tap or a retry
  returns the same order. A refusal names the product it is about.
- **Order page** (`/store/orders/<id>`): status, the store's changes in words,
  deadline, actions behind confirmations, payment choice (direct or a listed
  independent provider) and reports, history, and the store it is with -
  its page, its messages, each product's page. **Orders list**
  (`/store/orders`), every store's orders, each naming its store, its first
  products (`item_names`), the amount, the status, whose move it is
  (`waiting_on`) and when it last changed, with a link back into the
  conversation with that store beside the card. A guest is told that every
  order placed with their number is there, on any device after a code, and
  how to keep them in a BROKA account (§13). Both wear the buyer's account
  header (`AccountHeader.tsx`), not a store's. Never indexed.
- **Messages** (`/store/<name>/messages`, `?product=`): the same conversation
  the app shows, read from the existing negotiate history endpoints (no Zeno
  notes, no media addresses) and written through the rate-limited
  `POST /stores/{id}/enquiries` (12 per user, 60 per address, per 10 minutes).
  The buyer's own messages carry back the `client_msg_id` they were sent
  with, so a message shown as "Sending..." is replaced by its stored copy
  rather than drawn twice, and a retry is the same message.
- **Conversations** (`GET /api/stores/conversations?user=<id>`, read-only):
  the buyer's side of `GET /negotiate/inbox/{user_id}`, cut down to what a
  store page can open - store threads, and product threads whose listing
  belongs to a store with web messages. The inbox names a product thread's
  listing, not its store, so each listing and store is looked up through
  the cached public reads (at most 40 threads, 6 lookups at a time). Shown
  beside the open conversation on a wide screen, and on the account's
  Messages page (`/store/account/messages`; "account" is a reserved link
  name), each with the inbox's own unread count. A conversation on screen is
  marked read up to the newest store message the page shows (`POST
  /api/stores/[id]/enquiries/read`, never "up to now" and never from a hidden
  tab), so the counts go down, the store's "Seen" is true, and no reminder is
  texted about a reply already read.
- **Updates** (`/store/account/notifications`): the account's order updates,
  newest first, unread ones marked, each opening the order on the account's
  own side; the notification choices (texts about orders, texts when a
  conversation waits, offers - off unless turned on); the browsers with
  notifications on. The account tabs badge unread updates and conversations,
  and for a store's owner what is waiting (`GET /notifications/summary`).
- **Browser notifications** only from a button, "Enable order and message
  notifications", offered after an order, beside a conversation, in the
  store's workspace and in Updates - never on page load. On iPhone and iPad
  Safari it explains adding BROKA to the Home Screen first
  (`/store/manifest.webmanifest`); the service worker is `/store/sw.js`.
- **The store's workspace** (`/store/seller`; "seller" is a reserved link
  name): new orders, orders that need the store, customers waiting for a
  reply; its orders by what they wait for; each order answered on
  `/store/seller/orders/<id>` with the actions `allowed_actions` lists
  (through `/api/stores/seller/orders/[id]/[action]`, which passes only the
  store's own actions and their fields); its conversations with customers,
  waiting ones first, each answered on `/store/seller/messages?store=&buyer=`
  through `negotiate.direct_message` as the store. Assumes one store per
  owner (the account's first).
- **Links in texts**: `/store/order/<reference>` and
  `/store/account/chat/<code>` open the signed-in account's side of the order
  or conversation, and nothing for anyone else. Signing in on the website
  ends the session the browser held before (`/auth/token/revoke`).
- Product pages say "Out of stock" (counted stock, none left) or "not taking
  orders for this product for now" (paused), separately from "no longer
  available" (sold, removed, or every unit of a stated quantity promised).
  Cards and the cart cap use `available_quantity`, the shared count, for
  every store product.
- No "install the Android app" message on iPhone, iPad or desktop when orders
  are on: everything happens on the web.

## 8. App

- **My Store → Orders** (before Settings, so Products and Marketing keep their
  indices): opens on **All orders** (2026-12-03; it opened on To do, where an
  order seemed to vanish once it moved on), then the groups To do / Waiting
  on the buyer / Ready or on the way / Completed / Declined, cancelled or
  expired, with counts. A date filter - Any time, Today, Yesterday, Last 7
  days, Last 30 days, a custom range - on the phone's own days, sent as
  `created_from` / `created_to` (the end excluded) to both
  `GET /stores/{id}/orders` and `/orders/summary`, so the counts are always
  for the list's dates; it combines with the group, the search (reference,
  buyer, product) and the sort. Every card names its stage in one of eight
  words mapped onto the existing statuses (`StoreOrderStatus.dashboardLabel`:
  New = submitted; Waiting for buyer = changes proposed, awaiting
  confirmation, or reported delivered; Confirmed; Preparing; Ready for
  collection = ready_for_pickup - a delivery has no "ready" step, it goes
  from preparing to on the way; On the way = dispatched; Completed;
  Cancelled = cancelled, declined or expired), with the server's exact label
  beside it, and "Your move" when the store must act (`waiting_on`). An empty
  list names the filters that are on and offers All orders and Any time.
- **The orders popup** (2026-12-03): opening or resuming the app with orders
  waiting on the store, or new unread updates, draws one consolidated card -
  counts, the first few orders, View order and Go to Orders - once per update,
  never over a call or an order already open. It reads only; it answers nothing
  and does not stop the five-minute text. `NOTIFICATIONS.md`, "The orders popup
  when a store's owner opens BROKA".
- **Order screen** (`StoreOrderScreen`, also `/store-order` from a push): the
  actions in `allowed_actions`, each with a confirmation; accept with an
  optional delivery charge; a proposal editor; decline and cancel with a
  reason; preparing, ready, dispatched, delivered; payment lines with who
  reported them and "not verified by BROKA"; "I received the payment" as the
  seller's report. A buyer who opens their order in the app gets their own
  actions and chooses the payment arrangement on the web page.
- **Products**: "Stock and availability" (count it, units on hand, pause new
  orders; not counted, what can be ordered now), and a stock line on each
  counted row. The order screen shows each line's stock, counted or not.
  **Settings**: "Taking new orders",
  with the note buyers see. **Insights**: an orders card. **Marketing
  Studio**: order counts per campaign.

## 9. API

| Method and path | Who |
|---|---|
| `POST /orders` | buyer |
| `GET /orders`, `GET /orders/{id}` | buyer (own) or the store's owner |
| `POST /orders/{id}/accept`, `/propose`, `/decline`, `/preparing`, `/ready`, `/dispatch`, `/delivered` | store owner |
| `POST /orders/{id}/confirm`, `/reject-proposal`, `/received`, `/problem`, `/payment-arrangement`, `/payment-extension-request` | buyer |
| `POST /orders/chat-cards` (batched `{"ids": [...]}` up to 50, party-only cards) | the order's buyer or the store's owner |
| `POST /orders/{id}/payment-extension` (seller approves one escrow deadline extension) | store owner |
| `POST /orders/{id}/cancel`, `/payment-reports` | either, by their own rules |
| `GET /orders/notifications`, `/notifications/unread-count`, `POST /orders/notifications/read` | the recipient |
| `GET /stores/{id}/orders?group=`, `GET /stores/{id}/orders/summary` | store owner |
| `PATCH /stores/{id}/manage/listings/{listing_id}/stock` | store owner |
| `PATCH /stores/{id}` with `accepting_orders`, `orders_pause_note` | store owner |
| `POST /stores/{id}/enquiries`, `POST /stores/{id}/cart-events` | signed-in buyer; anyone (counted) |
| `GET /auth/legal/current`, `POST /auth/otp/sign-in/request`, `/verify`, `/register` | public |
| `GET /orders/lookup?reference=` | the order's buyer or store owner (404 otherwise) |
| `GET /stores/{id}/conversations` | store owner |
| `GET`, `PATCH /notifications/preferences`; `GET /notifications/summary`; `GET /notifications/deliveries?order_id=` | the account itself |
| `GET /notifications/web-push/config` | public |
| `POST /notifications/web-push/subscriptions`, `/unsubscribe`, `/sync`, `/turn-off` | the account itself |
| `POST /notifications/web-push/receipt` | the service worker, with the notification's own token |
| `GET /notifications/links/conversation/{code}` | the conversation's two people (404 otherwise) |

Errors are `{"detail": {"code", "message", ...}}` with an `X-Error-Code`
header. Order codes: `ORDERS_OFF`, `IDEMPOTENCY_KEY_REQUIRED`,
`IDEMPOTENCY_KEY_REUSED`, `ORDER_ITEM_UNAVAILABLE`, `ORDER_ITEM_OUT_OF_STOCK`,
`ORDER_ITEM_QUANTITY`, `ORDER_STOCK_SHORT`, `ORDER_STATE_CONFLICT`,
`ORDER_ACTION_FORBIDDEN`, `ORDER_FULFILMENT_MISMATCH`, `ORDER_REVISION_STALE`,
`ORDER_EXPIRED`, `ORDER_CHANGED`, `ORDER_REASON_REQUIRED`, `ORDER_OWN_STORE`,
`ORDER_TOO_MANY_OPEN`, `STORE_ORDERS_PAUSED`, `STORE_NOT_OPEN`,
`PAYMENT_PROVIDER_UNKNOWN`, `PAYMENT_ARRANGEMENT_LOCKED`,
`PAYMENT_ALREADY_REPORTED`, `PAYMENT_REPORT_TOO_EARLY`. Stock codes:
`STOCK_BELOW_RESERVED`, `STOCK_QUANTITY_REQUIRED`, `STOCK_QUANTITY_INVALID`.
Notification codes: `WEB_PUSH_OFF`, `SESSION_REQUIRED`, `SESSION_ENDED`,
`WEB_PUSH_ENDPOINT`, `WEB_PUSH_KEYS`, `WEB_PUSH_TURNED_OFF`, `LINK_NOT_FOUND`.

## 10. Configuration and migration

| Setting | Default |
|---|---|
| `STORE_ORDERS_ENABLED` | unset: on outside production, off in production. `sync: false` in `render.yaml`, so the Render→Railway sync doesn't copy it. |
| `STORE_ORDER_SELLER_RESPONSE_HOURS` | 4 (hours a store has to answer a new request) |
| `STORE_ORDER_PAYMENT_HOLD_MINUTES` | 1440 (24 hours: initial independent-escrow payment window after Accept/Confirm; bounds 1..43200) |
| `STORE_ORDER_PAYMENT_EXTENSION_MINUTES` | 1440 (24 hours added per seller-approved payment extension; bounds 1..43200) |
| `STORE_ORDER_PAYMENT_MAX_EXTENSIONS` | 2 (maximum seller-approved payment extensions per order; bounds 0..10) |
| `STORE_ORDER_PAYMENT_RESOLUTION_MINUTES` | 1440 (24-hour grace window after a missed payment deadline before final expiry releases stock; bounds 1..10080) |
| `STORE_ORDER_RESERVATION_HOURS` | 48 |
| `STORE_ORDER_MAX_OPEN_PER_STORE` | 5 |

**Schema revision 19**, additive, applied by `python -m api.migrate` (the
release step; CI runs it twice on PostgreSQL 16):

- new tables `store_orders`, `store_order_items`, `store_order_events`,
  `store_order_payments`, `store_order_payment_reports`,
  `store_order_notifications`;
- `listings.stock_tracked` (false), `stock_reserved` (0),
  `temporarily_unavailable` (false); `stores.accepting_orders` (true),
  `orders_pause_note`;
- `otppurpose` gains `sign_in` (a PostgreSQL `DO` block; a no-op elsewhere).

Every existing listing stays untracked and on sale, and every store keeps
taking orders, until its owner changes them.

The shared stock count (§3) needs no schema change: it reads
`stock_reserved` and `store_order_items.deducted_quantity`, both from revision
19. Orders accepted before it on a product its seller didn't count hold no
units; they finish as they were. Production has never had store orders
switched on, so that only concerns development and test databases.

To switch on in production: set `STORE_ORDERS_ENABLED=true` on the API after
the release step has migrated to revision 19. The web storefront needs no
setting of its own; it follows the store payload.

**Texts and browser notifications** (2026-12-02, schema revision 23,
`store_communications_outbox`, new tables only: `notification_preferences`,
`notification_consent_events`, `web_push_subscriptions`,
`notification_deliveries`, `conversation_reminders`):

| Setting | Default |
|---|---|
| `WEB_PUSH_VAPID_PUBLIC_KEY`, `WEB_PUSH_VAPID_PRIVATE_KEY` | unset: no browser notifications. Secrets, `sync: false`; make them with `python -m api.core.web_push generate-keys`. |
| `WEB_PUSH_VAPID_SUBJECT` | `mailto:support@broka.co.ke` |
| `WEB_PUSH_ALLOWED_HOSTS` | the FCM, Mozilla, Windows and Apple push services |
| `ORDER_SMS_ENABLED` | true |
| `ORDER_SELLER_SMS_DELAY_SECONDS` | 300 |
| `ORDER_BUYER_SMS_DELAY_SECONDS` | 60 |
| `MESSAGE_REMINDER_SMS_ENABLED` | unset: follows `STORE_ORDERS_ENABLED` (off in production) |
| `MESSAGE_REMINDER_DELAY_SECONDS` | 300 |
| `MESSAGE_REMINDER_CYCLE_HOURS` | 12 |

The texts use the existing provider and its secrets (`TEXIN_API_KEY`,
`TEXIN_WEBHOOK_SECRET` for delivery reports).

## 11. Trying it by hand

On a development API (`STORE_ORDERS_ENABLED` on by default):

1. In the app, open a store and add a product. Optionally, in My Store →
   Products → the product → Stock and availability, count its stock (e.g. 3).
2. On another phone or a desktop browser, open `broka.co.ke/store/<name>`, add
   it to the cart and open the cart. Sign in with an SMS code (an API with no
   SMS provider shows the code on screen; one with a provider only texts it),
   create the buyer account, choose delivery or collection, and send the
   order request.
3. The seller gets a push; My Store → Orders → To do shows it. Open it,
   accept with a delivery charge, or propose a change.
4. The buyer's order page updates within 30 seconds. Confirm it (or reject the
   changes), choose how to pay and report the payment.
5. The seller starts preparing, dispatches (or marks it ready for
   collection), records "I received the payment" if paid directly, and reports
   it delivered.
6. The buyer confirms receipt: the order is completed, its units are sold,
   and My Store's insights count one request and one completion.
7. Try the edges: a double tap on "Send order request" (one order), a second
   buyer for the last unit (`ORDER_STOCK_SHORT`), a chat deal for a unit an
   accepted order holds ("This listing is sold out."), pausing new orders in
   Settings (the cart says so), and letting an offer lapse (units released).

## 12. Known limits

- An order past its deadline holds its units until it is marked expired: by
  the next 5-minute sweep (200 per pass, most overdue first), or at once when
  someone opens it or acts on it. A sweep pass also runs once at start-up.
- With payments off, a deal paid before payments were switched off holds no
  units until it is paid out (the chat rule, `listings/stock.deals_hold_stock`).
  Its payout now counts under the listing lock, so it can no longer slip past
  an acceptance. But an order may still be accepted for those units while the
  paid deal holds none. The payout then goes ahead and records the conflict
  (`deal_stock_over_allocated`) for a person to settle. Preventing it means
  counting paid deals while payments are off, which is a business decision.
- Pausing a product (`temporarily_unavailable`) stops new orders, not chat
  deals.
- Web-only buyers and stores get texts and, once they turn them on, browser
  notifications (§5). Browser notifications have not been tried on real
  devices yet, and on iPhone and iPad they need BROKA on the Home Screen
  (iOS 16.4+). The app has no screen for the notification choices; they are
  on the website and apply to the app's texts too.
- The app's own cart still hands each product to its deal room; in-app buyers
  order through the web storefront.
- Terms §7 still says "Where BROKA offers escrow, the buyer's payment is held
  by our licensed..." That sentence is about deal escrow, not store orders,
  and the escrow directory store-order buyers choose from lists the same
  company. A proposed wording, and the versioning steps to apply it, is in
  `LEGAL_STORE_ORDERS_PROPOSAL.md` for legal review. The §7 wording is
  unchanged (current revision `2026-12-21`) until it is approved; store orders
  should not go live in production before then.

## 13. Guest buyers (2026-12-03)

A buyer can discover a product, prove their number, message the store, order
and follow the order without a BROKA account (`api/core/guest_scope.py`).

| Step | What happens |
|---|---|
| Browse | No sign-in. Store pages and products are public reads. |
| Message or check out | The storefront asks for the phone number and texts a code (§7). |
| An existing BROKA number | Signed in to that account, as before - a full account's session. |
| A new number | A name and the three declarations (`LEGAL_ACCEPTANCE.md`), then a **guest**: a `users` row with `is_guest`, the number verified, a random password nobody knows, no location. |
| Afterwards | One session (httpOnly cookies, §7) serves the messages and the checkout alike - no second code. It renews itself for `REFRESH_TOKEN_EXPIRE_DAYS`; once it runs out, or on another device, the code is asked again. |

**What a guest's session reaches.** Every access token issued to a guest
carries `gst: 1`, from `users.is_guest` at sign-in and at every renewal.
`GuestScopeMiddleware` refuses that token everywhere except `GUEST_ROUTES`:
their orders (`/orders...`, each answered only to its buyer or its store's
owner), questions to a store (`/stores/{id}/enquiries`), their own threads'
history and read receipts and their inbox (`/negotiate/...`, scoped to the
caller), `/notifications/...`, `/auth/me` and signing out. Anything else is
`403 GUEST_ACCOUNT`, and every WebSocket is refused. A route added later is
closed to guests until it is listed. A guest owns no store and makes no chat
deal, listing, review or payment.

**Keeping the history.** Registering in the app with the guest's number,
proven with a registration code, makes the guest's own row the full account
(`auth/service._claim_guest`): the same user id, so the orders, conversations,
notification choices and browsers are the account's with nothing copied. The
app's sign-up needs no change - `/auth/otp/request` no longer answers "already
registered" for a guest's number, and `/auth/register` answers with
`claimed_guest: true`. Declarations already on record are not written twice. A
typed, unproven number claims nothing (409). Setting a password through
"Forgot password" does the same. A guest's web session renews as the full
account afterwards.

**Never by reference alone.** A text's link (`/store/order/<reference>`) and
an order's page open only for the signed-in buyer or the store's owner; on
another device that means a new code first.

**Schema revision 24** (`guest_buyers`): `users.is_guest BOOLEAN DEFAULT FALSE
NOT NULL`. Every existing account stays a full account, including the
passwordless buyers the storefront made before this; only sign-ups from now
on are guests. No setting.

## 14. The order's conversation (2026-12-03)

An order is talked about in the buyer's existing conversation with the store
(negotiate's store thread, one per store and buyer) - no second chat system.
Its history, read receipts, unanswered-message texts and browser
notifications are the thread's own, unchanged.

- **From the order.** The buyer's order page has "Message <store> about this
  order"; the store's order page (`/store/seller/orders/<id>`) always has
  "Message <buyer>"; the app's order screen has "Message the buyer" or
  "Message the store", which opens `/direct-chat` on that thread.
- **The store may write first to a buyer who ordered from it.** Before this
  a store could only answer someone who had written to it
  (`negotiate._store_buyer_started_thread`: a buyer id is not a capability).
  An order request with this store now counts as the buyer speaking to the
  shop; an order with another store does not, and a stranger still gets 403.
- **The order inside the conversation.** `GET /orders/timeline?store_id=`
  (the buyer's own) or `&buyer_id=` (the store's owner) returns the steps of
  that buyer's last 20 orders with the store - request, acceptance, changes,
  confirmation, preparing, ready, dispatched, reported delivered, completed,
  cancelled, declined, expired, problem reported - each with its reference,
  time and a label in the viewer's words. No note, reason, address or
  payment detail. Anyone else: 404. The website draws them between the
  messages of the store thread, each opening the order on the viewer's side.
- **Order cards in the app's chat (2026-12-24).** The app's conversation
  screen draws `order_request` summary messages as live order cards
  (`order_request_chat_card.dart`), refreshed from `GET /orders/{id}` and the
  `order_card` WebSocket frame; legacy step rows are on the order screen's
  History.

## 15. Chat-first orders (2026-12-24)

### The flow

1. **Checkout** (`WebCheckout.tsx` on web, `_OrderCheckoutSheet` in the app's
   `store_cart_screen.dart`): items, delivery or collection, optional note and
   preferred payment — **Escrow (recommended)** with a provider from
   `GET /escrow-providers` (Kenya Escrow preselected when listed), or **Pay the
   store directly**. On the web build with payments hidden, only direct payment
   is offered. `POST /orders` takes optional `payment_arrangement` and
   `payment_provider_id` (a whitelisted provider is checked by the server and a
   `store_order_payments` row is created in the same transaction; omitting
   `payment_arrangement` keeps the legacy no-payment-row behaviour).
2. **Summary message in chat**: in the same transaction as the order, `submit`
   inserts a `NegotiationMessage` with `msg_type = 'order_request'`,
   `store_order_id = order.id` (column `negotiation_messages.store_order_id`,
   schema revision 28), a unique `client_msg_id` of `order-<order id>` and a
   plain-text summary as `content`. Clients draw that message as a live order
   card (`OrderRequestCard.tsx` on web, `OrderRequestChatCard` in the app);
   older builds simply render the summary text.
3. **No double push**: `message_push.recipients_of` returns no recipients for
   `order_request`, so the ordinary chat push / delivery tracker skips it and
   only the store order push + SMS rules (`submitted` to the seller) fire.
   Browser push for store orders now opens the conversation focused on the card
   (`/store/<slug>/messages?order=<id>` for the buyer,
   `/store/seller/messages?store=...&buyer=...&order=...` for the seller).
   `/orders/lookup` returns `chat_url`, and `/store/order/<reference>` resolves
   to it when safe (still falling back to the order page). SMS short links still
   open `/store/order/<reference>`.
4. **Accept or Decline in chat**: the card's **Accept** sends
   `POST /orders/{id}/accept {confirm_immediately: true, delivery_fee_minor?}`.
   With `confirm_immediately: true` the server confirms immediately
   (`buyer_confirmed_at` set, status `confirmed`, event detail `instant: true`,
   `expires_at = NULL`). Stock is reserved at request creation (see `stock.py`).
   Only `independent_escrow` orders start a payment-initiation clock
   (`payment_deadline_at = now + STORE_ORDER_PAYMENT_HOLD_MINUTES`, default 24h):
   when Accept leaves the arrangement unset, choosing `independent_escrow`
   afterwards starts it, switching to `direct_to_seller` clears it (audited in
   `payment_arrangement_selected` detail as `cleared_escrow_deadline`), and
   re-picking an escrow provider while a clock is live never resets it.
   Legacy `accept` without `confirm_immediately` still lands in
   `awaiting_buyer_confirmation` (4h response window / reservation settings),
   and buyer `confirm` starts the same escrow window.
5. **Decline with reason**: `POST /orders/{id}/decline` accepts optional
   `reason_code` in `out_of_stock`, `delivery_unavailable`, `other` (saved in
   `store_orders.decline_reason_code`, added in schema revision 28). When the
   free-text `reason` is omitted, a plain label for the code is used. Push and
   SMS wording says naturally "no longer available" or "can't deliver to that
   area", and the buyer's card invites them to reply below for alternatives.
6. **Pay after Accept**: the buyer's card shows **Pay with <provider>** linking
   straight to the provider's official https URL (`rel="noopener noreferrer"`),
   names the official domain (`check the address bar shows <domain>`), and offers **I've started
   escrow** / **I've paid the store** payment-report buttons. BROKA never takes
   or holds the money; escrow runs entirely on the independent provider's own
   site after Accept.
7. **Seller progress & receipt**: once confirmed, the seller card offers one
   primary step — **Start preparing**, then **Mark dispatched** (or **Ready for
   collection** for collection orders). The buyer confirms receipt
   (`confirm_received`), as before.

`GET /orders/timeline` keeps its labels-only response by default (and still
exposes no names, addresses or phone numbers there); chat endpoints ask for
`/orders/timeline?...&cards=true` to get the live `cards` map alongside `items`.
App chat windows load their visible order bubbles in ONE call to
`POST /orders/chat-cards` (`{"ids": [...]}`, 1-50 ids, deduplicated, party-only,
constant batched queries per `(store, buyer, role)` group) instead of N+1
`GET /orders/{id}` fetches.

### Payment-deadline lifecycle (schema revision 29)

All deadlines and durations come from the backend; clients render
`payment.deadline` (`label`, `remaining_text`, `state`, timestamps, extension
counts) verbatim and never invent a timer locally.

- **States** (`payment.deadline.state`): `counting_down` (initial or extended
  escrow window), `deadline_passed` (`in_resolution: true`, counting down the
  grace window until `resolution_until`), `external_payment_pending` (buyer
  reported `buyer_reported_escrow_initiated` — timer stopped, stock kept,
  labelled as reported and `summary.verified` remains `false`),
  `escrow_release_reported`, `not_started` (confirmed but no escrow window yet),
  `not_applicable` (direct payment or non-escrow / closed order).
- **Missed initial deadline**: the 5-minute expiry sweep (and lazy
  `expire_if_due` on read/action) marks `payment_deadline_passed_at` and sets
  `payment_resolution_until = deadline + STORE_ORDER_PAYMENT_RESOLUTION_MINUTES`
  (default 24h). The order stays `confirmed` and stock stays reserved; both
  buyer and seller get `payment_deadline_passed` push/in-app feed updates.
- **Seller extension**: `POST /orders/{id}/payment-extension` (seller only —
  buyer gets 403) works while `counting_down` or `deadline_passed`. It adds
  `STORE_ORDER_PAYMENT_EXTENSION_MINUTES` to `max(now, previous_deadline)`,
  clears grace fields and `payment_extension_requested_at`, increments
  `payment_extension_count`, writes a `payment_extended` event with `actor_id`,
  `previous_deadline_at` and `deadline_at`, notifies both parties and cancels
  stale pending payment-nudge SMS rows. Past `STORE_ORDER_PAYMENT_MAX_EXTENSIONS`
  (default 2) it answers `409 PAYMENT_EXTENSION_LIMIT`. Extensions are refused
  on direct payment (`400`), after a payment report (`409`) or on closed orders
  (`409`).
- **Buyer request**: `POST /orders/{id}/payment-extension-request` (buyer only)
  never changes the deadline itself; it records `payment_extension_requested_at`,
  emits `payment_extension_requested` and notifies the seller to approve.
- **Every payment operation enforces expiry under the lock**: general order
  actions (`act`), arrangement switches (`choose_payment`), payment reports
  (`report_payment`), buyer extension requests (`request_payment_extension`)
  and seller extension approvals (`approve_payment_extension`) all run
  `_advance_payment_clock_or_expire` after taking the row lock (`_lock`). If
  `payment_resolution_until` has already passed (even when the background
  sweep has not run yet), the final expiry transition is COMMITTED first
  (stock released once via `reserved_quantity` flags, clock fields cleared,
  one `expired` event, feed + durable outbox notifications queued, push
  delivered after commit) and the request is rejected with HTTP `409`
  `ORDER_EXPIRED` — so a rejected payment call never rolls back the expiry
  and can never revive or modify an expired order. Repeating the call answers
  the same `409` without touching stock.
- **App checkout never auto-falls back to direct during directory load**:
  Flutter checkout disables order submission while escrow providers are
  loading, shows clear loading/unavailable messaging, and when escrow is
  unavailable requires an explicit tap on Pay the store directly before
  submitting. Backend provider validation remains the final authority.
- **Expiry vs extension races**: extensions, payment reports, arrangement
  switches and expiry all take the order row lock (`SELECT ... FOR UPDATE` on
  PostgreSQL) and re-check state under the lock. Final expiry releases each
  item's `reserved_quantity` once via `_release_all` and writes one `expired`
  event. Duplicate workers cannot double-release stock.
- **Buyer reports escrow started**: `buyer_reported_escrow_initiated` stops and
  clears the timer permanently, cancels pending payment-nudge SMS rows, keeps
  stock reserved, and the expiry worker never cancels on the payment clock for
  that order. `direct_to_seller` never runs an escrow timer.
- **Legacy orders**: pre-migration `confirmed` rows with `payment_deadline_at IS
  NULL` stay readable (`not_started`) and are never auto-expired by a guessed
  deadline; rows from early PR #87 carrying a past `expires_at` on `confirmed`
  adopt that timestamp as a missed initial deadline and receive the resolution
  grace period instead of instant cancellation.

### Schema revision 29

`SCHEMA_VERSION = 29` (`store_order_payment_deadlines`), idempotent migrations
in `database.py`, all additive `TIMESTAMP` / integer columns on `store_orders`:
`payment_deadline_at` (indexed), `payment_deadline_passed_at`,
`payment_resolution_until` (indexed), `payment_extension_count INTEGER NOT NULL
DEFAULT 0`, `payment_extension_requested_at`, `escrow_initiated_reported_at`.

### Unattended order badges and inbox

- `GET /stores/{id}/orders/summary` adds `awaiting_reply` (count of `submitted`
  orders).
- **App Menu → Manage store** (`menu_store_section.dart`): shows a count badge
  on the Manage store button and an attention banner ("N order requests are
  waiting for your reply"), loaded on open, after returning from Manage, and
  every 30 seconds.
- **Store dashboard** (`/store/seller`, `SellerHome.tsx`): shows a prominent
  "waiting for your reply" banner linking to the seller's messages, and the
  front desk's conversations and order lists act as the notifications inbox.
- **App push tap**: `store_order` pushes whose data includes `store_id` open
  `/direct-chat` for that store thread (seller pushes also pass `buyer_id`), so
  tapping an alert lands directly on the Accept / Decline card. Older pushes
  without `store_id` still open `StoreOrderScreen`.

### Schema revision 28

`SCHEMA_VERSION = 28` (`chat_first_store_orders`), idempotent migrations in
`database.py`:
- `ALTER TABLE negotiation_messages ADD COLUMN store_order_id VARCHAR` + index
  `ix_negotiation_messages_store_order_id`;
- `ALTER TABLE store_orders ADD COLUMN decline_reason_code VARCHAR(32)`.
