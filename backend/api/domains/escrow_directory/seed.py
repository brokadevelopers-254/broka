"""The providers BROKA starts with: research inputs, not approvals.

Everything here is what the product owner's preliminary research found on
each provider's own public pages (2026-11), written the way it should be
shown: attributed ("its terms say..."), never as BROKA's own claim. Three
rules held while writing it:

  1. NOTHING IS APPROVED. All three listed providers start `under_review`,
     with every review "pending" and no verification date. A date here
     would claim someone had checked a page; nobody has. The first date a
     provider gets is the day an administrator verifies it
     (POST /admin/escrow-providers/{id}/review).
  2. A BLANK IS A BLANK. Where the research gave no figure or rule the
     field is None, and the app says "not documented - check with the
     provider". Nothing is filled in from memory or from another provider.
  3. THE SEED NEVER OVERRIDES A REVIEWED RECORD. A provider's row in the
     database, once an administrator has edited it, wins over this file
     (catalogue.py). Fixing a typo here does not silently change a fee a
     person has already signed off.

`escrowkenya.com` is here only as SUSPENDED, so it is recognised, never
recommended, and never confused with kenyaescrow.com.

THE LISTED PROVIDERS (2026-12). Kenya Escrow, AminiTrust and TumaLock.
AminiTrust and TumaLock were read from their own public pages
(terms, privacy, FAQ, pricing); every statement about them is worded as
theirs ("Its terms say...") and every fact those pages do not give is left
blank. Reading a page is not verifying a provider: nothing here has been
tested with a real transaction, and the two domains are the ones those
pages and the providers' own app-store listings point to, not ones guessed.

RETIRED, NOT DELETED. eConfirm, Lipasafe, Shikilia and Kelele were taken
off the public directory by the product owner. Their records stay, as
`rejected` (not `suspended`: no safety incident is recorded, they are simply
no longer suitable for the directory), because their ids are already stored
elsewhere (a scam report keeps the provider_id it was filed against) and an
id that no longer resolves would turn history into a dangling reference.

  * A `rejected` record is not listed anywhere: not in GET /escrow-providers,
    its comparison, GET /pricing/safe-payment, or Zeno's choices.
  * THIS FILE DOES NOT OVERRIDE A STORED ROW (rule 3, and catalogue.merge).
    If an administrator ever saved one of these four, that row - `under_review`
    - still wins and the provider stays listed until someone records the
    rejection through POST /admin/escrow-providers/{id}/status. Changing the
    seed is therefore not the whole retirement; ESCROW_PROVIDERS.md says
    how to check the stored rows and finish it.
  * Their domains stay in the allowlist because the validator checks every
    record - including the status change that rejects one - against it.
"""
from __future__ import annotations

import copy

# Provider domains this deployment accepts by default. The deployment's
# ESCROW_PROVIDER_DOMAINS setting replaces it (config.py); a test keeps the
# two in step.
#
# The first three are the listed providers. The rest are recognised and never
# listed: escrowkenya.com (suspended) and the four providers retired from the
# directory, which stay so their records - and the admin call that rejects
# them - still validate.
DEFAULT_PROVIDER_DOMAINS = (
    "kenyaescrow.com",
    "kelele.co.ke",
    "aminitrust.com",
    "tumalock.com",
    "escrowkenya.com",
    "econfirm.co.ke",
    "lipasafe.co.ke",
    "shikilia.co.ke",
)

_KENYA_ESCROW_BANDS = [
    # (min, max, percent, fixed) - KSh the seller receives. Verbatim from
    # https://kenyaescrow.com/pricing as recorded in the research brief.
    (50, 100, "10", "10"),
    (101, 500, "10", "19"),
    (501, 1000, "6", "40"),
    (1001, 5000, "5.4", "46"),
    (5001, 10000, "4.7", "81"),
    (10001, 25000, "4", "151"),
    (25001, 50000, "3.7", "226"),
    (50001, 100000, "3.3", "440"),
    (100001, 150000, "2.8", "955"),
    (150001, 200000, "2.65", "1190"),
    (200001, 240000, "0.3", "5905"),
]


def _trust(sources: list[dict], notes: str) -> dict:
    return {
        "identity_verification": "pending",
        "terms_review": "pending",
        "pricing_review": "pending",
        "operational_test": "not_started",
        "last_verified": None,
        "next_review": None,
        "sources": sources,
        "internal_notes": notes,
        "reviewed_by": None,
    }


def _setup(*, name: str = "unknown", phone: str = "unknown", email: str = "unknown",
           buyer: "bool | None" = None, seller: "bool | None" = None, notes: "list[str] | None" = None) -> dict:
    """transaction_setup: what the provider's own pages say it needs about the
    other party. Anything not stated is "unknown" / None - the default is a
    gap, never a softer "optional". See schema.py."""
    return {
        "counterparty_fields": {"full_name": name, "phone": phone, "email": email},
        "account_registration": {"buyer": buyer, "seller": seller},
        "notes": list(notes or []),
    }


_RETIRED_NOTE = (
    "RETIRED from the public directory on the product owner's instruction (2026-12). No safety incident "
    "is recorded, so the status is `rejected`, not `suspended`. The record and its id are kept because "
    "scam reports store the provider_id they were filed against. If a stored row for this id exists it "
    "overrides this file: record the rejection through POST /admin/escrow-providers/{id}/status.\n")


def _blank_protection() -> dict:
    return {
        "how_funds_are_held": None,
        "when_funds_locked": None,
        "release_conditions": None,
        "auto_release": {"can_occur": None, "description": None},
        "confirmation_window": None,
        "buyer_protection": None,
        "seller_protection": None,
        "dispute_initiation": None,
        "evidence_required": None,
        "dispute_timeframe": None,
        "refund_conditions": None,
        "cancellation_policy": None,
        "deposit_insurance": None,
        "notable_terms": [],
    }


def _econfirm() -> dict:
    protection = _blank_protection()
    protection.update(
        dispute_initiation=("Its terms describe escrow, transaction disputes and complaint handling. "
                            "Read them for how a dispute is opened and how long it takes."),
        notable_terms=["Its terms describe the platform as a fully functional beta."],
    )
    return {
        "id": "econfirm",
        "display_name": "eConfirm",
        "status": "rejected",
        "tagline": "M-Pesa escrow · commission plus payout reserve",
        "identity": {
            "legal_entity_name": "Confirm Delegence Solutions",
            "legal_entity_confirmed": False,
            "operator_note": ("Its terms name Confirm Delegence Solutions as the operator. BROKA has "
                              "not yet confirmed the company's exact registered name."),
            "website_url": "https://econfirm.co.ke/",
            "canonical_domain": "econfirm.co.ke",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": "https://econfirm.co.ke/terms-and-conditions",
            "privacy_url": None,
            "countries": ["KE"],
            "confusable_with": [],
            "logo_url": None,
        },
        "pricing": {
            "disclosure": "published_percentage",
            "currency": "KES",
            "basis": "transaction_value",
            # The 1% is the platform commission ONLY. The brief is explicit:
            # never present it as the total fee. The payout reserve below
            # is a separate charge.
            "commission": {"label": "Platform commission", "payer": "not_stated", "percent": "1"},
            "processing_fees": [],
            "payout_fees": [{
                "label": "Estimated M-Pesa payout reserve",
                "payer": "not_stated",
                "estimated": True,
                # Phone payout and till payout have different bands on its
                # tariffs page. The bands were not in the research brief and
                # the page could not be read, so none are loaded: the
                # calculator shows the commission and withholds a total.
                "documented": False,
                "by_destination": {"phone": {}, "till": {}},
            }],
            "absorbs_mpesa_fees": False,
            "additional_fees_may_apply": None,
            "source_url": "https://econfirm.co.ke/tariffs",
            "quote_url": "https://econfirm.co.ke/",
            "last_verified": None,
            "public_note": ("The 1% is the platform commission only, not the total fee. An estimated "
                            "M-Pesa payout reserve is charged as well, and it differs for a payout to "
                            "a phone and a payout to a till."),
        },
        "conditions": {
            "min_amount": 100,
            "max_amount": 500000,
            "amount_basis": "transaction_value",
            "payment_methods": ["mpesa_stk_push"],
            "payout_methods": ["mpesa_phone", "mpesa_till"],
            "registration_required": None,
            "kyc_required": None,
            "categories": None,
            "regions": None,
            "other": ["Its website advertises transaction values from KSh 100 to KSh 500,000."],
        },
        "protection": protection,
        "transaction_setup": _setup(),
        "trust": _trust(
            [{"label": "Tariffs", "url": "https://econfirm.co.ke/tariffs"},
             {"label": "Terms and conditions", "url": "https://econfirm.co.ke/terms-and-conditions"}],
            _RETIRED_NOTE + "Research input only; nothing verified.\n"
            "- Operator name: the brief says 'Confirm Delegence Solutions'. This repository's earlier "
            "list (pricing/safe_payment.py) said 'Confirm Diligence Solutions Ltd'. Read the terms page "
            "and check the business registry; correct this field and tick legal_entity_confirmed.\n"
            "- Payout reserve: phone and till bands are NOT loaded (not in the brief; the tariffs page "
            "could not be fetched from the build sandbox). Load them from the tariffs page with "
            "documented=true, by_destination.phone and .till, and source_url, then verify pricing.\n"
            "- Who pays the commission and the reserve (buyer, seller, either) is not stated in the "
            "research. BROKA's earlier E-Confirm integration treated the 1% as added on top for the "
            "buyer; that is not evidence of what the provider publishes.\n"
            "- Its terms call the platform a 'fully functional beta': shown to users as a risk note.\n"
            "- additional_fees_may_apply is unknown; until it is confirmed false this provider is never "
            "ranked on total fee."),
    }


def _kenya_escrow() -> dict:
    protection = _blank_protection()
    protection.update(
        release_conditions="Its site describes release as controlled by the buyer.",
        dispute_initiation=("Its site advertises a dispute process that is reviewed by people. How a "
                            "dispute is opened is not recorded here: check its FAQ."),
    )
    return {
        "id": "kenyaescrow",
        "display_name": "Kenya Escrow",
        "status": "under_review",
        "tagline": "M-Pesa escrow · no account needed · fee bands published",
        "identity": {
            "legal_entity_name": None,
            "legal_entity_confirmed": False,
            "operator_note": ("The company that operates this service has not yet been independently "
                              "confirmed."),
            "website_url": "https://kenyaescrow.com/",
            "canonical_domain": "kenyaescrow.com",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": None,
            "privacy_url": None,
            "countries": ["KE"],
            # The two names are easy to confuse and are different websites.
            "confusable_with": [{
                "name": "Escrow Kenya",
                "domain": "escrowkenya.com",
                "note": "A different website. BROKA does not list it. Check the address before you pay.",
            }],
            "logo_url": None,
        },
        "pricing": {
            "disclosure": "published_tiered",
            "currency": "KES",
            "basis": "seller_receives",
            "commission": {
                "label": "Escrow fee (percentage plus fixed charge, by amount)",
                "payer": "buyer",
                "tiers": [{"min": lo, "max": hi, "percent": pct, "fixed": fx}
                          for lo, hi, pct, fx in _KENYA_ESCROW_BANDS],
            },
            "processing_fees": [],
            "payout_fees": [],
            "absorbs_mpesa_fees": True,
            "additional_fees_may_apply": None,
            "source_url": "https://kenyaescrow.com/pricing",
            "quote_url": "https://kenyaescrow.com/pricing",
            "last_verified": None,
            "public_note": ("The fee is the seller's amount times the percentage for its band, plus a "
                            "fixed charge. Its pricing page says users pay no additional M-Pesa "
                            "transaction charge."),
        },
        "conditions": {
            "min_amount": 50,
            "max_amount": 240000,
            "amount_basis": "seller_receives",
            "payment_methods": ["mpesa_stk_push"],
            "payout_methods": None,
            "registration_required": False,
            "kyc_required": None,
            "categories": None,
            "regions": None,
            "other": ["No account is required.",
                      "It sends SMS and WhatsApp notifications."],
        },
        "protection": protection,
        # Read from its homepage form and FAQ (2026-12-09), not from a test
        # transaction: the form asks for both M-Pesa numbers and has no field
        # for the other person's name or email, and its FAQ says there is no
        # registration, login or app for buyers or sellers.
        "transaction_setup": _setup(
            name="not_required", phone="required", email="not_required", buyer=False, seller=False,
            notes=["Its create-deal form asks for the seller's M-Pesa number and yours. It has no field for "
                   "the other person's name or email.",
                   "Its pages describe the buyer creating the transaction."]),
        "trust": _trust(
            [{"label": "Pricing", "url": "https://kenyaescrow.com/pricing"},
             {"label": "FAQ", "url": "https://kenyaescrow.com/faq"},
             {"label": "How it works", "url": "https://kenyaescrow.com/how-it-works"}],
            "Research input only; nothing verified.\n"
            "- 2026-12-09: the fee bands and the KSh 50 - 240,000 limits above were compared with the live "
            "pricing page and matched; that is a reading, not a pricing review (no review has been recorded). "
            "The owner's STK test is evidence from that test only: it does not cover release, refund or "
            "disputes.\n"
            "- transaction_setup was read from the homepage form and FAQ, not from a test transaction. The "
            "site has no terms or privacy page at the usual addresses (they return 404): find them before "
            "approving.\n"
            "- NEVER confuse kenyaescrow.com with escrowkenya.com (suspended). Check every link.\n"
            "- Legal operator not identified: find it in the terms/privacy pages or the registry, then "
            "set legal_entity_name and legal_entity_confirmed.\n"
            "- Fee bands are exactly as in the brief. Continuity check: at each band's first amount, "
            "this band's own formula minus the previous band's formula, in KSh, unrounded: "
            "101 +9.00; 501 +0.96; 1,001 -0.01; 5,001 -0.01; 10,001 -0.01; 25,001 -0.00; "
            "50,001 +14.00; 100,001 +15.00; 150,001 +10.00; 200,001 +14.98. A difference near "
            "zero means the two bands meet. The other six (101, 501 and the four from 50,001) do "
            "not, and may be deliberate M-Pesa step costs or transcription slips: compare every "
            "one against the live pricing page before approving.\n"
            "- Earlier BROKA research (2026-10) mentioned a small fee for disputes. If a dispute or "
            "holding fee exists, additional_fees_may_apply must be true and totals are not comparable.\n"
            "- Terms and privacy URLs, contact details and dispute timeframe were not in the brief."),
    }


def _lipasafe() -> dict:
    protection = _blank_protection()
    protection.update(
        how_funds_are_held=("It states that it holds the funds until the agreed release conditions "
                            "are met."),
        auto_release={"can_occur": True,
                      "description": ("It states that funds may be released automatically when the "
                                      "confirmation period ends without a dispute.")},
        dispute_initiation="Its terms describe evidence-based dispute resolution.",
        deposit_insurance=("It states that funds are not represented as bank deposits and are not "
                           "covered by deposit insurance."),
    )
    return {
        "id": "lipasafe",
        "display_name": "Lipasafe",
        "status": "rejected",
        "tagline": "M-Pesa escrow · account and ID check required",
        "identity": {
            "legal_entity_name": "Holda Fintech Technologies Limited",
            "legal_entity_confirmed": False,
            "operator_note": ("Its terms name Holda Fintech Technologies Limited as the operator. "
                              "BROKA has not yet confirmed this independently."),
            "website_url": "https://lipasafe.co.ke/",
            "canonical_domain": "lipasafe.co.ke",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": "https://lipasafe.co.ke/terms",
            "privacy_url": None,
            "countries": ["KE"],
            "confusable_with": [],
            "logo_url": None,
        },
        "pricing": {
            "disclosure": "quote_required",
            "currency": "KES",
            "basis": "not_stated",
            "commission": None,
            "processing_fees": [],
            "payout_fees": [],
            "absorbs_mpesa_fees": None,
            "additional_fees_may_apply": None,
            "source_url": "https://lipasafe.co.ke/terms",
            "quote_url": "https://lipasafe.co.ke/",
            "last_verified": None,
            "public_note": ("It states that fees, including the escrow and payout charges, are shown "
                            "inside its app before you confirm. No rate is published, so BROKA "
                            "does not estimate one."),
        },
        "conditions": {
            "min_amount": None,
            "max_amount": None,
            "amount_basis": "not_stated",
            "payment_methods": ["mpesa"],
            "payout_methods": None,
            "registration_required": True,
            "kyc_required": True,
            "categories": None,
            "regions": None,
            "other": [],
        },
        "protection": protection,
        "transaction_setup": _setup(),
        "trust": _trust(
            [{"label": "Terms", "url": "https://lipasafe.co.ke/terms"}],
            _RETIRED_NOTE + "Research input only; nothing verified.\n"
            "- Commission: do not invent a rate. Display 'Check live quotation in Lipasafe before "
            "paying' until its pricing schedule is independently confirmed (the owner's instruction).\n"
            "- Operator name taken from its terms; confirm against the registry.\n"
            "- Limits, payout methods, confirmation period length, dispute timeframe, refund rules and "
            "contact details were not in the brief."),
    }


def _shikilia() -> dict:
    protection = _blank_protection()
    protection.update(
        release_conditions="Its website describes delivery being confirmed with a QR code.",
        buyer_protection="Its website describes a 24-hour buyer protection window.",
        dispute_timeframe="Its website advertises a dispute review within 24 to 48 hours.",
    )
    return {
        "id": "shikilia",
        "display_name": "Shikilia",
        "status": "rejected",
        "tagline": "M-Pesa escrow on WhatsApp",
        "identity": {
            "legal_entity_name": None,
            "legal_entity_confirmed": False,
            "operator_note": ("Its homepage names Jeno-tech Solutions and Jo-Jo Mani Investment "
                              "Limited, and its footer identifies Jo-Jo Mani Investment Ltd and "
                              "refers to Travel Pay and Jeno-Tech. Which company is responsible for "
                              "the escrow transaction has not been confirmed."),
            "website_url": "https://www.shikilia.co.ke/",
            "canonical_domain": "shikilia.co.ke",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": None,
            "privacy_url": None,
            "countries": ["KE"],
            "confusable_with": [],
            "logo_url": None,
        },
        "pricing": {
            "disclosure": "not_disclosed",
            "currency": "KES",
            "basis": "not_stated",
            "commission": None,
            "processing_fees": [],
            "payout_fees": [],
            "absorbs_mpesa_fees": None,
            "additional_fees_may_apply": None,
            "source_url": "https://www.shikilia.co.ke/checkout",
            "quote_url": "https://www.shikilia.co.ke/checkout",
            "last_verified": None,
            "public_note": ("Its website advertises no monthly fee and a per-transaction fee. No "
                            "percentage or fixed charge is published, so BROKA does not estimate one."),
        },
        "conditions": {
            "min_amount": 10,
            "max_amount": None,
            "amount_basis": "not_stated",
            "payment_methods": ["mpesa"],
            "payout_methods": None,
            "registration_required": None,
            "kyc_required": None,
            "categories": None,
            "regions": None,
            "other": ["The deal runs on WhatsApp.",
                      "Its checkout currently shows a KSh 10 minimum."],
        },
        "protection": protection,
        "transaction_setup": _setup(),
        "trust": _trust(
            [{"label": "Checkout", "url": "https://www.shikilia.co.ke/checkout"},
             {"label": "Protection", "url": "https://www.shikilia.co.ke/protection"}],
            _RETIRED_NOTE + "Research input only; nothing verified.\n"
            "- The responsible legal entity is unresolved: homepage and footer name different "
            "companies. Do not approve until the entity responsible for the escrow transaction is "
            "confirmed from its terms and the registry.\n"
            "- shikilia.com is an unrelated project (a cash-transfer programme); only shikilia.co.ke is "
            "this provider.\n"
            "- Fee: not publicly specified. Display 'Fee not publicly specified - confirm before "
            "paying' (the owner's instruction). Do not infer one.\n"
            "- An earlier BROKA list said it 'refunds the buyer if the seller goes silent'. That is NOT "
            "in the current research and has not been carried over; confirm from its terms before "
            "saying it."),
    }


def _kelele() -> dict:
    protection = _blank_protection()
    protection.update(
        how_funds_are_held="Its terms say Kelele holds the funds until both parties confirm completion of the "
                           "transaction.",
        release_conditions="Its terms say funds are held until both parties confirm completion; the buyer "
                           "releases them to the seller.",
        auto_release={"can_occur": True,
                      "description": ("Its FAQ says funds are released to the seller automatically if the buyer "
                                      "neither releases nor disputes before the inspection period ends.")},
        confirmation_window="Its escrow page lets the buyer choose an inspection period of 1, 3, 7 or 14 days "
                            "when creating the escrow.",
        dispute_initiation="Its FAQ says either party can raise a dispute during the inspection period, and "
                           "the funds stay on hold while its team reviews evidence from both sides.",
        dispute_timeframe="Its terms say disputes are reviewed within 3 to 5 business days.",
        cancellation_policy="Its FAQ says a pending escrow can be cancelled before it is funded; once it is "
                            "funded, cancelling needs both parties to agree or a dispute decision.",
        notable_terms=["Its terms say Kelele's decision in a dispute is final and binding.",
                       "Its terms say Kelele is not responsible for the quality of the goods or services."],
    )
    return {
        "id": "kelele",
        "display_name": "Kelele",
        "status": "rejected",
        "tagline": "Escrow service on the Kelele platform",
        "identity": {
            "legal_entity_name": "Kelele Entertainment",
            "legal_entity_confirmed": False,
            "operator_note": ("Its homepage footer names Kelele Entertainment, Nairobi. Its terms call Kelele "
                              "'a digital platform operated in Kenya' and name no registered company. BROKA "
                              "has not confirmed who operates it."),
            # Its escrow service is a page of a larger creator platform; the
            # escrow page is the address that starts one.
            "website_url": "https://kelele.co.ke/escrow.html",
            "canonical_domain": "kelele.co.ke",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": "https://kelele.co.ke/terms.html",
            "privacy_url": "https://kelele.co.ke/privacy.html",
            "countries": ["KE"],
            "confusable_with": [],
            "logo_url": None,
        },
        "pricing": {
            # Its fee is a percentage with a floor and a cap. The calculator
            # can do a percentage, a fixed charge or bands, not a minimum and
            # a maximum, and bands would need a top amount it does not
            # publish: a figure here would be wrong at the small and large
            # ends. So no estimate; the published formula is the note.
            "disclosure": "under_review",
            "currency": "KES",
            "basis": "transaction_value",
            "commission": None,
            "processing_fees": [],
            "payout_fees": [],
            "absorbs_mpesa_fees": None,
            "additional_fees_may_apply": None,
            "source_url": "https://kelele.co.ke/terms.html",
            "quote_url": "https://kelele.co.ke/escrow.html",
            "last_verified": None,
            "public_note": ("Its terms say the fee is 2.5% of the transaction value, with a minimum of KSh 200 "
                            "and a maximum of KSh 5,000, paid by the buyer on top of the transaction amount. "
                            "BROKA's calculator cannot apply a minimum and a maximum, so it shows no estimate."),
        },
        "conditions": {
            "min_amount": None,
            "max_amount": None,
            "amount_basis": "not_stated",
            "payment_methods": ["mpesa_paybill"],
            "payout_methods": None,
            "registration_required": None,
            "kyc_required": None,
            "categories": None,
            "regions": None,
            "other": ["Its funding step tells the buyer to pay by M-Pesa Paybill and then type the M-Pesa "
                      "reference code into the page.",
                      "Its escrow page also lists bank transfer, card and a Kelele wallet; its funding step "
                      "shows only M-Pesa Paybill.",
                      "Its terms say the financial features, escrow included, are for users aged 18 and over."],
        },
        "protection": protection,
        "transaction_setup": _setup(
            name="optional", phone="optional", email="optional", buyer=None, seller=False,
            notes=["Its create-escrow form asks for the seller's name, phone and email and does not mark any "
                   "of them as required. The seller is notified by WhatsApp, SMS or email.",
                   "Its FAQ says the seller does not need an account to receive funds. Whether the buyer "
                   "needs one to create an escrow is not stated.",
                   "BROKA has not tested a full escrow on Kelele."]),
        "trust": _trust(
            [{"label": "Escrow page", "url": "https://kelele.co.ke/escrow.html"},
             {"label": "Terms of service", "url": "https://kelele.co.ke/terms.html"},
             {"label": "Privacy policy", "url": "https://kelele.co.ke/privacy.html"}],
            _RETIRED_NOTE + "Research input only; nothing verified. Read from its public pages on 2026-12-09.\n"
            "- A working-looking escrow form is NOT proof of settlement. Its funding screen has the buyer "
            "send money to a Paybill and then TYPE the M-Pesa reference; the page's script posts that "
            "reference to /api/escrow.php. Nothing on the page shows the reference being checked with "
            "Safaricom. When this was read, a plain GET of /api/escrow.php (the request the page itself "
            "makes on load) returned an HTTP 404 page. That was not investigated: it may be a routing "
            "detail. Do a real small escrow end to end (create, fund, release, dispute) before any review "
            "is marked verified or an operational test is marked passed.\n"
            "- Its escrow page badges say 'Licensed - Kenyan compliant' and 'Funds held in trust'. No "
            "licence or trustee is named. Do not repeat either as a BROKA statement.\n"
            "- Its hero says 'M-Pesa, Bank & Card'; the funding step shows Paybill only. Its terms mention "
            "only M-Pesa.\n"
            "- Legal operator: the footer says 'Kelele Entertainment'. Check the business registry.\n"
            "- Account rules: its terms say an account is needed for 'certain features' without saying "
            "escrow; the page uses a login session (the escrow API is called with credentials; "
            "/profile.php redirects). Test whether a buyer can create an escrow without one.\n"
            "- The fee is 2.5% (min KSh 200, max KSh 5,000, buyer pays on top) per its terms and FAQ. "
            "pricing.disclosure stays 'under_review' because the calculator cannot express a floor and a "
            "cap; do not approximate it with bands without a published top amount. Its create form rejects "
            "amounts under KSh 100 (page script); no limit is published, so none is recorded.\n"
            "- Seller-detail fields are 'optional' because the page does not require them; whether the "
            "server does is untested.\n"
            "- Paybill number: deliberately not recorded here or anywhere public (Zeno's guard replaces any "
            "reply carrying one)."),
    }


def _aminitrust() -> dict:
    protection = _blank_protection()
    protection.update(
        how_funds_are_held="Its security page says the payment is held by AminiTrust, not paid to the seller, "
                           "until the buyer confirms. It does not name a bank or trust account.",
        when_funds_locked="Its FAQ says the funds are locked once the buyer pays, which happens only after the "
                          "other side has accepted the deal.",
        release_conditions="Its FAQ says the money is released to the seller's M-Pesa when the buyer confirms "
                           "they are happy.",
        confirmation_window="Its security page mentions an inspection period agreed for the deal. It does not "
                            "say how long it is or what happens when it ends.",
        buyer_protection="Its pages say the buyer's payment is held until the buyer confirms, and the buyer "
                         "can raise a dispute instead of confirming.",
        seller_protection="Its pages say the seller can see the payment is secured before shipping and that "
                          "the buyer cannot take it back on their own.",
        dispute_initiation="Its FAQ says either side can raise a dispute from inside the deal, and its team "
                           "reviews the evidence from both sides and makes a decision.",
        evidence_required="Its security page gives photos, messages and delivery details as examples of "
                          "evidence.",
        refund_conditions="Its FAQ says the money held goes back to the buyer if a dispute is decided in the "
                          "buyer's favour or both sides agree to cancel. Its pricing page says the fee is not "
                          "refunded if the buyer cancels without cause after the seller has begun delivery.",
        notable_terms=["Its terms say you agree to be bound by its decision in a dispute.",
                       "Its security page says settling directly with the other person instead of through "
                       "AminiTrust means losing the escrow protection."],
    )
    return {
        "id": "aminitrust",
        "display_name": "AminiTrust",
        "status": "under_review",
        "tagline": "M-Pesa escrow · account needed for both sides",
        "identity": {
            "legal_entity_name": "Amini Vertex Limited",
            "legal_entity_confirmed": False,
            "operator_note": ("Its About page says AminiTrust is a product of Amini Vertex Limited, and its "
                              "Google Play listing shows the same name. BROKA has not confirmed the "
                              "company's registration."),
            "website_url": "https://aminitrust.com/",
            "canonical_domain": "aminitrust.com",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": "https://aminitrust.com/terms",
            "privacy_url": "https://aminitrust.com/privacy",
            "countries": ["KE"],
            "confusable_with": [],
            "logo_url": None,
        },
        "pricing": {
            "disclosure": "published_percentage",
            "currency": "KES",
            "basis": "transaction_value",
            "commission": {"label": "Escrow fee (percentage of the deal value)", "payer": "either",
                           "percent": "2.5"},
            "processing_fees": [],
            "payout_fees": [],
            # Its pages say "no hidden charges", which is about its own fee. They
            # do not say whether M-Pesa's charges are extra, so no total is shown.
            "absorbs_mpesa_fees": None,
            "additional_fees_may_apply": None,
            "source_url": "https://aminitrust.com/pricing",
            "quote_url": "https://aminitrust.com/pricing",
            "last_verified": None,
            "public_note": ("Its pricing page says the fee is 2.5% of the deal value, paid by the buyer by "
                            "default; both sides can agree to split it or have the seller pay. It says the "
                            "first escrow is free. It does not say whether M-Pesa's own charges are extra, so "
                            "BROKA shows no total."),
        },
        "conditions": {
            "min_amount": None,
            "max_amount": None,
            "amount_basis": "not_stated",
            "payment_methods": ["mpesa_stk_push"],
            "payout_methods": ["mpesa"],
            "registration_required": True,
            "kyc_required": None,
            "categories": None,
            "regions": None,
            "other": ["Its site says there is no minimum amount.",
                      "Its privacy policy lists government-issued ID for identity verification (KYC) among the "
                      "information it collects. It does not say when this is required.",
                      "Its terms say you must be at least 18 to create an account."],
        },
        "protection": protection,
        "transaction_setup": _setup(
            name="unknown", phone="optional", email="optional", buyer=True, seller=True,
            notes=["Its pages describe both the buyer and the seller using an AminiTrust account. Its help "
                   "pages say the seller needs one to accept a deal and to receive the M-Pesa payout.",
                   "Either side can start a deal and invite the other by email or phone: one of the two is "
                   "enough.",
                   "It publishes a web sign-in and Android and iPhone apps. BROKA has not tested whether a "
                   "whole deal can be completed in a mobile browser."]),
        "trust": _trust(
            [{"label": "Pricing", "url": "https://aminitrust.com/pricing"},
             {"label": "Terms of service", "url": "https://aminitrust.com/terms"},
             {"label": "Privacy policy", "url": "https://aminitrust.com/privacy"},
             {"label": "How it works", "url": "https://aminitrust.com/how-it-works"},
             {"label": "Security", "url": "https://aminitrust.com/security"},
             {"label": "FAQ", "url": "https://aminitrust.com/faq"}],
            "Research input only; nothing verified. Read from its public pages on 2026-12-09.\n"
            "- Account rule: the seller needing an account is stated outright (use-case page: 'They need an "
            "account to accept and to receive their payout'). The buyer needing one is read from its FAQ "
            "('How do I create an account?'), terms ('create an account') and its app screens, not from a "
            "sentence about buyers. Confirm by starting a deal as a new buyer.\n"
            "- Domain: aminitrust.com. Corroborated by its Google Play and App Store listings, which link "
            "back to it; developer and company pages are on subdomains that the allowlist does not accept "
            "as links.\n"
            "- Legal operator: 'Amini Vertex Limited' per its About page and Play listing. Check the "
            "registry; its terms say only that they are governed by the law of 'the jurisdiction in which "
            "our company is registered'.\n"
            "- Fee: 2.5% per its pricing page and FAQ, first escrow free. additional_fees_may_apply and "
            "absorbs_mpesa_fees are left unknown on purpose (no statement about M-Pesa's charges or about "
            "dispute fees). Businesses over KSh 5M a month are offered negotiated rates from 1.8%: not "
            "relevant to buyers, not recorded.\n"
            "- Not documented anywhere read: limits, where the money is held, the inspection period's length "
            "and what happens when it ends, dispute timeframe, whether KYC is mandatory, whether the web "
            "app alone can complete a deal.\n"
            "- Test with a real small deal in a mobile browser before any operational test is marked "
            "passed."),
    }


def _tumalock() -> dict:
    protection = _blank_protection()
    protection.update(
        how_funds_are_held="Its terms say funds are held in a secure trust bank account. The bank and the "
                           "trustee are not named.",
        release_conditions="Its terms say the seller cannot access the funds until the goods are confirmed "
                           "delivered; the buyer confirms receipt and unlocks the payment, and it then "
                           "releases the funds to the seller.",
        dispute_initiation="Its terms describe a structured resolution mechanism with a resolution "
                           "committee, and its FAQ says its support team reviews evidence from both parties.",
        notable_terms=["Its terms say funds already held for a transaction are not automatically cancelled or "
                       "refunded if an account is suspended; they stay held pending review or dispute "
                       "resolution.",
                       "Its terms say unresolved disputes may be referred to a court of law."],
    )
    return {
        "id": "tumalock",
        "display_name": "TumaLock",
        "status": "under_review",
        "tagline": "Escrow with phone-verified accounts and SMS alerts",
        "identity": {
            "legal_entity_name": "Tumalock Escrow Limited",
            "legal_entity_confirmed": False,
            "operator_note": ("Its Google Play listing is titled Tumalock Escrow Limited; its website and "
                              "terms say only Tumalock Escrow. BROKA has not confirmed the company's "
                              "registration."),
            "website_url": "https://www.tumalock.com/",
            "canonical_domain": "tumalock.com",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": "https://www.tumalock.com/terms",
            "privacy_url": "https://www.tumalock.com/privacy-policy",
            "countries": ["KE"],
            "confusable_with": [],
            "logo_url": None,
        },
        "pricing": {
            # Its terms give the two ends of a fee scale, not a formula, so
            # nothing can be calculated between them.
            "disclosure": "under_review",
            "currency": "KES",
            "basis": "not_stated",
            "commission": None,
            "processing_fees": [],
            "payout_fees": [],
            "absorbs_mpesa_fees": None,
            # Its terms say a conflict fee may be charged in a dispute.
            "additional_fees_may_apply": True,
            "source_url": "https://www.tumalock.com/terms",
            "quote_url": None,
            "last_verified": None,
            "public_note": ("Its terms say the service fee ranges from KSh 10 for items worth up to KSh 100 to "
                            "up to KSh 1,000 for items worth KSh 249,000. No formula is published, so BROKA "
                            "shows no estimate. Its terms also say both parties may be asked to deposit a "
                            "conflict fee of KSh 100 to KSh 1,000 if there is a dispute."),
        },
        "conditions": {
            "min_amount": None,
            "max_amount": None,
            "amount_basis": "not_stated",
            "payment_methods": ["mpesa"],
            "payout_methods": ["mpesa"],
            "registration_required": True,
            "kyc_required": None,
            "categories": None,
            "regions": None,
            "other": ["Its terms say that for larger purchases, multiple deposits or bank payment "
                      "arrangements may apply.",
                      "Its terms say each phone number can be linked to only one account."],
        },
        "protection": protection,
        "transaction_setup": _setup(
            name="required", phone="required", email="required", buyer=True, seller=True,
            notes=["Its terms say every user registers with their real full name, a Kenyan mobile number and "
                   "an email address, and verifies the number with an SMS code before they can lock, "
                   "receive or unlock funds.",
                   "Its FAQ says you invite the other person from your dashboard after registering; they "
                   "get an email or in-app notification.",
                   "BROKA has not tested whether a whole transaction can be completed in a mobile browser "
                   "without its app."]),
        "trust": _trust(
            [{"label": "Terms and conditions", "url": "https://www.tumalock.com/terms"},
             {"label": "Privacy policy", "url": "https://www.tumalock.com/privacy-policy"},
             {"label": "FAQ", "url": "https://www.tumalock.com/faq"},
             {"label": "About", "url": "https://www.tumalock.com/about"}],
            "Research input only; nothing verified. Read from its public pages on 2026-12-09.\n"
            "- Domain: tumalock.com (it redirects to www.tumalock.com). Corroborated by its Google Play "
            "listing, which links to www.tumalock.com. Not guessed.\n"
            "- Legal operator: the Play listing is titled 'Tumalock Escrow Limited'; the site says "
            "'Tumalock Escrow'. Check the registry. Its terms say funds are held in a 'secure trust bank "
            "account' without naming the bank: ask who holds it and whether it is regulated.\n"
            "- Browser use is UNTESTED. The site has a web sign-in (/dashboard redirects to /auth) and an "
            "Android app; its About page describes dialling 'LOCK PAYMENT' and 'UNLOCK PAYMENT' (the links "
            "are images or emoji-prefixed text, so the mechanism is unclear). Registering needs a Kenyan "
            "mobile with an SMS code. Do not call it app-free until a lock, a delivery confirmation and an "
            "unlock have been done in a mobile browser.\n"
            "- The buyer's payment method is not stated (the privacy policy names Safaricom M-Pesa as its "
            "payment processor; the About page says the seller is paid to their registered M-Pesa number). "
            "payment_methods is recorded as plain 'mpesa' for that reason.\n"
            "- Fee: only the range is published. No limits are published: the KSh 249,000 in the fee scale is "
            "the top of the scale in its terms, not a stated maximum.\n"
            "- transaction_setup: name, phone and email are 'required' because its terms require every "
            "participant to register with all three, not because a form was seen asking the inviter for "
            "them. Confirm what the invite form asks for.\n"
            "- additional_fees_may_apply is true: its terms mention a KSh 100-1,000 conflict fee in disputes."),
    }


def _escrowkenya() -> dict:
    return {
        "id": "escrowkenya",
        "display_name": "Escrow Kenya",
        "status": "suspended",
        "tagline": None,
        "identity": {
            "legal_entity_name": None,
            "legal_entity_confirmed": False,
            "operator_note": None,
            "website_url": "https://escrowkenya.com/",
            "canonical_domain": "escrowkenya.com",
            "contact_email": None,
            "contact_phone": None,
            "terms_url": None,
            "privacy_url": None,
            "countries": None,
            "confusable_with": [{
                "name": "Kenya Escrow",
                "domain": "kenyaescrow.com",
                "note": "A different website.",
            }],
            "logo_url": None,
        },
        "pricing": {
            "disclosure": "under_review",
            "currency": "KES",
            "basis": "not_stated",
            "commission": None,
            "processing_fees": [],
            "payout_fees": [],
            "absorbs_mpesa_fees": None,
            "additional_fees_may_apply": None,
            "source_url": None,
            "quote_url": None,
            "last_verified": None,
            "public_note": None,
        },
        "conditions": {
            "min_amount": None, "max_amount": None, "amount_basis": "not_stated",
            "payment_methods": None, "payout_methods": None, "registration_required": None,
            "kyc_required": None, "categories": None, "regions": None, "other": [],
        },
        "protection": _blank_protection(),
        "transaction_setup": _setup(),
        "trust": _trust(
            [],
            "SUSPENDED per the product owner's brief ('the previously suspended escrowkenya.com'). "
            "No incident record, date or reason exists in this repository: attach the original "
            "decision here when it is found. Earlier BROKA releases listed this provider as active "
            "(pricing/safe_payment.py, the app's offline list, web/src/lib/safety.ts); those lists "
            "are removed. Do not reinstate except through review."),
        # Neutral on purpose: it says what BROKA lists, not why. A statement
        # about a company's conduct needs evidence BROKA has not published.
        "public_notice": ("Escrow Kenya (escrowkenya.com) is not on Broka's list. It is a different "
                          "website from Kenya Escrow (kenyaescrow.com)."),
    }


def records() -> list[dict]:
    """A fresh copy of every seed record. Callers may modify the result.

    Order: the listed providers (in the order the product owner named them),
    then the four retired ones, then the suspended one."""
    return copy.deepcopy([_kenya_escrow(), _aminitrust(), _tumalock(), _kelele(),
                          _econfirm(), _lipasafe(), _shikilia(), _escrowkenya()])
