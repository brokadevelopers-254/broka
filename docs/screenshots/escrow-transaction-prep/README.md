# Screenshots: "Prepare your deal"

Pictures of the Transaction Preparation step, for the pull request that added it. They show
what the code renders. They are **not** captures from a phone.

## `web-*.png`

The production build of the storefront (`next build`, `next start`), driven by headless
Chromium (Playwright). The page talks to:

* the **real backend** for the provider list (`GET /escrow-providers`) and for Zeno's
  walkthrough (`POST /zeno/escrow-guide/turn`), started on an empty SQLite database, so the
  providers, what each needs of the other party, and Zeno's words are the backend's own;
* a **made-up store** ("Clanix"), because a store needs a database full of shop data. The store
  is the test fixture's.

Mobile shots are 390 x 844 at 2x with reduced motion; the desktop shot is 1280 x 900. The
browser has no contact picker, so "Select contact" does not appear; that is the real behaviour
where the browser has none.

| File | Shows |
|---|---|
| `web-1-escrow-box-providers-are-buttons.png` | the escrow box: each provider is a button ("Prepare, then open"), not a link |
| `web-2-kenyaescrow-dialog-top.png` | the dialog for Kenya Escrow: the provider, which side, the ways to get details |
| `web-3-kenyaescrow-ready-continue.png` | after choosing a side and checking the details: copy buttons, Edit, Continue to provider |
| `web-4-tumalock-required-fields-problems.png` | TumaLock needs all three; each missing one is named |
| `web-5-aminitrust-name-not-documented.png` | AminiTrust: the name is "Not documented", the phone and email optional |
| `web-6-zeno-walkthrough-link-chip.png` | Zeno's walkthrough, on the step that opens the provider |
| `web-7-zeno-link-opens-the-same-step.png` | pressing that chip opens the same dialog, side preselected from the walkthrough |
| `web-8-desktop-tumalock-ready.png` | the dialog on a desktop, all three details prepared |
| `web-9-compact-box-on-the-cart-page.png` | the compact box, on the cart page |
| `web-10-kelele-nothing-required-ready.png` | Kelele: nothing required, so a person can go on with nothing |

## `flutter-*.png`

The app's real `TransactionPreparationScreen`, rendered by `flutter test` with Roboto and the
Material icon font from the Flutter SDK, at 390 x 844 logical pixels and 2x. The provider data is
`flutter_app/test/fixtures/directory_plain.json`, which is generated from the backend. No device
or emulator was used, so the system font, the status bar and the safe areas are not shown, and
"Select contact" is shown because the screen always offers it (it explains itself if the phone
cannot open contacts).

| File | Shows |
|---|---|
| `flutter-1-kenyaescrow-first-view.png` | the screen as it opens from a provider |
| `flutter-2-kenyaescrow-form.png` | the form: the phone Required, the name and email Not needed |
| `flutter-3-tumalock-required-fields.png` | Review with nothing typed: what is missing is named |
| `flutter-4-aminitrust-name-not-documented.png` | the name field marked Not documented |
| `flutter-5-kenyaescrow-ready.png` | ready: Continue to provider |
| `flutter-6-tumalock-ready-summary.png` | ready, with the prepared details to copy |

Not pictured: the services list, the comparison and Zeno's chip in the app (all covered by widget
tests), and anything on a real Android or iOS device.
