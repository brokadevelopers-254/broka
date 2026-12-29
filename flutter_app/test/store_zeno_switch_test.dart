// Switching from a store's direct chat to Zeno's room and back - the same
// Direct/Zeno switch other negotiation threads have (2026-12-24).
//
// A store-general thread has no listing, so Zeno's room opens in advice mode:
// no /negotiate/message deal call is made without a listing, free-chat posts
// name Zeno's persona and carry the shop's context, and the room's Direct
// segment returns to THIS store thread (keyed by store_id, buyer_id intact).
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/features/safe_payment/payments_shown.dart';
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

  const documentsChannel = MethodChannel('com.broka.app/documents');
  late List<Object?> pickedDocuments;
  late Directory tmp;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'buyer-1';
    ApiService.currentUserName = 'Amina Wanjiru';
    clearFakeRequests();
    pickedDocuments = const [];
    tmp = Directory.systemTemp.createTempSync('store_zeno_switch');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(documentsChannel, (call) async {
      if (call.method == 'pick') return pickedDocuments;
      if (call.method == 'open') return 'opened';
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(documentsChannel, null);
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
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

  group('store conversation matches the normal chat', () {
    testWidgets('fits a 320dp phone at a large text size with the pill and chips',
        (tester) async {
      paymentsShown = true;
      addTearDown(() => paymentsShown = false);
      tester.view.physicalSize = const Size(320 * 2, 640 * 2);
      tester.view.devicePixelRatio = 2.0;
      tester.platformDispatcher.textScaleFactorTestValue = 1.3;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      backend();
      await tester.pumpWidget(app());
      await _settle(tester);
      await tester.tap(find.byKey(const Key('chat-mode-zeno')));
      await _settle(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('the store Zeno room carries the escrow pill beside the switch',
        (tester) async {
      paymentsShown = true;
      addTearDown(() => paymentsShown = false);
      backend();
      await tester.pumpWidget(app());
      await _settle(tester);
      await tester.tap(find.byKey(const Key('chat-mode-zeno')));
      await _settle(tester);

      expect(
          find.descendant(
              of: find.byType(ChatModeSwitch),
              matching: find.byKey(const Key('escrow-pill'))),
          findsOneWidget);
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      expect(find.byKey(const Key('escrow-sheet')), findsOneWidget);
      expect(find.textContaining('Pay with escrow'), findsWidgets);
    });

    testWidgets('the store direct chat carries the escrow pill too', (tester) async {
      paymentsShown = true;
      addTearDown(() => paymentsShown = false);
      backend();
      await tester.pumpWidget(app());
      await _settle(tester);

      expect(
          find.descendant(
              of: find.byType(ChatModeSwitch),
              matching: find.byKey(const Key('escrow-pill'))),
          findsOneWidget);
    });

    testWidgets('the store Zeno room offers Photos, Document and attach',
        (tester) async {
      backend();
      await tester.pumpWidget(app());
      await _settle(tester);
      await tester.tap(find.byKey(const Key('chat-mode-zeno')));
      await _settle(tester);

      final card = find.byType(ChatComposerCard);
      expect(card, findsOneWidget);
      expect(find.byKey(const Key('negotiate-photos')), findsOneWidget);
      expect(find.byKey(const Key('negotiate-document')), findsOneWidget);
      expect(find.byKey(const Key('negotiate-attach')), findsOneWidget);
      expect(find.text('Photos'), findsOneWidget);
      expect(find.text('Document'), findsOneWidget);

      await tester.tap(find.byKey(const Key('negotiate-attach')));
      await _settle(tester);
      expect(find.text('Take a photo'), findsOneWidget);
      expect(find.text('Choose photos'), findsOneWidget);
      expect(find.text('Send a document'), findsOneWidget);
    });

    testWidgets('a document shared from the store Zeno room goes to the shop',
        (tester) async {
      late File pdf;
      await tester.runAsync(() async {
        pdf = File('${tmp.path}/Quote.pdf');
        await pdf.writeAsBytes(utf8.encode('%PDF-1.4 quote'));
      });
      pickedDocuments = [
        {'name': 'Quote.pdf', 'path': pdf.path, 'size': 14, 'mime': 'application/pdf'},
      ];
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
        if (p == '/media/upload') {
          return {
            'id': 'doc-1',
            'role': 'buyer',
            'msg_type': 'file',
            'media_url': '/media/chat-files/f1',
            'file_name': 'Quote.pdf',
            'file_size': 14,
            'file_mime': 'application/pdf',
            'created_at': _iso(DateTime.now()),
          };
        }
        return null;
      });

      await tester.pumpWidget(app());
      await _settle(tester);
      await tester.tap(find.byKey(const Key('chat-mode-zeno')));
      await _settle(tester);

      await tester.tap(find.byKey(const Key('negotiate-document')));
      for (var i = 0; i < 6; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('Quote.pdf'), findsOneWidget, reason: 'named before it goes');
      await tester.tap(find.byKey(const Key('negotiate-documents-send')));
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
        await tester.pump(const Duration(milliseconds: 50));
      }

      final upload = fakeRequests
          .where((r) => r.method == 'POST' && r.uri.path == '/media/upload')
          .single;
      expect(upload.body, contains('name="store_id"\r\n\r\ns1\r\n'));
      expect(upload.body, contains('name="content_type"\r\n\r\nfile\r\n'));
      expect(upload.body, contains('name="sender_role"\r\n\r\nbuyer\r\n'));
      expect(upload.body, contains('filename="Quote.pdf"'));
      // Nothing was sent to Zeno for a document: it went to the shop.
      expect(fakeRequests.any((r) => r.uri.path == '/negotiate/chat'), isFalse);
    });
  });
}
