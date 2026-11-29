// The online store's explainer (lib/screens/store_explainer_screen.dart).
//
// It was a wall of 12.5px paragraphs with the button at the bottom of a long
// scroll. It is a headline, a picture, four short reasons and three steps,
// with the button pinned. What this pins is what could quietly go wrong in
// a page that exists to persuade:
//   1. the way in is on screen at once and goes to setup;
//   2. "free" is said only while the launch offer has slots left - store
//      plans are paid once it is gone, and the old footer said "Free." to
//      everyone;
//   3. no word on the page promises escrow (BROKA holds no payments, and a
//      seller repeating that to buyers would be promising protection that is
//      not there), and the note about who pays whom is there to be read;
//   4. nothing overflows on a 320dp phone at a large text size;
//   5. opening it still marks the introduction as seen.
import 'dart:io';

import 'package:broka/screens/store_explainer_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_api.dart';

void main() {
  setUpAll(() async {
    installFakeApi();
    // Real glyph widths for the overflow check: the test font draws every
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

  /// The server's launch offers, with [remaining] free stores left (0: gone).
  void offer({required int remaining, bool alreadyClaimed = false}) {
    setFakeRoute((uri) {
      if (uri.path == '/pricing/launch-offers') {
        return {
          'listing_free': {'limit': 50, 'claimed': 40, 'remaining': 10, 'free_days': 60},
          'store_free': {
            'limit': 10,
            'claimed': 10 - remaining,
            'remaining': remaining,
            'free_days': 60,
            'already_claimed': alreadyClaimed,
          },
        };
      }
      return null;
    });
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'seller-1';
    offer(remaining: 3);
  });

  Future<List<String?>> openExplainer(WidgetTester tester,
      {Size size = const Size(390, 844), double textScale = 1.0}) async {
    final opened = <String?>[];
    tester.view.physicalSize = Size(size.width * 2, size.height * 2);
    tester.view.devicePixelRatio = 2.0;
    tester.platformDispatcher.textScaleFactorTestValue = textScale;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    await tester.pumpWidget(MaterialApp(
      home: const StoreExplainerScreen(animateBackground: false),
      onGenerateRoute: (settings) {
        opened.add(settings.name);
        return MaterialPageRoute(builder: (_) => Text('route ${settings.name}'));
      },
    ));
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    return opened;
  }

  /// Every word the page draws, scrolled through top to bottom: a list only
  /// builds what is near the screen.
  Future<String> everyWord(WidgetTester tester) async {
    final words = <String>{};
    void collect() {
      for (final t in tester.widgetList<Text>(find.byType(Text))) {
        words.add(t.data ?? t.textSpan?.toPlainText() ?? '');
      }
    }

    collect();
    for (var i = 0; i < 12; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -400));
      await tester.pump(const Duration(milliseconds: 200));
      collect();
    }
    return words.join('\n');
  }

  testWidgets('the button is on screen at once, and it goes to setup', (tester) async {
    final opened = await openExplainer(tester);

    final button = find.text('Set up my store');
    expect(button, findsOneWidget);
    // On screen without a scroll: the decision is made wherever reading stops.
    final rect = tester.getRect(button);
    expect(rect.bottom, lessThanOrEqualTo(844));
    expect(rect.top, greaterThan(500), reason: 'pinned under the page, not buried in it');

    // And still there after reading to the end.
    await tester.drag(find.byType(ListView), const Offset(0, -6000));
    await tester.pump(const Duration(milliseconds: 300));
    expect(tester.getRect(button).bottom, lessThanOrEqualTo(844));

    await tester.tap(button);
    await tester.pump(const Duration(milliseconds: 400));
    expect(opened.last, '/store-setup');
  });

  group('"free"', () {
    testWidgets('is said while the launch offer has slots left', (tester) async {
      offer(remaining: 3);
      await openExplainer(tester);
      expect(find.text('FREE TO START'), findsOneWidget);
      expect(find.text('Free to start · takes a few minutes'), findsOneWidget);
      // The server's own words about the offer, as ever.
      expect(find.byKey(const Key('launch-offer-store')), findsOneWidget);
    });

    testWidgets('is not said once the offer is gone', (tester) async {
      offer(remaining: 0);
      await openExplainer(tester);
      expect(find.text('FREE TO START'), findsNothing);
      expect(find.text('Takes a few minutes'), findsOneWidget);
      expect(find.textContaining('Free'), findsNothing);
      expect(find.textContaining('free'), findsNothing);
    });

    testWidgets("is not said to someone who already took theirs", (tester) async {
      offer(remaining: 3, alreadyClaimed: true);
      await openExplainer(tester);
      expect(find.text('FREE TO START'), findsNothing);
      expect(find.text('Takes a few minutes'), findsOneWidget);
    });

    testWidgets('is not said when the offer cannot be read', (tester) async {
      setFakeRoute((uri) =>
          uri.path == '/pricing/launch-offers' ? const FakeResponse.error() : null);
      await openExplainer(tester);
      expect(find.text('FREE TO START'), findsNothing);
      expect(find.text('Takes a few minutes'), findsOneWidget);
    });
  });

  testWidgets('promises no escrow, and says who pays whom', (tester) async {
    await openExplainer(tester);
    final words = await everyWord(tester);

    // BROKA holds no payments while store orders are paid between buyer and
    // store: the page must not suggest otherwise, in any of the usual words.
    for (final banned in ['escrow', 'guarantee', 'protected', 'refund']) {
      expect(words.toLowerCase(), isNot(contains(banned)),
          reason: '"$banned" promises a protection BROKA does not give');
    }
    // The note a seller should be able to repeat to a buyer.
    expect(words, contains("BROKA doesn't hold payments for now"));
    expect(words, contains('Buyers pay you directly'));
    expect(find.byKey(const Key('store-explainer-payments-note')), findsOneWidget);
    // And no invented figures: the page states what a store is, not what it
    // earns.
    expect(RegExp(r'\d+\s?(%|x\b|times)').hasMatch(words), isFalse,
        reason: 'a statistic on this page would be invented');
  });

  testWidgets('shows the idea, the reasons and the steps', (tester) async {
    await openExplainer(tester);
    final words = await everyWord(tester);
    for (final expected in [
      'Your whole shop,',
      'behind one link.',
      'One link instead of twenty',
      'Buyers see the rest',
      'Run it from one place',
      'Look like a business',
      'Open it anywhere',
      'Name your store',
      'Add the details',
      'Share your link',
      'Your record stays the same',
    ]) {
      expect(words, contains(expected));
    }
  });

  testWidgets('nothing overflows on a 320dp phone at a large text size', (tester) async {
    await openExplainer(tester, size: const Size(320, 640), textScale: 1.3);
    expect(tester.takeException(), isNull);
    // The whole page, so every section is built and laid out.
    for (var i = 0; i < 14; i++) {
      await tester.drag(find.byType(ListView), const Offset(0, -350));
      await tester.pump(const Duration(milliseconds: 200));
      expect(tester.takeException(), isNull, reason: 'after scrolling $i');
    }
    // The button stays whole.
    expect(find.text('Set up my store'), findsOneWidget);
  });

  testWidgets('opening it marks the introduction as seen', (tester) async {
    await openExplainer(tester);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getBool('store_explainer_seen'), isTrue);
  });
}
