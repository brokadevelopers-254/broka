// Store orders in the app (backend api/domains/store_orders/): the models,
// the requests the seller tools send, My Store's Orders tab, the order
// screen's actions and payment record, the stock controls, the pause
// switch, and the push that opens an order.
//
// HTTP goes through a MockClient behind an injected ApiClient; nothing
// here reaches a network.
import 'dart:async';
import 'dart:convert';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/core/utils/result.dart';
import 'package:broka/features/listings/data/repositories/listings_repository.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/domain/models/store.dart';
import 'package:broka/features/stores/domain/models/store_campaign.dart';
import 'package:broka/features/stores/domain/models/store_insights.dart';
import 'package:broka/features/stores/domain/models/store_order.dart';
import 'package:broka/features/stores/domain/models/store_product.dart';
import 'package:broka/features/stores/domain/order_attention.dart';
import 'package:broka/features/stores/presentation/command_center/command_center.dart';
import 'package:broka/features/stores/presentation/my_store_screen.dart';
import 'package:broka/features/stores/presentation/store_zeno.dart' show StoreDestination;
import 'package:broka/features/stores/presentation/store_order_screen.dart';
import 'package:broka/features/stores/presentation/store_orders_tab.dart';
import 'package:broka/features/stores/presentation/widgets/store_stock_sheet.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/notification_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object? body, [int status = 200]) => http.Response.bytes(
      utf8.encode(jsonEncode(body)),
      status,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

/// A backend: [routes] maps "METHOD /path" to a handler. Every request is
/// recorded; anything unrouted answers 404, as an unknown path would.
class _Backend {
  _Backend(this.routes);
  final Map<String, FutureOr<http.Response> Function(http.Request)> routes;
  final List<http.Request> requests = [];

  late final client = ApiClient(client: MockClient((req) async {
    requests.add(req);
    final handler = routes['${req.method} ${req.url.path}'];
    if (handler == null) return _json({'detail': 'no route ${req.method} ${req.url.path}'}, 404);
    return handler(req);
  }));

  late final repo = StoresRepository(client: client);

  List<Map<String, dynamic>> bodies(String method, String path) => [
        for (final r in requests)
          if (r.method == method && r.url.path == path) jsonDecode(r.body) as Map<String, dynamic>,
      ];

  List<http.Request> calls(String method, String path) =>
      [for (final r in requests) if (r.method == method && r.url.path == path) r];
}

const _notice = 'BROKA does not receive, hold, verify or release payments for store orders. '
    'These are reports made by the buyer or the store, not confirmations from BROKA or from '
    'any payment provider.';

Map<String, dynamic> _storeJson({bool ordersEnabled = true, bool accepting = true, String? pauseNote}) => {
      'id': 's1',
      'name': 'Clanix Electronics',
      'slug': 'clanix',
      'url': 'https://broka.co.ke/store/clanix',
      'category': 'Electronics',
      'categories': ['Electronics'],
      'description': 'Phones',
      'county': 'Nairobi',
      'subcounty': 'Starehe',
      'location_description': 'Moi Avenue',
      'logo': null,
      'cover': null,
      'photo_images': [],
      'logo_url': null,
      'photos': [],
      'owner': {'verified': true, 'rating': 4.8, 'completed_deals': 12, 'member_since': '2025-01-10T00:00:00'},
      'is_active': true,
      'listing_count': 1,
      'orders_enabled': ordersEnabled,
      'accepting_orders': accepting,
      'orders_pause_note': accepting ? null : pauseNote,
    };

Map<String, dynamic> _payment({
  List<Map<String, dynamic>> reports = const [],
  List<String> allowed = const [],
  String summary = 'No payment reported yet',
  String? arrangement,
}) =>
    {
      'arrangement': arrangement,
      'arrangement_label': arrangement == null ? null : 'Direct payment to the store',
      'provider': null,
      'reports': reports,
      'summary': {
        'label': summary,
        'awaiting_external_confirmation': summary == 'Awaiting external confirmation',
        'status_note': null,
        'verified': false,
      },
      'can_choose': false,
      'allowed_reports': allowed,
      'notice': _notice,
    };

/// One order as GET /orders/{id} returns it to the store.
Map<String, dynamic> _order({
  String status = 'submitted',
  String label = 'New order request',
  List<String> actions = const ['accept', 'propose', 'decline'],
  Map<String, dynamic>? payment,
  String? declineReason,
  String role = 'seller',
}) =>
    {
      'id': 'o1',
      'reference': 'BK-1001',
      'role': role,
      'status': status,
      'status_label': label,
      'open': !['declined', 'cancelled', 'expired', 'completed'].contains(status),
      'store': {'id': 's1', 'name': 'Clanix Electronics', 'slug': 'clanix',
          'url': 'https://broka.co.ke/store/clanix'},
      'currency': 'KES',
      'items': [
        {
          'id': 'i1',
          'listing_id': 'l1',
          'name': 'Samsung A15',
          'price_unit': null,
          'image': null,
          'requested_quantity': 2,
          'requested_unit_price_minor': 1500000,
          'requested_line_total_minor': 3000000,
          'proposed_quantity': null,
          'proposed_unit_price_minor': null,
          'final_quantity': null,
          'final_unit_price_minor': null,
          'quantity': 2,
          'unit_price_minor': 1500000,
          'line_total_minor': 3000000,
          'changed': false,
          'removed': false,
          'stock_tracked': true,
          'stock_on_hand': 5,
          'stock_available': 5,
          'reserved_quantity': 0,
          'stock_state': 'none',
        },
      ],
      'totals': {
        'requested_subtotal_minor': 3000000,
        'seller_subtotal_minor': null,
        'delivery_fee_minor': null,
        'total_minor': null,
        'display_total_minor': 3000000,
        'final': false,
      },
      'fulfilment': {
        'method': 'delivery',
        'requested_method': 'delivery',
        'address': 'Kilimani, opposite Yaya Centre',
        'contact_phone': '+254712345678',
        'note': null,
        'dispatch_note': null,
      },
      'buyer_note': 'Call when near',
      'seller_note': null,
      'decline_reason': declineReason,
      'cancel_reason': null,
      'cancelled_by': null,
      'problem': null,
      'revision': 0,
      'expires_at': status == 'submitted' ? '2026-11-18T08:00:00' : null,
      'expiry_stage': status == 'submitted' ? 'seller_response' : null,
      'allowed_actions': actions,
      'payment': payment ?? _payment(),
      'events': [
        {
          'id': 'e1',
          'kind': 'submitted',
          'label': 'Order request sent',
          'actor_role': 'buyer',
          'from_status': null,
          'to_status': 'submitted',
          'revision': 0,
          'detail': null,
          'created_at': '2026-11-17T08:00:00',
        },
      ],
      'created_at': '2026-11-17T08:00:00',
      'updated_at': '2026-11-17T08:00:00',
      'buyer': {'id': 'b1', 'name': 'Amina Wanjiku', 'phone_verified': true},
      'attribution': {'surface': 'web', 'source': 'whatsapp', 'campaign': null},
    };

Map<String, dynamic> _summary() => {
      'id': 'o1',
      'reference': 'BK-1001',
      'status': 'submitted',
      'status_label': 'New order request',
      'open': true,
      'needs_action': true,
      'item_count': 2,
      'first_item': 'Samsung A15',
      'currency': 'KES',
      'total_minor': 3000000,
      'final': false,
      'fulfilment': 'delivery',
      'created_at': '2026-11-17T08:00:00',
      'updated_at': '2026-11-17T08:00:00',
      'expires_at': '2026-11-18T08:00:00',
      'store': {'id': 's1', 'name': 'Clanix Electronics', 'slug': 'clanix'},
      'buyer_name': 'Amina Wanjiku',
      'problem_reported': false,
    };

Map<String, dynamic> _ordersSummary({bool accepting = true}) => {
      'counts': {
        'needs_action': 1,
        'awaiting_buyer': 0,
        'ready_or_dispatched': 0,
        'completed': 0,
        'closed': 0,
        'by_status': {'submitted': 1},
      },
      'pipeline': {'awaiting_store': 1},
      'unread': 1,
      'accepting_orders': accepting,
    };

/// One product as GET /stores/{id}/manage/listings returns it.
Map<String, dynamic> _product(
        {bool tracked = false,
        int? quantity,
        int reserved = 0,
        int? available,
        int? onHand,
        int? inDeals}) =>
    {
      'id': 'l1',
      'seller_id': 'u1',
      'name': 'Samsung A15',
      'category': 'Electronics',
      'price': 15000,
      'lat': -1.28,
      'lng': 36.8,
      'listing_type': 'direct',
      'status': 'active',
      'photos': [],
      'cover': null,
      'quantity': quantity,
      'store_id': 's1',
      'store_slug': 'clanix',
      'store_name': 'Clanix Electronics',
      'store_state': 'live',
      'listing_fee': {'status': 'free', 'live': true, 'paid_until': null, 'needs_payment': false},
      'stock_tracked': tracked,
      'stock_reserved': reserved,
      // The shared count's own figures (backend listings/inventory.py).
      if (onHand != null) 'stock_on_hand': onHand,
      if (inDeals != null) 'stock_committed_to_deals': inDeals,
      'available_quantity': available,
      'temporarily_unavailable': false,
    };

void _tallPhone(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 4000);
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
}

Future<_Backend> _openMyStore(
  WidgetTester tester, {
  Map<String, dynamic>? store,
  Map<String, FutureOr<http.Response> Function(http.Request)> more = const {},
}) async {
  _tallPhone(tester);
  final backend = _Backend({
    'GET /stores/mine': (_) => _json(store ?? _storeJson()),
    'GET /stores/s1/manage/listings': (_) => _json({
          'items': [_product()],
          'counts': {'all': 1, 'live': 1, 'hidden': 0, 'in_deal': 0, 'sold': 0},
        }),
    ...more,
  });
  await tester.pumpWidget(MaterialApp(
      home: MyStoreScreen(
          repository: backend.repo,
          listings: ListingsRepository(client: backend.client),
          animateBackground: false)));
  await tester.pumpAndSettle();
  return backend;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = 'u1';
  });

  group('Store order models', () {
    test('an order reads as the API sends it', () {
      final o = StoreOrder.fromJson(_order());
      expect(o.reference, 'BK-1001');
      expect(o.isSeller, isTrue);
      expect(o.status, StoreOrderStatus.submitted);
      expect(o.statusLabel, 'New order request');
      expect(o.items.single.quantity, 2);
      expect(o.items.single.stockTracked, isTrue);
      expect(o.displayTotalMinor, 3000000);
      expect(o.totalMinor, isNull);
      expect(o.isDelivery, isTrue);
      expect(o.expiryStage, 'seller_response');
      expect(o.buyerName, 'Amina Wanjiku');
      expect(o.source, 'whatsapp');
      expect(o.allowedActions,
          [StoreOrderAction.accept, StoreOrderAction.propose, StoreOrderAction.decline]);
      expect(o.payment.notice, _notice);
    });

    test('a status or an action this app does not know is never acted on', () {
      final o = StoreOrder.fromJson({..._order(), 'status': 'teleported', 'allowed_actions': ['accept', 'beam_up']});
      expect(o.status, StoreOrderStatus.unknown);
      expect(o.allowedActions, [StoreOrderAction.accept]);
    });

    test('amounts are cents from the API, shown as shillings', () {
      expect(formatMinorKes(1530000), 'KES 15,300');
      expect(formatMinorKes(150050), 'KES 1,500.50');
      expect(formatMinorKes(5), 'KES 0.05');
      expect(formatMinorKes(null), '');
    });

    test("insights' orders block keeps every rate's counts, and is absent from older APIs", () {
      final orders = StoreOrderInsights.fromJson({
        'enabled': true,
        'accepting': true,
        'kpis': {
          'requests': {'value': 8, 'previous': 4, 'change_percent': 100.0},
          'completed': {'value': 3, 'previous': 0, 'change_percent': null},
        },
        'completed_value_minor': 4500000,
        'rates': [
          {'key': 'request_to_acceptance', 'numerator': 3, 'denominator': 8, 'percent': 37.5,
              'definition': 'Of the order requests made in the period, the share the store answered.'},
        ],
        'pipeline': {'awaiting_store': 2, 'stale_requests': 1, 'to_fulfil': 1},
        'definitions': {'requests': 'Order requests buyers sent in the period. A request is not a sale.'},
      })!;
      expect(orders.requests.value, 8);
      expect(orders.completed.isNew, isTrue);
      expect(orders.rates.single.numerator, 3);
      expect(orders.rates.single.denominator, 8);
      expect(orders.rates.single.label, 'Requests the store answered');
      expect(orders.staleRequests, 1);
      expect(StoreOrderInsights.fromJson(null), isNull);
      final insights = StoreInsights.fromJson({'store': {'id': 's1', 'name': 'Clanix', 'slug': 'clanix'}});
      expect(insights.orders, isNull);
    });

    test('campaigns count orders from their links only when the API sends them', () {
      final withOrders = CampaignEvents.fromJson({
        'by_kind': {'visit': 4},
        'orders': {'order_requests': 3, 'confirmed_orders': 2, 'completed_orders': 1},
      });
      expect(withOrders.orders?.requests, 3);
      expect(withOrders.orders?.confirmed, 2);
      expect(withOrders.orders?.completed, 1);
      expect(CampaignEvents.fromJson({'by_kind': {'visit': 4}}).orders, isNull);
    });

    test("a product's stock: the product list says it only for counted stock", () {
      final untracked = StoreProduct.fromJson(_product(quantity: 3, available: 3));
      expect(untracked.stockTracked, isFalse);
      expect(untracked.outOfStock, isFalse);
      expect(storeStockNote(untracked), isNull);

      final gone = StoreProduct.fromJson(_product(tracked: true, quantity: 2, reserved: 2, available: 0));
      expect(gone.outOfStock, isTrue);
      expect(storeStockNote(gone), 'Out of stock');

      final some = StoreProduct.fromJson(_product(tracked: true, quantity: 5, reserved: 2, available: 3));
      expect(storeStockNote(some), '3 in stock to order · 2 set aside');
    });

    test("a product's stock: units in chat deals are not in stock to order", () {
      // quantity is stored as on hand plus what chat deals sold: 8 = 5 + 3.
      final shared = StoreProduct.fromJson(
          _product(tracked: true, quantity: 8, onHand: 5, reserved: 2, inDeals: 1, available: 2));
      expect(shared.stockQuantity, 5);
      expect(shared.stockInDeals, 1);
      expect(storeStockNote(shared), '2 in stock to order · 2 set aside · 1 in chat deals');

      final dealsOnly = StoreProduct.fromJson(
          _product(tracked: true, quantity: 3, onHand: 3, inDeals: 3, available: 0));
      expect(dealsOnly.outOfStock, isTrue);
      expect(storeStockNote(dealsOnly), 'Out of stock');

      // A backend from before the shared count sends quantity alone.
      final older = StoreProduct.fromJson(_product(tracked: true, quantity: 4, available: 4));
      expect(older.stockQuantity, 4);
      expect(older.stockInDeals, 0);
    });

    test('a store without the orders switch shows no orders', () {
      final old = Store.fromJson(_storeJson()
        ..remove('orders_enabled')
        ..remove('accepting_orders')
        ..remove('orders_pause_note'));
      expect(old.ordersEnabled, isFalse);
      expect(old.acceptingOrders, isTrue);
      final paused = Store.fromJson(_storeJson(accepting: false, pauseNote: 'Back on Monday'));
      expect(paused.acceptingOrders, isFalse);
      expect(paused.ordersPauseNote, 'Back on Monday');
    });
  });

  group('What the seller tools send', () {
    late _Backend backend;
    setUp(() {
      backend = _Backend({
        for (final path in ['accept', 'propose', 'decline', 'cancel', 'preparing', 'dispatch', 'payment-reports'])
          'POST /orders/o1/$path': (_) => _json(_order(status: 'awaiting_buyer_confirmation')),
        'PATCH /stores/s1/manage/listings/l1/stock': (_) => _json({
              'listing_id': 'l1',
              'stock_tracked': true,
              'quantity': 5,
              'stock_reserved': 0,
              'available_quantity': 5,
              'temporarily_unavailable': false,
            }),
        'PATCH /stores/s1': (r) => _json({..._storeJson(), ...jsonDecode(r.body) as Map}),
        'GET /stores/s1/orders': (_) => _json({'items': [_summary()], 'total': 1}),
      });
    });

    test('accepting sends the delivery charge in cents and a trimmed note, nothing else', () async {
      final r = await backend.repo.acceptOrder('o1', deliveryFeeMinor: 30000, sellerNote: '  Ready by 5  ');
      expect(r, isA<Success<StoreOrder>>());
      expect(backend.bodies('POST', '/orders/o1/accept').single,
          {'delivery_fee_minor': 30000, 'seller_note': 'Ready by 5'});
    });

    test('a proposal names each line by item, with its quantity and price', () async {
      await backend.repo.proposeOrderChanges('o1',
          items: const [ProposedOrderItem(itemId: 'i1', quantity: 1, unitPriceMinor: 1400000)],
          fulfilment: 'collection',
          sellerNote: 'Only one left');
      expect(backend.bodies('POST', '/orders/o1/propose').single, {
        'items': [
          {'item_id': 'i1', 'quantity': 1, 'unit_price_minor': 1400000},
        ],
        'fulfilment': 'collection',
        'seller_note': 'Only one left',
      });
    });

    test('decline and cancel carry the reason; a blank reason is not sent', () async {
      await backend.repo.declineOrder('o1', ' Out of stock ');
      await backend.repo.cancelOrder('o1', reason: '   ');
      expect(backend.bodies('POST', '/orders/o1/decline').single, {'reason': 'Out of stock'});
      expect(backend.bodies('POST', '/orders/o1/cancel').single, isEmpty);
    });

    test('fulfilment steps post to their own paths', () async {
      await backend.repo.startPreparingOrder('o1');
      await backend.repo.dispatchOrder('o1', note: 'Rider Kevin');
      expect(backend.calls('POST', '/orders/o1/preparing'), hasLength(1));
      expect(backend.bodies('POST', '/orders/o1/dispatch').single, {'dispatch_note': 'Rider Kevin'});
    });

    test("a payment report is the seller's own, with an optional reference", () async {
      await backend.repo.reportOrderPayment('o1', kind: 'seller_confirmed_receipt', reference: ' QK12AB34 ');
      expect(backend.bodies('POST', '/orders/o1/payment-reports').single,
          {'kind': 'seller_confirmed_receipt', 'reference': 'QK12AB34'});
    });

    test('stock: the three switches go to the stock endpoint', () async {
      final r = await backend.repo.setListingStock('s1', 'l1',
          tracked: true, quantity: 5, temporarilyUnavailable: false);
      expect((r as Success<StoreListingStock>).data.availableQuantity, 5);
      expect(backend.bodies('PATCH', '/stores/s1/manage/listings/l1/stock').single,
          {'stock_tracked': true, 'quantity': 5, 'temporarily_unavailable': false});
    });

    test('pausing new orders carries the note for buyers; resuming sends none', () async {
      await backend.repo.setAcceptingOrders('s1', false, note: ' Back on Monday ');
      await backend.repo.setAcceptingOrders('s1', true);
      expect(backend.bodies('PATCH', '/stores/s1'), [
        {'accepting_orders': false, 'orders_pause_note': 'Back on Monday'},
        {'accepting_orders': true},
      ]);
    });

    test('the order list asks for one group', () async {
      final r = await backend.repo.getStoreOrders('s1', group: 'awaiting_buyer');
      expect((r as Success<StoreOrdersPage>).data.items.single.itemsLine, 'Samsung A15 and 1 more');
      expect(backend.calls('GET', '/stores/s1/orders').single.url.queryParameters['group'], 'awaiting_buyer');
    });

    test("a refusal comes back in the server's words", () async {
      final refusing = _Backend({
        'POST /orders/o1/accept': (_) => _json({
              'detail': {'code': 'ORDER_STOCK_SHORT', 'message': 'Only 1 of Samsung A15 is left.'},
            }, 409),
      });
      final r = await refusing.repo.acceptOrder('o1');
      expect(r, isA<Failure<StoreOrder>>());
      expect((r as Failure<StoreOrder>).message, 'Only 1 of Samsung A15 is left.');
    });
  });

  group('My Store: Orders', () {
    testWidgets('no Orders tab while store orders are off', (tester) async {
      await _openMyStore(tester, store: _storeJson(ordersEnabled: false));
      expect(find.text('Orders'), findsNothing);
      expect(find.byKey(const Key('my-store-tab-4')), findsNothing);
      expect(find.text('Settings'), findsOneWidget);
    });

    testWidgets('the Orders tab opens on all orders, marks what waits on the store; an order opens with its actions',
        (tester) async {
      final backend = await _openMyStore(tester, more: {
        'GET /stores/s1/orders': (_) => _json({'items': [_summary()], 'total': 1}),
        'GET /stores/s1/orders/summary': (_) => _json(_ordersSummary()),
        'GET /orders/o1': (_) => _json(_order()),
        'POST /orders/notifications/read': (_) => _json({'marked': 1, 'unread': 0}),
        'POST /orders/o1/accept': (_) => _json(_order(
              status: 'awaiting_buyer_confirmation',
              label: 'Waiting for the buyer to confirm',
              actions: ['propose', 'decline'],
            )),
      });
      // Orders sits before Settings: Products and Marketing keep their places.
      expect(find.byKey(const Key('my-store-tab-3')), findsOneWidget);
      await tester.tap(find.text('Orders'));
      await tester.pumpAndSettle();

      // The tab opens on every order (group=all) with no date filter - an
      // order never seems to vanish for having moved on - and what waits on
      // the store is counted on To do and marked on its card.
      final asked = backend.calls('GET', '/stores/s1/orders').last.url.queryParameters;
      expect(asked['group'], 'all');
      expect(asked.containsKey('created_from'), isFalse);
      expect(find.text('To do · 1'), findsOneWidget);
      expect(find.byKey(const Key('order-your-move-o1')), findsOneWidget);
      expect(find.text('BK-1001 · Amina Wanjiku'), findsOneWidget);
      expect(find.text('Samsung A15 and 1 more'), findsOneWidget);
      expect(find.text('KES 30,000'), findsOneWidget);

      await tester.tap(find.byKey(const Key('store-order-o1')));
      await tester.pumpAndSettle();
      expect(find.text('New order request'), findsOneWidget);
      expect(find.byKey(const Key('order-deadline')), findsOneWidget);
      // Opening the order reads its updates.
      expect(backend.bodies('POST', '/orders/notifications/read').single, {'order_id': 'o1'});
      // Only what the API allows now.
      expect(find.byKey(const Key('order-action-accept')), findsOneWidget);
      expect(find.byKey(const Key('order-action-propose')), findsOneWidget);
      expect(find.byKey(const Key('order-action-decline')), findsOneWidget);
      expect(find.byKey(const Key('order-action-dispatch')), findsNothing);

      // Accepting asks first, and nothing is sent until the seller says yes.
      await tester.tap(find.byKey(const Key('order-action-accept')));
      await tester.pumpAndSettle();
      expect(find.text('Accept this order?'), findsOneWidget);
      expect(backend.calls('POST', '/orders/o1/accept'), isEmpty);
      await tester.enterText(find.byKey(const Key('accept-delivery-fee')), '300');
      await tester.tap(find.byKey(const Key('accept-yes')));
      await tester.pumpAndSettle();
      expect(backend.bodies('POST', '/orders/o1/accept').single, {'delivery_fee_minor': 30000});
      expect(find.text('Waiting for the buyer to confirm'), findsOneWidget);
      expect(find.byKey(const Key('order-action-accept')), findsNothing);
    });

    testWidgets('a paused store says so on the tab, and can start again from there', (tester) async {
      var accepting = false;
      final backend = await _openMyStore(tester,
          store: _storeJson(accepting: false, pauseNote: 'Back on Monday'),
          more: {
            'GET /stores/s1/orders': (_) => _json({'items': [], 'total': 0}),
            'GET /stores/s1/orders/summary': (_) => _json(_ordersSummary(accepting: accepting)),
            'PATCH /stores/s1': (_) {
              accepting = true;
              return _json(_storeJson());
            },
          });
      await tester.tap(find.text('Orders'));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('orders-paused')), findsOneWidget);
      expect(find.textContaining('Back on Monday'), findsOneWidget);
      await tester.tap(find.byKey(const Key('orders-resume')));
      await tester.pumpAndSettle();
      expect(backend.bodies('PATCH', '/stores/s1').single, {'accepting_orders': true});
      expect(find.byKey(const Key('orders-paused')), findsNothing);
    });

    testWidgets('Settings: pausing new orders asks what buyers should be told', (tester) async {
      final backend = await _openMyStore(tester, more: {
        'PATCH /stores/s1': (r) {
          final body = jsonDecode(r.body) as Map<String, dynamic>;
          return _json(_storeJson(
              accepting: body['accepting_orders'] as bool,
              pauseNote: body['orders_pause_note'] as String?));
        },
      });
      await tester.tap(find.text('Settings'));
      await tester.pumpAndSettle();
      expect(find.text('Taking new orders'), findsOneWidget);
      await tester.tap(find.byKey(const Key('accepting-orders-switch')));
      await tester.pumpAndSettle();
      expect(find.text('Pause new orders?'), findsOneWidget);
      expect(backend.calls('PATCH', '/stores/s1'), isEmpty);
      await tester.enterText(find.byKey(const Key('pause-orders-note')), 'Back on Monday');
      await tester.tap(find.byKey(const Key('confirm-pause-orders')));
      await tester.pumpAndSettle();
      expect(backend.bodies('PATCH', '/stores/s1').single,
          {'accepting_orders': false, 'orders_pause_note': 'Back on Monday'});
      expect(find.text('Paused. Buyers see: "Back on Monday"'), findsOneWidget);
    });

    testWidgets("Products: counting a product's stock", (tester) async {
      final backend = await _openMyStore(tester, more: {
        'PATCH /stores/s1/manage/listings/l1/stock': (_) => _json({
              'listing_id': 'l1',
              'stock_tracked': true,
              'quantity': 5,
              'stock_reserved': 0,
              'available_quantity': 5,
              'temporarily_unavailable': false,
            }),
      });
      await tester.tap(find.text('Products'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('store-product-l1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('product-action-stock')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('stock-tracked-switch')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('stock-quantity-field')), '5');
      await tester.tap(find.byKey(const Key('stock-save')));
      await tester.pumpAndSettle();
      expect(backend.bodies('PATCH', '/stores/s1/manage/listings/l1/stock').single,
          {'stock_tracked': true, 'quantity': 5, 'temporarily_unavailable': false});
    });

    testWidgets("Products: what orders and chat deals were promised can't be counted away",
        (tester) async {
      final backend = await _openMyStore(tester, more: {
        'GET /stores/s1/manage/listings': (_) => _json({
              'items': [
                _product(tracked: true, quantity: 8, onHand: 5, reserved: 2, inDeals: 1, available: 2),
              ],
              'counts': {'all': 1, 'live': 1, 'hidden': 0, 'in_deal': 0, 'sold': 0},
            }),
      });
      await tester.tap(find.text('Products'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('store-product-l1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('product-action-stock')));
      await tester.pumpAndSettle();

      // On hand - not the stored quantity, which also counts what chat deals sold.
      final field = tester.widget<TextField>(find.byKey(const Key('stock-quantity-field')));
      expect(field.controller!.text, '5');
      expect(find.byKey(const Key('stock-in-deals')), findsOneWidget);
      expect(find.text('1 in chat deals still under way.'), findsOneWidget);
      expect(find.text('2 free for new orders and deals.'), findsOneWidget);
      // Counting can stop while orders hold units: they stay set aside.
      final tracking = tester.widget<SwitchListTile>(find.byKey(const Key('stock-tracked-switch')));
      expect(tracking.onChanged, isNotNull);

      await tester.enterText(find.byKey(const Key('stock-quantity-field')), '2');
      await tester.tap(find.byKey(const Key('stock-save')));
      await tester.pumpAndSettle();
      expect(find.text('3 of these are promised: 2 to accepted orders and 1 to chat deals. '
          'Set at least 3.'), findsOneWidget);
      expect(backend.calls('PATCH', '/stores/s1/manage/listings/l1/stock'), isEmpty);
    });

    testWidgets("Products: a product that isn't counted says what orders and deals left", (tester) async {
      final backend = await _openMyStore(tester, more: {
        'GET /stores/s1/manage/listings': (_) => _json({
              // 3 stated: 1 set aside for an order, 1 in a chat deal.
              'items': [_product(quantity: 3, reserved: 1, inDeals: 1, available: 1)],
              'counts': {'all': 1, 'live': 1, 'hidden': 0, 'in_deal': 0, 'sold': 0},
            }),
        'PATCH /stores/s1/manage/listings/l1/stock': (_) => _json({
              'listing_id': 'l1',
              'stock_tracked': false,
              'quantity': 3,
              'stock_reserved': 1,
              'available_quantity': 1,
              'temporarily_unavailable': true,
            }),
      });
      await tester.tap(find.text('Products'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('store-product-l1')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('product-action-stock')));
      await tester.pumpAndSettle();
      expect(
          tester.widget<Text>(find.byKey(const Key('stock-untracked-note'))).data,
          "Not counted: orders and chat deals take from the listing's quantity (3), and with "
          'none left it shows as sold. 1 can be ordered now.');
      // Not counted, the sheet sends no quantity.
      await tester.tap(find.byKey(const Key('stock-paused-switch')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('stock-save')));
      await tester.pumpAndSettle();
      expect(backend.bodies('PATCH', '/stores/s1/manage/listings/l1/stock').single,
          {'stock_tracked': false, 'temporarily_unavailable': true});
    });

    testWidgets('no stock controls while store orders are off', (tester) async {
      await _openMyStore(tester, store: _storeJson(ordersEnabled: false));
      await tester.tap(find.text('Products'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('store-product-l1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('product-action-stock')), findsNothing);
      expect(find.byKey(const Key('product-action-price')), findsOneWidget);
    });
  });

  group('The order screen', () {
    Future<_Backend> openOrder(WidgetTester tester, Map<String, dynamic> order,
        {Map<String, FutureOr<http.Response> Function(http.Request)> more = const {}}) async {
      _tallPhone(tester);
      final backend = _Backend({
        'GET /orders/o1': (_) => _json(order),
        'POST /orders/notifications/read': (_) => _json({'marked': 0, 'unread': 0}),
        ...more,
      });
      await tester.pumpWidget(MaterialApp(
          home: StoreOrderScreen(orderId: 'o1', repo: backend.repo, animateBackground: false)));
      await tester.pumpAndSettle();
      return backend;
    }

    Future<Object?> tapMessage(WidgetTester tester, Map<String, dynamic> order) async {
      _tallPhone(tester);
      final backend = _Backend({
        'GET /orders/o1': (_) => _json(order),
        'POST /orders/notifications/read': (_) => _json({'marked': 0, 'unread': 0}),
      });
      Object? pushed;
      await tester.pumpWidget(MaterialApp(
        home: StoreOrderScreen(orderId: 'o1', repo: backend.repo, animateBackground: false),
        onGenerateRoute: (settings) {
          if (settings.name == '/direct-chat') pushed = settings.arguments;
          return MaterialPageRoute(builder: (_) => const Scaffold(body: Text('the conversation')));
        },
      ));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('order-message')));
      await tester.tap(find.byKey(const Key('order-message')));
      await tester.pumpAndSettle();
      expect(find.text('the conversation'), findsOneWidget);
      return pushed;
    }

    testWidgets("Message the buyer opens the store's own conversation with them", (tester) async {
      final pushed = await tapMessage(tester, _order());
      expect(pushed, {
        'storeId': 's1',
        'storeName': 'Clanix Electronics',
        'role': 'seller',
        'buyer_id': 'b1',
        'counterpartName': 'Amina Wanjiku',
      });
    });

    testWidgets('a buyer looking at their order in the app messages the store', (tester) async {
      final order = _order(role: 'buyer', label: 'Waiting for the store to reply', actions: const ['cancel'])
        ..remove('buyer');
      final pushed = await tapMessage(tester, order);
      expect(pushed, {'storeId': 's1', 'storeName': 'Clanix Electronics', 'role': 'buyer'});
      expect(find.text('Message Clanix Electronics'), findsNothing); // the chat is open now
    });

    testWidgets("the store's stock line takes chat deals off what is free", (tester) async {
      final order = _order();
      ((order['items'] as List).first as Map<String, dynamic>).addAll({
        'stock_on_hand': 5,
        'stock_available': 2,
        'stock_committed_to_deals': 1,
        'reserved_quantity': 2,
        'stock_state': 'reserved',
      });
      await openOrder(tester, order);
      expect(tester.widget<Text>(find.byKey(const Key('order-item-stock-i1'))).data,
          'Stock: 5 on hand, 2 free to order, 1 in chat deals, 2 set aside for this order');
    });

    testWidgets("a product the store doesn't count still shows what is free", (tester) async {
      final order = _order();
      ((order['items'] as List).first as Map<String, dynamic>).addAll({
        'stock_tracked': false,
        'stock_on_hand': null,
        'stock_available': 0,
        'stock_committed_to_deals': 0,
        'reserved_quantity': 2,
        'stock_state': 'reserved',
      });
      await openOrder(tester, order);
      expect(tester.widget<Text>(find.byKey(const Key('order-item-stock-i1'))).data,
          'Stock: 0 free to order, 2 set aside for this order');
    });

    testWidgets('declining needs a reason the buyer will see', (tester) async {
      final backend = await openOrder(tester, _order(), more: {
        'POST /orders/o1/decline': (_) => _json(_order(
              status: 'declined', label: 'Declined', actions: [], declineReason: 'Out of stock')),
      });
      await tester.tap(find.byKey(const Key('order-action-decline')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-prompt-yes')));
      await tester.pumpAndSettle();
      expect(find.text('Say why, in a few words - the buyer will see it.'), findsOneWidget);
      expect(backend.calls('POST', '/orders/o1/decline'), isEmpty);

      await tester.enterText(find.byKey(const Key('order-prompt-field')), 'Out of stock');
      await tester.tap(find.byKey(const Key('order-prompt-yes')));
      await tester.pumpAndSettle();
      expect(backend.bodies('POST', '/orders/o1/decline').single, {'reason': 'Out of stock'});
      expect(find.text('Declined: Out of stock'), findsOneWidget);
      // An order that ended without a sale has nothing to pay and nothing to do.
      expect(find.text('Payment'), findsNothing);
      expect(find.byKey(const Key('order-action-decline')), findsNothing);
    });

    testWidgets('"Not now" sends nothing', (tester) async {
      final backend = await openOrder(tester,
          _order(status: 'confirmed', label: 'Confirmed - ready to prepare', actions: ['start_preparing', 'dispatch', 'cancel']));
      await tester.tap(find.byKey(const Key('order-action-start_preparing')));
      await tester.pumpAndSettle();
      expect(find.text('Start preparing?'), findsOneWidget);
      await tester.tap(find.text('Not now'));
      await tester.pumpAndSettle();
      expect(backend.calls('POST', '/orders/o1/preparing'), isEmpty);
    });

    testWidgets('a refusal is shown in the server\'s words, and the order is read again', (tester) async {
      final backend = await openOrder(tester,
          _order(status: 'confirmed', label: 'Confirmed - ready to prepare', actions: ['start_preparing', 'dispatch', 'cancel']),
          more: {
            'POST /orders/o1/preparing': (_) => _json({
                  'detail': {'code': 'ORDER_STATE_CONFLICT', 'message': 'The buyer cancelled this order.'},
                }, 409),
          });
      await tester.tap(find.byKey(const Key('order-action-start_preparing')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-confirm-yes')));
      await tester.pumpAndSettle();
      expect(find.text('The buyer cancelled this order.'), findsOneWidget);
      expect(backend.calls('GET', '/orders/o1'), hasLength(2));
    });

    testWidgets('payment lines say who reported them, and that BROKA verified nothing', (tester) async {
      final backend = await openOrder(
        tester,
        _order(
          status: 'confirmed',
          label: 'Confirmed - ready to prepare',
          actions: ['start_preparing', 'dispatch', 'cancel'],
          payment: _payment(
            arrangement: 'direct_to_seller',
            summary: 'Awaiting external confirmation',
            allowed: ['seller_confirmed_receipt'],
            reports: [
              {
                'kind': 'buyer_reported_payment_sent',
                'label': 'Buyer reported payment sent',
                'actor_role': 'buyer',
                'reference': 'QK12AB34',
                'note': null,
                'created_at': '2026-11-17T09:00:00',
                'verified': false,
              },
            ],
          ),
        ),
        more: {
          'POST /orders/o1/payment-reports': (_) => _json(_order(status: 'confirmed', actions: const [])),
        },
      );
      expect(find.byKey(const Key('order-payment-notice')), findsOneWidget);
      expect(find.text('Buyer reported payment sent'), findsOneWidget);
      expect(find.textContaining('Reported by the buyer'), findsOneWidget);
      expect(find.textContaining('not verified by BROKA'), findsOneWidget);
      expect(find.text('Awaiting external confirmation'), findsOneWidget);
      expect(find.textContaining('Payment verified'), findsNothing);
      expect(find.textContaining('BROKA verified'), findsNothing);

      final report = find.byKey(const Key('order-report-seller_confirmed_receipt'));
      await tester.ensureVisible(report);
      await tester.pumpAndSettle();
      await tester.tap(report);
      await tester.pumpAndSettle();
      expect(find.text('Record that you received the payment?'), findsOneWidget);
      await tester.enterText(find.byKey(const Key('order-prompt-field')), 'QK12AB34');
      await tester.tap(find.byKey(const Key('order-prompt-yes')));
      await tester.pumpAndSettle();
      expect(backend.bodies('POST', '/orders/o1/payment-reports').single,
          {'kind': 'seller_confirmed_receipt', 'reference': 'QK12AB34'});
    });

    testWidgets('a proposal lowers a quantity and sends every line', (tester) async {
      final backend = await openOrder(tester, _order(), more: {
        'POST /orders/o1/propose': (_) => _json(_order(
              status: 'seller_proposed_changes',
              label: 'Waiting for the buyer to review your changes',
              actions: ['propose', 'decline'],
            )),
      });
      await tester.tap(find.byKey(const Key('order-action-propose')));
      await tester.pumpAndSettle();
      expect(find.text('Propose changes'), findsWidgets);
      await tester.tap(find.byKey(const Key('propose-less-i1')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('propose-qty-i1')), findsOneWidget);
      expect(tester.widget<Text>(find.byKey(const Key('propose-qty-i1'))).data, '1');
      await tester.tap(find.byKey(const Key('propose-send')));
      await tester.pumpAndSettle();
      expect(backend.bodies('POST', '/orders/o1/propose').single, {
        'items': [
          {'item_id': 'i1', 'quantity': 1, 'unit_price_minor': 1500000},
        ],
      });
      expect(find.text('Waiting for the buyer to review your changes'), findsOneWidget);
    });
  });

  group('The push about an order', () {
    tearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await ApiService.loadSavedSession();
    });

    Future<List<RouteSettings>> tapPush(WidgetTester tester, Map<String, dynamic> data) async {
      final key = GlobalKey<NavigatorState>();
      NotificationService.instance.navigatorKey = key;
      final opened = <RouteSettings>[];
      await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        home: const SizedBox(),
        onGenerateRoute: (s) {
          opened.add(s);
          return MaterialPageRoute(builder: (_) => const SizedBox());
        },
      ));
      await NotificationService.instance.navigateFromPayload(data);
      await tester.pump();
      return opened;
    }

    testWidgets('opens the order it is about', (tester) async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1'});
      await ApiService.loadSavedSession();
      final opened = await tapPush(tester, {
        'type': 'store_order',
        'order_id': 'o1',
        'status': 'submitted',
        'event': 'submitted',
        'role': 'seller',
        'screen': 'store_order',
      });
      expect(opened.map((s) => s.name).toList(), ['/store-order']);
      expect(opened.single.arguments, {'orderId': 'o1'});
    });

    testWidgets('a signed-out phone signs in first', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await ApiService.loadSavedSession();
      final opened = await tapPush(tester, {'type': 'store_order', 'order_id': 'o1'});
      expect(opened.map((s) => s.name).toList(), ['/auth']);
    });
  });

  group('The orders popup', () {
    // 10:00 on Thursday 3 December 2026.
    final t0 = DateTime(2026, 12, 3, 10);

    Map<String, dynamic> row(String id, String status, {String? expires}) => {
          ..._summary(),
          'id': id,
          'reference': 'BK-$id',
          'status': status,
          'buyer_name': 'Buyer $id',
          'needs_action': true,
          'waiting_on': 'seller',
          'expires_at': expires,
        };

    Map<String, dynamic> update(String id, String order, String kind, {String role = 'seller', bool read = false}) =>
        {'id': id, 'order_id': order, 'kind': kind, 'role': role, 'title': 'Update $id', 'body': 'b',
          'created_at': '2026-12-03T06:00:00', 'read': read};

    /// A store with two new requests (o2's deadline sooner than o1's) and a
    /// confirmed order to prepare: three waiting, three unread updates.
    late List<Map<String, dynamic>> updates;
    late List<Map<String, dynamic>> waiting;
    var waitingTotal = 3;
    var isStore = true;
    var updatesFail = false;
    late _Backend backend;

    setUp(() async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1'});
      await ApiService.loadSavedSession();
      NotificationService.instance.resetOrderAttention();
      updates = [
        update('u3', 'o3', 'buyer_confirmed'),
        update('u2', 'o2', 'submitted'),
        update('u1', 'o1', 'submitted'),
      ];
      waiting = [
        row('o2', 'submitted', expires: '2026-12-03T09:00:00'),
        row('o1', 'submitted', expires: '2026-12-04T09:00:00'),
        row('o3', 'confirmed'),
      ];
      waitingTotal = 3;
      isStore = true;
      updatesFail = false;
      backend = _Backend({
        'GET /stores/mine': (_) => isStore ? _json(_storeJson()) : http.Response('null', 200),
        'GET /stores/s1/orders': (_) => _json({'items': waiting, 'total': waitingTotal}),
        'GET /stores/s1/orders/summary': (_) => _json({
              ..._ordersSummary(),
              'counts': {'needs_action': waitingTotal, 'new': 2, 'to_fulfil': 1, 'by_status': {}},
            }),
        'GET /orders/notifications': (_) => updatesFail
            ? _json({'detail': 'down'}, 500)
            : _json({'items': updates, 'unread': updates.length}),
        'POST /orders/notifications/read': (_) => _json({'marked': 0, 'unread': 0}),
      });
    });
    tearDown(() async {
      SharedPreferences.setMockInitialValues({});
      await ApiService.loadSavedSession();
    });

    /// The app, on [route], with every route the popup can open recorded.
    Future<List<RouteSettings>> openApp(WidgetTester tester, {String route = '/home'}) async {
      final key = GlobalKey<NavigatorState>();
      NotificationService.instance.navigatorKey = key;
      final opened = <RouteSettings>[];
      await tester.pumpWidget(MaterialApp(
        navigatorKey: key,
        initialRoute: route,
        onGenerateRoute: (s) {
          // The initial route also builds its parent, '/': not something the popup opened.
          if (s.name != route && s.name != '/') opened.add(s);
          return MaterialPageRoute(settings: s, builder: (_) => const Scaffold(body: Text('a screen')));
        },
      ));
      await tester.pumpAndSettle();
      return opened;
    }

    /// Starts a check; it runs on the fake clock like the screens do, and
    /// stays pending while the popup is up.
    Future<bool> startCheck({DateTime? at}) => NotificationService.instance.checkOrderAttention(
        repository: backend.repo, clock: () => at ?? t0, waitForHome: Duration.zero);

    /// A check that is not expected to draw anything.
    Future<bool> check(WidgetTester tester, {DateTime? at}) async {
      final done = startCheck(at: at);
      await tester.pumpAndSettle();
      return done;
    }

    String? title(WidgetTester tester) =>
        tester.widgetList<Text>(find.byKey(const Key('order-attention-title'))).firstOrNull?.data;

    testWidgets('one popup for everything waiting: how many, what kind, the first few', (tester) async {
      await openApp(tester);
      // Not awaited: the popup stays up until the owner answers it.
      final shown = startCheck();
      await tester.pumpAndSettle();
      expect(title(tester), '3 orders need you');
      expect(find.text('2 new requests to answer'), findsOneWidget);
      expect(find.text('1 confirmed order to prepare'), findsOneWidget);
      expect(find.text('3 unread updates'), findsOneWidget);
      // The first few, soonest deadline first: not one popup per order.
      expect(find.byKey(const Key('order-attention')), findsOneWidget);
      expect(find.byKey(const Key('order-attention-row-o2')), findsOneWidget);
      expect(find.text('View order BK-o2'), findsOneWidget);
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      expect(await shown, isTrue);
      // It only looked: nothing was marked read or answered.
      expect(backend.requests.where((r) => r.method != 'GET'), isEmpty);
    });

    testWidgets('View order opens the most urgent order', (tester) async {
      final opened = await openApp(tester);
      final shown = startCheck();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-attention-view')));
      await tester.pumpAndSettle();
      expect(await shown, isTrue);
      expect(opened.map((s) => s.name).toList(), ['/store-order']);
      expect(opened.single.arguments, {'orderId': 'o2'});
      expect(find.byKey(const Key('order-attention')), findsNothing);
    });

    testWidgets('Go to Orders opens My Store on its Orders', (tester) async {
      final opened = await openApp(tester);
      final shown = startCheck();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-attention-orders')));
      await tester.pumpAndSettle();
      expect(await shown, isTrue);
      expect(opened.map((s) => s.name).toList(), ['/store-manage']);
      expect(opened.single.arguments, {'destination': 'orders'});
    });

    testWidgets('dismissed is seen: the same updates never come back, not even after a restart', (tester) async {
      await openApp(tester);
      final first = startCheck();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      expect(await first, isTrue);

      // Opened again a minute later: nothing new, so nothing.
      expect(await check(tester, at: t0.add(const Duration(minutes: 1))), isFalse);
      expect(find.byKey(const Key('order-attention')), findsNothing);
      // And after the app was closed and opened: the phone remembers.
      NotificationService.instance.resetOrderAttention();
      expect(await check(tester, at: t0.add(const Duration(hours: 5))), isFalse);
      expect(find.byKey(const Key('order-attention')), findsNothing);
    });

    testWidgets('a new update later brings one popup with the whole picture', (tester) async {
      await openApp(tester);
      final first = startCheck();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      await first;

      updates = [update('u4', 'o4', 'submitted'), ...updates];
      waiting = [row('o4', 'submitted', expires: '2026-12-03T08:00:00'), ...waiting];
      waitingTotal = 4;
      final second = startCheck(at: t0.add(const Duration(hours: 1)));
      await tester.pumpAndSettle();
      // Everything waiting - not just the new one - and the unread updates.
      expect(title(tester), '4 orders need you');
      expect(find.text('4 unread updates'), findsOneWidget);
      expect(find.text('View order BK-o4'), findsOneWidget);
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      expect(await second, isTrue);
    });

    testWidgets('read updates are not news: orders already opened raise nothing', (tester) async {
      await openApp(tester);
      // The owner opened them (here or on the website): the server says read.
      updates = [];
      expect(await check(tester), isFalse);
      expect(find.byKey(const Key('order-attention')), findsNothing);
    });

    testWidgets("updates addressed to the owner as a buyer are not the store's", (tester) async {
      await openApp(tester);
      updates = [update('b1', 'ob', 'seller_accepted', role: 'buyer')];
      waiting = [];
      waitingTotal = 0;
      expect(await check(tester), isFalse);
    });

    testWidgets('nothing waiting, no store, or a failed read draws no popup', (tester) async {
      await openApp(tester);
      updates = [];
      waiting = [];
      waitingTotal = 0;
      expect(await check(tester), isFalse);

      NotificationService.instance.resetOrderAttention();
      isStore = false;
      final before = backend.requests.length;
      expect(await check(tester), isFalse);
      expect([for (final r in backend.requests.skip(before)) r.url.path], ['/stores/mine'],
          reason: 'no store, no order reads');

      NotificationService.instance.resetOrderAttention();
      isStore = true;
      updates = [update('u9', 'o9', 'submitted')];
      waiting = [row('o9', 'submitted')];
      waitingTotal = 1;
      updatesFail = true;
      expect(await check(tester), isFalse, reason: 'never from half of the picture');
      // The failed look was not "seen": the next one shows it.
      updatesFail = false;
      NotificationService.instance.resetOrderAttention();
      final shown = startCheck();
      await tester.pumpAndSettle();
      expect(title(tester), '1 order needs you');
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      expect(await shown, isTrue);
    });

    testWidgets('never over a call, or over the order the owner is already looking at', (tester) async {
      for (final route in ['/voip-call', '/store-order']) {
        NotificationService.instance.resetOrderAttention();
        await openApp(tester, route: route);
        expect(await check(tester), isFalse, reason: route);
        expect(find.byKey(const Key('order-attention')), findsNothing, reason: route);
      }
      // Not told, so told when they are back on a screen it may be drawn on.
      NotificationService.instance.resetOrderAttention();
      await openApp(tester);
      final shown = startCheck();
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('order-attention')), findsOneWidget);
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      await shown;
    });

    testWidgets('a resume right after another asks nothing: no second popup, no second round of requests', (tester) async {
      await openApp(tester);
      final first = startCheck();
      await tester.pumpAndSettle();
      final asked = backend.requests.length;
      // While it is up, and soon after, further checks do nothing.
      expect(await check(tester, at: t0.add(const Duration(seconds: 5))), isFalse);
      expect(backend.requests.length, asked);
      expect(find.byKey(const Key('order-attention')), findsOneWidget);
      await tester.tap(find.byKey(const Key('order-attention-dismiss')));
      await tester.pumpAndSettle();
      await first;
      expect(await check(tester, at: t0.add(const Duration(seconds: 20))), isFalse);
      expect(backend.requests.length, asked);
    });

    testWidgets('a signed-out phone is not asked anything', (tester) async {
      SharedPreferences.setMockInitialValues({});
      await ApiService.loadSavedSession();
      await openApp(tester);
      expect(await check(tester), isFalse);
      expect(backend.requests, isEmpty);
    });

    testWidgets('tapping an order push is the owner arriving for it: no popup over it', (tester) async {
      final opened = await openApp(tester);
      await NotificationService.instance.navigateFromPayload({'type': 'store_order', 'order_id': 'o2'});
      await tester.pumpAndSettle();
      expect(opened.map((s) => s.name).toList(), ['/store-order']);
      expect(await check(tester, at: t0.add(const Duration(seconds: 3))), isFalse);
    });

    testWidgets('the ledger keeps one phone\'s accounts apart and stays short', (tester) async {
      await OrderAttentionLedger.record('a', ['update:1', 'update:2']);
      await OrderAttentionLedger.record('b', ['update:9']);
      expect(await OrderAttentionLedger.shown('a'), {'update:1', 'update:2'});
      expect(await OrderAttentionLedger.shown('b'), {'update:9'});
      await OrderAttentionLedger.record('a', [for (var i = 0; i < 260; i++) 'update:x$i']);
      final kept = await OrderAttentionLedger.shown('a');
      expect(kept.length, 200);
      expect(kept.contains('update:x259'), isTrue);
      expect(kept.contains('update:1'), isFalse, reason: 'the oldest go first');
    });
  });

  group('My Store opens where it is asked to', () {
    testWidgets('on Orders, from the popup', (tester) async {
      _tallPhone(tester);
      final backend = _Backend({
        'GET /stores/mine': (_) => _json(_storeJson()),
        'GET /stores/s1/manage/listings': (_) => _json({
              'items': [_product()],
              'counts': {'all': 1, 'live': 1, 'hidden': 0, 'in_deal': 0, 'sold': 0},
            }),
        'GET /stores/s1/orders': (_) => _json({'items': [_summary()], 'total': 1}),
        'GET /stores/s1/orders/summary': (_) => _json(_ordersSummary()),
      });
      await tester.pumpWidget(MaterialApp(
          home: MyStoreScreen(
              repository: backend.repo,
              listings: ListingsRepository(client: backend.client),
              animateBackground: false,
              initialDestination: StoreDestination.orders)));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('orders-list')), findsOneWidget);
      expect(find.text('Every order, and whose move it is'), findsOneWidget);
    });
  });

  group('The Orders dashboard', () {
    // 10:00 on Thursday 3 December 2026, on the phone's clock.
    final now = DateTime(2026, 12, 3, 10);

    Map<String, dynamic> row(String id, String status, String label,
            {String? waitingOn, bool needsAction = false}) =>
        {
          ..._summary(),
          'id': id,
          'reference': 'BK-$id',
          'status': status,
          'status_label': label,
          'needs_action': needsAction,
          if (waitingOn != null) 'waiting_on': waitingOn,
          'expires_at': null,
        };

    Future<_Backend> openTab(WidgetTester tester,
        {List<Map<String, dynamic>> Function(http.Request)? items}) async {
      _tallPhone(tester);
      final backend = _Backend({
        'GET /stores/s1/orders': (r) {
          final list = items?.call(r) ??
              [
                row('o1', 'submitted', 'New order request', waitingOn: 'seller', needsAction: true),
                row('o2', 'awaiting_buyer_confirmation', 'Waiting for the buyer to confirm', waitingOn: 'buyer'),
                row('o3', 'dispatched', 'On its way'),
                row('o4', 'declined', 'Declined'),
                row('o5', 'ready_for_pickup', 'Ready for collection'),
              ];
          return _json({'items': list, 'total': list.length, 'counts': _ordersSummary()['counts']});
        },
        'GET /stores/s1/orders/summary': (_) => _json(_ordersSummary()),
      });
      await tester.pumpWidget(MaterialApp(
          home: Scaffold(
              body: StoreOrdersTab(
        store: Store.fromJson(_storeJson()),
        repo: backend.repo,
        onStoreChanged: (_) {},
        clock: () => now,
      ))));
      await tester.pumpAndSettle();
      return backend;
    }

    String text(WidgetTester tester, Key key) =>
        (tester.widget<Text>(find.descendant(of: find.byKey(key), matching: find.byType(Text)).first)).data!;

    testWidgets('opens on all orders, each saying where it is and whose move it is', (tester) async {
      final backend = await openTab(tester);
      expect(backend.calls('GET', '/stores/s1/orders').single.url.queryParameters['group'], 'all');
      expect(tester.widget<CcChip>(find.byKey(const Key('orders-group-all'))).selected, isTrue);
      expect(tester.widget<CcChip>(find.byKey(const Key('orders-when-any'))).selected, isTrue);
      expect(text(tester, const Key('order-stage-o1')), 'New');
      expect(text(tester, const Key('order-stage-o2')), 'Waiting for buyer');
      expect(text(tester, const Key('order-stage-o3')), 'On the way');
      expect(text(tester, const Key('order-stage-o4')), 'Cancelled');
      expect(text(tester, const Key('order-stage-o5')), 'Ready for collection');
      // The store's move, and the buyer's, apart - never both.
      expect(find.byKey(const Key('order-your-move-o1')), findsOneWidget);
      expect(find.byKey(const Key('order-your-move-o2')), findsNothing);
      for (final id in ['o3', 'o4', 'o5']) {
        expect(find.byKey(Key('order-your-move-$id')), findsNothing);
      }
      // The server's exact words stay beside the dashboard's.
      expect(find.text('Waiting for the buyer to confirm'), findsOneWidget);
    });

    testWidgets('each date filter asks for its own days, with the counts for the same days', (tester) async {
      final backend = await openTab(tester);
      final expected = {
        'today': (DateTime(2026, 12, 3), DateTime(2026, 12, 4)),
        'yesterday': (DateTime(2026, 12, 2), DateTime(2026, 12, 3)),
        'last7': (DateTime(2026, 11, 27), DateTime(2026, 12, 4)),
        'last30': (DateTime(2026, 11, 4), DateTime(2026, 12, 4)),
      };
      for (final MapEntry(key: name, value: (from, to)) in expected.entries) {
        await tester.ensureVisible(find.byKey(Key('orders-when-$name')));
        await tester.tap(find.byKey(Key('orders-when-$name')));
        await tester.pumpAndSettle();
        final list = backend.calls('GET', '/stores/s1/orders').last.url.queryParameters;
        final counts = backend.calls('GET', '/stores/s1/orders/summary').last.url.queryParameters;
        expect(DateTime.parse(list['created_from']!), from.toUtc(), reason: name);
        expect(DateTime.parse(list['created_to']!), to.toUtc(), reason: name);
        expect(counts['created_from'], list['created_from'], reason: '$name: the counts are for the same days');
        expect(counts['created_to'], list['created_to']);
        expect(list['group'], 'all', reason: 'the group stays as it was');
      }
    });

    testWidgets('dates, search, a group and the sort are asked for together', (tester) async {
      final backend = await openTab(tester);
      await tester.ensureVisible(find.byKey(const Key('orders-when-last7')));
      await tester.tap(find.byKey(const Key('orders-when-last7')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('orders-group-needs_action')));
      await tester.tap(find.byKey(const Key('orders-group-needs_action')));
      await tester.pumpAndSettle();
      await tester.enterText(find.byKey(const Key('orders-search')), 'amina');
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('orders-sort')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Highest total').last);
      await tester.pumpAndSettle();
      final asked = backend.calls('GET', '/stores/s1/orders').last.url.queryParameters;
      expect(asked['group'], 'needs_action');
      expect(asked['q'], 'amina');
      expect(asked['sort'], 'value_high');
      expect(DateTime.parse(asked['created_from']!), DateTime(2026, 11, 27).toUtc());
    });

    testWidgets('an empty list says which filters are on and where the other orders are', (tester) async {
      await openTab(tester, items: (r) => const []);
      expect(find.text('No orders yet'), findsOneWidget);
      await tester.ensureVisible(find.byKey(const Key('orders-when-yesterday')));
      await tester.tap(find.byKey(const Key('orders-when-yesterday')));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.byKey(const Key('orders-group-completed')));
      await tester.tap(find.byKey(const Key('orders-group-completed')));
      await tester.pumpAndSettle();
      expect(find.text('No orders in Completed received yesterday'), findsOneWidget);
      expect(find.textContaining('Orders at other stages are under All orders.'), findsOneWidget);
      expect(find.textContaining('Orders from other days: choose Any time.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('orders-empty-any-time')));
      await tester.pumpAndSettle();
      expect(find.text('No orders in Completed'), findsOneWidget);
      await tester.tap(find.byKey(const Key('orders-empty-all')));
      await tester.pumpAndSettle();
      expect(find.text('No orders yet'), findsOneWidget);
    });
  });
}
