// The storefront's quick category filter pills, matched to the web shop:
// All plus every top-level category the store sells, in one horizontally
// scrolling line, shown even while the catalogue is still empty.
import 'dart:convert';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/presentation/store_home_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object? body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

const _threeCategories = ['Electronics', 'Baby & Kids', 'Business & Industrial'];

Map<String, dynamic> _store({List<String> categories = _threeCategories}) => {
      'id': 's1',
      'name': 'Java',
      'slug': 'java',
      'url': 'https://broka.co.ke/store/java',
      'category': categories.first,
      'categories': categories,
      'county': 'Kiambu',
      'subcounty': 'Juja',
      'owner': {
        'name': 'Clinton Henry',
        'verified': false,
        'rating': 4.0,
        'review_count': 1,
        'completed_deals': 0,
        'member_since': '2026-10-30T00:00:00',
        'online': true,
        'last_active': 'Active now',
      },
      'is_active': true,
      'listing_count': 0,
      'cover': null,
      'photos': [],
      'photo_images': [],
      'created_at': '2026-10-30T00:00:00',
    };

class _Backend {
  _Backend({List<String> categories = _threeCategories}) {
    client = ApiClient(client: MockClient((req) async {
      requests.add(req);
      final path = req.url.path;
      if (path == '/stores/s1') return _json(_store(categories: categories));
      if (path == '/stores/mine') return _json(null);
      // The categories read follows the products, so an empty shop has none.
      if (path == '/stores/s1/categories') return _json([]);
      if (path == '/stores/s1/listings') return _json([]);
      if (path == '/stores/s1/visit') return _json({'counted': true}, 202);
      return _json({'detail': 'no route $path'}, 404);
    }));
    repo = StoresRepository(client: client);
  }

  late final ApiClient client;
  late final StoresRepository repo;
  final List<http.Request> requests = [];

  Map<String, String> lastListingQuery() => requests
      .lastWhere((r) => r.url.path == '/stores/s1/listings')
      .url
      .queryParameters;
}

Future<void> _pumpStore(WidgetTester tester, _Backend backend) async {
  tester.view.physicalSize = const Size(390 * 3, 844 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(MaterialApp(
    home: StoreHomeScreen(
      storeId: 's1',
      repository: backend.repo,
      animateBackground: false,
    ),
  ));
  await tester.pumpAndSettle();
}

bool _selected(WidgetTester tester, Key key) {
  final pill = tester.widget<AnimatedContainer>(
    find.descendant(of: find.byKey(key), matching: find.byType(AnimatedContainer)),
  );
  return (pill.decoration as BoxDecoration).gradient != null;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = null;
    StoreCart.resetAll();
  });

  testWidgets('shows All and every selling category in one horizontal row on an empty shop',
      (tester) async {
    await _pumpStore(tester, _Backend());

    expect(find.byKey(const Key('store-category-filters')), findsOneWidget);
    expect(find.byKey(const Key('store-category-filter-all')), findsOneWidget);
    expect(find.byKey(const Key('store-category-filter-Electronics')), findsOneWidget);
    expect(find.byKey(const Key('store-category-filter-Baby & Kids')), findsOneWidget);

    final list = tester.widget<ListView>(
      find.descendant(
        of: find.byKey(const Key('store-category-filters')),
        matching: find.byType(ListView),
      ),
    );
    expect(list.scrollDirection, Axis.horizontal);
    expect(_selected(tester, const Key('store-category-filter-all')), isTrue);
    expect(_selected(tester, const Key('store-category-filter-Electronics')), isFalse);

    // The last pill sits beyond the screen edge: the list can scroll sideways
    // to bring it in.
    final scrollable = tester.state<ScrollableState>(
      find.descendant(
        of: find.byKey(const Key('store-category-filters')),
        matching: find.byType(Scrollable),
      ),
    );
    expect(scrollable.position.axis, Axis.horizontal);
    expect(scrollable.position.maxScrollExtent, greaterThan(0));
    scrollable.position.jumpTo(scrollable.position.maxScrollExtent);
    await tester.pumpAndSettle();
    const last = Key('store-category-filter-Business & Industrial');
    expect(find.byKey(last), findsOneWidget);
    expect(tester.getRect(find.byKey(last)).right, lessThanOrEqualTo(390 + 1));
  });

  testWidgets('tapping a category filters the catalogue and All clears it',
      (tester) async {
    final backend = _Backend();
    await _pumpStore(tester, backend);

    await tester.tap(find.byKey(const Key('store-category-filter-Baby & Kids')));
    await tester.pumpAndSettle();
    expect(backend.lastListingQuery()['category'], 'Baby & Kids');
    expect(_selected(tester, const Key('store-category-filter-Baby & Kids')), isTrue);
    expect(_selected(tester, const Key('store-category-filter-all')), isFalse);
    expect(find.text('Baby & Kids'), findsWidgets);

    await tester.tap(find.byKey(const Key('store-category-filter-all')));
    await tester.pumpAndSettle();
    expect(backend.lastListingQuery().containsKey('category'), isFalse);
    expect(_selected(tester, const Key('store-category-filter-all')), isTrue);
    expect(tester.takeException(), isNull);
  });

  testWidgets('hides the row when the store sells only one category', (tester) async {
    await _pumpStore(tester, _Backend(categories: const ['Electronics']));
    expect(find.byKey(const Key('store-category-filters')), findsNothing);
  });
}
