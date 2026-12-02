part of 'marketing_studio_screen.dart';

// ── The tools, kept one tap away ────────────────────────────────────────────
//
// Three compact chips under Zeno's name, not a second navigation bar and not
// three more places to get help. Each opens a real screen on top of the
// conversation; coming back leaves the thread exactly where it was.

class _StudioToolsRow extends StatelessWidget {
  const _StudioToolsRow({
    required this.onCreative,
    required this.onCampaigns,
    required this.onAds,
  });
  final VoidCallback onCreative;
  final VoidCallback onCampaigns;
  final VoidCallback onAds;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 2, 16, 8),
        // The icon sits above the words, so each tile's whole width is for
        // its name and the line under it: side by side, "Campaigns" lost
        // its end on a 360dp phone and the lines theirs on every phone.
        child: IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(
              child: _StudioToolChip(
                key: const Key('marketing-tool-creative'),
                icon: Icons.palette_outlined,
                label: 'Creative',
                hint: 'Poster and caption',
                tone: CcTone.brand,
                onTap: onCreative,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _StudioToolChip(
                key: const Key('marketing-tool-campaigns'),
                icon: Icons.collections_bookmark_outlined,
                label: 'Campaigns',
                hint: 'Saved and counted',
                tone: CcTone.info,
                onTap: onCampaigns,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: _StudioToolChip(
                key: const Key('marketing-tool-ads'),
                icon: Icons.campaign_outlined,
                label: 'Meta Ads',
                hint: 'A paid plan',
                tone: CcTone.warning,
                onTap: onAds,
              ),
            ),
          ]),
        ),
      );
}

class _StudioToolChip extends StatelessWidget {
  const _StudioToolChip(
      {super.key,
      required this.icon,
      required this.label,
      required this.onTap,
      required this.tone,
      required this.hint});
  final IconData icon;
  final String label;
  final String hint;
  final CcTone tone;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => CcTile(
        onTap: onTap,
        onCanvas: true,
        padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            CcIconBadge(icon: icon, tone: tone, size: 30),
            const Spacer(),
            const Icon(Icons.north_east_rounded, size: 14, color: CcColors.inkFaint),
          ]),
          const SizedBox(height: 8),
          // A name shrinks a little rather than lose its end on a 320dp
          // phone.
          FittedBox(
            fit: BoxFit.scaleDown,
            alignment: Alignment.centerLeft,
            child: Text(label, maxLines: 1, style: CcText.bodyStrong.copyWith(fontSize: 13)),
          ),
          const SizedBox(height: 2),
          Text(hint,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: CcText.micro.copyWith(fontSize: 11, height: 1.3, color: CcColors.inkMuted)),
        ]),
      );
}

/// A tool's own screen: a title, one line saying what it is for, then the tool
/// itself (the same widget the Studio always had). The conversation is
/// underneath and untouched.
class _StudioToolScreen extends StatelessWidget {
  const _StudioToolScreen({
    required this.title,
    required this.subtitle,
    required this.child,
  });
  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) => Scaffold(
        backgroundColor: BrokaColors.bg,
        appBar: AppBar(
          backgroundColor: BrokaColors.bg,
          surfaceTintColor: Colors.transparent,
          foregroundColor: BrokaColors.textHigh,
          elevation: 0,
          toolbarHeight: 62,
          titleSpacing: 0,
          title: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(title,
                  style: const TextStyle(
                      color: BrokaColors.textHigh,
                      fontSize: 16.5,
                      fontWeight: FontWeight.w800,
                      letterSpacing: -0.2)),
              const SizedBox(height: 1),
              Text(subtitle,
                  style: const TextStyle(
                      color: BrokaColors.textMid, fontSize: 11)),
            ],
          ),
        ),
        body: child,
      );
}
