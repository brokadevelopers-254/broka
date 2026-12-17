// My Store as a command centre: the bottom navigation and what it counts,
// Zeno inside the dashboard (its panel, its notes acting on the screens they
// are about, its questions going to the Marketing Studio), the visitors
// chart read out under a finger, the products' bulk archive, the orders'
// search, sort and All, planning a promotion by channel, recent activity
// when part of it fails, labels that must show whole in a wide face,
// reduced motion, and the destinations the 320dp test in
// store_setup_test.dart does not open.
//
// The backend is test/support/store_fixture.dart - the one the screenshot
// harness draws - and every test reads back what the screens asked it.
import 'dart:convert';

import 'package:broka/core/cache/screen_cache.dart';
import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/listings/data/repositories/listings_repository.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/presentation/my_store_screen.dart';
import 'package:broka/features/stores/presentation/widgets/store_order_lifecycle.dart';
import 'package:broka/features/stores/presentation/widgets/store_share_card.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/widgets/constellation_background.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/store_fixture.dart';

const _overview = Key('my-store-tab-0');
const _products = Key('my-store-tab-1');
const _marketing = Key('my-store-tab-2');
const _orders = Key('my-store-tab-3');

Widget _app(StoreFixture backend, {bool reduceMotion = false}) {
  final client = ApiClient(client: MockClient((r) async => backend.handle(r)));
  return MaterialApp(
    home: MyStoreScreen(
      repository: StoresRepository(client: client),
      listings: ListingsRepository(client: client),
      animateBackground: false,
    ),
    routes: {
      '/zeno': (_) => const Scaffold(body: Text('Typing to Zeno')),
      '/inbox': (_) => const Scaffold(body: Text('Chats')),
    },
    builder: reduceMotion
        ? (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: true),
              child: child!,
            )
        : null,
  );
}

Future<StoreFixture> _open(WidgetTester tester,
    {Size size = const Size(412, 915), void Function(StoreFixture backend)? arrange}) async {
  tester.view.devicePixelRatio = 2;
  tester.view.physicalSize = size * 2;
  addTearDown(tester.view.reset);
  final backend = StoreFixture();
  arrange?.call(backend);
  await tester.pumpWidget(_app(backend));
  await tester.pumpAndSettle();
  return backend;
}

Future<void> _go(WidgetTester tester, Key destination) async {
  await tester.tap(find.byKey(destination));
  await tester.pumpAndSettle();
}

Future<void> _tapVisible(WidgetTester tester, Finder finder) async {
  await tester.ensureVisible(finder);
  await tester.pumpAndSettle();
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

/// Scrolls [list] (a keyed scrolling list) until [target] is built and on
/// screen. A long list builds only what is near the screen, so a target
/// further down cannot simply be found and made visible.
Future<void> _reveal(WidgetTester tester, Finder target, Key list) async {
  await tester.scrollUntilVisible(target, 200,
      scrollable: find.descendant(of: find.byKey(list), matching: find.byType(Scrollable)).first);
  await tester.pumpAndSettle();
  // Built is not always on screen: one long child (the Studio's welcome)
  // counts as shown while any of it is.
  await tester.ensureVisible(target);
  await tester.pumpAndSettle();
}

/// The requests to [path] made after the first [since] requests.
List<http.Request> _asked(StoreFixture backend, String path, {int since = 0}) => [
      for (final r in backend.requests.skip(since))
        if (r.url.path == path) r,
    ];

/// [label] is laid out at its full width - not ended with an ellipsis or a
/// fade - and drawn inside [slot], shrunk to fit if it has to be. The test
/// font draws every letter a full em wide, wider than any real face, so a
/// label that keeps its end here keeps it in the app's serif too.
void _expectWhole(WidgetTester tester, Finder label, Finder slot) {
  final text = tester.renderObject<RenderParagraph>(label);
  final name = text.text.toPlainText();
  expect(text.size.width, greaterThanOrEqualTo(text.getMaxIntrinsicWidth(double.infinity) - 0.01),
      reason: '"$name" is cut short');
  final drawn = tester.getRect(label);
  final room = tester.getRect(slot);
  expect(drawn.left, greaterThanOrEqualTo(room.left - 0.01), reason: '"$name" runs out of its slot');
  expect(drawn.right, lessThanOrEqualTo(room.right + 0.01), reason: '"$name" runs out of its slot');
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'u1';
  });
  tearDown(ScreenCache.debugReset);

  group('Navigation', () {
    testWidgets('counts what waits on the owner, and moves between destinations', (tester) async {
      await _open(tester);

      // One product hidden from buyers; three orders waiting on the store
      // (two requests to answer, one confirmed order to prepare).
      expect(find.descendant(of: find.byKey(_products), matching: find.text('1')), findsOneWidget);
      expect(find.descendant(of: find.byKey(_orders), matching: find.text('3')), findsOneWidget);
      expect(find.byKey(const Key('overview-list')), findsOneWidget);

      await _go(tester, _orders);
      expect(find.byKey(const Key('orders-list')), findsOneWidget);
      expect(find.byKey(const Key('store-order-o1')), findsOneWidget);
      expect(find.byKey(const Key('overview-list')), findsNothing);

      await _go(tester, _products);
      expect(find.byKey(const Key('products-list')), findsOneWidget);
      expect(find.byKey(const Key('store-product-l1')), findsOneWidget);

      await _go(tester, _overview);
      expect(find.byKey(const Key('overview-list')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });
  });

  group('Zeno', () {
    testWidgets("opens from the bar with the server's advice, and asks go to the Studio",
        (tester) async {
      final backend = await _open(tester);

      await tester.tap(find.byKey(const Key('store-zeno-button')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('store-zeno-panel')), findsOneWidget);
      // The server's advice, in its words; nothing Zeno made up.
      expect(find.byKey(const Key('zeno-note-saves_no_chats')), findsOneWidget);
      expect(find.text('Saved, but not bought'), findsOneWidget);

      final ask = find.byKey(const Key('zeno-ask-promote-first'));
      await _reveal(tester, ask, const Key('store-zeno-panel'));
      await tester.tap(ask);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('store-zeno-panel')), findsNothing);
      expect(find.byKey(const Key('zeno-input')), findsOneWidget, reason: 'the Studio is open');
      final turn = _asked(backend, '/stores/s1/marketing/zeno/turn').single;
      expect((jsonDecode(turn.body) as Map)['message'], 'Which of my products should I promote first?');
      expect(tester.takeException(), isNull);
    });

    testWidgets('a note acts on the screen it is about', (tester) async {
      final backend = await _open(tester);
      final before = backend.requests.length;

      await tester.tap(find.byKey(const Key('store-zeno-button')));
      await tester.pumpAndSettle();
      final act = find.descendant(
          of: find.byKey(const Key('zeno-note-saves_no_chats')), matching: find.text('See products'));
      await _reveal(tester, act, const Key('store-zeno-panel'));
      await tester.tap(act);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('store-zeno-panel')), findsNothing);
      expect(find.byKey(const Key('products-list')), findsOneWidget);
      final listed = _asked(backend, '/stores/s1/manage/listings', since: before);
      expect(listed.map((r) => r.url.queryParameters['state']), contains('live'));
    });
  });

  testWidgets('the visitors chart reads out the day under the finger', (tester) async {
    await _open(tester);
    final chart = find.byKey(const Key('store-chart-visits'));
    await _reveal(tester, chart, const Key('overview-list'));
    await tester.ensureVisible(chart);
    await tester.pumpAndSettle();

    String? readout() => tester
        .widget<Semantics>(find.descendant(of: chart, matching: find.byType(Semantics)).first)
        .properties
        .value;
    expect(readout(), isNull);

    final box = tester.getRect(chart);
    await tester.dragFrom(box.centerLeft + const Offset(40, 0), const Offset(160, 0));
    await tester.pumpAndSettle();
    expect(readout(), matches(RegExp(r'^\d{1,2} [A-Z][a-z]{2}: \d+ visitors$')));
  });

  testWidgets('Products: "All shown" selects what can be archived, and archive sends exactly that',
      (tester) async {
    final backend = await _open(tester);
    await _go(tester, _products);

    await tester.tap(find.byKey(const Key('products-select')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('products-select-all')));
    await tester.pumpAndSettle();
    // Not the product in a deal, nor the sold one: the server refuses those.
    expect(find.text('4 selected'), findsOneWidget);

    await tester.tap(find.byKey(const Key('bulk-archive')));
    await tester.pumpAndSettle();
    expect(find.text('Archive 4 products?'), findsOneWidget);
    await tester.tap(find.byKey(const Key('confirm-bulk-archive')));
    await tester.pumpAndSettle();

    final archive = _asked(backend, '/stores/s1/manage/listings/bulk').single;
    expect(jsonDecode(archive.body), {
      'action': 'archive',
      'listing_ids': ['l1', 'l2', 'l5', 'l6'],
    });
    expect(find.text('4 products archived'), findsOneWidget);
  });

  testWidgets('Orders: search, sort and All are what the server is asked for', (tester) async {
    final backend = await _open(tester);
    await _go(tester, _orders);
    var since = backend.requests.length;

    await tester.enterText(find.byKey(const Key('orders-search')), 'amina');
    await tester.pump(const Duration(milliseconds: 450));
    await tester.pumpAndSettle();
    var asked = _asked(backend, '/stores/s1/orders', since: since).last.url.queryParameters;
    expect(asked['q'], 'amina');
    // Every order to begin with, whatever its stage.
    expect(asked['group'], 'all');
    expect(find.byKey(const Key('store-order-o1')), findsOneWidget);
    expect(find.byKey(const Key('store-order-o2')), findsNothing);

    since = backend.requests.length;
    await tester.tap(find.byKey(const Key('orders-sort')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Answer by, soonest').last);
    await tester.pumpAndSettle();
    asked = _asked(backend, '/stores/s1/orders', since: since).last.url.queryParameters;
    expect(asked['sort'], 'expiring');
    expect(asked['q'], 'amina', reason: 'the search stays while the order changes');

    since = backend.requests.length;
    await _tapVisible(tester, find.byKey(const Key('orders-group-needs_action')));
    asked = _asked(backend, '/stores/s1/orders', since: since).last.url.queryParameters;
    expect(asked['group'], 'needs_action');
    expect(asked['sort'], 'expiring');
    expect(asked['q'], 'amina');
  });

  testWidgets('Marketing: a promotion planned by channel opens the builder with them, and saves them',
      (tester) async {
    final backend = await _open(tester);
    await _go(tester, _marketing);

    final instagram = find.byKey(const Key('plan-platform-instagram'));
    await _reveal(tester, instagram, const Key('zeno-conversation'));
    await tester.tap(instagram);
    await tester.pumpAndSettle();
    await _tapVisible(tester, find.byKey(const Key('marketing-plan-start')));

    Finder ticked(String platform) => find.descendant(
        of: find.byKey(Key('platform-$platform')), matching: find.byIcon(Icons.check_rounded));
    expect(ticked('whatsapp'), findsOneWidget);
    expect(ticked('instagram'), findsOneWidget);
    expect(ticked('tiktok'), findsNothing);

    final save = find.byKey(const Key('save-campaign-draft'));
    await _reveal(tester, save, const Key('campaign-builder-list'));
    await tester.tap(save);
    await tester.pumpAndSettle();
    final created = backend.requests
        .singleWhere((r) => r.method == 'POST' && r.url.path == '/stores/s1/marketing/campaigns');
    final body = jsonDecode(created.body) as Map<String, dynamic>;
    expect(body['platforms'], ['whatsapp', 'instagram']);
    expect(body['generate'], isFalse);
  });

  // 2026-12-14, asked from a phone: "New campaign" was a plain form on a flat
  // background, unlike the app around it.
  for (final size in const [Size(412, 915), Size(320, 640)]) {
    testWidgets('Marketing: New campaign is on the app\'s starfield, in numbered steps, with the brief read back '
        '(${size.width.toInt()}dp)', (tester) async {
      final backend = await _open(tester, size: size);
      await _go(tester, _marketing);
      final instagram = find.byKey(const Key('plan-platform-instagram'));
      await _reveal(tester, instagram, const Key('zeno-conversation'));
      await tester.tap(instagram);
      await tester.pumpAndSettle();
      await _tapVisible(tester, find.byKey(const Key('marketing-plan-start')));

      final list = find.byKey(const Key('campaign-builder-list'));
      expect(find.ancestor(of: list, matching: find.byType(ConstellationBackground)), findsOneWidget);
      expect(find.text('NEW CAMPAIGN'), findsOneWidget, reason: "Home's glowing title");
      expect(find.text('For Clanix Electronics · Zeno writes it'), findsOneWidget);
      expect(find.text('What to promote'), findsOneWidget);
      expect(find.text('What it should do'), findsOneWidget);
      // The list scrolls one way here: pick the goal first, then go down.
      final goal = find.byKey(const Key('objective-enquiries'));
      await _reveal(tester, goal, const Key('campaign-builder-list'));
      await tester.tap(goal);
      await tester.pumpAndSettle();
      for (final step in ['Where you will post it', 'Voice and language', 'Anything else?']) {
        await _reveal(tester, find.text(step), const Key('campaign-builder-list'));
      }
      final brief = find.byKey(const Key('campaign-brief'));
      await _reveal(tester, brief, const Key('campaign-builder-list'));
      String said(Finder f) => tester.widgetList<Text>(find.descendant(of: f, matching: find.byType(Text)))
          .map((t) => t.data ?? '').join(' | ');
      expect(said(brief), allOf(contains('The whole store'), contains('Get enquiries'),
          contains('WhatsApp, Instagram'), contains('Friendly · English')));
      expect(tester.takeException(), isNull, reason: 'nothing overflows');

      await _reveal(tester, find.byKey(const Key('save-campaign-draft')), const Key('campaign-builder-list'));
      await tester.tap(find.byKey(const Key('save-campaign-draft')));
      await tester.pumpAndSettle();
      final body = jsonDecode(backend.requests
          .lastWhere((r) => r.method == 'POST' && r.url.path == '/stores/s1/marketing/campaigns').body) as Map;
      expect(body['objective'], 'enquiries', reason: 'what is sent is unchanged');
    });
  }

  group('Recent activity', () {
    testWidgets('shows the newest orders and reviews, newest first', (tester) async {
      final backend = await _open(tester);
      await _reveal(tester, find.byKey(const Key('activity-review-r1')), const Key('overview-list'));

      final order = find.byKey(const Key('activity-order-o1'));
      final review = find.byKey(const Key('activity-review-r1'));
      expect(order, findsOneWidget);
      expect(review, findsOneWidget);
      expect(tester.getTopLeft(order).dy, lessThan(tester.getTopLeft(review).dy));
      // The rating in words, which a screen reader reads as one: five "★"
      // were read as "black star" five times.
      expect(find.descendant(of: review, matching: find.text('5 stars from Peter K.')), findsOneWidget);
      expect(find.byKey(const Key('activity-partial')), findsNothing);
      final asked = _asked(backend, '/stores/s1/orders')
          .where((r) => r.url.queryParameters['sort'] == 'updated')
          .single
          .url
          .queryParameters;
      expect(asked['group'], 'all');
    });

    testWidgets('says what could not load instead of leaving it out', (tester) async {
      await _open(tester, arrange: (backend) {
        backend.overrides['GET /stores/s1/reviews'] =
            (_) => fixtureJson({'detail': 'Service unavailable'}, 503);
      });
      await _reveal(tester, find.byKey(const Key('activity-partial')), const Key('overview-list'));

      expect(find.byKey(const Key('activity-order-o1')), findsOneWidget);
      expect(find.byKey(const Key('activity-review-r1')), findsNothing);
      expect(find.byKey(const Key('activity-partial')), findsOneWidget);
      expect(find.textContaining("Couldn't load your latest reviews"), findsOneWidget);
    });
  });

  // In the app's serif, wider than the sans these rows were laid out in,
  // labels lost their ends: "WhatsAp", "Instagra" and "Faceboo" six across
  // a 412dp phone, and "Intere..." and the orders pipeline's "With buy..."
  // at 360dp. A label too long for its slot is shrunk to fit it, never cut.
  group('Labels show whole', () {
    testWidgets("the Overview's figures, three across at 360dp", (tester) async {
      await _open(tester, size: const Size(360, 780));
      // Top to bottom: the list only scrolls down to reveal.
      for (final (key, name) in const [
        ('visits-total', 'Visitors'),
        ('kpi-interested', 'Interested'),
        ('kpi-chats', 'Chats'),
        ('kpi-saves', 'Saves'),
        ('kpi-views', 'Product views'),
      ]) {
        final tile = find.byKey(Key(key));
        await _reveal(tester, tile, const Key('overview-list'));
        _expectWhole(tester, find.descendant(of: tile, matching: find.text(name)), tile);
      }
    });

    testWidgets('the share row, six across', (tester) async {
      await _open(tester);
      final card = find.byType(StoreShareCard);
      await _reveal(tester, card, const Key('overview-list'));

      final rects = <Rect>[];
      for (final name in const ['WhatsApp', 'TikTok', 'Instagram', 'Facebook']) {
        final label = find.descendant(of: card, matching: find.text(name));
        _expectWhole(tester, label, card);
        rects.add(tester.getRect(label));
      }
      // One row: a label that was shrunk is shorter, so their centres
      // differ by a pixel or two, but every one lies across the first.
      for (final r in rects) {
        expect(r.top < rects.first.bottom && r.bottom > rects.first.top, isTrue,
            reason: 'one row, six across, at 412dp');
      }
      for (var i = 0; i + 1 < rects.length; i++) {
        expect(rects[i].right, lessThanOrEqualTo(rects[i + 1].left), reason: 'labels ${i + 1} and ${i + 2} overlap');
      }
    });

    testWidgets("an order's stages at 360dp, never broken inside a word", (tester) async {
      await _open(tester, size: const Size(360, 780));
      await _go(tester, _orders);
      await tester.tap(find.byKey(const Key('store-order-o1')));
      await tester.pumpAndSettle();

      final stepper = find.byWidgetPredicate((w) => w is StoreOrderStepper && !w.compact);
      expect(stepper, findsOneWidget);
      final rects = <Rect>[];
      // A word to a line: "Handed over" is two.
      for (final name in const ['Requested', 'Answered', 'Confirmed', 'Handed\nover', 'Received']) {
        final label = find.descendant(of: stepper, matching: find.text(name));
        _expectWhole(tester, label, stepper);
        rects.add(tester.getRect(label));
      }
      for (var i = 0; i + 1 < rects.length; i++) {
        expect(rects[i + 1].left - rects[i].right, greaterThanOrEqualTo(2),
            reason: 'stages ${i + 1} and ${i + 2} run together');
      }
    });

    testWidgets("the orders pipeline's stages at 360dp", (tester) async {
      await _open(tester, size: const Size(360, 780));
      await _go(tester, _orders);

      final rects = <Rect>[];
      for (final (group, name) in const [
        ('new', 'New'),
        ('awaiting_buyer', 'With buyer'),
        ('to_fulfil', 'To prepare'),
        ('ready_or_dispatched', 'On its way'),
        ('completed', 'Received'),
      ]) {
        final stage = find.byKey(Key('orders-stage-$group'));
        final label = find.descendant(of: stage, matching: find.text(name));
        _expectWhole(tester, label, stage);
        rects.add(tester.getRect(label));
      }
      // Each fills its own fifth when shrunk; two of them must not read as
      // one ("With buyerTo prepare").
      for (var i = 0; i + 1 < rects.length; i++) {
        expect(rects[i + 1].left - rects[i].right, greaterThanOrEqualTo(4),
            reason: 'labels ${i + 1} and ${i + 2} run together');
      }
    });
  });

  testWidgets('with animations off, nothing on the Overview moves once it has loaded', (tester) async {
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(412, 915) * 2;
    addTearDown(tester.view.reset);

    Future<bool> movingAfterLoad({required bool reduceMotion}) async {
      await tester.pumpWidget(_app(StoreFixture(), reduceMotion: reduceMotion));
      // The stand-in backend answers at once; no time passes, so an entrance
      // that runs would still be running.
      for (var i = 0; i < 6; i++) {
        await tester.pump();
      }
      expect(find.byKey(const Key('visits-total')), findsOneWidget);
      final moving = tester.hasRunningAnimations;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      ScreenCache.debugReset();
      return moving;
    }

    expect(await movingAfterLoad(reduceMotion: false), isTrue,
        reason: 'with motion on, the sections rise into place');
    expect(await movingAfterLoad(reduceMotion: true), isFalse);
  });

  // store_setup_test.dart opens the Overview, Products and Settings at
  // 320dp and 430dp; these are the rest.
  for (final size in const [Size(320, 568), Size(430, 932)]) {
    testWidgets('Orders, Marketing and Zeno fit at ${size.width.toInt()}dp', (tester) async {
      await _open(tester, size: size);
      expect(tester.takeException(), isNull, reason: 'Overview at $size');

      await tester.tap(find.byKey(const Key('store-zeno-button')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Zeno at $size');
      Navigator.of(tester.element(find.byKey(const Key('store-zeno-panel')))).pop();
      await tester.pumpAndSettle();

      await _go(tester, _orders);
      expect(tester.takeException(), isNull, reason: 'Orders at $size');
      await tester.drag(find.byKey(const Key('orders-list')), const Offset(0, -600));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Orders scrolled at $size');

      await _go(tester, _marketing);
      expect(tester.takeException(), isNull, reason: 'Marketing at $size');
      await tester.tap(find.byKey(const Key('store-zeno-button')));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'Zeno over Marketing at $size');
    });
  }
}
