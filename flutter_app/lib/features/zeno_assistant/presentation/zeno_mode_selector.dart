// The floating orb's question: voice, or text? (2026-12-11)
//
// A tap on Zeno's orb (zeno_launcher.dart) used to open voice mode at once,
// and typing to Zeno was a long press nobody found. Now the tap asks, in a
// card over the screen that is open - not a route: nothing is pushed, and
// the screen underneath stays as it was.
//
//   Voice Mode   the full-screen voice view, grown out of the orb; with how
//                many of the day's voice requests are left (GET /premium/me)
//   Text Mode    Zeno's conversation in a panel over this screen
//                (zeno_text_chat.dart) - no microphone
//   Cancel       nothing
//
// When the day's voice requests are used, Voice Mode says when they renew
// and does not open a microphone that could only be refused; Text Mode is
// always there.
import 'package:flutter/material.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../premium/data/premium_repository.dart';
import '../../premium/domain/premium.dart';
import '../zeno_screen_help.dart';
import '../zeno_session.dart';
import 'zeno_back_guard.dart';

class ZenoModeSelector extends StatefulWidget {
  const ZenoModeSelector({
    super.key,
    required this.session,
    required this.onVoice,
    required this.onText,
    required this.onCancel,
    this.from = Alignment.bottomRight,
    this.loadStatus,
  });

  final ZenoSession session;
  final VoidCallback onVoice;
  final VoidCallback onText;
  final VoidCallback onCancel;

  /// The orb's side: the card grows from there.
  final Alignment from;

  /// Where the user's voice allowance stands. Null: GET /premium/me.
  final Future<Result<PremiumStatus>> Function()? loadStatus;

  /// "8 of 10 left today", or null when there is nothing to say: voice is
  /// not counted (premium off) or the numbers could not be read. [usedUp]
  /// is whether they are all spent; [left] and [allowance] draw the meter.
  ///
  /// Only a daily allowance (`per: day`) is said to renew at midnight. A
  /// server from before 2026-12-11 counts a free account's voice as three
  /// tries for good, and the card said "renews at midnight" over them -
  /// true of neither.
  static ({String text, bool usedUp, bool daily, int left, int allowance})? voiceUsage(PremiumStatus status, {DateTime? now}) {
    if (!status.enabled) return null;
    final voice = status.usage[PremiumFeature.voice];
    if (voice == null || voice.allowance <= 0) return null;
    final daily = voice.per == 'day';
    final renews = voice.renewsAt;
    // Read just before midnight and shown just after: a new day's are there.
    final renewed = daily && renews != null && !(now ?? DateTime.now()).isBefore(renews);
    final left = (renewed ? voice.allowance : voice.left).clamp(0, voice.allowance);
    final String text;
    if (left <= 0) {
      text = daily ? 'Used for today · renews at midnight' : 'Free voice requests used';
    } else {
      text = daily ? '$left of ${voice.allowance} left today' : '$left of ${voice.allowance} left';
    }
    return (text: text, usedUp: left <= 0, daily: daily, left: left, allowance: voice.allowance);
  }

  @override
  State<ZenoModeSelector> createState() => _ZenoModeSelectorState();
}

class _ZenoModeSelectorState extends State<ZenoModeSelector> with SingleTickerProviderStateMixin {
  late final AnimationController _in =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 280));
  late final _curve = CurvedAnimation(parent: _in, curve: BrokaMotion.enter);

  ({String text, bool usedUp, bool daily, int left, int allowance})? _usage;

  /// Voice Mode was tapped with the day's requests used.
  bool _toldUsedUp = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (BrokaMotion.reduced(context)) {
      _in.value = 1;
    } else if (_in.value == 0 && !_in.isAnimating) {
      _in.forward();
    }
  }

  Future<void> _load() async {
    final result = await (widget.loadStatus ?? premiumRepository.me)();
    if (!mounted) return;
    if (result case Success(:final data)) {
      setState(() => _usage = ZenoModeSelector.voiceUsage(data));
    }
  }

  @override
  void dispose() {
    _curve.dispose();
    _in.dispose();
    super.dispose();
  }

  void _voice() {
    if (_usage?.usedUp ?? false) {
      // Not a microphone that could only be refused: say why, and keep
      // Text Mode a tap away.
      setState(() => _toldUsedUp = true);
      return;
    }
    widget.onVoice();
  }

  @override
  Widget build(BuildContext context) {
    final usedUp = _usage?.usedUp ?? false;
    return ZenoBackGuard(
      session: widget.session,
      active: true,
      onBack: widget.onCancel,
      child: Stack(children: [
        Positioned.fill(
          child: FadeTransition(
            opacity: _curve,
            child: GestureDetector(
              key: const Key('zeno-mode-scrim'),
              behavior: HitTestBehavior.opaque,
              onTap: widget.onCancel,
              child: const ColoredBox(color: Color(0xA603040A)),
            ),
          ),
        ),
        Align(
          alignment: Alignment.bottomCenter,
          child: SafeArea(
            top: false,
            minimum: const EdgeInsets.fromLTRB(12, 0, 12, 14),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: FadeTransition(
                opacity: _curve,
                child: ScaleTransition(
                  scale: Tween(begin: 0.86, end: 1.0).animate(_curve),
                  alignment: Alignment(widget.from.x.clamp(-1.0, 1.0), 1),
                  child: _card(usedUp),
                ),
              ),
            ),
          ),
        ),
      ]),
    );
  }

  Widget _card(bool usedUp) => Material(
        key: const Key('zeno-mode-selector'),
        type: MaterialType.transparency,
        child: DecoratedBox(
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(28),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                BrokaColors.neonPurple.withOpacity(0.7),
                BrokaColors.neonBlue.withOpacity(0.45),
                BrokaColors.neonCyan.withOpacity(0.25),
              ],
            ),
            boxShadow: [
              BoxShadow(color: Colors.black.withOpacity(0.5), blurRadius: 32, offset: const Offset(0, 14)),
              BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.22), blurRadius: 30),
            ],
          ),
          child: Container(
            margin: const EdgeInsets.all(1),
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(27),
              gradient: const LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFA141B38), Color(0xFA080C1A)],
              ),
            ),
            // A short phone at large text: the card scrolls rather than
            // pushing Cancel off the screen.
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(18, 20, 18, 8),
              child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const Center(child: _AvatarRing()),
              const SizedBox(height: 10),
              Center(
                child: ShaderMask(
                  blendMode: BlendMode.srcIn,
                  shaderCallback: (b) => const LinearGradient(
                    colors: [Color(0xFFB79CFF), Color(0xFF7FA8FF)],
                  ).createShader(b),
                  child: const Text('Zeno',
                      style: TextStyle(fontSize: 14, fontWeight: FontWeight.w900, letterSpacing: 1.6)),
                ),
              ),
              const SizedBox(height: 4),
              const Text('How would you like to use Zeno?',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: BrokaColors.textHigh, fontSize: 19, fontWeight: FontWeight.w800, height: 1.25)),
              const SizedBox(height: 4),
              // On Home or Escrow Services, what Zeno can help with there.
              Text(ZenoScreenHelp.of(widget.session.screenContext)?.selectorLine ?? 'Get help in the way you prefer.',
                  key: const Key('zeno-mode-subtitle'),
                  textAlign: TextAlign.center,
                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 13.5, height: 1.3)),
              const SizedBox(height: 18),
              _ModeOption(
                key: const Key('zeno-mode-voice'),
                icon: Icons.graphic_eq_rounded,
                colors: const [BrokaColors.neonPurple, BrokaColors.neonBlue],
                title: 'Voice Mode',
                subtitle: 'Speak naturally with Zeno',
                label: _usage?.text,
                meter: _usage == null
                    ? null
                    : _VoiceMeter(
                        key: const Key('zeno-mode-voice-usage'),
                        text: _usage!.text,
                        left: _usage!.left,
                        allowance: _usage!.allowance,
                        usedUp: usedUp,
                      ),
                lit: !usedUp,
                resting: usedUp,
                onTap: _voice,
              ),
              const SizedBox(height: 10),
              _ModeOption(
                key: const Key('zeno-mode-text'),
                icon: Icons.chat_bubble_outline_rounded,
                colors: const [BrokaColors.neonCyan, BrokaColors.neonBlue],
                title: 'Text Mode',
                subtitle: 'Type your question or request',
                // Typing to Zeno is never counted, on any plan.
                tag: 'Unlimited',
                lit: usedUp,
                onTap: widget.onText,
              ),
              AnimatedSize(
                duration: BrokaMotion.of(context, BrokaMotion.quick),
                child: _toldUsedUp
                    ? Padding(
                        key: const Key('zeno-mode-used-up'),
                        padding: const EdgeInsets.fromLTRB(6, 12, 6, 0),
                        child: Text(
                            (_usage?.daily ?? true)
                                ? "Today's voice requests are used - voice renews at midnight. "
                                    'Text Mode is free to use now.'
                                : 'Your free voice requests are used. Text Mode is free to use now.',
                            textAlign: TextAlign.center,
                            style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13, height: 1.4)),
                      )
                    : const SizedBox(width: double.infinity),
              ),
              const SizedBox(height: 6),
              TextButton(
                key: const Key('zeno-mode-cancel'),
                onPressed: widget.onCancel,
                style: TextButton.styleFrom(
                  foregroundColor: BrokaColors.textMid,
                  minimumSize: const Size.fromHeight(44),
                ),
                // On the Text, not the button's textStyle: that would drop
                // the app's typeface for the platform's.
                child: const Text('Cancel', style: TextStyle(fontSize: 14.5, fontWeight: FontWeight.w700)),
              ),
            ]),
            ),
          ),
        ),
      );
}

/// Zeno's face in a ring of its colours, with a soft glow.
class _AvatarRing extends StatelessWidget {
  const _AvatarRing();

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(2.5),
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          gradient: const SweepGradient(colors: [
            BrokaColors.neonPurple,
            BrokaColors.neonBlue,
            BrokaColors.neonCyan,
            BrokaColors.neonPurple,
          ]),
          boxShadow: [
            BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.45), blurRadius: 22),
            BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.25), blurRadius: 34),
          ],
        ),
        child: Container(
          padding: const EdgeInsets.all(3),
          decoration: const BoxDecoration(shape: BoxShape.circle, color: Color(0xFF0D1330)),
          child: const ZenoAvatar(size: 50, glow: true),
        ),
      );
}

/// One way to use Zeno: its icon in a disc of its colours, what it is, how
/// it works, and for voice how much of today's is left.
class _ModeOption extends StatelessWidget {
  const _ModeOption({
    super.key,
    required this.icon,
    required this.colors,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.label,
    this.meter,
    this.tag,
    this.lit = false,
    this.resting = false,
  });

  final IconData icon;

  /// The disc's gradient, and the edge's when [lit].
  final List<Color> colors;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  /// What [meter] says, for screen readers.
  final String? label;
  final Widget? meter;

  /// A word beside the title: Text Mode's "Unlimited".
  final String? tag;

  /// The illuminated edge: Voice Mode, or Text Mode once today's voice is
  /// used - the one to choose.
  final bool lit;

  /// Voice with nothing left: quieter, and its meter says why.
  final bool resting;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(20);
    return Semantics(
      button: true,
      label: label == null ? '$title. $subtitle' : '$title. $subtitle. $label',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          gradient: LinearGradient(
              colors: lit ? colors : [for (final c in colors) c.withOpacity(resting ? 0.2 : 0.4)]),
          boxShadow: lit ? [BoxShadow(color: colors.first.withOpacity(0.32), blurRadius: 18)] : null,
        ),
        child: Container(
          margin: EdgeInsets.all(lit ? 1.4 : 1),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(19),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                Color.lerp(const Color(0xFF121A36), colors.first, lit ? 0.16 : 0.07)!,
                const Color(0xFF0D1428),
              ],
            ),
          ),
          child: Material(
            type: MaterialType.transparency,
            child: InkWell(
              onTap: onTap,
              borderRadius: BorderRadius.circular(19),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(14, 14, 10, 14),
                child: Row(children: [
                  Opacity(
                    opacity: resting ? 0.55 : 1,
                    child: Container(
                      width: 48,
                      height: 48,
                      decoration: BoxDecoration(
                        shape: BoxShape.circle,
                        gradient: LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: colors),
                        boxShadow: [BoxShadow(color: colors.last.withOpacity(0.4), blurRadius: 14)],
                      ),
                      child: Icon(icon, size: 23, color: Colors.white),
                    ),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                      Row(children: [
                        Flexible(
                          child: Text(title,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                  color: BrokaColors.textHigh.withOpacity(resting ? 0.7 : 1),
                                  fontSize: 16,
                                  fontWeight: FontWeight.w800)),
                        ),
                        if (tag != null) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(8),
                              color: BrokaColors.neonCyan.withOpacity(0.12),
                              border: Border.all(color: BrokaColors.neonCyan.withOpacity(0.4)),
                            ),
                            child: Text(tag!,
                                style: const TextStyle(
                                    color: BrokaColors.neonCyan, fontSize: 10.5, fontWeight: FontWeight.w800)),
                          ),
                        ],
                      ]),
                      const SizedBox(height: 2),
                      Text(subtitle,
                          style: TextStyle(
                              color: BrokaColors.textMid.withOpacity(resting ? 0.75 : 1), fontSize: 13, height: 1.3)),
                      if (meter != null) ...[const SizedBox(height: 9), meter!],
                    ]),
                  ),
                  const Icon(Icons.chevron_right_rounded, color: BrokaColors.textMid),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// What is left of today's voice requests: one lit segment for each left,
/// and the words. Amber once they are all used.
class _VoiceMeter extends StatelessWidget {
  const _VoiceMeter({
    super.key,
    required this.text,
    required this.left,
    required this.allowance,
    required this.usedUp,
  });

  final String text;
  final int left;
  final int allowance;
  final bool usedUp;

  @override
  Widget build(BuildContext context) {
    // A segment each up to 20; more than that is one bar.
    final segments = allowance <= 20 ? allowance : 0;
    final share = allowance <= 0 ? 0.0 : left / allowance;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      SizedBox(
        height: 6,
        child: segments > 0
            ? Row(children: [
                for (var i = 0; i < segments; i++) ...[
                  if (i > 0) const SizedBox(width: 3),
                  Expanded(
                    child: DecoratedBox(
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(3),
                        gradient: i < left
                            ? LinearGradient(colors: [
                                Color.lerp(BrokaColors.neonPurple, BrokaColors.neonCyan, i / segments)!,
                                Color.lerp(BrokaColors.neonPurple, BrokaColors.neonCyan, (i + 1) / segments)!,
                              ])
                            : null,
                        color: i < left ? null : (usedUp ? BrokaColors.warning.withOpacity(0.25) : const Color(0xFF243052)),
                      ),
                    ),
                  ),
                ],
              ])
            : ClipRRect(
                borderRadius: BorderRadius.circular(3),
                child: LinearProgressIndicator(
                  value: share,
                  minHeight: 6,
                  backgroundColor: const Color(0xFF243052),
                  valueColor: const AlwaysStoppedAnimation(BrokaColors.neonBlue),
                ),
              ),
      ),
      const SizedBox(height: 6),
      Row(children: [
        Icon(usedUp ? Icons.nightlight_round : Icons.bolt_rounded,
            size: 14, color: usedUp ? BrokaColors.warning : BrokaColors.neonCyan),
        const SizedBox(width: 4),
        Flexible(
          child: Text(text,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                  color: usedUp ? BrokaColors.warning : BrokaColors.neonCyan,
                  fontSize: 12,
                  fontWeight: FontWeight.w700)),
        ),
      ]),
    ]);
  }
}
