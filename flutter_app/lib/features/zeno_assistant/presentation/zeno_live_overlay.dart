// Voice mode - talking to Zeno the way one talks to Siri.
//
// Full screen, over the typed conversation rather than instead of it: every
// spoken turn goes through the screen's own send path, so it is in the
// conversation when voice mode closes, and the keyboard is one tap back to
// typing. The session itself is ZenoVoiceController's - the same Deepgram
// session, transcript and state machine the floating voice card uses - so
// nothing about listening is written twice. This file only draws it:
//
//   it opens as a circle growing out of the microphone button;
//   the orb (zeno_orb.dart) shows what Zeno is doing, in a glow that follows
//   it, and the conversation is written over it as it happens: what the user
//   said, dimmer, then Zeno's reply, written out as the voice says it;
//   an action card shows what it is doing, or asks before a call;
//   Pause and End, each labelled, and "Tap to show keyboard" under them.
//
// Like the voice card, it can't outlive the tree that opened it: an open
// microphone behind a popped screen is exactly the failure brief §25 names.
//
// 2026-09-27: it is mounted once, above the Navigator, by Zeno's session
// (zeno_session_host.dart), so that opening a screen no longer ends the
// conversation: the view shrinks back into a pill that keeps listening
// ([expanded] false, the microphone still open) and grows out of it again.
//
// 2026-10-10: one voice mode for every Zeno conversation. The Buying Agent
// and a listing's questions used to open a compact card over the chat
// instead - the same microphone, looking like a different feature. They
// mount this with their own controller now, with [hints] of their own.
//
// 2026-10-14: the layout of a live voice conversation. Captions sit over the
// orb instead of under it and read as a conversation - the user's words
// above, Zeno's below, written as they are spoken ([captionProgress]) - with
// "Tap to interrupt" while Zeno talks; the lone round buttons became Pause
// (the microphone rests, the screen stays) and End, labelled. No telephone
// symbols: this is Zeno, not a call (BROKA's real calls are elsewhere).
//
// 2026-12-11: BROKA's own voice screen, calmer. BROKA's mark and name at the
// top left (Home's), a settings button - captions and Zeno's voice - and
// the minimise chevron at the top right; the soft halo orb in the middle,
// the conversation written over it; under it a status capsule ("Zeno is
// listening…") in place of the header's line; and Pause and End in one glass
// tray at the bottom. What may not move does not: the orb is placed from
// the stage's size alone, so a long transcript, an action card or a change
// of state never shifts or resizes it, and the tray is laid out the same in
// every state - Pause and Resume swap an icon and a word in the same circle.
// The level of the microphone redraws the orb only (_LiveOrb): the rest of
// the screen is rebuilt when what it shows changes, not ten times a second.
// When the day's voice requests are used ([voiceUsedUp]), it says when they
// renew and offers Text Mode, and Resume rests.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart' show SchedulerBinding;

import '../../../main.dart' show BrokaColors;
import '../../../services/api_service.dart';
import '../../../services/broka_tts.dart' show spokenSoFar;
import '../../../services/zeno_voice_controller.dart';
import '../../../theme/motion.dart';
import '../../../widgets/collapsing_screen_header.dart' show BrokaHeaderButton;
import '../../../widgets/constellation_background.dart';
import 'zeno_orb.dart';

class ZenoLiveOverlay extends StatefulWidget {
  const ZenoLiveOverlay({
    super.key,
    required this.controller,
    required this.child,
    required this.onClose,
    required this.onKeyboard,
    required this.onInterrupt,
    this.zenoSays,
    this.youSaid,
    this.captionProgress,
    this.thinking = false,
    this.actionCard,
    this.burst = 0,
    this.muted = false,
    this.onToggleMute,
    this.paused = false,
    this.onPause,
    this.onResume,
    this.expanded = true,
    this.origin = const Alignment(0.82, 0.9),
    this.onMinimize,
    this.hints = defaultHints,
    this.thinkingLabel = 'Zeno is thinking',
    this.voiceUsedUp = false,
  });

  /// What the assistant can be asked, a new one every few seconds while
  /// nothing has been said.
  static const defaultHints = [
    // Things people would really say, each one a thing Zeno does (search,
    // the Buying Agent, guides, navigation, calls) - "Open my inbox" taught
    // nobody what an assistant is for.
    '"Find me a clean iPhone 13 under 45k near Westlands"',
    '"What should I ask for my 2016 Vitz?"',
    '"Hunt down a PS5 and tell me when one drops"',
    '"Who sells the cheapest solar panels in Nakuru?"',
    '"Show me laptops a student can afford"',
    '"How do I get my store on the web?"',
    '"Why isn\'t my sofa selling?"',
    '"Call the seller of that fridge"',
    '"Is a 20k deposit on a car a scam?"',
    '"Take me to my deals"',
  ];

  /// What the status capsule says, from where the conversation is.
  static String statusLine(
    VoiceSessionState s, {
    required bool thinking,
    bool paused = false,
    bool voiceUsedUp = false,
    String thinkingLabel = 'Zeno is thinking',
  }) {
    if (voiceUsedUp) return 'Voice renews at midnight';
    if (paused) return 'Paused';
    // The Buying Agent's "Zeno is hunting" while it searches, not a
    // generic word for it.
    if (thinking) return '$thinkingLabel…';
    return switch (s) {
      VoiceSessionState.idle || VoiceSessionState.connecting => 'Zeno is waking up…',
      VoiceSessionState.reconnecting => 'Reconnecting…',
      VoiceSessionState.listening => 'Zeno is listening…',
      VoiceSessionState.processing || VoiceSessionState.readyToSend => 'Got it…',
      VoiceSessionState.sendingToZeno => '$thinkingLabel…',
      VoiceSessionState.speaking => 'Zeno is speaking…',
      VoiceSessionState.error => 'Voice stopped',
    };
  }

  final ZenoVoiceController controller;
  final Widget child;

  /// Zeno's latest reply in this session, if any.
  final String? zenoSays;

  /// What the user last said to Zeno - kept above Zeno's reply, dimmer, so
  /// the captions read as the exchange they are. Null leaves it out.
  final String? youSaid;

  /// How far through [zenoSays] the voice has got, 0..1 (BrokaTts's
  /// captionProgress): the reply is written out as it is spoken. Null, or a
  /// null value, shows the reply whole - muted, no audio, or already said.
  final ValueListenable<double?>? captionProgress;

  /// The screen is waiting on Zeno's reply.
  final bool thinking;

  /// What Zeno is doing, or asking to do.
  final Widget? actionCard;

  /// Goes up by one each time an action is taken - the orb's shockwave.
  final int burst;

  final bool muted;
  final VoidCallback? onToggleMute;

  /// Pause: the microphone is off and the view stays up (the owner closes
  /// the controller and says so with [paused]; the view would otherwise go
  /// away with the microphone). Without [onPause] there is no Pause button;
  /// without [onResume], Resume is there and rests.
  final bool paused;
  final VoidCallback? onPause;
  final VoidCallback? onResume;

  final VoidCallback onClose;

  /// "Tap to show keyboard": typing instead. Also what "Continue in Text
  /// Mode" does once the day's voice is used.
  final VoidCallback onKeyboard;

  /// Stop Zeno mid-sentence and listen.
  final VoidCallback onInterrupt;

  /// Whether the full view shows while the microphone is open. False is the
  /// session docked in its pill, still listening.
  final bool expanded;

  /// Where the view grows from and shrinks back into.
  final Alignment origin;

  /// The top right's chevron: keep Zeno on, out of the way. Without it the
  /// chevron closes, as [onClose] does.
  final VoidCallback? onMinimize;

  /// Examples of what to say, for whichever conversation this is.
  final List<String> hints;

  /// What Zeno is doing while it works on a reply - "Zeno is hunting" while
  /// the Buying Agent searches.
  final String thinkingLabel;

  /// Today's voice requests are used: [zenoSays] is the server's word on
  /// when they renew, and Text Mode is offered.
  final bool voiceUsedUp;

  @override
  State<ZenoLiveOverlay> createState() => _ZenoLiveOverlayState();
}

class _ZenoLiveOverlayState extends State<ZenoLiveOverlay> with SingleTickerProviderStateMixin {
  late final AnimationController _reveal =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 650));
  late final _revealCurve =
      CurvedAnimation(parent: _reveal, curve: Curves.easeOutCubic, reverseCurve: Curves.easeInCubic);

  @override
  void initState() {
    super.initState();
    widget.controller.addListener(_onController);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Here rather than initState: whether motion is reduced is a MediaQuery
    // lookup, which initState may not make.
    _onController();
  }

  @override
  void didUpdateWidget(ZenoLiveOverlay old) {
    super.didUpdateWidget(old);
    if (old.controller != widget.controller) {
      old.controller.removeListener(_onController);
      widget.controller.addListener(_onController);
    }
    if (old.expanded != widget.expanded || old.paused != widget.paused || old.controller != widget.controller) {
      _onController();
    }
  }

  bool _syncQueued = false;

  void _onController() {
    if (!mounted) return;
    // The microphone announces its close synchronously, before the owner's
    // `paused` has reached this widget; reading it now would hide the view
    // of a session that is only paused. Decide after the next frame.
    if (!(widget.controller.isOpen && widget.expanded)) {
      if (_syncQueued) return;
      _syncQueued = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _syncQueued = false;
        if (mounted) _syncReveal();
      });
      SchedulerBinding.instance.scheduleFrame();
      return;
    }
    _syncReveal();
  }

  void _syncReveal() {
    // A paused session has its microphone closed on purpose and keeps the
    // view: without this the view went away with the microphone.
    final open = (widget.controller.isOpen || widget.paused) && widget.expanded;
    if (!mounted) return;
    final still = BrokaMotion.reduced(context);
    if (open && _reveal.status != AnimationStatus.forward && _reveal.value < 1) {
      still ? _reveal.value = 1 : _reveal.forward();
    } else if (!open && _reveal.status != AnimationStatus.reverse && _reveal.value > 0) {
      still ? _reveal.value = 0 : _reveal.reverse();
    }
  }

  @override
  void dispose() {
    widget.controller.removeListener(_onController);
    // The microphone goes with the screen - see the file header.
    widget.controller.stopForDispose();
    _revealCurve.dispose();
    _reveal.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Stack(children: [
      widget.child,
      AnimatedBuilder(
        animation: _reveal,
        builder: (context, _) {
          if (_reveal.value == 0) return const SizedBox.shrink();
          return Positioned.fill(
            child: ClipPath(
              clipper: _RevealClipper(_revealCurve.value, widget.origin),
              child: _LiveView(overlay: widget),
            ),
          );
        },
      ),
    ]);
  }
}

/// A circle growing from [origin] until it covers the screen.
class _RevealClipper extends CustomClipper<Path> {
  _RevealClipper(this.t, this.origin);
  final double t;
  final Alignment origin;

  @override
  Path getClip(Size size) {
    final c = origin.alongSize(size);
    final far = [
      Offset.zero,
      Offset(size.width, 0),
      Offset(0, size.height),
      Offset(size.width, size.height),
    ].map((p) => (p - c).distance).reduce(math.max);
    return Path()..addOval(Rect.fromCircle(center: c, radius: 28 + (far - 28) * t));
  }

  @override
  bool shouldReclip(_RevealClipper old) => old.t != t || old.origin != origin;
}

/// What of the controller the screen shows, apart from the microphone's
/// level - which changes many times a second and moves the orb alone.
typedef _Heard = ({
  VoiceSessionState state,
  bool open,
  String text,
  String interim,
  String? error,
  String? reference,
  bool englishOnly,
});

class _LiveView extends StatefulWidget {
  const _LiveView({required this.overlay});

  final ZenoLiveOverlay overlay;

  @override
  State<_LiveView> createState() => _LiveViewState();
}

class _LiveViewState extends State<_LiveView> {
  /// Captions, from the settings. Per opening of voice mode: a user who
  /// wants only the orb turns them off and gets them back next time.
  bool _captions = true;
  bool _settings = false;

  ZenoLiveOverlay get overlay => widget.overlay;
  ZenoVoiceController get _c => overlay.controller;

  late _Heard _heard = _read();

  _Heard _read() => (
        state: _c.state,
        open: _c.isOpen,
        text: _c.transcript.text,
        interim: _c.interim,
        error: _c.errorMessage,
        reference: _c.errorReference,
        englishOnly: _c.languageUnsupported,
      );

  void _onController() {
    final now = _read();
    if (now != _heard && mounted) setState(() => _heard = now);
  }

  @override
  void initState() {
    super.initState();
    _c.addListener(_onController);
  }

  @override
  void didUpdateWidget(_LiveView old) {
    super.didUpdateWidget(old);
    if (!identical(old.overlay.controller, _c)) {
      old.overlay.controller.removeListener(_onController);
      _c.addListener(_onController);
      _heard = _read();
    }
  }

  @override
  void dispose() {
    _c.removeListener(_onController);
    super.dispose();
  }

  ZenoOrbMode _mode(VoiceSessionState s, {required bool paused, required bool thinking}) {
    if (paused) return ZenoOrbMode.waking;
    if (thinking) return ZenoOrbMode.thinking;
    return switch (s) {
      VoiceSessionState.idle ||
      VoiceSessionState.connecting ||
      VoiceSessionState.reconnecting =>
        ZenoOrbMode.waking,
      VoiceSessionState.listening ||
      VoiceSessionState.processing ||
      VoiceSessionState.readyToSend =>
        ZenoOrbMode.listening,
      VoiceSessionState.sendingToZeno => ZenoOrbMode.thinking,
      VoiceSessionState.speaking => ZenoOrbMode.speaking,
      VoiceSessionState.error => ZenoOrbMode.error,
    };
  }

  _Tone _tone(VoiceSessionState s, {required bool paused, required bool thinking, required bool usedUp}) {
    if (usedUp) return _Tone.rest;
    if (paused) return _Tone.paused;
    if (thinking) return _Tone.thinking;
    return switch (s) {
      VoiceSessionState.idle || VoiceSessionState.connecting || VoiceSessionState.reconnecting => _Tone.waiting,
      VoiceSessionState.listening || VoiceSessionState.processing || VoiceSessionState.readyToSend => _Tone.listening,
      VoiceSessionState.sendingToZeno => _Tone.thinking,
      VoiceSessionState.speaking => _Tone.speaking,
      VoiceSessionState.error => _Tone.error,
    };
  }

  @override
  Widget build(BuildContext context) {
    final h = _heard;
    final state = h.state;
    // Paused is the owner's word, but only while the microphone really is
    // closed: resuming opens it before the owner has said so, and the view
    // must not show "Paused" over a microphone that is already coming back.
    final paused = overlay.paused && !h.open;
    final usedUp = overlay.voiceUsedUp && !h.open;
    final heard = '${h.text} ${h.interim}'.trim();
    final thinking = overlay.thinking || state == VoiceSessionState.sendingToZeno;
    final still = BrokaMotion.reduced(context);
    return Material(
      type: MaterialType.transparency,
      // Home's sky, calmer, over solid night: the screen underneath is kept
      // (closing voice returns to it) but not read through the captions. A
      // calmed sky's backdrop is partly see-through, for screens that have
      // their own background; this one has none.
      child: ColoredBox(
        color: BrokaColors.bg,
        child: ConstellationBackground(
        animate: !still,
        intensity: 0.55,
        child: Stack(fit: StackFit.expand, children: [
          const IgnorePointer(child: RepaintBoundary(child: CustomPaint(painter: _DepthPainter()))),
          SafeArea(
            child: LayoutBuilder(builder: (context, box) {
              // Short screens and large text: smaller gaps and buttons, so
              // the stage gives up height before anything is pushed off.
              final compact = box.maxHeight < 640 || MediaQuery.textScalerOf(context).scale(10) > 11.5;
              return Column(children: [
                _Header(
                  compact: compact,
                  settingsOpen: _settings,
                  onSettings: () => setState(() => _settings = !_settings),
                  onClose: overlay.onMinimize ?? overlay.onClose,
                  minimizes: overlay.onMinimize != null,
                ),
                Expanded(
                  child: _stage(
                    state,
                    heard: heard,
                    thinking: thinking,
                    paused: paused,
                    usedUp: usedUp,
                    compact: compact,
                  ),
                ),
                SizedBox(height: compact ? 6 : 10),
                _Controls(
                  key: const Key('zeno-voice-controls'),
                  compact: compact,
                  paused: paused || usedUp,
                  canPause: overlay.onPause != null,
                  onPause: overlay.onPause ?? () {},
                  onResume: usedUp ? null : overlay.onResume,
                  onClose: overlay.onClose,
                ),
                SizedBox(height: compact ? 2 : 6),
                _KeyboardLink(onTap: overlay.onKeyboard),
                SizedBox(height: compact ? 4 : 10),
              ]);
            }),
          ),
          if (_settings) ...[
            Positioned.fill(
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => setState(() => _settings = false),
              ),
            ),
            Positioned(
              top: MediaQuery.paddingOf(context).top + 60,
              right: 12,
              child: _VoiceSettings(
                captions: _captions,
                muted: overlay.muted,
                onCaptions: (on) => setState(() => _captions = on),
                onSound: overlay.onToggleMute == null ? null : (_) => overlay.onToggleMute!(),
              ),
            ),
          ],
        ]),
        ),
      ),
    );
  }

  /// The orb with the conversation written over it, and the status under
  /// both.
  Widget _stage(
    VoiceSessionState state, {
    required String heard,
    required bool thinking,
    required bool paused,
    required bool usedUp,
    required bool compact,
  }) {
    final error = state == VoiceSessionState.error;
    final speaking = state == VoiceSessionState.speaking && !paused;
    final reply = overlay.zenoSays ?? '';
    final words = usedUp
        ? _Words.usedUp
        : _pickWords(
            state: state,
            heard: heard,
            youSaid: overlay.youSaid ?? '',
            zenoSays: reply,
            thinking: thinking,
            paused: paused,
          );
    // Errors, and voice used up for the day, say so with captions off.
    final showWords = _captions || words == _Words.error || words == _Words.usedUp;
    final mode = _mode(state, paused: paused || usedUp, thinking: thinking);
    final canSend = _c.hasSendableText && !thinking && !paused && !error && !usedUp;
    // Under the orb: the capsule, and a line for "Send now" or "Tap to
    // interrupt" that is there, empty, when neither is - so the band is
    // the same height in every state, and so is the orb's room above it.
    final band = Column(mainAxisSize: MainAxisSize.min, children: [
      _StatusCapsule(
        key: const Key('zeno-voice-status'),
        text: ZenoLiveOverlay.statusLine(state,
            thinking: thinking, paused: paused, voiceUsedUp: usedUp, thinkingLabel: overlay.thinkingLabel),
        tone: _tone(state, paused: paused, thinking: thinking, usedUp: usedUp),
      ),
      SizedBox(height: compact ? 2 : 6),
      SizedBox(
        height: compact ? 26 : 32,
        child: AnimatedSwitcher(
          duration: BrokaMotion.of(context, BrokaMotion.quick),
          child: canSend
              ? _SendNow(key: const ValueKey('send'), onTap: _c.submit, compact: compact)
              : speaking
                  ? const _TapHint(key: ValueKey('interrupt'), text: 'Tap to interrupt')
                  : const SizedBox(key: ValueKey('nohint')),
        ),
      ),
    ]);
    return GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: switch (state) {
        VoiceSessionState.speaking => overlay.onInterrupt,
        VoiceSessionState.error => _c.open,
        _ => null,
      },
      child: Column(children: [
        Expanded(child: LayoutBuilder(builder: (context, room) => _orbStage(
              room,
              words: words,
              showWords: showWords,
              mode: mode,
              heard: heard,
              reply: reply,
              speaking: speaking,
              paused: paused,
              usedUp: usedUp,
              compact: compact,
            ))),
        band,
      ]),
    );
  }

  Widget _orbStage(
    BoxConstraints room, {
    required _Words words,
    required bool showWords,
    required ZenoOrbMode mode,
    required String heard,
    required String reply,
    required bool speaking,
    required bool paused,
    required bool usedUp,
    required bool compact,
  }) {
    final orbRoom = room.maxHeight;
    // The orb's size and centre come from the stage alone - never from the
    // words, the card or the state - so it stays where it is.
    final size = math.min(room.maxWidth * 0.88, orbRoom * 0.92).clamp(math.min(120.0, orbRoom), 500.0).toDouble();
    final top = (orbRoom - size) / 2;
    final textWidth = math.min(room.maxWidth - 48, math.max(size * 1.08, 300.0));
    return Stack(children: [
      Positioned(
        key: const Key('zeno-voice-orb'),
        left: (room.maxWidth - size) / 2,
        top: top,
        width: size,
        height: size,
        child: IgnorePointer(
          child: _LiveOrb(
            controller: _c,
            mode: mode,
            burst: overlay.burst,
            size: size,
            dim: paused || usedUp,
            // Words over it: the waveform steps back, nothing moves.
            waveOpacity: showWords && words != _Words.hints ? 0.3 : 0.9,
          ),
        ),
      ),
      Positioned.fill(
        child: Column(children: [
          Expanded(
            child: Center(
              child: SizedBox(
                width: textWidth,
                child: showWords
                    ? _Transcript(
                        words: words,
                        heard: heard,
                        interim: _heard.interim,
                        youSaid: overlay.youSaid ?? '',
                        zenoSays: reply,
                        progress: overlay.captionProgress,
                        speaking: speaking,
                        error: _heard.error,
                        errorReference: _heard.reference,
                        hints: overlay.hints,
                        englishOnly: _heard.englishOnly,
                        compact: compact || room.maxWidth < 370,
                        onTextMode: overlay.onKeyboard,
                      )
                    : const SizedBox.shrink(),
              ),
            ),
          ),
          // Over the lower part of the orb rather than under it: a card
          // coming and going moves the words, never the orb.
          AnimatedSwitcher(
            duration: BrokaMotion.of(context, BrokaMotion.standard),
            child: overlay.actionCard == null
                ? const SizedBox(key: ValueKey('none'), height: 0, width: double.infinity)
                : ConstrainedBox(
                    key: const ValueKey('card'),
                    constraints: BoxConstraints(maxHeight: orbRoom * 0.62, maxWidth: 520),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(20, 4, 20, 4),
                      child: overlay.actionCard,
                    ),
                  ),
          ),
        ]),
      ),
    ]);
  }
}

/// The orb, redrawn with the microphone's level - and nothing else is.
class _LiveOrb extends StatelessWidget {
  const _LiveOrb({
    required this.controller,
    required this.mode,
    required this.burst,
    required this.size,
    required this.dim,
    required this.waveOpacity,
  });

  final ZenoVoiceController controller;
  final ZenoOrbMode mode;
  final int burst;
  final double size;
  final bool dim;
  final double waveOpacity;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
        animation: controller,
        builder: (_, __) => ZenoOrb(
          mode: mode,
          level: dim ? 0.0 : controller.level,
          burst: burst,
          size: size,
          halo: true,
          dim: dim,
          waveOpacity: waveOpacity,
        ),
      );
}

/// Depth behind the stage: a wash of Zeno's colours where the orb sits and
/// three long curves of light across the sky. Painted once - nothing in it
/// moves - on its own layer.
class _DepthPainter extends CustomPainter {
  const _DepthPainter();

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()
        ..shader = RadialGradient(
          center: const Alignment(0, -0.12),
          radius: 0.9,
          colors: [
            BrokaColors.neonPurple.withOpacity(0.12),
            BrokaColors.neonBlue.withOpacity(0.05),
            Colors.transparent,
          ],
          stops: const [0.0, 0.5, 1.0],
        ).createShader(rect),
    );
    final w = size.width, h = size.height;
    // Below the header and above the controls: across the sky, not through
    // BROKA's name or the buttons.
    final trails = [
      (from: Offset(-0.1 * w, 0.34 * h), via: Offset(0.5 * w, 0.2 * h), to: Offset(1.1 * w, 0.36 * h), color: BrokaColors.neonPurple),
      (from: Offset(-0.1 * w, 0.62 * h), via: Offset(0.5 * w, 0.76 * h), to: Offset(1.1 * w, 0.6 * h), color: BrokaColors.neonBlue),
    ];
    for (final t in trails) {
      final path = Path()
        ..moveTo(t.from.dx, t.from.dy)
        ..quadraticBezierTo(t.via.dx, t.via.dy, t.to.dx, t.to.dy);
      final bounds = Rect.fromPoints(t.from, t.to);
      canvas.drawPath(
        path,
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1.1
          ..shader = LinearGradient(colors: [
            Colors.transparent,
            t.color.withOpacity(0.16),
            t.color.withOpacity(0.06),
            Colors.transparent,
          ], stops: const [0.0, 0.4, 0.75, 1.0])
              .createShader(bounds),
      );
    }
  }

  @override
  bool shouldRepaint(_DepthPainter old) => false;
}

/// BROKA's mark and name on the left, as on Home; the voice settings and
/// the chevron that minimises - or, where there is nothing to minimise
/// into, closes - on the right.
class _Header extends StatelessWidget {
  const _Header({
    required this.compact,
    required this.settingsOpen,
    required this.onSettings,
    required this.onClose,
    required this.minimizes,
  });

  final bool compact;
  final bool settingsOpen;
  final VoidCallback onSettings;
  final VoidCallback onClose;
  final bool minimizes;

  @override
  Widget build(BuildContext context) {
    final mark = compact ? 32.0 : 36.0;
    return Padding(
      padding: EdgeInsets.fromLTRB(16, compact ? 6 : 10, 12, compact ? 2 : 6),
      child: Row(children: [
        // The same asset, corner and glow as Home's header and sign-in.
        Container(
          width: mark,
          height: mark,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(mark * 0.3),
            boxShadow: const [BrokaColors.glowGold],
          ),
          child: ClipRRect(
            borderRadius: BorderRadius.circular(mark * 0.3),
            child: Image.asset('assets/images/broka_icon.png', fit: BoxFit.cover),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              ShaderMask(
                shaderCallback: (b) =>
                    const LinearGradient(colors: [BrokaColors.gold, BrokaColors.neonBlue]).createShader(b),
                child: Text('BROKA',
                    maxLines: 1,
                    style: TextStyle(
                        color: Colors.white,
                        fontSize: compact ? 18 : 20,
                        height: 1.0,
                        fontWeight: FontWeight.w900,
                        letterSpacing: 2.0)),
              ),
              const SizedBox(height: 3),
              const Text('INTELLIGENT COMMERCE',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                      color: BrokaColors.textMid,
                      fontSize: 7.5,
                      height: 1.2,
                      fontWeight: FontWeight.w600,
                      letterSpacing: 2.2)),
            ],
          ),
        ),
        const SizedBox(width: 8),
        BrokaHeaderButton(
          key: const Key('zeno-voice-settings-button'),
          icon: Icons.tune_rounded,
          active: settingsOpen,
          tooltip: 'Voice settings',
          onTap: onSettings,
        ),
        const SizedBox(width: 8),
        Semantics(
          hint: minimizes ? 'Zeno keeps listening, in a pill over the screen' : 'Back to the conversation',
          child: BrokaHeaderButton(
            key: const Key('zeno-voice-minimize'),
            icon: Icons.keyboard_arrow_down_rounded,
            tooltip: minimizes ? 'Minimize Zeno' : 'Close voice',
            onTap: onClose,
          ),
        ),
      ]),
    );
  }
}

/// Captions, and Zeno's voice: the two settings voice mode has, in a small
/// card under the settings button.
class _VoiceSettings extends StatelessWidget {
  const _VoiceSettings({
    required this.captions,
    required this.muted,
    required this.onCaptions,
    required this.onSound,
  });

  final bool captions;
  final bool muted;
  final ValueChanged<bool> onCaptions;
  final ValueChanged<bool>? onSound;

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('zeno-voice-settings'),
        width: 268,
        padding: const EdgeInsets.fromLTRB(14, 12, 8, 6),
        decoration: BoxDecoration(
          color: const Color(0xF20B1022),
          borderRadius: BorderRadius.circular(18),
          border: Border.all(color: BrokaColors.neonPurple.withOpacity(0.4)),
          boxShadow: [
            BoxShadow(color: Colors.black.withOpacity(0.45), blurRadius: 24, offset: const Offset(0, 8)),
            BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.16), blurRadius: 18),
          ],
        ),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('VOICE SETTINGS',
              style: TextStyle(color: BrokaColors.textMid, fontSize: 10.5, fontWeight: FontWeight.w800, letterSpacing: 1.4)),
          const SizedBox(height: 4),
          _SettingRow(
            key: const Key('zeno-voice-captions-switch'),
            icon: captions ? Icons.subtitles_rounded : Icons.subtitles_off_rounded,
            title: 'Captions',
            subtitle: 'Show what you and Zeno say',
            value: captions,
            onChanged: onCaptions,
          ),
          _SettingRow(
            key: const Key('zeno-voice-sound-switch'),
            icon: muted ? Icons.volume_off_rounded : Icons.volume_up_rounded,
            title: "Zeno's voice",
            subtitle: 'Read replies aloud',
            value: !muted,
            onChanged: onSound,
          ),
        ]),
      );
}

class _SettingRow extends StatelessWidget {
  const _SettingRow({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => MergeSemantics(
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Row(children: [
            Icon(icon, size: 19, color: value ? BrokaColors.neonCyan : BrokaColors.textMid),
            const SizedBox(width: 10),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                Text(title,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14, fontWeight: FontWeight.w700)),
                Text(subtitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5, height: 1.25)),
              ]),
            ),
            Switch(
              value: value,
              onChanged: onChanged,
              activeColor: Colors.white,
              activeTrackColor: BrokaColors.neonPurple,
              inactiveThumbColor: BrokaColors.textMid,
              inactiveTrackColor: BrokaColors.bgCard,
            ),
          ]),
        ),
      );
}

/// What the stage shows in words. One enum so the stage and the transcript
/// agree on which it is.
enum _Words { error, usedUp, paused, you, thinking, exchange, hints }

/// Which of the above the stage is showing, from where the conversation is.
_Words _pickWords({
  required VoiceSessionState state,
  required String heard,
  required String youSaid,
  required String zenoSays,
  required bool thinking,
  required bool paused,
}) {
  if (state == VoiceSessionState.error) return _Words.error;
  if (paused) return _Words.paused;
  // Zeno speaking: its words, whatever the microphone makes of the room.
  if (state == VoiceSessionState.speaking && zenoSays.isNotEmpty) return _Words.exchange;
  // The user is talking (or has words waiting to be sent).
  if (heard.isNotEmpty) return _Words.you;
  // What Zeno last said stays up, dimmer, until the user speaks again.
  if (!thinking && zenoSays.isNotEmpty && state != VoiceSessionState.connecting) return _Words.exchange;
  if (thinking) return _Words.thinking;
  return _Words.hints;
}

/// The conversation, over the orb.
class _Transcript extends StatelessWidget {
  const _Transcript({
    required this.words,
    required this.heard,
    required this.interim,
    required this.youSaid,
    required this.zenoSays,
    required this.progress,
    required this.speaking,
    required this.error,
    required this.errorReference,
    required this.hints,
    required this.englishOnly,
    required this.compact,
    required this.onTextMode,
  });

  final _Words words;
  final String heard;
  final String interim;
  final String youSaid;
  final String zenoSays;
  final ValueListenable<double?>? progress;
  final bool speaking;
  final String? error;
  final String? errorReference;
  final List<String> hints;
  final bool englishOnly;
  final bool compact;
  final VoidCallback onTextMode;

  /// Legible over the orb's glow, whatever is behind a letter.
  static const lift = [Shadow(color: Color(0xE603040A), blurRadius: 16), Shadow(color: Color(0xB303040A), blurRadius: 4)];

  double get _big => compact ? 22 : 25;

  TextStyle get _primary =>
      TextStyle(color: Colors.white, fontSize: _big, fontWeight: FontWeight.w700, height: 1.3, shadows: lift);

  @override
  Widget build(BuildContext context) {
    final Widget child;
    switch (words) {
      case _Words.error:
        child = Column(key: const ValueKey('error'), mainAxisSize: MainAxisSize.min, children: [
          Text(error ?? "Voice isn't available right now.",
              textAlign: TextAlign.center,
              style: const TextStyle(color: BrokaColors.textHigh, fontSize: 17.5, height: 1.4, shadows: lift)),
          if (errorReference != null) ...[
            const SizedBox(height: 6),
            Text(errorReference!,
                textAlign: TextAlign.center,
                style: const TextStyle(color: BrokaColors.textMid, fontSize: 11, shadows: lift)),
          ],
          const SizedBox(height: 8),
          const Text('Tap Zeno to try again',
              style: TextStyle(color: BrokaColors.neonCyan, fontSize: 13, fontWeight: FontWeight.w600, shadows: lift)),
        ]);
      case _Words.usedUp:
        child = Column(key: const ValueKey('usedUp'), mainAxisSize: MainAxisSize.min, children: [
          Text(zenoSays.isNotEmpty ? zenoSays : "You've used today's voice requests. They renew at midnight.",
              textAlign: TextAlign.center,
              style: TextStyle(
                  color: BrokaColors.textHigh, fontSize: compact ? 16.5 : 18, height: 1.42, shadows: lift)),
          const SizedBox(height: 18),
          _TextModeButton(onTap: onTextMode),
        ]);
      case _Words.paused:
        child = Column(key: const ValueKey('paused'), mainAxisSize: MainAxisSize.min, children: [
          Text('Paused', textAlign: TextAlign.center, style: _primary),
          const SizedBox(height: 6),
          const Text("Zeno isn't listening. Tap Resume when you're ready.",
              textAlign: TextAlign.center,
              style: TextStyle(color: BrokaColors.textMid, fontSize: 14, height: 1.4, shadows: lift)),
        ]);
      case _Words.you:
        // The words as they are heard, the still-being-revised tail lighter.
        child = _Line(key: const ValueKey('you'), text: heard, interim: interim, style: _primary);
      case _Words.thinking:
        // The capsule under the orb says Zeno is thinking; up here, what it
        // is thinking about.
        child = youSaid.isEmpty
            ? const SizedBox.shrink(key: ValueKey('thinking'))
            : Text(youSaid,
                key: const ValueKey('thinking'),
                maxLines: 6,
                overflow: TextOverflow.ellipsis,
                style: _primary);
      case _Words.hints:
        child = _Hints(key: const ValueKey('hints'), examples: hints, englishOnly: englishOnly, big: _big);
      case _Words.exchange:
        child = Column(
          key: ValueKey('exchange:$zenoSays'),
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (youSaid.isNotEmpty) ...[_you(youSaid), const SizedBox(height: 14)],
            _ZenoWords(text: zenoSays, progress: speaking ? progress : null, dim: !speaking, size: _big),
          ],
        );
    }
    final centered = words == _Words.error || words == _Words.paused || words == _Words.usedUp;
    return AnimatedSwitcher(
      duration: BrokaMotion.of(context, const Duration(milliseconds: 320)),
      transitionBuilder: (c, a) => FadeTransition(
        opacity: a,
        child: SlideTransition(
          position: Tween(begin: const Offset(0, 0.04), end: Offset.zero).animate(a),
          child: c,
        ),
      ),
      layoutBuilder: (current, previous) => Stack(
          alignment: centered ? Alignment.center : Alignment.centerLeft,
          children: [...previous, if (current != null) current]),
      child: Align(
        key: ValueKey('${words.name}:${zenoSays.hashCode}:${youSaid.hashCode}'),
        alignment: centered ? Alignment.center : Alignment.centerLeft,
        // A reply longer than the room scrolls rather than being cut off.
        child: SingleChildScrollView(child: child),
      ),
    );
  }

  /// What the user said: the quieter half of the exchange.
  Widget _you(String text) => Text(text,
      maxLines: 3,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(
        color: BrokaColors.textMid.withOpacity(0.95),
        fontSize: compact ? 15.5 : 17,
        height: 1.35,
        fontWeight: FontWeight.w600,
        shadows: lift,
      ));
}

/// A line of what is being said, the still-being-revised end of it lighter.
class _Line extends StatelessWidget {
  const _Line({super.key, required this.text, required this.interim, required this.style});

  final String text;
  final String interim;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final settled = interim.isNotEmpty && text.endsWith(interim)
        ? text.substring(0, text.length - interim.length)
        : text;
    return Text.rich(
      TextSpan(children: [
        TextSpan(text: settled, style: style),
        if (settled != text) TextSpan(text: interim, style: style.copyWith(color: style.color!.withOpacity(0.55))),
      ]),
      maxLines: 8,
      overflow: TextOverflow.ellipsis,
    );
  }
}

/// Zeno's words, written out as they are spoken. Laid out whole from the
/// start with the words still to come drawn clear, so the text never
/// re-wraps under the reader's eye as it grows.
class _ZenoWords extends StatelessWidget {
  const _ZenoWords({required this.text, required this.progress, required this.dim, required this.size});

  final String text;
  final ValueListenable<double?>? progress;
  final bool dim;
  final double size;

  @override
  Widget build(BuildContext context) {
    final base = TextStyle(
      color: BrokaColors.textHigh.withOpacity(dim ? 0.72 : 1),
      fontSize: size,
      height: 1.32,
      fontWeight: FontWeight.w600,
      shadows: _Transcript.lift,
    );
    Widget written(double? through) {
      final shown = through == null ? text : spokenSoFar(text, through);
      return Text.rich(TextSpan(children: [
        TextSpan(text: shown, style: base),
        if (shown.length < text.length)
          TextSpan(text: text.substring(shown.length), style: base.copyWith(color: Colors.transparent, shadows: const [])),
      ]));
    }

    final p = progress;
    if (p == null) return written(null);
    return ValueListenableBuilder<double?>(valueListenable: p, builder: (_, through, __) => written(through));
  }
}

/// Nothing said yet: Zeno greets the user - a line in white and one in
/// Zeno's violet-to-blue - and shows what can be said to it, a new example
/// every few seconds.
class _Hints extends StatefulWidget {
  const _Hints({super.key, required this.examples, required this.englishOnly, required this.big});

  final List<String> examples;
  final bool englishOnly;
  final double big;

  @override
  State<_Hints> createState() => _HintsState();
}

class _HintsState extends State<_Hints> {
  Timer? _timer;
  int _i = 0;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(milliseconds: 2800), (_) {
      if (mounted && widget.examples.isNotEmpty) setState(() => _i = (_i + 1) % widget.examples.length);
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  static String get _hello {
    final name = ApiService.currentUserName?.trim() ?? '';
    final first = name.isEmpty ? '' : name.split(RegExp(r'\s+')).first;
    return first.isEmpty ? "I'm listening." : "Hi $first, I'm listening.";
  }

  @override
  Widget build(BuildContext context) {
    final examples = widget.examples;
    final example = examples.isEmpty ? '' : examples[_i % examples.length];
    final big = widget.big;
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
      Text(_hello,
          style: TextStyle(
              color: Colors.white, fontSize: big, fontWeight: FontWeight.w700, height: 1.3, shadows: _Transcript.lift)),
      ShaderMask(
        blendMode: BlendMode.srcIn,
        shaderCallback: (b) =>
            const LinearGradient(colors: [Color(0xFFB79CFF), Color(0xFF7FA8FF)]).createShader(b),
        child: Text('What can I do for you?',
            style: TextStyle(color: Colors.white, fontSize: big, fontWeight: FontWeight.w700, height: 1.3)),
      ),
      SizedBox(height: big * 0.8),
      const Text('Try saying',
          style: TextStyle(
              color: BrokaColors.textMid,
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.8,
              shadows: _Transcript.lift)),
      const SizedBox(height: 4),
      AnimatedSwitcher(
        duration: BrokaMotion.of(context, const Duration(milliseconds: 420)),
        layoutBuilder: (current, previous) =>
            Stack(alignment: Alignment.topLeft, children: [...previous, if (current != null) current]),
        transitionBuilder: (c, a) => FadeTransition(opacity: a, child: c),
        child: Text(example,
            key: ValueKey(example),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
                color: BrokaColors.textHigh.withOpacity(0.9),
                fontSize: big * 0.66,
                height: 1.35,
                fontWeight: FontWeight.w600,
                shadows: _Transcript.lift)),
      ),
      if (widget.englishOnly) ...[
        const SizedBox(height: 6),
        const Text('Voice is listening in English for your language',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: BrokaColors.textMid, fontSize: 11.5, shadows: _Transcript.lift)),
      ],
    ]);
  }
}

/// "Continue in Text Mode": the day's voice is used, typing never is.
class _TextModeButton extends StatelessWidget {
  const _TextModeButton({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('zeno-voice-text-mode'),
            onTap: onTap,
            borderRadius: BorderRadius.circular(24),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(24),
                gradient: const LinearGradient(colors: [BrokaColors.neonPurple, BrokaColors.neonBlue]),
                boxShadow: [BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.35), blurRadius: 18)],
              ),
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.chat_bubble_rounded, size: 17, color: Colors.white),
                SizedBox(width: 8),
                Flexible(
                  child: Text('Continue in Text Mode',
                      textAlign: TextAlign.center,
                      style: TextStyle(color: Colors.white, fontSize: 14.5, fontWeight: FontWeight.w800)),
                ),
              ]),
            ),
          ),
        ),
      );
}

/// How the status capsule's dot and indicator read.
enum _Tone { waiting, listening, thinking, speaking, paused, rest, error }

/// What Zeno is doing, in a small glass capsule under the orb: a lit dot,
/// the words, and while Zeno is at work a few points of light moving.
class _StatusCapsule extends StatefulWidget {
  const _StatusCapsule({super.key, required this.text, required this.tone});

  final String text;
  final _Tone tone;

  @override
  State<_StatusCapsule> createState() => _StatusCapsuleState();
}

class _StatusCapsuleState extends State<_StatusCapsule> with SingleTickerProviderStateMixin {
  late final AnimationController _t =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 1400));

  bool get _live => switch (widget.tone) {
        _Tone.listening || _Tone.thinking || _Tone.speaking || _Tone.waiting => true,
        _ => false,
      };

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(_StatusCapsule old) {
    super.didUpdateWidget(old);
    _sync();
  }

  void _sync() {
    if (_live && !BrokaMotion.reduced(context)) {
      if (!_t.isAnimating) _t.repeat();
    } else if (_t.isAnimating) {
      _t.stop();
    }
  }

  @override
  void dispose() {
    _t.dispose();
    super.dispose();
  }

  Color get _dot => switch (widget.tone) {
        _Tone.listening => BrokaColors.neonGreen,
        _Tone.thinking => BrokaColors.neonPurple,
        _Tone.speaking => BrokaColors.neonCyan,
        _Tone.waiting => BrokaColors.warning,
        _Tone.paused => BrokaColors.textMid,
        _Tone.rest => BrokaColors.neonPurple,
        _Tone.error => BrokaColors.danger,
      };

  @override
  Widget build(BuildContext context) {
    final dot = _dot;
    return Semantics(
      liveRegion: true,
      label: widget.text,
      excludeSemantics: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 8, 14, 8),
        decoration: BoxDecoration(
          color: const Color(0xB30B1022),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: BrokaColors.neonPurple.withOpacity(0.32)),
          boxShadow: [BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.12), blurRadius: 14)],
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: dot,
              boxShadow: [BoxShadow(color: dot.withOpacity(0.75), blurRadius: 7)],
            ),
          ),
          const SizedBox(width: 9),
          Flexible(
            child: AnimatedSwitcher(
              duration: BrokaMotion.of(context, BrokaMotion.quick),
              layoutBuilder: (current, previous) =>
                  Stack(alignment: Alignment.center, children: [...previous, if (current != null) current]),
              child: Text(widget.text,
                  key: ValueKey(widget.text),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                      color: BrokaColors.textHigh, fontSize: 13, fontWeight: FontWeight.w600, letterSpacing: 0.3)),
            ),
          ),
          if (_live) ...[
            const SizedBox(width: 10),
            RepaintBoundary(
              child: SizedBox(
                width: 26,
                height: 10,
                child: CustomPaint(painter: _PulsePainter(_t, thinking: widget.tone == _Tone.thinking)),
              ),
            ),
          ],
        ]),
      ),
    );
  }
}

/// Three points of light in Zeno's colours, rising one after another.
class _PulsePainter extends CustomPainter {
  _PulsePainter(this.a, {required this.thinking}) : super(repaint: a);

  final Animation<double> a;
  final bool thinking;

  @override
  void paint(Canvas canvas, Size size) {
    const colors = [BrokaColors.neonPurple, BrokaColors.neonBlue, BrokaColors.neonCyan];
    for (var i = 0; i < 3; i++) {
      final p = (a.value + (thinking ? i / 3 : i / 6)) % 1.0;
      final lift = math.sin(p * math.pi);
      final c = Offset(size.width * (i + 0.5) / 3, size.height / 2);
      canvas.drawCircle(c, 2 + 1.2 * lift, Paint()..color = colors[i].withOpacity(0.35 + 0.65 * lift));
    }
  }

  @override
  bool shouldRepaint(_PulsePainter old) => old.a != a || old.thinking != thinking;
}

/// "Tap to interrupt", under the capsule while Zeno talks.
class _TapHint extends StatelessWidget {
  const _TapHint({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Center(
        child: Text(text,
            style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, letterSpacing: 0.5)),
      );
}

/// What the words waiting to be sent can do, for the moment before they go
/// by themselves (the controller sends a finished utterance after a beat).
class _SendNow extends StatelessWidget {
  const _SendNow({super.key, required this.onTap, this.compact = false});

  final VoidCallback onTap;
  final bool compact;

  @override
  Widget build(BuildContext context) => Center(
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: onTap,
            borderRadius: BorderRadius.circular(16),
            child: Container(
              padding: EdgeInsets.symmetric(horizontal: 12, vertical: compact ? 2 : 5),
              decoration: BoxDecoration(
                color: BrokaColors.bgCard.withOpacity(0.8),
                borderRadius: BorderRadius.circular(16),
                border: Border.all(color: BrokaColors.neonBlue.withOpacity(0.45)),
              ),
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.arrow_upward_rounded, size: 15, color: BrokaColors.neonCyan),
                SizedBox(width: 6),
                Text('Send now',
                    style: TextStyle(color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w700)),
              ]),
            ),
          ),
        ),
      );
}

/// Pause and End, each with its word under it, in one glass tray. Pause
/// rests the microphone and keeps the screen; End closes voice mode. The
/// tray, and each circle in it, is the same size and in the same place in
/// every state: Pause and Resume swap an icon and a word. Neither is a
/// telephone's.
class _Controls extends StatelessWidget {
  const _Controls({
    super.key,
    required this.compact,
    required this.paused,
    required this.canPause,
    required this.onPause,
    required this.onResume,
    required this.onClose,
  });

  final bool compact;
  final bool paused;
  final bool canPause;
  final VoidCallback onPause;

  /// Null: Resume rests (the day's voice is used).
  final VoidCallback? onResume;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final circle = compact ? 54.0 : 60.0;
    final end = _Control(
      key: const Key('zeno-voice-end'),
      circle: circle,
      icon: Icons.close_rounded,
      label: 'End',
      tooltip: 'End voice',
      danger: true,
      onTap: onClose,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 20),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        // A hairline of Zeno's violet to blue round the tray.
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(30),
            gradient: LinearGradient(colors: [
              BrokaColors.neonPurple.withOpacity(0.75),
              BrokaColors.neonBlue.withOpacity(0.55),
              BrokaColors.neonCyan.withOpacity(0.35),
            ]),
            boxShadow: [BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.16), blurRadius: 22)],
          ),
          child: Container(
            margin: const EdgeInsets.all(1),
            padding: EdgeInsets.symmetric(vertical: compact ? 8 : 12),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(29),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xF2131A33), Color(0xF20A0F20)],
              ),
            ),
            child: Row(children: [
              if (canPause) ...[
                Expanded(
                  child: Center(
                    child: _Control(
                      key: const Key('zeno-voice-pause'),
                      circle: circle,
                      icon: paused ? Icons.play_arrow_rounded : Icons.pause_rounded,
                      label: paused ? 'Resume' : 'Pause',
                      tooltip: paused ? 'Resume listening' : 'Pause voice',
                      lit: paused && onResume != null,
                      onTap: paused ? onResume : onPause,
                    ),
                  ),
                ),
                Container(
                  width: 1,
                  height: circle * 0.8,
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Colors.transparent,
                        BrokaColors.neonPurple.withOpacity(0.5),
                        Colors.transparent,
                      ],
                    ),
                  ),
                ),
                Expanded(child: Center(child: end)),
              ] else
                Expanded(child: Center(child: end)),
            ]),
          ),
        ),
      ),
    );
  }
}

class _Control extends StatelessWidget {
  const _Control({
    super.key,
    required this.circle,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.lit = false,
    this.danger = false,
  });

  final double circle;
  final IconData icon;
  final String label;
  final String tooltip;

  /// Null: resting, drawn faint.
  final VoidCallback? onTap;

  /// The brand gradient, for the button that carries on (Resume).
  final bool lit;

  /// The warm edge of the one that ends something.
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final edge = danger ? BrokaColors.danger.withOpacity(0.65) : BrokaColors.neonPurple.withOpacity(0.45);
    // A width of its own, not its word's: "Resume" is longer than "Pause",
    // and the control must not grow or shift when one becomes the other.
    return Opacity(
      opacity: onTap == null ? 0.4 : 1,
      child: SizedBox(
        width: circle + 40,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
        Tooltip(
          message: tooltip,
          child: Semantics(
            button: true,
            enabled: onTap != null,
            label: label,
            child: GestureDetector(
              onTap: onTap,
              behavior: HitTestBehavior.opaque,
              child: AnimatedContainer(
                duration: BrokaMotion.of(context, BrokaMotion.quick),
                width: circle,
                height: circle,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: lit ? null : (danger ? BrokaColors.danger.withOpacity(0.12) : BrokaColors.bgCard.withOpacity(0.85)),
                  gradient: lit
                      ? const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                        )
                      : null,
                  border: lit ? null : Border.all(color: edge, width: 1.2),
                  boxShadow: [
                    BoxShadow(
                      color: (lit ? BrokaColors.neonBlue : (danger ? BrokaColors.danger : BrokaColors.neonPurple))
                          .withOpacity(lit ? 0.45 : 0.16),
                      blurRadius: lit ? 20 : 12,
                    ),
                  ],
                ),
                child: Icon(icon, color: danger ? const Color(0xFFFF8A9A) : BrokaColors.textHigh, size: circle * 0.46),
              ),
            ),
          ),
        ),
        const SizedBox(height: 6),
        Text(label,
            maxLines: 1,
            softWrap: false,
            overflow: TextOverflow.fade,
            textAlign: TextAlign.center,
            style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13.5, fontWeight: FontWeight.w600)),
        ]),
      ),
    );
  }
}

/// "Tap to show keyboard": the conversation goes on typed.
class _KeyboardLink extends StatelessWidget {
  const _KeyboardLink({required this.onTap});

  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Tooltip(
        message: 'Type instead',
        child: InkWell(
          key: const Key('zeno-voice-keyboard'),
          onTap: onTap,
          borderRadius: BorderRadius.circular(16),
          child: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.keyboard_rounded, size: 18, color: BrokaColors.textMid),
              SizedBox(width: 7),
              Flexible(
                child: Text('Tap to show keyboard',
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(color: BrokaColors.textMid, fontSize: 13, letterSpacing: 0.3)),
              ),
            ]),
          ),
        ),
      );
}
