// The escrow explainer's player (escrow_explainer_player.dart): what a tap on
// the card opens. The platform's own player is a fake that records what the app
// asks of it (support/fake_video_player.dart), so these say whether the app
// opens the right video, controls it, keeps the screen on, copes when it cannot
// play - and, above all, lets go of everything when the screen is closed.
//
// What they cannot say is whether ExoPlayer plays the file on a phone.
import 'dart:ui' show SemanticsAction, SemanticsFlag;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsData;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'package:broka/features/safe_payment/escrow_explainer_card.dart';
import 'package:broka/features/safe_payment/escrow_explainer_player.dart';
import 'package:broka/widgets/broka_image.dart';

import 'support/fake_network_image.dart';
import 'support/fake_video_player.dart';

const _video = 'https://videos.broka.co.ke/education/escrow-explainer.mp4';
const _thumbnail = 'https://videos.broka.co.ke/education/escrow-explainer-thumbnail.webp';

const _close = Key('escrow-explainer-close');
const _playPause = Key('escrow-explainer-play-pause');
const _rotate = Key('escrow-explainer-rotate');
const _retry = Key('escrow-explainer-retry');
const _failed = Key('escrow-explainer-failed');
const _loading = Key('escrow-explainer-loading');
const _screenOn = MethodChannel('com.broka.app/keep_screen_on');

void main() {
  late FakeVideoPlayer platform;
  late FakeImageNetwork images;
  late List<MethodCall> screenOn;
  late List<MethodCall> system;

  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    platform = FakeVideoPlayer()..install();
    images = FakeImageNetwork(available: [_thumbnail])..install();
    screenOn = [];
    system = [];
    messenger.setMockMethodCallHandler(_screenOn, (call) async {
      screenOn.add(call);
      return null;
    });
    // SystemChrome.* travels over this channel: orientation and system bars.
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      system.add(call);
      return null;
    });
  });

  tearDown(() {
    platform.uninstall();
    images.uninstall();
    messenger.setMockMethodCallHandler(_screenOn, null);
    messenger.setMockMethodCallHandler(SystemChannels.platform, null);
  });

  /// A phone held upright, as a buyer holds it; the test view is 800x600.
  void portrait(WidgetTester tester) {
    tester.view.physicalSize = const Size(360 * 3.0, 780 * 3.0);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
  }

  /// A screen with the card on it, as a buyer sees it, and the player opened by a tap.
  Future<void> openFromCard(WidgetTester tester) async {
    portrait(tester);
    await tester.pumpWidget(const MaterialApp(
      home: Scaffold(body: Center(child: EscrowExplainerCard())),
    ));
    await tester.tap(find.byKey(const Key('escrow-explainer-card')));
    await tester.pump(); // the route
    await tester.pump(const Duration(milliseconds: 400)); // its transition
  }

  /// Lets the real event loop turn: VideoPlayerController.dispose() awaits its
  /// own creation before it tells the platform, so `dispose` arrives a few turns
  /// after the screen has gone - which pump() alone does not run.
  Future<void> settleAsync(WidgetTester tester) =>
      tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));

  /// The platform has opened the file; the app starts it.
  Future<void> ready(WidgetTester tester) async {
    await settleAsync(tester);
    await tester.pump(const Duration(milliseconds: 50));
    await settleAsync(tester);
    await tester.pump(const Duration(milliseconds: 50));
  }

  Future<void> close(WidgetTester tester) async {
    await tester.tap(find.byKey(_close));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await settleAsync(tester);
    await tester.pump();
  }

  group('opening', () {
    testWidgets('creates one player for the exact video, and starts it - the tap is the request',
        (tester) async {
      await openFromCard(tester);
      await ready(tester);

      expect(platform.created, hasLength(1));
      expect(platform.created.single.uri, _video);
      expect(platform.created.single.sourceType, DataSourceType.network);
      expect(platform.callsFor(1), contains('play'), reason: 'it was asked for, so it plays at once');
      expect(find.byType(EscrowExplainerPlayerScreen), findsOneWidget);
    });

    testWidgets('shows the card\'s own picture, with a spinner, while the video is opened', (tester) async {
      // A slow link: the platform has not answered yet.
      platform.holdAnswer = true;
      portrait(tester);
      await tester.pumpWidget(const MaterialApp(home: EscrowExplainerPlayerScreen()));
      await tester.pump();
      await settleAsync(tester);
      await tester.pump();

      expect(find.byKey(_loading), findsOneWidget);
      expect(images.requested, [_thumbnail]);
      expect(find.byType(BrokaImage), findsOneWidget);
      expect(platform.callsFor(1), isEmpty, reason: 'nothing is played before the file is open');

      // It answers: the spinner gives way to the video, which starts.
      platform.answer(1);
      await ready(tester);
      expect(find.byKey(_loading), findsNothing);
      expect(platform.callsFor(1), contains('play'));

      await tester.pumpWidget(const SizedBox());
      await settleAsync(tester);
    });

    testWidgets('shows the video at its own shape, as large as the screen allows', (tester) async {
      tester.view.physicalSize = const Size(360 * 3.0, 780 * 3.0);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await openFromCard(tester);
      await ready(tester);

      final stage = tester.getSize(find.byKey(const Key('escrow-explainer-stage')));
      final view = tester.getSize(find.byKey(const ValueKey('video-view:1')));
      expect(view.width, 360, reason: 'the whole width of a phone held upright');
      expect(view.width / view.height, closeTo(1112 / 624, 0.01));
      expect(stage.width, greaterThanOrEqualTo(view.width));
    });

    testWidgets('keeps the screen on while it is open, and lets it sleep again once it is closed', (tester) async {
      await openFromCard(tester);
      await ready(tester);
      expect(screenOn.map((c) => c.arguments), [
        {'on': true},
      ]);

      await close(tester);
      expect(screenOn.map((c) => c.arguments), [
        {'on': true},
        {'on': false},
      ]);
    });
  });

  group('controlling it', () {
    testWidgets('pauses and plays again from the middle button, saying which it is', (tester) async {
      await openFromCard(tester);
      await ready(tester);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      expect(platform.callsFor(1).last, 'pause');
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      expect(platform.callsFor(1).last, 'play');
    });

    testWidgets('shows where it is and how long it is, as minutes and seconds', (tester) async {
      await openFromCard(tester);
      await ready(tester);

      expect(tester.widget<Text>(find.byKey(const Key('escrow-explainer-duration'))).data, '1:15');
      expect(tester.widget<Text>(find.byKey(const Key('escrow-explainer-position'))).data, '0:00');
    });

    testWidgets('at the end it offers to replay, and replaying starts from the beginning', (tester) async {
      await openFromCard(tester);
      await ready(tester);

      platform.emit(1, VideoEvent(eventType: VideoEventType.completed));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byIcon(Icons.replay_rounded), findsOneWidget);

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      await tester.pump();
      expect(platform.callsFor(1), containsAllInOrder(['seek:0', 'play']));
    });

    testWidgets('a screen reader finds a button for each control, and can press them', (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await openFromCard(tester);
        await ready(tester);

        SemanticsData of(Key key) => tester.getSemantics(find.byKey(key)).getSemanticsData();
        expect(of(_playPause).hasFlag(SemanticsFlag.isButton), isTrue);
        expect(of(_playPause).hasAction(SemanticsAction.tap), isTrue);
        expect(of(_playPause).label, 'Pause');
        expect(of(_close).hasAction(SemanticsAction.tap), isTrue);
        expect(of(_close).tooltip, 'Close');
        expect(of(_rotate).tooltip, 'Full screen');
      } finally {
        semantics.dispose();
      }
    });
  });

  group('full screen', () {
    testWidgets('turns the phone to landscape, and the next press puts it back to portrait', (tester) async {
      await openFromCard(tester);
      await ready(tester);

      Iterable<MethodCall> orientations() =>
          system.where((c) => c.method == 'SystemChrome.setPreferredOrientations');

      await tester.tap(find.byKey(_rotate));
      await tester.pump();
      expect(orientations().last.arguments,
          ['DeviceOrientation.landscapeLeft', 'DeviceOrientation.landscapeRight']);

      // The screen is landscape now (the real phone has turned).
      tester.view.physicalSize = const Size(780 * 3.0, 360 * 3.0);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pump();
      await tester.tap(find.byKey(_rotate));
      await tester.pump();
      expect(orientations().last.arguments, ['DeviceOrientation.portraitUp']);
    });

    testWidgets('closing puts the phone back as the app had it: free to turn', (tester) async {
      await openFromCard(tester);
      await ready(tester);
      await tester.tap(find.byKey(_rotate));
      await tester.pump();

      await close(tester);

      final last = system.where((c) => c.method == 'SystemChrome.setPreferredOrientations').last;
      expect((last.arguments as List).toSet(), {
        'DeviceOrientation.portraitUp',
        'DeviceOrientation.landscapeLeft',
        'DeviceOrientation.portraitDown',
        'DeviceOrientation.landscapeRight',
      });
    });

    testWidgets('leaves the orientation alone when nobody asked to change it', (tester) async {
      await openFromCard(tester);
      await ready(tester);
      await close(tester);

      expect(system.where((c) => c.method == 'SystemChrome.setPreferredOrientations'), isEmpty);
    });
  });

  group('closing it', () {
    testWidgets('disposes the player: nothing is left decoding, buffering or holding audio', (tester) async {
      await openFromCard(tester);
      await ready(tester);
      expect(platform.live, 1);

      await close(tester);

      expect(platform.callsFor(1).last, 'dispose');
      expect(platform.live, 0);
      expect(find.byType(EscrowExplainerPlayerScreen), findsNothing);
    });

    testWidgets('the system Back does the same', (tester) async {
      await openFromCard(tester);
      await ready(tester);

      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await settleAsync(tester);
      await tester.pump();

      expect(platform.live, 0);
      expect(screenOn.last.arguments, {'on': false});
    });

    testWidgets('closing before the video has even opened still releases it', (tester) async {
      // The tap, then Back at once, before the platform has answered.
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(onPressed: () => openEscrowExplainer(context), child: const Text('open')),
        ),
      ));
      await tester.tap(find.text('open'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byKey(_close));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await settleAsync(tester);
      await tester.pump();

      expect(platform.created, hasLength(1));
      expect(platform.live, 0, reason: 'a player created and closed in the same breath is still disposed');
      expect(screenOn.last.arguments, {'on': false});
    });

    testWidgets('opening it again makes a new player, and the old one stays disposed', (tester) async {
      await tester.pumpWidget(MaterialApp(
        home: Builder(
          builder: (context) => TextButton(onPressed: () => openEscrowExplainer(context), child: const Text('open')),
        ),
      ));
      for (var i = 0; i < 2; i++) {
        await tester.tap(find.text('open'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 400));
        await ready(tester);
        await close(tester);
      }

      expect(platform.created, hasLength(2));
      expect(platform.live, 0);
    });
  });

  group('when it cannot play', () {
    testWidgets('says so with a way to try again, and no unhandled error', (tester) async {
      platform.failToOpen = true;
      await openFromCard(tester);
      await ready(tester);

      expect(find.byKey(_failed), findsOneWidget);
      expect(find.text('Couldn\'t play the video. Check your connection and try again.'), findsOneWidget);
      expect(find.byKey(_retry), findsOneWidget);
      expect(find.byKey(_loading), findsNothing);
      expect(tester.takeException(), isNull);
      // The close button is still there: nobody is trapped on a dead screen.
      expect(find.byKey(_close), findsOneWidget);
    });

    testWidgets('Try again opens a new player, and the failed one is disposed', (tester) async {
      platform.failToOpen = true;
      await openFromCard(tester);
      await ready(tester);

      platform.failToOpen = false;
      await tester.tap(find.byKey(_retry));
      await tester.pump();
      await ready(tester);

      expect(platform.created, hasLength(2));
      expect(platform.created.last.uri, _video);
      expect(platform.callsFor(1), contains('dispose'));
      expect(platform.callsFor(2), contains('play'));
      expect(find.byKey(_failed), findsNothing);
      // One player view on screen, and it is the new player's.
      expect(find.byKey(const ValueKey('video-view:2')), findsOneWidget);
      expect(find.byKey(const ValueKey('video-view:1')), findsNothing);
      expect(platform.live, 1);
    });

    testWidgets('a failure part-way through the video ends in the same message', (tester) async {
      await openFromCard(tester);
      await ready(tester);

      platform.emitError(1, PlatformException(code: 'VideoError', message: 'Playback error'));
      await tester.pump();
      await tester.pump();

      expect(find.byKey(_failed), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaving after a failure releases the screen lock and the player too', (tester) async {
      platform.failToOpen = true;
      await openFromCard(tester);
      await ready(tester);

      await close(tester);

      expect(platform.live, 0);
      expect(screenOn.last.arguments, {'on': false});
    });
  });

  group('the app going to the background', () {
    testWidgets("is the player plugin's to handle: it pauses and resumes what was playing", (tester) async {
      await openFromCard(tester);
      await ready(tester);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(platform.callsFor(1).last, 'pause');

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(platform.callsFor(1).last, 'play');

      // Playing, the controller's position timer runs: close, as a viewer would.
      await close(tester);
    });
  });
}
