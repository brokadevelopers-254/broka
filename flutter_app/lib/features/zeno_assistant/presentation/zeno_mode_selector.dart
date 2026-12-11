import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/zeno_avatar.dart';
import '../../premium/data/premium_repository.dart';
import '../../premium/domain/premium.dart';

/// Compact Broka-styled mode selector shown when tapping the floating Zeno
/// launcher. Lets the user choose between Voice Mode and floating Text Mode
/// without pushing a new Navigator route.
class ZenoModeSelector extends StatefulWidget {
  const ZenoModeSelector({
    super.key,
    required this.onVoice,
    required this.onText,
    required this.onCancel,
    this.fetchEntitlements,
  });

  final VoidCallback onVoice;
  final VoidCallback onText;
  final VoidCallback onCancel;
  final Future<Result<PremiumStatus>> Function()? fetchEntitlements;

  @override
  State<ZenoModeSelector> createState() => _ZenoModeSelectorState();
}

class _ZenoModeSelectorState extends State<ZenoModeSelector> {
  Allowance? _voiceAllowance;
  bool _premiumEnabled = false;

  @override
  void initState() {
    super.initState();
    _loadAllowance();
  }

  Future<void> _loadAllowance() async {
    try {
      final res = await (widget.fetchEntitlements ?? premiumRepository.me)();
      if (!mounted) return;
      if (res case Success(:final data)) {
        setState(() {
          _premiumEnabled = data.enabled;
          _voiceAllowance = data.usage[PremiumFeature.voice];
        });
      }
    } catch (_) {}
  }

  String? get _voiceBadge {
    if (!_premiumEnabled || _voiceAllowance == null) return null;
    final a = _voiceAllowance!;
    if (a.allowance <= 0) return null;
    if (a.left <= 0) return 'Renews at midnight';
    return '${a.left}/${a.allowance} left today';
  }

  @override
  Widget build(BuildContext context) {
    final badge = _voiceBadge;
    return Material(
      color: Colors.black.withOpacity(0.58),
      child: Stack(
        children: [
          Positioned.fill(
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onCancel,
              child: const SizedBox.expand(),
            ),
          ),
          SafeArea(
            child: Center(
              child: SingleChildScrollView(
                padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 20),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 380),
                  child: Container(
                    key: const Key('zeno-mode-selector'),
                    padding: const EdgeInsets.fromLTRB(20, 20, 20, 14),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(26),
                      gradient: const LinearGradient(
                        begin: Alignment.topLeft,
                        end: Alignment.bottomRight,
                        colors: [Color(0xF7111A33), Color(0xF7070B16)],
                      ),
                      border: Border.all(
                        color: BrokaColors.neonPurple.withOpacity(0.45),
                        width: 1.2,
                      ),
                      boxShadow: [
                        BoxShadow(
                          color: BrokaColors.neonPurple.withOpacity(0.22),
                          blurRadius: 32,
                          spreadRadius: 1,
                        ),
                        BoxShadow(
                          color: BrokaColors.neonBlue.withOpacity(0.14),
                          blurRadius: 18,
                        ),
                      ],
                    ),
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Row(
                          children: [
                            const ZenoAvatar(size: 40, glow: true),
                            const SizedBox(width: 12),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  ShaderMask(
                                    shaderCallback: (b) => const LinearGradient(
                                      colors: [BrokaColors.neonPurple, BrokaColors.neonCyan],
                                    ).createShader(b),
                                    child: const Text(
                                      'Zeno',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 13,
                                        fontWeight: FontWeight.w800,
                                        letterSpacing: 1.1,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  const Text(
                                    'How would you like to use Zeno?',
                                    style: TextStyle(
                                      color: BrokaColors.textHigh,
                                      fontSize: 17,
                                      fontWeight: FontWeight.w700,
                                      height: 1.25,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 6),
                        const Text(
                          'Get help in the way you prefer.',
                          style: TextStyle(
                            color: BrokaColors.textMid,
                            fontSize: 13.5,
                            height: 1.35,
                          ),
                        ),
                        const SizedBox(height: 18),
                        _ModeOptionTile(
                          key: const Key('zeno-mode-voice'),
                          icon: Icons.graphic_eq_rounded,
                          title: 'Voice Mode',
                          subtitle: 'Speak naturally with Zeno',
                          badge: badge,
                          illuminated: true,
                          onTap: () {
                            HapticFeedback.mediumImpact();
                            widget.onVoice();
                          },
                        ),
                        const SizedBox(height: 12),
                        _ModeOptionTile(
                          key: const Key('zeno-mode-text'),
                          icon: Icons.chat_bubble_outline_rounded,
                          title: 'Text Mode',
                          subtitle: 'Type your question or request',
                          illuminated: false,
                          onTap: () {
                            HapticFeedback.selectionClick();
                            widget.onText();
                          },
                        ),
                        const SizedBox(height: 10),
                        TextButton(
                          key: const Key('zeno-mode-cancel'),
                          onPressed: widget.onCancel,
                          style: TextButton.styleFrom(
                            foregroundColor: BrokaColors.textMid,
                            padding: const EdgeInsets.symmetric(vertical: 12),
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(14),
                            ),
                          ),
                          child: const Text(
                            'Cancel',
                            style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _ModeOptionTile extends StatelessWidget {
  const _ModeOptionTile({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.onTap,
    this.badge,
    this.illuminated = false,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final String? badge;
  final bool illuminated;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final borderColor = illuminated
        ? BrokaColors.neonPurple.withOpacity(0.65)
        : BrokaColors.neonBlue.withOpacity(0.32);

    return Material(
      color: Colors.transparent,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(18),
        child: AnimatedContainer(
          duration: BrokaMotion.of(context, BrokaMotion.quick),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(18),
            gradient: illuminated
                ? LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      BrokaColors.neonPurple.withOpacity(0.24),
                      BrokaColors.neonBlue.withOpacity(0.16),
                    ],
                  )
                : LinearGradient(
                    begin: Alignment.topLeft,
                    end: Alignment.bottomRight,
                    colors: [
                      BrokaColors.bgCard.withOpacity(0.85),
                      BrokaColors.bgMid.withOpacity(0.9),
                    ],
                  ),
            border: Border.all(color: borderColor, width: illuminated ? 1.3 : 1.0),
            boxShadow: illuminated
                ? [
                    BoxShadow(
                      color: BrokaColors.neonPurple.withOpacity(0.18),
                      blurRadius: 16,
                    ),
                  ]
                : null,
          ),
          child: Row(
            children: [
              Container(
                width: 44,
                height: 44,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: illuminated
                      ? const LinearGradient(
                          begin: Alignment.topLeft,
                          end: Alignment.bottomRight,
                          colors: [BrokaColors.neonPurple, BrokaColors.neonBlue],
                        )
                      : null,
                  color: illuminated ? null : BrokaColors.neonBlue.withOpacity(0.14),
                  border: illuminated
                      ? null
                      : Border.all(color: BrokaColors.neonBlue.withOpacity(0.35)),
                ),
                child: Icon(
                  icon,
                  size: 22,
                  color: illuminated ? Colors.white : BrokaColors.neonCyan,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Flexible(
                          child: Text(
                            title,
                            style: const TextStyle(
                              color: BrokaColors.textHigh,
                              fontSize: 15.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                        if (badge != null) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(10),
                              color: BrokaColors.neonPurple.withOpacity(0.22),
                              border: Border.all(color: BrokaColors.neonPurple.withOpacity(0.45)),
                            ),
                            child: Text(
                              badge!,
                              style: const TextStyle(
                                color: BrokaColors.textHigh,
                                fontSize: 10.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: const TextStyle(
                        color: BrokaColors.textMid,
                        fontSize: 12.5,
                      ),
                    ),
                  ],
                ),
              ),
              const Icon(Icons.chevron_right_rounded, color: BrokaColors.textMid, size: 20),
            ],
          ),
        ),
      ),
    );
  }
}
