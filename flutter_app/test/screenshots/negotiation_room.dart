// Renders Zeno's negotiation room to PNG files, for design review: a buyer's
// room with a conversation in it, as the APK built with PAYMENTS_SHOWN draws
// it, on a 360dp phone and a 320dp one at a large text size. Not part of the
// test suite: it is not a *_test.dart file, so `flutter test` alone never
// runs it.
//
//   flutter test test/screenshots/negotiation_room.dart \
//     --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
//     --dart-define=SERIF_DIR=<a folder with NotoSerif-{Regular,Bold}.ttf> \
//     --dart-define=SHOTS_DIR=/tmp/negotiation-shots
//
// On the shared fake backend (test/support/fake_api.dart). As in
// zeno_modes.dart, Georgia is Noto Serif, which is what an Android phone
// draws it with.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/models/listing.dart';
import 'package:broka/screens/negotiate_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/broka_tts.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_api.dart';

const _fontDir = String.fromEnvironment('FONT_DIR');
const _serifDir = String.fromEnvironment('SERIF_DIR');
const _shotsDir = String.fromEnvironment('SHOTS_DIR', defaultValue: 'build/screenshots');

const _devices = [
  (name: '360x800', size: Size(360, 800), top: 24.0, bottom: 16.0, text: 1.0),
  (name: '320x640-large-text', size: Size(320, 640), top: 24.0, bottom: 16.0, text: 1.3),
];

Future<void> _loadFonts() async {
  if (_fontDir.isEmpty) throw StateError('Pass --dart-define=FONT_DIR=<material_fonts dir>');
  Future<ByteData> font(String dir, String name) async =>
      ByteData.view((await File('$dir/$name').readAsBytes()).buffer);
  for (final family in const ['Roboto', 'FlutterTest']) {
    final loader = FontLoader(family);
    for (final f in const ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf', 'Roboto-Black.ttf']) {
      loader.addFont(font(_fontDir, f));
    }
    await loader.load();
  }
  final icons = FontLoader('MaterialIcons')..addFont(font(_fontDir, 'MaterialIcons-Regular.otf'));
  await icons.load();
  if (_serifDir.isNotEmpty) {
    final georgia = FontLoader('Georgia');
    for (final f in const ['NotoSerif-Regular.ttf', 'NotoSerif-Bold.ttf']) {
      georgia.addFont(font(_serifDir, f));
    }
    await georgia.load();
  }
}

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
      dividerColor: const Color(0xFF1E2D47),
      cardColor: const Color(0xFF111D35),
    );

/// The second picture: Zeno walking the buyer through escrow in the room,
/// on the step that opens the service, and the seller reviewable.
var _guiding = false;

Object? _route(Uri uri) {
  final p = uri.path;
  if (p == '/negotiate/listing-1/history' && _guiding) {
    return [
      ...(_route(Uri.parse('/plain/history')) as List),
      {'role': 'buyer', 'content': 'Help me pay with escrow', 'via_ai': true, 'id': 'u2',
       'created_at': '2026-12-11T15:30:00Z'},
      {
        'role': 'broker', 'id': 'g2', 'created_at': '2026-12-11T15:31:00Z',
        'content': 'Step 2 of 7 · Buying with Escrow Kenya\n\nOpen Escrow Kenya yourself: Go to '
            'escrow.co.ke yourself - tap Open Escrow Kenya below, or type it in your browser. Never use '
            'an escrow link, paybill or phone number the seller sends you.\n\nTell me when that\'s done, '
            'or ask me anything about it.',
        'suggestions': ["Done - what's next?", 'Repeat this step', 'Back'],
        'link': {'label': 'Open Escrow Kenya', 'url': 'https://escrow.co.ke', 'provider_id': 'escrow_kenya',
                 'role': 'buying', 'canonical_domain': 'escrow.co.ke'},
      },
    ];
  }
  if (p == '/reviews/my-deals' && _guiding) {
    return {'deals': [{
      'deal_id': 'chat:seller-1', 'seller_id': 'seller-1', 'seller_name': 'Xavier Bravin',
      'listing_name': 'iPhone 13 128GB', 'status': 'conversation', 'agreed_price': null,
      'created_at': '2026-12-11T15:28:00Z', 'already_reviewed': false,
    }]};
  }
  if (p == '/negotiate/listing-1/history' || p == '/plain/history') {
    return [
      {
        'role': 'broker', 'id': 'm1', 'created_at': '2026-12-11T15:27:00Z',
        'content': "Hi Clinton! I'm Zeno - I'll keep this deal with Xavier simple and safe. "
            'Want me to ask whether the iPhone is still available?',
      },
      {'role': 'buyer', 'content': 'Yes', 'via_ai': true, 'id': 'm2', 'client_msg_id': 'z1',
       'created_at': '2026-12-11T15:28:00Z'},
      {
        'role': 'broker', 'id': 'm3', 'created_at': '2026-12-11T15:28:00Z',
        'content': "On it - I've asked Xavier if it's still available and whether the battery has been "
            "replaced. I'll tell you as soon as he answers.",
      },
    ];
  }
  if (p.startsWith('/negotiate/deal-status')) return {'has_deal': false};
  if (p == '/negotiate/listing-1/read-status') return {'unread': 0, 'zeno_unread': 0};
  if (p == '/auth/user/seller-1') {
    return {
      'id': 'seller-1', 'name': 'Xavier Bravin', 'is_online': true, 'is_verified': true,
      'last_seen_label': 'Active now', 'rating': 4.8, 'review_count': 8, 'completed_deals': 3,
    };
  }
  return null;
}

final _boundary = GlobalKey();

Future<void> _shot(WidgetTester tester, String device, String name) async {
  await tester.pump(const Duration(milliseconds: 16));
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

void main() {
  setUpAll(() async {
    await _loadFonts();
    installFakeApi(route: _route);
    paymentsShown = true;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global', 'com.llfbandit.record/messages']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    // Zeno's voice's player, made here rather than inside the first shot:
    // its event channels have no plugin in a test.
    messenger.setMockMethodCallHandler(const MethodChannel('xyz.luan/audioplayers.global/events'), (_) async => null);
    BrokaTts.instance;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'buyer-1';
    ApiService.currentUserName = 'Clinton Otieno';
  });

  for (final device in _devices) {
    testWidgets('the negotiation room at ${device.name}', (tester) async {
      debugDisableShadows = false;
      const dpr = 2.0;
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = device.size * dpr;
      tester.view.padding = FakeViewPadding(top: device.top * dpr, bottom: device.bottom * dpr);
      tester.platformDispatcher.textScaleFactorTestValue = device.text;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

      final listing = Listing.fromJson({
        ...fakeListingJson(1, price: 45000),
        'name': 'iPhone 13 128GB',
        'listing_type': 'fixed',
        'status': 'active',
      });
      await tester.pumpWidget(RepaintBoundary(
        key: _boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _appTheme(),
          onGenerateRoute: (s) => MaterialPageRoute(
            settings: RouteSettings(name: '/negotiate', arguments: {'listing': listing, 'role': 'buyer'}),
            builder: (_) => const NegotiateScreen(animateBackground: false),
          ),
        ),
      ));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await _shot(tester, device.name, 'room');

      _guiding = true;
      await tester.pumpWidget(const SizedBox());
      await tester.pumpWidget(RepaintBoundary(
        key: _boundary,
        child: MaterialApp(
          debugShowCheckedModeBanner: false,
          theme: _appTheme(),
          onGenerateRoute: (s) => MaterialPageRoute(
            settings: RouteSettings(name: '/negotiate', arguments: {'listing': listing, 'role': 'buyer'}),
            builder: (_) => const NegotiateScreen(animateBackground: false),
          ),
        ),
      ));
      for (var i = 0; i < 30; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      await _shot(tester, device.name, 'room-escrow-guide');
      _guiding = false;
      debugDisableShadows = true;
    });
  }
}
