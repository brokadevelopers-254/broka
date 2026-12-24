// Renders Store details at a real phone size, to PNG files, for design
// review. Not part of the test suite: it is not a *_test.dart file, so
// `flutter test` alone never runs it.
//
//   flutter test test/screenshots/store_details.dart \
//     --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
//     --dart-define=SERIF=/tmp/Gelasio.ttf \
//     --dart-define=SHOTS_DIR=../screenshots
import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/domain/models/store.dart';
import 'package:broka/features/stores/presentation/widgets/store_details_view.dart';
import 'package:broka/widgets/broka_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _fontDir = String.fromEnvironment('FONT_DIR',
    defaultValue: '/tmp/flutter-sdk/flutter/bin/cache/artifacts/material_fonts');
const _serif = String.fromEnvironment('SERIF', defaultValue: '/tmp/Gelasio.ttf');
const _shotsDir = String.fromEnvironment('SHOTS_DIR', defaultValue: '../screenshots');

Future<void> _loadFonts() async {
  Future<ByteData> font(String path) async =>
      ByteData.view((await File(path).readAsBytes()).buffer);
  final roboto = FontLoader('Roboto');
  for (final f in const ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
    if (File('$_fontDir/$f').existsSync()) roboto.addFont(font('$_fontDir/$f'));
  }
  await roboto.load();
  final icons = FontLoader('MaterialIcons')
    ..addFont(font('$_fontDir/MaterialIcons-Regular.otf'));
  await icons.load();
  if (File(_serif).existsSync()) {
    final georgia = FontLoader('Georgia')..addFont(font(_serif));
    await georgia.load();
  }
  const mono = '/tmp/flutter-sdk/flutter/bin/cache/dart-sdk/bin/resources/devtools/'
      'assets/packages/devtools_app_shared/fonts/Roboto_Mono/RobotoMono-Regular.ttf';
  if (File(mono).existsSync()) {
    final m = FontLoader('monospace')..addFont(font(mono));
    await m.load();
  }
}

ThemeData _appTheme() => ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: const Color(0xFF03040A),
      fontFamily: 'Georgia',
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
    );

const _img = 'https://img.test/';

Widget _artImage({
  required String url,
  required BoxFit fit,
  double? width,
  double? height,
  required Widget Function(BuildContext, String) placeholder,
  required Widget Function(BuildContext, String, Object) errorWidget,
}) =>
    Image.asset('assets/category_art/${url.substring(_img.length)}.webp',
        fit: fit, width: width, height: height, gaplessPlayback: true);

Map<String, dynamic> _image(String art) =>
    {'id': art, 'thumb': '$_img$art', 'medium': '$_img$art', 'large': '$_img$art'};

Map<String, dynamic> _storeJson({bool virtual = false}) => {
      'id': 's1',
      'name': 'Clanix Electronics',
      'slug': 'clanix',
      'url': 'https://broka.co.ke/store/clanix',
      'category': 'Electronics',
      'categories': ['Electronics', 'Gaming'],
      'description': 'Genuine phones, laptops and accessories, with a one-year warranty '
          'on every device. Open Monday to Saturday in Nairobi CBD. Ask us about trade-ins.',
      'country': 'Kenya',
      'county': 'Nairobi',
      'subcounty': 'Starehe',
      'location_description': 'Moi Avenue, opposite the Hilton',
      'business_email': 'sales@clanix.co.ke',
      'business_email_verified': true,
      'phone': '+254 712 345 678',
      'logo': _image('electronics/accessories'),
      'cover': virtual ? null : _image('electronics/phones'),
      'photo_images': virtual ? [] : [_image('electronics/audio'), _image('electronics/tablets')],
      'photos': [],
      'owner': {
        'name': 'Jane Wanjiru',
        'verified': true,
        'rating': 4.8,
        'review_count': 4,
        'completed_deals': 12,
        'member_since': '2025-01-10T00:00:00',
        'online': true,
        'last_active': 'Active now',
      },
      'is_active': true,
      'store_type': virtual ? 'virtual' : 'physical',
      'listing_count': 24,
      'rating': 7.8,
      'review_count': 3,
      'response_minutes': 25,
      'distance_label': virtual ? null : '6 km from you',
      'created_at': '2026-09-02T08:00:00',
      'service_areas': virtual ? ['Nairobi', 'Kisumu', 'Nakuru', 'Eldoret'] : [],
      'delivery_note': virtual ? 'Free delivery in Nairobi on orders over KES 5,000.' : null,
      'opening_hours_available': !virtual,
      'opening_hours': virtual
          ? null
          : {
              'mon': {'open': '08:00', 'close': '18:00'},
              'tue': {'open': '08:00', 'close': '18:00'},
              'wed': {'open': '08:00', 'close': '18:00'},
              'thu': {'open': '08:00', 'close': '18:00'},
              'fri': {'open': '08:00', 'close': '18:00'},
              'sat': {'open': '09:00', 'close': '16:00'},
              'sun': null,
            },
    };

Map<String, dynamic> _reviewsJson() => {
      'summary': {
        'avg': 4.7,
        'count': 3,
        'distribution': {'5': 2, '4': 1, '3': 0, '2': 0, '1': 0},
      },
      'reviews': [
        {
          'id': 'r1',
          'rating': 5,
          'comment': 'Fast and genuine. The phone came sealed with a warranty card.',
          'created_at': '2026-10-01T09:00:00',
          'reviewer_name': 'Amina W.',
        },
        {
          'id': 'r2',
          'rating': 4,
          'comment': 'Good price and quick replies. Delivery took one extra day.',
          'created_at': '2026-09-20T09:00:00',
          'reviewer_name': 'Brian O.',
        },
      ],
      'seller_standing': {
        'overall_rating': 8.4,
        'dcr': 92.0,
        'dcr_provisional': false,
        'median_response_minutes': 25.0,
        'completed_deals': 12,
        'as_of': '2026-10-15',
      },
      'viewer': {'can_review': false, 'already_reviewed': false, 'reviewable_deals': []},
    };

final _boundary = GlobalKey();

Future<void> _shot(WidgetTester tester, String name) async {
  await tester.pumpAndSettle();
  // Let the asset images decode in real time, then paint them.
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 600)));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 400)));
  await tester.pump();
  await tester.pumpAndSettle();
  final render = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  await tester.runAsync(() async {
    final image = await render.toImage(pixelRatio: tester.view.devicePixelRatio);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    final file = File('$_shotsDir/$name.png');
    await file.parent.create(recursive: true);
    await file.writeAsBytes(bytes!.buffer.asUint8List());
  });
  // ignore: avoid_print
  print('wrote $name.png');
}

Future<void> _pump(WidgetTester tester, Store store, StoresRepository repo) async {
  debugDisableShadows = false;
  const dpr = 2.0;
  const size = Size(390, 844);
  tester.view.devicePixelRatio = dpr;
  tester.view.physicalSize = size * dpr;
  tester.view.padding = const FakeViewPadding(top: 24 * dpr, bottom: 12 * dpr);
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: _appTheme(),
    home: RepaintBoundary(
      key: _boundary,
      child: StoreDetailsScreen(store: store, repository: repo, animateBackground: false),
    ),
  ));
  await tester.pumpAndSettle();
}

http.Response _json(Object? body, [int status = 200]) => http.Response(
    jsonEncode(body), status, headers: {'content-type': 'application/json'});

StoresRepository _repo() => StoresRepository(
      client: ApiClient(client: MockClient((req) async {
        if (req.url.path == '/stores/s1/reviews') return _json(_reviewsJson());
        return _json({'detail': 'no route'}, 404);
      })),
    );

void main() {
  setUpAll(() async {
    await _loadFonts();
    BrokaImage.networkImageBuilder = _artImage;
  });

  setUp(() {
    paymentsShown = true;
    SharedPreferences.setMockInitialValues({});
  });

  tearDown(() => paymentsShown = false);

  testWidgets('Store details (physical store)', (tester) async {
    final repo = _repo();
    await _pump(tester, Store.fromJson(_storeJson()), repo);

    await _shot(tester, 'store-details-final-1-top');

    final list = find.byKey(const Key('store-details-list'));
    await tester.drag(list, const Offset(0, -700));
    await tester.pumpAndSettle();
    await _shot(tester, 'store-details-final-2-seller-reviews');

    await tester.drag(list, const Offset(0, -800));
    await tester.pumpAndSettle();
    await _shot(tester, 'store-details-final-3-reviews-about');

    await tester.drag(list, const Offset(0, -900));
    await tester.pumpAndSettle();
    await _shot(tester, 'store-details-final-4-info-safety');

    await tester.drag(list, const Offset(0, -1200));
    await tester.pumpAndSettle();
    await _shot(tester, 'store-details-final-5-bottom');

    debugDisableShadows = true;
  });

  testWidgets('Store details (online store)', (tester) async {
    final repo = _repo();
    await _pump(tester, Store.fromJson(_storeJson(virtual: true)), repo);

    await _shot(tester, 'store-details-final-virtual-1-top');

    final list = find.byKey(const Key('store-details-list'));
    await tester.drag(list, const Offset(0, -650));
    await tester.pumpAndSettle();
    await _shot(tester, 'store-details-final-virtual-2-delivery');

    debugDisableShadows = true;
  });
}
