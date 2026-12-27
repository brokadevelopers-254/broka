// The unread announcement on Home: the newest unread announcement is shown
// at the top of Home until it is read, with a count of the others and a
// way into the announcements centre. Guests, read feeds and screens with
// no AnnouncementsState render nothing.
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/features/communications/presentation/announcements_state.dart';
import 'package:broka/features/communications/presentation/home_announcement_banner.dart';
import 'package:broka/services/api_service.dart';
import 'support/fake_api.dart';

Map<String, dynamic> _announcementJson({
  String id = 'comm-1',
  String title = 'BROKA app update',
  String body = 'Get the new Broka app update.',
  String type = 'product_update',
  String severity = 'normal',
  String? readAt,
  String publishedAt = '2026-12-27T18:00:00Z',
}) =>
    {
      'id': id,
      'title': title,
      'body': body,
      'communication_type': type,
      'severity': severity,
      'deep_link': 'https://broka.co.ke/download',
      'published_at': publishedAt,
      'expires_at': null,
      'read_at': readAt,
      'is_read': readAt != null,
    };

Map<String, dynamic> _pageJson(List<Map<String, dynamic>> items) => {
      'items': items,
      'total': items.length,
      'limit': 50,
      'offset': 0,
    };

Future<void> _settle(WidgetTester tester) async {
  for (int i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 80));
  }
}

Future<void> _signIn() async {
  SharedPreferences.setMockInitialValues({
    'auth_token': 'test-token',
    'user_id': 'user-1',
  });
  ApiService.currentUserId = 'user-1';
  await ApiService.loadSavedSession();
}

void main() {
  setUpAll(installFakeApi);

  setUp(() async {
    await _signIn();
    clearFakeRequests();
  });

  tearDown(() {
    ApiService.currentUserId = null;
    setFakeRoute(null);
  });

  void feed(List<Map<String, dynamic>> items) {
    setFakeRoute((uri) {
      if (uri.path == '/communications') return _pageJson(items);
      if (uri.path == '/communications/unread-count') {
        return {'unread_count': items.where((i) => i['is_read'] != true).length};
      }
      return null;
    });
  }

  Future<AnnouncementsState> loaded(WidgetTester tester) async {
    final state = AnnouncementsState();
    addTearDown(state.dispose);
    await state.refresh();
    return state;
  }

  Widget app(AnnouncementsState state, {List<RouteSettings>? pushed}) =>
      ChangeNotifierProvider<AnnouncementsState>.value(
        value: state,
        child: MaterialApp(
          home: const Scaffold(body: HomeAnnouncementBanner()),
          onGenerateRoute: (settings) {
            pushed?.add(settings);
            return MaterialPageRoute(
                builder: (_) => const Scaffold(body: Text('ELSEWHERE')));
          },
        ),
      );

  testWidgets('shows the newest unread announcement and counts the rest',
      (tester) async {
    feed([
      _announcementJson(
          id: 'comm-1',
          title: 'Older update',
          publishedAt: '2026-12-26T10:00:00Z'),
      _announcementJson(
          id: 'comm-2',
          title: 'BROKA app update',
          publishedAt: '2026-12-27T18:00:00Z'),
      _announcementJson(
          id: 'comm-3',
          title: 'Already read',
          readAt: '2026-12-27T12:00:00Z',
          publishedAt: '2026-12-27T19:00:00Z'),
    ]);
    final state = await loaded(tester);
    await tester.pumpWidget(app(state));
    await _settle(tester);

    expect(find.byKey(HomeAnnouncementBanner.bannerKey), findsOneWidget);
    expect(find.text('BROKA app update'), findsOneWidget);
    expect(find.text('Get the new Broka app update.'), findsOneWidget);
    expect(find.text('Already read'), findsNothing);
    expect(find.text('Older update'), findsNothing);
    expect(find.text('Product update'), findsOneWidget);
    expect(find.text('View all (2)'), findsOneWidget);
  });

  testWidgets('tapping the banner opens the announcement detail',
      (tester) async {
    feed([
      _announcementJson(id: 'comm-2', title: 'BROKA app update'),
    ]);
    final state = await loaded(tester);
    final pushed = <RouteSettings>[];
    await tester.pumpWidget(app(state, pushed: pushed));
    await _settle(tester);

    await tester.tap(find.byKey(HomeAnnouncementBanner.bannerKey));
    await _settle(tester);

    expect(pushed, isNotEmpty);
    expect(pushed.last.name, '/announcement-detail');
    expect(pushed.last.arguments, {'id': 'comm-2'});
  });

  testWidgets('View all opens the announcements centre', (tester) async {
    feed([
      _announcementJson(id: 'comm-1', title: 'Older update'),
      _announcementJson(
          id: 'comm-2',
          title: 'BROKA app update',
          publishedAt: '2026-12-27T18:00:00Z'),
    ]);
    final state = await loaded(tester);
    final pushed = <RouteSettings>[];
    await tester.pumpWidget(app(state, pushed: pushed));
    await _settle(tester);

    await tester.tap(find.byKey(const Key('home-announcement-view-all')));
    await _settle(tester);

    expect(pushed, isNotEmpty);
    expect(pushed.last.name, '/announcements');
  });

  testWidgets('nothing unread renders nothing', (tester) async {
    feed([
      _announcementJson(
          id: 'comm-1',
          title: 'Already read',
          readAt: '2026-12-27T12:00:00Z'),
    ]);
    final state = await loaded(tester);
    await tester.pumpWidget(app(state));
    await _settle(tester);

    expect(find.byKey(HomeAnnouncementBanner.bannerKey), findsNothing);
  });

  testWidgets('renders nothing when no AnnouncementsState is provided',
      (tester) async {
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: HomeAnnouncementBanner()),
    ));
    await _settle(tester);

    expect(tester.takeException(), isNull);
    expect(find.byKey(HomeAnnouncementBanner.bannerKey), findsNothing);
  });
}
