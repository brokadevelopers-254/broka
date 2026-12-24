// A store's cart: what the buyer picked, how many, the total, and checkout.
//
// Checkout goes item by item, until one-payment checkout arrives with
// orders (STORES_PLAN.md phase 4): each item opens its deal room, where it
// is agreed with the store. BROKA holds no payments for now, so the buyer
// pays the store directly, after seeing the item. The cart says so before
// anyone taps, rather than promising a single payment that doesn't exist -
// or an escrow that doesn't either, which is the line a fraudster asking
// for money "into BROKA escrow" relies on.
import 'dart:math';

import 'package:flutter/material.dart';

import '../../../core/utils/result.dart';
import '../../../main.dart' show BrokaColors;
import '../../../utils/auth_gate.dart';
import '../../../utils/price_format.dart';
import '../../../utils/price_unit.dart';
import '../../../widgets/broka_image.dart';
import '../../../widgets/constellation_background.dart';
import '../../categories/domain/category_visual.dart';
import '../../safe_payment/escrow_callout.dart';
import '../../safe_payment/escrow_explainer_card.dart';
import '../../safe_payment/payments_shown.dart';
import '../data/store_cart.dart';
import '../data/repositories/stores_repository.dart';
import '../domain/models/store_order.dart';

/// Opens the cart for [storeId] ([storeName] in the title).
Future<void> openStoreCart(BuildContext context,
    {required String storeId, required String storeName, bool animateBackground = true}) {
  return Navigator.of(context).push(MaterialPageRoute(
    builder: (_) => StoreCartScreen(
        storeId: storeId, storeName: storeName, animateBackground: animateBackground),
  ));
}

class StoreCartScreen extends StatelessWidget {
  const StoreCartScreen({
    super.key,
    required this.storeId,
    required this.storeName,
    this.animateBackground = true,
    this.openDeal,
    this.repository,
    this.onOpenChat,
  });

  final String storeId;
  final String storeName;
  final bool animateBackground;

  /// Legacy seam kept for callers that construct the screen; checkout now
  /// places one store order into chat rather than per-item deal rooms.
  final void Function(BuildContext context, CartItem item)? openDeal;

  final StoresRepository? repository;
  final void Function(BuildContext context, String storeId, String storeName)? onOpenChat;

  @override
  Widget build(BuildContext context) {
    final cart = StoreCart.of(storeId);
    return ListenableBuilder(
      listenable: cart,
      builder: (context, _) => Scaffold(
        backgroundColor: BrokaColors.bg,
        appBar: AppBar(
          backgroundColor: BrokaColors.bg,
          surfaceTintColor: Colors.transparent,
          iconTheme: const IconThemeData(color: BrokaColors.textHigh),
          titleSpacing: 0,
          title: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(cart.isEmpty ? 'Your cart' : 'Your cart (${cart.count})',
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 18,
                    fontWeight: FontWeight.w800)),
            Text(storeName, maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
          ]),
          actions: [
            if (!cart.isEmpty)
              TextButton(
                key: const Key('cart-clear'),
                onPressed: () => _confirmClear(context, cart),
                child: const Text('Clear', style: TextStyle(color: _accent,
                    fontWeight: FontWeight.w700)),
              ),
          ],
        ),
        body: ConstellationBackground(
          animate: animateBackground,
          child: cart.isEmpty ? const _EmptyCart() : _CartList(cart: cart),
        ),
        bottomNavigationBar: cart.isEmpty
            ? null
            : _CheckoutBar(
                cart: cart,
                onCheckout: () => _checkout(context, cart),
              ),
      ),
    );
  }

  Future<void> _confirmClear(BuildContext context, StoreCart cart) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (d) => AlertDialog(
        backgroundColor: BrokaColors.bgCard,
        title: const Text('Empty your cart?', style: TextStyle(color: BrokaColors.textHigh)),
        content: Text('Everything from $storeName comes out of it.',
            style: const TextStyle(color: BrokaColors.textMid)),
        actions: [
          TextButton(onPressed: () => Navigator.pop(d, false), child: const Text('Keep')),
          TextButton(onPressed: () => Navigator.pop(d, true),
              child: const Text('Empty', style: TextStyle(color: BrokaColors.danger))),
        ],
      ),
    );
    if (ok == true) cart.clear();
  }

  Future<void> _checkout(BuildContext context, StoreCart cart) async {
    final authed = await requireAuth(context, reason: 'to check out');
    if (!authed || !context.mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: BrokaColors.bgMid,
      shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(24))),
      builder: (sheet) => _OrderCheckoutSheet(
        storeId: storeId,
        storeName: storeName,
        items: cart.items,
        repository: repository ?? storesRepository,
        onSubmitted: () {
          Navigator.of(sheet).pop();
          cart.clear();
          if (onOpenChat != null) {
            onOpenChat!(context, storeId, storeName);
          } else {
            Navigator.of(context).pushNamed('/direct-chat', arguments: {
              'storeId': storeId,
              'storeName': storeName,
              'role': 'buyer',
            });
          }
        },
      ),
    );
  }
}

// BrokaColors.gold is under 4:1 on the dark background; this lighter violet
// reads at 7:1 (the store screens' accent).
const _accent = Color(0xFFB69CFF);

String _price(CartItem i) => PriceUnits.priceLabel(formatKes(i.price), i.priceUnit);

class _EmptyCart extends StatelessWidget {
  const _EmptyCart();

  @override
  Widget build(BuildContext context) => Center(
        child: Padding(
          padding: const EdgeInsets.all(32),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 84,
              height: 84,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                gradient: LinearGradient(colors: [
                  BrokaColors.gold.withOpacity(0.25),
                  BrokaColors.neonBlue.withOpacity(0.15),
                ]),
                border: Border.all(color: BrokaColors.gold.withOpacity(0.5)),
              ),
              child: const Icon(Icons.shopping_cart_outlined, color: _accent, size: 38),
            ),
            const SizedBox(height: 16),
            const Text('Your cart is empty',
                style: TextStyle(color: BrokaColors.textHigh, fontSize: 18,
                    fontWeight: FontWeight.w800)),
            const SizedBox(height: 6),
            const Text('Add products from the store and they wait here.',
                textAlign: TextAlign.center,
                style: TextStyle(color: BrokaColors.textMid, fontSize: 13.5)),
            const SizedBox(height: 18),
            OutlinedButton(
              onPressed: () => Navigator.of(context).maybePop(),
              style: OutlinedButton.styleFrom(
                foregroundColor: BrokaColors.textHigh,
                side: const BorderSide(color: BrokaColors.gold),
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
              ),
              child: const Text('Continue shopping'),
            ),
          ]),
        ),
      );
}

class _CartList extends StatelessWidget {
  const _CartList({required this.cart});
  final StoreCart cart;

  @override
  Widget build(BuildContext context) {
    final items = cart.items;
    return ListView(
      key: const Key('cart-list'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      children: [
        for (final item in items) _CartLine(item: item, cart: cart),
        const SizedBox(height: 6),
        _Summary(cart: cart),
        const SizedBox(height: 12),
        const _PayingNote(),
        // The escrow explainer (2026-12-05), where the buyer is about to
        // check out: in both builds, and after the note, which stays beside
        // the summary it explains. Keyed: it plays in place (2026-12-06), and
        // an unkeyed child of this list is matched by position - taking a line
        // out of the cart would throw a playing video away.
        const SizedBox(height: 14),
        const EscrowExplainerCard(key: ValueKey('escrow-explainer')),
      ],
    );
  }
}

class _CartLine extends StatelessWidget {
  const _CartLine({required this.item, required this.cart});
  final CartItem item;
  final StoreCart cart;

  @override
  Widget build(BuildContext context) {
    return Container(
      key: Key('cart-item-${item.listingId}'),
      margin: const EdgeInsets.only(bottom: 10),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: BrokaColors.bgCard.withOpacity(0.92),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: BrokaColors.border),
      ),
      child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: SizedBox(width: 76, height: 76, child: CartThumb(item: item)),
        ),
        const SizedBox(width: 12),
        Expanded(
          child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              Expanded(
                child: Text(item.name, maxLines: 2, overflow: TextOverflow.ellipsis,
                    style: const TextStyle(color: BrokaColors.textHigh, fontSize: 14.5,
                        fontWeight: FontWeight.w700, height: 1.25)),
              ),
              SizedBox(
                width: 32,
                height: 32,
                child: IconButton(
                  key: Key('cart-remove-${item.listingId}'),
                  padding: EdgeInsets.zero,
                  tooltip: 'Remove',
                  icon: const Icon(Icons.delete_outline_rounded, size: 20,
                      color: BrokaColors.textMid),
                  onPressed: () => cart.remove(item.listingId),
                ),
              ),
            ]),
            const SizedBox(height: 2),
            Text(_price(item), maxLines: 1, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textMid, fontSize: 12.5)),
            const SizedBox(height: 8),
            Row(children: [
              QuantityStepper(
                keyPrefix: 'cart-${item.listingId}',
                quantity: item.quantity,
                max: item.maxQuantity,
                onChanged: (q) => cart.setQuantity(item.listingId, q),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerRight,
                  child: Text(formatKes(item.total),
                      style: const TextStyle(color: _accent, fontSize: 15.5,
                          fontWeight: FontWeight.w800)),
                ),
              ),
            ]),
          ]),
        ),
      ]),
    );
  }
}

/// A cart item's picture, or its category's emoji when it has none.
class CartThumb extends StatelessWidget {
  const CartThumb({super.key, required this.item});
  final CartItem item;

  @override
  Widget build(BuildContext context) {
    final placeholder = Container(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: CategoryVisuals.gradientFor(item.category)
              .map((c) => c.withOpacity(0.35)).toList(),
        ),
      ),
      alignment: Alignment.center,
      child: Text(CategoryVisuals.emojiFor(item.category), style: const TextStyle(fontSize: 28)),
    );
    return item.image == null
        ? placeholder
        : BrokaImage(item.image, fit: BoxFit.cover, placeholder: placeholder);
  }
}

/// − n + for how many of a product: − at one takes it out, + stops at what
/// the listing has.
class QuantityStepper extends StatelessWidget {
  const QuantityStepper({
    super.key,
    required this.keyPrefix,
    required this.quantity,
    required this.max,
    required this.onChanged,
    this.compact = false,
  });

  final String keyPrefix;
  final int quantity;
  final int max;
  final ValueChanged<int> onChanged;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final size = compact ? 30.0 : 34.0;
    Widget button(IconData icon, String tip, VoidCallback? onTap, String key) => SizedBox(
          width: size,
          height: size,
          child: IconButton(
            key: Key('$keyPrefix-$key'),
            padding: EdgeInsets.zero,
            tooltip: tip,
            onPressed: onTap,
            icon: Icon(icon, size: compact ? 16 : 18),
            color: BrokaColors.textHigh,
            disabledColor: BrokaColors.textMid.withOpacity(0.4),
          ),
        );
    return Container(
      decoration: BoxDecoration(
        color: BrokaColors.bg.withOpacity(0.6),
        borderRadius: BorderRadius.circular(size / 2),
        border: Border.all(color: BrokaColors.gold.withOpacity(0.55)),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        button(quantity <= 1 ? Icons.delete_outline_rounded : Icons.remove_rounded,
            quantity <= 1 ? 'Remove' : 'One less', () => onChanged(quantity - 1), 'minus'),
        ConstrainedBox(
          constraints: BoxConstraints(minWidth: compact ? 18 : 24),
          child: Text('$quantity', key: Key('$keyPrefix-qty'), textAlign: TextAlign.center,
              style: TextStyle(color: BrokaColors.textHigh, fontSize: compact ? 13 : 14.5,
                  fontWeight: FontWeight.w800)),
        ),
        button(Icons.add_rounded, quantity >= max ? 'No more available' : 'One more',
            quantity >= max ? null : () => onChanged(quantity + 1), 'plus'),
      ]),
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary({required this.cart});
  final StoreCart cart;

  @override
  Widget build(BuildContext context) {
    Widget row(String label, Widget value) => Padding(
          padding: const EdgeInsets.symmetric(vertical: 5),
          child: Row(children: [
            Expanded(child: Text(label, style: const TextStyle(color: BrokaColors.textMid,
                fontSize: 13.5))),
            // Flexible: a long value wraps instead of pushing the row off a
            // small phone.
            Flexible(child: value),
          ]),
        );
    return Container(
      key: const Key('cart-summary'),
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
      decoration: BoxDecoration(
        color: BrokaColors.bgCard.withOpacity(0.92),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: BrokaColors.border),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('ORDER SUMMARY', style: TextStyle(color: BrokaColors.textMid, fontSize: 11,
            fontWeight: FontWeight.w800, letterSpacing: 1.2)),
        const SizedBox(height: 6),
        row('Items (${cart.count})', Text(formatKes(cart.subtotal),
            style: const TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w700))),
        row('Delivery', const Text('Agreed with the store',
            style: TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w600))),
        // Was "Buyer protection: Included" - escrow, which BROKA doesn't
        // offer while payments are paused. Who is paid is what the buyer
        // needs to know: the store - through an independent escrow service,
        // or directly - never a number claiming to be BROKA.
        row('Payment', Text(paymentsShown ? 'Escrow, or the store' : 'To the store, directly',
            textAlign: TextAlign.end,
            style: const TextStyle(color: BrokaColors.textHigh, fontWeight: FontWeight.w600))),
        const Divider(color: BrokaColors.border, height: 18),
        row('Subtotal', Text(formatKes(cart.subtotal), key: const Key('cart-subtotal'),
            style: const TextStyle(color: BrokaColors.textHigh, fontSize: 17,
                fontWeight: FontWeight.w900))),
      ]),
    );
  }
}

class _PayingNote extends StatelessWidget {
  const _PayingNote();

  // Escrow first (2026-10-08): a store buyer is often across town or in
  // another county, so most can't see the item before paying - and the
  // escrow services are independent, never BROKA's (escrow_callout.dart).
  @override
  Widget build(BuildContext context) => Column(
        key: const Key('cart-paying-note'),
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (paymentsShown) ...[
            const EscrowCallout(),
            const SizedBox(height: 10),
          ],
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: BrokaColors.success.withOpacity(0.08),
              borderRadius: BorderRadius.circular(16),
              border: Border.all(color: BrokaColors.success.withOpacity(0.35)),
            ),
            child: Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
              const Icon(Icons.visibility_outlined, color: BrokaColors.success, size: 22),
              const SizedBox(width: 10),
              Expanded(
                child: Text(
                  paymentsShown
                      ? "BROKA doesn't hold payments for now. Can't see the item before paying? Use "
                        "an escrow service - they're independent, not run by BROKA. Collecting it? "
                        'See the item first, then pay the store directly. Never send a deposit to '
                        '"hold" an item.'
                      : "BROKA doesn't hold payments: you pay the store directly. See the item "
                        'first, then pay. Never send a deposit to "hold" an item.',
                  style: const TextStyle(color: BrokaColors.textHigh, fontSize: 13, height: 1.4)),
              ),
            ]),
          ),
        ],
      );
}

class _CheckoutBar extends StatelessWidget {
  const _CheckoutBar({required this.cart, required this.onCheckout});
  final StoreCart cart;
  final VoidCallback onCheckout;

  @override
  Widget build(BuildContext context) => SafeArea(
        top: false,
        child: Container(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
          decoration: const BoxDecoration(
            color: BrokaColors.bgMid,
            border: Border(top: BorderSide(color: BrokaColors.border)),
          ),
          child: Row(children: [
            Expanded(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min, children: [
                const Text('Total', style: TextStyle(color: BrokaColors.textMid, fontSize: 12)),
                FittedBox(
                  fit: BoxFit.scaleDown,
                  alignment: Alignment.centerLeft,
                  child: Text(formatKes(cart.subtotal), style: const TextStyle(
                      color: BrokaColors.textHigh, fontSize: 20, fontWeight: FontWeight.w900)),
                ),
              ]),
            ),
            const SizedBox(width: 12),
            _GradientPill(
              key: const Key('cart-checkout'),
              onTap: onCheckout,
              icon: Icons.handshake_rounded,
              label: 'Order in chat',
            ),
          ]),
        ),
      );
}

class _GradientPill extends StatelessWidget {
  const _GradientPill({super.key, required this.onTap, required this.icon, required this.label});
  final VoidCallback onTap;
  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
        button: true,
        child: GestureDetector(
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 14),
            decoration: BoxDecoration(
              gradient: const LinearGradient(colors: [BrokaColors.gold, BrokaColors.neonBlue]),
              borderRadius: BorderRadius.circular(14),
              boxShadow: [BoxShadow(color: BrokaColors.gold.withOpacity(0.4), blurRadius: 14)],
            ),
            child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(icon, color: Colors.white, size: 17),
              const SizedBox(width: 8),
              Text(label, style: const TextStyle(color: Colors.white,
                  fontWeight: FontWeight.w800, fontSize: 15)),
            ]),
          ),
        ),
      );
}

// One checkout for the whole cart, sent into the store's chat as an order
// request (2026-12-24). The store taps Accept or Decline on the summary card
// in chat; nothing is paid before Accept. Escrow (recommended) opens the
// independent provider's official site after Accept; when payments are
// hidden on this build, direct payment only is offered and named.
class _OrderCheckoutSheet extends StatefulWidget {
  const _OrderCheckoutSheet({
    required this.storeId,
    required this.storeName,
    required this.items,
    required this.repository,
    required this.onSubmitted,
  });

  final String storeId;
  final String storeName;
  final List<CartItem> items;
  final StoresRepository repository;
  final VoidCallback onSubmitted;

  @override
  State<_OrderCheckoutSheet> createState() => _OrderCheckoutSheetState();
}

class _OrderCheckoutSheetState extends State<_OrderCheckoutSheet> {
  String _method = 'delivery';
  late final TextEditingController _addressCtrl = TextEditingController();
  final TextEditingController _phoneCtrl = TextEditingController();
  final TextEditingController _noteCtrl = TextEditingController();
  late String _arrangement = 'direct_to_seller';
  String _providerId = '';
  List<EscrowProviderOption> _providers = const [];
  bool _providersLoading = true;
  bool _userPickedArrangement = false;
  bool _busy = false;
  String? _error;

  late final String _idempotencyKey =
      'cart${DateTime.now().microsecondsSinceEpoch.toRadixString(36)}'
      '${Random().nextInt(1 << 24).toRadixString(36)}';

  @override
  void initState() {
    super.initState();
    if (paymentsShown) {
      widget.repository.getEscrowProviders().then((list) {
        if (!mounted) return;
        setState(() {
          _providersLoading = false;
          _providers = list;
          if (list.isNotEmpty && !_userPickedArrangement) {
            _arrangement = 'independent_escrow';
            _providerId = list.any((p) => p.id == 'kenyaescrow')
                ? 'kenyaescrow'
                : list.first.id;
          } else if (_arrangement == 'independent_escrow' &&
              !list.any((p) => p.id == _providerId)) {
            _arrangement = 'direct_to_seller';
          }
        });
      }).catchError((_) {
        if (!mounted) return;
        setState(() {
          _providersLoading = false;
          _providers = const [];
          _arrangement = 'direct_to_seller';
        });
      });
    } else {
      _providersLoading = false;
    }
  }

  @override
  void dispose() {
    _addressCtrl.dispose();
    _phoneCtrl.dispose();
    _noteCtrl.dispose();
    super.dispose();
  }

  bool get _optionsLoading => paymentsShown && _providersLoading;

  // When independent escrow is unavailable, paying the store directly must
  // still be a deliberate tap — never a silent fallback.
  bool get _directNeedsTap => paymentsShown &&
      !_providersLoading &&
      _providers.isEmpty &&
      !_userPickedArrangement;

  bool get _canSubmit =>
      !_busy && !_optionsLoading && !_directNeedsTap;

  Future<void> _submit() async {
    if (_busy || _optionsLoading) return;
    if (_method == 'delivery' && _addressCtrl.text.trim().length < 5) {
      setState(() => _error = 'Add a delivery address - an area and a landmark is enough.');
      return;
    }
    final safeEscrow = _arrangement == 'independent_escrow' &&
        !_providersLoading &&
        _providers.any((p) => p.id == _providerId);
    if (paymentsShown && _arrangement == 'independent_escrow' && !safeEscrow) {
      // Never silently fall back to direct payment from a stale escrow choice.
      setState(() => _error = 'Choose a listed escrow service above, or switch to Pay the store directly.');
      return;
    }
    if (_directNeedsTap) {
      setState(() => _error = 'Tap "Pay the store directly" to confirm paying the store yourself.');
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
    });
    final r = await widget.repository.createStoreOrder(
      storeId: widget.storeId,
      items: [
        for (final i in widget.items)
          {'listing_id': i.listingId, 'quantity': i.quantity}
      ],
      fulfilment: _method,
      deliveryAddress: _method == 'delivery' ? _addressCtrl.text.trim() : null,
      contactPhone: _phoneCtrl.text.trim(),
      note: _noteCtrl.text.trim(),
      paymentArrangement:
          safeEscrow ? 'independent_escrow' : 'direct_to_seller',
      paymentProviderId: safeEscrow ? _providerId : null,
      idempotencyKey: _idempotencyKey,
    );
    if (!mounted) return;
    switch (r) {
      case Success<StoreOrder>():
        widget.onSubmitted();
      case Failure(:final message):
        setState(() {
          _busy = false;
          _error = message;
        });
    }
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: MediaQuery.sizeOf(context).height * 0.9),
        child: ListView(
          key: const Key('checkout-sheet'),
          shrinkWrap: true,
          padding: EdgeInsets.fromLTRB(20, 12, 20, 20 + MediaQuery.viewInsetsOf(context).bottom),
          children: [
            Center(
              child: Container(width: 40, height: 4, decoration: BoxDecoration(
                  color: BrokaColors.border, borderRadius: BorderRadius.circular(2))),
            ),
            const SizedBox(height: 16),
            Text('Order from ${widget.storeName}', maxLines: 2, overflow: TextOverflow.ellipsis,
                style: const TextStyle(color: BrokaColors.textHigh, fontSize: 19, fontWeight: FontWeight.w800)),
            const SizedBox(height: 4),
            const Text('Sent as a summary card in your chat. The store accepts or declines; you pay after they accept.',
                style: TextStyle(color: BrokaColors.textMid, fontSize: 12.5, height: 1.4)),
            const SizedBox(height: 14),
            Wrap(spacing: 8, children: [
              ChoiceChip(
                key: const Key('checkout-fulfilment-delivery'),
                label: const Text('Delivery'),
                selected: _method == 'delivery',
                onSelected: (_) => setState(() => _method = 'delivery'),
              ),
              ChoiceChip(
                key: const Key('checkout-fulfilment-collection'),
                label: const Text('Collect from store'),
                selected: _method == 'collection',
                onSelected: (_) => setState(() => _method = 'collection'),
              ),
            ]),
            if (_method == 'delivery') ...[
              const SizedBox(height: 12),
              TextField(
                key: const Key('checkout-address'),
                controller: _addressCtrl,
                maxLength: 300,
                style: const TextStyle(color: BrokaColors.textHigh),
                decoration: const InputDecoration(labelText: 'Delivery address', hintText: 'Area, building or landmark', counterText: ''),
              ),
            ],
            TextField(
              key: const Key('checkout-phone'),
              controller: _phoneCtrl,
              keyboardType: TextInputType.phone,
              maxLength: 24,
              style: const TextStyle(color: BrokaColors.textHigh),
              decoration: const InputDecoration(labelText: 'Phone for the store (optional)', counterText: ''),
            ),
            TextField(
              key: const Key('checkout-note'),
              controller: _noteCtrl,
              maxLength: 500,
              style: const TextStyle(color: BrokaColors.textHigh),
              decoration: const InputDecoration(labelText: 'Note (size, colour, time - optional)', counterText: ''),
            ),
            const SizedBox(height: 10),
            if (paymentsShown) ...[
              const Text('Preferred payment once accepted',
                  style: TextStyle(
                      color: BrokaColors.textHigh,
                      fontWeight: FontWeight.w700)),
              Column(children: [
                RadioListTile<String>(
                  key: const Key('checkout-pay-escrow'),
                  value: 'independent_escrow',
                  groupValue: _arrangement,
                  onChanged: (_providersLoading || _providers.isEmpty)
                      ? null
                      : (v) => setState(() {
                            _userPickedArrangement = true;
                            _arrangement = v ?? 'independent_escrow';
                            if (_providerId.isEmpty) {
                              _providerId = _providers.first.id;
                            }
                          }),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Escrow (recommended)',
                      style:
                          TextStyle(color: BrokaColors.textHigh, fontSize: 14)),
                  subtitle: const Text(
                      "Pay on an independent service's official site after Accept",
                      style: TextStyle(
                          color: BrokaColors.textMid, fontSize: 11.5)),
                ),
                // RadioListTile does not fire onChanged when its value is
                // already selected, so listen for the tap itself: tapping
                // direct during provider load must lock that choice.
                Listener(
                  onPointerDown: (_) => setState(() => _userPickedArrangement = true),
                  child: RadioListTile<String>(
                    key: const Key('checkout-pay-direct'),
                    value: 'direct_to_seller',
                    groupValue: _arrangement,
                    onChanged: (v) => setState(() {
                      _userPickedArrangement = true;
                      _arrangement = v ?? 'direct_to_seller';
                    }),
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Pay the store directly',
                        style: TextStyle(
                            color: BrokaColors.textHigh, fontSize: 14)),
                  ),
                ),
              ]),
              if (_providersLoading)
                const Padding(
                  padding: EdgeInsets.only(bottom: 6),
                  child: Text(
                    'Checking escrow providers… Order sending unlocks once this finishes (or you can choose direct payment).',
                    key: Key('checkout-providers-loading'),
                    style: TextStyle(color: BrokaColors.textMid, fontSize: 12),
                  ),
                )
              else if (_providers.isEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: 6),
                  child: Text(
                    _userPickedArrangement
                        ? 'Independent escrow is temporarily unavailable right now. You are paying the store directly.'
                        : 'Independent escrow is temporarily unavailable right now. Tap "Pay the store directly" to continue without escrow.',
                    key: const Key('checkout-escrow-unavailable'),
                    style: const TextStyle(color: BrokaColors.textMid, fontSize: 12),
                  ),
                ),
              if (_arrangement == 'independent_escrow' &&
                  _providers.isNotEmpty &&
                  !_providersLoading)
                DropdownButtonFormField<String>(
                  key: const Key('checkout-provider'),
                  value: _providerId,
                  decoration:
                      const InputDecoration(labelText: 'Escrow service'),
                  items: [
                    for (final p in _providers)
                      DropdownMenuItem(
                          value: p.id, child: Text('${p.name} (${p.domain})')),
                  ],
                  onChanged: (v) =>
                      setState(() => _providerId = v ?? _providerId),
                ),
            ],
            if (_error != null) ...[
              const SizedBox(height: 10),
              Text(_error!, key: const Key('checkout-error'), style: const TextStyle(color: Color(0xFFFCA5A5), fontSize: 12.5)),
            ],
            const SizedBox(height: 16),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                key: const Key('checkout-submit'),
                onPressed: _canSubmit ? _submit : null,
                style: FilledButton.styleFrom(
                  backgroundColor: BrokaColors.neonPurple,
                  padding: const EdgeInsets.symmetric(vertical: 14),
                ),
                child: Text(
                    _busy
                        ? 'Sending…'
                        : (_optionsLoading ? 'Checking payment options…' : 'Send order request'),
                    style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
              ),
            ),
            const SizedBox(height: 8),
            Text(
              paymentsShown
                  ? 'Nothing is paid now. Once the store accepts an escrow order, your payment window is 24 hours by default (the store can grant extra 24-hour extensions, and stock stays reserved through a grace period). BROKA never holds your money.'
                  : 'Nothing is paid now. You pay the store directly once they accept - never a deposit to hold an item.',
              style: const TextStyle(color: BrokaColors.textMid, fontSize: 11.5, height: 1.35),
            ),
          ],
        ),
      ),
    );
  }
}
