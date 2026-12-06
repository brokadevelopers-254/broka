// The escrow explainer's player, which since 2026-12-06 is the card itself
// (escrow_explainer_card.dart): a tap plays the video in the card's own frame,
// on the screen the buyer is reading - no screen of its own. The platform's
// player is a fake that records what the app asks of it
// (support/fake_video_player.dart), so these say whether the app opens the
// right video in place, keeps it in view, controls it, holds the screen on only
// while it plays, copes when it cannot play - and lets go of everything when
// the card goes.
//
// What they cannot say is whether ExoPlayer plays the file on a phone.
import 'dart:ui' show SemanticsAction, SemanticsFlag;

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart' show SemanticsData;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:video_player/video_player.dart' show VideoPlayer;
import 'package:video_player_platform_interface/video_player_platform_interface.dart';

import 'package:broka/features/safe_payment/escrow_explainer_card.dart';
import 'package:broka/widgets/broka_image.dart';

import 'support/fake_network_image.dart';
import 'support/fake_video_player.dart';

const _video = 'https://videos.broka.co.ke/education/escrow-explainer.mp4';
const _thumbnail = 'https://videos.broka.co.ke/education/escrow-explainer-thumbnail.webp';

const _card = Key('escrow-explainer-card');
const _frame = Key('escrow-explainer-preview');
const _playPause = Key('escrow-explainer-play-pause');
const _stage = Key('escrow-explainer-stage');
const _retry = Key('escrow-explainer-retry');
const _failed = Key('escrow-explainer-failed');
const _loading = Key('escrow-explainer-loading');
const _screenOn = MethodChannel('com.broka.app/keep_screen_on');

/// Every route pushed, so a test can say none was.
class _Pushes extends NavigatorObserver {
  final List<Route<dynamic>> routes = [];

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) => routes.add(route);
}

void main() {
  late FakeVideoPlayer platform;
  late FakeImageNetwork images;
  late List<MethodCall> screenOn;

  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  setUp(() {
    platform = FakeVideoPlayer()..install();
    images = FakeImageNetwork(available: [_thumbnail])..install();
    screenOn = [];
    messenger.setMockMethodCallHandler(_screenOn, (call) async {
      screenOn.add(call);
      return null;
    });
  });

  tearDown(() {
    platform.uninstall();
    images.uninstall();
    messenger.setMockMethodCallHandler(_screenOn, null);
  });

  /// A phone held upright, as a buyer holds it; the test view is 800x600.
  void portrait(WidgetTester tester) {
    tester.view.physicalSize = const Size(360 * 3.0, 780 * 3.0);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
  }

  /// A screen with the card on it, as a buyer sees it.
  Future<void> showCard(WidgetTester tester, {NavigatorObserver? observer, TransitionBuilder? builder}) async {
    portrait(tester);
    await tester.pumpWidget(MaterialApp(
      navigatorObservers: [if (observer != null) observer],
      builder: builder,
      home: const Scaffold(body: Center(child: EscrowExplainerCard())),
    ));
  }

  Future<void> play(WidgetTester tester) async {
    await tester.tap(find.byKey(_card));
    await tester.pump();
  }

  /// Lets the real event loop turn: VideoPlayerController.dispose() awaits its
  /// own creation before it tells the platform, so `dispose` arrives a few turns
  /// after the card has gone - which pump() alone does not run.
  Future<void> settleAsync(WidgetTester tester) =>
      tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));

  /// The platform has opened the file; the app starts it.
  Future<void> ready(WidgetTester tester) async {
    await settleAsync(tester);
    await tester.pump(const Duration(milliseconds: 50));
    await settleAsync(tester);
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// The card goes, as it does when its screen is left. A playing controller
  /// runs a position timer, so every test that plays ends here.
  Future<void> leave(WidgetTester tester) async {
    await tester.pumpWidget(const SizedBox());
    await tester.pump();
    await settleAsync(tester);
    await tester.pump();
  }

  double opacityOfControls(WidgetTester tester) => tester
      .widget<AnimatedOpacity>(
          find.ancestor(of: find.byKey(_playPause), matching: find.byType(AnimatedOpacity)).first)
      .opacity;

  group('playing in place', () {
    testWidgets('one player, for the exact video, started by the tap - and no screen of its own', (tester) async {
      final pushes = _Pushes();
      await showCard(tester, observer: pushes);
      final before = pushes.routes.length;
      await play(tester);
      await ready(tester);

      expect(platform.created, hasLength(1));
      expect(platform.created.single.uri, _video);
      expect(platform.created.single.sourceType, DataSourceType.network);
      expect(platform.callsFor(1), contains('play'), reason: 'it was asked for, so it plays at once');
      expect(pushes.routes, hasLength(before), reason: 'it plays where it is: nothing is pushed');
      // In the card's own frame, which is where the picture was.
      final view = find.byKey(const ValueKey('video-view:1'));
      expect(find.descendant(of: find.byKey(_card), matching: view), findsOneWidget);
      final frame = tester.getRect(find.byKey(_frame));
      final shown = tester.getRect(view);
      expect(frame.contains(shown.topLeft) && frame.contains(shown.bottomRight - const Offset(0.1, 0.1)), isTrue);
      // The words under it stay.
      expect(find.text('How escrow works'), findsOneWidget);

      await leave(tester);
    });

    testWidgets("keeps the card's picture, with a spinner, while the video is opened", (tester) async {
      // A slow link: the platform has not answered yet.
      platform.holdAnswer = true;
      await showCard(tester);
      await play(tester);
      await settleAsync(tester);
      await tester.pump();

      expect(find.byKey(_loading), findsOneWidget);
      expect(find.descendant(of: find.byKey(_frame), matching: find.byType(BrokaImage)), findsOneWidget);
      expect(images.requested, [_thumbnail]);
      expect(platform.callsFor(1), isEmpty, reason: 'nothing is played before the file is open');

      // It answers: the spinner gives way to the video, which starts.
      platform.answer(1);
      await ready(tester);
      expect(find.byKey(_loading), findsNothing);
      expect(find.byType(VideoPlayer), findsOneWidget);
      expect(platform.callsFor(1), contains('play'));

      await leave(tester);
    });

    testWidgets('a second tap while it loads makes no second player', (tester) async {
      platform.holdAnswer = true;
      await showCard(tester);
      await play(tester);
      await play(tester);
      await settleAsync(tester);

      expect(platform.created, hasLength(1));
      await leave(tester);
    });

    testWidgets('shows the video at its own shape, the whole width of the card', (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);

      final view = tester.getSize(find.byKey(const ValueKey('video-view:1')));
      expect(view.width, 360, reason: 'the whole width of a phone held upright');
      expect(view.width / view.height, closeTo(1112 / 624, 0.01));

      await leave(tester);
    });

    testWidgets('brings the frame on screen when part of it is below the fold', (tester) async {
      portrait(tester);
      await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
          body: SafeArea(
            child: CustomScrollView(slivers: [
              SliverToBoxAdapter(child: SizedBox(height: 700)),
              SliverToBoxAdapter(child: EscrowExplainerCard()),
              SliverToBoxAdapter(child: SizedBox(height: 1200)),
            ]),
          ),
        ),
      ));
      final viewport = tester.getRect(find.byType(CustomScrollView));
      expect(tester.getRect(find.byKey(_frame)).bottom, greaterThan(viewport.bottom),
          reason: 'the test starts with the frame cut off');

      // The part that shows is what a buyer taps.
      await tester.tapAt(Offset(180, viewport.bottom - 20));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));

      final frame = tester.getRect(find.byKey(_frame));
      expect(frame.top, greaterThanOrEqualTo(viewport.top));
      expect(frame.bottom, lessThanOrEqualTo(viewport.bottom));
      await leave(tester);
    });

    testWidgets('leaves a frame that is already in view where it is', (tester) async {
      portrait(tester);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ListView(children: const [EscrowExplainerCard(), SizedBox(height: 1500)]),
        ),
      ));
      await play(tester);
      await tester.pump(const Duration(milliseconds: 400));

      expect(tester.state<ScrollableState>(find.byType(Scrollable)).position.pixels, 0);
      await leave(tester);
    });

    testWidgets('on a phone held sideways all of the frame fits on the screen', (tester) async {
      tester.view.physicalSize = const Size(780 * 3.0, 360 * 3.0);
      tester.view.devicePixelRatio = 3.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: ListView(children: const [EscrowExplainerCard()])),
      ));

      final frame = tester.getSize(find.byKey(_frame));
      expect(frame.height, lessThanOrEqualTo(360 * 0.6 + 0.01));
      expect(frame.width, 780, reason: 'still the width of the card, with the video centred in it');
      expect(tester.takeException(), isNull);
    });
  });

  group('controlling it', () {
    testWidgets('pauses and plays again from the middle button, saying which it is', (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);
      expect(find.byIcon(Icons.pause_rounded), findsOneWidget);

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      expect(platform.callsFor(1).last, 'pause');
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      expect(platform.callsFor(1).last, 'play');
      await leave(tester);
    });

    testWidgets('shows where it is and how long it is, as minutes and seconds', (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);

      expect(tester.widget<Text>(find.byKey(const Key('escrow-explainer-duration'))).data, '1:15');
      expect(tester.widget<Text>(find.byKey(const Key('escrow-explainer-position'))).data, '0:00');
      await leave(tester);
    });

    testWidgets('at the end it offers to replay, and replaying starts from the beginning', (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);

      platform.emit(1, VideoEvent(eventType: VideoEventType.completed));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byIcon(Icons.replay_rounded), findsOneWidget);
      expect(opacityOfControls(tester), 1, reason: 'over, the button is not hidden');

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      await tester.pump();
      expect(platform.callsFor(1), containsAllInOrder(['seek:0', 'play']));
      await leave(tester);
    });

    testWidgets('the controls fade a few seconds into playing, and a tap on the picture brings them back',
        (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);
      expect(opacityOfControls(tester), 1);

      await tester.pump(const Duration(seconds: 4));
      expect(opacityOfControls(tester), 0);

      await tester.tap(find.byKey(_stage));
      await tester.pump();
      expect(opacityOfControls(tester), 1);
      await leave(tester);
    });

    testWidgets('a screen reader finds a button for each control - and they never fade away from it',
        (tester) async {
      final semantics = tester.ensureSemantics();
      try {
        await showCard(tester,
            builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(accessibleNavigation: true), child: child!));
        await play(tester);
        await ready(tester);

        SemanticsData of(Key key) => tester.getSemantics(find.byKey(key)).getSemanticsData();
        expect(of(_playPause).hasFlag(SemanticsFlag.isButton), isTrue);
        expect(of(_playPause).hasAction(SemanticsAction.tap), isTrue);
        expect(of(_playPause).label, 'Pause');

        await tester.pump(const Duration(seconds: 4));
        expect(opacityOfControls(tester), 1, reason: 'a hidden control cannot be reached');
        await leave(tester);
      } finally {
        semantics.dispose();
      }
    });
  });

  group('the screen', () {
    testWidgets('stays on while the video plays, and may sleep again once it is paused', (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);
      expect(screenOn.map((c) => c.arguments), [
        {'on': true},
      ]);

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      expect(screenOn.last.arguments, {'on': false}, reason: 'a paused card must not keep the phone awake');

      await tester.tap(find.byKey(_playPause));
      await tester.pump();
      expect(screenOn.last.arguments, {'on': true});

      await leave(tester);
      expect(screenOn.last.arguments, {'on': false});
    });

    testWidgets('is never held by a card nobody has played', (tester) async {
      await showCard(tester);
      await tester.pump(const Duration(seconds: 2));
      await leave(tester);

      expect(screenOn, isEmpty);
    });
  });

  group('leaving it', () {
    Future<NavigatorState> onARoute(WidgetTester tester) async {
      portrait(tester);
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(MaterialApp(
        navigatorKey: navigator,
        home: const Scaffold(body: Text('before')),
      ));
      navigator.currentState!.push(MaterialPageRoute<void>(
        builder: (_) => const Scaffold(body: Center(child: EscrowExplainerCard())),
      ));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      return navigator.currentState!;
    }

    testWidgets('Back off its screen disposes the player: nothing is left decoding, buffering or holding audio',
        (tester) async {
      await onARoute(tester);
      await play(tester);
      await ready(tester);
      expect(platform.live, 1);

      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await settleAsync(tester);
      await tester.pump();

      expect(find.byKey(_card), findsNothing);
      expect(platform.callsFor(1).last, 'dispose');
      expect(platform.live, 0);
      expect(screenOn.last.arguments, {'on': false});
    });

    testWidgets('leaving before the video has even opened still releases it', (tester) async {
      platform.holdAnswer = true;
      await onARoute(tester);
      await play(tester);
      await tester.binding.handlePopRoute();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      platform.answer(1);
      await settleAsync(tester);
      await tester.pump();

      expect(platform.created, hasLength(1));
      expect(platform.live, 0, reason: 'a player created and left in the same breath is still disposed');
      expect(platform.callsFor(1), isNot(contains('play')));
    });

    testWidgets('a screen opened over it pauses it, and coming back does not start it again', (tester) async {
      final navigator = await onARoute(tester);
      await play(tester);
      await ready(tester);
      expect(platform.callsFor(1).last, 'play');

      navigator.push(MaterialPageRoute<void>(builder: (_) => const Scaffold(body: Text('Zeno'))));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump();
      expect(platform.callsFor(1).last, 'pause');
      expect(screenOn.last.arguments, {'on': false});

      navigator.pop();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(platform.callsFor(1).last, 'pause', reason: 'the buyer starts it again, not the app');
      expect(find.byIcon(Icons.play_arrow_rounded), findsOneWidget);
      expect(platform.live, 1, reason: 'paused, not thrown away');
      await leave(tester);
    });

    testWidgets('scrolling past it in a long list keeps the video where it was', (tester) async {
      portrait(tester);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: ListView(children: const [EscrowExplainerCard(), SizedBox(height: 4000), Text('the end')]),
        ),
      ));
      await play(tester);
      await ready(tester);

      await tester.drag(find.byType(Scrollable), const Offset(0, -4000));
      await tester.pump();
      await settleAsync(tester);
      expect(find.text('the end'), findsOneWidget);
      expect(platform.live, 1, reason: 'a lazy list drops what scrolls out of it - but not a playing video');

      await tester.drag(find.byType(Scrollable), const Offset(0, 4000));
      await tester.pump();
      expect(find.byKey(const ValueKey('video-view:1')), findsOneWidget);
      expect(platform.created, hasLength(1));
      await leave(tester);
    });

    testWidgets('a card that is played again after leaving makes a new player, and the old one stays disposed',
        (tester) async {
      for (var i = 0; i < 2; i++) {
        await showCard(tester);
        await play(tester);
        await ready(tester);
        await leave(tester);
      }

      expect(platform.created, hasLength(2));
      expect(platform.live, 0);
    });
  });

  group('when it cannot play', () {
    testWidgets('says so in the card with a way to try again, and no unhandled error', (tester) async {
      platform.failToOpen = true;
      await showCard(tester);
      await play(tester);
      await ready(tester);

      expect(find.byKey(_failed), findsOneWidget);
      expect(find.text("Couldn't play the video. Check your connection and try again."), findsOneWidget);
      expect(find.byKey(_retry), findsOneWidget);
      expect(find.byKey(_loading), findsNothing);
      expect(tester.takeException(), isNull);
      // The card is still there, with its words: nobody is left on a dead screen.
      expect(find.text('How escrow works'), findsOneWidget);
    });

    testWidgets('Try again opens a new player, and the failed one is disposed', (tester) async {
      platform.failToOpen = true;
      await showCard(tester);
      await play(tester);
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
      // One player view in the card, and it is the new player's.
      expect(find.byKey(const ValueKey('video-view:2')), findsOneWidget);
      expect(find.byKey(const ValueKey('video-view:1')), findsNothing);
      expect(platform.live, 1);
      await leave(tester);
    });

    testWidgets('a failure part-way through the video ends in the same message', (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);

      platform.emitError(1, PlatformException(code: 'VideoError', message: 'Playback error'));
      await tester.pump();
      await tester.pump();

      expect(find.byKey(_failed), findsOneWidget);
      expect(find.byType(VideoPlayer), findsNothing);
      expect(screenOn.last.arguments, {'on': false});
      expect(tester.takeException(), isNull);
      await leave(tester);
    });

    testWidgets('leaving after a failure releases the player too', (tester) async {
      platform.failToOpen = true;
      await showCard(tester);
      await play(tester);
      await ready(tester);

      await leave(tester);

      expect(platform.live, 0);
    });
  });

  group('the app going to the background', () {
    testWidgets("is the player plugin's to handle: it pauses and resumes what was playing", (tester) async {
      await showCard(tester);
      await play(tester);
      await ready(tester);

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      await tester.pump();
      expect(platform.callsFor(1).last, 'pause');

      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(platform.callsFor(1).last, 'play');

      await leave(tester);
    });
  });
}
