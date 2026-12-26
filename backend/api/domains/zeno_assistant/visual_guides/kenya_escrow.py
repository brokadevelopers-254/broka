"""Kenya Escrow's visual guidance manifest (Stage 2 pilot).

Every fact below is read off the four reference screenshots hosted on
BROKA's own public asset domain (media.broka.co.ke). Nothing here describes a
screen we do not have a reference for: payment confirmation, seller
notification, tracking, delivery confirmation, disputes/refunds and funds
release are listed in ``unsupported_stages`` so Zeno names the information
gap instead of inventing the provider's procedure.

The URLs are the exact public objects already in R2. Do not re-host, copy
into app assets or substitute a mirror: the client checks the host too.
"""
from __future__ import annotations

MEDIA_HOST = "media.broka.co.ke"
_BASE = f"https://{MEDIA_HOST}/img/escrow_guides"

# Shared warning texts - kept in the manifest (never typed by the model).
W_PROVIDER_CLAIMS = (
    "Everything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, "
    "Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" "
    "promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just "
    "by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back."
)
W_DEMO_DEADLINE = (
    "The deadline date shown on the screenshot is worked out from when the example was taken. "
    "Your real deadline is calculated by the provider from the duration you actually choose when you fill it in."
)
W_DEMO_AMOUNTS = (
    "KSh 2,500 and KSh 2,681 are demonstration figures from this screenshot, not a live quotation for your deal. "
    "Check the provider's current pricing and the amounts displayed on your own screen before paying."
)
W_MASKED_NUMBERS = (
    "Masked M-Pesa numbers are not payment recipients: 07XX XXX XXX is only a placeholder, never a real phone "
    "number. Never send money directly to a seller's personal M-Pesa number just because a form has a field for "
    "it - follow and verify the provider's own displayed payment instructions on its official site."
)

KENYA_ESCROW_MANIFEST: dict = {
    "provider_id": "kenya_escrow",
    # The directory and /pricing/safe-payment call it "kenyaescrow"; the Stage 2
    # manifest id is "kenya_escrow". Aliases map between them without ever
    # swallowing a different provider such as Escrow Kenya or Kelele.
    "aliases": ["kenyaescrow"],
    "display_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "canonical_domain": "kenyaescrow.com",
    # Catalogue review status - kept explicit so Zeno never presents the
    # provider as verified by Broka.
    "review_label": "Under review: not yet verified by Broka",
    "transaction_types": {
        "product": {
            "label": "Product",
            "meaning": "A physical item the seller supplies to you (for example a router, phone or laptop), "
                       "so you can check it physically on delivery.",
        },
        "service": {
            "label": "Service",
            "meaning": "Work someone performs or a digital outcome they deliver (for example logo design, "
                       "writing or development), judged by agreed deliverables, formats and revisions rather "
                       "than physical inspection of a parcel.",
        },
    },
    # transaction_details appears ONCE. The product and service images are
    # alternative illustrations of that single stage, never two steps in a row.
    "stage_order": ["provider_intro", "transaction_details", "payment_details"],
    # Shilling figures printed on the screenshots that guard_reply may otherwise
    # mistake for unpublished fees when the provider's name is in the paragraph:
    # 73 ("Ksh 73M+ secured" homepage marketing stat) and the payment demo's
    # 2,500 / 2,681 and their arithmetic difference 181. Scoped to these stages only.
    "stage_demo_amounts": {
        "provider_intro": frozenset({"73"}),
        "transaction_details": frozenset(),
        "payment_details": frozenset({"2500", "2681", "181"}),
    },
    "stages": {
        "provider_intro": {
            "label": "Introduction",
            "goal": "Understand what Kenya Escrow advertises and how escrow works in principle.",
        },
        "transaction_details": {
            "label": "Transaction details",
            "goal": "Fill in transaction type, name, description and escrow duration on the Details step.",
        },
        "payment_details": {
            "label": "Payment information",
            "goal": "Read the payment-information screen's fields and amounts before doing anything on the provider's site.",
        },
    },
    "assets": [
        {
            "id": "ke_homepage",
            "stage": "provider_intro",
            "transaction_type": "all",
            "url": f"{_BASE}/01-homepage-example.webp",
            "purpose": "Homepage introduction",
            "title": "Kenya Escrow homepage",
            "width": 1000,
            "height": 1500,
            "caption": "Reference screenshot of Kenya Escrow's public homepage.",
            "look_for": [
                "The Kenya Escrow name and shield logo, and the pill badge reading \"Kenya's #1 Escrow Service\".",
                "The headline \"Kenya Escrow — Secure Escrow Services in Kenya.\" and the paragraph explaining "
                "that they hold the buyer's M-Pesa payment until agreed conditions are met, then release to the seller.",
                "The three statistic cards: 12,500+ Happy Users, Ksh 73M+ Secured and 4.9 star Avg. Rating.",
                "The three green-tick lines: \"No signup required\", \"No M-Pesa transaction fees\" and "
                "\"Instant M-Pesa release\" - plus the green menu button in the top corner.",
            ],
            "next_action": (
                "This is only the provider's introduction page - showing it does not create a transaction. "
                "When you choose to start on the provider's own site, the next supported stage is their "
                "Details form (1 Details -> 2 Payment at the top)."
            ),
            "warnings": [W_PROVIDER_CLAIMS],
            "screen_facts": (
                "Header: shield logo and 'Kenya Escrow' text, bright green hamburger menu button top right. "
                "Green pill badge: 'Kenya's #1 Escrow Service'. Main heading: 'Kenya Escrow — Secure Escrow "
                "Services in Kenya.' Paragraph text: \"Buy & sell online with escrow protection — we hold "
                "the buyer's M-Pesa payment until the agreed conditions are met, then release to the seller "
                "instantly. No accounts. No hidden fees. Instant release.\" Three dark stat cards: '12,500+' "
                "HAPPY USERS, 'Ksh 73M+' SECURED, '4.9 ★' AVG. RATING. Three green checkmark bullets: "
                "'No signup required', 'No M-Pesa transaction fees', 'Instant M-Pesa release'."
            ),
            "fallback_explanation": (
                "Kenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. "
                "On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the "
                "headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: "
                "it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to "
                "the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays "
                "12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup "
                "required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\n"
                + W_PROVIDER_CLAIMS
            ),
        },
        {
            "id": "ke_product_details",
            "stage": "transaction_details",
            "transaction_type": "product",
            "url": f"{_BASE}/02-product-details-airtel-router.webp",
            "purpose": "Product transaction example",
            "title": "Transaction details — product example",
            "width": 1000,
            "height": 1500,
            "caption": "Product illustration of the Details stage (Airtel 4G router example).",
            "look_for": [
                "The stepper at the top: step 1 \"Details\" is active and step 2 is \"Payment\".",
                "The \"I'm buying a...\" dropdown set to \"Product (Phones, Electronics...)\": it is the Product "
                "option because this example buys a physical item.",
                "Item / Service Name filled as \"Airtel 4G router\" and Description filled as \"Airtel 4G "
                "router with Wi-Fi, including the power adapter.\" (Description is marked optional on screen, "
                "but it is what records exactly what the seller agreed to supply).",
                "Escrow Duration chips: 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days, with \"7 days\" selected "
                "here and 7 also entered in the custom days box.",
                "The yellow deadline line \"Deadline will be 31/12/2026, 22:07 (7 days from now)\" and the "
                "green-yellow \"Continue\" button at the bottom.",
            ],
            "next_action": (
                "Continue moves from step 1 (Details) to step 2 (Payment) on the provider's site. Tapping "
                "Continue in this chat with Zeno instead shows you the payment-information reference - it "
                "does not press anything on Kenya Escrow or create a transaction."
            ),
            "warnings": [
                "Seven days is only what this example selected, not a fixed rule and not a recommendation for "
                "every product. Pick a duration that covers delivery plus enough time to inspect the item "
                "properly, and that matches what you and the seller agreed.",
                W_DEMO_DEADLINE,
            ],
            "screen_facts": (
                "Top stepper: green circle '1 Details' connected to grey circle '2 Payment'. Label \"I'm "
                "buying a...\" dropdown shows 'Product (Phones, Electronics...)'. Field 'Item / Service Name' "
                "contains 'Airtel 4G router'. Field 'Description (optional)' contains 'Airtel 4G router with "
                "Wi-Fi, including the power adapter.'. Section 'Escrow Duration' has six pill buttons: '1 hr', "
                "'3 hrs', '24 hrs', '2 days', '3 days', and '7 days' (outlined in green as selected). Below "
                "them a number input box shows '7' with a 'days' unit pill on its right. Yellow caption: "
                "'Deadline will be 31/12/2026, 22:07 (7 days from now)'. Large gradient button at bottom: "
                "'Continue' with an arrow."
            ),
            "fallback_explanation": (
                "This is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying "
                "a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is "
                "\"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its "
                "accessories so what the seller must supply is unambiguous.\n\n"
                "Escrow Duration offers 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days chips plus a custom days "
                "box. Here 7 days is chosen and the page calculates \"Deadline will be 31/12/2026, 22:07 (7 "
                "days from now)\". That is only the example's choice: choose a period that fits your agreed "
                "delivery and inspection time, not automatically 7 days. " + W_DEMO_DEADLINE + "\n\n"
                "Continue moves you to step 2, Payment, on the provider's website."
            ),
        },
        {
            "id": "ke_service_details",
            "stage": "transaction_details",
            "transaction_type": "service",
            "url": f"{_BASE}/03-service-details-logo-design.webp",
            "purpose": "Service transaction example",
            "title": "Transaction details — service example",
            "width": 1000,
            "height": 1500,
            "caption": "Service illustration of the Details stage (logo design example).",
            "look_for": [
                "Under \"Start a Secure Transaction\" is the same stepper: step 1 \"Details\" active, step 2 "
                "\"Payment\" next - this is the SAME Details stage as the product example, not an extra step.",
                "The \"I'm buying a...\" dropdown set to \"Service (Freelancing, ebooks...)\": chosen for "
                "services rather than physical goods.",
                "Item / Service Name is \"Logo design\" and Description is \"One custom logo supplied in PNG "
                "and SVG formats, with two revisions.\" - deliverable, file formats and revision count in one sentence.",
                "Escrow Duration chips (1 hr, 3 hrs, 24 hrs, 2 days, 3 days, 7 days) with \"3 days\" selected "
                "here and 3 in the custom days box.",
                "The yellow deadline line \"Deadline will be 27/12/2026 (3 days from now)\" and the \"Continue\" button.",
            ],
            "next_action": (
                "Continue moves from Details to step 2 (Payment) on the provider's site. In this chat, Continue "
                "shows Zeno's payment-information reference next - it never submits your description or creates a deal."
            ),
            "warnings": [
                "Three days is just this service example's selection. Choose the duration around the agreed "
                "delivery and review window for the work - not automatically 3 days or 7 days.",
                W_DEMO_DEADLINE,
            ],
            "screen_facts": (
                "Card titled 'Start a Secure Transaction' with a small green Verified-style icon top right. "
                "Stepper: '1 Details' (green, active) and '2 Payment'. Label \"I'm buying a...\" dropdown shows "
                "'Service (Freelancing, ebooks...)'. 'Item / Service Name' contains 'Logo design'. "
                "'Description (optional)' contains 'One custom logo supplied in PNG and SVG formats, with two "
                "revisions.'. 'Escrow Duration' chips: '1 hr', '3 hrs', '24 hrs', '2 days', '3 days' (outlined "
                "green, selected), '7 days'. Custom duration input box shows '3' with 'days' unit pill. Yellow "
                "text: 'Deadline will be 27/12/2026 (3 days from now)'. Bottom gradient button: 'Continue' with arrow."
            ),
            "fallback_explanation": (
                "This is the Details step (step 1 of 2) for a service, using a logo design as the example. "
                "\"I'm buying a...\" is \"Service (Freelancing, ebooks...)\", Item / Service Name is \"Logo "
                "design\", and Description reads \"One custom logo supplied in PNG and SVG formats, with two "
                "revisions.\" For a service there is no parcel to open, so the description is what pins down "
                "the deliverable (one logo), the formats (PNG and SVG) and how many revisions are included "
                "(two) - plus deadlines or other terms you agreed. Write those terms you agreed with the "
                "provider of the service, not product shipping details.\n\n"
                "Here Escrow Duration is set to 3 days (chips run from 1 hr to 7 days, plus a custom days box) "
                "and the page computes \"Deadline will be 27/12/2026 (3 days from now)\". Three days is only "
                "an example. " + W_DEMO_DEADLINE + "\n\nContinue goes to step 2, Payment, on the provider's site."
            ),
        },
        {
            "id": "ke_payment_details",
            "stage": "payment_details",
            "transaction_type": "all",
            "url": f"{_BASE}/04-payment-details-masked-demo.webp",
            "purpose": "Payment information example",
            "title": "Payment information screen",
            "width": 1000,
            "height": 1500,
            "caption": "Payment-information reference with masked numbers and demonstration amounts.",
            "look_for": [
                "Stepper at the top: 1 Details (done) and 2 Payment highlighted green as the current step.",
                "Two phone fields: \"Seller's M-Pesa Number\" and \"Your M-Pesa Number\", both showing the "
                "masked placeholder 07XX XXX XXX.",
                "\"Price Seller Will Receive\" showing Ksh 2,500 (highlighted border) and \"Price You'll Pay "
                "(No M-Pesa Fees)\" showing Ksh 2,681.",
                "The \"Review & Pay\" button and the \"← Back\" button underneath it.",
            ],
            "next_action": (
                "On the provider's site, Back returns to step 1 (Details) to edit details, while Review & Pay "
                "would take you toward reviewing and paying on Kenya Escrow. In Zeno's chat nothing is paid "
                "or submitted when you tap buttons - always verify the provider's displayed payment "
                "instructions and recipient before approving any M-Pesa prompt."
            ),
            "warnings": [W_DEMO_AMOUNTS, W_MASKED_NUMBERS],
            "screen_facts": (
                "Stepper at top: '1 Details' and '2 Payment' both green circles, with 2 Payment the active "
                "step. Label \"Seller's M-Pesa Number\" above dark field showing '07XX XXX XXX'. Label \"Your "
                "M-Pesa Number\" above dark field showing '07XX XXX XXX'. Label 'Price Seller Will Receive' "
                "above a green-outlined field with prefix 'Ksh' and value '2,500'. Label \"Price You'll Pay\" "
                "followed by grey note '(No M-Pesa Fees)' above a darker green-tinted readout-style box with "
                "'Ksh' and green value '2,681'. Large gradient button: 'Review & Pay'. Below it a dark button: "
                "'← Back'. There is NO payment success banner, receipt, M-Pesa confirmation code or release "
                "message anywhere on this screen."
            ),
            "fallback_explanation": (
                "This is step 2, Payment information. The fields are:\n"
                "1. Seller's M-Pesa Number (07XX XXX XXX): the seller's payout number field - the value here "
                "is masked, never a number to copy.\n"
                "2. Your M-Pesa Number (07XX XXX XXX): the buyer's own M-Pesa number field, also masked here.\n"
                "3. Price Seller Will Receive: Ksh 2,500 in this demo - what the seller is expected to get.\n"
                "4. Price You'll Pay: Ksh 2,681, labelled \"(No M-Pesa Fees)\" - what the buyer's total payment "
                "is shown as. The arithmetic difference is KSh 181 (2,681 minus 2,500), but this screenshot "
                "alone does not show what makes up that difference and does not establish a verified fee "
                "structure or charge. Check Kenya Escrow's current pricing page and your own screen for "
                "confirmed charges before paying.\n"
                "5. Review & Pay: the button to proceed to review/payment on the provider's site - this image "
                "does NOT show a completed payment, a receipt or released funds.\n"
                "6. Back: returns to the Details step.\n\n"
                + W_DEMO_AMOUNTS + "\n\n" + W_MASKED_NUMBERS
            ),
        },
    ],
    # Screens and procedures the four references do NOT cover. Named explicitly
    # so Zeno answers from an information gap instead of inventing a flow.
    "unsupported_stages": {
        "payment_confirmation": "What Kenya Escrow's payment-confirmation or success screen looks like, or whether/how payment is confirmed",
        "seller_notification": "How or when the seller is notified by Kenya Escrow",
        "transaction_tracking": "Any transaction-tracking dashboard or status screen on Kenya Escrow",
        "delivery_confirmation": "Kenya Escrow's exact delivery-confirmation procedure after Review & Pay",
        "refunds_disputes": "Kenya Escrow's refund or dispute-resolution procedure and timelines",
        "funds_release": "Kenya Escrow's exact funds-release procedure, release button, or what happens automatically when the deadline expires",
        "deadline_expiry": "What Kenya Escrow does when a transaction deadline expires (automatic release, refund, extension or grace period)",
        "after_review_and_pay": "What Kenya Escrow does after Review & Pay is pressed (confirmation screens, receipts, notifications and next steps)",
    },
    "provider_warnings": [
        W_PROVIDER_CLAIMS,
        "Broka does not hold customer funds for Kenya Escrow transactions, does not process the payment and "
        "cannot confirm that a payment or release happened. Only Kenya Escrow's own site/account can show that.",
        "Homepage claims such as \"no hidden fees\" or \"no M-Pesa transaction fees\" come from the provider, "
        "while its payment screen still shows a difference between Price Seller Will Receive and Price You'll "
        "Pay. Treat provider promises and screen figures as things to verify on the provider's own pricing "
        "page and checkout before paying, not as facts Broka has certified.",
        "Never share your M-Pesa PIN, an OTP or a password with Zeno, Broka or anyone claiming to be support. "
        "Do not pay into a personal number sent in a chat.",
    ],
}
