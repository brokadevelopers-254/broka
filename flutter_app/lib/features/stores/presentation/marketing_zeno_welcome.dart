part of 'marketing_studio_screen.dart';

// ── Before the first question ───────────────────────────────────────────────
//
// Zeno, a way to plan a promotion by where it will be posted, and four
// questions to start with. No guide, no page of marketing theory: the
// seller should be able to ask something - or start a campaign - in five
// seconds.

class _ZenoWelcome extends StatelessWidget {
  const _ZenoWelcome({required this.store, required this.onAsk, this.onPlan});
  final Store store;
  final ValueChanged<String> onAsk;

  /// Opens the campaign builder with these platforms chosen. Null hides the
  /// planner (the Studio alone, without the builder behind it).
  final ValueChanged<Set<CampaignPlatform>>? onPlan;

  static const starters = <({String text, IconData icon})>[
    (
      text: 'Which of my products should I promote first?',
      icon: Icons.inventory_2_outlined
    ),
    (
      text: 'Write a caption for one of my products',
      icon: Icons.edit_note_rounded
    ),
    (
      text: 'Help me plan a Meta ad with a budget I choose',
      icon: Icons.campaign_outlined
    ),
    (
      text: 'How do I get more people to discover my store?',
      icon: Icons.travel_explore_rounded
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return Column(
      key: const Key('zeno-welcome'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SizedBox(height: 6),
        CcPanel(
          accent: CcColors.violet,
          glow: true,
          radius: CcRadius.xl,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              const _ZenoMark(size: 56),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Text("Hi, I'm Zeno.",
                        style: TextStyle(
                            color: CcColors.ink,
                            fontSize: 23,
                            height: 1.15,
                            fontWeight: FontWeight.w800,
                            letterSpacing: -0.5)),
                    const SizedBox(height: 3),
                    Text(
                      'Your marketing partner at ${store.name}',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: CcText.caption.copyWith(color: CcColors.inkSoft),
                    ),
                  ],
                ),
              ),
            ]),
            const SizedBox(height: 14),
            const Text(
              "I can see what you sell and what you're already trying. Ask me "
              "anything about selling more - we'll work it out together.",
              style: CcText.body,
            ),
          ]),
        ),
        if (onPlan != null) ...[
          const SizedBox(height: 14),
          _PlanPromotion(onPlan: onPlan!),
        ],
        const SizedBox(height: 20),
        const Padding(
          padding: EdgeInsets.only(left: 4),
          child: Text('START A CONVERSATION', style: CcText.eyebrow),
        ),
        const SizedBox(height: 8),
        for (var i = 0; i < starters.length; i++)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: _StarterTile(
              key: Key('zeno-starter-$i'),
              icon: starters[i].icon,
              text: starters[i].text,
              onTap: () => onAsk(starters[i].text),
            ),
          ),
        const SizedBox(height: 10),
        const CcNotice(
          icon: Icons.verified_user_outlined,
          text: "I use your real products, prices and counted campaign "
              "activity. I never invent a price or a result - if I don't "
              "know something, I'll ask.",
        ),
        const SizedBox(height: 8),
        const Padding(
          padding: EdgeInsets.only(left: 2),
          child: Text(
            'This conversation stays on this screen until you leave the Studio.',
            style: TextStyle(color: CcColors.inkFaint, fontSize: 11, height: 1.4),
          ),
        ),
        const SizedBox(height: 4),
      ],
    );
  }
}

/// Where a promotion will be posted, picked first: each platform gets its
/// own shape and length in the builder, so choosing them here is the plan.
class _PlanPromotion extends StatefulWidget {
  const _PlanPromotion({required this.onPlan});
  final ValueChanged<Set<CampaignPlatform>> onPlan;

  @override
  State<_PlanPromotion> createState() => _PlanPromotionState();
}

class _PlanPromotionState extends State<_PlanPromotion> {
  final Set<CampaignPlatform> _platforms = {CampaignPlatform.whatsapp};

  static ({IconData? icon, Color color}) look(CampaignPlatform p) => switch (p) {
        CampaignPlatform.whatsapp => (icon: Icons.chat_rounded, color: const Color(0xFF25D366)),
        CampaignPlatform.instagram => (icon: Icons.camera_alt_rounded, color: const Color(0xFFDD2A7B)),
        CampaignPlatform.tiktok => (icon: Icons.tiktok, color: const Color(0xFF25F4EE)),
        CampaignPlatform.facebook => (icon: Icons.facebook_rounded, color: const Color(0xFF4B8DF8)),
        CampaignPlatform.x => (icon: null, color: CcColors.inkSoft),
      };

  @override
  Widget build(BuildContext context) => CcPanel(
        key: const Key('marketing-plan'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const Text('PLAN A PROMOTION', style: CcText.eyebrow),
          const SizedBox(height: 4),
          const Text('Where will you post it?', style: CcText.titleSmall),
          const SizedBox(height: 12),
          Wrap(spacing: 8, runSpacing: 8, children: [
            for (final p in CampaignPlatform.values)
              _ChannelChip(
                key: Key('plan-platform-${p.value}'),
                label: p.label,
                icon: look(p).icon,
                color: look(p).color,
                selected: _platforms.contains(p),
                onTap: () => setState(() {
                  // One stays chosen: a campaign is posted somewhere.
                  if (_platforms.contains(p)) {
                    if (_platforms.length > 1) _platforms.remove(p);
                  } else {
                    _platforms.add(p);
                  }
                }),
              ),
          ]),
          const SizedBox(height: 8),
          Text(
            _platforms.length == 1
                ? _platforms.single.hint
                : 'Each platform gets its own shape and length - not the same copy ${_platforms.length} times.',
            style: CcText.caption,
          ),
          const SizedBox(height: 12),
          CcButton(
            key: const Key('marketing-plan-start'),
            label: 'Plan a campaign',
            icon: Icons.auto_awesome_rounded,
            expand: true,
            onPressed: () => widget.onPlan({..._platforms}),
          ),
        ]),
      );
}

class _ChannelChip extends StatelessWidget {
  const _ChannelChip({
    super.key,
    required this.label,
    required this.icon,
    required this.color,
    required this.selected,
    required this.onTap,
  });
  final String label;
  final IconData? icon;
  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: AnimatedContainer(
          duration: BrokaMotion.of(context, BrokaMotion.quick),
          constraints: const BoxConstraints(minHeight: 40),
          decoration: BoxDecoration(
            color: selected ? color.withOpacity(0.16) : CcColors.raised,
            borderRadius: BorderRadius.circular(CcRadius.pill),
            border: Border.all(color: selected ? color.withOpacity(0.8) : CcColors.hairline),
          ),
          child: CcPressable(
            onTap: onTap,
            radius: CcRadius.pill,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                // X has no mark in the icon font; its name is its mark (a
                // drawn "X" beside the word read "X X").
                if (icon != null) ...[
                  Icon(icon, size: 16, color: selected ? color : CcColors.inkMuted),
                  const SizedBox(width: 7),
                ],
                Text(label,
                    style: TextStyle(
                        color: selected ? CcColors.ink : CcColors.inkSoft,
                        fontSize: 12.5,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.w600)),
                if (selected) ...[
                  const SizedBox(width: 6),
                  Icon(Icons.check_rounded, size: 14, color: color),
                ],
              ]),
            ),
          ),
        ),
      );
}

class _StarterTile extends StatelessWidget {
  const _StarterTile(
      {super.key, required this.icon, required this.text, required this.onTap});
  final IconData icon;
  final String text;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => CcTile(
        onTap: onTap,
        onCanvas: true,
        padding: const EdgeInsets.fromLTRB(11, 11, 10, 11),
        child: Row(children: [
          CcIconBadge(icon: icon, tone: CcTone.brand, size: 34),
          const SizedBox(width: 11),
          Expanded(
            child: Text(text,
                style: const TextStyle(
                    color: CcColors.ink,
                    fontSize: 12.5,
                    height: 1.35,
                    fontWeight: FontWeight.w600)),
          ),
          const SizedBox(width: 6),
          const Icon(Icons.arrow_forward_rounded,
              size: 15, color: CcColors.inkMuted),
        ]),
      );
}
