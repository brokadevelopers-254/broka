// Renders Zeno's mode selector, voice mode in each of its states and Text
// Mode, at real phone and tablet sizes, to PNG files, for design review. Not
// part of the test suite: it is not a *_test.dart file, so `flutter test`
// alone never runs it.
//
//   flutter test test/screenshots/zeno_modes.dart \
//     --dart-define=FONT_DIR=$FLUTTER_ROOT/bin/cache/artifacts/material_fonts \
//     --dart-define=SERIF_DIR=<a folder with NotoSerif-{Regular,Bold}.ttf> \
//     --dart-define=SHOTS_DIR=/tmp/zeno-shots
//
// The app is built as main.dart builds it - Zeno's session host above the
// Navigator - over the real HomeScreen and SettingsScreen, on the shared fake
// backend (test/support/fake_api.dart), with the category artwork standing in
// for listing photos. The microphone and the speech provider are the tests'
// fakes (test/support/fake_voice.dart): what is "heard" is sent as Deepgram
// frames, so the states shown are the controller's own. Zeno's voice is not
// played; "speaking" is the state the session sets around it. As in
// store_command_center.dart, Georgia is Noto Serif, which is what an Android
// phone draws it with.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/zeno_assistant/presentation/zeno_session_host.dart';
import 'package:broka/features/zeno_assistant/zeno_session.dart';
import 'package:broka/screens/home_screen.dart';
import 'package:broka/screens/settings_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/broka_tts.dart';
import 'package:broka/services/deepgram_stt_service.dart';
import 'package:broka/services/realtime_stt.dart';
import 'package:broka/services/zeno_chat_store.dart';
import 'package:broka/widgets/broka_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../support/fake_api.dart';
import '../support/fake_voice.dart';

const _fontDir = String.fromEnvironment('FONT_DIR');
const _serifDir = String.fromEnvironment('SERIF_DIR');
const _shotsDir = String.fromEnvironment('SHOTS_DIR', defaultValue: 'build/screenshots');

/// The sizes asked for: three phones (a 360dp Android, a 393dp one like a
/// Pixel 8, a large 432dp one) and a tablet, each with a status bar on top
/// and a gesture bar below.
const _devices = [
  (name: '360x800', size: Size(360, 800), top: 24.0, bottom: 16.0),
  (name: '393x873', size: Size(393, 873), top: 28.0, bottom: 16.0),
  (name: '432x960', size: Size(432, 960), top: 28.0, bottom: 18.0),
  (name: 'tablet-800x1280', size: Size(800, 1280), top: 24.0, bottom: 16.0),
];

const _art = 'https://img.test/';
const _photos = [
  'electronics/phones', 'electronics/laptops-tablets', 'gaming/consoles', 'electronics/tvs',
  'electronics/audio', 'electronics/wearables', 'electronics/tablets', 'electronics/power-charging',
];

Future<void> _loadFonts() async {
  if (_fontDir.isEmpty) throw StateError('Pass --dart-define=FONT_DIR=<material_fonts dir>');
  Future<ByteData> font(String dir, String name) async =>
      ByteData.view((await File('$dir/$name').readAsBytes()).buffer);
  final roboto = FontLoader('Roboto');
  for (final f in const ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf', 'Roboto-Black.ttf']) {
    roboto.addFont(font(_fontDir, f));
  }
  await roboto.load();
  final icons = FontLoader('MaterialIcons')..addFont(font(_fontDir, 'MaterialIcons-Regular.otf'));
  await icons.load();
  // Voice mode's face (ZenoLiveOverlay.fontFamily): Roboto, as Android
  // draws "sans-serif".
  final sans = FontLoader('sans-serif');
  for (final f in const ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
    sans.addFont(font(_fontDir, f));
  }
  await sans.load();
  final fallback = FontLoader('FlutterTest');
  for (final f in const ['Roboto-Regular.ttf', 'Roboto-Medium.ttf', 'Roboto-Bold.ttf']) {
    fallback.addFont(font(_fontDir, f));
  }
  await fallback.load();
  if (_serifDir.isNotEmpty) {
    final georgia = FontLoader('Georgia');
    // Upright only: the test engine does not tell a family's italic files
    // from its upright ones, and drew whole screens in italic with them.
    for (final f in const ['NotoSerif-Regular.ttf', 'NotoSerif-Bold.ttf']) {
      georgia.addFont(font(_serifDir, f));
    }
    await georgia.load();
  }
}

/// The parts of the app's theme (main.dart, _buildTheme) these screens
/// inherit.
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

Widget _artImage({
  required String url,
  required BoxFit fit,
  double? width,
  double? height,
  required Widget Function(BuildContext, String) placeholder,
  required Widget Function(BuildContext, String, Object) errorWidget,
}) =>
    url.startsWith(_art)
        ? Image.asset('assets/category_art/${url.substring(_art.length)}.webp',
            fit: fit, width: width, height: height, gaplessPlayback: true)
        : SizedBox(width: width, height: height);

/// The shared fake backend, with listing photos, and Zeno's side of the
/// conversation.
Object? _route(Uri uri) {
  if (uri.path == '/zeno/assistant/turn') {
    return const FakeResponse({
      'reply': 'A 2014 Axio in good condition goes for about KES 850K to 950K in Nairobi right now. '
          'Want me to find you one?',
      'action': null,
      'suggestions': ['Find me one', 'What should I check?', 'Is 800K fair?'],
    }, delay: Duration(seconds: 3));
  }
  if (uri.path == '/premium/me') {
    return {
      'enabled': true,
      'plan': null,
      'usage': {
        'voice_requests': {
          'allowance': 10, 'used': 10 - _voiceLeft, 'left': _voiceLeft, 'per': 'day',
          'renews_at': DateTime.now().toUtc().add(const Duration(hours: 6)).toIso8601String().replaceAll('Z', ''),
        },
      },
      'trial': {'voice_requests': _voiceLeft},
    };
  }
  final base = defaultRoute(uri);
  if (base is List) {
    return [
      for (final (i, item) in base.indexed)
        if (item is Map && item.containsKey('price'))
          {...item, 'showcase_image_url': '$_art${_photos[i % _photos.length]}'}
        else
          item,
    ];
  }
  return base;
}

/// Today's voice requests left, as GET /premium/me reports them.
var _voiceLeft = 8;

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

/// Called every frame while set: the microphone's audio while voice mode is
/// open. A real microphone sends frames all the time, silence included; one
/// that stops is a stalled microphone, which the controller restarts
/// ("Reconnecting…") - not the state these pictures are of.
void Function()? _everyFrame;

Future<void> _run(WidgetTester tester, Duration total, {Duration step = const Duration(milliseconds: 50)}) async {
  final end = tester.binding.clock.now().add(total);
  while (tester.binding.clock.now().isBefore(end)) {
    _everyFrame?.call();
    await tester.pump(step);
  }
}

void main() {
  late FakeSocket socket;
  late FakeRecorder mic;

  RealtimeSttProvider voice() {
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

  setUpAll(() async {
    await _loadFonts();
    BrokaImage.networkImageBuilder = _artImage;
    HomeScreen.railHintEnabled = false;
    installFakeApi(route: _route);
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in ['xyz.luan/audioplayers', 'xyz.luan/audioplayers.global']) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    messenger.setMockMethodCallHandler(const MethodChannel('xyz.luan/audioplayers.global/events'), (_) async => null);
    BrokaTts.instance;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'u1';
    ApiService.currentUserName = 'Xavier Otieno';
  });

  for (final device in _devices) {
    testWidgets('Zeno at ${device.name}', (tester) async {
      // flutter_test paints every BoxShadow without its blur; a phone blurs
      // it. Put back before the test ends: the binding checks it was.
      debugDisableShadows = false;
      const dpr = 2.0;
      tester.view.devicePixelRatio = dpr;
      tester.view.physicalSize = device.size * dpr;
      tester.view.padding = FakeViewPadding(top: device.top * dpr, bottom: device.bottom * dpr);
      addTearDown(tester.view.reset);

      final session = ZenoSession(voiceService: voice);
      final nav = GlobalKey<NavigatorState>();
      await tester.pumpWidget(RepaintBoundary(
        key: _boundary,
        child: MaterialApp(
          navigatorKey: nav,
          debugShowCheckedModeBanner: false,
          theme: _appTheme(),
          // By name, as the app reaches it: Zeno knows Home by its route.
          initialRoute: '/home',
          navigatorObservers: [session.routes],
          builder: (context, child) => ZenoSessionHost(session: session, child: child!),
          routes: {
            '/home': (_) => const HomeScreen(),
            '/settings': (_) => const SettingsScreen(animateBackground: false),
            '/escrow-services': (_) => const EscrowServicesScreen(),
          },
        ),
      ));
      await tester.runAsync(() async {
        final context = tester.element(find.byType(HomeScreen));
        for (final a in _photos) {
          await precacheImage(AssetImage('assets/category_art/$a.webp'), context);
        }
        for (final a in const ['zeno_icon.png', 'zeno_full.png', 'broka_icon.png', 'broka_logo_transparent.png']) {
          await precacheImage(AssetImage('assets/images/$a'), context);
        }
      });
      await _run(tester, const Duration(seconds: 2));
      final d = device.name;

      // 1. The orb's question, over Home.
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await _run(tester, const Duration(milliseconds: 800));
      await _shot(tester, d, '01-mode-selector');

      // 2. Voice Mode: listening, nothing said yet - a quiet room.
      await tester.tap(find.byKey(const Key('zeno-mode-voice')));
      var loudness = 600;
      _everyFrame = () => mic.emit(pcmOfMs(40, amplitude: loudness));
      await _run(tester, const Duration(milliseconds: 1500));
      await _shot(tester, d, '02-voice-listening');

      // 2b. ...and hearing the user, as they speak.
      loudness = 12000;
      socket.emit(deepgramResults('What is a fair price for a 2014 Toyota', isFinal: true));
      socket.emit(deepgramResults('Axio in Nairobi', isFinal: false));
      await _run(tester, const Duration(milliseconds: 500));
      await _shot(tester, d, '02b-voice-hearing');

      // 3. Thinking.
      loudness = 600;
      socket.emit(deepgramResults('Axio in Nairobi', isFinal: true, speechFinal: true));
      await _run(tester, const Duration(milliseconds: 1600));
      await _shot(tester, d, '03-voice-thinking');

      // 4. Speaking: the state the session puts the voice in around Zeno's
      // reply (its audio is not played here).
      // Zeno's voice is on: its words wait for the audio, which is not
      // played here, until the session stops waiting (3.5s).
      await _run(tester, const Duration(seconds: 8));
      session.voice!.setZenoSpeaking(true);
      await _run(tester, const Duration(milliseconds: 1200));
      await _shot(tester, d, '04-voice-speaking');
      session.voice!.setZenoSpeaking(false);

      // 5. Paused.
      await tester.tap(find.byTooltip('Pause voice'));
      _everyFrame = null;
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _run(tester, const Duration(milliseconds: 1200));
      await _shot(tester, d, '05-voice-paused');

      // 5b. Voice settings: captions and Zeno's voice.
      await tester.tap(find.byTooltip('Voice settings'));
      await _run(tester, const Duration(milliseconds: 500));
      await _shot(tester, d, '05b-voice-settings');
      await tester.tap(find.byTooltip('Voice settings'));
      await _run(tester, const Duration(milliseconds: 300));

      // 6. Text Mode over Home: "Tap to show keyboard" carries the same
      // conversation on, typed.
      await tester.tap(find.text('Tap to show keyboard'));
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _run(tester, const Duration(milliseconds: 1500));
      FocusManager.instance.primaryFocus?.unfocus();
      await _run(tester, const Duration(milliseconds: 300));
      await _shot(tester, d, '06-text-mode-over-home');

      // 7. Text Mode over another screen: Settings, opened under it - as
      // Zeno opening a screen does (the keyboard goes, the bar stays).
      session.dock();
      await _run(tester, const Duration(milliseconds: 600));
      nav.currentState!.pushNamed('/settings');
      await _run(tester, const Duration(seconds: 1));
      await _shot(tester, d, '07-text-mode-over-settings');

      session.end();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _run(tester, const Duration(milliseconds: 600));

      // 8. A new Text Mode conversation from the orb, over Settings: Zeno's
      // hello, keyboard down.
      await ZenoChatStore.clear('assistant');
      session.startText();
      await _run(tester, const Duration(seconds: 5));
      FocusManager.instance.primaryFocus?.unfocus();
      await _run(tester, const Duration(milliseconds: 300));
      await _shot(tester, d, '08-text-mode-new-conversation');

      // 8b. The whole conversation, expanded.
      await tester.enterText(find.byKey(const Key('zeno-text-field')), 'A used Toyota Axio');
      await tester.pump();
      await tester.tap(find.byKey(const Key('zeno-text-send')));
      await _run(tester, const Duration(seconds: 6));
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.tap(find.byKey(const Key('zeno-text-expand')));
      await _run(tester, const Duration(milliseconds: 800));
      await _shot(tester, d, '08b-text-mode-expanded');
      await tester.tap(find.byKey(const Key('zeno-text-collapse')));
      await _run(tester, const Duration(milliseconds: 500));

      // 9. ...and with the keyboard up: the bar rides on it.
      final keyboard = device.size.height * 0.36;
      tester.view.viewInsets = FakeViewPadding(bottom: keyboard * dpr);
      await _run(tester, const Duration(milliseconds: 500));
      await _shot(tester, d, '09-text-mode-keyboard');
      tester.view.resetViewInsets();
      session.end();
      await _run(tester, const Duration(milliseconds: 600));

      // 10. The orb's question once today's voice is used.
      _voiceLeft = 0;
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await _run(tester, const Duration(milliseconds: 800));
      await tester.tap(find.byKey(const Key('zeno-mode-voice')));
      await _run(tester, const Duration(milliseconds: 500));
      await _shot(tester, d, '10-mode-selector-voice-used');
      await tester.tap(find.byKey(const Key('zeno-mode-cancel')));
      await _run(tester, const Duration(milliseconds: 600));
      _voiceLeft = 8;

      // 11-14. Zeno on Home and on Escrow Services, opened from the orb:
      // what it offers first there.
      nav.currentState!.popUntil((r) => r.isFirst);
      await _run(tester, const Duration(milliseconds: 800));
      await ZenoChatStore.clear('assistant');
      session.startText();
      await _run(tester, const Duration(seconds: 5));
      FocusManager.instance.primaryFocus?.unfocus();
      await _run(tester, const Duration(milliseconds: 300));
      await _shot(tester, d, '11-text-mode-home-intro');
      session.end();
      await _run(tester, const Duration(milliseconds: 600));

      nav.currentState!.pushNamed('/escrow-services');
      await _run(tester, const Duration(seconds: 1));
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await _run(tester, const Duration(milliseconds: 800));
      await _shot(tester, d, '12-mode-selector-escrow');
      await tester.tap(find.byKey(const Key('zeno-mode-cancel')));
      await _run(tester, const Duration(milliseconds: 500));
      await _shot(tester, d, '12a-escrow-orb-hint');
      await tester.tap(find.byKey(const Key('zeno-launcher')));
      await _run(tester, const Duration(milliseconds: 800));
      await tester.tap(find.byKey(const Key('zeno-mode-text')));
      await _run(tester, const Duration(seconds: 5));
      FocusManager.instance.primaryFocus?.unfocus();
      await _run(tester, const Duration(milliseconds: 300));
      await _shot(tester, d, '13-text-mode-escrow-intro');
      session.end();
      await _run(tester, const Duration(milliseconds: 600));

      await session.start(service: voice());
      _everyFrame = () => mic.emit(pcmOfMs(40, amplitude: 600));
      await _run(tester, const Duration(milliseconds: 1500));
      await _shot(tester, d, '14-voice-escrow-intro');
      _everyFrame = null;
      session.end();
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
      await _run(tester, const Duration(milliseconds: 600));
      debugDisableShadows = true;
    });
  }
}
