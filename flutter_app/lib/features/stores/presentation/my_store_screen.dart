// My Store - the owner's command centre.
//
//   chrome    a bar across the top (back, whose store, Zeno, the Seller
//             Dashboard) and a navigation bar along the bottom: Overview,
//             Products, Marketing, Orders (only while store orders are on,
//             Store.ordersEnabled) and Settings, each with a count where
//             something waits on the owner
//   Overview  in the order an owner acts on it: the store and whether
//             buyers can see it, what needs them now, how the period went
//             (visitors, buyer intent, reach), the order funnel, what
//             happened lately, reputation and trends, what sells, where
//             visitors came from, and the tools to grow
//             (my_store_overview.dart)
//   Products  every product in the store, whatever its state, with search,
//             filters, sorting and bulk archiving; each one can be paid for,
//             repriced, stocked, shared, improved or taken out
//             (my_store_products.dart)
//   Marketing the Marketing Studio, around Zeno (marketing_studio_screen.dart)
//   Orders    the order requests buyers sent, by what happens next
//             (store_orders_tab.dart; each opens in store_order_screen.dart)
//   Settings  every part of the store, grouped, edited with the setup
//             wizard's own pages (my_store_settings.dart)
//
// The look is the command centre's design system (command_center/): one
// panel, one chip, one button across all five destinations.
//
// Only real numbers are shown: visits and shares are counted by the
// backend (api/domains/stores/stats.py), and orders by the order records
// (api/domains/store_orders/). A request is not a sale, and there is no
// revenue figure: payment is arranged between buyer and store outside BROKA.
import 'dart:async';

import 'package:flutter/material.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../models/listing.dart' as listing_model show Listing;
import '../../../theme/motion.dart';
import '../../../utils/backend_time.dart';
import '../../../screens/sell_photos_screen.dart';
import '../../../services/api_service.dart';
import '../../../widgets/broka_image.dart';
import '../../../widgets/collapsing_screen_header.dart' show BrokaHeaderButton;
import '../../../widgets/constellation_background.dart';
import '../../../widgets/gradient_button.dart';
import '../../../widgets/motion_widgets.dart' show FadeSlideIn, ShimmerBox;
import '../../../widgets/wizard_scaffold.dart';
import '../../categories/domain/category_visual.dart';
import '../../listing_fee/presentation/listing_fee_screen.dart';
import '../../listings/data/repositories/listings_repository.dart';
import '../../listings/presentation/change_price.dart';
import '../../listings/domain/models/listing.dart';
import '../../reviews/domain/models/review.dart';
import '../../zeno_assistant/presentation/zeno_launcher.dart';
import '../data/repositories/stores_repository.dart';
import '../data/store_share.dart';
import '../domain/models/store.dart';
import '../domain/models/store_activity.dart';
import '../domain/models/store_insights.dart';
import '../domain/models/store_order.dart';
import 'storefront_launcher.dart';
import '../domain/models/store_product.dart';
import 'command_center/command_center.dart';
import 'setup/store_setup_controller.dart';
import 'store_billing_screen.dart';
import 'marketing_studio_screen.dart';
import 'store_edit_screen.dart';
import 'store_order_screen.dart';
import 'store_orders_tab.dart';
import 'store_zeno.dart';
import 'widgets/broka_default_logo.dart';
import 'widgets/store_aurora_art.dart';
import 'widgets/store_performance.dart';
import 'widgets/store_share_card.dart';
import 'widgets/store_stock_sheet.dart';

part 'my_store_overview.dart';
part 'my_store_products.dart';
part 'my_store_settings.dart';

class MyStoreScreen extends StatefulWidget {
  const MyStoreScreen({
    super.key,
    this.repository,
    this.listings,
    this.share,
    this.animateBackground = true,
    this.initialDestination,
  });

  final StoresRepository? repository;
  final ListingsRepository? listings;
  final StoreShare? share;

  /// The destination to open on - Orders, from the "orders need you" popup.
  /// Overview when null, or when this store does not have it (Orders exists
  /// only while store orders are on).
  final StoreDestination? initialDestination;

  /// False in tests: no moving background, no self-refreshing numbers and
  /// no ambient motion (CcMotionScope).
  final bool animateBackground;

  @override
  State<MyStoreScreen> createState() => _MyStoreScreenState();
}

class _MyStoreScreenState extends State<MyStoreScreen> {
  StoresRepository get _repo => widget.repository ?? storesRepository;

  Store? _store;
  bool _loading = true;
  String? _error;
  bool _hasDraft = false;

  /// The numbers several destinations read: the insights, the product
  /// counts. Made once there is a store, dropped with it.
  _DashboardData? _data;

  /// What each destination has for Zeno to say (store_zeno.dart).
  final _zeno = StoreZenoHub();

  /// Which products the Products tab shows (null: all). Kept here so the
  /// Overview can open the tab on, say, the hidden ones.
  final _productFilter = ValueNotifier<StoreProductState?>(null);

  /// A question for the Marketing Studio's Zeno, asked from another
  /// destination ("Which of my products should I promote first?"): the
  /// Studio asks it as soon as it opens.
  final _marketingQuestion = ValueNotifier<String?>(null);

  @override
  void initState() {
    super.initState();
    unawaited(_open());
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // Zeno is part of the dashboard here (the bar's button, the briefs and
    // the panel); the floating orb would sit on the Pay buttons and the
    // navigation.
    ZenoLauncher.hideOver(context);
  }

  @override
  void dispose() {
    _productFilter.dispose();
    _marketingQuestion.dispose();
    _data?.dispose();
    _zeno.dispose();
    super.dispose();
  }

  /// Opens on the store as last fetched on this phone (the Menu's store
  /// card saves it too), asking the server only when that copy is past
  /// CachePolicies.storeSummary or a change marked it out of date. Every
  /// open of the dashboard used to cost GET /stores/mine behind a
  /// full-screen spinner, offline included.
  Future<void> _open() async {
    final saved = await _repo.savedMyStore();
    if (!mounted) return;
    if (saved == null) return _load();
    final hasDraft = await StoreSetupController.hasDraft();
    if (!mounted) return;
    setState(() {
      _setStore(saved.store);
      _hasDraft = hasDraft;
      _loading = false;
      _error = null;
    });
    if (saved.fresh) return;
    final result = await _repo.getMyStore();
    if (!mounted) return;
    // A failed refresh keeps the saved store on screen.
    if (result case Success(:final data)) setState(() => _setStore(data));
  }

  Future<void> _load() async {
    setState(() { _loading = true; _error = null; });
    final result = await _repo.getMyStore();
    final hasDraft = await StoreSetupController.hasDraft();
    if (!mounted) return;
    switch (result) {
      case Success(:final data):
        setState(() { _setStore(data); _hasDraft = hasDraft; _loading = false; });
      case Failure(:final message):
        setState(() { _error = message; _loading = false; });
    }
  }

  /// The store, and the dashboard's shared numbers for it: kept while it is
  /// the same store, made afresh for another one, dropped with none.
  void _setStore(Store? store) {
    final previous = _store;
    _store = store;
    if (store == null) {
      _data?.dispose();
      _data = null;
      return;
    }
    final data = _data;
    if (data == null || previous?.id != store.id) {
      data?.dispose();
      _data = _DashboardData(store: store, repo: _repo, poll: widget.animateBackground)..open();
    } else {
      data.store = store;
      // Something changed - a product added, paid for or taken out, or the
      // store edited: the counts move with it.
      if (!identical(previous, store)) unawaited(data.loadCounts());
    }
  }

  void _replaceStore(Store store) => setState(() => _setStore(store));

  /// The store again after a change made inside the dashboard, without
  /// the full-screen spinner. Reloading with _load replaced the whole
  /// dashboard, so taking a product out of the store dropped the owner
  /// back on the Overview tab.
  Future<void> _refreshStore() async {
    final result = await _repo.getMyStore();
    if (!mounted) return;
    if (result case Success(:final data?)) _replaceStore(data);
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    final data = _data;
    if (_loading || _error != null || store == null || data == null) {
      Widget body;
      if (_loading) {
        body = const _DashboardSkeleton();
      } else if (_error != null) {
        body = _Message(
          icon: Icons.cloud_off_rounded,
          title: "Couldn't load your store",
          body: _error!,
          action: 'Try again',
          onAction: _load,
        );
      } else {
        body = _NoStore(hasDraft: _hasDraft, onDone: _load);
      }
      return Scaffold(
        backgroundColor: BrokaColors.bg,
        body: ConstellationBackground(animate: widget.animateBackground, child: body),
      );
    }

    final destinations = [
      StoreDestination.overview,
      StoreDestination.products,
      StoreDestination.marketing,
      // With store orders on, Orders sits before Settings: Products (1)
      // and Marketing (2), which the Overview opens by index, keep their
      // places.
      if (store.ordersEnabled) StoreDestination.orders,
      StoreDestination.settings,
    ];
    return CcMotionScope(
      ambient: widget.animateBackground,
      child: StoreZenoScope(
        hub: _zeno,
        child: DefaultTabController(
          length: destinations.length,
          initialIndex: widget.initialDestination == null
              ? 0
              : destinations.indexOf(widget.initialDestination!).clamp(0, destinations.length - 1),
          child: Builder(builder: (context) {
            final tabs = DefaultTabController.of(context);
            return Scaffold(
              backgroundColor: BrokaColors.bg,
              body: ConstellationBackground(
                animate: widget.animateBackground,
                // The Seller Dashboard's page: the constellation, with
                // BROKA's violet washing down from the top. A dark scrim over
                // the stars made this the one dim screen in the app; the
                // panels are opaque, so the stars show in the gaps between
                // them, never behind a panel's figures.
                child: DecoratedBox(
                  decoration: BoxDecoration(gradient: CcGradients.wash),
                  child: _Dashboard(
                  store: store,
                  data: data,
                  destinations: destinations,
                  repo: _repo,
                  listings: widget.listings ?? listingsRepository,
                  share: widget.share,
                  productFilter: _productFilter,
                  marketingQuestion: _marketingQuestion,
                  onStoreChanged: _replaceStore,
                  onRefresh: _refreshStore,
                  onDeleted: _load,
                  ),
                ),
              ),
              // In the Scaffold's own slot, so a snack bar rises above it
              // instead of covering it.
              bottomNavigationBar: _StoreNav(
                controller: tabs,
                destinations: destinations,
                data: data,
              ),
            );
          }),
        ),
      ),
    );
  }
}

/// The numbers more than one destination reads: the period's insights
/// (the Overview's panels, the navigation's order count, Zeno) and the
/// product counts (the Overview's attention items, the navigation's
/// hidden count), with the newest few products for the activity feed.
class _DashboardData extends ChangeNotifier {
  _DashboardData({required this.store, required this.repo, required bool poll})
      : insights = StoreInsightsController(storeId: store.id, repo: repo, poll: poll);

  Store store;
  final StoresRepository repo;
  final StoreInsightsController insights;

  /// How many products are in each state. Null until loaded (or if that
  /// failed): what needs it just doesn't show.
  StoreProductCounts? counts;

  /// The newest products, for the Overview's recent activity.
  List<StoreProduct> recentProducts = const [];
  bool _disposed = false;

  /// Three: the counts come with any page, and the newest three are what
  /// the activity feed shows.
  static const _recentLimit = 3;

  void open() {
    unawaited(insights.open());
    unawaited(_openCounts());
  }

  /// The saved counts first; the server only when they are old.
  Future<void> _openCounts() async {
    final saved = await repo.savedOwnerProducts(store.id, limit: _recentLimit);
    if (_disposed) return;
    if (saved != null) _setPage(saved.page);
    if (saved == null || !saved.fresh) await loadCounts();
  }

  Future<void> loadCounts() async {
    final result = await repo.getOwnerProducts(store.id, limit: _recentLimit);
    if (_disposed) return;
    if (result case Success(:final data)) _setPage(data);
  }

  void _setPage(StoreProductsPage page) {
    counts = page.counts;
    recentProducts = page.items;
    notifyListeners();
  }

  /// Order requests waiting for the store: an answer, or preparing.
  int get ordersWaiting {
    final o = insights.data?.orders;
    if (o == null || !o.enabled) return 0;
    return o.awaitingStore + o.toFulfil;
  }

  @override
  void dispose() {
    _disposed = true;
    insights.dispose();
    super.dispose();
  }
}

class _StoreNav extends StatelessWidget {
  const _StoreNav({required this.controller, required this.destinations, required this.data});
  final TabController controller;
  final List<StoreDestination> destinations;
  final _DashboardData data;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
        listenable: Listenable.merge([data, data.insights]),
        builder: (context, _) => CcNavBar(
          key: const Key('my-store-tabs'),
          controller: controller,
          itemKey: (i) => Key('my-store-tab-$i'),
          destinations: [
            for (final d in destinations)
              switch (d) {
                StoreDestination.overview => const CcNavDestination(
                    label: 'Overview', icon: CcIcons.overview, selectedIcon: CcIcons.overviewOn),
                StoreDestination.products => CcNavDestination(
                    label: 'Products',
                    icon: CcIcons.products,
                    selectedIcon: CcIcons.productsOn,
                    badge: data.counts?.hidden ?? 0,
                    badgeMeaning: 'hidden from buyers',
                  ),
                StoreDestination.marketing => const CcNavDestination(
                    label: 'Marketing', icon: CcIcons.marketing, selectedIcon: CcIcons.marketingOn),
                StoreDestination.orders => CcNavDestination(
                    label: 'Orders',
                    icon: CcIcons.orders,
                    selectedIcon: CcIcons.ordersOn,
                    badge: data.ordersWaiting,
                    badgeTone: CcTone.danger,
                    badgeMeaning: 'waiting for you',
                  ),
                StoreDestination.settings => const CcNavDestination(
                    label: 'Settings', icon: CcIcons.settings, selectedIcon: CcIcons.settingsOn),
              },
          ],
        ),
      );
}

// ── No store yet ─────────────────────────────────────────────────────────────

class _NoStore extends StatelessWidget {
  const _NoStore({required this.hasDraft, required this.onDone});
  final bool hasDraft;
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Column(children: [
        Align(
          alignment: Alignment.centerLeft,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(8, 8, 0, 0),
            child: IconButton(
              tooltip: 'Back',
              icon: const Icon(Icons.arrow_back_rounded, color: BrokaColors.textMid),
              onPressed: () => Navigator.of(context).maybePop(),
            ),
          ),
        ),
        Expanded(
          child: ListView(padding: const EdgeInsets.fromLTRB(28, 24, 28, 28), children: [
            Center(
              child: Container(
                width: 88, height: 88,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: const LinearGradient(colors: kWizardCtaGradient),
                  boxShadow: [BoxShadow(color: BrokaColors.gold.withOpacity(0.4),
                      blurRadius: 30, spreadRadius: 1)],
                ),
                child: const Icon(Icons.storefront_rounded, color: Colors.white, size: 44),
              ),
            ),
            const SizedBox(height: 22),
            const Text('Your own online store', textAlign: TextAlign.center,
                style: TextStyle(color: BrokaColors.textHigh, fontSize: 26,
                    fontWeight: FontWeight.w800, letterSpacing: -0.4)),
            const SizedBox(height: 10),
            const Text(
              'All your products in one place, with a link you can share on '
              'WhatsApp, TikTok and Instagram. Buyers browse your store, and every '
              'product still shows on BROKA\'s home screen.',
              textAlign: TextAlign.center,
              style: TextStyle(color: BrokaColors.textMid, fontSize: 14.5, height: 1.5),
            ),
            const SizedBox(height: 28),
            GradientButton(
              key: const Key('open-store-setup'),
              height: 56,
              borderRadius: 16,
              colors: kWizardCtaGradient,
              onPressed: () async {
                await Navigator.of(context).pushNamed('/store-setup');
                onDone();
              },
              child: Text(hasDraft ? 'Continue setting up' : 'Set up my store',
                  style: const TextStyle(color: Colors.white, fontSize: 16,
                      fontWeight: FontWeight.w700)),
            ),
            const SizedBox(height: 10),
            const Text('Takes about 3 minutes', textAlign: TextAlign.center,
                style: TextStyle(color: CcColors.inkMuted, fontSize: 12)),
          ]),
        ),
      ]),
    );
  }
}

class _Message extends StatelessWidget {
  const _Message({
    required this.icon,
    required this.title,
    required this.body,
    this.action,
    this.onAction,
  });
  final IconData icon;
  final String title;
  final String body;
  final String? action;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) => SafeArea(
        child: Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: CcEmptyState(
              icon: icon,
              tone: CcTone.warning,
              title: title,
              body: body,
              actions: [
                if (action != null)
                  CcButton(label: action!, icon: Icons.refresh_rounded, onPressed: onAction),
              ],
            ),
          ),
        ),
      );
}

/// The dashboard's shape while the store loads the first time: the bar,
/// the hero and a panel, not a spinner in the middle of nowhere.
class _DashboardSkeleton extends StatelessWidget {
  const _DashboardSkeleton();

  @override
  Widget build(BuildContext context) => SafeArea(
        // A list, not a column: on a short screen the shapes run off the
        // bottom instead of overflowing it.
        child: ListView(
          physics: const NeverScrollableScrollPhysics(),
          padding: const EdgeInsets.fromLTRB(CcSpace.gutter, 12, CcSpace.gutter, 0),
          children: const [
            Row(children: [
              ShimmerBox(width: 40, height: 40, radius: BorderRadius.all(Radius.circular(12))),
              SizedBox(width: 12),
              ShimmerBox(width: 140, height: 14),
            ]),
            SizedBox(height: 22),
            ShimmerBox(height: 190, radius: BorderRadius.all(Radius.circular(CcRadius.lg))),
            SizedBox(height: 16),
            ShimmerBox(height: 120, radius: BorderRadius.all(Radius.circular(CcRadius.lg))),
            SizedBox(height: 16),
            ShimmerBox(height: 220, radius: BorderRadius.all(Radius.circular(CcRadius.lg))),
          ],
        ),
      );
}

// ── Dashboard ────────────────────────────────────────────────────────────────

/// Opens one part of the store in the setup wizard's own page, and passes
/// the saved store on.
Future<void> _editStore(BuildContext context, Store store, StoreSetupStep step,
    ValueChanged<Store> onStoreChanged) async {
  final updated = await Navigator.of(context).push<Store>(MaterialPageRoute(
      builder: (_) => StoreEditScreen(store: store, step: step)));
  if (updated != null) onStoreChanged(updated);
}

/// Opens a destination by what it is rather than by its index, which
/// moves when store orders are switched on.
void _openDestination(BuildContext context, StoreDestination d) {
  final tabs = DefaultTabController.maybeOf(context);
  final scope = context.findAncestorWidgetOfExactType<_Dashboard>();
  if (tabs == null || scope == null) return;
  final i = scope.destinations.indexOf(d);
  if (i >= 0) tabs.animateTo(i);
}

class _Dashboard extends StatelessWidget {
  const _Dashboard({
    required this.store,
    required this.data,
    required this.destinations,
    required this.repo,
    required this.listings,
    required this.share,
    required this.productFilter,
    required this.marketingQuestion,
    required this.onStoreChanged,
    required this.onRefresh,
    required this.onDeleted,
  });

  final Store store;
  final _DashboardData data;
  final List<StoreDestination> destinations;
  final StoresRepository repo;
  final ListingsRepository listings;
  final StoreShare? share;
  final ValueNotifier<StoreProductState?> productFilter;
  final ValueNotifier<String?> marketingQuestion;
  final ValueChanged<Store> onStoreChanged;

  /// Fetches the store again, quietly.
  final Future<void> Function() onRefresh;

  /// The store was deleted: go back to the dashboard's own empty state,
  /// which re-reads /stores/mine and finds none.
  final Future<void> Function() onDeleted;

  Widget _page(StoreDestination d) => switch (d) {
        StoreDestination.overview => _OverviewTab(
            store: store, data: data, repo: repo, share: share, productFilter: productFilter,
            onStoreChanged: onStoreChanged, onRefresh: onRefresh),
        StoreDestination.products => _ProductsTab(
            store: store, repo: repo, listings: listings, share: share,
            filter: productFilter, onProductsChanged: onRefresh),
        StoreDestination.marketing =>
          MarketingStudioTab(store: store, repo: repo, pendingQuestion: marketingQuestion),
        StoreDestination.orders =>
          StoreOrdersTab(store: store, repo: repo, onStoreChanged: onStoreChanged),
        StoreDestination.settings => _SettingsTab(
            store: store, repo: repo, onStoreChanged: onStoreChanged, onDeleted: onDeleted),
      };

  void _openZeno(BuildContext context) {
    final tabs = DefaultTabController.of(context);
    final here = destinations[tabs.index];
    final brief = StoreZenoScope.of(context)?.briefFor(here) ??
        StoreZenoBrief(destination: here, unavailable: "I'm still reading this screen. Try again in a moment.");
    showStoreZenoPanel(
      context,
      brief: brief,
      onAskMarketing: here == StoreDestination.marketing
          ? null
          : () => _openDestination(context, StoreDestination.marketing),
    );
  }

  @override
  Widget build(BuildContext context) {
    final tabs = DefaultTabController.of(context);
    return Column(children: [
      CcCommandBar(
        key: const Key('my-store-bar'),
        // The header every screen reached from Home wears (the Seller
        // Dashboard's): a chevron back, the title in BROKA's gradient and
        // light, and square header buttons.
        leading: IconButton(
          tooltip: 'Back',
          icon: const Icon(Icons.arrow_back_ios_new_rounded, color: CcColors.ink, size: 19),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        avatar: StoreLogo(store: store, size: 34),
        // "My Store" and whether buyers can see it. The store's name is the
        // Overview's headline; said here too, it read twice, one above the
        // other.
        title: const CcGradientText('My Store',
            colors: [CcColors.violet, CcColors.blue],
            glow: CcColors.violet,
            style: TextStyle(fontSize: 19, height: 1.15, fontWeight: FontWeight.w900, letterSpacing: 0.3)),
        subtitle: _StoreStatusLine(store: store),
        actions: [
          StoreZenoButton(
            destination: () => destinations[tabs.index],
            changes: tabs,
            onOpen: () => _openZeno(context),
          ),
          const SizedBox(width: 6),
          BrokaHeaderButton(
            key: const Key('open-seller-dashboard'),
            tooltip: 'Seller Dashboard',
            icon: Icons.insights_rounded,
            onTap: () => Navigator.of(context).pushNamed('/seller-dashboard'),
          ),
          const SizedBox(width: 8),
        ],
      ),
      Expanded(
        // The bottom navigation switches destinations; a sideways swipe
        // does not, so it never fights a chart being read or a row of
        // chips being scrolled.
        child: TabBarView(
          physics: const NeverScrollableScrollPhysics(),
          children: [for (final d in destinations) _page(d)],
        ),
      ),
    ]);
  }
}

/// "● Open · broka.co.ke/store/clanix" under the bar's title: whether
/// buyers can see the store, from every destination.
class _StoreStatusLine extends StatelessWidget {
  const _StoreStatusLine({required this.store});
  final Store store;

  @override
  Widget build(BuildContext context) {
    final billing = store.billing;
    final hidden = billing != null && !billing.active;
    final (String label, Color color) = !store.isActive
        ? ('Paused', CcColors.warningInk)
        : hidden
            ? ('Hidden until paid', CcColors.warningInk)
            : ('Open', CcColors.successInk);
    // One line that ellipsises as a whole: "Hidden until paid" and a long
    // link together are wider than the bar on a 320dp phone.
    return Text.rich(
      TextSpan(children: [
        WidgetSpan(
          alignment: PlaceholderAlignment.middle,
          child: Container(
            width: 6,
            height: 6,
            margin: const EdgeInsets.only(right: 5),
            decoration: BoxDecoration(shape: BoxShape.circle, color: color),
          ),
        ),
        TextSpan(text: label, style: TextStyle(color: color, fontWeight: FontWeight.w700)),
        TextSpan(text: ' · ${store.displayUrl}', style: const TextStyle(color: CcColors.inkMuted)),
      ]),
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      softWrap: false,
      style: const TextStyle(fontSize: 11.5),
    );
  }
}

/// A store's logo, or BROKA's own when none has been uploaded.
class StoreLogo extends StatelessWidget {
  const StoreLogo({super.key, required this.store, this.size = 48});
  final Store store;
  final double size;

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(size * 0.28);
    final source = store.logoSource;
    return Container(
      width: size, height: size,
      decoration: BoxDecoration(
        borderRadius: radius,
        border: Border.all(color: Colors.white.withOpacity(0.85), width: size >= 48 ? 2 : 1.5),
        boxShadow: const [BoxShadow(color: Color(0x66000000), blurRadius: 10)],
      ),
      child: ClipRRect(
        borderRadius: radius,
        child: source != null
            ? BrokaImage(source, fit: BoxFit.cover)
            // No logo uploaded: BROKA's own, not the store's initial (a
            // letter in a box read as a missing profile picture).
            : const BrokaDefaultLogo(),
      ),
    );
  }
}

/// A destination's scrolling content: the page margins, room under the
/// last item for Zeno's pill while it is docked, and a staggered entrance
/// for the sections on screen when the destination opens - only then: a
/// section scrolled back into view is simply there.
class _DestinationList extends StatefulWidget {
  const _DestinationList({super.key, required this.children});
  final List<Widget> children;

  @override
  State<_DestinationList> createState() => _DestinationListState();
}

class _DestinationListState extends State<_DestinationList> {
  bool _opened = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _opened = true);
  }

  @override
  Widget build(BuildContext context) {
    return CustomScrollView(slivers: [
      SliverPadding(
        padding: const EdgeInsets.fromLTRB(CcSpace.gutter, CcSpace.x4, CcSpace.gutter, CcSpace.x8),
        sliver: SliverList(delegate: SliverChildListDelegate([
          for (var i = 0; i < widget.children.length; i++)
            _Entrance(index: i, animate: !_opened, child: widget.children[i]),
          const StoreZenoDockSpace(),
        ])),
      ),
    ]);
  }
}

/// Rises into place if it was built while its destination opened; built
/// later (scrolled to), it is just there. Decided once, so the subtree
/// under it never changes shape - and never loses its state - afterwards.
class _Entrance extends StatefulWidget {
  const _Entrance({required this.index, required this.animate, required this.child});
  final int index;
  final bool animate;
  final Widget child;

  @override
  State<_Entrance> createState() => _EntranceState();
}

class _EntranceState extends State<_Entrance> {
  late final bool _animate = widget.animate;

  @override
  Widget build(BuildContext context) =>
      _animate ? FadeSlideIn(index: widget.index, offsetY: 18, child: widget.child) : widget.child;
}

/// The way from My Store to the Seller Dashboard: the store is one part of
/// someone's selling, and their rating, deals, revenue and the listings
/// outside the store live there. The Seller Dashboard links back with its
/// own store card.
class SellerDashboardLink extends StatelessWidget {
  const SellerDashboardLink({super.key});

  @override
  Widget build(BuildContext context) => CcPanel(
        key: const Key('seller-dashboard-link'),
        accent: CcColors.blue,
        toneStrength: 0.6,
        padding: const EdgeInsets.fromLTRB(14, 14, 10, 14),
        onTap: () => Navigator.of(context).pushNamed('/seller-dashboard'),
        child: const Row(children: [
          CcIconBadge(icon: Icons.insights_rounded, tone: CcTone.info, size: 42),
          SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text('Seller Dashboard', style: CcText.titleSmall),
            SizedBox(height: 2),
            Text('Your rating, deals, revenue and every listing, in the store or not',
                style: CcText.caption),
          ])),
          Icon(Icons.chevron_right_rounded, color: CcColors.inkMuted),
        ]),
      );
}

// ── Shared by the destinations ───────────────────────────────────────────────

/// A product's state, in the tone it's shown in.
CcTone _stateTone(StoreProductState state) => switch (state) {
      StoreProductState.live => CcTone.success,
      StoreProductState.hidden => CcTone.warning,
      StoreProductState.inDeal => CcTone.info,
      StoreProductState.sold => CcTone.neutral,
      StoreProductState.archived => CcTone.neutral,
    };

const _months = ['Jan', 'Feb', 'Mar', 'Apr', 'May', 'Jun', 'Jul', 'Aug', 'Sep', 'Oct', 'Nov', 'Dec'];

String _shortDate(DateTime utc) {
  final d = utc.toLocal();
  return '${d.day} ${_months[d.month - 1]}';
}

/// "just now", "12 min ago", "3 h ago", "yesterday", "4 Oct".
String _ago(DateTime utc, {DateTime? now}) {
  final d = (now ?? DateTime.now()).difference(utc.toLocal());
  if (d.inMinutes < 1) return 'just now';
  if (d.inMinutes < 60) return '${d.inMinutes} min ago';
  if (d.inHours < 24) return '${d.inHours} h ago';
  if (d.inDays == 1) return 'yesterday';
  if (d.inDays < 7) return '${d.inDays} days ago';
  return _shortDate(utc);
}
