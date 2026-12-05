// "Watch escrow explainer" on How BROKA works (2026-12-05): a 1:15 video,
// played from BROKA's video host in the phone's browser.
//
// What these pin: the action is in the paying-safely card in BOTH builds
// (the default build hides payments - payments_shown.dart - and the screen
// takes its escrow topics out, so "also when payments are hidden" is the case
// that could silently go missing); it opens the exact address, outside the
// app; a phone that can't open it gets a message, not an unhandled error; and
// the video stays out of the app's assets.
//
// The URL launcher is faked at the platform channel, not by a stand-in
// callback: the tap runs the real `launchUrl(..., externalApplication)`, so a
// change of launch mode (which would play the video inside a web view) shows
// in what the platform is asked to do.
import 'dart:io';
import 'dart:ui' show SemanticsAction, SemanticsFlag;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:broka/features/safe_payment/escrow_callout.dart';
import 'package:broka/features/safe_payment/escrow_explainer.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/screens/how_broka_works_screen.dart';

const _url = 'https://videos.broka.co.ke/education/escrow-explainer.mp4';

const _action = Key('escrow-explainer-action');
const _payingSafelyCard = ValueKey('topic-Paying safely');
const _payWithEscrowCard = ValueKey('topic-Pay safely with escrow');

// BROKA taking no payments - the server's answer for launch.
const _info = SafePaymentInfo(
  inAppPayments: false,
  message: 'Paying through BROKA is paused.',
  advice: ['Meet in a busy public place and check the item works before you pay.'],
  providers: [],
  disclaimer: "These are independent services. BROKA doesn't run them.",
);

class _FakeSafePayment extends SafePaymentRepository {
  _FakeSafePayment(this.info);
  final SafePaymentInfo? info;

  @override
  Future<SafePaymentInfo?> fetch() async => info;
}

const _launcher = MethodChannel('plugins.flutter.io/url_launcher');

/// Every call the platform's URL launcher got, answered by [answer].
List<MethodCall> _fakeLauncher(Future<Object?> Function(MethodCall call) answer) {
  final calls = <MethodCall>[];
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(_launcher, (call) {
    calls.add(call);
    return answer(call);
  });
  addTearDown(() => messenger.setMockMethodCallHandler(_launcher, null));
  return calls;
}

void main() {
  // Whatever this run's build default is, put it back: the tests below set it.
  final buildDefault = paymentsShown;
  tearDown(() => paymentsShown = buildDefault);

  Future<void> openScreen(WidgetTester tester, SafePaymentInfo? info) async {
    await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(repository: _FakeSafePayment(info))));
    // The ambient background never settles: pump past the fetch and the fade-in.
    await tester.pump(const Duration(seconds: 1));
  }

  Future<void> scrollTo(WidgetTester tester, Finder f) =>
      tester.scrollUntilVisible(f, 300, scrollable: find.byType(Scrollable).first);

  Future<void> tapAction(WidgetTester tester) async {
    await scrollTo(tester, find.byKey(_action));
    // Each card fades and slides in as it is built (FadeSlideIn): tap it
    // where a thumb would find it, once it has settled.
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.byKey(_action));
    // The launch is asynchronous, and so is the snack bar that may follow it.
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 400));
  }

  group('with payments hidden (the default build)', () {
    setUp(() => paymentsShown = false);

    testWidgets('the Paying safely card carries a clear "Watch escrow explainer" action', (tester) async {
      await openScreen(tester, _info);
      await scrollTo(tester, find.byKey(_action));

      expect(find.text('Watch escrow explainer'), findsOneWidget);
      // In the paying-safely section - not a loose row elsewhere on the screen.
      final card = find.byKey(_payingSafelyCard);
      expect(find.descendant(of: card, matching: find.text('Paying safely')), findsOneWidget);
      expect(find.descendant(of: card, matching: find.byKey(_action)), findsOneWidget);
      expect(find.byKey(_action), findsOneWidget, reason: 'one action, on this screen');

      // A play mark, and a target a thumb can hit.
      expect(find.descendant(of: find.byKey(_action), matching: find.byIcon(Icons.play_circle_fill_rounded)),
          findsOneWidget);
      expect(tester.getSize(find.byKey(_action)).height, greaterThanOrEqualTo(48));
    });

    testWidgets('a screen reader finds a button it can activate, named for what it does', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await openScreen(tester, _info);
        await scrollTo(tester, find.byKey(_action));
        await tester.pump(const Duration(seconds: 1));

        final data = tester.getSemantics(find.byKey(_action)).getSemanticsData();
        expect(data.hasFlag(SemanticsFlag.isButton), isTrue);
        expect(data.hasAction(SemanticsAction.tap), isTrue, reason: 'TalkBack activates a button by its tap action');
        expect(data.label, contains('Watch escrow explainer'));
        expect(data.label, contains('opens in your browser'));
      } finally {
        // Before the test ends: the framework checks, and addTearDown is later.
        semantics.dispose();
      }
    });

    testWidgets('fits a 320dp phone at twice the text size without overflowing', (tester) async {
      // The row is two icons around two lines of text; large text is the
      // setting that would push it past the screen's edge.
      tester.view.physicalSize = const Size(640, 1280);
      tester.view.devicePixelRatio = 2.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await openScreen(tester, _info);
      await scrollTo(tester, find.byKey(_action));
      await tester.pump(const Duration(seconds: 1));

      expect(tester.takeException(), isNull, reason: 'a RenderFlex overflow is reported as an exception');
      final box = tester.getRect(find.byKey(_action));
      expect(box.left, greaterThanOrEqualTo(0));
      expect(box.right, lessThanOrEqualTo(320));
    });

    testWidgets('...and still nothing else on the screen leads to a payment or to the escrow services', (tester) async {
      // The hidden build's promise (safe_payment_test.dart) holds with the action in it.
      await openScreen(tester, _info);
      await scrollTo(tester, find.byKey(_action));

      expect(find.byType(EscrowCallout), findsNothing);
      expect(find.text('Pay safely with escrow'), findsNothing);
      expect(find.text('Walk me through paying with escrow'), findsNothing);
      expect(find.text('Escrow services and safety tips'), findsNothing);
      expect(find.text('Escrow: how money moves'), findsNothing);
    });

    testWidgets('tapping it opens the exact video address in the phone\'s browser, not inside the app',
        (tester) async {
      final calls = _fakeLauncher((_) async => true);
      await openScreen(tester, _info);
      await tapAction(tester);

      expect(calls.map((c) => c.method), ['launch']);
      final args = Map<String, Object?>.from(calls.single.arguments as Map);
      expect(args['url'], _url);
      // LaunchMode.externalApplication: a web view (useWebView / useSafariVC)
      // would play it inside BROKA, which is the thing this avoids.
      expect(args['useWebView'], isFalse);
      expect(args['useSafariVC'], isFalse);
      expect(args['universalLinksOnly'], isFalse);
      expect(find.text(kEscrowExplainerFailed), findsNothing);
    });

    testWidgets('a phone that cannot open it is told so', (tester) async {
      _fakeLauncher((_) async => false);
      await openScreen(tester, _info);
      await tapAction(tester);

      expect(find.text(kEscrowExplainerFailed), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('a phone that refuses outright (no browser) is told so too, with no unhandled error', (tester) async {
      _fakeLauncher((_) async => throw PlatformException(code: 'ACTIVITY_NOT_FOUND', message: 'No Activity found'));
      await openScreen(tester, _info);
      await tapAction(tester);

      expect(find.text(kEscrowExplainerFailed), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('with payments shown', () {
    setUp(() => paymentsShown = true);

    testWidgets('"Pay safely with escrow" has it first, and Zeno and the services link are as they were',
        (tester) async {
      await openScreen(tester, _info);
      await scrollTo(tester, find.text('Escrow services and safety tips'));

      final card = find.byKey(_payWithEscrowCard);
      expect(find.descendant(of: card, matching: find.byKey(_action)), findsOneWidget);
      // Zeno's walkthrough and the provider comparison, unchanged, in the same card.
      final zeno = find.descendant(of: card, matching: find.text('Let Zeno guide me, step by step'));
      final services = find.descendant(of: card, matching: find.text('Escrow services and safety tips'));
      expect(zeno, findsOneWidget);
      expect(services, findsOneWidget);
      // The video is the first of the card's three ways on.
      final explainerTop = tester.getTopLeft(find.byKey(_action)).dy;
      expect(explainerTop, lessThan(tester.getTopLeft(zeno).dy));
      expect(tester.getTopLeft(zeno).dy, lessThan(tester.getTopLeft(services).dy));
      expect(find.byType(EscrowCallout), findsOneWidget, reason: 'the callout above it is untouched');
    });

    testWidgets('where BROKA\'s own escrow is the topic, the video - which says BROKA holds no money - is not',
        (tester) async {
      await openScreen(
        tester,
        const SafePaymentInfo(inAppPayments: true, message: '', advice: [], providers: [], disclaimer: ''),
      );
      await scrollTo(tester, find.text('Escrow: how money moves'));

      expect(find.text('Escrow: how money moves'), findsOneWidget);
      expect(find.byKey(_action), findsNothing);
    });
  });

  group('the video is played from its host', () {
    test('at the address the website plays, over https', () {
      expect(kEscrowExplainerUrl, _url);
      expect(Uri.parse(kEscrowExplainerUrl).scheme, 'https');
    });

    test('and is not in the app: no copy in assets/, none declared in pubspec.yaml', () {
      // ~20 MB, added to every install, update and release APK for a lesson
      // most people watch once.
      const videoTypes = ['.mp4', '.m4v', '.mov', '.webm', '.mkv', '.avi'];
      final bundled = Directory('assets')
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.toLowerCase())
          .where((p) => videoTypes.any(p.endsWith) || p.contains('escrow-explainer'))
          .toList();
      expect(bundled, isEmpty, reason: 'play it from videos.broka.co.ke instead of bundling it');
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, isNot(contains('escrow-explainer')));
    });
  });
}
