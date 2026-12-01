// BROKA — the store dashboard's numbers, loaded once for every part of
// My Store that shows them.
//
// GET /stores/{id}/insights used to be read by one card on the Overview
// (StorePerformanceSection), which kept it to itself. The command centre
// reads it in several places - the performance panel, the order funnel,
// the action centre, the counts on the navigation bar and Zeno's panel -
// so the loading moved here, out of the card, with its rules unchanged:
//
//   * it opens on the numbers saved from the last visit (savedInsights),
//     asking the server at once only when those are old;
//   * it refreshes itself while someone can see the numbers: every 30 s
//     while they move, slowing to 60 and then 120 s while they do not
//     (120 s always with Data saver), back to 30 s when one changes, and
//     not at all while the app is in the background or while no screen
//     that shows them is open ([watch] / [unwatch]);
//   * a failed refresh keeps the last good numbers on screen and says so
//     ([refreshFailed]) - replacing real numbers with an error on a dropped
//     packet makes the screen worse than slightly old numbers.
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../../../core/network/data_saver.dart';
import '../../../../core/utils/result.dart';
import '../../data/repositories/stores_repository.dart';
import '../../domain/models/store_insights.dart';

/// How often the numbers refresh themselves at their quickest: the timer
/// ticks this often and a tick refreshes only once
/// [storeInsightsTicksBetween] ticks have passed.
const storeInsightsPollEvery = Duration(seconds: 30);

/// Ticks of 30 s between two self-refreshes, after [quiet] refreshes in a
/// row brought nothing new: 30, 60, then 120 s. Data saver: 120 s always.
int storeInsightsTicksBetween(int quiet, {required bool dataSaver}) {
  if (dataSaver) return 4;
  if (quiet < 2) return 1;
  if (quiet < 4) return 2;
  return 4;
}

class StoreInsightsController extends ChangeNotifier {
  StoreInsightsController({
    required this.storeId,
    required this.repo,
    this.poll = true,
  });

  final String storeId;
  final StoresRepository repo;

  /// False in tests: no self-refresh timer that outlives the test.
  final bool poll;

  StoreInsights? _data;
  String? _error;
  bool _loading = true;
  bool _refreshFailed = false;
  int _days = 7;
  bool _changingPeriod = false;
  bool _opened = false;
  bool _disposed = false;

  Timer? _timer;
  int _watchers = 0;

  /// Self-refreshes in a row that brought nothing new, and ticks since the
  /// last one.
  int _quiet = 0;
  int _ticks = 0;

  StoreInsights? get data => _data;

  /// Why the first load failed; null once there are numbers.
  String? get error => _error;
  bool get loading => _loading;

  /// The numbers shown are the last good ones: a refresh since failed.
  bool get refreshFailed => _refreshFailed;
  int get days => _days;
  bool get changingPeriod => _changingPeriod;

  /// Opens on the saved numbers; asks the server at once only when those
  /// are old. Safe to call more than once.
  Future<void> open() async {
    if (_opened) return;
    _opened = true;
    final saved = await repo.savedInsights(storeId, days: _days);
    if (_disposed) return;
    if (saved != null && _data == null) {
      _data = saved.insights;
      _loading = false;
      notifyListeners();
    }
    if (saved == null || !saved.fresh) await load(silent: saved != null);
  }

  /// Something showing the numbers is on screen: refresh while it is.
  void watch() {
    _watchers++;
    if (poll && _timer == null) _startPolling();
  }

  void unwatch() {
    _watchers = _watchers > 0 ? _watchers - 1 : 0;
    if (_watchers == 0) {
      _timer?.cancel();
      _timer = null;
    }
  }

  void _startPolling() {
    _timer = Timer.periodic(storeInsightsPollEvery, (_) {
      // Only while someone can see it. A backgrounded app polling a store
      // dashboard is battery spent on nothing.
      if (_disposed || _watchers == 0) return;
      if (WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) return;
      if (++_ticks < storeInsightsTicksBetween(_quiet, dataSaver: DataSaver.isOn)) return;
      _ticks = 0;
      load(silent: true, poll: true);
    });
  }

  /// [silent]: keep what is shown while the request travels.
  Future<void> load({bool silent = false, bool poll = false}) async {
    if (!silent && _data == null) {
      _loading = true;
      notifyListeners();
    }
    final days = _days;
    final result = await repo.getInsights(storeId, days: days);
    if (_disposed || days != _days) return;
    switch (result) {
      case Success(:final data):
        // Only the self-refresh slows down; a pull, a period change or a
        // change elsewhere on the screen puts it back to full speed.
        _quiet = poll && repo.insightsUnchanged(storeId, days: days) ? _quiet + 1 : 0;
        _data = data;
        _error = null;
        _refreshFailed = false;
      case Failure(:final message):
        if (_data == null) {
          _error = message;
        } else {
          _refreshFailed = true;
        }
    }
    _loading = false;
    _changingPeriod = false;
    notifyListeners();
  }

  Future<void> retry() {
    _error = null;
    return load();
  }

  /// 7, 30 or 90 days, for every figure at once.
  Future<void> setPeriod(int days) async {
    if (days == _days) return;
    _days = days;
    _changingPeriod = true;
    notifyListeners();
    // The saved copy of that period first, so the switch is instant when
    // it was opened recently; the server confirms it.
    final saved = await repo.savedInsights(storeId, days: days);
    if (_disposed || days != _days) return;
    if (saved != null) {
      _data = saved.insights;
      notifyListeners();
      if (saved.fresh) {
        _changingPeriod = false;
        notifyListeners();
        return;
      }
    }
    await load(silent: true);
  }

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    super.dispose();
  }
}
