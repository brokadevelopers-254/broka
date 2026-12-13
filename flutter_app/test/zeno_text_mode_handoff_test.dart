// Reported from a phone, 2026-12-14:
//  * Text Mode's "Open Kenya Escrow" seemed to do nothing: it opened the
//    preparation step underneath Zeno's answer, and a second tap stacked
//    another one;
//  * the answer over the bar had no way to show the whole conversation;
//  * the escrow screen said nothing about Zeno's floating orb;
//  * a hunt Zeno handed to the Buying Agent opened on "what are you
//    looking for?" - the chat that led to it gone, the hunt from zero.
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/core/cache/cache_store.dart';
import 'package:broka/core/cache/screen_cache.dart';
import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/features/safe_payment/transaction_preparation_screen.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_launcher.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_session_host.dart';
import 'package:broka/features/zeno_assistant/zeno_session.dart';
import 'package:broka/features/zeno_assistant/zeno_voice_sound.dart';
import 'package:broka/screens/zeno_screen.dart';
import 'package:broka/services/api_service.dart';

import 'support/fake_api.dart';

class _NoServer extends SafePaymentRepository {
  @override
  Future<SafePaymentInfo?> fetch() async => null;
}

void main() {
  setUpAll(() {
    installFakeApi();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
  });

  setUp(() {
    clearFakeRequests();
    SharedPreferences.setMockInitialValues({});
    ScreenCache.debugInstall(store: MemoryCacheStore());
    ApiService.currentUserId = 'u1';
    ApiService.currentUserName = 'Amina Otieno';
    ZenoVoiceSound.debugReset();
    ZenoVoiceSound.on.value = false;
    ZenoLauncherPrefs.reset();
  });

  tearDown(() => setFakeRoute(null));

  late ZenoSession session;
  final nav = GlobalKey<NavigatorState>();

  Widget app() {
    session = ZenoSession();
    return MaterialApp(
      navigatorKey: nav,
      initialRoute: '/home',
      navigatorObservers: [session.routes],
      builder: (context, child) => ZenoSessionHost(session: session, child: child!),
      routes: {
        '/home': (_) => const Scaffold(body: Center(child: Text('Home'))),
        '/escrow-services': (_) => EscrowServicesScreen(repository: _NoServer()),
      },
      onGenerateRoute: (s) => MaterialPageRoute(settings: s, builder: (_) => Scaffold(body: Text('route ${s.name}'))),
    );
  }

  Future<void> run(WidgetTester tester, Duration total) async {
    final end = tester.binding.clock.now().add(total);
    while (tester.binding.clock.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> say(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const Key('zeno-text-field')), text);
    await tester.pump();
    await tester.tap(find.byKey(const Key('zeno-text-send')));
    await run(tester, const Duration(seconds: 3));
  }

  Map<String, dynamic> directory() =>
      jsonDecode(File('test/fixtures/directory_plain.json').readAsStringSync()) as Map<String, dynamic>;

  testWidgets('"Open Kenya Escrow" puts the answer away, so the step it opens is seen - and opens it once',
      (tester) async {
    tester.view.physicalSize = const Size(393, 873) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        return {
          'reply': 'Step 3 of 7 · Buying with Kenya Escrow\n\nSet up the deal: Follow its own instructions.',
          'action': null,
          'suggestions': ["Done - what's next?"],
          'link': {
            'label': 'Open Kenya Escrow', 'url': 'https://kenyaescrow.com/', 'provider_id': 'kenyaescrow',
            'role': 'buying', 'canonical_domain': 'kenyaescrow.com',
          },
        };
      }
      if (uri.path == '/escrow-providers/compare') return directory();
      return null;
    });
    await tester.pumpWidget(app());
    await run(tester, const Duration(milliseconds: 300));
    session.startText();
    await run(tester, const Duration(seconds: 2));
    await say(tester, 'next');
    await run(tester, const Duration(seconds: 2));

    await tester.tap(find.text('Open Kenya Escrow'));
    await run(tester, const Duration(seconds: 1));
    expect(find.byType(TransactionPreparationScreen), findsOneWidget);
    expect(find.byKey(const Key('zeno-text-reply')), findsNothing, reason: 'the answer steps aside');
    expect(find.byKey(const Key('zeno-text-chat')), findsOneWidget, reason: 'the bar stays');
    expect(session.textMode, isTrue);

    // Back to it, and the link again: the step already in front, not a second.
    await tester.tap(find.byKey(const Key('zeno-text-show-conversation')));
    await run(tester, const Duration(milliseconds: 500));
    await tester.tap(find.text('Open Kenya Escrow').last);
    await run(tester, const Duration(seconds: 1));
    final routes = <String?>[];
    nav.currentState!.popUntil((r) {
      routes.add(r.settings.name);
      return true;
    });
    expect(find.byType(TransactionPreparationScreen), findsOneWidget);
    expect(find.byType(TransactionPreparationScreen, skipOffstage: false), findsOneWidget, reason: 'not stacked');
    session.end();
    await run(tester, const Duration(milliseconds: 600));
  });

  testWidgets('the answer opens into the whole conversation, and folds back', (tester) async {
    var n = 0;
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? {'reply': ++n == 1 ? 'New or used?' : 'Got it. Any budget?', 'action': null}
        : null);
    await tester.pumpWidget(app());
    await run(tester, const Duration(milliseconds: 300));
    session.startText();
    await run(tester, const Duration(seconds: 2));
    final opener = session.reply!;
    await say(tester, 'a phone');
    await say(tester, 'used');
    expect(find.text('Got it. Any budget?'), findsOneWidget);
    expect(find.text('a phone'), findsNothing, reason: 'only the latest answer, folded');

    await tester.tap(find.byKey(const Key('zeno-text-expand')));
    await run(tester, const Duration(milliseconds: 600));
    expect(find.byKey(const Key('zeno-text-history')), findsOneWidget);
    for (final said in [opener, 'a phone', 'New or used?', 'used', 'Got it. Any budget?']) {
      expect(find.text(said), findsOneWidget, reason: said);
    }
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('zeno-text-collapse')));
    await run(tester, const Duration(milliseconds: 600));
    expect(find.byKey(const Key('zeno-text-history')), findsNothing);
    expect(find.text('Got it. Any budget?'), findsOneWidget);
    session.end();
    await run(tester, const Duration(milliseconds: 600));
  });

  testWidgets('a screen Zeno opens is seen: the answer steps aside, the conversation a tap away', (tester) async {
    setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
        ? {'reply': 'Searching "toyota axio".', 'action': {'type': 'NAVIGATE', 'destination': 'inbox'}}
        : null);
    await tester.pumpWidget(app());
    await run(tester, const Duration(milliseconds: 300));
    session.startText();
    await run(tester, const Duration(seconds: 2));
    await say(tester, 'open my inbox');
    expect(find.text('route /inbox'), findsOneWidget);
    expect(find.byKey(const Key('zeno-text-reply')), findsNothing);
    await tester.tap(find.byKey(const Key('zeno-text-show-conversation')));
    await run(tester, const Duration(milliseconds: 600));
    expect(find.text('open my inbox'), findsOneWidget, reason: 'nothing of the conversation lost');
    session.end();
    await run(tester, const Duration(milliseconds: 600));
  });

  testWidgets('a hunt handed to the Buying Agent carries the chat on, and the agent hears it', (tester) async {
    var turn = 0;
    setFakeRoute((uri) {
      if (uri.path == '/zeno/assistant/turn') {
        turn++;
        return turn == 1
            ? {'reply': 'Nice - your budget, and where are you?', 'action': null}
            : {'reply': 'On it.', 'action': {'type': 'FIND_FOR_ME', 'query': 'used iPhone 13 under 45k Westlands'}};
      }
      if (uri.path == '/buy-agent-requests/converse') {
        return {'phase': 'ASKING', 'reply': 'Any colour?', 'slots': {}, 'questions_asked': 1, 'matches': []};
      }
      return null;
    });
    await tester.pumpWidget(app());
    await run(tester, const Duration(milliseconds: 300));
    session.startText();
    await run(tester, const Duration(seconds: 2));
    await say(tester, 'a used iPhone 13');
    await say(tester, 'under 45k, in Westlands');
    await run(tester, const Duration(seconds: 3));

    final agent = tester.widget<ZenoScreen>(find.byType(ZenoScreen));
    expect(agent.mode, ZenoMode.buyingAgent);
    expect(agent.initialQuery, 'used iPhone 13 under 45k Westlands');
    // What was said is on the Buying Agent's screen, not gone.
    expect(find.text('a used iPhone 13'), findsOneWidget);
    expect(find.text('under 45k, in Westlands'), findsOneWidget);
    expect(find.textContaining("Tell me what you're after"), findsNothing, reason: 'not the cold welcome');
    final sent = fakeRequests.where((r) => r.uri.path == '/buy-agent-requests/converse').single.json as Map;
    expect(sent['message'], 'used iPhone 13 under 45k Westlands');
    expect(sent['history'], isEmpty, reason: 'still a new hunt, counted as one');
    expect((sent['handover'] as List).map((h) => (h as Map)['content']),
        containsAll(['a used iPhone 13', 'under 45k, in Westlands', 'Nice - your budget, and where are you?']));
    await run(tester, const Duration(seconds: 3));
  });

  testWidgets('the escrow screen points to Zeno, until the hint is closed', (tester) async {
    await tester.pumpWidget(app());
    await run(tester, const Duration(milliseconds: 300));
    nav.currentState!.pushNamed('/escrow-services');
    await run(tester, const Duration(seconds: 1));
    expect(find.byKey(const Key('zeno-orb-hint')), findsOneWidget);
    expect(find.textContaining('Tap Zeno on the edge of your screen', findRichText: true), findsOneWidget);
    await tester.tap(find.byKey(const Key('zeno-orb-hint-close')));
    await run(tester, const Duration(milliseconds: 500));
    expect(find.byKey(const Key('zeno-orb-hint')), findsNothing);
    nav.currentState!.pop();
    await run(tester, const Duration(milliseconds: 600));
    nav.currentState!.pushNamed('/escrow-services');
    await run(tester, const Duration(seconds: 1));
    expect(find.byKey(const Key('zeno-orb-hint')), findsNothing, reason: 'closed for good');

    // With the orb switched off in Settings there is nothing to point to.
    SharedPreferences.setMockInitialValues({});
    ZenoLauncherPrefs.enabled.value = false;
    nav.currentState!.pop();
    await run(tester, const Duration(milliseconds: 600));
    nav.currentState!.pushNamed('/escrow-services');
    await run(tester, const Duration(seconds: 1));
    expect(find.byKey(const Key('zeno-orb-hint')), findsNothing);
    ZenoLauncherPrefs.enabled.value = true;
  });
}
