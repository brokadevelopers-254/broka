// BROKA - Device Identity
//
// This install's name for itself in the offline sync, so the server keeps
// each phone's place in it separately (backend api/core/device_sync.py) and
// two phones signed in to one account each catch up by themselves. Before
// it, the sync was per account: the first phone to come back online took
// the messages that had waited, and the second was never handed them.
//
// A random id made on first use and kept in the app's preferences. It is not
// a credential - which account is syncing is the access token's to say, and
// the server keys every device's place by account as well, so a second
// account signed in on this phone gets a place of its own. It is not the
// push token either: an APK built without Firebase has none, and Firebase
// changes it on refresh. App data is excluded from Android backups, so a
// phone restored from another's backup makes an id of its own.

import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class DeviceIdentity {
  DeviceIdentity._();

  @visibleForTesting
  static const String prefsKey = 'sync_device_id';

  static String? _cached;
  static Future<String>? _making;

  /// This install's id: 32 hex characters, the same for the life of the
  /// install. A failure to save it still answers (an id for this run);
  /// the next start makes another, which the server treats as a new phone.
  static Future<String> id() async {
    final cached = _cached;
    if (cached != null) return cached;
    return _making ??= _load().whenComplete(() => _making = null);
  }

  static Future<String> _load() async {
    SharedPreferences? prefs;
    try {
      prefs = await SharedPreferences.getInstance();
      final saved = prefs.getString(prefsKey);
      if (saved != null && _valid.hasMatch(saved)) return _cached = saved;
    } catch (_) {}
    final made = _make();
    try {
      await prefs?.setString(prefsKey, made);
    } catch (_) {}
    return _cached = made;
  }

  static final RegExp _valid = RegExp(r'^[A-Za-z0-9_-]{8,64}$');

  static String _make() {
    final random = Random.secure();
    return [for (var i = 0; i < 16; i++) random.nextInt(256).toRadixString(16).padLeft(2, '0')]
        .join();
  }

  /// Test seam: forget the id this process read.
  @visibleForTesting
  static void reset() {
    _cached = null;
    _making = null;
  }
}
