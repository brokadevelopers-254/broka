// BROKA's escrow explainer, played inside the app (2026-12-05): a full-screen
// player for the 1:15 video, opened from EscrowExplainerCard.
//
// IT PLAYS INSIDE THE APP, NOT IN THE BROWSER. The first version of this
// feature handed the address to the phone's browser (url_launcher), which took
// people out of BROKA in the middle of a deal and left them to find their way
// back. This uses the platform's own player through the video_player package
// (ExoPlayer on Android, AVPlayer on iOS) - not a web view - so the video
// streams straight into this screen and Back returns to the card.
//
// NOTHING EXISTS UNTIL ASKED FOR. The card on Home, the product page, the cart
// and How BROKA works is a picture and a button; this screen is what a tap
// opens, and the only place a controller is created, in initState. The video
// is 19.8 MB and is streamed, never stored: the platform player reads what it
// plays, and a controller that nobody disposes keeps its decoder, its network
// connection and its audio focus. So dispose() releases the controller, the
// screen-on flag and the orientation lock, whichever way the screen is left -
// Back, the close button, or the app being killed - and a controller whose
// screen is already gone when its initialize() finishes is disposed too.
//
// The screen stays on while it is open (keep_screen_on.dart): 75 seconds with
// nobody touching the phone is longer than most phones' screen timeout. The
// platform plugin pauses the video when the app goes to the background and
// resumes it after (video_player's own lifecycle observer), so nothing here
// repeats that.
//
// A failure ends in a message and "Try again", never in an exception: the
// first load failing (no connection, the host down) and playback dying part
// way are the same to the person watching.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:video_player/video_player.dart';

import '../../main.dart';
import '../../services/keep_screen_on.dart';
import '../../widgets/broka_image.dart';
import 'escrow_explainer_media.dart';

/// What the screen says when the video cannot be played.
const String kEscrowExplainerPlayFailed =
    "Couldn't play the video. Check your connection and try again.";

/// Opens the explainer in the app's own player. The player is created by the
/// screen this pushes, and released when it is popped.
Future<void> openEscrowExplainer(BuildContext context) => Navigator.of(context).push(
      MaterialPageRoute<void>(
        fullscreenDialog: true,
        builder: (_) => const EscrowExplainerPlayerScreen(),
      ),
    );

class EscrowExplainerPlayerScreen extends StatefulWidget {
  const EscrowExplainerPlayerScreen({super.key});

  @override
  State<EscrowExplainerPlayerScreen> createState() => _EscrowExplainerPlayerScreenState();
}

class _EscrowExplainerPlayerScreenState extends State<EscrowExplainerPlayerScreen> {
  static const _hideControlsAfter = Duration(seconds: 3);

  VideoPlayerController? _controller;
  bool _failed = false;
  bool _controlsShown = true;
  bool _changedOrientation = false;
  Timer? _hideTimer;

  @override
  void initState() {
    super.initState();
    unawaited(KeepScreenOn.set(true));
    _start();
  }

  /// Creates the controller and starts the video. Called once on opening, and
  /// again by "Try again" - each time with a controller of its own, so a late
  /// answer from an old one cannot touch a new one.
  Future<void> _start() async {
    final controller = VideoPlayerController.networkUrl(Uri.parse(kEscrowExplainerUrl));
    _controller = controller;
    controller.addListener(_onChanged);
    try {
      await controller.initialize();
      if (!mounted || _controller != controller) return;
      await controller.play();
      if (!mounted || _controller != controller) return;
      _showControls();
    } catch (_) {
      if (!mounted || _controller != controller) return;
      setState(() => _failed = true);
    }
  }

  void _retry() {
    final old = _controller;
    _controller = null;
    old?.removeListener(_onChanged);
    unawaited(old?.dispose());
    setState(() => _failed = false);
    _start();
  }

  void _onChanged() {
    if (!mounted) return;
    final value = _controller?.value;
    // Paused, or over, the controls are not hidden behind the picture.
    if (value != null && !value.isPlaying && !_controlsShown) _controlsShown = true;
    setState(() {});
  }

  void _showControls() {
    _hideTimer?.cancel();
    if (!_controlsShown) setState(() => _controlsShown = true);
    if (_controller?.value.isPlaying ?? false) {
      _hideTimer = Timer(_hideControlsAfter, () {
        if (mounted) setState(() => _controlsShown = false);
      });
    } else if (mounted) {
      setState(() {});
    }
  }

  void _toggleControls() {
    if (_controlsShown) {
      _hideTimer?.cancel();
      setState(() => _controlsShown = false);
    } else {
      _showControls();
    }
  }

  Future<void> _togglePlay() async {
    final c = _controller;
    if (c == null || !c.value.isInitialized) return;
    if (c.value.isCompleted) {
      await c.seekTo(Duration.zero);
      await c.play();
    } else if (c.value.isPlaying) {
      await c.pause();
    } else {
      await c.play();
    }
    if (mounted) _showControls();
  }

  /// Landscape fills a phone's screen with a 16:9 video; the way back is
  /// portrait. The app rotates freely, so on a phone that auto-rotates this is
  /// only a shortcut - on one that doesn't, it is the only way.
  void _toggleLandscape() {
    final toLandscape = MediaQuery.orientationOf(context) == Orientation.portrait;
    _changedOrientation = true;
    SystemChrome.setPreferredOrientations(toLandscape
        ? const [DeviceOrientation.landscapeLeft, DeviceOrientation.landscapeRight]
        : const [DeviceOrientation.portraitUp]);
    SystemChrome.setEnabledSystemUIMode(
        toLandscape ? SystemUiMode.immersiveSticky : SystemUiMode.manual,
        overlays: toLandscape ? null : SystemUiOverlay.values);
    _showControls();
  }

  @override
  void dispose() {
    _hideTimer?.cancel();
    final controller = _controller;
    _controller = null;
    controller?.removeListener(_onChanged);
    unawaited(controller?.dispose());
    unawaited(KeepScreenOn.set(false));
    if (_changedOrientation) {
      // As the camera and call screens put it back: the app is not locked.
      SystemChrome.setPreferredOrientations(DeviceOrientation.values);
      SystemChrome.setEnabledSystemUIMode(SystemUiMode.manual, overlays: SystemUiOverlay.values);
    }
    super.dispose();
  }

  // ── Build ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    final controller = _controller;
    final value = controller?.value;
    final failed = _failed || (value?.hasError ?? false);
    final ready = !failed && controller != null && value!.isInitialized;

    return Scaffold(
      backgroundColor: Colors.black,
      body: SafeArea(
        child: Stack(fit: StackFit.expand, children: [
          if (failed)
            _Failure(onRetry: _retry)
          else if (ready)
            GestureDetector(
              key: const Key('escrow-explainer-stage'),
              behavior: HitTestBehavior.opaque,
              onTap: _toggleControls,
              child: Center(
                child: AspectRatio(aspectRatio: value.aspectRatio, child: VideoPlayer(controller)),
              ),
            )
          else
            const _Loading(),
          _TopBar(
            shown: _controlsShown || failed,
            onClose: () => Navigator.of(context).maybePop(),
            landscape: MediaQuery.orientationOf(context) == Orientation.landscape,
            onToggleLandscape: _toggleLandscape,
          ),
          if (ready)
            _Controls(
              shown: _controlsShown,
              value: value,
              controller: controller,
              onTogglePlay: _togglePlay,
              onScrub: _showControls,
            ),
        ]),
      ),
    );
  }
}

/// The preview picture with a spinner on it, while the video is found and
/// buffered: the card's own picture (cached on the phone from the card), so
/// pressing play does not blank the screen.
class _Loading extends StatelessWidget {
  const _Loading();

  @override
  Widget build(BuildContext context) => Center(
        child: AspectRatio(
          aspectRatio: 16 / 9,
          child: Stack(fit: StackFit.expand, children: [
            const BrokaImage(kEscrowExplainerThumbnailUrl,
                fit: BoxFit.contain, placeholder: ColoredBox(color: Colors.black)),
            ColoredBox(color: Colors.black.withOpacity(0.35)),
            const Center(
              child: CircularProgressIndicator(
                key: Key('escrow-explainer-loading'),
                color: BrokaColors.neonGreen,
              ),
            ),
          ]),
        ),
      );
}

class _Failure extends StatelessWidget {
  const _Failure({required this.onRetry});
  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            const Icon(Icons.cloud_off_rounded, color: BrokaColors.textMid, size: 44),
            const SizedBox(height: 14),
            const Text(kEscrowExplainerPlayFailed,
                key: Key('escrow-explainer-failed'),
                textAlign: TextAlign.center,
                style: TextStyle(color: BrokaColors.textHigh, fontSize: 15, height: 1.4)),
            const SizedBox(height: 18),
            FilledButton(
              key: const Key('escrow-explainer-retry'),
              style: FilledButton.styleFrom(backgroundColor: BrokaColors.neonGreen),
              onPressed: onRetry,
              child: const Text('Try again'),
            ),
          ]),
        ),
      );
}

class _TopBar extends StatelessWidget {
  const _TopBar({
    required this.shown,
    required this.onClose,
    required this.landscape,
    required this.onToggleLandscape,
  });

  final bool shown;
  final VoidCallback onClose;
  final bool landscape;
  final VoidCallback onToggleLandscape;

  @override
  Widget build(BuildContext context) => Positioned(
        top: 0,
        left: 0,
        right: 0,
        child: IgnorePointer(
          ignoring: !shown,
          child: AnimatedOpacity(
            opacity: shown ? 1 : 0,
            duration: const Duration(milliseconds: 200),
            child: Row(children: [
              IconButton(
                key: const Key('escrow-explainer-close'),
                tooltip: 'Close',
                onPressed: onClose,
                icon: const Icon(Icons.close_rounded, color: Colors.white, size: 28),
              ),
              const Spacer(),
              IconButton(
                key: const Key('escrow-explainer-rotate'),
                tooltip: landscape ? 'Exit full screen' : 'Full screen',
                onPressed: onToggleLandscape,
                icon: Icon(landscape ? Icons.fullscreen_exit_rounded : Icons.fullscreen_rounded,
                    color: Colors.white, size: 28),
              ),
            ]),
          ),
        ),
      );
}

class _Controls extends StatelessWidget {
  const _Controls({
    required this.shown,
    required this.value,
    required this.controller,
    required this.onTogglePlay,
    required this.onScrub,
  });

  final bool shown;
  final VideoPlayerValue value;
  final VideoPlayerController controller;
  final VoidCallback onTogglePlay;
  final VoidCallback onScrub;

  static String _mmss(Duration d) {
    final s = d.inSeconds.clamp(0, 359999);
    return '${s ~/ 60}:${(s % 60).toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    final over = value.isCompleted;
    final label = over ? 'Replay' : (value.isPlaying ? 'Pause' : 'Play');
    return Positioned.fill(
      child: IgnorePointer(
        ignoring: !shown,
        child: AnimatedOpacity(
          opacity: shown ? 1 : 0,
          duration: const Duration(milliseconds: 200),
          child: Stack(children: [
            // Centred over the picture; the stage underneath takes the taps
            // that miss it, to hide the controls.
            Center(
              child: Semantics(
                button: true,
                label: label,
                excludeSemantics: true,
                onTap: onTogglePlay,
                child: GestureDetector(
                  key: const Key('escrow-explainer-play-pause'),
                  onTap: onTogglePlay,
                  child: Container(
                    width: 68,
                    height: 68,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: Colors.black.withOpacity(0.55),
                      border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.85), width: 1.4),
                      boxShadow: [BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.4), blurRadius: 22)],
                    ),
                    child: value.isBuffering && !over
                        ? const Padding(
                            padding: EdgeInsets.all(18),
                            child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
                          )
                        : Icon(
                            over
                                ? Icons.replay_rounded
                                : (value.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                            color: Colors.white,
                            size: 40),
                  ),
                ),
              ),
            ),
            Positioned(
              left: 12,
              right: 12,
              bottom: 8,
              child: Row(children: [
                Text(_mmss(value.position),
                    key: const Key('escrow-explainer-position'),
                    style: const TextStyle(color: Colors.white, fontSize: 12.5)),
                const SizedBox(width: 10),
                Expanded(
                  child: GestureDetector(
                    behavior: HitTestBehavior.translucent,
                    onTapDown: (_) => onScrub(),
                    child: VideoProgressIndicator(
                      controller,
                      allowScrubbing: true,
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      colors: const VideoProgressColors(
                        playedColor: BrokaColors.neonGreen,
                        bufferedColor: Colors.white30,
                        backgroundColor: Colors.white12,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Text(_mmss(value.duration),
                    key: const Key('escrow-explainer-duration'),
                    style: const TextStyle(color: Colors.white, fontSize: 12.5)),
              ]),
            ),
          ]),
        ),
      ),
    );
  }
}
