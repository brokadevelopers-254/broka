// The announcement action opens its destination. An https link - the app
// update's download page - launches in the browser; a broka:// link stays
// in the app. The old button gated the launch on canLaunchUrl, which
// Android 11+ package visibility answered "no" for ordinary https links,
// so tapping "Open in BROKA" did nothing.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/features/communications/domain/models/announcement.dart';
import 'package:broka/features/communications/presentation/announcement_detail_screen.dart';
import 'package:broka/features/communications/presentation/announcements_state.dart';
import 'package:broka/services/api_service.dart';
import 'support/fake_api.dart';

void main() {
  final launched = <String>[];

  setUpAll(() {
    installFakeApi();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/url_launcher'),
      (call) async {
        if (call.method == 'launch') {
          final args = (call.arguments as Map?) ?? const {};
          launched.add('${args['url']}');
          return true;
        }
        return true;
      },
    );
  });

  setUp(() async {
    launched.clear();
    clearFakeRequests();
    SharedPreferences.setMockInitialValues({
      'auth_token': 'test-token',
      'user_id': 'user-1',
    });
    ApiService.currentUserId = 'user-1';
    await ApiService.loadSavedSession();
    setFakeRoute((uri) {
      if (uri.path == '/communications/comm-1/read') {
        return {'id': 'comm-1', 'read_at': '2026-12-27T18:30:00Z'};
      }
      if (uri.path == '/communications') {
        return {'items': <Object?>[], 'total': 0, 'limit': 50, 'offset': 0};
      }
      return null;
    });
  });

  tearDown(() {
    ApiService.currentUserId = null;
    setFakeRoute(null);
  });

  Announcement announcement({String? deepLink}) => Announcement(
        id: 'comm-1',
        title: 'BROKA app update',
        body: 'Get the new Broka app update.',
        type: AnnouncementType.productUpdate,
        severity: AnnouncementSeverity.normal,
        deepLink: deepLink,
        publishedAt: DateTime.utc(2026, 12, 27, 18),
      );

  Widget host(Announcement a) {
    final state = AnnouncementsState();
    addTearDown(state.dispose);
    return ChangeNotifierProvider<AnnouncementsState>.value(
      value: state,
      child: MaterialApp(
        home: AnnouncementDetailScreen(
          announcement: a,
          animateBackground: false,
        ),
        routes: {
          '/home': (_) => const Scaffold(body: Text('HOME')),
        },
      ),
    );
  }

  testWidgets('an https link opens the download page in the browser',
      (tester) async {
    await tester.pumpWidget(
        host(announcement(deepLink: 'https://broka.co.ke/download')));
    await tester.pump();

    expect(find.text('Open in BROKA'), findsOneWidget);
    await tester.tap(find.text('Open in BROKA'));
    await tester.pump();

    expect(launched, ['https://broka.co.ke/download']);
  });

  testWidgets('a broka:// link stays in the app', (tester) async {
    await tester.pumpWidget(host(announcement(deepLink: 'broka://app')));
    await tester.pump();

    await tester.tap(find.text('Open in BROKA'));
    await tester.pump();

    // Routed in-app: nothing went to the browser.
    expect(launched, isEmpty);
  });

  testWidgets('no link means no action button', (tester) async {
    await tester.pumpWidget(host(announcement()));
    await tester.pump();

    expect(find.text('Open in BROKA'), findsNothing);
  });
}
