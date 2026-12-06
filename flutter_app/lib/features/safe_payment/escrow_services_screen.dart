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
// Everything about a service comes from GET /pricing/safe-payment, as the
// service publishes it. Offline there is NO list of services - the app does not
// carry one (SafePaymentInfo.offline): a list baked into a release named a
// provider BROKA later suspended. The comparison screen
// (provider_comparison_screen.dart) is where services are compared, with fees,
// limits and when BROKA last checked each of them.

import 'package:flutter/material.dart';

import '../../main.dart';
import '../../widgets/chat_ambient_background.dart';
import 'escrow_explainer_card.dart';
import 'provider_comparison_screen.dart';
import 'provider_widgets.dart';
import 'safe_payment.dart';

class EscrowServicesScreen extends StatefulWidget {
  const EscrowServicesScreen({super.key, this.repository, this.openUrl, this.onZeno});

  final SafePaymentRepository? repository;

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

  void _zeno(String prompt) =>
      widget.onZeno != null ? widget.onZeno!(prompt) : openZenoEscrowGuide(context, prompt: prompt);

  @override
  Widget build(BuildContext context) {
    final info = _info ?? SafePaymentInfo.offline;
    final providers = info.providers;
    final beats = info.howEscrowWorks.isNotEmpty ? info.howEscrowWorks : SafePaymentInfo.offline.howEscrowWorks;
    final rules = info.escrowRules.isNotEmpty ? info.escrowRules : SafePaymentInfo.offline.escrowRules;
    return ChatAmbientBackground(
      intensity: 0.85,
      child: Scaffold(
        backgroundColor: Colors.transparent,
        appBar: AppBar(
          backgroundColor: BrokaColors.bg.withOpacity(0.55),
          elevation: 0,
          scrolledUnderElevation: 0,
          title: const Text('PAY WITH ESCROW',
              style: TextStyle(fontSize: 13, letterSpacing: 1.5,
                  fontWeight: FontWeight.w900, color: BrokaColors.textHigh)),
          centerTitle: false,
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 40),
          children: [
            // First, so all of it is on the first screen of any phone held
            // upright, and it plays right here.
            const EscrowExplainerCard(),
            const SizedBox(height: 14),
            _Hero(onBuyer: () => _zeno(zenoEscrowPrompt),
                onSeller: () => _zeno('How do I get paid through escrow?'),
                zenoHelp: info.zenoHelp),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              key: const Key('open-comparison'),
              onPressed: () => Navigator.of(context).push(MaterialPageRoute<void>(
                builder: (_) => ProviderComparisonScreen(openUrl: widget.openUrl, onZeno: widget.onZeno),
              )),
              icon: const Icon(Icons.compare_arrows_rounded, size: 18),
              label: const Text('Compare fees, limits and protection'),
              style: OutlinedButton.styleFrom(
                foregroundColor: BrokaColors.textHigh,
                padding: const EdgeInsets.symmetric(vertical: 14),
                side: BorderSide(color: BrokaColors.neonGreen.withOpacity(0.6)),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
              ),
            ),
            const SizedBox(height: 24),
            // Not "How escrow works" again: that is the video's title, above.
            const _Heading('Escrow, step by step'),
            _Steps(beats: beats),
            const SizedBox(height: 16),
            _RulesBox(rules: rules),
            const SizedBox(height: 24),
            _Heading(
              _loading ? 'Escrow services in Kenya…' : 'Escrow services in Kenya',
              sub: 'Pick one with the other person and agree it in the BROKA chat. Not sure which? '
                  'Zeno helps you choose.',
            ),
            if (providers.isEmpty && !_loading)
              const Padding(
                key: Key('providers-unavailable'),
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                  'The list of escrow services could not be loaded just now. BROKA does not keep one on your '
                  "phone that could be out of date. Connect to the internet and try again - and don't use an "
                  'escrow link someone sends you in its place.',
                  style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.45),
                ),
              ),
            for (final p in providers)
              _ProviderCard(
                provider: p,
                onOpen: () => openEscrowSite(context, p.url, openUrl: widget.openUrl),
                onZeno: () => _zeno('Walk me through paying with ${p.name}'),
              ),
            if (info.advice.isNotEmpty) ...[
              const SizedBox(height: 12),
              const _Heading('More ways to stay safe'),
              _AdviceBox(advice: info.advice),
            ],
            if (info.disclaimer.isNotEmpty) ...[
              const SizedBox(height: 16),
              DisclosureBox(notice: info.disclaimer, compact: true),
            ],
          ],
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
          TextSpan(text: '$lead ', style: const TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w700)),
        TextSpan(text: rest, style: TextStyle(color: lead.isEmpty ? BrokaColors.textHigh : BrokaColors.textMid)),
      ]),
      style: const TextStyle(fontSize: 12.5, height: 1.45),
    );
  }
}

class _Heading extends StatelessWidget {
  const _Heading(this.text, {this.sub});
  final String text;
  final String? sub;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(text, style: const TextStyle(
              color: BrokaColors.textHigh, fontSize: 16, fontWeight: FontWeight.w800)),
          if (sub != null)
            Padding(
              padding: const EdgeInsets.only(top: 3),
              child: Text(sub!, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.45)),
            ),
        ]),
      );
}

/// The quiet panel the steps, the services and the tips sit on. Opaque: the
/// ambient background's lines ran through the words of a see-through one.
BoxDecoration _panel({Color? border}) => BoxDecoration(
      color: BrokaColors.bgCard,
      borderRadius: BorderRadius.circular(16),
      border: Border.all(color: border ?? BrokaColors.border),
    );

class _Hero extends StatelessWidget {
  const _Hero({required this.onBuyer, required this.onSeller, required this.zenoHelp});
  final VoidCallback onBuyer;
  final VoidCallback onSeller;
  final String zenoHelp;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.all(18),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: LinearGradient(
            begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: [BrokaColors.neonGreen.withOpacity(0.22), BrokaColors.bgCard, BrokaColors.neonPurple.withOpacity(0.18)],
          ),
          border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.55), width: 1.4),
          boxShadow: [BoxShadow(color: BrokaColors.neonGreen.withOpacity(0.18), blurRadius: 24)],
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Row(children: [
            Icon(Icons.shield_rounded, color: BrokaColors.neonGreen, size: 30),
            SizedBox(width: 10),
            Expanded(
              child: Text('Pay safely with escrow',
                  style: TextStyle(color: BrokaColors.textHigh, fontSize: 21, fontWeight: FontWeight.w900)),
            ),
          ]),
          const SizedBox(height: 10),
          const Text(
            "BROKA doesn't take payments itself yet. These independent services hold the buyer's "
            'money and pay the seller only once the buyer has what they paid for.',
            style: TextStyle(color: BrokaColors.textHigh, fontSize: 13.5, height: 1.45),
          ),
          if (zenoHelp.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(zenoHelp, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.4)),
          ],
          const SizedBox(height: 14),
          ZenoGuideButton(onTap: onBuyer),
          const SizedBox(height: 6),
          Center(
            child: TextButton(
              onPressed: onSeller,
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
  Widget build(BuildContext context) => Container(
        key: const Key('escrow-steps'),
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
        decoration: _panel(),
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
              width: 28, height: 28,
              alignment: Alignment.center,
              decoration: BoxDecoration(shape: BoxShape.circle, color: BrokaColors.neonGreen.withOpacity(0.16),
                  border: Border.all(color: BrokaColors.neonGreen.withOpacity(0.7))),
              child: Text('$number', style: const TextStyle(
                  color: BrokaColors.neonGreen, fontSize: 12.5, fontWeight: FontWeight.w900)),
            ),
            if (!last)
              Expanded(
                child: Container(
                  width: 2,
                  margin: const EdgeInsets.symmetric(vertical: 4),
                  decoration: BoxDecoration(
                    color: BrokaColors.neonGreen.withOpacity(0.3),
                    borderRadius: BorderRadius.circular(1),
                  ),
                ),
              ),
          ]),
          const SizedBox(width: 12),
          Expanded(
            child: Padding(
              padding: EdgeInsets.only(top: 4, bottom: last ? 10 : 16),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(beat.title, style: const TextStyle(
                    color: BrokaColors.textHigh, fontSize: 13.5, fontWeight: FontWeight.w700)),
                if (beat.detail.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Text(beat.detail, style: const TextStyle(
                        color: BrokaColors.textMid, fontSize: 12.5, height: 1.4)),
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
  Widget build(BuildContext context) => Container(
        key: const Key('escrow-rules'),
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 6),
        decoration: BoxDecoration(
          // Opaque, as the panels are: red over the dark, not over the lines.
          color: Color.alphaBlend(BrokaColors.danger.withOpacity(0.09), BrokaColors.bgMid),
          borderRadius: BorderRadius.circular(16),
          border: Border.all(color: BrokaColors.danger.withOpacity(0.35)),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Container(
              width: 30, height: 30,
              decoration: BoxDecoration(shape: BoxShape.circle, color: BrokaColors.danger.withOpacity(0.15)),
              child: const Icon(Icons.warning_amber_rounded, color: BrokaColors.danger, size: 17),
            ),
            const SizedBox(width: 10),
            const Text('Before you pay', style: TextStyle(
                color: BrokaColors.textHigh, fontSize: 15, fontWeight: FontWeight.w800)),
          ]),
          const SizedBox(height: 12),
          for (final r in rules)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Container(
                  width: 6, height: 6,
                  margin: const EdgeInsets.only(top: 7, left: 4, right: 12),
                  decoration: const BoxDecoration(shape: BoxShape.circle, color: BrokaColors.danger),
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
  const _ProviderCard({required this.provider, required this.onOpen, required this.onZeno});
  final EscrowProvider provider;
  final VoidCallback onOpen;
  final VoidCallback onZeno;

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

    return Container(
      key: ValueKey('escrow-service-$id'),
      margin: const EdgeInsets.only(bottom: 12),
      decoration: _panel(border: BrokaColors.neonGreen.withOpacity(0.25)),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 0),
          child: Row(children: [
            // Its initial, not a shield or a tick: those read as "checked by
            // BROKA", and a service under review is not.
            ExcludeSemantics(child: ProviderLogo(name: p.name, size: 40)),
            const SizedBox(width: 12),
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(p.name, style: const TextStyle(
                    color: BrokaColors.textHigh, fontSize: 16, fontWeight: FontWeight.w900)),
                const SizedBox(height: 1),
                Text(p.site, style: const TextStyle(color: BrokaColors.neonBlue, fontSize: 12)),
              ]),
            ),
          ]),
        ),
        if (subtitle.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 10, 14, 0),
            child: Text(subtitle, style: const TextStyle(
                color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w600, height: 1.4)),
          ),
        if (extra.isNotEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 14),
            child: caution
                ? WarningLine(extra)
                : Padding(
                    padding: const EdgeInsets.only(top: 4),
                    child: Text(extra, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12, height: 1.4)),
                  ),
          ),
        if (facts.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 12, 14, 4),
            child: Table(
              columnWidths: const {0: IntrinsicColumnWidth(), 1: FlexColumnWidth()},
              children: [
                for (final (icon, label, value) in facts)
                  TableRow(children: [
                    Padding(
                      padding: const EdgeInsets.only(right: 12, bottom: 8),
                      child: Row(mainAxisSize: MainAxisSize.min, children: [
                        Icon(icon, size: 15, color: BrokaColors.neonGreen),
                        const SizedBox(width: 6),
                        Text(label, style: const TextStyle(
                            color: BrokaColors.textMid, fontSize: 12, fontWeight: FontWeight.w700, height: 1.45)),
                      ]),
                    ),
                    Padding(
                      padding: const EdgeInsets.only(bottom: 8),
                      child: Text(_cap(value.trim()), style: const TextStyle(
                          color: BrokaColors.textHigh, fontSize: 12.5, height: 1.45)),
                    ),
                  ]),
              ],
            ),
          ),
        if (detailed && steps.isNotEmpty) ...[
          const Divider(height: 1, thickness: 1, color: BrokaColors.border),
          InkWell(
            key: ValueKey('how-it-works-$id'),
            onTap: () => setState(() => _open = !_open),
            child: Padding(
              padding: const EdgeInsets.fromLTRB(14, 11, 10, 11),
              child: Row(children: [
                const Icon(Icons.route_rounded, size: 16, color: BrokaColors.neonPurple),
                const SizedBox(width: 8),
                Expanded(
                  child: Text('How a deal works on ${p.name}', style: const TextStyle(
                      color: BrokaColors.neonPurple, fontSize: 12.5, fontWeight: FontWeight.w700)),
                ),
                AnimatedRotation(
                  turns: _open ? 0.5 : 0,
                  duration: const Duration(milliseconds: 200),
                  child: const Icon(Icons.expand_more_rounded, size: 20, color: BrokaColors.neonPurple),
                ),
              ]),
            ),
          ),
          if (_open)
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 0, 14, 4),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                for (final (label, value) in steps)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(label.toUpperCase(), style: const TextStyle(
                          color: BrokaColors.neonGreen, fontSize: 10.5, fontWeight: FontWeight.w800, letterSpacing: 0.6)),
                      const SizedBox(height: 2),
                      Text(_cap(value.trim()), style: const TextStyle(
                          color: BrokaColors.textHigh, fontSize: 12.5, height: 1.45)),
                    ]),
                  ),
              ]),
            ),
        ],
        const Divider(height: 1, thickness: 1, color: BrokaColors.border),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 14),
          child: Row(children: [
            // "Open site", not "Open <name>": a name like Kenya Escrow came
            // out as "Open Kenya ..." at half a phone's width. The site is
            // named under the name, above.
            Expanded(
              child: OutlinedButton.icon(
                key: ValueKey('open-$id'),
                onPressed: widget.onOpen,
                icon: const Icon(Icons.open_in_new_rounded, size: 16),
                label: const Text('Open site', overflow: TextOverflow.ellipsis),
                style: OutlinedButton.styleFrom(
                  foregroundColor: BrokaColors.textHigh,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                  side: BorderSide(color: BrokaColors.neonBlue.withOpacity(0.6)),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: FilledButton.icon(
                key: ValueKey('zeno-$id'),
                onPressed: widget.onZeno,
                icon: const Icon(Icons.auto_awesome_rounded, size: 16),
                label: const Text('Zeno, guide me', overflow: TextOverflow.ellipsis),
                style: FilledButton.styleFrom(
                  backgroundColor: BrokaColors.neonPurple,
                  foregroundColor: Colors.white,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 12),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                ),
              ),
            ),
          ]),
        ),
      ]),
    );
  }
}

/// The meet-and-check advice and the rest: one panel, each tip leading with
/// its point ("Land:", "Collecting in person?").
class _AdviceBox extends StatelessWidget {
  const _AdviceBox({required this.advice});
  final List<String> advice;

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('escrow-advice'),
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 4),
        decoration: _panel(),
        child: Column(children: [
          for (final a in advice)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(Icons.check_circle_rounded, size: 16, color: BrokaColors.neonGreen),
                ),
                const SizedBox(width: 10),
                Expanded(child: _LeadText(a, labels: true)),
              ]),
            ),
        ]),
      );
}
