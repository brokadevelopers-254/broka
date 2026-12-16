// BROKA - Background Sync
//
// What Android's network-constrained job runs (BackgroundSyncJobService.kt,
// through main.dart's backgroundSyncMain): the offline sync, once a network
// is back, with BROKA behind the user or not running at all. SyncCoordinator
// schedules it; JobScheduler decides when - after the network returns, in a
// Doze maintenance window, within what the app's standby bucket allows -
// and a force-stopped app runs nothing until it is opened, as with pushes.
//
// In the isolate Android starts for the job:
//
//   * If the app's own isolate is running, the sync is handed to it
//     (SyncCoordinator.mainPortName) and this one only waits for the answer.
//     The app's isolate is the one that renews a session.
//   * Otherwise this isolate syncs by itself - the messages, then the order
//     updates - with the saved session as it is. It never renews it: two
//     isolates renewing one refresh token at once is how a session is lost,
//     and the push handlers follow the same rule. A session that has
//     expired is left for the app to renew when it next opens, which syncs
//     then; the job is not tried again for it.
//   * One run at a time (SyncCoordinator.backgroundPortName), and the app,
//     starting meanwhile, waits for it before its own pass.
//   * It shows only what nothing else will: an order update whose push will
//     never come (NotificationEventSyncService with the app not in front).
//     Messages are not announced from here - their pushes are retried by the
//     server and the Inbox sweep announces the rest when the app is opened.
//
// The answer goes back to the job: "retry" (Android tries again later,
// backing off) only for something a later try can fix - no answer from the
// server, or a sync that failed for the network's sake.

import 'dart:async';
import 'dart:isolate';
import 'dart:ui' show DartPluginRegistrant, IsolateNameServer;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../core/network/api_client.dart';
import 'api_service.dart';
import 'message_sync_service.dart';
import 'notification_event_sync_service.dart';
import 'notification_service.dart';
import 'sync_coordinator.dart';

enum BackgroundSyncResult {
  /// Synced here, or by the app's isolate.
  synced,

  /// Something a later try can fix: Android runs the job again, backing off.
  retry,

  /// Nothing to do, or nothing this isolate may do: nobody signed in, an
  /// expired session, another run already under way.
  skipped,
}

class BackgroundSync {
  BackgroundSync._();

  static const MethodChannel _job = MethodChannel('com.broka.app/background_sync_job');

  /// How long the job waits for the app's isolate to answer.
  @visibleForTesting
  static Duration handOverTimeout = const Duration(seconds: 90);

  /// The most a run here may take, each half. JobScheduler allows a job
  /// minutes; this stays well inside that.
  @visibleForTesting
  static Duration runBudget = const Duration(seconds: 60);

  /// Stand-ins for tests.
  @visibleForTesting
  static Future<bool> Function() reachable = () => BackendReachability.check();
  @visibleForTesting
  static SendPort? Function(String name) lookupPort = _lookup;

  static SendPort? _lookup(String name) {
    try {
      return IsolateNameServer.lookupPortByName(name);
    } catch (_) {
      return null;
    }
  }

  /// main.dart's backgroundSyncMain: run, then tell the job how it went.
  static Future<void> runJob() async {
    WidgetsFlutterBinding.ensureInitialized();
    try {
      DartPluginRegistrant.ensureInitialized();
    } catch (_) {}
    var result = BackgroundSyncResult.skipped;
    try {
      result = await run();
    } catch (e) {
      debugPrint('[Sync] BACKGROUND_SYNC_FAILED error=${e.runtimeType}');
    }
    debugPrint('[Sync] BACKGROUND_SYNC_FINISHED result=${result.name}');
    try {
      await _job.invokeMethod<void>('finished', {'retry': result == BackgroundSyncResult.retry});
    } catch (_) {}
  }

  /// One run of the job, in its own isolate.
  static Future<BackgroundSyncResult> run() async {
    final app = lookupPort(SyncCoordinator.mainPortName);
    if (app != null) return _handOver(app);

    final mine = ReceivePort();
    var holding = false;
    try {
      holding =
          IsolateNameServer.registerPortWithName(mine.sendPort, SyncCoordinator.backgroundPortName);
    } catch (_) {}
    if (!holding) {
      mine.close();
      return BackgroundSyncResult.skipped;
    }
    try {
      return await _syncHere();
    } finally {
      try {
        IsolateNameServer.removePortNameMapping(SyncCoordinator.backgroundPortName);
      } catch (_) {}
      mine.close();
    }
  }

  static Future<BackgroundSyncResult> _handOver(SendPort app) async {
    final reply = ReceivePort();
    try {
      app.send(reply.sendPort);
      final answer = await reply.first.timeout(handOverTimeout);
      debugPrint('[Sync] BACKGROUND_SYNC_HANDED_TO_APP answer=$answer');
      return switch (answer) {
        'synced' => BackgroundSyncResult.synced,
        'failed' => BackgroundSyncResult.retry,
        _ => BackgroundSyncResult.skipped,
      };
    } on TimeoutException {
      // The app is shutting down or busy: its next start or resume syncs.
      return BackgroundSyncResult.skipped;
    } finally {
      reply.close();
    }
  }

  static Future<BackgroundSyncResult> _syncHere() async {
    try {
      // This isolate's preferences are its own copy: read what the app
      // wrote last.
      await (await SharedPreferences.getInstance()).reload();
    } catch (_) {}
    await ApiService.loadSavedSession();
    await apiClient.loadToken();
    // The saved session as it is: see the header.
    ApiService.allowSessionRenewal = false;
    apiClient.onUnauthorized = null;
    final account = ApiService.currentUserId;
    if (account == null || !ApiService.isLoggedIn) return BackgroundSyncResult.skipped;
    if (!await reachable()) {
      debugPrint('[Sync] BACKEND_UNREACHABLE source=background_job');
      return BackgroundSyncResult.retry;
    }
    final messages = MessageSyncService.instance
      ..appInForeground = false
      ..start();
    final events = NotificationEventSyncService.instance
      ..appInForeground = false
      ..start();
    await NotificationService.instance
        .initialize(navKey: GlobalKey<NavigatorState>(), requestPermission: false);

    final outcomes = <SyncOutcome>[];
    final errors = <String?>[];
    try {
      outcomes.add(await messages.sync(trigger: 'background_job').timeout(runBudget));
      errors.add(messages.lastError);
      if (ApiService.currentUserId == account) {
        outcomes.add(await events.sync(trigger: 'background_job').timeout(runBudget));
        errors.add(events.lastError);
      }
    } on TimeoutException {
      return BackgroundSyncResult.retry;
    } finally {
      messages.stop();
      events.stop();
    }
    if (!outcomes.contains(SyncOutcome.failed)) return BackgroundSyncResult.synced;
    // An expired session is the app's to renew; trying again from here
    // would only fail again until it does.
    if (errors.any((e) => e == 'http_401' || e == 'http_403')) return BackgroundSyncResult.skipped;
    return BackgroundSyncResult.retry;
  }
}
