part of 'my_store_screen.dart';

// ── Overview ─────────────────────────────────────────────────────────────────
//
// The command centre's first screen, in the order an owner acts on it:
//
//   1. the store - its name, link, whether buyers can see it, the plan,
//      and the week at a glance;
//   2. what needs the owner now: orders waiting for an answer, products
//      hidden until paid or held in a deal, what is left to set up;
//   3. Zeno's read of the numbers (the server's advice cards);
//   4. performance over the chosen period: visitors, buyer intent, reach;
//   5. the order requests, from sent to received (store orders on);
//   6. what happened lately: orders, reviews, new products;
//   7. reputation and one trend chart per metric;
//   8. what buyers look at, where visitors came from;
//   9. the tools to grow: the link, promotion, adding products.
//
// The shop's type, hours, delivery and pictures were cards here; they are
// configuration, and live in Settings with the rest of it.

class _OverviewTab extends StatefulWidget {
  const _OverviewTab({
    required this.store,
    required this.data,
    required this.repo,
    required this.share,
    required this.productFilter,
    required this.onStoreChanged,
    required this.onRefresh,
  });

  final Store store;
  final _DashboardData data;
  final StoresRepository repo;
  final StoreShare? share;

  /// Set before switching to the Products tab, to open it on one state.
  final ValueNotifier<StoreProductState?> productFilter;
  final ValueChanged<Store> onStoreChanged;
  final Future<void> Function() onRefresh;

  @override
  State<_OverviewTab> createState() => _OverviewTabState();
}

class _OverviewTabState extends State<_OverviewTab> {
  /// The week's visits and shares, for the hero's glance. Deliberately
  /// its own small request (GET /stores/{id}/stats): the hero shows the
  /// week even when the deeper insights fail to load.
  StoreStats? _stats;
  bool _toggling = false;

  StoreActivity? _activity;
  bool _activityLoading = true;

  StoreInsightsController get _insights => widget.data.insights;

  @override
  void initState() {
    super.initState();
    // The numbers refresh themselves while the Overview is in front.
    _insights.watch();
    unawaited(_openStats());
    unawaited(_openActivity());
  }

  @override
  void didUpdateWidget(_OverviewTab old) {
    super.didUpdateWidget(old);
    if (old.store.ordersEnabled != widget.store.ordersEnabled) unawaited(_loadActivity());
  }

  @override
  void dispose() {
    _insights.unwatch();
    super.dispose();
  }

  /// The saved week of visits first; the server only when it is old.
  Future<void> _openStats() async {
    final saved = await widget.repo.savedStats(widget.store.id);
    if (!mounted) return;
    if (saved != null) setState(() => _stats = saved.stats);
    if (saved == null || !saved.fresh) await _loadStats();
  }

  /// A failure here hides the glance's numbers, never the screen.
  Future<void> _loadStats() async {
    final result = await widget.repo.getStats(widget.store.id);
    if (!mounted) return;
    if (result case Success(:final data)) setState(() => _stats = data);
  }

  Future<void> _openActivity() async {
    final saved = await widget.repo.savedActivity(widget.store.id, withOrders: widget.store.ordersEnabled);
    if (!mounted) return;
    if (saved != null) {
      setState(() {
        _activity = saved.activity;
        _activityLoading = false;
      });
    }
    if (saved == null || !saved.fresh) await _loadActivity();
  }

  Future<void> _loadActivity() async {
    final result = await widget.repo.getActivity(widget.store.id, withOrders: widget.store.ordersEnabled);
    if (!mounted) return;
    setState(() {
      _activityLoading = false;
      if (result case Success(:final data)) _activity = data;
    });
  }

  void _showProducts(StoreProductState? state) {
    widget.productFilter.value = state;
    _openDestination(context, StoreDestination.products);
  }

  Future<void> _addProduct() async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => SellPhotosScreen(presetStoreId: widget.store.id)));
    if (mounted) await widget.onRefresh();
  }

  Future<void> _moveIn() async {
    final moved = await showAddExistingListings(context, widget.store);
    if (moved > 0) await widget.onRefresh();
  }

  Future<void> _openOrder(StoreOrderSummary order) async {
    // The order is a route of its own, outside My Store's CcMotionScope:
    // the setting is passed on, so its sky moves when My Store's does.
    final animate = CcMotionScope.ambientOf(context);
    await Navigator.of(context).push(MaterialPageRoute<void>(
        builder: (_) => StoreOrderScreen(orderId: order.id, repo: widget.repo, animateBackground: animate)));
    if (mounted) await _loadActivity();
  }

  Future<void> _setActive(bool active) async {
    if (!active) {
      final ok = await showDialog<bool>(
        context: context,
        builder: (d) => AlertDialog(
          backgroundColor: BrokaColors.bgMid,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.lg)),
          title: const Text('Pause your store?', style: TextStyle(color: BrokaColors.textHigh)),
          content: const Text(
              'Your link keeps working, but buyers will see that the store is paused '
              'and no products. Your products stay on BROKA\'s home screen.',
              style: TextStyle(color: BrokaColors.textMid)),
          actions: [
            TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
            TextButton(onPressed: () => Navigator.pop(d, true),
                child: const Text('Pause', style: TextStyle(color: BrokaColors.warning))),
          ],
        ),
      );
      if (ok != true) return;
    }
    setState(() => _toggling = true);
    final result = await widget.repo.setStoreStatus(widget.store.id, active);
    if (!mounted) return;
    setState(() => _toggling = false);
    switch (result) {
      case Success(:final data):
        widget.onStoreChanged(data);
      case Failure(:final message):
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _refresh() => Future.wait([
        _insights.load(silent: true),
        _loadStats(),
        widget.data.loadCounts(),
        widget.onRefresh(),
        _loadActivity(),
      ]);

  void _askMarketing(String question) {
    final scope = context.findAncestorStateOfType<_MyStoreScreenState>();
    scope?._marketingQuestion.value = question;
    _openDestination(context, StoreDestination.marketing);
  }

  void _openZeno(StoreZenoBrief brief) => showStoreZenoPanel(
        context,
        brief: brief,
        onAskMarketing: () => _openDestination(context, StoreDestination.marketing),
      );

  @override
  Widget build(BuildContext context) {
    return RefreshIndicator(
      color: CcColors.violet,
      backgroundColor: CcColors.panelTop,
      onRefresh: _refresh,
      child: ListenableBuilder(
        listenable: Listenable.merge([widget.data, _insights]),
        builder: (context, _) {
          final store = widget.store;
          final counts = widget.data.counts;
          final insights = _insights.data;
          final orders = insights?.orders;
          final brief = _zenoBrief(insights);
          return StoreZenoPublisher(
            brief: brief,
            child: _DestinationList(
              key: const Key('overview-list'),
              children: [
                _StoreHero(
                  store: store,
                  stats: _stats,
                  counts: counts,
                  liveVisitors: insights?.liveVisitors,
                  toggling: _toggling,
                  share: widget.share,
                  onToggle: _setActive,
                  onShowLive: () => _showProducts(StoreProductState.live),
                  onPlanChanged: widget.onRefresh,
                ),
                const SizedBox(height: CcSpace.section),
                _ActionCenter(
                  store: store,
                  counts: counts,
                  orders: orders,
                  onShow: _showProducts,
                  onOrders: () => _openDestination(context, StoreDestination.orders),
                  onEdit: (step) => _editStore(context, store, step, widget.onStoreChanged),
                  onAddProduct: _addProduct,
                ),
                if (brief.headline != null || brief.notes.isNotEmpty) ...[
                  const SizedBox(height: 14),
                  StoreZenoStrip(brief: brief, onOpen: () => _openZeno(brief)),
                ],
                const SizedBox(height: CcSpace.section),
                if (insights == null)
                  StoreInsightsView(controller: _insights, builder: (_, __) => const SizedBox.shrink())
                else ...[
                  StorePerformancePanel(controller: _insights),
                  if (orders != null && orders.enabled) ...[
                    const SizedBox(height: 14),
                    StoreOrderFunnelPanel(insights: insights, orders: orders),
                  ],
                ],
                const SizedBox(height: CcSpace.section),
                _RecentActivity(
                  store: store,
                  activity: _activity,
                  loading: _activityLoading,
                  products: widget.data.recentProducts,
                  onRetry: _loadActivity,
                  onOpenOrder: _openOrder,
                  onOpenProduct: (p) => Navigator.of(context)
                      .pushNamed('/product', arguments: {'listingId': p.id}),
                ),
                if (insights != null) ...[
                  const SizedBox(height: CcSpace.section),
                  StoreReputationPanel(insights: insights),
                  const SizedBox(height: CcSpace.section),
                  CcSectionHeader(
                    eyebrow: 'Trends',
                    title: "How it's trending",
                    subtitle: 'Last ${insights.days} days · touch a graph to read a day',
                  ),
                  StoreTrendDeck(insights: insights),
                  if (insights.topProducts.isNotEmpty) ...[
                    const SizedBox(height: CcSpace.section),
                    StoreTopProductsPanel(
                      insights: insights,
                      onOpenProduct: (id) =>
                          Navigator.of(context).pushNamed('/product', arguments: {'listingId': id}),
                    ),
                  ],
                  const SizedBox(height: 14),
                  StoreSourcesPanel(insights: insights),
                ],
                const SizedBox(height: CcSpace.section),
                _GrowthTools(
                  store: store,
                  share: widget.share,
                  onPromote: () => _openDestination(context, StoreDestination.marketing),
                  onAsk: _askMarketing,
                  onAddProduct: _addProduct,
                  onMoveIn: _moveIn,
                ),
                const SizedBox(height: CcSpace.section),
                const CcEyebrow('Your selling'),
                const SellerDashboardLink(),
              ],
            ),
          );
        },
      ),
    );
  }

  /// Zeno's read of the Overview: the server's advice cards - rules over
  /// the measured deltas, each citing a number - with the action that deals
  /// with each. The order cards are left to the action centre above, which
  /// already shows them as things to do.
  StoreZenoBrief _zenoBrief(StoreInsights? d) {
    if (d == null) {
      return StoreZenoBrief(
        destination: StoreDestination.overview,
        unavailable: _insights.loading
            ? null
            : "I can't see your store's numbers right now. Pull the Overview down to try again.",
        asks: _asks,
      );
    }
    const handledAbove = {'orders_waiting', 'orders_new', 'orders_to_fulfil'};
    return StoreZenoBrief(
      destination: StoreDestination.overview,
      headline: _headline(d),
      notes: [
        for (final a in d.negatives)
          if (!handledAbove.contains(a.code)) _adviceNote(a, positive: false),
        for (final a in d.positives) _adviceNote(a, positive: true),
      ],
      asks: _asks,
    );
  }

  List<StoreZenoAsk> get _asks => [
        StoreZenoAsk(
          id: 'discover',
          label: 'How do I get more people to discover my store?',
          icon: Icons.travel_explore_rounded,
          onTap: () => _askMarketing('How do I get more people to discover my store?'),
        ),
        StoreZenoAsk(
          id: 'promote-first',
          label: 'Which of my products should I promote first?',
          icon: Icons.inventory_2_outlined,
          onTap: () => _askMarketing('Which of my products should I promote first?'),
        ),
      ];

  /// "9 visitors in the last 7 days, 50% more than the 7 days before."
  static String _headline(StoreInsights d) {
    final v = d.visits;
    final who = '${v.value} visitor${v.value == 1 ? '' : 's'} in the last ${d.days} days';
    final change = v.changePercent;
    if (v.isNew) return '$who, and none in the ${d.days} before.';
    if (change == null) return '$who.';
    if (change.abs() < 0.5) return '$who, the same as the ${d.days} before.';
    return '$who, ${change.abs().toStringAsFixed(0)}% ${change > 0 ? 'more' : 'fewer'} '
        'than the ${d.days} days before.';
  }

  StoreZenoNote _adviceNote(StoreAdvice a, {required bool positive}) {
    final action = positive ? null : _adviceAction(a.code);
    return StoreZenoNote(
      id: a.code,
      title: a.title,
      detail: a.detail,
      tone: positive ? CcTone.success : (a.severity >= 4 ? CcTone.danger : CcTone.warning),
      icon: positive ? Icons.trending_up_rounded : _adviceIcon(a.code),
      actionLabel: action?.$1,
      onAction: action?.$2,
    );
  }

  static IconData _adviceIcon(String code) => switch (code) {
        'slow_replies' || 'unmeasured_replies' => Icons.bolt_rounded,
        'visits_down' => Icons.trending_down_rounded,
        'no_reviews' || 'rating_low' => Icons.star_outline_rounded,
        'views_no_chats' || 'saves_no_chats' || 'views_no_orders' => Icons.sell_outlined,
        'empty_shop' => Icons.add_box_outlined,
        _ => Icons.priority_high_rounded,
      };

  /// Where each kind of advice is acted on - screens the app already has.
  (String, VoidCallback)? _adviceAction(String code) => switch (code) {
        'slow_replies' || 'unmeasured_replies' =>
          ('Open chats', () => Navigator.of(context).pushNamed('/inbox')),
        'visits_down' => ('Share link', () => (widget.share ?? StoreShare(repository: widget.repo))
            .share(widget.store, ShareDestination.whatsapp)),
        'views_no_chats' || 'saves_no_chats' || 'views_no_orders' =>
          ('See products', () => _showProducts(StoreProductState.live)),
        'empty_shop' => ('Add', _addProduct),
        _ => null,
      };
}

// ── The store ───────────────────────────────────────────────────────────────

class _StoreHero extends StatelessWidget {
  const _StoreHero({
    required this.store,
    required this.stats,
    required this.counts,
    required this.liveVisitors,
    required this.toggling,
    required this.share,
    required this.onToggle,
    required this.onShowLive,
    required this.onPlanChanged,
  });

  final Store store;
  final StoreStats? stats;
  final StoreProductCounts? counts;
  final int? liveVisitors;
  final bool toggling;
  final StoreShare? share;
  final ValueChanged<bool> onToggle;
  final VoidCallback onShowLive;
  final Future<void> Function() onPlanChanged;

  Future<void> _copyLink(BuildContext context) async {
    await (share ?? StoreShare()).share(store, ShareDestination.copy);
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(const SnackBar(content: Text('Store link copied')));
  }

  @override
  Widget build(BuildContext context) {
    // With billing on, an unpaid plan hides the store from buyers however
    // the open/paused switch stands: the plan says so, and the status line
    // must not claim buyers can browse it (stores/billing.py).
    final billing = store.billing;
    final buyersCanSee = billing == null || billing.active;
    final open = store.liveOpenStatus;
    final stats = this.stats;
    final live = liveVisitors ?? 0;
    final (String status, CcTone statusTone) = !store.isActive
        ? ('Paused', CcTone.warning)
        : (buyersCanSee ? ('Open', CcTone.success) : ('Hidden', CcTone.warning));
    // Lit in BROKA's violet, as the Seller Dashboard's store card is. It was
    // lit in the store's category colour, which for Electronics is cyan, and
    // the whole dashboard read as teal beside the rest of the app.
    return CcPanel(
      key: const Key('store-hero'),
      glow: true,
      clip: true,
      radius: CcRadius.xl,
      padding: EdgeInsets.zero,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        _HeroBanner(
          store: store,
          status: status,
          statusTone: statusTone,
          onCopyLink: () => _copyLink(context),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 14, 14, 14),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            if (!store.isVirtual && open.isKnown) ...[
              Align(
                alignment: Alignment.centerLeft,
                child: CcBadge(
                  label: open.label,
                  icon: Icons.schedule_rounded,
                  tone: open.isOpen ? CcTone.success : CcTone.neutral,
                ),
              ),
              const SizedBox(height: 10),
            ],
            // Open or paused: the one switch buyers feel at once. A paused
            // store's tile is amber; an open one needs no colour of its own -
            // the switch is green.
            CcTile(
              padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
              tone: store.isActive ? null : CcTone.warning,
              selected: !store.isActive,
              child: Row(children: [
                Icon(store.isActive ? Icons.storefront_rounded : Icons.pause_circle_outline_rounded,
                    color: store.isActive ? CcColors.successInk : CcColors.warningInk),
                const SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(store.isActive ? 'Your store is open' : 'Your store is paused',
                      style: CcText.titleSmall),
                  const SizedBox(height: 1),
                  Text(store.isActive
                      ? (buyersCanSee
                          ? 'Buyers can browse it from your link'
                          : 'Hidden from buyers until your plan is paid')
                      : 'Buyers see it, but no products',
                      style: CcText.caption.copyWith(color: CcColors.inkSoft)),
                ])),
                AnimatedSwitcher(
                  duration: BrokaMotion.of(context, BrokaMotion.quick),
                  child: toggling
                      ? const Padding(
                          key: ValueKey('toggling'),
                          padding: EdgeInsets.all(14),
                          child: SizedBox(width: 20, height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2, color: CcColors.violet)))
                      : Switch(
                          key: const Key('store-open-switch'),
                          value: store.isActive,
                          activeColor: CcColors.success,
                          onChanged: onToggle,
                        ),
                ),
              ]),
            ),
            if (billing != null) ...[
              const SizedBox(height: 8),
              _StorePlanCard(store: store, onChanged: onPlanChanged),
            ],
            const SizedBox(height: 16),
            Row(children: [
              const Expanded(child: Text('THIS WEEK', style: CcText.eyebrow)),
              if (live > 0)
                Row(mainAxisSize: MainAxisSize.min, children: [
                  const CcLiveDot(),
                  Text('$live browsing now', style: CcText.micro.copyWith(color: CcColors.successInk)),
                ]),
            ]),
            const SizedBox(height: 8),
            // A dash, never a zero, for a number that hasn't loaded: a zero
            // says nobody came.
            Row(children: [
              Expanded(child: CcStatTile(
                key: const Key('visits-total'),
                icon: CcIcons.visitors,
                label: stats?.visits == 1 ? 'Visitor' : 'Visitors',
                value: stats?.visits,
                tone: CcTone.info,
                dense: true,
              )),
              const SizedBox(width: 8),
              Expanded(child: CcStatTile(
                icon: CcIcons.shares,
                label: stats?.shares == 1 ? 'Share' : 'Shares',
                value: stats?.shares,
                tone: CcTone.brand,
                dense: true,
              )),
              const SizedBox(width: 8),
              Expanded(child: CcStatTile(
                key: const Key('glance-live'),
                icon: CcIcons.live,
                label: 'Live',
                value: counts?.live ?? store.listingCount,
                tone: CcTone.success,
                dense: true,
                onTap: onShowLive,
              )),
            ]),
            const SizedBox(height: 12),
            Row(children: [
              Expanded(
                child: CcButton(
                  key: const Key('view-as-buyer'),
                  label: 'Buyer view',
                  icon: Icons.visibility_outlined,
                  kind: CcButtonKind.secondary,
                  compact: true,
                  expand: true,
                  onPressed: () => visitStoreWebsite(context, store),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: CcButton(
                  key: const Key('hero-share'),
                  label: 'Share store',
                  icon: Icons.ios_share_rounded,
                  compact: true,
                  expand: true,
                  onPressed: () => (share ?? StoreShare()).share(store, ShareDestination.more),
                ),
              ),
            ]),
          ]),
        ),
      ]),
    );
  }
}

/// The store's sign across the top of the hero, as the Seller Dashboard's
/// store card draws it without a picture: the store page's aurora, the name
/// large in BROKA's light, the link, what kind of store it is, and whether
/// buyers can see it. Never the cover photo: behind the name it fought with
/// the text and pushed the rest below the fold (STORES_PLAN.md, "Store
/// pages reorganised"); the photos are in Settings.
class _HeroBanner extends StatelessWidget {
  const _HeroBanner({
    required this.store,
    required this.status,
    required this.statusTone,
    required this.onCopyLink,
  });

  final Store store;
  final String status;
  final CcTone statusTone;
  final VoidCallback onCopyLink;

  @override
  Widget build(BuildContext context) {
    final categories = store.categories.isNotEmpty
        ? store.categories
        : [if (store.category != null) store.category!];
    final kind = [store.isVirtual ? 'Online store' : 'Physical store', ...categories.take(1)].join(' · ');
    // Clipped: the aurora's lights reach past the banner's foot, and they
    // washed the switch and the figures under it in blue.
    return ClipRect(
      child: SizedBox(
        height: 124,
        child: Stack(fit: StackFit.expand, children: [
          // BROKA's own violet and blue, not the category's colours: for
          // Electronics those are cyan, and the hero read as teal.
          CustomPaint(painter: StoreAuroraPainter(const [CcColors.violet, CcColors.blue])),
          // Dark at the foot, where the name sits.
          const DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0x66000000), Color(0x11000000), Color(0xE60B0820)],
                stops: [0, 0.38, 1],
              ),
            ),
          ),
          Positioned(
            top: 12,
            left: 12,
            right: 12,
            child: Row(children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: CcGlass(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Icon(store.isVirtual ? Icons.language_rounded : Icons.storefront_rounded,
                          size: 13, color: Colors.white),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(kind,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 11.5, fontWeight: FontWeight.w700)),
                      ),
                    ]),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              CcGlass(
                child: Row(mainAxisSize: MainAxisSize.min, children: [
                  Container(
                    width: 7,
                    height: 7,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: statusTone.color,
                      boxShadow: [BoxShadow(color: statusTone.color.withOpacity(0.8), blurRadius: 6)],
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(status,
                      style: TextStyle(color: statusTone.ink, fontSize: 11.5, fontWeight: FontWeight.w800)),
                ]),
              ),
            ]),
          ),
          Positioned(
            left: 14,
            right: 14,
            bottom: 12,
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              CcGradientText(
                store.name,
                textKey: const Key('my-store-name'),
                glow: CcColors.violet,
                style: const TextStyle(fontSize: 26, height: 1.12, fontWeight: FontWeight.w900),
              ),
              const SizedBox(height: 7),
              Semantics(
                button: true,
                label: 'Copy your store link, ${store.displayUrl}',
                excludeSemantics: true,
                child: GestureDetector(
                  onTap: onCopyLink,
                  child: CcGlass(
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      const Icon(Icons.link_rounded, size: 14, color: Color(0xFF9ED8FF)),
                      const SizedBox(width: 5),
                      Flexible(
                        child: Text(store.displayUrl,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                                color: Colors.white, fontSize: 12, fontWeight: FontWeight.w600)),
                      ),
                      const SizedBox(width: 6),
                      const Icon(Icons.copy_rounded, size: 13, color: Colors.white70),
                    ]),
                  ),
                ),
              ),
            ]),
          ),
        ]),
      ),
    );
  }
}

/// The store's plan at a glance, under the open/paused switch: unpaid and
/// the shop is hidden from buyers, or paid up until a date. Tapping either
/// opens the billing screen (stores/billing.py).
class _StorePlanCard extends StatelessWidget {
  const _StorePlanCard({required this.store, required this.onChanged});
  final Store store;

  /// The store again after coming back from the billing screen - a payment
  /// there changes what this card says.
  final Future<void> Function() onChanged;

  Future<void> _open(BuildContext context) async {
    final paid = await Navigator.of(context).push<bool>(MaterialPageRoute(
        builder: (_) => StoreBillingScreen(storeId: store.id, storeName: store.name)));
    if (paid == true) await onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final billing = store.billing!;
    final active = billing.active;
    final timeLeft = billing.timeLeft ?? store.timeLeft;
    final ending = active && (timeLeft?.isExpiringSoon ?? false);
    final tone = !active || ending ? CcTone.warning : CcTone.success;
    return CcTile(
      key: const Key('my-store-plan-card'),
      tone: tone,
      selected: !active || ending,
      padding: const EdgeInsets.fromLTRB(12, 10, 6, 10),
      child: Row(children: [
        Icon(active ? Icons.verified_rounded : Icons.lock_outline_rounded, color: tone.ink, size: 22),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(ending ? 'Plan ending soon' : (active ? 'Plan active' : 'Plan unpaid'),
                style: CcText.titleSmall.copyWith(fontSize: 14)),
            const SizedBox(height: 2),
            Text(
              active
                  ? (timeLeft != null && !timeLeft.isUnlimited
                      ? '${timeLeft.label} · goes offline ${timeLeft.offlineDateLabel ?? ''}. '
                          'We text you 2 days before.'
                      : (billing.paidUntil == null
                          ? 'Buyers can see your store'
                          : 'Buyers can see your store until ${_shortDate(billing.paidUntil!)}'))
                  : "Buyers can't see your store or its products yet",
              style: CcText.caption.copyWith(color: CcColors.inkSoft),
            ),
          ]),
        ),
        TextButton(
          key: const Key('my-store-plan-action'),
          onPressed: () => _open(context),
          style: TextButton.styleFrom(minimumSize: const Size(56, 44)),
          child: Text(ending ? 'Renew' : (active ? 'Manage' : 'Pay now'),
              style: TextStyle(color: active && !ending ? CcColors.violetInk : CcColors.warningInk,
                  fontWeight: FontWeight.w800)),
        ),
      ]),
    );
  }
}

// ── What needs the owner ────────────────────────────────────────────────────

class _ActionCenter extends StatelessWidget {
  const _ActionCenter({
    required this.store,
    required this.counts,
    required this.orders,
    required this.onShow,
    required this.onOrders,
    required this.onEdit,
    required this.onAddProduct,
  });

  final Store store;
  final StoreProductCounts? counts;
  final StoreOrderInsights? orders;
  final ValueChanged<StoreProductState> onShow;
  final VoidCallback onOrders;
  final ValueChanged<StoreSetupStep> onEdit;
  final VoidCallback onAddProduct;

  @override
  Widget build(BuildContext context) {
    String products(int n) => '$n product${n == 1 ? '' : 's'}';
    String requests(int n) => '$n order request${n == 1 ? '' : 's'}';
    final c = counts;
    final o = orders != null && orders!.enabled && store.ordersEnabled ? orders : null;
    final rows = <Widget>[
      if (o != null && o.awaitingStore > 0)
        CcActionRow(
          key: const Key('attention-orders'),
          icon: Icons.mark_email_unread_rounded,
          tone: o.staleRequests > 0 ? CcTone.danger : CcTone.warning,
          title: '${requests(o.awaitingStore)} waiting for your answer',
          body: o.staleRequests > 0
              ? '${o.staleRequests} ${o.staleRequests == 1 ? 'has' : 'have'} waited more than a day. '
                  'Unanswered requests expire and the buyer moves on.'
              : 'Confirm what you have, or propose changes.',
          actionLabel: 'Answer',
          onTap: onOrders,
        ),
      if (o != null && o.toFulfil > 0)
        CcActionRow(
          key: const Key('attention-to-fulfil'),
          icon: Icons.inventory_rounded,
          tone: CcTone.info,
          title: '${o.toFulfil} confirmed order${o.toFulfil == 1 ? '' : 's'} to prepare',
          body: 'Get them ready for collection or delivery.',
          actionLabel: 'Open',
          onTap: onOrders,
        ),
      if (c != null && c.hidden > 0)
        CcActionRow(
          key: const Key('attention-hidden'),
          icon: Icons.visibility_off_rounded,
          tone: CcTone.warning,
          title: '${products(c.hidden)} hidden from buyers',
          body: c.hidden == 1
              ? 'Its listing fee is unpaid or ran out. Pay to show it again.'
              : 'Their listing fee is unpaid or ran out. Pay to show them again.',
          actionLabel: 'Pay',
          onTap: () => onShow(StoreProductState.hidden),
        ),
      if (c != null && c.inDeal > 0)
        CcActionRow(
          key: const Key('attention-in_deal'),
          icon: Icons.handshake_rounded,
          tone: CcTone.info,
          title: '${products(c.inDeal)} in a deal',
          body: 'Off your store until the deal is done.',
          onTap: () => onShow(StoreProductState.inDeal),
        ),
    ];
    final checklist = _SetupChecklist(
      store: store,
      productCount: c?.all ?? store.listingCount,
      onEdit: onEdit,
      onAddProduct: onAddProduct,
    );
    final setupLeft = checklist.remaining;
    final total = rows.length + (setupLeft > 0 ? 1 : 0);
    return Column(
      key: const Key('action-center'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        CcSectionHeader(
          eyebrow: 'Needs you',
          title: total == 0
              ? 'All clear'
              : (total == 1 ? '1 thing to do' : '$total things to do'),
          subtitle: total == 0 ? 'Nothing is waiting on you right now.' : null,
        ),
        if (rows.isNotEmpty)
          CcPanel(
            padding: const EdgeInsets.fromLTRB(10, 4, 10, 4),
            child: Column(children: [
              for (var i = 0; i < rows.length; i++) ...[
                if (i > 0) const Divider(height: 1, color: CcColors.hairline, indent: 54),
                rows[i],
              ],
            ]),
          ),
        if (setupLeft > 0) ...[
          if (rows.isNotEmpty) const SizedBox(height: 10),
          checklist,
        ],
        if (total == 0)
          const CcPanel(
            tone: CcTone.success,
            toneStrength: 0.6,
            padding: EdgeInsets.fromLTRB(14, 12, 14, 12),
            child: Row(children: [
              CcIconBadge(icon: Icons.task_alt_rounded, tone: CcTone.success, size: 36),
              SizedBox(width: 12),
              Expanded(
                child: Text(
                  'No orders waiting, nothing hidden, and the store is fully set up.',
                  style: CcText.body,
                ),
              ),
            ]),
          ),
      ],
    );
  }
}

/// What's left to make the store look finished, each a tap away from the
/// page that does it. Gone once everything is done.
class _SetupChecklist extends StatelessWidget {
  const _SetupChecklist({
    required this.store,
    required this.productCount,
    required this.onEdit,
    required this.onAddProduct,
  });

  final Store store;
  final int productCount;
  final ValueChanged<StoreSetupStep> onEdit;
  final VoidCallback onAddProduct;

  static const minProducts = 3;

  List<({String key, bool done, String title, String hint, IconData icon, VoidCallback onTap})> get items => [
        (
          key: 'logo',
          done: store.logoSource != null,
          title: 'Add your logo',
          hint: 'It sits at the top of your store and on every link you share',
          icon: Icons.account_circle_outlined,
          onTap: () => onEdit(StoreSetupStep.logo),
        ),
        if (!store.isVirtual)
          (
            key: 'cover',
            // A shop photo, not the cover: since 2026-10-16 at least one is
            // what opens a store, so this is the item that says what's
            // missing. A virtual store has no shopfront to photograph and is
            // never asked for one.
            done: store.photoImages.isNotEmpty || store.photos.isNotEmpty,
            title: 'Add photos of your shop',
            hint: 'At least one real photo of your shop is needed',
            icon: Icons.add_a_photo_outlined,
            onTap: () => onEdit(StoreSetupStep.photos),
          ),
        (
          key: 'about',
          done: (store.description ?? '').trim().isNotEmpty,
          title: 'Say what you sell',
          hint: "A line or two under your store's name",
          icon: Icons.short_text_rounded,
          onTap: () => onEdit(StoreSetupStep.category),
        ),
        (
          key: 'products',
          done: productCount >= minProducts,
          title: 'Add at least $minProducts products',
          hint: productCount == 0 ? 'So buyers have something to browse' : '$productCount so far',
          icon: Icons.add_box_outlined,
          onTap: onAddProduct,
        ),
        (
          key: 'email',
          done: store.businessEmail != null && store.businessEmailVerified,
          title: 'Add a business email',
          hint: 'Where order updates will go',
          icon: Icons.alternate_email_rounded,
          onTap: () => onEdit(StoreSetupStep.email),
        ),
      ];

  int get remaining => items.where((i) => !i.done).length;

  @override
  Widget build(BuildContext context) {
    final all = items;
    final done = all.where((i) => i.done).length;
    if (done == all.length) return const SizedBox.shrink();
    return CcPanel(
      key: const Key('setup-checklist'),
      accent: CcColors.violet,
      toneStrength: 0.6,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Row(children: [
          CcRing(
            value: done / all.length,
            size: 46,
            stroke: 5,
            child: Text('${(done * 100 / all.length).round()}%',
                style: CcText.figures(const TextStyle(
                    color: CcColors.ink, fontSize: 11.5, fontWeight: FontWeight.w800))),
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: Text('Finish setting up your store', style: CcText.titleSmall),
          ),
          const SizedBox(width: 8),
          Text('$done of ${all.length} done', style: CcText.micro.copyWith(color: CcColors.inkSoft)),
        ]),
        const SizedBox(height: 6),
        // Only what's left: the ring says how much is done.
        for (final i in all.where((i) => !i.done))
          CcActionRow(
            key: Key('checklist-${i.key}'),
            icon: i.icon,
            tone: CcTone.brand,
            title: i.title,
            body: i.hint,
            onTap: i.onTap,
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 0),
          ),
      ]),
    );
  }
}

// ── What happened lately ────────────────────────────────────────────────────

/// One event in the feed.
class _Activity {
  const _Activity({
    required this.at,
    required this.icon,
    required this.tone,
    required this.title,
    required this.detail,
    this.onTap,
    this.key,
  });
  final DateTime at;
  final IconData icon;
  final CcTone tone;
  final String title;
  final String detail;
  final VoidCallback? onTap;
  final Key? key;
}

/// The store's latest events, newest first: order requests and where they
/// stand, reviews, products added. Each comes from its own record; nothing
/// here is summed, scored or guessed.
class _RecentActivity extends StatelessWidget {
  const _RecentActivity({
    required this.store,
    required this.activity,
    required this.loading,
    required this.products,
    required this.onRetry,
    required this.onOpenOrder,
    required this.onOpenProduct,
  });

  final Store store;
  final StoreActivity? activity;
  final bool loading;
  final List<StoreProduct> products;
  final VoidCallback onRetry;
  final ValueChanged<StoreOrderSummary> onOpenOrder;
  final ValueChanged<StoreProduct> onOpenProduct;

  List<_Activity> _events() {
    final a = activity;
    final events = <_Activity>[
      for (final o in a?.orders ?? const <StoreOrderSummary>[])
        if ((o.updatedAt ?? o.createdAt) != null)
          _Activity(
            key: Key('activity-order-${o.id}'),
            at: (o.updatedAt ?? o.createdAt)!,
            icon: Icons.receipt_long_rounded,
            tone: o.needsAction
                ? CcTone.warning
                : (o.status.endedWithoutSale ? CcTone.neutral : CcTone.info),
            title: [o.reference, if (o.buyerName != null) o.buyerName!].join(' · '),
            detail: '${o.statusLabel} · ${o.itemsLine}',
            onTap: () => onOpenOrder(o),
          ),
      for (final r in a?.reviews ?? const <SellerReview>[])
        if (r.createdAt != null)
          _Activity(
            key: Key('activity-review-${r.id}'),
            at: r.createdAt!,
            icon: Icons.star_rounded,
            tone: r.rating >= 4 ? CcTone.success : (r.rating <= 2 ? CcTone.danger : CcTone.warning),
            // In words: a screen reader said "black star" five times, and
            // the app's serif has no star, so the row drew its stars in
            // another face.
            title: '${r.rating.clamp(0, 5)} star${r.rating == 1 ? '' : 's'} from ${r.reviewerName}',
            detail: r.comment.trim().isEmpty ? 'A review with no comment' : '"${r.comment.trim()}"',
          ),
      for (final p in products)
        if (parseBackendUtc(p.listing.createdAt) case final at?)
          _Activity(
            key: Key('activity-product-${p.id}'),
            at: at,
            icon: Icons.add_box_rounded,
            tone: CcTone.brand,
            title: '${p.listing.name} added',
            detail: '${p.listing.priceFormatted} · ${p.state.label}',
            onTap: p.state == StoreProductState.archived ? null : () => onOpenProduct(p),
          ),
    ]..sort((x, y) => y.at.compareTo(x.at));
    return events.take(6).toList();
  }

  @override
  Widget build(BuildContext context) {
    final events = _events();
    final failed = !loading && (activity == null || !activity!.complete && store.ordersEnabled && activity!.orders == null);
    return Column(
      key: const Key('recent-activity'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const CcSectionHeader(eyebrow: 'Recent activity', title: 'What happened lately'),
        if (loading && events.isEmpty)
          const CcSkeleton(lines: 2, height: 46)
        else if (events.isEmpty)
          CcEmptyState(
            compact: true,
            icon: failed ? Icons.cloud_off_rounded : Icons.timeline_rounded,
            tone: failed ? CcTone.warning : CcTone.brand,
            title: failed ? "Couldn't load recent activity" : 'Nothing yet',
            body: failed
                ? 'Your orders and reviews will show here once they load.'
                : (store.ordersEnabled
                    ? 'Order requests, reviews and new products show here as they happen.'
                    : 'Reviews and new products show here as they happen.'),
            actions: [
              if (failed)
                CcButton(
                  label: 'Try again',
                  icon: Icons.refresh_rounded,
                  kind: CcButtonKind.secondary,
                  compact: true,
                  onPressed: onRetry,
                ),
            ],
          )
        else ...[
          CcPanel(
            padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
            child: Column(children: [
              for (var i = 0; i < events.length; i++)
                _ActivityRow(event: events[i], last: i == events.length - 1),
            ]),
          ),
          // Some of it loaded and some did not: what is missing is said, so
          // a list without orders never reads as "no orders came in".
          if (_missing case final missing? when !loading) ...[
            const SizedBox(height: 8),
            CcNotice(
              key: const Key('activity-partial'),
              tone: CcTone.warning,
              icon: Icons.cloud_off_rounded,
              text: "Couldn't load your latest $missing, so they're not in this list.",
              action: TextButton(
                onPressed: onRetry,
                style: TextButton.styleFrom(
                  foregroundColor: CcColors.warningInk,
                  minimumSize: const Size(0, 40),
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                ),
                child: const Text('Try again', style: TextStyle(fontWeight: FontWeight.w700)),
              ),
            ),
          ],
        ],
      ],
    );
  }

  /// What the server could not give this time: "orders", "reviews", or
  /// "orders and reviews"; null when everything asked for came.
  String? get _missing {
    final a = activity;
    if (a == null) return null;
    final orders = store.ordersEnabled && a.orders == null;
    final reviews = a.reviews == null;
    return switch ((orders, reviews)) {
      (true, true) => 'orders and reviews',
      (true, false) => 'orders',
      (false, true) => 'reviews',
      _ => null,
    };
  }
}

class _ActivityRow extends StatelessWidget {
  const _ActivityRow({required this.event, required this.last});
  final _Activity event;
  final bool last;

  @override
  Widget build(BuildContext context) {
    final e = event;
    final row = IntrinsicHeight(
      child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        // The timeline: a dot per event, joined by a line.
        SizedBox(
          width: 34,
          child: Column(children: [
            const SizedBox(height: 10),
            Container(
              width: 30,
              height: 30,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: e.tone.fill(1.3),
                border: Border.all(color: e.tone.border()),
              ),
              child: Icon(e.icon, size: 15, color: e.tone.ink),
            ),
            if (!last)
              Expanded(child: Container(width: 1.5, color: Colors.white.withOpacity(0.08))),
          ]),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Padding(
            padding: const EdgeInsets.symmetric(vertical: 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Row(children: [
                Expanded(
                  child: Text(e.title, maxLines: 1, overflow: TextOverflow.ellipsis,
                      style: CcText.bodyStrong.copyWith(fontSize: 13)),
                ),
                const SizedBox(width: 8),
                Text(_ago(e.at), style: CcText.micro.copyWith(color: CcColors.inkFaint)),
              ]),
              const SizedBox(height: 2),
              Text(e.detail, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: CcText.caption.copyWith(color: CcColors.inkSoft)),
            ]),
          ),
        ),
        if (e.onTap != null)
          const Padding(
            padding: EdgeInsets.only(left: 4),
            child: Center(child: Icon(Icons.chevron_right_rounded, size: 18, color: CcColors.inkMuted)),
          ),
      ]),
    );
    return KeyedSubtree(
      key: e.key,
      child: e.onTap == null ? row : CcPressable(onTap: e.onTap, radius: CcRadius.md, child: row),
    );
  }
}

// ── Growth ──────────────────────────────────────────────────────────────────

class _GrowthTools extends StatelessWidget {
  const _GrowthTools({
    required this.store,
    required this.share,
    required this.onPromote,
    required this.onAsk,
    required this.onAddProduct,
    required this.onMoveIn,
  });

  final Store store;
  final StoreShare? share;
  final VoidCallback onPromote;
  final ValueChanged<String> onAsk;
  final VoidCallback onAddProduct;
  final VoidCallback onMoveIn;

  @override
  Widget build(BuildContext context) => Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const CcSectionHeader(eyebrow: 'Grow', title: 'Bring buyers to your store'),
          StoreShareCard(store: store, share: share),
          const SizedBox(height: 12),
          // Promotions, one tap from the numbers they should move. The
          // Marketing Studio does the work; this is the way in.
          CcPanel(
            key: const Key('marketing-prompt'),
            accent: CcColors.violet,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              const Row(children: [
                CcIconBadge(icon: Icons.auto_awesome_rounded, tone: CcTone.brand, size: 42),
                SizedBox(width: 12),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Promote with Zeno', style: CcText.titleSmall),
                  SizedBox(height: 2),
                  Text('Posts for WhatsApp, Instagram, TikTok and more, written from your real products.',
                      style: CcText.caption),
                ])),
              ]),
              const SizedBox(height: 12),
              Row(children: [
                Expanded(
                  child: CcButton(
                    key: const Key('open-marketing'),
                    label: 'Create a post',
                    icon: Icons.campaign_rounded,
                    compact: true,
                    expand: true,
                    onPressed: onPromote,
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: CcButton(
                    key: const Key('ask-zeno-promote'),
                    label: 'Ask Zeno',
                    icon: Icons.auto_awesome_rounded,
                    kind: CcButtonKind.secondary,
                    compact: true,
                    expand: true,
                    onPressed: () => onAsk('Which of my products should I promote first?'),
                  ),
                ),
              ]),
            ]),
          ),
          const SizedBox(height: 12),
          Row(children: [
            Expanded(
              child: _QuickAction(
                key: const Key('quick-add-product'),
                icon: Icons.add_box_rounded,
                label: 'Add a product',
                onTap: onAddProduct,
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _QuickAction(
                key: const Key('quick-move-in'),
                icon: Icons.drive_file_move_rounded,
                label: 'Move listings in',
                onTap: onMoveIn,
              ),
            ),
          ]),
        ],
      );
}

class _QuickAction extends StatelessWidget {
  const _QuickAction({super.key, required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => CcPanel(
        onTap: onTap,
        radius: CcRadius.md,
        padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 12),
        child: Row(children: [
          CcIconBadge(icon: icon, tone: CcTone.info, size: 34),
          const SizedBox(width: 10),
          Expanded(
            child: Text(label, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: CcText.bodyStrong.copyWith(fontSize: 13)),
          ),
        ]),
      );
}
