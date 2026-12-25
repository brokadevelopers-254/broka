# Stage 2 visual guide — API, proxy and R2 evidence

## Provenance and honest limits

- **Local FastAPI over real HTTP**: the real FastAPI app (`main:app`) was served with `uvicorn` on `127.0.0.1` (guest public route `POST /zeno/escrow-guide/turn` on ports 8765/8790; authenticated `POST /zeno/assistant/turn` on ports 8766/8790) using a temporary SQLite database seeded via `init_db()` and a real `User` row with a real JWT from `create_access_token` (`Authorization` redacted below as `Bearer <redacted-jwt>`).
- **Model offline on the authenticated route**: for deterministic verification without spending on external AI calls, `AIBrokerService._call_ai` was patched to raise so `/zeno/assistant/turn` exercises its deterministic manifest fallback (`"source": "rules"`). The public guest route `/zeno/escrow-guide/turn` is model-free by design (`model_service=None`) and runs the visual manifest engine directly.
- **Visual engine unchanged**: the Stage 2 backend visual engine and R2 media objects were **not modified**. The integration only passes validated `guide_context` through the public route into the existing `escrow_guide_turn` / `visual_guides` path.
- **Web chain over real HTTP in a real browser**: Playwright Chromium loaded a page rendering the real `<EscrowBox>` and clicked the real buttons. Requests went browser → Next.js route handlers (`/api/stores/zeno/escrow` for guest, `/api/stores/zeno/assistant` with httpOnly `broka_at` session cookie for signed-in) → local FastAPI → back to React, which rendered `ZenoVisualCard` and fetched images directly from the live `https://media.broka.co.ke` R2 URLs. In Chromium every rendered card image reported `complete=true, naturalWidth=1000, naturalHeight=1500` and R2 returned HTTP 200 with `content-type: image/webp`.
- **Live Railway production (`https://api.production.broka.co.ke`)**: probed read-only (no credentials, no writes). `/health` is 200 (`server: railway-hikari`, `x-railway-edge: sin1`), unauthenticated `/zeno/assistant/turn` returns HTTP 401 `{"detail":"Not authenticated"}`, and the currently deployed public `/zeno/escrow-guide/turn` still returns text-only `Step 1 of 7 · Buying with Kenya Escrow` with `visual_guide` absent — expected because this branch has **not** been merged or deployed. Live authenticated `/zeno/assistant/turn` requires a real user account token, so its request/response pair is verified against this branch's code over local HTTP and through the real Next.js proxy + browser.

## Listed providers returned by the API

| Directory `id` | Name | Has backend visual manifest? | Behaviour after activation |
|---|---|---|---|
| `kenyaescrow` | Kenya Escrow | Yes (`kenya_escrow`) | Visual guide (homepage + product/service illustrations + follow-up state) |
| `kelele` | Kelele | No | Own fixed walkthrough; no `visual_guide` cards, no visual guide_context sent |
| `aminitrust` | AminiTrust | No | Own fixed walkthrough; no `visual_guide` cards, no visual guide_context sent |
| `tumalock` | TumaLock | No | Own fixed walkthrough; no `visual_guide` cards, no visual guide_context sent |

## Verification summary

| Check | Observed result |
|---|---|
| Guest intro (public route) | HTTP 200, `visual_guide` present, stage `provider_intro`, asset `ke_homepage` |
| Guest product ("I'm buying an Airtel router") | `transaction_type` = `product`, asset `ke_product_details` |
| Guest service ("I'm paying someone to design a logo") | `transaction_type` = `service`, asset `ke_service_details` |
| Guest follow-up after image | `visual_guide` present, `asset` = `null` (not repeated unnecessarily), stage/type preserved |
| Guest another provider (Kelele) | has `visual_guide` = **False**, fixed walkthrough reply |
| Authenticated intro | `provider_intro` / `ke_homepage` |
| Authenticated product | `transaction_type` = `product`, asset `ke_product_details` |
| Authenticated follow-up after product image | `asset` = `null`, stage `transaction_details` and `transaction_type` `product` preserved |
| Authenticated service switch | `transaction_details` / `service` / `ke_service_details` |
| Authenticated Kelele | has `visual_guide` = **False**, reply first line: `Step 1 of 7 · Buying with Kelele` |
| Unauthenticated `POST /zeno/assistant/turn` | HTTP **401** (`{"detail":"Not authenticated"}`) |
| Browser → Next `/api/stores/zeno/escrow` (guest KE opener & product) | HTTP 200, camelCase `visualGuide` present with `ke_homepage` / `ke_product_details` |
| Browser → Next `/api/stores/zeno/escrow` (guest Kelele) | HTTP 200, `visualGuide` absent |
| Browser → Next `/api/stores/zeno/assistant` (signed-in KE opener, product, service switch) | HTTP 200 each, `visualGuide` = `ke_homepage` → `ke_product_details` → `ke_service_details` |

## R2 image verification (live `media.broka.co.ke`, objects untouched)

| URL | HTTP | Header `content-type` | Bytes | Decoded pixels |
|---|---|---|---|---|
| `https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp` | 200 | `image/webp` | 220,645 | 1000×1500 (PNG-encoded payload served with `image/webp` header) |
| `https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp` | 200 | `image/webp` | 163,744 | 1000×1500 (PNG-encoded payload served with `image/webp` header) |
| `https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp` | 200 | `image/webp` | 127,744 | 1000×1500 (PNG-encoded payload served with `image/webp` header) |
| `https://media.broka.co.ke/img/escrow_guides/04-payment-details-masked-demo.webp` | 200 | `image/webp` | 135,647 | 1000×1500 (PNG-encoded payload served with `image/webp` header) |

> Note: the existing R2 objects have `image/webp` metadata while their byte payloads are PNG-encoded 1000×1500 images. Per scope rules we did **not** replace or re-upload R2 objects. Both Chromium and Flutter's `Image.network` decode them cleanly at full resolution.

## Selected real HTTP exchanges (redacted)

### Guest opener on public route → homepage illustration

- Label: `Guest: Kenya Escrow opener (public route)`
- `POST http://127.0.0.1:8765/zeno/escrow-guide/turn` → HTTP **200** (259 ms)

Request body:

```json
{
  "message": "Guide me through Kenya Escrow",
  "history": [],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "shown_asset_ids": [],
    "deal": {
      "item_description": "Airtel router",
      "agreed_amount": 4800,
      "currency": "KES",
      "role": "buyer"
    }
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back.",
  "action": null,
  "source": "rules",
  "suggestions": [
    "What exactly is Kenya Escrow?",
    "How does escrow protect a buyer?"
  ],
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "provider_intro",
    "stage_index": 0,
    "stage_count": 3,
    "stage_label": "Introduction",
    "transaction_type": "product",
    "controls": [
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_homepage",
      "url": "https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp",
      "title": "Kenya Escrow homepage",
      "caption": "Reference screenshot of Kenya Escrow's public homepage.",
      "purpose": "Homepage introduction",
      "stage": "provider_intro",
      "transaction_type": "all",
      "width": 1000,
      "height": 1500,
      "look_for": [
        "The Kenya Escrow name and shield logo, and the pill badge reading \"Kenya's #1 Escrow Service\".",
        "The headline \"Kenya Escrow \u2014 Secure Escrow Services in Kenya.\" and the paragraph explaining that they hold the buyer's M-Pesa payment until agreed conditions are met, then release to the seller.",
        "The three statistic cards: 12,500+ Happy Users, Ksh 73M+ Secured and 4.9 star Avg. Rating.",
        "The three green-tick lines: \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\" - plus the green menu button in the top corner."
      ],
      "next_action": "This is only the provider's introduction page - showing it does not create a transaction. When you choose to start on the provider's own site, the next supported stage is their Details form (1 Details -> 2 Payment at the top).",
      "warnings": [
        "Everything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back."
      ]
    },
    "deal_context_summary": {
      "has_item": true,
      "has_amount": true,
      "role": "buyer",
      "counterparty_name": null
    }
  }
}
```

### Guest product message → product illustration

- Label: `Guest: product transaction`
- `POST http://127.0.0.1:8765/zeno/escrow-guide/turn` → HTTP **200** (36 ms)

Request body:

```json
{
  "message": "I'm buying an Airtel router",
  "history": [
    {
      "role": "user",
      "content": "Guide me through Kenya Escrow"
    }
  ],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "provider_intro",
    "shown_asset_ids": [
      "ke_homepage"
    ],
    "deal": {
      "item_description": "Airtel router",
      "agreed_amount": 4800,
      "currency": "KES",
      "role": "buyer"
    }
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (product)\n\nFor your product - \"Airtel router\" - adapt the fields below to what you and your counterparty actually agreed, rather than copying the example's wording word for word.\n\nThis is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is \"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its accessories so what the seller must supply is unambiguous.\n\nEscrow Duration offers 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days chips plus a custom days box. Here 7 days is chosen and the page calculates \"Deadline will be 31/12/2026, 22:07 (7 days from now)\". That is only the example's choice: choose a period that fits your agreed delivery and inspection time, not automatically 7 days. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue moves you to step 2, Payment, on the provider's website.",
  "action": null,
  "source": "rules",
  "suggestions": [
    "Why does the example use seven days?",
    "What is the difference between a product and a service?"
  ],
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stage_index": 1,
    "stage_count": 3,
    "stage_label": "Transaction details",
    "transaction_type": "product",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_product_details",
      "url": "https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp",
      "title": "Transaction details \u2014 product example",
      "caption": "Product illustration of the Details stage (Airtel 4G router example).",
      "purpose": "Product transaction example",
      "stage": "transaction_details",
      "transaction_type": "product",
      "width": 1000,
      "height": 1500,
      "look_for": [
        "The stepper at the top: step 1 \"Details\" is active and step 2 is \"Payment\".",
        "The \"I'm buying a...\" dropdown set to \"Product (Phones, Electronics...)\": it is the Product option because this example buys a physical item.",
        "Item / Service Name filled as \"Airtel 4G router\" and Description filled as \"Airtel 4G router with Wi-Fi, including the power adapter.\" (Description is marked optional on screen, but it is what records exactly what the seller agreed to supply).",
        "Escrow Duration chips: 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days, with \"7 days\" selected here and 7 also entered in the custom days box.",
        "The yellow deadline line \"Deadline will be 31/12/2026, 22:07 (7 days from now)\" and the green-yellow \"Continue\" button at the bottom."
      ],
      "next_action": "Continue moves from step 1 (Details) to step 2 (Payment) on the provider's site. Tapping Continue in this chat with Zeno instead shows you the payment-information reference - it does not press anything on Kenya Escrow or create a transaction.",
      "warnings": [
        "Seven days is only what this example selected, not a fixed rule and not a recommendation for every product. Pick a duration that covers delivery plus enough time to inspect the item properly, and that matches what you and the seller agreed.",
        "The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in."
      ]
    },
    "deal_context_summary": {
      "has_item": true,
      "has_amount": true,
      "role": "buyer",
      "counterparty_name": null
    }
  }
}
```

### Guest follow-up after product image → state preserved, image not repeated

- Label: `Guest: follow-up after image (dedup state kept)`
- `POST http://127.0.0.1:8765/zeno/escrow-guide/turn` → HTTP **200** (17 ms)

Request body:

```json
{
  "message": "What happens if the seller refuses to deliver?",
  "history": [
    {
      "role": "assistant",
      "content": "Kenya Escrow guide \u00b7 Transaction details (product)\n\nFor your product - \"Airtel router\" - adapt the fields below to what you and your counterparty actually agreed, rather than copying the example's wording word for word.\n\nThis is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is \"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its accessories so what the seller must supply is unambiguous.\n\nEscrow Duration offers 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days chips plus a custom days box. Here 7 days is chosen and the page calculates \"Deadline will be 31/12/2026, 22:07 (7 days from now)\". That is only the example's choice: choose a period that fits your agreed delivery and inspection time, not automatically 7 days. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue moves you to step 2, Payment, on the provider's website."
    }
  ],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "transaction_details",
    "transaction_type": "product",
    "shown_asset_ids": [
      "ke_homepage",
      "ke_product_details"
    ]
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (product)\n\n",
  "action": null,
  "source": "rules",
  "suggestions": [
    "Why does the example use seven days?",
    "What is the difference between a product and a service?"
  ],
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stage_index": 1,
    "stage_count": 3,
    "stage_label": "Transaction details",
    "transaction_type": "product",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": null,
    "deal_context_summary": {
      "has_item": false,
      "has_amount": false,
      "role": null,
      "counterparty_name": null
    }
  }
}
```

### Guest Kelele turn → no visual card

- Label: `Guest: another provider (Kelele)`
- `POST http://127.0.0.1:8765/zeno/escrow-guide/turn` → HTTP **200** (14 ms)

Request body:

```json
{
  "message": "Walk me through paying with Kelele",
  "history": [],
  "guide_context": {
    "provider_id": "kelele",
    "visual_guide": false,
    "active": false
  }
}
```

Response body:

```json
{
  "reply": "Step 1 of 7 \u00b7 Buying with Kelele\n\nAgree the deal first: Before any money moves, agree with the seller in the BROKA chat: the price, exactly what's included, how it gets to you, and that you'll use Kelele. Agree who pays its fee too. Its fee: pricing under review \u2013 confirm before paying\n\nTell me when that's done, or ask me anything about it.",
  "action": null,
  "source": "rules",
  "suggestions": [
    "Done - what's next?",
    "Repeat this step"
  ]
}
```

### Authenticated opener with deal context → homepage illustration

- Label: `Auth: Kenya Escrow opener with deal context`
- `POST http://127.0.0.1:8766/zeno/assistant/turn` → HTTP **200**

Request body:

```json
{
  "message": "Guide me through Kenya Escrow",
  "history": [],
  "language": "english",
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "shown_asset_ids": [],
    "deal": {
      "item_description": "Airtel 4G router",
      "agreed_amount": 4800,
      "currency": "KES",
      "role": "buyer"
    }
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back.",
  "action": null,
  "suggestions": [
    "What exactly is Kenya Escrow?",
    "How does escrow protect a buyer?"
  ],
  "source": "rules",
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "provider_intro",
    "stage_index": 0,
    "stage_count": 3,
    "stage_label": "Introduction",
    "transaction_type": "product",
    "controls": [
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_homepage",
      "url": "https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp",
      "title": "Kenya Escrow homepage",
      "caption": "Reference screenshot of Kenya Escrow's public homepage.",
      "purpose": "Homepage introduction",
      "stage": "provider_intro",
      "transaction_type": "all",
      "width": 1000,
      "height": 1500,
      "look_for": [
        "The Kenya Escrow name and shield logo, and the pill badge reading \"Kenya's #1 Escrow Service\".",
        "The headline \"Kenya Escrow \u2014 Secure Escrow Services in Kenya.\" and the paragraph explaining that they hold the buyer's M-Pesa payment until agreed conditions are met, then release to the seller.",
        "The three statistic cards: 12,500+ Happy Users, Ksh 73M+ Secured and 4.9 star Avg. Rating.",
        "The three green-tick lines: \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\" - plus the green menu button in the top corner."
      ],
      "next_action": "This is only the provider's introduction page - showing it does not create a transaction. When you choose to start on the provider's own site, the next supported stage is their Details form (1 Details -> 2 Payment at the top).",
      "warnings": [
        "Everything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back."
      ]
    },
    "deal_context_summary": {
      "has_item": true,
      "has_amount": true,
      "role": "buyer",
      "counterparty_name": null
    }
  }
}
```

### Authenticated product message → product illustration

- Label: `Auth: product transaction`
- `POST http://127.0.0.1:8766/zeno/assistant/turn` → HTTP **200**

Request body:

```json
{
  "message": "I'm buying an Airtel router",
  "history": [
    {
      "role": "assistant",
      "content": "homepage"
    }
  ],
  "language": "english",
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "provider_intro",
    "transaction_type": "product",
    "shown_asset_ids": [
      "ke_homepage"
    ],
    "deal": {
      "item_description": "Airtel 4G router",
      "agreed_amount": 4800,
      "currency": "KES",
      "role": "buyer"
    }
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (product)\n\nFor your product - \"Airtel 4G router\" - adapt the fields below to what you and your counterparty actually agreed, rather than copying the example's wording word for word.\n\nThis is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is \"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its accessories so what the seller must supply is unambiguous.\n\nEscrow Duration offers 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days chips plus a custom days box. Here 7 days is chosen and the page calculates \"Deadline will be 31/12/2026, 22:07 (7 days from now)\". That is only the example's choice: choose a period that fits your agreed delivery and inspection time, not automatically 7 days. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue moves you to step 2, Payment, on the provider's website.",
  "action": null,
  "suggestions": [
    "Why does the example use seven days?",
    "What is the difference between a product and a service?"
  ],
  "source": "rules",
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stage_index": 1,
    "stage_count": 3,
    "stage_label": "Transaction details",
    "transaction_type": "product",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_product_details",
      "url": "https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp",
      "title": "Transaction details \u2014 product example",
      "caption": "Product illustration of the Details stage (Airtel 4G router example).",
      "purpose": "Product transaction example",
      "stage": "transaction_details",
      "transaction_type": "product",
      "width": 1000,
      "height": 1500,
      "look_for": [
        "The stepper at the top: step 1 \"Details\" is active and step 2 is \"Payment\".",
        "The \"I'm buying a...\" dropdown set to \"Product (Phones, Electronics...)\": it is the Product option because this example buys a physical item.",
        "Item / Service Name filled as \"Airtel 4G router\" and Description filled as \"Airtel 4G router with Wi-Fi, including the power adapter.\" (Description is marked optional on screen, but it is what records exactly what the seller agreed to supply).",
        "Escrow Duration chips: 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days, with \"7 days\" selected here and 7 also entered in the custom days box.",
        "The yellow deadline line \"Deadline will be 31/12/2026, 22:07 (7 days from now)\" and the green-yellow \"Continue\" button at the bottom."
      ],
      "next_action": "Continue moves from step 1 (Details) to step 2 (Payment) on the provider's site. Tapping Continue in this chat with Zeno instead shows you the payment-information reference - it does not press anything on Kenya Escrow or create a transaction.",
      "warnings": [
        "Seven days is only what this example selected, not a fixed rule and not a recommendation for every product. Pick a duration that covers delivery plus enough time to inspect the item properly, and that matches what you and the seller agreed.",
        "The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in."
      ]
    },
    "deal_context_summary": {
      "has_item": true,
      "has_amount": true,
      "role": "buyer",
      "counterparty_name": null
    }
  }
}
```

### Authenticated follow-up after product image → state preserved

- Label: `Auth: follow-up question after product image (state preserved, no repeat)`
- `POST http://127.0.0.1:8766/zeno/assistant/turn` → HTTP **200**

Request body:

```json
{
  "message": "What should I write in the description?",
  "history": [
    {
      "role": "assistant",
      "content": "product details"
    }
  ],
  "language": "english",
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "transaction_details",
    "transaction_type": "product",
    "shown_asset_ids": [
      "ke_homepage",
      "ke_product_details"
    ],
    "deal": {
      "item_description": "Airtel 4G router",
      "agreed_amount": 4800,
      "currency": "KES",
      "role": "buyer"
    }
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (product)\n\n",
  "action": null,
  "suggestions": [
    "Why does the example use seven days?",
    "What is the difference between a product and a service?"
  ],
  "source": "rules",
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stage_index": 1,
    "stage_count": 3,
    "stage_label": "Transaction details",
    "transaction_type": "product",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": null,
    "deal_context_summary": {
      "has_item": true,
      "has_amount": true,
      "role": "buyer",
      "counterparty_name": null
    }
  }
}
```

### Authenticated switch to service → service illustration

- Label: `Auth: service transaction switches illustration cleanly`
- `POST http://127.0.0.1:8766/zeno/assistant/turn` → HTTP **200**

Request body:

```json
{
  "message": "I'm paying someone to design a logo",
  "history": [
    {
      "role": "assistant",
      "content": "product details"
    }
  ],
  "language": "english",
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "transaction_details",
    "transaction_type": "product",
    "shown_asset_ids": [
      "ke_homepage",
      "ke_product_details"
    ],
    "deal": {
      "item_description": "Logo design",
      "agreed_amount": 3000,
      "currency": "KES",
      "role": "buyer"
    }
  }
}
```

Response body:

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (service)\n\nFor your service - \"Logo design\" - adapt the fields below to what you and your counterparty actually agreed, rather than copying the example's wording word for word.\n\nThis is the Details step (step 1 of 2) for a service, using a logo design as the example. \"I'm buying a...\" is \"Service (Freelancing, ebooks...)\", Item / Service Name is \"Logo design\", and Description reads \"One custom logo supplied in PNG and SVG formats, with two revisions.\" For a service there is no parcel to open, so the description is what pins down the deliverable (one logo), the formats (PNG and SVG) and how many revisions are included (two) - plus deadlines or other terms you agreed. Write those terms you agreed with the provider of the service, not product shipping details.\n\nHere Escrow Duration is set to 3 days (chips run from 1 hr to 7 days, plus a custom days box) and the page computes \"Deadline will be 27/12/2026 (3 days from now)\". Three days is only an example. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue goes to step 2, Payment, on the provider's site.",
  "action": null,
  "suggestions": [
    "What should I write in the description?",
    "Can I change the duration?"
  ],
  "source": "rules",
  "visual_guide": {
    "provider_id": "kenya_escrow",
    "provider_name": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stage_index": 1,
    "stage_count": 3,
    "stage_label": "Transaction details",
    "transaction_type": "service",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_service_details",
      "url": "https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp",
      "title": "Transaction details \u2014 service example",
      "caption": "Service illustration of the Details stage (logo design example).",
      "purpose": "Service transaction example",
      "stage": "transaction_details",
      "transaction_type": "service",
      "width": 1000,
      "height": 1500,
      "look_for": [
        "Under \"Start a Secure Transaction\" is the same stepper: step 1 \"Details\" active, step 2 \"Payment\" next - this is the SAME Details stage as the product example, not an extra step.",
        "The \"I'm buying a...\" dropdown set to \"Service (Freelancing, ebooks...)\": chosen for services rather than physical goods.",
        "Item / Service Name is \"Logo design\" and Description is \"One custom logo supplied in PNG and SVG formats, with two revisions.\" - deliverable, file formats and revision count in one sentence.",
        "Escrow Duration chips (1 hr, 3 hrs, 24 hrs, 2 days, 3 days, 7 days) with \"3 days\" selected here and 3 in the custom days box.",
        "The yellow deadline line \"Deadline will be 27/12/2026 (3 days from now)\" and the \"Continue\" button."
      ],
      "next_action": "Continue moves from Details to step 2 (Payment) on the provider's site. In this chat, Continue shows Zeno's payment-information reference next - it never submits your description or creates a deal.",
      "warnings": [
        "Three days is just this service example's selection. Choose the duration around the agreed delivery and review window for the work - not automatically 3 days or 7 days.",
        "The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in."
      ]
    },
    "deal_context_summary": {
      "has_item": true,
      "has_amount": true,
      "role": "buyer",
      "counterparty_name": null
    }
  }
}
```

### Unauthenticated assistant call → 401

- Label: `Unauthenticated assistant call`
- `POST http://127.0.0.1:8765/zeno/assistant/turn` → HTTP **401** (12 ms)

Request body:

```json
{
  "message": "Guide me through Kenya Escrow",
  "history": []
}
```

Response body:

```json
{
  "detail": "Not authenticated"
}
```

## Live Railway read-only probe (before deployment of this branch)

Guest opener with `guide_context` on live Railway today:

```json
{
  "reply": "Step 1 of 7 \u00b7 Buying with Kenya Escrow\n\nAgree the deal first: Before any money moves, agree with the seller in the BROKA chat: the price, exactly what's included, how it gets to you, and that you'll use Kenya Escrow. Agree who pays its fee too. Its fee: fee depends on the amount: a percentage plus a fixed charge, in 11 published bands. Use the calculator for your amount.\n\nTell me when that's done, or ask me anything about it.",
  "action": null,
  "source": "rules",
  "suggestions": [
    "Done - what's next?",
    "Repeat this step"
  ]
}
```

Unauthenticated assistant turn on live Railway:

```json
{
  "status": 401,
  "response": "{\"detail\":\"Not authenticated\"}"
}
```

## Web browser proxy exchanges (Next.js route handlers, real Chromium)

### `POST /api/stores/zeno/escrow` → HTTP 200

Summary: `{"has_visualGuide": true, "vg_provider": "kenya_escrow", "vg_stage": "provider_intro", "asset_id": "ke_homepage"}`

Request body:

```json
{
  "message": "Guide me through Kenya Escrow",
  "history": [],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "shown_asset_ids": []
  }
}
```

Response JSON (full body in `api-evidence.json`):

```json
{
  "reply": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back.",
  "suggestions": [
    "What exactly is Kenya Escrow?",
    "How does escrow protect a buyer?"
  ],
  "link": null,
  "visualGuide": {
    "providerId": "kenya_escrow",
    "providerName": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "provider_intro",
    "stageIndex": 0,
    "stageCount": 3,
    "stageLabel": "Introduction",
    "transactionType": null,
    "controls": [
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_homepage",
      "url": "https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp",
      "title": "Kenya Escrow homepage",
      "caption": "Reference screenshot of Kenya Escrow's public homepage.",
      "purpose": "Homepage introduction",
      "stage": "provider_intro",
      "transactionType": "all",
      "width": 1000,
      "height": 1500,
      "lookFor": [
        "The Kenya Escrow name and shield logo, and the pill badge reading \"Kenya's #1 Escrow Service\".",
        "The headline \"Kenya Escrow \u2014 Secure Escrow Services in Kenya.\" and the paragraph explaining that they hold the buyer's M-Pesa payment until agreed conditions are met, then release to the seller.",
        "The three statistic cards: 12,500+ Happy Users, Ksh 73M+ Secured and 4.9 star Avg. Rating.",
        "The three green-tick lines: \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\" - plus the green menu button in the top corner."
      ],
      "nextAction": "This is only the provider's introduction page - showing it does not create a transaction. When you choose to start on the provider's own site, the next supported stage is their Details for
  ... (truncated in Markdown; full value in api-evidence.json)
```

### `POST /api/stores/zeno/escrow` → HTTP 200

Summary: `{"has_visualGuide": true, "vg_provider": "kenya_escrow", "vg_stage": "transaction_details", "asset_id": "ke_product_details"}`

Request body:

```json
{
  "message": "I'm buying an Airtel router",
  "history": [
    {
      "role": "user",
      "content": "Guide me through Kenya Escrow"
    },
    {
      "role": "assistant",
      "content": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back."
    }
  ],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "provider_intro",
    "shown_asset_ids": [
      "ke_homepage"
    ]
  }
}
```

Response JSON (full body in `api-evidence.json`):

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (product)\n\nThis is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is \"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its accessories so what the seller must supply is unambiguous.\n\nEscrow Duration offers 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days chips plus a custom days box. Here 7 days is chosen and the page calculates \"Deadline will be 31/12/2026, 22:07 (7 days from now)\". That is only the example's choice: choose a period that fits your agreed delivery and inspection time, not automatically 7 days. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue moves you to step 2, Payment, on the provider's website.",
  "suggestions": [
    "Why does the example use seven days?",
    "What is the difference between a product and a service?"
  ],
  "link": null,
  "visualGuide": {
    "providerId": "kenya_escrow",
    "providerName": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stageIndex": 1,
    "stageCount": 3,
    "stageLabel": "Transaction details",
    "transactionType": "product",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_product_details",
      "url": "https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp",
      "title": "Transaction details \u2014 product example",
      "caption": "Product illustration of the Details stage (Airtel 4G router example).",
      "purpose": "Product transaction example",
      "stage": "transaction_details",
      "transactionType": "product",
      "width": 1000,
      "height": 1500,
      "lookFor": [
        "The stepper at the top: step 1 \"Details\" is active and step 2 is \"Payment\".",
        "The \"I'm buying a...\" dropdown set to \"Product (Phones, Electronics...)\": it is the Product option because this example buys a physical item.",
        "Item / Service Name filled as \"Airtel 4G router\" and Description filled as \"Airtel 4G router with Wi-Fi, including the power adapter.\" (Description is marked optional on screen, but it is what records exactly what the seller agreed to supply).",
        "Escrow Duration chips: 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days, with \"7 days\" selected here and 7 also entered in the custom days box.",
        "The yellow deadline
  ... (truncated in Markdown; full value in api-evidence.json)
```

### `POST /api/stores/zeno/escrow` → HTTP 200

Summary: `{"has_visualGuide": false, "vg_provider": null, "vg_stage": null, "asset_id": null}`

Request body:

```json
{
  "message": "Walk me through paying with Kelele",
  "history": []
}
```

Response JSON (full body in `api-evidence.json`):

```json
{
  "reply": "Step 1 of 7 \u00b7 Buying with Kelele\n\nAgree the deal first: Before any money moves, agree with the seller in the BROKA chat: the price, exactly what's included, how it gets to you, and that you'll use Kelele. Agree who pays its fee too. Its fee: pricing under review \u2013 confirm before paying\n\nTell me when that's done, or ask me anything about it.",
  "suggestions": [
    "Done - what's next?",
    "Repeat this step"
  ],
  "link": null
}
```

### `POST /api/stores/zeno/assistant` → HTTP 200

Summary: `{"has_visualGuide": true, "vg_provider": "kenya_escrow", "vg_stage": "provider_intro", "asset_id": "ke_homepage"}`

Request body:

```json
{
  "message": "Guide me through Kenya Escrow",
  "history": [],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "shown_asset_ids": []
  }
}
```

Response JSON (full body in `api-evidence.json`):

```json
{
  "reply": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back.",
  "suggestions": [
    "What exactly is Kenya Escrow?",
    "How does escrow protect a buyer?"
  ],
  "link": null,
  "visualGuide": {
    "providerId": "kenya_escrow",
    "providerName": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "provider_intro",
    "stageIndex": 0,
    "stageCount": 3,
    "stageLabel": "Introduction",
    "transactionType": null,
    "controls": [
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_homepage",
      "url": "https://media.broka.co.ke/img/escrow_guides/01-homepage-example.webp",
      "title": "Kenya Escrow homepage",
      "caption": "Reference screenshot of Kenya Escrow's public homepage.",
      "purpose": "Homepage introduction",
      "stage": "provider_intro",
      "transactionType": "all",
      "width": 1000,
      "height": 1500,
      "lookFor": [
        "The Kenya Escrow name and shield logo, and the pill badge reading \"Kenya's #1 Escrow Service\".",
        "The headline \"Kenya Escrow \u2014 Secure Escrow Services in Kenya.\" and the paragraph explaining that they hold the buyer's M-Pesa payment until agreed conditions are met, then release to the seller.",
        "The three statistic cards: 12,500+ Happy Users, Ksh 73M+ Secured and 4.9 star Avg. Rating.",
        "The three green-tick lines: \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\" - plus the green menu button in the top corner."
      ],
      "nextAction": "This is only the provider's introduction page - showing it does not create a transaction. When you choose to start on the provider's own site, the next supported stage is their Details for
  ... (truncated in Markdown; full value in api-evidence.json)
```

### `POST /api/stores/zeno/assistant` → HTTP 200

Summary: `{"has_visualGuide": true, "vg_provider": "kenya_escrow", "vg_stage": "transaction_details", "asset_id": "ke_product_details"}`

Request body:

```json
{
  "message": "I'm buying an Airtel router",
  "history": [
    {
      "role": "user",
      "content": "Guide me through Kenya Escrow"
    },
    {
      "role": "assistant",
      "content": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back."
    }
  ],
  "guide_context": {
    "provider_id": "kenya_escrow",
    "visual_guide": true,
    "active": true,
    "stage": "provider_intro",
    "shown_asset_ids": [
      "ke_homepage"
    ]
  }
}
```

Response JSON (full body in `api-evidence.json`):

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (product)\n\nThis is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is \"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its accessories so what the seller must supply is unambiguous.\n\nEscrow Duration offers 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days chips plus a custom days box. Here 7 days is chosen and the page calculates \"Deadline will be 31/12/2026, 22:07 (7 days from now)\". That is only the example's choice: choose a period that fits your agreed delivery and inspection time, not automatically 7 days. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue moves you to step 2, Payment, on the provider's website.",
  "suggestions": [
    "Why does the example use seven days?",
    "What is the difference between a product and a service?"
  ],
  "link": null,
  "visualGuide": {
    "providerId": "kenya_escrow",
    "providerName": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stageIndex": 1,
    "stageCount": 3,
    "stageLabel": "Transaction details",
    "transactionType": "product",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_product_details",
      "url": "https://media.broka.co.ke/img/escrow_guides/02-product-details-airtel-router.webp",
      "title": "Transaction details \u2014 product example",
      "caption": "Product illustration of the Details stage (Airtel 4G router example).",
      "purpose": "Product transaction example",
      "stage": "transaction_details",
      "transactionType": "product",
      "width": 1000,
      "height": 1500,
      "lookFor": [
        "The stepper at the top: step 1 \"Details\" is active and step 2 is \"Payment\".",
        "The \"I'm buying a...\" dropdown set to \"Product (Phones, Electronics...)\": it is the Product option because this example buys a physical item.",
        "Item / Service Name filled as \"Airtel 4G router\" and Description filled as \"Airtel 4G router with Wi-Fi, including the power adapter.\" (Description is marked optional on screen, but it is what records exactly what the seller agreed to supply).",
        "Escrow Duration chips: 1 hr, 3 hrs, 24 hrs, 2 days, 3 days and 7 days, with \"7 days\" selected here and 7 also entered in the custom days box.",
        "The yellow deadline
  ... (truncated in Markdown; full value in api-evidence.json)
```

### `POST /api/stores/zeno/assistant` → HTTP 200

Summary: `{"has_visualGuide": true, "vg_provider": "kenya_escrow", "vg_stage": "transaction_details", "asset_id": "ke_service_details"}`

Request body:

```json
{
  "message": "I'm paying someone to design a logo",
  "history": [
    {
      "role": "user",
      "content": "Guide me through Kenya Escrow"
    },
    {
      "role": "assistant",
      "content": "Kenya Escrow guide \u00b7 Introduction\n\nKenya Escrow (kenyaescrow.com) is an independent external escrow service, not part of Broka. On this homepage it advertises itself under the badge \"Kenya's #1 Escrow Service\" and the headline \"Secure Escrow Services in Kenya\". It describes escrow-based buying and selling as: it holds the buyer's M-Pesa payment until the agreed conditions are met, then releases it to the seller - claiming \"No accounts. No hidden fees. Instant release.\" It also displays 12,500+ happy users, Ksh 73M+ secured, a 4.9 star average rating, and promises \"No signup required\", \"No M-Pesa transaction fees\" and \"Instant M-Pesa release\".\n\nEverything on this homepage - the \"Kenya's #1 Escrow Service\" badge, the 12,500+ happy users, Ksh 73M+ secured and 4.9 star figures, and the \"no hidden fees\" / \"no M-Pesa transaction fees\" promises - comes from Kenya Escrow itself. Broka has not independently verified those claims just by showing you the page, and Kenya Escrow is an external provider that Broka does not own, operate or back."
    },
    {
      "role": "user",
      "content": "I'm buying an Airtel router"
    },
    {
      "role": "assistant",
      "content": "Kenya Escrow guide \u00b7 Transaction details (product)\n\nThis is the Details step (step 1 of 2) for a physical product. In this example \"I'm buying a...\" is set to Product, Item / Service Name is \"Airtel 4G router\", and Description is \"Airtel 4G router with Wi-Fi, including the power adapter.\" - naming the item and its accessories so what the seller must supply is unambi
  ... (truncated in Markdown; full value in api-evidence.json)
```

Response JSON (full body in `api-evidence.json`):

```json
{
  "reply": "Kenya Escrow guide \u00b7 Transaction details (service)\n\nThis is the Details step (step 1 of 2) for a service, using a logo design as the example. \"I'm buying a...\" is \"Service (Freelancing, ebooks...)\", Item / Service Name is \"Logo design\", and Description reads \"One custom logo supplied in PNG and SVG formats, with two revisions.\" For a service there is no parcel to open, so the description is what pins down the deliverable (one logo), the formats (PNG and SVG) and how many revisions are included (two) - plus deadlines or other terms you agreed. Write those terms you agreed with the provider of the service, not product shipping details.\n\nHere Escrow Duration is set to 3 days (chips run from 1 hr to 7 days, plus a custom days box) and the page computes \"Deadline will be 27/12/2026 (3 days from now)\". Three days is only an example. The deadline date shown on the screenshot is worked out from when the example was taken. Your real deadline is calculated by the provider from the duration you actually choose when you fill it in.\n\nContinue goes to step 2, Payment, on the provider's site.",
  "suggestions": [
    "What should I write in the description?",
    "Can I change the duration?"
  ],
  "link": null,
  "visualGuide": {
    "providerId": "kenya_escrow",
    "providerName": "Kenya Escrow",
    "website": "https://kenyaescrow.com",
    "stage": "transaction_details",
    "stageIndex": 1,
    "stageCount": 3,
    "stageLabel": "Transaction details",
    "transactionType": "service",
    "controls": [
      {
        "id": "back",
        "label": "Back",
        "message": "Back"
      },
      {
        "id": "continue",
        "label": "Continue",
        "message": "Continue"
      },
      {
        "id": "sees_screen",
        "label": "I can see this screen",
        "message": "I can see this screen"
      },
      {
        "id": "different_screen",
        "label": "My screen looks different",
        "message": "My screen looks different"
      },
      {
        "id": "stuck",
        "label": "I'm stuck",
        "message": "I'm stuck"
      }
    ],
    "asset": {
      "id": "ke_service_details",
      "url": "https://media.broka.co.ke/img/escrow_guides/03-service-details-logo-design.webp",
      "title": "Transaction details \u2014 service example",
      "caption": "Service illustration of the Details stage (logo design example).",
      "purpose": "Service transaction example",
      "stage": "transaction_details",
      "transactionType": "service",
      "width": 1000,
      "height": 1500,
      "lookFor": [
        "Under \"Start a Secure Transaction\" is the same stepper: step 1 \"Details\" active, step 2 \"Payment\" next - this is the SAME Details stage as the product example, not an extra step.",
        "The \"I'm buying a...\" dropdown set to \"Service (Freelancing, ebooks...)\": chosen for services rather than physical goods.",
        "Item / Service Name is \"Logo design\" and Description is \"One custom logo supplied in PNG and SVG formats, with two revisions.\" - deliverable, file formats and revision count in one sentence.",
        "Escrow Duration chips (1 hr, 3 hrs, 24 hrs, 2 day
  ... (truncated in Markdown; full value in api-evidence.json)
```
