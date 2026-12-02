// Where a store order is on its way from the buyer's request to the buyer
// saying it arrived - drawn the same way on the Orders list and on the
// order itself, so "Confirmed" is always the third light.
//
// The stages are the backend's lifecycle (store_orders/lifecycle.py),
// grouped as the owner meets them. An order that ended without a sale
// (declined, cancelled, expired) has no stage: it is said, not drawn as a
// half-lit bar that could read as "still going".
import 'package:flutter/material.dart';

import '../../domain/models/store_order.dart';
import '../command_center/command_center.dart';

abstract final class StoreOrderLifecycle {
  static const stages = ['Requested', 'Answered', 'Confirmed', 'Handed over', 'Received'];

  /// 0..4, or null when the order ended without a sale or is a status this
  /// app does not know.
  static int? stageOf(StoreOrderStatus s) => switch (s) {
        StoreOrderStatus.submitted => 0,
        StoreOrderStatus.sellerProposedChanges || StoreOrderStatus.awaitingBuyerConfirmation => 1,
        StoreOrderStatus.confirmed || StoreOrderStatus.preparing => 2,
        StoreOrderStatus.readyForPickup ||
        StoreOrderStatus.dispatched ||
        StoreOrderStatus.delivered =>
          3,
        StoreOrderStatus.completed => 4,
        _ => null,
      };

  /// The tone a status is shown in: what waits on the store stands out,
  /// what waits on the buyer is calm, a completed order is green.
  static CcTone toneOf(StoreOrderStatus s, {bool needsAction = false}) {
    if (s == StoreOrderStatus.completed) return CcTone.success;
    if (s.endedWithoutSale) return CcTone.neutral;
    if (needsAction) return CcTone.warning;
    return CcTone.info;
  }

  static IconData iconOf(StoreOrderStatus s) => switch (s) {
        StoreOrderStatus.submitted => Icons.mark_email_unread_rounded,
        StoreOrderStatus.sellerProposedChanges => Icons.edit_note_rounded,
        StoreOrderStatus.awaitingBuyerConfirmation => Icons.hourglass_top_rounded,
        StoreOrderStatus.confirmed || StoreOrderStatus.preparing => Icons.inventory_rounded,
        StoreOrderStatus.readyForPickup => Icons.storefront_rounded,
        StoreOrderStatus.dispatched => Icons.local_shipping_rounded,
        StoreOrderStatus.delivered => Icons.where_to_vote_rounded,
        StoreOrderStatus.completed => Icons.task_alt_rounded,
        StoreOrderStatus.declined || StoreOrderStatus.cancelled => Icons.block_rounded,
        StoreOrderStatus.expired => Icons.timer_off_rounded,
        StoreOrderStatus.unknown => Icons.receipt_long_rounded,
      };
}

/// The lifecycle as five lights. [compact] for a list row: segments only.
/// Full: a dot per stage with its name, the current one ringed.
class StoreOrderStepper extends StatelessWidget {
  const StoreOrderStepper({super.key, required this.status, this.needsAction = false, this.compact = false});
  final StoreOrderStatus status;
  final bool needsAction;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final stage = StoreOrderLifecycle.stageOf(status);
    if (stage == null) {
      return CcBadge(
        label: status == StoreOrderStatus.unknown ? 'Status not known to this app' : 'Ended without a sale',
        icon: StoreOrderLifecycle.iconOf(status),
        dense: compact,
      );
    }
    final tone = StoreOrderLifecycle.toneOf(status, needsAction: needsAction);
    const stages = StoreOrderLifecycle.stages;
    return Semantics(
      label: 'Step ${stage + 1} of ${stages.length}: ${stages[stage]}',
      excludeSemantics: true,
      child: compact ? _segments(stage, tone) : _full(stage, tone),
    );
  }

  Widget _segments(int stage, CcTone tone) => Row(children: [
        for (var i = 0; i < StoreOrderLifecycle.stages.length; i++) ...[
          if (i > 0) const SizedBox(width: 4),
          Expanded(
            child: Container(
              height: 4,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(2),
                color: i < stage
                    ? tone.color.withOpacity(0.55)
                    : i == stage
                        ? tone.color
                        : Colors.white.withOpacity(0.08),
                boxShadow: i == stage ? [BoxShadow(color: tone.color.withOpacity(0.6), blurRadius: 6)] : null,
              ),
            ),
          ),
        ],
      ]);

  Widget _full(int stage, CcTone tone) {
    const stages = StoreOrderLifecycle.stages;
    return Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
      for (var i = 0; i < stages.length; i++)
        Expanded(
          child: Column(children: [
            Row(children: [
              Expanded(
                child: i == 0
                    ? const SizedBox.shrink()
                    : Container(height: 2, color: i <= stage ? tone.color.withOpacity(0.6) : Colors.white.withOpacity(0.08)),
              ),
              Container(
                width: i == stage ? 22 : 14,
                height: i == stage ? 22 : 14,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: i < stage ? tone.color.withOpacity(0.7) : (i == stage ? tone.fill(1.6) : CcColors.raised),
                  border: Border.all(
                      color: i <= stage ? tone.color : Colors.white.withOpacity(0.14), width: i == stage ? 2 : 1),
                  boxShadow: i == stage ? [BoxShadow(color: tone.color.withOpacity(0.55), blurRadius: 10)] : null,
                ),
                child: i < stage
                    ? const Icon(Icons.check_rounded, size: 10, color: Colors.black)
                    : i == stage
                        ? Center(
                            child: Container(
                              width: 8,
                              height: 8,
                              decoration: BoxDecoration(shape: BoxShape.circle, color: tone.color),
                            ),
                          )
                        : null,
              ),
              Expanded(
                child: i == stages.length - 1
                    ? const SizedBox.shrink()
                    : Container(height: 2, color: i < stage ? tone.color.withOpacity(0.6) : Colors.white.withOpacity(0.08)),
              ),
            ]),
            const SizedBox(height: 6),
            // A word to a line, shrunk to fit its fifth of the row if one
            // is wider: left to wrap, a word too long for the line was
            // broken inside it, and on a 360dp phone "Confirmed" read
            // "Confirme" over "d".
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 2),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(stages[i].replaceAll(' ', '\n'),
                    textAlign: TextAlign.center,
                    softWrap: false,
                    style: TextStyle(
                      color: i == stage ? tone.ink : (i < stage ? CcColors.inkSoft : CcColors.inkFaint),
                      fontSize: 10.5,
                      height: 1.2,
                      fontWeight: i == stage ? FontWeight.w800 : FontWeight.w600,
                    )),
              ),
            ),
          ]),
        ),
    ]);
  }
}
