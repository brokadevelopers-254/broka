// The store home's category banner carousel: the web shop's hero images,
// chosen from the categories the store sells, swiping sideways with the
// web's label and dot indicators.
import 'dart:convert';
import 'dart:io';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/domain/store_hero.dart';
import 'package:broka/features/stores/presentation/store_home_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response _json(Object? body, [int status = 200]) =>
    http.Response(jsonEncode(body), status, headers: {'content-type': 'application/json'});

const _javaCategories = ['Electronics', 'Baby & Kids', 'Business & Industrial'];

Map<String, dynamic> _store() => {
      'id': 's1',
      'name': 'Java',
      'slug': 'java',
      'url': 'https://broka.co.ke/store/java',
      'category': 'Electronics',
      'categories': _javaCategories,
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
  _Backend() {
    client = ApiClient(client: MockClient((req) async {
      final path = req.url.path;
      if (path == '/stores/s1') return _json(_store());
      if (path == '/stores/mine') return _json(null);
      if (path == '/stores/s1/categories') return _json([]);
      if (path == '/stores/s1/listings') return _json([]);
      if (path == '/stores/s1/visit') return _json({'counted': true}, 202);
      return _json({'detail': 'no route $path'}, 404);
    }));
    repo = StoresRepository(client: client);
  }

  late final ApiClient client;
  late final StoresRepository repo;
}

Future<void> _pumpStore(WidgetTester tester, {bool reducedMotion = false}) async {
  tester.view.physicalSize = const Size(390 * 3, 844 * 3);
  tester.view.devicePixelRatio = 3;
  addTearDown(tester.view.reset);
  final screen = StoreHomeScreen(
    storeId: 's1',
    repository: _Backend().repo,
    animateBackground: false,
  );
  await tester.pumpWidget(MaterialApp(
    home: reducedMotion
        ? MediaQuery(
            data: const MediaQueryData(size: Size(390, 844), disableAnimations: true),
            child: screen,
          )
        : screen,
  ));
  await tester.pumpAndSettle();
}

String _slideAsset(WidgetTester tester, int index) {
  final image = tester.widget<Image>(find.byKey(Key('store-hero-slide-$index')));
  return (image.image as AssetImage).assetName;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = null;
    StoreCart.resetAll();
  });

  group('StoreHeroBanners', () {
    test('uses the same category banner files as the web shop', () {
      expect(StoreHeroBanners.assetPathFor('Electronics'),
          'assets/category_heroes/electronics.webp');
      expect(StoreHeroBanners.assetPathFor('Fashion'),
          'assets/category_heroes/fashion.webp');
      expect(StoreHeroBanners.assetPathFor('Baby & Kids'),
          'assets/category_heroes/baby-and-kids.webp');
      expect(StoreHeroBanners.assetPathFor('Business & Industrial'),
          'assets/category_heroes/business-and-industrial.webp');
      expect(StoreHeroBanners.assetPathFor('Vehicles'),
          'assets/category_heroes/automobiles.webp');
      expect(StoreHeroBanners.assetPathFor('Other'),
          'assets/category_heroes/other.webp');
      expect(StoreHeroBanners.assetPathFor('Unknown Category'), isNull);

      // Every mapped file is bundled under the same name as the web copy.
      final files = Directory('assets/category_heroes')
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.webp'))
          .toList();
      expect(files, hasLength(21));
    });

    test('keeps the selling order, drops duplicates and unknown names', () {
      final slides = StoreHeroBanners.slides(
        primary: 'Electronics',
        selling: ['Electronics', 'Baby & Kids', 'Gadgets', 'Business & Industrial'],
        listing: ['Baby & Kids', 'Fashion'],
      );
      expect(slides.map((s) => s.label), [
        'Electronics',
        'Baby & Kids',
        'Business & Industrial',
        'Fashion',
      ]);
      expect(slides.first.assetPath, 'assets/category_heroes/electronics.webp');
    });

    test('falls back to the neutral banner when no category matches', () {
      final slides = StoreHeroBanners.slides(fallbackLabel: 'Java');
      expect(slides, [
        const StoreHeroSlide(
          assetPath: 'assets/category_heroes/other.webp',
          label: 'Java',
        ),
      ]);
    });
  });

  group('store home carousel', () {
    testWidgets('shows the categories the store sells as pages with dots',
        (tester) async {
      await _pumpStore(tester);

      expect(find.byKey(const Key('store-hero-carousel')), findsOneWidget);
      expect(_slideAsset(tester, 0), 'assets/category_heroes/electronics.webp');
      expect(find.text('ELECTRONICS'), findsOneWidget);
      expect(find.byKey(const Key('store-hero-dot-0')), findsOneWidget);
      expect(find.byKey(const Key('store-hero-dot-1')), findsOneWidget);
      expect(find.byKey(const Key('store-hero-dot-2')), findsOneWidget);

      final pages = tester.widget<PageView>(find.byKey(const Key('store-hero-pages')));
      expect(pages.scrollDirection, Axis.horizontal);

      // Tapping the second dot slides to the Baby & Kids banner.
      await tester.tap(find.byKey(const Key('store-hero-dot-1')));
      await tester.pumpAndSettle();
      expect(_slideAsset(tester, 1), 'assets/category_heroes/baby-and-kids.webp');
      expect(find.text('BABY & KIDS'), findsOneWidget);

      // A sideways swipe reaches the third category's banner.
      await tester.drag(find.byKey(const Key('store-hero-pages')), const Offset(-320, 0));
      await tester.pumpAndSettle();
      expect(_slideAsset(tester, 2),
          'assets/category_heroes/business-and-industrial.webp');
      expect(find.text('BUSINESS & INDUSTRIAL'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('advances by itself to the next category banner', (tester) async {
      await _pumpStore(tester);
      expect(find.text('ELECTRONICS'), findsOneWidget);

      await tester.pump(const Duration(milliseconds: 4600));
      await tester.pumpAndSettle();
      expect(find.text('BABY & KIDS'), findsOneWidget);

      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('stays on the first banner when less motion is requested',
        (tester) async {
      await _pumpStore(tester, reducedMotion: true);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('ELECTRONICS'), findsOneWidget);
      expect(find.text('BABY & KIDS'), findsNothing);

      await tester.pumpWidget(const SizedBox());
    });
  });
}
