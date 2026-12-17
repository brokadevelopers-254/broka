// BROKA - Notification Event Store
//
// The order updates this phone has received (NotificationEventSyncService),
// per account, and which of them have been shown - by a push or by the sync.
//
// Receiving an update, showing it and reading it are three different things,
// and they are kept apart here:
//
//   * received  - in this phone's copy, saved before the server is told
//                 (the sync acknowledges a page only once merge() saved it);
//   * shown     - its id in the shown ledger, written by whichever drew it
//                 first: the FCM background isolate for a push Android drew,
//                 the foreground push handler, or the sync. Each looks before
//                 it draws, so an update is announced once on this phone;
//   * read      - the server's alone. Nothing here marks an update read:
//                 opening its order does (store_order_screen.dart).
//
// SharedPreferences-backed, like LocalChatStore. The copy is per account
// (`notification_events_v1_<user>`) and goes when that account signs out
// (ApiService.clearSession), so the next person on a shared phone never
// reads it. The ledger holds ids only and is the phone's, like the
// announced-message and announcement ledgers beside it in
// NotificationService.

import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

class NotificationEventStore {
  NotificationEventStore._();

  static String _key(String account) => 'notification_events_v1_$account';

  /// How many updates the copy keeps per account, newest last. Older ones
  /// are in the server's feed (GET /orders/notifications).
  @visibleForTesting
  static int maxKept = 200;

  /// The fields kept of each update: what the feed carries, what drawing it
  /// again needs, and when this phone received it. Nothing else of the
  /// server's answer is written to the phone.
  static const _kept = {
    'id', 'type', 'order_id', 'kind', 'role', 'title', 'body', 'created_at', 'read',
    'push_state',
  };

  /// This account's copy, oldest first. Empty on any error.
  static Future<List<Map<String, dynamic>>> load(String account) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return _decode(prefs.getString(_key(account)));
    } catch (_) {
      return [];
    }
  }

  static List<Map<String, dynamic>> _decode(String? raw) {
    if (raw == null || raw.isEmpty) return [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return [];
    return decoded.whereType<Map>().map((m) => Map<String, dynamic>.from(m)).toList();
  }

  /// Adds the updates not already kept - each once, by id, in time order -
  /// and saves them. `added` are the ones this phone did not have; `ok` is
  /// false when the save failed, and then nothing may be acknowledged.
  static Future<({bool ok, List<Map<String, dynamic>> added})> merge(
      String account, List<Map<String, dynamic>> events) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final existing = _decode(prefs.getString(_key(account)));
      final known = {for (final e in existing) if (e['id'] is String) e['id'] as String};
      final added = <Map<String, dynamic>>[];
      final receivedAt = DateTime.now().toUtc().toIso8601String();
      for (final e in events) {
        final id = e['id'];
        if (id is! String || id.isEmpty || !known.add(id)) continue;
        added.add({
          for (final entry in e.entries)
            if (_kept.contains(entry.key)) entry.key: entry.value,
          'received_at': receivedAt,
        });
      }
      if (added.isEmpty) return (ok: true, added: const <Map<String, dynamic>>[]);
      // In time order, as instants: the server writes a whole second with
      // no fraction, so the strings alone do not sort as the times do.
      final all = [...existing, ...added]..sort((a, b) => _when(a).compareTo(_when(b)));
      final toStore = all.length > maxKept ? all.sublist(all.length - maxKept) : all;
      final ok = await prefs.setString(_key(account), jsonEncode(toStore));
      return (ok: ok, added: ok ? added : const <Map<String, dynamic>>[]);
    } catch (_) {
      return (ok: false, added: const <Map<String, dynamic>>[]);
    }
  }

  static DateTime _when(Map<String, dynamic> e) =>
      DateTime.tryParse('${e['created_at'] ?? ''}')?.toUtc() ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  /// Signed out: this account's copy goes with the session.
  static Future<void> forget(String? account) async {
    if (account == null || account.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_key(account));
    } catch (_) {}
  }

  // ── Shown ──────────────────────────────────────────────────────────────

  @visibleForTesting
  static const String shownKey = 'store_order_updates_shown_v1';

  /// Ids kept in the shown ledger, newest last. Enough for weeks of order
  /// updates; one that fell out of it is past the sync's 24-hour window
  /// for showing anything anyway.
  static const int _shownKept = 300;

  static List<String> shownIds(SharedPreferences prefs) =>
      (prefs.getString(shownKey) ?? '').split(',').where((id) => id.isNotEmpty).toList();

  static bool wasShown(SharedPreferences prefs, String id) => shownIds(prefs).contains(id);

  static Future<void> markShown(SharedPreferences prefs, Iterable<String> ids) async {
    final list = shownIds(prefs);
    var changed = false;
    for (final id in ids) {
      if (id.isEmpty || id.contains(',')) continue;
      list
        ..remove(id)
        ..add(id);
      changed = true;
    }
    if (!changed) return;
    final kept = list.length > _shownKept ? list.sublist(list.length - _shownKept) : list;
    await prefs.setString(shownKey, kept.join(','));
  }

  /// A store-order push that Android drew by itself (the app was not in
  /// front): the update it names is shown, so neither the foreground
  /// handler nor the sync draws it again. From the FCM background isolate,
  /// which has its own copy of the preferences - reloaded first.
  static Future<void> recordShownFromPush(Map<String, dynamic> data) async {
    final id = data['notification_id'];
    if (id is! String || id.isEmpty) return;
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      await markShown(prefs, [id]);
    } catch (_) {}
  }
}
