// The two negotiation screens on Home's visual system (2026-09-26): the
// Zeno negotiation room (NegotiateScreen) and the one-on-one chat
// (NegotiationScreen). Both sat on ChatAmbientBackground under their own
// opaque bars; now they share the constellation, Home's header language and
// Zeno's composer with the rest of the app. In the Zeno room, a new reply is
// written out word by word; the history is simply there.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:record/record.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/safe_payment/escrow_callout.dart';
import 'package:broka/models/listing.dart';
import 'package:broka/screens/negotiate_screen.dart';
import 'package:broka/screens/negotiation_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/widgets/chat_ambient_background.dart';
import 'package:broka/widgets/chat_parts.dart';
import 'package:broka/widgets/collapsing_screen_header.dart';
import 'package:broka/widgets/constellation_background.dart';
import 'package:broka/widgets/zeno_streaming_text.dart';

import 'support/fake_api.dart';

Map<String, dynamic>? _readStatus;

const _reply = 'The seller has come down to 21,000 and says the charger is '
    'included. That is within the range you gave me.';

void main() {
  // Written for a build that shows payments. The default build hides them
  // (payments_shown.dart): see the "payments hidden" tests.
  setUpAll(() => paymentsShown = true);
  tearDownAll(() => paymentsShown = false);

  setUpAll(() async {
    installFakeApi();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    // Zeno's voice and the chat's voice notes own players and a recorder;
    // nothing plays or records in these tests.
    for (final name in [
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'com.llfbandit.record/messages',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    // Real glyph widths for the overflow checks: the test font draws every
    // character a full em wide and reports overflows no phone would show.
    final fonts = '${Platform.environment['FLUTTER_ROOT'] ?? ''}/bin/cache/artifacts/material_fonts';
    if (Directory(fonts).existsSync()) {
      final roboto = FontLoader('Roboto');
      for (final f in ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
        roboto.addFont(Future.value(ByteData.view(File('$fonts/$f').readAsBytesSync().buffer)));
      }
      await roboto.load();
    }
  });

  setUp(() {
    _readStatus = null;
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'buyer-1';
    ApiService.currentUserName = 'Amina Wanjiru';
    clearFakeRequests();
    setFakeRoute((uri) {
      final p = uri.path;
      if (p == '/negotiate/listing-1/history') {
        return [
          {'role': 'broker', 'content': 'Welcome back, Amina.', 'id': 'm1'},
          {'role': 'buyer', 'content': 'Can he do 20K?', 'via_ai': true, 'id': 'm2'},
          {'role': 'seller', 'content': 'Is it still available?', 'id': 'm3'},
          {'role': 'buyer', 'content': 'Yes, pick up in Westlands', 'id': 'm4'},
        ];
      }
      if (p == '/negotiate/message') return {'role': 'broker', 'content': _reply, 'id': 'm5'};
      if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
      if (p == '/negotiate/listing-1/read-status') return _readStatus;
      if (p == '/auth/user/seller-1') {
        return {
          'id': 'seller-1',
          'name': 'Xavier Bravin',
          'is_online': true,
          'last_seen_label': 'Active now',
          'rating': 4.8,
          'review_count': 8,
          'completed_deals': 3,
        };
      }
      return null;
    });
  });

  Widget screen(Widget child) => MaterialApp(
        onGenerateRoute: (_) => MaterialPageRoute(
          settings: RouteSettings(arguments: {
            'listing': Listing.fromJson({
              ...fakeListingJson(1),
              'listing_type': 'fixed',
              'status': 'active',
            }),
            'role': 'buyer',
          }),
          builder: (_) => child,
        ),
      );

  // The badge on the button to the other screen is what is unread there,
  // from the server - not how many messages the thread holds. The history
  // above has two direct messages, one of them the user's own: the badge
  // used to say 2 however much of it had been read (reported at 17 on a
  // thread with nothing new, 2026-10-09).
  group('unread badges', () {
    testWidgets("Zeno's room badges the direct chat with what is unread", (tester) async {
      _readStatus = {'unread': 1, 'zeno_unread': 0};
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.descendant(of: find.byKey(const Key('direct-unread-badge')),
          matching: find.text('1')), findsOneWidget);
    });

    testWidgets('nothing unread, no badge', (tester) async {
      _readStatus = {'unread': 0, 'zeno_unread': 0};
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.byKey(const Key('direct-unread-badge')), findsNothing);
    });

    testWidgets("the direct chat badges Zeno with Zeno's unread", (tester) async {
      _readStatus = {'unread': 0, 'zeno_unread': 2};
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.descendant(of: find.byKey(const Key('zeno-unread-badge')),
          matching: find.text('2')), findsOneWidget);
    });

    testWidgets('Zeno read in its room, no badge in the direct chat', (tester) async {
      _readStatus = {'unread': 0, 'zeno_unread': 0};
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.byKey(const Key('zeno-unread-badge')), findsNothing);
    });
  });

  group('Zeno negotiation room', () {
    testWidgets("is on Home's visual system", (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(find.byType(ConstellationBackground), findsOneWidget);
      expect(find.byType(ChatAmbientBackground), findsNothing);
      expect(find.byType(BrokaHeaderButton), findsNWidgets(2)); // direct chat, voice
      expect(find.byType(ChatComposerCard), findsOneWidget);
      expect(find.text('Zeno is composing...'), findsNothing);
      // BROKA holds no payments while they are paused: nothing says
      // "Escrow protected", and nothing promises security. The way that is
      // real - an independent escrow service - is a pill beside the room
      // switch (2026-11-20: it was a full-width card above the composer),
      // whose sheet has the callout, with Zeno to guide.
      expect(find.textContaining('Escrow protected'), findsNothing);
      expect(find.descendant(of: find.byType(ChatModeSwitch),
          matching: find.byKey(const Key('escrow-pill'))), findsOneWidget);
      expect(find.byType(EscrowCallout), findsNothing);
      expect(find.text('Pay securely'), findsNothing);

      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      expect(find.byType(EscrowCallout), findsOneWidget);
      expect(find.descendant(of: find.byType(EscrowCallout),
          matching: find.text('Pay with escrow')), findsOneWidget);
      expect(find.text('Pay with escrow'), findsOneWidget, reason: "the callout's title, and nothing else");
      expect(find.text('Ask Zeno'), findsOneWidget);
    });

    // 2026-12-14, from a phone: "this screen is too stuffy". A header that
    // only said NEGOTIATION, the room switch, then the counterpart's card
    // with the deal's chances, before a word of the conversation; and above
    // the composer a "Pay with escrow" chip the Escrow pill already offers.
    testWidgets('the counterpart is the title, and the conversation starts under the room switch',
        (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.byKey(const Key('negotiate-info-strip')), findsNothing);
      expect(find.text('NEGOTIATION'), findsNothing);
      final title = find.byKey(const Key('deal-details-button'));
      expect(find.descendant(of: title, matching: find.text('Xavier Bravin')), findsOneWidget);
      final line = tester.widget<Text>(find.byKey(const Key('negotiate-deal-line'))).textSpan!.toPlainText();
      expect(line, contains('50%'), reason: "the deal's chances, under the name");
      expect(line, contains('KES 1,300 · Test item 1'), reason: 'the price first: a narrow phone cuts the name');
      // Header and switch, then the messages: the card was another ~60.
      expect(tester.getTopLeft(find.byType(ListView)).dy, lessThan(120));
      expect(find.textContaining('3 deals'), findsNothing, reason: 'folded into the sheet');

      await tester.tap(find.byTooltip('Deal details'));
      await _settle(tester);
      expect(find.byKey(const Key('deal-details-sheet')), findsOneWidget);
      expect(find.text('Deal likelihood'), findsOneWidget);
      expect(find.text('Where they are'), findsOneWidget);
      expect(find.text("Xavier Bravin's profile"), findsOneWidget);
      expect(find.byKey(const Key('deal-details-review')), findsNothing,
          reason: 'no deal to review with this seller');
    });

    testWidgets('nothing about paying sits above the composer - before or after an offer', (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.text('Pay with escrow'), findsNothing, reason: 'no chip under the conversation');
      expect(find.byKey(const Key('escrow-pill')), findsOneWidget, reason: 'escrow is one tap away, at the top');

      await tester.tap(find.text('Offer'));
      await _settle(tester);
      await tester.enterText(find.byType(TextField).last, '20000');
      await tester.tap(find.text('Submit'));
      await _settle(tester);
      expect(find.textContaining('Agreed on'), findsNothing);
      expect(find.textContaining('Pay with escrow'), findsNothing);
      final line = tester.widget<Text>(find.byKey(const Key('negotiate-deal-line'))).textSpan!.toPlainText();
      expect(line, contains('Offer KES 20,000'), reason: 'the offer on the table, in the title');
    });

    // 2026-12-14, asked from a phone: Zeno in this room guiding a payment
    // with escrow, where the deal is. "Ask Zeno" in the escrow sheet used to
    // open the Zeno tab, which knows nothing of the deal.
    testWidgets("the escrow sheet's Ask Zeno walks this deal through escrow, here", (tester) async {
      const opening = "Let's pay Xavier for the Test item 1 safely, one step at a time.\n\n"
          'Which escrow service will you and the seller use?';
      const step = 'Step 2 of 7 · Buying with Escrow Kenya\n\nOpen Escrow Kenya yourself: go to its site.';
      var turn = 0;
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') {
          return [{'role': 'broker', 'content': 'Welcome back, Amina.', 'id': 'm1'}];
        }
        if (p == '/negotiate/message') {
          turn++;
          return turn == 1
              ? {'role': 'broker', 'content': opening, 'id': 'g1',
                 'suggestions': ['Escrow Kenya', 'E-Confirm', 'Help me choose']}
              : {'role': 'broker', 'content': step, 'id': 'g2',
                 'suggestions': ["Done - what's next?", 'Repeat this step', 'Back'],
                 'link': {'label': 'Open Escrow Kenya', 'url': 'https://escrow.co.ke',
                          'provider_id': 'escrow_kenya', 'role': 'buying',
                          'canonical_domain': 'escrow.co.ke'}};
        }
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        if (p == '/auth/user/seller-1') return {'id': 'seller-1', 'name': 'Xavier Bravin'};
        return null;
      });
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      await tester.tap(find.text('Ask Zeno'));
      await _settle(tester);
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(NegotiateScreen), findsOneWidget, reason: 'still in the room - not the Zeno tab');
      final asked = fakeRequests.lastWhere((r) => r.uri.path == '/negotiate/message').json as Map;
      expect(asked['intent'], 'escrow_guide');
      expect(asked['content'], 'Help me pay with escrow');
      expect(find.text('Help me pay with escrow'), findsOneWidget, reason: 'what was asked, in the room');
      final offers = find.byKey(const Key('negotiate-zeno-offers'));
      expect(find.descendant(of: offers, matching: find.text('Escrow Kenya')), findsOneWidget);

      await tester.tap(find.descendant(of: offers, matching: find.text('Escrow Kenya')));
      await tester.pump();
      for (var i = 0; i < 60; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final picked = fakeRequests.lastWhere((r) => r.uri.path == '/negotiate/message').json as Map;
      expect(picked['content'], 'Escrow Kenya', reason: 'sent exactly as if typed');
      expect(picked.containsKey('intent'), isFalse);
      expect(find.byKey(const Key('negotiate-zeno-link')), findsOneWidget);
      expect(find.text('Open Escrow Kenya'), findsOneWidget);
      expect(find.text("Done - what's next?"), findsOneWidget);
      expect(find.text('Escrow Kenya'), findsOneWidget, reason: "only the newest line's chips");
    });

    // The list is built as it scrolls, so the end it scrolled to on opening
    // was an estimate: on a small phone a long step and its chips stayed
    // under the composer, the room scrolled a third of the way short.
    testWidgets("on a small phone the room opens on the newest step's chips, not short of them",
        (tester) async {
      _smallPhone(tester);
      final long = List.generate(12, (i) => 'Line ${i + 1} of what to check before you pay.').join(' ');
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') {
          return [
            {'role': 'broker', 'content': 'Welcome back, Amina. $long', 'id': 'm1'},
            {'role': 'buyer', 'content': 'Help me pay with escrow', 'via_ai': true, 'id': 'u1'},
            {'role': 'broker', 'content': 'Step 2 of 7 · Buying with Escrow Kenya\n\n$long', 'id': 'g2',
             'suggestions': ["Done - what's next?", 'Repeat this step', 'Back']},
          ];
        }
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        if (p == '/reviews/my-deals') return {'deals': [_reviewableChat()]};
        return null;
      });
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final list = tester.getRect(find.byType(ListView));
      for (final chip in ["Done - what's next?", 'Back', 'You can review Xavier']) {
        final at = tester.getRect(find.text(chip));
        expect(at.bottom, lessThanOrEqualTo(list.bottom + 0.5), reason: '"$chip" is in view');
      }
      expect(tester.takeException(), isNull);
    });

    testWidgets("on a small phone a step's chips come into view as they appear under it", (tester) async {
      _smallPhone(tester);
      final long = List.generate(10, (i) => 'Line ${i + 1} of the step.').join(' ');
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') {
          return [{'role': 'broker', 'content': 'Welcome back, Amina.', 'id': 'm1'}];
        }
        if (p == '/negotiate/message') {
          return {'role': 'broker', 'content': 'Which escrow service will you and the seller use? $long',
                  'id': 'g1', 'suggestions': ['Escrow Kenya', 'E-Confirm', 'Help me choose']};
        }
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        return null;
      });
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      await tester.tap(find.text('Ask Zeno'));
      for (var i = 0; i < 120; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      final list = tester.getRect(find.byType(ListView));
      final chip = tester.getRect(find.text('Help me choose'));
      expect(chip.bottom, lessThanOrEqualTo(list.bottom + 0.5), reason: 'the chips are in view');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a room read back shows its newest step with what it offers, ready to tap', (tester) async {
      final pushed = <String?>[];
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') {
          return [
            {'role': 'buyer', 'content': 'Help me pay with escrow', 'via_ai': true, 'id': 'u1'},
            {'role': 'broker', 'content': "Step 7 of 7 · Buying with Escrow Kenya\n\nIf something is wrong: don't release.",
             'id': 'g7', 'suggestions': ['Start over', 'See escrow services']},
          ];
        }
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        return null;
      });
      await tester.pumpWidget(MaterialApp(
        navigatorObservers: [_Pushed(pushed)],
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: RouteSettings(name: s.name, arguments: {
            'listing': Listing.fromJson({...fakeListingJson(1), 'listing_type': 'fixed', 'status': 'active'}),
            'role': 'buyer',
          }),
          builder: (_) => const NegotiateScreen(animateBackground: false),
        ),
      ));
      await _settle(tester);
      expect(find.text('Start over'), findsOneWidget);
      await tester.tap(find.text('See escrow services'));
      await _settle(tester);
      expect(pushed.last, '/escrow-services', reason: 'the screen, not a message to Zeno');
      expect(fakeRequests.where((r) => r.uri.path == '/negotiate/message'), isEmpty);
    });

    // 2026-12-14, asked from a phone: buyers never saw a way to review the
    // seller. A chat the seller answered is enough now, and the room says so
    // on one quiet line under the conversation, not only in the deal sheet.
    testWidgets('a buyer the seller answered is told, under the conversation, they can review them',
        (tester) async {
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') {
          return [{'role': 'broker', 'content': 'Welcome back, Amina.', 'id': 'm1'}];
        }
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        if (p == '/auth/user/seller-1') return {'id': 'seller-1', 'name': 'Xavier Bravin'};
        if (p == '/reviews/my-deals') return {'deals': [_reviewableChat()]};
        return null;
      });
      Object? reviewArgs;
      final listing = Listing.fromJson({...fakeListingJson(1), 'listing_type': 'fixed', 'status': 'active'});
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: s.name == '/review'
              ? s
              : RouteSettings(name: s.name, arguments: {'listing': listing, 'role': 'buyer'}),
          builder: (_) {
            if (s.name != '/review') return const NegotiateScreen(animateBackground: false);
            reviewArgs = s.arguments;
            return const Scaffold(body: Text('review form'));
          },
        ),
      ));
      await _settle(tester);
      final hint = find.byKey(const Key('negotiate-review-hint'));
      expect(hint, findsOneWidget);
      expect(find.descendant(of: hint, matching: find.text('You can review Xavier')), findsOneWidget);

      await tester.tap(find.text('You can review Xavier'));
      await _settle(tester);
      expect(find.text('review form'), findsOneWidget);
      expect((reviewArgs as Map)['deal_id'], 'chat:seller-1');
    });

    testWidgets('a buyer the seller never answered sees no review line', (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(find.byKey(const Key('negotiate-review-hint')), findsNothing);
    });

    testWidgets('a buyer with a deal to review finds it in the deal sheet', (tester) async {
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') return <Object?>[];
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        if (p == '/auth/user/seller-1') return {'id': 'seller-1', 'name': 'Xavier Bravin'};
        if (p == '/reviews/my-deals') return {'deals': [_reviewableDeal()]};
        return null;
      });
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      await tester.tap(find.byTooltip('Deal details'));
      await _settle(tester);
      expect(find.text('Write a review of Xavier Bravin'), findsOneWidget);
      final asked = fakeRequests.firstWhere((r) => r.uri.path == '/reviews/my-deals');
      expect(asked.uri.queryParameters['seller_id'], 'seller-1');
    });

    testWidgets('the history is there at once; a new reply is written out',
        (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      // Picked up from the server: no replaying Zeno's old words.
      expect(find.text('Welcome back, Amina.'), findsOneWidget);
      expect(find.text('Can he do 20K?'), findsOneWidget);
      // The direct thread stays out of Zeno's room.
      expect(find.text('Is it still available?'), findsNothing);

      await tester.enterText(find.byKey(const Key('negotiate-composer')), 'What did he say?');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      await tester.tap(find.byIcon(Icons.arrow_upward_rounded));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      // skipOffstage: false - the list is still scrolling the new reply up
      // from under the composer card, 150ms in.
      final shown = tester
          .widget<Text>(find.descendant(
              of: find.byType(ZenoStreamingText, skipOffstage: false).last,
              matching: find.byType(Text, skipOffstage: false),
              skipOffstage: false))
          .textSpan!
          .toPlainText();
      expect(shown, isNot(_reply), reason: 'not the whole reply at once');
      expect(shown, endsWith('▍'));
      expect(_reply, startsWith(shown.replaceAll('▍', '')));

      for (var i = 0; i < 50; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.text(_reply), findsOneWidget);
    });

    testWidgets('nothing overflows on a 320dp phone at a large text size',
        (tester) async {
      _smallPhone(tester);
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(tester.takeException(), isNull);
    });

    testWidgets('labels a buyer average as /5 with its review count',
        (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      await tester.tap(find.byTooltip('Deal details'));
      await _settle(tester);

      expect(find.textContaining('4.8/5 · 8 reviews'), findsOneWidget);
      expect(find.textContaining('3 deals'), findsOneWidget);
    });
  });

  group('with payments hidden (the default build)', () {
    setUp(() => paymentsShown = false);
    tearDown(() => paymentsShown = true);

    testWidgets('the Zeno room has no escrow callout, pay chip or pay line', (tester) async {
      await tester.pumpWidget(screen(const NegotiateScreen(animateBackground: false)));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.descendant(of: find.byKey(const Key('deal-details-button')),
          matching: find.text('Xavier Bravin')), findsOneWidget);
      expect(find.byType(EscrowCallout), findsNothing);
      expect(find.byKey(const Key('escrow-pill')), findsNothing);
      expect(find.textContaining('Pay with escrow'), findsNothing);
    });

    testWidgets('the direct chat has no payment panel', (tester) async {
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('pay-now')), findsNothing);
      expect(find.byType(EscrowCallout), findsNothing);
      expect(find.textContaining('escrow'), findsNothing);
      expect(find.byType(ChatComposerCard), findsOneWidget);
    });
  });

  group('One-on-one chat', () {
    testWidgets("is on Home's visual system", (tester) async {
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(find.byType(ConstellationBackground), findsOneWidget);
      expect(find.byType(ChatAmbientBackground), findsNothing);
      expect(find.text('Xavier Bravin'), findsOneWidget);
      expect(find.byTooltip('Voice call'), findsOneWidget);
      expect(find.byTooltip('Video call'), findsOneWidget);
      // No "agree the deal" step: the buyer pays straight from the chat.
      expect(find.byTooltip('Agree the deal'), findsNothing);
      expect(find.byTooltip('Ask Zeno'), findsOneWidget);
      expect(find.byType(ChatComposerCard), findsOneWidget);
      // No deal with this seller: nothing to review.
      expect(find.byKey(const Key('direct-chat-review-hint')), findsNothing);

      // The direct thread only - Zeno's room stays private.
      expect(find.text('Is it still available?'), findsOneWidget);
      expect(find.text('Can he do 20K?'), findsNothing);
      // Yours on the brand gradient, like Zeno's screen.
      final mine = tester.widget<Container>(find
          .ancestor(of: find.text('Yes, pick up in Westlands'), matching: find.byType(Container))
          .first);
      expect((mine.decoration as BoxDecoration).gradient, isNotNull);

      // Paying is one tap away: a pill beside the room switch (2026-11-20:
      // the panel was a card under it on every visit), its sheet the panel.
      expect(find.descendant(of: find.byType(ChatModeSwitch),
          matching: find.byKey(const Key('escrow-pill'))), findsOneWidget);
      expect(find.byKey(const Key('pay-now')), findsNothing);
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      expect(find.byKey(const Key('pay-now')), findsOneWidget);
      // Not "Pay securely - the seller is paid only after you've received
      // the item": that was BROKA's escrow, which it doesn't run while
      // payments are paused. It says so, and offers an independent one.
      expect(find.textContaining("BROKA doesn't take payments itself yet. Pay with escrow"), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('pay-now')), matching: find.text('Pay with escrow')),
          findsOneWidget);
      expect(find.text('Zeno, guide me'), findsOneWidget);
      expect(find.textContaining('Pay securely'), findsNothing);
    });

    // 2026-12-14, asked from a phone: the person at the top of the chat could
    // not be tapped; their profile (reviews, listings) was two screens away.
    testWidgets("tapping the person's photo or name opens their profile", (tester) async {
      Object? opened;
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: s.name == '/user-profile'
              ? s
              : RouteSettings(name: s.name, arguments: {
                  'listing': Listing.fromJson({...fakeListingJson(1), 'listing_type': 'fixed', 'status': 'active'}),
                  'role': 'buyer',
                }),
          builder: (_) {
            if (s.name != '/user-profile') return const NegotiationScreen(animateBackground: false);
            opened = s.arguments;
            return const Scaffold(body: Text('profile screen'));
          },
        ),
      ));
      await _settle(tester);
      await tester.tap(find.descendant(
          of: find.byKey(const Key('direct-chat-profile')), matching: find.text('Xavier Bravin')));
      await _settle(tester);
      expect(find.text('profile screen'), findsOneWidget);
      expect(opened, 'seller-1');
    });

    testWidgets('a long message is folded, with Read more to open it', (tester) async {
      // A report pasted into the chat drew a bubble several screens tall.
      final report = List.generate(60, (i) => 'Line ${i + 1} of the latency report.').join('\n');
      setFakeRoute((uri) {
        if (uri.path == '/negotiate/listing-1/history') {
          return [
            {'role': 'seller', 'content': report, 'id': 'm7'},
            {'role': 'buyer', 'content': 'Thanks', 'id': 'm8'},
          ];
        }
        if (uri.path.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        return null;
      });
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      expect(tester.widget<Text>(find.text(report)).maxLines, 12);
      final folded = tester.getSize(find.text(report)).height;
      expect(find.text('Read more'), findsOneWidget);
      // A short message stays the plain Text it always was.
      expect(tester.widget<Text>(find.text('Thanks')).maxLines, isNull);

      await tester.tap(find.text('Read more'));
      await _settle(tester);
      expect(tester.widget<Text>(find.text(report)).maxLines, isNull);
      expect(tester.getSize(find.text(report)).height, greaterThan(folded * 3));
      expect(find.text('Show less'), findsOneWidget);
    });

    testWidgets('a buyer with a deal to review is told so, quietly', (tester) async {
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/listing-1/history') {
          return [{'role': 'seller', 'content': 'Is it still available?', 'id': 'm3'}];
        }
        if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        if (p == '/reviews/my-deals') return {'deals': [_reviewableDeal()]};
        return null;
      });
      Object? reviewArgs;
      final listing = Listing.fromJson({
        ...fakeListingJson(1), 'listing_type': 'fixed', 'status': 'active',
      });
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: s.name == '/review'
              ? s
              : RouteSettings(name: s.name, arguments: {'listing': listing, 'role': 'buyer'}),
          builder: (_) {
            if (s.name != '/review') return const NegotiationScreen(animateBackground: false);
            reviewArgs = s.arguments;
            return const Scaffold(body: Text('review form'));
          },
        ),
      ));
      await _settle(tester);

      // One muted line under the conversation - no card, no sheet.
      expect(find.byKey(const Key('direct-chat-review-hint')), findsOneWidget);
      expect(find.byType(BottomSheet), findsNothing);
      final asked = fakeRequests.firstWhere((r) => r.uri.path == '/reviews/my-deals');
      expect(asked.uri.queryParameters['seller_id'], 'seller-1');

      await tester.tap(find.text('You can review Xavier'));
      await _settle(tester);
      expect(find.text('review form'), findsOneWidget);
      expect(reviewArgs, {
        'seller_id': 'seller-1', 'seller_name': 'Xavier Bravin',
        'deal_id': 'deal-7', 'listing_name': 'Test item 1',
      });
    });

    testWidgets('nothing overflows on a 320dp phone at a large text size',
        (tester) async {
      _smallPhone(tester);
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);
      expect(tester.takeException(), isNull);
    });

    // A listing of several units: the buyer says how many, up to what is
    // left, in the pay window itself, and the payment carries the count
    // (the backend takes that many from the seller's stock).
    testWidgets('paying for several units asks how many', (tester) async {
      final bags = Listing.fromJson({
        ...fakeListingJson(1, price: 3500),
        'listing_type': 'direct', 'status': 'active',
        'quantity': 100, 'units_left': 3, 'price_unit': 'bag',
      });
      setFakeRoute((uri) {
        if (uri.path.startsWith('/deal/pay-quote/')) {
          final q = uri.queryParameters;
          final price = double.tryParse(q['agreed_price'] ?? '') ?? 3500;
          return {'deal_id': null, 'goods_amount': price, 'merchant_commission': price * 0.0349,
                  'provider_fee': price * 0.01, 'total_to_pay': price * 1.0449,
                  'agreed_price': price, 'amount_paid': 0, 'balance': price, 'min_part_payment': 100};
        }
        if (uri.path == '/deal/pay') return {'deal_id': 'deal-1', 'total_to_pay': 10971.45};
        if (uri.path.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        return null;
      });
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: RouteSettings(name: s.name, arguments: {'listing': bags, 'role': 'buyer'}),
          builder: (_) => s.name == '/escrow-payment'
              ? const Scaffold(body: Text('payment screen'))
              : const NegotiationScreen(animateBackground: false),
        ),
      ));
      await _settle(tester);

      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('pay-now')));
      await _settle(tester);
      for (var i = 0; i < 4; i++) {
        await tester.tap(find.byTooltip('More'));
        await _settle(tester);
      }
      // Three are left, so three is the most.
      expect(tester.widget<Text>(find.byKey(const Key('units-value'))).data, '3');
      expect(tester.widget<TextField>(find.byKey(const Key('escrow-pay-amount'))).controller!.text, '10500');

      await tester.enterText(find.byKey(const Key('escrow-pay-phone')), '0712345678');
      await tester.tap(find.byKey(const Key('escrow-pay-confirm')));
      await _settle(tester);
      final sent = fakeRequests.singleWhere((r) => r.uri.path == '/deal/pay').json as Map;
      expect(sent['quantity'], 3);
      expect(sent['agreed_price'], 10500);
      expect(sent.containsKey('amount'), isFalse); // the whole of it
      expect(find.text('payment screen'), findsOneWidget);
    });

    // The pay window opened only after a fee quote came back from E-Confirm,
    // and stopped at "Could not get a payment quote right now" when it
    // didn't. A quote is a preview: the buyer still pays.
    testWidgets('a quote that fails does not stop the buyer paying', (tester) async {
      setFakeRoute((uri) {
        if (uri.path.startsWith('/deal/pay-quote/')) return const FakeResponse.error(statusCode: 502);
        if (uri.path == '/deal/pay') return {'deal_id': 'deal-1', 'total_to_pay': 3657.15};
        if (uri.path.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        return null;
      });
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: RouteSettings(name: s.name, arguments: {
            'listing': Listing.fromJson({...fakeListingJson(1, price: 3500), 'listing_type': 'direct', 'status': 'active'}),
            'role': 'buyer',
          }),
          builder: (_) => s.name == '/escrow-payment'
              ? const Scaffold(body: Text('payment screen'))
              : const NegotiationScreen(animateBackground: false),
        ),
      ));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('pay-now')));
      await _settle(tester);

      expect(find.textContaining('shown on your M-Pesa prompt'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('escrow-pay-amount')), '3500');
      await tester.enterText(find.byKey(const Key('escrow-pay-phone')), '0712345678');
      await tester.tap(find.byKey(const Key('escrow-pay-confirm')));
      await _settle(tester);
      final sent = fakeRequests.singleWhere((r) => r.uri.path == '/deal/pay').json as Map;
      expect(sent['amount'], 3500);
      expect(find.text('payment screen'), findsOneWidget);
    });

    // A seller who went from Zeno's room to the direct chat arrived without
    // the buyer's id: the call went out with no callee_id, the backend
    // refused it, and every call ended in "Could not start the call".
    testWidgets('a seller coming from Zeno can call the buyer', (tester) async {
      ApiService.currentUserId = 'seller-1';
      setFakeRoute((uri) {
        if (uri.path == '/calls/initiate') {
          return {'status': 'sent', 'room_id': 'room-1', 'call_token': 't'};
        }
        if (uri.path.startsWith('/negotiate/deal-status')) return {'has_deal': false};
        return null;
      });
      final listing = Listing.fromJson({
        ...fakeListingJson(1), 'listing_type': 'fixed', 'status': 'active',
      });
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (settings) => MaterialPageRoute(
          settings: settings.name == '/'
              ? RouteSettings(name: '/', arguments: {
                  'listing': listing, 'role': 'seller', 'buyer_id': 'buyer-9',
                })
              : settings,
          builder: (_) => switch (settings.name) {
            '/direct-chat' => const NegotiationScreen(animateBackground: false),
            '/voip-call' => const Scaffold(body: Text('calling')),
            _ => const NegotiateScreen(animateBackground: false),
          },
        ),
      ));
      await _settle(tester);

      await tester.tap(find.byTooltip('Chat directly'));
      await _settle(tester);
      await tester.tap(find.byTooltip('Voice call'));
      await _settle(tester);
      await tester.tap(find.text('Call Now'));
      await _settle(tester);

      final sent = fakeRequests.singleWhere((r) => r.uri.path == '/calls/initiate').json as Map;
      expect(sent['callee_id'], 'buyer-9');
      expect(find.text('calling'), findsOneWidget);
    });
  });

  // A recorder that failed used to fail silently: a start that threw escaped
  // unhandled and the mic button did nothing, and a stop or cancel that
  // threw left the recording bar up with nothing behind it.
  group('Voice notes', () {
    late _FakeRecorder recorder;
    late RecordPlatform realRecorder;

    setUp(() {
      realRecorder = RecordPlatform.instance;
      recorder = _FakeRecorder();
      RecordPlatform.instance = recorder;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
              const MethodChannel('plugins.flutter.io/path_provider'),
              (_) async => Directory.systemTemp.path);
    });
    tearDown(() => RecordPlatform.instance = realRecorder);

    final mic = find.byTooltip('Record a voice note');

    testWidgets('a recorder that will not start says so', (tester) async {
      recorder.startError = PlatformException(code: 'record', message: 'mic busy');
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      await tester.tap(mic);
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(find.text('Could not start recording. Please try again.'), findsOneWidget);
      expect(mic, findsOneWidget, reason: 'still on the input bar');
    });

    testWidgets('a second tap while starting does not start a second recording',
        (tester) async {
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      await tester.tap(mic);
      await tester.tap(mic, warnIfMissed: false);
      await _settle(tester);

      expect(recorder.calls.where((c) => c == 'start'), hasLength(1));
    });

    // The record package's defaults - stereo, 44.1 kHz, 128 kbit/s - made a
    // minute of talking nearly a megabyte to send over mobile data.
    testWidgets('a voice note is recorded small: mono AAC at 32 kbit/s', (tester) async {
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      await tester.tap(mic);
      await _settle(tester);

      final config = recorder.lastConfig!;
      expect(config.encoder, AudioEncoder.aacLc);
      expect(config.numChannels, 1);
      expect(config.bitRate, lessThanOrEqualTo(32000));
      expect(config.sampleRate, lessThanOrEqualTo(24000));
    });

    testWidgets('a recorder that will not stop does not leave the bar up',
        (tester) async {
      recorder.stopError = PlatformException(code: 'record', message: 'stop failed');
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      await tester.tap(mic);
      await _settle(tester);
      expect(mic, findsNothing, reason: 'recording');

      await tester.tap(find.byType(ChatSendButton));
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(mic, findsOneWidget, reason: 'back on the input bar');
      expect(find.text('Could not save the voice note. Please try again.'), findsOneWidget);
    });

    testWidgets('a recorder that will not cancel does not leave the bar up',
        (tester) async {
      recorder.cancelError = PlatformException(code: 'record', message: 'cancel failed');
      await tester.pumpWidget(screen(const NegotiationScreen(animateBackground: false)));
      await _settle(tester);

      await tester.tap(mic);
      await _settle(tester);
      expect(mic, findsNothing, reason: 'recording');

      await tester.tap(find.byTooltip('Discard the recording'));
      await _settle(tester);

      expect(tester.takeException(), isNull);
      expect(mic, findsOneWidget, reason: 'back on the input bar');
    });
  });
}

/// Stands in for the record plugin's platform side. Its state stream lives
/// on an event channel named after a random recorder id, which a channel
/// mock can't address.
class _FakeRecorder extends RecordPlatform {
  Object? startError;
  Object? stopError;
  Object? cancelError;
  final calls = <String>[];
  RecordConfig? lastConfig;

  @override
  Future<void> create(String recorderId) async {}

  @override
  Future<bool> hasPermission(String recorderId, {bool request = true}) async => true;

  @override
  Future<void> start(String recorderId, RecordConfig config,
      {required String path}) async {
    calls.add('start');
    lastConfig = config;
    if (startError != null) throw startError!;
  }

  @override
  Future<String?> stop(String recorderId) async {
    calls.add('stop');
    if (stopError != null) throw stopError!;
    return null;
  }

  @override
  Future<void> cancel(String recorderId) async {
    calls.add('cancel');
    if (cancelError != null) throw cancelError!;
  }

  @override
  Future<void> dispose(String recorderId) async {}

  @override
  Stream<RecordState> onStateChanged(String recorderId) => const Stream.empty();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// Writes down the name of every route pushed.
class _Pushed extends NavigatorObserver {
  _Pushed(this.names);
  final List<String?> names;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => names.add(route.settings.name);
}

/// One of the buyer's deals with seller-1, not reviewed yet
/// (GET /reviews/my-deals).
Map<String, dynamic> _reviewableDeal() => {
      'deal_id': 'deal-7', 'seller_id': 'seller-1', 'seller_name': 'Xavier Bravin',
      'listing_name': 'Test item 1', 'status': 'agreed', 'agreed_price': 1300,
      'created_at': '2026-11-10T10:00:00', 'already_reviewed': false,
    };

/// The buyer's chat with seller-1, which the seller answered: reviewable
/// once, with no deal (GET /reviews/my-deals).
Map<String, dynamic> _reviewableChat() => {
      'deal_id': 'chat:seller-1', 'seller_id': 'seller-1', 'seller_name': 'Xavier Bravin',
      'listing_name': 'Test item 1', 'status': 'conversation', 'agreed_price': null,
      'created_at': '2026-12-10T10:00:00', 'already_reviewed': false,
    };

void _smallPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(320 * 2, 640 * 2);
  tester.view.devicePixelRatio = 2.0;
  tester.platformDispatcher.textScaleFactorTestValue = 1.3;
  addTearDown(tester.view.reset);
  addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
}

/// pumpAndSettle never returns (the typing dots and the avatar animate).
Future<void> _settle(WidgetTester tester) async {
  for (int i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}
