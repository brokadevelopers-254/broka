part of 'my_store_screen.dart';

// ── Products ─────────────────────────────────────────────────────────────────
//
// The store's inventory: every product, whatever its state (live, hidden
// until its fee is paid, in a deal, sold, archived). A card leads with the
// photo, the name and the price, then says where the product stands for a
// buyer - its state, its stock when the store takes orders, how it is
// paid for - and what the server's own checks found missing. Tapping a
// card opens what can be done with it; "Select" archives several at once.

enum _ProductAction { pay, price, stock, improve, share, insights, view, remove }

class _ProductsTab extends StatefulWidget {
  const _ProductsTab({
    required this.store,
    required this.repo,
    required this.listings,
    required this.share,
    required this.filter,
    required this.onProductsChanged,
  });
  final Store store;
  final StoresRepository repo;
  final ListingsRepository listings;
  final StoreShare? share;

  /// The state shown (null: all). The filter chips set it, and so does the
  /// Overview's "needs you" list.
  final ValueNotifier<StoreProductState?> filter;

  /// A product was added, paid for, moved in or taken out.
  final Future<void> Function() onProductsChanged;

  @override
  State<_ProductsTab> createState() => _ProductsTabState();
}

class _ProductsTabState extends State<_ProductsTab> {
  static const _pageSize = 20;
  final List<StoreProduct> _items = [];
  StoreProductCounts? _counts;
  bool _loading = false;
  bool _hasMore = true;
  String? _error;
  String _search = '';
  Timer? _searchDebounce;
  final _searchCtrl = TextEditingController();

  /// "newest" (default), oldest, name, price_low, price_high. The server
  /// orders; the app never re-sorts a page and pretends it's the catalogue.
  static const _defaultSort = 'newest';
  String _sort = _defaultSort;

  /// The category filter, or null for the whole catalogue.
  String? _category;

  /// What the store sells in, biggest first - the same strings the public
  /// storefront's chips use.
  List<StoreCategoryCount> _categories = const [];

  /// Multi-select for archiving. Only archiving is offered in bulk: paying
  /// listing fees one prompt at a time is not a thing one tap can do.
  bool _selecting = false;
  final Set<String> _selected = {};

  // Bumped whenever the filter or the search changes, so a page that
  // arrives for the old one is dropped instead of mixed into the new list.
  int _generation = 0;

  StoreProductState? get _state => widget.filter.value;

  static const _sorts = <String, String>{
    'newest': 'Newest first',
    'oldest': 'Oldest first',
    'name': 'Name A-Z',
    'price_low': 'Price: low to high',
    'price_high': 'Price: high to low',
  };


  @override
  void initState() {
    super.initState();
    widget.filter.addListener(_reload);
    _loadCategories();
    unawaited(_openFirstPage());
  }

  /// The first page as last fetched on this phone, shown at once; fetched
  /// again only when it is old. Opening the tab used to cost a page of
  /// products every time.
  Future<void> _openFirstPage() async {
    final generation = _generation;
    final saved = await widget.repo.savedOwnerProducts(widget.store.id,
        state: _state, category: _category, sort: _sort, limit: _pageSize);
    if (!mounted || generation != _generation || _items.isNotEmpty) return;
    if (saved == null) return _loadMore();
    setState(() {
      _items.addAll(saved.page.items);
      _hasMore = saved.page.items.length == _pageSize;
      _counts = saved.page.counts;
    });
    if (saved.fresh) return;
    // Refresh the first page in place: the same request a pull makes,
    // without blanking what is shown while it travels.
    final result = await widget.repo.getOwnerProducts(widget.store.id,
        state: _state, category: _category, sort: _sort, limit: _pageSize);
    if (!mounted || generation != _generation) return;
    if (result case Success(:final data)) {
      setState(() {
        _items
          ..clear()
          ..addAll(data.items);
        _hasMore = data.items.length == _pageSize;
        _counts = data.counts;
      });
    }
  }

  Future<void> _loadCategories() async {
    final result = await widget.repo.getStoreCategories(widget.store.id);
    if (!mounted) return;
    if (result case Success(:final data)) setState(() => _categories = data);
  }

  @override
  void didUpdateWidget(_ProductsTab old) {
    super.didUpdateWidget(old);
    if (old.filter != widget.filter) {
      old.filter.removeListener(_reload);
      widget.filter.addListener(_reload);
    }
  }

  @override
  void dispose() {
    widget.filter.removeListener(_reload);
    _searchDebounce?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _reload() async {
    _generation++;
    setState(() {
      _items.clear();
      _hasMore = true;
      _loading = false;
      _error = null;
    });
    await _loadMore();
  }

  Future<void> _loadMore() async {
    if (_loading || !_hasMore) return;
    final generation = _generation;
    setState(() { _loading = true; _error = null; });
    // Every product in the store, whatever its state. The public catalogue
    // (GET /listings?store_id=) showed only live ones, so a product left
    // the owner's list the moment it went into a deal, sold, or waited for
    // its listing fee.
    final result = await widget.repo.getOwnerProducts(widget.store.id,
        state: _state, search: _search, category: _category, sort: _sort,
        limit: _pageSize, offset: _items.length);
    if (!mounted || generation != _generation) return;
    setState(() {
      _loading = false;
      switch (result) {
        case Success(:final data):
          final seen = _items.map((p) => p.id).toSet();
          _items.addAll(data.items.where((p) => !seen.contains(p.id)));
          _hasMore = data.items.length == _pageSize;
          _counts = data.counts;
        case Failure(:final message):
          _error = message;
      }
    });
  }

  void _onSearchChanged(String value) {
    _searchDebounce?.cancel();
    _searchDebounce = Timer(const Duration(milliseconds: 400), () => _setSearch(value));
  }

  void _setSearch(String value) {
    _searchDebounce?.cancel();
    if (!mounted || value.trim() == _search) return;
    _search = value.trim();
    _reload();
  }

  /// After a change to the store's products: this list, and the store
  /// (its product count) with the Overview's numbers.
  Future<void> _changed() => Future.wait([_reload(), widget.onProductsChanged()]);

  Future<void> _addNew() async {
    await Navigator.of(context).push(MaterialPageRoute(
        builder: (_) => SellPhotosScreen(presetStoreId: widget.store.id)));
    if (mounted) await _changed();
  }

  Future<void> _moveIn() async {
    final moved = await showAddExistingListings(context, widget.store);
    if (moved > 0 && mounted) await _changed();
  }

  Future<void> _openActions(StoreProduct product) async {
    final action = await showCcSheet<_ProductAction>(
      context: context,
      builder: (_) => _ProductActionsSheet(
          product: product, ordersEnabled: widget.store.ordersEnabled),
    );
    if (action == null || !mounted) return;
    await _run(action, product);
  }

  Future<void> _run(_ProductAction action, StoreProduct product) async {
    switch (action) {
      case _ProductAction.pay:
        await _pay(product);
      case _ProductAction.price:
        await _changePrice(product);
      case _ProductAction.stock:
        final saved = await showStoreStockSheet(context,
            storeId: widget.store.id, product: product, repo: widget.repo);
        if (saved != null && mounted) await _reload();
      case _ProductAction.improve:
        await showCopywriterSheet(
          context,
          repo: widget.repo,
          storeId: widget.store.id,
          listingId: product.id,
          productName: product.listing.name,
          currentTitle: product.listing.name,
          currentDescription: product.listing.description ?? '',
        );
      case _ProductAction.share:
        await _shareProduct(product);
      case _ProductAction.insights:
        Navigator.of(context).pushNamed('/listing-insights',
            arguments: listing_model.Listing.fromJson(product.json));
      case _ProductAction.view:
        Navigator.of(context).pushNamed('/product', arguments: {'listingId': product.id});
      case _ProductAction.remove:
        await _remove(product);
    }
  }

  Future<void> _pay(StoreProduct product) async {
    await Navigator.of(context).push(MaterialPageRoute<bool>(
        builder: (_) => ListingFeeScreen(
            listingId: product.id, listingName: product.listing.name)));
    // Reloaded whether or not it says paid: an M-Pesa payment can be
    // confirmed after the owner has left the payment screen.
    if (mounted) await _changed();
  }

  Future<void> _changePrice(StoreProduct product) async {
    final changed = await changeListingPrice(context,
        repo: widget.listings,
        listingId: product.id,
        name: product.listing.name,
        currentPrice: product.listing.price);
    if (changed && mounted) await _reload();
  }

  Future<void> _shareProduct(StoreProduct product) async {
    final messenger = ScaffoldMessenger.of(context);
    final outcome = await (widget.share ?? StoreShare(repository: widget.repo)).shareProduct(
        widget.store,
        listingId: product.id,
        name: product.listing.name,
        price: product.listing.priceFormatted);
    if (outcome != ShareOutcome.shared) {
      messenger.showSnackBar(const SnackBar(content: Text('Product link copied')));
    }
  }

  Future<void> _remove(StoreProduct product) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: BrokaColors.bgMid,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.lg)),
        title: const Text('Take out of your store?', style: TextStyle(color: BrokaColors.textHigh)),
        // Taken out, it is a personal listing like any other: no longer
        // covered by the store's plan, it pays its own listing fee where
        // fees apply (backend ListingService.remove_listing_store).
        content: Text('"${product.listing.name}" leaves your store and stays on BROKA as your '
            'own listing. Your own listings pay the listing fee where it applies - buyers '
            'see this one again once it is paid.',
            style: const TextStyle(color: BrokaColors.textMid)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          TextButton(onPressed: () => Navigator.pop(d, true), child: const Text('Take out')),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final result = await widget.listings.removeListingStore(product.id);
    if (!mounted) return;
    switch (result) {
      case Success():
        await _changed();
      case Failure(:final message):
        messenger.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  void _toggleSelecting() {
    setState(() {
      _selecting = !_selecting;
      _selected.clear();
    });
  }

  void _toggleSelected(String id) {
    setState(() {
      if (!_selected.remove(id)) _selected.add(id);
    });
  }

  /// Everything loaded that can be archived; or nothing, if that is
  /// already selected. Only what is shown - never products the owner has
  /// not seen.
  void _selectAll() {
    final selectable = [
      for (final p in _items)
        if (_archivable(p)) p.id,
    ];
    setState(() {
      if (selectable.every(_selected.contains)) {
        _selected.clear();
      } else {
        _selected.addAll(selectable);
      }
    });
  }

  /// The server refuses products in a deal or sold; offering them in a
  /// bulk selection would only make the whole request fail.
  static bool _archivable(StoreProduct p) =>
      p.state != StoreProductState.inDeal &&
      p.state != StoreProductState.sold &&
      p.state != StoreProductState.archived;

  void _setSort(String sort) {
    if (sort == _sort) return;
    _sort = sort;
    _reload();
  }

  void _setCategory(String? category) {
    if (category == _category) return;
    _category = category;
    _reload();
  }

  /// Archives the selected products after saying exactly what that does.
  /// Every id goes to the server together; it re-checks ownership and that
  /// none is in a deal or sold before changing any of them.
  Future<void> _archiveSelected() async {
    final ids = _selected.toList();
    if (ids.isEmpty) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: BrokaColors.bgMid,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.lg)),
        title: Text('Archive ${ids.length} product${ids.length == 1 ? '' : 's'}?',
            style: const TextStyle(color: BrokaColors.textHigh)),
        content: const Text(
            'They will no longer be for sale anywhere on BROKA. Products in a '
            'deal or already sold are refused, and nothing changes until the '
            'server has checked all of them. This cannot be undone from here.',
            style: TextStyle(color: BrokaColors.textMid, height: 1.45)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Cancel')),
          TextButton(
            key: const Key('confirm-bulk-archive'),
            onPressed: () => Navigator.pop(d, true),
            child: const Text('Archive', style: TextStyle(color: BrokaColors.danger,
                fontWeight: FontWeight.w700)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final result = await widget.repo.archiveProducts(widget.store.id, ids);
    if (!mounted) return;
    switch (result) {
      case Success(:final data):
        setState(() {
          _selecting = false;
          _selected.clear();
        });
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(
            content: Text(data == 1 ? '1 product archived' : '$data products archived')));
        await _changed();
      case Failure(:final message):
        // The server names what it refused; the selection stays so the
        // seller can remove those and try the rest.
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  void _askMarketing(String question) {
    final scope = context.findAncestorStateOfType<_MyStoreScreenState>();
    scope?._marketingQuestion.value = question;
    _openDestination(context, StoreDestination.marketing);
  }

  /// Zeno's read of the inventory: from the counts and the server's own
  /// checks on the products shown, never from a guess about the rest.
  StoreZenoBrief _zenoBrief() {
    final c = _counts;
    String products(int n) => '$n product${n == 1 ? '' : 's'}';
    List<StoreProduct> withIssue(Set<String> codes) => [
          for (final p in _items)
            if (p.actionableIssues.any((i) => codes.contains(i.code))) p,
        ];
    final thin = withIssue(const {'short_description'});
    final noPhoto = withIssue(const {'no_image'});
    final stock = widget.store.ordersEnabled
        ? withIssue(const {'out_of_stock', 'all_reserved', 'temporarily_unavailable'})
        : const <StoreProduct>[];
    final ending = [for (final p in _items) if (p.endingSoon && p.needsPayment) p];
    final shownNote = c != null && _items.length < c.all ? ' of the ${_items.length} shown' : '';
    return StoreZenoBrief(
      destination: StoreDestination.products,
      headline: c == null
          ? null
          : c.all == 0
              ? 'Your store has no products yet.'
              : '${c.live} of ${products(c.all)} ${c.live == 1 ? 'is' : 'are'} live for buyers.',
      notes: [
        if (c != null && c.hidden > 0)
          StoreZenoNote(
            id: 'hidden-products',
            title: '${products(c.hidden)} hidden from buyers',
            detail: 'The listing fee is unpaid or ran out. Paid, they show again.',
            tone: CcTone.warning,
            icon: Icons.visibility_off_rounded,
            actionLabel: 'Show',
            onAction: () => widget.filter.value = StoreProductState.hidden,
          ),
        if (ending.isNotEmpty)
          StoreZenoNote(
            id: 'ending-soon',
            title: 'Listing time ends soon for ${products(ending.length)}$shownNote',
            detail: '"${ending.first.listing.name}" ends ${_shortDate(ending.first.paidUntil!)}.',
            tone: CcTone.warning,
            icon: Icons.timer_outlined,
            actionLabel: 'Renew',
            onAction: () => _pay(ending.first),
          ),
        if (stock.isNotEmpty)
          StoreZenoNote(
            id: 'stock',
            title: "${products(stock.length)}$shownNote can't be ordered right now",
            detail: '"${stock.first.listing.name}": '
                '${stock.first.actionableIssues.firstWhere((i) => i.fix == 'stock').label}.',
            tone: CcTone.warning,
            icon: Icons.inventory_2_outlined,
            actionLabel: 'Stock',
            onAction: () => _run(_ProductAction.stock, stock.first),
          ),
        if (thin.isNotEmpty)
          StoreZenoNote(
            id: 'short-description',
            title: 'A fuller description for "${thin.first.listing.name}"',
            detail: thin.length > 1
                ? '${thin.length} products$shownNote have descriptions too short to answer '
                    "a buyer's questions. Suggestions are a tap away - nothing changes until you save."
                : "Its description is too short to answer a buyer's questions. Suggestions are "
                    'a tap away - nothing changes until you save.',
            tone: CcTone.brand,
            icon: Icons.auto_fix_high_rounded,
            actionLabel: 'Improve',
            onAction: () => _run(_ProductAction.improve, thin.first),
          ),
        if (noPhoto.isNotEmpty)
          StoreZenoNote(
            id: 'no-photo',
            title: '${products(noPhoto.length)}$shownNote ${noPhoto.length == 1 ? 'has' : 'have'} no photo',
            detail: 'A product without a photo rarely sells. "${noPhoto.first.listing.name}" is one.',
            tone: CcTone.warning,
            icon: Icons.no_photography_outlined,
            actionLabel: 'Open',
            onAction: () => _openActions(noPhoto.first),
          ),
      ],
      asks: [
        StoreZenoAsk(
          id: 'caption',
          label: 'Write a caption for one of my products',
          icon: Icons.edit_note_rounded,
          onTap: () => _askMarketing('Write a caption for one of my products'),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final counts = _counts;
    final brief = _zenoBrief();
    final firstLoad = _items.isEmpty && _loading;
    return StoreZenoPublisher(
      brief: brief,
      child: RefreshIndicator(
        color: CcColors.violet,
        backgroundColor: CcColors.panelTop,
        onRefresh: _changed,
        child: NotificationListener<ScrollNotification>(
          onNotification: (n) {
            if (n.metrics.pixels > n.metrics.maxScrollExtent - 300) _loadMore();
            return false;
          },
          child: _DestinationList(key: const Key('products-list'), children: [
            _toolbar(counts, brief),
            const SizedBox(height: 12),
            if (_items.isEmpty && !_loading && _error == null) _empty(counts),
            if (firstLoad)
              for (var i = 0; i < 3; i++)
                const Padding(padding: EdgeInsets.only(bottom: 10), child: _ProductSkeleton()),
            for (final p in _items)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: _ProductCard(
                  product: p,
                  selecting: _selecting,
                  selectable: _archivable(p),
                  selected: _selected.contains(p.id),
                  onSelect: () => _toggleSelected(p.id),
                  onTap: () => _selecting
                      ? (_archivable(p) ? _toggleSelected(p.id) : null)
                      : _openActions(p),
                  onPay: p.needsPayment && p.priceEditable && !_selecting ? () => _pay(p) : null,
                  stockNote: widget.store.ordersEnabled ? storeStockNote(p) : null,
                ),
              ),
            if (_loading && !firstLoad)
              const Padding(padding: EdgeInsets.all(20),
                  child: Center(child: SizedBox(width: 24, height: 24,
                      child: CircularProgressIndicator(strokeWidth: 2.4, color: CcColors.violet)))),
            // What failed, in a card with a real button. It was the server's
            // bare message ("Not Found") and a Retry link floating on the
            // background, which read as the store having no products.
            if (_error != null)
              CcEmptyState(
                key: const Key('products-error'),
                compact: true,
                icon: Icons.cloud_off_rounded,
                tone: CcTone.warning,
                title: _items.isEmpty ? "Couldn't load your products" : "Couldn't load more products",
                body: _error,
                actions: [
                  CcButton(
                    label: 'Try again',
                    icon: Icons.refresh_rounded,
                    kind: CcButtonKind.secondary,
                    compact: true,
                    onPressed: _loadMore,
                  ),
                ],
              ),
          ]),
        ),
      ),
    );
  }

  Widget _toolbar(StoreProductCounts? counts, StoreZenoBrief brief) {
    final all = counts?.all;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('INVENTORY', style: CcText.eyebrow),
            const SizedBox(height: 3),
            const Text('Your products', style: CcText.title),
            const SizedBox(height: 2),
            Text(
              all == null
                  ? 'Loading your catalogue…'
                  : '$all in the store · ${counts!.live} live${counts.hidden > 0 ? ' · ${counts.hidden} hidden' : ''}',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: CcText.caption,
            ),
          ]),
        ),
        const SizedBox(width: 8),
        StoreZenoChip(
          brief: brief,
          onOpen: () => showStoreZenoPanel(context, brief: brief,
              onAskMarketing: () => _openDestination(context, StoreDestination.marketing)),
        ),
      ]),
      const SizedBox(height: 12),
      Row(children: [
        Expanded(
          child: CcButton(
            key: const Key('add-product'),
            label: 'Add product',
            icon: Icons.add_rounded,
            expand: true,
            onPressed: _addNew,
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: CcButton(
            key: const Key('move-listings-in'),
            label: 'Move in',
            icon: Icons.drive_file_move_outline,
            kind: CcButtonKind.secondary,
            expand: true,
            onPressed: _moveIn,
          ),
        ),
      ]),
      const SizedBox(height: 12),
      // Search, sort and select share a row. On their own rows they pushed
      // the second product below the fold of a 320x568 phone.
      Row(children: [
        Expanded(child: _searchField()),
        const SizedBox(width: 8),
        _sortButton(),
        if (_items.isNotEmpty || _selecting) ...[
          const SizedBox(width: 8),
          _ToolSquare(
            key: const Key('products-select'),
            icon: _selecting ? Icons.close_rounded : Icons.checklist_rounded,
            tooltip: _selecting ? 'Stop selecting' : 'Select products',
            active: _selecting,
            onTap: _toggleSelecting,
          ),
        ],
      ]),
      const SizedBox(height: 10),
      _filterChips(counts),
      if (_categories.isNotEmpty) ...[
        const SizedBox(height: 8),
        SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          // Scrolled, the chips run out to the screen's edges instead of
          // stopping short at the page margin, cut.
          clipBehavior: Clip.none,
          child: Row(children: [
            for (final category in <String?>[null, ..._categories.map((c) => c.name)])
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: CcChip(
                  key: Key('product-category-${category ?? 'all'}'),
                  label: category ?? 'All categories',
                  icon: category == null ? Icons.category_outlined : null,
                  tone: CcTone.neutral,
                  selected: _category == category,
                  onTap: () => _setCategory(category),
                ),
              ),
          ]),
        ),
      ],
      // A sort other than the default is said in words under the chips,
      // with a way back, so a reordered list never looks like a changed one.
      if (_sort != _defaultSort)
        Padding(
          padding: const EdgeInsets.only(top: 8),
          child: Row(children: [
            const Icon(Icons.swap_vert_rounded, size: 16, color: CcColors.violetInk),
            const SizedBox(width: 6),
            Expanded(
              child: Text('Sorted by ${_sorts[_sort]!.toLowerCase()}',
                  key: const Key('product-sort-note'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: CcText.caption.copyWith(color: CcColors.inkSoft, fontWeight: FontWeight.w700)),
            ),
            IconButton(
              key: const Key('product-sort-reset'),
              tooltip: 'Sort newest first again',
              onPressed: () => _setSort(_defaultSort),
              icon: const Icon(Icons.close_rounded, size: 18, color: CcColors.inkMuted),
            ),
          ]),
        ),
      // The selection bar slides in under the controls while selecting.
      AnimatedSize(
        duration: BrokaMotion.of(context, BrokaMotion.quick),
        curve: BrokaMotion.enter,
        alignment: Alignment.topCenter,
        child: !_selecting
            ? const SizedBox(width: double.infinity)
            : Padding(
                padding: const EdgeInsets.only(top: 6),
                child: CcPanel(
                  key: const Key('products-selection-bar'),
                  tone: CcTone.danger,
                  toneStrength: 0.6,
                  radius: CcRadius.md,
                  padding: const EdgeInsets.fromLTRB(12, 6, 6, 6),
                  child: Row(children: [
                    Expanded(child: Text(
                        '${_selected.length} selected',
                        style: CcText.bodyStrong.copyWith(fontSize: 13))),
                    TextButton(
                      key: const Key('products-select-all'),
                      onPressed: _selectAll,
                      style: TextButton.styleFrom(
                          foregroundColor: CcColors.violetInk, minimumSize: const Size(0, 44)),
                      child: const Text('All shown', style: TextStyle(fontWeight: FontWeight.w700)),
                    ),
                    const SizedBox(width: 4),
                    CcButton(
                      key: const Key('bulk-archive'),
                      label: 'Archive',
                      icon: Icons.archive_outlined,
                      kind: CcButtonKind.danger,
                      compact: true,
                      onPressed: _selected.isEmpty ? null : _archiveSelected,
                    ),
                  ]),
                ),
              ),
      ),
    ]);
  }

  Widget _searchField() => TextField(
        key: const Key('product-search'),
        controller: _searchCtrl,
        onChanged: (v) {
          _onSearchChanged(v);
          setState(() {});
        },
        textInputAction: TextInputAction.search,
        onSubmitted: _setSearch,
        style: const TextStyle(color: CcColors.ink, fontSize: 14),
        cursorColor: CcColors.violet,
        decoration: InputDecoration(
          hintText: 'Search your products',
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
                    _setSearch('');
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
      );

  /// The order of the list, as a square beside the search. It is lit while
  /// a sort other than newest-first is on; the menu ticks the current one.
  Widget _sortButton() => PopupMenuButton<String>(
        key: const Key('product-sort'),
        tooltip: 'Sort: ${_sorts[_sort]}',
        initialValue: _sort,
        onSelected: _setSort,
        color: BrokaColors.bgMid,
        position: PopupMenuPosition.under,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.md)),
        itemBuilder: (_) => [
          for (final entry in _sorts.entries)
            PopupMenuItem(
              value: entry.key,
              child: Row(children: [
                SizedBox(
                  width: 28,
                  child: entry.key == _sort
                      ? const Icon(Icons.check_rounded, size: 18, color: CcColors.violetInk)
                      : null,
                ),
                Text(entry.value, style: const TextStyle(color: CcColors.ink)),
              ]),
            ),
        ],
        child: _ToolSquare(icon: Icons.swap_vert_rounded, active: _sort != _defaultSort),
      );

  Widget _filterChips(StoreProductCounts? counts) => SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        clipBehavior: Clip.none,
        child: Row(children: [
          for (final state in <StoreProductState?>[null, ...StoreProductState.values])
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: CcChip(
                key: Key('product-filter-${state?.value ?? 'all'}'),
                label: state?.label ?? 'All',
                count: counts?.of(state),
                tone: state == null ? CcTone.brand : _stateTone(state),
                dot: state != null,
                selected: state == _state,
                onTap: () => widget.filter.value = state,
              ),
            ),
        ]),
      );

  Widget _empty(StoreProductCounts? counts) {
    final none = (counts?.all ?? 0) == 0 && _search.isEmpty && _state == null;
    final (IconData icon, String title, String body) = switch (_state) {
      _ when none => (
          Icons.inventory_2_outlined,
          'No products yet',
          'Add a new product, or move listings you already have into your store.'),
      _ when _search.isNotEmpty => (
          Icons.search_off_rounded,
          'No products match "$_search"',
          'Try another word, or clear the search.'),
      StoreProductState.hidden => (
          Icons.visibility_rounded,
          'Nothing hidden',
          'Every product in your store is showing to buyers.'),
      StoreProductState.inDeal => (
          Icons.handshake_outlined,
          'No deals in progress',
          'A product shows here while a buyer\'s deal on it is open.'),
      StoreProductState.sold => (
          Icons.sell_outlined,
          'Nothing sold yet',
          'Products show here once their deal is complete.'),
      StoreProductState.archived => (
          Icons.archive_outlined,
          'Nothing archived',
          'Products you take out of the store stay here, out of buyers\' sight '
              'but still on BROKA for good.'),
      _ => (
          Icons.storefront_outlined,
          'Nothing live right now',
          'Products show here while buyers can see them.'),
    };
    return CcEmptyState(
      key: const Key('products-empty'),
      icon: icon,
      title: title,
      body: body,
      tone: _state == StoreProductState.hidden ? CcTone.success : CcTone.brand,
      actions: [
        if (none) ...[
          CcButton(label: 'Add a product', icon: Icons.add_rounded, compact: true, onPressed: _addNew),
          CcButton(
              label: 'Move listings in',
              icon: Icons.drive_file_move_outline,
              kind: CcButtonKind.secondary,
              compact: true,
              onPressed: _moveIn),
        ] else if (_search.isNotEmpty)
          CcButton(
            label: 'Clear the search',
            icon: Icons.close_rounded,
            kind: CcButtonKind.secondary,
            compact: true,
            onPressed: () {
              _searchCtrl.clear();
              _setSearch('');
              setState(() {});
            },
          ),
      ],
    );
  }
}

/// The line under a product's state that says what it means for the owner.
String? _stateNote(StoreProduct p) => switch (p.state) {
      StoreProductState.hidden => p.feeStatus == 'expired'
          ? "Its listing time ran out, so buyers can't see it"
          : "Not paid for yet, so buyers can't see it",
      StoreProductState.inDeal => 'A buyer agreed a deal on it',
      StoreProductState.archived => "Out of your store - buyers can't see it",
      StoreProductState.live when p.endingSoon && p.paidUntil != null =>
        'Listing time ends ${_shortDate(p.paidUntil!)}',
      _ => null,
    };

Widget _productThumb(StoreProduct p, double size, {double radius = 12}) {
  final thumb = listingThumb(p.listing);
  final gradient = CategoryVisuals.gradientFor(p.listing.category);
  return ClipRRect(
    borderRadius: BorderRadius.circular(radius),
    child: SizedBox(
      width: size, height: size,
      child: thumb != null
          ? BrokaImage(thumb, fit: BoxFit.cover)
          : DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  colors: [gradient.first.withOpacity(0.35), gradient.last.withOpacity(0.15)],
                  begin: Alignment.topLeft,
                  end: Alignment.bottomRight,
                ),
              ),
              child: Center(
                child: Text(CategoryVisuals.emojiFor(p.listing.category),
                    style: TextStyle(fontSize: size * 0.4)),
              ),
            ),
    ),
  );
}

String? listingThumb(BrokaListing l) {
  if (l.cover != null) return l.cover!.thumb;
  if (l.photos.isNotEmpty) return l.photos.first.thumb;
  final legacy = l.verifiedPhotos;
  if (legacy != null && legacy.isNotEmpty) return legacy.split(',').first.trim();
  return l.showcaseImageUrl;
}

String? _conditionLabel(String? condition) => switch (condition) {
      'new' => 'New',
      'used' => 'Used',
      'refurbished' => 'Refurbished',
      _ => null,
    };

/// A square control beside the search field (sort, select), lit while it
/// is changing what the list shows. Without [onTap] it is only the face of
/// something that handles the tap itself, like the sort menu.
class _ToolSquare extends StatelessWidget {
  const _ToolSquare({super.key, required this.icon, this.tooltip, this.active = false, this.onTap});

  final IconData icon;
  final String? tooltip;
  final bool active;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final face = AnimatedContainer(
      duration: BrokaMotion.of(context, BrokaMotion.quick),
      curve: BrokaMotion.enter,
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        color: active ? CcColors.violet.withOpacity(0.22) : CcColors.sunken,
        borderRadius: BorderRadius.circular(CcRadius.md),
        border: Border.all(color: active ? CcColors.violet.withOpacity(0.7) : CcColors.hairline),
      ),
      child: Icon(icon, size: 20, color: active ? CcColors.violetInk : CcColors.inkSoft),
    );
    if (onTap == null) return face;
    return Tooltip(
      message: tooltip ?? '',
      excludeFromSemantics: true,
      child: CcPressable(
        onTap: onTap,
        radius: CcRadius.md,
        semanticLabel: tooltip,
        child: face,
      ),
    );
  }
}

class _ProductCard extends StatelessWidget {
  const _ProductCard({
    required this.product,
    required this.onTap,
    this.onPay,
    this.selecting = false,
    this.selectable = true,
    this.selected = false,
    this.onSelect,
    this.stockNote,
  });
  final StoreProduct product;
  final VoidCallback onTap;

  /// "3 in stock", "Out of stock", "Paused for new orders" - store orders'
  /// stock, when they are on and there is something to say.
  final String? stockNote;

  /// "Pay" or "Renew" beside the product, when its fee needs paying.
  final VoidCallback? onPay;

  /// The catalogue is in bulk mode: a checkbox replaces the actions, and a
  /// tap selects rather than opens.
  final bool selecting;

  /// Archiving can apply (not in a deal, sold or already archived).
  final bool selectable;
  final bool selected;
  final VoidCallback? onSelect;

  @override
  Widget build(BuildContext context) {
    final p = product;
    final note = _stateNote(p);
    final tone = _stateTone(p.state);
    final condition = _conditionLabel(p.listing.condition);
    final unavailable = p.outOfStock || p.temporarilyUnavailable;
    final faded = p.state == StoreProductState.sold || p.state == StoreProductState.archived;
    return CcPanel(
      key: Key('store-product-${p.id}'),
      onTap: onTap,
      radius: CcRadius.lg,
      padding: const EdgeInsets.fromLTRB(10, 10, 8, 10),
      // A hidden product is the one to act on: its edge says so.
      borderColor: selected
          ? CcColors.dangerInk.withOpacity(0.7)
          : p.state == StoreProductState.hidden
              ? CcColors.warning.withOpacity(0.5)
              : null,
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (selecting) ...[
          Padding(
            padding: const EdgeInsets.only(top: 21),
            child: SizedBox(
              width: 28,
              child: Checkbox(
                value: selected,
                onChanged: selectable ? (_) => onSelect?.call() : null,
                activeColor: CcColors.danger,
                visualDensity: VisualDensity.compact,
              ),
            ),
          ),
          const SizedBox(width: 4),
        ],
        Stack(children: [
          Opacity(opacity: faded ? 0.55 : 1, child: _productThumb(p, 78, radius: 14)),
          Positioned(
            left: 6,
            bottom: 6,
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: const Color(0xD9060A15),
                borderRadius: BorderRadius.circular(CcRadius.pill),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                Container(
                  width: 6,
                  height: 6,
                  decoration: BoxDecoration(shape: BoxShape.circle, color: tone.color),
                ),
                const SizedBox(width: 4),
                Icon(_stateIcon(p.state), size: 11, color: tone.ink),
              ]),
            ),
          ),
        ]),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(p.listing.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: CcText.titleSmall.copyWith(fontSize: 14.5, height: 1.25)),
            const SizedBox(height: 4),
            Row(children: [
              Flexible(
                child: Text(p.listing.priceFormatted, maxLines: 1, overflow: TextOverflow.ellipsis,
                    style: CcText.price),
              ),
              if (p.listing.views > 0) ...[
                const SizedBox(width: 10),
                const Icon(Icons.visibility_outlined, size: 13, color: CcColors.inkFaint),
                const SizedBox(width: 3),
                Text('${p.listing.views}', style: CcText.figures(CcText.micro)),
              ],
            ]),
            const SizedBox(height: 6),
            Wrap(spacing: 6, runSpacing: 5, crossAxisAlignment: WrapCrossAlignment.center, children: [
              CcBadge(label: p.state.label, tone: tone, dot: true, dense: true),
              if (condition != null) CcBadge(label: condition, dense: true),
              if (p.listing.isAuction) const CcBadge(label: 'Auction', icon: Icons.gavel_rounded, dense: true),
              if (stockNote != null)
                Text(stockNote!,
                    key: Key('stock-note-${p.id}'),
                    style: TextStyle(
                        color: unavailable ? CcColors.warningInk : CcColors.inkSoft,
                        fontSize: 11.5,
                        fontWeight: FontWeight.w700)),
            ]),
            if (note != null) ...[
              const SizedBox(height: 5),
              Text(note, style: CcText.caption.copyWith(color: CcColors.inkSoft, fontSize: 11.5, height: 1.3)),
            ],
            // The server's own checks, in its words: a product missing a
            // photo, a category or a real description is the kind that
            // never sells, and the owner cannot guess which it is.
            if (p.actionableIssues.isNotEmpty) ...[
              const SizedBox(height: 7),
              Container(
                padding: const EdgeInsets.fromLTRB(8, 5, 8, 5),
                decoration: BoxDecoration(
                  color: CcTone.warning.fill(0.7),
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  const Padding(
                    padding: EdgeInsets.only(top: 1),
                    child: Icon(Icons.error_outline_rounded, size: 13, color: CcColors.warningInk),
                  ),
                  const SizedBox(width: 5),
                  Expanded(child: Text(
                    p.actionableIssues.map((i) => i.label).join(' · '),
                    maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: CcColors.warningInk, fontSize: 11.5, height: 1.35),
                  )),
                ]),
              ),
            ],
          ]),
        ),
        const SizedBox(width: 4),
        Column(children: [
          if (onPay != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: TextButton(
                key: Key('pay-${p.id}'),
                onPressed: onPay,
                style: TextButton.styleFrom(
                  foregroundColor: CcColors.warningInk,
                  backgroundColor: CcTone.warning.fill(),
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  minimumSize: const Size(52, 40),
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.pill)),
                ),
                child: Text(p.state == StoreProductState.hidden ? 'Pay' : 'Renew',
                    style: const TextStyle(fontWeight: FontWeight.w800)),
              ),
            ),
          if (!selecting)
            const Padding(
              padding: EdgeInsets.all(6),
              child: Icon(Icons.more_horiz_rounded, color: CcColors.inkMuted),
            ),
        ]),
      ]),
    );
  }

  static IconData _stateIcon(StoreProductState s) => switch (s) {
        StoreProductState.live => Icons.visibility_rounded,
        StoreProductState.hidden => Icons.visibility_off_rounded,
        StoreProductState.inDeal => Icons.handshake_rounded,
        StoreProductState.sold => Icons.sell_rounded,
        StoreProductState.archived => Icons.archive_rounded,
      };
}

class _ProductSkeleton extends StatelessWidget {
  const _ProductSkeleton();

  @override
  Widget build(BuildContext context) => const CcPanel(
        padding: EdgeInsets.all(10),
        child: Row(children: [
          ShimmerBox(width: 78, height: 78, radius: BorderRadius.all(Radius.circular(14))),
          SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            ShimmerBox(width: 160, height: 13),
            SizedBox(height: 10),
            ShimmerBox(width: 80, height: 13),
            SizedBox(height: 12),
            ShimmerBox(width: 120, height: 18, radius: BorderRadius.all(Radius.circular(9))),
          ])),
        ]),
      );
}

/// What the owner can do with one product, depending on its state.
class _ProductActionsSheet extends StatelessWidget {
  const _ProductActionsSheet({required this.product, this.ordersEnabled = false});
  final StoreProduct product;

  /// Store orders are on: the stock controls apply.
  final bool ordersEnabled;

  @override
  Widget build(BuildContext context) {
    final p = product;
    final hidden = p.state == StoreProductState.hidden;
    final archived = p.state == StoreProductState.archived;
    // Stock is for products a buyer can still order from the store; an
    // auction sells one item through bidding.
    final stockApplies = ordersEnabled &&
        !archived &&
        p.state != StoreProductState.sold &&
        !p.listing.isAuction;
    Widget tile(_ProductAction action, IconData icon, String title,
            {String? subtitle, CcTone tone = CcTone.brand}) =>
        CcPressable(
          key: Key('product-action-${action.name}'),
          radius: CcRadius.md,
          onTap: () => Navigator.pop(context, action),
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 56),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
              child: Row(children: [
                CcIconBadge(icon: icon, tone: tone, size: 36),
                const SizedBox(width: 14),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text(title, style: CcText.bodyStrong.copyWith(
                      color: tone == CcTone.warning ? CcColors.warningInk : CcColors.ink)),
                  if (subtitle != null) ...[
                    const SizedBox(height: 1),
                    Text(subtitle, style: CcText.caption),
                  ],
                ])),
                const Icon(Icons.chevron_right_rounded, size: 18, color: CcColors.inkFaint),
              ]),
            ),
          ),
        );

    return SingleChildScrollView(
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
          child: Row(children: [
            _productThumb(p, 58, radius: 14),
            const SizedBox(width: 14),
            Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Text(p.listing.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                  style: CcText.title),
              const SizedBox(height: 5),
              Row(children: [
                Flexible(child: Text(p.listing.priceFormatted, maxLines: 1,
                    overflow: TextOverflow.ellipsis, style: CcText.price)),
                const SizedBox(width: 8),
                CcBadge(label: p.state.label, tone: _stateTone(p.state), dot: true, dense: true),
              ]),
            ])),
          ]),
        ),
        const Divider(color: CcColors.hairline, height: 1),
        const SizedBox(height: 6),
        if (p.needsPayment && p.priceEditable)
          tile(_ProductAction.pay,
              hidden ? Icons.visibility_rounded : Icons.autorenew_rounded,
              hidden ? 'Pay to show it to buyers' : 'Renew its listing time',
              subtitle: hidden
                  ? "Buyers can't see it until it's paid for"
                  : (p.paidUntil != null ? 'Ends ${_shortDate(p.paidUntil!)}' : null),
              tone: CcTone.warning),
        if (p.priceEditable)
          tile(_ProductAction.price, Icons.sell_outlined, 'Change the price',
              subtitle: 'Up to twice a week'),
        if (stockApplies)
          tile(_ProductAction.stock, Icons.inventory_2_outlined, 'Stock and availability',
              subtitle: storeStockNote(p) ?? 'Not counted - you confirm availability on each order',
              tone: CcTone.info),
        if (!archived)
          tile(_ProductAction.improve, Icons.auto_fix_high_rounded,
              'Improve the copy with AI',
              subtitle: 'Suggestions for the title or description - nothing changes until you save'),
        if (p.state == StoreProductState.live)
          tile(_ProductAction.share, Icons.ios_share_rounded, 'Share this product',
              subtitle: 'WhatsApp, your status, SMS and more', tone: CcTone.success),
        tile(_ProductAction.insights, Icons.insights_rounded, "See how it's doing", tone: CcTone.info),
        // An archived product is no longer for sale anywhere, so there is
        // no buyer view to open and nothing left to take out.
        if (!archived)
          tile(_ProductAction.view, Icons.visibility_outlined, 'See it as buyers do', tone: CcTone.neutral),
        if (!archived)
          tile(_ProductAction.remove, Icons.remove_circle_outline_rounded,
              'Take it out of the store',
              subtitle: 'It stays on BROKA as your own listing',
              tone: CcTone.neutral),
        if (archived)
          const Padding(
            padding: EdgeInsets.fromLTRB(20, 6, 20, 4),
            child: Text(
              'This product was taken off sale, so buyers can no longer see it. '
              "Its past deals and reviews are kept.",
              style: CcText.caption,
            ),
          ),
        const SizedBox(height: 10),
      ]),
    );
  }
}

/// Lets the owner pick their listings that aren't in the store yet and
/// moves them in. Returns how many were moved.
Future<int> showAddExistingListings(BuildContext context, Store store,
    {ListingsRepository? listings}) async {
  final moved = await showCcSheet<int>(
    context: context,
    builder: (_) => _AddExistingSheet(store: store, listings: listings ?? listingsRepository),
  );
  return moved ?? 0;
}

class _AddExistingSheet extends StatefulWidget {
  const _AddExistingSheet({required this.store, required this.listings});
  final Store store;
  final ListingsRepository listings;

  @override
  State<_AddExistingSheet> createState() => _AddExistingSheetState();
}

class _AddExistingSheetState extends State<_AddExistingSheet> {
  static const _pageSize = 50;
  final List<BrokaListing> _candidates = [];
  final Set<String> _picked = {};
  // The seller's own listings this store may not hold, left out above.
  int _notForStore = 0;
  int _offset = 0;
  bool _hasMore = true;
  bool _loading = false;
  bool _moving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _loadMore();
  }

  Future<void> _loadMore() async {
    final me = ApiService.currentUserId;
    if (me == null || _loading || !_hasMore) return;
    setState(() { _loading = true; _error = null; });
    final result = await widget.listings.getListings(
        sellerId: me, limit: _pageSize, offset: _offset);
    if (!mounted) return;
    setState(() {
      _loading = false;
      switch (result) {
        case Success(:final data):
          _offset += data.length;
          _hasMore = data.length == _pageSize;
          final seen = _candidates.map((l) => l.id).toSet();
          // Only what the store may hold (Store.mayHold): a land or vehicle
          // listing is not offered for an online store - the server would
          // refuse the move.
          for (final l in data) {
            if (l.storeId != null || seen.contains(l.id)) continue;
            if (widget.store.mayHold(l.category)) {
              _candidates.add(l);
            } else {
              _notForStore++;
            }
          }
        case Failure(:final message):
          _error = message;
      }
    });
    // A page of listings that are all in the store already shows nothing;
    // keep going until something is listed or there's nothing left.
    if (_candidates.isEmpty && _hasMore && _error == null) await _loadMore();
  }

  Future<void> _move() async {
    setState(() => _moving = true);
    var moved = 0;
    final failed = <String>[];
    for (final l in _candidates.where((l) => _picked.contains(l.id)).toList()) {
      final result = await widget.listings.setListingStore(l.id, widget.store.id);
      if (result.isSuccess) {
        moved++;
      } else {
        failed.add(l.name);
      }
    }
    if (!mounted) return;
    if (failed.isNotEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(
          "Couldn't move ${failed.length == 1 ? '"${failed.first}"' : '${failed.length} listings'}. "
          'Try again.')));
    }
    Navigator.of(context).pop(moved);
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: MediaQuery.of(context).size.height * 0.8,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 16, 20, 4),
          child: Text('Move listings into your store', style: CcText.headline),
        ),
        const Padding(
          padding: EdgeInsets.fromLTRB(20, 0, 20, 10),
          child: Text('They keep their price, photos and chats.', style: CcText.caption),
        ),
        Expanded(
          child: _candidates.isEmpty
              ? Center(child: _loading
                  ? const CircularProgressIndicator(color: CcColors.violet)
                  : Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                          _error ??
                              (_notForStore > 0
                                  ? 'Nothing to move in: the rest of your listings are in '
                                      "categories your store doesn't sell."
                                  : 'All your listings are already in your store.'),
                          key: const Key('move-in-empty'),
                          textAlign: TextAlign.center,
                          style: CcText.body),
                    ))
              : ListView.builder(
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  itemCount: _candidates.length + (_hasMore ? 1 : 0),
                  itemBuilder: (_, i) {
                    if (i >= _candidates.length) {
                      _loadMore();
                      return const Padding(padding: EdgeInsets.all(16),
                          child: Center(child: CircularProgressIndicator(color: CcColors.violet)));
                    }
                    final l = _candidates[i];
                    final thumb = listingThumb(l);
                    return CheckboxListTile(
                      value: _picked.contains(l.id),
                      activeColor: CcColors.violet,
                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(CcRadius.md)),
                      onChanged: _moving ? null : (v) => setState(() {
                        v == true ? _picked.add(l.id) : _picked.remove(l.id);
                      }),
                      secondary: ClipRRect(
                        borderRadius: BorderRadius.circular(10),
                        child: SizedBox(width: 48, height: 48,
                            child: thumb != null
                                ? BrokaImage(thumb, fit: BoxFit.cover)
                                : Container(color: CcColors.raised)),
                      ),
                      title: Text(l.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: CcText.bodyStrong),
                      subtitle: Text(l.priceFormatted, style: CcText.price.copyWith(fontSize: 13)),
                    );
                  },
                ),
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 8, 20, 16),
          child: CcButton(
            label: _picked.isEmpty ? 'Choose listings' : 'Move ${_picked.length} into the store',
            icon: Icons.drive_file_move_rounded,
            expand: true,
            busy: _moving,
            onPressed: _picked.isEmpty || _moving ? null : _move,
          ),
        ),
      ]),
    );
  }
}
