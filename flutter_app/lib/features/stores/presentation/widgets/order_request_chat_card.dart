// An order request as a live card inside the store's chat thread.
//
// Checkout posts an `order_request` summary message; this card reads the
// live StoreOrder and shows each side the one next step that matters:
// seller Accepts (instant, stock reserved, optional delivery fee) or
// Declines with a preset reason; then progresses one tap at a time. Once
// accepted, the buyer's Pay button opens the independent escrow provider's
// official site (or they pay the store directly), never BROKA. Full order
// details stay one tap away on StoreOrderScreen.
import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../main.dart' show BrokaColors;
import '../../domain/models/store_order.dart';

class OrderRequestChatCard extends StatefulWidget {
  const OrderRequestChatCard({
    super.key,
    required this.order,
    required this.fallbackText,
    required this.onAction,
    this.busy = false,
    this.errorText,
    this.highlighted = false,
    this.onOpenFullOrder,
  });

  final StoreOrder? order;
  final String fallbackText;
  final Future<void> Function(String action, Map<String, dynamic> body) onAction;
  final bool busy;
  final String? errorText;
  final bool highlighted;
  final VoidCallback? onOpenFullOrder;

  @override
  State<OrderRequestChatCard> createState() => _OrderRequestChatCardState();
}

class _OrderRequestChatCardState extends State<OrderRequestChatCard> {
  bool _feeOpen = false;
  final TextEditingController _feeCtrl = TextEditingController();
  bool _sending = false;

  bool get _busy => widget.busy || _sending;

  @override
  void dispose() {
    _feeCtrl.dispose();
    super.dispose();
  }

  Future<void> _run(String action, [Map<String, dynamic> body = const {}]) async {
    if (_busy) return;
    setState(() => _sending = true);
    try {
      await widget.onAction(action, body);
    } finally {
      if (mounted) setState(() => _sending = false);
    }
  }

  void _accept() {
    final raw = _feeOpen ? double.tryParse(_feeCtrl.text.trim()) : null;
    final feeMinor = raw != null && raw > 0 ? (raw * 100).round() : null;
    _run('accept', {
      'confirm_immediately': true,
      if (feeMinor != null) 'delivery_fee_minor': feeMinor,
    });
  }

  Future<void> _openDecline() async {
    final noteCtrl = TextEditingController();
    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      backgroundColor: BrokaColors.bgCard,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(22))),
      builder: (sheetContext) => Padding(
        padding: EdgeInsets.fromLTRB(18, 16, 18, 18 + MediaQuery.of(sheetContext).viewInsets.bottom),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('Decline this order request',
              style: TextStyle(color: BrokaColors.textHigh, fontSize: 16, fontWeight: FontWeight.w800)),
          const SizedBox(height: 4),
          const Text('Pick a reason - the customer gets a friendly text and push alert.',
              style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
          const SizedBox(height: 12),
          TextField(
            key: const Key('order-decline-note'),
            controller: noteCtrl,
            maxLength: 300,
            style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13.5),
            decoration: const InputDecoration(
              hintText: 'Optional note to the customer',
              counterText: '',
              isDense: true,
            ),
          ),
          const SizedBox(height: 10),
          for (final (code, label) in const [
            ('out_of_stock', 'Out of stock'),
            ('delivery_unavailable', "Can't deliver there"),
            ('other', 'Another reason'),
          ])
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: SizedBox(
                width: double.infinity,
                child: OutlinedButton(
                  key: Key('order-decline-reason-$code'),
                  onPressed: () => Navigator.of(sheetContext).pop(code),
                  child: Text(label),
                ),
              ),
            ),
        ]),
      ),
    );
    final note = noteCtrl.text.trim();
    noteCtrl.dispose();
    if (chosen == null || !mounted) return;
    await _run('decline', {
      'reason_code': chosen,
      if (note.isNotEmpty) 'reason': note,
    });
  }

  /// Payment-deadline banner driven ONLY by backend `payment.deadline`
  /// (`state`, `label`, `remainingText`). Never computes a local timer, and
  /// never renders a countdown for direct payment or reported initiation.
  List<Widget> _deadlineWidgets(StoreOrder o) {
    final d = o.payment.deadline;
    final out = <Widget>[];
    if (d.state == 'counting_down') {
      out.add(Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Text(
          '${d.label}${d.remainingText != null ? ' · ${d.remainingText}' : ''}',
          key: const Key('order-card-payment-deadline'),
          style: const TextStyle(color: BrokaColors.neonCyan, fontSize: 12, fontWeight: FontWeight.w800),
        ),
      ));
    } else if (d.state == 'deadline_passed') {
      out.add(Container(
        key: const Key('order-card-deadline-passed'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: const Color(0xFFF59E0B).withOpacity(0.14),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(d.label, style: const TextStyle(color: Color(0xFFFBBF24), fontSize: 12, fontWeight: FontWeight.w800)),
          const SizedBox(height: 3),
          Text(
            'Stock is still reserved during the grace period'
            '${d.remainingText != null ? ' (${d.remainingText})' : ''}'
            '${d.resolutionUntil != null ? ', until ${formatOrderWhen(d.resolutionUntil)}' : ''}. '
            'The store can extend the payment window.',
            style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5, height: 1.35),
          ),
        ]),
      ));
    } else if (d.state == 'external_payment_pending') {
      out.add(Container(
        key: const Key('order-card-external-pending'),
        margin: const EdgeInsets.only(top: 8),
        padding: const EdgeInsets.all(8),
        decoration: BoxDecoration(
          color: BrokaColors.neonPurple.withOpacity(0.14),
          borderRadius: BorderRadius.circular(10),
        ),
        child: Text(
          '${d.label.isNotEmpty ? d.label : 'Escrow initiation reported - awaiting external confirmation'}\n'
          'Not verified by BROKA · payment timer stopped, stock stays reserved.',
          style: const TextStyle(color: BrokaColors.textHigh, fontSize: 11.5, height: 1.35),
        ),
      ));
    }
    if (d.state != 'not_applicable' && (d.extensionCount > 0 || d.state == 'deadline_passed')) {
      out.add(Padding(
        padding: const EdgeInsets.only(top: 5),
        child: Text('Extensions used: ${d.extensionCount}/${d.maxExtensions}',
            key: const Key('order-card-extension-count'),
            style: const TextStyle(color: BrokaColors.textMid, fontSize: 11)),
      ));
    }
    return out;
  }

  Future<void> _pay() async {
    final pay = widget.order?.payment;
    final url = pay?.providerUrl;
    if (url == null || !url.startsWith('https://')) return;
    final uri = Uri.tryParse(url);
    final domain = pay?.providerDomain?.toLowerCase();
    if (uri == null || domain == null) return;
    // Defense in depth: open nothing whose host isn't the provider's own domain.
    final host = uri.host.toLowerCase();
    if (host != domain && host != 'www.$domain') return;
    await launchUrl(uri, mode: LaunchMode.externalApplication);
  }

  @override
  Widget build(BuildContext context) {
    final o = widget.order;
    return Container(
      key: const Key('order-request-card'),
      constraints: BoxConstraints(maxWidth: MediaQuery.sizeOf(context).width * 0.82),
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(colors: [
          const Color(0xFF241A44).withOpacity(0.97),
          BrokaColors.bgCard.withOpacity(0.98),
        ], begin: Alignment.topLeft, end: Alignment.bottomRight),
        borderRadius: BorderRadius.circular(18),
        border: Border.all(
          color: widget.highlighted ? BrokaColors.neonCyan : BrokaColors.neonPurple.withOpacity(0.6),
          width: widget.highlighted ? 1.6 : 1,
        ),
      ),
      child: o == null ? _loading() : _loaded(o),
    );
  }

  Widget _loading() => Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Row(children: [
          Icon(Icons.receipt_long_rounded, size: 16, color: Color(0xFFB69CFF)),
          SizedBox(width: 6),
          Text('Order request', style: TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w800, fontSize: 13)),
        ]),
        const SizedBox(height: 8),
        Text(widget.fallbackText, style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13.5, height: 1.4)),
        if (widget.errorText != null) ...[
          const SizedBox(height: 6),
          Text(widget.errorText!, key: const Key('order-card-error'), style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12)),
        ] else
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2)),
          ),
      ]);

  Widget _loaded(StoreOrder o) {
    return Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min, children: [
      Row(children: [
        Expanded(
          child: Text('Order ${o.reference}',
              maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w800, fontSize: 13.5)),
        ),
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
          decoration: BoxDecoration(
            color: BrokaColors.neonPurple.withOpacity(0.22),
            borderRadius: BorderRadius.circular(20),
          ),
          child: Text(o.statusLabel, style: const TextStyle(color: Color(0xFFD6C7FF), fontSize: 10.5, fontWeight: FontWeight.w700)),
        ),
      ]),
      const SizedBox(height: 8),
      for (final item in o.items)
        Padding(
          padding: const EdgeInsets.only(bottom: 3),
          child: Row(children: [
            Expanded(
              child: Text('${item.quantity} × ${item.name}',
                  maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13)),
            ),
            Text(formatMinorKes(item.lineTotalMinor), style: const TextStyle(color: BrokaColors.textMid, fontSize: 12)),
          ]),
        ),
      const SizedBox(height: 4),
      Text(
        o.isDelivery ? 'Delivery: ${o.address ?? 'address on order'}' : 'Collect from ${o.storeName ?? 'store'}',
        style: const TextStyle(color: BrokaColors.textMid, fontSize: 12),
      ),
      Text('Estimated: ${formatMinorKes(o.displayTotalMinor)} · ${_paymentLabel(o)}',
          style: const TextStyle(color: BrokaColors.textMid, fontSize: 12)),
      if (o.declineReason != null && o.declineReason!.isNotEmpty)
        Padding(
          padding: const EdgeInsets.only(top: 6),
          child: Text('Reason: ${o.declineReason}${o.isSeller ? '' : ' — reply below for another option.'}',
              style: const TextStyle(color: Color(0xFFFDA4AF), fontSize: 12)),
        ),
      ..._deadlineWidgets(o),
      const SizedBox(height: 10),
      if (o.isSeller) ..._sellerControls(o) else ..._buyerControls(o),
      if (widget.errorText != null)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Text(widget.errorText!, key: const Key('order-card-error'), style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12)),
        ),
      const SizedBox(height: 4),
      InkWell(
        key: const Key('order-card-details'),
        onTap: widget.onOpenFullOrder,
        child: const Padding(
          padding: EdgeInsets.symmetric(vertical: 4),
          child: Text('Full order details ›', style: TextStyle(color: Color(0xFFB69CFF), fontSize: 12, fontWeight: FontWeight.w600)),
        ),
      ),
    ]);
  }

  String _paymentLabel(StoreOrder o) {
    final p = o.payment;
    if (p.arrangement == 'direct_to_seller') return 'Pay store directly';
    if (p.providerName != null) return 'Escrow: ${p.providerName}';
    return 'Escrow (recommended)';
  }

  List<Widget> _sellerControls(StoreOrder o) {
    if (o.can(StoreOrderAction.accept)) {
      return [
        InkWell(
          onTap: _busy ? null : () => setState(() => _feeOpen = !_feeOpen),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(_feeOpen ? Icons.check_box_rounded : Icons.check_box_outline_blank_rounded, size: 17, color: const Color(0xFFB69CFF)),
            const SizedBox(width: 6),
            const Text('Add a delivery fee (optional)', style: TextStyle(color: BrokaColors.textMid, fontSize: 12)),
          ]),
        ),
        if (_feeOpen)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: SizedBox(
              height: 40,
              child: TextField(
                key: const Key('order-card-fee-field'),
                controller: _feeCtrl,
                keyboardType: const TextInputType.numberWithOptions(decimal: true),
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13),
                decoration: const InputDecoration(hintText: 'Delivery fee in KSh', isDense: true, border: OutlineInputBorder()),
              ),
            ),
          ),
        const SizedBox(height: 8),
        Wrap(spacing: 8, runSpacing: 8, children: [
          FilledButton(
            key: const Key('order-card-accept'),
            onPressed: _busy ? null : _accept,
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF7C3AED)),
            child: Text(_busy ? 'Working…' : 'Accept'),
          ),
          OutlinedButton(
            key: const Key('order-card-decline'),
            onPressed: _busy ? null : _openDecline,
            child: const Text('Decline'),
          ),
        ]),
      ];
    }
    final d = o.payment.deadline;
    return [
      if (d.extensionRequestedAt != null && o.status == StoreOrderStatus.confirmed)
        const Padding(
          padding: EdgeInsets.only(bottom: 6),
          child: Text('Buyer requested more time',
              key: Key('order-card-extension-requested'),
              style: TextStyle(color: Color(0xFFFBBF24), fontSize: 11.5, fontWeight: FontWeight.w700)),
        ),
      Wrap(spacing: 8, runSpacing: 8, children: [
        if (o.can(StoreOrderAction.startPreparing))
          FilledButton(
            key: const Key('order-card-prepare'),
            onPressed: _busy ? null : () => _run('start_preparing'),
            child: const Text('Start preparing'),
          ),
        if (o.can(StoreOrderAction.markReady))
          OutlinedButton(
            onPressed: _busy ? null : () => _run('mark_ready'),
            child: const Text('Ready for collection'),
          ),
        if (o.can(StoreOrderAction.dispatch))
          FilledButton(
            key: const Key('order-card-dispatch'),
            onPressed: _busy ? null : () => _run('dispatch'),
            child: const Text('Mark dispatched'),
          ),
        if (o.can(StoreOrderAction.markDelivered))
          FilledButton(
            onPressed: _busy ? null : () => _run('mark_delivered'),
            child: const Text('Report delivered'),
          ),
        if (o.can(StoreOrderAction.approvePaymentExtension))
          FilledButton(
            key: const Key('order-card-extend-payment'),
            onPressed: _busy ? null : () => _run('approve_payment_extension'),
            child: Text(d.extensionDurationLabel.isNotEmpty
                ? 'Extend by ${d.extensionDurationLabel}'
                : 'Extend payment time'),
          ),
      ]),
    ];
  }

  List<Widget> _buyerControls(StoreOrder o) {
    final pay = o.payment;
    final widgets = <Widget>[];
    if (o.status == StoreOrderStatus.submitted) {
      widgets.add(const Text('Waiting for the store to reply. Stock is reserved once they accept.',
          style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5)));
    }
    if (o.can(StoreOrderAction.confirm)) {
      widgets.add(FilledButton(
        key: const Key('order-card-confirm'),
        onPressed: _busy ? null : () => _run('confirm', {'revision': o.revision}),
        child: const Text('Confirm details'),
      ));
    }
    if (o.status == StoreOrderStatus.confirmed) {
      final hasUrl = pay.providerUrl != null && pay.providerUrl!.startsWith('https://');
      if (hasUrl) {
        widgets.add(SizedBox(
          width: double.infinity,
          child: FilledButton.icon(
            key: const Key('order-card-pay'),
            onPressed: _busy ? null : _pay,
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF10B981), foregroundColor: const Color(0xFF04140D)),
            icon: const Icon(Icons.open_in_new_rounded, size: 16),
            label: Text('Pay with ${pay.providerName ?? 'escrow provider'}'),
          ),
        ));
        if (pay.providerDomain != null) {
          widgets.add(Padding(
            padding: const EdgeInsets.only(top: 4),
            child: Text('Official site: ${pay.providerDomain}. BROKA never holds your money.',
                style: const TextStyle(color: BrokaColors.textMid, fontSize: 11)),
          ));
        }
      } else if (pay.arrangement == 'direct_to_seller') {
        widgets.add(Text('Pay ${o.storeName ?? 'the store'} directly using the details agreed in this chat.',
            style: const TextStyle(color: BrokaColors.textMid, fontSize: 12)));
      }
      widgets.add(const SizedBox(height: 6));
      widgets.add(Wrap(spacing: 8, runSpacing: 6, children: [
        if (pay.allowedReports.contains('buyer_reported_escrow_initiated'))
          OutlinedButton(
            key: const Key('order-card-report-escrow'),
            onPressed: _busy ? null : () => _run('payment-reports', {'kind': 'buyer_reported_escrow_initiated'}),
            child: const Text("I've started escrow"),
          ),
        if (pay.allowedReports.contains('buyer_reported_payment_sent'))
          OutlinedButton(
            onPressed: _busy ? null : () => _run('payment-reports', {'kind': 'buyer_reported_payment_sent'}),
            child: const Text("I've paid the store"),
          ),
        if (o.can(StoreOrderAction.requestPaymentExtension))
          OutlinedButton(
            key: const Key('order-card-request-extension'),
            onPressed: _busy ? null : () => _run('request_payment_extension'),
            child: const Text('Request more time'),
          ),
      ]));
    }
    if (o.can(StoreOrderAction.confirmReceived)) {
      widgets.add(FilledButton(
        key: const Key('order-card-received'),
        onPressed: _busy ? null : () => _run('confirm_received'),
        child: const Text('Confirm received'),
      ));
    }
    return widgets;
  }
}
