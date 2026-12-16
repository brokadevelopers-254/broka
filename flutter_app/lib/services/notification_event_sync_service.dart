// BROKA - Notification Event Sync Service
//
// Brings this phone the order updates it missed - a new order for the
// store, the store's answer for its buyer, and every step after - and
// shows the ones nothing else will.
//
// A store-order update reached a phone one way: its push. A push that
// never arrived (the app force-stopped by a battery manager, which drops
// every push until the app is opened; no phone signed in when it was sent;
// FCM refusing) left the update in the server's feed and nowhere else, and
// nobody opens the feed to find out. This is the order updates' half of the
// offline sync; the messages' half is MessageSyncService, and both run from
// SyncCoordinator.
//
// How it works:
//
//   * GET /notifications/sync hands out, oldest first and a page at a time,
//     the updates addressed to this account that this phone (DeviceIdentity)
//     has not stored. The server keeps where each phone is (backend
//     api/core/device_sync.py), so a sync cut off half way, a phone back
//     after days and a second phone on the account each get exactly what
//     they are missing.
//   * Each page is saved in this account's copy (NotificationEventStore)
//     and only then acknowledged (POST /notifications/sync/ack) with the
//     page's end. What is not acknowledged comes again; the copy keeps each
//     update once, by id.
//   * Showing is separate from receiving. An update is drawn only when it is
//     unread, under a day old, not shown already on this phone (the shown
//     ledger the push handlers write too), and - with the app behind the
//     user - when no push for it is on its way: Android draws a push by
//     itself then, and drawing it here too would sound twice. With the app
//     in front a push is drawn by the app (handleForegroundFcmMessage),
//     which looks at the same ledger. One notification per order, under the
//     push's own tag, channel and tap - so it replaces rather than stacks,
//     and opens the order as the push does.
//   * Nothing here reads anything (the order screen does that, when it is
//     opened) and nothing is ever pushed or texted again: the server's
//     sync only hands records out.
//   * One pass at a time; asking during one queues one more. A failed pass
//     is tried again while the app is in front - 2s, 5s, 15s, 30s, then
//     every minute. A server without the route (404), or one whose database
//     the release step has not reached (503 SYNC_NOT_READY), is left alone
//     for ten minutes.

import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/network/api_client.dart';
import '../core/network/poll_pacing.dart' show jittered;
import 'api_service.dart';
import 'device_identity.dart';
import 'message_sync_service.dart' show SyncOutcome;
import 'notification_event_store.dart';
import 'notification_service.dart';

/// Draws one order's update. NotificationService's by default.
typedef OrderUpdatePresenter = Future<void> Function(
    Map<String, dynamic> update, {required bool silent});

class NotificationEventSyncService {
  NotificationEventSyncService._();
  static final NotificationEventSyncService instance = NotificationEventSyncService._();

  /// The requests go through ApiClient: in the app's isolate it renews an
  /// expired session and sends once more; a background job's isolate gives
  /// it nothing to renew with. The app's shared one unless a test sets its
  /// own - looked up when used, not when this service is made.
  ApiClient get client => _client ?? apiClient;
  set client(ApiClient value) => _client = value;
  ApiClient? _client;

  @visibleForTesting
  static List<Duration> retryDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 5),
    Duration(seconds: 15),
    Duration(seconds: 30),
    Duration(minutes: 1),
  ];

  @visibleForTesting
  static int pageSize = 50;

  /// A pass stops after this many pages, and the next one carries on.
  @visibleForTesting
  static int maxPagesPerPass = 20;

  @visibleForTesting
  static Duration unsupportedRecheck = const Duration(minutes: 10);

  /// An update older than this is kept, not drawn: a day late it is noise.
  /// The server stops trying its push after the same 24 hours
  /// (store_orders/notify.py RETRY_WINDOW).
  @visibleForTesting
  static Duration alertWindow = const Duration(hours: 24);

  /// Orders drawn from one pass at most. The newest go first; the rest are
  /// still in the store's Orders tab, the orders popup and the feed.
  @visibleForTesting
  static int maxDrawnPerPass = 5;

  /// Draws an order's update. Replaced in tests.
  OrderUpdatePresenter present = _draw;

  static Future<void> _draw(Map<String, dynamic> update, {required bool silent}) async {
    final svc = NotificationService.instance;
    final orderId = update['order_id'] as String;
    // Android may be showing this order's push already - drawn by itself
    // while no handler of ours ran to record it (many pushes at once to a
    // closed app). Same tag: it is replaced, and quietly.
    final showing = await svc.isShowing('store_order:$orderId');
    await svc.showStoreOrderUpdate(
      orderId: orderId,
      title: update['title'] as String?,
      body: update['body'] as String?,
      silent: silent || showing,
    );
  }

  /// Called after a pass stored something new.
  VoidCallback? onSynced;

  bool _running = false;
  bool get isRunning => _running;

  bool? _supported;
  DateTime? _unsupportedSince;
  bool? get serverSupportsSync => _supported;

  bool _appInForeground = true;
  bool get appInForeground => _appInForeground;
  set appInForeground(bool value) {
    final back = value && !_appInForeground;
    _appInForeground = value;
    if (!value) {
      _retryTimer?.cancel();
      _retryTimer = null;
    } else if (back && _failures > 0 && _inFlight == null) {
      _scheduleRetry(_lastTrigger ?? 'resume');
    }
  }

  Future<SyncOutcome>? _inFlight;
  String? _queuedTrigger;
  String? _lastTrigger;
  int _failures = 0;
  String? _lastError;
  Timer? _retryTimer;
  final Random _random = Random();

  /// Why the last pass failed: an HTTP status ("http_401") or the type of
  /// what was thrown. Null after one that worked.
  String? get lastError => _lastError;

  @visibleForTesting
  bool get retryScheduled => _retryTimer != null;

  void start() {
    _running = true;
    _failures = 0;
    _lastError = null;
  }

  void stop() {
    _running = false;
    _retryTimer?.cancel();
    _retryTimer = null;
    _queuedTrigger = null;
    _failures = 0;
    _lastError = null;
    _supported = null;
    _unsupportedSince = null;
  }

  Future<SyncOutcome> sync({required String trigger}) {
    if (!_running || ApiService.currentUserId == null) {
      return Future.value(SyncOutcome.skipped);
    }
    if (_supported == false) {
      final since = _unsupportedSince;
      if (since != null && DateTime.now().difference(since) < unsupportedRecheck) {
        return Future.value(SyncOutcome.unsupported);
      }
    }
    final running = _inFlight;
    if (running != null) {
      _queuedTrigger ??= trigger;
      return running;
    }
    _retryTimer?.cancel();
    _retryTimer = null;
    final future = _pass(trigger);
    _inFlight = future;
    unawaited(future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
      final again = _queuedTrigger;
      _queuedTrigger = null;
      if (again != null && _running) unawaited(sync(trigger: again));
    }));
    return future;
  }

  bool _stillFor(String? account) =>
      _running && account != null && ApiService.currentUserId == account;

  Future<SyncOutcome> _pass(String trigger) async {
    _lastTrigger = trigger;
    final account = ApiService.currentUserId;
    final syncId = _newSyncId();
    final attempt = _failures + 1;
    final received = <Map<String, dynamic>>[];
    var page = 1;
    String? after;
    _log('NOTIFICATION_SYNC_STARTED', 'trigger=$trigger attempt=$attempt sync_id=$syncId');
    try {
      final deviceId = await DeviceIdentity.id();
      if (!_stillFor(account)) return SyncOutcome.skipped;
      while (true) {
        final answer = await _fetch(deviceId,
            after: after, trigger: trigger, attempt: attempt, syncId: syncId, page: page);
        if (!_stillFor(account)) return SyncOutcome.skipped;
        if (answer.unsupported) {
          _supported = false;
          _unsupportedSince = DateTime.now();
          _failures = 0;
          _lastError = null;
          _log('NOTIFICATION_SYNC_UNSUPPORTED', 'status=${answer.status ?? '-'}');
          return SyncOutcome.unsupported;
        }
        if (!answer.ok) return _failed(trigger, answer.error ?? 'http_${answer.status}');
        _supported = true;
        final last = !answer.hasMore || page >= maxPagesPerPass;
        if (answer.events.isNotEmpty) {
          final kept = await NotificationEventStore.merge(account!, answer.events);
          if (!_stillFor(account)) return SyncOutcome.skipped;
          if (!kept.ok) {
            // Not saved, so not acknowledged: the page comes again.
            _log('NOTIFICATION_SYNC_STORE_FAILED', 'events=${answer.events.length}');
            return _failed(trigger, 'store_failed');
          }
          received.addAll(kept.added);
          for (final e in kept.added) {
            _log('NOTIFICATION_EVENT_RECEIVED', 'event=${e['id']} order=${e['order_id']} '
                'kind=${e['kind']} push_state=${e['push_state'] ?? '-'}');
          }
          final ack = await _acknowledge(deviceId,
              ids: [for (final e in answer.events) if (e['id'] is String) e['id'] as String],
              cursor: answer.pageCursor,
              syncId: syncId,
              finalPage: !answer.hasMore);
          if (!_stillFor(account)) return SyncOutcome.skipped;
          if (!ack.ok) return _failed(trigger, ack.error ?? 'ack_http_${ack.status}');
        }
        if (last) {
          if (answer.hasMore) _queuedTrigger ??= trigger;
          break;
        }
        after = answer.nextCursor;
        page++;
      }
    } catch (e) {
      return _failed(trigger, '${e.runtimeType}');
    } finally {
      // What was received is shown - or not - whether or not a later page
      // failed: the next pass will not hand it out as new again.
      if (received.isNotEmpty && _stillFor(account)) {
        try {
          await _show(received);
        } catch (e) {
          _log('NOTIFICATION_SHOW_FAILED', 'error=${e.runtimeType}');
        }
        onSynced?.call();
      }
    }
    _failures = 0;
    _lastError = null;
    _log('NOTIFICATION_SYNC_COMPLETED',
        'trigger=$trigger sync_id=$syncId pages=$page received=${received.length}');
    return SyncOutcome.completed;
  }

  /// Draws, once, the newest update of each order that nothing else will
  /// show - see the file's header for which those are.
  Future<void> _show(List<Map<String, dynamic>> updates) async {
    final prefs = await SharedPreferences.getInstance();
    try {
      // The FCM background isolate records the pushes Android drew, in its
      // own copy of the preferences.
      await prefs.reload();
    } catch (_) {}
    final now = DateTime.now().toUtc();
    final byOrder = <String, List<Map<String, dynamic>>>{};
    for (final u in updates) {
      final id = u['id'];
      final order = u['order_id'];
      if (id is! String || order is! String || order.isEmpty) continue;
      final why = _notShown(u, prefs, now);
      if (why != null) {
        _log('NOTIFICATION_EVENT_NOT_SHOWN', 'event=$id order=$order reason=$why');
        continue;
      }
      byOrder.putIfAbsent(order, () => []).add(u);
    }
    if (byOrder.isEmpty) return;
    // Newest order first; each order's newest update - the last of the
    // server's (created_at, id) order - is the one drawn.
    final orders = byOrder.entries.toList()
      ..sort((a, b) => _at(b.value.last).compareTo(_at(a.value.last)));
    var drawn = 0;
    for (final entry in orders) {
      if (drawn >= maxDrawnPerPass) {
        _log('NOTIFICATION_EVENT_NOT_SHOWN', 'order=${entry.key} reason=pass_limit');
        continue;
      }
      final newest = entry.value.last;
      // Recorded before it is drawn: a crash or a second pass in between
      // never draws it twice.
      await NotificationEventStore.markShown(
          prefs, [for (final u in entry.value) u['id'] as String]);
      await present(newest, silent: drawn > 0);
      drawn++;
      _log('NOTIFICATION_EVENT_SHOWN', 'event=${newest['id']} order=${entry.key} '
          'covers=${entry.value.length} silent=${drawn > 1}');
    }
  }

  /// Why an update is not drawn by the sync, or null when it is.
  String? _notShown(Map<String, dynamic> u, SharedPreferences prefs, DateTime now) {
    // The updates BROKA never pushes - preparing, a payment arrangement
    // chosen, an offer left to lapse (store_orders/service._record) - are
    // for the feed only. Recovering one is no reason to announce it.
    if (u['push_state'] == 'skipped') return 'in_app_only';
    if (u['read'] == true) return 'read';
    final at = DateTime.tryParse('${u['created_at'] ?? ''}');
    if (at == null || now.difference(at.toUtc()) > alertWindow) return 'too_old';
    if (NotificationEventStore.wasShown(prefs, u['id'] as String)) return 'shown_already';
    // Behind the user, a push that was accepted or is still being tried is
    // drawn by Android when it comes; in front, the app draws pushes itself
    // and looks at the same ledger first.
    final push = u['push_state'];
    if (!_appInForeground && (push == 'sent' || push == 'pending')) return 'push_on_its_way';
    return null;
  }

  /// An update's time, compared as an instant: the server writes whole
  /// seconds without a fraction, so the strings do not sort as times do.
  static DateTime _at(Map<String, dynamic> u) =>
      DateTime.tryParse('${u['created_at'] ?? ''}')?.toUtc() ??
      DateTime.fromMillisecondsSinceEpoch(0, isUtc: true);

  Future<_EventPage> _fetch(String deviceId,
      {String? after,
      required String trigger,
      required int attempt,
      required String syncId,
      required int page}) async {
    try {
      final body = await client.get('/notifications/sync', queryParams: {
        'device_id': deviceId,
        if (after != null) 'after': after,
        'limit': '$pageSize',
        'trigger': trigger,
        'attempt': '$attempt',
        'sync_id': syncId,
        'page': '$page',
      }, timeout: const Duration(seconds: 20));
      if (body is Map && body['events'] is List) {
        String? s(Object? v) => v is String && v.isNotEmpty ? v : null;
        return _EventPage(
          status: 200,
          events: (body['events'] as List)
              .whereType<Map>()
              .map((e) => Map<String, dynamic>.from(e))
              .toList(),
          hasMore: body['has_more'] == true && s(body['next_cursor']) != null,
          nextCursor: s(body['next_cursor']),
          pageCursor: s(body['page_cursor']),
        );
      }
      return const _EventPage(status: 200, error: 'not_a_sync_page');
    } on ApiException catch (e) {
      return _EventPage(status: e.statusCode, code: e.code);
    } catch (e) {
      return _EventPage(error: '${e.runtimeType}');
    }
  }

  Future<_EventPage> _acknowledge(String deviceId,
      {required List<String> ids,
      String? cursor,
      required String syncId,
      required bool finalPage}) async {
    try {
      await client.post('/notifications/sync/ack', {
        'device_id': deviceId,
        'event_ids': ids,
        if (cursor != null) 'cursor': cursor,
        'sync_id': syncId,
        if (finalPage) 'final': true,
      }, timeout: const Duration(seconds: 15));
      return const _EventPage(status: 200);
    } on ApiException catch (e) {
      return _EventPage(status: e.statusCode, code: e.code);
    } catch (e) {
      return _EventPage(error: '${e.runtimeType}');
    }
  }

  SyncOutcome _failed(String trigger, String reason) {
    _failures++;
    _lastError = reason.replaceAll(RegExp(r'[^A-Za-z0-9_.:\-]'), '');
    final delay = _scheduleRetry(trigger);
    _log('NOTIFICATION_SYNC_FAILED',
        'trigger=$trigger attempt=$_failures reason=$_lastError'
        ' retry_in_ms=${delay?.inMilliseconds ?? '-'}');
    return SyncOutcome.failed;
  }

  Duration? _scheduleRetry(String trigger) {
    if (!_running || !_appInForeground || _failures <= 0) return null;
    final delay = jittered(retryDelays[min(_failures - 1, retryDelays.length - 1)], _random);
    _retryTimer?.cancel();
    _retryTimer = Timer(delay, () {
      _retryTimer = null;
      unawaited(sync(trigger: trigger.startsWith('retry_') ? trigger : 'retry_$trigger'));
    });
    return delay;
  }

  String _newSyncId() =>
      '${DateTime.now().millisecondsSinceEpoch.toRadixString(36)}'
      '${_random.nextInt(1 << 32).toRadixString(36)}';

  static void _log(String event, String details) {
    debugPrint('[Sync] $event at=${DateTime.now().toUtc().toIso8601String()} $details');
  }

  /// Test seam: forget everything between tests.
  @visibleForTesting
  void reset() {
    stop();
    _inFlight = null;
    _lastTrigger = null;
    _appInForeground = true;
    onSynced = null;
    present = _draw;
    _client = null;
  }
}

/// One answer of GET /notifications/sync, or of its acknowledgement.
class _EventPage {
  const _EventPage({
    this.status,
    this.error,
    this.code,
    this.events = const [],
    this.hasMore = false,
    this.nextCursor,
    this.pageCursor,
  });

  final int? status;
  final String? error;
  final String? code;
  final List<Map<String, dynamic>> events;
  final bool hasMore;
  final String? nextCursor;
  final String? pageCursor;

  bool get ok => status == 200 && error == null;

  /// A server without the route, or with it but without the table yet.
  bool get unsupported =>
      status == 404 ||
      status == 405 ||
      (status == 503 && code == 'SYNC_NOT_READY') ||
      error == 'not_a_sync_page';
}
