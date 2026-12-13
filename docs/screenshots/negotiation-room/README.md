# Screenshots: Zeno's negotiation room (2026-12-14)

These pictures were made for the pull request that moved the counterpart into the room's
header, took the escrow chip away from the composer, and brought Zeno's escrow walkthrough
into the room. They show what the code renders. They are **not** captures from a phone.

They were rendered by `flutter_app/test/screenshots/negotiation_room.dart` in Flutter's test
renderer: the real `NegotiateScreen`, a buyer's room, on the shared fake backend, with payments
shown as in the APK built by CI (`PAYMENTS_SHOWN=true`). Georgia is drawn as Noto Serif, which
is what an Android phone uses. The renderer has no emoji font, so the item's emoji is a box in
the "before" pictures. Shots are at 2x, saved as JPEG.

| File | Shows |
|---|---|
| `360x800-before.jpg` | the room as it was: NEGOTIATION, the room switch, the counterpart's card with the deal's chances, the conversation, and "Pay with escrow" above the composer |
| `360x800-after.jpg` | the counterpart as the header's title, the deal's chances, the price and the item under the name; the conversation right under the room switch; nothing about paying above the composer |
| `360x800-escrow-guide.jpg` | Zeno walking the buyer through escrow in the room: the step that opens the service, its "Open Escrow Kenya" link and replies to tap, and "You can review Xavier" for a buyer the seller has answered |
| `320x640-large-text-*.jpg` | the same on a 320dp phone at 1.3x text. The name is cut short in the header there |

To render them again (from `flutter_app/`):

```
flutter test test/screenshots/negotiation_room.dart \
  --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
  --dart-define=SERIF_DIR=<folder with NotoSerif-{Regular,Bold}.ttf> \
  --dart-define=SHOTS_DIR=/tmp/negotiation-shots
```
