// A product in a store's catalogue, as a shop shows it: the photo with its
// condition, a save heart, the name, the price, how many are left, and Add
// to cart - which turns into a − n + stepper once it's in the cart.
//
// Visual twin of the web shop's card (web/src/components/ProductCard.tsx and
// shop.module.css): a glass card with a gradient rim, an inset rounded photo
// stage with an inner hairline and floor shade, frosted pills, a cyan
// currency code beside a bold white amount, a glowing stock dot and a
// full-width gradient pill CTA.
//
// Not the marketplace ProductCard: that one carries the seller row (avatar,
// name, rating) and the store's own name, which are the same on every card
// inside a store (STORES_UI_REVIEW.md M6), and has nothing to buy with.
import 'package:flutter/material.dart';

import '../../../../core/utils/result.dart';
import '../../../../main.dart' show BrokaColors;
import '../../../../services/api_service.dart';
import '../../../../utils/auth_gate.dart';
import '../../../../utils/price_unit.dart';
import '../../../../widgets/broka_image.dart';
import '../../../categories/domain/category_visual.dart';
import '../../../listings/data/repositories/listings_repository.dart';
import '../../../listings/domain/models/listing.dart';
import '../../data/store_cart.dart';
import '../store_cart_screen.dart' show QuantityStepper;

class StoreProductCard extends StatelessWidget {
  const StoreProductCard({
    super.key,
    required this.listing,
    required this.cart,
    required this.onTap,
    this.onAddBlocked,
    this.showSave = true,
    this.listings,
  });

  final BrokaListing listing;
  final StoreCart cart;
  final VoidCallback onTap;

  /// Called instead of adding when this buyer can't buy here (the store's
  /// own owner previewing it). Null: adding is allowed.
  final VoidCallback? onAddBlocked;

  /// The save heart. False on the owner's own preview - saving your own
  /// product is meaningless, and the heart would only mis-tap.
  final bool showSave;

  /// Injectable for tests; the app uses the shared repository.
  final ListingsRepository? listings;

  /// Height the card needs below its photo at a text scale of 1. Matches the
  /// body column's fixed rows so the grid's tile height formula (photo +
  /// textBlock) is the exact rendered height with no overflow:
  /// 10 pad + 36 two-line name + 5 + 24 price + 4 + 15 stock + 8 + 40 CTA + 12 pad.
  static const double textBlock = 154;

  /// The photo stage's height as a share of the card's width. Kept at
  /// Home's 0.85 so a store's shelf and the feed share a tile rhythm.
  static const double imageShare = 0.85;

  // Web shop.module.css tokens: cyan currency code, amber low-stock, mint
  // plenty-of-stock, and the --cta gradient on the Add to cart pill.
  static const _cyanCurrency = Color(0xFF8FE7F2);
  static const _stockAmber = Color(0xFFF6C46A);
  static const _stockMint = Color(0xFF6FF0C4);
  static const _ctaGradient = LinearGradient(
    begin: Alignment(-0.86, -0.5),
    end: Alignment(0.86, 0.5),
    colors: [Color(0xFF7A5CF0), Color(0xFF5D61EA), Color(0xFF4A68E0)],
    stops: [0.0, 0.52, 1.0],
  );

  bool get _isAuction => listing.listingType == 'auction';
  bool get _soldOut => listing.quantity != null && listing.quantity! <= 0;

  String? get _condition => switch (listing.condition) {
        'new' => 'New',
        'used' => 'Used',
        'refurbished' => 'Refurbished',
        _ => null,
      };

  /// How many are left, as the card says it: "Only 3 left" when the
  /// shelf is nearly empty, "In stock" while it isn't, and "Sold out"
  /// at zero. A quantity the seller never stated reads as in stock -
  /// the listing is active and buyable, which is what the line promises.
  ({String label, Color color, bool low}) get _stock {
    final left = listing.quantity;
    if (left != null && left <= 0) {
      return (label: 'Sold out', color: BrokaColors.textMid, low: false);
    }
    if (left != null && left <= 3) {
      return (label: 'Only $left left', color: _stockAmber, low: true);
    }
    return (label: 'In stock', color: _stockMint, low: false);
  }

  /// The card's photo: the stored cover, else the first photo, else what
  /// listings not converted yet carry (the showcase, or base64 photos).
  String? get _image =>
      listing.cover?.thumb ??
      (listing.photos.isNotEmpty ? listing.photos.first.thumb : null) ??
      listing.showcaseImageUrl ??
      listing.verifiedPhotos?.split(',').firstWhere((s) => s.isNotEmpty, orElse: () => '');

  @override
  Widget build(BuildContext context) {
    final image = _image;

    // The photo stage's placeholder: the category's gradient and emoji over
    // the stage's deep navy surface while it loads, or "No photo" when the
    // listing has none.
    Widget photo() {
      final loading = Container(
        decoration: BoxDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: CategoryVisuals.gradientFor(listing.category)
                .map((c) => c.withOpacity(0.35)).toList(),
          ),
        ),
        alignment: Alignment.center,
        child: Text(CategoryVisuals.emojiFor(listing.category),
            style: const TextStyle(fontSize: 44)),
      );
      if (image == null || image.isEmpty) {
        return Container(
          decoration: const BoxDecoration(
            gradient: RadialGradient(
              center: Alignment(0, -0.3),
              radius: 0.9,
              colors: [Color(0xFF262F60), Color(0xFF0B0E1F)],
            ),
          ),
          alignment: Alignment.center,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Text(CategoryVisuals.emojiFor(listing.category),
                style: TextStyle(fontSize: 44, color: Colors.white.withOpacity(0.85))),
            const SizedBox(height: 6),
            Text('No photo',
                style: TextStyle(
                    color: BrokaColors.textMid.withOpacity(0.9),
                    fontSize: 11,
                    fontWeight: FontWeight.w600)),
          ]),
        );
      }
      return BrokaImage(image, fit: BoxFit.cover, placeholder: loading);
    }

    // Web .product: gradient border-box rim (--edge) around a dark glass
    // fill, with a soft lift shadow. Featured cards warm their rim with gold.
    return Semantics(
      button: true,
      label: listing.name,
      child: Container(
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(24),
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: listing.isFeatured
                ? [
                    BrokaColors.gold.withOpacity(0.75),
                    BrokaColors.gold.withOpacity(0.18),
                    const Color(0x3D54D7E9),
                  ]
                : const [
                    Color(0x33FFFFFF),
                    Color(0x0DFFFFFF),
                    Color(0x3D8B75FF),
                    Color(0x3D54D7E9),
                  ],
            stops: listing.isFeatured
                ? const [0.0, 0.5, 1.0]
                : const [0.0, 0.32, 0.72, 1.0],
          ),
          boxShadow: [
            BoxShadow(color: Colors.black.withOpacity(0.48), blurRadius: 20, offset: const Offset(0, 10)),
          ],
        ),
        padding: const EdgeInsets.all(1.2),
        child: Material(
          key: Key('store-product-${listing.id}'),
          color: Colors.transparent,
          borderRadius: BorderRadius.circular(23),
          clipBehavior: Clip.antiAlias,
          child: Ink(
            decoration: const BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: [Color(0xFF111731), Color(0xFF070A17)],
              ),
            ),
            child: InkWell(
              onTap: onTap,
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                // Web .productImage: 6px inset on the sides and top, rounded
                // corners, a faint inner rim and a floor shade at the foot.
                Expanded(
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
                    child: ClipRRect(
                      borderRadius: BorderRadius.circular(18),
                      child: Stack(fit: StackFit.expand, children: [
                        photo(),
                        IgnorePointer(
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              borderRadius: BorderRadius.circular(18),
                              border: Border.all(color: Colors.white.withOpacity(0.08)),
                              gradient: LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: const [
                                  Colors.transparent,
                                  Colors.transparent,
                                  Color(0x6104060E),
                                ],
                                stops: const [0.0, 0.62, 1.0],
                              ),
                            ),
                          ),
                        ),
                        Positioned(
                          top: 9,
                          left: 9,
                          right: showSave ? 48 : 9,
                          child: Wrap(spacing: 4, runSpacing: 4, children: [
                            if (_isAuction)
                              const _Badge('Auction',
                                  borderColor: Color(0x99F472B6),
                                  textColor: Color(0xFFFBCFE8)),
                            if (listing.isFeatured)
                              const _Badge('Featured',
                                  borderColor: Color(0x80F59E0B),
                                  textColor: Color(0xFFFCD34D)),
                            if (_condition != null)
                              _Badge(_condition!,
                                  borderColor: Colors.white.withOpacity(0.18)),
                            if (_soldOut)
                              _Badge('Out of stock',
                                  borderColor: Colors.white.withOpacity(0.22)),
                          ]),
                        ),
                        if (showSave)
                          Positioned(
                            top: 7,
                            right: 7,
                            child: _SaveHeart(
                              listingId: listing.id,
                              listings: listings,
                            ),
                          ),
                      ]),
                    ),
                  ),
                ),
                _cardBody(context),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _cardBody(BuildContext context) => Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
        child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
          // Two lines reserved whether or not a title needs both, as on web
          // (.productName min-height: 2.6em), so a row of cards lines up.
          SizedBox(
            height: 36,
            child: Text(listing.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13.5,
                    fontWeight: FontWeight.w700, height: 1.3)),
          ),
          const SizedBox(height: 5),
          SizedBox(
            height: 24,
            child: _PriceTag(label: PriceUnits.priceLabel(listing.priceFormatted, listing.priceUnit)),
          ),
          const SizedBox(height: 4),
          SizedBox(height: 15, child: _StockLine(stock: _stock)),
          const SizedBox(height: 8),
          SizedBox(
            height: 40,
            child: _isAuction
                ? _viewButton()
                : _soldOut
                    ? _soldOutButton()
                    : _cartControl(context),
          ),
        ]),
      );

  Widget _viewButton() => OutlinedButton(
        onPressed: onTap,
        style: OutlinedButton.styleFrom(
          foregroundColor: BrokaColors.textHigh,
          side: const BorderSide(color: Color(0x55B69CFF)),
          backgroundColor: const Color(0x1A8B75FF),
          padding: EdgeInsets.zero,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        ),
        child: const FittedBox(
          fit: BoxFit.scaleDown,
          child: Text('View auction', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
        ),
      );

  // Web ProductCard: an out-of-stock product links to its page rather than
  // offering an Add to cart tap that only fails or adds nothing.
  Widget _soldOutButton() => OutlinedButton(
        onPressed: onTap,
        style: OutlinedButton.styleFrom(
          foregroundColor: BrokaColors.textMid,
          side: const BorderSide(color: BrokaColors.border),
          padding: EdgeInsets.zero,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        ),
        child: const FittedBox(
          fit: BoxFit.scaleDown,
          child: Text('Out of stock', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 12.5)),
        ),
      );

  Widget _cartControl(BuildContext context) => ListenableBuilder(
        listenable: cart,
        builder: (context, _) {
          final inCart = cart.quantityOf(listing.id);
          if (inCart > 0) {
            return Center(
              child: QuantityStepper(
                keyPrefix: 'card-${listing.id}',
                compact: true,
                quantity: inCart,
                max: CartItem.fromListing(listing).maxQuantity,
                onChanged: (q) => cart.setQuantity(listing.id, q),
              ),
            );
          }
          // Web --cta: violet-to-indigo pill with its soft drop shadow and
          // pale rim highlight.
          return DecoratedBox(
            decoration: BoxDecoration(
              gradient: _ctaGradient,
              borderRadius: BorderRadius.circular(20),
              border: Border.all(color: const Color(0x38CDC0FF)),
              boxShadow: [
                BoxShadow(
                    color: const Color(0xFF7A5CF0).withOpacity(0.38),
                    blurRadius: 14,
                    offset: const Offset(0, 5)),
              ],
            ),
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                key: Key('add-to-cart-${listing.id}'),
                borderRadius: BorderRadius.circular(20),
                onTap: () {
                  if (onAddBlocked != null) {
                    onAddBlocked!();
                  } else {
                    cart.add(CartItem.fromListing(listing));
                  }
                },
                child: const Row(
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    Icon(Icons.add_shopping_cart_rounded, size: 16, color: Colors.white),
                    SizedBox(width: 6),
                    Flexible(
                      child: Text('Add to cart',
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800,
                              fontSize: 12.5, letterSpacing: 0.1)),
                    ),
                  ],
                ),
              ),
            ),
          );
        },
      );
}

/// Web <Price>: the currency code set small in cyan beside the bold white
/// amount, and an optional "/ unit" in quieter text after it. Built as one
/// [Text.rich] so its plain text stays the exact "KES 18,000" string for
/// screen readers, copy and find.text.
class _PriceTag extends StatelessWidget {
  const _PriceTag({required this.label});
  final String label;

  static final _pattern = RegExp(r'^(KES)\s+([^/]+?)(?:\s*\/\s*(.+))?$');

  @override
  Widget build(BuildContext context) {
    final m = _pattern.firstMatch(label.trim());
    const amountStyle = TextStyle(
      color: Colors.white,
      fontSize: 19.5,
      fontWeight: FontWeight.w900,
      letterSpacing: -0.3,
      height: 1.1,
    );
    return Align(
      alignment: Alignment.centerLeft,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        alignment: Alignment.centerLeft,
        child: Text.rich(
          TextSpan(children: [
            if (m != null) ...[
              const TextSpan(
                text: 'KES',
                style: TextStyle(
                  color: StoreProductCard._cyanCurrency,
                  fontSize: 12,
                  fontWeight: FontWeight.w800,
                  letterSpacing: 0.4,
                ),
              ),
              const TextSpan(text: ' ', style: TextStyle(fontSize: 12)),
              TextSpan(text: m.group(2)!, style: amountStyle),
              if (m.group(3) case final unit? when unit.isNotEmpty)
                TextSpan(
                  text: ' / $unit',
                  style: const TextStyle(
                    color: BrokaColors.textMid,
                    fontSize: 11.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
            ] else
              TextSpan(text: label, style: amountStyle),
          ]),
        ),
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge(this.label,
      {required this.borderColor, this.textColor = const Color(0xFFEFEaff)});
  final String label;
  final Color borderColor;
  final Color textColor;

  // Frosted glass pills (shop.module.css .badge): a dark wash, a fine rim
  // and tight, tracked type that sits on the photo without shouting.
  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
        decoration: BoxDecoration(
          color: const Color(0xB8050710),
          borderRadius: BorderRadius.circular(20),
          border: Border.all(color: borderColor),
        ),
        child: Text(label,
            style: TextStyle(
                color: textColor, fontSize: 9.5, fontWeight: FontWeight.w800, letterSpacing: 0.7)),
      );
}

/// How many are left, under the price, with a lit dot of its colour (web
/// .stockLine): amber for the last few, mint for plenty, grey when sold out.
/// One fixed-height line - the card's textBlock counts on its height.
class _StockLine extends StatelessWidget {
  const _StockLine({required this.stock});
  final ({String label, Color color, bool low}) stock;

  @override
  Widget build(BuildContext context) => Row(mainAxisSize: MainAxisSize.min, children: [
        Container(
          width: 6,
          height: 6,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: stock.color,
            boxShadow: [BoxShadow(color: stock.color.withOpacity(0.8), blurRadius: stock.low ? 9 : 5)],
          ),
        ),
        const SizedBox(width: 7),
        Flexible(
          child: Text(stock.label, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: TextStyle(color: stock.color, fontSize: 10.5,
                  fontWeight: FontWeight.w800, letterSpacing: 0.4)),
        ),
      ]);
}

/// The save heart on the photo's top right: the same save the product
/// screen's heart toggles (GET/POST /listings/{id}/save, through the
/// engagement read), so a product saved here is saved everywhere.
///
/// The state is fetched once per listing and kept for the session: a
/// catalogue of twenty cards must not ask twenty times on every scroll
/// back. A visitor who isn't signed in sees the outline; tapping it
/// asks them to sign in first, the same gate as the product screen.
class _SaveHeart extends StatefulWidget {
  const _SaveHeart({required this.listingId, this.listings});
  final String listingId;
  final ListingsRepository? listings;

  /// What the session already knows, listing by listing.
  static final Map<String, bool> _known = {};

  /// Tests start from not knowing anything.
  @visibleForTesting
  static void resetCache() => _known.clear();

  @override
  State<_SaveHeart> createState() => _SaveHeartState();
}

class _SaveHeartState extends State<_SaveHeart> {
  ListingsRepository get _repo => widget.listings ?? listingsRepository;
  bool? _saved;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _saved = _SaveHeart._known[widget.listingId];
    if (_saved == null && ApiService.currentUserId != null) _load();
  }

  Future<void> _load() async {
    final result = await _repo.engagement(widget.listingId);
    if (!mounted) return;
    if (result case Success(:final data)) {
      _SaveHeart._known[widget.listingId] = data.saved;
      setState(() => _saved = data.saved);
    }
  }

  /// Saves, or takes the save back. Shown at once; put back, with a
  /// word, if the server says no - the product screen's rule.
  Future<void> _toggle() async {
    if (_busy) return;
    if (!await requireAuth(context, reason: 'to save listings')) return;
    if (!mounted) return;
    var saved = _saved;
    saved ??= _SaveHeart._known[widget.listingId];
    if (saved == null) {
      // Signed in just now: learn the state before flipping it, or the
      // first tap on an already-saved product would unsave it.
      setState(() => _busy = true);
      final result = await _repo.engagement(widget.listingId);
      if (!mounted) return;
      setState(() => _busy = false);
      if (result case Success(:final data)) {
        saved = data.saved;
      } else {
        return;
      }
    }
    final next = !saved;
    setState(() {
      _saved = next;
      _busy = true;
    });
    _SaveHeart._known[widget.listingId] = next;
    final result = await _repo.setSaved(widget.listingId, next);
    if (!mounted) return;
    setState(() => _busy = false);
    if (result case Failure(:final message)) {
      _SaveHeart._known[widget.listingId] = !next;
      setState(() => _saved = !next);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(message)));
    }
  }

  @override
  Widget build(BuildContext context) {
    final saved = _saved ?? false;
    return Semantics(
      button: true,
      selected: saved,
      label: saved ? 'Remove from saved items' : 'Save this product',
      child: GestureDetector(
        key: Key('save-product-${widget.listingId}'),
        onTap: _toggle,
        behavior: HitTestBehavior.opaque,
        child: Container(
          width: 32,
          height: 32,
          decoration: BoxDecoration(
            color: const Color(0x8C050710),
            shape: BoxShape.circle,
            border: Border.all(color: Colors.white.withOpacity(0.18)),
          ),
          child: _busy && _saved == null
              ? const Padding(
                  padding: EdgeInsets.all(9),
                  child: CircularProgressIndicator(strokeWidth: 2,
                      color: BrokaColors.textMid),
                )
              : Icon(
                  saved ? Icons.favorite_rounded : Icons.favorite_border_rounded,
                  size: 17,
                  color: saved ? const Color(0xFFF472B6) : Colors.white.withOpacity(0.92),
                ),
        ),
      ),
    );
  }
}
