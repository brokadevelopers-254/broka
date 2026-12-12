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
  /// is whether today's are all spent.
  static ({String text, bool usedUp})? voiceUsage(PremiumStatus status, {DateTime? now}) {
    if (!status.enabled) return null;
    final voice = status.usage[PremiumFeature.voice];
    if (voice == null || voice.allowance <= 0) return null;
    final renews = voice.renewsAt;
    // Read just before midnight and shown just after: a new day's are there.
    final renewed = renews != null && !(now ?? DateTime.now()).isBefore(renews);
    final left = renewed ? voice.allowance : voice.left;
    if (left <= 0) return (text: 'Used for today · renews at midnight', usedUp: true);
    final daily = voice.per == 'day';
    return (text: daily ? '$left of ${voice.allowance} left today' : '$left left', usedUp: false);
  }

  @override
  State<ZenoModeSelector> createState() => _ZenoModeSelectorState();
}

class _ZenoModeSelectorState extends State<ZenoModeSelector> with SingleTickerProviderStateMixin {
  late final AnimationController _in =
      AnimationController(vsync: this, duration: const Duration(milliseconds: 280));
  late final _curve = CurvedAnimation(parent: _in, curve: BrokaMotion.enter);

  ({String text, bool usedUp})? _usage;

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
              const Center(child: ZenoAvatar(size: 52, glow: true)),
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
              const Text('Get help in the way you prefer.',
                  textAlign: TextAlign.center,
                  style: TextStyle(color: BrokaColors.textMid, fontSize: 13.5, height: 1.3)),
              const SizedBox(height: 18),
              _ModeOption(
                key: const Key('zeno-mode-voice'),
                icon: Icons.graphic_eq_rounded,
                title: 'Voice Mode',
                subtitle: 'Speak naturally with Zeno',
                badge: _usage?.text,
                badgeKey: const Key('zeno-mode-voice-usage'),
                lit: !usedUp,
                resting: usedUp,
                onTap: _voice,
              ),
              const SizedBox(height: 10),
              _ModeOption(
                key: const Key('zeno-mode-text'),
                icon: Icons.chat_bubble_outline_rounded,
                title: 'Text Mode',
                subtitle: 'Type your question or request',
                onTap: widget.onText,
              ),
              AnimatedSize(
                duration: BrokaMotion.of(context, BrokaMotion.quick),
                child: _toldUsedUp
                    ? const Padding(
                        key: Key('zeno-mode-used-up'),
                        padding: EdgeInsets.fromLTRB(6, 12, 6, 0),
                        child: Text(
                            "Today's voice requests are used - voice renews at midnight. "
                            'Text Mode is free to use now.',
                            textAlign: TextAlign.center,
                            style: TextStyle(color: BrokaColors.textHigh, fontSize: 13, height: 1.4)),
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

/// One way to use Zeno: its icon in a disc, what it is, how it works, and
/// for voice what is left of today's.
class _ModeOption extends StatelessWidget {
  const _ModeOption({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.badge,
    this.badgeKey,
    this.lit = false,
    this.resting = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final VoidCallback onTap;
  final String? badge;
  final Key? badgeKey;

  /// Voice's illuminated edge - Text Mode is as plain to see and to tap.
  final bool lit;

  /// Voice with nothing left today: quieter, and its badge says why.
  final bool resting;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(20);
    return Semantics(
      button: true,
      label: badge == null ? '$title. $subtitle' : '$title. $subtitle. $badge',
      excludeSemantics: true,
      child: DecoratedBox(
        decoration: BoxDecoration(
          borderRadius: radius,
          gradient: lit
              ? const LinearGradient(colors: [BrokaColors.neonPurple, BrokaColors.neonBlue])
              : null,
          color: lit ? null : BrokaColors.neonBlue.withOpacity(0.32),
          boxShadow: lit ? [BoxShadow(color: BrokaColors.neonPurple.withOpacity(0.3), blurRadius: 18)] : null,
        ),
        child: Container(
          margin: EdgeInsets.all(lit ? 1.4 : 1),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(19),
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: lit
                  ? [const Color(0xFF221A4D), const Color(0xFF111A3A)]
                  : [const Color(0xFF141C36), const Color(0xFF0E1428)],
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
                  Container(
                    width: 46,
                    height: 46,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      gradient: lit
                          ? const LinearGradient(
                              begin: Alignment.topLeft,
                              end: Alignment.bottomRight,
                              colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                            )
                          : null,
                      color: lit ? null : BrokaColors.bgCard,
                      border: lit ? null : Border.all(color: BrokaColors.neonBlue.withOpacity(0.5)),
                      boxShadow: lit ? [BoxShadow(color: BrokaColors.neonBlue.withOpacity(0.4), blurRadius: 14)] : null,
                    ),
                    child: Icon(icon, size: 22, color: lit ? Colors.white : BrokaColors.neonCyan),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Opacity(
                      opacity: resting ? 0.7 : 1,
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
                        Text(title,
                            style: const TextStyle(
                                color: BrokaColors.textHigh, fontSize: 16, fontWeight: FontWeight.w800)),
                        const SizedBox(height: 2),
                        Text(subtitle,
                            style: const TextStyle(color: BrokaColors.textMid, fontSize: 13, height: 1.3)),
                        if (badge != null) ...[
                          const SizedBox(height: 7),
                          Container(
                            key: badgeKey,
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              color: (resting ? BrokaColors.warning : BrokaColors.neonCyan).withOpacity(0.12),
                              border: Border.all(
                                  color: (resting ? BrokaColors.warning : BrokaColors.neonCyan).withOpacity(0.4)),
                            ),
                            child: Text(badge!,
                                style: TextStyle(
                                    color: resting ? BrokaColors.warning : BrokaColors.neonCyan,
                                    fontSize: 11.5,
                                    fontWeight: FontWeight.w700)),
                          ),
                        ],
                      ]),
                    ),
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
