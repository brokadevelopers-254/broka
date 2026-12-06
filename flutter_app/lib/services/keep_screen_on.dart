// BROKA - keep the screen on (2026-12-05).
//
// The escrow explainer plays for 75 seconds without anyone touching the
// phone, and most phones turn the screen off after 30 (video_player does not
// ask them not to: the plugin sets no keep-screen-on flag). Android's way is
// one window flag, set over `com.broka.app/keep_screen_on` (MainActivity.kt)
// while the video plays in its card, and cleared when it pauses, ends or
// leaves the screen.
//
// A plain channel rather than a package (wakelock_plus): that would be one
// more plugin in an APK that has no R8, for one line of native code - the
// same reason as connectivity_monitor.dart. Elsewhere (iOS, tests) the
// channel is not there and this does nothing.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class KeepScreenOn {
  KeepScreenOn._();

  static const MethodChannel _channel = MethodChannel('com.broka.app/keep_screen_on');

  /// Asks Android to keep the screen on ([on]) or lets it sleep again. Never
  /// throws: a screen that dims early is a nuisance, not a reason to stop a
  /// video or to fail a tap.
  static Future<void> set(bool on) async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('set', <String, Object>{'on': on});
    } on MissingPluginException {
      // Not running in BROKA's own activity (a test, an embedder).
    } on PlatformException {
      // The window refused; the screen follows the phone's own timeout.
    }
  }
}
