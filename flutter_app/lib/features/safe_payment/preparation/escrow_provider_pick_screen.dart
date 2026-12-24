// Step after confirming a deal context when entering from a conversation
// (Flow A): choose which independent escrow service to prepare with.
//
// Providers come from the same SafePaymentRepository (GET /pricing/safe-payment)
// as the provider list - never a baked-in list. Fees, limits, site domain and
// review labels are shown as the server published them, unaltered.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/constellation_background.dart';
import '../../stores/presentation/command_center/command_center.dart';
import '../safe_payment.dart'
    show EscrowProvider, SafePaymentInfo, SafePaymentRepository, safePaymentRepository;
import '../transaction_preparation.dart';
import '../transaction_preparation_screen.dart';
import 'deal_context.dart';
import 'preparation_context_repository.dart';
import 'preparation_session.dart';

class EscrowProviderPickScreen extends StatefulWidget {
  const EscrowProviderPickScreen({
    super.key,
    required this.confirmedContext,
    required this.sessionId,
    required this.repository,
    this.safePayment,
    this.services = const PreparationServices(),
    this.animateBackground = true,
  });

  final EscrowDealContext confirmedContext;

  /// Carried from the review step so going back from preparation to this
  /// screen and picking again reuses one preparation session (and its draft).
  final String sessionId;
  final PreparationContextRepository repository;
  final SafePaymentRepository? safePayment;
  final PreparationServices services;
  final bool animateBackground;

  @override
  State<EscrowProviderPickScreen> createState() => _EscrowProviderPickScreenState();
}

class _EscrowProviderPickScreenState extends State<EscrowProviderPickScreen> {
  List<EscrowProvider> _providers = const [];
  bool _loading = true;
  String? _selectedId;

  @override
  void initState() {
    super.initState();
    (widget.safePayment ?? safePaymentRepository).fetch().then((info) {
      if (!mounted) return;
      setState(() {
        _providers = (info ?? SafePaymentInfo.offline).providers;
        _loading = false;
      });
    });
  }

  ProviderTarget? get _chosen {
    for (final p in _providers) {
      if (p.id == _selectedId || (p.id.isEmpty && p.name == _selectedId)) return p.target;
    }
    return null;
  }

  void _continue() {
    final target = _chosen;
    if (target == null) return;
    final session = PreparationSession.resume(
      id: widget.sessionId,
      context: widget.confirmedContext,
      target: target,
      repository: widget.repository,
      lifecycle: PreparationLifecycle.detailsConfirmed,
    );
    unawaited(session.persist(status: PreparationLifecycle.detailsConfirmed));
    Navigator.of(context).push(MaterialPageRoute<void>(
      settings: RouteSettings(name: preparationRouteFor(target.id)),
      builder: (_) => TransactionPreparationScreen(
        target: target,
        initialRole: session.initialTransactionRole,
        services: widget.services,
        session: session,
      ),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.confirmedContext;
    return Scaffold(
      key: const Key('provider-pick-screen'),
      backgroundColor: BrokaColors.bg,
      body: ConstellationBackground(
        animate: widget.animateBackground && !BrokaMotion.reduced(context),
        child: DecoratedBox(
          decoration: BoxDecoration(gradient: CcGradients.wash),
          child: Column(children: [
            CcCommandBar(
              leading: IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back_ios_new_rounded, color: CcColors.ink, size: 19),
                onPressed: () => Navigator.of(context).maybePop(),
              ),
              title: const CcGradientText('Select escrow provider',
                  colors: [CcColors.violet, CcColors.blue],
                  glow: CcColors.violet,
                  style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w900)),
              subtitle: Text('Independent services · not operated by BROKA',
                  style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
              child: CcPanel(
                key: const Key('provider-pick-deal-summary'),
                padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Deal context confirmed', style: CcText.caption.copyWith(color: CcColors.successInk)),
                  const SizedBox(height: 3),
                  Text('${c.itemDescription} · ${c.currency} ${formatDealAmount(c.agreedAmount ?? 0)}',
                      style: CcText.bodyStrong.copyWith(color: CcColors.ink, fontSize: 14)),
                  if (c.counterpartyName.isNotEmpty)
                    Text('With ${c.counterpartyName} · You are ${c.role == 'seller' ? 'Seller' : 'Buyer'}',
                        style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                ]),
              ),
            ),
            Expanded(
              child: _loading
                  ? const Center(child: CircularProgressIndicator())
                  : _providers.isEmpty
                      ? ListView(
                          padding: const EdgeInsets.all(16),
                          children: const [
                            CcNotice(
                              key: Key('providers-unavailable'),
                              tone: CcTone.warning,
                              icon: Icons.cloud_off_rounded,
                              text: 'Escrow providers could not be loaded from Broka right now. Connect to the internet and go back and try again - never use an escrow link someone sends you.',
                            ),
                          ],
                        )
                      : ListView.builder(
                          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
                          itemCount: _providers.length,
                          itemBuilder: (context, i) {
                            final p = _providers[i];
                            final id = p.id.isNotEmpty ? p.id : p.name;
                            final selected = _selectedId == p.id || _selectedId == id;
                            return Padding(
                              padding: const EdgeInsets.only(bottom: 10),
                              child: CcPanel(
                                key: ValueKey('provider-choice-$id'),
                                borderColor: selected ? CcColors.violet : null,
                                accent: selected ? CcColors.violet : null,
                                onTap: () => setState(() => _selectedId = p.id.isNotEmpty ? p.id : p.name),
                                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                                  Row(children: [
                                    Expanded(child: Text(p.name, style: CcText.titleSmall)),
                                    Icon(
                                      selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                                      size: 20,
                                      color: selected ? CcColors.violetInk : CcColors.inkMuted,
                                    ),
                                  ]),
                                  const SizedBox(height: 3),
                                  Text(p.site, style: CcText.caption.copyWith(color: CcColors.blueInk)),
                                  if (p.tagline.isNotEmpty) ...[
                                    const SizedBox(height: 5),
                                    Text(p.tagline, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                                  ],
                                  if (p.fees.isNotEmpty || p.limits.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 5),
                                      child: Text([
                                        if (p.fees.isNotEmpty) 'Fees: ${p.fees}',
                                        if (p.limits.isNotEmpty) 'Limits: ${p.limits}',
                                      ].join(' · '), style: CcText.caption.copyWith(fontSize: 11.5)),
                                    ),
                                  if (p.reviewLabel.isNotEmpty)
                                    Padding(
                                      padding: const EdgeInsets.only(top: 5),
                                      child: Text(p.reviewLabel,
                                          style: CcText.caption.copyWith(color: CcColors.warningInk, fontSize: 11)),
                                    ),
                                ]),
                              ),
                            );
                          },
                        ),
            ),
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.fromLTRB(16, 8, 16, 14),
                child: CcButton(
                  key: const Key('prepare-with-provider'),
                  label: 'Prepare deal',
                  icon: Icons.arrow_forward_rounded,
                  expand: true,
                  onPressed: _chosen == null ? null : _continue,
                ),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}
