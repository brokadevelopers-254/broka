// Automatic recovery when the network comes back (2026-12-16).
//
// Asked for: when a phone loses its connection and gets it back, BROKA
// recovers the messages and notification events it missed - by itself, with
// no screen refreshed or conversation reopened - without duplicates, without
// sending old notifications again, and without breaking the notifications
// that already work.
//
// The phone's side of backend/tests/test_device_sync.py: SyncCoordinator
// (when a sync runs: debounced, after the server answers, one at a time),
// MessageSyncService and NotificationEventSyncService (store, then
// acknowledge, with this install's id), the shown ledger the push handlers
// share, and the background job's run (BackgroundSync). The scenarios are
// the ones asked for - offline recovery, push then sync, repeated
// reconnection, a sync cut off half way, several devices, a shared phone
// changing accounts, existing behaviour - then the background job.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/background_sync.dart';
import 'package:broka/services/connectivity_monitor.dart';
import 'package:broka/services/device_identity.dart';
import 'package:broka/services/local_chat_store.dart';
import 'package:broka/services/message_sync_service.dart';
import 'package:broka/services/notification_event_store.dart';
import 'package:broka/services/notification_event_sync_service.dart';
import 'package:broka/services/notification_service.dart';
import 'package:broka/services/sync_coordinator.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object? body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

final _t0 = DateTime.now().toUtc().subtract(const Duration(minutes: 30));

String _iso(DateTime at) => '${at.toUtc().toIso8601String().replaceAll('Z', '')}Z';

/// One message as GET /negotiate/sync hands it out.
Map<String, dynamic> _message(String id, {String listing = 'listing-1', int minute = 0}) => {
      'id': id,
      'role': 'buyer',
      'content': 'Message $id',
      'via_ai': false,
      'msg_type': 'text',
      'created_at': _iso(_t0.add(Duration(minutes: minute))),
      'deleted': false,
      'listing_id': listing,
      'store_id': null,
      'buyer_id': 'buyer-1',
      'thread_type': 'listing',
      'my_role': 'seller',
      'room': 'direct',
      'delivery_status': 'PUSH_FAILED',
    };

/// One order update as GET /notifications/sync hands it out.
Map<String, dynamic> _update(String id, {
  String order = 'order-1',
  String kind = 'submitted',
  String pushState = 'no_device',
  bool read = false,
  int minute = 0,
  DateTime? at,
}) =>
    {
      'id': id,
      'type': 'store_order',
      'order_id': order,
      'kind': kind,
      'role': 'seller',
      'title': 'Update $id',
      'body': 'About $order',
      'created_at': _iso(at ?? _t0.add(Duration(minutes: minute))),
      'read': read,
      'push_state': pushState,
    };

Map<String, dynamic> _messagePage(List<Map<String, dynamic>> messages, {bool more = false}) => {
      'messages': messages,
      'has_more': more,
      'next_cursor': more ? 'next-${messages.last['id']}' : null,
      'page_cursor': messages.isEmpty ? null : 'end-${messages.last['id']}',
      'device_sync': true,
    };

Map<String, dynamic> _eventPage(List<Map<String, dynamic>> events, {bool more = false}) => {
      'events': events,
      'has_more': more,
      'next_cursor': more ? 'next-${events.last['id']}' : null,
      'page_cursor': events.isEmpty ? null : 'end-${events.last['id']}',
      'cursor': null,
    };

/// Stands in for Android's JobScheduler channel.
class _FakeScheduler extends BackgroundSyncScheduler {
  int scheduled = 0;
  int cancelled = 0;

  @override
  Future<bool> schedule() async {
    scheduled++;
    return true;
  }

  @override
  Future<void> cancel() async {
    cancelled++;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final shown = <Map<String, dynamic>>[];
  final requests = <http.Request>[];
  late Future<http.Response> Function(http.Request) route;
  final mock = MockClient((req) async {
    requests.add(req);
    return route(req);
  });
  final coordinator = SyncCoordinator.instance;
  final messages = MessageSyncService.instance;
  final events = NotificationEventSyncService.instance;
  final monitor = ConnectivityMonitor.instance;
  late _FakeScheduler scheduler;
  late ApiClient client;
  final printer = debugPrint;
  final saved = (
    debounce: SyncCoordinator.restoreDebounce,
    probes: SyncCoordinator.probeDelays,
    resumeGap: SyncCoordinator.resumeEventsGap,
    messageRetries: MessageSyncService.retryDelays,
    eventRetries: NotificationEventSyncService.retryDelays,
  );

  // What the server holds for this phone right now; each test fills them.
  var messagesWaiting = <Map<String, dynamic>>[];
  var updatesWaiting = <Map<String, dynamic>>[];
  // What Android shows in the shade (getActiveNotifications).
  var inTheShade = <Map<String, dynamic>>[];

  Future<T> withClient<T>(Future<T> Function() body) => http.runWithClient(body, () => mock);

  List<http.Request> to(String method, String path) =>
      requests.where((r) => r.method == method && r.url.path == path).toList();
  List<http.Request> healthChecks() => to('GET', '/health');
  List<http.Request> messageGets() => to('GET', '/negotiate/sync');
  List<http.Request> messageAcks() => to('POST', '/negotiate/sync/ack');
  List<http.Request> updateGets() => to('GET', '/notifications/sync');
  List<http.Request> updateAcks() => to('POST', '/notifications/sync/ack');
  Map<String, dynamic> bodyOf(http.Request r) => jsonDecode(r.body) as Map<String, dynamic>;
  List<String> storedIds(List<Map<String, dynamic>> rows) => [for (final r in rows) r['id'] as String];
  String? tagOf(Map<String, dynamic> call) =>
      (call['platformSpecifics'] as Map?)?['tag'] as String?;

  Future<void> until(bool Function() done, {Duration max = const Duration(seconds: 3)}) async {
    final end = DateTime.now().add(max);
    while (!done() && DateTime.now().isBefore(end)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  /// The server: a page of what is waiting, and acknowledgements that take
  /// what they name off it - as the backend does for this device.
  Future<http.Response> server(http.Request req) async {
    switch ((req.method, req.url.path)) {
      case ('GET', '/health'):
        return _json({'status': 'healthy'});
      case ('GET', '/negotiate/sync'):
        return _json(_messagePage(List.of(messagesWaiting)));
      case ('POST', '/negotiate/sync/ack'):
        final ids = (bodyOf(req)['message_ids'] as List).cast<String>();
        messagesWaiting = [for (final m in messagesWaiting) if (!ids.contains(m['id'])) m];
        return _json({'status': 'ok', 'delivered': ids, 'already_delivered': [], 'unknown': []});
      case ('GET', '/notifications/sync'):
        return _json(_eventPage(List.of(updatesWaiting)));
      case ('POST', '/notifications/sync/ack'):
        final ids = (bodyOf(req)['event_ids'] as List).cast<String>();
        updatesWaiting = [for (final u in updatesWaiting) if (!ids.contains(u['id'])) u];
        return _json({'status': 'ok', 'acknowledged': ids, 'unknown': [], 'cursor': null});
    }
    return _json({'detail': 'Not Found'}, 404);
  }

  setUpAll(() async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    messenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'), (call) async {
      if (call.method == 'initialize') return true;
      if (call.method == 'show') shown.add(Map<String, dynamic>.from(call.arguments as Map));
      if (call.method == 'getActiveNotifications') return inTheShade;
      return null;
    });
    await NotificationService.instance
        .initialize(navKey: GlobalKey<NavigatorState>(), requestPermission: false);
    debugDefaultTargetPlatformOverride = null;
  });

  setUp(() async {
    requests.clear();
    shown.clear();
    messagesWaiting = [];
    updatesWaiting = [];
    inTheShade = [];
    route = server;
    debugPrint = (String? message, {int? wrapWidth}) {};
    SharedPreferences.setMockInitialValues({});
    DeviceIdentity.reset();
    ApiService.currentUserId = 'seller-1';
    ApiService.allowSessionRenewal = true;
    SyncCoordinator.restoreDebounce = const Duration(milliseconds: 40);
    SyncCoordinator.probeDelays = const [Duration(milliseconds: 10)];
    // Retries left to the test: a timer firing between steps would muddle
    // what a step asked for.
    MessageSyncService.retryDelays = const [Duration(hours: 1)];
    NotificationEventSyncService.retryDelays = const [Duration(hours: 1)];
    client = ApiClient(client: mock);
    scheduler = _FakeScheduler();
    coordinator.reset();
    coordinator.scheduler = scheduler;
    coordinator.reachable = () => BackendReachability.check(client: client);
    // Every request in here goes to the stand-in server, never the network.
    BackgroundSync.reachable = () => BackendReachability.check(client: client);
    BackgroundSync.lookupPort = (name) => null;
    messages.reset();
    events.reset();
    events.client = client;
    messages.start();
    events.start();
    coordinator.start();
    monitor.stop();
    monitor.start(coordinator.onConnectivityRestored, onLost: coordinator.onConnectivityLost);
  });

  tearDown(() {
    monitor.stop();
    coordinator.reset();
    messages.reset();
    events.reset();
    ApiService.allowSessionRenewal = true;
    ApiService.currentUserId = null;
    SyncCoordinator.restoreDebounce = saved.debounce;
    SyncCoordinator.probeDelays = saved.probes;
    SyncCoordinator.resumeEventsGap = saved.resumeGap;
    MessageSyncService.retryDelays = saved.messageRetries;
    NotificationEventSyncService.retryDelays = saved.eventRetries;
    BackgroundSync.reachable = () => BackendReachability.check();
    BackgroundSync.lookupPort = (name) => null;
    debugPrint = printer;
  });

  /// The phone loses its network and gets it back.
  Future<void> offlineThenOnline() async {
    monitor.report('online');
    monitor.report('offline');
    monitor.report('online');
  }

  group('offline recovery', () {
    test('back online, every missed message and order update is on the phone, '
        'stored before it is acknowledged', () async {
      messagesWaiting = [
        _message('m1', minute: 1),
        _message('m2', listing: 'listing-2', minute: 2),
        _message('m3', minute: 3),
      ];
      updatesWaiting = [
        _update('u1', kind: 'submitted', minute: 4),
        _update('u2', kind: 'buyer_confirmed', minute: 5),
      ];
      final onPhoneAtAck = <String, List<String>>{};
      route = (req) async {
        if (req.url.path == '/negotiate/sync/ack') {
          onPhoneAtAck['messages'] = [
            ...storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')),
            ...storedIds(await LocalChatStore.load('direct_listing-2_buyer-1')),
          ];
        }
        if (req.url.path == '/notifications/sync/ack') {
          onPhoneAtAck['updates'] = storedIds(await NotificationEventStore.load('seller-1'));
        }
        return server(req);
      };

      await withClient(() async {
        await offlineThenOnline();
        await until(() => updateAcks().isNotEmpty);
      });

      // Nothing was asked before the server was seen to answer.
      expect(requests.first.url.path, '/health');
      expect(healthChecks(), hasLength(1));
      // The messages: in their conversations, in order, then acknowledged.
      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1', 'm3']);
      expect(storedIds(await LocalChatStore.load('direct_listing-2_buyer-1')), ['m2']);
      expect(onPhoneAtAck['messages'], containsAll(['m1', 'm2', 'm3']));
      expect(messageGets().single.url.queryParameters['trigger'], 'connectivity_restored');
      // The order updates: kept for this account, then acknowledged.
      expect(storedIds(await NotificationEventStore.load('seller-1')), ['u1', 'u2']);
      expect(onPhoneAtAck['updates'], ['u1', 'u2']);
      // One notification for the order: its newest update, under the push's
      // own tag and tap.
      expect(shown, hasLength(1));
      expect(shown.single['title'], 'Update u2');
      expect(tagOf(shown.single), 'store_order:order-1');
      expect(jsonDecode(shown.single['payload'] as String),
          {'type': 'store_order', 'order_id': 'order-1'});
    });

    test('the phone names itself, and a page is acknowledged with its end', () async {
      messagesWaiting = [_message('m1')];
      updatesWaiting = [_update('u1')];

      await withClient(() => coordinator.request('app_start'));

      final device = await DeviceIdentity.id();
      expect(device, matches(RegExp(r'^[0-9a-f]{32}$')));
      expect(messageGets().single.url.queryParameters['device_id'], device);
      expect(bodyOf(messageAcks().single), containsPair('device_id', device));
      expect(bodyOf(messageAcks().single), containsPair('cursor', 'end-m1'));
      expect(updateGets().single.url.queryParameters['device_id'], device);
      expect(bodyOf(updateAcks().single), containsPair('cursor', 'end-u1'));
      expect(bodyOf(updateAcks().single)['event_ids'], ['u1']);
    });

    test('a server that does not answer yet is asked again, waiting longer each time, '
        'and only then synced', () async {
      SyncCoordinator.probeDelays = const [
        Duration(milliseconds: 10),
        Duration(milliseconds: 20),
        Duration(milliseconds: 40),
      ];
      var down = 2;
      route = (req) async {
        if (req.url.path == '/health' && down > 0) {
          down--;
          throw const SocketException('no route to host');
        }
        return server(req);
      };
      messagesWaiting = [_message('m1')];

      await withClient(() async {
        await offlineThenOnline();
        await until(() => messageAcks().isNotEmpty);
      });

      expect(healthChecks(), hasLength(3));
      final firstSync = requests.indexWhere((r) => r.url.path == '/negotiate/sync');
      final lastProbe = requests.lastIndexWhere((r) => r.url.path == '/health');
      expect(firstSync, greaterThan(lastProbe), reason: 'no sync against a server not answering');
      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1']);
    });
  });

  group('one record, one alert', () {
    test('an order update Android drew from its push is kept once and not drawn again', () async {
      // The push arrived with the app in the background: Android drew it,
      // and the background handler recorded it.
      await NotificationService.handleBackgroundMessage({
        'type': 'store_order', 'order_id': 'order-1', 'notification_id': 'u1',
        'title': 'Update u1', 'body': 'About order-1',
      });
      expect(shown, isEmpty, reason: 'Android draws it, not the app');
      updatesWaiting = [_update('u1', pushState: 'sent')];
      // The server does not take it off: it is handed out a second time.
      route = (req) async => req.url.path == '/notifications/sync/ack'
          ? _json({'status': 'ok', 'acknowledged': ['u1'], 'unknown': []})
          : await server(req);

      await withClient(() async {
        await coordinator.request('resume');
        await coordinator.request('connectivity_restored'); // handed out again
      });

      expect(storedIds(await NotificationEventStore.load('seller-1')), ['u1']);
      expect(shown, isEmpty, reason: 'the push already showed it');
      expect(updateAcks(), hasLength(2), reason: 'acknowledged each time it is handed out');
    });

    test('an update the sync drew is not drawn again when its push arrives in front', () async {
      updatesWaiting = [_update('u7', order: 'order-7', pushState: 'sent')];
      await withClient(() => coordinator.request('app_start'));
      expect(shown, hasLength(1));

      await NotificationService.instance.handleForegroundFcmMessage({
        'type': 'store_order', 'order_id': 'order-7', 'notification_id': 'u7',
        'title': 'Update u7', 'body': 'About order-7',
      });
      expect(shown, hasLength(1), reason: 'the late push is the same update');

      // A newer update to the same order is news.
      await NotificationService.instance.handleForegroundFcmMessage({
        'type': 'store_order', 'order_id': 'order-7', 'notification_id': 'u8',
        'title': 'Update u8', 'body': 'Dispatched',
      });
      expect(shown, hasLength(2));
      expect(tagOf(shown.last), 'store_order:order-7');
    });

    test('a message already on the phone - by push, or the open chat - is kept once', () async {
      await LocalChatStore.mergeMessages('direct_listing-1_buyer-1', [
        {..._message('m1')}..removeWhere((k, _) => k == 'room' || k == 'my_role'),
      ]);
      messagesWaiting = [_message('m1'), _message('m2', minute: 1)];

      await withClient(() => coordinator.request('resume'));

      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1', 'm2']);
      expect(bodyOf(messageAcks().single)['message_ids'], ['m1', 'm2']);
    });
  });

  group('repeated reconnection', () {
    test('a network that flaps is one check of the server and one sync', () async {
      messagesWaiting = [_message('m1')];
      updatesWaiting = [_update('u1')];

      await withClient(() async {
        monitor.report('online');
        for (var i = 0; i < 5; i++) {
          monitor.report('offline');
          monitor.report('online');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        await until(() => updateAcks().isNotEmpty);
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });

      expect(healthChecks(), hasLength(1));
      expect(messageGets(), hasLength(1));
      expect(updateGets(), hasLength(1));

      // Gone again, back again, and once more: each is one more pass, and
      // nothing on the phone is kept twice.
      for (var round = 0; round < 2; round++) {
        updatesWaiting = [_update('u1'), _update('u${round + 2}', order: 'order-${round + 2}')];
        messagesWaiting = [_message('m1'), _message('m${round + 2}', minute: round + 1)];
        await withClient(() async {
          await offlineThenOnline();
          await until(() => updateGets().length == round + 2 && updateAcks().length == round + 2);
        });
      }
      expect(healthChecks(), hasLength(3));
      expect(storedIds(await NotificationEventStore.load('seller-1')), ['u1', 'u2', 'u3']);
      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1', 'm2', 'm3']);
      expect(shown.map(tagOf).toList(),
          ['store_order:order-1', 'store_order:order-2', 'store_order:order-3'],
          reason: 'each order announced once');
    });

    test('asking during a pass runs one more after it, never two at once', () async {
      final gate = Completer<void>();
      var inFlight = 0;
      var most = 0;
      route = (req) async {
        if (req.method == 'GET') {
          inFlight++;
          most = inFlight > most ? inFlight : most;
          if (!gate.isCompleted && messageGets().length == 1) await gate.future;
          inFlight--;
        }
        return server(req);
      };

      await withClient(() async {
        final a = coordinator.request('app_start');
        final b = coordinator.request('network_back');
        final c = coordinator.request('resume');
        gate.complete();
        await Future.wait([a, b, c]);
        await until(() => updateGets().length == 2);
      });

      expect(most, 1);
      expect(messageGets(), hasLength(2), reason: 'three asks are one pass and one more');
      expect(messageGets().last.url.queryParameters['trigger'], 'network_back');
      expect(updateGets(), hasLength(2));
    });

    test('a resume right after a sync does not sync the order updates again', () async {
      await withClient(() async {
        await coordinator.request('app_start');
        // A permission dialog, a call, the share sheet: each is a resume.
        await coordinator.request('resume');
        await coordinator.request('resume');
      });
      expect(messageGets(), hasLength(3), reason: 'the messages, every time, as before');
      expect(updateGets(), hasLength(1));

      SyncCoordinator.resumeEventsGap = Duration.zero;
      await withClient(() => coordinator.request('resume'));
      expect(updateGets(), hasLength(2));
      // The network back always syncs them.
      SyncCoordinator.resumeEventsGap = const Duration(hours: 1);
      await withClient(() => coordinator.request('connectivity_restored'));
      expect(updateGets(), hasLength(3));
    });
  });

  group('a sync cut off half way', () {
    test('what arrived is kept and shown; the rest comes on the next pass', () async {
      var cutOff = true;
      route = (req) async {
        if (req.url.path == '/notifications/sync') {
          if (req.url.queryParameters['after'] == null) {
            return _json(_eventPage(
                [_update('u1', order: 'order-1'), _update('u2', order: 'order-2', minute: 1)],
                more: true));
          }
          if (cutOff) throw const SocketException('connection reset');
          return _json(_eventPage([_update('u3', order: 'order-3', minute: 2)]));
        }
        if (req.url.path == '/notifications/sync/ack') {
          return _json({'status': 'ok', 'acknowledged': bodyOf(req)['event_ids'], 'unknown': []});
        }
        return server(req);
      };

      final first = await withClient(() => events.sync(trigger: 'connectivity_restored'));
      expect(first, SyncOutcome.failed);
      expect(events.retryScheduled, isTrue);
      expect(storedIds(await NotificationEventStore.load('seller-1')), ['u1', 'u2']);
      expect(updateAcks(), hasLength(1));
      expect(bodyOf(updateAcks().single)['cursor'], 'end-u2');
      expect(shown.map(tagOf).toSet(), {'store_order:order-1', 'store_order:order-2'});

      cutOff = false;
      final second = await withClient(() => events.sync(trigger: 'retry_connectivity_restored'));
      expect(second, SyncOutcome.completed);
      expect(storedIds(await NotificationEventStore.load('seller-1')), ['u1', 'u2', 'u3']);
      expect(shown, hasLength(3), reason: 'nothing drawn twice');
    });

    test('messages stored but not acknowledged come again, and are kept once', () async {
      messagesWaiting = [_message('m1'), _message('m2', minute: 1)];
      var acksLost = true;
      route = (req) async {
        if (req.url.path == '/negotiate/sync/ack' && acksLost) {
          throw const SocketException('connection reset');
        }
        return server(req);
      };

      expect(await withClient(() => messages.sync(trigger: 'resume')), SyncOutcome.failed);
      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1', 'm2']);
      acksLost = false;
      expect(await withClient(() => messages.sync(trigger: 'retry_resume')), SyncOutcome.completed);
      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1', 'm2']);
      expect(messagesWaiting, isEmpty);
    });
  });

  group('several devices', () {
    test('each install has its own name, kept for the life of the install', () async {
      final first = await DeviceIdentity.id();
      DeviceIdentity.reset(); // the app restarted
      expect(await DeviceIdentity.id(), first);

      SharedPreferences.setMockInitialValues({}); // another phone
      DeviceIdentity.reset();
      final second = await DeviceIdentity.id();
      expect(second, isNot(first));
      expect(second, matches(RegExp(r'^[0-9a-f]{32}$')));
    });
  });

  group('a shared phone changing accounts', () {
    test('a sync in flight when the account changes keeps, acknowledges and shows '
        'nothing for the next one', () async {
      route = (req) async {
        if (req.url.path == '/notifications/sync') {
          ApiService.currentUserId = 'buyer-2'; // signed out, someone else in
          return _json(_eventPage([_update('u1')]));
        }
        if (req.url.path == '/negotiate/sync') {
          ApiService.currentUserId = 'buyer-2';
          return _json(_messagePage([_message('m1')]));
        }
        return server(req);
      };

      expect(await withClient(() => events.sync(trigger: 'resume')), SyncOutcome.skipped);
      ApiService.currentUserId = 'seller-1';
      expect(await withClient(() => messages.sync(trigger: 'resume')), SyncOutcome.skipped);

      expect(updateAcks(), isEmpty);
      expect(messageAcks(), isEmpty);
      expect(await NotificationEventStore.load('seller-1'), isEmpty);
      expect(await NotificationEventStore.load('buyer-2'), isEmpty);
      expect(await LocalChatStore.load('direct_listing-1_buyer-1'), isEmpty);
      expect(shown, isEmpty);
    });

    test("each account's copy is its own, and signing out forgets it", () async {
      await NotificationEventStore.merge('seller-1', [_update('u1')]);
      expect(await NotificationEventStore.load('buyer-2'), isEmpty);

      ApiService.currentUserId = 'seller-1';
      await ApiService.clearSession();
      expect(await NotificationEventStore.load('seller-1'), isEmpty);
    });

    test('signing out stops every timer and the background job', () async {
      coordinator.appInForeground = false;
      coordinator.onConnectivityLost();
      expect(scheduler.scheduled, 1);
      coordinator.onConnectivityRestored();
      expect(coordinator.debouncing, isTrue);

      coordinator.stop();
      expect(coordinator.debouncing, isFalse);
      expect(coordinator.probeScheduled, isFalse);
      expect(scheduler.cancelled, 1);
      await Future<void>.delayed(const Duration(milliseconds: 80));
      expect(requests, isEmpty, reason: 'nothing runs for an account that signed out');
    });
  });

  group('existing notifications, as they were', () {
    test('an order push in front from an older server, without an update id, is drawn', () async {
      await NotificationService.instance.handleForegroundFcmMessage({
        'type': 'store_order', 'order_id': 'order-9', 'status': 'submitted',
        'event': 'submitted', 'role': 'seller', 'screen': 'store_order',
        'title': 'New order', 'body': 'BK-9',
      });
      await NotificationService.instance.handleForegroundFcmMessage({
        'type': 'store_order', 'order_id': 'order-9', 'title': 'New order', 'body': 'BK-9',
      });
      expect(shown, hasLength(2), reason: 'as before: nothing to tell one from another');
      expect(tagOf(shown.first), 'store_order:order-9');
      expect((shown.first['platformSpecifics'] as Map)['silent'], isFalse);
    });

    test('in front, an order push is also stored and acknowledged at once', () async {
      var pushed = 0;
      NotificationService.instance.onStoreOrderPush = () => pushed++;
      await NotificationService.instance.handleForegroundFcmMessage({
        'type': 'store_order', 'order_id': 'order-3', 'notification_id': 'u3',
      });
      NotificationService.instance.onStoreOrderPush = null;
      expect(pushed, 1);
    });

    test('updates read elsewhere, a day old, feed-only, or with a push on its way behind '
        'the user are kept and not drawn', () async {
      final now = DateTime.now().toUtc();
      updatesWaiting = [
        _update('r1', order: 'order-r', read: true, at: now),
        _update('o1', order: 'order-o', at: now.subtract(const Duration(hours: 30))),
        _update('s1', order: 'order-s', kind: 'preparing', pushState: 'skipped', at: now),
        _update('p1', order: 'order-p', pushState: 'sent', at: now),
        _update('q1', order: 'order-q', pushState: 'pending', at: now),
        _update('n1', order: 'order-n', pushState: 'no_device', at: now),
      ];
      coordinator.appInForeground = false;

      await withClient(() => events.sync(trigger: 'connectivity_restored'));

      expect(storedIds(await NotificationEventStore.load('seller-1')),
          containsAll(['r1', 'o1', 's1', 'p1', 'q1', 'n1']));
      expect(shown.map(tagOf).toList(), ['store_order:order-n']);
    });

    test('in front too, an update BROKA only ever puts in the feed is not announced', () async {
      final now = DateTime.now().toUtc();
      updatesWaiting = [
        _update('s1', order: 'order-s', kind: 'preparing', pushState: 'skipped', at: now),
        _update('s2', order: 'order-t', kind: 'buyer_chose_arrangement', pushState: 'skipped',
            at: now),
      ];
      await withClient(() => coordinator.request('resume'));
      expect(storedIds(await NotificationEventStore.load('seller-1')), ['s1', 's2']);
      expect(shown, isEmpty);
    });

    test("an order Android already shows from a push no handler recorded is redrawn "
        "quietly, under the same tag", () async {
      inTheShade = [
        {'id': 0, 'tag': 'store_order:order-z', 'channelId': 'broka_updates',
          'title': 'Update z1', 'body': 'About order-z'},
      ];
      updatesWaiting = [_update('z1', order: 'order-z', pushState: 'sent')];
      await withClient(() => coordinator.request('app_start'));
      expect(shown, hasLength(1));
      expect(tagOf(shown.single), 'store_order:order-z');
      expect((shown.single['platformSpecifics'] as Map)['silent'], isTrue);
    });

    test('a server without the order-update sync is left alone for a while', () async {
      route = (req) async => req.url.path == '/notifications/sync'
          ? http.Response('{"detail":"Not Found"}', 404)
          : await server(req);
      expect(await withClient(() => events.sync(trigger: 'app_start')), SyncOutcome.unsupported);
      expect(await withClient(() => events.sync(trigger: 'resume')), SyncOutcome.unsupported);
      expect(updateGets(), hasLength(1));
      expect(events.retryScheduled, isFalse);
    });

    test('only the catch-ups run the order updates; a push or an open chat syncs messages',
        () async {
      await withClient(() async {
        await coordinator.request('push');
        await coordinator.request('open_conversation');
      });
      expect(messageGets(), hasLength(2));
      expect(updateGets(), isEmpty);
    });

    test('whether the server answers: any answer under 500 is an answer', () async {
      Future<bool> answers(http.Response Function() response) {
        final c = ApiClient(client: MockClient((_) async => response()));
        return BackendReachability.check(client: c);
      }

      expect(await answers(() => _json({'status': 'healthy'})), isTrue);
      expect(await answers(() => _json({'detail': 'Not Found'}, 404)), isTrue);
      expect(await answers(() => _json({'detail': 'down'}, 503)), isFalse);
      expect(
          await BackendReachability.check(
              client: ApiClient(client: MockClient((_) async => throw const SocketException('x')))),
          isFalse);
    });
  });

  group('the background job', () {
    test('behind the user with no network it is scheduled; back in front, cancelled', () async {
      coordinator.onConnectivityLost();
      expect(scheduler.scheduled, 0, reason: 'in front, the coordinator syncs itself');
      coordinator.appInForeground = false;
      expect(scheduler.scheduled, 1);
      coordinator.appInForeground = true;
      expect(scheduler.cancelled, 1);
      coordinator.appInForeground = false;
      coordinator.onConnectivityLost();
      expect(scheduler.scheduled, 3);
    });

    test('behind the user, a server that keeps not answering is left to the job', () async {
      route = (req) async {
        if (req.url.path == '/health') throw const SocketException('unreachable');
        return server(req);
      };
      coordinator.appInForeground = false;
      final before = scheduler.scheduled;
      await withClient(() async {
        await offlineThenOnline();
        await until(() => healthChecks().length >= SyncCoordinator.backgroundProbes);
        await Future<void>.delayed(const Duration(milliseconds: 60));
      });
      expect(healthChecks(), hasLength(SyncCoordinator.backgroundProbes));
      expect(coordinator.probeScheduled, isFalse);
      expect(scheduler.scheduled, greaterThan(before));
      expect(messageGets(), isEmpty);
    });

    test('with the app running, the job hands its sync to the app', () async {
      final asked = <String>[];
      messagesWaiting = [_message('m1')];

      final result = await withClient(() async {
        // The app's isolate, as listenForBackgroundJobs sets it up.
        final app = ReceivePort();
        app.listen((message) async {
          if (message is SendPort) {
            asked.add('sync');
            message.send(await coordinator.runForBackgroundJob());
          }
        });
        BackgroundSync.lookupPort = (name) =>
            name == SyncCoordinator.mainPortName ? app.sendPort : null;
        try {
          return await BackgroundSync.run();
        } finally {
          app.close();
        }
      });

      expect(result, BackgroundSyncResult.synced);
      expect(asked, ['sync']);
      expect(messageGets().single.url.queryParameters['trigger'], 'background_job');
      expect(updateGets(), hasLength(1));
    });

    test('alone and signed out, it does nothing', () async {
      SharedPreferences.setMockInitialValues({});
      expect(await withClient(() => BackgroundSync.run()), BackgroundSyncResult.skipped);
      expect(requests, isEmpty);
    });

    test('alone, it syncs with the saved session and never renews it', () async {
      SharedPreferences.setMockInitialValues({
        'auth_token': 'expired-access-token',
        'user_id': 'seller-1',
        'refresh_token': 'refresh-token',
      });
      route = (req) async {
        if (req.url.path == '/negotiate/sync') return _json({'detail': 'expired'}, 401);
        return server(req);
      };

      final result = await withClient(() => BackgroundSync.run());

      expect(messageGets(), hasLength(1), reason: 'it did try, with the session it had');
      expect(result, BackgroundSyncResult.skipped,
          reason: 'an expired session is the app\'s to renew, and not tried again from here');
      expect(to('POST', '/auth/token/refresh'), isEmpty);
      expect(ApiService.currentUserId, 'seller-1', reason: 'nothing signed out from here');
    });

    test('alone, it shows the order update no push will bring, and leaves the rest to Android',
        () async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1'});
      final now = DateTime.now().toUtc();
      updatesWaiting = [
        _update('a1', order: 'order-a', pushState: 'no_device', at: now),
        _update('b1', order: 'order-b', pushState: 'sent', at: now),
      ];
      messagesWaiting = [_message('m1')];

      final result = await withClient(() => BackgroundSync.run());

      expect(result, BackgroundSyncResult.synced);
      expect(storedIds(await LocalChatStore.load('direct_listing-1_buyer-1')), ['m1']);
      expect(shown.map(tagOf).toList(), ['store_order:order-a']);
    });

    test('alone, with the server not answering, it asks to be tried again later', () async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1'});
      BackgroundSync.reachable = () async => false;
      expect(await withClient(() => BackgroundSync.run()), BackgroundSyncResult.retry);
      expect(messageGets(), isEmpty);
    });
  });
}
