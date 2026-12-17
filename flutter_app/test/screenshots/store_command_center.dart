// Renders every My Store destination at real phone sizes, to PNG files, for
// design review. Not part of the test suite: it is not a *_test.dart file,
// so `flutter test` alone never runs it.
//
//   flutter test test/screenshots/store_command_center.dart \
//     --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
//     --dart-define=SERIF_DIR=<a folder with NotoSerif-{Regular,Bold,Italic,BoldItalic}.ttf> \
//     --dart-define=SHOTS_DIR=/tmp/store-shots
//
// The store, its numbers and its orders are a stand-in backend
// (test/support/store_fixture.dart); the product photos are the app's own
// category artwork. The app's theme asks for Georgia, which an Android phone
// does not have: its fonts.xml aliases "georgia" to its serif face, Noto
// Serif, and that is what every BROKA screen is drawn in on a phone. Noto
// Serif is loaded here under that name for the same reason (without
// SERIF_DIR the shots fall back to Roboto, which no phone shows). Material
// Icons and Roboto come from the Flutter SDK; without fonts a widget test
// paints every letter as a box.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/listings/data/repositories/listings_repository.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/presentation/my_store_screen.dart';
import 'package:broka/features/stores/presentation/store_order_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/widgets/broka_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/store_fixture.dart';

const _fontDir = String.fromEnvironment('FONT_DIR');
const _serifDir = String.fromEnvironment('SERIF_DIR');
const _shotsDir = String.fromEnvironment('SHOTS_DIR', defaultValue: 'build/screenshots');

/// Phones people in Kenya carry: a 360dp Android (Galaxy A, Tecno, Infinix)
/// and a large 412dp one (Pixel 7, Galaxy S Plus). Status bar on top, a
/// gesture bar below.
const _devices = [
  (name: '360x780', size: Size(360, 780), top: 24.0, bottom: 12.0),
  (name: '412x915', size: Size(412, 915), top: 28.0, bottom: 14.0),
];

const _art = 'https://img.test/';

// ── Rendering ───────────────────────────────────────────────────────────────

Future<void> _loadFonts() async {
  if (_fontDir.isEmpty) throw StateError('Pass --dart-define=FONT_DIR=<material_fonts dir>');
  Future<ByteData> font(String name) async =>
      ByteData.view((await File('$_fontDir/$name').readAsBytes()).buffer);
  final roboto = FontLoader('Roboto');
  for (final f in const [
    'Roboto-Light.ttf', 'Roboto-Regular.ttf', 'Roboto-Italic.ttf', 'Roboto-Medium.ttf',
    'Roboto-Bold.ttf', 'Roboto-Black.ttf',
  ]) {
    roboto.addFont(font(f));
  }
  await roboto.load();
  final icons = FontLoader('MaterialIcons')..addFont(font('MaterialIcons-Regular.otf'));
  await icons.load();
  // Text with no family (a CustomPainter's labels) falls back to the test
  // font, a box per letter. Roboto under that name draws it as a phone
  // would.
  final fallback = FontLoader('FlutterTest');
  for (final f in const ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
    fallback.addFont(font(f));
  }
  await fallback.load();
  if (_serifDir.isNotEmpty) {
    Future<ByteData> serif(String name) async =>
        ByteData.view((await File('$_serifDir/$name').readAsBytes()).buffer);
    final georgia = FontLoader('Georgia');
    for (final f in const [
      'NotoSerif-Regular.ttf', 'NotoSerif-Bold.ttf', 'NotoSerif-Italic.ttf', 'NotoSerif-BoldItalic.ttf',
    ]) {
      georgia.addFont(serif(f));
    }
    await georgia.load();
  }
}

/// The parts of the app's theme (main.dart, _buildTheme) these screens
/// inherit: the Georgia face, the dark scheme, centred app bar titles and
/// the input style.
ThemeData _appTheme() => ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: const Color(0xFF03040A),
      fontFamily: _serifDir.isEmpty ? null : 'Georgia',
      colorScheme: const ColorScheme.dark(
        primary: Color(0xFF8B5CF6),
        secondary: Color(0xFF22D3EE),
        surface: Color(0xFF111D35),
        error: Color(0xFFEF4444),
      ),
      appBarTheme: const AppBarTheme(
        backgroundColor: Color(0xFF03040A),
        foregroundColor: Color(0xFFE3D9F7),
        elevation: 0,
        centerTitle: true,
      ),
      dividerColor: const Color(0xFF1E2D47),
      cardColor: const Color(0xFF111D35),
    );

/// Category artwork stands in for product photos: "https://img.test/x/y"
/// draws assets/category_art/x/y.webp.
Widget _artImage({
  required String url,
  required BoxFit fit,
  double? width,
  double? height,
  required Widget Function(BuildContext, String) placeholder,
  required Widget Function(BuildContext, String, Object) errorWidget,
}) =>
    Image.asset('assets/category_art/${url.substring(_art.length)}.webp',
        fit: fit, width: width, height: height, gaplessPlayback: true);

const _allArt = [
  'electronics/phones', 'electronics/power-charging', 'electronics/tablets',
  'electronics/laptops-tablets', 'electronics/audio', 'gaming/consoles', 'electronics/tvs',
  'electronics/wearables',
];

final _boundary = GlobalKey();

Future<void> _shot(WidgetTester tester, String device, String name) async {
  await tester.pumpAndSettle();
  final render = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: tester.view.devicePixelRatio);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('$_shotsDir/$device/$name.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
  });
  // ignore: avoid_print
  print('wrote $device/$name.png');
}

Future<void> _scrollTo(WidgetTester tester, Finder list, Finder target, {double alignment = 0}) async {
  await tester.dragUntilVisible(target, list, const Offset(0, -260));
  await tester.pumpAndSettle();
  await Scrollable.ensureVisible(tester.element(target), alignment: alignment);
  await tester.pumpAndSettle();
}

void main() {
  setUpAll(() async {
    await _loadFonts();
    BrokaImage.networkImageBuilder = _artImage;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'u1';
  });

  for (final device in _devices) {
    testWidgets('My Store at ${device.name}', (tester) async {
      // flutter_test paints every BoxShadow without its blur, so a glow
      // came out as a hard slab under its widget; a phone blurs it. Put
      // back before the test ends: the binding checks it was.
      debugDisableShadows = false;
      const dpr = 2.0;
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = device.size * dpr;
      tester.view.padding = FakeViewPadding(top: device.top * dpr, bottom: device.bottom * dpr);
      addTearDown(tester.view.reset);

      final client = ApiClient(client: MockClient((r) async => StoreFixture(artBase: _art).handle(r)));
      final repo = StoresRepository(client: client);
      final app = MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _appTheme(),
        home: MyStoreScreen(repository: repo, listings: ListingsRepository(client: client),
            animateBackground: false),
        routes: {'/zeno': (_) => const Scaffold()},
      );
      await tester.pumpWidget(RepaintBoundary(key: _boundary, child: app));
      // The artwork decodes off the test clock.
      await tester.runAsync(() async {
        final context = tester.element(find.byType(MyStoreScreen));
        for (final a in _allArt) {
          await precacheImage(AssetImage('assets/category_art/$a.webp'), context);
        }
        for (final a in const ['zeno_icon.png', 'broka_icon.png', 'broka_logo_transparent.png']) {
          await precacheImage(AssetImage('assets/images/$a'), context);
        }
      });
      await tester.pumpAndSettle();
      final d = device.name;

      // Overview, top to bottom.
      final overview = find.byKey(const Key('overview-list'));
      await _shot(tester, d, '01-overview-top');
      await _scrollTo(tester, overview, find.byKey(const Key('store-trend-card')));
      await _shot(tester, d, '02-overview-performance');
      await _scrollTo(tester, overview, find.byKey(const Key('store-orders-card')));
      await _shot(tester, d, '03-overview-funnel-activity');
      await _scrollTo(tester, overview, find.byKey(const Key('store-rating-card')));
      await _shot(tester, d, '04-overview-reputation-trends');
      await _scrollTo(tester, overview, find.byKey(const Key('store-top-products')));
      await _shot(tester, d, '05-overview-top-products-sources');
      await _scrollTo(tester, overview, find.byKey(const Key('marketing-prompt')), alignment: 0.6);
      await _shot(tester, d, '06-overview-growth');

      // A day read off the chart.
      await tester.drag(overview, const Offset(0, 6000));
      await tester.pumpAndSettle();
      await _scrollTo(tester, overview, find.byKey(const Key('store-trend-card')));
      final chart = find.byKey(const Key('store-chart-visits'));
      await tester.tapAt(tester.getCenter(chart) + Offset(tester.getSize(chart).width * 0.2, 0));
      await _shot(tester, d, '07-overview-chart-scrub');

      // Zeno on the Overview.
      await tester.tap(find.byKey(const Key('store-zeno-button')));
      await _shot(tester, d, '08-zeno-panel-overview');
      Navigator.of(tester.element(find.byKey(const Key('store-zeno-panel')))).pop();
      await tester.pumpAndSettle();

      // Products.
      await tester.tap(find.text('Products'));
      await _shot(tester, d, '09-products');
      await _scrollTo(tester, find.byKey(const Key('products-list')),
          find.byKey(const Key('store-product-l6')), alignment: 0.3);
      await _shot(tester, d, '10-products-more');
      await tester.drag(find.byKey(const Key('products-list')), const Offset(0, 3000));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('store-product-l1')));
      await _shot(tester, d, '11-product-actions');
      Navigator.of(tester.element(find.byKey(const Key('product-action-price')))).pop();
      await tester.pumpAndSettle();
      await tester.drag(find.byKey(const Key('products-list')), const Offset(0, 3000));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-select')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('products-select-all')));
      await _shot(tester, d, '12-products-bulk-select');
      await tester.tap(find.byKey(const Key('products-select')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('zeno-chip-products')));
      await _shot(tester, d, '13-zeno-panel-products');
      Navigator.of(tester.element(find.byKey(const Key('store-zeno-panel')))).pop();
      await tester.pumpAndSettle();

      // Marketing.
      await tester.tap(find.text('Marketing'));
      await _shot(tester, d, '14-marketing');

      // A new campaign, top to bottom (2026-12-14).
      final convo = find.byKey(const Key('zeno-conversation'));
      await _scrollTo(tester, convo, find.byKey(const Key('marketing-plan-start')), alignment: 0.5);
      await tester.tap(find.byKey(const Key('marketing-plan-start')));
      await tester.pumpAndSettle();
      final builder = find.byKey(const Key('campaign-builder-list'));
      await _shot(tester, d, '14a-campaign-top');
      await _scrollTo(tester, builder, find.byKey(const Key('platform-whatsapp')), alignment: 0.2);
      await _shot(tester, d, '14b-campaign-middle');
      await _scrollTo(tester, builder, find.byKey(const Key('campaign-brief')), alignment: 0.5);
      await _shot(tester, d, '14c-campaign-brief');
      Navigator.of(tester.element(builder)).pop();
      await tester.pumpAndSettle();

      // Orders, and one order.
      await tester.tap(find.text('Orders'));
      await _shot(tester, d, '15-orders');
      await tester.tap(find.byKey(const Key('store-order-o1')));
      await _shot(tester, d, '16-order-detail');
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Settings.
      await tester.tap(find.text('Settings'));
      await _shot(tester, d, '17-settings');
      await tester.drag(find.byKey(const Key('settings-list')), const Offset(0, -700));
      await _shot(tester, d, '18-settings-more');
      debugDisableShadows = true;
    });
  }

  testWidgets('one order, on its own', (tester) async {
    debugDisableShadows = false;
    tester.view.devicePixelRatio = 2;
    tester.view.physicalSize = const Size(412, 915) * 2;
    addTearDown(tester.view.reset);
    final client = ApiClient(client: MockClient((r) async => StoreFixture(artBase: _art).handle(r)));
    await tester.pumpWidget(RepaintBoundary(
      key: _boundary,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: _appTheme(),
        home: StoreOrderScreen(orderId: 'o1', repo: StoresRepository(client: client), animateBackground: false),
      ),
    ));
    await tester.pumpAndSettle();
    await _shot(tester, '412x915', '19-order-screen');
    debugDisableShadows = true;
  });
}
