# Escrow providers: the directory, the comparison, and Zeno's fraud guidance

BROKA does **not** run an escrow service and does **not** hold, receive,
control or release anyone's money. This document is about the information
BROKA gives people who choose an *independent* provider, and about helping
them avoid being defrauded while they do. `IN_APP_PAYMENTS_ENABLED` stays
`false`; nothing described here moves money.

(The repository also contains an E-Confirm **API integration** for deals paid
through BROKA - `backend/api/domains/escrow/`, described in `ESCROW_AUDIT.md`.
It is switched off by `IN_APP_PAYMENTS_ENABLED=false`, is untouched by this
work, and is a different thing from the directory of independent providers
described here. eConfirm was **retired from the directory** in 2026-12 (see
"Retiring a provider"); that does not remove or change this integration. See
"Open decisions" below.)

## Where things are

| What | Where |
|---|---|
| The one list of providers (records, fee maths, freshness, filters, wording) | `backend/api/domains/escrow_directory/` |
| The starting records (research inputs, not approvals) | `.../escrow_directory/seed.py` |
| Admin edits, reviews, suspension; public reads | `.../escrow_directory/router.py`, `repository.py` |
| Storage (provider rows, change history) | `backend/api/models/escrow_provider.py` |
| Zeno's scam rules and the guard on what a model says | `backend/api/domains/zeno_assistant/fraud_guidance.py` |
| Scam reports, private evidence, restrictions, appeals | `backend/api/domains/scam_reports/`, `backend/api/models/scam_report.py` |
| The app: compare, detail, report | `flutter_app/lib/features/safe_payment/provider_*.dart`, `report_scam_screen.dart` |
| The app: the step before a provider's site opens | `flutter_app/lib/features/safe_payment/transaction_preparation.dart`, `transaction_preparation_screen.dart`, `counterparty_details.dart`, `contact_picker.dart`; native pickers `android/.../ContactPicker.kt` and `ios/Runner/AppDelegate.swift` |
| The website's escrow box | `web/src/components/EscrowBox.tsx`, `web/src/lib/escrow-providers.ts` |
| The website's step before a provider's site opens | `web/src/components/TransactionPrep.tsx`, `web/src/lib/transaction-prep.ts`, `web/src/lib/device-actions.ts`, `web/src/lib/zeno-guide.ts`, `web/src/app/api/stores/escrow-providers/route.ts` |

The app and the website have **no list of providers of their own**. They ask
`GET /escrow-providers` (and `/compare`). The older `GET /pricing/safe-payment`
still answers, built from the same catalogue, in the shape older app builds read.

## Public API

```
GET /escrow-providers                  listed providers, how current each is, notices, disclosures
GET /escrow-providers/compare          the same, filtered, with a fee estimate per provider
    ?amount=5000                       whole KSh the SELLER should receive
    &payout=phone|till|paybill|bank    where the seller is paid (some providers charge differently)
    &sort=name|lowest_fee|highest_limit
    &no_account=true  &kyc=required|not_required  &payment_method=mpesa|...
    &category=goods|services|vehicles|property|digital|freelance
    &documented_disputes=true  &documented_refunds=true
GET /escrow-providers/{id}             one provider in full (or its notice, if it is not listed)
```

Only `approved` and `under_review` providers are listed. `draft`, `rejected`
and `suspended` providers are not; a suspended one may have a short neutral
public notice (so that "Escrow Kenya" is never mistaken for "Kenya Escrow").
Internal reviewer notes and the reviewer's identity are never in a public
response (tested).

Every listed provider carries a **`transaction_setup`** object, in
`GET /escrow-providers`, `/compare`, `/{id}` and the older
`GET /pricing/safe-payment` (all four read it through one function,
`projection.setup_view`, so they cannot disagree):

```
"transaction_setup": {
  "counterparty_fields": {"full_name": ..., "phone": ..., "email": ...},   # each "required" | "optional" | "not_required" | "unknown"
  "account_registration": {"buyer": true|false|null, "seller": true|false|null},   # null = not documented
  "notes": ["..."],                                                         # the provider's own statements, a few short lines
  "verified_by_broka": false                                                # true only when the terms review is recorded as verified
}
```

It says what a person needs to have ready about the **other** party before the
provider's own site asks for it. `unknown` and `null` mean *not documented*; a
client must show them as that and never as optional or not needed. A record
stored before this field existed is read as all-unknown (it is never filled in
from the seed under an old review).

## The review process

A provider is **`under_review`** until an administrator has done every check
below and recorded it. Nothing is approved because the code shipped.

1. **Edit details** - `PATCH /admin/escrow-providers/{id}`. A change to
   anything that affects a fee needs `source_url` (a page on the provider's
   own domain) and `source_note` (what the page says). The edit **clears** the
   checks it makes untrue: changed fees clear the pricing review and its date;
   changed identity clears the identity check; changed terms, limits,
   protection **or `transaction_setup`** clear the terms check; any of them takes an `approved` provider
   back to `under_review`. An edit **cannot** set its own `status`, review
   statuses, verification dates or reviewer: those are refused.
2. **Record each review** - `POST /admin/escrow-providers/{id}/review`
   for `identity`, `terms`, `pricing` (needs the page you checked against and
   what it showed) and `operational` (a real test transaction). A "verified"
   needs a real date, not in the future.
3. **Approve** - `POST /admin/escrow-providers/{id}/status {"status":"approved"}`.
   Refused unless: identity verified; the legal entity is named **and**
   confirmed; terms and pricing reviewed; pricing has a verification date; an
   operational test passed; the record has a verification date and a next review
   date; sources are recorded; the terms and privacy-policy URLs are present.
4. **Suspend** - `POST .../status {"status":"suspended","reason":"..."}`. Needs only
   a reason, and takes effect at once in the process that handled it and within
   30 seconds elsewhere. A suspended provider disappears from the list, the
   comparison, the ranking, Zeno's walkthrough and Zeno's prompt. It cannot go
   straight back to `approved`; it returns through `under_review`.

Every change writes an append-only revision (who, when, what, why, source) and
an audit-log row. Nothing in the code fetches a provider's website: **a fee
changes only when a named administrator records it with its source.**
There is no four-eyes rule (the repository has a single admin permission set);
see "Open decisions".

### Freshness

`ESCROW_PRICING_MAX_AGE_DAYS` (default 30) and `ESCROW_RECORD_MAX_AGE_DAYS`
(default 90). Pricing is **current** only if it was verified, the pricing review
says so, the date is not in the future and has not passed its limit or the
record's `next_review`. Otherwise it is **expired** (checked once, too long ago)
or **unverified** (never checked, or its fees were just edited). Only `current`
is good news: expired and unverified pricing is shown with a warning and is
**never ranked**.

### Link safety

A provider's addresses must be `https`, with no user-info, on the default port,
ASCII (no `xn--`), and on **exactly** the provider's canonical domain or
`www.` + it (never "ends with"). The canonical domain must be in
`ESCROW_PROVIDER_DOMAINS`, a deployment setting: an administrator can change what
a provider's page says but cannot make the app link to a domain nobody put in
the deployment's configuration. Adding a provider on a new domain is therefore a
reviewed deploy. The app and website re-check every link before opening it, and
open it in the external browser. They no longer open it straight from the list:
every way in goes through "Prepare your deal" first (below), whose "Continue to
provider" re-checks the address at the moment it opens.

The allowlist holds **eight** domains, in this order: `kenyaescrow.com`,
`kelele.co.ke`, `aminitrust.com`, `tumalock.com` (the four listed providers) and
`escrowkenya.com`, `econfirm.co.ke`, `lipasafe.co.ke`, `shikilia.co.ke`
(recognised, never listed). The last four stay so that their records still
validate, including the admin call that rejects them; a test keeps every seeded
domain inside the default list, and the default, `.env.example` and `render.yaml`
identical.

## The providers BROKA lists (2026-12)

Four, all **`under_review`**: nothing here is verified, approved or dated, and
no operational test has been run by BROKA. What follows was read from each
provider's own pages on 2026-12-09 (and corroborated, for the domains of
AminiTrust and TumaLock, by their app-store listings, which link back to them).
Anything a provider does not say is recorded as not documented; nothing is
filled in.

| ID | Domain | Opens | Needs of the other party (name / phone / email) | Accounts |
|---|---|---|---|---|
| `kenyaescrow` | `kenyaescrow.com` | `https://kenyaescrow.com/` | not needed / **required** / not needed | none (buyer or seller) |
| `kelele` | `kelele.co.ke` | `https://kelele.co.ke/escrow.html` | optional / optional / optional | seller: none; buyer: not documented |
| `aminitrust` | `aminitrust.com` | `https://aminitrust.com/` | **not documented** / optional / optional | both need an account |
| `tumalock` | `tumalock.com` | `https://www.tumalock.com/` | **required** / **required** / **required** | both register (SMS-verified Kenyan mobile) |

What each record deliberately does *not* claim:

* **Kenya Escrow** - the fee bands and the KSh 50-240,000 limits were compared
  with its live pricing page on 2026-12-09 and matched; that is a reading, not
  a pricing review. The product owner's STK test is evidence from that test
  only: it does not cover release, refund or disputes. It has no terms or
  privacy page at the usual addresses (they return 404), and its operator is
  not identified.
* **Kelele** - a working escrow form is not proof of settlement. Its funding
  step tells the buyer to pay a Paybill and then *type* the M-Pesa reference;
  the page posts it to `/api/escrow.php`, which answered a plain GET with 404
  when read (not investigated: it may be a routing detail). The Paybill number
  is recorded nowhere in BROKA. Its pages say "Licensed" and "Funds held in
  trust" without naming a licence or a trustee; BROKA does not repeat either.
  Do a real small escrow end to end before any review is marked verified.
* **AminiTrust** - the seller needing an account is stated outright; the buyer
  needing one is read from its FAQ, terms and app screens. Confirm by starting
  a deal as a new buyer. Whether M-Pesa's own charges are extra is not stated.
* **TumaLock** - browser use is **untested**: it has a web sign-in and an
  Android app, and its About page describes dialling "LOCK PAYMENT" and "UNLOCK
  PAYMENT". It is never called app-free until a lock, a delivery confirmation
  and an unlock have been done in a mobile browser. Its terms say funds are
  held in a "secure trust bank account" without naming the bank.
* None has a contact address recorded, a logo, or a confirmed legal entity
  (Kelele: "Kelele Entertainment" per its footer; AminiTrust: "Amini Vertex
  Limited"; TumaLock: "Tumalock Escrow Limited" per its Play listing; Kenya
  Escrow: unknown). Check each against the business registry.

`escrowkenya.com` stays **suspended**. It is a different website from
`kenyaescrow.com`; the public notice says so and nothing more.

## Retiring a provider

eConfirm, Lipasafe and Shikilia are **retired from the public directory**. They
are `rejected`, not deleted: scam reports store a provider id as plain text, and
a store order snapshots the provider's id, name, address and domain when it is
placed, so history that names one must keep making sense (an order that names a
retired provider still opens its own saved copy of the address, through "Prepare
your deal", and says the provider is no longer on BROKA's list). A `rejected`
provider is not in `GET /escrow-providers`, `/compare`, `GET /pricing/safe-payment`,
Zeno's walkthrough, its prompt, or the choice a buyer is offered for a new order
(a request to choose one is refused with 400); Zeno's fraud guidance lists it as
**not on BROKA's list**. They carry no public notice: a notice would still name
them in public, and nothing here accuses them of anything (the internal note
says no safety incident is recorded).

**The seed does not override what an administrator saved.** A stored row wins
over the seed, so if eConfirm, Lipasafe or Shikilia was ever saved in the
production database (edited, reviewed or approved) it keeps its stored status
and **stays listed until the rejection is recorded**. The sandbox this was built
in cannot read the production database, so this has not been checked. Do this
before or at release, with an administrator holding `MANAGE_ESCROW_PROVIDERS`:

1. `GET /admin/escrow-providers` - find `econfirm`, `lipasafe`, `shikilia`. Note
   `status`, `stored` and `version` for each. (`stored: false`, or `status:
   rejected`, means the seed's `rejected` already applies: nothing to do.)
2. `GET /admin/escrow-providers/{id}` - read the record and its revisions; keep
   anything that matters (a note, a source) before changing the status.
3. `POST /admin/escrow-providers/{id}/status` with
   `{"status": "rejected", "reason": "Retired from the directory on the product owner's instruction (2026-12).", "expected_version": <version>}`.
   Allowed from `under_review`, `suspended` and `draft`. An **`approved`** provider
   cannot go straight to `rejected`: move it to `under_review` first (same call,
   `"status": "under_review"`), then reject it. Do not set a `public_notice`.
4. Check, as an anonymous caller, that none of the three appears in
   `GET /escrow-providers`, `GET /escrow-providers/compare?amount=5000` or
   `GET /pricing/safe-payment`, and that Zeno's escrow walkthrough no longer
   offers them.

A retired provider can come back only through review: `rejected` ->
`under_review`, with the checks recorded again.

## Changing `ESCROW_PROVIDER_DOMAINS` where it is deployed

Setting this variable **replaces** the built-in default. A deployment that set it
to the old five domains keeps them: its reads still list the four providers (the
seed does not check the list on read), but **its admin calls for Kelele,
AminiTrust and TumaLock are refused** until the variable is updated, because
their domains are not in it (checked: the three records fail validation against
the old list). The value is, in this order:

```
kenyaescrow.com,kelele.co.ke,aminitrust.com,tumalock.com,escrowkenya.com,econfirm.co.ke,lipasafe.co.ke,shikilia.co.ke
```

`render.yaml`, `.env.example` and the default in `backend/api/core/config.py` now
carry it, but **editing the repository changes nothing that is running**. The
hosting platform is unchanged (Render, with the Railway development environment
fed from it). To roll it out:

1. Set `ESCROW_PROVIDER_DOMAINS` on the Render service to the value above (or sync
   the Blueprint) and let it redeploy.
2. Run the **"Sync Render environment to Railway development"** workflow
   (Actions, from `main`) with `mode: preview` and read the listed keys, then run
   it again with `mode: apply`. The sync copies the Render variables to Railway
   with `replace: true`, so review the whole preview, not only this key.
3. `GET /admin/escrow-providers` returns `allowed_domains`: confirm it lists the
   eight, on each environment.

This has not been done from here: the sandbox has no access to Render or Railway.

## Fee formulas

The calculator answers: *the seller should receive X - what does the buyer pay?*
It assumes the buyer pays every charge on top; each charge is rounded **up** to
a whole shilling (none of these providers publishes its own rounding), and the
total is the sum of the rounded lines. Arithmetic is `Decimal`: in a float,
1,500 x 5.4% is `81.00000000000001`, which rounds up to 82. The checkout
quotation is always authoritative.

**Kenya Escrow** (published, `https://kenyaescrow.com/pricing`): fee = seller
amount x band % + fixed charge, for a seller amount of KSh 50 to 240,000.
It says it pays the M-Pesa charges, so those are KSh 0.

| Seller receives (KSh) | % | + fixed (KSh) |
|---|---|---|
| 50 - 100 | 10 | 10 |
| 101 - 500 | 10 | 19 |
| 501 - 1,000 | 6 | 40 |
| 1,001 - 5,000 | 5.4 | 46 |
| 5,001 - 10,000 | 4.7 | 81 |
| 10,001 - 25,000 | 4 | 151 |
| 25,001 - 50,000 | 3.7 | 226 |
| 50,001 - 100,000 | 3.3 | 440 |
| 100,001 - 150,000 | 2.8 | 955 |
| 150,001 - 200,000 | 2.65 | 1,190 |
| 200,001 - 240,000 | 0.3 | 5,905 |

Example: KSh 5,000 -> 270 + 46 = 316; buyer pays 5,316 (6.32%).
KSh 1,234 -> 66.636 rounds to 67, + 46 = 113.
At 240,000 the total is 246,625: under the KSh 250,000 M-Pesa limit its page quotes.

**Kelele**: its terms say 2.5% of the transaction value, at least KSh 200 and at
most KSh 5,000, paid by the buyer on top. The calculator has no minimum or
maximum, and a band table would need an upper bound the terms do not give, so its
pricing is `under_review`, the formula is in its public note only, and **no
estimate or total is shown**.

**AminiTrust**: 2.5% of the deal value, paid by the buyer by default (the sides can
agree to split it or have the seller pay), first escrow free, per its pricing
page. It does not say whether M-Pesa's own charges are extra, so the calculator
shows the 2.5% line (KSh 125 on 5,000) and **withholds the total**.

**TumaLock**: only a range is published (KSh 10 for items up to KSh 100, up to KSh
1,000 at KSh 249,000), plus a conflict fee of KSh 100 to 1,000 that both parties
may be asked to deposit in a dispute. No formula, so **no estimate**;
`additional_fees_may_apply` is `true`.

Nothing is ranked: with these four, no two providers have verified, comparable
pricing, so the comparison says there is not enough to say which is cheapest.

### When the calculator will say one provider is cheapest

Only when at least two providers each have an estimate that is **comparable**:
every charge calculated (including payout charges), the provider's own statement
that no other fees apply, pricing verified and not out of date, and the provider
`approved`. Otherwise it says there is not enough comparable, verified pricing and
gives each provider's reason. An unknown fee is not "cheaper" or "dearer": it is
not in the ranking. As shipped, nobody is verified, so **no ranking is ever made
until an administrator has verified at least two providers** (and Kelele,
AminiTrust and TumaLock also need a total the calculator can compute).

## Transaction preparation: the step before a provider's site opens

BROKA does not take the payment. Choosing an escrow provider still ends on that
provider's own website. What changed is what comes first: **every** way into a
provider now opens "Prepare your deal", where the person says which side of the
deal they are on and gets the other person's details ready, as *that* provider
asks for them.

**Every way in, on both clients.**

| | Goes through preparation |
|---|---|
| App | the escrow services list, the comparison, a provider's detail page, `openProviderSite()`, `openEscrowSite()` (the safe-payment sheet), Zeno's "Open <provider>" link |
| Website | the providers in the escrow box (cart, product page, store details, compact and full), Zeno's link wherever Zeno is, the provider named on an order |

A provider's **terms and privacy links** on the app's detail page stay direct:
they are documents to read, not a way into a deal; they keep the same https and
own-domain checks and open in the external browser.

**What the person sees.** The provider (name, address, review label, whether an
account is needed, any look-alike to be careful of); their side ("I'm buying" /
"I'm selling", preselected when Zeno established it, and required before they can
go on); and three fields (full name, phone with `+254` by default, email), each
marked **Required**, **Optional**, **Not needed** or **Not documented** from the
provider's own `transaction_setup`. Required fields must be filled; anything typed
must be well formed even where optional (a wrong email is wrong anywhere). Ways
to get the details:

* **Select contact** - one number or address from the system contact picker (a
  custom channel in the app, with no contacts permission: Android picks one
  Phone or Email row, iOS uses `CNContactPickerViewController`; the website uses
  the browser's Contact Picker API **only where it exists**, one contact, only
  when pressed).
* **Request details** - the system share sheet with a message asking for them
  (the website copies the message where there is no share sheet). BROKA sends
  nothing: the person picks the app and the recipient. The message carries no
  link, asks for an email only where the provider requires one, and tells the
  other person never to send a PIN, OTP, password or payment link.
* **Enter manually.**

Then **Review**, a summary with **Copy all**, **Copy name / phone / email**
(a Kenyan phone is copied in the local `07..` form providers' forms ask for),
**Edit**, and **Continue to provider**. That is the only thing that opens the
provider: in the external browser (app) or a new tab with `noopener noreferrer
nofollow` (website), only for an `https` address on the provider's own canonical
domain, checked again at that moment. The details stay in the window afterwards, to
copy from.

**Privacy (tested on both).** What is typed is another person's name, phone and
email. It lives in the screen or dialog that collected it and nowhere else: not
sent to BROKA (the app's preparation code makes no request of its own; the website's
only request is the public provider list, when Zeno's link is followed on a page
without one, and it carries none of the details), not saved, not logged, not in a
route argument, the address bar, a cookie, storage or an analytics event. It reaches the
clipboard or the share sheet only when a button is pressed, and closing the screen
forgets it. BROKA does not look anyone up: nothing is read from another BROKA
user's account, and no contacts permission is requested.

**Zeno's link.** The server writes `{label, url, provider_id, role,
canonical_domain}` from its own provider list, never from a model or another user
(`escrow_walkthrough.open_link`). Neither client trusts it alone: each finds
`provider_id` in the provider list, and opens **nothing** unless the list's
canonical domain for it is the one the link names and the link's address is on that
domain. What then opens is the list's own address for the provider, not the path
in the message. A link that names a provider the list does not have (a retired
one), an address on another site or a look-alike (`escrowkenya.com`), or that
cannot be checked because the list could not be read, opens nothing and says why.
Zeno stays stateless; this adds no chatbot. On a website page with no list of its
own (a store's home, a store's own order page) the list is asked for when the link
is pressed, from `GET /api/stores/escrow-providers`, and never kept.

**What this is not.** No payment, custody, STK push, payout or refund, and no
provider payment API, was added. The preparation step never says a provider is
verified or guaranteed: it shows the review label the API sends ("Under review:
not yet verified by Broka") and says whether the requirements are the provider's
words or something BROKA has checked.

## Zeno's fraud guidance

Two parts that do not depend on a model behaving:

* **Rules** - a message that describes a known scam pattern (a deposit to reserve
  an item; a request for a PIN, OTP or password; a request to skip escrow;
  unexpected "customer care"; a fake or forwarded M-Pesa message; a screenshot
  offered as proof; a changed payee or a personal number replacing the official
  checkout; a link the other party sent; pressure to pay now; a price far below
  market) gets a **written answer**: what the pattern is, what to do, and the
  payment rules, repeated. So do plain questions - what to agree before paying,
  buyer guidance, seller guidance, what to do after a scam. No model is called,
  and these turns are never counted against the day's rationed Zeno sessions.
* **Guard** - a model's reply that contains a phone, till, paybill or account
  number, a web address that is not an approved provider's, a fee figure the
  catalogue does not publish for that provider (including in the next sentence
  after naming it, and a made-up "most charge about 3%"), or a promise BROKA has
  not earned ("guaranteed", "licensed by the CBK", "fully safe") is **replaced**,
  and the action it proposed does not run. The model is also told, in its prompt
  each turn, the live catalogue and what is unknown.

Zeno never says a payment message, screenshot or link is genuine, never calls
anyone a scammer, and never promises BROKA can recover money. English only for
now, like the escrow walkthrough.

## Reporting and Trust & Safety

A scam report is a complaint (`user_feedback`, category `safety`), so the existing
triage queue, alerts and `repeat_reported_users` see it, plus structured details,
up to three private screenshots, and repeat detection.

**A report is not a verdict.** Reports never restrict, flag or re-score anyone:
three **different** reporters of one account or website raise an Alert Centre alert
asking a person to look (one person reporting five times counts once). A
restriction is applied only by an administrator, with a reason, for 1 to 14 days,
for a scope that is actually enforced (today: posting new listings), it never
touches the trust score, it ends by the clock, and the person is told what it is
and can appeal (one open appeal at a time, two per restriction). Evidence is
private to the reporter and administrators; every administrator view is written to
the audit log before the bytes are returned.

## Feature switches

Nothing was switched on.

| Switch | Value | Governs |
|---|---|---|
| `IN_APP_PAYMENTS_ENABLED` | `false` (unchanged) | BROKA taking payments - stays off |
| `ESCROW_GUIDANCE_ENABLED` | `false` (unchanged) | Zeno proposing escrow / the `escrow_services` destination |
| `PAYMENTS_SHOWN` (app build flag) | `false` (unchanged) | whether the app shows any payment screen, including the comparison |
| `ESCROW_PROVIDER_DOMAINS` | the eight domains (four listed, four recognised) | which websites a provider record may link to |
| `ESCROW_PRICING_MAX_AGE_DAYS` / `ESCROW_RECORD_MAX_AGE_DAYS` | 30 / 90 | when information is shown as outdated |

The new screens are reachable only from screens `payments_shown.dart` already
hides. The website keeps showing its escrow box (it did before), now from the
API: with no list it says so rather than showing a stale one.

## Open decisions and information still needed

**Not verified. Everything below needs a person with access to the providers' own pages, the production database or the deployed environments.**

1. **No provider has been verified or approved, and no verification date exists.**
   The four listed providers' facts were read from their own public pages on
   2026-12-09 by the person who built this, not by an administrator. Every one is
   `under_review`; none can be approved until the checks above are recorded. Kenya
   Escrow's STK test (the product owner's) is owner evidence only. Nobody at BROKA has
   tested a full escrow on Kelele, AminiTrust or TumaLock; Kelele's funding step and
   TumaLock's use without its app are specifically unverified (see "The providers
   BROKA lists").
2. **The retirement is not confirmed in production.** The seed marks eConfirm,
   Lipasafe and Shikilia `rejected`, and the tests prove they leave the list, the
   comparison, `GET /pricing/safe-payment` and Zeno. But a stored row wins over the
   seed, and production's stored rows could not be read from the build sandbox. Run
   the steps in "Retiring a provider" and check the public endpoints afterwards.
3. **`ESCROW_PROVIDER_DOMAINS` is updated in the repository, not where it runs.** Render
   and Railway were not reachable from the build sandbox. Until it is set there
   (see "Changing `ESCROW_PROVIDER_DOMAINS` where it is deployed"), admin calls for
   Kelele, AminiTrust and TumaLock are refused.
4. **Legal entities** are unconfirmed for all four (see "The providers BROKA
   lists"). Kenya Escrow's operator is not identified at all, and its site has no
   terms or privacy page at the usual addresses.
5. **Kenya Escrow's bands do not all meet.** At the first amount of each band, take that
   band's own formula minus the previous band's formula there (KSh, unrounded). The
   bands from 1,001 to 50,000 meet (differences of -0.01 to 0.00). Six boundaries do not:
   101 (+9.00), 501 (+0.96), 50,001 (+14.00), 100,001 (+15.00), 150,001 (+10.00) and
   200,001 (+14.98). That may be deliberate M-Pesa step costs or a transcription slip.
   The numbers are shipped exactly as supplied and **match its live pricing page as read
   on 2026-12-09**; that is not a pricing review. Do not change them without confirming
   against its official pricing information.
6. **Whether any provider charges more** (dispute or holding fees). TumaLock's terms
   mention a conflict fee of KSh 100 to 1,000 (recorded: `additional_fees_may_apply` is
   true). Kenya Escrow, Kelele and AminiTrust have not confirmed `false`, so no provider
   is ever ranked. Earlier BROKA research mentioned a dispute fee at Kenya Escrow.
7. **Kelele's funding flow and its `/api/escrow.php` 404** (see "The providers BROKA
   lists") are unresolved. Do a real small escrow before marking anything verified.
8. **AminiTrust**: whether a new buyer needs an account, what KYC it asks and when,
   and whether M-Pesa's own charges are extra are not documented.
9. **TumaLock**: whether a whole transaction can be done in a mobile browser without
   its app, and who holds its "secure trust bank account", are unknown.
10. **Contacts, terms/privacy URLs where missing (Kenya Escrow), supported categories,
    refund conditions, cancellation policy and seller protection** are recorded only
    where a provider's own pages state them; the public view lists what is
    `undocumented` for each.
11. **The native contact pickers have not been compiled or run on a device.** The
    Kotlin (`ContactPicker.kt`, `MainActivity.kt`) and Swift (`AppDelegate.swift`) are
    syntax-checked by reading and, for Swift, a parse check only. They need a build,
    and a check on an Android phone and an iPhone: pick a contact, cancel, and a
    phone with no contacts app. Android 17's `ACTION_PICK_CONTACTS` is a possible
    follow-up, not used.
12. **Not tested on a phone**: Android and iOS handoff to the external browser, mobile
    Chrome's contact picker and share sheet, and the layout on real screens. The
    behaviour is covered by widget and component tests, not by a device.
13. **Escrow Kenya (escrowkenya.com)** is seeded as suspended **on the product
    owner's statement**. The repository holds no record of when or why. Attach the
    original decision to the record's internal notes. The public notice is neutral
    by design ("not on Broka's list"); it makes no claim about the company.
14. **The existing E-Confirm API integration** (`domains/escrow/`) contradicts "no
    external escrow API integrations" in spirit. It is off and untouched, and
    eConfirm's retirement from the directory does not change it. Decide whether to
    remove it.
15. **No four-eyes review**: an administrator can edit and then verify the same
    provider. All administrators hold every permission (`core/permissions.py`).
16. **No RLS exists in this repository** (no SQL, no policy files), so none was
    preserved or added; authorization is entirely in the API. Whether the live
    Supabase project has RLS enabled cannot be seen from here.
17. **Provider logos** are not bundled (trademarks; none could be fetched). A coloured
    initial is shown. `identity.logo_url` exists (on the provider's own domain).
18. **Restrictions enforce only "post new listings".** Blocking offers needs a check in
    the negotiation code (4,000+ lines), which was not touched. The scope is not
    offered until it is enforced.
19. **Zeno's in-chat prompts** (`negotiate.py`) get the scam rules but not the live
    provider list: they are built once at import, so a list in them would go stale.
    The assistant's own prompt is rebuilt every turn and carries the live list. The
    output guard runs on the assistant, not on the in-chat replies.
20. **Swahili and other languages**: the written guidance is English only.
