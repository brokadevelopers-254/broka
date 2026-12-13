# Screenshots: Zeno's voice screen and Text Mode (2026-12-12, voice redrawn 2026-12-13)

These pictures were made for the pull request that redrew voice mode as a glass sphere and
turned Text Mode into a floating bar. They show what the code renders. They are **not**
captures from a phone.

They were rendered by `flutter_app/test/screenshots/zeno_modes.dart` in Flutter's test
renderer. It uses the real `HomeScreen` and `SettingsScreen`, with Zeno's session host above
the Navigator as `main.dart` builds it, on the shared fake backend. The microphone and
Deepgram are the tests' fakes: what is "heard" is sent as Deepgram frames. Zeno's voice is not
played. "Speaking" is the state the session sets around a reply. Georgia is drawn as Noto
Serif, which is what an Android phone uses. Shots are at 2x, saved as JPEG.

| File | Shows |
|---|---|
| `393x873-01-mode-selector.jpg` | the orb's question: the voice meter (8 of 10 left today), and Text Mode marked "Unlimited" |
| `393x873-02-voice-listening.jpg` | voice mode listening: a greeting inside the sphere, and the one-time tip under it |
| `393x873-02b-voice-hearing.jpg` | the user's words as they are heard, with "Send now" |
| `393x873-03-voice-thinking.jpg` | thinking: what was asked, and the status capsule |
| `393x873-04-voice-speaking.jpg` | speaking: what was asked, on one line, over Zeno's answer |
| `393x873-05-voice-paused.jpg` | paused: Resume lit, the sphere dimmed |
| `393x873-06-text-mode-over-home.jpg` | "Tap to show keyboard": Text Mode's bar over Home, Zeno's answer and its replies above it |
| `393x873-07-text-mode-over-settings.jpg` | the same bar over another screen, keyboard away |
| `393x873-08-text-mode-new-conversation.jpg` | a new Text Mode, with Zeno's short greeting |
| `393x873-09-text-mode-keyboard.jpg` | the bar riding above the keyboard (the keyboard area is blank in the renderer) |
| `393x873-10-mode-selector-voice-used.jpg` | today's voice used: an amber meter, Text Mode the lit choice |
| `393x873-11-text-mode-home-intro.jpg` | Text Mode opened on Home: Zeno asks what they are shopping for |
| `393x873-12-mode-selector-escrow.jpg` | the orb's question on Escrow Services, with the escrow line |
| `393x873-13-text-mode-escrow-intro.jpg` | Text Mode on Escrow Services: "are you buying or selling?", with the answers to tap |
| `393x873-14-voice-escrow-intro.jpg` | voice mode on Escrow Services: Zeno opens, aloud |
| `393x873-08b-text-mode-expanded.jpg` | Text Mode expanded: the whole conversation above the bar (2026-12-14) |
| `393x873-12a-escrow-orb-hint.jpg` | the escrow screen's hint to tap Zeno |
| `360x800-*.jpg`, `tablet-800x1280-*.jpg` | the same at the narrowest phone and on a tablet |

To render them again (from `flutter_app/`):

```
flutter test test/screenshots/zeno_modes.dart \
  --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
  --dart-define=SERIF_DIR=<folder with NotoSerif-{Regular,Bold}.ttf> \
  --dart-define=SHOTS_DIR=/tmp/zeno-shots
```
