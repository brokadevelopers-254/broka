// Pay with escrow - Kenya's independent escrow services, side by side, and
// Zeno to walk the user through whichever they pick (2026-10-08).
//
// BROKA holds no deal money for launch: an escrow service is how a buyer
// who can't see the item first is protected, and most people here have
// never used one. So this screen answers what a first-timer asks, in the
// order they ask it: what escrow is, which service, what it costs, how a
// deal goes on it - and "can someone just walk me through it?", which is
// Zeno's walkthrough (backend zeno_assistant/escrow_walkthrough.py), one
// tap away from the top and from every service.
//
// 2026-12-06: "what escrow is" starts with BROKA's 1:15 explainer
// (escrow_explainer_card.dart), the first thing on the screen and playing in
// place - asked for here, in view, and not on a screen of its own. The
// rest was made easier to read down: the steps are a numbered line,
// each rule and tip leads with its point in bold, and a service's card says
// each thing once. The server's provider fields repeat each other (its note
// is the tagline again; its "best for" is the limits again, or a pointer to
// the provider's site: legacy_view in escrow_directory/projection.py), and
// the card showed every one, so "M-Pesa escrow on WhatsApp" was on it twice.
//
// Later the same day it moved onto the app's own page: the constellation
// with BROKA's violet washing down from the top, under the bar My Store and
// the order screen wear, its panels the command centre's lit glass
// (stores/presentation/command_center/). It had a chat's ambient sky and a
// band of its own across the top, the one escrow screen that looked like
// another app. Escrow keeps its green, as the light in the hero's corner and
// on each step, and Zeno keeps BROKA's gradient.
//
// Everything about a service comes from GET /pricing/safe-payment, as the
// service publishes it. Offline there is NO list of services - the app does not
// carry one (SafePaymentInfo.offline): a list baked into a release named a
// provider BROKA later suspended. The comparison screen
// (provider_comparison_screen.dart) is where services are compared, with fees,
// limits and when BROKA last checked each of them.

import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../main.dart';
import '../../theme/motion.dart';
import '../../widgets/constellation_background.dart';
import '../../widgets/zeno_avatar.dart';
import '../stores/presentation/command_center/command_center.dart';
import '../zeno_assistant/domain/zeno_visual_guide.dart';
import '../zeno_assistant/presentation/zeno_launcher.dart' show ZenoLauncherPrefs;
import 'escrow_explainer_card.dart';
import 'preparation/deal_context_entry_screen.dart';
import 'preparation/escrow_external_site.dart';
import 'preparation/preparation_context_repository.dart';
import 'provider_comparison_screen.dart';
import 'provider_widgets.dart';
import 'safe_payment.dart';

/// Escrow's own colour on these screens: the light on what is about the
/// service, never on what is about BROKA.
const Color _escrow = BrokaColors.neonGreen;
const Color _escrowInk = CcColors.successInk;

class EscrowServicesScreen extends StatefulWidget {
  const EscrowServicesScreen({
    super.key,
    this.repository,
    this.openUrl,
    this.onZeno,
    this.preparationRepository,
  });

  final SafePaymentRepository? repository;

  /// Loads existing deals/orders for "Prepare a deal". Defaults to the
  /// authenticated API-backed repository; tests inject a fake.
  final PreparationContextRepository? preparationRepository;

  /// Tests pass these; the app opens the browser and Zeno.
  final Future<bool> Function(Uri)? openUrl;
  final void Function(String prompt)? onZeno;

  @override
  State<EscrowServicesScreen> createState() => _EscrowServicesScreenState();
}

class _EscrowServicesScreenState extends State<EscrowServicesScreen> {
  SafePaymentInfo? _info;
  bool _loading = true;

  @override
  void initState() {
    super.initState();
    (widget.repository ?? safePaymentRepository).fetch().then((info) {
      if (mounted) setState(() { _info = info; _loading = false; });
    });
  }

  List<ZenoEscrowProviderOption> _providerOptions(List<EscrowProvider> providers) => [
        for (final p in providers) ZenoEscrowProviderOption(id: p.id, name: p.name, domain: p.officialDomain),
      ];

  /// General hero entries have no provider chosen: in the app they go through
  /// provider selection, never straight to a generic text-only walkthrough.
  /// The test hook keeps receiving the prompt string unchanged.
  void _zenoGeneral(String prompt, List<EscrowProvider> providers) =>
      widget.onZeno != null ? widget.onZeno!(prompt) : openZenoEscrowGuide(context, providerOptions: _providerOptions(providers));

  @override
  Widget build(BuildContext context) {
    final info = _info ?? SafePaymentInfo.offline;
    final providers = info.providers;
    final beats = info.howEscrowWorks.isNotEmpty ? info.howEscrowWorks : SafePaymentInfo.offline.howEscrowWorks;
    final rules = info.escrowRules.isNotEmpty ? info.escrowRules : SafePaymentInfo.offline.escrowRules;
    return Scaffold(
      backgroundColor: BrokaColors.bg,
      body: ConstellationBackground(
        // Still under the OS reduce-motion setting.
        animate: !BrokaMotion.reduced(context),
        child: DecoratedBox(
          decoration: BoxDecoration(gradient: CcGradients.wash),
          child: Column(children: [
            CcCommandBar(
              leading: Navigator.of(context).canPop()
                  ? IconButton(
                      tooltip: 'Back',
                      icon: const Icon(Icons.arrow_back_ios_new_rounded, color: CcColors.ink, size: 19),
                      onPressed: () => Navigator.of(context).maybePop(),
                    )
                  : null,
              title: const CcGradientText('Pay with escrow',
                  colors: [CcColors.violet, CcColors.blue],
                  glow: CcColors.violet,
                  style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w900, letterSpacing: 0.3)),
              subtitle: Text('Independent services · Zeno guides you',
                  style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ),
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 40 + MediaQuery.paddingOf(context).bottom),
                children: [
                  // Zeno's orb is on the edge of this screen (2026-12-14): say so,
                  // once, for anyone who has not found it.
                  const ZenoOrbHint(),
                  // First, so all of it is on the first screen of any phone held
                  // upright, and it plays right here.
                  const EscrowExplainerCard(),
                  const SizedBox(height: 16),
                  _Hero(onBuyer: () => _zenoGeneral(zenoEscrowPrompt, providers),
                      onSeller: () => _zenoGeneral('How do I get paid through escrow?', providers),
                      zenoHelp: info.zenoHelp),
                  const SizedBox(height: 12),
                  CcButton(
                    key: const Key('open-comparison'),
                    label: 'Compare fees, limits and protection',
                    icon: Icons.compare_arrows_rounded,
                    kind: CcButtonKind.secondary,
                    expand: true,
                    onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                      builder: (_) => ProviderComparisonScreen(openUrl: widget.openUrl, onZeno: widget.onZeno),
                    )),
                  ),
                  const SizedBox(height: 28),
                  // Not "How escrow works" again: that is the video's title, above.
                  const _Heading('Escrow, step by step', eyebrow: 'How a deal goes'),
                  _Steps(beats: beats),
                  const SizedBox(height: 14),
                  _RulesBox(rules: rules),
                  const SizedBox(height: 28),
                  _Heading(
                    _loading ? 'Escrow services in Kenya…' : 'Escrow services in Kenya',
                    eyebrow: 'Pick one together',
                    sub: 'Pick one with the other person and agree it in the BROKA chat. Not sure which? '
                        'Zeno helps you choose.',
                  ),
                  if (providers.isEmpty && !_loading)
                    const Padding(
                      key: Key('providers-unavailable'),
                      padding: EdgeInsets.only(bottom: 12),
                      child: CcNotice(
                        icon: Icons.cloud_off_rounded,
                        tone: CcTone.warning,
                        text: 'The list of escrow services could not be loaded just now. BROKA does not keep one '
                            "on your phone that could be out of date. Connect to the internet and try again - and "
                            "don't use an escrow link someone sends you in its place.",
                      ),
                    ),
                  for (final p in providers)
                    _ProviderCard(
                      provider: p,
                      // "Open site" opens the provider's own website in the
                      // external browser directly. It never enters the
                      // preparation form or creates a preparation record.
                      onOpen: () => launchExternalEscrowSite(
                        context,
                        websiteUrl: p.url,
                        domain: p.officialDomain,
                        providerName: p.name,
                        openUrl: widget.openUrl,
                      ),
                      // Guidance about the provider, kept separate from
                      // deal preparation and without assuming a deal.
                      onZeno: () {
                        // Test hook keeps receiving the classic prompt string.
                        if (widget.onZeno != null) {
                          widget.onZeno!('Walk me through paying with ${p.name}');
                        } else {
                          openZenoEscrowGuide(
                            context,
                            prompt: 'Walk me through paying with ${p.name}',
                            provider: p,
                            providerOptions: _providerOptions(providers),
                          );
                        }
                      },
                      onPrepare: () => Navigator.of(context).push(MaterialPageRoute<void>(
                        settings: RouteSettings(name: '/prepare-deal-context/${p.id}'),
                        builder: (_) => DealContextEntryScreen(
                          target: p.target,
                          repository: widget.preparationRepository,
                          safePayment: widget.repository,
                          openUrl: widget.openUrl,
                        ),
                      )),
                    ),
                  if (info.advice.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    const _Heading('More ways to stay safe', eyebrow: 'Good to know'),
                    _AdviceBox(advice: info.advice),
                  ],
                  if (info.disclaimer.isNotEmpty) ...[
                    const SizedBox(height: 16),
                    DisclosureBox(notice: info.disclaimer, compact: true),
                  ],
                ],
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

/// The same words, give or take case, spacing and a closing full stop.
bool _same(String a, String b) => _plain(a) == _plain(b);

String _plain(String s) =>
    s.trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ').replaceFirst(RegExp(r'[.\s]+$'), '');

String _cap(String s) => s.isEmpty ? s : s[0].toUpperCase() + s.substring(1);

/// [text] split after its opening - its first sentence or question, or with
/// [labels] a short "Land:" or "Car:" before the rest - so a list of long
/// rules can be read down its first words. ('', text) when there is no
/// opening shorter than the whole.
@visibleForTesting
(String, String) leadOf(String text, {bool labels = false}) {
  final ends = <int>[
    for (final mark in const ['. ', '? ', '! '])
      if (text.indexOf(mark) case final i when i > 0) i + 1,
    if (labels)
      if (text.indexOf(': ') case final i when i > 0 && i <= 24) i + 1,
  ];
  if (ends.isEmpty) return ('', text);
  final end = ends.reduce((a, b) => a < b ? a : b);
  final rest = text.substring(end).trimLeft();
  return rest.isEmpty ? ('', text) : (text.substring(0, end), rest);
}

/// A rule or a tip: its opening bright and bold, the rest quieter. Without
/// an opening, all of it bright.
class _LeadText extends StatelessWidget {
  const _LeadText(this.text, {this.labels = false});
  final String text;
  final bool labels;

  @override
  Widget build(BuildContext context) {
    final (lead, rest) = leadOf(text, labels: labels);
    return Text.rich(
      TextSpan(children: [
        if (lead.isNotEmpty)
          TextSpan(text: '$lead ', style: const TextStyle(color: CcColors.ink, fontWeight: FontWeight.w700)),
        TextSpan(text: rest, style: TextStyle(color: lead.isEmpty ? CcColors.ink : CcColors.inkSoft)),
      ]),
      style: const TextStyle(fontSize: 13, height: 1.5),
    );
  }
}

/// A section's heading: what kind of thing follows, the title, and a line.
class _Heading extends StatelessWidget {
  const _Heading(this.text, {this.eyebrow, this.sub});
  final String text;
  final String? eyebrow;
  final String? sub;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 12, left: 2, right: 2),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          if (eyebrow != null) ...[
            Text(eyebrow!.toUpperCase(), style: CcText.eyebrow.copyWith(color: _escrowInk)),
            const SizedBox(height: 4),
          ],
          Text(text, style: CcText.title.copyWith(fontSize: 17)),
          if (sub != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(sub!, style: CcText.caption.copyWith(color: CcColors.inkSoft, fontSize: 12.5, height: 1.45)),
            ),
        ]),
      );
}

class _Hero extends StatelessWidget {
  const _Hero({required this.onBuyer, required this.onSeller, required this.zenoHelp});
  final VoidCallback onBuyer;
  final VoidCallback onSeller;
  final String zenoHelp;

  @override
  Widget build(BuildContext context) => CcPanel(
        // The one panel that leads the screen: escrow's light in its corner,
        // and the store card's glow around it.
        accent: _escrow,
        toneStrength: 0.9,
        glow: true,
        radius: CcRadius.xl,
        padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const CcIconBadge(icon: Icons.shield_rounded, color: _escrow, size: 46),
            const SizedBox(width: 12),
            Expanded(
              child: CcGradientText('Pay safely with escrow',
                  maxLines: 2,
                  glow: _escrow,
                  style: CcText.headline.copyWith(fontSize: 21, height: 1.2)),
            ),
          ]),
          const SizedBox(height: 12),
          Text(
            "BROKA doesn't take payments itself yet. These independent services hold the buyer's "
            'money and pay the seller only once the buyer has what they paid for.',
            style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14),
          ),
          if (zenoHelp.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(zenoHelp, style: CcText.caption.copyWith(color: CcColors.inkSoft, fontSize: 12.5, height: 1.45)),
          ],
          const SizedBox(height: 16),
          ZenoGuideButton(onTap: onBuyer),
          const SizedBox(height: 4),
          Center(
            child: TextButton(
              onPressed: onSeller,
              style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
              child: const Text("I'm selling - show me how to get paid",
                  style: TextStyle(color: BrokaColors.neonCyan, fontWeight: FontWeight.w700)),
            ),
          ),
        ]),
      );
}

/// How a deal goes, whichever service: numbered beats on one line down.
class _Steps extends StatelessWidget {
  const _Steps({required this.beats});
  final List<EscrowBeat> beats;

  @override
  Widget build(BuildContext context) => CcPanel(
        key: const Key('escrow-steps'),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
        child: Column(children: [
          for (final (i, b) in beats.indexed) _Beat(number: i + 1, beat: b, last: i == beats.length - 1),
        ]),
      );
}

class _Beat extends StatelessWidget {
  const _Beat({required this.number, required this.beat, required this.last});
  final int number;
  final EscrowBeat beat;
  final bool last;

  @override
  Widget build(BuildContext context) => IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Column(children: [
            Container(
              width: 30, height: 30,
              alignment: Alignment.center,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(
                  begin: Alignment.topLeft, end: Alignment.bottomRight,
                  colors: [_escrow.withOpacity(0.32), _escrow.withOpacity(0.10)],
                ),
                border: Border.all(color: _escrow.withOpacity(0.75)),
                boxShadow: [BoxShadow(color: _escrow.withOpacity(0.28), blurRadius: 10)],
              ),
              child: Text('$number', style: CcText.figures(const TextStyle(
                  color: _escrowInk, fontSize: 13, fontWeight: FontWeight.w900))),
            ),
            if (!last)
              Expanded(
                child: Container(
                  width: 2,
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter, end: Alignment.bottomCenter,
                      colors: [_escrow.withOpacity(0.5), _escrow.withOpacity(0.12)],
                    ),
                    borderRadius: BorderRadius.circular(1),
                  ),
                ),
              ),
          ]),
          const SizedBox(width: 14),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(top: 5, bottom: last ? 10 : 18),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(beat.title, style: CcText.titleSmall.copyWith(fontSize: 14)),
                if (beat.detail.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 3),
                    child: Text(beat.detail,
                        style: CcText.caption.copyWith(color: CcColors.inkSoft, fontSize: 12.5, height: 1.45)),
                  ),
              ]),
            ),
          ),
        ]),
      );
}

class _RulesBox extends StatelessWidget {
  const _RulesBox({required this.rules});
  final List<String> rules;

  @override
  Widget build(BuildContext context) => CcPanel(
        key: const Key('escrow-rules'),
        // Red light over the dark glass, never over the lines behind it.
        tone: CcTone.danger,
        toneStrength: 0.9,
        borderColor: CcTone.danger.border(0.9),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            const CcIconBadge(icon: Icons.warning_amber_rounded, tone: CcTone.danger, size: 34),
            const SizedBox(width: 12),
            Text('Before you pay', style: CcText.title.copyWith(fontSize: 16)),
          ]),
          const SizedBox(height: 14),
          for (final r in rules)
            Padding(
              padding: const EdgeInsets.only(bottom: 11),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(
                  width: 6, height: 6,
                  margin: const EdgeInsets.only(top: 7, left: 4, right: 12),
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: CcColors.danger,
                    boxShadow: [BoxShadow(color: CcColors.danger.withOpacity(0.6), blurRadius: 5)],
                  ),
                ),
                Expanded(child: _LeadText(r)),
              ]),
            ),
        ]),
      );
}

/// What is left of the server's note once the tagline is taken off it, and
/// whether that is a caution: its note is the tagline again, then any "Not
/// the same company as ..." line (legacy_view). A note that is not the
/// tagline at all - an older server's - is the provider's own description.
(String, bool) _noteBeyond(String note, String tagline) {
  final n = note.trim();
  final t = tagline.trim();
  if (t.isEmpty || n.isEmpty || _same(n, t)) return ('', false);
  if (n.toLowerCase().startsWith(t.toLowerCase())) {
    return (n.substring(t.length).replaceFirst(RegExp(r'^[\s.·-]+'), ''), true);
  }
  return (n, false);
}

class _ProviderCard extends StatefulWidget {
  const _ProviderCard({
    required this.provider,
    required this.onOpen,
    required this.onZeno,
    required this.onPrepare,
  });
  final EscrowProvider provider;
  final VoidCallback onOpen;
  final VoidCallback onZeno;
  final VoidCallback onPrepare;

  @override
  State<_ProviderCard> createState() => _ProviderCardState();
}

class _ProviderCardState extends State<_ProviderCard> {
  bool _open = false;

  /// "Best for" only when it says something of its own: the server's is its
  /// limits again, or "See the provider's site", which is no answer.
  static bool _bestForAdds(EscrowProvider p) =>
      !_same(p.bestFor, p.limits) && !RegExp(r'^see\b', caseSensitive: false).hasMatch(p.bestFor.trim());

  @override
  Widget build(BuildContext context) {
    final p = widget.provider;
    final id = p.id.isNotEmpty ? p.id : p.name;
    final subtitle = p.tagline.isNotEmpty ? p.tagline : p.note;
    final (extra, caution) = _noteBeyond(p.note, p.tagline);
    final facts = [
      if (_bestForAdds(p)) (Icons.task_alt_rounded, 'Best for', p.bestFor),
      (Icons.smartphone_rounded, 'You pay with', p.pay),
      (Icons.sell_outlined, 'Fees', p.fees),
      (Icons.swap_vert_rounded, 'Limits', p.limits),
    ].where((f) => f.$3.trim().isNotEmpty).toList();
    final steps = [
      ('Starting a deal', p.start),
      ('Releasing the money', p.release),
      ('The seller is paid', p.payout),
      ('If something goes wrong', p.dispute),
    ].where((s) => s.$2.trim().isNotEmpty).toList();
    final detailed = p.start.isNotEmpty || p.release.isNotEmpty;

    return Padding(
      key: ValueKey('escrow-service-$id'),
      padding: const EdgeInsets.only(bottom: 14),
      child: CcPanel(
        padding: EdgeInsets.zero,
        clip: true,
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
            child: Row(children: [
              // Its initial, not a shield or a tick: those read as "checked by
              // BROKA", and a service under review is not.
              ExcludeSemantics(child: ProviderLogo(name: p.name, size: 44)),
              const SizedBox(width: 12),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(p.name, style: CcText.title.copyWith(fontSize: 16.5, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 3),
                  Row(children: [
                    const Icon(Icons.language_rounded, size: 13, color: CcColors.blueInk),
                    const SizedBox(width: 4),
                    Flexible(
                      child: Text(p.site,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: CcColors.blueInk, fontSize: 12, fontWeight: FontWeight.w600)),
                    ),
                  ]),
                ]),
              ),
            ]),
          ),
          if (subtitle.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              child: Text(subtitle, style: CcText.bodyStrong.copyWith(fontSize: 13)),
            ),
          if (extra.isNotEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: caution
                  ? WarningLine(extra)
                  : Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(extra, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                    ),
            ),
          if (facts.isNotEmpty)
            // The facts in a well, as the store card's figures sit.
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 12, 12, 2),
              child: CcTile(
                padding: const EdgeInsets.fromLTRB(12, 12, 12, 4),
                child: Table(
                  columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
                  children: [
                    for (final (icon, label, value) in facts)
                      TableRow(children: [
                        Padding(
                          padding: const EdgeInsets.only(right: 12, bottom: 9),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            Icon(icon, size: 15, color: _escrowInk),
                            const SizedBox(width: 7),
                            Text(label, style: CcText.caption.copyWith(fontWeight: FontWeight.w700, height: 1.45)),
                          ]),
                        ),
                        Padding(
                          padding: const EdgeInsets.only(bottom: 9),
                          child: Text(_cap(value.trim()),
                              style: CcText.body.copyWith(color: CcColors.ink, fontSize: 12.5, height: 1.45)),
                        ),
                      ]),
                  ],
                ),
              ),
            ),
          if (detailed && steps.isNotEmpty) ...[
            const SizedBox(height: 10),
            const Divider(height: 1, thickness: 1, color: CcColors.hairline),
            InkWell(
              key: ValueKey('how-it-works-$id'),
              onTap: () => setState(() => _open = !_open),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 12, 12, 12),
                child: Row(children: [
                  const Icon(Icons.route_rounded, size: 17, color: CcColors.violetInk),
                  const SizedBox(width: 9),
                  Expanded(
                    child: Text('How a deal works on ${p.name}', style: const TextStyle(
                        color: CcColors.violetInk, fontSize: 13, fontWeight: FontWeight.w700)),
                  ),
                  AnimatedRotation(
                    turns: _open ? 0.5 : 0,
                    duration: BrokaMotion.of(context, const Duration(milliseconds: 200)),
                    child: const Icon(Icons.expand_more_rounded, size: 21, color: CcColors.violetInk),
                  ),
                ]),
              ),
            ),
            if (_open)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  for (final (label, value) in steps)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 11),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(label.toUpperCase(), style: CcText.eyebrow.copyWith(color: _escrowInk)),
                        const SizedBox(height: 3),
                        Text(_cap(value.trim()),
                            style: CcText.body.copyWith(color: CcColors.ink, fontSize: 12.5, height: 1.45)),
                      ]),
                    ),
                ]),
              ),
          ] else
            const SizedBox(height: 10),
          const Divider(height: 1, thickness: 1, color: CcColors.hairline),
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
            child: Column(children: [
              // Preparation is its own explicit action, never overloaded
              // onto "Open site".
              CcButton(
                key: ValueKey('prepare-$id'),
                label: 'Prepare a deal',
                icon: Icons.description_outlined,
                expand: true,
                onPressed: widget.onPrepare,
              ),
              const SizedBox(height: 10),
              Row(children: [
                // "Open site", not "Open <name>": a name like Kenya Escrow
                // came out as "Open Kenya ..." at half a phone's width. The
                // site is named under the name, above.
                Expanded(
                  child: CcButton(
                    key: ValueKey('open-$id'),
                    label: 'Open site',
                    icon: Icons.open_in_new_rounded,
                    kind: CcButtonKind.secondary,
                    expand: true,
                    compact: true,
                    onPressed: widget.onOpen,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: CcButton(
                    key: ValueKey('zeno-$id'),
                    label: 'Zeno, guide me',
                    icon: Icons.auto_awesome_rounded,
                    expand: true,
                    compact: true,
                    onPressed: widget.onZeno,
                  ),
                ),
              ]),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// The meet-and-check advice and the rest: one panel, each tip leading with
/// its point ("Land:", "Collecting in person?").
class _AdviceBox extends StatelessWidget {
  const _AdviceBox({required this.advice});
  final List<String> advice;

  @override
  Widget build(BuildContext context) => CcPanel(
        key: const Key('escrow-advice'),
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 6),
        child: Column(children: [
          for (final a in advice)
            Padding(
              padding: const EdgeInsets.only(bottom: 11),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(Icons.check_circle_rounded, size: 17, color: _escrow),
                ),
                const SizedBox(width: 10),
                Expanded(child: _LeadText(a, labels: true)),
              ]),
            ),
        ]),
      );
}


/// A hint, on the escrow screen, that Zeno's floating orb is there to help:
/// "Tap Zeno on the edge of your screen". Only while the orb is switched on
/// (Settings), and gone for good once the user closes it.
class ZenoOrbHint extends StatefulWidget {
  const ZenoOrbHint({super.key});

  static const _key = 'zeno.escrow_orb_hint_closed';

  @override
  State<ZenoOrbHint> createState() => _ZenoOrbHintState();
}

class _ZenoOrbHintState extends State<ZenoOrbHint> {
  bool _closed = true;

  @override
  void initState() {
    super.initState();
    () async {
      try {
        final prefs = await SharedPreferences.getInstance();
        final closed = prefs.getBool(ZenoOrbHint._key) ?? false;
        if (mounted && !closed) setState(() => _closed = false);
      } catch (_) {}
    }();
  }

  Future<void> _close() async {
    setState(() => _closed = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool(ZenoOrbHint._key, true);
    } catch (_) {}
  }

  @override
  Widget build(BuildContext context) => ValueListenableBuilder<bool>(
        valueListenable: ZenoLauncherPrefs.enabled,
        builder: (context, on, _) => AnimatedSize(
          duration: const Duration(milliseconds: 220),
          child: !on || _closed
              ? const SizedBox(width: double.infinity)
              : Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: Container(
                    key: const Key('zeno-orb-hint'),
                    padding: const EdgeInsets.fromLTRB(10, 10, 4, 10),
                    decoration: BoxDecoration(
                      borderRadius: BorderRadius.circular(18),
                      gradient: LinearGradient(colors: [
                        CcColors.violet.withOpacity(0.22),
                        CcColors.blue.withOpacity(0.14),
                      ]),
                      border: Border.all(color: CcColors.violet.withOpacity(0.5)),
                    ),
                    child: Row(children: [
                      const ZenoAvatar(size: 34, glow: true),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text.rich(
                          TextSpan(children: [
                            TextSpan(
                                text: 'Need a hand? ',
                                style: CcText.body.copyWith(color: CcColors.ink, fontWeight: FontWeight.w800)),
                            TextSpan(
                                text: 'Tap Zeno on the edge of your screen - I\'ll explain escrow or walk you '
                                    'through paying, step by step.',
                                style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.35)),
                          ]),
                        ),
                      ),
                      IconButton(
                        key: const Key('zeno-orb-hint-close'),
                        tooltip: 'Got it',
                        visualDensity: VisualDensity.compact,
                        onPressed: _close,
                        icon: const Icon(Icons.close_rounded, size: 18, color: CcColors.inkSoft),
                      ),
                    ]),
                  ),
                ),
        ),
      );
}
