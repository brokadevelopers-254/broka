// A store's home in the app - the "mini Jumia" a buyer lands on from a
// shared link, a product's store badge, or the store directory. Laid out
// like the web shop page (/store/<name>/shop), not a profile:
//
//   bar       back, the store's name and tick with "Store on BROKA" under
//             it, Follow, More (Store details) and Share. Messaging and
//             the cart are not here: the dock below carries them, so the
//             bar does not repeat them
//   search    Home's search pill, in its compact size, and the filter
//             button (sort, condition, price)
//   banner    the web shop's category hero carousel: one banner per
//             category the store sells, with its label and page dots,
//             moving sideways at the top of the shop. The shop's own
//             photo is not here: it lives in Store details, with its
//             other photos
//   products  the category filter pills, the Featured rail, and the
//             catalogue as shop cards with save hearts, stock and Add
//             to cart
//   cart bar  once something is in the cart: items, total, View cart
//   dock      the floating bar over the bottom of the shop, as on the web
//             store: Home (Store details, the store's front page), Shop
//             (back to the top of the catalogue), Messages (the buyer's
//             chat with this store) and Cart, with how many items it holds
//
// The bar's More button opens Store details
// (widgets/store_details_view.dart): the seller's record, the shop's
// photos, about, location, contact, store info and how to pay the store
// safely.
//
// Opened with arguments {storeId} or {slug}, plus an optional {via} (the
// shared link's source tag) and {view: 'details'} to open Store details
// straight away (a /store/<name>/about link), or {view: 'cart', items:
// {listingId: quantity}} to put products in the cart and open it (a
// /store/<name>/cart link: the web storefront's "check out in the app"),
// on route '/store-view'.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../services/api_service.dart';
import '../../../theme/motion.dart';
import '../../../utils/auth_gate.dart';
import '../../../utils/price_format.dart';
import '../../../widgets/broka_search_field.dart';
import '../../../widgets/constellation_background.dart';
import '../../../widgets/product_grid_view.dart';
import '../../listings/data/repositories/listings_repository.dart';
import '../../listings/domain/models/listing.dart';
import '../data/repositories/stores_repository.dart';
import '../domain/store_categories.dart';
import '../domain/store_hero.dart';
import '../data/store_cart.dart';
import '../data/store_share.dart';
import '../domain/models/store.dart';
import 'store_cart_screen.dart';
import 'widgets/store_bottom_nav.dart';
import 'widgets/store_details_view.dart';
import 'widgets/store_hero_carousel.dart';
import 'widgets/store_powered_footer.dart';
import 'widgets/store_product_card.dart';
import 'widgets/store_top_bar.dart';

class StoreHomeScreen extends StatefulWidget {
  const StoreHomeScreen({
    super.key,
    this.storeId,
    this.slug,
    this.via,
    this.openDetails = false,
    this.repository,
    this.listings,
    this.share,
    this.animateBackground = true,
  });

  /// Either the store's id or its link name. Read from the route's
  /// arguments when both are null.
  final String? storeId;
  final String? slug;

  /// Where the visitor came from (a shared link's ?via= tag).
  final String? via;

  /// Open Store details on top once the store has loaded (route argument
  /// {view: 'details'}), so Back from them lands on the store's products.
  final bool openDetails;
  final StoresRepository? repository;

  /// The save hearts' repository. Injectable for tests; the app uses the
  /// shared one.
  final ListingsRepository? listings;
  final StoreShare? share;

  /// Also stills the hero's colours (tests, and anyone who asked for less
  /// motion gets a still hero regardless).
  final bool animateBackground;

  @override
  State<StoreHomeScreen> createState() => _StoreHomeScreenState();
}

class _StoreHomeScreenState extends State<StoreHomeScreen> {
  StoresRepository get _repo => widget.repository ?? storesRepository;
  ListingsRepository get _listings => widget.listings ?? listingsRepository;

  String? _storeId;
  String? _slug;
  String? _via;
  bool _started = false;

  Store? _store;
  bool _loading = true;
  String? _error;
  bool _notFound = false;
  bool _isOwner = false;
  StoreCart? _cart;

  /// Whether this viewer follows the store, and how many do - from the
  /// store read, then moved by the Follow button without re-reading.
  bool _following = false;
  int _followerCount = 0;
  bool _followBusy = false;

  late bool _openDetails = widget.openDetails;

  /// Products to put in the cart once the store has loaded, from a cart
  /// link; the cart opens after.
  Map<String, int>? _importCart;

  List<StoreCategoryCount> _categories = const [];
  String? _category;
  String? _initialCategory;
  String _search = '';
  StoreSort _sort = StoreSort.featured;
  String? _condition;
  StorePriceBand? _price;
  bool _filtersOpen = false;
  Timer? _searchDebounce;
  final _searchCtrl = TextEditingController();
  final _grid = ProductGridController();
  final _scrollCtrl = ScrollController();

  /// The Featured rail: the store's featured products, read once with
  /// the categories. Null until the read lands; empty hides the rail.
  List<BrokaListing>? _featured;

  bool get _filtersActive => _sort != StoreSort.featured || _condition != null || _price != null;

  /// Nothing narrows the catalogue: the Featured rail and the full
  /// heading show, and a wide screen shows it in more columns.
  bool get _unfiltered =>
      _search.isEmpty && !_filtersActive && _category == null;

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started) return;
    _started = true;
    final args = ModalRoute.of(context)?.settings.arguments;
    final map = args is Map ? args : const {};
    _storeId = widget.storeId ?? map['storeId'] as String?;
    _slug = widget.slug ?? map['slug'] as String?;
    _via = widget.via ?? map['via'] as String?;
    if (map['view'] == 'details') _openDetails = true;
    if (map['category'] is String) _initialCategory = (map['category'] as String).trim();
    if (map['view'] == 'cart') {
      final items = map['items'];
      _importCart = items is Map
          ? {for (final e in items.entries) if (e.key is String && e.value is int) e.key as String: e.value as int}
          : const {};
    }
    _load();
  }

  @override
  void dispose() {
    _cart?.removeListener(_cartChanged);
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    _scrollCtrl.dispose();
    super.dispose();
  }

  void _cartChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _load() async {
    if (_storeId == null && _slug == null) {
      setState(() { _loading = false; _notFound = true; });
      return;
    }
    setState(() { _loading = true; _error = null; _notFound = false; });
    final result = _storeId != null
        ? await _repo.getStore(_storeId!)
        : await _repo.getStoreBySlug(_slug!);
    if (!mounted) return;
    switch (result) {
      case Failure(:final message, :final statusCode):
        setState(() {
          _loading = false;
          _notFound = statusCode == 404;
          _error = message;
        });
        return;
      case Success(:final data):
        _cart ??= StoreCart.of(data.id)..addListener(_cartChanged);
        setState(() {
          _store = data;
          _storeId = data.id;
          _loading = false;
          _following = data.viewerFollowing;
          _followerCount = data.followerCount;
          if (_initialCategory != null) {
            _category = _initialCategory;
            _initialCategory = null;
          }
        });
        if (_openDetails) {
          _openDetails = false;
          // After this frame, so the store's home is under the details.
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (mounted) {
              showStoreDetails(context, data, animateBackground: widget.animateBackground,
                  repository: _repo);
            }
          });
        }
    }
    final toImport = _importCart;
    if (toImport != null) {
      _importCart = null;
      await _fillCart(toImport);
      if (mounted && _store != null) _openCart(_store!);
    }
    await Future.wait([_loadCategories(), _loadFeatured(), _checkOwnerAndCountVisit()]);
  }

  /// Puts a cart link's products in this store's cart, reading each one
  /// again: the link says which and how many, never the price, and only
  /// this store's products that are still for sale go in.
  Future<void> _fillCart(Map<String, int> items) async {
    final cart = _cart;
    final storeId = _storeId;
    if (cart == null || storeId == null) return;
    await cart.load();
    final results = await Future.wait(items.keys.map(_repo.getListing));
    for (final result in results) {
      if (result case Success(:final data)) {
        if (data.storeId != storeId || data.status != 'active' || data.listingType == 'auction') {
          continue;
        }
        final item = CartItem.fromListing(data);
        final wanted = items[data.id] ?? 1;
        for (var have = cart.quantityOf(data.id); have < wanted; have++) {
          if (!cart.add(item)) break;
        }
      }
    }
  }

  Future<void> _loadCategories() async {
    final id = _storeId;
    if (id == null) return;
    final result = await _repo.getStoreCategories(id);
    if (!mounted) return;
    if (result case Success(:final data)) {
      // Online stores never browse by Property, Automobiles, Land, Services
      // or Other - the backend already filters goods rails, this keeps older
      // backends and cached rows consistent on the client too.
      final visible = data
          .where((c) => StoreCategories.isOnlineListingCategory(c.name))
          .toList(growable: false);
      setState(() {
        _categories = visible;
        if (_category != null && !visible.any((c) => c.name == _category)) _category = null;
      });
    }
  }

  /// The Featured rail's products: the catalogue's own first page,
  /// unfiltered, keeping the featured ones. The backend's featured
  /// sort puts them first, so one page is the whole rail. A paused
  /// store has no catalogue showing, so the rail never reads either.
  Future<void> _loadFeatured() async {
    final id = _storeId;
    if (id == null) return;
    if (!(_store?.isActive ?? false)) return;
    final result = await _repo.getStoreListings(id, limit: 20);
    if (!mounted) return;
    if (result case Success(:final data)) {
      setState(() => _featured =
          data.where((l) => l.isFeatured).take(8).toList(growable: false));
    }
    // A failed rail read stays hidden: the rail is the catalogue's
    // highlight, and the catalogue's own retry is the one that matters.
  }

  Future<void> _checkOwnerAndCountVisit() async {
    final id = _storeId!;
    var isOwner = false;
    if (ApiService.currentUserId != null) {
      final mine = await _repo.getMyStore();
      if (!mounted) return;
      isOwner = mine.fold(onSuccess: (s) => s?.id == id, onFailure: (_, __) => false);
      if (isOwner) setState(() => _isOwner = true);
    }
    // The owner looking at their own store isn't a visit (the backend
    // checks too).
    if (!isOwner) _repo.recordVisit(id, via: _via ?? 'direct');
  }

  Future<void> _refresh() async {
    final id = _storeId;
    if (id == null) return _load();
    final result = await _repo.getStore(id);
    if (!mounted) return;
    if (result case Success(:final data)) {
      setState(() {
        _store = data;
        _following = data.viewerFollowing;
        _followerCount = data.followerCount;
      });
    }
    await Future.wait([_loadCategories(), _loadFeatured(), _grid.refresh()]);
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 400), () {
      if (!mounted || value.trim() == _search) return;
      setState(() => _search = value.trim());
    });
  }

  void _resetFilters() => setState(() {
        _sort = StoreSort.featured;
        _condition = null;
        _price = null;
      });

  Future<void> _share(Store store) async {
    final outcome = await (widget.share ?? StoreShare()).share(store, ShareDestination.more);
    if (!mounted || outcome == ShareOutcome.shared) return;
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Store link copied')));
  }

  void _details(Store store) =>
      showStoreDetails(context, store, animateBackground: widget.animateBackground,
          repository: _repo);

  void _openCart(Store store) => openStoreCart(context,
      storeId: store.id, storeName: store.name, animateBackground: widget.animateBackground);

  /// The dock's Shop tab: the catalogue, from the top. The shop screen is
  /// already the shop, so it scrolls back up instead of opening a screen.
  void _shopTop() {
    if (_scrollCtrl.hasClients) {
      _scrollCtrl.animateTo(0,
          duration: BrokaMotion.quick, curve: Curves.easeOutCubic);
    }
  }

  /// Message the store: straight into the store-general chat with the
  /// owner, no Zeno and no product in between. The thread is keyed by the
  /// store itself, so it stays in the Inbox whatever happens to any one
  /// listing - and a store with nothing live can still be talked to.
  Future<void> _messageStore(Store store) async {
    if (!await requireAuth(context, reason: 'to message this store')) return;
    if (!mounted) return;
    Navigator.pushNamed(context, '/direct-chat', arguments: {
      'storeId': store.id,
      'storeName': store.name,
      if (store.logoSource != null) 'storeLogo': store.logoSource,
      'role': 'buyer',
    });
  }

  /// Follows the store, or takes the follow back. Shown at once; put
  /// back, with a word, if the server says no.
  Future<void> _toggleFollow(Store store) async {
    if (_followBusy) return;
    if (!await requireAuth(context, reason: 'to follow stores')) return;
    if (!mounted) return;
    final next = !_following;
    setState(() {
      _following = next;
      _followerCount += next ? 1 : -1;
      _followBusy = true;
    });
    final result =
        next ? await _repo.followStore(store.id) : await _repo.unfollowStore(store.id);
    if (!mounted) return;
    setState(() => _followBusy = false);
    switch (result) {
      case Success(:final data):
        setState(() {
          _following = data.following;
          _followerCount = data.followerCount;
        });
      case Failure(:final message):
        setState(() {
          _following = !next;
          _followerCount += next ? -1 : 1;
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  /// The web storefront's quick filter pills: every top-level category the
  /// store sells, from its own record and its catalogue, once each. The
  /// store's record keeps the pills there when the catalogue is still empty.
  List<String> get _filterCategories {
    final seen = <String>{};
    final out = <String>[];
    for (final raw in [
      ...?_store?.categories,
      ..._categories.map((c) => c.name),
    ]) {
      final trimmed = raw.trim();
      final lower = trimmed.toLowerCase();
      if (trimmed.isEmpty || !seen.add(lower)) continue;
      out.add(trimmed);
    }
    return out;
  }

  /// The category banner slides, best first: the store's selling categories,
  /// then the listing categories its catalogue has. Same sources and order as
  /// the web shop's buildStoreHeroSlides.
  List<StoreHeroSlide> get _heroSlides {
    final store = _store;
    if (store == null) return const [];
    return StoreHeroBanners.slides(
      primary: store.category,
      selling: store.categories,
      listing: _categories.map((c) => c.name),
      fallbackLabel: store.name,
    );
  }

  /// A quick filter pill: a top-level category, or null for All.
  void _selectFilterCategory(String? name) => setState(() => _category = name);

  /// The catalogue heading scrolls into view: what "See all" does after
  /// clearing a shelf.
  final _catalogueKey = GlobalKey();

  void _seeAll() {
    setState(() => _category = null);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final target = _catalogueKey.currentContext;
      if (target != null) Scrollable.ensureVisible(target, duration: BrokaMotion.quick);
    });
  }

  Future<List<dynamic>> _fetchPage(int page) async {
    final result = await _repo.getStoreListings(
      _storeId!,
      limit: 20,
      offset: page * 20,
      search: _search,
      category: _category,
      sort: _sort,
      condition: _condition,
      price: _price,
    );
    return switch (result) {
      Success(:final data) => data,
      // Thrown so the grid shows its retry state, not "no products".
      Failure(:final message) => throw Exception(message),
    };
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    final cart = _cart;
    // The floating dock steps out of the way while the keyboard is up (the
    // shop's search box), so it never rides over what the buyer is typing.
    final keyboardUp = MediaQuery.viewInsetsOf(context).bottom > 0;
    final showDock = store != null && cart != null && !keyboardUp;
    final cartBarShown = store != null && cart != null && store.isActive && !cart.isEmpty;
    // Room under the last card for the dock (and the cart bar over it): the
    // body runs behind both (extendBody).
    final bottomSpace = 32.0 + (showDock ? 84.0 : 0.0) + (cartBarShown ? 68.0 : 0.0);
    Widget body;
    if (_loading) {
      body = const Center(child: CircularProgressIndicator(color: BrokaColors.gold));
    } else if (store == null || cart == null) {
      body = _ErrorState(
        notFound: _notFound,
        message: _error,
        onRetry: _notFound ? null : _load,
      );
    } else {
      final filtered = _search.isNotEmpty || _filtersActive;
      final featured = _featured;
      final showFeatured =
          _unfiltered && featured != null && featured.isNotEmpty;
      body = RefreshIndicator(
        color: BrokaColors.gold,
        backgroundColor: BrokaColors.bgCard,
        onRefresh: _refresh,
        child: CustomScrollView(controller: _scrollCtrl, slivers: [
          StoreTopBar(
            store: store,
            showFollow: true,
            isOwner: _isOwner,
            following: _following,
            followBusy: _followBusy,
            followerCount: _followerCount,
            onShare: () => _share(store),
            onDetails: () => _details(store),
            onFollow: () => _toggleFollow(store),
          ),
          // The web shop page's order: search, then the category banner
          // carousel at the top of the shop, then the category pills and
          // the catalogue. No store identity card sits above the shop, and
          // the shop's own photo is not here - it lives in Store details.
          if (store.isActive) ...[
            SliverToBoxAdapter(child: _searchRow(store)),
            if (_filtersOpen) SliverToBoxAdapter(child: _filterPanel()),
            if (_heroSlides.isNotEmpty)
              SliverToBoxAdapter(child: StoreHeroCarousel(slides: _heroSlides)),
            if (_filterCategories.length > 1)
              SliverToBoxAdapter(child: _CategoryFilterBar(
                categories: _filterCategories,
                selectedCategory: _category,
                onSelect: _selectFilterCategory,
              )),
            if (showFeatured)
              SliverToBoxAdapter(child: _FeaturedRail(
                featured: featured,
                cart: cart,
                isOwner: _isOwner,
                listings: _listings,
                onOpen: (id) => Navigator.of(context).pushNamed('/product',
                    arguments: {'listingId': id}),
                onAddBlocked: () => ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text(
                        'This is your own store - buyers add to cart here.'))),
                onSeeAll: _seeAll,
              )),
            SliverToBoxAdapter(child: _CatalogueHeading(
              key: _catalogueKey,
              title: _category ?? 'All products',
              count: filtered
                  ? null
                  : _category == null
                      ? store.listingCount
                      : _categories.where((c) => c.name == _category).firstOrNull?.count,
              sort: _sort,
            )),
            ProductGridView(
              key: ValueKey('${_category ?? ''}|$_search|'
                  '${_sort.value}|${_condition ?? ''}|${_price?.name ?? ''}'),
              sliver: true,
              controller: _grid,
              // A phone shows two across however many products there are:
              // a store with one product shows it as the half-row tile
              // Home gives every listing, not a card as wide as the
              // screen. Only a wide screen, with nothing narrowing the
              // catalogue, adds columns. Other screens keep the fixed
              // two-column marketplace grid.
              adaptToItemCount: _unfiltered,
              fetchPage: _fetchPage,
              // The same 12dp sides as Home's feed: a store's shelf shows
              // the same tile as the marketplace.
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 12),
              itemTextBlock: StoreProductCard.textBlock,
              itemImageShare: StoreProductCard.imageShare,
              itemBuilder: (_, item) => StoreProductCard(
                listing: item as BrokaListing,
                cart: cart,
                showSave: !_isOwner,
                listings: _listings,
                onTap: () => Navigator.of(context).pushNamed('/product',
                    arguments: {'listingId': item.id}),
                onAddBlocked: _isOwner
                    ? () => ScaffoldMessenger.of(context).showSnackBar(const SnackBar(
                        content: Text('This is your own store - buyers add to cart here.')))
                    : null,
              ),
              emptyStateBuilder: (_) => _EmptyCatalogue(
                filtered: filtered || _category != null,
                onMessageStore: store.isActive && !_isOwner
                    ? () => _messageStore(store)
                    : null,
              ),
            ),
          ] else
            const SliverToBoxAdapter(child: _PausedNotice()),
          const SliverToBoxAdapter(child: StorePoweredFooter()),
          SliverToBoxAdapter(child: SizedBox(height: bottomSpace)),
        ]),
      );
    }

    return Scaffold(
      backgroundColor: BrokaColors.bg,
      // The shop scrolls behind the floating dock and the cart bar.
      extendBody: showDock,
      body: ConstellationBackground(
        animate: widget.animateBackground,
        // Full-strength constellation, matching the chat screen: the old
        // 0.35 wash looked like a flat dull background on a store page.
        intensity: 1.0,
        child: store == null
            ? SafeArea(child: Stack(children: [
                body,
                Positioned(
                  top: 4, left: 4,
                  child: IconButton(
                    tooltip: 'Back',
                    icon: const Icon(Icons.arrow_back_rounded, color: BrokaColors.textMid),
                    onPressed: () => Navigator.of(context).maybePop(),
                  ),
                ),
              ]))
            : body,
      ),
      bottomNavigationBar: showDock
          ? Column(mainAxisSize: MainAxisSize.min, children: [
              if (cartBarShown)
                _CartBar(cart: cart, onOpen: () => _openCart(store)),
              StoreBottomNav(
                selected: StoreDockTab.shop,
                cartCount: cart.count,
                onHome: () => _details(store),
                onShop: _shopTop,
                onMessages: store.isActive && !_isOwner
                    ? () => _messageStore(store)
                    : null,
                onCart: store.isActive ? () => _openCart(store) : null,
              ),
            ])
          : null,
    );
  }

  /// The search box every other screen with one inside it uses
  /// (widgets/broka_search_field.dart), searching this store only, and the
  /// filter button beside it at the same height.
  ///
  /// This was the last copy of Home's old 44px header pill - 14px typed text
  /// under a 12.5px dim hint, small enough that people couldn't read back
  /// what they had typed (the reason the Zones, Traders and Stores moved to
  /// the shared field), with its own colours.
  Widget _searchRow(Store store) {
    final height = BrokaSearchField.heightFor(context, compact: true);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
      child: Row(children: [
        Expanded(
          child: BrokaSearchField(
            fieldKey: const Key('store-search'),
            compact: true,
            controller: _searchCtrl,
            hintText: 'Search ${store.name}',
            onChanged: _onSearchChanged,
            onSubmitted: (v) {
              _searchDebounce?.cancel();
              setState(() => _search = v.trim());
            },
            onCleared: () {
              _searchDebounce?.cancel();
              setState(() => _search = '');
            },
          ),
        ),
        const SizedBox(width: 10),
        Semantics(
          button: true,
          label: 'Filters',
          child: GestureDetector(
            key: const Key('store-filter'),
            onTap: () => setState(() => _filtersOpen = !_filtersOpen),
            behavior: HitTestBehavior.opaque,
            child: AnimatedContainer(
              duration: const Duration(milliseconds: 160),
              width: height,
              height: height,
              decoration: BoxDecoration(
                color: _filtersOpen || _filtersActive
                    ? const Color(0xFF1E1646)
                    : const Color(0xE60B1124),
                borderRadius: BorderRadius.circular(height / 2),
                // Futuristic glass orb: violet rim and halo at rest so it
                // belongs to the constellation rather than a grey circle.
                border: Border.all(
                  color: _filtersOpen || _filtersActive
                      ? _accent
                      : const Color(0x778B5CF6),
                  width: 1.2,
                ),
                boxShadow: [
                  BoxShadow(
                    color: const Color(0xFF8B5CF6).withOpacity(
                        _filtersOpen || _filtersActive ? 0.42 : 0.24),
                    blurRadius: 18,
                  ),
                ],
              ),
              child: Stack(clipBehavior: Clip.none, children: [
                Center(
                  child: Icon(Icons.tune_rounded,
                      color: _filtersOpen || _filtersActive ? Colors.white : _accent,
                      size: 22),
                ),
                if (_filtersActive)
                  Positioned(
                    top: 10,
                    right: 10,
                    child: Container(
                      key: const Key('store-filters-active-dot'),
                      width: 8,
                      height: 8,
                      decoration: const BoxDecoration(
                          color: BrokaColors.gold, shape: BoxShape.circle),
                    ),
                  ),
              ]),
            ),
          ),
        ),
      ]),
    );
  }

  /// Home's filter panel, for one store: sort, condition and a price band.
  Widget _filterPanel() {
    Widget label(IconData icon, Color color, String text) => Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Row(children: [
            Icon(icon, color: color, size: 14),
            const SizedBox(width: 6),
            Text(text, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12,
                fontWeight: FontWeight.w600)),
          ]),
        );
    return Container(
      key: const Key('store-filter-panel'),
      margin: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      padding: const EdgeInsets.fromLTRB(14, 12, 14, 8),
      decoration: BoxDecoration(
        color: BrokaColors.bgMid.withOpacity(0.96),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: BrokaColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        label(Icons.sort_rounded, BrokaColors.neonBlue, 'Sort'),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final s in StoreSort.values)
            _FilterChip(
              key: Key('filter-sort-${s.value}'),
              label: s.label,
              selected: _sort == s,
              onTap: () => setState(() => _sort = s),
            ),
        ]),
        const SizedBox(height: 12),
        label(Icons.tune_rounded, BrokaColors.gold, 'Condition'),
        Wrap(spacing: 6, runSpacing: 6, children: [
          for (final (value, text) in const [
            (null, 'Any'), ('new', 'New'), ('used', 'Used'), ('refurbished', 'Refurbished'),
          ])
            _FilterChip(
              key: Key('filter-condition-${value ?? 'any'}'),
              label: text,
              selected: _condition == value,
              onTap: () => setState(() => _condition = value),
            ),
        ]),
        const SizedBox(height: 12),
        label(Icons.payments_outlined, BrokaColors.neonGreen, 'Price (KES)'),
        Wrap(spacing: 6, runSpacing: 6, children: [
          _FilterChip(
            key: const Key('filter-price-any'),
            label: 'Any price',
            selected: _price == null,
            onTap: () => setState(() => _price = null),
          ),
          for (final band in StorePriceBand.values)
            _FilterChip(
              key: Key('filter-price-${band.name}'),
              label: band.label,
              selected: _price == band,
              onTap: () => setState(() => _price = band),
            ),
        ]),
        Align(
          alignment: Alignment.centerRight,
          child: TextButton.icon(
            onPressed: _filtersActive ? _resetFilters : null,
            icon: const Icon(Icons.restart_alt_rounded, size: 16),
            style: TextButton.styleFrom(foregroundColor: BrokaColors.gold),
            label: const Text('Reset filters',
                style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
          ),
        ),
      ]),
    );
  }
}

// ── Header ───────────────────────────────────────────────────────────────────

// BrokaColors.gold is under 4:1 on the dark background; this lighter
// violet reads at 7:1.
const _accent = Color(0xFFB69CFF);

/// A paused store's notice, where its catalogue would be: the shop is
/// taking a break and offers nothing to buy until it returns.
class _PausedNotice extends StatelessWidget {
  const _PausedNotice();

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
        child: Container(
          key: const Key('store-paused-banner'),
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: BrokaColors.warning.withOpacity(0.1),
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: BrokaColors.warning.withOpacity(0.4)),
          ),
          child: const Row(children: [
            Icon(Icons.pause_circle_outline_rounded, color: BrokaColors.warning),
            SizedBox(width: 10),
            Expanded(child: Text(
                'This store is taking a break. Its products will be back soon.',
                style: TextStyle(color: BrokaColors.textHigh, fontSize: 13))),
          ]),
        ),
      );
}

class _FilterChip extends StatelessWidget {
  const _FilterChip({super.key, required this.label, required this.selected, required this.onTap});
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
            decoration: BoxDecoration(
              color: selected ? BrokaColors.gold.withOpacity(0.18) : BrokaColors.bgCard,
              borderRadius: BorderRadius.circular(14),
              border: Border.all(color: selected ? BrokaColors.gold : BrokaColors.border),
            ),
            child: Text(label, style: TextStyle(
                color: selected ? _accent : BrokaColors.textMid,
                fontSize: 12, fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
          ),
        ),
      );
}

/// "All products · 12" over the grid, and the order they're in.
class _CatalogueHeading extends StatelessWidget {
  const _CatalogueHeading(
      {super.key, required this.title, required this.count, required this.sort});
  final String title;

  /// Null when a search or filter makes the total unknown.
  final int? count;
  final StoreSort sort;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
        child: Row(children: [
          Container(
            width: 3.5, height: 19,
            decoration: BoxDecoration(
              borderRadius: BorderRadius.circular(99),
              gradient: const LinearGradient(
                begin: Alignment.topCenter, end: Alignment.bottomCenter,
                colors: [Color(0xFFA78BFA), Color(0xFF22D3EE)],
              ),
              boxShadow: const [BoxShadow(color: Color(0x668B5CF6), blurRadius: 8)],
            ),
          ),
          const SizedBox(width: 10),
          Flexible(
            child: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 17,
                    fontWeight: FontWeight.w800)),
          ),
          if (count != null) ...[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 2),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  colors: [Color(0x557C3AED), Color(0x5522D3EE)],
                ),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: const Color(0x668B5CF6)),
              ),
              child: Text('$count', style: const TextStyle(color: Color(0xFFD8CCFF),
                  fontSize: 12, fontWeight: FontWeight.w800)),
            ),
          ],
          const Spacer(),
          if (sort != StoreSort.featured)
            Text(sort.label, style: const TextStyle(color: BrokaColors.textMid, fontSize: 12)),
        ]),
      );
}

/// Once something is in the cart: how many, the total, and View cart -
/// always on screen while shopping, as a shop's cart bar is.
class _CartBar extends StatelessWidget {
  const _CartBar({required this.cart, required this.onOpen});
  final StoreCart cart;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) => Padding(
        // No bottom safe area of its own: it sits over the dock, which
        // already clears the gesture bar.
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 2),
        child: Material(
            key: const Key('store-cart-bar'),
            color: Colors.transparent,
            child: InkWell(
              onTap: onOpen,
              borderRadius: BorderRadius.circular(18),
              child: Ink(
                padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
                decoration: BoxDecoration(
                  gradient: BrokaColors.cardGradient,
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: BrokaColors.gold.withOpacity(0.6)),
                  boxShadow: [BoxShadow(color: BrokaColors.gold.withOpacity(0.3), blurRadius: 18)],
                ),
                child: Row(children: [
                  Badge(
                    backgroundColor: BrokaColors.neonBlue,
                    label: Text('${cart.count}', style: const TextStyle(color: Colors.white)),
                    child: const Icon(Icons.shopping_cart_rounded, color: Colors.white),
                  ),
                  const SizedBox(width: 14),
                  Expanded(
                    child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min, children: [
                      Text('${cart.count} item${cart.count == 1 ? '' : 's'} in your cart',
                          maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5)),
                      FittedBox(
                        fit: BoxFit.scaleDown,
                        alignment: Alignment.centerLeft,
                        child: Text(formatKes(cart.subtotal), style: const TextStyle(
                            color: Colors.white, fontSize: 16, fontWeight: FontWeight.w900)),
                      ),
                    ]),
                  ),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      gradient: const LinearGradient(
                          colors: [BrokaColors.gold, BrokaColors.neonBlue]),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: const Row(mainAxisSize: MainAxisSize.min, children: [
                      Text('View cart', style: TextStyle(color: Colors.white,
                          fontWeight: FontWeight.w800, fontSize: 13.5)),
                      Icon(Icons.chevron_right_rounded, color: Colors.white, size: 18),
                    ]),
                  ),
                ]),
              ),
            ),
          ),
        );
}

// ── Category pills ───────────────────────────────────────────────────────────

/// The web storefront's quick category filter row: All plus each top-level
/// category the store sells, as pills in one horizontally scrolling line.
/// A plain wrapping row would hide the last categories or push the
/// catalogue down; the rail keeps every pill one swipe away.
class _CategoryFilterBar extends StatelessWidget {
  const _CategoryFilterBar({
    required this.categories,
    required this.selectedCategory,
    required this.onSelect,
  });

  final List<String> categories;
  final String? selectedCategory;
  final ValueChanged<String?> onSelect;

  @override
  Widget build(BuildContext context) => SizedBox(
        key: const Key('store-category-filters'),
        height: 52,
        child: ListView.separated(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(16, 7, 16, 9),
          itemCount: categories.length + 1,
          separatorBuilder: (_, __) => const SizedBox(width: 8),
          itemBuilder: (_, i) => i == 0
              ? _CategoryFilterPill(
                  pillKey: const Key('store-category-filter-all'),
                  label: 'All',
                  selected: selectedCategory == null,
                  onTap: () => onSelect(null),
                )
              : _CategoryFilterPill(
                  pillKey: Key('store-category-filter-${categories[i - 1]}'),
                  label: categories[i - 1],
                  selected: selectedCategory?.toLowerCase() ==
                      categories[i - 1].toLowerCase(),
                  onTap: () => onSelect(categories[i - 1]),
                ),
        ),
      );
}

class _CategoryFilterPill extends StatelessWidget {
  const _CategoryFilterPill({
    required this.pillKey,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final Key pillKey;
  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        selected: selected,
        label: label,
        child: GestureDetector(
          key: pillKey,
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: AnimatedContainer(
            duration: const Duration(milliseconds: 160),
            height: 36,
            padding: const EdgeInsets.symmetric(horizontal: 15),
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: selected ? null : const Color(0xD910152A),
              gradient: selected
                  ? const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [Color(0xFF7C3AED), Color(0xFF5B5BF0), Color(0xFF2563EB)],
                    )
                  : null,
              borderRadius: BorderRadius.circular(999),
              border: Border.all(
                color: selected
                    ? const Color(0xFFA5B4FC).withOpacity(0.7)
                    : const Color(0x3D8B5CF6),
              ),
              boxShadow: selected
                  ? [BoxShadow(
                      color: const Color(0xFF7C3AED).withOpacity(0.45),
                      blurRadius: 18, offset: const Offset(0, 4))]
                  : null,
            ),
            child: Text(
              label,
              maxLines: 1,
              style: TextStyle(
                color: selected ? Colors.white : const Color(0xFFC4B5FD),
                fontSize: 13,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ),
      );
}

// ── States ───────────────────────────────────────────────────────────────────

/// Featured Products: the store's featured products as shop cards in a
/// sideways rail - the same cards the catalogue uses, with their save
/// hearts, stock and Add to cart, so anything done here shows there.
/// Only while nothing narrows the catalogue; See all drops to it.
class _FeaturedRail extends StatelessWidget {
  const _FeaturedRail({
    required this.featured,
    required this.cart,
    required this.isOwner,
    required this.listings,
    required this.onOpen,
    required this.onAddBlocked,
    required this.onSeeAll,
  });

  final List<BrokaListing> featured;
  final StoreCart cart;
  final bool isOwner;
  final ListingsRepository listings;
  final ValueChanged<String> onOpen;
  final VoidCallback onAddBlocked;
  final VoidCallback onSeeAll;

  @override
  Widget build(BuildContext context) {
    // A card is as wide as a catalogue column is narrow: the rail shows
    // one and a peek of the next, inviting the sideways scroll.
    final width = math.min(MediaQuery.sizeOf(context).width * 0.52, 240.0);
    // The photo over the card's text block, as the catalogue sizes it.
    final height =
        width * StoreProductCard.imageShare + StoreProductCard.textBlock + 8;
    return Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 8, 8),
        child: Row(children: [
          const Expanded(
            child: Text('🔥 Featured Products',
                style: TextStyle(color: BrokaColors.textHigh, fontSize: 17,
                    fontWeight: FontWeight.w800)),
          ),
          TextButton(
            key: const Key('store-featured-see-all'),
            onPressed: onSeeAll,
            style: TextButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                minimumSize: const Size(0, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap),
            child: const Row(mainAxisSize: MainAxisSize.min, children: [
              Text('See all', style: TextStyle(color: _accent, fontSize: 13,
                  fontWeight: FontWeight.w700)),
              Icon(Icons.arrow_forward_rounded, color: _accent, size: 16),
            ]),
          ),
        ]),
      ),
      SizedBox(
        height: height,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
          itemCount: featured.length,
          itemBuilder: (_, i) {
            final listing = featured[i];
            return SizedBox(
              width: width,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                child: StoreProductCard(
                  listing: listing,
                  cart: cart,
                  showSave: !isOwner,
                  listings: listings,
                  onTap: () => onOpen(listing.id),
                  onAddBlocked: isOwner ? onAddBlocked : null,
                ),
              ),
            );
          },
        ),
      ),
    ]);
  }
}

/// Empty shelf state: a lit glass card over the constellation instead of a
/// dim icon floating in a black void. An unfiltered empty shop also gets a
/// direct "Message store" action so the buyer isn't left at a dead end.
class _EmptyCatalogue extends StatelessWidget {
  const _EmptyCatalogue({required this.filtered, this.onMessageStore});
  final bool filtered;
  final VoidCallback? onMessageStore;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 24),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: Container(
              key: const Key('store-empty-catalogue'),
              padding: const EdgeInsets.fromLTRB(22, 28, 22, 26),
              decoration: BoxDecoration(
                gradient: const LinearGradient(
                  begin: Alignment.topLeft, end: Alignment.bottomRight,
                  colors: [Color(0xE61B123D), Color(0xE60B1630)],
                ),
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: const Color(0x738B5CF6), width: 1.2),
                boxShadow: const [
                  BoxShadow(color: Color(0x4D8B5CF6), blurRadius: 36, spreadRadius: -4),
                  BoxShadow(color: Color(0x3322D3EE), blurRadius: 24, spreadRadius: -8),
                ],
              ),
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Container(
                  width: 80, height: 80,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    gradient: const RadialGradient(colors: [
                      Color(0x558B5CF6), Color(0x3322D3EE), Color(0x1110152A),
                    ]),
                    border: Border.all(color: const Color(0x8CA78BFA), width: 1.4),
                    boxShadow: const [
                      BoxShadow(color: Color(0x668B5CF6), blurRadius: 28),
                    ],
                  ),
                  child: Icon(
                    filtered ? Icons.search_off_rounded : Icons.inventory_2_outlined,
                    color: const Color(0xFFD8CCFF), size: 34,
                  ),
                ),
                const SizedBox(height: 20),
                Text(filtered ? 'No products match' : 'Nothing listed yet',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 18,
                        fontWeight: FontWeight.w800, letterSpacing: -0.2)),
                const SizedBox(height: 8),
                Text(filtered
                    ? 'Try another search or category.'
                    : 'Check back soon - this store is just getting started.',
                    textAlign: TextAlign.center,
                    style: const TextStyle(color: Color(0xFFB4C0DE), fontSize: 13.5,
                        height: 1.5)),
                if (!filtered && onMessageStore != null) ...[
                  const SizedBox(height: 22),
                  Material(
                    color: Colors.transparent,
                    child: InkWell(
                      key: const Key('store-empty-message'),
                      onTap: onMessageStore,
                      borderRadius: BorderRadius.circular(999),
                      child: Ink(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 22, vertical: 12),
                        decoration: BoxDecoration(
                          gradient: const LinearGradient(colors: [
                            Color(0xFF7C3AED), Color(0xFF2563EB), Color(0xFF0891B2),
                          ]),
                          borderRadius: BorderRadius.circular(999),
                          boxShadow: const [BoxShadow(
                            color: Color(0x667C3AED), blurRadius: 20,
                            offset: Offset(0, 6),
                          )],
                        ),
                        child: const Row(mainAxisSize: MainAxisSize.min, children: [
                          Icon(Icons.chat_bubble_outline_rounded,
                              size: 16, color: Colors.white),
                          SizedBox(width: 8),
                          Text('Message store', style: TextStyle(
                            color: Colors.white, fontSize: 13.5,
                            fontWeight: FontWeight.w700,
                          )),
                        ]),
                      ),
                    ),
                  ),
                ],
              ]),
            ),
          ),
        ),
      );
}

class _ErrorState extends StatelessWidget {
  const _ErrorState({required this.notFound, this.message, this.onRetry});
  final bool notFound;
  final String? message;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Icon(notFound ? Icons.storefront_outlined : Icons.cloud_off_rounded,
                color: BrokaColors.textMid, size: 44),
            const SizedBox(height: 12),
            Text(notFound ? 'Store not found' : "Couldn't open this store",
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 17,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            Text(notFound
                ? 'The link may be mistyped, or the store has closed.'
                : (message ?? 'Check your connection and try again.'),
                textAlign: TextAlign.center,
                style: const TextStyle(color: BrokaColors.textMid)),
            if (onRetry != null) ...[
              const SizedBox(height: 16),
              FilledButton(
                onPressed: onRetry,
                style: FilledButton.styleFrom(backgroundColor: BrokaColors.gold),
                child: const Text('Try again'),
              ),
            ],
          ]),
        ),
      );
}
