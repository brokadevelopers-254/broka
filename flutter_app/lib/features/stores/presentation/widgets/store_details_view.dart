// "Store details" - the app's copy of the web store's details page
// (web/src/app/store/[name]/about/page.tsx and web/src/components/
// StoreDetails.tsx). The same bar, dock, breadcrumb, title, sections and
// order, so the two screens read as one shop:
//
//   bar        the store's name and tick with "Store on BROKA" under it,
//              the info button and Share - the same bar as the shop
//   crumbs     store name > About, then the "Store details" title
//   summary    the cover's photos behind the card, the store's logo, name,
//              category and place, online or physical, Open or Taking a
//              break, and today's hours
//   photos     the shop's photos, when it has a shopfront
//   delivery   where an online store delivers (virtual stores) or
//              location, distance and "Find it on the map" (physical ones)
//   contact    business email and phone, or that none is public, and how
//              to ask about a product
//   categories the store's departments, each one tap to its filtered
//              catalogue, and "Go to store home"
//   main       Store score (0-10), The seller and their record, Buyer
//              reviews (1-5, with the reply time and a way to rate), About
//              the store
//   side       Opening hours, Store info, Buying safely and Pay with escrow
//   dock       Home (this page), Shop, Messages and Cart
//
// Reviews are deal-only: a stranger cannot post one, which is what makes
// the number worth reading.
import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:geolocator/geolocator.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../core/utils/result.dart';
import '../../../../main.dart' show BrokaColors;
import '../../../../models/seller_standing.dart';
import '../../../../theme/motion.dart';
import '../../../../utils/auth_gate.dart';
import '../../../../widgets/broka_image.dart';
import '../../../../widgets/constellation_background.dart';
import '../../../../widgets/rating_stars.dart';
import '../../../../widgets/seller_standing_tiles.dart' show SellerStandingTiles;
import '../../../reviews/domain/models/review.dart' show SellerReview;
import '../../../safe_payment/payments_shown.dart';
import '../../../safe_payment/safe_payment.dart';
import '../../data/repositories/stores_repository.dart';
import '../../data/store_cart.dart';
import '../../data/store_share.dart';
import '../../domain/models/store.dart';
import '../../domain/models/store_reviews.dart';
import '../../domain/store_locator.dart';
import '../store_cart_screen.dart' show openStoreCart;
import 'broka_default_logo.dart';
import 'store_bottom_nav.dart';
import 'store_powered_footer.dart';
import 'store_top_bar.dart';

const _months = [
  'January', 'February', 'March', 'April', 'May', 'June',
  'July', 'August', 'September', 'October', 'November', 'December',
];

String _monthYear(DateTime d) => '${_months[d.month - 1]} ${d.year}';

/// "20 Sep 2026" for a review's date, as the web shows it.
String _reviewDate(DateTime? date) {
  if (date == null) return '';
  final d = date.toLocal();
  return '${d.day} ${_months[d.month - 1].substring(0, 3)} ${d.year}';
}

/// "1 review" / "12 reviews".
String _reviewCount(int count) => '$count review${count == 1 ? '' : 's'}';

// Links on cards: BrokaColors.gold is under 4:1 on a card; this lighter
// violet reads at 7:1.
const _link = Color(0xFFB69CFF);
const _cyanText = Color(0xFF8FE7F2);
const _successText = Color(0xFF5EE0AD);
const _starGold = Color(0xFFFBBF24);
const _cardColor = Color(0xB80A0E1D);
const _helloGradient = LinearGradient(
  colors: [Color(0xFFFFFFFF), Color(0xFFEFEAFF), Color(0xFFC3B6FF),
    Color(0xFF9EC4FF), Color(0xFF8FF0FF), Color(0xFFFFFFFF)],
  stops: [0.0, 0.18, 0.36, 0.52, 0.64, 0.8],
);

/// Opens [store]'s details on top of whatever is showing. With
/// [repository], the screen fetches the store's reviews; without one it
/// shows everything it already has and no reviews section.
/// [animateBackground] follows the screen it's opened from (tests draw
/// the constellation still).
Future<void> showStoreDetails(BuildContext context, Store store,
        {bool animateBackground = true, StoresRepository? repository}) =>
    Navigator.of(context).push(MaterialPageRoute<void>(
      settings: const RouteSettings(name: 'store-details'),
      builder: (_) => StoreDetailsScreen(store: store, animateBackground: animateBackground,
          repository: repository),
    ));

class StoreDetailsScreen extends StatefulWidget {
  const StoreDetailsScreen({
    super.key,
    required this.store,
    this.repository,
    this.openUrl,
    this.animateBackground = true,
    this.locate,
  });

  final Store store;

  /// GPS reader for "Show distance from you" on a physical store whose
  /// payload carried no server distance. Null asks the device.
  final StoreLocator? locate;

  /// Where the buyer reviews come from. Null keeps the screen static -
  /// widget tests of the rest of the page don't answer a network call.
  final StoresRepository? repository;
  final Future<bool> Function(Uri uri)? openUrl;
  final bool animateBackground;

  @override
  State<StoreDetailsScreen> createState() => _StoreDetailsScreenState();
}

class _StoreDetailsScreenState extends State<StoreDetailsScreen> {
  /// The shop as last read from the server. It starts as the card's copy
  /// and is replaced after a review, because a new review moves the shop's
  /// composite score and its buyer-review count - numbers the card handed
  /// this screen before the review existed.
  late Store _store;
  StoreReviews? _reviews;
  bool _loading = false;
  String? _error;
  StoreCart? _cart;
  final _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _store = widget.store;
    _cart = StoreCart.of(_store.id)..addListener(_cartChanged);
    if (widget.repository != null) {
      _loading = true;
      _fetch();
    }
  }

  @override
  void dispose() {
    _cart?.removeListener(_cartChanged);
    _scroll.dispose();
    super.dispose();
  }

  void _cartChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _fetch() async {
    final result = await widget.repository!.getStoreReviews(_store.id);
    if (!mounted) return;
    setState(() {
      _loading = false;
      _error = null;
      switch (result) {
        case Success(:final data):
          _reviews = data;
        case Failure(:final message):
          _error = message;
      }
    });
  }

  /// After a review is posted: one pair of reads, not a retry plus a
  /// separate eligibility call. The reviews response carries the viewer's
  /// new eligibility (backend stores/service.py: store_reviews), and the
  /// store read brings the recomputed composite and review count.
  Future<void> _refreshAfterReview() async {
    final repository = widget.repository;
    if (repository == null) return;
    setState(() {
      _loading = true;
      _error = null;
    });
    final reviewsCall = repository.getStoreReviews(_store.id);
    final storeCall = repository.getStore(_store.id);
    final reviews = await reviewsCall;
    final store = await storeCall;
    if (!mounted) return;
    setState(() {
      _loading = false;
      String? refreshError;
      switch (reviews) {
        case Success(:final data):
          _reviews = data;
        case Failure(:final message):
          refreshError =
              'Review posted, but the latest reviews could not be loaded. $message';
      }
      if (store case Failure(:final message)) {
        // The buyer-review summary can be fresh while the shop's composite
        // score is still the one this screen opened with. Say so rather than
        // leaving two apparently current figures with no explanation.
        refreshError ??=
            'Review posted, but the store score could not be refreshed. $message';
      }
      if (store case Success(:final data)) _store = data;
      _error = refreshError;
    });
  }

  void _retry() {
    // A retry after a post needs both reads: reviews alone update the buyer
    // count but leave the shop's composite score behind.
    if (_reviews != null && widget.repository != null) {
      _refreshAfterReview();
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    _fetch();
  }

  /// Rate this shop: the review screen scoped to this shop's deals, so the
  /// picker can only offer products it actually sold. A review is the
  /// seller's and the shop's at once (backend reviews/service.py).
  Future<void> _rateStore() async {
    final wrote = await Navigator.pushNamed(context, '/review', arguments: {
      'store_id': _store.id,
      'seller_name': _store.name,
    });
    if (!mounted || wrote != true) return;
    await _refreshAfterReview();
  }

  Future<void> _share() async {
    final outcome = await StoreShare().share(_store, ShareDestination.more);
    if (!mounted || outcome == ShareOutcome.shared) return;
    ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Store link copied')));
  }

  void _scrollTop() {
    if (_scroll.hasClients) {
      _scroll.animateTo(0, duration: BrokaMotion.quick, curve: Curves.easeOutCubic);
    }
  }

  /// Message the store: the store-general direct chat with the owner.
  Future<void> _messageStore() async {
    if (!await requireAuth(context, reason: 'to message this store')) return;
    if (!mounted) return;
    Navigator.pushNamed(context, '/direct-chat', arguments: {
      'storeId': _store.id,
      'storeName': _store.name,
      if (_store.logoSource != null) 'storeLogo': _store.logoSource,
      'role': 'buyer',
    });
  }

  /// A category chip: the shop's catalogue filtered by that department.
  void _openCategory(String category) => Navigator.of(context).pushNamed('/store-view',
      arguments: {'storeId': _store.id, 'slug': _store.slug, 'category': category});

  /// "Go to store home": back to the shop when it is under this screen,
  /// otherwise the shop itself.
  void _openStoreHome() {
    final nav = Navigator.of(context);
    if (nav.canPop()) {
      nav.pop();
      return;
    }
    nav.pushNamed('/store-view', arguments: {'storeId': _store.id, 'slug': _store.slug});
  }

  void _openCart() => openStoreCart(context,
      storeId: _store.id, storeName: _store.name, animateBackground: widget.animateBackground);

  Future<void> _reportStore() async {
    final repository = widget.repository;
    if (repository == null) return;
    if (!await requireAuth(context, reason: 'to report a store')) return;
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (_) => _ReportStoreDialog(store: _store, repository: repository),
    );
  }

  @override
  Widget build(BuildContext context) {
    final store = _store;
    final cart = _cart;
    final showDock = cart != null;
    // Room under the last card for the dock: the body runs behind it.
    final bottomSpace = 32.0 + (showDock ? 84.0 : 0.0);
    return Scaffold(
      backgroundColor: BrokaColors.bg,
      extendBody: showDock,
      body: ConstellationBackground(
        animate: widget.animateBackground,
        // Same full-strength constellation as chat and the shop: cards are
        // translucent enough to show the mesh without losing contrast.
        intensity: 1.0,
        child: CustomScrollView(
          key: const Key('store-details-list'),
          controller: _scroll,
          slivers: [
            StoreTopBar(store: store, onShare: _share, onDetails: _scrollTop),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
              sliver: SliverList(delegate: SliverChildListDelegate([
                _Crumbs(storeName: store.name, onTap: _openStoreHome),
                const SizedBox(height: 14),
                const _DetailsTitle('Store details'),
                const SizedBox(height: 18),
                StoreDetailsView(
                  store: store,
                  openUrl: widget.openUrl,
                  reviews: _reviews,
                  reviewsLoading: _loading,
                  reviewsError: _error,
                  onRetryReviews: _retry,
                  reviewableDeals: _reviews?.viewer?.unreviewedCount ?? 0,
                  // A refresh warning means the reviews payload under this
                  // button may predate the review just posted. Hide the stale
                  // invitation until the retry succeeds; the server's
                  // uniqueness guard is the backstop, not something the UI
                  // should make a buyer rely on.
                  onRateStore: _error != null ||
                          (_reviews?.viewer?.unreviewedCount ?? 0) == 0
                      ? null
                      : _rateStore,
                  onOpenCategory: _openCategory,
                  onOpenStoreHome: _openStoreHome,
                  onReportStore: widget.repository != null && store.isActive ? _reportStore : null,
                  advanceSummaryPhotos: widget.animateBackground,
                  locate: widget.locate,
                ),
              ])),
            ),
            const SliverToBoxAdapter(child: StorePoweredFooter()),
            SliverToBoxAdapter(child: SizedBox(height: bottomSpace)),
          ],
        ),
      ),
      bottomNavigationBar: showDock
          ? StoreBottomNav(
              selected: StoreDockTab.home,
              cartCount: cart.count,
              onHome: _scrollTop,
              onShop: _openStoreHome,
              onMessages: store.isActive ? _messageStore : null,
              onCart: store.isActive ? _openCart : null,
            )
          : null,
    );
  }
}

/// store name > About, set as an instrument readout on one line.
class _Crumbs extends StatelessWidget {
  const _Crumbs({required this.storeName, required this.onTap});
  final String storeName;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    const style = TextStyle(
      color: Color(0xFF6B7A9E),
      fontFamily: 'monospace',
      fontSize: 10.5,
      letterSpacing: 0.6,
      height: 1.2,
    );
    return Row(key: const Key('store-details-crumbs'), children: [
      Flexible(
        child: GestureDetector(
          onTap: onTap,
          behavior: HitTestBehavior.opaque,
          child: Text(storeName.toUpperCase(),
              maxLines: 1, overflow: TextOverflow.ellipsis, style: style),
        ),
      ),
      const Padding(
        padding: EdgeInsets.symmetric(horizontal: 6),
        child: Icon(Icons.chevron_right_rounded,
            size: 14, color: Color(0xB38B75FF)),
      ),
      const Text('ABOUT',
          maxLines: 1, style: TextStyle(
              color: BrokaColors.textHigh,
              fontFamily: 'monospace',
              fontSize: 10.5,
              letterSpacing: 0.6,
              height: 1.2,
              fontWeight: FontWeight.w600)),
    ]);
  }
}

/// The page's title: "Store details" in the hologram, as on the web page.
class _DetailsTitle extends StatelessWidget {
  const _DetailsTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final size = (width * 0.105).clamp(38.0, 76.0);
    return ShaderMask(
      blendMode: BlendMode.srcIn,
      shaderCallback: (rect) => _helloGradient.createShader(rect),
      child: Text(text,
          style: TextStyle(
            color: Colors.white,
            fontFamily: 'Georgia',
            fontSize: size,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.055 * size,
            height: 0.98,
          )),
    );
  }
}

class StoreDetailsView extends StatelessWidget {
  const StoreDetailsView({
    super.key,
    required this.store,
    this.openUrl,
    this.reviews,
    this.reviewsLoading = false,
    this.reviewsError,
    this.onRetryReviews,
    this.reviewableDeals = 0,
    this.onRateStore,
    this.onOpenCategory,
    this.onOpenStoreHome,
    this.onReportStore,
    this.advanceSummaryPhotos = false,
    this.locate,
  });

  final Store store;

  /// Injected GPS reader for the Location distance button. Tests pass a fake;
  /// the app leaves it null and asks the device (only prompting when the
  /// buyer taps "Show distance from you").
  final StoreLocator? locate;

  /// Opens a mailto:, tel: or maps link. Defaults to the system handler;
  /// tests pass their own.
  final Future<bool> Function(Uri uri)? openUrl;

  /// The owner's buyer reviews. Null while they are on their way (or when
  /// the screen wasn't given a repository at all).
  final StoreReviews? reviews;
  final bool reviewsLoading;
  final String? reviewsError;

  /// Loads the reviews again after a failure.
  final VoidCallback? onRetryReviews;

  /// How many of the signed-in buyer's unreviewed deals are on this shop's
  /// products. Zero (or a null [onRateStore]) hides the button.
  final int reviewableDeals;

  /// Opens the review form scoped to this shop. Null for anyone the backend
  /// would refuse - a review needs a deal.
  final VoidCallback? onRateStore;

  /// A category chip: opens the shop filtered by that department.
  final ValueChanged<String>? onOpenCategory;

  /// "Go to store home" and the crumb.
  final VoidCallback? onOpenStoreHome;

  /// "Report store" under the seller card. Null hides the button.
  final VoidCallback? onReportStore;

  /// Whether the summary's photo backdrop moves on by itself.
  final bool advanceSummaryPhotos;

  Future<void> _open(BuildContext context, Uri uri) async {
    final messenger = ScaffoldMessenger.of(context);
    var ok = false;
    try {
      ok = await (openUrl ?? (u) => launchUrl(u, mode: LaunchMode.externalApplication))(uri);
    } catch (_) {}
    if (!ok) {
      messenger.showSnackBar(const SnackBar(content: Text("Couldn't open that on this phone")));
    }
  }

  /// wa.me link for the store's opt-in WhatsApp number (backend already
  /// normalises it to E.164, e.g. +254712345678 -> wa.me/254712345678), with
  /// the same greeting the web storefront's WhatsApp button sends.
  static Uri? _whatsappUri(String? phone, String storeName) {
    final raw = (phone ?? '').trim();
    if (raw.isEmpty || RegExp(r'[a-z]', caseSensitive: false).hasMatch(raw)) {
      return null;
    }
    final body = raw.startsWith('+') ? raw.substring(1) : raw;
    final digits = body.replaceAll(RegExp(r'[\s\-().]'), '');
    if (!RegExp(r'^\d{9,15}$').hasMatch(digits)) return null;
    final text = Uri.encodeComponent(
        'Hello $storeName, I found your store on BROKA and would like to ask a question.');
    return Uri.parse('https://wa.me/$digits?text=$text');
  }

  Future<void> _copy(BuildContext context, String text, String what) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!context.mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text('$what copied')));
  }

  @override
  Widget build(BuildContext context) {
    final description = store.description?.trim() ?? '';
    final photos = store.shopPhotos;
    final email = store.businessEmail != null && store.businessEmailVerified
        ? store.businessEmail!
        : null;
    final phone = store.publicPhone?.trim();
    final area = store.locationLine ?? (store.country.trim().isEmpty ? null : store.country);
    final landmark = (store.locationDescription ?? '').trim();
    final mapQuery = [landmark, store.subcounty?.trim() ?? '', store.county?.trim() ?? '',
        store.country.trim()].where((s) => s.isNotEmpty).join(', ');
    final hours = store.openingHours;
    final hasHours = !store.isVirtual && store.openingHoursAvailable && hours != null;
    final sellCategories = [
      ...{...store.categories.map((c) => c.trim()).where((c) => c.isNotEmpty)},
      if (store.categories.every((c) => c.trim().isEmpty) &&
          (store.category?.trim().isNotEmpty ?? false))
        store.category!.trim(),
    ];

    final main = [
      if (store.rating != null) ...[
        _section('Store score', _StoreRatingCard(
          store: store,
          reviewCount: reviews?.summary.count ?? store.reviewCount,
          reply: responseTimeLabel(reviews?.sellerStanding?.responseMinutes ??
              (reviews == null ? store.responseMinutes : null)),
        )),
        const SizedBox(height: 26),
      ],
      _section('The seller', _OwnerCard(store: store, onReport: onReportStore)),
      if (reviews != null || reviewsLoading || reviewsError != null) ...[
        const SizedBox(height: 26),
        _section('Buyer reviews', _ReviewsSection(
          reviews: reviews,
          loading: reviewsLoading,
          error: reviewsError,
          onRetry: onRetryReviews,
          reviewableDeals: reviewableDeals,
          onRate: onRateStore,
        )),
      ],
      if (description.isNotEmpty) ...[
        const SizedBox(height: 26),
        _section('About the store', _card(child: Text(description,
            style: const TextStyle(color: BrokaColors.textMid, fontSize: 15, height: 1.7)))),
      ],
    ];

    final side = [
      if (hasHours) ...[
        _section('Opening hours', _OpeningHoursCard(store: store)),
        const SizedBox(height: 26),
      ],
      _section('Store info', _StoreInfoCard(
        store: store,
        onCopyLink: () => _copy(context, store.url, 'Store link'),
      )),
      const SizedBox(height: 26),
      _section('Buying safely', _BuyingSafelyCard(
        onPayWithEscrow: () => showSafePaymentSheet(context, openUrl: openUrl),
        paymentsShown: paymentsShown,
      )),
    ];

    final wideColumns = MediaQuery.sizeOf(context).width >= 1000;

    return Column(key: const Key('store-details'),
        crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _Summary(store: store, advancePhotos: advanceSummaryPhotos),
      if (photos.isNotEmpty && !store.isVirtual) ...[
        const SizedBox(height: 26),
        _section('Photos of the shop', _PhotoStrip(photos: photos, storeName: store.name)),
      ],
      if (store.isVirtual) ...[
        const SizedBox(height: 26),
        _section('Delivery and service area', _card(
          key: const Key('store-delivery'),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _IconLine(
              icon: Icons.local_shipping_outlined,
              strong: true,
              text: store.deliveryCoverageLabel ?? 'Where it delivers: ask the store',
            ),
            if ((store.deliveryNote ?? '').trim().isNotEmpty) ...[
              const SizedBox(height: 6),
              Text(store.deliveryNote!.trim(), style: const TextStyle(
                  color: BrokaColors.textHigh, fontSize: 13.5, fontWeight: FontWeight.w600)),
            ],
            const SizedBox(height: 6),
            const Text(
              'This is an online store: there is no shop to visit. Agree delivery or '
              'collection with the seller in the product chat.',
              style: TextStyle(color: BrokaColors.textMid, fontSize: 13.5, height: 1.55),
            ),
          ]),
        )),
      ] else ...[
        const SizedBox(height: 26),
        _section('Location', _card(
          key: const Key('store-location'),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            _IconLine(
              icon: Icons.place_outlined,
              strong: landmark.isEmpty,
              text: area ?? '',
            ),
            if (landmark.isNotEmpty) ...[
              const SizedBox(height: 4),
              Text(landmark, style: const TextStyle(
                  color: BrokaColors.textHigh, fontSize: 13.5, fontWeight: FontWeight.w600)),
            ],
            _LocationDistance(store: store, locate: locate),
            if (mapQuery.isNotEmpty && mapQuery != store.country.trim())
              Align(
                alignment: Alignment.centerLeft,
                child: GestureDetector(
                  key: const Key('store-open-map'),
                  behavior: HitTestBehavior.opaque,
                  onTap: () => _open(context, Uri.https('www.google.com', '/maps/search/',
                      {'api': '1', 'query': mapQuery})),
                  child: const Padding(
                    padding: EdgeInsets.only(top: 10),
                    child: Text('Find it on the map', style: TextStyle(
                        color: _link, fontSize: 14, fontWeight: FontWeight.w600)),
                  ),
                ),
              ),
          ]),
        )),
      ],
      const SizedBox(height: 26),
      _section('Contact', _ContactCard(
        email: email,
        phone: phone == null || phone.isEmpty ? null : phone,
        onEmail: email == null ? null : () => _open(context, Uri(scheme: 'mailto', path: email)),
        onPhone: phone == null || phone.isEmpty ? null : () => _open(context, Uri(scheme: 'tel', path: phone)),
        whatsappUri: _whatsappUri(store.whatsappPhone, store.name),
        onWhatsapp: () {
          final uri = _whatsappUri(store.whatsappPhone, store.name);
          if (uri != null) _open(context, uri);
        },
      )),
      if (sellCategories.isNotEmpty) ...[
        const SizedBox(height: 26),
        _section('Categories', _card(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Wrap(spacing: 8, runSpacing: 8, children: [
              for (final cat in sellCategories)
                _CategoryChip(
                  key: Key('store-category-chip-$cat'),
                  label: cat,
                  onTap: onOpenCategory == null ? null : () => onOpenCategory!(cat),
                ),
            ]),
            const SizedBox(height: 14),
            Material(
              color: const Color(0xFF6B52E8),
              borderRadius: BorderRadius.circular(14),
              child: InkWell(
                key: const Key('store-home-button'),
                borderRadius: BorderRadius.circular(14),
                onTap: onOpenStoreHome ?? () => Navigator.of(context).maybePop(),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  child: const Row(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.home_outlined, color: Colors.white, size: 17),
                    SizedBox(width: 8),
                    Flexible(child: Text('Go to store home',
                        style: TextStyle(color: Colors.white, fontSize: 14,
                            fontWeight: FontWeight.w600))),
                  ]),
                ),
              ),
            ),
          ]),
        )),
      ],
      const SizedBox(height: 26),
      if (wideColumns)
        Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Expanded(flex: 3, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: main)),
          const SizedBox(width: 30),
          Expanded(flex: 2, child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: side)),
        ])
      else ...[
        ...main,
        const SizedBox(height: 26),
        ...side,
      ],
    ]);
  }
}

// ── Section pieces ──────────────────────────────────────────────────────────

Widget _section(String title, Widget child) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [_label(title), child],
    );

/// A section's label: an instrument label behind a lit tick and a fading
/// rule, as on the web page.
Widget _label(String text) => Padding(
      padding: const EdgeInsets.only(bottom: 12, left: 2),
      child: Row(children: [
        Container(
          width: 22,
          height: 2,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(2),
            gradient: const LinearGradient(colors: [Color(0xFFA48BFF), Color(0xFF54D7E9)]),
            boxShadow: [BoxShadow(color: const Color(0xFF8B75FF).withOpacity(0.9), blurRadius: 12)],
          ),
        ),
        const SizedBox(width: 10),
        Text(text.toUpperCase(), style: const TextStyle(
            color: _cyanText, fontFamily: 'monospace', fontSize: 11,
            letterSpacing: 2.4, height: 1.2)),
        const SizedBox(width: 12),
        Expanded(
          child: Container(
            height: 1,
            decoration: BoxDecoration(
              gradient: LinearGradient(
                  colors: [Colors.white.withOpacity(0.16), Colors.transparent]),
            ),
          ),
        ),
      ]),
    );

Widget _card({Key? key, required Widget child,
        EdgeInsets padding = const EdgeInsets.symmetric(horizontal: 20, vertical: 18)}) =>
    Container(
      key: key,
      padding: padding,
      decoration: BoxDecoration(
        color: _cardColor,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: Colors.white.withOpacity(0.08)),
        boxShadow: [BoxShadow(color: Colors.black.withOpacity(0.35), blurRadius: 20,
            offset: const Offset(0, 10))],
      ),
      child: child,
    );

class _IconLine extends StatelessWidget {
  const _IconLine({required this.icon, required this.text, this.strong = false});
  final IconData icon;
  final String text;
  final bool strong;

  @override
  Widget build(BuildContext context) => Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Icon(icon, size: 16, color: _cyanText),
        ),
        const SizedBox(width: 8),
        Expanded(child: Text(text, style: TextStyle(
            color: strong ? BrokaColors.textHigh : BrokaColors.textMid,
            fontSize: 13.5,
            height: 1.55,
            fontWeight: strong ? FontWeight.w600 : FontWeight.w400))),
      ]);
}

/// Which store this is, so the screen stands on its own when a link
/// opened it straight away: its cover photos behind, its logo, name, what
/// it sells and where, open or taking a break.
class _Summary extends StatelessWidget {
  const _Summary({required this.store, required this.advancePhotos});
  final Store store;
  final bool advancePhotos;

  @override
  Widget build(BuildContext context) {
    final photos = store.shopPhotos;
    final category = store.category?.trim().isNotEmpty == true
        ? store.category
        : (store.categories.isNotEmpty ? store.categories.first : null);
    final summaryLine = [
      if (category != null && category.trim().isNotEmpty) category.trim(),
      if (store.isVirtual) store.deliveryCoverageLabel else store.locationLine,
    ].whereType<String>().where((s) => s.isNotEmpty).join(' · ');
    final statusColor = store.isActive ? _successText : _starGold;
    final statusBg = store.isActive ? BrokaColors.success : BrokaColors.warning;
    final statusText = store.isActive ? 'Open' : 'Taking a break';
    final hours = store.openingHours;
    final showOpenLabel = !store.isVirtual && store.openingHoursAvailable && hours != null;
    final openStatus = store.liveOpenStatus;
    final width = MediaQuery.sizeOf(context).width;
    final narrow = width < 640;

    final logo = _SummaryLogo(store: store);
    final body = Column(crossAxisAlignment: CrossAxisAlignment.start, mainAxisSize: MainAxisSize.min,
        children: [
      Text(store.name, maxLines: 2, overflow: TextOverflow.ellipsis,
          style: const TextStyle(color: Colors.white, fontFamily: 'Georgia',
              fontSize: 24, fontWeight: FontWeight.w700, letterSpacing: -0.84, height: 1.12)),
      if (summaryLine.isNotEmpty) ...[
        const SizedBox(height: 4),
        Text(summaryLine, maxLines: 2, overflow: TextOverflow.ellipsis,
            style: const TextStyle(color: Color(0xFFC5CADA), fontSize: 13.5, height: 1.4)),
      ],
      const SizedBox(height: 4),
      Text(store.isVirtual ? 'Online store · no shop to visit' : 'Physical store',
          style: const TextStyle(color: Color(0xFFC5CADA), fontSize: 13.5, height: 1.4)),
      const SizedBox(height: 8),
      Container(
        key: const Key('store-details-type'),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
        decoration: BoxDecoration(
          color: statusBg.withOpacity(0.12),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
              color: statusBg.withOpacity(store.isActive ? 0.5 : 0.55)),
        ),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Container(width: 6, height: 6, decoration: BoxDecoration(
              color: statusColor, shape: BoxShape.circle,
              boxShadow: [BoxShadow(color: statusColor, blurRadius: 8)])),
          const SizedBox(width: 7),
          Text(statusText, style: TextStyle(color: statusColor, fontSize: 12,
              fontWeight: FontWeight.w700, height: 1.2)),
        ]),
      ),
      if (showOpenLabel) ...[
        const SizedBox(height: 6),
        Text(openStatus.label, key: const Key('store-details-open-status'),
            style: TextStyle(
                color: openStatus.isOpen ? _successText : BrokaColors.textMid,
                fontSize: 13.5, height: 1.4)),
      ],
    ]);

    return Container(
      key: const Key('store-details-summary'),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(26),
        color: const Color(0xFF0A0E1D),
        boxShadow: [BoxShadow(color: const Color(0xFF8B75FF).withOpacity(0.22),
            blurRadius: 44, offset: const Offset(0, 18))],
      ),
      child: Stack(children: [
        if (photos.isNotEmpty) ...[
          Positioned.fill(child: Opacity(opacity: 0.65,
              child: _SummaryBanner(photos: photos, autoAdvance: advancePhotos))),
          Positioned.fill(child: IgnorePointer(child: DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.centerLeft, end: Alignment.centerRight,
                colors: const [Color(0xEB070914), Color(0xAD070914), Color(0x38070914)],
                stops: const [0.0, 0.46, 1.0],
              ),
            ),
          ))),
        ],
        Container(
          constraints: const BoxConstraints(minHeight: 160),
          padding: EdgeInsets.all(narrow ? 20 : 28),
          decoration: photos.isNotEmpty
              ? BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.bottomCenter, end: Alignment.topCenter,
                    colors: const [Color(0x5C070914), Color(0x00070914)],
                    stops: const [0.0, 0.55],
                  ),
                )
              : null,
          child: narrow
              ? Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  logo, const SizedBox(height: 14), body,
                ])
              : Row(children: [logo, const SizedBox(width: 20), Expanded(child: body)]),
        ),
      ]),
    );
  }
}

/// The store's own logo, or BROKA's when it uploaded none: a lit gradient
/// ring around a dark tile, as on the web page.
class _SummaryLogo extends StatelessWidget {
  const _SummaryLogo({required this.store});
  final Store store;

  @override
  Widget build(BuildContext context) {
    final source = store.logoSource;
    final width = MediaQuery.sizeOf(context).width;
    final size = width < 640 ? 72.0 : 88.0;
    final outer = size * 0.30;
    return Container(
      width: size,
      height: size,
      padding: const EdgeInsets.all(2),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(outer),
        gradient: const SweepGradient(
          colors: [Color(0xFF8B75FF), Color(0xFF54D7E9), Color(0xFF608CFF),
            Color(0xFFB9A8FF), Color(0xFF8B75FF)],
        ),
        boxShadow: [BoxShadow(color: const Color(0xFF8B75FF).withOpacity(0.55),
            blurRadius: 28, offset: const Offset(0, 14))],
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(outer - 2),
        child: Container(
          color: const Color(0xFF090C19),
          child: source != null
              ? BrokaImage(source, fit: BoxFit.cover, placeholder: const BrokaDefaultLogo())
              : const BrokaDefaultLogo(),
        ),
      ),
    );
  }
}

/// The cover and shop photos behind the summary card: one at a time,
/// sideways, advancing on their own unless the phone asked for less motion.
class _SummaryBanner extends StatefulWidget {
  const _SummaryBanner({required this.photos, required this.autoAdvance});
  final List<({String thumb, String large})> photos;
  final bool autoAdvance;

  @override
  State<_SummaryBanner> createState() => _SummaryBannerState();
}

class _SummaryBannerState extends State<_SummaryBanner> {
  static const _advanceEvery = Duration(milliseconds: 4500);
  final _pages = PageController();
  Timer? _timer;
  int _page = 0;

  int get _count => widget.photos.length;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final reduced = MediaQuery.disableAnimationsOf(context);
    _schedule(reduced);
  }

  @override
  void dispose() {
    _timer?.cancel();
    _pages.dispose();
    super.dispose();
  }

  void _schedule(bool reduced) {
    _timer?.cancel();
    _timer = null;
    if (!widget.autoAdvance || reduced || _count < 2) return;
    _timer = Timer.periodic(_advanceEvery, (_) {
      if (!mounted || !_pages.hasClients) return;
      _pages.animateToPage((_page + 1) % _count,
          duration: const Duration(milliseconds: 680), curve: Curves.easeOutCubic);
    });
  }

  @override
  Widget build(BuildContext context) {
    if (_count == 0) return const SizedBox.shrink();
    return Stack(fit: StackFit.expand, children: [
      PageView.builder(
        key: const Key('store-details-banner-pages'),
        controller: _pages,
        itemCount: _count,
        onPageChanged: (i) => setState(() => _page = i),
        itemBuilder: (_, i) => BrokaImage(widget.photos[i].large, fit: BoxFit.cover,
            placeholder: Container(color: const Color(0xFF0A0E1D))),
      ),
      if (_count > 1)
        Positioned(
          right: 14, bottom: 10,
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            for (var i = 0; i < _count; i++)
              Container(
                width: 6, height: 6,
                margin: const EdgeInsets.symmetric(horizontal: 2),
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: Colors.white.withOpacity(i == _page ? 0.95 : 0.35),
                ),
              ),
          ]),
        ),
    ]);
  }
}

/// The shop's own rating, shown above the seller's record.
///
/// Two different numbers, deliberately: the store is rated on its own
/// reviews, its own reply time and how long it has traded (backend
/// stores/rating.py); the seller card below is about the person. A buyer
/// deciding whether to buy from this shop cares about the shop first.
class _StoreRatingCard extends StatelessWidget {
  const _StoreRatingCard({required this.store, required this.reviewCount, this.reply});
  final Store store;
  final int reviewCount;
  final String? reply;

  @override
  Widget build(BuildContext context) {
    final reviews = reviewCount;
    return _card(
      key: const Key('store-rating'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ShaderMask(
          blendMode: BlendMode.srcIn,
          shaderCallback: (rect) => const LinearGradient(
            colors: [Colors.white, Color(0xFFE9E3FF), Color(0xFFB6C8FF), Color(0xFF98ECF6)],
          ).createShader(rect),
          child: Text(store.rating!.toStringAsFixed(1), style: const TextStyle(
              color: Colors.white, fontFamily: 'Georgia', fontSize: 46,
              fontWeight: FontWeight.w700, height: 1.0, letterSpacing: -1.8)),
        ),
        // The scale is part of the figure: 6.5 beside five stars must not
        // read as 6.5/5.
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text('/10', style: const TextStyle(color: Color(0xFF6B7A9E),
              fontSize: 14, fontWeight: FontWeight.w600)),
        ),
        const SizedBox(height: 8),
        // 0-10 in, stars out: 6.5/10 is 3.25/5.
        RatingStars(
          key: const Key('store-score-stars'),
          value: starsFromStoreScore(store.rating!),
          size: 16,
          color: _starGold,
          semanticLabel: 'Store score ${store.rating!.toStringAsFixed(1)} out of 10',
        ),
        const SizedBox(height: 14),
        Text(
            reviews == 0 ? 'No buyer reviews yet' : '${_reviewCount(reviews)} so far',
            key: const Key('store-rating-count'),
            style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13.5,
                fontWeight: FontWeight.w600)),
        const SizedBox(height: 6),
        const Text(
            "Built from this shop's buyer reviews, how fast it answers and how long it has "
            "traded on BROKA. Different from the seller's buyer rating below, which is out of 5.",
            style: TextStyle(color: BrokaColors.textMid, fontSize: 13.5, height: 1.55)),
        if (reply != null) ...[
          const SizedBox(height: 8),
          Row(key: const Key('store-rating-reply'), children: [
            const Icon(Icons.schedule_rounded, size: 15, color: _cyanText),
            const SizedBox(width: 7),
            Expanded(child: Text(reply!, style: const TextStyle(
                color: BrokaColors.textMid, fontSize: 13.5))),
          ]),
        ],
      ]),
    );
  }
}

class _OwnerCard extends StatelessWidget {
  const _OwnerCard({required this.store, this.onReport});
  final Store store;
  final VoidCallback? onReport;

  @override
  Widget build(BuildContext context) {
    final owner = store.owner;
    final name = owner?.name ?? 'The owner of ${store.name}';
    final verified = owner?.verified ?? false;
    final deals = owner?.completedDeals ?? 0;
    final since = owner?.memberSince;
    final reviews = owner?.reviewCount ?? 0;
    // Buyer reviews, not deals: a seller with a hundred deals and no review
    // has no average to show. The old gate on deals let the legacy 5.0
    // default through as a perfect score (backend reviews/stats.py).
    final rating = reviews > 0 ? owner?.rating : null;

    return _card(
      key: const Key('store-owner'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          _ownerAvatar(owner?.profilePhoto, name),
          const SizedBox(width: 14),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 16,
                    fontWeight: FontWeight.w700)),
            const SizedBox(height: 3),
            Row(children: [
              Icon(verified ? Icons.verified_rounded : Icons.info_outline_rounded, size: 16,
                  color: verified ? _successText : BrokaColors.textMid),
              const SizedBox(width: 5),
              Flexible(child: Text(verified ? 'Verified seller' : 'Not verified yet',
                  style: TextStyle(color: verified ? _successText : BrokaColors.textMid,
                      fontSize: 12.5, fontWeight: FontWeight.w600))),
            ]),
          ])),
        ]),
        const SizedBox(height: 16),
        // The seller's record in three numbers, side by side, each with
        // what it counts under it.
        IntrinsicHeight(
          child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          _fact(
            key: const Key('owner-deals'),
            icon: Icons.handshake_outlined,
            iconColor: _cyanText,
            value: '$deals',
            label: deals == 1 ? 'Deal done' : 'Deals done',
          ),
          const SizedBox(width: 8),
          _fact(
            key: const Key('owner-rating'),
            icon: Icons.star_rounded,
            iconColor: _starGold,
            // /5 is the buyer-review scale, and it is spelled out so it
            // cannot be read as the shop's 0-10 score two sections up.
            value: rating != null ? '${rating.toStringAsFixed(1)}/5' : 'New',
            label: rating != null
                ? (reviews == 1 ? 'Rating · 1 review' : 'Rating · $reviews reviews')
                : 'No reviews yet',
          ),
          const SizedBox(width: 8),
          _fact(
            key: const Key('owner-since'),
            icon: Icons.calendar_month_outlined,
            iconColor: _cyanText,
            value: since != null ? '${since.year}' : '–',
            label: 'On BROKA since',
          ),
          ]),
        ),
        if (onReport != null) ...[
          const SizedBox(height: 18),
          // Matches the web's .reportButton (store-owner-report.module.css):
          // a dim left-aligned text link read as a caption, so buyers never
          // found the way to report a store.
          SizedBox(
            width: double.infinity,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: const Key('store-report'),
                onTap: onReport,
                borderRadius: BorderRadius.circular(14),
                child: Ink(
                  padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
                  decoration: BoxDecoration(
                    color: const Color(0x1FF43F5E),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: const Color(0x6BF43F5E)),
                  ),
                  child: const Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.flag_outlined, size: 16, color: Color(0xFFFDA4AF)),
                      SizedBox(width: 7),
                      Text('Report store', style: TextStyle(
                        color: Color(0xFFFECDD3), fontSize: 13.5,
                        fontWeight: FontWeight.w700,
                      )),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ]),
    );
  }

  Widget _fact({
    required Key key,
    required IconData icon,
    required Color iconColor,
    required String value,
    required String label,
  }) =>
      Expanded(
        child: Container(
          key: key,
          padding: const EdgeInsets.symmetric(vertical: 14, horizontal: 6),
          decoration: BoxDecoration(
            color: const Color(0x8003040A),
            borderRadius: BorderRadius.circular(16),
            border: Border.all(color: BrokaColors.border),
          ),
          child: Column(children: [
            Icon(icon, size: 18, color: iconColor),
            const SizedBox(height: 4),
            Text(value, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textHigh,
                    fontFamily: 'Georgia', fontSize: 18, fontWeight: FontWeight.w700)),
            const SizedBox(height: 4),
            Text(label, maxLines: 2, textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: Color(0xFF6B7A9E), fontSize: 11.5, height: 1.2)),
          ]),
        ),
      );
}

/// The shop's buyer reviews: the star summary, the reply time, and the
/// reviews themselves - and, for a buyer with a deal on one of its
/// products, the way in to write one. The empty state says how reviews come
/// to exist at all (a deal, never a chat), because "no reviews yet" on a
/// new shop should not read as a broken feature.
class _ReviewsSection extends StatelessWidget {
  const _ReviewsSection({
    this.reviews,
    required this.loading,
    this.error,
    this.onRetry,
    this.reviewableDeals = 0,
    this.onRate,
  });

  final StoreReviews? reviews;
  final bool loading;
  final String? error;
  final VoidCallback? onRetry;

  /// The buyer's unreviewed deals on this shop's products; zero hides the
  /// button. See StoreDetailsView.reviewableDeals.
  final int reviewableDeals;
  final VoidCallback? onRate;

  @override
  Widget build(BuildContext context) {
    final data = reviews;
    if (data == null) {
      if (error != null) {
        return _card(
          key: const Key('store-reviews-error'),
          child: Row(children: [
            const Icon(Icons.cloud_off_rounded, color: BrokaColors.warning, size: 22),
            const SizedBox(width: 12),
            Expanded(child: Text(error!, style: const TextStyle(
                color: BrokaColors.textMid, fontSize: 13, height: 1.45))),
            if (onRetry != null)
              TextButton(
                key: const Key('store-reviews-retry'),
                onPressed: onRetry,
                style: TextButton.styleFrom(foregroundColor: _link),
                child: const Text('Retry'),
              ),
          ]),
        );
      }
      if (loading) {
        return _card(
          key: const Key('store-reviews-loading'),
          child: const Row(children: [
            SizedBox(width: 18, height: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: _link)),
            SizedBox(width: 12),
            Expanded(child: Text('Loading buyer reviews...', style: TextStyle(
                color: BrokaColors.textMid, fontSize: 13))),
          ]),
        );
      }
      return const SizedBox.shrink();
    }

    final summary = data.summary;
    final reply = responseTimeLabel(data.sellerStanding?.responseMinutes);
    final band = data.sellerStanding?.responseBand ?? StandingBand.unknown;
    final refreshError = error;
    final refreshWarning = refreshError == null
        ? null
        : _card(
            key: const Key('store-reviews-refresh-error'),
            child: Row(children: [
              const Icon(Icons.cloud_off_rounded,
                  color: BrokaColors.warning, size: 22),
              const SizedBox(width: 12),
              Expanded(
                child: Text(refreshError,
                    style: const TextStyle(
                        color: BrokaColors.textMid, fontSize: 13, height: 1.45)),
              ),
              if (onRetry != null)
                TextButton(
                  key: const Key('store-reviews-refresh-retry'),
                  onPressed: onRetry,
                  style: TextButton.styleFrom(foregroundColor: _link),
                  child: const Text('Retry'),
                ),
            ]),
          );
    if (summary.count == 0) {
      return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        if (refreshWarning != null) ...[
          refreshWarning,
          const SizedBox(height: 8),
        ],
        _card(
          key: const Key('store-reviews-empty'),
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            const Text('No reviews yet', style: TextStyle(
                color: BrokaColors.textHigh, fontSize: 14, fontWeight: FontWeight.w700)),
            const SizedBox(height: 6),
            const Text("Reviews come from buyers who had a deal on this store's products, "
                'or a conversation with the seller. Yours will help the next buyer.',
                style: TextStyle(color: BrokaColors.textMid, fontSize: 13.5, height: 1.55)),
            if (reply != null) ...[
              const SizedBox(height: 10),
              _replyLine(reply, band),
            ],
            if (_canRate) ...[
              const SizedBox(height: 12),
              _rateButton(),
            ] else if (_viewerNote() != null) ...[
              const SizedBox(height: 12),
              _viewerNote()!,
            ],
          ]),
        ),
      ]);
    }

    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (refreshWarning != null) ...[
        refreshWarning,
        const SizedBox(height: 8),
      ],
      _card(
        key: const Key('store-reviews-summary'),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Row(crossAxisAlignment: CrossAxisAlignment.center, children: [
            Column(children: [
              Row(crossAxisAlignment: CrossAxisAlignment.end, children: [
                Text((summary.average ?? 0).toStringAsFixed(1), style: const TextStyle(
                    color: BrokaColors.textHigh, fontFamily: 'Georgia', fontSize: 34,
                    fontWeight: FontWeight.w700, height: 1.0)),
                // The buyer-review scale, beside the number. The shop's
                // composite above is out of 10 and is a different figure.
                const Padding(
                  padding: EdgeInsets.only(left: 3, bottom: 4),
                  child: Text('/5', style: TextStyle(
                      color: Color(0xFF6B7A9E), fontSize: 12, fontWeight: FontWeight.w600)),
                ),
              ]),
              const SizedBox(height: 4),
              RatingStars(
                key: const Key('store-reviews-stars'),
                value: buyerStars(summary.average ?? 0),
                size: 13,
                color: _starGold,
                semanticLabel:
                    'Buyer rating ${(summary.average ?? 0).toStringAsFixed(1)} out of 5',
              ),
              const SizedBox(height: 4),
              Text(_reviewCount(summary.count),
                  style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5)),
            ]),
            const SizedBox(width: 18),
            Expanded(child: Column(children: [
              for (final star in const [5, 4, 3, 2, 1])
                Padding(
                  padding: const EdgeInsets.only(bottom: 5),
                  child: Row(children: [
                    SizedBox(width: 30, child: Row(children: [
                      Text('$star', style: const TextStyle(
                          color: BrokaColors.textMid, fontSize: 11)),
                      const SizedBox(width: 3),
                      const Icon(Icons.star_rounded, size: 10, color: _starGold),
                    ])),
                    Expanded(child: ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: Container(
                        height: 7,
                        color: Colors.white.withOpacity(0.06),
                        alignment: Alignment.centerLeft,
                        child: FractionallySizedBox(
                          widthFactor: summary.count == 0
                              ? 0
                              : (summary.countFor(star) / summary.count).clamp(0.0, 1.0),
                          child: Container(
                            decoration: const BoxDecoration(
                              gradient: LinearGradient(colors: [
                                Color(0xFF8B75FF), Color(0xFF608CFF), Color(0xFF54D7E9)]),
                            ),
                          ),
                        ),
                      ),
                    )),
                    const SizedBox(width: 10),
                    SizedBox(width: 22, child: Text('${summary.countFor(star)}',
                        textAlign: TextAlign.right,
                        style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5))),
                  ]),
                ),
            ])),
          ]),
          if (reply != null) ...[
            const SizedBox(height: 12),
            _replyLine(reply, band),
          ],
          if (_canRate) ...[
            const SizedBox(height: 12),
            _rateButton(),
          ] else if (_viewerNote() != null) ...[
            const SizedBox(height: 12),
            _viewerNote()!,
          ],
        ]),
      ),
      const SizedBox(height: 12),
      for (final review in data.reviews) _ReviewCard(review: review),
      if (summary.count > data.reviews.length)
        Padding(
          padding: const EdgeInsets.only(top: 10),
          child: Text(
              'Showing ${data.reviews.length} of ${_reviewCount(summary.count)}',
              textAlign: TextAlign.center,
              style: const TextStyle(color: BrokaColors.textMid, fontSize: 12)),
        ),
      const SizedBox(height: 12),
      const Text("Reviews come from buyers who had a deal on this store's products, "
          'or a conversation with this store that the owner answered.',
          style: TextStyle(color: Color(0xFF6B7A9E), fontSize: 12.5, height: 1.45)),
    ]);
  }

  /// Only a buyer the backend would actually accept is shown the button -
  /// a visible "Rate this store" that 403s reads as a broken shop.
  bool get _canRate => onRate != null && reviewableDeals > 0;

  Widget _rateButton() => OutlinedButton.icon(
        key: const Key('store-rate'),
        onPressed: onRate,
        icon: const Icon(Icons.star_rounded, size: 17),
        style: OutlinedButton.styleFrom(
          foregroundColor: _starGold,
          side: BorderSide(color: _starGold.withOpacity(0.65)),
          padding: const EdgeInsets.symmetric(vertical: 10),
        ),
        label: Text(
          reviewableDeals == 1
              ? 'Rate this store'
              : 'Rate this store ($reviewableDeals deals)',
          style: const TextStyle(fontSize: 12.5, fontWeight: FontWeight.w800),
        ),
      );

  Widget _replyLine(String reply, StandingBand band) {
    final color = SellerStandingTiles.bandColor(band);
    return Row(key: const Key('store-response-time'), children: [
      Icon(Icons.schedule_rounded, size: 15, color: color),
      const SizedBox(width: 6),
      Flexible(child: Text(reply, style: TextStyle(
          color: color, fontSize: 12.5, fontWeight: FontWeight.w600))),
    ]);
  }

  /// Why there is no button, when the server knows who is looking. A buyer
  /// who has reviewed everything they bought here should not be invited
  /// again; a passer-by should be told what a review actually requires.
  Widget? _viewerNote() {
    final viewer = reviews?.viewer;
    if (viewer == null) return null;
    if (viewer.alreadyReviewed) {
      return _note(
        key: const Key('store-reviews-already-reviewed'),
        icon: Icons.check_circle_outline_rounded,
        text: "You've reviewed this store. Thanks - your review is above.",
      );
    }
    if (viewer.deals.isEmpty) {
      return _note(
        key: const Key('store-reviews-ineligible'),
        icon: Icons.shopping_bag_outlined,
        text: 'Only buyers who had a deal with this store, or a chat it answered, '
            'can review it. Once you have one, you can rate it here.',
      );
    }
    return null;
  }

  Widget _note({required Key key, required IconData icon, required String text}) => Row(
        key: key,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 16, color: BrokaColors.textMid),
          const SizedBox(width: 7),
          Expanded(child: Text(text, style: const TextStyle(
              color: BrokaColors.textMid, fontSize: 12, height: 1.4))),
        ],
      );
}

class _ReviewCard extends StatelessWidget {
  const _ReviewCard({required this.review});
  final SellerReview review;

  @override
  Widget build(BuildContext context) {
    final date = _reviewDate(review.createdAt);
    final name = review.reviewerName.trim().isEmpty ? 'BROKA buyer' : review.reviewerName.trim();
    return _card(
      key: Key('store-review-${review.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 16),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            width: 36, height: 36,
            alignment: Alignment.center,
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                  begin: Alignment.topLeft, end: Alignment.bottomRight,
                  colors: [Color(0xFF7A5CF0), Color(0xFF3F7EE6), Color(0xFF34B9D6)]),
            ),
            child: Text(name[0].toUpperCase(),
                style: const TextStyle(color: Colors.white,
                    fontWeight: FontWeight.w800, fontSize: 13)),
          ),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(name, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textHigh,
                    fontWeight: FontWeight.w700, fontSize: 14)),
            if (date.isNotEmpty)
              Text(date, style: const TextStyle(color: Color(0xFF6B7A9E), fontSize: 11.5)),
          ])),
          RatingStars(
            value: buyerStars(review.rating.toDouble()),
            size: 13,
            color: _starGold,
            semanticLabel: '${review.rating} out of 5 stars',
          ),
        ]),
        if (review.comment.trim().isNotEmpty) ...[
          const SizedBox(height: 12),
          Text(review.comment.trim(), style: const TextStyle(
              color: BrokaColors.textMid, fontSize: 14, height: 1.6)),
        ],
      ]),
    );
  }
}

/// Seller avatar: the owner's real selfie inside the brand gradient ring
/// when they have one (the web StoreDetails ownerAvatar rule), and the name's
/// initial on the gradient only when there is no photo or it won't load.
Widget _ownerAvatar(String? photo, String name) {
  final fallback = Container(
    alignment: Alignment.center,
    decoration: const BoxDecoration(
      shape: BoxShape.circle,
      gradient: LinearGradient(
        begin: Alignment.topLeft, end: Alignment.bottomRight,
        colors: [Color(0xFF7A5CF0), Color(0xFF3F7EE6), Color(0xFF34B9D6)],
      ),
    ),
    child: Text(name.characters.first.toUpperCase(),
        style: const TextStyle(color: Colors.white, fontFamily: 'Georgia',
            fontSize: 22, fontWeight: FontWeight.w700)),
  );
  return Container(
    key: const Key('store-owner-avatar'),
    width: 56,
    height: 56,
    decoration: const BoxDecoration(
      shape: BoxShape.circle,
      boxShadow: [BoxShadow(color: Color(0x807A5CF0), blurRadius: 24,
          offset: Offset(0, 10))],
    ),
    child: photo == null || photo.trim().isEmpty
        ? fallback
        : Container(
            padding: const EdgeInsets.all(2),
            decoration: const BoxDecoration(
              shape: BoxShape.circle,
              gradient: LinearGradient(
                begin: Alignment.topLeft, end: Alignment.bottomRight,
                colors: [Color(0xFF7A5CF0), Color(0xFF3F7EE6), Color(0xFF34B9D6)],
              ),
            ),
            child: ClipOval(
              child: BrokaImage(photo, width: 52, height: 52, fit: BoxFit.cover,
                  placeholder: fallback),
            ),
          ),
  );
}

/// Straight-line distance and label matching backend/api/core/geo.py's
/// format_distance_km and Store._distanceLabel, so a label computed on the
/// phone reads identically to one the server sent.
double _haversineKm(double lat1, double lng1, double lat2, double lng2) {
  const toRad = math.pi / 180.0;
  final dLat = (lat2 - lat1) * toRad;
  final dLng = (lng2 - lng1) * toRad;
  final a = math.sin(dLat / 2) * math.sin(dLat / 2) +
      math.cos(lat1 * toRad) * math.cos(lat2 * toRad) *
          math.sin(dLng / 2) * math.sin(dLng / 2);
  return 6371.0 * 2 * math.atan2(math.sqrt(a), math.sqrt(1 - a));
}

String _formatDistanceKm(double km, bool approximate) {
  final String body;
  if (km < 1.0) {
    final m = (km * 1000).round();
    body = m == 1 ? '1 m from you' : '$m m from you';
  } else if (km < 10) {
    body = '${km.toStringAsFixed(1)} km from you';
  } else {
    body = '${km.toStringAsFixed(0)} km from you';
  }
  return approximate ? '≈ $body' : body;
}

/// Distance on the Location card (mirrors web's StoreDistance.tsx).
///
/// GET /stores/{id} takes no viewer coordinates, so for a shop whose payload
/// has no server distance we measure locally from the buyer's GPS fix to the
/// public approximate pin. Never prompts for permission on open: if access
/// was already granted it measures quietly, otherwise it offers a cyan pill
/// ("Show distance from you") and measures on tap.
class _LocationDistance extends StatefulWidget {
  const _LocationDistance({required this.store, this.locate});
  final Store store;
  final StoreLocator? locate;

  @override
  State<_LocationDistance> createState() => _LocationDistanceState();
}

class _LocationDistanceState extends State<_LocationDistance> {
  String? _label;
  bool _loading = false;
  String? _note;

  ({double lat, double lng})? get _target {
    final point = widget.store.mapPoint;
    if (point == null) return null;
    return point;
  }

  bool get _approximate =>
      widget.store.approxLat != null || widget.store.lat == null;

  @override
  void initState() {
    super.initState();
    _autoLocateIfGranted();
  }

  Future<void> _autoLocateIfGranted() async {
    // Device path only: an injected locator is the test's tap handler, so
    // auto-running it on open would hide the button under test.
    if (widget.locate != null) return;
    try {
      if (!await Geolocator.isLocationServiceEnabled()) return;
      final perm = await Geolocator.checkPermission();
      if (perm == LocationPermission.always ||
          perm == LocationPermission.whileInUse) {
        await _locate(askPermission: false);
      }
    } catch (_) {
      // Missing plugin in widget tests, or a platform without location.
    }
  }

  Future<void> _locate({required bool askPermission}) async {
    if (_loading) return;
    final target = _target;
    if (target == null) return;
    setState(() {
      _loading = true;
      _note = null;
    });
    try {
      ({double lat, double lng})? fix;
      if (widget.locate != null) {
        fix = await widget.locate!();
      } else {
        if (!await Geolocator.isLocationServiceEnabled()) {
          if (mounted) {
            setState(() {
              _loading = false;
              _note = 'Turn on location services to see distance from you.';
            });
          }
          return;
        }
        var perm = await Geolocator.checkPermission();
        if (perm == LocationPermission.denied && askPermission) {
          perm = await Geolocator.requestPermission();
        }
        if (perm == LocationPermission.denied ||
            perm == LocationPermission.deniedForever) {
          if (mounted) {
            setState(() {
              _loading = false;
              _note = 'Enable location access to see distance from you.';
            });
          }
          return;
        }
        final pos = await Geolocator.getCurrentPosition(
          locationSettings: const LocationSettings(
            accuracy: LocationAccuracy.medium,
            timeLimit: Duration(seconds: 10),
          ),
        );
        fix = (lat: pos.latitude, lng: pos.longitude);
      }
      if (fix == null) {
        if (mounted) {
          setState(() {
            _loading = false;
            _note = 'Enable location access to see distance from you.';
          });
        }
        return;
      }
      final km = _haversineKm(fix.lat, fix.lng, target.lat, target.lng);
      final label = _formatDistanceKm(km, _approximate);
      if (mounted) {
        setState(() {
          _label = label;
          _loading = false;
        });
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _loading = false;
          _note = "Couldn't read your location - tap to try again.";
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final server = widget.store.anyDistanceLabel;
    final label = server ?? _label;
    if (label != null) {
      return Padding(
        padding: const EdgeInsets.only(top: 8),
        child: Row(key: const Key('store-details-distance'), children: [
          const Icon(Icons.place_outlined, size: 14, color: _cyanText),
          const SizedBox(width: 7),
          Flexible(child: Text(label, style: const TextStyle(
              color: BrokaColors.textMid, fontSize: 13.5))),
        ]),
      );
    }
    if (_target == null) return const SizedBox.shrink();
    return Padding(
      padding: const EdgeInsets.only(top: 10),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        if (_note != null) ...[
          Text(_note!, key: const Key('store-distance-note'),
              style: const TextStyle(color: BrokaColors.textMid,
                  fontSize: 12.5, height: 1.4)),
          const SizedBox(height: 8),
        ],
        Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('store-show-distance'),
            onTap: _loading ? null : () => _locate(askPermission: true),
            borderRadius: BorderRadius.circular(999),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
              decoration: BoxDecoration(
                color: const Color(0x1A54D7E9),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: const Color(0x5C54D7E9)),
              ),
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (_loading)
                  const SizedBox(
                    width: 13, height: 13,
                    child: CircularProgressIndicator(
                        strokeWidth: 1.8, color: _cyanText),
                  )
                else
                  const Icon(Icons.near_me_outlined, size: 14, color: _cyanText),
                const SizedBox(width: 7),
                Flexible(child: Text(
                  _loading ? 'Checking distance…' : 'Show distance from you',
                  style: const TextStyle(color: _cyanText, fontSize: 13,
                      fontWeight: FontWeight.w600),
                )),
              ]),
            ),
          ),
        ),
      ]),
    );
  }
}

class _ContactCard extends StatelessWidget {
  const _ContactCard({this.email, this.phone, this.onEmail, this.onPhone,
      this.whatsappUri, this.onWhatsapp});
  final String? email;
  final String? phone;
  final VoidCallback? onEmail;
  final VoidCallback? onPhone;
  final Uri? whatsappUri;
  final VoidCallback? onWhatsapp;

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    if (email != null) {
      rows.add(_row(
        key: const Key('store-email'),
        label: 'Email',
        child: Tooltip(
          message: 'Email the store',
          child: GestureDetector(
            onTap: onEmail,
            behavior: HitTestBehavior.opaque,
            child: Text(email!, style: const TextStyle(color: _link,
                fontSize: 14, fontWeight: FontWeight.w600)),
          ),
        ),
      ));
    }
    if (phone != null) {
      rows.add(_row(
        key: const Key('store-phone'),
        label: 'Phone',
        child: GestureDetector(
          onTap: onPhone,
          behavior: HitTestBehavior.opaque,
          child: Text(phone!, style: const TextStyle(color: _link,
              fontSize: 14, fontWeight: FontWeight.w600)),
        ),
      ));
    }
    if (whatsappUri != null) {
      rows.add(_row(
        label: 'WhatsApp',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            key: const Key('store-whatsapp'),
            onTap: onWhatsapp,
            borderRadius: BorderRadius.circular(999),
            child: Ink(
              padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 10),
              decoration: BoxDecoration(
                color: const Color(0x1F25D366),
                borderRadius: BorderRadius.circular(999),
                border: Border.all(color: const Color(0x6B25D366)),
              ),
              child: const Row(mainAxisSize: MainAxisSize.min, children: [
                Icon(Icons.chat_rounded, size: 16, color: Color(0xFF4ADE80)),
                SizedBox(width: 7),
                Text('Chat on WhatsApp', style: TextStyle(
                  color: Color(0xFF4ADE80), fontSize: 13.5,
                  fontWeight: FontWeight.w700,
                )),
              ]),
            ),
          ),
        ),
      ));
    }
    if (email == null && phone == null && whatsappUri == null) {
      rows.add(_row(
        key: const Key('store-contact-empty'),
        label: 'Direct contact',
        child: const Text('No public email or phone number has been added yet.',
            style: TextStyle(color: BrokaColors.textHigh, fontSize: 14, height: 1.45)),
      ));
    }
    rows.add(_row(
      label: 'Asking about a product',
      child: const Text(
          'Open a product to chat or make an offer in the BROKA app. Zeno, BROKA\'s AI '
          'assistant, helps take your questions and offers to the seller.',
          style: TextStyle(color: BrokaColors.textMid, fontSize: 14, height: 1.55)),
    ));
    return _card(
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) const SizedBox(height: 14),
          rows[i],
        ],
      ]),
    );
  }

  Widget _row({Key? key, required String label, required Widget child}) => Column(
        key: key,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: const TextStyle(color: BrokaColors.textMid, fontSize: 13.5,
              height: 1.45)),
          const SizedBox(height: 3),
          child,
        ],
      );
}

class _CategoryChip extends StatelessWidget {
  const _CategoryChip({super.key, required this.label, this.onTap});
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        label: label,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            decoration: BoxDecoration(
              color: const Color(0xFF8B75FF).withOpacity(0.12),
              borderRadius: BorderRadius.circular(999),
              border: Border.all(color: Colors.white.withOpacity(0.14)),
            ),
            child: Text(label, style: const TextStyle(color: BrokaColors.textHigh,
                fontSize: 13, fontWeight: FontWeight.w600)),
          ),
        ),
      );
}

class _PhotoStrip extends StatelessWidget {
  const _PhotoStrip({required this.photos, required this.storeName});
  final List<({String thumb, String large})> photos;
  final String storeName;

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      key: const Key('store-photos'),
      scrollDirection: Axis.horizontal,
      child: Row(children: [
        for (var i = 0; i < photos.length; i++) ...[
          if (i > 0) const SizedBox(width: 12),
          Semantics(
            button: true,
            label: 'Photo ${i + 1} of ${photos.length} of $storeName',
            child: GestureDetector(
              key: Key('store-photo-$i'),
              onTap: () => Navigator.of(context).push(MaterialPageRoute<void>(
                fullscreenDialog: true,
                builder: (_) => StorePhotoViewer(photos: photos, initial: i),
              )),
              child: Container(
                width: 190,
                height: 136,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: Colors.white.withOpacity(0.08)),
                ),
                child: BrokaImage(photos[i].thumb, fit: BoxFit.cover,
                    placeholder: Container(color: const Color(0xFF0A0E1D))),
              ),
            ),
          ),
        ],
      ]),
    );
  }
}

class _OpeningHoursCard extends StatelessWidget {
  const _OpeningHoursCard({required this.store});
  final Store store;

  @override
  Widget build(BuildContext context) {
    final status = store.liveOpenStatus;
    return _card(
      key: const Key('store-opening-hours'),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(status.label, style: TextStyle(
            color: status.isOpen ? _successText : BrokaColors.textHigh,
            fontSize: 13.5, fontWeight: FontWeight.w700)),
        const SizedBox(height: 10),
        for (final row in store.openingHours!.week)
          Padding(
            padding: const EdgeInsets.only(bottom: 6),
            child: Row(children: [
              SizedBox(width: 96, child: Text(row.label, style: TextStyle(
                  color: row.closed ? const Color(0xFF6B7A9E) : BrokaColors.textMid,
                  fontSize: 13))),
              Expanded(child: Text(row.hours, style: TextStyle(
                  color: row.closed ? const Color(0xFF6B7A9E) : BrokaColors.textHigh,
                  fontSize: 13, fontWeight: row.closed ? FontWeight.w400 : FontWeight.w600))),
            ]),
          ),
        const SizedBox(height: 4),
        const Text('Times are East Africa Time (Africa/Nairobi).',
            style: TextStyle(color: Color(0xFF6B7A9E), fontSize: 11.5)),
      ]),
    );
  }
}

class _StoreInfoCard extends StatelessWidget {
  const _StoreInfoCard({required this.store, required this.onCopyLink});
  final Store store;
  final VoidCallback onCopyLink;

  @override
  Widget build(BuildContext context) {
    final opened = store.openedAt;
    final rows = <Widget>[
      _InfoListRow(label: 'Type', value: store.isVirtual ? 'Online store' : 'Physical store'),
      if ((store.category ?? '').trim().isNotEmpty)
        _InfoListRow(label: 'Sells', value: store.category!.trim()),
      if (!store.isVirtual)
        _InfoListRow(label: 'Opening hours',
            value: store.openingHoursAvailable
                ? store.liveOpenStatus.label
                : 'Opening hours unavailable'),
      if (store.deliveryCoverageLabel != null)
        _InfoListRow(label: 'Delivery', value: store.deliveryCoverageLabel!),
      _InfoListRow(
        key: const Key('store-details-link'),
        label: 'Store link',
        valueWidget: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(child: GestureDetector(
            onTap: onCopyLink,
            behavior: HitTestBehavior.opaque,
            child: Text(store.displayUrl, maxLines: 2, overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.right,
                style: const TextStyle(color: _link, fontSize: 14, fontWeight: FontWeight.w600)),
          )),
          IconButton(
            tooltip: 'Copy link',
            visualDensity: VisualDensity.compact,
            padding: EdgeInsets.zero,
            constraints: const BoxConstraints(minWidth: 32, minHeight: 32),
            icon: const Icon(Icons.copy_rounded, color: _link, size: 17),
            onPressed: onCopyLink,
          ),
        ]),
      ),
      _InfoListRow(label: 'Products', value: '${store.listingCount} on sale'),
      if (opened != null) _InfoListRow(label: 'Opened', value: _monthYear(opened)),
    ];
    return _card(
      padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 8),
      child: Column(children: [
        for (var i = 0; i < rows.length; i++) ...[
          if (i > 0) Divider(height: 1, thickness: 1, color: Colors.white.withOpacity(0.07)),
          rows[i],
        ],
      ]),
    );
  }
}

class _InfoListRow extends StatelessWidget {
  const _InfoListRow({super.key, required this.label, this.value, this.valueWidget});
  final String label;
  final String? value;
  final Widget? valueWidget;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(label, style: const TextStyle(color: Color(0xFF6B7A9E), fontSize: 13)),
          const SizedBox(width: 12),
          Expanded(
            child: Align(
              alignment: Alignment.centerRight,
              child: valueWidget ?? Text(value ?? '', maxLines: 3, overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.right, style: const TextStyle(
                      color: BrokaColors.textHigh, fontSize: 14, fontWeight: FontWeight.w600,
                      height: 1.35)),
            ),
          ),
        ]),
      );
}

/// The paying advice from the web storefront's safety page, in full: pay
/// the store directly, escrow for a deal at a distance, see it before you
/// pay, and official searches for land or a car. Never the old "held in
/// escrow" promise BROKA could not keep.
class _BuyingSafelyCard extends StatelessWidget {
  const _BuyingSafelyCard({required this.onPayWithEscrow, required this.paymentsShown});
  final VoidCallback onPayWithEscrow;
  final bool paymentsShown;

  static const List<(String lead, String text)> _advice = [
    ('Pay the store directly.',
        "BROKA doesn't hold payments for now: you pay the store yourself - through an "
        'escrow service, or by M-Pesa once you have the item.'),
    ('A deal at a distance?',
        'Pay through an independent escrow service: under its own rules, it can hold the '
        'payment until you have the item. They are not run by BROKA, and protection '
        "depends on each one's terms."),
    ('See it before you pay.',
        'Meet somewhere public or take delivery, check the item, then pay. Never send a '
        'deposit to "hold" an item.'),
    ('Land or a car?',
        'Do the official search first (Ardhisasa for land, NTSA for the logbook) and pay '
        'through a bank or an advocate.'),
  ];

  @override
  Widget build(BuildContext context) => Container(
        key: const Key('store-buying-safely'),
        padding: const EdgeInsets.fromLTRB(18, 16, 18, 12),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(20),
          gradient: const LinearGradient(
            begin: Alignment.topLeft, end: Alignment.bottomRight,
            colors: [Color(0x2E10B981), Color(0xEB0A0D1B)],
            stops: [0.0, 0.6],
          ),
          border: Border.all(color: const Color(0x8C34D399)),
        ),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          for (final (lead, text) in _advice)
            Padding(
              padding: const EdgeInsets.only(bottom: 10),
              child: Text.rich(TextSpan(
                style: const TextStyle(color: BrokaColors.textMid, fontSize: 14, height: 1.55),
                children: [
                  TextSpan(text: '$lead ', style: const TextStyle(
                      color: BrokaColors.textHigh, fontWeight: FontWeight.w700)),
                  TextSpan(text: text),
                ],
              )),
            ),
          if (paymentsShown)
            Align(
              alignment: Alignment.centerRight,
              child: TextButton.icon(
                key: const Key('store-paying-safely'),
                onPressed: onPayWithEscrow,
                icon: const Icon(Icons.shield_rounded, size: 17),
                label: const Text('Pay with escrow'),
              ),
            ),
        ]),
      );
}

/// The web page's "Report store" dialog, over this screen.
class _ReportStoreDialog extends StatefulWidget {
  const _ReportStoreDialog({required this.store, required this.repository});
  final Store store;
  final StoresRepository repository;

  @override
  State<_ReportStoreDialog> createState() => _ReportStoreDialogState();
}

class _ReportStoreDialogState extends State<_ReportStoreDialog> {
  static const _categories = [
    ('seller_conduct', 'Seller conduct'),
    ('safety', 'Safety concern'),
    ('other', 'Other'),
  ];
  String _category = 'seller_conduct';
  final _description = TextEditingController();
  bool _pending = false;
  String? _error;
  String? _success;

  @override
  void dispose() {
    _description.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final text = _description.text.trim();
    if (text.length < 10) {
      setState(() => _error = 'Tell us what happened in at least 10 characters.');
      return;
    }
    setState(() {
      _pending = true;
      _error = null;
    });
    final result = await widget.repository
        .reportStore(widget.store.id, category: _category, description: text);
    if (!mounted) return;
    setState(() {
      _pending = false;
      switch (result) {
        case Success(:final data):
          _success = data;
          _description.clear();
        case Failure(:final message):
          _error = message;
      }
    });
  }

  @override
  Widget build(BuildContext context) => Dialog(
        backgroundColor: const Color(0xFF0A0E1D),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 18, 20, 18),
          child: SingleChildScrollView(
            child: Column(mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Row(children: [
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Text('Report ${widget.store.name}', style: const TextStyle(
                      color: BrokaColors.textHigh, fontSize: 17, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 3),
                  const Text("Report this store to BROKA's trust and safety team.",
                      style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
                ])),
                IconButton(
                  tooltip: 'Close report dialog',
                  icon: const Icon(Icons.close_rounded, color: BrokaColors.textMid),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ]),
              const SizedBox(height: 14),
              if (_success != null) ...[
                Text(_success!, style: const TextStyle(
                    color: _successText, fontSize: 14, height: 1.5)),
                const SizedBox(height: 10),
                const Text("You can follow the outcome in your BROKA account's "
                    'Feedback & complaints screen.',
                    style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.5)),
                const SizedBox(height: 14),
                Align(
                  alignment: Alignment.centerRight,
                  child: FilledButton(
                    onPressed: () => Navigator.of(context).pop(),
                    child: const Text('Done'),
                  ),
                ),
              ] else ...[
                const Text('Your report is private to the review team. It is not a finding '
                    'against the owner.',
                    style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.5)),
                const SizedBox(height: 14),
                const Text('What is the concern?', style: TextStyle(
                    color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                DropdownButtonFormField<String>(
                  value: _category,
                  dropdownColor: const Color(0xFF0A0E1D),
                  style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14),
                  decoration: InputDecoration(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                  items: [
                    for (final (value, label) in _categories)
                      DropdownMenuItem(value: value, child: Text(label)),
                  ],
                  onChanged: (v) => setState(() => _category = v ?? _category),
                ),
                const SizedBox(height: 14),
                const Text('What happened?', style: TextStyle(
                    color: BrokaColors.textHigh, fontSize: 12.5, fontWeight: FontWeight.w600)),
                const SizedBox(height: 6),
                TextField(
                  controller: _description,
                  maxLines: 5,
                  maxLength: 5000,
                  onChanged: (_) => setState(() {}),
                  style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14),
                  decoration: InputDecoration(
                    hintText: 'Describe what happened, including any listing, message or '
                        'payment involved.',
                    helperText: '10–5,000 characters. Do not include passwords, PINs or '
                        'one-time codes.',
                    helperMaxLines: 2,
                    helperStyle: const TextStyle(color: Color(0xFF6B7A9E), fontSize: 11.5),
                    border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 8),
                  Text(_error!, style: const TextStyle(color: BrokaColors.danger, fontSize: 12.5)),
                ],
                const SizedBox(height: 12),
                Row(mainAxisAlignment: MainAxisAlignment.end, children: [
                  TextButton(
                    onPressed: _pending ? null : () => Navigator.of(context).pop(),
                    child: const Text('Cancel'),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    key: const Key('store-report-send'),
                    onPressed: _pending || _description.text.trim().length < 10 ? null : _submit,
                    child: Text(_pending ? 'Sending…' : 'Send report'),
                  ),
                ]),
              ],
            ]),
          ),
        ),
      );
}

/// The shop's photos full screen: swipe between them, pinch to zoom.
class StorePhotoViewer extends StatefulWidget {
  const StorePhotoViewer({super.key, required this.photos, this.initial = 0});
  final List<({String thumb, String large})> photos;
  final int initial;

  @override
  State<StorePhotoViewer> createState() => _StorePhotoViewerState();
}

class _StorePhotoViewerState extends State<StorePhotoViewer> {
  late final _pages = PageController(initialPage: widget.initial);
  late int _index = widget.initial;

  @override
  void dispose() {
    _pages.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.black,
        foregroundColor: Colors.white,
        title: Text('${_index + 1} of ${widget.photos.length}',
            style: const TextStyle(fontSize: 15)),
      ),
      body: PageView.builder(
        controller: _pages,
        itemCount: widget.photos.length,
        onPageChanged: (i) => setState(() => _index = i),
        itemBuilder: (_, i) => InteractiveViewer(
          maxScale: 4,
          child: Center(child: BrokaImage(widget.photos[i].large, fit: BoxFit.contain)),
        ),
      ),
    );
  }
}
