import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/core/utils/result.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/domain/models/store_order.dart';
import 'package:broka/features/stores/presentation/store_cart_screen.dart';
import 'package:broka/features/stores/presentation/widgets/menu_store_section.dart';
import 'package:broka/features/stores/presentation/widgets/order_request_chat_card.dart';
import 'package:broka/screens/negotiation_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/services/notification_service.dart';

import 'support/fake_api.dart';

class _HttpCall {
  _HttpCall(this.method, this.uri, this.headers, this.body);
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final Map<String, dynamic> body;
}

class _FakeHttpClient extends http.BaseClient {
  _FakeHttpClient(this.handler);
  final Object? Function(_HttpCall call) handler;
  final List<_HttpCall> calls = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final raw = await request.finalize().bytesToString();
    final body = raw.isEmpty ? <String, dynamic>{} : jsonDecode(raw) as Map<String, dynamic>;
    final call = _HttpCall(request.method, request.url, request.headers, body);
    calls.add(call);
    final out = handler(call);
    final status = out is _StatusBody ? out.status : 200;
    final payload = out is _StatusBody ? out.body : (out ?? <String, dynamic>{});
    return http.StreamedResponse(
      http.ByteStream.fromBytes(utf8.encode(jsonEncode(payload))),
      status,
      headers: {'content-type': 'application/json'},
    );
  }
}

class _StatusBody {
  const _StatusBody(this.status, this.body);
  final int status;
  final Object body;
}

Map<String, dynamic> orderJson({
  String id = 'o1',
  String role = 'seller',
  String status = 'submitted',
  List<String> allowed = const ['accept', 'decline'],
  Map<String, dynamic>? payment,
  String? declineReason,
}) =>
    {
      'id': id,
      'reference': 'BK-7K3F9QX2',
      'role': role,
      'status': status,
      'status_label': status == 'confirmed' ? 'Confirmed - the store is next' : 'New order request',
      'open': true,
      'store': {'id': 's1', 'name': 'Clanix', 'slug': 'clanix'},
      'currency': 'KES',
      'items': [
        {
          'id': 'i1',
          'listing_id': 'l1',
          'name': 'Samsung A15',
          'quantity': 2,
          'requested_quantity': 2,
          'requested_unit_price_minor': 1500000,
          'requested_line_total_minor': 3000000,
          'unit_price_minor': 1500000,
          'line_total_minor': 3000000,
        }
      ],
      'totals': {
        'requested_subtotal_minor': 3000000,
        'delivery_fee_minor': null,
        'total_minor': status == 'confirmed' ? 3000000 : null,
        'display_total_minor': 3000000,
        'final': status == 'confirmed',
      },
      'fulfilment': {
        'method': 'delivery',
        'requested_method': 'delivery',
        'address': 'Kilimani, opposite Yaya Centre',
      },
      'decline_reason': declineReason,
      'revision': 1,
      'allowed_actions': allowed,
      'payment': payment ??
          {
            'arrangement': 'independent_escrow',
            'arrangement_label': 'Independent escrow',
            'provider': {
              'id': 'kenyaescrow',
              'name': 'Kenya Escrow',
              'url': 'https://kenyaescrow.com',
              'domain': 'kenyaescrow.com',
            },
            'reports': [],
            'can_choose': true,
            'allowed_reports': role == 'buyer' && status == 'confirmed'
                ? ['buyer_reported_escrow_initiated']
                : [],
          },
      'created_at': '2026-12-24T06:00:00',
      'updated_at': '2026-12-24T06:00:00',
    };

class _FakeStoresRepo extends StoresRepository {
  _FakeStoresRepo() : super(client: ApiClient(client: _FakeHttpClient((_) => {})));

  int awaitingReply = 0;
  StoreOrder? created;
  Map<String, dynamic>? createdBody;
  String? idempotencyKey;

  @override
  Future<int> getUnattendedOrderCount(String storeId) async => awaitingReply;

  @override
  Future<List<EscrowProviderOption>> getEscrowProviders() async => const [
        EscrowProviderOption(
            id: 'kenyaescrow',
            name: 'Kenya Escrow',
            websiteUrl: 'https://kenyaescrow.com',
            domain: 'kenyaescrow.com'),
      ];

  @override
  Future<Result<StoreOrder>> createStoreOrder({
    required String storeId,
    required List<Map<String, dynamic>> items,
    String fulfilment = 'delivery',
    String? deliveryAddress,
    String? contactPhone,
    String? note,
    String? paymentArrangement,
    String? paymentProviderId,
    required String idempotencyKey,
  }) async {
    this.idempotencyKey = idempotencyKey;
    createdBody = {
      'store_id': storeId,
      'items': items,
      'fulfilment': fulfilment,
      'delivery_address': deliveryAddress,
      'payment_arrangement': paymentArrangement,
      'payment_provider_id': paymentProviderId,
    };
    created = StoreOrder.fromJson(orderJson(role: 'buyer'));
    return Success(created!);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    installFakeApi();
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'com.llfbandit.record/messages',
    ]) {
      messenger.setMockMethodCallHandler(MethodChannel(name), (_) async => null);
    }
    paymentsShown = true;
  });

  tearDownAll(() {
    paymentsShown = false;
  });

  setUp(() {
    SharedPreferences.setMockInitialValues({'auth_token': 't', 'user_id': 'buyer-1'});
    ApiService.currentUserId = 'buyer-1';
    StoreCart.resetAll();
  });

  group('StoresRepository chat-first methods', () {
    test('createStoreOrder posts items, payment choice and idempotency header', () async {
      final httpClient = _FakeHttpClient((call) {
        if (call.uri.path == '/orders' && call.method == 'POST') {
          return orderJson(role: 'buyer');
        }
        return const _StatusBody(404, {'detail': 'not found'});
      });
      final repo = StoresRepository(client: ApiClient(client: httpClient));
      final order = await repo.createStoreOrder(
        storeId: 's1',
        items: [
          {'listing_id': 'l1', 'quantity': 2}
        ],
        fulfilment: 'delivery',
        deliveryAddress: 'Kilimani',
        paymentArrangement: 'independent_escrow',
        paymentProviderId: 'kenyaescrow',
        idempotencyKey: 'cart-key-123456',
      );
      expect(order, isA<Success<StoreOrder>>());
      final data = (order as Success<StoreOrder>).data;
      expect(data.id, 'o1');
      final call = httpClient.calls.single;
      expect(call.headers['x-idempotency-key'], 'cart-key-123456');
      expect(call.body['payment_arrangement'], 'independent_escrow');
      expect(call.body['payment_provider_id'], 'kenyaescrow');
    });

    test('acceptOrder instant flag, decline reason code and summary count', () async {
      final httpClient = _FakeHttpClient((call) {
        if (call.uri.path.endsWith('/orders/summary')) return {'awaiting_reply': 4};
        if (call.uri.path.endsWith('/escrow-providers')) {
          return {
            'providers': [
              {
                'id': 'kenyaescrow',
                'name': 'Kenya Escrow',
                'website_url': 'https://kenyaescrow.com/',
                'canonical_domain': 'kenyaescrow.com',
              }
            ]
          };
        }
        if (call.uri.path.endsWith('/payment-arrangement')) {
          return orderJson(role: 'buyer', status: 'confirmed');
        }
        return orderJson(status: 'confirmed');
      });
      final repo = StoresRepository(client: ApiClient(client: httpClient));

      await repo.acceptOrder('o1', confirmImmediately: true, deliveryFeeMinor: 15000);
      await repo.declineOrder('o1', '', reasonCode: 'out_of_stock');
      await repo.chooseOrderPayment('o1', arrangement: 'independent_escrow', providerId: 'kenyaescrow');
      final count = await repo.getUnattendedOrderCount('s1');
      final providers = await repo.getEscrowProviders();

      final accept = httpClient.calls.firstWhere((c) => c.uri.path == '/orders/o1/accept');
      expect(accept.body['confirm_immediately'], isTrue);
      expect(accept.body['delivery_fee_minor'], 15000);
      final decline = httpClient.calls.firstWhere((c) => c.uri.path == '/orders/o1/decline');
      expect(decline.body['reason_code'], 'out_of_stock');
      final pay = httpClient.calls.firstWhere((c) => c.uri.path == '/orders/o1/payment-arrangement');
      expect(pay.body, {'arrangement': 'independent_escrow', 'provider_id': 'kenyaescrow'});
      expect(count, 4);
      expect(providers.single.id, 'kenyaescrow');
      expect(providers.single.domain, 'kenyaescrow.com');
    });
  });

  group('OrderRequestChatCard', () {
    testWidgets('seller accepts instantly or declines with a preset reason', (tester) async {
      final calls = <MapEntry<String, Map<String, dynamic>>>[];
      Future<void> onAction(String action, Map<String, dynamic> body) async {
        calls.add(MapEntry(action, body));
      }

      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: OrderRequestChatCard(
            order: StoreOrder.fromJson(orderJson()),
            fallbackText: 'Summary',
            onAction: onAction,
          ),
        ),
      ));

      await tester.tap(find.byKey(const Key('order-card-accept')));
      await tester.pump();
      expect(calls.first.key, 'accept');
      expect(calls.first.value['confirm_immediately'], true);

      await tester.tap(find.byKey(const Key('order-card-decline')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('order-decline-reason-out_of_stock')));
      await tester.pumpAndSettle();
      expect(calls.last.key, 'decline');
      expect(calls.last.value['reason_code'], 'out_of_stock');
    });

    testWidgets('buyer sees Pay CTA on provider domain and escrow report after accept', (tester) async {
      final actions = <String>[];
      final order = StoreOrder.fromJson(orderJson(
        role: 'buyer',
        status: 'confirmed',
        allowed: const [],
      ));
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: OrderRequestChatCard(
            order: order,
            fallbackText: 'Summary',
            onAction: (a, b) async => actions.add('$a:${b['kind']}'),
          ),
        ),
      ));

      final pay = find.byKey(const Key('order-card-pay'));
      expect(pay, findsOneWidget);
      expect(find.textContaining('kenyaescrow.com'), findsWidgets);
      await tester.tap(find.byKey(const Key('order-card-report-escrow')));
      await tester.pump();
      expect(actions, contains('payment-reports:buyer_reported_escrow_initiated'));
    });
  });

  group('Menu store card badge', () {
    testWidgets('shows unattended order count on Manage store', (tester) async {
      final httpClient = _FakeHttpClient((call) {
        if (call.uri.path == '/stores/mine') {
          return {'id': 's1', 'name': 'Clanix', 'slug': 'clanix', 'is_active': true, 'listing_count': 12};
        }
        if (call.uri.path.endsWith('/orders/summary')) return {'awaiting_reply': 3};
        if (call.uri.path.endsWith('/stats')) {
          return {
            'days': 7,
            'visits': {'total': 0, 'by_day': [], 'by_source': {}, 'by_surface': {}},
            'shares': {'total': 0, 'by_channel': {}},
          };
        }
        return <String, dynamic>{};
      });
      final repo = StoresRepository(client: ApiClient(client: httpClient));
      tester.view.physicalSize = const Size(420, 1100);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(body: MenuStoreSection(repository: repo)),
      ));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 50));

      expect(find.byKey(const Key('menu-store-awaiting-badge')), findsOneWidget);
      expect(find.descendant(of: find.byKey(const Key('menu-store-awaiting-badge')), matching: find.text('3')),
          findsOneWidget);
      expect(find.textContaining('waiting for your reply'), findsWidgets);
    });
  });

  group('StoreCartScreen chat checkout', () {
    CartItem item(String id, String name, double price) =>
        CartItem(listingId: id, name: name, price: price, category: 'Electronics', maxQuantity: 5);

    testWidgets('sends one order for the whole cart and opens the store chat', (tester) async {
      await ApiService.loadSavedSession();
      final repo = _FakeStoresRepo();
      String? openedStore;
      final cart = StoreCart.of('s1');
      cart.add(item('l1', 'Samsung A15', 18000));
      cart.add(item('l2', 'Case', 500));

      await tester.pumpWidget(MaterialApp(
        home: StoreCartScreen(
          storeId: 's1',
          storeName: 'Clanix Electronics',
          animateBackground: false,
          repository: repo,
          onOpenChat: (ctx, storeId, storeName) => openedStore = storeId,
        ),
      ));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('cart-checkout')));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('checkout-sheet')), findsOneWidget);

      await tester.enterText(find.byKey(const Key('checkout-address')), 'Kilimani, opposite Yaya Centre');
      await tester.dragUntilVisible(
          find.byKey(const Key('checkout-submit')), find.byKey(const Key('checkout-sheet')), const Offset(0, -120));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('checkout-submit')));
      await tester.pumpAndSettle();

      expect(repo.createdBody, isNotNull);
      expect((repo.createdBody!['items'] as List).length, 2);
      expect(repo.createdBody!['payment_arrangement'], 'independent_escrow');
      expect(repo.idempotencyKey, isNotNull);
      expect(cart.isEmpty, isTrue);
      expect(openedStore, 's1');
    });

    testWidgets('when payments are hidden, no escrow option and direct payment only', (tester) async {
      paymentsShown = false;
      addTearDown(() => paymentsShown = true);
      await ApiService.loadSavedSession();
      final repo = _FakeStoresRepo();
      final cart = StoreCart.of('s1');
      cart.add(item('l1', 'Samsung A15', 18000));

      await tester.pumpWidget(MaterialApp(
        home: StoreCartScreen(
          storeId: 's1',
          storeName: 'Clanix',
          animateBackground: false,
          repository: repo,
          onOpenChat: (ctx, s, n) {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('cart-checkout')));
      await tester.pumpAndSettle();

      final sheet = find.byKey(const Key('checkout-sheet'));
      expect(find.descendant(of: sheet, matching: find.textContaining('scrow')), findsNothing);
      await tester.enterText(find.byKey(const Key('checkout-address')), 'Kilimani');
      await tester.dragUntilVisible(
          find.byKey(const Key('checkout-submit')), find.byKey(const Key('checkout-sheet')), const Offset(0, -120));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('checkout-submit')));
      await tester.pumpAndSettle();
      expect(repo.createdBody!['payment_arrangement'], 'direct_to_seller');
    });
  });

  group('Push routing for chat-first order alerts', () {
    testWidgets('store_order push with store_id opens the direct chat thread', (tester) async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1'});
      await ApiService.loadSavedSession();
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
      await NotificationService.instance.navigateFromPayload({
        'type': 'store_order',
        'order_id': 'o1',
        'store_id': 's1',
        'buyer_id': 'u2',
        'role': 'seller',
      });
      await tester.pump();
      expect(opened.single.name, '/direct-chat');
      final args = opened.single.arguments as Map<String, dynamic>;
      expect(args['storeId'], 's1');
      expect(args['role'], 'seller');
      expect(args['buyer_id'], 'u2');
    });

    testWidgets('NegotiationScreen renders order_request summary as live card and accepts it', (tester) async {
      SharedPreferences.setMockInitialValues({'auth_token': 'tok', 'user_id': 'seller-1'});
      await ApiService.loadSavedSession();
      ApiService.currentUserId = 'seller-1';
      var accepted = false;
      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/store/s1/history') {
          return [
            {
              'id': 'm1',
              'role': 'buyer',
              'content': 'Hi Jane, asking if 2 x Samsung A15 is available',
              'msg_type': 'order_request',
              'store_order_id': 'o1',
              'created_at': '2026-12-24T06:00:00',
            }
          ];
        }
        if (p == '/orders/o1/accept') {
          accepted = true;
          return orderJson(status: 'confirmed', allowed: const ['start_preparing']);
        }
        if (p == '/orders/chat-cards') {
          return {
            'cards': {
              'o1': accepted
                  ? orderJson(status: 'confirmed', allowed: const ['start_preparing'])
                  : orderJson(),
            }
          };
        }
        if (p.contains('read-status') || p.contains('thread-info')) return <String, dynamic>{};
        return null;
      });
      final args = {'storeId': 's1', 'storeName': 'Clanix', 'role': 'seller', 'buyer_id': 'u2'};
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (_) => MaterialPageRoute(
          settings: RouteSettings(arguments: args),
          builder: (_) => const NegotiationScreen(animateBackground: false),
        ),
      ));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('order-request-card')), findsOneWidget);
      await tester.tap(find.byKey(const Key('order-card-accept')));
      await tester.pumpAndSettle();
      expect(accepted, isTrue);
      final acceptCalls = fakeRequests.where((r) => r.uri.path == '/orders/o1/accept');
      expect(fakeRequests.where((r) => r.method == 'GET' && r.uri.path == '/orders/o1'), isEmpty);
      expect((acceptCalls.single.json as Map)['confirm_immediately'], isTrue);
      await tester.pumpWidget(const SizedBox());
      setFakeRoute(null);
    });

    test('ChatMessage round-trips store_order_id', () {
      final m = ChatMessage.fromJson({
        'role': 'buyer',
        'content': 'Order summary',
        'msg_type': 'order_request',
        'store_order_id': 'o1',
        'id': 'm1',
      });
      expect(m.storeOrderId, 'o1');
      expect(m.toJson()['store_order_id'], 'o1');
      final msg = m;
      expect(msg.msgType, 'order_request');
    });
  });
}
