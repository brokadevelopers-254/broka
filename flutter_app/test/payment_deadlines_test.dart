import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
import 'package:broka/features/stores/presentation/widgets/order_request_chat_card.dart';
import 'package:broka/screens/negotiation_screen.dart';
import 'package:broka/services/api_service.dart';

import 'support/fake_api.dart';

Map<String, dynamic> _orderJson({
  String id = 'o1',
  String role = 'seller',
  String status = 'confirmed',
  List<String> allowed = const [],
  String arrangement = 'independent_escrow',
  Map<String, dynamic>? deadline,
  String? providerId = 'kenyaescrow',
}) =>
    {
      'id': id,
      'reference': 'BK-DEADLINE',
      'role': role,
      'status': status,
      'status_label': 'Confirmed',
      'open': true,
      'store': {'id': 's1', 'name': 'Clanix', 'slug': 'clanix'},
      'currency': 'KES',
      'items': const [
        {
          'id': 'i1',
          'listing_id': 'l1',
          'name': 'Samsung A15',
          'quantity': 1,
          'requested_quantity': 1,
          'requested_unit_price_minor': 1500000,
          'requested_line_total_minor': 1500000,
          'unit_price_minor': 1500000,
          'line_total_minor': 1500000,
        }
      ],
      'totals': {
        'requested_subtotal_minor': 1500000,
        'total_minor': 1500000,
        'display_total_minor': 1500000,
        'final': true,
      },
      'fulfilment': {
        'method': 'delivery',
        'requested_method': 'delivery',
        'address': 'Juja'
      },
      'revision': 1,
      'allowed_actions': allowed,
      'payment': {
        'arrangement': arrangement,
        'arrangement_label':
            arrangement == 'direct_to_seller' ? 'Pay directly' : 'Escrow',
        'provider': arrangement == 'independent_escrow' && providerId != null
            ? {
                'id': providerId,
                'name': 'Kenya Escrow',
                'url': 'https://kenyaescrow.com/',
                'domain': 'kenyaescrow.com',
              }
            : null,
        'summary': {
          'label': 'Not verified',
          'awaiting_external_confirmation':
              deadline?['state'] == 'external_payment_pending',
          'verified': false,
        },
        'reports': const [],
        'can_choose': false,
        'allowed_reports': const [],
        'notice': 'BROKA never holds money.',
        if (deadline != null) 'deadline': deadline,
      },
      'created_at': '2026-12-24T06:00:00',
      'updated_at': '2026-12-24T06:00:00',
    };

Map<String, dynamic> _contractDeadline(String key) {
  final path =
      File('../web/src/test/payment-deadline-contract.json').existsSync()
          ? '../web/src/test/payment-deadline-contract.json'
          : 'web/src/test/payment-deadline-contract.json';
  final all = jsonDecode(File(path).readAsStringSync()) as Map<String, dynamic>;
  return (all[key] as Map).cast<String, dynamic>();
}

class _Call {
  _Call(this.method, this.path, this.body);
  final String method;
  final String path;
  final Map<String, dynamic> body;
}

class _FakeHttp extends http.BaseClient {
  _FakeHttp(this.handler);
  final Object? Function(_Call call) handler;
  final List<_Call> calls = [];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final raw = await request.finalize().bytesToString();
    final body = raw.isEmpty
        ? <String, dynamic>{}
        : (jsonDecode(raw) as Map).cast<String, dynamic>();
    final call = _Call(request.method, request.url.path, body);
    calls.add(call);
    final out = handler(call);
    return http.StreamedResponse(
      http.ByteStream.fromBytes(
          utf8.encode(jsonEncode(out ?? <String, dynamic>{}))),
      200,
      headers: {'content-type': 'application/json'},
    );
  }
}

class _CheckoutRepo extends StoresRepository {
  _CheckoutRepo({this.futureProviders, this.throwProviders = false})
      : super(client: ApiClient(client: _FakeHttp((_) => {})));

  final Future<List<EscrowProviderOption>>? futureProviders;
  final bool throwProviders;
  Map<String, dynamic>? lastCreate;

  @override
  Future<List<EscrowProviderOption>> getEscrowProviders() {
    if (throwProviders) return Future.error(Exception('directory offline'));
    return futureProviders ??
        Future.value(const [
          EscrowProviderOption(
              id: 'kenyaescrow',
              name: 'Kenya Escrow',
              websiteUrl: 'https://kenyaescrow.com/',
              domain: 'kenyaescrow.com'),
        ]);
  }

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
    lastCreate = {
      'arrangement': paymentArrangement,
      'provider_id': paymentProviderId,
    };
    return Success(StoreOrder.fromJson(_orderJson(role: 'buyer')));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(() {
    installFakeApi();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final name in [
      'xyz.luan/audioplayers',
      'xyz.luan/audioplayers.global',
      'com.llfbandit.record/messages',
    ]) {
      messenger.setMockMethodCallHandler(
          MethodChannel(name), (_) async => null);
    }
    paymentsShown = true;
  });

  tearDownAll(() => paymentsShown = false);

  setUp(() {
    SharedPreferences.setMockInitialValues(
        {'auth_token': 't', 'user_id': 'buyer-1'});
    ApiService.currentUserId = 'buyer-1';
    StoreCart.resetAll();
  });

  group('StoreOrderPaymentDeadline model + shared web/Flutter contract', () {
    test(
        'parses all four backend contract states verbatim from the shared JSON',
        () {
      final cd = StoreOrderPaymentDeadline.fromJson(
          _contractDeadline('counting_down'));
      expect(cd.state, 'counting_down');
      expect(cd.label, 'Escrow payment window open');
      expect(cd.remainingText, '23h 59m left');
      expect(cd.secondsRemaining, 86340);
      expect(cd.extensionDurationLabel, '24 hours');
      expect(cd.hasCountdown, isTrue);

      final passed = StoreOrderPaymentDeadline.fromJson(
          _contractDeadline('deadline_passed'));
      expect(passed.state, 'deadline_passed');
      expect(passed.inResolution, isTrue);
      expect(passed.remainingText, '23h 30m left');
      expect(passed.extensionCount, 1);
      expect(passed.maxExtensions, 2);

      final ext = StoreOrderPaymentDeadline.fromJson(
          _contractDeadline('external_payment_pending'));
      expect(ext.isExternalPending, isTrue);
      expect(ext.remainingText, isNull);
      expect(ext.escrowInitiatedReportedAt, isNotNull);

      final direct = StoreOrderPaymentDeadline.fromJson(
          _contractDeadline('direct_not_applicable'));
      expect(direct.state, 'not_applicable');
      expect(direct.hasCountdown, isFalse);
    });

    test(
        'legacy order JSON without payment.deadline defaults safely (no invented timer)',
        () {
      final o = StoreOrder.fromJson(_orderJson());
      expect(o.payment.deadline.state, 'not_applicable');
      expect(o.payment.deadline.remainingText, isNull);
      expect(o.can(StoreOrderAction.approvePaymentExtension), isFalse);
    });
  });

  group('OrderRequestChatCard payment.deadline banners and extension buttons',
      () {
    testWidgets(
        'renders backend labels/remainingText identically and never a local timer on external/direct',
        (tester) async {
      final cd =
          StoreOrderPaymentDeadline.fromJson(_contractDeadline('counting_down'))
              .toJsonLike();
      Future<void> noop(String a, Map<String, dynamic> b) async {}

      Widget cardFor(Map<String, dynamic> d,
              {String role = 'buyer', List<String> allowed = const []}) =>
          MaterialApp(
            home: Scaffold(
              body: SingleChildScrollView(
                child: OrderRequestChatCard(
                  order: StoreOrder.fromJson(_orderJson(
                    role: role,
                    allowed: allowed,
                    arrangement: d['state'] == 'not_applicable'
                        ? 'direct_to_seller'
                        : 'independent_escrow',
                    deadline: d,
                  )),
                  fallbackText: 'Summary',
                  onAction: noop,
                ),
              ),
            ),
          );

      await tester.pumpWidget(cardFor(cd));
      expect(find.textContaining('Escrow payment window open'), findsOneWidget);
      expect(find.textContaining('23h 59m left'), findsOneWidget);

      await tester.pumpWidget(cardFor(_contractDeadline('deadline_passed')));
      expect(
          find.byKey(const Key('order-card-deadline-passed')), findsOneWidget);
      expect(find.textContaining('23h 30m left'), findsWidgets);
      expect(find.text('Extensions used: 1/2'), findsOneWidget);

      await tester
          .pumpWidget(cardFor(_contractDeadline('external_payment_pending')));
      expect(
          find.byKey(const Key('order-card-external-pending')), findsOneWidget);
      expect(
          find.byKey(const Key('order-card-payment-deadline')), findsNothing);
      expect(find.textContaining('23h'), findsNothing);

      await tester
          .pumpWidget(cardFor(_contractDeadline('direct_not_applicable')));
      expect(
          find.byKey(const Key('order-card-payment-deadline')), findsNothing);
      expect(find.byKey(const Key('order-card-deadline-passed')), findsNothing);
      expect(find.byKey(const Key('order-card-hold')), findsNothing);
      expect(find.textContaining('min left'), findsNothing);
    });

    testWidgets(
        'seller extension button fires approve_payment_extension; buyer button fires request',
        (tester) async {
      final actions = <String>[];
      final sellerOrder = StoreOrder.fromJson(_orderJson(
        role: 'seller',
        allowed: const ['approve_payment_extension'],
        deadline: {
          ..._contractDeadline('counting_down'),
          'extension_requested_at': '2026-12-24T07:00:00Z',
        },
      ));
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: OrderRequestChatCard(
            order: sellerOrder,
            fallbackText: 'Summary',
            onAction: (a, b) async => actions.add(a),
          ),
        ),
      ));
      expect(find.text('Buyer requested more time'), findsOneWidget);
      await tester.tap(find.byKey(const Key('order-card-extend-payment')));
      await tester.pump();
      expect(actions, ['approve_payment_extension']);

      final buyerOrder = StoreOrder.fromJson(_orderJson(
        role: 'buyer',
        allowed: const ['request_payment_extension'],
        deadline: _contractDeadline('counting_down'),
      ));
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: OrderRequestChatCard(
            order: buyerOrder,
            fallbackText: 'Summary',
            onAction: (a, b) async => actions.add(a),
          ),
        ),
      ));
      await tester.tap(find.byKey(const Key('order-card-request-extension')));
      await tester.pump();
      expect(actions.last, 'request_payment_extension');
    });
  });

  group('StoresRepository batched cards and extension endpoints', () {
    test(
        'getOrderChatCards makes ONE POST for 15 ids and parses all cards; skips unauthorized',
        () async {
      final ids = List.generate(15, (i) => 'order-$i');
      final httpFake = _FakeHttp((call) {
        expect(call.path, '/orders/chat-cards');
        expect(call.method, 'POST');
        final reqIds = (call.body['ids'] as List).cast<String>();
        expect(reqIds, ids);
        return {
          'cards': {
            for (final id in ids)
              id: _orderJson(
                  id: id,
                  role: 'buyer',
                  allowed: const ['request_payment_extension']),
          }
        };
      });
      final repo = StoresRepository(client: ApiClient(client: httpFake));
      final r = await repo.getOrderChatCards([...ids, ids.first]); // dedupes
      expect(r, isA<Success<Map<String, StoreOrder>>>());
      final map = (r as Success<Map<String, StoreOrder>>).data;
      expect(map.length, 15);
      expect(map['order-3']!.allowedActions,
          contains(StoreOrderAction.requestPaymentExtension));
      expect(httpFake.calls, hasLength(1));

      // Unauthorized response (backend omits others' orders) -> missing ids absent, no exception.
      final emptyFake = _FakeHttp((_) => {'cards': <String, dynamic>{}});
      final repo2 = StoresRepository(client: ApiClient(client: emptyFake));
      final r2 = await repo2.getOrderChatCards(['other-users-order']);
      expect((r2 as Success<Map<String, StoreOrder>>).data, isEmpty);
    });

    test('extension endpoints POST to the exact backend routes', () async {
      final httpFake = _FakeHttp((call) {
        if (call.path == '/orders/o1/payment-extension') {
          return _orderJson(deadline: _contractDeadline('deadline_passed'));
        }
        if (call.path == '/orders/o1/payment-extension-request') {
          return _orderJson(role: 'buyer');
        }
        return {};
      });
      final repo = StoresRepository(client: ApiClient(client: httpFake));
      final a = await repo.approvePaymentExtension('o1');
      expect(a, isA<Success<StoreOrder>>());
      final b = await repo.requestPaymentExtension('o1', note: 'Need an hour');
      expect(b, isA<Success<StoreOrder>>());
      expect(httpFake.calls[0].method, 'POST');
      expect(httpFake.calls[0].body, isEmpty);
      expect(httpFake.calls[1].body, {'note': 'Need an hour'});
    });
  });

  group('Flutter checkout escrow directory safety (fix 1)', () {
    CartItem item() => const CartItem(
        listingId: 'l1',
        name: 'Router',
        price: 3500,
        category: 'Electronics',
        maxQuantity: 5);

    Future<void> openAndSubmit(WidgetTester tester, _CheckoutRepo repo) async {
      await ApiService.loadSavedSession();
      StoreCart.of('s1').add(item());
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
    }

    Future<void> submitSheet(WidgetTester tester) async {
      await tester.enterText(find.byKey(const Key('checkout-address')),
          'Juja Gate, near the stage');
      await tester.dragUntilVisible(find.byKey(const Key('checkout-submit')),
          find.byKey(const Key('checkout-sheet')), const Offset(0, -140));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('checkout-submit')));
      await tester.pumpAndSettle();
    }

    FilledButton rawSubmit(WidgetTester tester) =>
        tester.widget<FilledButton>(find.byKey(const Key('checkout-submit')));

    Future<void> expectSubmitDisabled(WidgetTester tester) async {
      await tester.dragUntilVisible(
          find.byKey(const Key('checkout-submit')),
          find.byKey(const Key('checkout-sheet')),
          const Offset(0, -140));
      await tester.pumpAndSettle();
      expect(rawSubmit(tester).onPressed, isNull);
      await tester.tap(find.byKey(const Key('checkout-submit')));
      await tester.pumpAndSettle();
    }

    Future<void> tapDirect(WidgetTester tester) async {
      await tester.ensureVisible(find.byKey(const Key('checkout-pay-direct')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('checkout-pay-direct')));
      await tester.pumpAndSettle();
    }

    testWidgets(
        'empty provider directory disables escrow and submits direct_to_seller only after explicit tap',
        (tester) async {
      final repo = _CheckoutRepo(futureProviders: Future.value(const []));
      await openAndSubmit(tester, repo);
      expect(
          find.byKey(const Key('checkout-escrow-unavailable')), findsOneWidget);
      final tile = tester.widget<RadioListTile<String>>(
          find.byKey(const Key('checkout-pay-escrow')));
      expect(tile.onChanged, isNull);
      await tester.enterText(
          find.byKey(const Key('checkout-address')), 'Juja Gate, near the stage');
      await expectSubmitDisabled(tester);
      expect(repo.lastCreate, isNull);
      await tapDirect(tester);
      await submitSheet(tester);
      expect(repo.lastCreate,
          {'arrangement': 'direct_to_seller', 'provider_id': null});
    });

    testWidgets(
        'failing provider fetch communicates unavailability and submits direct only after explicit choice',
        (tester) async {
      final repo = _CheckoutRepo(throwProviders: true);
      await openAndSubmit(tester, repo);
      await tester.enterText(
          find.byKey(const Key('checkout-address')), 'Juja Gate, near the stage');
      await expectSubmitDisabled(tester);
      await tapDirect(tester);
      await submitSheet(tester);
      expect(repo.lastCreate,
          {'arrangement': 'direct_to_seller', 'provider_id': null});
    });

    testWidgets(
        'buyer who picks direct before slow providers arrive is never switched to escrow',
        (tester) async {
      final completer = Completer<List<EscrowProviderOption>>();
      final repo = _CheckoutRepo(futureProviders: completer.future);
      await openAndSubmit(tester, repo);
      // Loading in flight: submit is disabled (no accidental direct fallback).
      await tester.enterText(
          find.byKey(const Key('checkout-address')), 'Juja Gate, near the stage');
      await expectSubmitDisabled(tester);
      expect(repo.lastCreate, isNull);
      expect(find.text('Checking payment options…'), findsOneWidget);
      await tester.tap(find.byKey(const Key('checkout-pay-direct')));
      await tester.pump();
      // Even an explicit direct choice cannot submit while providers load.
      await expectSubmitDisabled(tester);
      expect(repo.lastCreate, isNull);
      completer.complete(const [
        EscrowProviderOption(
            id: 'kenyaescrow',
            name: 'Kenya Escrow',
            websiteUrl: 'https://kenyaescrow.com/',
            domain: 'kenyaescrow.com'),
      ]);
      await tester.pumpAndSettle();
      await submitSheet(tester);
      expect(repo.lastCreate,
          {'arrangement': 'direct_to_seller', 'provider_id': null});
    });
  });

  group('checkout submit during slow provider load', () {
    testWidgets(
        'submitting before provider loading finishes cannot create an accidental direct order',
        (tester) async {
      SharedPreferences.setMockInitialValues(
          {'auth_token': 'tok', 'user_id': 'buyer-1'});
      await ApiService.loadSavedSession();
      StoreCart.of('s-slow').add(const CartItem(
          listingId: 'l-slow',
          name: 'Router',
          price: 3500,
          category: 'Electronics',
          maxQuantity: 5));
      addTearDown(() {
        StoreCart.of('s-slow').clear();
      });
      final completer = Completer<List<EscrowProviderOption>>();
      final repo = _CheckoutRepo(futureProviders: completer.future);
      await tester.pumpWidget(MaterialApp(
        home: StoreCartScreen(
          storeId: 's-slow',
          storeName: 'Clanix',
          animateBackground: false,
          repository: repo,
          onOpenChat: (ctx, s, n) {},
        ),
      ));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('cart-checkout')));
      await tester.pumpAndSettle();
      await tester.enterText(
          find.byKey(const Key('checkout-address')), 'Juja Gate, near the stage');
      await tester.dragUntilVisible(
          find.byKey(const Key('checkout-submit')),
          find.byKey(const Key('checkout-sheet')),
          const Offset(0, -140));
      await tester.pumpAndSettle();

      FilledButton rawSubmit() => tester.widget<FilledButton>(find.byKey(const Key('checkout-submit')));
      expect(rawSubmit().onPressed, isNull);
      await tester.tap(find.byKey(const Key('checkout-submit')));
      await tester.pumpAndSettle();
      expect(repo.lastCreate, isNull);

      completer.complete(const [
        EscrowProviderOption(
            id: 'kenyaescrow',
            name: 'Kenya Escrow',
            websiteUrl: 'https://kenyaescrow.com/',
            domain: 'kenyaescrow.com'),
      ]);
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('checkout-providers-loading')), findsNothing);
      expect(rawSubmit().onPressed, isNotNull);
      await tester.tap(find.byKey(const Key('checkout-submit')));
      await tester.pumpAndSettle();
      expect(repo.lastCreate,
          {'arrangement': 'independent_escrow', 'provider_id': 'kenyaescrow'});
    });
  });

  group('NegotiationScreen batched chat cards (fix 3)', () {
    testWidgets(
        'loads 3 order_request cards with ONE POST /orders/chat-cards and zero per-card GETs, and approves extension',
        (tester) async {
      tester.view.physicalSize = const Size(1200, 3600);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });
      SharedPreferences.setMockInitialValues(
          {'auth_token': 'tok', 'user_id': 'seller-1'});
      await ApiService.loadSavedSession();
      ApiService.currentUserId = 'seller-1';
      var extended = false;

      setFakeRoute((uri) {
        final p = uri.path;
        if (p == '/negotiate/store/s1/history') {
          return [
            for (final id in ['o1', 'o2', 'o3'])
              {
                'id': 'm-$id',
                'role': 'buyer',
                'content': 'Order $id summary',
                'msg_type': 'order_request',
                'store_order_id': id,
                'created_at': '2026-12-24T06:00:00',
              }
          ];
        }
        if (p == '/orders/chat-cards') {
          return {
            'cards': {
              for (final id in ['o1', 'o2', 'o3'])
                id: _orderJson(
                  id: id,
                  role: 'seller',
                  allowed: id == 'o1' && !extended
                      ? const ['approve_payment_extension']
                      : const ['start_preparing'],
                  deadline:
                      id == 'o1' ? _contractDeadline('counting_down') : null,
                ),
            }
          };
        }
        if (p == '/orders/o1/payment-extension') {
          extended = true;
          return _orderJson(
            id: 'o1',
            role: 'seller',
            allowed: const ['start_preparing'],
            deadline: {
              ..._contractDeadline('counting_down'),
              'extension_count': 1
            },
          );
        }
        if (p.contains('read-status') || p.contains('thread-info')) {
          return <String, dynamic>{};
        }
        return null;
      });
      clearFakeRequests();
      addTearDown(() {
        setFakeRoute(null);
        clearFakeRequests();
      });

      final args = {
        'storeId': 's1',
        'storeName': 'Clanix',
        'role': 'seller',
        'buyer_id': 'u2'
      };
      await tester.pumpWidget(MaterialApp(
        onGenerateRoute: (_) => MaterialPageRoute(
          settings: RouteSettings(arguments: args),
          builder: (_) => const NegotiationScreen(animateBackground: false),
        ),
      ));
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('order-request-card')), findsNWidgets(3));
      final batchCalls = fakeRequests
          .where((r) => r.uri.path == '/orders/chat-cards')
          .toList();
      expect(batchCalls, isNotEmpty);
      expect(batchCalls.every((r) => r.method == 'POST'), isTrue);
      // Never a GET per order card.
      expect(
          fakeRequests.where((r) =>
              r.method == 'GET' &&
              RegExp(r'^/orders/o[123]$').hasMatch(r.uri.path)),
          isEmpty);
      // First batch request carried all 3 ids.
      final firstBody =
          jsonDecode(batchCalls.first.body) as Map<String, dynamic>;
      expect((firstBody['ids'] as List).toSet(), {'o1', 'o2', 'o3'});

      // Card action routes through repository to POST /orders/o1/payment-extension.
      await tester.ensureVisible(
          find.byKey(const Key('order-card-extend-payment')).first);
      await tester.pumpAndSettle();
      await tester
          .tap(find.byKey(const Key('order-card-extend-payment')).first);
      await tester.pumpAndSettle();
      expect(extended, isTrue);
      expect(
          fakeRequests.where((r) =>
              r.method == 'POST' &&
              r.uri.path == '/orders/o1/payment-extension'),
          hasLength(1));

      await tester.pumpWidget(const SizedBox());
    });
  });
}

extension on StoreOrderPaymentDeadline {
  Map<String, dynamic> toJsonLike() => {
        'state': state,
        'label': label,
        'remaining_text': remainingText,
        'seconds_remaining': secondsRemaining,
        'in_resolution': inResolution,
        'extension_count': extensionCount,
        'max_extensions': maxExtensions,
        'extension_duration_label': extensionDurationLabel,
      };
}
