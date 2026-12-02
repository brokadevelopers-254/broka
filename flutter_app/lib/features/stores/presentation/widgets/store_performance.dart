// BROKA — My Store's performance panels
//
// How the store is doing, from one owner-only request: GET
// /stores/{id}/insights (backend stores/insights.py), loaded by
// StoreInsightsController. The backend measures every figure; these
// panels parse and draw them, and never assemble a total of their own: a
// chart built on the phone from several endpoints drifts from the
// server's totals the first time one of them changes.
//
// The panels, in the order the Overview shows them:
//   StorePerformancePanel   visitors over the period, interactive, and the
//                           KPIs under it: buyer intent first (interested,
//                           chats, saves), then reach (views, shares)
//   StoreOrderFunnelPanel   order requests, from sent to received
//   StoreReputationPanel    the /10 rating, what it is made of, the rank
//   StoreTrendDeck          one graph per metric - views, rating, reviews,
//                           reply time - never one graph behind a switch
//   StoreTopProductsPanel   what buyers looked at most
//   StoreSourcesPanel       where visitors came from
// StorePerformanceSection is all of them in one column, for a screen that
// wants the lot.
//
// WHAT "REALTIME" MEANS HERE, EXACTLY
//   * the live-visitor count is a real count of distinct visitors in the
//     last five minutes (backend stats.live_visitors);
//   * the numbers refresh themselves while they are on screen
//     (store_insights_controller.dart has the pacing).
//
// A dash, never a zero, for a value that has not loaded: a zero on this
// screen means "nobody came", which is a very different message from
// "still loading".
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../../models/seller_standing.dart';
import '../../../../utils/price_format.dart';
import '../../../../widgets/axis_line_chart.dart' show shortDate;
import '../../../../widgets/factor_trend_chart.dart';
import '../../data/repositories/stores_repository.dart';
import '../../domain/models/store_insights.dart';
import '../../domain/models/store_order.dart' show formatMinorKes;
import '../command_center/command_center.dart';
import 'store_insights_controller.dart';

export 'store_insights_controller.dart' show StoreInsightsController, storeInsightsTicksBetween;

/// Every performance panel in one column, loading its own numbers unless
/// it is handed a [controller] that already does.
class StorePerformanceSection extends StatefulWidget {
  const StorePerformanceSection({
    super.key,
    required this.storeId,
    required this.repo,
    this.refreshTick = 0,
    this.onOpenProduct,
    this.animate = true,
    this.controller,
  });

  final String storeId;
  final StoresRepository repo;

  /// Bumped by the parent on pull-to-refresh, so one gesture refreshes the
  /// whole screen rather than only the panels above this one.
  final int refreshTick;

  /// Opens a product from "Top products". Null hides the tap.
  final void Function(String listingId)? onOpenProduct;

  /// False in tests: no self-refresh timer and no ambient motion, so a
  /// test's pump loop stays deterministic.
  final bool animate;

  final StoreInsightsController? controller;

  @override
  State<StorePerformanceSection> createState() => _StorePerformanceSectionState();
}

class _StorePerformanceSectionState extends State<StorePerformanceSection> {
  StoreInsightsController? _own;

  StoreInsightsController get _c => widget.controller ?? _own!;

  @override
  void initState() {
    super.initState();
    _attach();
  }

  void _attach() {
    if (widget.controller == null) {
      _own = StoreInsightsController(storeId: widget.storeId, repo: widget.repo, poll: widget.animate);
    }
    unawaited(_c.open());
    _c.watch();
  }

  @override
  void didUpdateWidget(StorePerformanceSection old) {
    super.didUpdateWidget(old);
    if (old.storeId != widget.storeId || old.controller != widget.controller) {
      (old.controller ?? _own)?.unwatch();
      _own?.dispose();
      _own = null;
      _attach();
    } else if (old.refreshTick != widget.refreshTick) {
      unawaited(_c.load(silent: true));
    }
  }

  @override
  void dispose() {
    _c.unwatch();
    _own?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return CcMotionScope(
      ambient: widget.animate && CcMotionScope.ambientOf(context),
      child: StoreInsightsView(
        controller: _c,
        builder: (context, data) {
          final orders = data.orders;
          return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            StorePerformancePanel(controller: _c),
            if (orders != null && orders.enabled) ...[
              const SizedBox(height: 14),
              StoreOrderFunnelPanel(insights: data, orders: orders),
            ],
            const SizedBox(height: 14),
            StoreReputationPanel(insights: data),
            const SizedBox(height: 14),
            StoreTrendDeck(insights: data),
            if (data.topProducts.isNotEmpty) ...[
              const SizedBox(height: 14),
              StoreTopProductsPanel(insights: data, onOpenProduct: widget.onOpenProduct),
            ],
            if (data.positives.isNotEmpty || data.negatives.isNotEmpty) ...[
              const SizedBox(height: 14),
              StoreAdvicePanel(insights: data),
            ],
            const SizedBox(height: 14),
            StoreSourcesPanel(insights: data),
          ]);
        },
      ),
    );
  }
}

/// The numbers' three states: loading (the shape of what is coming), a
/// first load that failed (said, with a retry), and the numbers.
class StoreInsightsView extends StatelessWidget {
  const StoreInsightsView({super.key, required this.controller, required this.builder});
  final StoreInsightsController controller;
  final Widget Function(BuildContext context, StoreInsights data) builder;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final data = controller.data;
          if (data != null) return builder(context, data);
          if (controller.loading) return const CcSkeleton(key: Key('store-insights-loading'));
          return CcEmptyState(
            key: const Key('store-insights-error'),
            icon: Icons.cloud_off_rounded,
            tone: CcTone.warning,
            compact: true,
            title: "Couldn't load your numbers",
            body: controller.error,
            actions: [
              CcButton(
                label: 'Retry',
                icon: Icons.refresh_rounded,
                kind: CcButtonKind.secondary,
                compact: true,
                onPressed: controller.retry,
              ),
            ],
          );
        },
      );
}

// ── Performance: visitors, then the KPIs ────────────────────────────────────

class StorePerformancePanel extends StatelessWidget {
  const StorePerformancePanel({super.key, required this.controller});
  final StoreInsightsController controller;

  static List<CcSeriesPoint> _series(List<StoreDayPoint> s) =>
      [for (final p in s) CcSeriesPoint(p.date, p.count.toDouble())];

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: controller,
        builder: (context, _) {
          final d = controller.data;
          if (d == null) return const SizedBox.shrink();
          return CcPanel(
            key: const Key('store-trend-card'),
            // One panel per screen glows (the hero); this one is lit at its
            // corner like the rest. It was tinted and lit blue, and with the
            // hero in cyan the Overview had no violet in it at all.
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                const Expanded(
                  child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text('PERFORMANCE', style: CcText.eyebrow),
                    SizedBox(height: 4),
                    Text('Store visitors', style: CcText.title),
                  ]),
                ),
                AnimatedSwitcher(
                  duration: const Duration(milliseconds: 200),
                  child: controller.changingPeriod
                      ? const SizedBox(
                          key: Key('period-changing'),
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2, color: CcColors.violet),
                        )
                      : d.liveVisitors > 0
                          ? Row(key: const Key('store-live-visitors'), mainAxisSize: MainAxisSize.min, children: [
                              const CcLiveDot(),
                              Text('${d.liveVisitors} browsing now',
                                  style: CcText.micro.copyWith(color: CcColors.successInk)),
                            ])
                          : const SizedBox.shrink(),
                ),
              ]),
              const SizedBox(height: 14),
              // One period for every figure on the screen. Three equal
              // segments stay reachable at large text sizes.
              CcSegmented<int>(
                segments: [
                  for (final days in const [7, 30, 90])
                    (value: days, label: '$days days', key: Key('period-$days')),
                ],
                selected: controller.days,
                onChanged: controller.setPeriod,
              ),
              const SizedBox(height: 16),
              Row(
                crossAxisAlignment: CrossAxisAlignment.end,
                children: [
                  CcMetric(key: const Key('kpi-visits'), value: d.visits.value, style: CcText.display),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                        Text(d.visits.value == 1 ? 'visitor' : 'visitors', style: CcText.caption),
                        const SizedBox(height: 3),
                        CcDelta(
                          changePercent: d.visits.changePercent,
                          isNew: d.visits.isNew,
                          suffix: 'vs previous ${d.days} days',
                        ),
                      ]),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 14),
              CcTrendChart(
                key: const Key('store-chart-visits'),
                points: _series(d.visitSeries),
                color: CcColors.violet,
                gradient: const [CcColors.violet, CcColors.blue],
                height: 168,
                unit: 'visitors',
                format: (v) => v.round().toString(),
                semanticsLabel: _seriesSummary('Store visitors', d.visitSeries, d.days),
              ),
              if (controller.refreshFailed) ...[
                const SizedBox(height: 10),
                CcNotice(
                  key: const Key('store-insights-stale'),
                  tone: CcTone.warning,
                  icon: Icons.cloud_off_rounded,
                  text: "Couldn't refresh. These are the last numbers saved on this phone.",
                  action: GestureDetector(
                    onTap: controller.retry,
                    child: const Text('Try again',
                        style: TextStyle(color: CcColors.warningInk, fontWeight: FontWeight.w800, fontSize: 12.5)),
                  ),
                ),
              ],
              const SizedBox(height: 18),
              // Buyer intent first: someone writing or saving is closer to
              // buying than someone looking. Then reach.
              LayoutBuilder(builder: (context, box) {
                // Three across even on a narrow phone, a little denser,
                // rather than two and an orphan.
                final dense = box.maxWidth < 330;
                // A tile's own sparkline only where there is room beside
                // the number for it.
                final roomy3 = (box.maxWidth - 16) / 3 >= 120;
                final roomy2 = (box.maxWidth - 8) / 2 >= 120;
                return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  const CcEyebrow('Buyer intent'),
                  _TileRow(children: [
                    CcStatTile(
                      key: const Key('kpi-interested'),
                      icon: CcIcons.interested,
                      label: 'Interested',
                      value: d.interestedBuyers.value,
                      tone: CcTone.success,
                      dense: dense,
                      delta: CcDelta(changePercent: d.interestedBuyers.changePercent, isNew: d.interestedBuyers.isNew),
                    ),
                    CcStatTile(
                      key: const Key('kpi-chats'),
                      icon: CcIcons.chats,
                      label: 'Chats',
                      value: d.chats.value,
                      tone: CcTone.brand,
                      dense: dense,
                      spark: roomy3 ? [for (final p in d.chatSeries) p.count.toDouble()] : null,
                      delta: CcDelta(changePercent: d.chats.changePercent, isNew: d.chats.isNew),
                    ),
                    CcStatTile(
                      key: const Key('kpi-saves'),
                      icon: CcIcons.saves,
                      label: 'Saves',
                      value: d.saves.value,
                      tone: CcTone.warning,
                      dense: dense,
                      delta: CcDelta(changePercent: d.saves.changePercent, isNew: d.saves.isNew),
                    ),
                  ]),
                  const SizedBox(height: 14),
                  const CcEyebrow('Reach'),
                  _TileRow(children: [
                    CcStatTile(
                      key: const Key('kpi-views'),
                      icon: CcIcons.views,
                      label: 'Product views',
                      value: d.productViews.value,
                      tone: CcTone.info,
                      dense: dense,
                      spark: roomy2 ? [for (final p in d.viewSeries) p.count.toDouble()] : null,
                      delta: d.productViews.exact
                          ? CcDelta(changePercent: d.productViews.changePercent, isNew: d.productViews.isNew)
                          : null,
                      // A lifetime counter is labelled as such rather than
                      // passed off as this period's traffic.
                      footnote: d.productViews.exact ? null : 'since tracking began',
                    ),
                    CcStatTile(
                      key: const Key('kpi-shares'),
                      icon: CcIcons.shares,
                      label: 'Shares',
                      value: d.shares.value,
                      tone: CcTone.brand,
                      dense: dense,
                      delta: CcDelta(changePercent: d.shares.changePercent, isNew: d.shares.isNew),
                    ),
                  ]),
                ]);
              }),
            ]),
          );
        },
      );
}

/// Tiles side by side in equal columns, as tall as the tallest.
class _TileRow extends StatelessWidget {
  const _TileRow({required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) => IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0) const SizedBox(width: 8),
            Expanded(child: children[i]),
          ],
        ]),
      );
}

/// What a screen reader hears for a daily series.
String _seriesSummary(String what, List<StoreDayPoint> s, int days) {
  if (s.isEmpty) return '$what, last $days days: no data yet.';
  final total = s.fold<int>(0, (sum, p) => sum + p.count);
  var best = s.first;
  for (final p in s) {
    if (p.count > best.count) best = p;
  }
  return '$what, last $days days: $total in all, the most on ${shortDate(best.date)} with ${best.count}.';
}

// ── Orders ──────────────────────────────────────────────────────────────────

/// Store orders for the period, from the request to the buyer saying it
/// arrived: each stage counted when it happened, and the server's rates
/// between them with the counts they are made of. No money is presented
/// as received: the one amount is the agreed total of completed orders,
/// and the panel says it is not revenue.
class StoreOrderFunnelPanel extends StatelessWidget {
  const StoreOrderFunnelPanel({super.key, required this.insights, required this.orders});
  final StoreInsights insights;
  final StoreOrderInsights orders;

  static String _rate(StoreOrderRate r) => r.percent == null
      ? '–'
      : '${r.numerator} of ${r.denominator} · '
          '${r.percent!.toStringAsFixed(r.percent! % 1 == 0 ? 0 : 1)}%';

  @override
  Widget build(BuildContext context) {
    final o = orders;
    StoreOrderRate? rate(String key) => o.rates.where((r) => r.key == key).firstOrNull;
    // Between two stages, the step's own rate in a few words: what the
    // next stage did, and of how many.
    String? link(String key, String verb) {
      final r = rate(key);
      if (r == null || r.percent == null) return null;
      final pct = r.percent!.toStringAsFixed(r.percent! % 1 == 0 ? 0 : 1);
      return '$pct% $verb · ${r.numerator} of ${r.denominator}';
    }

    const linked = {'request_to_acceptance', 'acceptance_to_confirmation', 'confirmed_to_completed'};
    final others = o.rates.where((r) => !linked.contains(r.key)).toList();
    return CcPanel(
      key: const Key('store-orders-card'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Text('ORDER REQUESTS · LAST ${insights.days} DAYS', style: CcText.eyebrow),
        const SizedBox(height: 4),
        const Text('From request to received', style: CcText.title),
        const SizedBox(height: 4),
        Text(o.definitions['requests'] ?? 'Order requests buyers sent. A request is not a sale.',
            style: CcText.caption),
        if (!o.accepting) ...[
          const SizedBox(height: 10),
          const Align(
            alignment: Alignment.centerLeft,
            child: CcBadge(
              label: 'New orders are paused for your store.',
              tone: CcTone.warning,
              icon: Icons.pause_circle_outline_rounded,
            ),
          ),
        ],
        const SizedBox(height: 16),
        CcFunnel(
          steps: [
            CcFunnelStep(
                key: const Key('kpi-order-requests'),
                label: 'Order requests',
                value: o.requests.value,
                icon: Icons.receipt_long_rounded),
            CcFunnelStep(
                key: const Key('kpi-order-accepted'),
                label: 'Answered by you',
                value: o.accepted.value,
                icon: Icons.reply_rounded),
            CcFunnelStep(
                key: const Key('kpi-order-confirmed'),
                label: 'Confirmed by buyers',
                value: o.confirmed.value,
                icon: Icons.task_alt_rounded),
            CcFunnelStep(
                key: const Key('kpi-order-completed'),
                label: 'Received by buyers',
                value: o.completed.value,
                icon: Icons.inventory_2_rounded),
          ],
          links: [
            link('request_to_acceptance', 'answered'),
            link('acceptance_to_confirmation', 'confirmed'),
            link('confirmed_to_completed', 'received'),
          ],
        ),
        if (others.isNotEmpty) ...[
          const SizedBox(height: 14),
          for (final r in others)
            Padding(
              key: Key('order-rate-${r.key}'),
              padding: const EdgeInsets.only(bottom: 6),
              child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Expanded(flex: 3, child: Text(r.label, style: CcText.body.copyWith(fontSize: 12.5))),
                const SizedBox(width: 10),
                Flexible(
                  flex: 2,
                  child: Text(_rate(r),
                      textAlign: TextAlign.right,
                      style: CcText.figures(CcText.bodyStrong.copyWith(fontSize: 12.5))),
                ),
              ]),
            ),
        ],
        if (o.definitions['cohort_note'] != null) ...[
          const SizedBox(height: 4),
          Text(o.definitions['cohort_note']!, style: CcText.caption.copyWith(fontSize: 11.5)),
        ],
        if (o.completedValueMinor > 0) ...[
          const SizedBox(height: 12),
          CcNotice(
            icon: Icons.payments_outlined,
            text: 'Agreed value of the orders completed: ${formatMinorKes(o.completedValueMinor)}. '
                "Payment is arranged between you and your buyers outside BROKA and isn't "
                'verified, so this is not revenue.',
            key: const Key('order-completed-value'),
          ),
        ],
      ]),
    );
  }
}

// ── Reputation ──────────────────────────────────────────────────────────────

class StoreReputationPanel extends StatelessWidget {
  const StoreReputationPanel({super.key, required this.insights});
  final StoreInsights insights;

  @override
  Widget build(BuildContext context) {
    final d = insights;
    final breakdown = d.ratingBreakdown;
    final rating = d.rating;
    // How settled the review score is: the server's own measure, one at
    // ten reviews (stores/rating.py FULL_CONFIDENCE_REVIEWS).
    final confidence = breakdown?.confidence;
    return CcPanel(
      key: const Key('store-rating-card'),
      accent: CcColors.violet,
      toneStrength: 0.7,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Text('REPUTATION', style: CcText.eyebrow),
        const SizedBox(height: 12),
        Row(children: [
          CcRing(
            value: rating == null ? null : rating / 10,
            size: 92,
            child: Column(mainAxisSize: MainAxisSize.min, children: [
              Text(d.ratingLabel, style: CcText.metric.copyWith(fontSize: 26)),
              const Text('out of 10', style: TextStyle(color: CcColors.inkMuted, fontSize: 10.5)),
            ]),
          ),
          const SizedBox(width: 16),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                const Icon(Icons.star_rounded, size: 16, color: CcColors.warningInk),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(
                      d.reviewCount == 0
                          ? 'No reviews yet'
                          : '${d.reviewCount} review${d.reviewCount == 1 ? '' : 's'}',
                      key: const Key('store-rating-reviews'),
                      style: CcText.bodyStrong),
                ),
              ]),
              const SizedBox(height: 6),
              Row(children: [
                const Icon(Icons.leaderboard_rounded, size: 15, color: CcColors.cyan),
                const SizedBox(width: 5),
                Flexible(
                  child: Text(d.rankLabel ?? 'Not ranked yet',
                      key: const Key('store-rating-rank'),
                      style: CcText.bodyStrong.copyWith(color: CcColors.cyan, fontSize: 13)),
                ),
              ]),
              const SizedBox(height: 6),
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Padding(
                  padding: EdgeInsets.only(top: 1),
                  child: Icon(CcIcons.reply, size: 15, color: CcColors.inkMuted),
                ),
                const SizedBox(width: 5),
                Expanded(
                  child: Text(d.replyLabel ?? 'Reply time not measured yet',
                      key: const Key('store-reply-line'), style: CcText.caption),
                ),
              ]),
            ]),
          ),
        ]),
        if (confidence != null && confidence < 1) ...[
          const SizedBox(height: 14),
          Row(children: [
            const CcBadge(label: 'Provisional', tone: CcTone.info, icon: Icons.hourglass_bottom_rounded, dense: true),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                'Settles at 10 reviews · ${d.reviewCount} so far',
                key: const Key('store-rating-provisional'),
                style: CcText.micro,
              ),
            ),
          ]),
        ],
        if (breakdown != null) ...[
          const SizedBox(height: 16),
          _ComponentMeter(
            key: const Key('rating-review-bar'),
            label: 'Reviews',
            value: breakdown.review,
            weight: 0.55,
            color: CcColors.violet,
          ),
          // Reply speed in blue, the colour reply time has in the Response
          // time graph below and on the Seller Dashboard.
          _ComponentMeter(
            key: const Key('rating-response-bar'),
            label: 'Reply speed',
            value: breakdown.response,
            weight: 0.30,
            color: CcColors.blue,
          ),
          _ComponentMeter(
            key: const Key('rating-tenure-bar'),
            label: 'Time on BROKA',
            value: breakdown.tenure,
            weight: 0.15,
            color: CcColors.cyan,
          ),
        ],
        if (d.ratingExplanation != null) ...[
          const SizedBox(height: 6),
          Text(d.ratingExplanation!, key: const Key('store-rating-explanation'),
              style: CcText.caption.copyWith(color: CcColors.inkSoft, height: 1.5)),
        ],
      ]),
    );
  }
}

class _ComponentMeter extends StatelessWidget {
  const _ComponentMeter({
    super.key,
    required this.label,
    required this.value,
    required this.weight,
    required this.color,
  });
  final String label;
  final double value;
  final double weight;
  final Color color;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(children: [
            Expanded(child: Text(label, style: CcText.bodyStrong.copyWith(fontSize: 12.5))),
            Text('${(value.clamp(0.0, 1.0) * 100).round()}/100',
                style: CcText.figures(CcText.micro.copyWith(color: CcColors.inkSoft))),
            const SizedBox(width: 8),
            Text('weighs ${(weight * 100).round()}%', style: CcText.micro.copyWith(color: CcColors.inkFaint)),
          ]),
          const SizedBox(height: 6),
          CcMeter(value: value, color: color),
        ]),
      );
}

// ── Trends ──────────────────────────────────────────────────────────────────

/// Distinct graphs, one per metric - the seller dashboard's pattern, not
/// one chart behind a metric switch. Views and reviews are counts; rating
/// and reply time are banded factor charts in the seller dashboard's
/// bands, so green means the same thing on both dashboards.
class StoreTrendDeck extends StatelessWidget {
  const StoreTrendDeck({super.key, required this.insights});
  final StoreInsights insights;

  @override
  Widget build(BuildContext context) {
    final d = insights;
    final charts = <Widget>[
      _CountChart(
        key: const Key('store-chart-views'),
        title: 'Product views',
        total: d.productViews.value,
        series: d.viewSeries,
        color: CcColors.cyan,
        unit: 'views',
        days: d.days,
        lifetime: !d.productViews.exact,
      ),
      KeyedSubtree(
        key: const Key('store-chart-rating'),
        child: FactorTrendChart(
          label: 'Store rating',
          points: [for (final p in d.ratingSeries) TrendPoint(p.date, p.value)],
          currentValue: d.rating,
          goodThreshold: SellerStanding.ratingGood,
          poorThreshold: SellerStanding.ratingPoor,
          format: (v) => '${v.toStringAsFixed(1)}/10',
          yTitle: 'Rating out of 10',
          lineColor: CcColors.violet,
        ),
      ),
      _CountChart(
        key: const Key('store-chart-reviews'),
        title: 'Reviews',
        total: d.reviewSeries.fold<int>(0, (s, p) => s + p.count),
        series: d.reviewSeries,
        color: CcColors.pink,
        unit: 'reviews',
        days: d.days,
      ),
      KeyedSubtree(
        key: const Key('store-chart-response'),
        child: FactorTrendChart(
          label: 'Response time',
          points: [for (final p in d.responseSeries) TrendPoint(p.date, p.value)],
          currentValue: d.responseMinutes,
          higherIsBetter: false,
          goodThreshold: SellerStanding.responseGood,
          poorThreshold: SellerStanding.responsePoor,
          format: SellerStanding.formatMinutes,
          yTitle: 'Avg reply',
          lineColor: CcColors.blue,
        ),
      ),
    ];
    return LayoutBuilder(builder: (context, box) {
      // Two across on a tablet; one under another on a phone.
      if (box.maxWidth >= 640) {
        return Column(children: [
          for (var i = 0; i < charts.length; i += 2) ...[
            if (i > 0) const SizedBox(height: 14),
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(child: charts[i]),
              const SizedBox(width: 14),
              Expanded(child: i + 1 < charts.length ? charts[i + 1] : const SizedBox.shrink()),
            ]),
          ],
        ]);
      }
      return Column(children: [
        for (var i = 0; i < charts.length; i++) ...[
          if (i > 0) const SizedBox(height: 14),
          charts[i],
        ],
      ]);
    });
  }
}

class _CountChart extends StatelessWidget {
  const _CountChart({
    super.key,
    required this.title,
    required this.total,
    required this.series,
    required this.color,
    required this.unit,
    required this.days,
    this.lifetime = false,
  });

  final String title;
  final int total;
  final List<StoreDayPoint> series;
  final Color color;
  final String unit;
  final int days;

  /// The total is a lifetime counter (no snapshot covers the period).
  final bool lifetime;

  @override
  Widget build(BuildContext context) => CcPanel(
        accent: color,
        toneStrength: 0.6,
        padding: const EdgeInsets.fromLTRB(14, 14, 14, 10),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Container(
              width: 7,
              height: 7,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: color,
                boxShadow: [BoxShadow(color: color.withOpacity(0.8), blurRadius: 6)],
              ),
            ),
            const SizedBox(width: 8),
            Expanded(child: Text(title.toUpperCase(), style: CcText.eyebrow.copyWith(color: CcColors.ink))),
            Text('$total', style: CcText.metricSmall),
            const SizedBox(width: 4),
            Text(lifetime ? 'since tracking began' : 'in $days days', style: CcText.micro),
          ]),
          const SizedBox(height: 10),
          CcTrendChart(
            points: [for (final p in series) CcSeriesPoint(p.date, p.count.toDouble())],
            color: color,
            height: 140,
            unit: unit,
            format: (v) => v.round().toString(),
            semanticsLabel: _seriesSummary(title, series, days),
          ),
        ]),
      );
}

// ── Products ────────────────────────────────────────────────────────────────

class StoreTopProductsPanel extends StatelessWidget {
  const StoreTopProductsPanel({super.key, required this.insights, this.onOpenProduct});
  final StoreInsights insights;
  final void Function(String listingId)? onOpenProduct;

  @override
  Widget build(BuildContext context) {
    final top = insights.topProducts;
    final most = top.fold<int>(0, (m, p) => p.views > m ? p.views : m);
    return CcPanel(
      key: const Key('store-top-products'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const CcSectionHeader(
          eyebrow: 'Top products',
          title: 'What buyers look at most',
          subtitle: 'By views, all time',
          padding: EdgeInsets.only(bottom: 10),
        ),
        for (var i = 0; i < top.length; i++)
          _TopProductRow(
            key: Key('top-product-${top[i].id}'),
            rank: i + 1,
            product: top[i],
            share: most == 0 ? 0 : top[i].views / most,
            onTap: onOpenProduct == null ? null : () => onOpenProduct!(top[i].id),
          ),
      ]),
    );
  }
}

class _TopProductRow extends StatelessWidget {
  const _TopProductRow({super.key, required this.rank, required this.product, required this.share, this.onTap});
  final int rank;
  final StoreTopProduct product;
  final double share;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final p = product;
    final row = Padding(
      padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 2),
      child: Row(children: [
        Container(
          width: 28,
          height: 28,
          alignment: Alignment.center,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(9),
            gradient: rank == 1 ? CcGradients.brand : null,
            color: rank == 1 ? null : CcColors.raised,
            border: Border.all(color: CcColors.hairline),
          ),
          child: Text('$rank',
              style: TextStyle(
                  color: rank == 1 ? Colors.white : CcColors.inkSoft, fontWeight: FontWeight.w800, fontSize: 12.5)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(children: [
              Expanded(
                child: Text(p.name,
                    maxLines: 1, overflow: TextOverflow.ellipsis, style: CcText.bodyStrong.copyWith(fontSize: 13.5)),
              ),
              if (p.price != null) ...[
                const SizedBox(width: 8),
                Text(formatKes(p.price!), style: CcText.price.copyWith(fontSize: 12.5)),
              ],
            ]),
            const SizedBox(height: 6),
            CcMeter(value: share, color: CcColors.cyan, height: 4),
            const SizedBox(height: 6),
            Text(
                [
                  '${p.views} view${p.views == 1 ? '' : 's'}',
                  if (p.saves > 0) '${p.saves} save${p.saves == 1 ? '' : 's'}',
                  if (p.interestedBuyers > 0) '${p.interestedBuyers} interested',
                ].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: CcText.micro),
          ]),
        ),
        if (onTap != null) ...[
          const SizedBox(width: 4),
          const Icon(Icons.chevron_right_rounded, size: 18, color: CcColors.inkMuted),
        ],
      ]),
    );
    return onTap == null ? row : CcPressable(onTap: onTap, radius: CcRadius.md, child: row);
  }
}

// ── Advice ──────────────────────────────────────────────────────────────────

/// The server's advice cards, worst first, then what is going well. Each
/// cites a number the owner can check (stores/insights.py).
class StoreAdvicePanel extends StatelessWidget {
  const StoreAdvicePanel({super.key, required this.insights});
  final StoreInsights insights;

  @override
  Widget build(BuildContext context) => CcPanel(
        key: const Key('store-advice'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          const CcSectionHeader(title: 'What to do next', padding: EdgeInsets.only(bottom: 6)),
          for (final card in insights.negatives)
            CcActionRow(
              icon: Icons.priority_high_rounded,
              tone: CcTone.warning,
              title: card.title,
              body: card.detail,
            ),
          for (final card in insights.positives)
            CcActionRow(
              icon: Icons.trending_up_rounded,
              tone: CcTone.success,
              title: card.title,
              body: card.detail,
            ),
        ]),
      );
}

// ── Sources ─────────────────────────────────────────────────────────────────

String storeSourceLabel(String key) => switch (key) {
      'whatsapp' => 'WhatsApp',
      'tiktok' => 'TikTok',
      'instagram' => 'Instagram',
      'facebook' => 'Facebook',
      'x' => 'X',
      'qr' => 'QR code',
      'direct' => 'Direct / typed',
      _ => 'Other',
    };

({IconData icon, Color color}) _sourceLook(String key) => switch (key) {
      'whatsapp' => (icon: Icons.chat_rounded, color: const Color(0xFF25D366)),
      'tiktok' => (icon: Icons.tiktok, color: const Color(0xFF25F4EE)),
      'instagram' => (icon: Icons.camera_alt_rounded, color: const Color(0xFFDD2A7B)),
      'facebook' => (icon: Icons.facebook_rounded, color: const Color(0xFF4B8DF8)),
      'x' => (icon: Icons.alternate_email_rounded, color: CcColors.inkSoft),
      'qr' => (icon: Icons.qr_code_2_rounded, color: CcColors.violetInk),
      'direct' => (icon: Icons.link_rounded, color: CcColors.cyan),
      _ => (icon: Icons.public_rounded, color: CcColors.inkMuted),
    };

class StoreSourcesPanel extends StatelessWidget {
  const StoreSourcesPanel({super.key, required this.insights});
  final StoreInsights insights;

  @override
  Widget build(BuildContext context) {
    final sources = insights.visitsBySource.entries.where((e) => e.value > 0).toList()
      ..sort((a, b) => b.value.compareTo(a.value));
    return CcPanel(
      key: const Key('store-sources'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        CcSectionHeader(
          eyebrow: 'Traffic sources',
          title: 'Where visitors came from',
          subtitle: 'Last ${insights.days} days',
          padding: const EdgeInsets.only(bottom: 14),
        ),
        if (sources.isEmpty)
          const Text(
              'No visitors yet. Share your link on WhatsApp or your socials to bring in '
              'your first customers.',
              style: CcText.body)
        else
          CcShareBars(items: [
            for (final e in sources.take(5))
              (
                label: storeSourceLabel(e.key),
                value: e.value,
                icon: _sourceLook(e.key).icon,
                color: _sourceLook(e.key).color,
              ),
          ]),
      ]),
    );
  }
}
