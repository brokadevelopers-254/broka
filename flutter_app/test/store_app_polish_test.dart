// Store polish pass (app screenshots of Shop, The seller, Location and
// Contact):
//   1. Shop and Store details sit on the same bright constellation as chat;
//   2. an empty catalogue is a framed glass card with a way to message the
//      seller, not dim icon+text floating in a dark void;
//   3. The seller card shows the owner's profile photo (initial only as a
//      fallback) and a clearly visible Report store button;
//   4. Location shows a distance from the buyer even when GET /stores/{id}
//      (which takes no lat/lng) returned none, and Contact lists every
//      public business contact (email, phone, WhatsApp) and never the
//      owner's personal account phone/email.
import 'dart:convert';

import 'package:broka/core/network/api_client.dart';
import 'package:broka/features/stores/data/repositories/stores_repository.dart';
import 'package:broka/features/stores/data/store_cart.dart';
import 'package:broka/features/stores/domain/store_locator.dart';
import 'package:broka/features/stores/domain/models/store.dart';
import 'package:broka/features/stores/presentation/store_home_screen.dart';
import 'package:broka/features/stores/presentation/widgets/store_details_view.dart';
import 'package:broka/services/api_service.dart';
import 'package:broka/widgets/broka_image.dart';
import 'package:broka/widgets/constellation_background.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_network_image.dart';

http.Response _json(Object? body, [int status = 200]) => http.Response(
      jsonEncode(body),
      status,
      headers: {'content-type': 'application/json'},
    );

Map<String, dynamic> _storeJson() => {
      'id': 's1',
      'name': 'Java',
      'slug': 'java',
      'url': 'https://broka.co.ke/store/java',
      'category': 'Electronics',
      'categories': ['Electronics', 'Baby & Kids', 'Business & Industrial'],
      'county': 'Kiambu',
      'subcounty': 'Juja',
      'location_description': null,
      'store_type': 'physical',
      'approx_lat': -1.08,
      'approx_lng': 37.01,
      'has_location': true,
      'distance_km': null,
      'distance_label': null,
      'business_email': null,
      'business_email_verified': false,
      'phone': null,
      'whatsapp_phone': null,
      'owner': {
        'name': 'Clinton Henry',
        'profile_photo':
            'https://media.broka.co.ke/img/owner-selfie/thumb.webp',
        'verified': false,
        'rating': 4.0,
        'review_count': 1,
        'completed_deals': 0,
        'member_since': '2026-10-30T00:00:00',
        'online': true,
      },
      'is_active': true,
      'listing_count': 0,
      'cover': null,
      'photos': [],
      'photo_images': [],
      'created_at': '2026-10-30T00:00:00',
    };

class _ShopBackend {
  late final ApiClient client = ApiClient(
    client: MockClient((req) async {
      final path = req.url.path;
      if (path == '/stores/s1') return _json(_storeJson());
      if (path == '/stores/mine') return _json(null);
      if (path == '/stores/s1/categories') return _json([]);
      if (path == '/stores/s1/listings') return _json([]);
      if (path == '/stores/s1/visit') return _json({'counted': true}, 202);
      return _json({'detail': 'no route $path'}, 404);
    }),
  );

  late final StoresRepository repo = StoresRepository(client: client);
}

Future<void> _pumpShop(WidgetTester tester, _ShopBackend backend) async {
  tester.view.physicalSize = const Size(390 * 3, 1500 * 3);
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

Widget _detailsHost(
  Store store, {
  StoreLocator? locate,
  Future<bool> Function(Uri uri)? openUrl,
  VoidCallback? onReportStore,
}) =>
    MaterialApp(
      home: Scaffold(
        body: SingleChildScrollView(
          child: StoreDetailsView(
            store: store,
            locate: locate,
            openUrl: openUrl,
            onReportStore: onReportStore,
          ),
        ),
      ),
    );

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    ApiService.currentUserId = null;
    StoreCart.resetAll();
  });

  group('constellation background', () {
    testWidgets('Shop sits on full-strength constellation like the chat screen',
        (tester) async {
      await _pumpShop(tester, _ShopBackend());
      final sky = tester.widget<ConstellationBackground>(
          find.byType(ConstellationBackground));
      expect(sky.intensity, 1.0);
    });

    testWidgets('Store details also sits on full-strength constellation',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 1400 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        home: StoreDetailsScreen(
          store: Store.fromJson(_storeJson()),
          animateBackground: false,
        ),
      ));
      await tester.pump();
      final sky = tester.widget<ConstellationBackground>(
          find.byType(ConstellationBackground));
      expect(sky.intensity, 1.0);
    });
  });

  group('Shop empty catalogue', () {
    testWidgets('empty shop shows a framed card and a Message store action',
        (tester) async {
      await _pumpShop(tester, _ShopBackend());
      expect(find.byKey(const Key('store-empty-catalogue')), findsOneWidget);
      expect(find.text('Nothing listed yet'), findsOneWidget);
      expect(find.text('Check back soon - this store is just getting started.'),
          findsOneWidget);
      expect(find.byKey(const Key('store-empty-message')), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('filtered empty result keeps the empty card without chat CTA',
        (tester) async {
      await _pumpShop(tester, _ShopBackend());
      await tester.enterText(
          find.byKey(const Key('store-search')), 'no such thing');
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('store-empty-catalogue')), findsOneWidget);
      expect(find.text('No products match'), findsOneWidget);
      expect(find.byKey(const Key('store-empty-message')), findsNothing);
    });
  });

  group('The seller card', () {
    testWidgets('shows the owner profile photo instead of the initial',
        (tester) async {
      const url = 'https://media.broka.co.ke/img/owner-selfie/thumb.webp';
      final network = FakeImageNetwork(available: const [url])..install();
      addTearDown(network.uninstall);

      await tester.pumpWidget(
          _detailsHost(Store.fromJson(_storeJson())));
      final avatar = find.byKey(const Key('store-owner-avatar'));
      expect(avatar, findsOneWidget);
      expect(network.loaded(url), findsOneWidget);
      expect(
          find.descendant(of: avatar, matching: find.text('C')), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('falls back to the initial when the owner has no photo',
        (tester) async {
      final json = _storeJson();
      json['owner'] = <String, dynamic>{
        ...(json['owner'] as Map), 'profile_photo': null,
      };
      await tester.pumpWidget(_detailsHost(Store.fromJson(json)));
      final avatar = find.byKey(const Key('store-owner-avatar'));
      expect(avatar, findsOneWidget);
      expect(find.descendant(of: avatar, matching: find.text('C')),
          findsOneWidget);
      expect(
          find.descendant(of: avatar, matching: find.byType(BrokaImage)),
          findsNothing);
    });

    testWidgets('falls back to the initial when the photo fails to load',
        (tester) async {
      final network = FakeImageNetwork()..install(); // nothing available: 404
      addTearDown(network.uninstall);
      await tester.pumpWidget(
          _detailsHost(Store.fromJson(_storeJson())));
      final avatar = find.byKey(const Key('store-owner-avatar'));
      expect(
          find.descendant(of: avatar, matching: find.text('C')), findsOneWidget);
    });

    testWidgets('Report store is a full-width high-contrast coral button and taps',
        (tester) async {
      tester.view.physicalSize = const Size(390 * 3, 844 * 3);
      tester.view.devicePixelRatio = 3;
      addTearDown(tester.view.reset);
      var taps = 0;
      await tester.pumpWidget(
          _detailsHost(Store.fromJson(_storeJson()), onReportStore: () => taps++));
      final report = find.byKey(const Key('store-report'));
      await tester.ensureVisible(report);
      await tester.pump();

      final ink = tester.widget<Ink>(
        find.descendant(of: report, matching: find.byType(Ink)).first,
      );
      final deco = ink.decoration! as BoxDecoration;
      expect(deco.color, isNotNull);
      expect(deco.color!.alpha, greaterThan(0x10),
          reason: 'button fill must be visibly tinted, not a bare text link');
      expect(deco.border, isNotNull);
      expect(tester.getSize(report).width, greaterThan(250));

      final label = tester.widget<Text>(
        find.descendant(of: report, matching: find.text('Report store')),
      );
      expect(label.style?.color, const Color(0xFFFECDD3));

      await tester.tap(report);
      expect(taps, 1);
    });
  });

  group('Location distance', () {
    testWidgets(
        'computes distance from approx pin via injected locator when server has none',
        (tester) async {
      await tester.pumpWidget(_detailsHost(
        Store.fromJson(_storeJson()),
        locate: () async => (lat: -1.07, lng: 37.01),
      ));
      final button = find.byKey(const Key('store-show-distance'));
      await tester.ensureVisible(button);
      await tester.pump();
      expect(button, findsOneWidget);
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('store-details-distance')), findsOneWidget);
      expect(find.text('≈ 1.1 km from you'), findsOneWidget);
      expect(find.byKey(const Key('store-show-distance')), findsNothing);
    });

    testWidgets('offers a retry note when location cannot be read',
        (tester) async {
      await tester.pumpWidget(_detailsHost(
        Store.fromJson(_storeJson()),
        locate: () async => null,
      ));
      final button = find.byKey(const Key('store-show-distance'));
      await tester.ensureVisible(button);
      await tester.pump();
      await tester.tap(button);
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('store-distance-note')), findsOneWidget);
      expect(find.textContaining('location', findRichText: true), findsWidgets);
      expect(button, findsOneWidget);
    });

    testWidgets('server distance label is shown as-is without asking for GPS',
        (tester) async {
      var calls = 0;
      final json = _storeJson()
        ..['distance_km'] = 4.2
        ..['distance_label'] = '≈ 4.2 km from you'
        ..['distance_approximate'] = true;
      await tester.pumpWidget(_detailsHost(
        Store.fromJson(json),
        locate: () async {
          calls++;
          return (lat: -1.07, lng: 37.01);
        },
      ));
      expect(find.byKey(const Key('store-details-distance')), findsOneWidget);
      expect(find.text('≈ 4.2 km from you'), findsOneWidget);
      expect(find.byKey(const Key('store-show-distance')), findsNothing);
      expect(calls, 0);
    });
  });

  group('Contact card', () {
    testWidgets('shows business email, public phone and WhatsApp together',
        (tester) async {
      final opened = <Uri>[];
      final json = _storeJson()
        ..['business_email'] = 'sales@java.co.ke'
        ..['business_email_verified'] = true
        ..['phone'] = '+254700111222'
        ..['whatsapp_phone'] = '+254712345678';
      await tester.pumpWidget(_detailsHost(
        Store.fromJson(json),
        openUrl: (uri) async {
          opened.add(uri);
          return true;
        },
      ));

      expect(find.byKey(const Key('store-email')), findsOneWidget);
      expect(find.byKey(const Key('store-phone')), findsOneWidget);
      expect(find.byKey(const Key('store-whatsapp')), findsOneWidget);
      expect(find.byKey(const Key('store-contact-empty')), findsNothing);

      await tester.ensureVisible(find.byKey(const Key('store-whatsapp')));
      await tester.pump();
      await tester.tap(find.byKey(const Key('store-whatsapp')));
      await tester.pump();
      expect(opened, hasLength(1));
      expect(opened.single.scheme, 'https');
      expect(opened.single.host, 'wa.me');
      expect(opened.single.path, '/254712345678');
      expect(opened.single.queryParameters['text'], isNotEmpty);
    });

    testWidgets('shows WhatsApp alone when it is the only public contact',
        (tester) async {
      final json = _storeJson()..['whatsapp_phone'] = '+254712345678';
      await tester.pumpWidget(
          _detailsHost(Store.fromJson(json)));
      expect(find.byKey(const Key('store-whatsapp')), findsOneWidget);
      expect(find.byKey(const Key('store-contact-empty')), findsNothing);
    });

    testWidgets('never exposes owner account phone or email',
        (tester) async {
      final json = _storeJson();
      json['owner'] = <String, dynamic>{
        ...(json['owner'] as Map),
        'phone': '+254799999999',
        'email': 'private@example.com',
      };
      await tester.pumpWidget(
          _detailsHost(Store.fromJson(json)));
      expect(find.byKey(const Key('store-contact-empty')), findsOneWidget);
      expect(find.text('+254799999999'), findsNothing);
      expect(find.text('private@example.com'), findsNothing);
    });
  });
}
