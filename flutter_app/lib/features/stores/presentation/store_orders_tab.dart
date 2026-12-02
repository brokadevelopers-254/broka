// My Store's Orders: the order requests buyers sent the store, as a
// lifecycle - new, waiting on the buyer, to prepare, on its way, received -
// with what waits on the store first, a search, and each request's place
// on that path. Each opens with the actions it allows (StoreOrderScreen).
//
// Shown only while BROKA has store orders on (Store.ordersEnabled). Every
// count, status and total is the server's (GET /stores/{id}/orders and
// /orders/summary); the app adds nothing up. A request is not a sale, and
// no figure here is money received: buyers pay the store directly or
// through an independent escrow service, outside BROKA.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../theme/motion.dart';
import '../data/repositories/stores_repository.dart';
import '../domain/models/store.dart';
import '../domain/models/store_order.dart';
import 'command_center/command_center.dart';
import 'store_order_screen.dart';
import 'store_zeno.dart';
import 'widgets/store_order_lifecycle.dart';

class StoreOrdersTab extends StatefulWidget {
  const StoreOrdersTab({
    super.key,
    required this.store,
    required this.repo,
    required this.onStoreChanged,
  });

  final Store store;
  final StoresRepository repo;

  /// The store after the owner starts taking orders again from here.
  final ValueChanged<Store> onStoreChanged;

  @override
  State<StoreOrdersTab> createState() => _StoreOrdersTabState();
}

/// The lifecycle's stages as the backend groups them (lifecycle
/// SELLER_GROUPS), for the pipeline across the top.
const _pipeline = <({String group, String label, IconData icon})>[
  (group: 'new', label: 'New', icon: Icons.mark_email_unread_rounded),
  (group: 'awaiting_buyer', label: 'With buyer', icon: Icons.hourglass_top_rounded),
  (group: 'to_fulfil', label: 'To prepare', icon: Icons.inventory_rounded),
  (group: 'ready_or_dispatched', label: 'On its way', icon: Icons.local_shipping_rounded),
  (group: 'completed', label: 'Received', icon: Icons.task_alt_rounded),
];

const _sorts = <String, String>{
  'newest': 'Newest first',
  'updated': 'Recently updated',
  'expiring': 'Answer by, soonest',
  'value_high': 'Highest total',
};

class _StoreOrdersTabState extends State<StoreOrdersTab> {
  /// A StoreOrderGroup value, 'all', or a pipeline stage ('new',
  /// 'to_fulfil') - every one a group the backend filters by.
  String _group = StoreOrderGroup.needsAction.value;
  String _sort = 'newest';
  String _search = '';
  final _searchCtrl = TextEditingController();
  Timer? _searchDebounce;

  StoreOrdersPage? _page;
  StoreOrdersOverview? _overview;
  String? _error;
  bool _loading = true;
  bool _resuming = false;

  /// Bumped per load: a slow answer for a group the owner already left
  /// is dropped instead of replacing the newer one.
  int _ticket = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  @override
  void dispose() {
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _load() async {
    final ticket = ++_ticket;
    final pageFuture = widget.repo.getStoreOrders(widget.store.id,
        group: _group, search: _search, sort: _sort == 'newest' ? null : _sort);
    final overviewFuture = widget.repo.getStoreOrdersOverview(widget.store.id);
    final page = await pageFuture;
    final overview = await overviewFuture;
    if (!mounted || ticket != _ticket) return;
    setState(() {
      _loading = false;
      switch (page) {
        case Success(:final data):
          _page = data;
          _error = null;
        case Failure(:final message):
          _error = message;
      }
      if (overview case Success(:final data)) _overview = data;
    });
  }

  void _select(String group) {
    if (group == _group) return;
    setState(() {
      _group = group;
      _page = null;
      _loading = true;
      _error = null;
    });
    unawaited(_load());
  }

  void _setSort(String sort) {
    if (sort == _sort) return;
    setState(() {
      _sort = sort;
      _loading = true;
    });
    unawaited(_load());
  }

  void _onSearch(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 400), () {
      if (!mounted || value.trim() == _search) return;
      setState(() {
        _search = value.trim();
        _loading = true;
      });
      unawaited(_load());
    });
  }

  Future<void> _open(StoreOrderSummary order) async {
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => StoreOrderScreen(orderId: order.id, repo: widget.repo)));
    if (mounted) await _load();
  }

  Future<void> _resume() async {
    setState(() => _resuming = true);
    final result = await widget.repo.setAcceptingOrders(widget.store.id, true);
    if (!mounted) return;
    setState(() => _resuming = false);
    switch (result) {
      case Success(:final data):
        widget.onStoreChanged(data);
        unawaited(_load());
      case Failure(:final message):
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// A count from the summary, or null when the server did not send it -
  /// never a 0 that was not counted.
  int? _count(String group) => _overview?.counts[group];

  /// Zeno's read of the orders: what waits, and the order whose clock runs
  /// out first - from the list and the counts the server sent.
  StoreZenoBrief _zenoBrief(bool accepting) {
    final waiting = _count(StoreOrderGroup.needsAction.value);
    final items = _page?.items ?? const <StoreOrderSummary>[];
    final deadlines = [
      for (final o in items)
        if (o.status == StoreOrderStatus.submitted && o.expiresAt != null) o,
    ]..sort((a, b) => a.expiresAt!.compareTo(b.expiresAt!));
    final soonest = deadlines.firstOrNull;
    final problems = [for (final o in items) if (o.problemReported) o];
    return StoreZenoBrief(
      destination: StoreDestination.orders,
      headline: waiting == null
          ? null
          : waiting == 0
              ? 'Nothing is waiting for you.'
              : '$waiting order${waiting == 1 ? '' : 's'} ${waiting == 1 ? 'needs' : 'need'} you.',
      notes: [
        if (!accepting)
          StoreZenoNote(
            id: 'orders-paused',
            title: 'New orders are paused',
            detail: 'Buyers can browse but not send requests.',
            tone: CcTone.warning,
            icon: Icons.pause_circle_outline_rounded,
            actionLabel: 'Resume',
            onAction: _resume,
          ),
        if (soonest != null)
          StoreZenoNote(
            id: 'soonest-deadline',
            title: 'Answer ${soonest.reference} by ${formatOrderWhen(soonest.expiresAt)}',
            detail: 'Unanswered, the request expires and the buyer moves on.',
            tone: soonest.expiresAt!.difference(DateTime.now()).inHours < 3 ? CcTone.danger : CcTone.warning,
            icon: Icons.timer_outlined,
            actionLabel: 'Open',
            onAction: () => _open(soonest),
          ),
        for (final o in problems.take(2))
          StoreZenoNote(
            id: 'problem-${o.id}',
            title: 'The buyer reported a problem with ${o.reference}',
            tone: CcTone.danger,
            icon: Icons.report_problem_outlined,
            actionLabel: 'Open',
            onAction: () => _open(o),
          ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final accepting = _overview?.acceptingOrders ?? widget.store.acceptingOrders;
    final page = _page;
    final brief = _zenoBrief(accepting);
    return StoreZenoPublisher(
      brief: brief,
      child: RefreshIndicator(
        color: CcColors.violet,
        backgroundColor: CcColors.panelTop,
        onRefresh: _load,
        child: CustomScrollView(
          key: const Key('orders-list'),
          slivers: [
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(CcSpace.gutter, CcSpace.x4, CcSpace.gutter, CcSpace.x8),
              sliver: SliverList(delegate: SliverChildListDelegate([
                Row(children: [
                  const Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                      Text('ORDER REQUESTS', style: CcText.eyebrow),
                      SizedBox(height: 3),
                      Text('What waits on you first', style: CcText.title),
                    ]),
                  ),
                  const SizedBox(width: 8),
                  StoreZenoChip(
                    brief: brief,
                    onOpen: () => showStoreZenoPanel(context, brief: brief),
                  ),
                ]),
                const SizedBox(height: 14),
                if (!accepting) _pausedBanner(),
                _lifecycle(),
                const SizedBox(height: 14),
                _searchRow(),
                const SizedBox(height: 10),
                _groups(),
                const SizedBox(height: 14),
                AnimatedSwitcher(
                  duration: BrokaMotion.of(context, BrokaMotion.quick),
                  child: KeyedSubtree(
                    key: ValueKey('$_group|$_sort|$_search|${page == null}|${_error != null}'),
                    child: _list(page),
                  ),
                ),
                const SizedBox(height: 18),
                const CcNotice(
                  icon: Icons.verified_user_outlined,
                  text: 'Buyers pay you directly or through an independent escrow service they '
                      'choose. BROKA does not receive, hold or verify payments: confirm a payment '
                      'in an order only once the money is in your account.',
                ),
                const StoreZenoDockSpace(),
              ])),
            ),
          ],
        ),
      ),
    );
  }

  Widget _list(StoreOrdersPage? page) {
    if (_error != null && page == null) {
      return CcEmptyState(
        compact: true,
        icon: Icons.cloud_off_rounded,
        tone: CcTone.warning,
        title: "Couldn't load your orders",
        body: _error,
        actions: [
          CcButton(label: 'Try again', icon: Icons.refresh_rounded, kind: CcButtonKind.secondary,
              compact: true, onPressed: _load),
        ],
      );
    }
    if (page == null && _loading) {
      return const Column(children: [
        CcSkeleton(lines: 1, height: 56),
        SizedBox(height: 10),
        CcSkeleton(lines: 1, height: 56),
      ]);
    }
    if (page != null && page.items.isEmpty) {
      return CcEmptyState(
        compact: true,
        icon: _search.isNotEmpty ? Icons.search_off_rounded : Icons.inbox_outlined,
        tone: _group == StoreOrderGroup.needsAction.value ? CcTone.success : CcTone.brand,
        title: _search.isNotEmpty ? 'No orders match "$_search"' : 'Nothing here',
        body: _search.isNotEmpty ? 'Search by reference, buyer or product.' : _emptyText(_group),
      );
    }
    if (page == null) return const SizedBox.shrink();
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      for (final o in page.items)
        Padding(
          padding: const EdgeInsets.only(bottom: 10),
          child: _OrderCard(order: o, onTap: () => _open(o)),
        ),
      if (page.total > page.items.length)
        Padding(
          padding: const EdgeInsets.only(top: 4),
          child: Text('Showing the latest ${page.items.length} of ${page.total}.', style: CcText.caption),
        ),
    ]);
  }

  /// The order lifecycle with its counts: where requests stand right now.
  Widget _lifecycle() => CcPanel(
        key: const Key('orders-lifecycle'),
        padding: const EdgeInsets.fromLTRB(8, 14, 8, 12),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (var i = 0; i < _pipeline.length; i++)
            Expanded(
              child: _PipelineStage(
                key: Key('orders-stage-${_pipeline[i].group}'),
                label: _pipeline[i].label,
                icon: _pipeline[i].icon,
                count: _count(_pipeline[i].group),
                first: i == 0,
                last: i == _pipeline.length - 1,
                urgent: (_pipeline[i].group == 'new' || _pipeline[i].group == 'to_fulfil') &&
                    (_count(_pipeline[i].group) ?? 0) > 0,
                selected: _group == _pipeline[i].group,
                onTap: () => _select(_pipeline[i].group),
              ),
            ),
        ]),
      );

  Widget _searchRow() => Row(children: [
        Expanded(
          child: TextField(
            key: const Key('orders-search'),
            controller: _searchCtrl,
            onChanged: (v) {
              _onSearch(v);
              setState(() {});
            },
            textInputAction: TextInputAction.search,
            style: const TextStyle(color: CcColors.ink, fontSize: 14),
            cursorColor: CcColors.violet,
            decoration: InputDecoration(
              hintText: 'Reference, buyer or product',
              hintStyle: const TextStyle(color: CcColors.inkMuted),
              isDense: true,
              filled: true,
              fillColor: CcColors.sunken,
              contentPadding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
              prefixIcon: const Icon(Icons.search_rounded, color: CcColors.inkMuted),
              suffixIcon: _searchCtrl.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: 'Clear',
                      icon: const Icon(Icons.close_rounded, color: CcColors.inkMuted, size: 18),
                      onPressed: () {
                        _searchCtrl.clear();
                        _onSearch('');
                        setState(() {});
                      },
                    ),
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(CcRadius.md),
                  borderSide: const BorderSide(color: CcColors.hairline)),
              enabledBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(CcRadius.md),
                  borderSide: const BorderSide(color: CcColors.hairline)),
              focusedBorder: OutlineInputBorder(borderRadius: BorderRadius.circular(CcRadius.md),
                  borderSide: const BorderSide(color: CcColors.violet, width: 1.5)),
            ),
          ),
        ),
        const SizedBox(width: 8),
        PopupMenuButton<String>(
          key: const Key('orders-sort'),
          tooltip: 'Sort orders',
          initialValue: _sort,
          onSelected: _setSort,
          color: BrokaColors.bgMid,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.md)),
          itemBuilder: (_) => [
            for (final e in _sorts.entries) PopupMenuItem(value: e.key, child: Text(e.value)),
          ],
          child: Container(
            width: 48,
            height: 48,
            decoration: BoxDecoration(
              color: _sort == 'newest' ? CcColors.raised : CcTone.brand.fill(1.3),
              borderRadius: BorderRadius.circular(CcRadius.md),
              border: Border.all(color: _sort == 'newest' ? CcColors.hairline : CcTone.brand.border()),
            ),
            child: Icon(Icons.swap_vert_rounded,
                color: _sort == 'newest' ? CcColors.inkSoft : CcColors.violetInk),
          ),
        ),
      ]);

  Widget _groups() {
    final overview = _overview;
    String label(String text, String group) {
      final n = overview?.counts[group];
      return n == null ? text : '$text · $n';
    }

    return SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      // Scrolled, the chips run out to the screen's edges.
      clipBehavior: Clip.none,
      child: Row(children: [
        for (final g in StoreOrderGroup.values)
          Padding(
            padding: const EdgeInsets.only(right: 8),
            child: CcChip(
              key: Key('orders-group-${g.value}'),
              label: label(g.label, g.value),
              selected: g.value == _group,
              tone: g == StoreOrderGroup.needsAction && (overview?.count(g) ?? 0) > 0
                  ? CcTone.warning
                  : CcTone.brand,
              dot: g == StoreOrderGroup.needsAction && (overview?.count(g) ?? 0) > 0,
              onTap: () => _select(g.value),
            ),
          ),
        CcChip(
          key: const Key('orders-group-all'),
          label: 'All',
          icon: Icons.all_inclusive_rounded,
          selected: _group == 'all',
          tone: CcTone.neutral,
          onTap: () => _select('all'),
        ),
      ]),
    );
  }

  Widget _pausedBanner() {
    final note = widget.store.ordersPauseNote;
    return Padding(
      padding: const EdgeInsets.only(bottom: 14),
      child: CcPanel(
        key: const Key('orders-paused'),
        tone: CcTone.warning,
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Row(children: [
            CcIconBadge(icon: Icons.pause_circle_outline_rounded, tone: CcTone.warning, size: 36),
            SizedBox(width: 12),
            Expanded(child: Text("You've paused new orders", style: CcText.titleSmall)),
          ]),
          const SizedBox(height: 8),
          Text(
            note == null || note.trim().isEmpty
                ? "Buyers can still browse your store, but can't send order requests. "
                    'Orders already sent carry on.'
                : 'Buyers see: "${note.trim()}". Orders already sent carry on.',
            style: CcText.body.copyWith(fontSize: 13),
          ),
          const SizedBox(height: 10),
          CcButton(
            key: const Key('orders-resume'),
            label: _resuming ? 'Starting…' : 'Start taking orders again',
            icon: Icons.play_arrow_rounded,
            kind: CcButtonKind.tonal,
            tone: CcTone.success,
            compact: true,
            busy: _resuming,
            onPressed: _resuming ? null : _resume,
          ),
        ]),
      ),
    );
  }

  static String _emptyText(String group) => switch (group) {
        'needs_action' =>
          'Nothing waiting for you. New order requests appear here, and BROKA sends you '
              'a notification when one arrives.',
        'new' => 'No new requests to answer.',
        'to_fulfil' => 'No confirmed orders to prepare.',
        'awaiting_buyer' => 'No orders waiting on a buyer.',
        'ready_or_dispatched' => 'Nothing ready for collection or on its way.',
        'completed' =>
          'No completed orders yet. An order completes when the buyer confirms they received it.',
        'closed' => 'No declined, cancelled or expired orders.',
        _ => 'No orders yet. Order requests appear here when buyers send them from your store.',
      };
}

class _PipelineStage extends StatelessWidget {
  const _PipelineStage({
    super.key,
    required this.label,
    required this.icon,
    required this.count,
    required this.first,
    required this.last,
    required this.urgent,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final IconData icon;
  final int? count;
  final bool first;
  final bool last;
  final bool urgent;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final tone = urgent ? CcTone.warning : (selected ? CcTone.brand : CcTone.neutral);
    final n = count;
    return Semantics(
      button: true,
      selected: selected,
      label: '$label: ${n ?? 'not counted'}',
      excludeSemantics: true,
      child: CcPressable(
        onTap: onTap,
        radius: CcRadius.md,
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Column(children: [
            Row(children: [
              Expanded(child: first ? const SizedBox.shrink() : Container(height: 1.5, color: CcColors.hairlineStrong)),
              AnimatedContainer(
                duration: BrokaMotion.of(context, BrokaMotion.quick),
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: selected || urgent ? tone.fill(1.4) : CcColors.raised,
                  border: Border.all(color: selected || urgent ? tone.color.withOpacity(0.8) : CcColors.hairlineStrong),
                  boxShadow: selected ? CcShadows.glow(tone.color, strength: 0.8) : null,
                ),
                child: Icon(icon, size: 18, color: selected || urgent ? tone.ink : CcColors.inkMuted),
              ),
              Expanded(child: last ? const SizedBox.shrink() : Container(height: 1.5, color: CcColors.hairlineStrong)),
            ]),
            const SizedBox(height: 6),
            Text(n == null ? '–' : '$n', style: CcText.metricSmall.copyWith(fontSize: 16, color: urgent ? tone.ink : CcColors.ink)),
            const SizedBox(height: 1),
            // Shrunk to fit its fifth of the row rather than cut: in the
            // app's serif "With buyer" is wider than that on a 360dp phone,
            // and read "With buy...". Inset, so two shrunk labels side by
            // side never run together.
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 3),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(label,
                    maxLines: 1,
                    softWrap: false,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                        color: selected ? CcColors.ink : CcColors.inkMuted,
                        fontSize: 10.5,
                        fontWeight: selected ? FontWeight.w800 : FontWeight.w600)),
              ),
            ),
          ]),
        ),
      ),
    );
  }
}

class _OrderCard extends StatelessWidget {
  const _OrderCard({required this.order, required this.onTap});
  final StoreOrderSummary order;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final o = order;
    final tone = StoreOrderLifecycle.toneOf(o.status, needsAction: o.needsAction);
    final deadline = o.status == StoreOrderStatus.submitted && o.expiresAt != null
        ? 'Answer by ${formatOrderWhen(o.expiresAt)}'
        : null;
    final soon = o.expiresAt != null && o.expiresAt!.difference(DateTime.now()).inHours < 3;
    return CcPanel(
      key: Key('store-order-${o.id}'),
      onTap: onTap,
      padding: const EdgeInsets.fromLTRB(14, 14, 12, 12),
      borderColor: o.needsAction ? tone.color.withOpacity(0.55) : null,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          CcIconBadge(icon: StoreOrderLifecycle.iconOf(o.status), tone: tone, size: 40),
          const SizedBox(width: 12),
          Expanded(
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(
                [o.reference, if (o.buyerName != null) o.buyerName!].join(' · '),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: CcText.titleSmall.copyWith(fontSize: 14),
              ),
              const SizedBox(height: 2),
              Text(o.itemsLine,
                  maxLines: 1, overflow: TextOverflow.ellipsis, style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ]),
          ),
          const SizedBox(width: 10),
          Column(crossAxisAlignment: CrossAxisAlignment.end, children: [
            Text(formatMinorKes(o.totalMinor), style: CcText.figures(CcText.titleSmall.copyWith(fontSize: 14))),
            const SizedBox(height: 3),
            CcBadge(
              label: o.isFinal ? 'Agreed' : 'Not final',
              tone: o.isFinal ? CcTone.success : CcTone.neutral,
              dense: true,
            ),
          ]),
        ]),
        const SizedBox(height: 12),
        StoreOrderStepper(status: o.status, needsAction: o.needsAction, compact: true),
        const SizedBox(height: 8),
        Row(children: [
          Expanded(
            child: Text(o.statusLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(color: tone.ink, fontSize: 12.5, fontWeight: FontWeight.w800)),
          ),
          const SizedBox(width: 8),
          Text(formatOrderWhen(o.updatedAt ?? o.createdAt), style: CcText.micro.copyWith(color: CcColors.inkFaint)),
        ]),
        if (deadline != null) ...[
          const SizedBox(height: 6),
          // The deadline wraps under its icon rather than running off a
          // narrow phone or large text.
          Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(Icons.timer_outlined, size: 14, color: soon ? CcColors.dangerInk : CcColors.warningInk),
            ),
            const SizedBox(width: 5),
            Flexible(
              child: Text(deadline,
                  style: TextStyle(
                      color: soon ? CcColors.dangerInk : CcColors.warningInk,
                      fontSize: 12,
                      fontWeight: FontWeight.w700)),
            ),
          ]),
        ],
        if (o.problemReported) ...[
          const SizedBox(height: 6),
          const Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Padding(
              padding: EdgeInsets.only(top: 1),
              child: Icon(Icons.report_problem_outlined, size: 14, color: CcColors.dangerInk),
            ),
            SizedBox(width: 5),
            Flexible(
              child: Text('The buyer reported a problem',
                  style: TextStyle(color: CcColors.dangerInk, fontSize: 12, fontWeight: FontWeight.w700)),
            ),
          ]),
        ],
      ]),
    );
  }
}

/// Asks the owner what buyers should be told while new orders are paused.
/// Returns the note ('' for none), or null when they changed their mind.
Future<String?> askPauseOrdersNote(BuildContext context) => showDialog<String>(
      context: context,
      builder: (_) => const _PauseOrdersDialog(),
    );

class _PauseOrdersDialog extends StatefulWidget {
  const _PauseOrdersDialog();

  @override
  State<_PauseOrdersDialog> createState() => _PauseOrdersDialogState();
}

class _PauseOrdersDialogState extends State<_PauseOrdersDialog> {
  final _note = TextEditingController();

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
        backgroundColor: BrokaColors.bgMid,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.lg)),
        title: const Text('Pause new orders?', style: TextStyle(color: BrokaColors.textHigh)),
        content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text(
            "Buyers can still see your store and products, but can't send order requests. "
            'Orders already sent carry on as usual.',
            style: TextStyle(color: BrokaColors.textMid, height: 1.45),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const Key('pause-orders-note'),
            controller: _note,
            maxLength: 160,
            style: const TextStyle(color: BrokaColors.textHigh),
            decoration: const InputDecoration(
              labelText: 'What buyers see (optional)',
              hintText: 'Back on Monday',
            ),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(context), child: const Text('Cancel')),
          TextButton(
            key: const Key('confirm-pause-orders'),
            onPressed: () => Navigator.pop(context, _note.text.trim()),
            child: const Text('Pause orders',
                style: TextStyle(color: BrokaColors.warning, fontWeight: FontWeight.w700)),
          ),
        ],
      );
}
