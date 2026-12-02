# My Store: the command centre design system

My Store (`flutter_app/lib/features/stores/presentation/my_store_screen.dart`)
is built from one small design system in
`flutter_app/lib/features/stores/presentation/command_center/`. Import the
barrel, `command_center/command_center.dart`. This page says what is in it and
the rules the screens follow. The changelog entries of 2026-12-01 in
`CHANGES.md` (the redesign, then My Store in BROKA's colours) say what
changed and why.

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

## BROKA's look

The model is the Seller Dashboard and its store card
(`widgets/menu_store_section.dart`): the same page, surfaces and light, so
My Store reads as the same app.

- **Page:** the constellation with BROKA's violet washing down from the top
  (`CcGradients.wash`). The bar has no surface of its own.
- **Panels:** the app's card navy (`BrokaColors.cardGradColors` at 94%)
  edged in `BrokaColors.border`. The one panel that leads a screen (the
  Overview's hero, the Settings profile card) glows violet; no other does.
  A tile inside a panel is a darker well; a tile straight on the page
  (`CcTile(onCanvas: true)`) is raised instead.
- **Colour:** violet first, blue second. `CcTone.info` is blue. Cyan is
  kept where the Seller Dashboard uses it (views, rank) and at the end of
  Zeno's gradient, never as a screen's main colour. The hero is lit violet
  and blue whatever the store's category; lit in the category's colour, an
  Electronics store's dashboard read as teal.
- **Selection:** a chosen chip, segment or destination is filled with the
  brand gradient (`CcGradients.brand`, violet to blue), as the dashboard's
  tab switcher is.
- **Type:** the theme asks for Georgia, which an Android phone draws in its
  serif, Noto Serif. Tracking stays near zero. A fixed label too long for
  its slot in that face shrinks to fit (`FittedBox`, `BoxFit.scaleDown`)
  rather than ending in "..."; a word is never broken inside.

## Tokens (`cc_tokens.dart`)

| Group | Names | Use |
|---|---|---|
| `CcColors` | `canvas`, `panelTop`/`panelBottom`, `raised`, `well`, `sunken`, `chrome`, `hairline`/`hairlineStrong` | Surfaces, from the page to a pressed-in field. `hairline` is `BrokaColors.border` |
| | `ink`, `inkSoft`, `inkMuted`, `inkFaint` | Text, from headline to the quietest legible line. `inkFaint` replaces `BrokaColors.textLow` here: that colour failed contrast on these panels |
| | `violet`, `blue`, `cyan`, `pink`; `success`, `warning`, `danger`, each with an `…Ink` for text | Brand and meaning |
| `CcTone` | `brand`, `info`, `success`, `warning`, `danger`, `neutral` | What a thing means. Each tone gives `color`, `ink`, `fill()` and `border()`. `info` is blue |
| `CcText` | `display`, `metric`, `metricSmall`, `headline`, `title`, `titleSmall`, `body`, `bodyStrong`, `caption`, `micro`, `eyebrow`, `button`, `price`; `figures()` for tabular digits | Type scale |
| `CcSpace` | `x1` 4, `x2` 8, `x3` 12, `x4` 16, `x5` 20, `x6` 24, `x8` 32; `gutter` 16, `section` 26, `panel` 16, `touch` 48 | Spacing and the minimum touch target |
| `CcRadius` | `sm` 10, `md` 14, `lg` 20, `xl` 26, `pill` | Corners |
| `CcShadows` | `panel`, `glow()` (the leading panel's light), `button()` (under a gradient button), `selected` | Depth |
| `CcGradients` | `brand`, `titleInk` (a name or title in light), `wash`, `edge()` (a panel's lit edge), `zeno`, `panel`, `tinted()` | Light |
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
  `CcBadge`, `CcLiveDot`, `CcGradientText` (words in a gradient with their
  own glow: the bar's title, the store's name on the hero) and `CcGlass` (a
  smoked-glass pill over a picture).
- **Artwork:** `StoreAuroraPainter` (`widgets/store_aurora_art.dart`), the
  store page's aurora, still. The hero's banner draws it in violet and blue;
  the Seller Dashboard's store card draws it in the store's category colours
  when the store has no picture.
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
  430dp and fail on any overflow. "Labels show whole" in the second checks
  the labels that the serif cut short: the Overview's figures, the share
  row, the orders pipeline and an order's stepper.

## Screenshots

`flutter_app/test/screenshots/store_command_center.dart` draws every
destination at 360x780 and 412x915 from the stand-in backend in
`test/support/store_fixture.dart`, in the app's theme and with shadows
blurred as a phone draws them. It is not a `*_test.dart` file, so
`flutter test` alone never runs it. From `flutter_app/`:

```
flutter test test/screenshots/store_command_center.dart \
  --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
  --dart-define=SERIF_DIR=<folder with NotoSerif-{Regular,Bold,Italic,BoldItalic}.ttf> \
  --dart-define=SHOTS_DIR=/tmp/store-shots
```

`SERIF_DIR` holds Noto Serif (Google Fonts), loaded under the name
"Georgia", because that is the face a phone draws BROKA in. Without it the
shots are in Roboto, which no phone shows, and labels that a phone cuts
short look fine.
