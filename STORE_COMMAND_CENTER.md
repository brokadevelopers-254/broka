# My Store: the command centre design system

My Store (`flutter_app/lib/features/stores/presentation/my_store_screen.dart`)
is built from one small design system in
`flutter_app/lib/features/stores/presentation/command_center/`. Import the
barrel, `command_center/command_center.dart`. This page says what is in it and
the rules the screens follow. The changelog entry of 2026-12-01 in
`CHANGES.md` says what changed and why.

## Layout

- **Bar** (`CcCommandBar`, key `my-store-bar`): back, the store's logo, "My
  Store" and one line saying whether buyers can see the store ("● Open ·
  broka.co.ke/store/clanix"), then Zeno and the Seller Dashboard. It is at
  least 60dp tall and grows with large text. The title and its line never
  wrap; they ellipsise.
- **Navigation** (`CcNavBar`, keys `my-store-tab-0` to `my-store-tab-4`):
  Overview, Products, Marketing, Orders and Settings along the bottom, in the
  `Scaffold`'s `bottomNavigationBar`, so snack bars rise above it. It follows
  the `TabController`'s animation. Counts show where something waits on the
  owner: hidden products on Products, and requests to answer plus confirmed
  orders to prepare on Orders. A sideways swipe does not change destination.
  Labels scale with the phone's text size up to 1.3x.
- **A destination** is a `_DestinationList`: 16dp side margins, the sections
  rising into place when the destination opens (not when scrolled to later),
  and room at the end for Zeno's docked pill.

## Tokens (`cc_tokens.dart`)

| Group | Names | Use |
|---|---|---|
| `CcColors` | `canvas`, `panelTop`/`panelBottom`, `raised`, `sunken`, `chrome`, `hairline`/`hairlineStrong` | Surfaces, from the page to a pressed-in field |
| | `ink`, `inkSoft`, `inkMuted`, `inkFaint` | Text, from headline to the quietest legible line. `inkFaint` replaces `BrokaColors.textLow` here: that colour failed contrast on these panels |
| | `violet`, `blue`, `cyan`, `pink`; `success`, `warning`, `danger`, each with an `…Ink` for text | Brand and meaning |
| `CcTone` | `brand`, `info`, `success`, `warning`, `danger`, `neutral` | What a thing means. Each tone gives `color`, `ink`, `fill()` and `border()` |
| `CcText` | `display`, `metric`, `metricSmall`, `headline`, `title`, `titleSmall`, `body`, `bodyStrong`, `caption`, `micro`, `eyebrow`, `button`, `price`; `figures()` for tabular digits | Type scale |
| `CcSpace` | `x1` 4, `x2` 8, `x3` 12, `x4` 16, `x5` 20, `x6` 24, `x8` 32; `gutter` 16, `section` 26, `panel` 16, `touch` 48 | Spacing and the minimum touch target |
| `CcRadius` | `sm` 10, `md` 14, `lg` 20, `xl` 26, `pill` | Corners |
| `CcShadows`, `CcGradients` | `panel`, `glow()`; `brand`, `zeno`, `panel`, `tinted()` | Depth and light |
| `CcIcons` | One icon per destination and per metric | The same picture for the same thing everywhere |
| `CcMotionScope` | `ambientOf(context)` | Whether decorative motion (a chart drawing itself in, a live dot) runs |

Motion durations and curves are BROKA's own (`lib/theme/motion.dart`):
`BrokaMotion.of(context, …)` gives zero when the phone asks for reduced
motion, and `FadeSlideIn` and `CcPressable` stand still then.

## Components

- **Surfaces:** `CcPanel` (the panel every section sits on, optionally lit in a
  tone), `CcTile`, `CcGroup` (rows in one panel with dividers), `showCcSheet`
  and `CcSheetSurface`.
- **Headings and marks:** `CcSectionHeader`, `CcEyebrow`, `CcIconBadge`,
  `CcBadge`, `CcLiveDot`.
- **Numbers:** `CcMetric`, `CcStatTile`, `CcDelta` (a change, "new" when there
  was nothing before, or nothing when there is no comparison), `CcMeter`, `CcRing`.
- **Actions:** `CcButton` (`primary` once per view, `secondary`, `tonal`, `ghost`, `danger`),
  `CcPressable` (ink, a small settle under the finger, a haptic tick),
  `CcChip`, `CcSegmented`, `CcActionRow`, `CcListRow`.
- **States:** `CcNotice`, `CcEmptyState`, `CcSkeleton`.
- **Charts** (`cc_charts.dart`): `CcTrendChart` (points placed by date, gaps
  for days with no figure, tap or drag to read a day; a screen reader hears
  the same read-out), `CcFunnel` and `CcShareBars`.

## Rules the screens keep

- Figures come from the server. A figure that is missing, provisional or
  estimated says so; nothing is filled in.
- An order request is never counted or shown as a sale. Amounts that are not
  agreed are marked "Not final".
- BROKA does not take, hold or release payments for store orders; no screen
  suggests it does.
- Zeno lives inside the dashboard: the bar's Zeno button, a strip on the
  Overview and a chip in the Products and Orders headers, all opening one
  panel (`showStoreZenoPanel` in `store_zeno.dart`). Its notes are the
  server's advice (`backend/api/domains/stores/insights.py`) tied to actions
  the app already has. Its questions go to the Marketing Studio. The floating
  orb is hidden on My Store so nothing covers the navigation.
- Everything fits a 320dp phone. `test/store_setup_test.dart` and
  `test/store_command_center_test.dart` open every destination at 320dp and
  430dp and fail on any overflow.

## Screenshots

`flutter_app/test/screenshots/store_command_center.dart` draws every
destination at 360x780 and 412x915 from the stand-in backend in
`test/support/store_fixture.dart`. It is not a `*_test.dart` file, so
`flutter test` alone never runs it. From `flutter_app/`:

```
flutter test test/screenshots/store_command_center.dart \
  --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
  --dart-define=SHOTS_DIR=/tmp/store-shots
```
