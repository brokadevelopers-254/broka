// BROKA's escrow explainer as a card (2026-12-05): a large 16:9 preview of the
// 1:15 video with a play button and its length, on the escrow screens (Pay with
// escrow, the comparison, a provider's details, the paying-safely sheet), a
// product, the store cart and How BROKA works.
//
// IT PLAYS WHERE IT IS (2026-12-06). A tap used to push a full-screen player;
// what was asked for is the video playing on the screen the buyer is already
// reading. So the card is the player: the picture gives way to the video in
// the same frame, with play/pause, scrubbing and replay over it, and the
// words under it stay. Nothing is pushed: Back still leaves the screen. If
// part of the frame is off screen when play is pressed, the list scrolls it
// into view, and the frame is never taller than 60% of the screen, so a
// phone on its side still shows all of the video.
//
// THE CARD COSTS A PICTURE UNTIL IT IS TAPPED. Before the tap it draws the
// preview from BROKA's video host through BrokaImage (cached on the phone's
// disk, 404s remembered) and creates no player: nothing of the 19.8 MB video
// is requested, and no decoder or audio focus is held. Without the picture -
// it is its own object on the host, and may not be uploaded yet, or the phone
// may be offline - the card draws its own gradient and keeps its play button,
// and a tap still plays.
//
// AFTER THE TAP IT OWNS A PLAYER, and lets go of it with the card: leaving
// the screen disposes the controller (decoder, connection, audio focus) and
// the screen-on flag, whichever way the screen is left. While the player
// exists the card keeps itself alive in a lazy list, so scrolling past it
// does not throw the video away mid-sentence. It pauses when another screen
// is pushed over it (that screen's tickers are off), and the platform plugin
// pauses it in the background and resumes it after (video_player's own
// lifecycle observer), so nothing here repeats that. The screen stays on only
// while it is playing (keep_screen_on.dart): a paused card under someone
// reading must not keep their phone awake.
//
// A failure ends in a message and a way to try again, never in an exception:
// the first load failing (no connection, the host down) and playback dying
// part way are the same to the person watching.
//
// It is a lesson, not a payment: it shows in both builds, and while payments
// are hidden (payments_shown.dart) too. Nothing here reads that flag, and
// nothing here leads to a payment - the words on it promise nothing. They are
// "before you pay anyone", not a claim about what BROKA or anyone else holds.

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderAbstractViewport;
import 'package:video_player/video_player.dart';

import '../../main.dart';
import '../../services/keep_screen_on.dart';
import '../../widgets/broka_image.dart';
import 'escrow_explainer_media.dart';

/// What the card says when the video cannot be played.
const String kEscrowExplainerPlayFailed =
    "Couldn't play the video. Check your connection and try again.";

class EscrowExplainerCard extends StatefulWidget {
  const EscrowExplainerCard({
    super.key,
    this.margin = EdgeInsets.zero,
    this.title = 'How escrow works',
    this.note = 'A $kEscrowExplainerLength video from BROKA. Watch it before you pay anyone.',
  });

  /// Space around the card, from the screen that places it.
  final EdgeInsetsGeometry margin;

  final String title;
  final String note;

  @override
  State<EscrowExplainerCard> createState() => _EscrowExplainerCardState();
}

class _EscrowExplainerCardState extends State<EscrowExplainerCard> with AutomaticKeepAliveClientMixin {
  static const double _radius = 18;
  static const _hideControlsAfter = Duration(seconds: 3);

  /// The 16:9 frame: what is scrolled into view when play is pressed.
  final _frame = GlobalKey();

  VideoPlayerController? _controller;
  bool _failed = false;
  bool _controlsShown = true;

  /// Playing, as last told: what holds the screen on.
  bool _playing = false;
  bool _onstage = true;
  bool _screenReader = false;
  Timer? _hideTimer;

  @override
  bool get wantKeepAlive => _controller != null;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Another screen pushed over this one turns its tickers off: the video
    // stops talking under it. After the frame - this runs while the tree is
    // being built, and a pause tells its listeners, this card among them, at
    // once. Coming back does not restart it; the play button does.
    final onstage = TickerMode.of(context);
    if (onstage == _onstage) return;
    _onstage = onstage;
    if (!onstage) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_onstage) _controller?.pause();
      });
    }
  }

  /// Creates the player and starts the video: on the first tap, and again on
  /// "try again" - each time with a controller of its own, so a late answer
  /// from an old one cannot touch a new one.
  Future<void> _start() async {
    final controller = VideoPlayerController.networkUrl(Uri.parse(kEscrowExplainerUrl));
    setState(() {
      _controller = controller;
      _failed = false;
      _controlsShown = true;
    });
    updateKeepAlive();
    controller.addListener(_onChanged);
    _reveal();
    try {
      await controller.initialize();
      // Covered while it loaded (another screen pushed over this one): ready,
      // not playing - nobody is there to hear it.
      if (!mounted || _controller != controller || !_onstage) return;
      await controller.play();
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
    _setPlaying(false);
    _start();
  }

  void _onChanged() {
    final value = _controller?.value;
    if (!mounted || value == null) return;
    _setPlaying(value.isPlaying && !value.hasError);
    setState(() {});
  }

  /// Follows the player into and out of playing: the screen is held on only
  /// while it plays, the controls fade a few seconds after it starts (or
  /// starts again after a scrub, which pauses it), and paused, over or failed
  /// they are not left hidden over the picture.
  void _setPlaying(bool playing) {
    if (playing == _playing) return;
    _playing = playing;
    unawaited(KeepScreenOn.set(playing));
    if (playing) {
      _scheduleHide();
    } else {
      _hideTimer?.cancel();
      _controlsShown = true;
    }
  }

  /// Brings the whole frame on screen when part of it is not - the card at the
  /// foot of a product page, say - and leaves a frame already in view alone.
  void _reveal() {
    final frameContext = _frame.currentContext;
    final frame = frameContext?.findRenderObject();
    final position = frameContext == null ? null : Scrollable.maybeOf(frameContext)?.position;
    final viewport = RenderAbstractViewport.maybeOf(frame);
    if (frame == null || position == null || viewport == null || !position.hasPixels) return;
    // The scroll offsets that would put the frame's top at the top of the
    // viewport, and its bottom at the bottom: between the two, all of it shows.
    final topAtTop = viewport.getOffsetToReveal(frame, 0).offset;
    final bottomAtBottom = viewport.getOffsetToReveal(frame, 1).offset;
    if (position.pixels >= bottomAtBottom && position.pixels <= topAtTop) return;
    final still = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    unawaited(position.ensureVisible(
      frame,
      alignment: 0.5,
      duration: still ? Duration.zero : const Duration(milliseconds: 300),
      curve: Curves.easeOutCubic,
    ));
  }

  void _scheduleHide() {
    _hideTimer?.cancel();
    // A screen reader reads controls it can reach; a hidden one it cannot.
    if (_screenReader || !_playing) return;
    _hideTimer = Timer(_hideControlsAfter, () {
      if (mounted) setState(() => _controlsShown = false);
    });
  }

  void _showControls() {
    if (!_controlsShown) setState(() => _controlsShown = true);
    _scheduleHide();
  }

  void _toggleControls() {
    if (_controlsShown && !_screenReader) {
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

  @override
  void dispose() {
    _hideTimer?.cancel();
    final controller = _controller;
    _controller = null;
    controller?.removeListener(_onChanged);
    unawaited(controller?.dispose());
    if (_playing) unawaited(KeepScreenOn.set(false));
    super.dispose();
  }

  // ── Build ──────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    super.build(context);
    _screenReader = MediaQuery.maybeAccessibleNavigationOf(context) ?? false;
    final controller = _controller;
    final value = controller?.value;
    final failed = _failed || (value?.hasError ?? false);
    final ready = !failed && controller != null && value!.isInitialized;
    // Before the first tap, and after a failure, the whole card is the button.
    final idle = controller == null || failed;
    final VoidCallback? onTap = idle ? (failed ? _retry : _start) : null;

    return Padding(
      padding: widget.margin,
      child: Semantics(
        button: idle ? true : null,
        label: !idle
            ? null
            : failed
                ? "Couldn't play the escrow explainer video. Try again"
                : 'Play the escrow explainer video, $kEscrowExplainerLengthSpoken',
        // One spoken label for the waiting card, which also drops the
        // InkWell's own tap action from what TalkBack sees: the wrapper
        // carries it, or the card is announced as a button nothing can press.
        // Once the video is up, its controls speak for themselves.
        onTap: onTap,
        excludeSemantics: idle,
        child: DecoratedBox(
          key: const Key('escrow-explainer-card'),
          decoration: BoxDecoration(
            color: BrokaColors.bgCard,
            borderRadius: BorderRadius.circular(_radius),
            border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.6), width: 1.2),
            boxShadow: [
              BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.22), blurRadius: 18),
              BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.18), blurRadius: 26, offset: const Offset(0, 8)),
            ],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(_radius - 1),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: onTap,
                child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  _Frame(
                    key: _frame,
                    child: ready
                        ? _Stage(
                            controller: controller,
                            value: value,
                            controlsShown: _controlsShown || _screenReader,
                            onToggleControls: _toggleControls,
                            onTogglePlay: _togglePlay,
                            onScrub: _showControls,
                          )
                        : _Preview(loading: controller != null && !failed, failed: failed),
                  ),
                  _Caption(title: widget.title, note: widget.note, failed: failed),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// The video's box: 16:9 and as wide as the card - but never taller than
/// 60% of the screen, so a phone on its side still shows all of the video at
/// once (centred in the frame, with black either side). AspectRatio under a
/// height cap, not a LayoutBuilder: a screen may measure the card's
/// intrinsic height, which a LayoutBuilder cannot answer.
class _Frame extends StatelessWidget {
  const _Frame({super.key, required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.6),
        child: AspectRatio(
          key: const Key('escrow-explainer-preview'),
          aspectRatio: 16 / 9,
          child: ColoredBox(color: Colors.black, child: child),
        ),
      );
}

/// The words under the frame. After a failure the note gives way to what
/// went wrong: the frame keeps its picture and a retry button, and the card
/// is still the button.
class _Caption extends StatelessWidget {
  const _Caption({required this.title, required this.note, required this.failed});
  final String title;
  final String note;
  final bool failed;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('BEFORE YOU PAY',
              style: TextStyle(
                  color: BrokaColors.neonGreen, fontSize: 10.5, fontWeight: FontWeight.w800, letterSpacing: 1.2)),
          const SizedBox(height: 4),
          Text(title,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 16.5, fontWeight: FontWeight.w800)),
          const SizedBox(height: 3),
          if (failed)
            const Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Padding(
                padding: EdgeInsets.only(top: 2),
                child: Icon(Icons.cloud_off_rounded, size: 15, color: BrokaColors.warning),
              ),
              SizedBox(width: 6),
              Expanded(
                child: Text(kEscrowExplainerPlayFailed,
                    key: Key('escrow-explainer-failed'),
                    style: TextStyle(color: BrokaColors.textHigh, fontSize: 12.5, height: 1.4)),
              ),
            ])
          else
            Text(note, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.4)),
        ]),
      );
}

/// The round button in the middle of the frame: play, a spinner, retry, pause.
class _RoundButton extends StatelessWidget {
  const _RoundButton({super.key, required this.child, this.size = 64});
  final Widget child;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: Colors.black.withOpacity(0.5),
          border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.9), width: 1.6),
          boxShadow: [BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.45), blurRadius: 24, spreadRadius: 1)],
        ),
        child: child,
      );
}

/// Before the video is up: the picture, its scrim, the round button and the
/// length badge. `contain`, not `cover`: the captions are part of the video's
/// picture, and a crop would cut words off them.
class _Preview extends StatelessWidget {
  const _Preview({required this.loading, required this.failed});
  final bool loading;
  final bool failed;

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        const BrokaImage(kEscrowExplainerThumbnailUrl, fit: BoxFit.contain, placeholder: _Backdrop()),
        // A little weight at the foot, so the length badge reads on any frame.
        DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.center,
              end: Alignment.bottomCenter,
              colors: [Colors.black.withOpacity(loading || failed ? 0.3 : 0), Colors.black.withOpacity(0.42)],
            ),
          ),
        ),
        Center(
          child: loading
              ? const _RoundButton(
                  child: SizedBox(
                    width: 30,
                    height: 30,
                    child: CircularProgressIndicator(
                      key: Key('escrow-explainer-loading'),
                      strokeWidth: 3,
                      color: Colors.white,
                      semanticsLabel: 'Loading the video',
                    ),
                  ),
                )
              : failed
                  ? const _RoundButton(
                      key: Key('escrow-explainer-retry'),
                      child: Icon(Icons.refresh_rounded, color: Colors.white, size: 36),
                    )
                  : const _RoundButton(
                      key: Key('escrow-explainer-play'),
                      child: Icon(Icons.play_arrow_rounded, color: Colors.white, size: 44),
                    ),
        ),
        Positioned(
          right: 10,
          bottom: 10,
          child: Container(
            key: const Key('escrow-explainer-length'),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
            decoration: BoxDecoration(
              color: Colors.black.withOpacity(0.78),
              borderRadius: BorderRadius.circular(7),
              border: Border.all(color: Colors.white.withOpacity(0.18)),
            ),
            child: const Text(kEscrowExplainerLength,
                style: TextStyle(color: Colors.white, fontSize: 12, fontWeight: FontWeight.w700, letterSpacing: 0.4)),
          ),
        ),
      ]);
}

/// Behind the picture while it loads, and instead of it when it can't:
/// BROKA's violet, blue and cyan on the dark, with the shield the video is
/// about. The card is still a card, and still plays.
class _Backdrop extends StatelessWidget {
  const _Backdrop();

  @override
  Widget build(BuildContext context) => DecoratedBox(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: [
              BrokaColors.neonPurple.withOpacity(0.55),
              BrokaColors.bg,
              BrokaColors.neonCyan.withOpacity(0.35),
            ],
          ),
        ),
        child: Align(
          alignment: const Alignment(0, -0.55),
          child: Icon(Icons.shield_rounded, size: 52, color: Colors.white.withOpacity(0.14)),
        ),
      );
}

/// The video in the frame, at its own shape, and its controls over it. A tap
/// on the picture shows or hides the controls; while it plays they fade out
/// after a few seconds.
class _Stage extends StatelessWidget {
  const _Stage({
    required this.controller,
    required this.value,
    required this.controlsShown,
    required this.onToggleControls,
    required this.onTogglePlay,
    required this.onScrub,
  });

  final VideoPlayerController controller;
  final VideoPlayerValue value;
  final bool controlsShown;
  final VoidCallback onToggleControls;
  final VoidCallback onTogglePlay;
  final VoidCallback onScrub;

  @override
  Widget build(BuildContext context) => Stack(fit: StackFit.expand, children: [
        GestureDetector(
          key: const Key('escrow-explainer-stage'),
          behavior: HitTestBehavior.opaque,
          onTap: onToggleControls,
          child: Center(
            child: AspectRatio(aspectRatio: value.aspectRatio, child: VideoPlayer(controller)),
          ),
        ),
        _Controls(
          shown: controlsShown,
          value: value,
          controller: controller,
          onTogglePlay: onTogglePlay,
          onScrub: onScrub,
        ),
      ]);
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

  static const _time = TextStyle(
      color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600, fontFeatures: [FontFeature.tabularFigures()]);

  @override
  Widget build(BuildContext context) {
    final over = value.isCompleted;
    final label = over ? 'Replay' : (value.isPlaying ? 'Pause' : 'Play');
    return IgnorePointer(
      ignoring: !shown,
      child: AnimatedOpacity(
        opacity: shown ? 1 : 0,
        duration: const Duration(milliseconds: 200),
        child: Stack(fit: StackFit.expand, children: [
          // Shade at the foot for the time and the bar. It takes no taps: the
          // stage underneath does, to hide the controls.
          IgnorePointer(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  stops: const [0, 0.55, 1],
                  colors: [Colors.black.withOpacity(0.15), Colors.transparent, Colors.black.withOpacity(0.7)],
                ),
              ),
            ),
          ),
          Center(
            child: Semantics(
              button: true,
              label: label,
              excludeSemantics: true,
              onTap: onTogglePlay,
              child: GestureDetector(
                key: const Key('escrow-explainer-play-pause'),
                onTap: onTogglePlay,
                child: _RoundButton(
                  size: 58,
                  child: value.isBuffering && !over
                      ? const SizedBox(
                          width: 26,
                          height: 26,
                          child: CircularProgressIndicator(strokeWidth: 3, color: Colors.white),
                        )
                      : Icon(
                          over
                              ? Icons.replay_rounded
                              : (value.isPlaying ? Icons.pause_rounded : Icons.play_arrow_rounded),
                          color: Colors.white,
                          size: 36),
                ),
              ),
            ),
          ),
          Positioned(
            left: 12,
            right: 12,
            bottom: 2,
            child: Row(children: [
              Text(_mmss(value.position), key: const Key('escrow-explainer-position'), style: _time),
              const SizedBox(width: 10),
              Expanded(
                child: GestureDetector(
                  behavior: HitTestBehavior.translucent,
                  onTapDown: (_) => onScrub(),
                  child: VideoProgressIndicator(
                    controller,
                    allowScrubbing: true,
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    colors: const VideoProgressColors(
                      playedColor: BrokaColors.neonGreen,
                      bufferedColor: Colors.white30,
                      backgroundColor: Colors.white12,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Text(_mmss(value.duration), key: const Key('escrow-explainer-duration'), style: _time),
            ]),
          ),
        ]),
      ),
    );
  }
}
