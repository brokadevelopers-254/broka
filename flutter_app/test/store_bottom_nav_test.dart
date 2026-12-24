// The store's floating navigation dock: the web store's Store menu on a
// phone (Home, Shop, Messages, Cart), floating over the shop.
//
//   1. all four tabs show on an active store, with Shop current;
//   2. the Cart tab carries the cart's count and opens the cart;
//   3. Shop scrolls back to the top of the catalogue;
//   4. Home opens Store details (the store's front page in the app);
//   5. Messages asks for an account when signed out, and opens the
//      store-general buyer chat when signed in;
//   6. a paused store has no Messages or Cart tab;
//   7. the store's owner sees no Messages tab (they get Manage);
//   8. the dock steps away while the keyboard is up.
import 'dart:convert';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/presentation/store_cart_screen.dart';
import 'package:broka/features/stores/presentation/store_home_screen.dart';
import 'package:broka/features/stores/presentation/widgets/store_details_view.dart';
import 'package:broka/services/api_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object? body, [int status = 200]) =>
    http.Response(jsonEncode(body), status,
        headers: {'content-type': 'application/json'});

Map<String, dynamic> _store({bool active = true}) => {
      'id': 's1',
      'name': 'Clanix Electronics',
      'slug': 'clanix',
      'url': 'https://broka.co.ke/store/clanix',
      'category': 'Electronics',
      'categories': ['Electronics'],
      'county': 'Nairobi',
      'subcounty': 'Starehe',
      'owner': {
        'name': 'Jane Wanjiru',
        'verified': true,
        'rating': 4.8,
        'review_count': 4,
        'completed_deals': 12,
        'member_since': '2025-01-10T00:00:00',
        'online': true,
        'last_active': 'Active now'
      },
      'is_active': active,
      'listing_count': 2,
      'cover': null,
      'photos': [],
      'photo_images': [],
      'created_at': '2026-09-02T08:00:00',
    };

Map<String, dynamic> _listing(String id, String name, double price) => {
      'id': id,
      'seller_id': 'u1',
      'name': name,
      'category': 'Electronics',
      'price': price,
      'quantity': 5,
      'lat': 0,
      'lng': 0,
      'status': 'active',
      'listing_type': 'direct',
      'store_id': 's1',
      'store_name': 'Clanix Electronics',
      'store_slug': 'clanix',
    };

class _Backend {
  _Backend({this.active = true, this.mine = false}) {
    client = ApiClient(client: MockClient((req) async {
      final path = req.url.path;
      if (path == '/stores/s1') return _json(_store(active: active));
      if (path == '/stores/mine') return _json(mine ? _store(active: active) : null);
      if (path == '/stores/s1/categories') {
        return _json([
          {'name': 'Electronics', 'count': 2},
        ]);
      }
      if (path == '/stores/s1/reviews') {
        return _json({
          'summary': {'avg': 4.5, 'count': 0, 'distribution': {}},
          'reviews': [],
        });
      }
      if (path == '/stores/s1/visit') return _json({'counted': true}, 202);
      if (path == '/stores/s1/listings') {
        final q = req.url.queryParameters;
        final items = [
          _listing('l1', 'Samsung A15', 18000),
          _listing('l2', 'Tecno Spark', 12000),
        ];
        return _json(q['offset'] == '0' ? items : []);
      }
      return _json({'detail': 'no route $path'}, 404);
    }));
    repo = StoresRepository(client: client);
  }

  final bool active;
  final bool mine;
  late final ApiClient client;
  late final StoresRepository repo;
}

Future<void> _pumpStore(WidgetTester tester, _Backend backend,
    {List<NavigatorObserver>? observers, Size physicalSize = const Size(1080, 6000)}) async {
  tester.view.physicalSize = physicalSize;
  tester.view.devicePixelRatio = 2.75;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    navigatorObservers: observers ?? const [],
    // The message flow pushes the store chat; the test records where it
    // would have gone instead of opening a real thread.
    onGenerateRoute: (settings) => MaterialPageRoute(
      settings: settings,
      builder: (_) => settings.name == '/direct-chat'
          ? const Scaffold(body: Text('store chat'))
          : StoreHomeScreen(
              storeId: 's1',
              repository: backend.repo,
              animateBackground: false),
    ),
  ));
  await tester.pumpAndSettle();
}

Future<void> _signIn() async {
  SharedPreferences.setMockInitialValues(
      {'auth_token': 't', 'user_id': 'buyer-1'});
  await ApiService.loadSavedSession();
}

class _PushRecorder extends NavigatorObserver {
  _PushRecorder(this.pushed);
  final List<RouteSettings> pushed;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) {
    pushed.add(route.settings);
    super.didPush(route, previousRoute);
  }
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await ApiService.clearSession();
    StoreCart.resetAll();
  });
  tearDown(() => ApiService.clearSession());

  testWidgets('the dock floats with Home, Shop, Messages and Cart, Shop current',
      (tester) async {
    await _pumpStore(tester, _Backend());
    expect(find.byKey(const Key('store-dock')), findsOneWidget);
    for (final key in [
      'store-dock-home',
      'store-dock-shop',
      'store-dock-messages',
      'store-dock-cart',
    ]) {
      expect(find.byKey(Key(key)), findsOneWidget, reason: key);
    }
    // Shop is where the buyer is; the other tabs are not selected.
    expect(
        tester.getSemantics(find.byKey(const Key('store-dock-shop'))),
        containsSemantics(isSelected: true, label: 'Shop', isButton: true));
    expect(
        tester.getSemantics(find.byKey(const Key('store-dock-home'))),
        containsSemantics(isSelected: false, label: 'Home', isButton: true));
    // No cart items yet: no count badge and no cart bar.
    expect(find.byKey(const Key('store-dock-cart-count')), findsNothing);
    expect(find.byKey(const Key('store-cart-bar')), findsNothing);
  });

  testWidgets('the Cart tab carries the count and opens the cart',
      (tester) async {
    SharedPreferences.setMockInitialValues({
      'store_cart_v1_s1': jsonEncode([
        {
          'id': 'l1', 'name': 'Samsung A15', 'price': 18000,
          'category': 'Electronics', 'max': 5, 'qty': 2,
        },
      ]),
    });
    await _pumpStore(tester, _Backend());
    expect(
        tester.widget<Text>(find.byKey(const Key('store-dock-cart-count'))).data,
        '2');
    expect(find.byKey(const Key('store-cart-bar')), findsOneWidget);
    // The cart bar and the dock sit together: the bar is above the dock.
    expect(tester.getBottomLeft(find.byKey(const Key('store-cart-bar'))).dy,
        lessThanOrEqualTo(tester.getTopLeft(find.byKey(const Key('store-dock'))).dy));

    await tester.tap(find.byKey(const Key('store-dock-cart')));
    await tester.pumpAndSettle();
    expect(find.byType(StoreCartScreen), findsOneWidget);
  });

  testWidgets('Shop scrolls back to the top of the catalogue', (tester) async {
    // A phone-height viewport, so the catalogue really scrolls.
    await _pumpStore(tester, _Backend(), physicalSize: const Size(1080, 2400));
    final scroll =
        tester.widget<CustomScrollView>(find.byType(CustomScrollView)).controller!;
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -600));
    await tester.pumpAndSettle();
    expect(scroll.offset, greaterThan(0));

    await tester.tap(find.byKey(const Key('store-dock-shop')));
    await tester.pumpAndSettle();
    expect(scroll.offset, 0);
    // Still on the shop: nothing was pushed over it.
    expect(find.byType(StoreHomeScreen), findsOneWidget);
  });

  testWidgets('Home opens Store details', (tester) async {
    await _pumpStore(tester, _Backend());
    await tester.tap(find.byKey(const Key('store-dock-home')));
    await tester.pumpAndSettle();
    expect(find.byType(StoreDetailsScreen), findsOneWidget);
  });

  group('Messages', () {
    testWidgets('a signed-out tap asks for an account first', (tester) async {
      await _pumpStore(tester, _Backend());
      await tester.tap(find.byKey(const Key('store-dock-messages')));
      await tester.pumpAndSettle();
      expect(find.textContaining('Create a free account'), findsOneWidget);
      expect(find.text('store chat'), findsNothing);
    });

    testWidgets('a signed-in tap opens the store-general buyer chat',
        (tester) async {
      await _signIn();
      final pushed = <RouteSettings>[];
      await _pumpStore(tester, _Backend(), observers: [_PushRecorder(pushed)]);
      await tester.tap(find.byKey(const Key('store-dock-messages')));
      await tester.pumpAndSettle();
      final chat = pushed.where((r) => r.name == '/direct-chat').singleOrNull;
      expect(chat, isNotNull, reason: 'no store chat was opened');
      expect(chat!.arguments,
          {'storeId': 's1', 'storeName': 'Clanix Electronics', 'role': 'buyer'});
    });
  });

  testWidgets('a paused store has no Messages or Cart tab', (tester) async {
    await _pumpStore(tester, _Backend(active: false));
    expect(find.byKey(const Key('store-dock-home')), findsOneWidget);
    expect(find.byKey(const Key('store-dock-shop')), findsOneWidget);
    expect(find.byKey(const Key('store-dock-messages')), findsNothing);
    expect(find.byKey(const Key('store-dock-cart')), findsNothing);
    expect(find.byKey(const Key('store-cart-bar')), findsNothing);
  });

  testWidgets("the store's owner sees no Messages tab", (tester) async {
    await _signIn();
    await _pumpStore(tester, _Backend(mine: true));
    expect(find.byKey(const Key('store-dock-home')), findsOneWidget);
    expect(find.byKey(const Key('store-dock-shop')), findsOneWidget);
    expect(find.byKey(const Key('store-dock-messages')), findsNothing);
    expect(find.byKey(const Key('store-dock-cart')), findsOneWidget);
  });

  testWidgets('the dock hides while the keyboard is up', (tester) async {
    final backend = _Backend();
    await _pumpStore(tester, backend);
    expect(find.byKey(const Key('store-dock')), findsOneWidget);

    tester.view.viewInsets = const FakeViewPadding(bottom: 600);
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('store-dock')), findsNothing);

    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('store-dock')), findsOneWidget);
  });

  for (final size in const [Size(320, 568), Size(430, 932)]) {
    testWidgets('the dock fits at ${size.width.toInt()}dp without overflow',
        (tester) async {
      tester.view.physicalSize = size * 3;
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      final backend = _Backend();
      SharedPreferences.setMockInitialValues({
        'store_cart_v1_s1': jsonEncode([
          {
            'id': 'l1', 'name': 'Samsung A15', 'price': 18000,
            'category': 'Electronics', 'max': 5, 'qty': 2,
          },
        ]),
      });
      await tester.pumpWidget(MaterialApp(
        home: StoreHomeScreen(
            storeId: 's1', repository: backend.repo, animateBackground: false),
      ));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byKey(const Key('store-dock')), findsOneWidget);
    });
  }
}
