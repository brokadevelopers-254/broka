// Shop card web parity and checkout clarity (2026-12-24).
//
// Pins the UI that brings the app closer to the web storefront and checkout:
//   - listing card: cyan currency code + white amount in one price Text.rich,
//     glowing stock dot (amber when low, mint in stock), and the --cta gradient
//     pill CTA; sold-out items show an Out of stock action, not Add to cart;
//   - checkout sheet: order summary with Estimated total and count pill,
//     fulfilment choice cards with a one-line hint, phone privacy note, the
//     provider's official-site domain line, a numbered What happens next card,
//     and a no-payment-now reassurance under the Send button.
import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/listings/domain/models/listing.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/presentation/store_cart_screen.dart';
import 'package:broka/features/stores/presentation/widgets/store_product_card.dart';
import 'package:broka/services/api_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_api.dart';

BrokaListing _listing({
  String id = 'p1',
  String name = 'Samsung Galaxy A15',
  double price = 18000,
  int? quantity = 8,
  String? condition = 'new',
  bool isFeatured = false,
}) =>
    BrokaListing.fromJson({
      'id': id,
      'seller_id': 'owner-1',
      'name': name,
      'category': 'Electronics',
      'price': price,
      'condition': condition,
      'quantity': quantity,
      'is_featured': isFeatured,
      'lat': 0,
      'lng': 0,
      'status': 'active',
      'listing_type': 'direct',
      'store_id': 's-ui',
      'store_name': 'Clanix Electronics',
      'store_slug': 'clanix',
    });

class _Repo extends StoresRepository {
  _Repo()
      : super(
            client: ApiClient(
                client: MockClient((req) async => http.Response('{}', 200))));

  @override
  Future<List<EscrowProviderOption>> getEscrowProviders() async => const [
        EscrowProviderOption(
          id: 'kenyaescrow',
          name: 'Kenya Escrow',
          websiteUrl: 'https://kenyaescrow.com',
          domain: 'kenyaescrow.com',
        ),
      ];
}

Future<void> _settle(WidgetTester tester) async {
  for (int i = 0; i < 12; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  setUpAll(() {
    installFakeApi();
  });

  group('StoreProductCard web parity', () {
    Widget wrap(BrokaListing listing) {
      final cart = StoreCart.of('s-card-${listing.id}');
      return MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: 190,
              child: StoreProductCard(
                listing: listing,
                cart: cart,
                onTap: () {},
                showSave: false,
              ),
            ),
          ),
        ),
      );
    }

    testWidgets('cyan KES currency + white amount share one exact price string',
        (tester) async {
      await tester.pumpWidget(wrap(_listing(quantity: 8)));
      await _settle(tester);

      final rich = tester.widget<Text>(find.text('KES 18,000'));
      final span = rich.textSpan! as TextSpan;
      final children = span.children!;
      final currency = children.first as TextSpan;
      final amount = children[2] as TextSpan;
      expect(currency.text, 'KES');
      expect(currency.style?.color, const Color(0xFF8FE7F2));
      expect(amount.text, '18,000');
      expect(amount.style?.color, Colors.white);

      // Glowing mint stock dot + mint label.
      expect(find.text('In stock'), findsOneWidget);
      final stockText = tester.widget<Text>(find.text('In stock'));
      expect(stockText.style?.color, const Color(0xFF6FF0C4));
      final dot = find.ancestor(
          of: find.text('In stock'), matching: find.byType(Row));
      final containers = tester.widgetList<Container>(
          find.descendant(of: dot.first, matching: find.byType(Container)));
      expect(
        containers.any((c) =>
            c.decoration is BoxDecoration &&
            (c.decoration! as BoxDecoration).boxShadow != null &&
            (c.decoration! as BoxDecoration).shape == BoxShape.circle),
        isTrue,
        reason: 'the stock dot glows like web .stockLine',
      );

      // The --cta gradient pill on Add to cart.
      final cta = find.byKey(const Key('add-to-cart-p1'));
      expect(cta, findsOneWidget);
      final decorated = find.ancestor(of: cta, matching: find.byType(DecoratedBox));
      expect(
        tester
            .widgetList<DecoratedBox>(decorated)
            .any((d) => d.decoration is BoxDecoration && (d.decoration as BoxDecoration).gradient is LinearGradient),
        isTrue,
      );
    });

    testWidgets('low stock is amber and sold out offers Out of stock, not Add to cart',
        (tester) async {
      await tester.pumpWidget(wrap(_listing(id: 'low', quantity: 2)));
      await _settle(tester);
      expect(tester.widget<Text>(find.text('Only 2 left')).style?.color,
          const Color(0xFFF6C46A));
      expect(find.byKey(const Key('add-to-cart-low')), findsOneWidget);

      await tester.pumpWidget(wrap(_listing(id: 'out', quantity: 0)));
      await _settle(tester);
      expect(find.text('Sold out'), findsOneWidget);
      expect(find.text('Out of stock'), findsNWidgets(2)); // badge + action
      expect(find.text('Add to cart'), findsNothing);
      expect(find.byKey(const Key('add-to-cart-out')), findsNothing);
      expect(find.byType(OutlinedButton), findsOneWidget);
    });

    testWidgets('featured card rim gradient paints with matching stops',
        (tester) async {
      await tester.pumpWidget(wrap(_listing(id: 'feat', isFeatured: true)));
      await _settle(tester);
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('store-product-feat')), findsOneWidget);
    });
  });

  group('Checkout sheet guidance', () {
    setUp(() {
      paymentsShown = true;
      SharedPreferences.setMockInitialValues(
          {'auth_token': 'tok', 'user_id': 'buyer-1'});
      StoreCart.of('s-ui').clear();
    });

    tearDown(() {
      StoreCart.of('s-ui').clear();
    });

    Future<void> openSheet(WidgetTester tester) async {
      await ApiService.loadSavedSession();
      final cart = StoreCart.of('s-ui');
      cart.add(const CartItem(
          listingId: 'l1',
          name: 'Samsung A15',
          price: 18000,
          category: 'Electronics',
          maxQuantity: 5));
      cart.add(const CartItem(
          listingId: 'l2',
          name: 'Case',
          price: 500,
          category: 'Electronics',
          maxQuantity: 5));
      await tester.pumpWidget(MaterialApp(
        home: StoreCartScreen(
          storeId: 's-ui',
          storeName: 'Clanix Electronics',
          animateBackground: false,
          repository: _Repo(),
        ),
      ));
      await _settle(tester);
      await tester.tap(find.byKey(const Key('cart-checkout')));
      await _settle(tester);
      expect(find.byKey(const Key('checkout-sheet')), findsOneWidget);
    }

    testWidgets('summary, choice hints, privacy note, official site and next steps',
        (tester) async {
      await openSheet(tester);

      final summary = find.byKey(const Key('checkout-order-summary'));
      expect(summary, findsOneWidget);
      expect(find.descendant(of: summary, matching: find.text('Order summary')),
          findsOneWidget);
      expect(find.descendant(of: summary, matching: find.text('2 items')),
          findsOneWidget);
      expect(find.descendant(of: summary, matching: find.text('Estimated total')),
          findsOneWidget);
      expect(find.descendant(of: summary, matching: find.text('KES 18,500')),
          findsOneWidget);

      // Each fulfilment card pairs its title with a one-line hint.
      final deliveryCard = find.byKey(const Key('checkout-fulfilment-delivery'));
      expect(
          find.descendant(of: deliveryCard, matching: find.text('Delivery')),
          findsOneWidget);
      expect(
          find.descendant(
              of: deliveryCard,
              matching: find.text(
                  'The store confirms whether it delivers there, and any charge.')),
          findsOneWidget);
      final collectCard =
          find.byKey(const Key('checkout-fulfilment-collection'));
      expect(
          find.descendant(
              of: collectCard,
              matching: find.text('The store tells you where and when.')),
          findsOneWidget);

      // Labelled address input and privacy note on the phone number.
      expect(find.text('Delivery address'), findsOneWidget);
      expect(
          find.text('Only Clanix Electronics sees it, and only for this order.'),
          findsOneWidget);

      // Provider official-site check and numbered next steps.
      expect(find.textContaining('Official site: kenyaescrow.com'),
          findsOneWidget);
      final steps = find.byKey(const Key('checkout-next-steps'));
      expect(steps, findsOneWidget);
      expect(find.descendant(of: steps, matching: find.text('What happens next')),
          findsOneWidget);
      expect(
          find.descendant(
              of: steps, matching: find.textContaining('BROKA never holds')),
          findsWidgets);

      // Under-button reassurance.
      expect(
          find.text(
              "Sending this doesn't pay for anything or commit you: the store answers first."),
          findsOneWidget);

      // Switching to collection removes the delivery address field.
      await tester.ensureVisible(collectCard);
      await _settle(tester);
      await tester.tap(collectCard);
      await _settle(tester);
      expect(find.byKey(const Key('checkout-address')), findsNothing);
      expect(find.text('Collect from store'), findsOneWidget);
    });
  });
}
