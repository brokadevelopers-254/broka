// Home exposes live offers to visitors and removes them as quotas change.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:broka/core/cache/screen_cache.dart';
import 'package:broka/screens/home_screen.dart';
import 'package:broka/services/api_service.dart';
import 'support/fake_api.dart';

Map<String, dynamic> offer(int limit, int remaining, {bool claimed = false}) => {
  'limit': limit, 'remaining': remaining, 'claimed': limit - remaining,
  'free_days': 60, 'enabled': false, 'already_claimed': claimed,
};

void main() {
  late Map<String, dynamic> offers;
  var fail = false;
  setUpAll(() {
    HomeScreen.railHintEnabled = false;
    installFakeApi(route: (uri) {
      if (uri.path == '/pricing/launch-offers') {
        return fail ? const FakeResponse.error() : offers;
      }
      return null;
    });
  });
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = null;
    ScreenCache.debugInstall();
    clearFakeRequests();
    fail = false;
    offers = {'listing_free': offer(50, 23), 'store_free': offer(10, 4)};
  });
  tearDown(ScreenCache.debugReset);

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 32));
    }
  }
  Future<void> open(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1170, 2532);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
    await settle(tester);
  }

  testWidgets('visitors see offers above the category rail, with live counts', (tester) async {
    await open(tester);
    expect(ApiService.currentUserId, isNull);
    expect(find.byKey(const Key('launch-home-hero')), findsOneWidget);
    expect(find.text('First 50 listings free · 60 days · 23 left'), findsOneWidget);
    expect(find.text('First 10 online stores free · 60 days · 4 left'), findsOneWidget);
    expect(tester.getTopLeft(find.byKey(const Key('launch-home-hero'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const Key('home-category-rail'))).dy));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('one-minute refresh removes each offer as it is exhausted', (tester) async {
    await open(tester);
    offers = {'listing_free': offer(50, 0), 'store_free': offer(10, 1)};
    await tester.pump(const Duration(minutes: 1));
    await settle(tester);
    expect(find.byKey(const Key('launch-home-post')), findsNothing);
    expect(find.byKey(const Key('launch-home-open')), findsOneWidget);
    offers = {'listing_free': offer(50, 0), 'store_free': offer(10, 0)};
    await tester.pump(const Duration(minutes: 1));
    await settle(tester);
    expect(find.byKey(const Key('launch-home-hero')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('refresh failure hides stale promotions and recovery restores them', (tester) async {
    await open(tester);
    fail = true;
    await tester.pump(const Duration(minutes: 1));
    await settle(tester);
    expect(find.byKey(const Key('launch-home-hero')), findsNothing);
    fail = false;
    await tester.pump(const Duration(minutes: 1));
    await settle(tester);
    expect(find.byKey(const Key('launch-home-hero')), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('polling pauses in the background and resumes with fresh counts', (tester) async {
    await open(tester);
    final reads = fakeRequests.where((r) => r.uri.path == '/pricing/launch-offers').length;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    offers = {'listing_free': offer(50, 0), 'store_free': offer(10, 0)};
    await tester.pump(const Duration(minutes: 2));
    await settle(tester);
    expect(fakeRequests.where((r) => r.uri.path == '/pricing/launch-offers').length, reads);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(find.byKey(const Key('launch-home-hero')), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
