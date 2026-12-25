# Stage 2 visual-guide integration — screenshot & API evidence

Real-widget and real-browser screenshots from the `fix/stage2-visual-guide-integration` branch, plus redacted request/response records.

- [api-evidence.md](api-evidence.md) — human-readable redacted API/proxy/R2 evidence and provenance notes.
- [api-evidence.json](api-evidence.json) — complete redacted HTTP exchanges (`Bearer <redacted-jwt>`) and browser-observed exchanges.

## Flutter app screenshots (real widgets via `openZenoEscrowGuide` and `ZenoScreen`)

Captured in widget tests driving the real navigation entry point (`openZenoEscrowGuide`), the real `ZenoScreen` / `ZenoVisualCard` widgets and the real HTTP client (`api_client` over the test transport), served with the real recorded backend JSON responses and the exact bytes downloaded from the R2 URLs below. Real fonts (Roboto fallback and MaterialIcons) and the app's dark theme are loaded so screenshots render legibly.

| File | What it shows |
|---|---|
| [flutter_general_provider_selection.png](flutter_general_provider_selection.png) | General escrow Zeno entry (no provider preselected) opens the provider-selection room with welcome text and chips for all 4 listed providers (Kenya Escrow, Kelele, AminiTrust, TumaLock) — never silently assumes Kenya Escrow. |
| [flutter_ke_homepage_card.png](flutter_ke_homepage_card.png) | General picker → **Kenya Escrow** chip (`openZenoEscrowGuide(..., replace: true)`) opens KE visual room (`provider_intro`), user bubble, full reply, `ke_homepage` card (`01-homepage-example.webp`), checkpoints and enabled controls. |
| [flutter_ke_product_card.png](flutter_ke_product_card.png) | Product message `"I'm buying an Airtel router"` after opener renders `transaction_details` + `product` card `ke_product_details` (`02-product-details-airtel-router.webp`) with real decoded R2 pixels, all 5 look-for items, next action, both warnings and enabled controls. |
| [flutter_ke_service_card.png](flutter_ke_service_card.png) | Service message `"I'm paying someone to design a logo"` renders `transaction_details` + `service` card `ke_service_details` (`03-service-details-logo-design.webp`) with matching logo-design illustration. |

## Web browser screenshots (real Chromium + real Next.js proxy + real R2 network)

Captured by Playwright in Chromium at 1.5x device scale against a page rendering the real `<EscrowBox directory={...} />`. API requests went over HTTP to the real Next.js route handlers and on to the FastAPI backend (guest on `/api/stores/zeno/escrow`, signed-in on `/api/stores/zeno/assistant` using an httpOnly `broka_at` cookie). Every image below was fetched by Chromium directly from `https://media.broka.co.ke` (HTTP 200, `content-type: image/webp`, verified `naturalWidth === 1000` and `naturalHeight === 1500`).

| File | What it shows |
|---|---|
| [web_escrow_box_entries.png](web_escrow_box_entries.png) | Real `EscrowBox` with all listed providers, general `"Let Zeno guide me, step by step"` button and per-provider `"Zeno, guide me"` buttons. |
| [web_general_provider_picker.png](web_general_provider_picker.png) | General button (signed-out guest) opens provider picker with all 4 listed providers from the directory and the guest banner / `"Sign in for AI Zeno"` switch. |
| [web_guest_ke_homepage_card.png](web_guest_ke_homepage_card.png) | Guest choosing **Kenya Escrow** gets the real visual guide on the public model-free route: `GUEST VISUAL REFERENCE GUIDE · NO AI`, `ke_homepage` card and verified R2 illustration. |
| [web_guest_ke_product_card.png](web_guest_ke_product_card.png) | Guest typing `"I'm buying an Airtel router"` gets the product illustration card (`ke_product_details`) with matching stage, transaction type and checkpoints. |
| [web_signed_in_ke_homepage_card.png](web_signed_in_ke_homepage_card.png) | Signed-in user opening Kenya Escrow's `"Zeno, guide me"` gets `KENYA ESCROW VISUAL GUIDE` on the assistant route with `ke_homepage` card. |
| [web_signed_in_ke_product_card.png](web_signed_in_ke_product_card.png) | Signed-in product turn (`ke_product_details`, stage `transaction_details`, `Transaction details · product`) with Airtel 4G router screenshot. |
| [web_signed_in_ke_service_card.png](web_signed_in_ke_service_card.png) | Signed-in follow-up switch to `"I'm paying someone to design a logo"` cleanly replaces illustration with service card `ke_service_details` (`Service (Freelancing, ebooks...)`, `Logo design`). |
| [web_guest_kelele_no_visual_card.png](web_guest_kelele_no_visual_card.png) | Non-Kenya-Escrow isolation: Kelele opens its own `"Walk me through paying with Kelele"` / `STEP 1 OF 7 · Buying with Kelele` walkthrough with **zero** visual cards (`zeno-visual-card` count = 0). |

## R2 URLs verified

All four URLs returned HTTP 200 from `https://media.broka.co.ke` and were left completely untouched:
- `01-homepage-example.webp`
- `02-product-details-airtel-router.webp`
- `03-service-details-logo-design.webp`
- `04-payment-details-masked-demo.webp`
