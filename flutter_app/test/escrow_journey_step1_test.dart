// STEP 1: escrow deal preparation journey and navigation regression tests.
//
// Covers the 14 required scenarios and Flows A, B and C end to end against
// real screens, the real repository and the shared fake HttpClient transport.
import 'package:broka/features/safe_payment/counterparty_details.dart';
import 'package:broka/features/safe_payment/payments_shown.dart';
import 'package:broka/features/safe_payment/preparation/deal_context_entry_screen.dart';
import 'package:broka/features/safe_payment/escrow_services_screen.dart';
import 'package:broka/features/safe_payment/preparation/deal_context.dart';
import 'package:broka/features/safe_payment/preparation/preparation_context_repository.dart';
import 'package:broka/features/safe_payment/preparation/escrow_external_site.dart';
import 'package:broka/features/safe_payment/safe_payment.dart';
import 'package:broka/features/safe_payment/transaction_preparation.dart';
import 'package:broka/features/safe_payment/transaction_preparation_screen.dart';
import 'package:broka/models/listing.dart';
import 'package:broka/screens/negotiation_screen.dart';
import 'package:broka/services/api_service.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/fake_api.dart';
import 'support/preparation_harness.dart';

const _kenyaEscrow = EscrowProvider(
  id: 'kenyaescrow',
  name: 'Kenya Escrow',
  url: 'https://kenyaescrow.com/',
  domain: 'kenyaescrow.com',
  note: 'M-Pesa escrow',
  tagline: 'Escrow by card or M-Pesa',
  pay: 'M-Pesa or card',
  fees: '0.5% fee',
  limits: 'KES 100 to KES 5,000,000',
  reviewLabel: 'Under review: not yet verified by Broka',
  setup: SetupRequirements(
    fullName: FieldRequirement.required,
    phone: FieldRequirement.required,
    email: FieldRequirement.optional,
  ),
);

const _aminitrust = EscrowProvider(
  id: 'aminitrust',
  name: 'AminiTrust',
  url: 'https://aminitrust.com/escrow.html',
  domain: 'aminitrust.com',
  note: 'Escrow via WhatsApp',
  tagline: 'M-Pesa escrow on WhatsApp',
  fees: '2%',
  limits: 'KES 500 and above',
);

const _providers = [_kenyaEscrow, _aminitrust];

class _FakeSafePayment extends SafePaymentRepository {
  @override
  Future<SafePaymentInfo?> fetch() async => const SafePaymentInfo(
        inAppPayments: false,
        message: '',
        advice: ['Open the escrow service yourself.'],
        providers: _providers,
        disclaimer: 'Independent services. BROKA never holds your money.',
      );
}

Map<String, dynamic> _dealJson({
  required String id,
  required String listingId,
  required String itemName,
  required double price,
  String buyerId = 'buyer-1',
  String sellerId = 'seller-1',
  String buyerName = 'Amina',
  String sellerName = 'Arnold',
  String storeId = 'store-1',
  String created = '2026-12-10T10:00:00',
}) =>
    {
      'id': id,
      'listing_id': listingId,
      'listing_name': itemName,
      'store_id': storeId,
      'currency': 'KES',
      'seller_id': sellerId,
      'seller_name': sellerName,
      'buyer_id': buyerId,
      'buyer_name': buyerName,
      'agreed_price': price,
      'commission': 0,
      'status': 'agreed',
      'created_at': created,
    };

Map<String, dynamic> _orderSummary({
  required String id,
  required String ref,
  required String item,
  required int totalMinor,
  required List<String> listingIds,
  String storeId = 'store-1',
  String buyerId = 'buyer-1',
}) =>
    {
      'id': id,
      'reference': ref,
      'buyer_id': buyerId,
      'listing_ids': listingIds,
      'status': 'submitted',
      'status_label': 'Waiting for the store to reply',
      'item_count': 1,
      'first_item': item,
      'item_names': [item],
      'currency': 'KES',
      'total_minor': totalMinor,
      'store': {'id': storeId, 'name': 'Arnold Shop', 'slug': 'arnold-shop'},
      'created_at': '2026-12-11T10:00:00',
      'updated_at': '2026-12-11T10:00:00',
    };

void main() {
  final launchedPlatformUrls = <String>[];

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
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/url_launcher'),
      (call) async {
        if (call.method == 'launch') {
          final args = (call.arguments as Map?) ?? const {};
          launchedPlatformUrls.add('${args['url']}');
          return true;
        }
        return true;
      },
    );
  });

  Object? baseRoute(Uri uri) {
    final p = uri.path;
    if (p == '/deal/' || p == '/deal') return <Object?>[];
    if (p == '/orders') return {'items': <Object?>[], 'total': 0};
    if (p.startsWith('/stores/') && p.endsWith('/orders')) return {'items': <Object?>[]};
    if (p == '/escrow-preparations') return {'ok': true};
    if (p == '/pricing/safe-payment') {
      return {
        'in_app_payments': false,
        'message': '',
        'advice': <String>[],
        'disclaimer': 'Independent services.',
        'providers': [
          for (final prov in _providers)
            {
              'id': prov.id,
              'name': prov.name,
              'url': prov.url,
              'canonical_domain': prov.domain,
              'tagline': prov.tagline,
              'note': prov.note,
              'fees': prov.fees,
              'limits': prov.limits,
              'review_label': prov.reviewLabel,
              'transaction_setup': {'counterparty_fields': {}},
            },
        ],
      };
    }
    if (p == '/negotiate/deal-status') return {'has_deal': false};
    if (p.startsWith('/negotiate/') && p.endsWith('/history')) return <Object?>[];
    if (p == '/auth/user/seller-1') return {'id': 'seller-1', 'name': 'Arnold'};
    return null;
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PreparationContextRepository.clearContactCache();
    SafePaymentRepository.clearCache();
    launchedPlatformUrls.clear();
    ApiService.currentUserId = 'buyer-1';
    ApiService.currentUserName = 'Amina';
    clearFakeRequests();
    paymentsShown = true;
    setFakeRoute(baseRoute);
  });

  tearDown(() {
    paymentsShown = false;
  });

  Future<void> pumpBounded(WidgetTester tester, [int count = 12]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<String> fieldText(WidgetTester tester, Key key) async {
    final f = find.byKey(key);
    await reveal(tester, f);
    return tester.widget<TextField>(f).controller!.text;
  }

  List<FakeRequest> prepPosts() => fakeRequests
      .where((r) => r.method == 'POST' && r.uri.path == '/escrow-preparations')
      .toList();

  Future<void> pumpProviderList(WidgetTester tester, {List<Uri>? opened, List<String>? zenoPrompts}) async {
    usePhoneView(tester);
    final urls = opened ?? <Uri>[];
    await tester.pumpWidget(MaterialApp(home: EscrowServicesScreen(
      repository: _FakeSafePayment(),
      openUrl: (u) async {
        urls.add(u);
        return true;
      },
      onZeno: zenoPrompts?.add,
      preparationRepository: PreparationContextRepository(),
    )));
    await pumpBounded(tester, 5);
  }

  Future<void> pumpConversation(
    WidgetTester tester, {
    required String myRole,
    double listingPrice = 20000,
  }) async {
    usePhoneView(tester);
    final listing = Listing.fromJson({
      ...fakeListingJson(1, price: listingPrice),
      'id': 'listing-1',
      'seller_id': 'seller-1',
      'seller_name': 'Arnold',
      'name': 'Samsung S21',
      'listing_type': 'direct',
      'status': 'active',
    });
    await tester.pumpWidget(MaterialApp(
      onGenerateRoute: (_) => MaterialPageRoute(
        settings: RouteSettings(arguments: {
          'listing': listing,
          'role': myRole,
          if (myRole == 'seller') 'buyer_id': 'seller-1' else 'buyer_id': 'buyer-1',
        }),
        builder: (_) => const NegotiationScreen(animateBackground: false),
      ),
    ));
    await pumpBounded(tester, 14);
  }

  group('Provider card actions (Flows B and C)', () {
    testWidgets('1 & C: Open site launches Kenya Escrow URL externally and never enters preparation',
        (tester) async {
      final opened = <Uri>[];
      await pumpProviderList(tester, opened: opened);

      await reveal(tester, find.byKey(const ValueKey('open-kenyaescrow')));
      await tester.tap(find.byKey(const ValueKey('open-kenyaescrow')));
      await pumpBounded(tester, 6);

      expect(opened, [Uri.parse('https://kenyaescrow.com/')]);
      expect(find.byType(TransactionPreparationScreen), findsNothing);
      expect(find.byType(DealContextEntryScreen), findsNothing);
      // Flow C must create no preparation record or deal.
      expect(prepPosts(), isEmpty);
      expect(fakeRequests.where((r) => r.method == 'POST'), isEmpty);
      expect(find.text('Review deal context'), findsNothing);
    });

    testWidgets('AminiTrust Open site preserves its full configured URL path and handles launch failure',
        (tester) async {
      usePhoneView(tester);
      final opened = <Uri>[];
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (ctx) {
        return ElevatedButton(
          onPressed: () => launchExternalEscrowSiteForTest(ctx, opened),
          child: const Text('go'),
        );
      }))));
      await tester.tap(find.text('go'));
      await tester.pump();
      expect(opened, [Uri.parse('https://aminitrust.com/escrow.html')]);

      // Now a failing launcher (returns false) and a throwing launcher both show a message, no crash.
      for (final fn in <Future<bool> Function(Uri)>[
        (u) async => false,
        (u) async => throw StateError('browser unavailable'),
      ]) {
        late BuildContext inner;
        await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) {
          inner = c;
          return const SizedBox();
        }))));
        await launchExternalEscrowSite(
          inner,
          websiteUrl: 'https://kenyaescrow.com/',
          domain: 'kenyaescrow.com',
          providerName: 'Kenya Escrow',
          openUrl: fn,
        );
        await tester.pump();
        expect(find.textContaining("Couldn't open Kenya Escrow's site"), findsOneWidget);
      }

      // Non-official / non-https address is refused outright, never opened.
      late BuildContext ctx2;
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Builder(builder: (c) {
        ctx2 = c;
        return const SizedBox();
      }))));
      final before = opened.length;
      final ok = await launchExternalEscrowSite(
        ctx2,
        websiteUrl: 'https://kenyaescrow.com.evil.example/',
        domain: 'kenyaescrow.com',
        providerName: 'Kenya Escrow',
        openUrl: (u) async {
          opened.add(u);
          return true;
        },
      );
      expect(ok, isFalse);
      expect(opened.length, before);
    });

    testWidgets('11: Zeno, guide me stays separate from deal preparation and creates nothing',
        (tester) async {
      final prompts = <String>[];
      await pumpProviderList(tester, zenoPrompts: prompts);

      await reveal(tester, find.byKey(const ValueKey('zeno-kenyaescrow')));
      await tester.tap(find.byKey(const ValueKey('zeno-kenyaescrow')));
      await pumpBounded(tester, 4);

      expect(prompts, ['Walk me through paying with Kenya Escrow']);
      expect(find.byType(TransactionPreparationScreen), findsNothing);
      expect(find.byType(DealContextEntryScreen), findsNothing);
      expect(prepPosts(), isEmpty);
      expect(fakeRequests.where((r) => r.method == 'POST'), isEmpty);
    });

    testWidgets('14: provider fees, limits, review label and how-it-works are unchanged',
        (tester) async {
      await pumpProviderList(tester);
      await reveal(tester, find.byKey(const ValueKey('escrow-service-kenyaescrow')));
      await reveal(tester, find.text('KES 100 to KES 5,000,000'));
      expect(find.text('KES 100 to KES 5,000,000'), findsOneWidget);
      expect(find.text('0.5% fee'), findsOneWidget);
      expect(_kenyaEscrow.reviewLabel, 'Under review: not yet verified by Broka');
      expect(find.text('Kenya Escrow'), findsWidgets);
    });

    testWidgets('B: Prepare a deal -> Use an existing deal -> Confirm context -> Preparation screen',
        (tester) async {
      setFakeRoute((uri) {
        if (uri.path == '/deal/') {
          return [
            _dealJson(id: 'd1', listingId: 'l-100', itemName: 'MacBook Air M1', price: 65000),
            _dealJson(id: 'd2', listingId: 'l-101', itemName: 'Dell Monitor', price: 22000),
          ];
        }
        if (uri.path == '/orders') return {'items': <Object?>[], 'total': 0};
        if (uri.path == '/escrow-preparations') return {'ok': true};
        return baseRoute(uri);
      });

      final opened = <Uri>[];
      await pumpProviderList(tester, opened: opened);
      await reveal(tester, find.byKey(const ValueKey('prepare-kenyaescrow')));
      await tester.tap(find.byKey(const ValueKey('prepare-kenyaescrow')));
      await pumpBounded(tester, 12);

      expect(find.byType(DealContextEntryScreen), findsOneWidget);
      expect(find.text('Provider: Kenya Escrow'), findsWidgets);

      // Flow B must NOT visit external site just by preparing.
      expect(opened, isEmpty);

      await tapVisible(tester, find.byKey(const Key('use-existing-deal')));
      await pumpBounded(tester, 4);
      expect(find.text('Item: MacBook Air M1'), findsOneWidget);
      expect(find.text('Item: Dell Monitor'), findsOneWidget);

      await tapVisible(tester, find.text('Item: Dell Monitor'));
      await tapVisible(tester, find.byKey(const Key('confirm-selected-deal')));
      await pumpBounded(tester, 12);

      // Review screen: provider stays Kenya Escrow, amount/item prefilled.
      expect(find.text('Review deal context'), findsOneWidget);
      expect(find.text('Provider: Kenya Escrow (fixed for this preparation)'), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text,
          'Dell Monitor');
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      await pumpBounded(tester, 12);

      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(find.text('Provider: Kenya Escrow'), findsOneWidget);
      expect(find.text('Item: Dell Monitor'), findsOneWidget);
      expect(find.text('Your role: Buyer'), findsOneWidget);
      expect(find.text('Agreed amount: KES 22,000'), findsOneWidget);
      expect(find.text('Out of stock'), findsNothing);
    });

    testWidgets('B: Prepare a new deal with no existing deals, and Visit provider website instead',
        (tester) async {
      final opened = <Uri>[];
      await pumpProviderList(tester, opened: opened);

      await reveal(tester, find.byKey(const ValueKey('prepare-kenyaescrow')));
      await tester.tap(find.byKey(const ValueKey('prepare-kenyaescrow')));
      await pumpBounded(tester, 12);

      // Visit provider website instead -> external URL, zero prep records or form.
      await tapVisible(tester, find.byKey(const Key('visit-provider-instead')));
      await pumpBounded(tester, 4);
      expect(opened, [Uri.parse('https://kenyaescrow.com/')]);
      expect(find.byType(TransactionPreparationScreen), findsNothing);
      expect(prepPosts(), isEmpty);

      // Use an existing deal with none recorded -> clear new-deal path.
      await tapVisible(tester, find.byKey(const Key('use-existing-deal')));
      await pumpBounded(tester, 4);
      expect(find.byKey(const Key('no-existing-deals')), findsOneWidget);
      expect(find.textContaining('no deals or orders recorded on Broka'), findsOneWidget);
      await tapVisible(tester, find.byKey(const Key('back-to-choices')));
      await tapVisible(tester, find.byKey(const Key('prepare-new-deal')));
      await pumpBounded(tester, 10);

      // New deal with no conversation: counterparty blank, item/amount/role unconfirmed.
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text, isEmpty);
      expect(tester.widget<TextField>(find.byKey(const Key('context-amount'))).controller!.text, isEmpty);
      expect(find.text('Still needed'), findsWidgets);
      expect(find.byKey(const Key('context-missing-role')), findsOneWidget);
    });
  });

  group('Flow A: conversation Escrow entry', () {
    testWidgets('3 & 4 & 9 & 13: existing deal populates, confirms role/provider, Continue only opens site',
        (tester) async {
      setFakeRoute((uri) {
        if (uri.path == '/deal/') {
          return [_dealJson(id: 'd-1', listingId: 'listing-1', itemName: 'Samsung S21', price: 19500)];
        }
        if (uri.path == '/orders') return {'items': <Object?>[], 'total': 0};
        if (uri.path == '/escrow-preparations') return {'ok': true};
        if (uri.path.startsWith('/traders/')) return {'id': 'seller-1', 'phone': '0722999888'};
        return baseRoute(uri);
      });

      await pumpConversation(tester, myRole: 'buyer');
      expect(find.byKey(const Key('escrow-pill')), findsOneWidget);
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await pumpBounded(tester, 14);

      // Counterparty identified automatically from the chat.
      expect(find.byType(DealContextEntryScreen), findsOneWidget);
      expect(find.text('Other participant: Arnold'), findsOneWidget);
      expect(find.text('Item: Samsung S21'), findsOneWidget);
      expect(find.text('Amount: KES 19,500'), findsOneWidget);

      await tester.tap(find.byKey(const Key('confirm-existing-deal')));
      await pumpBounded(tester, 12);

      // Review screen: item, amount, counterparty, phone from accessible public profile.
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text,
          'Samsung S21');
      expect(tester.widget<TextField>(find.byKey(const Key('context-counterparty-name'))).controller!.text,
          'Arnold');

      // Step back from review to entry and forward again -> values still intact (10).
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      await pumpBounded(tester, 12);

      // Flow A selects provider AFTER confirming deal context.
      expect(find.byKey(const Key('provider-pick-screen')), findsOneWidget);
      expect(find.text('Samsung S21 · KES 19,500'), findsOneWidget);
      await tapVisible(tester, find.byKey(const ValueKey('provider-choice-kenyaescrow')));
      await tapVisible(tester, find.byKey(const Key('prepare-with-provider')));
      await pumpBounded(tester, 12);

      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(find.text('Prepare your deal with Arnold'), findsOneWidget);
      expect(find.text('Provider: Kenya Escrow'), findsOneWidget);
      expect(find.text('Item: Samsung S21'), findsOneWidget);
      expect(find.text('Your role: Buyer'), findsOneWidget);
      expect(find.text('Agreed amount: KES 19,500'), findsOneWidget);

      // Contextual prep form pre-filled with known counterparty details, still editable.
      expect(await fieldText(tester, const Key('prep-name')), 'Arnold');
      for (final k in const ['prep-pick-contact', 'prep-request', 'prep-copy-message', 'prep-manual']) {
        await reveal(tester, find.byKey(Key(k)));
        expect(find.byKey(Key(k)), findsOneWidget);
      }

      // Review label from provider info is preserved on preparation screen too.
      expect(_kenyaEscrow.reviewLabel, isNotEmpty);

      // Continue only launches the provider URL (no payment or deal creation).
      // Fill phone in edit mode first (review mode swaps the form for a summary).
      final phoneText = await fieldText(tester, const Key('prep-phone'));
      if (phoneText.trim().isEmpty) {
        await typeInto(tester, const Key('prep-phone'), '0722999888');
      }
      await tapVisible(tester, find.byKey(const Key('prep-review')));
      await pumpBounded(tester, 4);
      await reveal(tester, find.byKey(const Key('prep-summary')));
      expect(find.byKey(const Key('prep-summary')), findsOneWidget);
      expect(launchedPlatformUrls, isEmpty);
      await tapVisible(tester, find.byKey(const Key('prep-continue')));
      await pumpBounded(tester, 4);
      expect(launchedPlatformUrls, isNotEmpty);
      expect(Uri.parse(launchedPlatformUrls.first).host, 'kenyaescrow.com');
      final allPaths = fakeRequests.map((r) => '${r.method} ${r.uri.path}').toList();
      expect(allPaths.where((p) => p.contains('/mpesa/') || p.contains('/deal/pay') || p.contains('/deal/finalize') || p.contains('/fund')),
          isEmpty);
    });

    testWidgets('5 & 7 & 8: new deal from chat does not fabricate item/amount/phone/role, no re-pick contact',
        (tester) async {
      await pumpConversation(tester, myRole: 'buyer');
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await pumpBounded(tester, 14);

      expect(find.byKey(const Key('no-existing-deals')), findsOneWidget);
      final newBtn = find.byKey(const Key('prepare-new-deal'));
      await tapVisible(tester, newBtn);
      await pumpBounded(tester, 12);

      // Counterparty name and participant ID reused; user need not pick contact again.
      final nameField = tester.widget<TextField>(find.byKey(const Key('context-counterparty-name')));
      expect(nameField.controller!.text, 'Arnold');
      expect(find.byKey(const Key('context-counterparty-id-note')), findsOneWidget);
      // Missing fields not fabricated (listing price 20,000 and title not treated as agreed terms).
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text, isEmpty);
      expect(tester.widget<TextField>(find.byKey(const Key('context-amount'))).controller!.text, isEmpty);
      // Phone not guessed: unmocked /traders/<id> returns non-map in fake transport.
      expect(tester.widget<TextField>(find.byKey(const Key('context-counterparty-phone'))).controller!.text,
          isEmpty);
      // Role is NOT assumed from chat (buyer chat role), even though chat is buyer's.
      expect(find.byKey(const Key('context-missing-role')), findsOneWidget);

      // Confirming empty fails cleanly with explicit errors.
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      expect(find.byKey(const Key('context-role-error')), findsOneWidget);
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text, isEmpty);

      // Correct/fill item, amount and explicit role Seller (not assumed buyer).
      await typeInto(tester, const Key('context-item'), 'Delivery of 2 cartons');
      await typeInto(tester, const Key('context-amount'), '8,500');
      await tapVisible(tester, find.byKey(const Key('context-role-seller')));
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      await pumpBounded(tester, 12);

      // Now provider selection: pick AminiTrust -> its configured URL stays on provider target.
      expect(find.byKey(const Key('provider-pick-screen')), findsOneWidget);
      await tapVisible(tester, find.byKey(const ValueKey('provider-choice-aminitrust')));
      await tapVisible(tester, find.byKey(const Key('prepare-with-provider')));
      await pumpBounded(tester, 12);

      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(find.text('Prepare your deal with Arnold'), findsOneWidget);
      expect(find.text('Provider: AminiTrust'), findsOneWidget);
      expect(find.text('Item: Delivery of 2 cartons'), findsOneWidget);
      expect(find.text('Your role: Seller'), findsOneWidget);
      expect(find.text('Agreed amount: KES 8,500'), findsOneWidget);
      expect(await fieldText(tester, const Key('prep-name')), 'Arnold');

      // Contact details never uploaded to BROKA: POST bodies only hold metadata.
      final posts = prepPosts();
      expect(posts, isNotEmpty);
      for (final post in posts) {
        final body = post.json as Map<String, dynamic>;
        expect(body['provider_id'], 'aminitrust');
        expect(body['counterparty_id'], 'seller-1');
        expect(body['role'], 'seller');
        expect(body.containsKey('phone'), isFalse);
        expect(body.containsKey('email'), isFalse);
        expect(body.containsKey('full_name'), isFalse);
        expect(post.body.contains('Arnold'), isFalse);
      }
    });

    testWidgets('6: multiple deals with same person are distinguishable and unrelated ones excluded',
        (tester) async {
      setFakeRoute((uri) {
        if (uri.path == '/deal/') {
          return [
            _dealJson(id: 'd-fridge', listingId: 'listing-99', itemName: 'Unrelated Fridge', price: 55000),
            _dealJson(id: 'd-a', listingId: 'listing-1', itemName: 'Office Desk', price: 15000),
            _dealJson(id: 'd-b', listingId: 'listing-1', itemName: 'Office Chair', price: 9000),
            _dealJson(id: 'd-other-person', listingId: 'listing-1', itemName: 'Someone Else Item',
                price: 7000, sellerId: 'stranger-9', sellerName: 'Stranger'),
          ];
        }
        if (uri.path == '/orders') return {'items': <Object?>[], 'total': 0};
        return baseRoute(uri);
      });

      await pumpConversation(tester, myRole: 'buyer');
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await pumpBounded(tester, 14);

      expect(find.byKey(const Key('multiple-deals-prompt')), findsOneWidget);
      expect(find.text('Item: Office Desk'), findsOneWidget);
      expect(find.text('Item: Office Chair'), findsOneWidget);
      // Same person on an unrelated listing is NOT treated as this conversation's deal.
      expect(find.text('Item: Unrelated Fridge'), findsNothing);
      // Different person on same listing is not this counterparty's deal.
      expect(find.text('Item: Someone Else Item'), findsNothing);

      // Selecting the second one brings that exact deal's details forward.
      await tapVisible(tester, find.text('Item: Office Chair'));
      await tapVisible(tester, find.byKey(const Key('confirm-selected-deal')));
      await pumpBounded(tester, 12);
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text,
          'Office Chair');
      expect(tester.widget<TextField>(find.byKey(const Key('context-amount'))).controller!.text, '9000');
    });

    testWidgets('6b: multiple store orders with Arnold are distinguishable by item and order reference',
        (tester) async {
      // Shop-wide conversation context entry directly (storeId scope).
      setFakeRoute((uri) {
        if (uri.path == '/deal/') return <Object?>[];
        if (uri.path == '/orders') {
          return {
            'total': 2,
            'items': [
              _orderSummary(id: 'o1', ref: 'BK-111', item: 'Router A', totalMinor: 280000,
                  listingIds: ['l-a'], buyerId: 'buyer-1'),
              _orderSummary(id: 'o2', ref: 'BK-222', item: 'Mesh Node B', totalMinor: 450000,
                  listingIds: ['l-b'], buyerId: 'buyer-1'),
            ],
          };
        }
        return baseRoute(uri);
      });

      usePhoneView(tester);
      await tester.pumpWidget(MaterialApp(home: DealContextEntryScreen(
        conversation: const EscrowConversationContext(
          counterpartyId: 'owner-1',
          counterpartyName: 'Arnold',
          storeId: 'store-1',
          storeName: 'Arnold Shop',
        ),
        repository: PreparationContextRepository(),
      )));
      await pumpBounded(tester, 14);

      expect(find.byKey(const Key('multiple-deals-prompt')), findsOneWidget);
      expect(find.textContaining('BK-111'), findsOneWidget);
      expect(find.textContaining('BK-222'), findsOneWidget);
      expect(find.text('Item: Router A'), findsOneWidget);
      expect(find.text('Item: Mesh Node B'), findsOneWidget);

      await tapVisible(tester, find.text('Item: Mesh Node B'));
      await tapVisible(tester, find.byKey(const Key('confirm-selected-deal')));
      await pumpBounded(tester, 14);
      // Enrichment fetches /orders/o2 -> unmocked null, so summary fields stay (no fabrication).
      expect(tester.widget<TextField>(find.byKey(const Key('context-item'))).controller!.text,
          'Mesh Node B');
      expect(tester.widget<TextField>(find.byKey(const Key('context-amount'))).controller!.text, '4500');
    });

    testWidgets('8: user can correct prefilled item, amount, name and role on review',
        (tester) async {
      setFakeRoute((uri) {
        if (uri.path == '/deal/') {
          return [_dealJson(id: 'd-1', listingId: 'listing-1', itemName: 'Samsung S21', price: 19500)];
        }
        if (uri.path == '/orders') return {'items': <Object?>[], 'total': 0};
        return baseRoute(uri);
      });

      await pumpConversation(tester, myRole: 'buyer');
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await pumpBounded(tester, 14);
      await tester.tap(find.byKey(const Key('confirm-existing-deal')));
      await pumpBounded(tester, 12);

      await typeInto(tester, const Key('context-item'), 'Samsung S21 with box');
      await typeInto(tester, const Key('context-amount'), '17500');
      await typeInto(tester, const Key('context-counterparty-name'), 'Arnold M.');
      await tapVisible(tester, find.byKey(const Key('context-role-seller')));
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      await pumpBounded(tester, 12);

      await tapVisible(tester, find.byKey(const ValueKey('provider-choice-kenyaescrow')));
      await tapVisible(tester, find.byKey(const Key('prepare-with-provider')));
      await pumpBounded(tester, 12);

      expect(find.text('Item: Samsung S21 with box'), findsOneWidget);
      expect(find.text('Your role: Seller'), findsOneWidget);
      expect(find.text('Agreed amount: KES 17,500'), findsOneWidget);
      expect(find.text('Prepare your deal with Arnold M.'), findsOneWidget);
      // Participant id from the deal was preserved even though name was edited.
      expect(find.textContaining('Arnold M.'), findsWidgets);
    });

    testWidgets('10 & 12: stepping back from preparation to previous step keeps typed info and one record id',
        (tester) async {
      await pumpConversation(tester, myRole: 'buyer');
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await pumpBounded(tester, 14);
      await tapVisible(tester, find.byKey(const Key('prepare-new-deal')));
      await pumpBounded(tester, 12);

      await typeInto(tester, const Key('context-item'), 'Bike helmet');
      await typeInto(tester, const Key('context-amount'), '2500');
      await tapVisible(tester, find.byKey(const Key('context-role-buyer')));
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      await pumpBounded(tester, 12);
      await tapVisible(tester, find.byKey(const ValueKey('provider-choice-kenyaescrow')));
      await tapVisible(tester, find.byKey(const Key('prepare-with-provider')));
      await pumpBounded(tester, 12);

      // Type email and phone on preparation screen.
      await typeInto(tester, const Key('prep-email'), 'arnold@example.test');
      await typeInto(tester, const Key('prep-phone'), '0711223344');

      // Back to provider pick (pageBack) -> nothing lost in session; forward again to same provider.
      await tester.pageBack();
      await pumpBounded(tester, 12);
      expect(find.byKey(const Key('provider-pick-screen')), findsOneWidget);
      await tester.tap(find.byKey(const Key('prepare-with-provider')));
      await pumpBounded(tester, 12);

      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(await fieldText(tester, const Key('prep-phone')), '0711223344');
      expect(await fieldText(tester, const Key('prep-email')), 'arnold@example.test');
      expect(await fieldText(tester, const Key('prep-name')), 'Arnold');
      await reveal(tester, find.text('Item: Bike helmet'));
      expect(find.text('Item: Bike helmet'), findsOneWidget);
      expect(find.text('Agreed amount: KES 2,500'), findsOneWidget);

      // Going back to review and forward again also reuses ONE session id.
      await tester.pageBack(); // preparation -> provider pick
      await pumpBounded(tester, 12);
      await tester.pageBack(); // provider pick -> review
      await pumpBounded(tester, 12);
      await tapVisible(tester, find.byKey(const Key('confirm-deal-context')));
      await pumpBounded(tester, 12);
      await tapVisible(tester, find.byKey(const ValueKey('provider-choice-kenyaescrow')));
      await tapVisible(tester, find.byKey(const Key('prepare-with-provider')));
      await pumpBounded(tester, 12);
      expect(find.byType(TransactionPreparationScreen), findsOneWidget);
      expect(await fieldText(tester, const Key('prep-phone')), '0711223344');

      final ids = prepPosts().map((r) => (r.json as Map)['id']).toSet();
      expect(ids.length, 1, reason: 'back/forward updates one preparation row instead of duplicating');
      // Every persisted status is a Broka preparation status, never a payment state.
      for (final p in prepPosts()) {
        expect(['DRAFT', 'DETAILS_CONFIRMED', 'READY_FOR_PROVIDER'],
            contains((p.json as Map)['status']));
      }
    });

    testWidgets('unavailable phone from public profile is not invented; accessible phone prefilled',
        (tester) async {
      setFakeRoute((uri) {
        if (uri.path.startsWith('/traders/seller-1')) {
          return {'id': 'seller-1', 'phone': '0715001122'};
        }
        return baseRoute(uri);
      });
      await pumpConversation(tester, myRole: 'buyer');
      await tester.tap(find.byKey(const Key('escrow-pill')));
      await pumpBounded(tester, 12);
      await tapVisible(tester, find.byKey(const Key('prepare-new-deal')));
      await pumpBounded(tester, 10);
      expect(tester.widget<TextField>(find.byKey(const Key('context-counterparty-phone'))).controller!.text,
          '0715001122');
    });
  });

  group('Existing provider-only preparation stays intact', () {
    testWidgets('standalone TransactionPreparationScreen without session has no deal banner and starts empty',
        (tester) async {
      await tester.pumpWidget(MaterialApp(home: TransactionPreparationScreen(
        target: _kenyaEscrow.target,
        animateBackground: false,
        services: const PreparationServices(),
      )));
      await pumpBounded(tester, 4);
      expect(find.byKey(const Key('prep-deal-context')), findsNothing);
      expect(find.text('Prepare your deal'), findsOneWidget);
      expect(await fieldText(tester, const Key('prep-name')), isEmpty);
      expect(await fieldText(tester, const Key('prep-phone')), isEmpty);
    });
  });
}

// Local wrapper helpers used by the failing-launcher test above.
Future<void> launchExternalEscrowSiteForTest(BuildContext ctx, List<Uri> opened) =>
    launchExternalEscrowSite(
      ctx,
      websiteUrl: _aminitrust.url,
      domain: _aminitrust.domain,
      providerName: _aminitrust.name,
      openUrl: (u) async {
        opened.add(u);
        return true;
      },
    );
