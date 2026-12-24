// Review and confirm the deal context before preparing it.
//
// Everything prefilled here came from an existing Deal/StoreOrder row or was
// typed by the user; every field can be corrected. Missing item, amount or
// role is marked "Still needed" - never filled with a listing price or a
// guess. Role is explicit: preselected only when an existing record's buyer
// or seller id establishes it, otherwise chosen by the user.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../widgets/constellation_background.dart';
import '../../stores/presentation/command_center/command_center.dart';
import '../safe_payment.dart' show SafePaymentRepository;
import '../transaction_preparation.dart';
import '../transaction_preparation_screen.dart';
import 'deal_context.dart';
import 'escrow_external_site.dart';
import 'escrow_provider_pick_screen.dart';
import 'preparation_context_repository.dart';
import 'preparation_session.dart';

class DealContextReviewScreen extends StatefulWidget {
  const DealContextReviewScreen({
    super.key,
    required this.initialContext,
    required this.repository,
    this.provider,
    this.forNewDeal = false,
    this.conversationContextNote,
    this.safePayment,
    this.openUrl,
    this.animateBackground = true,
  });

  final EscrowDealContext initialContext;
  final PreparationContextRepository repository;

  /// Set in Flow B (provider chosen on the provider list): preserved as-is
  /// through confirmation into preparation. Null in Flow A, where provider
  /// selection follows context confirmation.
  final ProviderTarget? provider;

  final bool forNewDeal;
  final String? conversationContextNote;
  final SafePaymentRepository? safePayment;
  final Future<bool> Function(Uri uri)? openUrl;
  final bool animateBackground;

  @override
  State<DealContextReviewScreen> createState() => _DealContextReviewScreenState();
}

class _DealContextReviewScreenState extends State<DealContextReviewScreen> {
  late final TextEditingController _item;
  late final TextEditingController _amount;
  late final TextEditingController _currency;
  late final TextEditingController _name;
  late final TextEditingController _phone;

  // One stable session id per mounted review flow: pressing Confirm again
  // after returning from a later step updates the same preparation record.
  late final String _sessionId = newPreparationSessionId();

  String? _role;
  String? _itemError;
  String? _amountError;
  String? _roleError;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    final c = widget.initialContext;
    _item = TextEditingController(text: c.itemDescription);
    _amount = TextEditingController(
        text: c.agreedAmount == null ? '' : formatDealAmount(c.agreedAmount!).replaceAll(',', ''));
    _currency = TextEditingController(text: c.currency.isEmpty ? 'KES' : c.currency);
    _name = TextEditingController(text: c.counterpartyName);
    _phone = TextEditingController(text: c.counterpartyPhone ?? '');
    _role = c.hasRole ? c.role : null;
  }

  @override
  void dispose() {
    _item.dispose();
    _amount.dispose();
    _currency.dispose();
    _name.dispose();
    _phone.dispose();
    super.dispose();
  }

  Future<void> _confirm() async {
    final itemText = _item.text.trim();
    final rawAmount = _amount.text.replaceAll(',', '').trim();
    final parsed = double.tryParse(rawAmount);
    final roleMissing = _role != 'buyer' && _role != 'seller';

    setState(() {
      _itemError = itemText.isEmpty ? 'Add the item or service for this deal.' : null;
      _amountError = (parsed == null || parsed <= 0)
          ? 'Enter the agreed amount for this deal.'
          : null;
      _roleError = roleMissing ? 'Choose whether you are the buyer or the seller.' : null;
    });
    if (_itemError != null || _amountError != null || roleMissing) return;

    final cur = _currency.text.trim().isEmpty ? 'KES' : _currency.text.trim().toUpperCase();
    final updated = widget.initialContext.copyWith(
      itemDescription: itemText,
      agreedAmount: parsed,
      currency: cur,
      counterpartyName: _name.text.trim(),
      counterpartyPhone: _phone.text.trim().isEmpty ? null : _phone.text.trim(),
      role: _role,
      roleKnownFromRecord: _role == widget.initialContext.role,
    );

    final target = widget.provider;
    if (target == null) {
      // Flow A: context confirmed -> choose an escrow provider next.
      await Navigator.of(context).push(MaterialPageRoute<void>(
        settings: const RouteSettings(name: '/select-escrow-provider'),
        builder: (_) => EscrowProviderPickScreen(
          confirmedContext: updated,
          sessionId: _sessionId,
          repository: widget.repository,
          safePayment: widget.safePayment,
          services: PreparationServices(openUrl: widget.openUrl),
        ),
      ));
      return;
    }

    // Flow B: provider already fixed -> prepare with it now.
    if (_saving) return;
    setState(() => _saving = true);
    final session = PreparationSession.resume(
      id: _sessionId,
      context: updated,
      target: target,
      repository: widget.repository,
      lifecycle: PreparationLifecycle.detailsConfirmed,
    );
    session.rememberContact(
        fullName: updated.counterpartyName, phone: updated.counterpartyPhone ?? '', email: session.email);
    // Best-effort metadata sync; never blocks the user offline and never
    // carries contact name/phone/email to the server.
    unawaited(session.persist(status: PreparationLifecycle.detailsConfirmed));
    if (!mounted) return;
    setState(() => _saving = false);
    await Navigator.of(context).push(MaterialPageRoute<void>(
      settings: RouteSettings(name: preparationRouteFor(target.id)),
      builder: (_) => TransactionPreparationScreen(
        target: target,
        initialRole: session.initialTransactionRole,
        services: PreparationServices(openUrl: widget.openUrl),
        session: session,
      ),
    ));
  }

  InputDecoration _dec(String hint, {String? error}) => InputDecoration(
        hintText: hint,
        hintStyle: CcText.body.copyWith(color: CcColors.inkFaint, fontSize: 13.5),
        errorText: error,
        errorStyle: const TextStyle(color: CcColors.dangerInk, fontSize: 12),
        errorMaxLines: 2,
        filled: true,
        fillColor: CcColors.sunken,
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 13, vertical: 13),
        border: OutlineInputBorder(
            borderRadius: BorderRadius.circular(CcRadius.md),
            borderSide: const BorderSide(color: CcColors.hairlineStrong)),
        enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(CcRadius.md),
            borderSide: const BorderSide(color: CcColors.hairlineStrong)),
        focusedBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(CcRadius.md),
            borderSide: const BorderSide(color: CcColors.violet, width: 1.4)),
      );

  Widget _labelRow(String label, {required bool missing, String? keyName}) => Padding(
        padding: const EdgeInsets.only(top: 14, bottom: 7),
        child: Row(children: [
          Expanded(child: Text(label, style: CcText.caption.copyWith(
              color: CcColors.ink, fontWeight: FontWeight.w700))),
          if (missing)
            Text('Still needed', key: keyName != null ? Key(keyName) : null,
                style: const TextStyle(color: CcColors.warningInk, fontSize: 11.5, fontWeight: FontWeight.w700)),
        ]),
      );

  @override
  Widget build(BuildContext context) {
    final target = widget.provider;
    final cpId = widget.initialContext.counterpartyId;
    final originRef = widget.initialContext.orderReference.isNotEmpty
        ? 'Order ${widget.initialContext.orderReference}'
        : widget.initialContext.statusLabel;

    return Scaffold(
      key: const Key('context-review-screen'),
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
              title: const CcGradientText('Review deal context',
                  colors: [CcColors.violet, CcColors.blue],
                  glow: CcColors.violet,
                  style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w900)),
              subtitle: Text(target != null ? 'Provider: ${target.name}' : 'Confirm what you intend to deal on',
                  style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ),
            Expanded(
              child: ListView(
                padding: EdgeInsets.fromLTRB(16, 6, 16, 34 + MediaQuery.paddingOf(context).bottom),
                children: [
                  if (target != null) ...[
                    CcPanel(
                      key: const Key('review-provider-banner'),
                      accent: BrokaColors.neonGreen,
                      child: Row(children: [
                        const Icon(Icons.shield_outlined, color: CcColors.successInk, size: 20),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                            Text('Provider: ${target.name}',
                                style: CcText.titleSmall.copyWith(fontSize: 14.5)),
                            Text(target.site, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                            if (target.reviewLabel.isNotEmpty)
                              Text(target.reviewLabel,
                                  style: CcText.caption.copyWith(color: CcColors.warningInk, fontSize: 11.5)),
                          ]),
                        ),
                      ]),
                    ),
                    const SizedBox(height: 12),
                  ],
                  CcPanel(
                    padding: const EdgeInsets.fromLTRB(16, 14, 16, 18),
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text(widget.forNewDeal ? 'New deal context' : 'Deal details from Broka',
                          style: CcText.titleSmall),
                      const SizedBox(height: 5),
                      Text(
                        widget.forNewDeal
                            ? "This deal isn't recorded on BROKA yet. Fill in only what you know - preparing it starts no escrow transaction and makes no payment."
                            : "Check and correct anything below. Preparing it does not start an escrow transaction or make a payment.",
                        style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45),
                      ),
                      if (originRef.isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text('From: $originRef',
                            style: CcText.caption.copyWith(color: CcColors.violetInk, fontWeight: FontWeight.w700)),
                      ],
                      if (widget.conversationContextNote != null &&
                          widget.conversationContextNote!.trim().isNotEmpty) ...[
                        const SizedBox(height: 6),
                        Text(widget.conversationContextNote!,
                            style: CcText.caption.copyWith(color: CcColors.inkMuted)),
                      ],
                      if (target != null) ...[
                        const SizedBox(height: 4),
                        Text('Provider: ${target.name} (fixed for this preparation)',
                            style: CcText.caption.copyWith(color: CcColors.successInk)),
                      ],

                      // Counterparty
                      _labelRow('Other party', missing: false),
                      TextField(
                        key: const Key('context-counterparty-name'),
                        controller: _name,
                        textCapitalization: TextCapitalization.words,
                        style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14),
                        decoration: _dec('Their name (e.g. Arnold)'),
                      ),
                      if (cpId != null && cpId.isNotEmpty)
                        Padding(
                          padding: const EdgeInsets.only(top: 5),
                          child: Text('BROKA participant linked ($cpId) - you do not need to pick this contact again.',
                              key: const Key('context-counterparty-id-note'),
                              style: CcText.caption.copyWith(color: CcColors.successInk, fontSize: 11.5)),
                        ),
                      _labelRow('Phone (only if you already have it)', missing: false),
                      TextField(
                        key: const Key('context-counterparty-phone'),
                        controller: _phone,
                        keyboardType: TextInputType.phone,
                        style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14),
                        decoration: _dec('Not known yet - leave blank or type it'),
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 5),
                        child: Text(
                          _phone.text.trim().isEmpty
                              ? 'Broka does not guess their number. You can add or confirm it on the next step too.'
                              : 'Prefilled from accessible information - edit it if it is wrong.',
                          style: CcText.caption.copyWith(color: CcColors.inkMuted, fontSize: 11.5),
                        ),
                      ),

                      // Role - explicit
                      _labelRow('Your role', missing: _role == null, keyName: 'context-missing-role'),
                      Wrap(spacing: 8, runSpacing: 8, children: [
                        CcChip(
                          key: const Key('context-role-buyer'),
                          label: 'Buyer',
                          selected: _role == 'buyer',
                          onTap: () => setState(() { _role = 'buyer'; _roleError = null; }),
                        ),
                        CcChip(
                          key: const Key('context-role-seller'),
                          label: 'Seller',
                          selected: _role == 'seller',
                          onTap: () => setState(() { _role = 'seller'; _roleError = null; }),
                        ),
                      ]),
                      if (_roleError != null)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text(_roleError!, key: const Key('context-role-error'),
                              style: const TextStyle(color: CcColors.dangerInk, fontSize: 12)),
                        ),
                      if (widget.forNewDeal)
                        Padding(
                          padding: const EdgeInsets.only(top: 8),
                          child: Text('Confirm your side even if you are buying from or selling to someone you chat with - chatting does not settle your role.',
                              style: CcText.caption.copyWith(color: CcColors.inkMuted, fontSize: 11.5)),
                        ),

                      // Item and amount - never fabricated
                      _labelRow('Item or service', missing: _item.text.trim().isEmpty,
                          keyName: 'context-missing-item'),
                      TextField(
                        key: const Key('context-item'),
                        controller: _item,
                        onChanged: (_) => setState(() {}),
                        textCapitalization: TextCapitalization.sentences,
                        style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14),
                        decoration: _dec('What is being bought or sold?', error: _itemError),
                      ),
                      _labelRow('Agreed amount', missing: !_hasTypedAmount(),
                          keyName: 'context-missing-amount'),
                      Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        SizedBox(
                          width: 76,
                          child: TextField(
                            key: const Key('context-currency'),
                            controller: _currency,
                            textCapitalization: TextCapitalization.characters,
                            style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14),
                            decoration: _dec('KES'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: TextField(
                            key: const Key('context-amount'),
                            controller: _amount,
                            onChanged: (_) => setState(() {}),
                            keyboardType: const TextInputType.numberWithOptions(decimal: true),
                            style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14),
                            decoration: _dec('e.g. 18,000', error: _amountError),
                          ),
                        ),
                      ]),
                    ]),
                  ),
                  const SizedBox(height: 16),
                  CcButton(
                    key: const Key('confirm-deal-context'),
                    label: 'Confirm deal context',
                    icon: Icons.check_circle_outline_rounded,
                    expand: true,
                    busy: _saving,
                    onPressed: _confirm,
                  ),
                  if (target != null) ...[
                    const SizedBox(height: 8),
                    Center(
                      child: TextButton.icon(
                        key: const Key('review-visit-site-instead'),
                        onPressed: () => launchExternalEscrowSite(
                          context,
                          websiteUrl: target.websiteUrl,
                          domain: target.domain,
                          providerName: target.name,
                          openUrl: widget.openUrl,
                        ),
                        icon: const Icon(Icons.open_in_new_rounded, size: 16),
                        label: Text('Visit ${target.name} website instead'),
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ]),
        ),
      ),
    );
  }

  bool _hasTypedAmount() {
    final v = double.tryParse(_amount.text.replaceAll(',', '').trim());
    return v != null && v > 0;
  }
}
