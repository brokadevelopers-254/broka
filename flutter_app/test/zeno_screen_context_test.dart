// Zeno knows the screen in front - Home and Escrow Services, nothing else yet
// (2026-12-13): which page it is (ZenoRouteWatch.page, ZenoScreenContext),
// what it offers first there (zeno_screen_help.dart), and that each turn
// tells the server where the user is now, as `screen_context`.
//
// A context is a hint, never part of the conversation: a change of page
// clears nothing, sends nothing and interrupts nothing.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_session_host.dart';
import 'package:broka/features/zeno_assistant/zeno_screen_help.dart';
import 'package:broka/features/zeno_assistant/zeno_session.dart';
import 'package:broka/features/zeno_assistant/zeno_voice_sound.dart';
import 'package:broka/screens/zeno_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/deepgram_stt_service.dart';
import 'package:broka/services/realtime_stt.dart';

import 'support/fake_api.dart';
import 'support/fake_voice.dart';

/// The escrow screen with no server: its offline list, which is all these
/// tests need of it.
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
    ApiService.currentUserId = 'u1';
    ApiService.currentUserName = 'Amina Otieno';
    ZenoVoiceSound.debugReset();
    ZenoVoiceSound.on.value = false;
  });

  tearDown(() => setFakeRoute(null));

  late ZenoSession session;
  final nav = GlobalKey<NavigatorState>();

  /// The app as main.dart builds it, with Home and Escrow Services by the
  /// names main.dart gives them.
  Widget app({RealtimeSttProvider Function()? voice}) {
    session = ZenoSession(voiceService: voice);
    return MaterialApp(
      navigatorKey: nav,
      initialRoute: '/home',
      navigatorObservers: [session.routes],
      builder: (context, child) => ZenoSessionHost(session: session, child: child!),
      routes: {
        '/home': (ctx) => Scaffold(
              body: Center(
                child: TextButton(
                  onPressed: () => openEscrowServices(ctx, repository: _NoServer()),
                  child: const Text('All escrow services'),
                ),
              ),
            ),
        '/escrow-services': (_) => EscrowServicesScreen(repository: _NoServer()),
      },
      onGenerateRoute: (s) => MaterialPageRoute(
        settings: s,
        builder: (_) => Scaffold(body: Text('route ${s.name}')),
      ),
    );
  }

  Future<void> run(WidgetTester tester, Duration total) async {
    final end = tester.binding.clock.now().add(total);
    while (tester.binding.clock.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  List<Map> turns() => [
        for (final r in fakeRequests)
          if (r.uri.path == '/zeno/assistant/turn') r.json as Map,
      ];

  Future<void> openEscrowFromHome(WidgetTester tester) async {
    await tester.tap(find.text('All escrow services'));
    await run(tester, const Duration(milliseconds: 600));
  }

  group('which page is in front', () {
    testWidgets('Home by its route, Escrow Services both ways in, and nothing for any other page',
        (tester) async {
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      expect(session.screenContext, ZenoScreenContext.home);

      // openEscrowServices(): the route it pushes carries the screen's name.
      await openEscrowFromHome(tester);
      expect(find.byType(EscrowServicesScreen), findsOneWidget);
      expect(session.routes.page!.settings.name, '/escrow-services');
      expect(session.screenContext, ZenoScreenContext.escrowServices);

      nav.currentState!.pop();
      await run(tester, const Duration(milliseconds: 600));
      expect(session.screenContext, ZenoScreenContext.home, reason: 'back on Home');

      // The named route main.dart registers.
      nav.currentState!.pushNamed('/escrow-services');
      await run(tester, const Duration(milliseconds: 600));
      expect(session.screenContext, ZenoScreenContext.escrowServices);

      nav.currentState!.pushNamed('/inbox');
      await run(tester, const Duration(milliseconds: 600));
      expect(session.screenContext, isNull, reason: 'a page Zeno has no help for');

      nav.currentState!.pushReplacementNamed('/home');
      await run(tester, const Duration(milliseconds: 600));
      expect(session.screenContext, ZenoScreenContext.home, reason: 'a replaced page is the new one');
    });

    testWidgets('a dialog or a sheet over a page leaves it that page', (tester) async {
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      await openEscrowFromHome(tester);

      showDialog<void>(context: nav.currentContext!, builder: (_) => const AlertDialog(content: Text('a dialog')));
      await run(tester, const Duration(milliseconds: 400));
      expect(session.routes.top, isNot(isA<PageRoute>()));
      expect(session.screenContext, ZenoScreenContext.escrowServices);
      nav.currentState!.pop();
      await run(tester, const Duration(milliseconds: 400));
      expect(session.screenContext, ZenoScreenContext.escrowServices, reason: 'back from the dialog');

      showModalBottomSheet<void>(context: nav.currentContext!, builder: (_) => const Text('a sheet'));
      await run(tester, const Duration(milliseconds: 400));
      expect(session.screenContext, ZenoScreenContext.escrowServices);
      nav.currentState!.pop();
      await run(tester, const Duration(milliseconds: 400));

      nav.currentState!.pop();
      await run(tester, const Duration(milliseconds: 600));
      showDialog<void>(context: nav.currentContext!, builder: (_) => const AlertDialog(content: Text('again')));
      await run(tester, const Duration(milliseconds: 400));
      expect(session.screenContext, ZenoScreenContext.home);
      nav.currentState!.pop();
      await run(tester, const Duration(milliseconds: 400));
    });

    test('every way to Home names it /home - the splash too, which is how most launches get there', () {
      // The splash pushed Home on an unnamed route: on a launch, Zeno would
      // not have known it was on Home.
      final splash = File('lib/screens/splash_screen.dart').readAsStringSync();
      expect(RegExp(r"smoothRoute\(const HomeScreen\(\)\)").hasMatch(splash), isFalse);
      expect("smoothRoute(const HomeScreen(), name: '/home')".allMatches(splash).length, 5);
      expect(splash, contains('settings: RouteSettings(name: name)'));
    });

    test('by name, never by being first', () {
      Route<void> page(String? name) => MaterialPageRoute(settings: RouteSettings(name: name), builder: (_) => const SizedBox());
      expect(ZenoScreenContext.of(page('/home')), ZenoScreenContext.home);
      expect(ZenoScreenContext.of(page('/escrow-services')), ZenoScreenContext.escrowServices);
      expect(ZenoScreenContext.of(page('/')), isNull);
      expect(ZenoScreenContext.of(page(null)), isNull);
      expect(ZenoScreenContext.of(null), isNull);
      expect([for (final c in ZenoScreenContext.values) c.wire], ['home', 'escrow_services']);
    });
  });

  group('Zeno opens the conversation', () {
    testWidgets("on Home: a short question about what they are shopping for, answered in the same conversation",
        (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'Nice. New or used?', 'action': null}
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text(ZenoScreenHelp.selectorLine(ZenoScreenContext.home)!), findsOneWidget);
      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await run(tester, const Duration(seconds: 3));

      final opener = session.reply!;
      expect(opener, contains('Amina'));
      expect(opener, contains('?'));
      expect(find.text(opener), findsOneWidget, reason: "Zeno's own line, not a card of buttons");
      expect(find.text('Help me find a listing'), findsNothing);
      expect(find.text('Looking for something?'), findsNothing);
      expect(turns(), isEmpty, reason: 'opening costs no request');

      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'a phone');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      final sent = turns().single;
      expect(sent['message'], 'a phone');
      expect(sent['screen_context'], 'home');
      expect(sent['history'], [{'role': 'assistant', 'content': opener}],
          reason: "the short answer is read against Zeno's question");
      expect(find.text('Nice. New or used?'), findsOneWidget);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('on Home, a hunt Zeno hands over goes to the Buying Agent as before', (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'Handing that to the Buying Agent.', 'action': {'type': 'FIND_FOR_ME', 'query': 'used iPhone 13 under 45k'}}
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      session.startText();
      await run(tester, const Duration(milliseconds: 600));
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'a used iPhone 13 under 45k');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect(turns().single['screen_context'], 'home');
      final agents = tester.widgetList<ZenoScreen>(find.byType(ZenoScreen, skipOffstage: false));
      expect(agents.any((z) => z.mode == ZenoMode.buyingAgent && z.initialQuery == 'used iPhone 13 under 45k'), isTrue);
      await run(tester, const Duration(seconds: 3));
    });

    // 2026-12-14, from a phone: "Let's keep this deal safe. Are you buying or
    // selling?" assumed a payment, for someone who may only want to know
    // what escrow is. Zeno asks which they want.
    testWidgets("on Escrow Services: explain escrow, or go through it? - with the answers to tap", (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {'reply': 'Which escrow service will you and the seller use?', 'action': null}
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      await openEscrowFromHome(tester);
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text(ZenoScreenHelp.selectorLine(ZenoScreenContext.escrowServices)!), findsOneWidget);
      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await run(tester, const Duration(seconds: 3));
      expect(session.reply, endsWith(ZenoScreenHelp.escrowChoice),
          reason: "the walkthrough's own question, so the answer goes to the written guide");
      expect(session.reply, isNot(contains('buying or selling')));
      expect(find.text("What's escrow?"), findsOneWidget);
      expect(find.text('Take me through it'), findsOneWidget);
      expect(find.text("I'm buying"), findsNothing);
      await tester.tap(find.text('Take me through it'));
      await run(tester, const Duration(seconds: 3));
      final sent = turns().single;
      expect(sent['message'], 'Take me through it');
      expect(sent['screen_context'], 'escrow_services');
      expect(((sent['history'] as List).single as Map)['content'], endsWith(ZenoScreenHelp.escrowChoice));
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('elsewhere, Zeno opens as usual', (tester) async {
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      nav.currentState!.pushNamed('/inbox');
      await run(tester, const Duration(milliseconds: 600));
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Get help in the way you prefer.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.byKey(const Key('zeno-text-reply')), findsOneWidget, reason: 'a hello for the time of day');
      expect(session.reply, isNot(endsWith(ZenoScreenHelp.escrowChoice)));
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });
  });

  group('the same conversation, from page to page', () {
    testWidgets('moving to Escrow Services with Text Mode open changes what is offered and nothing else',
        (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'Sure.', 'action': null} : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      session.startText();
      await run(tester, const Duration(milliseconds: 600));
      final homeOpener = session.reply!;
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'is a 20k deposit');

      nav.currentState!.pushNamed('/escrow-services');
      await run(tester, const Duration(milliseconds: 800));
      expect(session.textMode, isTrue, reason: 'still open');
      // Not yet answered: Zeno's opening is about the page they are on now.
      expect(session.reply, endsWith(ZenoScreenHelp.escrowChoice));
      expect(session.lines.where((l) => l.text == homeOpener), isEmpty);
      expect(tester.widget<TextField>(find.byKey(const Key('zeno-text-field'))).controller!.text, 'is a 20k deposit',
          reason: 'the draft is kept');
      expect(turns(), isEmpty, reason: 'a new page sends nothing');

      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'is a 20k deposit normal?');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect(turns().single['screen_context'], 'escrow_services', reason: 'where the user is when they send it');
      final history = (turns().single['history'] as List).map((h) => (h as Map)['content']);
      expect(history.single, endsWith(ZenoScreenHelp.escrowChoice), reason: "only Zeno's opening line");
      expect(history.any((c) => '$c'.contains('escrow_services')), isFalse,
          reason: 'the screen itself is not part of the conversation');

      nav.currentState!.pop();
      await run(tester, const Duration(milliseconds: 800));
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'and a phone?');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect(turns().last['screen_context'], 'home');
      expect((turns().last['history'] as List).length, 3, reason: 'the same conversation carried on');
      expect(session.reply, isNot(homeOpener), reason: 'answered, the opener no longer follows the page');
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets("a spoken turn says where the user is too, and voice opens with the screen's help", (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'Happy to explain.', 'action': null} : null);
      late FakeSocket socket;
      final mic = FakeRecorder();
      await tester.pumpWidget(app(voice: () => DeepgramSttService(
            microphone: MicrophoneSource(recorder: mic),
            fetchToken: () async => 't',
            connect: (_, __) => socket = FakeSocket(),
          )));
      await run(tester, const Duration(milliseconds: 300));
      await openEscrowFromHome(tester);
      await session.start();
      await run(tester, const Duration(milliseconds: 900));
      expect(session.reply, endsWith(ZenoScreenHelp.escrowChoice), reason: 'Zeno speaks first, about escrow');
      socket.emit(deepgramResults('how does escrow protect me', isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 3));
      expect(turns().single['mode'], 'voice');
      expect(turns().single['screen_context'], 'escrow_services');
      expect(mic.running, isTrue, reason: 'still listening');
      session.end();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await run(tester, const Duration(milliseconds: 400));
    });

    testWidgets('on a page Zeno has no help for, no screen is sent', (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn' ? {'reply': 'Sure.', 'action': null} : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 300));
      nav.currentState!.pushNamed('/inbox');
      await run(tester, const Duration(milliseconds: 600));
      session.startText();
      await run(tester, const Duration(milliseconds: 600));
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'hello');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect(turns().single.containsKey('screen_context'), isFalse);
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });
  });
}
