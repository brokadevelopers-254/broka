// BROKA - Sync Coordinator
//
// When the offline sync runs, and that it runs once at a time.
//
// The sync has two halves: the messages (MessageSyncService, GET
// /negotiate/sync) and the order updates (NotificationEventSyncService, GET
// /notifications/sync). Both keep each record once by its id, store before
// they acknowledge, and run one pass at a time. This decides when they run:
//
//   * The app starts or someone signs in (GlobalPollerService.start), the
//     app comes back to the front (catchUp), and the Inbox sweep reaches the
//     server again after failing ("network_back").
//   * The network comes back (ConnectivityMonitor). Android's "online" says
//     the phone has a network, not that BROKA's server answers - a captive
//     portal, a bundle that ran out, a tower still handing over - so first:
//       - the change must hold for [restoreDebounce]; a network that flaps
//         off and on in that time starts the wait again, and a run of
//         changes is one sync, not one each;
//       - GET /health must answer; if it does not, it is asked again after
//         2, 4, 8, 16, 32 seconds, 1 minute, then every 2 (each ±20%, so
//         phones that lost the same tower do not come back in step).
//   * Android's network-constrained background job (BackgroundSyncJobService
//     .kt, JobScheduler) when the app is behind the user: scheduled when the
//     network is lost with the app in the background, when the app goes to
//     the background with no network, or after [backgroundProbes] failed
//     probes there. Android runs it once a network is back - in a Doze
//     maintenance window, within the app's standby bucket - and it hands the
//     sync to this isolate when the app is running (the "background_job"
//     trigger), or runs it in its own (BackgroundSync) when it is not.
//     Nothing polls: with no network nothing runs, and back in front the
//     job is cancelled.
//
// Other triggers - a message push, a conversation opening, the Inbox showing
// news - run only the messages' half, straight from where they happen, as
// before.

import 'dart:async';
import 'dart:isolate';
import 'dart:math';
import 'dart:ui' show IsolateNameServer;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/network/api_client.dart';
import '../core/network/poll_pacing.dart' show jittered;
import 'api_service.dart';
import 'message_sync_service.dart';
import 'notification_event_sync_service.dart';

typedef SyncStep = Future<SyncOutcome> Function(String trigger);

class SyncCoordinator {
  SyncCoordinator._();
  static final SyncCoordinator instance = SyncCoordinator._();

  /// The app's own isolate, for a background job to hand its sync to.
  static const String mainPortName = 'broka_sync_main';

  /// Held by a background job's isolate while it syncs (BackgroundSync).
  static const String backgroundPortName = 'broka_sync_background';

  /// The triggers that bring a phone back up to date: both halves run. The
  /// rest run only the messages' half.
  static const Set<String> catchUpTriggers = {
    'app_start', 'resume', 'connectivity_restored', 'network_back', 'background_job',
  };

  // Collaborators; tests stand in for them.
  SyncStep syncMessages = (t) => MessageSyncService.instance.sync(trigger: t);
  SyncStep syncEvents = (t) => NotificationEventSyncService.instance.sync(trigger: t);
  Future<bool> Function() reachable = () => BackendReachability.check();
  BackgroundSyncScheduler scheduler = BackgroundSyncScheduler();

  /// Called once a network that came back reaches the server - after the
  /// debounce, with the sync: GlobalPollerService points it at its sweep,
  /// so the Inbox catches up on the same beat instead of on every flap.
  VoidCallback? onBackendReachable;

  /// How long a network that came back must stay up before the sync runs.
  @visibleForTesting
  static Duration restoreDebounce = const Duration(seconds: 2);

  /// Waits between probes of a server that does not answer yet; the last
  /// repeats.
  @visibleForTesting
  static List<Duration> probeDelays = const [
    Duration(seconds: 2),
    Duration(seconds: 4),
    Duration(seconds: 8),
    Duration(seconds: 16),
    Duration(seconds: 32),
    Duration(minutes: 1),
    Duration(minutes: 2),
  ];

  /// With the app behind the user, failed probes before the background job
  /// takes over: a timer in a backgrounded app is one Android may not run.
  @visibleForTesting
  static int backgroundProbes = 3;

  /// How long the app waits, starting, for a background job's sync of this
  /// same account to finish before running its own.
  @visibleForTesting
  static Duration backgroundRunWait = const Duration(seconds: 15);

  /// A resume this soon after the order updates were last synced does not
  /// sync them again. A resume is also what follows a permission dialog, a
  /// call or the share sheet (the orders popup keeps the same 30 seconds,
  /// NotificationService.orderPopupCooldown); an update in between comes by
  /// its push. The messages' half runs on every resume, as before.
  @visibleForTesting
  static Duration resumeEventsGap = const Duration(seconds: 30);

  bool _running = false;
  bool get isRunning => _running;
  bool _appInForeground = true;
  bool _offline = false;
  Timer? _debounce;
  Timer? _probeTimer;
  int _probeFailures = 0;
  Future<void>? _inFlight;
  String? _queued;
  bool _lastRunFailed = false;
  DateTime? _eventsSyncedAt;
  Random _random = Random();
  ReceivePort? _jobPort;

  @visibleForTesting
  set random(Random value) => _random = value;
  @visibleForTesting
  bool get debouncing => _debounce != null;
  @visibleForTesting
  bool get probeScheduled => _probeTimer != null;
  @visibleForTesting
  int get probeFailures => _probeFailures;

  /// Whether the network was last reported gone.
  bool get offline => _offline;

  /// Signed in: the triggers may run syncs.
  void start() {
    _running = true;
    _probeFailures = 0;
  }

  /// Signed out: no timer is left, and no background job.
  void stop() {
    _running = false;
    _debounce?.cancel();
    _debounce = null;
    _probeTimer?.cancel();
    _probeTimer = null;
    _probeFailures = 0;
    _queued = null;
    _offline = false;
    _eventsSyncedAt = null;
    unawaited(scheduler.cancel());
  }

  bool get appInForeground => _appInForeground;
  set appInForeground(bool value) {
    final was = _appInForeground;
    _appInForeground = value;
    NotificationEventSyncService.instance.appInForeground = value;
    if (!_running || value == was) return;
    if (value) {
      // In front: the resume sync covers it.
      unawaited(scheduler.cancel());
    } else if (_offline || _probeFailures > 0) {
      // Behind the user with no way to the server yet: Android runs the
      // job once there is a network again.
      unawaited(scheduler.schedule());
    }
  }

  /// One catch-up: the messages, then - for [catchUpTriggers] - the order
  /// updates. Asking during one runs one more after it, for what arrived
  /// meanwhile. Each half checks for itself that someone is signed in.
  Future<void> request(String trigger) {
    if (ApiService.currentUserId == null) return Future.value();
    final running = _inFlight;
    if (running != null) {
      _queued ??= trigger;
      return running;
    }
    final future = _run(trigger);
    _inFlight = future;
    unawaited(future.whenComplete(() {
      if (identical(_inFlight, future)) _inFlight = null;
      final again = _queued;
      _queued = null;
      if (again != null) unawaited(request(again));
    }));
    return future;
  }

  Future<void> _run(String trigger) async {
    await _waitForBackgroundRun();
    var failed = false;
    try {
      failed = await syncMessages(trigger) == SyncOutcome.failed;
    } catch (_) {
      failed = true;
    }
    final last = _eventsSyncedAt;
    final justSynced = trigger == 'resume' &&
        last != null &&
        DateTime.now().difference(last) < resumeEventsGap;
    if (catchUpTriggers.contains(trigger) && !justSynced) {
      try {
        final outcome = await syncEvents(trigger);
        if (outcome == SyncOutcome.completed) _eventsSyncedAt = DateTime.now();
        failed = outcome == SyncOutcome.failed || failed;
      } catch (_) {
        failed = true;
      }
    }
    _lastRunFailed = failed;
    // A sync that failed behind the user is not retried by timers there
    // (they only retry in front); the job runs it when it can.
    if (failed && _running && !_appInForeground) unawaited(scheduler.schedule());
  }

  /// A background job may be syncing this account in its own isolate as the
  /// app starts. Two passes at once would each rewrite the same
  /// conversations' copies on the phone from what they had read, so the
  /// app waits for the job's (a few seconds at most), then reads the
  /// preferences it wrote.
  Future<void> _waitForBackgroundRun() async {
    if (_lookup(backgroundPortName) == null) return;
    _log('BACKGROUND_SYNC_RUNNING', 'waiting_ms=${backgroundRunWait.inMilliseconds}');
    final deadline = DateTime.now().add(backgroundRunWait);
    while (_lookup(backgroundPortName) != null && DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(const Duration(milliseconds: 300));
    }
    try {
      await (await SharedPreferences.getInstance()).reload();
    } catch (_) {}
  }

  static SendPort? _lookup(String name) {
    try {
      return IsolateNameServer.lookupPortByName(name);
    } catch (_) {
      return null;
    }
  }

  // ── The network ─────────────────────────────────────────────────────────

  /// ConnectivityMonitor: the network is gone.
  void onConnectivityLost() {
    _offline = true;
    _debounce?.cancel();
    _debounce = null;
    _probeTimer?.cancel();
    _probeTimer = null;
    _probeFailures = 0;
    if (_running && !_appInForeground) unawaited(scheduler.schedule());
  }

  /// ConnectivityMonitor: the network is back. The sync follows once it has
  /// held for [restoreDebounce] and the server answers.
  void onConnectivityRestored() {
    _offline = false;
    if (!_running) return;
    _debounce?.cancel();
    _probeTimer?.cancel();
    _probeTimer = null;
    _probeFailures = 0;
    _debounce = Timer(restoreDebounce, () {
      _debounce = null;
      unawaited(_probeThenSync());
    });
  }

  Future<void> _probeThenSync() async {
    if (!_running || _offline || ApiService.currentUserId == null) return;
    bool ok;
    try {
      ok = await reachable();
    } catch (_) {
      ok = false;
    }
    if (!_running || _offline) return;
    if (ok) {
      _probeFailures = 0;
      _log('BACKEND_REACHABLE', 'trigger=connectivity_restored');
      // Syncing now: a job left for later would only repeat it.
      unawaited(scheduler.cancel());
      onBackendReachable?.call();
      await request('connectivity_restored');
      return;
    }
    _probeFailures++;
    if (!_appInForeground && _probeFailures >= backgroundProbes) {
      _log('BACKEND_UNREACHABLE', 'attempt=$_probeFailures next=background_job');
      unawaited(scheduler.schedule());
      return;
    }
    final delay =
        jittered(probeDelays[min(_probeFailures - 1, probeDelays.length - 1)], _random);
    _log('BACKEND_UNREACHABLE', 'attempt=$_probeFailures retry_in_ms=${delay.inMilliseconds}');
    _probeTimer = Timer(delay, () {
      _probeTimer = null;
      unawaited(_probeThenSync());
    });
  }

  // ── The background job ──────────────────────────────────────────────────

  /// Main isolate only (main.dart): a background job that finds the app
  /// running hands its sync here, where the session can be renewed, and
  /// waits for the answer. Not for any other isolate - one that claimed the
  /// name would be handed syncs it cannot renew a session for.
  void listenForBackgroundJobs() {
    if (_jobPort != null) return;
    final port = ReceivePort();
    try {
      // A previous main isolate (a hot restart, an engine Android tore
      // down) can leave its dead port registered.
      IsolateNameServer.removePortNameMapping(mainPortName);
      IsolateNameServer.registerPortWithName(port.sendPort, mainPortName);
    } catch (_) {
      port.close();
      return;
    }
    port.listen((message) async {
      if (message is! SendPort) return;
      message.send(await runForBackgroundJob());
    });
    _jobPort = port;
  }

  /// What a background job handed over: 'synced', 'failed' (the job asks
  /// Android to try again later) or 'skipped' (nobody signed in).
  @visibleForTesting
  Future<String> runForBackgroundJob() async {
    if (!_running || ApiService.currentUserId == null) return 'skipped';
    try {
      await request('background_job');
    } catch (_) {
      return 'failed';
    }
    return _lastRunFailed ? 'failed' : 'synced';
  }

  static void _log(String event, String details) {
    debugPrint('[Sync] $event at=${DateTime.now().toUtc().toIso8601String()} $details');
  }

  /// Test seam.
  @visibleForTesting
  void reset() {
    stop();
    _inFlight = null;
    _appInForeground = true;
    _lastRunFailed = false;
    onBackendReachable = null;
    syncMessages = (t) => MessageSyncService.instance.sync(trigger: t);
    syncEvents = (t) => NotificationEventSyncService.instance.sync(trigger: t);
    reachable = () => BackendReachability.check();
    scheduler = BackgroundSyncScheduler();
  }
}

/// Whether BROKA's server answers at all: GET /health, which needs no
/// session and touches no database. Any answer below 500 is the server
/// answering; no answer, or 5xx from whatever stands in front of it during
/// a deploy, is not.
class BackendReachability {
  static Future<bool> check({ApiClient? client, Duration timeout = const Duration(seconds: 5)}) async {
    try {
      await (client ?? apiClient).get('/health', timeout: timeout);
      return true;
    } on ApiException catch (e) {
      return e.statusCode < 500;
    } catch (_) {
      return false;
    }
  }
}

/// Android's network-constrained background job (BackgroundSyncJobService
/// .kt): one job, run once there is a network, replaced when scheduled
/// again. Nothing elsewhere - iOS has no such job here, and syncs on start,
/// resume and when its sweep gets through.
class BackgroundSyncScheduler {
  static const MethodChannel _channel = MethodChannel('com.broka.app/background_sync');

  bool get _available => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<bool> schedule() async {
    if (!_available) return false;
    try {
      final ok = await _channel.invokeMethod<bool>('schedule') ?? false;
      SyncCoordinator._log('BACKGROUND_SYNC_SCHEDULED', 'ok=$ok');
      return ok;
    } catch (e) {
      // No channel (a test, an engine without the activity): the next
      // start or resume syncs instead.
      return false;
    }
  }

  Future<void> cancel() async {
    if (!_available) return;
    try {
      await _channel.invokeMethod<void>('cancel');
    } catch (_) {}
  }
}
