// One store order, opened from My Store's Orders tab or from its push:
// where it is, what the buyer asked for and what the store offers, how it
// is handed over, the payment record, and everything that happened.
//
// Every button is an action the API says the order allows now
// (allowed_actions), and each asks first, saying what it does. The API
// decides again when it is sent, and the screen shows the order it answers
// with; a refusal (the buyer cancelled meanwhile, an offer lapsed, stock ran
// short) is shown in the server's words and the order is read again.
//
// The same screen serves a buyer who opens their order in the app: the
// actions are theirs then. Choosing how to pay - directly, or through an
// independent escrow service from BROKA's directory - is on the order's
// page on the web.
//
// BROKA records what each side reports about paying and never receives,
// holds or checks the money, so every payment line here says who reported
// it and that BROKA did not verify it.
//
// 2026-12-06: it wears My Store's page now - the constellation with BROKA's
// violet washing down from the top, and the command centre's bar - instead
// of the plain black it was the only order screen left on. Its questions are
// the orders popup's lit panel (_OrderDialog) rather than the platform's grey
// AlertDialog, and each section says what it is with an icon.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../../../utils/price_format.dart';
import '../../../widgets/collapsing_screen_header.dart' show BrokaHeaderButton;
import '../../../widgets/constellation_background.dart';
import '../data/repositories/stores_repository.dart';
import '../domain/models/store_order.dart';
import 'command_center/command_center.dart';
import 'widgets/store_order_lifecycle.dart';
import 'widgets/store_performance.dart' show storeSourceLabel;

/// The most of one product a store may offer (backend pricing.MAX_QUANTITY).
const _maxQuantity = 1000;

class StoreOrderScreen extends StatefulWidget {
  const StoreOrderScreen({super.key, required this.orderId, this.repo, this.animateBackground = true});

  final String orderId;
  final StoresRepository? repo;

  /// The constellation's motion and every other ambient loop here
  /// (CcMotionScope). Off in widget tests, where a loop that never ends
  /// makes pumpAndSettle time out; My Store passes its own setting on.
  final bool animateBackground;

  @override
  State<StoreOrderScreen> createState() => _StoreOrderScreenState();
}

/// The page every order screen sits on: My Store's (my_store_screen.dart) -
/// the constellation, with BROKA's violet washing down from the top. The
/// panels are opaque, so the stars show between them, never behind words.
class _OrderPage extends StatelessWidget {
  const _OrderPage({required this.animate, required this.child});
  final bool animate;
  final Widget child;

  @override
  Widget build(BuildContext context) => CcMotionScope(
        ambient: animate,
        child: Scaffold(
          backgroundColor: BrokaColors.bg,
          body: ConstellationBackground(
            animate: animate && !BrokaMotion.reduced(context),
            child: DecoratedBox(
              decoration: BoxDecoration(gradient: CcGradients.wash),
              child: child,
            ),
          ),
        ),
      );
}

/// The bar across the top of an order screen: back, and the title in
/// BROKA's gradient and light - My Store's bar (CcCommandBar).
class _OrderBar extends StatelessWidget {
  const _OrderBar({required this.title, this.subtitle, this.actions = const []});
  final String title;
  final String? subtitle;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) => CcCommandBar(
        // Back only where there is somewhere to go back to, as an AppBar has it.
        leading: Navigator.of(context).canPop()
            ? IconButton(
                tooltip: 'Back',
                icon: const Icon(Icons.arrow_back_ios_new_rounded, color: CcColors.ink, size: 19),
                onPressed: () => Navigator.of(context).maybePop(),
              )
            : null,
        title: CcGradientText(title,
            colors: const [CcColors.violet, CcColors.blue],
            glow: CcColors.violet,
            style: const TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w900, letterSpacing: 0.3)),
        subtitle: subtitle == null ? null : Text(subtitle!, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
        actions: actions,
      );
}

class _StoreOrderScreenState extends State<StoreOrderScreen> {
  StoresRepository get _repo => widget.repo ?? storesRepository;

  StoreOrder? _order;
  String? _error;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
    // Opening the order is reading its updates. Best-effort.
    unawaited(_repo.markOrderUpdatesRead(widget.orderId));
  }

  Future<void> _load() async {
    final result = await _repo.getOrder(widget.orderId);
    if (!mounted) return;
    setState(() {
      switch (result) {
        case Success(:final data):
          _order = data;
          _error = null;
        case Failure(:final message):
          _error = message;
      }
    });
  }

  /// Sends one action and shows the order the server answers with.
  Future<void> _run(Future<Result<StoreOrder>> Function() send, String done) async {
    if (_busy || !mounted) return;
    setState(() => _busy = true);
    final result = await send();
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    switch (result) {
      case Success(:final data):
        setState(() {
          _order = data;
          _busy = false;
        });
        messenger.showSnackBar(SnackBar(content: Text(done)));
      case Failure(:final message):
        setState(() => _busy = false);
        messenger.showSnackBar(SnackBar(content: Text(message)));
        // The order may have moved on meanwhile: show it as it is now.
        await _load();
    }
  }

  /// The order a question is about, under its title: which one, and its total.
  _OrderSummary? get _summary {
    final o = _order;
    if (o == null) return null;
    return (
      label: o.reference.isEmpty ? 'This order' : 'Order ${o.reference}',
      value: formatMinorKes(o.displayTotalMinor),
    );
  }

  Future<bool> _confirm({
    required String title,
    required String body,
    required String yes,
    required IconData icon,
    CcTone tone = CcTone.brand,
    bool danger = false,
  }) async {
    final ok = await showDialog<bool>(
      context: context,
      barrierColor: Colors.black.withOpacity(0.6),
      builder: (d) => _OrderDialog(
        icon: icon,
        tone: tone,
        title: title,
        body: body,
        summary: _summary,
        yes: yes,
        yesKey: const Key('order-confirm-yes'),
        danger: danger,
        onYes: () => Navigator.pop(d, true),
      ),
    );
    return ok == true;
  }

  /// A line of text before an action: null when the person backed out.
  Future<String?> _ask({
    required String title,
    required String body,
    required String label,
    required String yes,
    required IconData icon,
    CcTone tone = CcTone.brand,
    String? hint,
    bool mustAnswer = false,
    int minLength = 3,
    int maxLength = 300,
    String problem = 'Say why, in a few words - the buyer will see it.',
    bool danger = false,
  }) =>
      showDialog<String>(
        context: context,
        barrierColor: Colors.black.withOpacity(0.6),
        builder: (_) => _TextPrompt(
          icon: icon,
          tone: tone,
          title: title,
          body: body,
          summary: _summary,
          label: label,
          hint: hint,
          yes: yes,
          mustAnswer: mustAnswer,
          minLength: minLength,
          maxLength: maxLength,
          problem: problem,
          danger: danger,
        ),
      );

  Future<void> _act(StoreOrderAction action) async {
    final o = _order;
    if (o == null || _busy) return;
    final total = formatMinorKes(o.displayTotalMinor);
    switch (action) {
      case StoreOrderAction.accept:
        final answer = await showDialog<_AcceptAnswer>(
            context: context,
            barrierColor: Colors.black.withOpacity(0.6),
            builder: (_) => _AcceptDialog(order: o, summary: _summary));
        if (answer == null || !mounted) return;
        await _run(
            () => _repo.acceptOrder(o.id,
                deliveryFeeMinor: answer.deliveryFeeMinor, sellerNote: answer.note),
            'Accepted. The buyer confirms the final details next.');
      case StoreOrderAction.propose:
        final proposal = await Navigator.of(context).push<_Proposal>(MaterialPageRoute(
            builder: (_) => _ProposeScreen(order: o, animateBackground: widget.animateBackground)));
        if (proposal == null || !mounted) return;
        await _run(
            () => _repo.proposeOrderChanges(o.id,
                items: proposal.items,
                fulfilment: proposal.fulfilment,
                deliveryFeeMinor: proposal.deliveryFeeMinor,
                sellerNote: proposal.note),
            'Changes sent. The buyer reviews them next.');
      case StoreOrderAction.decline:
        final reason = await _ask(
          icon: Icons.do_not_disturb_on_rounded,
          title: 'Decline this order?',
          body: 'The request ends and the buyer is told at once, with your reason.',
          label: 'Why (the buyer sees this)',
          hint: 'e.g. Out of stock until next week',
          yes: 'Decline order',
          mustAnswer: true,
          danger: true,
        );
        if (reason == null || !mounted) return;
        await _run(() => _repo.declineOrder(o.id, reason), 'Order declined.');
      case StoreOrderAction.startPreparing:
        if (!await _confirm(
          icon: Icons.inventory_rounded,
          title: 'Start preparing?',
          body: 'The buyer sees that you are preparing their order. From now on only you '
              'can cancel it, with a reason.',
          yes: 'Start preparing',
        )) return;
        await _run(() => _repo.startPreparingOrder(o.id), 'Marked as being prepared.');
      case StoreOrderAction.markReady:
        final note = await _ask(
          icon: Icons.storefront_rounded,
          title: 'Ready for collection?',
          body: 'The buyer is told it is ready. Say where and when to collect it, if you like.',
          label: 'Collection details (optional)',
          hint: 'e.g. At the shop, from 9am tomorrow',
          yes: 'Mark ready',
        );
        if (note == null || !mounted) return;
        await _run(() => _repo.markOrderReady(o.id, note: note), 'The buyer has been told it is ready.');
      case StoreOrderAction.dispatch:
        final note = await _ask(
          icon: Icons.local_shipping_rounded,
          title: 'Dispatch this order?',
          body: 'The buyer is told it is on its way. Add who is delivering it and when, if you like.',
          label: 'Delivery details (optional)',
          hint: 'e.g. Our rider, arriving Friday afternoon',
          yes: 'Dispatch',
        );
        if (note == null || !mounted) return;
        await _run(() => _repo.dispatchOrder(o.id, note: note), 'Marked as on its way.');
      case StoreOrderAction.markDelivered:
        if (!await _confirm(
          icon: Icons.where_to_vote_rounded,
          title: 'Report it delivered?',
          body: 'Only once the buyer has it. The buyer then confirms they received it, which '
              'completes the order.',
          yes: 'Report delivered',
        )) return;
        await _run(() => _repo.markOrderDelivered(o.id), 'Reported delivered.');
      case StoreOrderAction.cancel:
        final reason = await _ask(
          icon: Icons.block_rounded,
          title: 'Cancel this order?',
          body: o.isSeller
              ? 'The buyer is told at once, with your reason. Anything set aside for them is released.'
              : "The order ends and can't be reopened. Anything the store set aside for you is released.",
          label: o.isSeller ? 'Why (the buyer sees this)' : 'Tell the store why (optional)',
          yes: 'Cancel order',
          mustAnswer: o.isSeller,
          danger: true,
        );
        if (reason == null || !mounted) return;
        await _run(() => _repo.cancelOrder(o.id, reason: reason), 'Order cancelled.');
      case StoreOrderAction.confirm:
        if (!await _confirm(
          icon: Icons.check_circle_rounded,
          tone: CcTone.success,
          title: 'Confirm this order?',
          body: 'You agree to buy it for $total'
              '${o.isDelivery ? ', delivered' : ', collected from the store'}. The store then '
              "prepares it. Payment is between you and the store - BROKA doesn't take it.",
          yes: 'Confirm order',
        )) return;
        await _run(() => _repo.confirmOrder(o.id, o.revision), 'Confirmed. The store prepares it next.');
      case StoreOrderAction.rejectProposal:
        final note = await _ask(
          icon: Icons.undo_rounded,
          title: "Reject the store's changes?",
          body: 'Your request goes back to the store as you sent it.',
          label: 'Tell the store why (optional)',
          yes: 'Reject the changes',
          danger: true,
        );
        if (note == null || !mounted) return;
        await _run(() => _repo.rejectOrderProposal(o.id, note: note), 'Sent back to the store.');
      case StoreOrderAction.confirmReceived:
        if (!await _confirm(
          icon: Icons.task_alt_rounded,
          tone: CcTone.success,
          title: 'Did you receive everything?',
          body: 'Confirm only once you have it and it is as agreed. This completes the order.',
          yes: 'Yes, I have it',
        )) return;
        await _run(() => _repo.confirmOrderReceived(o.id), 'Order completed.');
      case StoreOrderAction.approvePaymentExtension:
        await _run(() => _repo.approvePaymentExtension(o.id),
            'Payment deadline extended.');
      case StoreOrderAction.requestPaymentExtension:
        await _run(() => _repo.requestPaymentExtension(o.id),
            'Sent a request to the store for more payment time.');
      case StoreOrderAction.reportProblem:
        final note = await _ask(
          icon: Icons.report_problem_rounded,
          tone: CcTone.warning,
          title: 'Report a problem',
          body: 'The store is told at once. Say what is wrong.',
          label: 'What went wrong',
          yes: 'Send to the store',
          mustAnswer: true,
          minLength: 5,
          maxLength: 500,
          problem: 'Say what went wrong, in a few words.',
        );
        if (note == null || !mounted) return;
        await _run(() => _repo.reportOrderProblem(o.id, note), 'The store has been told.');
    }
  }

  Future<void> _reportPayment(StoreOrder o, String kind) async {
    final copy = _reportCopy(kind);
    final reference = await _ask(
      icon: Icons.payments_rounded,
      tone: CcTone.info,
      title: copy.title,
      body: copy.body,
      label: 'Reference (optional) - never a PIN or password',
      hint: 'e.g. an M-Pesa transaction code',
      yes: 'Record it',
      maxLength: 64,
    );
    if (reference == null || !mounted) return;
    await _run(
        () => _repo.reportOrderPayment(o.id, kind: kind, reference: reference),
        'Recorded. It shows on the order as your report.');
  }

  Future<void> _openOnWeb(StoreOrder o) async {
    // The storefront's own site (the store link's origin), where the order
    // has its page: broka.co.ke/store/orders/<id>.
    var origin = 'https://broka.co.ke';
    final base = o.storeUrl == null ? null : Uri.tryParse(o.storeUrl!);
    if (base != null && (base.scheme == 'https' || base.scheme == 'http') && base.host.isNotEmpty) {
      origin = base.origin;
    }
    final uri = Uri.parse('$origin/store/orders/${Uri.encodeComponent(o.id)}');
    final opened = await launchUrl(uri, mode: LaunchMode.externalApplication);
    if (!opened && mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('Open ${uri.toString()} in your browser.')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final o = _order;
    // Whose order it is. Not who sent it, or the store's name to its buyer:
    // the status card says those on its first line.
    final who = o == null
        ? null
        : o.isSeller
            ? (o.storeName == null ? 'An order for your store' : 'An order for ${o.storeName}')
            : 'Your order';
    return _OrderPage(
      animate: widget.animateBackground,
      child: Column(children: [
        _OrderBar(
          title: o == null || o.reference.isEmpty ? 'Order' : o.reference,
          subtitle: who,
          actions: [
            BrokaHeaderButton(
              tooltip: 'Refresh',
              icon: Icons.refresh_rounded,
              onTap: () {
                if (!_busy) unawaited(_load());
              },
            ),
            const SizedBox(width: 8),
          ],
        ),
        // Working: a line of light under the bar, not a spinner over the order.
        SizedBox(
          height: 2,
          child: _busy
              ? const LinearProgressIndicator(
                  minHeight: 2, color: CcColors.violet, backgroundColor: Colors.transparent)
              : null,
        ),
        Expanded(
          child: o == null
              ? Center(
                  child: _error == null
                      ? const CircularProgressIndicator(color: CcColors.violet)
                      : Padding(
                          padding: const EdgeInsets.all(24),
                          child: CcPanel(
                            child: Column(mainAxisSize: MainAxisSize.min, children: [
                              const CcIconBadge(icon: Icons.cloud_off_rounded, tone: CcTone.warning, size: 44),
                              const SizedBox(height: 12),
                              Text(_error!,
                                  key: const Key('order-load-error'),
                                  textAlign: TextAlign.center,
                                  style: CcText.body),
                              const SizedBox(height: 12),
                              CcButton(
                                label: 'Try again',
                                icon: Icons.refresh_rounded,
                                kind: CcButtonKind.secondary,
                                compact: true,
                                onPressed: _load,
                              ),
                            ]),
                          ),
                        ),
                )
              : RefreshIndicator(
                  color: CcColors.violet,
                  backgroundColor: BrokaColors.bgCard,
                  onRefresh: _load,
                  child: ListView(
                    key: const Key('store-order-view'),
                    padding: EdgeInsets.fromLTRB(16, 10, 16, 32 + MediaQuery.paddingOf(context).bottom),
                    children: [
                      _statusCard(o),
                      if (o.allowedActions.isNotEmpty) ...[
                        const SizedBox(height: 14),
                        _actions(o),
                      ],
                      if (_canMessage(o)) ...[
                        const SizedBox(height: 10),
                        _messageButton(o),
                      ],
                      const SizedBox(height: 18),
                      _section('What was ordered', Icons.receipt_long_rounded, _items(o)),
                      _section(o.isDelivery ? 'Delivery' : 'Collection',
                          o.isDelivery ? Icons.local_shipping_rounded : Icons.storefront_rounded, _handover(o),
                          tone: CcTone.info),
                      if (!o.status.endedWithoutSale)
                        _section('Payment', Icons.account_balance_wallet_rounded, _payment(o)),
                      _section('History', Icons.history_rounded, _history(o), tone: CcTone.neutral),
                    ],
                  ),
                ),
        ),
      ]),
    );
  }

  // The order's conversation is the store's own thread with this buyer - the
  // one the website shows with the order's steps between the messages. An
  // order is the buyer speaking to the store, so the store may write first.
  bool _canMessage(StoreOrder o) =>
      o.storeId.isNotEmpty && (!o.isSeller || (o.buyerId?.isNotEmpty ?? false));

  void _openConversation(StoreOrder o) {
    Navigator.of(context).pushNamed('/direct-chat', arguments: {
      'storeId': o.storeId,
      'storeName': o.storeName,
      'role': o.isSeller ? 'seller' : 'buyer',
      if (o.isSeller) 'buyer_id': o.buyerId,
      if (o.isSeller) 'counterpartName': o.buyerName,
    });
  }

  Widget _messageButton(StoreOrder o) {
    final who = o.isSeller ? (o.buyerName ?? 'the buyer') : (o.storeName ?? 'the store');
    return CcButton(
      key: const Key('order-message'),
      label: 'Message $who',
      icon: Icons.chat_bubble_outline_rounded,
      kind: CcButtonKind.secondary,
      expand: true,
      onPressed: () => _openConversation(o),
    );
  }

  Widget _statusCard(StoreOrder o) {
    final deadline = _deadline(o);
    final needsAction = o.isSeller
        ? const {StoreOrderStatus.submitted, StoreOrderStatus.confirmed, StoreOrderStatus.preparing}
            .contains(o.status)
        : const {StoreOrderStatus.sellerProposedChanges, StoreOrderStatus.awaitingBuyerConfirmation,
            StoreOrderStatus.delivered}.contains(o.status);
    final tone = StoreOrderLifecycle.toneOf(o.status, needsAction: needsAction);
    return CcPanel(
      key: const Key('order-status-card'),
      tone: tone,
      toneStrength: 0.8,
      glow: needsAction,
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          CcIconBadge(icon: StoreOrderLifecycle.iconOf(o.status), tone: tone, size: 44),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(o.statusLabel,
                  key: const Key('order-status-label'),
                  style: CcText.headline.copyWith(fontSize: 19)),
              const SizedBox(height: 3),
              Text(
                [
                  if (o.isSeller && o.buyerName != null) 'From ${o.buyerName}',
                  if (!o.isSeller && o.storeName != null) o.storeName!,
                  if (o.createdAt != null) 'sent ${formatOrderWhen(o.createdAt)}',
                ].join(' · '),
                style: CcText.caption.copyWith(color: CcColors.inkSoft),
              ),
            ]),
          ),
        ]),
        const SizedBox(height: 16),
        // Where this order is on its way from request to received.
        StoreOrderStepper(status: o.status, needsAction: needsAction),
        if (o.isSeller && (o.source != null || o.campaignTitle != null)) ...[
          const SizedBox(height: 12),
          Text(
            o.campaignTitle != null
                ? 'Came through your campaign "${o.campaignTitle}"'
                : _sourceLine(o.source!),
            style: CcText.caption,
          ),
        ],
        if (deadline != null) ...[
          const SizedBox(height: 12),
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Padding(
              padding: EdgeInsets.only(top: 1),
              child: Icon(Icons.timer_outlined, size: 16, color: CcColors.warningInk),
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(deadline,
                  key: const Key('order-deadline'),
                  style: const TextStyle(color: CcColors.warningInk, fontSize: 12.5, height: 1.4,
                      fontWeight: FontWeight.w600)),
            ),
          ]),
        ],
        if (o.status == StoreOrderStatus.sellerProposedChanges && !o.isSeller) ...[
          const SizedBox(height: 8),
          const Text(
            'The store changed your order. Check every line below - nothing goes ahead '
            'unless you confirm the new details.',
            style: TextStyle(color: CcColors.warningInk, fontSize: 12.5, height: 1.4),
          ),
        ],
        if (o.declineReason != null) _reasonLine('Declined', o.declineReason!),
        if (o.cancelReason != null)
          _reasonLine(
              o.cancelledBy == 'seller'
                  ? (o.isSeller ? 'You cancelled' : 'The store cancelled')
                  : (o.isSeller ? 'The buyer cancelled' : 'You cancelled'),
              o.cancelReason!),
        if (o.problemNote != null)
          _reasonLine(
              o.isSeller ? 'The buyer reported a problem' : 'You reported a problem', o.problemNote!),
        if (o.sellerNote != null)
          _reasonLine(o.isSeller ? 'Your note to the buyer' : 'From the store', o.sellerNote!),
      ]),
    );
  }

  Widget _reasonLine(String label, String text) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Text('$label: $text', style: CcText.bodyStrong.copyWith(fontSize: 12.5)),
      );

  String? _deadline(StoreOrder o) {
    final d = o.payment.deadline;
    if (d.state == 'counting_down') {
      return '${d.label}${d.remainingText != null ? ' · ${d.remainingText}' : ''}';
    }
    if (d.state == 'deadline_passed') {
      return '${d.label} - stock stays reserved during the grace period'
          '${d.remainingText != null ? ' (${d.remainingText})' : ''}.';
    }
    if (d.state == 'external_payment_pending') {
      return '${d.label} (not verified by BROKA; timer stopped).';
    }
    final at = o.expiresAt;
    if (at == null) return null;
    final when = formatOrderWhen(at);
    return switch (o.expiryStage) {
      'seller_response' => o.isSeller
          ? 'Answer by $when, or the request expires and the buyer moves on.'
          : 'The store has until $when to answer.',
      'buyer_confirmation' => o.isSeller
          ? "The buyer has until $when to confirm. Anything you set aside is released if they don't."
          : 'Confirm by $when, or the offer lapses.',
      _ => null,
    };
  }

  /// The order's actions, in the order a person takes them.
  Widget _actions(StoreOrder o) {
    const order = [
      StoreOrderAction.accept,
      StoreOrderAction.confirm,
      StoreOrderAction.startPreparing,
      StoreOrderAction.markReady,
      StoreOrderAction.dispatch,
      StoreOrderAction.markDelivered,
      StoreOrderAction.confirmReceived,
      StoreOrderAction.propose,
      StoreOrderAction.rejectProposal,
      StoreOrderAction.reportProblem,
      StoreOrderAction.approvePaymentExtension,
      StoreOrderAction.requestPaymentExtension,
      StoreOrderAction.decline,
      StoreOrderAction.cancel,
    ];
    final actions = [for (final a in order) if (o.can(a)) a];
    // The next step leads, full width; the others under it; declining and
    // cancelling last, quiet, so they are never the thumb's first target.
    const quiet = {StoreOrderAction.decline, StoreOrderAction.cancel};
    final main = [for (final a in actions) if (!quiet.contains(a)) a];
    final last = [for (final a in actions) if (quiet.contains(a)) a];
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (var i = 0; i < main.length; i++) ...[
        if (i > 0) const SizedBox(height: 8),
        _actionButton(o, main[i], primary: i == 0),
      ],
      if (last.isNotEmpty)
        Padding(
          padding: EdgeInsets.only(top: main.isEmpty ? 0 : 4),
          child: Wrap(alignment: WrapAlignment.center, spacing: 8, children: [
            for (final a in last) _actionButton(o, a, primary: false),
          ]),
        ),
    ]);
  }

  Widget _actionButton(StoreOrder o, StoreOrderAction action, {required bool primary}) {
    final label = switch (action) {
      StoreOrderAction.accept => 'Accept order',
      StoreOrderAction.propose => 'Propose changes',
      StoreOrderAction.decline => 'Decline',
      StoreOrderAction.startPreparing => 'Start preparing',
      StoreOrderAction.markReady => 'Ready for collection',
      StoreOrderAction.dispatch => 'Dispatch',
      StoreOrderAction.markDelivered => 'Report delivered',
      StoreOrderAction.cancel => 'Cancel order',
      StoreOrderAction.confirm => 'Confirm order - ${formatMinorKes(o.displayTotalMinor)}',
      StoreOrderAction.rejectProposal => 'Reject the changes',
      StoreOrderAction.confirmReceived => 'I received it',
      StoreOrderAction.reportProblem => 'Report a problem',
      StoreOrderAction.approvePaymentExtension => o.payment.deadline.extensionDurationLabel.isNotEmpty
          ? 'Extend payment by ${o.payment.deadline.extensionDurationLabel}'
          : 'Extend payment time',
      StoreOrderAction.requestPaymentExtension => 'Request more payment time',
    };
    final key = Key('order-action-${action.value}');
    final onPressed = _busy ? null : () => _act(action);
    final danger = action == StoreOrderAction.decline || action == StoreOrderAction.cancel;
    if (danger) {
      return TextButton(
        key: key,
        onPressed: onPressed,
        style: TextButton.styleFrom(foregroundColor: CcColors.dangerInk, minimumSize: const Size(0, 44)),
        child: Text(label, style: const TextStyle(fontWeight: FontWeight.w700)),
      );
    }
    return CcButton(
      key: key,
      label: label,
      icon: primary ? _actionIcon(action) : null,
      kind: primary ? CcButtonKind.primary : CcButtonKind.secondary,
      expand: true,
      onPressed: onPressed,
    );
  }

  static IconData? _actionIcon(StoreOrderAction a) => switch (a) {
        StoreOrderAction.accept || StoreOrderAction.confirm => Icons.check_rounded,
        StoreOrderAction.startPreparing => Icons.inventory_rounded,
        StoreOrderAction.markReady => Icons.storefront_rounded,
        StoreOrderAction.dispatch => Icons.local_shipping_rounded,
        StoreOrderAction.markDelivered => Icons.where_to_vote_rounded,
        StoreOrderAction.confirmReceived => Icons.task_alt_rounded,
        _ => null,
      };

  /// A section's panel: what it is about in a badge, its title, and a
  /// hairline under them before the content.
  Widget _section(String title, IconData icon, List<Widget> children, {CcTone tone = CcTone.brand}) => Padding(
        padding: const EdgeInsets.only(bottom: 14),
        child: CcPanel(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              CcIconBadge(icon: icon, tone: tone, size: 32),
              const SizedBox(width: 10),
              Expanded(child: Text(title, style: CcText.title)),
            ]),
            const SizedBox(height: 12),
            const Divider(height: 1, thickness: 1, color: CcColors.hairline),
            const SizedBox(height: 14),
            ...children,
          ]),
        ),
      );

  /// A fact with what it is about at a glance: an address, a phone, a note.
  Widget _fact(IconData icon, String text, {Color color = CcColors.inkSoft}) => Padding(
        padding: const EdgeInsets.only(bottom: 8),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: Icon(icon, size: 16, color: CcColors.inkFaint),
          ),
          const SizedBox(width: 9),
          Expanded(child: Text(text, style: CcText.body.copyWith(fontSize: 13, color: color, height: 1.4))),
        ]),
      );

  List<Widget> _items(StoreOrder o) {
    final delivery = o.isDelivery
        ? (o.deliveryFeeMinor != null
            ? formatMinorKes(o.deliveryFeeMinor)
            : o.totalMinor != null
                ? 'No charge'
                : 'To be confirmed by the store')
        : 'Collection';
    final totalLabel = o.isFinal
        ? 'Agreed total'
        : o.totalMinor != null
            ? (o.isSeller ? 'Your offer' : "The store's total")
            : 'At listed prices';
    return [
      for (final i in o.items) _itemRow(o, i),
      const SizedBox(height: 4),
      // The figures in a well, as the store card's sit: the total last and
      // in the price colour.
      CcTile(
        padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
        child: Column(children: [
          _amountRow(o.sellerSubtotalMinor != null ? 'Subtotal' : 'Subtotal at listed prices',
              formatMinorKes(o.sellerSubtotalMinor ?? o.requestedSubtotalMinor)),
          _amountRow('Delivery', delivery),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 6),
            child: Divider(height: 1, thickness: 1, color: CcColors.hairline),
          ),
          _amountRow(totalLabel, formatMinorKes(o.displayTotalMinor),
              strong: true, key: const Key('order-total')),
        ]),
      ),
      if (!o.isFinal && !o.status.endedWithoutSale)
        const Padding(
          padding: EdgeInsets.only(top: 8, left: 2),
          child: Text('Not final until the buyer confirms the details.', style: CcText.caption),
        ),
    ];
  }

  Widget _itemRow(StoreOrder o, StoreOrderItem i) {
    final quantity = i.quantityChanged
        ? 'Asked for ${i.requestedQuantity}, offered ${i.quantity}'
        : '${i.quantity}';
    final price = i.priceChanged
        ? '${formatMinorKes(i.requestedUnitPriceMinor)} → ${formatMinorKes(i.unitPriceMinor)}'
        : formatMinorKes(i.unitPriceMinor);
    return Padding(
      key: Key('order-item-${i.id}'),
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        CcIconBadge(
          icon: i.removed ? Icons.remove_shopping_cart_rounded : Icons.inventory_2_rounded,
          tone: i.removed ? CcTone.danger : (i.changed ? CcTone.warning : CcTone.neutral),
          size: 34,
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(i.name, style: CcText.bodyStrong.copyWith(fontSize: 14)),
            const SizedBox(height: 2),
            if (i.removed)
              const Text("Not available - the store can't supply it",
                  style: TextStyle(color: CcColors.dangerInk, fontSize: 12))
            else
              Text('$quantity × $price${i.priceUnit != null ? ' / ${i.priceUnit}' : ''}',
                  style: CcText.figures(TextStyle(
                      color: i.changed ? CcColors.warningInk : CcColors.inkMuted, fontSize: 12))),
            // Every product's count, counted by the store or not; on hand
            // only where the store keeps one.
            if (o.isSeller && (i.stockTracked || i.stockAvailable != null))
              Text(
                'Stock: ${i.stockTracked ? '${i.stockOnHand ?? 0} on hand, ' : ''}'
                '${i.stockAvailable ?? 0} free to order'
                '${(i.stockInDeals ?? 0) > 0 ? ', ${i.stockInDeals} in chat deals' : ''}'
                '${i.reservedQuantity > 0 ? ', ${i.reservedQuantity} set aside for this order' : ''}',
                key: Key('order-item-stock-${i.id}'),
                style: const TextStyle(color: CcColors.inkFaint, fontSize: 11.5),
              ),
          ]),
        ),
        const SizedBox(width: 10),
        Text(formatMinorKes(i.lineTotalMinor), style: CcText.figures(CcText.titleSmall)),
      ]),
    );
  }

  Widget _amountRow(String label, String value, {bool strong = false, Key? key}) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 3),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(
            flex: 3,
            child: Text(label,
                style: strong
                    ? CcText.titleSmall.copyWith(fontSize: 15)
                    : CcText.body.copyWith(color: CcColors.inkMuted, fontSize: 13.5)),
          ),
          const SizedBox(width: 12),
          // A long value ("To be confirmed by the store") wraps under itself
          // rather than pushing the label off a narrow phone or large text.
          // Expanded, so every amount ends on the same right edge as the
          // line totals above it.
          Expanded(
            flex: 2,
            child: Text(value,
                key: key,
                textAlign: TextAlign.right,
                style: strong
                    ? CcText.price.copyWith(fontSize: 17)
                    : CcText.figures(CcText.bodyStrong.copyWith(fontSize: 13.5))),
          ),
        ]),
      );

  List<Widget> _handover(StoreOrder o) {
    return [
      if (o.fulfilment != o.requestedFulfilment)
        _fact(Icons.swap_horiz_rounded,
            'The buyer asked for ${o.requestedFulfilment}; the store offers ${o.fulfilment}.',
            color: CcColors.warningInk),
      if (o.address != null) _fact(Icons.place_rounded, 'To: ${o.address}'),
      if (o.contactPhone != null) _fact(Icons.phone_rounded, 'Phone: ${o.contactPhone}'),
      if (o.buyerNote != null) _fact(Icons.sticky_note_2_outlined, "Buyer's note: ${o.buyerNote}"),
      if (o.fulfilmentNote != null) _fact(Icons.handshake_outlined, 'Handover: ${o.fulfilmentNote}'),
      if (o.dispatchNote != null) _fact(Icons.local_shipping_outlined, 'Dispatch: ${o.dispatchNote}'),
      if (o.address == null &&
          o.contactPhone == null &&
          o.buyerNote == null &&
          o.fulfilmentNote == null &&
          o.dispatchNote == null)
        _fact(o.isDelivery ? Icons.schedule_rounded : Icons.storefront_rounded,
            o.isDelivery ? 'No details yet.' : 'Collected from the store.'),
    ];
  }

  List<Widget> _payment(StoreOrder o) {
    final p = o.payment;
    final small = CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.45);
    return [
      // BROKA's notice first, as a notice and not a footnote: it does not
      // receive, hold or check the money.
      if (p.notice.isNotEmpty) CcNotice(key: const Key('order-payment-notice'), text: p.notice),
      const SizedBox(height: 12),
      if (p.arrangementLabel != null)
        Row(children: [
          // Not a shield or a tick: those read as "checked by BROKA", and
          // BROKA checks nothing about a payment.
          const Icon(Icons.payments_outlined, size: 17, color: CcColors.inkMuted),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              p.providerName != null ? '${p.arrangementLabel} - ${p.providerName}' : p.arrangementLabel!,
              style: CcText.bodyStrong,
            ),
          ),
        ])
      else
        Text(
            o.isSeller
                ? 'The buyer has not said how they will pay yet.'
                : 'You have not chosen how to pay yet.',
            style: small),
      if (p.providerNotice != null) ...[
        const SizedBox(height: 6),
        Text(p.providerNotice!, style: small),
      ],
      if (p.providerDomain != null) ...[
        const SizedBox(height: 2),
        Text("Its official website: ${p.providerDomain}", style: small),
      ],
      if (p.summaryLabel.isNotEmpty) ...[
        const SizedBox(height: 10),
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Padding(
            padding: EdgeInsets.only(top: 1),
            child: Icon(Icons.pending_outlined, size: 16, color: CcColors.inkMuted),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              p.statusNote != null ? '${p.summaryLabel} · ${p.statusNote}' : p.summaryLabel,
              key: const Key('order-payment-summary'),
              style: CcText.body.copyWith(color: CcColors.ink, fontSize: 13),
            ),
          ),
        ]),
      ],
      for (final r in p.reports)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: CcTile(
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const CcIconBadge(icon: Icons.receipt_rounded, tone: CcTone.neutral, size: 30),
              const SizedBox(width: 10),
              Expanded(
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(r.label, style: CcText.bodyStrong.copyWith(fontSize: 13.5)),
                  const SizedBox(height: 2),
                  Text(
                    [
                      _reportedBy(o, r),
                      if (r.createdAt != null) formatOrderWhen(r.createdAt),
                      'not verified by BROKA',
                      if (r.reference != null) 'reference ${r.reference}',
                    ].join(' · '),
                    style: small,
                  ),
                ]),
              ),
            ]),
          ),
        ),
      if (p.allowedReports.isNotEmpty) ...[
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: [
          for (final kind in p.allowedReports)
            CcButton(
              key: Key('order-report-$kind'),
              label: _reportCopy(kind).button,
              icon: Icons.payments_outlined,
              kind: CcButtonKind.secondary,
              compact: true,
              onPressed: _busy ? null : () => _reportPayment(o, kind),
            ),
        ]),
      ],
      if (!o.isSeller && p.arrangement == null && o.open) ...[
        const SizedBox(height: 12),
        Text(
          "Choose how you pay - directly, or through an independent escrow service - on this "
          "order's page on the web.",
          style: small,
        ),
        const SizedBox(height: 8),
        Align(
          alignment: Alignment.centerLeft,
          child: CcButton(
            key: const Key('order-open-web'),
            label: 'Open the order on the web',
            icon: Icons.open_in_new_rounded,
            kind: CcButtonKind.ghost,
            compact: true,
            onPressed: () => _openOnWeb(o),
          ),
        ),
      ],
    ];
  }

  String _reportedBy(StoreOrder o, StoreOrderPaymentReport r) {
    final mine = (r.actorRole == 'seller') == o.isSeller;
    if (mine) return 'Reported by you';
    return r.actorRole == 'seller' ? 'Reported by the store' : 'Reported by the buyer';
  }

  List<Widget> _history(StoreOrder o) {
    final events = o.events.reversed.toList();
    return [
      for (var i = 0; i < events.length; i++)
        IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            // The timeline: newest on top, a dot per event.
            SizedBox(
              width: 18,
              child: Column(children: [
                const SizedBox(height: 4),
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: i == 0 ? CcColors.violet : CcColors.raised,
                    border: Border.all(color: i == 0 ? CcColors.violetInk : CcColors.hairlineStrong),
                    boxShadow: i == 0 ? [BoxShadow(color: CcColors.violet.withOpacity(0.6), blurRadius: 8)] : null,
                  ),
                ),
                if (i < events.length - 1)
                  Expanded(child: Container(width: 1.5, color: CcColors.hairlineStrong)),
              ]),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(events[i].label, style: CcText.bodyStrong.copyWith(fontSize: 13)),
                  if (events[i].note != null)
                    Text(events[i].note!, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                  Text(formatOrderWhen(events[i].createdAt),
                      style: CcText.micro.copyWith(color: CcColors.inkFaint)),
                ]),
              ),
            ),
          ]),
        ),
      if (o.events.isEmpty) const Text('Nothing yet.', style: CcText.caption),
    ];
  }
}

/// What each payment report is called and what recording it means.
({String button, String title, String body}) _reportCopy(String kind) => switch (kind) {
      'seller_confirmed_receipt' => (
          button: 'I received the payment',
          title: 'Record that you received the payment?',
          body: 'Only once the money is in your M-Pesa, bank account or till. It shows on the '
              'order as your report; BROKA does not see or verify payments.',
        ),
      'seller_reported_escrow_release' => (
          button: 'The escrow service paid me',
          title: 'Record that the escrow service released the payment?',
          body: 'Only once the independent escrow service has paid you. It shows on the order '
              'as your report; BROKA does not see or verify payments.',
        ),
      'buyer_reported_payment_sent' => (
          button: 'I paid the store',
          title: 'Record that you paid the store?',
          body: 'It tells the store what you did and shows on the order as your report. BROKA '
              'does not see or verify payments.',
        ),
      'buyer_reported_escrow_initiated' => (
          button: 'I started the escrow payment',
          title: 'Record that you paid into the escrow service?',
          body: 'It tells the store what you did and shows on the order as your report. The '
              'escrow service is independent of BROKA, and BROKA does not see or verify payments.',
        ),
      _ => (
          button: 'Record a payment',
          title: 'Record a payment?',
          body: 'It shows on the order as your report. BROKA does not see or verify payments.',
        ),
    };

/// Which order a question is about, and its total, as the dialog shows it.
typedef _OrderSummary = ({String label, String value});

/// The panel every question on an order is asked in - the orders popup's
/// (order_attention_dialog.dart): lit glass over the dimmed order, what the
/// step is in a badge beside the question, the order it is about, the
/// consequence in a sentence, and one way on with "Not now" under it. These
/// were the platform's AlertDialog: a flat grey box and two text links, the
/// one plain thing on the order.
class _OrderDialog extends StatelessWidget {
  const _OrderDialog({
    required this.icon,
    required this.title,
    required this.body,
    required this.yes,
    required this.yesKey,
    required this.onYes,
    this.tone = CcTone.brand,
    this.danger = false,
    this.summary,
    this.children = const [],
  });

  final IconData icon;
  final String title;
  final String body;
  final String yes;
  final Key yesKey;
  final VoidCallback onYes;
  final CcTone tone;

  /// Declining, cancelling, rejecting: the panel and the button in red.
  final bool danger;
  final _OrderSummary? summary;

  /// The fields, between the sentence and the buttons.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = danger ? CcTone.danger : tone;
    final s = summary;
    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: CcPanel(
        tone: t,
        toneStrength: 0.9,
        glow: true,
        radius: CcRadius.xl,
        padding: const EdgeInsets.fromLTRB(20, 20, 20, 8),
        child: SingleChildScrollView(
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Row(children: [
              CcIconBadge(icon: icon, tone: t, size: 46),
              const SizedBox(width: 14),
              Expanded(child: Text(title, style: CcText.headline.copyWith(fontSize: 20))),
            ]),
            if (s != null) ...[
              const SizedBox(height: 14),
              CcTile(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                child: Row(children: [
                  const Icon(Icons.receipt_long_rounded, size: 16, color: CcColors.inkMuted),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(s.label,
                        maxLines: 1, overflow: TextOverflow.ellipsis, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                  ),
                  const SizedBox(width: 8),
                  Text(s.value, style: CcText.price),
                ]),
              ),
            ],
            const SizedBox(height: 14),
            Text(body, style: CcText.body),
            ...children,
            const SizedBox(height: 20),
            CcButton(
              key: yesKey,
              label: yes,
              icon: icon,
              kind: danger ? CcButtonKind.danger : CcButtonKind.primary,
              expand: true,
              onPressed: onYes,
            ),
            const SizedBox(height: 2),
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              style: TextButton.styleFrom(foregroundColor: CcColors.inkSoft, minimumSize: const Size(0, 44)),
              child: const Text('Not now'),
            ),
          ]),
        ),
      ),
    );
  }
}

/// A field in an order's question: its label above it, so a long one
/// ("Delivery charge in KES (optional)") is never cut short inside the box,
/// on the command centre's sunken fill with a violet edge while typing.
class _OrderField extends StatelessWidget {
  const _OrderField({
    super.key,
    required this.label,
    required this.controller,
    this.hint,
    this.problem,
    this.maxLength,
    this.multiline = false,
    this.prefix,
    this.helper,
    this.keyboardType,
  });

  final String label;
  final TextEditingController controller;
  final String? hint;
  final String? problem;
  final int? maxLength;
  final bool multiline;
  final String? prefix;
  final String? helper;
  final TextInputType? keyboardType;

  @override
  Widget build(BuildContext context) {
    OutlineInputBorder edge(Color color, [double width = 1]) => OutlineInputBorder(
          borderRadius: BorderRadius.circular(CcRadius.md),
          borderSide: BorderSide(color: color, width: width),
        );
    return Padding(
      padding: const EdgeInsets.only(top: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(left: 2, bottom: 7),
          child: Text(label, style: CcText.caption.copyWith(color: CcColors.ink, fontWeight: FontWeight.w700)),
        ),
        TextField(
          controller: controller,
          maxLength: maxLength,
          minLines: 1,
          maxLines: multiline ? 4 : 1,
          keyboardType: keyboardType ?? (multiline ? TextInputType.multiline : null),
          style: CcText.body.copyWith(color: CcColors.ink, fontSize: 14.5),
          cursorColor: CcColors.violetInk,
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: CcText.body.copyWith(color: CcColors.inkFaint, fontSize: 14),
            prefixText: prefix,
            prefixStyle: CcText.bodyStrong.copyWith(color: CcColors.inkMuted),
            helperText: helper,
            helperStyle: CcText.caption,
            errorText: problem,
            errorStyle: const TextStyle(color: CcColors.dangerInk, fontSize: 12),
            errorMaxLines: 3,
            counterStyle: CcText.micro.copyWith(color: CcColors.inkFaint),
            filled: true,
            fillColor: CcColors.sunken,
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
            border: edge(CcColors.hairlineStrong),
            enabledBorder: edge(CcColors.hairlineStrong),
            focusedBorder: edge(CcColors.violet, 1.4),
            errorBorder: edge(CcColors.danger),
            focusedErrorBorder: edge(CcColors.danger, 1.4),
          ),
        ),
      ]),
    );
  }
}

/// A dialog with one text field: the text ('' when left empty), or null.
class _TextPrompt extends StatefulWidget {
  const _TextPrompt({
    required this.icon,
    required this.tone,
    required this.title,
    required this.body,
    required this.summary,
    required this.label,
    required this.hint,
    required this.yes,
    required this.mustAnswer,
    required this.minLength,
    required this.maxLength,
    required this.problem,
    required this.danger,
  });

  final IconData icon;
  final CcTone tone;
  final String title;
  final String body;
  final _OrderSummary? summary;
  final String label;
  final String? hint;
  final String yes;
  final bool mustAnswer;
  final int minLength;
  final int maxLength;
  final String problem;
  final bool danger;

  @override
  State<_TextPrompt> createState() => _TextPromptState();
}

class _TextPromptState extends State<_TextPrompt> {
  final _text = TextEditingController();
  String? _problem;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _text.text.trim();
    if (widget.mustAnswer && value.length < widget.minLength) {
      setState(() => _problem = widget.problem);
      return;
    }
    Navigator.pop(context, value);
  }

  @override
  Widget build(BuildContext context) => _OrderDialog(
        icon: widget.icon,
        tone: widget.tone,
        title: widget.title,
        body: widget.body,
        summary: widget.summary,
        yes: widget.yes,
        yesKey: const Key('order-prompt-yes'),
        danger: widget.danger,
        onYes: _submit,
        children: [
          _OrderField(
            key: const Key('order-prompt-field'),
            label: widget.label,
            hint: widget.hint,
            controller: _text,
            maxLength: widget.maxLength,
            multiline: true,
            problem: _problem,
          ),
        ],
      );
}

class _AcceptAnswer {
  const _AcceptAnswer({this.deliveryFeeMinor, this.note});
  final int? deliveryFeeMinor;
  final String? note;
}

/// Accepting as the buyer asked: an optional delivery charge and note.
class _AcceptDialog extends StatefulWidget {
  const _AcceptDialog({required this.order, this.summary});
  final StoreOrder order;
  final _OrderSummary? summary;

  @override
  State<_AcceptDialog> createState() => _AcceptDialogState();
}

class _AcceptDialogState extends State<_AcceptDialog> {
  final _fee = TextEditingController();
  final _note = TextEditingController();
  String? _feeProblem;

  @override
  void dispose() {
    _fee.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    int? fee;
    final raw = _fee.text.trim();
    if (widget.order.isDelivery && raw.isNotEmpty) {
      final kes = parseKesInput(raw);
      if (kes == null || kes < 0) {
        setState(() => _feeProblem = 'Enter the delivery charge in shillings, or leave it empty.');
        return;
      }
      fee = (kes * 100).round();
    }
    Navigator.pop(context, _AcceptAnswer(deliveryFeeMinor: fee, note: _note.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final o = widget.order;
    return _OrderDialog(
      icon: Icons.check_circle_rounded,
      tone: CcTone.success,
      title: 'Accept this order?',
      body: 'You can supply everything as the buyer asked, for '
          '${formatMinorKes(o.requestedSubtotalMinor)}'
          '${o.isDelivery ? ' plus any delivery charge' : ''}. The buyer confirms the final '
          'details next, and stock you count is set aside for them meanwhile.',
      summary: widget.summary,
      yes: 'Accept order',
      yesKey: const Key('accept-yes'),
      onYes: _submit,
      children: [
        if (o.isDelivery)
          _OrderField(
            key: const Key('accept-delivery-fee'),
            label: 'Delivery charge (optional)',
            prefix: 'KES ',
            hint: '0',
            helper: 'Leave it empty for no charge.',
            controller: _fee,
            keyboardType: const TextInputType.numberWithOptions(decimal: true),
            problem: _feeProblem,
          ),
        _OrderField(
          key: const Key('accept-note'),
          label: 'Note to the buyer (optional)',
          hint: 'e.g. Delivered within 2 days of your confirmation',
          controller: _note,
          maxLength: 500,
          multiline: true,
        ),
      ],
    );
  }
}

class _Proposal {
  const _Proposal({required this.items, this.fulfilment, this.deliveryFeeMinor, this.note});
  final List<ProposedOrderItem> items;
  final String? fulfilment;
  final int? deliveryFeeMinor;
  final String? note;
}

/// The store's changes: quantities (0 = can't supply), prices, how it is
/// handed over, a delivery charge and a note. The buyer must accept them.
class _ProposeScreen extends StatefulWidget {
  const _ProposeScreen({required this.order, required this.animateBackground});
  final StoreOrder order;
  final bool animateBackground;

  @override
  State<_ProposeScreen> createState() => _ProposeScreenState();
}

class _ProposeScreenState extends State<_ProposeScreen> {
  late final List<int> _quantities = [for (final i in widget.order.items) i.quantity];
  late final List<TextEditingController> _prices = [
    for (final i in widget.order.items) TextEditingController(text: _shillings(i.unitPriceMinor)),
  ];
  late String _fulfilment = widget.order.fulfilment;
  final _fee = TextEditingController();
  final _note = TextEditingController();
  String? _problem;

  static String _shillings(int minor) =>
      minor % 100 == 0 ? '${minor ~/ 100}' : (minor / 100).toStringAsFixed(2);

  @override
  void dispose() {
    for (final c in _prices) {
      c.dispose();
    }
    _fee.dispose();
    _note.dispose();
    super.dispose();
  }

  void _submit() {
    final order = widget.order;
    final items = <ProposedOrderItem>[];
    for (var i = 0; i < order.items.length; i++) {
      final kes = parseKesInput(_prices[i].text);
      if (kes == null || kes <= 0) {
        setState(() => _problem = 'Give every product a price in shillings.');
        return;
      }
      items.add(ProposedOrderItem(
        itemId: order.items[i].id,
        quantity: _quantities[i],
        unitPriceMinor: (kes * 100).round(),
      ));
    }
    if (items.every((i) => i.quantity == 0)) {
      setState(() => _problem = 'Keep at least one product, or decline the order instead.');
      return;
    }
    int? fee;
    if (_fulfilment == 'delivery' && _fee.text.trim().isNotEmpty) {
      final kes = parseKesInput(_fee.text);
      if (kes == null || kes < 0) {
        setState(() => _problem = 'Enter the delivery charge in shillings, or leave it empty.');
        return;
      }
      fee = (kes * 100).round();
    }
    Navigator.pop(
      context,
      _Proposal(
        items: items,
        fulfilment: _fulfilment == order.fulfilment ? null : _fulfilment,
        deliveryFeeMinor: fee,
        note: _note.text.trim(),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final order = widget.order;
    // Delivery needs an address the buyer gave; collection is always possible.
    final canDeliver = order.address != null;
    // The order screen's own page and bar: it is a step of the same order.
    return _OrderPage(
      animate: widget.animateBackground,
      child: Column(children: [
        _OrderBar(
          title: 'Propose changes',
          subtitle: order.reference.isEmpty ? null : 'Order ${order.reference}',
        ),
        Expanded(child: _list(order, canDeliver)),
      ]),
    );
  }

  Widget _list(StoreOrder order, bool canDeliver) {
    const hint = TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.4);
    return ListView(
        key: const Key('propose-list'),
        padding: EdgeInsets.fromLTRB(16, 12, 16, 32 + MediaQuery.paddingOf(context).bottom),
        children: [
          const Text(
            "Change what you can supply. The buyer sees every change and must accept it "
            'before anything goes ahead. Set a quantity to 0 for a product you can\'t supply.',
            style: hint,
          ),
          const SizedBox(height: 14),
          for (var i = 0; i < order.items.length; i++)
            Padding(
              key: Key('propose-item-${order.items[i].id}'),
              padding: const EdgeInsets.only(bottom: 14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Text(order.items[i].name,
                    style: const TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w700)),
                Text('The buyer asked for ${order.items[i].requestedQuantity} at '
                    '${formatMinorKes(order.items[i].requestedUnitPriceMinor)}', style: hint),
                Row(children: [
                  IconButton(
                    key: Key('propose-less-${order.items[i].id}'),
                    tooltip: 'One fewer',
                    icon: const Icon(Icons.remove_circle_outline_rounded, color: BrokaColors.textMid),
                    onPressed: _quantities[i] > 0 ? () => setState(() => _quantities[i] -= 1) : null,
                  ),
                  Text('${_quantities[i]}',
                      key: Key('propose-qty-${order.items[i].id}'),
                      style: const TextStyle(color: BrokaColors.textHigh, fontSize: 16, fontWeight: FontWeight.w800)),
                  IconButton(
                    key: Key('propose-more-${order.items[i].id}'),
                    tooltip: 'One more',
                    icon: const Icon(Icons.add_circle_outline_rounded, color: BrokaColors.textMid),
                    onPressed:
                        _quantities[i] < _maxQuantity ? () => setState(() => _quantities[i] += 1) : null,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: TextField(
                      key: Key('propose-price-${order.items[i].id}'),
                      controller: _prices[i],
                      keyboardType: const TextInputType.numberWithOptions(decimal: true),
                      style: const TextStyle(color: BrokaColors.textHigh),
                      decoration: const InputDecoration(labelText: 'Price each, KES'),
                    ),
                  ),
                ]),
              ]),
            ),
          const Text('How the buyer gets it',
              style: TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w700)),
          const SizedBox(height: 6),
          Wrap(spacing: 8, children: [
            ChoiceChip(
              key: const Key('propose-delivery'),
              label: const Text('Delivery'),
              selected: _fulfilment == 'delivery',
              onSelected: canDeliver ? (_) => setState(() => _fulfilment = 'delivery') : null,
            ),
            ChoiceChip(
              key: const Key('propose-collection'),
              label: const Text('Collection'),
              selected: _fulfilment == 'collection',
              onSelected: (_) => setState(() => _fulfilment = 'collection'),
            ),
          ]),
          if (!canDeliver)
            const Padding(
              padding: EdgeInsets.only(top: 4),
              child: Text('The buyer gave no delivery address, so this order is collected.',
                  style: hint),
            ),
          if (_fulfilment == 'delivery') ...[
            const SizedBox(height: 10),
            TextField(
              key: const Key('propose-delivery-fee'),
              controller: _fee,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              style: const TextStyle(color: BrokaColors.textHigh),
              decoration: const InputDecoration(labelText: 'Delivery charge in KES (optional)'),
            ),
          ],
          const SizedBox(height: 10),
          TextField(
            key: const Key('propose-note'),
            controller: _note,
            maxLength: 500,
            minLines: 1,
            maxLines: 3,
            style: const TextStyle(color: BrokaColors.textHigh),
            decoration: const InputDecoration(labelText: 'Note to the buyer (optional)'),
          ),
          if (_problem != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(_problem!,
                  key: const Key('propose-problem'),
                  style: const TextStyle(color: BrokaColors.danger, fontSize: 12.5)),
            ),
          const SizedBox(height: 16),
          CcButton(
            key: const Key('propose-send'),
            label: 'Send the changes to the buyer',
            icon: Icons.send_rounded,
            expand: true,
            onPressed: _submit,
          ),
        ],
      );
  }
}

/// Where the buyer came from, as the owner would say it: "Came from
/// WhatsApp", not the server's "whatsapp". A source this app does not know
/// yet keeps the server's word rather than becoming "Other".
String _sourceLine(String source) => switch (source) {
      // No share tag and no referring page (stores/stats.py).
      'direct' => 'Opened your store link directly',
      'qr' => 'Came from your QR code',
      'other' => 'Came from another site or app',
      _ when storeSourceLabel(source) == 'Other' => 'Came from $source',
      _ => 'Came from ${storeSourceLabel(source)}',
    };
