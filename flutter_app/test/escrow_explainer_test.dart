// The escrow explainer in the app: a large 16:9 preview card - the video's
// picture, a play button and its length - that plays the 1:15 video in its own
// frame when tapped (2026-12-06: no screen of its own).
//
// Where it is: the escrow screens - Pay with escrow (first, all of it on the
// first screen), the comparison and a provider's details (after the required
// notice) and the paying-safely sheet - and the product screen, the store cart
// and How BROKA works. NOT Home: it moved off the feed to the escrow screens.
//
// What these pin: the card is on each of those, in both builds where the screen
// is (the default build hides payments - payments_shown.dart - and the screens
// take their escrow topics out, so "also when payments are hidden" is the case
// that could silently go missing); it is as wide as its column and 16:9; it
// creates NO player until it is tapped (the card costs a picture, not a decoder,
// and not a byte of the 19.8 MB video); a tap plays the exact video in the card
// and opens no browser and no screen; the picture is the one the website uses;
// neither file is in the app; and the two platforms name the same addresses.
//
// How the player itself behaves - controls, failure, leaving - is in
// escrow_explainer_player_test.dart. What neither can say is whether ExoPlayer
// plays the file: the platform is a fake (support/fake_video_player.dart).
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show SemanticsAction, SemanticsFlag;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart' show DataSourceType;

import 'package:broka/core/utils/result.dart';
import 'package:broka/features/safe_payment/escrow_callout.dart';
import 'package:broka/features/safe_payment/escrow_explainer_card.dart';
import 'package:broka/features/safe_payment/escrow_explainer_media.dart';
import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/safe_payment/provider_comparison_screen.dart';
import 'package:broka/features/safe_payment/provider_detail_screen.dart';
import 'package:broka/features/safe_payment/provider_directory.dart';
import 'package:broka/features/safe_payment/provider_directory_repository.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/presentation/store_cart_screen.dart';
import 'package:broka/models/listing.dart';
import 'package:broka/screens/home_screen.dart';
import 'package:broka/screens/how_broka_works_screen.dart';
import 'package:broka/screens/product_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/widgets/product_card.dart';

import 'support/fake_api.dart';
import 'support/fake_network_image.dart';
import 'support/fake_video_player.dart';

const _video = 'https://videos.broka.co.ke/education/escrow-explainer.mp4';
const _thumbnail = 'https://videos.broka.co.ke/education/escrow-explainer-thumbnail.webp';

const _card = Key('escrow-explainer-card');
const _preview = Key('escrow-explainer-preview');

// BROKA taking no payments - the server's answer for launch.
const _info = SafePaymentInfo(
  inAppPayments: false,
  message: 'Paying through BROKA is paused.',
  advice: ['Meet in a busy public place and check the item works before you pay.'],
  providers: [],
  disclaimer: "These are independent services. BROKA doesn't run them.",
);

class _FakeSafePayment extends SafePaymentRepository {
  @override
  Future<SafePaymentInfo?> fetch() async => _info;
}

/// The comparison's list, from the fixture its own tests use.
ProviderDirectory _directory() => ProviderDirectory.tryParse(
      jsonDecode(File('test/fixtures/directory_plain.json').readAsStringSync()) as Map<String, dynamic>,
      fetchedAt: DateTime.utc(2026, 11, 16, 9),
    )!;

class _FakeDirectory extends ProviderDirectoryRepository {
  /// Answers in turn, the last one again once they run out.
  _FakeDirectory([List<Result<ProviderDirectory>>? answers]) : _answers = answers ?? [Success(_directory())];
  final List<Result<ProviderDirectory>> _answers;
  int _asked = 0;

  @override
  Future<Result<ProviderDirectory>> fetch({DirectoryQuery query = const DirectoryQuery(), bool forceRefresh = false}) async =>
      _answers[_asked++ < _answers.length ? _asked - 1 : _answers.length - 1];
}

/// Every route pushed, so a test can say none was.
class _Pushes extends NavigatorObserver {
  final List<Route<dynamic>> routes = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => routes.add(route);
}

Future<void> _settle(WidgetTester tester) async {
  // The ambient backgrounds never settle: pump a while instead.
  for (var i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  late FakeVideoPlayer platform;
  late FakeImageNetwork images;
  // Whatever this run's build default is, put it back: the tests below set it.
  final buildDefault = paymentsShown;

  setUpAll(installFakeApi);

  setUp(() {
    platform = FakeVideoPlayer()..install();
    // The picture is on the host; the fake says it is, so a test can say which
    // address the card asked for. (The real thing is a 404 until it is uploaded.)
    images = FakeImageNetwork(available: [_thumbnail])..install();
    SharedPreferences.setMockInitialValues({});
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/shared_preferences'),
      (call) async => call.method == 'getAll' ? <String, Object>{} : null,
    );
  });

  tearDown(() {
    platform.uninstall();
    images.uninstall();
    paymentsShown = buildDefault;
    setFakeRoute(null);
  });

  Future<void> scrollTo(WidgetTester tester, Finder f) =>
      tester.scrollUntilVisible(f, 300, scrollable: find.byType(Scrollable).first);

  void phone(WidgetTester tester, {double width = 390, double height = 844}) {
    tester.view.physicalSize = Size(width * 3.0, height * 3.0);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
  }

  /// The card as a screen holds it: in a column of [width], with LOOSE
  /// constraints on the card itself (a Column's child is not told how wide to be).
  /// A tight box around it would force any size a card chose back to the column's
  /// - and hide a card that had shrunk to a small fixed-size player.
  Widget bare({double width = 360, NavigatorObserver? observer}) => MaterialApp(
        navigatorObservers: [if (observer != null) observer],
        home: Scaffold(
          body: Align(
            alignment: Alignment.topLeft,
            child: SizedBox(
              width: width,
              child: const Column(mainAxisSize: MainAxisSize.min, children: [EscrowExplainerCard()]),
            ),
          ),
        ),
      );

  /// The platform has opened the file; the card starts it.
  Future<void> ready(WidgetTester tester) async {
    for (var i = 0; i < 2; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  /// A playing card runs the player's position timer: take it off, as leaving
  /// the screen does, before the test ends.
  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
  }

  group('the card', () {
    testWidgets('is a large 16:9 preview with a visible play button and its length, as wide as its column',
        (tester) async {
      for (final width in [320.0, 360.0, 411.0]) {
        await tester.pumpWidget(bare(width: width));
        await tester.pump();

        final card = tester.getSize(find.byKey(_card));
        final preview = tester.getSize(find.byKey(_preview));
        expect(card.width, width, reason: 'the whole column, not a small fixed player ($width)');
        expect(preview.width, width, reason: 'the preview fills the card, edge to edge ($width)');
        expect(preview.width / preview.height, closeTo(16 / 9, 0.01), reason: '16:9 at $width');
        expect(preview.height, greaterThan(width * 0.5), reason: 'large, not a thumbnail');
        expect(find.descendant(of: find.byKey(_card), matching: find.byIcon(Icons.play_arrow_rounded)),
            findsOneWidget);
        expect(find.descendant(of: find.byKey(const Key('escrow-explainer-length')), matching: find.text('1:15')),
            findsOneWidget);
        expect(find.text('How escrow works'), findsOneWidget);
      }
    });

    testWidgets("shows BROKA's own picture of the video from the video host - the website's picture",
        (tester) async {
      await tester.pumpWidget(bare());
      await tester.pump();

      expect(images.requested, [_thumbnail]);
      expect(images.loaded(_thumbnail), findsOneWidget);
    });

    testWidgets('shows all of the picture, never a crop of it: the captions are in the frame', (tester) async {
      await tester.pumpWidget(bare());
      await tester.pump();

      expect(images.fits[_thumbnail], BoxFit.contain, reason: '`cover` would cut the words off the caption');
    });

    testWidgets("keeps its gradient, its play button and its length when the picture isn't on the host yet",
        (tester) async {
      // It is a separate object next to the MP4 and has to be uploaded; until
      // then the card must still look like one, and must still play.
      images.uninstall();
      images = FakeImageNetwork()..install();
      await tester.pumpWidget(bare());
      await tester.pump();

      expect(images.requested, [_thumbnail]);
      expect(images.loaded(_thumbnail), findsNothing);
      expect(find.byKey(const Key('escrow-explainer-play')), findsOneWidget);
      expect(find.text('1:15'), findsOneWidget);
      expect(find.byIcon(Icons.shield_rounded), findsOneWidget, reason: "the card's own backdrop");
      expect(tester.takeException(), isNull);

      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);
      expect(platform.created, hasLength(1), reason: 'and a tap still plays it');
      await leave(tester);
    });

    testWidgets('creates NO player and asks for none of the video until it is tapped', (tester) async {
      await tester.pumpWidget(bare());
      await tester.pump(const Duration(seconds: 2));

      expect(platform.created, isEmpty);
      expect(platform.live, 0);
      // Nor does it fetch the video as a picture: the one image is the preview.
      expect(images.requested, [_thumbnail]);
    });

    testWidgets('a tap plays the exact video IN THE CARD: no screen is opened, and no browser', (tester) async {
      // A launch would go through this channel (url_launcher): it must stay silent.
      final launches = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/url_launcher'),
        (call) async {
          launches.add(call);
          return true;
        },
      );
      addTearDown(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('plugins.flutter.io/url_launcher'), null));
      final pushes = _Pushes();

      await tester.pumpWidget(bare(observer: pushes));
      final before = pushes.routes.length;
      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);

      expect(platform.created, hasLength(1));
      expect(platform.created.single.sourceType, DataSourceType.network);
      expect(platform.created.single.uri, _video);
      expect(find.descendant(of: find.byKey(_card), matching: find.byKey(const ValueKey('video-view:1'))),
          findsOneWidget, reason: 'the video is in the card');
      expect(pushes.routes, hasLength(before), reason: 'on the same screen, not one of its own');
      expect(launches, isEmpty, reason: 'in the app, not in the browser');
      await leave(tester);
    });

    testWidgets('is a button a screen reader can press, named for what it does', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await tester.pumpWidget(bare());
        final data = tester.getSemantics(find.byKey(_card)).getSemanticsData();
        expect(data.hasFlag(SemanticsFlag.isButton), isTrue);
        expect(data.hasAction(SemanticsAction.tap), isTrue, reason: 'TalkBack activates a button by its tap action');
        expect(data.label, 'Play the escrow explainer video, 1 minute 15 seconds');
      } finally {
        // Before the test ends: the framework checks, and addTearDown is later.
        semantics.dispose();
      }
    });

    testWidgets('fits a 320dp phone at twice the text size without overflowing - waiting, failed and playing',
        (tester) async {
      // Tall: the column around the card here does not scroll, as a screen's
      // list does, and twice-size words make the card itself tall.
      tester.view.physicalSize = const Size(640, 2400);
      tester.view.devicePixelRatio = 2.0;
      tester.platformDispatcher.textScaleFactorTestValue = 2.0;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      await tester.pumpWidget(bare(width: 320));
      await tester.pump();
      expect(tester.takeException(), isNull, reason: 'a RenderFlex overflow is reported as an exception');
      expect(tester.getRect(find.byKey(_card)).right, lessThanOrEqualTo(320));

      platform.failToOpen = true;
      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);
      expect(find.byKey(const Key('escrow-explainer-failed')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'the failure message, at twice the size');

      platform.failToOpen = false;
      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);
      expect(find.byKey(const Key('escrow-explainer-play-pause')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'the controls, at twice the size');
      await leave(tester);
    });

    testWidgets("promises nothing about money: it says to watch before paying, not what anyone holds",
        (tester) async {
      await tester.pumpWidget(bare());
      final words = tester.widgetList<Text>(find.descendant(of: find.byKey(_card), matching: find.byType(Text)))
          .map((t) => t.data ?? '')
          .join(' ');
      expect(words, contains('Watch it before you pay anyone'));
      expect(words, isNot(matches(RegExp(r'protect|guarantee|safe|BROKA holds|held', caseSensitive: false))));
    });
  });

  group('where it is', () {
    testWidgets('Pay with escrow: the first thing on it, and all of it on the first screen', (tester) async {
      paymentsShown = true;
      // A small phone, held upright: if it fits here it fits on the others.
      phone(tester, width: 360, height: 640);
      await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(repository: _FakeSafePayment())));
      await tester.pump(const Duration(seconds: 1));

      final list = tester.getRect(find.byType(Scrollable).first);
      final card = tester.getRect(find.byKey(_card));
      expect(card.top, greaterThanOrEqualTo(list.top));
      expect(card.bottom, lessThanOrEqualTo(list.bottom), reason: 'seen without scrolling');
      expect(card.top, lessThan(tester.getRect(find.text('Pay safely with escrow')).top),
          reason: 'before the hero');
      expect(find.byKey(_card), findsOneWidget);

      // And it plays there.
      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);
      expect(find.descendant(of: find.byKey(_card), matching: find.byKey(const ValueKey('video-view:1'))),
          findsOneWidget);
      expect(find.byType(EscrowServicesScreen), findsOneWidget);
      await leave(tester);
    });

    // On these two the required notice stays first (provider_widgets.dart).
    // (The test font's letters are a full em wide, so the notice is far taller
    // here than on a phone: where the card ends on screen is not something
    // this can measure. The order is.)
    testWidgets('Compare escrow services: straight after the required notice, so before the calculator',
        (tester) async {
      paymentsShown = true;
      phone(tester);
      await tester.pumpWidget(MaterialApp(home: ProviderComparisonScreen(repository: _FakeDirectory())));
      await tester.pump(const Duration(seconds: 1));

      // Built on opening: a lazy list builds only what is on screen or just below.
      expect(find.byKey(_card), findsOneWidget);
      final notice = tester.getRect(find.byKey(const Key('disclosure-box')));
      final card = tester.getRect(find.byKey(_card));
      expect(card.top, greaterThan(notice.bottom));
      expect(card.top - notice.bottom, lessThan(40), reason: 'nothing between them');
    });

    testWidgets('Compare escrow services: a banner appearing above a playing video does not throw it away',
        (tester) async {
      paymentsShown = true;
      // Tall enough that the card is on screen at the top of the list (the
      // test font makes the notice above it tall), where a pull refreshes.
      phone(tester, height: 1600);
      // The list, then a refresh that fails: the error banner goes in above the card.
      await tester.pumpWidget(MaterialApp(
        home: ProviderComparisonScreen(
          repository: _FakeDirectory([Success(_directory()), const Failure("Can't reach BROKA right now.")]),
        ),
      ));
      await tester.pump(const Duration(seconds: 1));
      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);
      expect(find.byKey(const ValueKey('video-view:1')), findsOneWidget);

      // Pull to refresh: past a quarter of the list's height, from its top.
      await tester.fling(find.byType(Scrollable).first, const Offset(0, 900), 1500);
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 200));
      }

      expect(find.byKey(const Key('error-banner')), findsOneWidget);
      expect(find.byKey(const ValueKey('video-view:1')), findsOneWidget, reason: 'the same video, still in the card');
      expect(platform.created, hasLength(1));
      expect(platform.live, 1);
      await leave(tester);
    });

    testWidgets("a provider's details: after who the provider is, before its fees", (tester) async {
      paymentsShown = true;
      phone(tester);
      final dir = _directory();
      await tester.pumpWidget(MaterialApp(
        home: ProviderDetailScreen(provider: dir.byId('kenyaescrow')!, notice: dir.notice, points: dir.points),
      ));
      await tester.pump(const Duration(seconds: 1));
      await scrollTo(tester, find.byKey(const Key('section-2')));

      final card = tester.getRect(find.byKey(_card));
      expect(card.top, greaterThan(tester.getRect(find.byKey(const Key('section-1'))).bottom));
      expect(card.bottom, lessThan(tester.getRect(find.byKey(const Key('section-2'))).top));
    });

    testWidgets('the paying-safely sheet a pay button opens: under its words, before Zeno', (tester) async {
      phone(tester);
      await tester.pumpWidget(const MaterialApp(home: Scaffold(body: SafePaymentView(info: _info))));
      await tester.pump();

      final card = tester.getRect(find.byKey(_card));
      expect(card.top, greaterThan(tester.getRect(find.textContaining("BROKA doesn't take payments")).bottom));
      expect(card.bottom, lessThan(tester.getRect(find.text('Let Zeno guide me, step by step')).top));
      expect(card.bottom, lessThanOrEqualTo(844));
    });

    testWidgets('How BROKA works, in the paying-safely card, with payments hidden (the default build)',
        (tester) async {
      paymentsShown = false;
      await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(repository: _FakeSafePayment())));
      await tester.pump(const Duration(seconds: 1));
      await scrollTo(tester, find.byKey(_card));

      final section = find.byKey(const ValueKey('topic-Paying safely'));
      expect(find.descendant(of: section, matching: find.byKey(_card)), findsOneWidget);
      expect(find.byKey(_card), findsOneWidget, reason: 'one card, on this screen');
      // The screen's own promise while payments are hidden is untouched.
      expect(find.byType(EscrowCallout), findsNothing);
      expect(find.text('Pay safely with escrow'), findsNothing);
      expect(find.text('Walk me through paying with escrow'), findsNothing);
      expect(find.text('Escrow: how money moves'), findsNothing);
    });

    testWidgets('How BROKA works, in "Pay safely with escrow", with payments shown - Zeno and the services link as they were',
        (tester) async {
      paymentsShown = true;
      await tester.pumpWidget(MaterialApp(home: HowBrokaWorksScreen(repository: _FakeSafePayment())));
      await tester.pump(const Duration(seconds: 1));
      await scrollTo(tester, find.text('Escrow services and safety tips'));

      final section = find.byKey(const ValueKey('topic-Pay safely with escrow'));
      expect(find.descendant(of: section, matching: find.byKey(_card)), findsOneWidget);
      expect(find.descendant(of: section, matching: find.text('Let Zeno guide me, step by step')), findsOneWidget);
      expect(find.descendant(of: section, matching: find.text('Escrow services and safety tips')), findsOneWidget);
      expect(find.byType(EscrowCallout), findsOneWidget, reason: 'the callout above it is untouched');
    });

    testWidgets("not where BROKA's own escrow is the topic: the video says BROKA holds no money", (tester) async {
      paymentsShown = true;
      await tester.pumpWidget(MaterialApp(
        home: HowBrokaWorksScreen(
            repository: _InAppPayments()),
      ));
      await tester.pump(const Duration(seconds: 1));
      await scrollTo(tester, find.text('Escrow: how money moves'));

      expect(find.text('Escrow: how money moves'), findsOneWidget);
      expect(find.byKey(_card), findsNothing);
    });

    for (final shown in [false, true]) {
      testWidgets('the store cart, with payments ${shown ? 'shown' : 'hidden'}', (tester) async {
        paymentsShown = shown;
        SharedPreferences.setMockInitialValues({'auth_token': 't', 'user_id': 'buyer-1'});
        await ApiService.loadSavedSession();
        addTearDown(ApiService.clearSession);
        StoreCart.resetAll();
        addTearDown(StoreCart.resetAll);
        final cart = StoreCart.of('s1');
        await cart.load();
        cart.add(const CartItem(
            listingId: 'l1', name: 'Samsung A15', price: 18000, category: 'Electronics'));
        await tester.pumpWidget(const MaterialApp(
          home: StoreCartScreen(storeId: 's1', storeName: 'Clanix Electronics', animateBackground: false),
        ));
        await tester.pumpAndSettle();
        await scrollTo(tester, find.byKey(_card));

        expect(find.byKey(_card), findsOneWidget);
        expect(find.byKey(const Key('cart-list')), findsOneWidget);
      });
    }

    testWidgets('the store cart: taking a line out while the video plays does not throw it away', (tester) async {
      SharedPreferences.setMockInitialValues({'auth_token': 't', 'user_id': 'buyer-1'});
      await ApiService.loadSavedSession();
      addTearDown(ApiService.clearSession);
      StoreCart.resetAll();
      addTearDown(StoreCart.resetAll);
      final cart = StoreCart.of('s1');
      await cart.load();
      cart.add(const CartItem(listingId: 'l1', name: 'Samsung A15', price: 18000, category: 'Electronics'));
      cart.add(const CartItem(listingId: 'l2', name: 'Oraimo Spacebuds', price: 1500, category: 'Electronics'));
      phone(tester, height: 1600);
      await tester.pumpWidget(const MaterialApp(
        home: StoreCartScreen(storeId: 's1', storeName: 'Clanix Electronics', animateBackground: false),
      ));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(_card));
      await tester.pump();
      await tester.tap(find.byKey(_card));
      await tester.pump();
      await ready(tester);
      expect(find.byKey(const ValueKey('video-view:1')), findsOneWidget);

      cart.remove('l1');
      await tester.pump();

      expect(find.byKey(const Key('cart-item-l1')), findsNothing);
      expect(find.byKey(const ValueKey('video-view:1')), findsOneWidget, reason: 'the same video, still in the card');
      expect(platform.live, 1);
      await leave(tester);
    });

    for (final shown in [false, true]) {
      testWidgets('the product screen, with payments ${shown ? 'shown' : 'hidden'}', (tester) async {
        paymentsShown = shown;
        SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'buyer-1', 'user_name': 'Amina'});
        await ApiService.loadSavedSession();
        setFakeRoute((uri) => uri.path == '/auth/user/seller-1'
            ? {'id': 'seller-1', 'name': 'Grace Akinyi', 'is_verified': true, 'completed_deals': 14}
            : null);
        await tester.pumpWidget(MaterialApp(
          onGenerateRoute: (s) => MaterialPageRoute(
            settings: RouteSettings(name: '/product', arguments: _listing(sellerId: 'seller-1')),
            builder: (_) => const ProductScreen(animateBackground: false),
          ),
        ));
        await tester.pumpAndSettle();
        await scrollTo(tester, find.byKey(_card));

        expect(find.byKey(_card), findsOneWidget);
      });
    }

    testWidgets("not on a seller's own listing: it is for the buyer deciding how to pay", (tester) async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1', 'user_name': 'Grace'});
      await ApiService.loadSavedSession();
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (s) => MaterialPageRoute(
          settings: RouteSettings(name: '/product', arguments: _listing(sellerId: 'seller-1')),
          builder: (_) => const ProductScreen(animateBackground: false),
        ),
      ));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(Scrollable).first, const Offset(0, -4000));
      await tester.pumpAndSettle();

      expect(find.byKey(_card), findsNothing);
    });

    // It was a tile after the feed's first row (2026-12-05); since 2026-12-06
    // it is on the escrow screens instead. Home is the listings.
    for (final shown in [false, true]) {
      testWidgets('NOT on Home, with payments ${shown ? 'shown' : 'hidden'}', (tester) async {
        paymentsShown = shown;
        phone(tester);
        await tester.pumpWidget(const MaterialApp(home: HomeScreen()));
        await _settle(tester);

        // The feed is there - so the card's absence is not an empty Home's.
        expect(find.byType(ProductCard), findsWidgets);
        expect(find.byType(EscrowExplainerCard), findsNothing);
        // Nor further down the feed, where the first row ends.
        await tester.drag(find.byType(Scrollable).first, const Offset(0, -600));
        await _settle(tester);
        expect(find.byType(EscrowExplainerCard), findsNothing);
      });
    }
  });

  group('and is not in the app', () {
    test('the video and its picture are not bundled: nothing in assets/, nothing in pubspec.yaml', () {
      final files = Directory('assets')
          .listSync(recursive: true)
          .whereType<File>()
          .map((f) => f.path.toLowerCase())
          .toList();
      // Neither the video nor its picture, by name...
      expect(files.where((p) => p.contains('explainer')), isEmpty,
          reason: 'both are streamed from videos.broka.co.ke');
      // ...and no video of any kind, whatever it is called.
      const videoTypes = ['.mp4', '.m4v', '.mov', '.webm', '.mkv', '.avi'];
      expect(files.where((p) => videoTypes.any(p.endsWith)), isEmpty);
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, isNot(contains('escrow-explainer')));
    });

    test('it plays with the platform player: no web view, and no player library beyond video_player', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      expect(pubspec, contains('video_player:'));
      for (final other in ['webview_flutter', 'flutter_inappwebview', 'chewie', 'better_player', 'webview_']) {
        expect(pubspec, isNot(contains(other)), reason: other);
      }
    });
  });

  group('both platforms play the same video', () {
    test("the app's addresses are the website's", () {
      expect(kEscrowExplainerUrl, _video);
      expect(kEscrowExplainerThumbnailUrl, _thumbnail);
      expect(Uri.parse(kEscrowExplainerUrl).scheme, 'https');
      expect(kEscrowExplainerLength, '1:15');

      // web/src/lib/safety.ts (ESCROW_EXPLAINER) is the website's single copy.
      final web = File('../web/src/lib/safety.ts').readAsStringSync();
      String field(String name) => RegExp("$name: '([^']+)'").firstMatch(web)!.group(1)!;
      expect(field('url'), kEscrowExplainerUrl, reason: 'the website plays a different video');
      expect(field('thumbnailUrl'), kEscrowExplainerThumbnailUrl, reason: 'the website shows a different picture');
      expect(field('length'), kEscrowExplainerLength);
    });
  });
}

class _InAppPayments extends SafePaymentRepository {
  @override
  Future<SafePaymentInfo?> fetch() async => const SafePaymentInfo(
      inAppPayments: true, message: '', advice: [], providers: [], disclaimer: '');
}

Listing _listing({required String sellerId}) => Listing(
      id: 'listing-1',
      name: 'iPhone 13 128GB',
      category: 'Electronics',
      price: 78000,
      description: 'Battery health 89%.',
      priceNegotiable: true,
      deliveryAvailable: true,
      locationName: 'Westlands, Nairobi',
      listingType: 'direct',
      status: 'active',
      views: 42,
      sellerId: sellerId,
      sellerName: 'Grace Akinyi',
      sellerCompletedDeals: 14,
    );
