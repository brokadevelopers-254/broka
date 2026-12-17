// Whether Zeno speaks its replies in voice mode (2026-12-13).
//
// From 2026-10-25 voice mode started silent: it listened and wrote Zeno's
// words, and nothing was read aloud until the speaker was tapped. Asked for
// from a phone: in voice mode Zeno's voice is on, and the user can turn it
// off. So it is on unless this user turned it off, and the choice is kept
// on the phone: someone who mutes Zeno once is not spoken to the next time.
//
// Voice mode only. The Zeno tab's typed chat keeps its own speaker button,
// off until tapped, and Text Mode never speaks.
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// The language voice mode listens and speaks in, whatever the app's
/// language is (2026-12-14). Asked from a phone: no speech recognition or
/// voice found so far is good enough in Swahili, and a Swahili greeting
/// read out by the English voice ("Karibu tena, Xavier! Unatafuta nini
/// leo?") is worse than an English one. Typed Zeno - Text Mode, the chats -
/// keeps the user's language.
const zenoVoiceLanguage = 'english';

class ZenoVoiceSound {
  ZenoVoiceSound._();

  static const _key = 'zeno.voice_mode_sound';

  /// True: Zeno's replies are read aloud in voice mode. On until [load]
  /// finds the user turned it off.
  static final ValueNotifier<bool> on = ValueNotifier(true);

  static Future<void>? _loading;

  /// Reads the saved choice, once.
  static Future<void> load() => _loading ??= () async {
        try {
          final prefs = await SharedPreferences.getInstance();
          final saved = prefs.getBool(_key);
          if (saved != null) on.value = saved;
        } catch (_) {
          // No preferences: on, as for anyone who never chose.
        }
      }();

  static Future<void> set(bool value) async {
    on.value = value;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(_key, value);
    } catch (_) {}
  }

  @visibleForTesting
  static void debugReset() {
    on.value = true;
    _loading = null;
  }
}
