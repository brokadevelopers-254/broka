// Zeno as the user's assistant (2026-09-27): one-on-one conversation that
// can also DO things - open a screen, search, hand over to the Buying Agent,
// open a chat, place a call - typed or spoken, and a full-screen voice mode.
//
// The server (backend/api/domains/zeno_assistant) decides what an action is
// and who "Jane" is; what is under test here is what the app does with it:
// that a screen opens by itself, that nothing rings until Call is tapped,
// that the spoken loop works end to end, and that Zeno's own voice is never
// taken for the user's.
//
// Then Zeno stayed (zeno_session.dart): voice mode is the app's, above the
// Navigator, and opening a screen docks it in a pill that keeps listening -
// so the tests build the app the way main.dart does, with the session host.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math show max, min;
import 'dart:math' show Random;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/core/cache/cache_store.dart';
import 'package:broka/core/cache/screen_cache.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/safe_payment/transaction_preparation_screen.dart';
import 'package:broka/features/zeno_assistant/domain/zeno_action.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_guide_card.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_live_overlay.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_orb.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_session_host.dart';
import 'package:broka/features/zeno_assistant/zeno_action_runner.dart';
import 'package:broka/features/zeno_assistant/zeno_greetings.dart';
import 'package:broka/features/zeno_assistant/zeno_screen_help.dart';
import 'package:broka/features/zeno_assistant/zeno_session.dart';
import 'package:broka/features/zeno_assistant/zeno_voice_sound.dart';
import 'package:broka/screens/listing_search_screen.dart';
import 'package:broka/screens/zeno_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/broka_tts.dart';
import 'package:broka/services/deepgram_stt_service.dart';
import 'package:broka/services/realtime_stt.dart';
import 'package:broka/services/zeno_chat_store.dart';
import 'package:broka/services/zeno_voice_controller.dart';

import 'support/fake_api.dart';
import 'support/fake_tts.dart';
import 'support/fake_voice.dart';
import 'support/preparation_harness.dart';

void main() {
  // 2026-12-12: "Hi Humphery, I'm listening. What can I do for you?" every
  // time voice mode opened, the Zeno tab's paragraph every time Text Mode did.
  group("Zeno's hello", () {
    setUp(ZenoGreetings.debugReset);

    test('follows the time of day in Nairobi, and has no name in it without one', () {
      // 06:00 UTC is 09:00 in Nairobi; 17:00 UTC is 20:00 there.
      final morning = {
        for (var i = 0; i < 30; i++)
          ZenoGreetings.next(voice: true, firstName: 'Amina', now: DateTime.utc(2026, 7, 3, 6), random: Random(i)).line
      };
      expect(morning.any((l) => l.contains('morning')), isTrue);
      expect(morning.any((l) => l.contains('evening')), isFalse);
      final evening = {
        for (var i = 0; i < 30; i++)
          ZenoGreetings.next(voice: false, now: DateTime.utc(2026, 7, 3, 17), random: Random(i)).line
      };
      expect(evening.any((l) => l.contains('evening')), isTrue);
      expect(evening.any((l) => l.contains('{name}') || l.contains(' ,') || l.contains(' !')), isFalse);
    });

    test('always ends with a question, never the buying-or-selling menu', () {
      for (final voice in [true, false]) {
        for (final lang in ['english', 'swahili']) {
          for (var h = 0; h < 24; h += 3) {
            for (var i = 0; i < 12; i++) {
              final g = ZenoGreetings.next(
                  voice: voice, firstName: 'Juma', language: lang, now: DateTime.utc(2026, 12, 3, h), random: Random(i));
              expect(g.ask.trim(), endsWith('?'), reason: g.ask);
              expect(g.ask.toLowerCase(), isNot(contains('buying')));
            }
          }
        }
      }
    });

    test('is never the same twice running, and Swahili for Swahili', () {
      var last = '';
      for (var i = 0; i < 40; i++) {
        final g = ZenoGreetings.next(voice: true, firstName: 'Juma');
        expect(g.line, isNot(last));
        last = g.line;
      }
      final sw = ZenoGreetings.next(voice: false, firstName: 'Juma', language: 'swahili', now: DateTime.utc(2026, 7, 3, 6));
      expect('${sw.line} ${sw.ask}', isNot(contains('What')));
    });
  });

  // Written for a build that shows payments. The default build hides them
  // (payments_shown.dart): see the "payments hidden" tests.
  setUpAll(() => paymentsShown = true);
  tearDownAll(() => paymentsShown = false);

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
    // No audio plays in these tests, and a reply read aloud waits for it:
    // Zeno's voice is off here unless a test turns it on. That it is on by
    // default is tested in 'the voice switch'.
    ZenoVoiceSound.debugReset();
    ZenoVoiceSound.on.value = false;
  });

  tearDown(() => setFakeRoute(null));

  late ZenoSession session;

  /// The app as main.dart builds it: Zeno's session above the Navigator.
  Widget app({Widget home = const ZenoScreen(animateBackground: false), BrokaTts? tts}) {
    session = ZenoSession(tts: tts);
    return MaterialApp(
      home: home,
      navigatorObservers: [session.routes],
      builder: (context, child) => ZenoSessionHost(session: session, child: child!),
      // Where an action leads, by name, so a test can see it went there.
      onGenerateRoute: (s) => MaterialPageRoute(
        settings: s,
        builder: (_) => Scaffold(body: Text('route ${s.name} ${s.arguments ?? ''}')),
      ),
    );
  }

  Future<void> run(WidgetTester tester, Duration total) async {
    final end = tester.binding.clock.now().add(total);
    while (tester.binding.clock.now().isBefore(end)) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> type(WidgetTester tester, String text) async {
    await tester.enterText(find.byKey(const Key('zeno-composer')), text);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
    await tester.pump();
  }

  /// The assistant endpoint answering [reply] with [action].
  void answer(String reply, [Map<String, dynamic>? action]) => setFakeRoute((uri) {
        if (uri.path == '/zeno/assistant/turn') return {'reply': reply, 'action': action};
        if (uri.path == '/calls/initiate') return {'room_id': 'room-1', 'call_token': 'call-tok'};
        return null;
      });

  const jane = {
    'listing_id': 'listing-9', 'listing_name': 'Toyota Axio 2014', 'peer_id': 'seller-9',
    'peer_name': 'Jane Wanjiru', 'role': 'buyer', 'buyer_id': 'me',
  };

  test('a Zeno contact has exactly one thread identity', () {
    const common = {
      'peer_id': 'owner-1', 'peer_name': 'Clanix', 'role': 'buyer', 'buyer_id': 'me',
    };
    expect(ZenoContact.fromJson({
      ...common, 'store_id': 's1', 'store_name': 'Clanix Electronics',
    })?.listingName, 'Clanix Electronics');
    expect(ZenoContact.fromJson({...common, 'listing_id': '', 'store_id': 's1'}),
        isNotNull);
    expect(ZenoContact.fromJson({...common, 'listing_id': 'l1', 'store_id': 's1'}),
        isNull);
    expect(ZenoContact.fromJson(common), isNull);
  });

  List<FakeRequest> sent(String path) => [
        for (final r in fakeRequests)
          if (r.uri.path == path) r,
      ];

  group('with payments hidden (the default build)', () {
    setUp(() => paymentsShown = false);
    tearDown(() => paymentsShown = true);

    testWidgets("Zeno doesn't open a screen that leads to a payment", (tester) async {
      final opened = <String>[];
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: nav,
        home: const SizedBox(),
        onGenerateRoute: (s) {
          opened.add(s.name!);
          return MaterialPageRoute(builder: (_) => const SizedBox());
        },
      ));
      for (final dest in ['verify', 'escrow_services', 'deal_history']) {
        final ran = await ZenoActionRunner.runOn(nav.currentState!,
            ZenoAction(type: ZenoActionType.navigate, destination: dest));
        expect(ran, isFalse, reason: dest);
      }
      expect(await ZenoActionRunner.runOn(nav.currentState!,
          const ZenoAction(type: ZenoActionType.navigate, destination: 'settings')), isTrue);
      await tester.pump();
      expect(opened, ['/settings']);
    });
  });

  group('typed', () {
    testWidgets('"open my inbox" opens the inbox, by itself', (tester) async {
      answer('Opening your inbox.', {'type': 'NAVIGATE', 'destination': 'inbox'});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'open my inbox');
      await run(tester, const Duration(milliseconds: 300));
      // Zeno says so first...
      expect(find.text('Opening your inbox.'), findsOneWidget);
      expect(find.text('Opening Inbox'), findsOneWidget);
      // ...then goes.
      await run(tester, const Duration(seconds: 2));
      expect(find.textContaining('route /inbox'), findsOneWidget);
      final body = sent('/zeno/assistant/turn').single.json as Map;
      expect(body['message'], 'open my inbox');
      expect(body['mode'], 'text');
    });

    testWidgets('a search opens the search screen on those words', (tester) async {
      answer('Searching for "toyota axio".', {'type': 'SEARCH', 'query': 'toyota axio'});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'search for toyota axio');
      await run(tester, const Duration(seconds: 2));
      final screen = tester.widget<ListingSearchScreen>(find.byType(ListingSearchScreen));
      expect(screen.initialQuery, 'toyota axio');
    });

    testWidgets('a shopping request goes to the Buying Agent, already asked', (tester) async {
      answer("Handing that to the Buying Agent.", {'type': 'FIND_FOR_ME', 'query': 'a laptop under 50k'});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'find me a laptop under 50k');
      await run(tester, const Duration(seconds: 2));
      final agents = tester.widgetList<ZenoScreen>(find.byType(ZenoScreen, skipOffstage: false));
      expect(agents.any((z) => z.mode == ZenoMode.buyingAgent && z.initialQuery == 'a laptop under 50k'),
          isTrue);
      await run(tester, const Duration(seconds: 3));
    });

    testWidgets('a chat opens the thread Zeno resolved', (tester) async {
      answer('Opening your chat with Jane.', {'type': 'OPEN_CHAT', 'contact': 'jane', 'target': jane});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'message jane');
      await run(tester, const Duration(seconds: 2));
      expect(find.textContaining('route /negotiate'), findsOneWidget);
      expect(find.textContaining('listingId: listing-9'), findsOneWidget);
    });

    testWidgets('nothing rings until Call is tapped', (tester) async {
      answer('Calling Jane - just confirm.',
          {'type': 'CALL', 'contact': 'jane', 'call_type': 'video', 'target': jane, 'requires_confirmation': true});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'video call jane');
      await run(tester, const Duration(seconds: 4));

      expect(find.text('Video call Jane Wanjiru?'), findsOneWidget);
      expect(find.text('About Toyota Axio 2014'), findsOneWidget);
      expect(sent('/calls/initiate'), isEmpty, reason: 'no call without a tap');
      expect(find.textContaining('route /voip-call'), findsNothing);

      await tester.tap(find.text('Video call'));
      await run(tester, const Duration(seconds: 1));
      final call = sent('/calls/initiate').single.json as Map;
      expect(call['listing_id'], 'listing-9');
      expect(call['call_type'], 'video');
      // A buyer's call goes to the listing's seller: no callee to name.
      expect(call.containsKey('callee_id'), isFalse);
      expect(find.textContaining('route /voip-call'), findsOneWidget);
      // Instant open (2026-10-27): the call screen opens before the
      // server answers, carrying the running setup as `callSetup` - the
      // room_id only exists once VoipCallScreen finishes it there.
      expect(find.textContaining('callSetup'), findsOneWidget);
    });

    testWidgets('"Not now" means no call', (tester) async {
      answer('Calling Jane - just confirm.',
          {'type': 'CALL', 'contact': 'jane', 'call_type': 'audio', 'target': jane});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'call jane');
      await run(tester, const Duration(seconds: 4));
      await tester.tap(find.text('Not now'));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Call cancelled'), findsOneWidget);
      expect(sent('/calls/initiate'), isEmpty);
    });

    testWidgets('a seller calling a buyer names the buyer', (tester) async {
      answer('Calling George - just confirm.', {
        'type': 'CALL', 'contact': 'george', 'call_type': 'audio',
        'target': {...jane, 'peer_name': 'George Omondi', 'peer_id': 'buyer-7', 'role': 'seller', 'buyer_id': 'buyer-7'},
      });
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'call george');
      await run(tester, const Duration(seconds: 4));
      await tester.tap(find.text('Call'));
      await run(tester, const Duration(seconds: 1));
      expect((sent('/calls/initiate').single.json as Map)['callee_id'], 'buyer-7');
    });

    testWidgets('when "Mary" is two people, the user picks, then confirms', (tester) async {
      answer('Which one - Mary Achieng (Leather sofa) or Mary Njeri (Samsung TV)?', {
        'type': 'CALL', 'contact': 'mary', 'call_type': 'audio', 'requires_confirmation': true,
        'choices': [
          {...jane, 'listing_id': 'sofa', 'listing_name': 'Leather sofa', 'peer_id': 'm1', 'peer_name': 'Mary Achieng'},
          {...jane, 'listing_id': 'tv', 'listing_name': 'Samsung TV', 'peer_id': 'm2', 'peer_name': 'Mary Njeri'},
        ],
      });
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'call mary');
      await run(tester, const Duration(seconds: 5));
      expect(find.text('Who should I call?'), findsOneWidget);

      await tester.tap(find.text('Mary Njeri'));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Call Mary Njeri?'), findsOneWidget);
      expect(sent('/calls/initiate'), isEmpty, reason: 'picking is not confirming');
      await tester.tap(find.text('Call'));
      await run(tester, const Duration(seconds: 1));
      expect((sent('/calls/initiate').single.json as Map)['listing_id'], 'tv');
    });

    testWidgets('an action this build does not know is ignored, the reply is not', (tester) async {
      answer('Done - transferred!', {'type': 'TRANSFER_MONEY', 'amount': 5000});
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'send 5000 to my friend');
      await run(tester, const Duration(seconds: 5));
      expect(find.text('Done - transferred!'), findsOneWidget);
      expect(find.byType(Scaffold), findsOneWidget, reason: 'nowhere to go');
    });

    testWidgets('a guide in the chat: steps, each a tap from where it is done', (tester) async {
      answer("Selling faster: your listings - here's how.", {
        'type': 'GUIDE',
        'guide': 'sell_faster',
        'guide_content': {
          'id': 'sell_faster',
          'title': 'Selling faster: your listings',
          'intro': 'From your own listings, the changes most likely to help:',
          'steps': [
            {'title': 'Check the price of "PS5 Slim"', 'detail': 'KES 90,000 is 20% above the median KES 75,000 of 6 similar Gaming listings.', 'destination': 'seller_dashboard'},
            {'title': 'Answer the buyers of "PS5 Slim"', 'detail': '2 buyer(s) asked about it.', 'destination': 'inbox'},
            {'title': 'Something this build has no screen for', 'destination': 'admin_panel'},
          ],
        },
      });
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'tips to sell faster');
      await run(tester, const Duration(seconds: 3));
      expect(find.text('Selling faster: your listings'), findsOneWidget);
      expect(find.textContaining('20% above the median'), findsOneWidget);
      // A screen this build has no route for is a step without a button.
      expect(find.text('Take me there'), findsNWidgets(2));
      expect(find.textContaining('route /'), findsNothing, reason: 'a guide opens nothing by itself');

      await tester.ensureVisible(find.text('Take me there').last);
      await run(tester, const Duration(milliseconds: 300));
      await tester.tap(find.text('Take me there').last);
      await run(tester, const Duration(seconds: 1));
      expect(find.textContaining('route /inbox'), findsOneWidget);
    });

    // Zeno walking someone through an escrow service (backend
    // zeno_assistant/escrow_walkthrough.py): each step comes with the
    // replies to tap, and the step that opens the service links to it.
    testWidgets('the escrow walkthrough: tap a reply to go on, and the link opens the service', (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? {
              'reply': 'Step 2 of 7 · Buying with Kenya Escrow\n\nOpen Kenya Escrow yourself: go to kenyaescrow.com.',
              'action': null,
              'suggestions': ["Done - what's next?", 'Repeat this step', 'Back'],
              'link': {
                'label': 'Open Kenya Escrow', 'url': 'https://kenyaescrow.com/',
                'provider_id': 'kenyaescrow', 'role': 'buying', 'canonical_domain': 'kenyaescrow.com',
              },
            }
          : null);
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'next');
      await run(tester, const Duration(seconds: 3));
      expect(find.text('Open Kenya Escrow'), findsOneWidget);
      expect(find.text("Done - what's next?"), findsOneWidget);
      expect(find.text('Repeat this step'), findsOneWidget);

      await tester.tap(find.text("Done - what's next?"));
      await run(tester, const Duration(seconds: 1));
      final said = [for (final r in sent('/zeno/assistant/turn')) (r.json as Map)['message']];
      expect(said, ['next', "Done - what's next?"], reason: 'a tapped reply is sent as if typed');
    });

    testWidgets('a question asked from another screen is sent the moment Zeno opens', (tester) async {
      answer("I'll walk you through it, one step at a time.");
      await tester.pumpWidget(app(home: const ZenoScreen(
          animateBackground: false, initialQuery: ZenoScreen.escrowOpener)));
      await run(tester, const Duration(seconds: 2));
      final body = sent('/zeno/assistant/turn').single.json as Map;
      expect(body['message'], ZenoScreen.escrowOpener);
      expect(find.text("I'll walk you through it, one step at a time."), findsOneWidget);
    });

    test('suggestions are bounded, and a link opens only over https', () {
      final turn = ZenoTurnResult.fromJson({
        'reply': 'Which one?',
        'suggestions': ['A', ' B ', '', 42, 'C', 'D', 'E', 'F', 'G', 'x' * 61],
        'link': {'label': 'Open it', 'url': 'http://kenyaescrow.com'},
      });
      expect(turn.suggestions, ['A', 'B', 'C', 'D', 'E', 'F']);
      expect(turn.link, isNull, reason: 'not https');
      expect(ZenoLink.fromJson({'label': 'Open', 'url': 'https://kenyaescrow.com'})!.url.host, 'kenyaescrow.com');
      expect(ZenoLink.fromJson({'label': 'Open', 'url': 'javascript:alert(1)'}), isNull);
    });

    test('a link carries the provider, the side and the domain, and each is read strictly', () {
      final link = ZenoLink.fromJson({
        'label': 'Open Kenya Escrow', 'url': 'https://kenyaescrow.com/',
        'provider_id': 'kenyaescrow', 'role': 'selling', 'canonical_domain': ' KenyaEscrow.com ',
      })!;
      expect(link.providerId, 'kenyaescrow');
      expect(link.role, 'selling');
      expect(link.canonicalDomain, 'kenyaescrow.com');

      // An older server sends none of them: the link is still a link, naming nobody.
      final old = ZenoLink.fromJson({'label': 'Open', 'url': 'https://kenyaescrow.com'})!;
      expect((old.providerId, old.role, old.canonicalDomain), (null, null, null));

      // Anything malformed is "not stated", never a value to act on.
      final odd = ZenoLink.fromJson({
        'label': 'Open', 'url': 'https://kenyaescrow.com', 'provider_id': '../kenyaescrow?x=1',
        'role': 'admin', 'canonical_domain': 42,
      })!;
      expect((odd.providerId, odd.role, odd.canonicalDomain), (null, null, null));
      for (final bad in <Object?>['Kenya Escrow', 'K', '1abc', 'a' * 41, '', 7, null]) {
        expect(ZenoLink.fromJson({'label': 'Open', 'url': 'https://kenyaescrow.com', 'provider_id': bad})!.providerId,
            isNull, reason: '$bad');
      }
    });

    testWidgets('a server from before the assistant still answers, the old way', (tester) async {
      setFakeRoute((uri) {
        if (uri.path == '/zeno/assistant/turn') return const FakeResponse({'detail': 'Not Found'}, statusCode: 404);
        if (uri.path == '/negotiate/chat') return {'role': 'broker', 'content': 'Old Zeno here.'};
        return null;
      });
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'hello');
      await run(tester, const Duration(seconds: 5));
      expect(find.text('Old Zeno here.'), findsOneWidget);
    });
  });

  // Zeno's "Open <provider>" link no longer launches an address. It names a
  // provider and a side; the app looks the provider up in its own directory and
  // opens the preparation step - or refuses, and says why.
  group("Zeno's escrow link goes through the preparation step", () {
    late List<Uri> launched;

    Map<String, dynamic> directory() =>
        jsonDecode(File('test/fixtures/directory_plain.json').readAsStringSync()) as Map<String, dynamic>;

    setUp(() {
      launched = [];
      ScreenCache.debugInstall(store: MemoryCacheStore());
    });

    /// Zeno answers with [link]; the directory answers with [compare] (the
    /// real fixture unless a test says otherwise).
    void zenoOffers(Map<String, dynamic> link, {Object? compare}) => setFakeRoute((uri) {
          if (uri.path == '/zeno/assistant/turn') {
            return {
              'reply': 'Step 2 of 7 · Open the provider yourself.',
              'action': null,
              'suggestions': ['Back'],
              'link': link,
            };
          }
          if (uri.path == '/escrow-providers/compare') return compare ?? directory();
          return null;
        });

    Future<void> openZenoAndTap(WidgetTester tester, String label) async {
      usePhoneView(tester);
      await tester.pumpWidget(app(
        home: ZenoScreen(animateBackground: false, openUrl: (u) async {
          launched.add(u);
          return true;
        }),
      ));
      await run(tester, const Duration(milliseconds: 400));
      await type(tester, 'next');
      await run(tester, const Duration(seconds: 2));
      await tester.tap(find.text(label));
      await run(tester, const Duration(seconds: 1));
    }

    Map<String, dynamic> kenyaEscrowLink({Map<String, dynamic> override = const {}}) => {
          'label': 'Open Kenya Escrow', 'url': 'https://kenyaescrow.com/',
          'provider_id': 'kenyaescrow', 'role': 'selling', 'canonical_domain': 'kenyaescrow.com',
          ...override,
        };

    testWidgets('the link opens preparation for that provider, on the side Zeno established, and opens nothing yet',
        (tester) async {
      zenoOffers(kenyaEscrowLink());
      await openZenoAndTap(tester, 'Open Kenya Escrow');
      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(find.text('Kenya Escrow'), findsWidgets);
      expect(find.text("You'll prepare the buyer's details."), findsOneWidget, reason: 'selling: the other side is the buyer');
      expect(launched, isEmpty, reason: 'tapping the link is not opening the provider');
    });

    testWidgets('Continue opens the directory\u2019s own address for the provider, not the path in the message',
        (tester) async {
      zenoOffers(kenyaEscrowLink(override: {'url': 'https://kenyaescrow.com/some/other/path?utm_source=chat'}));
      await openZenoAndTap(tester, 'Open Kenya Escrow');
      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      await fillAndReview(tester, role: null, phone: '0712345678');
      expect(launched, isEmpty);
      await tapVisible(tester, find.byKey(const Key('prep-continue')));
      expect(launched, [Uri.parse('https://kenyaescrow.com/')]);
    });

    testWidgets('a link with no side leaves the person to say which, and a link from an older server still works',
        (tester) async {
      zenoOffers({'label': 'Open Kenya Escrow', 'url': 'https://kenyaescrow.com'});
      await openZenoAndTap(tester, 'Open Kenya Escrow');
      expect(find.byType(TransactionPreparationScreen), findsOneWidget, reason: 'matched by its address');
      expect(find.textContaining("Say whether you're buying or selling"), findsOneWidget);
      expect(launched, isEmpty);
    });

    for (final (id, name, url) in [
      ('kelele', 'Kelele', 'https://kelele.co.ke/escrow.html'),
      ('aminitrust', 'AminiTrust', 'https://aminitrust.com/'),
      ('tumalock', 'TumaLock', 'https://www.tumalock.com/'),
    ]) {
      testWidgets('$name\u2019s link opens $name\u2019s preparation, and no other provider\u2019s', (tester) async {
        zenoOffers({
          'label': 'Open $name', 'url': url, 'provider_id': id, 'role': 'buying',
          'canonical_domain': Uri.parse(url).host.replaceFirst('www.', ''),
        });
        await openZenoAndTap(tester, 'Open $name');
        expect(find.byType(TransactionPreparationScreen), findsOneWidget);
        expect(tester.widget<Text>(find.byKey(const Key('prep-provider-name'))).data, name);
        expect(find.text("You'll prepare the seller's details."), findsOneWidget, reason: 'buying: the other side is the seller');
        expect(launched, isEmpty);
      });
    }

    group('a link that does not agree with the directory opens nothing', () {
      Future<void> refused(WidgetTester tester, Map<String, dynamic> link, String message, {Object? compare}) async {
        zenoOffers(link, compare: compare);
        await openZenoAndTap(tester, link['label'] as String);
        expect(find.byType(TransactionPreparationScreen), findsNothing);
        expect(find.textContaining(message), findsOneWidget);
        expect(launched, isEmpty);
      }

      testWidgets('an address on another site than the provider\u2019s own', (tester) async {
        await refused(
          tester,
          kenyaEscrowLink(override: {'url': 'https://kenyaescrow.com.evil.example/'}),
          "doesn't match Kenya Escrow's official website",
        );
      });

      testWidgets('the look-alike Escrow Kenya', (tester) async {
        await refused(
          tester,
          kenyaEscrowLink(override: {'url': 'https://escrowkenya.com/'}),
          "doesn't match Kenya Escrow's official website",
        );
      });

      testWidgets('a domain that is not the one the directory has for that id', (tester) async {
        await refused(
          tester,
          kenyaEscrowLink(override: {'canonical_domain': 'kelele.co.ke'}),
          "doesn't match Kenya Escrow's official website",
        );
      });

      testWidgets('a provider that is not on the list (a retired one)', (tester) async {
        await refused(
          tester,
          {
            'label': 'Open E-Confirm', 'url': 'https://econfirm.co.ke/', 'provider_id': 'econfirm',
            'role': 'buying', 'canonical_domain': 'econfirm.co.ke',
          },
          "isn't on Broka's list",
        );
      });

      testWidgets('an older server\u2019s link to an address no listed provider owns', (tester) async {
        await refused(
          tester,
          {'label': 'Open the site', 'url': 'https://econfirm.co.ke'},
          "isn't on Broka's list",
        );
      });

      testWidgets('a directory that cannot be read, so there is nothing to check the link against', (tester) async {
        await refused(
          tester,
          kenyaEscrowLink(),
          "Couldn't confirm that provider's official website",
          compare: const FakeResponse.error(),
        );
      });
    });

    testWidgets('the screen holds no address of its own: nothing in this chat can launch one', (tester) async {
      final src = File('lib/screens/zeno_screen.dart').readAsStringSync();
      expect(src, isNot(contains('launchUrl')));
      expect(src, isNot(contains('package:url_launcher')));
    });
  });

  group('the voice switch', () {
    testWidgets('typed, it starts off: nothing is read aloud until the speaker is tapped', (tester) async {
      ZenoVoiceSound.debugReset();
      await tester.pumpWidget(app());
      await run(tester, const Duration(milliseconds: 400));
      // A reply the user asked to read must not be spoken at them.
      expect(find.byTooltip("Read Zeno's replies aloud"), findsOneWidget);
      expect(find.byTooltip('Mute Zeno'), findsNothing);

      await tester.tap(find.byTooltip("Read Zeno's replies aloud"));
      await run(tester, const Duration(milliseconds: 200));
      expect(find.byTooltip('Mute Zeno'), findsOneWidget);
    });
  });

  group('voice mode', () {
    late FakeSocket socket;
    late FakeRecorder mic;

    /// The session's teardown waits on the fake socket's close, which only
    /// moves in real time, not on the test's clock.
    Future<void> letTeardownFinish(WidgetTester tester) async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await run(tester, const Duration(milliseconds: 200));
    }

    /// A new socket for each connection, so the microphone can be closed
    /// and opened again; [socket] is the live one.
    RealtimeSttProvider fakeVoice() {
      socket = FakeSocket();
      mic = FakeRecorder();
      var first = true;
      return DeepgramSttService(
        microphone: MicrophoneSource(recorder: mic),
        fetchToken: () async => 't',
        connect: (_, __) {
          if (!first) socket = FakeSocket();
          first = false;
          return socket;
        },
      );
    }

    Future<void> say(WidgetTester tester, String words, {Duration then = const Duration(seconds: 2)}) async {
      socket.emit(deepgramResults(words, isFinal: true, speechFinal: true));
      await run(tester, then);
    }

    /// The assistant answering each turn in order.
    void answers(List<Map<String, Object?>> turns) {
      var i = 0;
      setFakeRoute((uri) {
        if (uri.path == '/zeno/assistant/turn') return turns[i++ % turns.length];
        if (uri.path == '/calls/initiate') return {'room_id': 'room-1', 'call_token': 'call-tok'};
        return null;
      });
    }

    testWidgets('the microphone opens full-screen voice, and it closes back to the chat', (tester) async {
      answer('Hi!');
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      expect(find.byType(ZenoOrb), findsNothing);

      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 900));
      expect(find.byType(ZenoOrb), findsOneWidget);
      // Zeno speaks first, with a question (zeno_screen_help.dart).
      expect(session.reply, endsWith('?'));
      expect(find.text(session.reply!), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('End voice'));
      await run(tester, const Duration(milliseconds: 900));
      expect(find.byType(ZenoOrb), findsNothing);
      expect(find.byKey(const Key('zeno-composer')), findsOneWidget);
    });

    // Pause (2026-10-14): the voice screen's labelled Pause button. Closing
    // the microphone used to mean the full-screen view had nothing open to
    // show and docked itself into the pill, so Pause would have looked like
    // the screen being dismissed.
    testWidgets('Pause stops the microphone and keeps the full-screen view until Resume', (tester) async {
      answer('Hi!');
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 900));
      expect(mic.running, isTrue);
      expect(find.text('Pause'), findsOneWidget);
      expect(find.text('End'), findsOneWidget);

      await tester.tap(find.byTooltip('Pause voice'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 600));
      expect(mic.running, isFalse, reason: 'paused means not listening');
      expect(session.docked, isFalse, reason: 'the view stays; it does not shrink into the pill');
      expect(find.byType(ZenoOrb), findsOneWidget);
      expect(find.text('Paused'), findsWidgets);
      expect(find.text('Resume'), findsOneWidget);

      await tester.tap(find.byTooltip('Resume listening'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 900));
      expect(mic.running, isTrue);
      expect(find.text('Paused'), findsNothing);

      await tester.tap(find.byTooltip('End voice'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 600));
      expect(find.byType(ZenoOrb), findsNothing);
    });

    testWidgets('say "open my inbox": heard, answered, the inbox opens - and Zeno stays', (tester) async {
      answer('Opening your inbox.', {'type': 'NAVIGATE', 'destination': 'inbox'});
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));

      socket.emit(deepgramResults('open my', isFinal: false));
      await run(tester, const Duration(milliseconds: 100));
      expect(find.textContaining('open my'), findsWidgets, reason: 'what it hears, as it hears it');
      socket.emit(deepgramResults('open my inbox', isFinal: true, speechFinal: true));
      // The grace period, then the turn goes to Zeno as a spoken one.
      await run(tester, const Duration(milliseconds: 1200));
      final body = sent('/zeno/assistant/turn').single.json as Map;
      expect(body['message'], 'open my inbox');
      expect(body['mode'], 'voice');

      await run(tester, const Duration(seconds: 2));
      expect(find.textContaining('route /inbox'), findsOneWidget);
      // Zeno came along: docked in its pill over the inbox, still listening.
      expect(session.docked, isTrue);
      expect(find.byTooltip('End Zeno'), findsOneWidget);
      expect(mic.running, isTrue);
      expect(find.byType(ZenoOrb), findsOneWidget, reason: "the pill's orb; the full view has gone");

      await tester.tap(find.byTooltip('End Zeno'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 500));
      expect(mic.running, isFalse);
      expect(find.byType(ZenoOrb), findsNothing);
    });

    testWidgets('a spoken call still waits for a tap', (tester) async {
      answer('Calling Jane - just confirm.',
          {'type': 'CALL', 'contact': 'jane', 'call_type': 'audio', 'target': jane});
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      socket.emit(deepgramResults('call jane', isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 3));

      expect(find.byType(ZenoOrb), findsOneWidget, reason: 'still in voice mode');
      expect(find.text('Call Jane Wanjiru?'), findsWidgets);
      expect(sent('/calls/initiate'), isEmpty);
      // "yes" out loud is not a confirmation: a misheard word must never
      // place a call.
      socket.emit(deepgramResults('yes', isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 2));
      expect(sent('/calls/initiate'), isEmpty);

      await tester.tap(find.text('Call').last);
      await run(tester, const Duration(seconds: 1));
      expect(sent('/calls/initiate'), hasLength(1));
      await letTeardownFinish(tester);
      expect(mic.running, isFalse, reason: 'the call needs the microphone');
      expect(session.isActive, isFalse, reason: 'and Zeno does not wait over the call');
      expect(find.textContaining('route /voip-call'), findsOneWidget);
    });

    testWidgets('a conversation: Zeno answers, then hears the next thing said', (tester) async {
      var turn = 0;
      setFakeRoute((uri) {
        if (uri.path != '/zeno/assistant/turn') return null;
        turn++;
        return turn == 1
            ? {'reply': 'About 850K to 950K. Want me to find you one?', 'action': null}
            : {'reply': 'Handing that to the Buying Agent.', 'action': {'type': 'FIND_FOR_ME', 'query': 'toyota axio 2014'}};
      });
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      // Spoken replies are out of this test: the TTS player is a singleton,
      // and in a test isolate it carries over from earlier tests. What is
      // under test is the loop; the microphone during Zeno's voice has its
      // own test below.
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));

      socket.emit(deepgramResults("what's a fair price for a 2014 axio", isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 2));
      expect(find.text('About 850K to 950K. Want me to find you one?'), findsWidgets);

      socket.emit(deepgramResults('yes find me one', isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 3));
      final said = [for (final r in sent('/zeno/assistant/turn')) (r.json as Map)['message']];
      expect(said, ["what's a fair price for a 2014 axio", 'yes find me one']);
      final second = sent('/zeno/assistant/turn').last.json as Map;
      expect((second['history'] as List).map((h) => (h as Map)['content']),
          contains('About 850K to 950K. Want me to find you one?'));
      await run(tester, const Duration(seconds: 3));
      expect(find.byType(ZenoScreen, skipOffstage: false), findsNWidgets(2),
          reason: 'the Buying Agent opened on top');
      // It has a voice of its own: Zeno hands over rather than talk over it.
      expect(session.isActive, isFalse);
      await letTeardownFinish(tester);
      expect(mic.running, isFalse);
    });

    testWidgets('holding the Zeno tab opens straight into voice', (tester) async {
      answer('Hi!');
      await tester.pumpWidget(app(
          home: ZenoScreen(animateBackground: false, startInVoice: true, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 900));
      expect(find.byType(ZenoOrb), findsOneWidget);
      await tester.tap(find.byTooltip('End voice'));
      await run(tester, const Duration(milliseconds: 900));
    });

    testWidgets('fits a 320dp phone at 1.3x text without overflow', (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      answer('Calling Jane - just confirm.',
          {'type': 'CALL', 'contact': 'jane', 'call_type': 'video', 'target': jane});
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(320, 568), textScaler: TextScaler.linear(1.3)),
        child: app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())),
      ));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      socket.emit(deepgramResults('video call jane', isFinal: true, speechFinal: true));
      await run(tester, const Duration(seconds: 3));
      expect(find.byType(ZenoLiveOverlay), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('End voice'));
      await run(tester, const Duration(milliseconds: 900));
    });

    testWidgets('Zeno stays: the dashboard, a search from there, then the inbox - one conversation', (tester) async {
      // The request that started this: "open my dashboard", and Zeno is
      // still there to be told to search, and then to switch to the inbox.
      answers([
        {'reply': 'Opening your dashboard.', 'action': {'type': 'NAVIGATE', 'destination': 'seller_dashboard'}},
        {'reply': 'Searching for "ps5".', 'action': {'type': 'SEARCH', 'query': 'ps5'}},
        {'reply': 'Opening your inbox.', 'action': {'type': 'NAVIGATE', 'destination': 'inbox'}},
      ]);
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));

      await say(tester, 'open my dashboard', then: const Duration(seconds: 3));
      expect(find.textContaining('route /seller-dashboard'), findsOneWidget);
      expect(session.docked && mic.running, isTrue);

      await say(tester, 'search for a ps5', then: const Duration(seconds: 3));
      expect(tester.widget<ListingSearchScreen>(find.byType(ListingSearchScreen)).initialQuery, 'ps5');
      // Swapped for the dashboard, not piled on it: back goes to where the
      // user was before Zeno started opening things.
      expect(find.textContaining('route /seller-dashboard', skipOffstage: false), findsNothing);

      await say(tester, 'now switch to my inbox', then: const Duration(seconds: 3));
      expect(find.textContaining('route /inbox'), findsOneWidget);
      expect(find.byType(ListingSearchScreen, skipOffstage: false), findsNothing);
      expect(session.docked && mic.running, isTrue, reason: 'still listening, three screens later');

      // One conversation: each turn had the ones before it.
      final third = sent('/zeno/assistant/turn').last.json as Map;
      expect((third['history'] as List).map((h) => (h as Map)['content']),
          containsAll(['open my dashboard', 'Opening your dashboard.', 'search for a ps5']));

      // ...and it is the Zeno tab's: back there, it is in the chat, and
      // saved with it.
      tester.state<NavigatorState>(find.byType(Navigator).first).pop();
      await run(tester, const Duration(seconds: 1));
      expect(find.text('now switch to my inbox'), findsOneWidget);
      final saved = await tester.runAsync(() => ZenoChatStore.load('assistant'));
      expect(saved!.turns.map((t) => t.content), containsAllInOrder([
        'open my dashboard', 'Opening your dashboard.',
        'search for a ps5', 'Searching for "ps5".',
        'now switch to my inbox', 'Opening your inbox.',
      ]));

      await tester.tap(find.byTooltip('End Zeno'));
      await letTeardownFinish(tester);
      expect(mic.running, isFalse);
    });

    testWidgets('the pill: type instead, and the turn goes through the same session', (tester) async {
      answers([
        {'reply': 'Opening your inbox.', 'action': {'type': 'NAVIGATE', 'destination': 'inbox'}},
        {'reply': 'Opening Settings.', 'action': {'type': 'NAVIGATE', 'destination': 'settings'}},
      ]);
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      await say(tester, 'open my inbox', then: const Duration(seconds: 3));

      await tester.tap(find.byTooltip('Type to Zeno'));
      await letTeardownFinish(tester);
      expect(mic.running, isFalse, reason: 'it would take what is said while typing');
      await tester.enterText(find.byKey(const Key('zeno-pill-field')), 'open settings');
      await tester.tap(find.byTooltip('Send to Zeno'));
      await run(tester, const Duration(seconds: 3));
      expect((sent('/zeno/assistant/turn').last.json as Map)['message'], 'open settings');
      expect(find.textContaining('route /settings'), findsOneWidget);
      expect(session.isActive, isTrue);

      // And back to talking.
      await tester.tap(find.byTooltip('Talk to Zeno'));
      // The last session's socket closes first, in real time.
      await letTeardownFinish(tester);
      expect(mic.running, isTrue);
      expect(mic.startCount, 2);
      await tester.tap(find.byTooltip('End Zeno'));
      await letTeardownFinish(tester);
    });

    testWidgets('another voice session takes the microphone; Zeno waits with "Tap to talk"', (tester) async {
      answer('Opening your inbox.', {'type': 'NAVIGATE', 'destination': 'inbox'});
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      await say(tester, 'open my inbox', then: const Duration(seconds: 3));
      expect(mic.running, isTrue);

      // A voice note in the negotiation room, say.
      await tester.runAsync(ZenoVoiceController.releaseMicrophone);
      await letTeardownFinish(tester);
      expect(mic.running, isFalse);
      expect(session.isActive, isTrue);
      expect(find.text('TAP TO TALK'), findsOneWidget);

      await tester.tap(find.byTooltip('Talk to Zeno'));
      await run(tester, const Duration(milliseconds: 600));
      expect(mic.running, isTrue);
      await tester.tap(find.byTooltip('End Zeno'));
      await letTeardownFinish(tester);
    });

    testWidgets('voice without a plan: Zeno says why in words, stops listening, and offers Text Mode', (tester) async {
      // The server refuses a spoken turn with a 402 (premium/entitlements.py).
      // It used to read as "I couldn't reach Zeno", and the microphone
      // stayed open for every next sentence to be refused the same way.
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? const FakeResponse({'detail': {
              'code': 'PREMIUM_REQUIRED', 'feature': 'voice_requests', 'plan': null, 'upgrade_to': 'plus',
              'message': 'Talking to Zeno in voice mode is part of BROKA Plus - from KES 169 a month.'}},
              statusCode: 402)
          : null);
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      await say(tester, 'open my inbox');
      await letTeardownFinish(tester);

      expect(find.textContaining('part of BROKA Plus'), findsWidgets);
      expect(find.textContaining("couldn't reach Zeno"), findsNothing);
      expect(mic.running, isFalse);
      expect(session.isActive, isTrue, reason: 'the answer stays on screen to read');
      // 2026-12-11: the full view stays up to say so, with the way on -
      // typing is never refused for it.
      expect(session.expanded && session.voiceUsedUp, isTrue);
      expect(find.byKey(const Key('zeno-voice-text-mode')), findsOneWidget);
      expect(find.text('Voice renews at midnight'), findsOneWidget);
      await tester.tap(find.byTooltip('End voice'));
      await run(tester, const Duration(milliseconds: 600));
      expect(session.isActive, isFalse);
    });

    testWidgets("in the Zeno tab, voice mode's keyboard is the tab's own composer, as before", (tester) async {
      answer('Hi!');
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 900));
      expect(mic.running, isTrue);
      await tester.tap(find.text('Tap to show keyboard'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 900));
      expect(mic.running, isFalse);
      expect(session.isActive, isFalse);
      expect(find.byKey(const Key('zeno-text-chat')), findsNothing, reason: 'not a second chat over the first');
      final composer = tester.widget<TextField>(find.byKey(const Key('zeno-composer')));
      expect(composer.focusNode!.hasFocus, isTrue);
    });

    testWidgets('a long silence over a screen Zeno opened: it checks in, then stops the microphone',
        (tester) async {
      answer('Opening your inbox.', {'type': 'NAVIGATE', 'destination': 'inbox'});
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      await say(tester, 'open my inbox', then: const Duration(seconds: 3));

      await tester.pump(const Duration(seconds: 30));
      expect(mic.running, isTrue);
      expect(session.reply, 'Opening your inbox.');
      // The user is reading the inbox: one check-in, and still listening.
      await tester.pump(ZenoSession.browsingCheckInAfter);
      expect(mic.running, isTrue);
      expect(session.reply, isNot('Opening your inbox.'), reason: 'Zeno checked in');
      await tester.pump(ZenoSession.browsingRestAfter);
      await letTeardownFinish(tester);
      expect(mic.running, isFalse, reason: 'the speech provider bills by the minute');
      expect(session.isActive, isTrue);
      expect(find.text('TAP TO TALK'), findsOneWidget);
      await tester.tap(find.byTooltip('End Zeno'));
      await run(tester, const Duration(milliseconds: 600));
    });

    testWidgets('the app leaving the foreground ends it', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      answer('Hi!');
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      expect(mic.running, isTrue);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await letTeardownFinish(tester);
      expect(session.isActive, isFalse);
      expect(mic.running, isFalse, reason: 'nothing listens from the background');
    });

    testWidgets('started from anywhere, what is said lands in the Zeno tab', (tester) async {
      answer('Hey! What can I do?');
      final voice = fakeVoice();
      await tester.pumpWidget(app(
        home: Builder(
          builder: (context) => Scaffold(
            body: Center(
              child: TextButton(
                onPressed: () => ZenoSession.maybeOf(context)!.start(service: voice, muted: true),
                child: const Text('hold the Zeno tab'),
              ),
            ),
          ),
        ),
      ));
      await tester.tap(find.text('hold the Zeno tab'));
      await run(tester, const Duration(milliseconds: 900));
      expect(find.byType(ZenoOrb), findsOneWidget);
      await say(tester, 'hi zeno');
      expect(find.text('Hey! What can I do?'), findsWidgets);
      await tester.tap(find.byTooltip('End voice'));
      await letTeardownFinish(tester);

      // The Zeno tab, opened afterwards, has the exchange.
      tester.state<NavigatorState>(find.byType(Navigator).first).push(
          MaterialPageRoute<void>(builder: (_) => const ZenoScreen(animateBackground: false)));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 100)));
      await run(tester, const Duration(seconds: 1));
      expect(find.text('hi zeno'), findsOneWidget);
      expect(find.text('Hey! What can I do?'), findsOneWidget);
    });

    testWidgets('a guide in voice mode: step by step, with Zeno along', (tester) async {
      answer("Open your online store - here's how.", {
        'type': 'GUIDE',
        'guide': 'open_store',
        'guide_content': {
          'id': 'open_store',
          'title': 'Open your online store',
          'intro': 'A store gives your business its own page on BROKA. Four steps:',
          'steps': [
            {'title': 'Open store setup', 'detail': 'It asks a few business questions first.', 'destination': 'store_setup'},
            {'title': 'Name it and brand it', 'detail': 'A clear name and a logo.'},
            {'title': 'Share your link', 'detail': 'broka.co.ke/store/your-name'},
          ],
        },
      });
      await tester.pumpWidget(app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      await say(tester, 'how do I open a store', then: const Duration(seconds: 3));

      // A guide is read, not run: nothing opens until a step is tapped.
      expect(find.byType(ZenoGuideCard), findsWidgets);
      expect(find.text('Open store setup'), findsWidgets);
      expect(find.textContaining('route /'), findsNothing);
      expect(session.expanded, isTrue);

      await tester.tap(find.text('Take me there').last);
      await run(tester, const Duration(seconds: 1));
      expect(find.textContaining('route /store-setup'), findsOneWidget);
      // The guide comes along, folded above the pill, one step ticked.
      expect(session.docked && mic.running, isTrue);
      expect(find.text('Next: Name it and brand it'), findsOneWidget);
      await tester.tap(find.text('Next: Name it and brand it'));
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('1 of 3 done'), findsOneWidget);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('End Zeno'));
      await letTeardownFinish(tester);
    });

    testWidgets('the pill fits a 320dp phone at 1.3x text', (tester) async {
      tester.view.physicalSize = const Size(320, 568);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      answer('Opening your inbox and everything in it, all of your conversations with buyers and sellers.',
          {'type': 'NAVIGATE', 'destination': 'inbox'});
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(320, 568), textScaler: TextScaler.linear(1.3)),
        child: app(home: ZenoScreen(animateBackground: false, voiceService: fakeVoice())),
      ));
      await run(tester, const Duration(milliseconds: 400));
      await tester.tap(find.byIcon(Icons.mic_none_rounded));
      await run(tester, const Duration(milliseconds: 600));
      await say(tester, 'open my inbox', then: const Duration(seconds: 3));
      expect(find.byTooltip('End Zeno'), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.tap(find.byTooltip('End Zeno'));
      await letTeardownFinish(tester);
    });
  });

  group("Zeno's own voice is not the user's", () {
    test('what the microphone hears while Zeno speaks is dropped', () async {
      // The session stays open while Zeno talks, through the speaker, into
      // the same microphone. That used to land Zeno's reply in the box and
      // send it straight back to Zeno as the user's next turn.
      final socket = FakeSocket();
      final heard = <String>[];
      final c = ZenoVoiceController(
        onSubmit: (t) async => heard.add(t),
        languageKey: () => 'english',
        service: DeepgramSttService(
          microphone: MicrophoneSource(recorder: FakeRecorder()),
          fetchToken: () async => 't',
          connect: (_, __) => socket,
        ),
      );
      await c.open();
      c.setZenoSpeaking(true);
      socket.emit(deepgramResults('Opening your', isFinal: false));
      socket.emit(deepgramResults('Opening your inbox', isFinal: true, speechFinal: true));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(heard, isEmpty);
      expect(c.transcript.text, isEmpty);
      expect(c.interim, isEmpty);

      // The provider's final text for Zeno's last words lands just after
      // the audio stops.
      c.setZenoSpeaking(false);
      socket.emit(deepgramResults('your inbox', isFinal: true, speechFinal: true));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(heard, isEmpty);

      // And then the user is heard again.
      socket.emit(deepgramResults('thanks Zeno', isFinal: true, speechFinal: true));
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      expect(heard, ['thanks Zeno']);
      c.dispose();
    });
  });

  group('the microphone', () {
    test('opened again while the last close is still finishing, it really listens', () async {
      // The pill's "Tap to talk" a moment after its microphone stopped: the
      // provider was still closing its socket, ignored the start, and the
      // card said "Listening" over a microphone that never opened.
      final mic = FakeRecorder();
      final c = ZenoVoiceController(
        onSubmit: (_) async {},
        languageKey: () => 'english',
        service: DeepgramSttService(
          microphone: MicrophoneSource(recorder: mic),
          fetchToken: () async => 't',
          connect: (_, __) => FakeSocket(),
        ),
      );
      await c.open();
      expect(mic.startCount, 1);
      unawaited(c.close());
      await c.open();
      expect(c.state, VoiceSessionState.listening);
      expect(mic.startCount, 2, reason: 'a second session, not a deaf one');
      expect(mic.running, isTrue);
      c.dispose();
    });

    test('one voice session holds the microphone at a time', () async {
      ZenoVoiceController make(FakeRecorder mic) => ZenoVoiceController(
            onSubmit: (_) async {},
            languageKey: () => 'english',
            service: DeepgramSttService(
              microphone: MicrophoneSource(recorder: mic),
              fetchToken: () async => 't',
              connect: (_, __) => FakeSocket(),
            ),
          );
      final zenoMic = FakeRecorder();
      final cardMic = FakeRecorder();
      final zeno = make(zenoMic);
      final card = make(cardMic);
      await zeno.open();
      await card.open();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(zeno.isOpen, isFalse);
      expect(zenoMic.running, isFalse);
      expect(cardMic.running, isTrue);
      zeno.dispose();
      card.dispose();
    });
  });

  // 2026-12-11: BROKA's own voice screen - the halo orb, the status capsule,
  // the tray of controls - and what must not move on it.
  group('voice mode, as BROKA draws it', () {
    late FakeSocket socket;
    late FakeRecorder mic;
    const plain = Scaffold(body: Center(child: Text('Home')));
    final orb = find.byKey(const Key('zeno-voice-orb'));
    final tray = find.byKey(const Key('zeno-voice-controls'));

    Future<void> letTeardownFinish(WidgetTester tester) async {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await run(tester, const Duration(milliseconds: 200));
    }

    RealtimeSttProvider fakeVoice({bool permitted = true}) {
      socket = FakeSocket();
      mic = FakeRecorder(permitted: permitted);
      var first = true;
      return DeepgramSttService(
        microphone: MicrophoneSource(recorder: mic),
        fetchToken: () async => 't',
        connect: (_, __) {
          if (!first) socket = FakeSocket();
          first = false;
          return socket;
        },
      );
    }

    Future<void> openVoice(WidgetTester tester, {RealtimeSttProvider? service}) async {
      await session.start(service: service ?? fakeVoice(), muted: true);
      await run(tester, const Duration(milliseconds: 900));
    }

    Future<void> say(WidgetTester tester, String words, {Duration then = const Duration(seconds: 2)}) async {
      socket.emit(deepgramResults(words, isFinal: true, speechFinal: true));
      await run(tester, then);
    }

    testWidgets('the orb and the controls keep their place and size: listening, hearing, thinking, speaking, paused',
        (tester) async {
      setFakeRoute((uri) => uri.path == '/zeno/assistant/turn'
          ? const FakeResponse({'reply': 'About 850K to 950K. Want me to find you one?', 'action': null},
              delay: Duration(seconds: 4))
          : null);
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      final pause = find.byKey(const Key('zeno-voice-pause'));
      final end = find.byKey(const Key('zeno-voice-end'));
      final seen = <String, List<Rect>>{};
      void note(String state) =>
          seen[state] = [tester.getRect(orb), tester.getRect(tray), tester.getRect(pause), tester.getRect(end)];

      expect(find.text('Zeno is listening…'), findsOneWidget);
      expect(session.reply, isNotNull, reason: 'Zeno opened the conversation');
      note('listening');

      socket.emit(deepgramResults(
          'what is a fair price for a 2014 toyota axio with low mileage that was imported last year and has '
          'had one owner since then in nairobi',
          isFinal: false));
      await run(tester, const Duration(milliseconds: 300));
      note('hearing a long sentence');

      await say(tester, 'what is a fair price for a 2014 axio', then: const Duration(milliseconds: 1500));
      expect(session.thinking, isTrue);
      expect(find.text('Zeno is thinking…'), findsOneWidget);
      note('thinking');

      await run(tester, const Duration(seconds: 4));
      expect(find.text('About 850K to 950K. Want me to find you one?'), findsOneWidget);
      session.voice!.setZenoSpeaking(true);
      await run(tester, const Duration(milliseconds: 400));
      expect(find.text('Zeno is speaking…'), findsOneWidget);
      expect(find.text('Tap to interrupt'), findsOneWidget);
      note('speaking');
      session.voice!.setZenoSpeaking(false);

      await tester.tap(find.byTooltip('Pause voice'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Resume'), findsOneWidget);
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget, reason: "Resume's play symbol");
      expect(find.text('Paused'), findsWidgets);
      note('paused');

      final first = seen['listening']!;
      for (final MapEntry(key: state, value: rects) in seen.entries) {
        _samePlace(rects[0], first[0], reason: 'the orb moved or changed size while $state');
        expect(rects[1], first[1], reason: 'the controls moved while $state');
        expect(rects[2], first[2], reason: 'Pause/Resume moved while $state');
        expect(rects[3], first[3], reason: 'End moved while $state');
      }

      await tester.tap(find.byTooltip('Resume listening'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 900));
      expect(mic.running, isTrue);
      expect(tester.getRect(pause), first[2], reason: 'and back again, in the same circle');

      await tester.tap(find.byTooltip('End voice'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 900));
      expect(session.isActive, isFalse, reason: 'End ends the session');
      expect(mic.running, isFalse);
      expect(orb, findsNothing);
    });

    testWidgets("BROKA's mark at the top, and no telephone anywhere", (tester) async {
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      expect(find.text('BROKA'), findsOneWidget);
      expect(find.text('INTELLIGENT COMMERCE'), findsOneWidget);
      expect(find.image(const AssetImage('assets/images/broka_icon.png')), findsOneWidget,
          reason: "BROKA's own mark, not a drawn stand-in");
      expect(find.byTooltip('Voice settings'), findsOneWidget);
      expect(find.byTooltip('Minimize Zeno'), findsOneWidget);
      for (final phone in const [
        Icons.call, Icons.call_rounded, Icons.call_end, Icons.call_end_rounded, Icons.phone,
        Icons.phone_rounded, Icons.phone_in_talk_rounded, Icons.local_phone_rounded,
      ]) {
        expect(find.byIcon(phone), findsNothing);
      }
      expect(find.textContaining('Kimi'), findsNothing);
      expect(find.text('End'), findsOneWidget);
      // The chevron minimises: the session goes on, listening, in its pill.
      await tester.tap(find.byTooltip('Minimize Zeno'));
      await run(tester, const Duration(milliseconds: 900));
      expect(session.docked, isTrue);
      expect(mic.running, isTrue);
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets("captions and Zeno's voice are in the settings, and still work", (tester) async {
      answer('Hi! What can I find for you?');
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      await say(tester, 'hi zeno');
      expect(find.text('Hi! What can I find for you?'), findsOneWidget);

      await tester.tap(find.byTooltip('Voice settings'));
      await run(tester, const Duration(milliseconds: 300));
      expect(find.byKey(const Key('zeno-voice-settings')), findsOneWidget);
      Finder toggle(String key) => find.descendant(of: find.byKey(Key(key)), matching: find.byType(Switch));

      await tester.tap(toggle('zeno-voice-captions-switch'));
      await run(tester, const Duration(milliseconds: 500));
      expect(find.text('Hi! What can I find for you?'), findsNothing, reason: 'captions off');
      expect(orb, findsOneWidget);

      expect(session.muted, isTrue);
      await tester.tap(toggle('zeno-voice-sound-switch'));
      await run(tester, const Duration(milliseconds: 300));
      expect(session.muted, isFalse, reason: "Zeno's voice on");
      await tester.tap(toggle('zeno-voice-sound-switch'));
      await run(tester, const Duration(milliseconds: 300));
      expect(session.muted, isTrue);

      await tester.tap(toggle('zeno-voice-captions-switch'));
      await run(tester, const Duration(milliseconds: 500));
      expect(find.text('Hi! What can I find for you?'), findsOneWidget, reason: 'captions back');
      // A tap anywhere else puts the settings away.
      await tester.tapAt(const Offset(40, 300));
      await run(tester, const Duration(milliseconds: 300));
      expect(find.byKey(const Key('zeno-voice-settings')), findsNothing);
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('the keyboard stops the microphone first, and the conversation goes on in Text Mode', (tester) async {
      answer('Sure - what kind of phone?');
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      await say(tester, 'find me a phone');
      expect(mic.running, isTrue);

      await tester.tap(find.text('Tap to show keyboard'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(seconds: 1));
      expect(mic.running, isFalse, reason: 'it would take what is said while typing');
      expect(session.chatting && session.textMode, isTrue);
      expect(find.byKey(const Key('zeno-text-chat')), findsOneWidget);
      // The conversation came along: Zeno's answer over the bar, and what
      // was said in the history of the next turn (below).
      expect(find.text('Sure - what kind of phone?'), findsOneWidget);
      expect(find.text('Home'), findsOneWidget, reason: 'over the same screen');

      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'an iPhone');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      final last = sent('/zeno/assistant/turn').last.json as Map;
      expect(last['message'], 'an iPhone');
      expect(last['mode'], 'text');
      expect((last['history'] as List).map((h) => (h as Map)['content']), contains('find me a phone'));
      expect(mic.startCount, 1, reason: 'the microphone was not opened again');
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('a denied microphone and a reconnecting voice say so, in words that can be read', (tester) async {
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester, service: fakeVoice(permitted: false));
      expect(find.textContaining('Microphone access is needed'), findsOneWidget);
      expect(find.text('Voice stopped'), findsOneWidget);
      expect(find.textContaining('Tap Zeno to try again'), findsOneWidget);
      // Reported 2026-12-13: "ASSEMBLYAI_HANDSHAKE_TIMEOUT" under the error.
      // The code is kept for the log, never drawn.
      expect(session.voice!.errorReference, isNotNull);
      expect(find.textContaining(session.voice!.errorReference!, findRichText: true), findsNothing);
      expect(find.textContaining(RegExp(r'[A-Z]{3,}_[A-Z_]{3,}'), findRichText: true), findsNothing);
      session.end();
      await letTeardownFinish(tester);

      // A new app, so a new session with a new voice of its own.
      final scripted = _ScriptedVoice();
      addTearDown(scripted.close);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester, service: scripted);
      expect(find.text('Zeno is listening…'), findsOneWidget);
      scripted.reconnects.add(true);
      await run(tester, const Duration(milliseconds: 400));
      expect(find.text('Reconnecting…'), findsOneWidget);
      expect(tester.takeException(), isNull);
      scripted.reconnects.add(false);
      await run(tester, const Duration(milliseconds: 400));
      expect(find.text('Zeno is listening…'), findsOneWidget);
      session.end();
      await letTeardownFinish(tester);
    });

    for (final (name, size, scale) in const [
      ('a 320dp phone at 1.3x text', Size(320, 568), 1.3),
      ('a 360x800 phone', Size(360, 800), 1.0),
      ('a 432x960 phone', Size(432, 960), 1.0),
      ('a tablet', Size(800, 1280), 1.0),
    ]) {
      testWidgets('fits $name: nothing overflows, the controls stay on screen, the orb in the middle',
          (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);
        answer('Calling Jane - just confirm.',
            {'type': 'CALL', 'contact': 'jane', 'call_type': 'video', 'target': jane});
        await tester.pumpWidget(MediaQuery(
          data: MediaQueryData(size: size, textScaler: TextScaler.linear(scale)),
          child: app(home: plain),
        ));
        await openVoice(tester);
        final before = tester.getRect(orb);
        await say(tester, 'video call jane', then: const Duration(seconds: 3));
        expect(find.text('Video call Jane Wanjiru?'), findsWidgets, reason: 'the card, over the orb');
        expect(tester.takeException(), isNull);
        _samePlace(tester.getRect(orb), before, reason: 'the card moved the orb');
        final controls = tester.getRect(tray);
        expect(controls.bottom, lessThanOrEqualTo(size.height));
        expect(controls.top, greaterThan(before.top), reason: 'under the stage, on screen');
        expect(tester.getRect(find.text('Tap to show keyboard')).bottom, lessThanOrEqualTo(size.height));
        expect(before.center.dx, closeTo(size.width / 2, 1.6), reason: 'centred, give or take its float');
        session.end();
        await letTeardownFinish(tester);
      });
    }

    testWidgets('with reduced motion: drawn still, and every control works', (tester) async {
      answer('Hi! What can I find for you?');
      await tester.pumpWidget(MediaQuery(
        data: const MediaQueryData(size: Size(393, 873), disableAnimations: true),
        child: app(home: plain),
      ));
      await openVoice(tester);
      expect(orb, findsOneWidget, reason: 'there at once, no reveal to wait for');
      await say(tester, 'hi zeno');
      expect(find.text('Hi! What can I find for you?'), findsOneWidget);
      final where = tester.getRect(orb);
      // Nothing on it moves by itself: no frame is asked for while it waits.
      await tester.pump(const Duration(seconds: 1));
      expect(tester.binding.hasScheduledFrame, isFalse);
      await tester.tap(find.byTooltip('Pause voice'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 300));
      expect(find.text('Resume'), findsOneWidget);
      expect(tester.getRect(orb), where);
      await tester.tap(find.byTooltip('Resume listening'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 300));
      expect(mic.running, isTrue);
      await tester.tap(find.text('Tap to show keyboard'));
      await letTeardownFinish(tester);
      await run(tester, const Duration(milliseconds: 300));
      expect(session.chatting, isTrue);
      expect(find.byKey(const Key('zeno-text-chat')), findsOneWidget);
      expect(tester.takeException(), isNull);
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('Zeno opens voice mode with a question, aloud, and a different one next time', (tester) async {
      // 2026-12-13: Zeno starts the conversation, rather than waiting under a
      // greeting and a "Try saying" example.
      ZenoScreenHelp.debugReset();
      ZenoGreetings.debugReset();
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      final first = session.reply!;
      expect(first, endsWith('?'), reason: 'a question, easy to answer');
      expect(first.split(' ').length, lessThan(16), reason: 'short, to be said aloud');
      expect(find.text(first), findsOneWidget);
      expect(find.byKey(const Key('zeno-voice-tip')), findsNothing, reason: 'Zeno talks; no example under it');
      expect(mic.running, isTrue);
      // The user's answer is read against it: the opener leads the history.
      answer('New or used?');
      await say(tester, 'a phone');
      final asked = sent('/zeno/assistant/turn').last.json as Map;
      expect((asked['history'] as List).first, {'role': 'assistant', 'content': first});
      session.end();
      await letTeardownFinish(tester);

      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      expect(session.reply, isNot(first), reason: 'not the same opener twice running');
      session.end();
      await letTeardownFinish(tester);
    });

    // 2026-12-14, from a phone: voice mode greeted a Swahili user with
    // "Karibu tena, Xavier! Unatafuta nini leo?", read out by the English
    // voice. No Swahili voice or speech recognition is good enough yet:
    // voice mode is English only; Text Mode keeps the user's language.
    testWidgets('voice mode is English for a Swahili user: what it says, hears and asks in', (tester) async {
      ApiService.currentUserLanguage = 'swahili';
      addTearDown(() => ApiService.currentUserLanguage = 'english');
      answer('Sure - what are you looking for?');
      final tts = HandPlayedTts();
      final heardIn = <Uri>[];
      socket = FakeSocket();
      mic = FakeRecorder();
      await tester.pumpWidget(app(home: plain, tts: tts));
      await session.start(
        service: DeepgramSttService(
          microphone: MicrophoneSource(recorder: mic),
          fetchToken: () async => 't',
          connect: (uri, __) {
            heardIn.add(uri);
            return socket;
          },
        ),
        muted: false,
      );
      await run(tester, const Duration(milliseconds: 600));
      final opener = tts.said.single;
      for (final word in ['Karibu', 'Habari', 'Sasa', 'Mambo', 'Niaje', 'Unatafuta', 'Nikutafutie']) {
        expect(opener, isNot(contains(word)), reason: opener);
      }
      expect(heardIn.last.queryParameters['language'], startsWith('en'), reason: 'listened to in English');
      tts.start();
      await run(tester, const Duration(milliseconds: 200));
      tts.finish();
      await run(tester, const Duration(seconds: 1));
      await say(tester, 'find me a phone');
      expect((sent('/zeno/assistant/turn').last.json as Map)['language'], 'english');
      session.end();
      await letTeardownFinish(tester);

      // Typed, the user's language.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(home: plain));
      session.startText();
      await run(tester, const Duration(milliseconds: 600));
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'nataka simu');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await run(tester, const Duration(seconds: 3));
      expect((sent('/zeno/assistant/turn').last.json as Map)['language'], 'swahili');
      session.end();
      await run(tester, const Duration(milliseconds: 600));
    });

    // 2026-12-14, from a phone: "First the actual AI response is displayed
    // followed by the same response which is now coupled with the voice."
    // The opening went up whole while its audio was fetched, then was wiped
    // and written out again as Zeno said it - and before it, the view's own
    // hello sat in the sphere while the microphone connected. A reply whose
    // audio took longer than the 3.5 s its words wait was shown twice too.
    final aQuestion = find.byWidgetPredicate(
        (w) => w is Text && (w.data ?? w.textSpan?.toPlainText() ?? '').trim().endsWith('?'));

    testWidgets("voice opens on Zeno's own hello, written out as it is said - never shown whole first",
        (tester) async {
      final tts = HandPlayedTts();
      final token = Completer<String>();
      socket = FakeSocket();
      mic = FakeRecorder();
      await tester.pumpWidget(app(home: plain, tts: tts));
      final starting = session.start(
        service: DeepgramSttService(
          microphone: MicrophoneSource(recorder: mic),
          fetchToken: () => token.future,
          connect: (_, __) => socket,
        ),
        muted: false,
      );
      await run(tester, const Duration(milliseconds: 600));
      expect(find.text('Zeno is waking up…'), findsOneWidget);
      // Every hello ends with a question (see "Zeno's hello"), as Zeno's
      // own opening does.
      expect(aQuestion, findsNothing, reason: 'no hello of the view\'s own while the microphone connects');

      token.complete('t');
      await starting;
      await run(tester, const Duration(milliseconds: 600));
      final opener = tts.said.single;
      expect(opener, endsWith('?'));
      expect(session.reply, isNull, reason: 'its words wait for its voice');
      expect(aQuestion, findsNothing);

      tts.start();
      await run(tester, const Duration(milliseconds: 400));
      expect(session.reply, opener);
      expect(captionShown(tester, opener), isEmpty, reason: 'written from the first word, as it is said');
      tts.reach(0.5);
      await run(tester, const Duration(milliseconds: 100));
      expect(captionShown(tester, opener), allOf(isNotEmpty, isNot(opener)));
      tts.finish();
      await run(tester, const Duration(milliseconds: 400));
      expect(captionShown(tester, opener), opener);
      expect(aQuestion, findsOneWidget, reason: 'one hello');
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('a reply whose voice is late goes up whole, and stays whole when the voice comes', (tester) async {
      const reply = 'About 850K to 950K. Want me to find you one?';
      answer(reply);
      final tts = HandPlayedTts();
      await tester.pumpWidget(app(home: plain, tts: tts));
      await session.start(service: fakeVoice(), muted: false);
      await run(tester, const Duration(milliseconds: 600));
      // Zeno's opening, said; then past the echo of it.
      tts.start();
      await run(tester, const Duration(milliseconds: 200));
      tts.finish();
      await run(tester, const Duration(seconds: 1));

      await say(tester, 'what is a fair price for a 2014 axio', then: const Duration(milliseconds: 1500));
      expect(tts.said.last, reply);
      expect(session.reply, isNull, reason: 'waiting for its voice');
      await run(tester, const Duration(seconds: 4));
      expect(session.reply, reply, reason: 'up after 3.5 s without it');
      expect(captionShown(tester, reply), reply);

      tts.start();
      await run(tester, const Duration(milliseconds: 400));
      expect(captionShown(tester, reply), reply, reason: 'not wiped and written out a second time');
      tts.reach(0.4);
      await run(tester, const Duration(milliseconds: 100));
      expect(captionShown(tester, reply), reply);
      tts.finish();
      await run(tester, const Duration(milliseconds: 400));
      expect(captionShown(tester, reply), reply);
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets('a long answer stays inside the sphere, smaller rather than spilling over its rim', (tester) async {
      tester.view.physicalSize = const Size(360, 800) * 2;
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.reset);
      const long = 'A 2014 Axio in good condition goes for about KES 850K to 950K in Nairobi right now, a little '
          'more with low mileage and a clean service record. Want me to find you one under 900K?';
      answer(long);
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      await say(tester, 'what is a fair price for a 2014 axio', then: const Duration(seconds: 3));
      final words = find.text(long);
      expect(words, findsOneWidget);
      final sphere = tester.getRect(orb);
      final r = sphere.width / 2 * ZenoOrb.sphereShare;
      // Longer than the room even at its smallest size, it scrolls inside a
      // fade: what is drawn is the viewport, not the whole text.
      final scroller = find.ancestor(of: words, matching: find.byType(SingleChildScrollView));
      final box = tester.getRect(scroller.evaluate().isEmpty ? words : scroller.first);
      for (final corner in [box.topLeft, box.topRight, box.bottomLeft, box.bottomRight]) {
        expect((corner - sphere.center).distance, lessThan(r * 1.02), reason: 'inside the rim');
      }
      expect(tester.takeException(), isNull);
      session.end();
      await letTeardownFinish(tester);
    });

    testWidgets("Zeno's voice is on in voice mode; the speaker turns it off, and it stays off", (tester) async {
      // Asked for 2026-12-13: voice mode had been silent until asked since
      // 2026-10-25.
      ZenoVoiceSound.debugReset();
      await tester.pumpWidget(app(home: plain));
      await session.start(service: fakeVoice());
      await run(tester, const Duration(milliseconds: 900));
      expect(session.muted, isFalse, reason: 'on, for someone who never chose');
      final speaker = find.byKey(const Key('zeno-voice-sound'));
      expect(find.descendant(of: speaker, matching: find.byIcon(Icons.volume_up_rounded)), findsOneWidget);

      await tester.tap(speaker);
      await run(tester, const Duration(milliseconds: 300));
      expect(session.muted, isTrue);
      expect(find.descendant(of: speaker, matching: find.byIcon(Icons.volume_off_rounded)), findsOneWidget);
      final prefs = await tester.runAsync(SharedPreferences.getInstance);
      expect(prefs!.getBool('zeno.voice_mode_sound'), isFalse, reason: 'kept on the phone');
      session.end();
      await letTeardownFinish(tester);

      // Next time - and after the app starts again - still muted.
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(app(home: plain));
      await session.start(service: fakeVoice());
      await run(tester, const Duration(milliseconds: 900));
      expect(session.muted, isTrue);
      session.end();
      await letTeardownFinish(tester);
      ZenoVoiceSound.debugReset();
      await tester.runAsync(ZenoVoiceSound.load);
      expect(ZenoVoiceSound.on.value, isFalse);
    });

    testWidgets('the sphere floats gently, words and all - and never with the state', (tester) async {
      await tester.pumpWidget(app(home: plain));
      await openVoice(tester);
      final status = find.byKey(const Key('zeno-voice-status'));
      final places = <(Rect, Rect)>[];
      for (var i = 0; i < 6; i++) {
        places.add((tester.getRect(orb), tester.getRect(status)));
        await run(tester, const Duration(milliseconds: 600));
      }
      final ys = places.map((p) => p.$1.center.dy);
      expect(ys.reduce(math.max) - ys.reduce(math.min), greaterThan(2), reason: 'it moves');
      expect(ys.reduce(math.max) - ys.reduce(math.min), lessThanOrEqualTo(2 * ZenoLiveOverlay.floatBy + 0.1),
          reason: 'a few points, no more');
      for (final (sphere, capsule) in places) {
        expect(capsule.center.dy - sphere.center.dy, closeTo(places.first.$2.center.dy - places.first.$1.center.dy, 0.01),
            reason: 'the capsule floats with the sphere');
      }
      expect(tester.getRect(tray), tester.getRect(tray), reason: 'the controls stay put');
      session.end();
      await letTeardownFinish(tester);
    });

    test("the status says what Zeno is doing - the Buying Agent's hunt in its own word", () {
      String line(VoiceSessionState s, {bool thinking = false, bool paused = false, bool usedUp = false,
              String label = 'Zeno is thinking'}) =>
          ZenoLiveOverlay.statusLine(s, thinking: thinking, paused: paused, voiceUsedUp: usedUp, thinkingLabel: label);
      expect(line(VoiceSessionState.listening), 'Zeno is listening…');
      expect(line(VoiceSessionState.listening, thinking: true), 'Zeno is thinking…');
      expect(line(VoiceSessionState.speaking), 'Zeno is speaking…');
      expect(line(VoiceSessionState.listening, paused: true), 'Paused');
      expect(line(VoiceSessionState.reconnecting), 'Reconnecting…');
      expect(line(VoiceSessionState.listening, thinking: true, label: 'Zeno is hunting'), 'Zeno is hunting…');
      expect(line(VoiceSessionState.sendingToZeno, label: 'Zeno is hunting'), 'Zeno is hunting…');
      expect(line(VoiceSessionState.listening, usedUp: true), 'Voice renews at midnight');
    });
  });

  group('ZenoAction', () {
    test('parses only what this build can do', () {
      expect(ZenoAction.fromJson({'type': 'NAVIGATE', 'destination': 'inbox'})?.destination, 'inbox');
      expect(ZenoAction.fromJson({'type': 'NAVIGATE', 'destination': 'admin'}), isNull);
      expect(ZenoAction.fromJson({'type': 'SEARCH', 'query': '  '}), isNull);
      expect(ZenoAction.fromJson({'type': 'CALL', 'contact': 'jane'}), isNull,
          reason: 'a call with nobody resolved to call');
      expect(ZenoAction.fromJson({'type': 'WIRE_MONEY'}), isNull);
      expect(ZenoAction.fromJson(null), isNull);
    });

    test('a guide parses its steps, and drops what it cannot show', () {
      final a = ZenoAction.fromJson({
        'type': 'GUIDE',
        'guide': 'open_store',
        'guide_content': {
          'id': 'open_store',
          'title': 'Open your online store',
          'steps': [
            {'title': 'Open store setup', 'destination': 'store_setup'},
            {'title': 'Somewhere new', 'destination': 'hyperdrive'},
            {'title': '   '},
          ],
        },
      })!;
      expect(a.type, ZenoActionType.guide);
      expect(a.runsByItself, isFalse, reason: 'a guide is read, not run');
      expect(a.guide!.steps.map((s) => s.destination), ['store_setup', null]);
      expect(ZenoAction.fromJson({'type': 'GUIDE', 'guide': 'open_store'}), isNull,
          reason: 'no steps, no guide');
      expect(ZenoAction.fromJson({'type': 'NAVIGATE', 'destination': 'my_store'})?.destination, 'my_store');
    });

    test('a call always asks first, whatever the server says', () {
      final a = ZenoAction.fromJson(
          {'type': 'CALL', 'contact': 'jane', 'target': jane, 'requires_confirmation': false})!;
      expect(a.requiresConfirmation, isTrue);
      expect(a.runsByItself, isFalse);
    });

    test('the escrow deal card asks its own question and remembers to continue the guide', () {
      final a = ZenoAction.fromJson({
        'type': 'OPEN_CHAT',
        'choices': [jane],
        'requires_confirmation': true,
        'start_escrow_guide': true,
        'choices_title': 'Which deal should I guide you through?',
      })!;
      expect(a.choicesTitle, 'Which deal should I guide you through?');
      expect(a.startEscrowGuide, isTrue);
      expect(a.runsByItself, isFalse, reason: 'it waits for the user to pick a deal');
      final picked = a.choose(ZenoContact.fromJson(jane)!);
      expect(picked.target!.listingId, 'listing-9');
      expect(picked.startEscrowGuide, isTrue, reason: 'the chosen deal opens its room continuing the guide');
      // Without the server's own title the card keeps its usual one.
      final plain = ZenoAction.fromJson({'type': 'OPEN_CHAT', 'choices': [jane]})!;
      expect(plain.choicesTitle, isNull);
      expect(plain.startEscrowGuide, isFalse);
    });
  });
}

/// A speech provider that does what the test tells it: here, that the
/// session is being re-established.
class _ScriptedVoice implements RealtimeSttProvider {
  final _interim = StreamController<String>.broadcast();
  final _final = StreamController<String>.broadcast();
  final _started = StreamController<bool>.broadcast();
  final _done = StreamController<bool>.broadcast();
  final _level = StreamController<double>.broadcast();
  final _failures = StreamController<VoiceSessionException>.broadcast();
  final reconnects = StreamController<bool>.broadcast();

  Future<void> close() async {
    for (final c in [_interim, _final, _started, _done, _level, _failures, reconnects]) {
      await c.close();
    }
  }

  @override
  String get name => 'scripted';

  @override
  Future<void> start({String? brokaLanguage}) async {}

  @override
  Future<void> stop() async {}

  @override
  Future<void> cancel() async {}

  @override
  Future<void> dispose() async {}

  @override
  Stream<String> get interimTranscript => _interim.stream;

  @override
  Stream<String> get finalTranscript => _final.stream;

  @override
  Stream<bool> get speechStarted => _started.stream;

  @override
  Stream<bool> get speechFinal => _done.stream;

  @override
  Stream<double> get audioLevel => _level.stream;

  @override
  Stream<VoiceSessionException> get failures => _failures.stream;

  @override
  Stream<bool> get reconnecting => reconnects.stream;

  @override
  bool get isConnected => true;

  @override
  bool get isListening => true;

  @override
  ProviderLanguageConfig languageFor(String? brokaLanguage) =>
      const ProviderLanguageConfig(model: 'scripted', language: 'en', supported: true);
}


/// The same place and size, apart from the sphere's slow float
/// (ZenoLiveOverlay.floatBy up and down, a point and a half across) - which
/// never follows the state.
void _samePlace(Rect actual, Rect expected, {required String reason}) {
  expect(actual.size.width, closeTo(expected.size.width, 0.01), reason: reason);
  expect(actual.size.height, closeTo(expected.size.height, 0.01), reason: reason);
  expect(actual.center.dx, closeTo(expected.center.dx, 3.1), reason: reason);
  expect(actual.center.dy, closeTo(expected.center.dy, 2 * ZenoLiveOverlay.floatBy + 0.1), reason: reason);
}
