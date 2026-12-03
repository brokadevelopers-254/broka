// The popup a store's owner sees when they open or resume BROKA with orders
// waiting on them: one card for everything - how many orders need them, what
// kind, the first few, and the unread updates - never one per order.
//
// Two ways on, and one way out: View order opens the most urgent order (the
// request with the soonest deadline), Go to Orders opens My Store's Orders,
// and "Not now" closes it. Closing it counts as seen: the same updates do
// not come back (OrderAttentionLedger). Opening it does not answer anything.
import 'package:flutter/material.dart';

import '../domain/models/store_order.dart';
import '../domain/order_attention.dart';
import 'command_center/command_center.dart';

enum OrderAttentionChoice { viewOrder, goToOrders }

/// Shows the popup; resolves with the owner's choice, or null if they
/// dismissed it (Not now, the back button, a tap outside).
Future<OrderAttentionChoice?> showOrderAttention(BuildContext context, OrderAttention attention) =>
    showDialog<OrderAttentionChoice>(
      context: context,
      barrierDismissible: true,
      builder: (_) => OrderAttentionDialog(attention: attention),
    );

class OrderAttentionDialog extends StatelessWidget {
  const OrderAttentionDialog({super.key, required this.attention});
  final OrderAttention attention;

  @override
  Widget build(BuildContext context) {
    final a = attention;
    final tone = a.waiting > 0 ? CcTone.warning : CcTone.brand;
    final lead = a.leadOrderId;
    final reference = a.leadReference;
    return Dialog(
      key: const Key('order-attention'),
      backgroundColor: Colors.transparent,
      elevation: 0,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 24),
      child: CcPanel(
        tone: tone,
        toneStrength: 0.9,
        glow: true,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            CcIconBadge(icon: Icons.notifications_active_rounded, tone: tone, size: 44),
            const SizedBox(width: 12),
            Expanded(
              child: Text(a.title,
                  key: const Key('order-attention-title'), style: CcText.headline.copyWith(fontSize: 19)),
            ),
          ]),
          const SizedBox(height: 12),
          for (final line in a.lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Padding(
                  padding: EdgeInsets.only(top: 6, right: 8),
                  child: Icon(Icons.circle, size: 5, color: CcColors.inkMuted),
                ),
                Expanded(child: Text(line, style: CcText.body.copyWith(fontSize: 14))),
              ]),
            ),
          if (a.orders.isNotEmpty) ...[
            const SizedBox(height: 10),
            for (final o in a.orders) _OrderRow(order: o),
            if (a.waiting > a.orders.length)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text('and ${a.waiting - a.orders.length} more in Orders', style: CcText.caption),
              ),
          ],
          const SizedBox(height: 16),
          if (lead != null)
            CcButton(
              key: const Key('order-attention-view'),
              label: reference == null ? 'View order' : 'View order $reference',
              icon: Icons.receipt_long_rounded,
              expand: true,
              onPressed: () => Navigator.of(context).pop(OrderAttentionChoice.viewOrder),
            ),
          if (lead != null) const SizedBox(height: 8),
          CcButton(
            key: const Key('order-attention-orders'),
            label: 'Go to Orders',
            icon: Icons.inventory_2_outlined,
            kind: lead == null ? CcButtonKind.primary : CcButtonKind.secondary,
            expand: true,
            onPressed: () => Navigator.of(context).pop(OrderAttentionChoice.goToOrders),
          ),
          const SizedBox(height: 4),
          TextButton(
            key: const Key('order-attention-dismiss'),
            onPressed: () => Navigator.of(context).pop(),
            style: TextButton.styleFrom(foregroundColor: CcColors.inkSoft, minimumSize: const Size(0, 44)),
            child: const Text('Not now'),
          ),
        ]),
      ),
    );
  }
}

class _OrderRow extends StatelessWidget {
  const _OrderRow({required this.order});
  final StoreOrderSummary order;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final answerBy = o.status == StoreOrderStatus.submitted && o.expiresAt != null
        ? 'Answer by ${formatOrderWhen(o.expiresAt)}'
        : null;
    return Padding(
      key: Key('order-attention-row-${o.id}'),
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text([o.reference, if (o.buyerName != null) o.buyerName!].join(' · '),
                maxLines: 1, overflow: TextOverflow.ellipsis, style: CcText.titleSmall.copyWith(fontSize: 14)),
            Text([o.status.dashboardLabel, if (answerBy != null) answerBy].join(' · '),
                maxLines: 1, overflow: TextOverflow.ellipsis, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
          ]),
        ),
        const SizedBox(width: 8),
        Text(formatMinorKes(o.totalMinor), style: CcText.figures(CcText.titleSmall.copyWith(fontSize: 14))),
      ]),
    );
  }
}
