// Switching from a store's direct chat to Zeno's room and back - the same
// Direct/Zeno switch other negotiation threads have (2026-12-24).
//
// A store-general thread has no listing, so Zeno's room opens in advice mode:
// no /negotiate/message deal call is made without a listing, free-chat posts
// name Zeno's persona and carry the shop's context, and the room's Direct
// segment returns to THIS store thread (keyed by store_id, buyer_id intact).
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/screens/negotiate_screen.dart';
import 'package:broka/screens/negotiation_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/widgets/chat_parts.dart';

import 'support/fake_api.dart';

String _iso(DateTime t) => t.toUtc().toIso8601String();

Future<void> _settle(WidgetTester tester) async {
  // Bounded pumps: the constellation and typing dots animate indefinitely.
  for (int i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() {
    installFakeApi();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'com.llfbandit.record/messages',
      'com.broka.app/call_service',
      'FlutterWebRTC.Event',
      'xyz.luan/audioplayers/events/broka_ringtone',
      'com.broka.app/ringtone',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(
        const MethodChannel('FlutterWebRTC.Method'), (_) async => null);
    messenger.setMockMethodCallHandler(
        const MethodChannel('flutter.baseflow.com/permissions/methods'),
        (call) async {
      if (call.method == 'requestPermissions') {
        return {for (final p in (call.arguments as List).cast<int>()) p: 0};
      }
      return 0;
    });
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'buyer-1';
    ApiService.currentUserName = 'Amina Wanjiru';
    clearFakeRequests();
  });

  void backend() {
    setFakeRoute((uri) {
      final p = uri.path;
      if (p == '/negotiate/store/s1/history') {
        return [
          {
            'id': 'm1',
            'role': 'seller',
            'content': 'Welcome to Clanix',
            'msg_type': 'text',
            'created_at': _iso(DateTime.now().subtract(const Duration(minutes: 2))),
          },
        ];
      }
      if (p == '/negotiate/store/s1/read-status') return <String, dynamic>{};
      if (p == '/negotiate/store/s1/thread-info') {
        return {
          'store_id': 's1',
          'store_name': 'Clanix',
          'role': 'buyer',
          'buyer_id': 'buyer-1',
          'counterpart_id': 'owner-1',
        };
      }
      if (p == '/auth/user/owner-1') {
        return {'id': 'owner-1', 'name': 'Clanix Owner', 'is_online': true};
      }
      if (p == '/negotiate/chat') {
        return {'role': 'broker', 'content': 'Zeno says hi'};
      }
      return null;
    });
  }

  Widget app({Map<String, dynamic>? arguments}) {
    final threadArgs = arguments ??
        const {
          'storeId': 's1',
          'storeName': 'Clanix',
          'seller_id': 'owner-1',
          'role': 'buyer',
        };
    return MaterialApp(
      initialRoute: '/direct-chat',
      onGenerateRoute: (settings) {
        final name = settings.name ?? '/direct-chat';
        final args = name == '/direct-chat' && settings.arguments == null
            ? threadArgs
            : settings.arguments;
        return MaterialPageRoute(
          settings: RouteSettings(name: name, arguments: args),
          builder: (_) => switch (name) {
            '/negotiate' => const NegotiateScreen(animateBackground: false),
            _ => const NegotiationScreen(animateBackground: false),
          },
        );
      },
    );
  }

  testWidgets('store direct chat shows the Direct/Zeno switch like listing threads',
      (tester) async {
    backend();
    await tester.pumpWidget(app());
    await _settle(tester);

    expect(find.byKey(const Key('chat-mode-switch')), findsOneWidget);
    expect(find.byKey(const Key('chat-mode-direct')), findsOneWidget);
    expect(find.byKey(const Key('chat-mode-zeno')), findsOneWidget);
    expect(find.byTooltip('Ask Zeno'), findsOneWidget);
  });

  testWidgets('switching store chat to Zeno and back keeps the store thread',
      (tester) async {
    backend();
    await tester.pumpWidget(app());
    await _settle(tester);

    await tester.tap(find.byKey(const Key('chat-mode-zeno')));
    await _settle(tester);

    expect(find.byType(NegotiateScreen), findsOneWidget);
    expect(find.byKey(const Key('chat-mode-switch')), findsOneWidget);
    final switchWidget = tester.widget<ChatModeSwitch>(find.byType(ChatModeSwitch));
    expect(switchWidget.zenoActive, isTrue);
    expect(find.textContaining('Helping with Clanix'), findsOneWidget);
    // A listing-less room must never draw an empty broker bubble or call the
    // listing-bound /negotiate/message endpoint.
    expect(
      fakeRequests.any((r) => r.uri.path == '/negotiate/message'),
      isFalse,
    );
    expect(find.text('Welcome to Clanix'), findsNothing);

    await tester.tap(find.byKey(const Key('chat-mode-direct')));
    await _settle(tester);

    expect(find.byType(NegotiationScreen), findsOneWidget);
    expect(find.byKey(const Key('invalid-chat-arguments')), findsNothing);
    expect(find.text('Welcome to Clanix'), findsOneWidget);
    expect(find.byKey(const Key('direct-chat-composer')), findsOneWidget);
    expect(
      fakeRequests.where((r) => r.uri.path == '/negotiate/store/s1/history').length,
      greaterThanOrEqualTo(2),
      reason: 'back in the same store conversation, not an empty listing chat',
    );
  });

  testWidgets("the header's Ask Zeno button also opens Zeno's room for the shop",
      (tester) async {
    backend();
    await tester.pumpWidget(app());
    await _settle(tester);

    await tester.tap(find.byTooltip('Ask Zeno'));
    await _settle(tester);

    expect(find.byType(NegotiateScreen), findsOneWidget);
    expect(find.textContaining('Helping with Clanix'), findsOneWidget);
  });

  testWidgets("asking Zeno in a store room posts to /negotiate/chat with Zeno's persona and shop context",
      (tester) async {
    backend();
    await tester.pumpWidget(app());
    await _settle(tester);

    await tester.tap(find.byKey(const Key('chat-mode-zeno')));
    await _settle(tester);

    await tester.enterText(find.byKey(const Key('negotiate-composer')), 'Is this shop safe?');
    // First pump builds ChatSendButton's expanding width tween at 0; the
    // second advances it past its 160ms duration so it can receive taps.
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await _settle(tester);

    final chats = fakeRequests.where((r) => r.uri.path == '/negotiate/chat').toList();
    expect(chats, isNotEmpty);
    final body = chats.last.json as Map<String, dynamic>;
    expect(body['system_override'], 'zeno');
    expect(body['content'] as String, contains('Is this shop safe?'));
    expect(body['content'] as String, contains('Clanix'));
    // The bubble shows the user's own words, not the API context note.
    expect(find.text('Is this shop safe?'), findsOneWidget);
    expect(find.text('Zeno says hi'), findsOneWidget);

    // Switching back and forth again keeps the Zeno transcript cached for
    // this store instead of resetting to the greeting.
    await tester.tap(find.byKey(const Key('chat-mode-direct')));
    await _settle(tester);
    await tester.tap(find.byKey(const Key('chat-mode-zeno')));
    await _settle(tester);
    expect(find.text('Zeno says hi'), findsOneWidget);
  });
}
