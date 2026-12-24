// Entry into the escrow deal-preparation journey: establish the deal context
// and keep it attached to the preparation session from start to finish.
//
// Two entry modes:
//   * Flow A (`conversation` supplied): from a conversation's Escrow button.
//     Counterparty is already identified; shows a single relevant deal for
//     confirmation, a choice list when several exist, or a clear "Prepare new
//     deal with <name>" path when none exist. Selecting/confirming the context
//     leads to Review deal context, then provider selection, then preparation.
//   * Flow B (`target` supplied): from a provider card's "Prepare a deal".
//     Offers Use an existing deal, Prepare a new deal, and Visit provider
//     website instead. Provider stays fixed through review into preparation.
import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/constellation_background.dart';
import '../../stores/presentation/command_center/command_center.dart';
import '../safe_payment.dart' show SafePaymentRepository;
import '../transaction_preparation.dart' show ProviderTarget;
import 'deal_context.dart';
import 'deal_context_review_screen.dart';
import 'escrow_external_site.dart';
import 'preparation_context_repository.dart';

class DealContextEntryScreen extends StatefulWidget {
  const DealContextEntryScreen({
    super.key,
    this.conversation,
    this.target,
    this.repository,
    this.safePayment,
    this.openUrl,
    this.legacyPaymentBuilder,
    this.animateBackground = true,
  }) : assert(conversation != null || target != null,
            'Either a conversation context or a provider target is required');

  final EscrowConversationContext? conversation;
  final ProviderTarget? target;
  final PreparationContextRepository? repository;
  final SafePaymentRepository? safePayment;
  final Future<bool> Function(Uri uri)? openUrl;

  /// Optional legacy Broka-escrow pay panel (`_buildPaymentPanel`) shown
  /// below the external-preparation choices when payments are shown, so
  /// BROKA's own in-app escrow payment stays reachable where it was.
  final Widget Function()? legacyPaymentBuilder;
  final bool animateBackground;

  @override
  State<DealContextEntryScreen> createState() => _DealContextEntryScreenState();
}

class _DealContextEntryScreenState extends State<DealContextEntryScreen> {
  late final PreparationContextRepository _repo =
      widget.repository ?? PreparationContextRepository();

  List<EscrowDealContext>? _candidates;
  EscrowDealContext? _selected;
  bool _loading = true;
  bool _showExistingList = false;
  bool _startingNew = false;

  bool get _fromConversation => widget.conversation != null;

  @override
  void initState() {
    super.initState();
    _loadCandidates();
  }

  Future<void> _loadCandidates() async {
    final conv = widget.conversation;
    final list = await _repo.fetchCandidates(
      counterpartyId: conv?.counterpartyId,
      listingId: conv?.listingId,
      storeId: conv?.storeId,
    );
    if (conv != null && list.length == 1) {
      list[0] = await _repo.enrichSelected(list[0]);
    }
    if (!mounted) return;
    setState(() {
      _candidates = list;
      _loading = false;
    });
  }

  Future<EscrowDealContext> _fullContext(EscrowDealContext c) async {
    if (c.orderId != null || (c.dealId != null && !c.hasItem)) {
      return _repo.enrichSelected(c);
    }
    return c;
  }

  Future<void> _openReview(
    EscrowDealContext dealContext, {
    required bool forNewDeal,
  }) async {
    final full = forNewDeal ? dealContext : await _fullContext(dealContext);
    if (!mounted) return;
    await Navigator.of(context).push(MaterialPageRoute<void>(
      settings: const RouteSettings(name: '/review-deal-context'),
      builder: (_) => DealContextReviewScreen(
        initialContext: full,
        repository: _repo,
        provider: widget.target,
        forNewDeal: forNewDeal,
        safePayment: widget.safePayment,
        openUrl: widget.openUrl,
        conversationContextNote: widget.conversation != null
            ? _conversationNote(widget.conversation!)
            : null,
      ),
    ));
  }

  String? _conversationNote(EscrowConversationContext conv) {
    if (conv.listingName.trim().isNotEmpty) {
      return 'Conversation context: ${conv.listingName} (a chat about a listing is not by itself an agreed deal).';
    }
    if (conv.storeName.trim().isNotEmpty) {
      return 'From your chat with ${conv.storeName}.';
    }
    return null;
  }

  Future<void> _startNewFromConversation() async {
    final conv = widget.conversation!;
    if (_startingNew) return;
    setState(() => _startingNew = true);
    final phone = await _repo.accessibleCounterpartyPhone(conv.counterpartyId);
    if (!mounted) return;
    setState(() => _startingNew = false);
    // Item and amount stay EMPTY on purpose: a conversation and its listing
    // price do not tell us what was agreed. Role stays unconfirmed too.
    final ctx = EscrowDealContext(
      listingId: conv.listingId,
      storeId: conv.storeId,
      conversationListingId: conv.listingId,
      conversationStoreId: conv.storeId,
      counterpartyId: conv.counterpartyId,
      counterpartyName: conv.counterpartyName,
      counterpartyPhone: phone,
      itemDescription: '',
      agreedAmount: null,
      currency: 'KES',
      role: null,
      isExisting: false,
    );
    await _openReview(ctx, forNewDeal: true);
  }

  Future<void> _startNewFromProvider() => _openReview(
        const EscrowDealContext(
          itemDescription: '',
          agreedAmount: null,
          currency: 'KES',
          role: null,
          isExisting: false,
        ),
        forNewDeal: true,
      );

  Future<void> _visitSiteInstead() async {
    final target = widget.target!;
    await launchExternalEscrowSite(
      context,
      websiteUrl: target.websiteUrl,
      domain: target.domain,
      providerName: target.name,
      openUrl: widget.openUrl,
    );
  }

  @override
  Widget build(BuildContext context) {
    final title = _fromConversation
        ? 'Escrow with ${widget.conversation!.counterpartyName.trim().isNotEmpty ? widget.conversation!.counterpartyName.trim() : 'this contact'}'
        : 'Prepare a deal';
    final subtitle = widget.target != null
        ? 'Provider: ${widget.target!.name}'
        : 'Select or confirm the deal first';

    return PopScope(
      canPop: !_showExistingList,
      onPopInvokedWithResult: (didPop, result) {
        if (!didPop) setState(() => _showExistingList = false);
      },
      child: Scaffold(
        key: const Key('deal-context-entry-screen'),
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
                  onPressed: () {
                    if (_showExistingList) {
                      setState(() => _showExistingList = false);
                    } else {
                      Navigator.of(context).maybePop();
                    }
                  },
                ),
                title: CcGradientText(title,
                    maxLines: 1,
                    colors: const [CcColors.violet, CcColors.blue],
                    glow: CcColors.violet,
                    style: const TextStyle(fontSize: 18, height: 1.15, fontWeight: FontWeight.w900)),
                subtitle: Text(subtitle,
                    style: CcText.caption.copyWith(color: CcColors.inkSoft)),
              ),
              Expanded(
                child: SingleChildScrollView(
                  padding: EdgeInsets.fromLTRB(16, 6, 16, 36 + MediaQuery.paddingOf(context).bottom),
                  child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                    if (_fromConversation) ..._conversationBody() else ..._providerBody(),
                    if (widget.legacyPaymentBuilder != null) ...[
                      const SizedBox(height: 20),
                      const Divider(color: CcColors.hairline, height: 1),
                      const SizedBox(height: 12),
                      Text('Or pay into BROKA escrow', style: CcText.caption.copyWith(color: CcColors.inkMuted)),
                      const SizedBox(height: 8),
                      widget.legacyPaymentBuilder!(),
                    ],
                  ]),
                ),
              ),
            ]),
          ),
        ),
      ),
    );
  }

  List<Widget> _conversationBody() {
    final conv = widget.conversation!;
    final name = conv.counterpartyName.trim().isNotEmpty ? conv.counterpartyName.trim() : 'this person';
    final candidates = _candidates ?? const <EscrowDealContext>[];

    return [
      CcPanel(
        key: const Key('flow-a-counterparty-card'),
        accent: CcColors.violet,
        child: Row(children: [
          CircleAvatar(
            radius: 20,
            backgroundColor: CcColors.violet.withOpacity(0.2),
            child: Text(
              name.isNotEmpty ? name[0].toUpperCase() : '?',
              style: const TextStyle(color: CcColors.violetInk, fontWeight: FontWeight.w900),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Other participant: $name', key: const Key('flow-a-counterparty-name'),
                style: CcText.titleSmall),
            Text(
              conv.counterpartyId != null && conv.counterpartyId!.isNotEmpty
                  ? 'Reusing this chat contact - no need to select them again'
                  : 'Counterparty of this conversation',
              style: CcText.caption.copyWith(color: CcColors.inkSoft, fontSize: 11.5),
            ),
          ])),
        ]),
      ),
      const SizedBox(height: 14),
      Text('Select or confirm deal', style: CcText.title.copyWith(fontSize: 16.5)),
      const SizedBox(height: 6),
      Text(
        "A conversation is not necessarily a deal. We only show deals recorded for this ${conv.listingId != null ? 'listing' : conv.storeId != null ? 'shop' : 'contact'} with $name.",
        style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
      ),
      const SizedBox(height: 14),
      if (_loading)
        const Padding(
          padding: EdgeInsets.symmetric(vertical: 32),
          child: Center(child: CircularProgressIndicator()),
        )
      else if (candidates.isEmpty) ...[
        CcPanel(
          key: const Key('no-existing-deals'),
          tone: CcTone.info,
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('No deal recorded with $name yet', style: CcText.titleSmall),
            const SizedBox(height: 6),
            Text(
              "We couldn't find a matching recorded deal here. Prepare a new deal with $name and fill in only what you know.",
              style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
            ),
          ]),
        ),
        const SizedBox(height: 14),
        CcButton(
          key: const Key('prepare-new-deal'),
          label: 'Prepare new deal with $name',
          icon: Icons.add_rounded,
          expand: true,
          busy: _startingNew,
          onPressed: _startNewFromConversation,
        ),
      ] else ...[
        if (candidates.length == 1) ...[
          Text('We found one relevant deal with $name. Confirm it or correct its details.',
              style: CcText.caption.copyWith(color: CcColors.inkSoft)),
          const SizedBox(height: 10),
          _candidateCard(candidates.first, selected: true, showRadio: false),
          const SizedBox(height: 12),
          CcButton(
            key: const Key('confirm-existing-deal'),
            label: 'Confirm deal',
            icon: Icons.fact_check_rounded,
            expand: true,
            onPressed: () => _openReview(candidates.first, forNewDeal: false),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('prepare-new-deal'),
              onPressed: _startingNew ? null : _startNewFromConversation,
              child: Text('Or prepare a new deal with $name'),
            ),
          ),
        ] else ...[
          Text('Several deals involve $name. Choose the intended one - they are not merged.',
              key: const Key('multiple-deals-prompt'),
              style: CcText.bodyStrong.copyWith(color: CcColors.warningInk, fontSize: 13)),
          const SizedBox(height: 10),
          for (final c in candidates)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _candidateCard(c, selected: _selected?.stableKey == c.stableKey, showRadio: true),
            ),
          CcButton(
            key: const Key('confirm-selected-deal'),
            label: 'Continue with selected deal',
            icon: Icons.arrow_forward_rounded,
            expand: true,
            onPressed: _selected == null
                ? null
                : () => _openReview(_selected!, forNewDeal: false),
          ),
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton(
              key: const Key('prepare-new-deal'),
              onPressed: _startingNew ? null : _startNewFromConversation,
              child: Text('Or prepare a new deal with $name'),
            ),
          ),
        ],
      ],
    ];
  }

  List<Widget> _providerBody() {
    final target = widget.target!;
    return [
      CcPanel(
        key: const Key('flow-b-provider-card'),
        accent: BrokaColors.neonGreen,
        glow: true,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text('Provider: ${target.name}', style: CcText.title.copyWith(fontSize: 17)),
          const SizedBox(height: 3),
          Text(target.site, style: CcText.caption.copyWith(color: CcColors.blueInk)),
          if (target.reviewLabel.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: 5),
              child: Text(target.reviewLabel,
                  style: CcText.caption.copyWith(color: CcColors.warningInk, fontSize: 11.5)),
            ),
          const SizedBox(height: 6),
          Text('This provider stays with your preparation even if you step back to change the deal.',
              style: CcText.caption.copyWith(color: CcColors.inkSoft)),
        ]),
      ),
      const SizedBox(height: 18),
      if (!_showExistingList) ...[
        Text('Which deal are you preparing?', style: CcText.title.copyWith(fontSize: 17)),
        const SizedBox(height: 10),
        _choiceCard(
          key: const Key('use-existing-deal'),
          icon: Icons.folder_open_rounded,
          title: 'Use an existing deal',
          body: _loading
              ? 'Checking your recorded deals on Broka…'
              : (_candidates?.isEmpty ?? false)
                  ? 'None recorded yet - see options to prepare a new one.'
                  : 'Pick from deals or orders recorded on Broka.',
          onTap: () => setState(() {
            _selected = null;
            _showExistingList = true;
          }),
        ),
        const SizedBox(height: 10),
        _choiceCard(
          key: const Key('prepare-new-deal'),
          icon: Icons.add_box_outlined,
          title: 'Prepare a new deal',
          body: 'For a transaction not yet recorded on Broka. You fill in the details.',
          onTap: _startNewFromProvider,
        ),
        const SizedBox(height: 10),
        _choiceCard(
          key: const Key('visit-provider-instead'),
          icon: Icons.open_in_new_rounded,
          title: 'Visit provider website instead',
          body: 'Open ${target.site} directly in your browser without preparing anything here.',
          onTap: _visitSiteInstead,
        ),
      ] else ...[
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            key: const Key('back-to-choices'),
            onPressed: () => setState(() => _showExistingList = false),
            icon: const Icon(Icons.arrow_back_rounded, size: 17),
            label: const Text('Back to choices'),
          ),
        ),
        const SizedBox(height: 6),
        Text('Your existing deals', style: CcText.title.copyWith(fontSize: 17)),
        const SizedBox(height: 8),
        if (_loading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 24),
            child: Center(child: CircularProgressIndicator()),
          )
        else if ((_candidates ?? const []).isEmpty) ...[
          CcPanel(
            key: const Key('no-existing-deals'),
            tone: CcTone.info,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Text('No existing deals found', style: CcText.titleSmall),
              const SizedBox(height: 6),
              Text(
                "You have no deals or orders recorded on Broka to pick from. Prepare a new deal below and supply its details - visiting the provider site never creates one.",
                style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
              ),
            ]),
          ),
          const SizedBox(height: 12),
          CcButton(
            key: const Key('prepare-new-deal-empty'),
            label: 'Prepare a new deal',
            icon: Icons.add_rounded,
            expand: true,
            onPressed: _startNewFromProvider,
          ),
        ] else ...[
          for (final c in (_candidates ?? const <EscrowDealContext>[]))
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: _candidateCard(c, selected: _selected?.stableKey == c.stableKey, showRadio: true),
            ),
          const SizedBox(height: 4),
          CcButton(
            key: const Key('confirm-selected-deal'),
            label: 'Continue with selected deal',
            icon: Icons.arrow_forward_rounded,
            expand: true,
            onPressed: _selected == null
                ? null
                : () => _openReview(_selected!, forNewDeal: false),
          ),
        ],
      ],
    ];
  }

  Widget _choiceCard({
    required Key key,
    required IconData icon,
    required String title,
    required String body,
    required VoidCallback onTap,
  }) =>
      CcPanel(
        key: key,
        onTap: onTap,
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Icon(icon, color: CcColors.violetInk, size: 24),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(title, style: CcText.titleSmall),
            const SizedBox(height: 4),
            Text(body, style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.4)),
          ])),
          const Icon(Icons.chevron_right_rounded, color: CcColors.inkMuted),
        ]),
      );

  Widget _candidateCard(EscrowDealContext c, {required bool selected, required bool showRadio}) {
    final amount = c.agreedAmount == null
        ? 'Amount: Still needed'
        : 'Amount: ${c.currency} ${formatDealAmount(c.agreedAmount!)}';
    final item = c.itemDescription.trim().isEmpty
        ? 'Item: Still needed'
        : 'Item: ${c.itemDescription}';
    final datePart = (c.createdAtIso != null && c.createdAtIso!.length >= 10)
        ? ' · ${c.createdAtIso!.substring(0, 10)}'
        : '';
    return CcPanel(
      key: ValueKey('candidate-card-${c.stableKey}'),
      onTap: () => setState(() => _selected = c),
      borderColor: selected ? CcColors.violet : null,
      accent: selected ? CcColors.violet : null,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Expanded(child: Text(item, style: CcText.bodyStrong.copyWith(color: CcColors.ink))),
          if (showRadio)
            Icon(selected ? Icons.radio_button_checked_rounded : Icons.radio_button_off_rounded,
                size: 19, color: selected ? CcColors.violetInk : CcColors.inkMuted),
        ]),
        const SizedBox(height: 5),
        Text(amount, style: CcText.body.copyWith(color: CcColors.cyan, fontSize: 13)),
        const SizedBox(height: 4),
        Text('With ${c.counterpartyName.isNotEmpty ? c.counterpartyName : 'counterparty not named'}',
            style: CcText.caption.copyWith(color: CcColors.inkSoft)),
        if (c.statusLabel.isNotEmpty || datePart.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('${c.statusLabel}$datePart',
                style: CcText.caption.copyWith(color: CcColors.violetInk, fontSize: 11.5)),
          ),
        if (c.role == 'buyer' || c.role == 'seller')
          Padding(
            padding: const EdgeInsets.only(top: 3),
            child: Text('You are recorded as ${c.role == 'buyer' ? 'buyer' : 'seller'}',
                style: CcText.caption.copyWith(color: CcColors.successInk, fontSize: 11)),
          ),
      ]),
    );
  }
}
